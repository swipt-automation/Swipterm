import Foundation
import SwiptermKit

extension ContainerCreation {
    private nonisolated enum RootContent {
        case archive(URL)
        case imageArchive(URL)
        case layers([LinuxRootLayer])

        @concurrent
        static func classify(_ archive: URL) async throws -> Self {
            let reader = try LinuxArchiveReader(contentsOf: archive)
            while let entry = try reader.next() {
                try Task.checkCancellation()
                let components = entry.name.split(separator: "/").filter { $0 != "." }
                guard let first = components.first else { continue }
                if components.count == 1, entry.type != .directory, ["oci-layout", "index.json", "manifest.json"].contains(first) {
                    return .imageArchive(archive)
                }
                if ["bin", "etc", "sbin", "usr", "var"].contains(first) {
                    return .archive(archive)
                }
            }
            return .archive(archive)
        }
    }

    func buildLinux(_ metadata: ContainerMetadata, from source: Job.Source, at imageURL: URL, console: ConsoleBuffer) async throws {
        try await Trace.span("ContainerCreation.buildLinux", layer: "provisioning") {
            let directory = imageURL.deletingLastPathComponent()
            let content = try await fetchContent(from: source, into: directory, console: console)
            switch content {
            case .archive: Trace.decision("root_content", outcome: "rootfs_archive")
            case .imageArchive: Trace.decision("root_content", outcome: "oci_image_archive")
            case let .layers(layers): Trace.decision("root_content", outcome: "oci_layers", inputs: [TraceAttribute("count", .int(Int64(layers.count)))])
            }
            let builder = try await extract(content, to: imageURL, console: console)
            var metadata = metadata
            var linux = metadata.linux!
            try builder.prepareContainerTemplate()
            let release = try ContainerStore.osRelease(read: builder.contents(of:))
            let distribution = release?.distribution
            Trace.decision("detected_distribution", outcome: distribution?.rawValue ?? "unknown")
            try distribution?.prepareRoot(builder, metadata: metadata)
            guard try distribution?.installsInit == true || ContainerStore.hasSystemInit(read: builder.contents(of:)) else {
                throw Failure.missingInit
            }
            if linux.distributionID == nil {
                linux.distributionID = distribution?.rawValue
                metadata.configuration = .linux(linux)
            }
            if linux.effectiveKernel != .swipterm, try !Self.hasKernel(in: builder) {
                switch distribution?.kernelSource ?? KernelSource.none {
                case .host:
                    Trace.decision("kernel_bootstrap", outcome: "host")
                    try await installKernel(distribution!, release: release!, into: builder, directory: directory, console: console)
                case .container:
                    Trace.decision("kernel_bootstrap", outcome: "container_provisioner")
                case .bundled, .none:
                    Trace.decision("kernel_bootstrap", outcome: "missing")
                    throw Failure.missingKernel
                }
            } else {
                Trace.decision("kernel_bootstrap", outcome: linux.effectiveKernel == .swipterm ? "swipterm" : "present_in_image")
            }
            try await finish(builder, metadata: metadata, console: console)
        }
    }

    func importLinux(_ archive: URL, at imageURL: URL, console: ConsoleBuffer) async throws {
        try await Trace.span("ContainerCreation.importLinux", layer: "provisioning") {
            let builder = try await extract(.archive(archive), to: imageURL, console: console)
            guard let exported = try builder.contents(of: ContainerStore.archiveMetadataPath) else {
                throw Failure.notContainer
            }
            var metadata = try JSONDecoder().decode(ContainerMetadata.self, from: exported)
            guard metadata.platform == .linux, metadata.setupCompleted, metadata.setup == nil else { throw Failure.notContainer }
            metadata = try validatedImportedMetadata(metadata)
            try builder.remove(ContainerStore.archiveMetadataPath)
            try await finish(builder, metadata: metadata, console: console)
        }
    }

