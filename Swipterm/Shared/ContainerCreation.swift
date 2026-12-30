import Foundation
import GRDB
import os
import Perception
import SwiptermKit

@Perceptible
final class ContainerCreation: Identifiable {
    private nonisolated static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Swipterm", category: "container-creation")

    nonisolated enum Request: Sendable {
        struct Creation: Sendable {
            enum System: Sendable {
                case linux(Linux)
                case macOS(MacOS)
            }

            struct Linux: Sendable {
                enum Source: Sendable {
                    case catalog(LinuxReleaseImage)
                    case localArchive(URL)
                    case remoteArchive(URL)
                    case image(OCIReference)
                }

                let source: Source
                let software: ContainerSoftware
                let kernel: ContainerKernel
            }

            struct MacOS: Sendable {
                let software: ContainerSoftware
            }

            let containerName: String
            let user: String
            let password: String?
            let system: System
        }

        case create(Creation)
        case importArchive(URL, nameOverride: String? = nil)
    }

    nonisolated struct Job: Codable, Sendable, FetchableRecord, PersistableRecord {
        static let databaseTableName = "container_jobs"

        enum Source: Codable, Sendable {
            case catalog(LinuxReleaseImage)
            case remoteArchive(URL)
            case localArchive(bookmark: Data, name: String)
            case image(OCIReference)
            case macOS

            var displayName: String {
                switch self {
                case let .catalog(release):
                    release.displayTitle
                case let .remoteArchive(url):
                    ContainerCreation.archiveStem(of: url.lastPathComponent)
                case let .localArchive(_, name):
                    ContainerCreation.archiveStem(of: name)
                case let .image(reference):
                    reference.description
                case .macOS:
                    ContainerPlatform.macOS.displayName
                }
            }
        }

        let id: String
        let source: Source?
        let metadata: ContainerMetadata?
        var nameOverride: String? = nil
    }

    enum State: Equatable {
        case running
        case failed(String)
        case canceled
        case finished(Container)
    }

    nonisolated enum Failure: OperationFailure {
        case missingInit
        case missingKernel
        case notContainer

        var errorCode: String {
            switch self {
            case .missingInit: "missing_init"
            case .missingKernel: "missing_kernel"
            case .notContainer: "not_container_archive"
            }
        }

        var errorDescription: String? {
            switch self {
            case .notContainer:
                String(localized: "This archive isn’t a Swipterm container.")
            case .missingInit:
                String(localized: "This system has no init system.")
            case .missingKernel:
                String(localized: "No Linux kernel was found in this archive.")
            }
        }
    }

    nonisolated let id: String
    private(set) var name: String
    let activatesWhenFinished: Bool
    private(set) var state = State.running
    private(set) var attempt = 0
    private(set) var console = ConsoleBuffer()
    private(set) weak var operationTask: OperationTask?

    @PerceptionIgnored private(set) var job: Job
    @PerceptionIgnored let store: ContainerStore
    @PerceptionIgnored let system: ContainerSystem
    @PerceptionIgnored private var standaloneTask: Task<Void, Never>?
    @PerceptionIgnored private var didCleanupCancel = false
    @PerceptionIgnored private var isCanceling = false

    var isImport: Bool {
        job.metadata == nil
    }

    init(job: Job, name: String, store: ContainerStore, system: ContainerSystem) {
        id = job.id
        self.name = job.nameOverride ?? name
        self.job = job
        self.store = store
        self.system = system
        activatesWhenFinished = store.containers.isEmpty
    }

