#if DEBUG || SIDELOAD
    import Foundation
    import Perception
    import SwiptermDarwin
    import SwiptermKit

    /// The Xcodes of the running macOS container.
    @Perceptible
    final class XcodeStore {
        struct InstallationFailure {
            let source: XcodeInstallation.Source
            let message: String
        }

        private enum Failure: LocalizedError {
            case alreadyInstalling

            var errorDescription: String? {
                switch self {
                case .alreadyInstalling:
                    String(localized: "Xcode is already being installed.")
                }
            }
        }

        private(set) var installed: [DarwinXcode] = []
        private(set) var releases: [XcodeRelease]?
        private(set) var deleting: Set<DarwinXcode.ID> = []
        private(set) var installation: XcodeInstallation?
        private(set) var installationFailure: InstallationFailure?
        private var container: DarwinContainerRuntime?

        @PerceptionIgnored private let containers: ContainerStore

        init(containers: ContainerStore) {
            self.containers = containers
        }

        var isAvailable: Bool {
            container != nil
        }

        func attach(_ runtime: any ContainerRuntime) {
            container = runtime as? DarwinContainerRuntime
            installed = []
        }

        func runtimeDidStop() {
            container = nil
            installation?.cancel()
        }

        func refresh() async throws {
            installed = try await requireContainer().runtime.installedXcodes()
        }

        func refreshReleases() async throws {
            releases = try await XcodeRelease.available()
        }

        func select(_ xcode: DarwinXcode) async throws {
            try await requireContainer().runtime.selectXcode(at: xcode.path)
            try await refresh()
        }

        func delete(_ xcode: DarwinXcode) async throws {
            deleting.insert(xcode.id)
            defer { deleting.remove(xcode.id) }
            try await requireContainer().runtime.removeXcode(at: xcode.path)
            try await refresh()
        }

        func start(_ source: XcodeInstallation.Source) {
            installationFailure = nil
            Task {
                do {
                    _ = try await install(source).xcode
                } catch is CancellationError {
                } catch {
                    installationFailure = InstallationFailure(source: source, message: error.localizedDescription)
                }
            }
        }

        func install(_ source: XcodeInstallation.Source) throws -> XcodeInstallation {
            let container = try requireContainer()
            guard installation == nil else { throw Failure.alreadyInstalling }
            let installation = XcodeInstallation(
                source,
                in: container,
                as: containers.activeContainer!.metadata.defaultUser
            )
            self.installation = installation
            Task {
                if await (try? installation.xcode) != nil {
                    try? await refresh()
                }
                self.installation = nil
            }
            return installation
        }

        func takeInstallationFailure() -> InstallationFailure? {
            defer { installationFailure = nil }
            return installationFailure
        }

        private func requireContainer() throws -> DarwinContainerRuntime {
            guard let container else { throw ContainerError.noMachine }
            return container
        }
    }
#endif
