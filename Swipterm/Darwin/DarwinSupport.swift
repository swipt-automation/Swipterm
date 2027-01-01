#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    nonisolated struct DarwinSupport: MacOSSupport {
        static let userID: uid_t = 501
        static let groupID: gid_t = 20

        static let shared = DarwinSupport()

        let backend: MacOSBackend
        let extensions: DarwinExtensionBackend?
        let storage: MacOSStorage
        private let adhocSigner: AdHocSigner?
        private let runs: URL
        private let previousRuns: PreviousRuns
        private let systemImage: URL

        private init?() {
            guard let systemImage = DarwinSystem.imageURL else { return nil }
            #if os(macOS)
                let applicationSupport = AppDatabase.dataDirectory
                let systems = applicationSupport
                backend = .configured
                guard backend == .worker || DarwinRuntime.isSupported else { return nil }
                extensions = nil
                adhocSigner = AdHocSigner(
                    identifier: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
                    directory: DarwinExtensionBackend.caches.appendingPathComponent("DarwinSignedCache", isDirectory: true)
                )
                storage = .unrestricted
            #else
                var applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                var systems = applicationSupport
                if UnsandboxedPlatform.isActive {
                    guard DarwinRuntime.isSupported else { return nil }
                    backend = .runner
                    extensions = nil
                    let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("DarwinSignedCache", isDirectory: true)
                    adhocSigner = AdHocSigner(identifier: Bundle.main.bundleIdentifier!, directory: cache)
                    storage = .unrestricted
                } else {
                    guard DarwinExtensionLauncher.isSupported else { return nil }
                    backend = .worker
                    extensions = DarwinExtensionBackend()
                    adhocSigner = nil
                    if let shared = AppSigning.appGroup?.containerURL {
                        storage = .shared(shared)
                        applicationSupport = shared.appendingPathComponent("Library/Application Support", isDirectory: true)
                        systems = shared
                    } else {
                        storage = .unavailable
                    }
                }
            #endif
            self.systemImage = systemImage
            runs = applicationSupport.appendingPathComponent("DarwinRun", isDirectory: true)
            previousRuns = PreviousRuns(
                directory: runs,
                legacySystem: systems.appendingPathComponent("DarwinSystem", isDirectory: true)
            )
        }

        func createVolume(at url: URL) async throws {
            try await extensions?.requireConfiguration()
            _ = try await DarwinDataVolume.create(at: url, format: .apfs)
        }

        func importVolume(
            from archive: URL,
            to url: URL,
            progress: @escaping @Sendable (Double) -> Void
        ) async throws {
            try await extensions?.requireConfiguration()
            _ = try await DarwinDataVolume.create(
                at: url,
                format: .apfs,
                importing: archive,
                excluding: [ContainerStore.macOSArchiveMetadataPath],
                progress: progress
            )
        }

        func exportVolume(at url: URL, to archive: URL, metadata: Data, progress: @escaping @Sendable (Double) -> Void) async throws {
            try await DarwinDataVolume(url: url).export(
                to: archive,
                adding: [ContainerStore.macOSArchiveMetadataPath: metadata],
                progress: progress
            )
        }

        func convertVolumeToAPFS(at url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
            try await DarwinDataVolume(url: url).convertToAPFS(to: destination, progress: progress)
        }

        func volumeSize(at url: URL) throws -> Int64 {
            try DarwinDataVolume(url: url).size
        }

        func boot(
            volume: URL,
            hostname: String,
            defaultUser: String,
            forwarding: [ContainerPort: Bool],
            failureHandler: @escaping @Sendable (any Error) -> Void
        ) async throws -> any MacOSContainerRuntime {
            try await start(volume, hostname: hostname, defaultUser: defaultUser, forwarding: forwarding, failureHandler: failureHandler)
        }

        func suspend() async {
            await DarwinSuspension.begin()
        }

        func resume() async {
            await DarwinSuspension.end()
        }

        @concurrent
        func start(
            _ volume: URL,
            hostname: String,
            defaultUser: String,
            forwarding: [ContainerPort: Bool] = [:],
            failureHandler: @escaping @Sendable (any Error) -> Void = { _ in }
        ) async throws -> DarwinContainerRuntime {
            UnsandboxedPlatform.removeMemoryLimit()
            #if os(macOS)
                let cache = DarwinExtensionBackend.caches
                let workers = try backend == .worker ? DarwinWorkers(launcher: MacOSDarwinWorkerLauncher(), jit: nil) : nil
                let limitCASMappings = false
            #else
                let cache = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let workers = try extensions?.makeWorkers()
                let limitCASMappings = backend == .runner
            #endif
            let signer = if let adhocSigner {
                try await adhocSigner.get()
            } else {
                try await DeveloperCertificateStore.shared.requireSigner()
            }
            try await previousRuns.remove()
            try Task.checkCancellation()
            let network = ContainerNetwork()
            do {
                let runtime = try await DarwinRuntime(DarwinRuntime.Configuration(
                    data: volume,
                    run: runs.appendingPathComponent(volume.lastPathComponent, isDirectory: true),
                    cache: cache,
                    hostname: hostname,
                    signer: signer,
                    workers: workers,
                    systemImage: systemImage,
                    prepareXcodeDependencies: { runtime, progress in
                        try await runtime.prepareXcodeDependencies(as: defaultUser, progress: progress)
                    },
                    listenersHandler: { network.setListeners($0.map(DevicePortListener.init)) },
                    failureHandler: failureHandler
                ))
                network.setHandoff(DarwinPortHandoff(runtime: runtime))
                for (port, enabled) in forwarding {
                    network.setForwarding(port, enabled: enabled)
                }
                return DarwinContainerRuntime(runtime, network: network, storage: storage, limitCASMappings: limitCASMappings)
            } catch {
                network.close()
                throw error
            }
        }

        @concurrent
        func createUser(_ name: String, password: String?, shell: String, in volume: URL) async throws {
            try await previousRuns.remove()
            try await DarwinDataVolume(url: volume).createUser(
                name: name,
                realName: name,
                userID: Self.userID,
                groupID: Self.groupID,
                shell: shell,
                password: password,
                administrator: true,
                systemImage: systemImage
            )
        }

        private actor AdHocSigner {
            private let identifier: String
            private let directory: URL
            private var signer: DarwinSigner?

            init(identifier: String, directory: URL) {
                self.identifier = identifier
                self.directory = directory
            }

            func get() throws -> DarwinSigner {
                if let signer {
                    return signer
                }
                let created = try DarwinSigner(identifier: identifier, directory: directory, capacity: 4 << 30)
                signer = created
                return created
            }
        }

        private actor PreviousRuns {
            private let directory: URL
            private let legacySystem: URL
            private var areRemoved = false

            init(directory: URL, legacySystem: URL) {
                self.directory = directory
                self.legacySystem = legacySystem
            }

            func remove() async throws {
                guard !areRemoved else { return }
                let fileManager = FileManager.default
                var runs = directory
                try fileManager.createDirectory(at: runs, withIntermediateDirectories: true)
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try runs.setResourceValues(values)
                for run in try fileManager.contentsOfDirectory(at: runs, includingPropertiesForKeys: nil) {
                    try await DarwinRuntime.cleanup(run: run)
                }
                try? fileManager.removeItem(at: legacySystem)
                areRemoved = true
            }
        }
    }
#endif
