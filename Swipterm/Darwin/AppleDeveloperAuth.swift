#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    #if os(iOS)
        import AuthenticationServices
    #endif

    enum AppleDeveloperAuth: Sendable {
        struct SignInRequired: Error {}

        case saved
        case passkey
        case password(any AppleDeveloperPrompt)

        /// AuthenticationServicesAgent lets processes with this entitlement use the passkeys of every website.
        nonisolated static let supportsPasskeys: Bool = {
            #if os(iOS)
                guard #available(iOS 17, *) else { return false }
                return AppEntitlements.value(for: "com.apple.developer.web-browser.public-key-credential") as? Bool == true
            #else
                return false
            #endif
        }()

        private static let downloadURL = URL(string: "https://developer.apple.com/services-account/download")!

        #if os(iOS)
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
        #endif

        private struct ReauthenticationRequired: LocalizedError {
            let errorDescription: String?
        }

        func authorizeDownload(of archive: URL, in runtime: DarwinRuntime, as user: String) async throws -> URLRequest {
            let configuration = URLSessionConfiguration.ephemeral
            let cookies = configuration.httpCookieStorage!
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            let saved = try await runtime.xcodeDownloadSession(as: user)
            var reusedSession = false
            var restoreFailure: String?
            if let saved {
                do {
                    try Self.restoreCookies(from: saved, to: cookies)
                } catch {
                    restoreFailure = error.diagnosticMessage
                }
                if restoreFailure == nil, cookies.cookies?.isEmpty == false {
                    do {
                        try await Self.requestDownload(of: archive, in: session)
                        reusedSession = true
                    } catch is ReauthenticationRequired {
                        cookies.removeCookies(since: .distantPast)
                    }
                }
            }

            do {
                if !reusedSession {
                    try Task.checkCancellation()
                    if saved != nil { try await runtime.setXcodeDownloadSession(nil, as: user) }
                    switch self {
                    case .saved:
                        throw SignInRequired()
                    case .passkey:
                        #if os(iOS)
                            guard #available(iOS 17, *) else { preconditionFailure() }
                            var login = AppleDeveloperSignIn(session: session)
                            try await Self.signInWithPasskey(using: &login)
                        #else
                            preconditionFailure()
                        #endif
                    case let .password(prompt):
                        var login = AppleDeveloperSignIn(session: session)
                        try await login.signIn(using: prompt)
                    }
                    try await Self.requestDownload(of: archive, in: session)
                }

                let renewed = try Self.encodeCookies(in: cookies)
                if !reusedSession || renewed != saved {
                    try await runtime.setXcodeDownloadSession(renewed, as: user)
                }
            } catch {
                guard let restoreFailure, !(error is CancellationError), !(error is SignInRequired) else { throw error }
                throw DarwinError(.appleAuthFailed, "\(restoreFailure)\n\(error.diagnosticMessage)", underlying: error)
            }
            var request = URLRequest(url: archive)
            request.allHTTPHeaderFields = HTTPCookie.requestHeaderFields(with: cookies.cookies(for: archive) ?? [])
            return request
        }

        private static func requestDownload(of archive: URL, in session: URLSession) async throws {
            var components = URLComponents(url: downloadURL, resolvingAgainstBaseURL: false)!
            components.queryItems = [URLQueryItem(name: "path", value: archive.path)]
            guard let host = archive.host else {
                throw DarwinError(.appleAuthFailed, "Xcode download URL has no host")
            }
            let redirect = ArchiveRedirect(host: host)
            let response = try await AppleServiceResponse(
                for: URLRequest(url: components.url!), in: session,
                operation: "Xcode download authorization for \(archive.lastPathComponent)", delegate: redirect
            )
            if redirect.isReached { return }
            let http = response.http
            let success = (200 ..< 300).contains(http.statusCode)
            let failure = response.failure(success ? "Expected a redirect to \(host)" : nil)
            if http.statusCode == 401 || (http.url?.host == AppleDeveloperSignIn.serviceURL.host && (http.statusCode == 403 || success)) {
                throw ReauthenticationRequired(errorDescription: failure.message)
            }
            throw failure
        }

        /// HTTPCookieStorage only persists cookies with an expiration date, which that of the session doesn’t have.
        private static func encodeCookies(in storage: HTTPCookieStorage) throws -> Data {
            let cookies = (storage.cookies ?? []).compactMap(\.properties).map { properties in
                Dictionary(uniqueKeysWithValues: properties.map { ($0.rawValue, $1) })
            }
            do {
                return try PropertyListSerialization.data(fromPropertyList: cookies, format: .binary, options: 0)
            } catch {
                throw (error as NSError).appleServiceFailure("Encoding the Xcode download session")
            }
        }

        private static func restoreCookies(from data: Data, to storage: HTTPCookieStorage) throws {
            let plist: Any
            do {
                plist = try PropertyListSerialization.propertyList(from: data, format: nil)
            } catch {
                throw (error as NSError).appleServiceFailure("Decoding the saved Xcode download session")
            }
            guard let entries = plist as? [[String: Any]], !entries.isEmpty else {
                throw DarwinError(.appleAuthFailed, "Invalid saved Xcode download session: expected a nonempty array of cookie dictionaries")
            }
            let cookies = try entries.enumerated().map { index, properties in
                let attributes = Dictionary(uniqueKeysWithValues: properties.map { (HTTPCookiePropertyKey($0), $1) })
                guard let cookie = HTTPCookie(properties: attributes) else {
                    throw DarwinError(.appleAuthFailed, "Invalid cookie at index \(index) in the saved Xcode download session")
                }
                return cookie
            }
            for cookie in cookies { storage.setCookie(cookie) }
        }

        #if os(iOS)
            @available(iOS 17, *)
            private static func signInWithPasskey(using login: inout AppleDeveloperSignIn) async throws {
                let response = try await login.request("POST", "/verify/device/key/challenge", body: ["passkeyAutofill": false])
                let challenge = try response.decode(ChallengeResponse.self).fsaChallenge
                guard let bytes = Data(base64Encoded: challenge.challenge.base64Padded), !bytes.isEmpty else {
                    throw response.failure("Invalid Base64 in fsaChallenge.challenge")
                }
                guard let anchor = try HostModalPresenter.topViewController().viewIfLoaded?.window else {
                    throw DarwinError(.appleAuthFailed, "Apple Developer passkey authorization: no active window")
                }
                let assertion = try await PasskeyAuthorization(anchor: anchor).assertion(
                    challenge: bytes,
                    origin: AppleDeveloperSignIn.origin,
                    relyingParty: challenge.rpId
                )
                _ = try await login.request(
                    "POST", "/verify/device/key?isRememberMeEnabled=true",
                    body: AssertionRequest(
                        challenge: challenge.challenge,
                        clientData: assertion.rawClientDataJSON.base64EncodedString(),
                        signatureData: assertion.signature.base64EncodedString(),
                        authenticatorData: assertion.rawAuthenticatorData.base64EncodedString(),
                        userHandle: assertion.userID.base64EncodedString().base64Unpadded,
                        credentialID: assertion.credentialID.base64EncodedString().base64Unpadded,
                        rpId: challenge.rpId,
                        requestId: challenge.requestId,
                        extensionData: extensionData(of: assertion)
                    )
                )
            }

            /// The sign-in page of Apple removes these secrets, which are for the browser, from the blob of the passkey before it
            /// sends the rest.
            @available(iOS 17, *)
            private static func extensionData(of assertion: ASAuthorizationPlatformPublicKeyCredentialAssertion) throws -> String? {
                guard case let .read(blob?) = assertion.largeBlob?.result,
                      let content = Data(base64Encoded: blob)
                else { return nil }
                do {
                    guard var values = try JSONSerialization.jsonObject(with: content) as? [String: Any] else { return nil }
                    for secret in ["sharingkey", "pairingkey", "mid"] {
                        values["com.apple.gs.passkey.\(secret)"] = nil
                    }
                    return try JSONSerialization.data(withJSONObject: values).base64EncodedString()
                } catch {
                    throw (error as NSError).appleServiceFailure("Apple Developer passkey extension data")
                }
            }
        #endif
    }

    #if os(iOS)
        private nonisolated extension String {
            var base64Padded: String {
                padding(toLength: (count + 3) / 4 * 4, withPad: "=", startingAt: 0)
            }

            var base64Unpadded: String {
                trimmingCharacters(in: CharacterSet(charactersIn: "="))
            }
        }
    #endif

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

    #if os(iOS)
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
                if (error as? ASAuthorizationError)?.code == .canceled {
                    continuation?.resume(throwing: CancellationError())
                } else {
                    continuation?.resume(throwing: (error as NSError).appleServiceFailure("Apple Developer passkey authorization"))
                }
                continuation = nil
            }
        }
    #endif
#endif
