#if DEBUG || SIDELOAD
    import CommonCrypto
    import Foundation
    import Security

    nonisolated struct DeveloperCertificate: Codable {
        enum Failure: LocalizedError {
            case incorrectPassword
            case missingIdentity
            case teamMismatch(String)
            case security(OSStatus)

            var errorDescription: String? {
                switch self {
                case .incorrectPassword:
                    String(localized: "The password is incorrect.")
                case .missingIdentity:
                    String(localized: "The file doesn’t contain a developer certificate and its private key.")
                case let .teamMismatch(teamIdentifier):
                    String(localized: "The certificate belongs to team \(teamIdentifier), which didn’t sign Swipterm.")
                case let .security(status):
                    SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
                }
            }
        }

        let pkcs12: Data
        let password: String
        let name: String
        let teamIdentifier: String
        let expirationDate: Date

        init(
            pkcs12: Data,
            password: String,
            teamIdentifier: String?,
            preferredSHA1Fingerprints: [String] = AppSigning.requiredCertificateSHA1s
        ) throws {
            var options: [CFString: Any] = [kSecImportExportPassphrase: password]
            if #available(iOS 18, *) {
                options[kSecImportToMemoryOnly] = true
            }
            var imported: CFArray?
            let status = SecPKCS12Import(pkcs12 as CFData, options as CFDictionary, &imported)
            switch status {
            case errSecSuccess:
                break
            case errSecAuthFailed, errSecPkcs12VerifyFailure:
                throw Failure.incorrectPassword
            default:
                throw Failure.security(status)
            }
            let leaves = (imported as? [[String: Any]] ?? []).compactMap { item -> Leaf? in
                guard let identity = item[kSecImportItemIdentity as String] else { return nil }
                var certificate: SecCertificate?
                guard SecIdentityCopyCertificate(identity as! SecIdentity, &certificate) == errSecSuccess else { return nil }
                return Leaf(certificate!)
            }
            guard let first = leaves.first else {
                throw Failure.missingIdentity
            }
            let teamLeaves = leaves.filter { $0.teamIdentifier == teamIdentifier }
            let preferred = preferredSHA1Fingerprints.lazy
                .compactMap { fingerprint in teamLeaves.first { $0.sha1 == fingerprint } }
                .first
            guard let leaf = preferred ?? teamLeaves.first else {
                throw Failure.teamMismatch(first.teamIdentifier)
            }
            self.pkcs12 = pkcs12
            self.password = password
            name = leaf.name
            self.teamIdentifier = leaf.teamIdentifier
            expirationDate = leaf.expirationDate
        }
    }

    private nonisolated struct Leaf {
        private static let organizationalUnit: [UInt8] = [0x55, 0x04, 0x0B]

        let name: String
        let teamIdentifier: String
        let expirationDate: Date
        let sha1: String

        init?(_ certificate: SecCertificate) {
            let data = SecCertificateCopyData(certificate) as Data
            var input = DERReader(data)
            guard let name = SecCertificateCopySubjectSummary(certificate) as String?,
                  var outer = input.next(.sequence),
                  var body = outer.next(.sequence)
            else {
                return nil
            }
            _ = body.next(.version)
            guard body.next(.integer) != nil,
                  body.next(.sequence) != nil,
                  body.next(.sequence) != nil,
                  var validity = body.next(.sequence),
                  validity.next(.utcTime) != nil,
                  let expiration = validity.next(.utcTime),
                  let expirationDate = Self.date(expiration.string),
                  var subject = body.next(.sequence)
            else {
                return nil
            }
            while var attributes = subject.next(.set) {
                while var attribute = attributes.next(.sequence) {
                    guard attribute.next(.objectIdentifier)?.bytes.elementsEqual(Self.organizationalUnit) == true,
                          let value = attribute.next()
                    else {
                        continue
                    }
                    self.name = name
                    teamIdentifier = value.string
                    self.expirationDate = expirationDate
                    sha1 = sha1Hex(data)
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

    nonisolated struct DERReader {
        enum Tag: UInt8 {
            case integer = 0x02
            case objectIdentifier = 0x06
            case utcTime = 0x17
            case sequence = 0x30
            case set = 0x31
            case version = 0xA0
        }

        struct Element {
            let tag: UInt8
            let encoding: ArraySlice<UInt8>
            let content: DERReader
        }

        private(set) var bytes: ArraySlice<UInt8>

        var string: String {
            String(decoding: bytes, as: UTF8.self)
        }

        init(_ data: Data) {
            bytes = [UInt8](data)[...]
        }

        private init(bytes: ArraySlice<UInt8>) {
            self.bytes = bytes
        }

        mutating func next(_ tag: Tag) -> DERReader? {
            bytes.first == tag.rawValue ? next() : nil
        }

        mutating func next() -> DERReader? {
            nextElement()?.content
        }

        mutating func nextElement(_ tag: Tag) -> Element? {
            bytes.first == tag.rawValue ? nextElement() : nil
        }

        mutating func nextElement() -> Element? {
            let start = bytes
            guard let tag = bytes.first else { return nil }
            var remaining = bytes.dropFirst()
            guard var length = remaining.popFirst().map(Int.init) else { return nil }
            if length >= 0x80 {
                let count = length & 0x7F
                guard count > 0, count <= 4, remaining.count >= count else { return nil }
                length = remaining.prefix(count).reduce(0) { $0 << 8 | Int($1) }
                remaining = remaining.dropFirst(count)
            }
            guard remaining.count >= length else { return nil }
            let content = remaining.prefix(length)
            bytes = remaining.dropFirst(length)
            return Element(tag: tag, encoding: start[start.startIndex ..< bytes.startIndex], content: DERReader(bytes: content))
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
