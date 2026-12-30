#if DEBUG || SIDELOAD
    import Foundation
    import os
    import Perception
    import SwiptermDarwin
    import UIKit

    nonisolated struct DeveloperCertificateStatus: Codable, Equatable, Sendable {
        let isConfigured: Bool
        let hasStoredCertificate: Bool
        let commonName: String?
        let teamIdentifier: String?
        let requiredTeamIdentifier: String?
        let sha1Fingerprint: String?
        let notBefore: Date?
        let notAfter: Date?
        let canImportFromSideStore: Bool
        let lastError: String?
    }

    @Perceptible
    final class DeveloperCertificateStore {
        static let shared = DeveloperCertificateStore()

        private nonisolated static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
            category: "certificate"
        )
        private static let preferenceKey = "developerCertificate"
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

        @PerceptionIgnored private let validator = DeveloperCertificate.Validator()
        @PerceptionIgnored private var expiration: Task<Void, Never>?
        private var certificate: DeveloperCertificate? {
            didSet {
                expiration?.cancel()
                guard let date = certificate?.validity.upperBound else { return }
                expiration = Task {
                    try? await Task.sleep(seconds: max(0, date.timeIntervalSinceNow))
                    guard !Task.isCancelled else { return }
                    await refresh()
                }
            }
        }

        private(set) var hasStoredCertificate = false
        private(set) var revision = 0
        private(set) var loadError: (any Error)?
        private(set) var callbackFailure: (any Error)?

        private init() {}

        var isConfigured: Bool {
            certificate?.validity.contains(Date()) == true
        }

        func clearCallbackFailure() {
            callbackFailure = nil
        }

        func statusSnapshot() async -> DeveloperCertificateStatus {
            await refresh()
            let current = isConfigured ? certificate : nil
            return DeveloperCertificateStatus(
                isConfigured: current != nil,
                hasStoredCertificate: hasStoredCertificate,
                commonName: current?.commonName.isEmpty == false ? current?.commonName : nil,
                teamIdentifier: current?.teamIdentifier,
                requiredTeamIdentifier: AppSigning.teamIdentifier,
                sha1Fingerprint: current?.sha1Fingerprint,
                notBefore: current?.validity.lowerBound,
                notAfter: current?.validity.upperBound,
                canImportFromSideStore: canImportFromSideStore,
                lastError: loadError?.diagnosticMessage
            )
        }

        func refresh() async {
            let revision = revision
            if let certificate, await certificate.isUsable() { return }
            guard revision == self.revision else { return }
            let archive: DeveloperCertificate.Archive?
            do {
                archive = try AppDatabase.preferences.read(DeveloperCertificate.Archive.self, for: Self.preferenceKey)
                loadError = nil
            } catch {
                certificate = nil
                hasStoredCertificate = true
                loadError = error
                Self.logger.error("read developer certificate preference: \(error.diagnosticMessage, privacy: .public)")
                return
            }
            hasStoredCertificate = archive != nil
            guard let archive else {
                certificate = nil
                return
            }
            do {
                let result = try await validator.validate(archive)
                if revision == self.revision {
                    certificate = result
                    loadError = nil
                }
            } catch {
                if revision == self.revision {
                    certificate = nil
                    loadError = error
                }
            }
        }

        func requireSigner() async throws -> DarwinSigner {
            await refresh()
            if let loadError, certificate == nil, hasStoredCertificate {
                throw loadError
            }
            guard let certificate, isConfigured else { throw DarwinExtensionError.missingCertificate }
            return certificate.signer
        }

        var canImportFromSideStore: Bool {
            UIApplication.shared.canOpenURL(Self.sideStoreURL)
        }

        func openSideStore() async throws {
            try await Trace.span("DeveloperCertificateStore.openSideStore", layer: "certificate") {
                guard await UIApplication.shared.open(Self.sideStoreURL) else {
                    throw OperationError(.executionFailed, String(localized: "iOS couldn’t open SideStore."))
                }
            }
        }

        func handleCallback(_ url: URL) {
            guard url.scheme == Self.callbackScheme, url.host == Self.callbackHost else { return }
            guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let encoded = items.first(where: { $0.name == "cert" })?.value, !encoded.isEmpty
            else {
                callbackFailure = OperationError(.invalidArgument, "SideStore certificate callback: missing cert parameter")
                return
            }
            guard let pkcs12 = Data(base64Encoded: encoded) else {
                callbackFailure = OperationError(.invalidArgument, "SideStore certificate callback: invalid Base64 in cert parameter")
                return
            }
            guard let password = items.first(where: { $0.name == "password" })?.value else {
                callbackFailure = OperationError(.invalidArgument, "SideStore certificate callback: missing password parameter")
                return
            }
            Task {
                do {
                    try await saveImportedCertificate(pkcs12, password: password)
                } catch is CancellationError {
                    return
                } catch {
                    callbackFailure = error
                }
            }
        }

        func saveImportedCertificate(_ pkcs12: Data, password: String) async throws {
            try await Trace.span("DeveloperCertificateStore.saveImportedCertificate", layer: "certificate") {
                let revision = revision
                let archive = DeveloperCertificate.Archive(pkcs12: pkcs12, password: password)
                let validated = try await validator.validate(archive)
                try Task.checkCancellation()
                guard revision == self.revision else { throw CancellationError() }
                try AppDatabase.preferences.update(archive, for: Self.preferenceKey)
                self.revision += 1
                certificate = validated
                hasStoredCertificate = true
                loadError = nil
                callbackFailure = nil
                Trace.target("certificate", id: validated.sha1Fingerprint, name: validated.commonName)
            }
        }

        func clear() throws {
            try Trace.spanSync("DeveloperCertificateStore.clear", layer: "certificate") {
                try AppDatabase.preferences.update(nil as DeveloperCertificate.Archive?, for: Self.preferenceKey)
                expiration?.cancel()
                expiration = nil
                revision += 1
                certificate = nil
                hasStoredCertificate = false
                loadError = nil
                callbackFailure = nil
            }
        }
    }
#endif
