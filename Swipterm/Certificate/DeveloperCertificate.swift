#if DEBUG || SIDELOAD
    import CommonCrypto
    import CryptoKit
    import Foundation
    import Security
    import SwiptermDarwin

    nonisolated struct DeveloperCertificate: Sendable {
        struct Archive: Codable, Sendable {
            let pkcs12: Data
            let password: String
        }

        let signer: DarwinSigner
        let validity: Range<Date>
        let commonName: String
        let teamIdentifier: String
        let sha1Fingerprint: String

        @concurrent
        func isUsable() async -> Bool {
            validity.contains(Date()) && (try? signer.validate()) != nil
        }

        enum Failure: LocalizedError {
            case importFailed(OSStatus)
            case certificateReadFailed(OSStatus)
            case missingIdentity
            case teamMismatch(String)
            case notYetValid
            case expired
            case incompatible
            case validationFailed(any Error)

            var errorDescription: String? {
                switch self {
                case let .importFailed(status):
                    let detail = Self.describe("SecPKCS12Import", status)
                    if status == errSecAuthFailed || status == errSecPkcs12VerifyFailure {
                        return String(localized: "Check the password and make sure the certificate file isn’t damaged.") + "\n" + detail
                    }
                    return detail
                case let .certificateReadFailed(status):
                    return Self.describe("SecIdentityCopyCertificate", status)
                case .missingIdentity:
                    return String(localized: "The file doesn’t contain a developer certificate and its private key.")
                case .notYetValid:
                    return String(localized: "The developer certificate isn’t valid yet.")
                case .expired:
                    return String(localized: "The developer certificate has expired.")
                case .incompatible:
                    return String(localized: "This developer certificate can’t be used with this copy of Swipterm.")
                case let .validationFailed(error):
                    return Failure.incompatible.localizedDescription + "\n" + error.diagnosticMessage
                case let .teamMismatch(teamIdentifier):
                    return String(localized: "The certificate belongs to team \(teamIdentifier), which didn’t sign Swipterm.")
                }
            }

            private static func describe(_ operation: String, _ status: OSStatus) -> String {
                guard status != errSecSuccess else { return "\(operation) returned success without a result (OSStatus 0)" }
                if let message = SecCopyErrorMessageString(status, nil) as String? {
                    return "\(operation): \(message) (OSStatus \(status))"
                }
                return "\(operation): OSStatus \(status)"
            }
        }

        actor Validator {
            private struct CachedSigner {
                weak var signer: DarwinSigner?
            }

            private var signers: [String: CachedSigner] = [:]

            func validate(_ archive: Archive) throws -> DeveloperCertificate {
                var options: [CFString: Any] = [kSecImportExportPassphrase: archive.password]
                if #available(iOS 18, macOS 15, *) {
                    options[kSecImportToMemoryOnly] = true
                }
                var imported: CFArray?
                let status = SecPKCS12Import(archive.pkcs12 as CFData, options as CFDictionary, &imported)
                guard status == errSecSuccess, let items = imported as? [[String: Any]] else {
                    throw Failure.importFailed(status)
                }
                let identities = try items.compactMap(Identity.init)
                guard let first = identities.first else { throw Failure.missingIdentity }
                let candidates = identities.filter { $0.teamIdentifier == AppSigning.teamIdentifier }
                guard !candidates.isEmpty else { throw Failure.teamMismatch(first.teamIdentifier) }

                var failure: (any Error)?
                for fingerprint in AppSigning.requiredCertificateSHA1s {
                    for identity in candidates where identity.fingerprint == fingerprint {
                        do {
                            return try validate(identity, in: archive)
                        } catch {
                            if failure == nil { failure = error }
                        }
                    }
                }
                throw failure ?? Failure.incompatible
            }

            private func validate(_ identity: Identity, in archive: Archive) throws -> DeveloperCertificate {
                let now = Date()
                guard now >= identity.validity.lowerBound else { throw Failure.notYetValid }
                guard now < identity.validity.upperBound else { throw Failure.expired }

                var hash = SHA256()
                hash.update(data: archive.pkcs12)
                hash.update(data: identity.certificateData)
                let name = hash.finalize().map { String(format: "%02x", $0) }.joined()
                let directory = DarwinExtensionBackend.caches.appendingPathComponent("DarwinSignedCache", isDirectory: true)
                let signer: DarwinSigner
                if let cached = signers[name]?.signer {
                    signer = cached
                } else {
                    signer = try DarwinSigner(
                        identity: identity.value,
                        certificateChain: identity.chain,
                        identifier: Bundle.main.bundleIdentifier!,
                        directory: directory.appendingPathComponent(name, isDirectory: true),
                        capacity: 4 << 30
                    )
                }
                do {
                    try signer.validate()
                } catch {
                    throw Failure.validationFailed(error)
                }
                if signers.isEmpty {
                    let fileManager = FileManager.default
                    for item in try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) where item.lastPathComponent != name {
                        try fileManager.removeItem(at: item)
                    }
                }
                signers[name] = CachedSigner(signer: signer)
                return DeveloperCertificate(
                    signer: signer,
                    validity: identity.validity,
                    commonName: identity.commonName,
                    teamIdentifier: identity.teamIdentifier,
                    sha1Fingerprint: identity.fingerprint
                )
            }
        }
    }

    private nonisolated struct Identity {
        private static let organizationalUnit: [UInt8] = [0x55, 0x04, 0x0B]

        let value: SecIdentity
        let chain: [SecCertificate]
        let certificateData: Data
        let commonName: String
        let teamIdentifier: String
        let validity: Range<Date>
        let fingerprint: String

        init?(_ item: [String: Any]) throws {
            guard let identity = item[kSecImportItemIdentity as String] else { return nil }
            value = identity as! SecIdentity
            chain = item[kSecImportItemCertChain as String] as? [SecCertificate] ?? []
            var certificate: SecCertificate?
            let status = SecIdentityCopyCertificate(value, &certificate)
            guard status == errSecSuccess, let certificate else {
                throw DeveloperCertificate.Failure.certificateReadFailed(status)
            }
            commonName = (SecCertificateCopySubjectSummary(certificate) as String?) ?? ""
            certificateData = SecCertificateCopyData(certificate) as Data
            fingerprint = sha1Hex(certificateData)
            var input = DERReader(certificateData)
            guard var outer = input.next(.sequence), var body = outer.next(.sequence) else { return nil }
            _ = body.next(.version)
            guard body.next(.integer) != nil,
                  body.next(.sequence) != nil,
                  body.next(.sequence) != nil,
                  var dates = body.next(.sequence),
                  let start = dates.next(.utcTime).flatMap({ Self.date($0.string) }),
                  let end = dates.next(.utcTime).flatMap({ Self.date($0.string) }),
                  start < end,
                  var subject = body.next(.sequence)
            else {
                return nil
            }
            validity = start ..< end
            while var attributes = subject.next(.set) {
                while var attribute = attributes.next(.sequence) {
                    guard attribute.next(.objectIdentifier)?.bytes.elementsEqual(Self.organizationalUnit) == true,
                          let unit = attribute.next()
                    else {
                        continue
                    }
                    teamIdentifier = unit.string
                    return
                }
            }
            return nil
        }

        private static func date(_ string: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyMMddHHmmss'Z'"
            return formatter.date(from: string)
        }
    }

    nonisolated func sha1Hex(_ bytes: some ContiguousBytes) -> String {
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        bytes.withUnsafeBytes { buffer in
            _ = CC_SHA1(buffer.baseAddress, CC_LONG(buffer.count), &digest)
        }
        return digest.map { String(format: "%02X", $0) }.joined()
    }
#endif