    func provisionLinux(_ metadata: inout ContainerMetadata, console: ConsoleBuffer) async throws {
        let setup = metadata.setup!
        let root = ContainerStore.rootURL(for: id, platform: .linux)
        let (release, interpreter) = try await Task.detached {
            let read = { (path: String) in try LinuxRootImage.contents(of: path, at: root) }
            let release = try ContainerStore.osRelease(read: read)
            return try (release, ContainerProvisioner.interpreter(for: release, read: read))
        }.value
        var linux = metadata.linux!
        if linux.distributionID == nil {
            linux.distributionID = release?.distribution?.rawValue
            metadata.configuration = .linux(linux)
        }
        let request = ContainerProvisioner.Request(
            id: id,
            hostname: metadata.name,
            user: metadata.defaultUser,
            password: setup.password,
            software: setup.software,
            kernel: linux.effectiveKernel
        )

        if let runtime = await system.runningRuntime() {
            Trace.decision("provision_runtime", outcome: "attached_disk_on_running_runtime")
            try await store.withDisk(id: id, name: metadata.name) { disk in
                try await initialize(on: runtime, request: request, release: release, interpreter: interpreter, console: console) {
                    try await disk.spawn($0, hostname: request.hostname)
                }
            }
        } else {
            Trace.decision("provision_runtime", outcome: "managed_auxiliary_runtime")
            console.appendStep(String(localized: "Starting Linux"))
            try await system.withManagedRuntime(root: root, hostname: metadata.name) { runtime in
                try await runtime.waitReady(timeout: ContainerSystem.loginTimeout)
                try await initialize(on: runtime, request: request, release: release, interpreter: interpreter, console: console, spawn: runtime.spawn)
            }
        }
    }

    private func initialize(
        on runtime: LinuxRuntime,
        request: ContainerProvisioner.Request,
        release: OSRelease?,
        interpreter: String,
        console: ConsoleBuffer,
        spawn: (LinuxProcess.Configuration) async throws -> LinuxProcess
    ) async throws {
        let terminal = try await runtime.makeTerminal(size: console.terminalSize)
        try await console.run(interpreter, terminal: terminal) {
            try await spawn(ContainerProvisioner.configuration(terminal: terminal, request: request, release: release, interpreter: interpreter))
        }
    }

    private func extract(_ content: RootContent, to imageURL: URL, console: ConsoleBuffer) async throws -> LinuxRootImageBuilder {
        try Task.checkCancellation()
        console.appendStep(String(localized: "Extracting Archive"))
        let builder = try LinuxRootImageBuilder(root: imageURL)
        try await unpack(nil, console: console) { progress in
            switch content {
            case let .archive(url):
                try await builder.add(.archive(at: url), progress: progress)
            case let .imageArchive(url):
                _ = try await builder.addImageArchive(at: url, progress: progress)
            case let .layers(layers):
                try await builder.addLayers(layers, progress: progress)
            }
        }
        try Task.checkCancellation()
        return builder
    }

    private func finish(_ builder: LinuxRootImageBuilder, metadata: ContainerMetadata, console: ConsoleBuffer) async throws {
        try Task.checkCancellation()
        try save(metadata)
        console.appendStep(String(localized: "Writing Disk"))
        try await builder.finish()
    }

    private func fetchContent(from source: Job.Source, into directory: URL, console: ConsoleBuffer) async throws -> RootContent {
        let archive: URL
        switch source {
        case let .catalog(release):
            switch release.payload {
            case let .archive(url):
                archive = try await fetchArchive(named: url.lastPathComponent, into: directory) { destination in
                    console.appendStep(String(localized: "Downloading Image"))
                    try await self.download(url, to: destination, name: url.host!, console: console)
                }
            case let .image(reference):
                return try await .layers(pullImage(reference, into: directory, console: console))
            }
        case let .remoteArchive(url):
            archive = try await fetchArchive(named: url.lastPathComponent, into: directory) { destination in
                console.appendStep(String(localized: "Downloading Archive"))
                try await self.download(url, to: destination, name: url.host!, console: console)
            }
        case let .localArchive(bookmark, name):
            archive = try await copyArchive(bookmark, named: name, into: directory, console: console)
        case let .image(reference):
            return try await .layers(pullImage(reference, into: directory, console: console))
        case .macOS:
            preconditionFailure()
        }
        return try await RootContent.classify(archive)
    }

