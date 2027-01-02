#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit
    #if os(iOS)
        import SwipDebugKit
    #endif

    nonisolated struct DarwinError: OperationFailure {
        enum Code: String, Codable, Sendable {
            case invalidArgument = "invalid_argument"
            case appleAuthFailed = "xcode.apple_auth_failed"
            case anisetteFailed = "xcode.anisette_failed"
            case portalFailed = "xcode.portal_failed"
            case catalogFailed = "xcode.catalog_failed"
            case alreadyInstalling = "xcode.already_installing"
            case notInstalled = "xcode.not_installed"
            case ambiguousVersion = "xcode.ambiguous_version"
            case invalidArchive = "xcode.invalid_archive"
            case accountNotFound = "xcode.account_not_found"
            case signInRequiresXcode = "xcode.signin_requires_xcode"
            case teamNotFound = "xcode.team_not_found"
            case ambiguousTeam = "xcode.ambiguous_team"
            case certificateNotFound = "xcode.certificate_not_found"
            case profileNotFound = "xcode.profile_not_found"
            case ambiguousProfile = "xcode.ambiguous_profile"
            case toolGroupNotFound = "select.group_not_found"
            case toolNotInstalled = "select.provider_not_installed"
            case toolUnavailable = "select.provider_unavailable"
            case deviceUnavailable = "device.unavailable"
            case deviceNotFound = "device.not_found"
            case ambiguousDevice = "device.ambiguous"
            case deviceBusy = "device.busy"
            case deviceNotPaired = "device.not_paired"
            case deviceUnsupported = "device.unsupported_operation"
            case localNetworkDenied = "local_network_denied"
            case audioFailed = "darwin.audio_failed"
        }

        let code: Code
        let message: String
        let exitStatus: Int32
        let underlyingError: (any Error)?

        init(_ code: Code, _ message: String, status: Int32? = nil, underlying: (any Error)? = nil) {
            self.code = code
            self.message = message
            exitStatus = status ?? (code == .invalidArgument ? 2 : 1)
            underlyingError = underlying
        }

        var errorCode: String {
            code.rawValue
        }

        var errorDescription: String? {
            message
        }
    }

    nonisolated extension DarwinExtensionError: OperationFailure {
        var errorCode: String {
            switch self {
            case .missingExtension: "darwin.missing_extension"
            case .missingAppGroup: "darwin.missing_app_group"
            case .inaccessibleAppGroups: "darwin.inaccessible_app_group"
            case .missingWorkerAppGroup: "darwin.missing_worker_app_group"
            case .appGroupMismatch: "darwin.app_group_mismatch"
            case .missingCertificate: "darwin.missing_certificate"
            }
        }
    }

    nonisolated extension DeveloperCertificate.Failure: OperationFailure {
        var errorCode: String {
            switch self {
            case .importFailed: "certificate.import_failed"
            case .certificateReadFailed: "certificate.read_failed"
            case .missingIdentity: "certificate.missing_identity"
            case .teamMismatch: "certificate.team_mismatch"
            case .notYetValid: "certificate.not_yet_valid"
            case .expired: "certificate.expired"
            case .incompatible: "certificate.incompatible"
            case .validationFailed: "certificate.validation_failed"
            }
        }

        var underlyingError: (any Error)? {
            if case let .validationFailed(error) = self {
                return error
            }
            return nil
        }
    }

    nonisolated extension MacCertificateError: OperationFailure {
        var errorCode: String {
            switch self {
            case .certificateNotFound: "certificate.not_found_on_mac"
            case .keychainLocked: "certificate.mac_keychain_locked"
            case .failed: "certificate.mac_import_failed"
            }
        }
    }

    #if os(iOS)
        nonisolated extension SwipDebugError: OperationFailure {
            var errorCode: String {
                switch self {
                case .notInstalled: "swipdebug.not_installed"
                case .notRunning: "swipdebug.not_running"
                case .openFailed: "swipdebug.open_failed"
                case .localNetworkDenied: "local_network_denied"
                case .unverifiable: "swipdebug.unverifiable"
                case .notAuthorized: "swipdebug.not_authorized"
                case .denied: "swipdebug.denied"
                case .canceled: "canceled"
                case .connectionLost: "swipdebug.connection_lost"
                case .serviceNotFound: "swipdebug.service_not_found"
                case .busy: "swipdebug.busy"
                case .notReady: "swipdebug.not_ready"
                case .scriptFailed: "swipdebug.script_failed"
                case .unavailable: "swipdebug.unavailable"
                }
            }
        }
    #endif

    nonisolated struct XcodeProvisioningProfile: Codable, Hashable, Identifiable, Sendable {
        let uuid: String
        let name: String
        let teamID: String?
        let teamName: String?
        let appIDName: String?
        let applicationIdentifier: String?
        let platforms: [String]
        let creationDate: Date?
        let expirationDate: Date?
        let provisionedDevices: [String]
        let provisionsAllDevices: Bool
        let path: String

        var id: String { uuid }

        var isExpired: Bool {
            guard let expirationDate else { return false }
            return expirationDate <= Date()
        }

        private static let relativeDirectories = [
            "Library/Developer/Xcode/UserData/Provisioning Profiles",
            "Library/MobileDevice/Provisioning Profiles",
        ]

        private static let validExtensions: Set<String> = ["mobileprovision", "provisionprofile"]

        static func list(in container: DarwinContainerRuntime, user: String) async throws -> [XcodeProvisioningProfile] {
            try await Trace.span("XcodeProvisioningProfile.list", layer: "xcode") {
                let account = try await container.runtime.account(named: user)
                var results: [XcodeProvisioningProfile] = []
                var seenPaths: Set<String> = []

                for relative in relativeDirectories {
                    let directory = "\(account.home)/\(relative)"
                    let entries: [DarwinDirectoryEntry]
                    do {
                        entries = try await container.runtime.fileSystem.contentsOfDirectory(at: directory)
                    } catch let error as POSIXError where error.code == .ENOENT {
                        continue
                    }
                    for entry in entries where entry.type == .regular {
                        let ext = (entry.name as NSString).pathExtension.lowercased()
                        guard validExtensions.contains(ext) else { continue }
                        let fullPath = "\(directory)/\(entry.name)"
                        guard seenPaths.insert(fullPath).inserted,
                              let data = try? await container.runtime.fileSystem.contents(of: fullPath),
                              let parsed = parse(data: data, path: fullPath, fallbackFilename: entry.name)
                        else { continue }
                        results.append(parsed)
                    }
                }
                return results.sorted {
                    let lhs = $0.name.localizedCaseInsensitiveCompare($1.name)
                    if lhs != .orderedSame { return lhs == .orderedAscending }
                    return $0.uuid < $1.uuid
                }
            }
        }

        static func resolve(
            _ selector: String,
            in profiles: [XcodeProvisioningProfile]
        ) throws -> XcodeProvisioningProfile {
            if let exactPath = profiles.first(where: { $0.path == selector }) {
                return exactPath
            }
            if let exactUUID = profiles.first(where: { $0.uuid.caseInsensitiveCompare(selector) == .orderedSame }) {
                return exactUUID
            }
            let byName = profiles.filter { $0.name.caseInsensitiveCompare(selector) == .orderedSame }
            if byName.count == 1 {
                return byName[0]
            }
            if byName.count > 1 {
                let ids = byName.map(\.uuid).joined(separator: ", ")
                throw DarwinError(.ambiguousProfile, "multiple provisioning profiles named '\(selector)'; specify a UUID: \(ids)")
            }
            let byPrefix = profiles.filter { $0.uuid.lowercased().hasPrefix(selector.lowercased()) }
            guard let match = byPrefix.first else {
                throw DarwinError(.profileNotFound, "no provisioning profile matching: \(selector)")
            }
            guard byPrefix.count == 1 else {
                let ids = byPrefix.map(\.uuid).joined(separator: ", ")
                throw DarwinError(.ambiguousProfile, "ambiguous provisioning profile '\(selector)': \(ids)")
            }
            return match
        }

        private static func parse(data: Data, path: String, fallbackFilename: String) -> XcodeProvisioningProfile? {
            let startMarker = Data("<?xml".utf8)
            let endMarker = Data("</plist>".utf8)
            guard let startRange = data.range(of: startMarker),
                  let endRange = data.range(of: endMarker, in: startRange.lowerBound ..< data.endIndex)
            else {
                return nil
            }
            let xmlSlice = data[startRange.lowerBound ..< endRange.upperBound]
            guard let plist = try? PropertyListSerialization.propertyList(from: Data(xmlSlice), format: nil) as? [String: Any] else {
                return nil
            }
            let fallbackUUID = (fallbackFilename as NSString).deletingPathExtension
            let uuid = (plist["UUID"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackUUID
            let name = (plist["Name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? uuid
            let teamIDs = plist["TeamIdentifier"] as? [String]
            let entitlements = plist["Entitlements"] as? [String: Any]
            let appIdentifier = (entitlements?["application-identifier"] as? String)
                ?? (entitlements?["com.apple.application-identifier"] as? String)
            return XcodeProvisioningProfile(
                uuid: uuid,
                name: name,
                teamID: teamIDs?.first,
                teamName: plist["TeamName"] as? String,
                appIDName: plist["AppIDName"] as? String,
                applicationIdentifier: appIdentifier,
                platforms: plist["Platform"] as? [String] ?? [],
                creationDate: plist["CreationDate"] as? Date,
                expirationDate: plist["ExpirationDate"] as? Date,
                provisionedDevices: plist["ProvisionedDevices"] as? [String] ?? [],
                provisionsAllDevices: (plist["ProvisionsAllDevices"] as? Bool) ?? false,
                path: path
            )
        }
    }
#endif