    convenience init(request: Request, store: ContainerStore, system: ContainerSystem) throws {
        func bookmark(_ url: URL) throws -> Data {
            try url.withSecurityScopedAccess { try url.bookmarkData(options: .minimalBookmark) }
        }

        let source: Job.Source
        let metadata: ContainerMetadata?
        let name: String
        var nameOverride: String?
        switch request {
        case let .create(creation):
            let configuration: ContainerConfiguration
            let software: ContainerSoftware
            switch creation.system {
            case let .linux(linux):
                var release: LinuxReleaseImage?
                switch linux.source {
                case let .catalog(catalogRelease):
                    source = .catalog(catalogRelease)
                    release = catalogRelease
                case let .remoteArchive(url):
                    source = .remoteArchive(url)
                case let .image(reference):
                    source = .image(reference)
                case let .localArchive(url):
                    source = try .localArchive(bookmark: bookmark(url), name: url.lastPathComponent)
                }
                configuration = .linux(LinuxContainerConfiguration(distributionID: release?.distribution.rawValue, kernel: linux.kernel))
                software = linux.software
            case let .macOS(macOS):
                source = .macOS
                configuration = .macOS(fileSystem: .apfs)
                software = macOS.software
            }
            name = creation.containerName
            metadata = ContainerMetadata(
                name: creation.containerName,
                configuration: configuration,
                installedAt: Date(),
                defaultUser: creation.user,
                setupCompleted: false,
                setup: ContainerSetup(password: creation.password, software: software)
            )
        case let .importArchive(url, override):
            source = try .localArchive(bookmark: bookmark(url), name: url.lastPathComponent)
            nameOverride = override
            name = override ?? source.displayName
            metadata = nil
        }
        let job = Job(id: UUID().uuidString.lowercased(), source: source, metadata: metadata, nameOverride: nameOverride)
        let ssh = metadata?.setup?.software.ssh
        if let ssh {
            try system.portForwarding.setForwarding(true, for: ContainerPort(.tcp, UInt16(ssh.port)), in: job.id)
        }
        do {
            try store.save(job)
        } catch {
            if ssh != nil {
                system.portForwarding.removeAll(in: job.id)
            }
            throw error
        }
        self.init(job: job, name: name, store: store, system: system)
    }

    func start() {
        if let existing = operationTask {
            guard existing.state != .running else { return }
            try? existing.retry()
            return
        }
        if let services = system.appServices {
            let taskKind = isImport ? "container.import" : "container.create"
            let handle = services.launchTask(
                id: id,
                kind: taskKind,
                title: name,
                target: id,
                isRetryable: true,
                onStateChange: { [weak self] updated in
                    guard let self else { return }
                    self.attempt = updated.attempt
                    self.console = updated.console
                    if updated.state == .running {
                        self.state = .running
                        self.system.guestActivityDidChange()
                    }
                },
                onCancel: { [weak self] previousRunner in
                    guard let self else { return }
                    do {
                        try self.performCancelCleanup(after: previousRunner)
                    } catch {
                        Trace.recordError(error)
                        Self.logger.error("cancel cleanup(\(self.id, privacy: .public)): \(error.diagnosticMessage, privacy: .public)")
                    }
                }
            ) { [weak self] taskContext -> Container in
                guard let self else { throw CancellationError() }
                self.console = taskContext.console
                do {
                    let container = try await self.run(console: taskContext.console)
                    guard !Task.isCancelled else { throw CancellationError() }
                    if self.activatesWhenFinished {
                        try self.system.activate(container)
                    }
                    self.state = .finished(container)
                    self.store.register(container)
                    self.store.remove(self)
                    self.system.guestActivityDidChange()
                    return container
                } catch {
                    if Task.isCancelled || OperationError.isCancellation(error) {
                        self.system.guestActivityDidChange()
                        throw CancellationError()
                    }
                    self.state = .failed(error.diagnosticMessage)
                    self.system.guestActivityDidChange()
                    throw error
                }
            }
            operationTask = handle.task
            attempt = handle.task.attempt
            console = handle.task.console
            return
        }

        attempt += 1
        console = ConsoleBuffer(terminalSize: console.terminalSize)
        state = .running
        system.guestActivityDidChange()
        let console = console
        standaloneTask = Task {
            do {
                let container = try await run(console: console)
                guard !Task.isCancelled else { return }
                if activatesWhenFinished {
                    try system.activate(container)
                }
                console.close()
                state = .finished(container)
                store.register(container)
                store.remove(self)
            } catch {
                guard !Task.isCancelled else { return }
                console.appendError(error)
                console.close()
                state = .failed(error.diagnosticMessage)
            }
            system.guestActivityDidChange()
        }
    }

    func retry() throws {
        guard state != .running else {
            throw OperationError(.invalidState, "\(name) is already initializing")
        }
        if let operationTask {
            try operationTask.retry()
        } else {
            start()
        }
    }