    private func pullImage(_ reference: OCIReference, into directory: URL, console: ConsoleBuffer) async throws -> [LinuxRootLayer] {
        console.appendStep(String(localized: "Downloading Image"))
        let client = OCIRegistryClient()
        let imageFile = directory.appendingPathComponent("image.json")
        let image: OCIImage
        if FileManager.default.fileExists(atPath: imageFile.path) {
            image = try JSONDecoder().decode(OCIImage.self, from: Data(contentsOf: imageFile))
        } else {
            image = try await client.resolve(reference)
            try JSONEncoder().encode(image).write(to: imageFile, options: .atomic)
        }
        let layerDirectory = directory.appendingPathComponent("layers", isDirectory: true)
        try FileManager.default.createDirectory(at: layerDirectory, withIntermediateDirectories: true)
        let layers = image.layers.map { layer in
            (descriptor: layer, file: layerDirectory.appendingPathComponent(layer.digest.replacingOccurrences(of: ":", with: "-")))
        }
        let total = image.layers.reduce(0) { $0 + $1.size }
        var completed = layers.filter { FileManager.default.fileExists(atPath: $0.file.path) }.reduce(0) { $0 + $1.descriptor.size }
        let epoch = console.progressEpoch
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            console.endProgress()
        }
        for layer in layers where !FileManager.default.fileExists(atPath: layer.file.path) {
            let base = completed
            try await client.download(layer.descriptor, of: reference, to: layer.file) { bytesWritten, _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        console.updateDownload(bytesWritten: base + bytesWritten, totalBytes: total, name: reference.registry, start: start, epoch: epoch)
                    }
                }
            }
            completed += layer.descriptor.size
        }
        return layers.map { LinuxRootLayer(url: $0.file, size: $0.descriptor.size) }
    }

    private func installKernel(
        _ distribution: LinuxDistribution,
        release: OSRelease,
        into builder: LinuxRootImageBuilder,
        directory: URL,
        console: ConsoleBuffer
    ) async throws {
        console.appendStep(String(localized: "Installing Kernel"))
        let packageDirectory = directory.appendingPathComponent("kernel", isDirectory: true)
        let indexDirectory = directory.appendingPathComponent("kernel-index", isDirectory: true)
        try FileManager.default.createDirectory(at: indexDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: packageDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: indexDirectory)
        }
        let bootstrap = KernelBootstrap(distribution: distribution, release: release)
        let packages = try await bootstrap.packages(in: builder) { url in
            let destination = indexDirectory.appendingPathComponent("\(UUID().uuidString)-\(url.lastPathComponent)")
            try await self.download(url, to: destination, name: url.lastPathComponent, console: console)
            return destination
        }
        var files: [URL] = []
        for package in packages {
            let file = packageDirectory.appendingPathComponent(package.url.lastPathComponent)
            if !FileManager.default.fileExists(atPath: file.path) {
                try await download(package.url, to: file, name: package.url.lastPathComponent, console: console)
            }
            files.append(file)
        }
        var installed: [KernelBootstrap.Installed] = []
        for (package, file) in zip(packages, files) {
            let contents = try await unpack(package.name, console: console) { progress in
                try await builder.addPackage(at: file, progress: progress)
            }
            installed.append(KernelBootstrap.Installed(package: package, file: file, contents: contents))
        }
        try await bootstrap.register(installed, in: builder)
    }

    private nonisolated static func hasKernel(in builder: LinuxRootImageBuilder) throws -> Bool {
        func moduleEntries(_ path: String) throws -> [String]? {
            do {
                return try builder.contentsOfDirectory(at: path)
            } catch let error as LinuxError where error.rawValue == ENOTDIR {
                return nil
            }
        }

        let system = "/nix/var/nix/profiles/system"
        if try builder.contentsOfDirectory(at: system)?.contains("kernel") == true {
            let base = system + "/kernel-modules/lib/modules"
            for release in try builder.contentsOfDirectory(at: base) ?? [] {
                if try moduleEntries(base + "/" + release)?.contains("modules.dep") == true {
                    return true
                }
            }
        }
        var directories: [String: Set<String>] = [:]
        for base in ["/lib/modules", "/usr/lib/modules"] {
            for release in try builder.contentsOfDirectory(at: base) ?? [] where directories[release] == nil {
                guard let entries = try moduleEntries(base + "/" + release) else { continue }
                if entries.contains(where: { name in
                    name == "modules.dep" || name == "modules.builtin" || [".ko", ".ko.gz", ".ko.xz", ".ko.zst"].contains { name.hasSuffix($0) }
                }) {
                    directories[release] = Set(entries)
                }
            }
        }
        let boot = try Set(builder.contentsOfDirectory(at: "/boot") ?? [])
        let single = directories.count == 1
        for (release, entries) in directories {
            if entries.contains("vmlinuz") || entries.contains("Image") {
                return true
            }
            var images = ["vmlinuz-\(release)", "vmlinux-\(release)", "Image-\(release)", "kernel-\(release)"]
            if let dash = release.lastIndex(of: "-"), release.index(after: dash) != release.endIndex {
                let suffix = release[release.index(after: dash)...]
                images += ["vmlinuz-\(suffix)", "Image-\(suffix)-\(release[..<dash])"]
                if single {
                    images.append("Image-\(suffix)")
                }
            }
            if single {
                images += ["Image.gz", "Image"]
            }
            if !boot.isDisjoint(with: images) {
                return true
            }
        }
        return false
    }
}
