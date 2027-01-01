#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin

    nonisolated enum DarwinExtensionError: LocalizedError {
        case missingExtension
        case missingAppGroup
        case inaccessibleAppGroups([String])
        case missingWorkerAppGroup([String])
        case appGroupMismatch(app: [String], worker: [String])
        case missingCertificate

        var errorDescription: String? {
            switch self {
            case .missingExtension:
                String(localized: "This copy of Swipterm doesn’t include the app extension that runs macOS programs.")
            case .missingAppGroup:
                String(localized: "Swipterm wasn’t signed with an App Group. To use macOS containers, sign Swipterm and its app extension with the same App Group.")
            case let .inaccessibleAppGroups(groups):
                String(localized: "iOS doesn’t allow Swipterm to use its App Group (\(groups.formatted())). To use macOS containers, sign Swipterm with a provisioning profile that includes this App Group.")
            case let .missingWorkerAppGroup(groups):
                String(localized: "The app extension of Swipterm wasn’t signed with an App Group. To use macOS containers, sign it with the App Group of Swipterm (\(groups.formatted())).")
            case let .appGroupMismatch(app, worker):
                String(localized: "Swipterm (\(app.formatted())) and its app extension (\(worker.formatted())) were signed with different App Groups. To use macOS containers, sign both with the same App Group.")
            case .missingCertificate:
                String(localized: "macOS containers require a developer certificate.")
            }
        }
    }

    #if os(iOS)
        /// Runs containers in app extensions, for devices that aren’t jailbroken.
        nonisolated struct DarwinExtensionBackend {
            private let launcher = DarwinExtensionLauncher()

            var configurationFailure: DarwinExtensionError? {
                if launcher == nil {
                    return .missingExtension
                }
                if AppSigning.appGroups.isEmpty {
                    return .missingAppGroup
                }
                guard let appGroup = AppSigning.appGroup else {
                    return .inaccessibleAppGroups(AppSigning.appGroups)
                }
                if AppSigning.workerAppGroups.isEmpty {
                    return .missingWorkerAppGroup(AppSigning.appGroups)
                }
                if !AppSigning.workerAppGroups.contains(appGroup.identifier) {
                    return .appGroupMismatch(app: AppSigning.appGroups, worker: AppSigning.workerAppGroups)
                }
                return nil
            }

            @MainActor
            func requireConfiguration() throws {
                if let configurationFailure { throw configurationFailure }
                guard DeveloperCertificateStore.shared.isConfigured else { throw DarwinExtensionError.missingCertificate }
            }

            func makeWorkers() throws -> DarwinWorkers {
                if let configurationFailure { throw configurationFailure }
                return DarwinWorkers(
                    launcher: launcher!,
                    jit: ExtensionJIT.shared,
                    jitHistory: Self.caches.appendingPathComponent("DarwinJITHistory")
                )
            }

            static var caches: URL {
                AppSigning.appGroup?.containerURL.appendingPathComponent("Library/Caches", isDirectory: true)
                    ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            }
        }
    #else
        nonisolated enum DarwinExtensionBackend {
            static var caches: URL {
                AppDatabase.dataDirectory.appendingPathComponent("Caches", isDirectory: true)
            }

            var configurationFailure: DarwinExtensionError? {
                switch self {}
            }

            func requireConfiguration() async throws {
                switch self {}
            }
        }
    #endif
#endif