    func cancel() {
        do {
            try cancelThrowing()
        } catch {
            Trace.recordError(error)
            Self.logger.error("cancel(\(self.id, privacy: .public)): \(error.diagnosticMessage, privacy: .public)")
        }
    }

    func cancelThrowing() throws {
        switch state {
        case .canceled, .finished:
            return
        case .running, .failed:
            break
        }
        guard !isCanceling else { return }
        isCanceling = true
        defer { isCanceling = false }
        let previousStandalone = standaloneTask
        standaloneTask = nil
        previousStandalone?.cancel()
        console.close()
        state = .canceled
        if let operationTask, operationTask.state != .canceled {
            operationTask.cancel()
        }
        try performCancelCleanup(after: previousStandalone)
    }

    private func performCancelCleanup(after runner: Task<Void, Never>?) throws {
        guard !didCleanupCancel else { return }
        didCleanupCancel = true
        state = .canceled
        store.remove(self)
        system.guestActivityDidChange()
        try store.discard(id)
        system.portForwarding.removeAll(in: id)
        let id = id
        let rootURL = rootURL
        store.emptyTrash(after: Task {
            await runner?.value
            for url in [ContainerStore.installDirectoryURL(for: id), rootURL] {
                do {
                    try ContainerStore.moveToTrash(url)
                } catch {
                    Self.logger.error("moveToTrash(\(url.path, privacy: .public)): \(error.diagnosticMessage, privacy: .public)")
                }
            }
        })
    }

    func completion() async -> State {
        if let operationTask {
            _ = await operationTask.completion()
            return state
        }
        await standaloneTask?.value
        return state
    }

    func waitForContainer() async throws -> Container {
        if let operationTask {
            return try await OperationTaskHandle<Container>(task: operationTask).value()
        }
        let finalState = await completion()
        switch finalState {
        case let .finished(container):
            return container
        case let .failed(message):
            throw OperationError(.executionFailed, message)
        case .canceled, .running:
            throw CancellationError()
        }
    }

    private func run(console: ConsoleBuffer) async throws -> Container {
        try await Trace.span(
            "ContainerCreation.run",
            layer: "provisioning",
            inputs: [
                TraceAttribute("id", .string(id)),
                TraceAttribute("name", .string(name)),
                TraceAttribute("attempt", .int(Int64(attempt))),
            ],
            targets: [TraceTarget(kind: "container_creation", id: id, name: name)]
        ) {
            if let source = job.source {
                try await install(from: source, console: console)
            } else {
                Trace.decision("install_phase", outcome: "already_installed")
            }
            var metadata = job.metadata!
            Trace.target("container", id: id, name: metadata.name)
            if !metadata.setupCompleted {
                try await Trace.span(
                    "ContainerCreation.provision",
                    layer: "provisioning",
                    inputs: [TraceAttribute("platform", .string(metadata.platform.rawValue))]
                ) {
                    switch metadata.platform {
                    case .linux:
                        Trace.decision("provision_platform", outcome: "linux")
                        try await provisionLinux(&metadata, console: console)
                    case .macOS:
                        Trace.decision("provision_platform", outcome: "macos")
                        try await system.validateMacOSPreconditions()
                        await system.onWillBoot?(.macOS)
                        try await ContainerPlatform.requireMacOS().provision(metadata, for: self, console: console)
                    }
                    try Task.checkCancellation()
                    metadata = metadata.completed
                    try store.update(Container(id: id, metadata: metadata))
                }
            } else {
                Trace.decision("provision_phase", outcome: "already_completed")
            }
            return Container(id: id, metadata: metadata)
        }
    }

