#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    nonisolated struct XcodeTeam: Decodable, Hashable, Identifiable {
        enum Kind: String, Decodable {
            case personal, developer, appStoreConnect
        }

        let id: String
        let name: String
        let role: String
        let kind: Kind
    }

    nonisolated struct XcodeCertificateList: Codable, Sendable {
        struct CreationType: Codable, Identifiable, Sendable {
            let id: String
            let name: String
        }

        var items: [XcodeCertificate]
        let creationTypes: [CreationType]
        let warning: String?
    }

    nonisolated struct XcodeCertificate: Codable, Hashable, Identifiable, Sendable {
        /// Raw values of -[IDEManageCertificatesItem state].
        enum Status: Int, Codable, Sendable {
            case valid, missingPrivateKey, revoked, expired, notInKeychain

            var codeName: String {
                switch self {
                case .valid: "valid"
                case .missingPrivateKey: "missing_private_key"
                case .revoked: "revoked"
                case .expired: "expired"
                case .notInKeychain: "not_in_keychain"
                }
            }
        }

        let id: String
        let type: String
        let typeName: String
        let name: String
        let title: String
        let creator: String
        let issued: Date
        let expires: Date
        let status: Status
        let canRevoke: Bool
    }

    nonisolated struct XcodeDeveloperPortal {
        let container: DarwinContainerRuntime
        let user: String
        let account: String

        func teams() async throws -> [XcodeTeam] {
            let teams: [XcodeTeam] = try await run("teams", [])
            return teams.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }

        func certificates(for team: XcodeTeam) async throws -> XcodeCertificateList {
            var list: XcodeCertificateList = try await run("certificates", [team.id])
            list.items.sort { $0.issued > $1.issued }
            return list
        }

        private struct Done: Decodable {}

        func create(_ type: XcodeCertificateList.CreationType, for team: XcodeTeam) async throws {
            let _: Done = try await run("create", [team.id, type.id])
        }

        func revoke(_ certificate: XcodeCertificate, for team: XcodeTeam) async throws {
            let _: Done = try await run("revoke", [team.id, certificate.type, certificate.id])
        }

        func downloadManualProfiles(for team: XcodeTeam) async throws {
            let _: Done = try await run("download", [team.id])
        }

        @concurrent
        private func run<Response: Decodable & Sendable>(_ command: String, _ arguments: [String]) async throws -> Response {
            let runtime = container.runtime
            var operation = "Look up macOS user \(user)"
            do {
                let guest = try await container.account(named: user)
                operation = "getconf DARWIN_USER_TEMP_DIR"
                var environment = try await container.environment(of: guest)
                operation = "xcode-select -p"
                let developer = try await runtime.run("/usr/bin/xcode-select", arguments: ["-p"], as: user, environment: environment)
                environment["DEVELOPER_DIR"] = developer.trimmingCharacters(in: .newlines)

                operation = "Load XcodeAccounts.gz"
                guard let resource = Bundle.main.url(forResource: "XcodeAccounts", withExtension: "gz") else {
                    throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: "XcodeAccounts.gz"])
                }
                let data = try LinuxArchiveReader(decompressing: resource).readToEnd()
                let executable = (environment["TMPDIR"]! as NSString).appendingPathComponent("XcodeAccounts-\(UUID().uuidString)")
                operation = "Write \(executable)"
                try await runtime.fileSystem.writeFile(executable, contents: data, permissions: 0o700)

                let output: String
                do {
                    operation = "XcodeAccounts \(command)"
                    output = try await runtime.run(executable, arguments: [command, account] + arguments, as: user, environment: environment)
                } catch {
                    try? await runtime.fileSystem.removeIfPresent(executable)
                    throw error
                }
                try? await runtime.fileSystem.removeIfPresent(executable)
                operation = "Decode XcodeAccounts \(command) output"
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .secondsSince1970
                return try decoder.decode(Response.self, from: Data(output.utf8))
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw DarwinError(.portalFailed, "\(operation): \(error.diagnosticMessage)", underlying: error)
            }
        }
    }
#endif
