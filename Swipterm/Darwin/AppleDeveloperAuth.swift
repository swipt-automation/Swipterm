#if DEBUG || SIDELOAD
    import AuthenticationServices
    import Foundation
    import SwiptermDarwin

    enum AppleDeveloperAuth {
        /// AuthenticationServicesAgent lets processes with this entitlement use the passkeys of every website.
        nonisolated static let isAvailable: Bool = {
            guard #available(iOS 17, *) else { return false }
            return AppEntitlements.value(for: "com.apple.developer.web-browser.public-key-credential") as? Bool == true
        }()

        private static let origin = "https://idmsa.apple.com"
        private static let serviceURL = URL(string: "\(origin)/appleauth/auth/verify/device/")!
        private static let downloadURL = URL(string: "https://developer.apple.com/services-account/download")!
        /// Identifies developer.apple.com to the sign-in service.
        private static let widgetKey = "92f19b477c5c9be6ab17f3ec2b1b2b7db4d00a9a8c973e3d6c90dac08b91de71"
        private static let sessionHeaders = ["scnt", "X-Apple-ID-Session-Id"]

        private struct ChallengeResponse: Decodable {
            struct Challenge: Decodable {
                let challenge: String
                let requestId: String
                let rpId: String
            }

            let fsaChallenge: Challenge
        }

        private struct AssertionRequest: Encodable {
            let challenge: String
            let clientData: String
            let signatureData: String
            let authenticatorData: String
            let userHandle: String
            let credentialID: String
            let rpId: String
            let requestId: String
            let extensionData: String?
            let rememberMe = true
            let passkeyAutofill = false
        }

        private enum Failure: LocalizedError {
            case ineligibleAccount

            var errorDescription: String? {
                switch self {
                case .ineligibleAccount:
                    String(localized: "This Apple Account can’t download Xcode. Check it at developer.apple.com/account.")
                }
            }
        }

        private struct ErrorResponse: Decodable {
            struct ServiceError: Decodable, LocalizedError {
                let message: String

                var errorDescription: String? {
                    message
                }
            }

            let serviceErrors: [ServiceError]
        }

        @available(iOS 17, *)
        static func authorizeDownload(of archive: URL, in runtime: DarwinRuntime, as user: String) async throws -> URLRequest {
            let configuration = URLSessionConfiguration.ephemeral
            let cookies = configuration.httpCookieStorage!
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            let saved = try await runtime.xcodeDownloadSession(as: user)
            var authorized = false
            if let saved {
                restoreCookies(from: saved, to: cookies)
                authorized = try await requestDownload(of: archive, in: session)
                if !authorized {
                    try await runtime.setXcodeDownloadSession(nil, as: user)
                    cookies.removeCookies(since: .distantPast)
                }
            }
            if !authorized {
                try Task.checkCancellation()
                try await signIn(in: session)
                guard try await requestDownload(of: archive, in: session) else {
                    throw Failure.ineligibleAccount
                }
            }

            let renewed = try encodeCookies(in: cookies)
            if renewed != saved {
                try await runtime.setXcodeDownloadSession(renewed, as: user)
            }
            var request = URLRequest(url: archive)
            request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies.cookies(for: archive) ?? [])
            return request
        }

        private static func requestDownload(of archive: URL, in session: URLSession) async throws -> Bool {
            var components = URLComponents(url: downloadURL, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "path", value: archive.path)]
            let redirect = ArchiveRedirect(host: archive.host!)
            let (_, response) = try await session.data(for: URLRequest(url: components.url!), delegate: redirect)
            if redirect.isReached { return true }
            let http = response as! HTTPURLResponse
            if http.statusCode == 401 { return false }
            if http.url?.host == serviceURL.host, http.statusCode == 403 || (200 ..< 300).contains(http.statusCode) { return false }
            try http.requireSuccess()
            throw URLError(.badServerResponse)
        }

        /// HTTPCookieStorage only persists cookies with an expiration date, which that of the session doesn’t have.
        private static func encodeCookies(in storage: HTTPCookieStorage) throws -> Data {
            let cookies = (storage.cookies ?? []).compactMap(\.properties).map { properties in
                Dictionary(uniqueKeysWithValues: properties.map { ($0.rawValue, $1) })
            }
            return try PropertyListSerialization.data(fromPropertyList: cookies, format: .binary, options: 0)
        }

        private static func restoreCookies(from data: Data, to storage: HTTPCookieStorage) {
            guard let cookies = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [[String: Any]] else { return }
            for properties in cookies {
                let attributes = Dictionary(uniqueKeysWithValues: properties.map { (HTTPCookiePropertyKey($0), $1) })
                if let cookie = HTTPCookie(properties: attributes) {
                    storage.setCookie(cookie)
                }
            }
        }

        @available(iOS 17, *)
        private static func signIn(in session: URLSession) async throws {
            let (data, response) = try await post(["passkeyAutofill": false], to: "key/challenge", headers: [:], in: session)
            let challenge = try JSONDecoder().decode(ChallengeResponse.self, from: data).fsaChallenge
            let assertion = try await PasskeyAuthorization(anchor: HostModalPresenter.topViewController().view.window!).assertion(
                challenge: Data(base64Encoded: challenge.challenge.base64Padded)!,
                origin: origin,
                relyingParty: challenge.rpId
            )
            _ = try await post(
                AssertionRequest(
                    challenge: challenge.challenge,
                    clientData: assertion.rawClientDataJSON.base64EncodedString(),
                    signatureData: assertion.signature.base64EncodedString(),
                    authenticatorData: assertion.rawAuthenticatorData.base64EncodedString(),
                    userHandle: assertion.userID.base64EncodedString().base64Unpadded,
                    credentialID: assertion.credentialID.base64EncodedString().base64Unpadded,
                    rpId: challenge.rpId,
                    requestId: challenge.requestId,
                    extensionData: extensionData(of: assertion)
                ),
                to: "key?isRememberMeEnabled=true",
                headers: Dictionary(uniqueKeysWithValues: sessionHeaders.compactMap { name in
                    response.value(forHTTPHeaderField: name).map { (name, $0) }
                }),
                in: session
            )
        }

        private static func post(
            _ body: some Encodable,
            to path: String,
            headers: [String: String],
            in session: URLSession
        ) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: path, relativeTo: serviceURL)!)
            request.httpMethod = "POST"
            request.httpBody = try JSONEncoder().encode(body)
            request.allHTTPHeaderFields = headers
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            request.setValue(widgetKey, forHTTPHeaderField: "X-Apple-Widget-Key")
            request.setValue(origin, forHTTPHeaderField: "Origin")
            let (data, response) = try await session.data(for: request)
            let httpResponse = response as! HTTPURLResponse
            if !(200 ..< 300).contains(httpResponse.statusCode),
               let error = try? JSONDecoder().decode(ErrorResponse.self, from: data).serviceErrors.first
            {
                throw error
            }
            try httpResponse.requireSuccess()
            return (data, httpResponse)
        }

        /// The sign-in page of Apple removes these secrets, which are for the browser, from the blob of the passkey before it
        /// sends the rest.
        @available(iOS 17, *)
        private static func extensionData(of assertion: ASAuthorizationPlatformPublicKeyCredentialAssertion) throws -> String? {
            guard case let .read(blob?) = assertion.largeBlob?.result,
                  let content = Data(base64Encoded: blob),
                  var values = try JSONSerialization.jsonObject(with: content) as? [String: Any]
            else { return nil }
            for secret in ["sharingkey", "pairingkey", "mid"] {
                values["com.apple.gs.passkey.\(secret)"] = nil
            }
            return try JSONSerialization.data(withJSONObject: values).base64EncodedString()
        }
    }

    private nonisolated extension String {
        var base64Padded: String {
            padding(toLength: (count + 3) / 4 * 4, withPad: "=", startingAt: 0)
        }

        var base64Unpadded: String {
            trimmingCharacters(in: CharacterSet(charactersIn: "="))
        }
    }

    /// Stops at the redirect to the archive, which carries the cookie that authorizes the download.
    private final nonisolated class ArchiveRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        private let host: String
        private(set) var isReached = false

        init(host: String) {
            self.host = host
        }

        func urlSession(
            _: URLSession,
            task _: URLSessionTask,
            willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            isReached = request.url?.host == host
            completionHandler(isReached ? nil : request)
        }
    }

    @available(iOS 17, *)
    private final class PasskeyAuthorization: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {
        private let anchor: ASPresentationAnchor
        private var controller: ASAuthorizationController?
        private var continuation: CheckedContinuation<ASAuthorizationPlatformPublicKeyCredentialAssertion, any Error>?

        init(anchor: ASPresentationAnchor) {
            self.anchor = anchor
        }

        func assertion(
            challenge: Data,
            origin: String,
            relyingParty: String
        ) async throws -> ASAuthorizationPlatformPublicKeyCredentialAssertion {
            let request = Self.request(challenge: challenge, origin: origin, relyingParty: relyingParty)
            request.largeBlob = .read
            let controller = ASAuthorizationController(authorizationRequests: [request])
            controller.delegate = self
            controller.presentationContextProvider = self
            self.controller = controller
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.continuation = continuation
                    controller.performRequests()
                }
            } onCancel: {
                Task { @MainActor in
                    self.controller?.cancel()
                }
            }
        }

        /// iOS 17 has the API to state the origin of a request since its first version, but only makes it public in 17.4.
        private static func request(
            challenge: Data,
            origin: String,
            relyingParty: String
        ) -> ASAuthorizationPlatformPublicKeyCredentialAssertionRequest {
            let clientData = (NSClassFromString("ASPublicKeyCredentialClientData") as! NSObject.Type)
                .perform(NSSelectorFromString("alloc"))!.takeUnretainedValue()
                .perform(NSSelectorFromString("initWithChallenge:origin:"), with: challenge, with: origin)!.takeRetainedValue()
            return ASAuthorizationPlatformPublicKeyCredentialProvider(relyingPartyIdentifier: relyingParty)
                .perform(NSSelectorFromString("createCredentialAssertionRequestWithClientData:"), with: clientData)!
                .takeUnretainedValue() as! ASAuthorizationPlatformPublicKeyCredentialAssertionRequest
        }

        func presentationAnchor(for _: ASAuthorizationController) -> ASPresentationAnchor {
            anchor
        }

        func authorizationController(controller _: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
            continuation?.resume(returning: authorization.credential as! ASAuthorizationPlatformPublicKeyCredentialAssertion)
            continuation = nil
        }

        func authorizationController(controller _: ASAuthorizationController, didCompleteWithError error: any Error) {
            continuation?.resume(throwing: (error as? ASAuthorizationError)?.code == .canceled ? CancellationError() : error)
            continuation = nil
        }
    }
#endif