    private func install(from source: Job.Source, console: ConsoleBuffer) async throws {
        try await Trace.span("ContainerCreation.install", layer: "provisioning") {
            if case .macOS = source, case let .macOS(fileSystem) = job.metadata!.configuration {
                Trace.decision("install_source", outcome: "macos_volume")
                try await system.validateMacOSPreconditions()
                if fileSystem != .apfs {
                    var metadata = job.metadata!
                    metadata.configuration = .macOS(fileSystem: .apfs)
                    try save(metadata)
                }
                console.appendStep(String(localized: "Installing \("macOS")"))
                // Nothing has used what an interrupted attempt left.
                try ContainerStore.moveToTrash(rootURL)
                try await ContainerPlatform.requireMacOS().createVolume(at: rootURL)
                store.emptyTrash()
            } else if !isInstalled(at: rootURL) {
                let directory = ContainerStore.installDirectoryURL(for: id)
                let imageURL = directory.appendingPathComponent("root", isDirectory: false)
                if !isInstalled(at: imageURL) {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    if let metadata = job.metadata, !metadata.setupCompleted {
                        Trace.decision("install_source", outcome: "build_linux")
                        try await buildLinux(metadata, from: source, at: imageURL, console: console)
                    } else {
                        Trace.decision("install_source", outcome: "import_archive")
                        try await importContainer(from: source, at: imageURL, console: console)
                    }
                } else {
                    Trace.decision("install_source", outcome: "staged_image_cached")
                }
                try FileManager.default.moveItem(at: imageURL, to: rootURL)
                try ContainerStore.moveToTrash(directory)
                store.emptyTrash()
            } else {
                Trace.decision("install_source", outcome: "root_already_present")
            }
            try Task.checkCancellation()
            try store.install(job)
            job = Job(id: id, source: nil, metadata: job.metadata, nameOverride: nil)
        }
    }

    private var rootURL: URL {
        ContainerStore.rootURL(for: id, platform: job.metadata?.platform ?? .linux)
    }

    private func isInstalled(at url: URL) -> Bool {
        job.metadata.map { ContainerStore.isInstalled(at: url, platform: $0.platform) } ?? false
    }

    private func importContainer(from source: Job.Source, at imageURL: URL, console: ConsoleBuffer) async throws {
        guard case let .localArchive(bookmark, name) = source else { throw Failure.notContainer }
        let archive = try await copyArchive(bookmark, named: name, into: imageURL.deletingLastPathComponent(), console: console)
        try Task.checkCancellation()
        guard var metadata = try await Self.macOSMetadata(in: archive) else {
            Trace.decision("archive_platform", outcome: "linux")
            try await importLinux(archive, at: imageURL, console: console)
            return
        }
        Trace.decision("archive_platform", outcome: "macos")
        guard metadata.platform == .macOS, metadata.setupCompleted, metadata.setup == nil else { throw Failure.notContainer }
        metadata = try validatedImportedMetadata(metadata)
        try await system.validateMacOSPreconditions()
        metadata.configuration = .macOS(fileSystem: .apfs)
        let macOS = try ContainerPlatform.requireMacOS()
        console.appendStep(String(localized: "Extracting Archive"))
        let partial = imageURL.appendingPathExtension("partial")
        try ContainerStore.moveToTrash(partial)
        try await unpack(nil, console: console) { progress in
            try await macOS.importVolume(from: archive, to: partial, progress: progress)
        }
        try Task.checkCancellation()
        try save(metadata)
        try FileManager.default.moveItem(at: partial, to: imageURL)
    }

    func validatedImportedMetadata(_ imported: ContainerMetadata) throws -> ContainerMetadata {
        let targetName = job.nameOverride ?? imported.name
        try Container.validateName(targetName)
        try store.validateUniqueName(targetName, excludingID: id)
        guard targetName != imported.name else { return imported }
        return ContainerMetadata(
            name: targetName,
            configuration: imported.configuration,
            installedAt: imported.installedAt,
            defaultUser: imported.defaultUser,
            setupCompleted: imported.setupCompleted,
            setup: imported.setup
        )
    }

    @concurrent
    private nonisolated static func macOSMetadata(in archive: URL) async throws -> ContainerMetadata? {
        let reader = try LinuxArchiveReader(contentsOf: archive)
        guard try reader.next()?.name == ContainerStore.macOSArchiveMetadataPath else { return nil }
        return try JSONDecoder().decode(ContainerMetadata.self, from: reader.readToEnd())
    }

    func save(_ metadata: ContainerMetadata) throws {
        let updated = Job(id: id, source: job.source, metadata: metadata, nameOverride: job.nameOverride)
        try store.save(updated)
        name = metadata.name
        operationTask?.setTitle(metadata.name)
        job = updated
    }

