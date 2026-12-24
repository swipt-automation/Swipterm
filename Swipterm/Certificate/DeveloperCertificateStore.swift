#if DEBUG || SIDELOAD
    import Foundation
    import os
    import Perception
    import Security
    import UIKit

    @Perceptible
    final class DeveloperCertificateStore {
        nonisolated enum Status {
            case notConfigured
            case valid
            case expired
            case teamMismatch
        }

        private nonisolated static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Swipterm", category: "certificate")
        private nonisolated(unsafe) static let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: "io.nekohasekai.swipterm.developer-certificate",
        ]
        private static let callbackScheme = "swipterm"
        private static let callbackHost = "certificate"
        private static let sideStoreURL: URL = {
            var components = URLComponents()
            components.scheme = "sidestore"
            components.host = "certificate"
            components.queryItems = [URLQueryItem(
                name: "callback_template",
                value: "\(callbackScheme)://\(callbackHost)?cert=$(BASE64_CERT)&password=$(PASSWORD)"
            )]
            return components.url!
        }()

        private(set) var certificate = DeveloperCertificateStore.load()
        var importFailure: String?

        var status: Status {
            Self.status(of: certificate)
        }

        var canImportFromSideStore: Bool {
            UIApplication.shared.canOpenURL(Self.sideStoreURL)
        }

        func importFromSideStore() {
            UIApplication.shared.open(Self.sideStoreURL)
        }

        func handleCallback(_ url: URL) {
            guard url.scheme == Self.callbackScheme, url.host == Self.callbackHost,
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let encoded = items.first(where: { $0.name == "cert" })?.value,
                  let pkcs12 = Data(base64Encoded: encoded),
                  let password = items.first(where: { $0.name == "password" })?.value
            else {
                return
            }
            importCertificate(pkcs12, password: password)
        }

        func importCertificate(_ pkcs12: Data, password: String) {
            do {
                try saveImportedCertificate(pkcs12, password: password)
            } catch {
                importFailure = error.localizedDescription
            }
        }

        func saveImportedCertificate(_ pkcs12: Data, password: String) throws {
            let certificate = try DeveloperCertificate(
                pkcs12: pkcs12,
                password: password,
                teamIdentifier: AppSigning.teamIdentifier
            )
            try Self.save(certificate)
            self.certificate = certificate
        }

        func delete() throws {
            let status = SecItemDelete(Self.query as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                throw DeveloperCertificate.Failure.security(status)
            }
            certificate = nil
        }

        nonisolated static func status(of certificate: DeveloperCertificate?) -> Status {
            guard let certificate else {
                return .notConfigured
            }
            if certificate.teamIdentifier != AppSigning.teamIdentifier {
                return .teamMismatch
            }
            return certificate.expirationDate > Date() ? .valid : .expired
        }

        nonisolated static func load() -> DeveloperCertificate? {
            var query = query
            query[kSecReturnData] = true
            var item: CFTypeRef?
            let status = SecItemCopyMatching(query as CFDictionary, &item)
            guard status == errSecSuccess else {
                if status != errSecItemNotFound {
                    logger.error("Couldn’t read the developer certificate: \(status)")
                }
                return nil
            }
            do {
                return try PropertyListDecoder().decode(DeveloperCertificate.self, from: item as! Data)
            } catch {
                logger.error("Couldn’t decode the developer certificate: \(error, privacy: .public)")
                return nil
            }
        }

        private static func save(_ certificate: DeveloperCertificate) throws {
            let attributes: [CFString: Any] = try [
                kSecValueData: PropertyListEncoder().encode(certificate),
                kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
            ]
            var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(query.merging(attributes) { $1 } as CFDictionary, nil)
            }
            guard status == errSecSuccess else {
                throw DeveloperCertificate.Failure.security(status)
            }
        }
    }
#endif
