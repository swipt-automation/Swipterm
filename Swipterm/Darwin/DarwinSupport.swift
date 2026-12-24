#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    nonisolated struct DarwinSupport: MacOSSupport {
        static let userID: uid_t = 501
        static let groupID: gid_t = 20

        static let shared = DarwinSupport()

        let extensions: DarwinExtensionBackend?
        let storage: MacOSStorage
        private let runs: URL
        private let previousRuns: PreviousRuns
        private let system: DarwinSystemInstaller

        private init?() {
            #if targetEnvironment(simulator)
                return nil
            #else
                var applicationSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                var systems = applicationSupport
                if UnsandboxedPlatform.isActive {
                    guard DarwinRuntime.isSupported else { return nil }
                    extensions = nil
                    storage = .unrestricted
                } else {
                    guard DarwinExtensionLauncher.isSupported else { return nil }
                    extensions = DarwinExtensionBackend()
                    if let shared = AppSigning.appGroup?.containerURL {
                        storage = .shared(shared)
                        applicationSupport = shared.appendingPathComponent("Library/Application Support", isDirectory: true)
                        systems = shared
                    } else {
                        storage = .unavailable
                    }
                }
                runs = applicationSupport.appendingPathComponent("DarwinRun", isDirectory: true)
                previousRuns = PreviousRuns(directory: runs)
                system = DarwinSystemInstaller(directory: systems.appendingPathComponent("DarwinSystem", isDirectory: true))
            #endif
        }

        private func requireExtensions() throws {
            if let failure = extensions?.failure(with: DeveloperCertificateStore.load()) {
                throw failure
            }
        }

        func createVolume(at url: URL) throws {
            try requireExtensions()
            _ = try DarwinDataVolume.create(at: url)
        }

        func importVolume(from archive: URL, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
            try requireExtensions()
            _ = try await DarwinDataVolume.create(at: url, importing: archive, progress: progress)
        }

        func exportVolume(at url: URL, to archive: URL, metadata: Data, progress: @escaping @Sendable (Double) -> Void) async throws {
            try await DarwinDataVolume(url: url).export(
                to: archive,
                adding: [ContainerStore.macOSArchiveMetadataPath: metadata],
                progress: progress
            )
        }

        func volumeSize(at url: URL) throws -> Int64 {
            try DarwinDataVolume(url: url).size
        }

        func boot(volume: URL, hostname: String, forwarding: [ContainerPort: Bool]) async throws -> any MacOSContainerRuntime {
            try await start(volume, hostname: hostname, forwarding: forwarding)
        }

        @concurrent
        func start(_ volume: URL, hostname: String, forwarding: [ContainerPort: Bool] = [:]) async throws -> DarwinContainerRuntime {
            UnsandboxedPlatform.removeMemoryLimit()
            let workers = try await extensions?.makeWorkers()
            try await previousRuns.remove()
            let systemRoot = try await system.install()
            try Task.checkCancellation()
            let network = ContainerNetwork()
            for (port, enabled) in forwarding {
                network.setForwarding(port, enabled: enabled)
            }
            do {
                let runtime = try DarwinRuntime(DarwinRuntime.Configuration(
                    data: volume,
                    run: runs.appendingPathComponent(volume.lastPathComponent, isDirectory: true),
                    hostname: hostname,
                    workers: workers,
                    systemRoot: systemRoot,
                    listenersHandler: { network.setListeners($0.map(DevicePortListener.init)) }
                ))
                return DarwinContainerRuntime(runtime, network: network, storage: storage)
            } catch {
                network.close()
                throw error
            }
        }

        @concurrent
        func createUser(_ name: String, password: String?, shell: String, in volume: URL) async throws {
            try await previousRuns.remove()
            let systemRoot = try await system.install()
            try DarwinDataVolume(url: volume).createUser(
                name: name,
                realName: name,
                userID: Self.userID,
                groupID: Self.groupID,
                shell: shell,
                password: password,
                administrator: true,
                systemRoot: systemRoot
            )
        }

        private actor PreviousRuns {
            private let directory: URL
            private var areRemoved = false

            init(directory: URL) {
                self.directory = directory
            }

            func remove() throws {
                guard !areRemoved else { return }
                let fileManager = FileManager.default
                try fileManager.createDirectoryExcludedFromBackup(at: directory)
                for run in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                    try DarwinRuntime.cleanup(run: run)
                }
                areRemoved = true
            }
        }
    }
#endif
