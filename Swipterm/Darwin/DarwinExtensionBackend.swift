#if DEBUG || SIDELOAD
    import CryptoKit
    import Foundation
    import SwiptermDarwin

    nonisolated enum DarwinExtensionError: LocalizedError {
        case missingExtension
        case missingAppGroup
        case appGroupMismatch
        case missingCertificate
        case expiredCertificate
        case certificateTeamMismatch
        case stopped

        var errorDescription: String? {
            switch self {
            case .missingExtension:
                String(localized: "This copy of Swipterm doesn’t include the app extension that runs macOS programs.")
            case .missingAppGroup:
                String(localized: "Swipterm wasn’t signed with the App Group that macOS containers require.")
            case .appGroupMismatch:
                String(localized: "Swipterm and its app extension weren’t signed with the same App Group.")
            case .missingCertificate:
                String(localized: "macOS containers require a developer certificate.")
            case .expiredCertificate:
                String(localized: "The developer certificate has expired.")
            case .certificateTeamMismatch:
                String(localized: "The developer certificate belongs to a team that didn’t sign Swipterm.")
            case .stopped:
                String(localized: "The app extension that runs macOS programs stopped unexpectedly.")
            }
        }
    }

    /// Runs containers in app extensions, for devices that aren’t jailbroken.
    actor DarwinExtensionBackend {
        private static let signedCacheCapacity: UInt64 = 4 << 30

        private nonisolated let launcher = DarwinExtensionLauncher()
        private var isAppGroupVerified = false
        private var signers: [String: DarwinSigner] = [:]

        nonisolated func failure(with certificate: DeveloperCertificate?) -> DarwinExtensionError? {
            if launcher == nil {
                return .missingExtension
            }
            if AppSigning.appGroup == nil {
                return .missingAppGroup
            }
            return switch DeveloperCertificateStore.status(of: certificate) {
            case .notConfigured: .missingCertificate
            case .expired: .expiredCertificate
            case .teamMismatch: .certificateTeamMismatch
            case .valid: nil
            }
        }

        func makeWorkers() async throws -> DarwinWorkers {
            let certificate = DeveloperCertificateStore.load()
            if let failure = failure(with: certificate) {
                throw failure
            }
            let launcher = launcher!
            if !isAppGroupVerified {
                guard try await launcher.appGroups().contains(AppSigning.appGroup!.identifier) else {
                    throw DarwinExtensionError.appGroupMismatch
                }
                isAppGroupVerified = true
            }
            return try DarwinWorkers(
                launcher: launcher,
                signer: signer(for: certificate!),
                jit: ExtensionJIT.shared,
                jitHistory: Self.caches.appendingPathComponent("DarwinJITHistory")
            )
        }

        private static var caches: URL {
            AppSigning.appGroup?.containerURL.appendingPathComponent("Library/Caches", isDirectory: true)
                ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        }

        /// Containers that still run keep the signer of a certificate that has been replaced, so each has its own directory.
        private func signer(for certificate: DeveloperCertificate) throws -> DarwinSigner {
            let name = SHA256.hash(data: certificate.pkcs12).map { String(format: "%02x", $0) }.joined()
            if let signer = signers[name] {
                return signer
            }
            let fileManager = FileManager.default
            let directory = Self.caches.appendingPathComponent("DarwinSignedCache", isDirectory: true)
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            if signers.isEmpty {
                for item in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where item.lastPathComponent != name {
                    try fileManager.removeItem(at: item)
                }
            }
            let signer = try DarwinSigner(
                pkcs12: certificate.pkcs12,
                password: certificate.password,
                teamIdentifier: certificate.teamIdentifier,
                directory: directory.appendingPathComponent(name, isDirectory: true),
                capacity: Self.signedCacheCapacity
            )
            signers[name] = signer
            return signer
        }
    }
#endif