    func fetchArchive(named name: String, into directory: URL, _ fetch: (URL) async throws -> Void) async throws -> URL {
        let archiveURL = directory.appendingPathComponent("archive" + Self.archiveExtension(of: name))
        if !FileManager.default.fileExists(atPath: archiveURL.path) {
            Trace.decision("archive_cache", outcome: "miss", inputs: [TraceAttribute("file", .string(archiveURL.lastPathComponent))])
            try await fetch(archiveURL)
        } else {
            Trace.decision("archive_cache", outcome: "hit", inputs: [TraceAttribute("file", .string(archiveURL.lastPathComponent))])
        }
        return archiveURL
    }

    func copyArchive(_ bookmark: Data, named name: String, into directory: URL, console: ConsoleBuffer) async throws -> URL {
        try await fetchArchive(named: name, into: directory) { destination in
            try await Trace.span("ContainerCreation.copyArchive", layer: "provisioning", inputs: [TraceAttribute("name", .string(name))]) {
                console.appendStep(String(localized: "Copying Archive"))
                try await Task.detached {
                    var isStale = false
                    let url = try URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &isStale)
                    let partial = destination.appendingPathExtension("partial")
                    do {
                        try FileManager.default.removeItem(at: partial)
                    } catch CocoaError.fileNoSuchFile {}
                    try url.withSecurityScopedAccess {
                        try FileManager.default.copyItem(at: url, to: partial)
                    }
                    try FileManager.default.moveItem(at: partial, to: destination)
                }.value
            }
        }
    }

    func download(_ url: URL, to destination: URL, name: String, console: ConsoleBuffer) async throws {
        try await Trace.span(
            "ContainerCreation.download",
            layer: "provisioning",
            inputs: [TraceAttribute("url", .string(url.diagnosticLocation))]
        ) {
            let epoch = console.progressEpoch
            let start = ProcessInfo.processInfo.systemUptime
            defer {
                console.endProgress()
            }
            let taskRef = operationTask
            try await HTTPClient.download(from: url, to: destination) { bytesWritten, totalBytes in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        console.updateDownload(bytesWritten: bytesWritten, totalBytes: totalBytes, name: name, start: start, epoch: epoch)
                        if let totalBytes, totalBytes > 0 {
                            taskRef?.updateProgress(Double(bytesWritten) / Double(totalBytes))
                        }
                    }
                }
            }.requireSuccess()
        }
    }

    func unpack<Result>(
        _ name: String?,
        console: ConsoleBuffer,
        _ body: (@escaping @Sendable (Double) -> Void) async throws -> Result
    ) async throws -> Result {
        try await Trace.span(
            "ContainerCreation.unpack",
            layer: "provisioning",
            inputs: name.map { [TraceAttribute("package", .string($0))] } ?? []
        ) {
            let epoch = console.progressEpoch
            let start = ProcessInfo.processInfo.systemUptime
            defer { console.endProgress() }
            let taskRef = operationTask
            let result = try await body { fraction in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        console.updateProgress(.extraction(name: name, fraction: fraction, elapsed: ProcessInfo.processInfo.systemUptime - start), epoch: epoch)
                        taskRef?.updateProgress(fraction)
                    }
                }
            }
            console.updateProgress(.extraction(name: name, fraction: 1, elapsed: ProcessInfo.processInfo.systemUptime - start), epoch: epoch)
            taskRef?.updateProgress(1)
            return result
        }
    }

    nonisolated static func archiveStem(of name: String) -> String {
        let lower = name.lowercased()
        for suffix in archiveSuffixes where lower.hasSuffix(suffix) {
            return String(name.dropLast(suffix.count))
        }
        return (name as NSString).deletingPathExtension
    }

    private nonisolated static let archiveSuffixes = [".tar.xz", ".tar.zst", ".tar.gz", ".tar.bz2", ".tgz", ".txz", ".tzst", ".tbz2", ".tar"]

    private nonisolated static func archiveExtension(of name: String) -> String {
        let lower = name.lowercased()
        for suffix in archiveSuffixes where lower.hasSuffix(suffix) {
            return suffix
        }
        return ".tar"
    }
}
