#if DEBUG || SIDELOAD
    import CoreFoundation
    import CryptoKit
    import Darwin
    import Foundation
    import SwiptermDarwin

    @objc private nonisolated protocol AnisetteDataObject {
        @objc(machineID)
        func machineID() -> String?

        @objc(oneTimePassword)
        func oneTimePassword() -> String?

        @objc(routingInfo)
        func routingInfo() -> UInt64
    }

    @objc private nonisolated protocol AnisetteProvisioningControllerObject {
        @objc(fetchAnisetteDataAndProvisionIfNecessary:withCompletion:)
        func fetchAnisetteData(
            provisionIfNecessary: Bool,
            completion: @escaping (NSObject?, NSError?) -> Void
        )

        @objc(syncWithSIMData:completion:)
        func sync(
            simData: NSData,
            completion: @escaping (Bool, NSError?) -> Void
        )

        @objc(eraseWithCompletion:)
        func erase(completion: @escaping (Bool, NSError?) -> Void)

        @objc(provisionWithCompletion:)
        func provision(completion: @escaping (Bool, NSError?) -> Void)
    }

    @objc private nonisolated protocol AuthKitDeviceClass {
        @objc(currentDevice)
        func currentDevice() -> NSObject?
    }

    @objc private nonisolated protocol AuthKitDeviceObject {
        @objc(uniqueDeviceIdentifier)
        func uniqueDeviceIdentifier() -> String?

        @objc(serverFriendlyDescription)
        func serverFriendlyDescription() -> String?
    }

    @objc private nonisolated protocol AuthKitURLBagClass {
        @objc(sharedBag)
        func sharedBag() -> NSObject?

        @objc(bagForAltDSID:)
        func bag(forAltDSID altDSID: String) -> NSObject?
    }

    @objc private nonisolated protocol AuthKitURLBagObject {
        @objc(basicAuthURL)
        func basicAuthURL() -> NSURL?

        @objc(forceUpdateBagWithUrlSwitchData:completion:)
        func forceUpdateBag(
            urlSwitchData: String,
            completion: @escaping (Bool, NSError?) -> Void
        )
    }

    @objc private nonisolated protocol AuthKitRequestClass {
        @objc(ak_anisetteHeadersWithData:)
        func anisetteHeaders(data: NSObject) -> NSDictionary?
    }

    nonisolated struct XcodeAccountCredentials: Sendable {
        let username: String
        let alternateDSID: String
        let token: String
    }

    nonisolated struct TrustedPhoneNumber: Sendable {
        let id: Int
        let displayNumber: String
    }

    nonisolated struct XcodeAccountAuthPrompt: Sendable {
        let inform: @Sendable (String) async throws -> Void
        let readVerificationCode: @Sendable (_ allowSMS: Bool) async throws -> String
        let choosePhoneNumber: @Sendable ([TrustedPhoneNumber]) async throws -> TrustedPhoneNumber
    }

    nonisolated enum XcodeAccountAuth {
        private static let xcodeServiceIdentifier = "com.apple.gs.xcode.auth"
        // GSA edge returns HTTP 503 HTML when X-MMe-Client-Info contains "xcode", apptokens for
        // com.apple.gs.xcode.auth requires "Mac OS X" with an akd User-Agent, and Apple enforces
        // monotonic OS version non-downgrade across SRP, apptokens, and developerservices2.
        fileprivate static let xcodeTokenClientInfo = makeXcodeTokenClientInfo()
        private static let xcodeTokenUserAgent = "akd/1.0 CFNetwork/3896.200.61 Darwin/27.2.0"
        private static let defaultAuthURL = URL(string: "https://gsa.apple.com/grandslam/GsService2")!
        private static let trustedDeviceURL = URL(string: "https://gsa.apple.com/auth/verify/trusteddevice")!
        private static let smsAuthURL = URL(string: "https://gsa.apple.com/auth")!
        private static let smsRequestURL = URL(string: "https://gsa.apple.com/auth/verify/phone")!
        private static let smsVerifyURL = URL(string: "https://gsa.apple.com/auth/verify/phone/securitycode")!

        private static let invalidSecurityCodeError = -21669
        private static let continuationHeaderPrefix = "x-apple-i-cont"
        private static let sessionHeaderCanonicalNames: [String: String] = [
            "scnt": "scnt",
            "x-apple-id-session-id": "X-Apple-ID-Session-Id",
        ]

        static func signIn(
            username: String,
            password: String,
            anisette: any AnisetteProvider,
            prompt: XcodeAccountAuthPrompt
        ) async throws -> XcodeAccountCredentials {
            let api = try AppleIDAuthSupportAPI.load()
            let clock = ServerClock()
            await clock.probe(url: defaultAuthURL)

            switch try await authenticateSRP(
                username: username,
                password: password,
                authURL: defaultAuthURL,
                api: api,
                anisette: anisette,
                clock: clock
            ) {
            case let .authenticated(material, directToken):
                return try await resolveCredentials(
                    material: material,
                    directToken: directToken,
                    anisette: anisette,
                    clock: clock
                )

            case let .twoFactorRequired(material, authMethod):
                let result = try await completeTwoFactor(
                    material: material,
                    authMethod: authMethod,
                    anisette: anisette,
                    clock: clock,
                    prompt: prompt
                )
                if let directToken = result.directXcodeToken, !directToken.isEmpty {
                    return XcodeAccountCredentials(
                        username: result.material.username,
                        alternateDSID: result.material.alternateDSID,
                        token: directToken
                    )
                }
                do {
                    return try await resolveCredentials(
                        material: result.material,
                        directToken: nil,
                        anisette: anisette,
                        clock: clock
                    )
                } catch {
                    if error is CancellationError {
                        throw error
                    }
                    let shouldRetrySRP = !result.updatedMasterToken || error is TokenFetchFailure
                    guard shouldRetrySRP else {
                        throw error
                    }
                    // Secondary auth endpoints may omit updated master token headers or require a fresh SRP after trust is established.
                    switch try await authenticateSRP(
                        username: username,
                        password: password,
                        authURL: result.material.authURL,
                        api: api,
                        anisette: anisette,
                        clock: clock
                    ) {
                    case let .authenticated(refreshed, directToken):
                        return try await resolveCredentials(
                            material: refreshed,
                            directToken: directToken,
                            anisette: anisette,
                            clock: clock
                        )
                    case .twoFactorRequired:
                        throw error
                    }
                }
            }
        }

        private static func resolveCredentials(
            material: MasterTokenMaterial,
            directToken: String?,
            anisette: any AnisetteProvider,
            clock: ServerClock
        ) async throws -> XcodeAccountCredentials {
            let token: String = if let directToken, !directToken.isEmpty {
                directToken
            } else {
                try await fetchXcodeToken(
                    material: material,
                    authURL: material.authURL,
                    anisette: anisette,
                    clock: clock
                )
            }
            return XcodeAccountCredentials(
                username: material.username,
                alternateDSID: material.alternateDSID,
                token: token
            )
        }

        // MARK: - SRP & App Token Exchange

        private struct MasterTokenMaterial: Sendable {
            var username: String
            var alternateDSID: String
            var gsIdmsToken: String
            var sessionKey: Data
            var encryptedSessionKey: Data
            var heartbeatToken: String?
            var authURL: URL
        }

        private enum SRPOutcome: Sendable {
            case authenticated(MasterTokenMaterial, directToken: String?)
            case twoFactorRequired(MasterTokenMaterial, authMethod: String?)
        }

        private struct TwoFactorOutcome: Sendable {
            let material: MasterTokenMaterial
            let updatedMasterToken: Bool
            let directXcodeToken: String?
        }

        private struct TokenFetchFailure: LocalizedError {
            let message: String

            var errorDescription: String? {
                message
            }
        }

        private static func authenticateSRP(
            username: String,
            password: String,
            authURL initialURL: URL,
            api: AppleIDAuthSupportAPI,
            anisette: any AnisetteProvider,
            clock: ServerClock
        ) async throws -> SRPOutcome {
            var authURL = initialURL
            for attempt in 0 ..< 4 {
                try Task.checkCancellation()
                let identity = try await anisette.fetchIdentity()
                let currentURL = authURL
                let step = try await runBlocking {
                    let metadata = makeRequestMetadata(identity: identity, clock: clock, mode: .srp)
                    let options: [String: Any] = [
                        "u": username,
                        "Password": password,
                        "cpd": metadata.cpd,
                        "kAppleIDAuthSupportClientInfo": identity.clientInfo,
                        "kAppleIDAuthSupportAdditionalHeaders": metadata.headers,
                        "kAppleIDAuthSupportOptionTimeoutIntervalForRequest": 60.0,
                        "kAppleIDAuthSupportOptionTimeoutIntervalForResource": 120.0,
                    ]
                    return try performSRP(options: options, authURL: currentURL, fallbackUsername: username, api: api)
                }
                clock.observe(step.status.httpResponse)

                if let retryURL = try await handleAnisetteOrRedirectStatus(
                    step.status,
                    attempt: attempt,
                    altDSID: nil,
                    anisette: anisette
                ) {
                    if let redirect = retryURL {
                        authURL = redirect
                    }
                    continue
                }

                if step.status.hsc == 409 {
                    guard let material = step.material else {
                        throw HostCommands.Failure(
                            message: step.status.failureMessage(
                                stage: "Apple Account 2FA challenge incomplete",
                                fallback: "Two-factor authentication response was incomplete"
                            )
                        )
                    }
                    return .twoFactorRequired(material, authMethod: step.status.au)
                }

                if step.succeeded, let material = step.material {
                    return .authenticated(material, directToken: step.directXcodeToken)
                }

                throw HostCommands.Failure(
                    message: step.status.failureMessage(
                        stage: "Apple Account SRP sign-in failed",
                        fallback: "Authentication was rejected"
                    )
                )
            }
            throw HostCommands.Failure(message: "Apple Account SRP sign-in failed after retrying Anisette synchronization")
        }

        private struct SRPStepResult: Sendable {
            let succeeded: Bool
            let status: GSAStatus
            let material: MasterTokenMaterial?
            let directXcodeToken: String?
        }

        private static func performSRP(
            options: [String: Any],
            authURL: URL,
            fallbackUsername: String,
            api: AppleIDAuthSupportAPI
        ) throws -> SRPStepResult {
            var createError: Unmanaged<CFError>?
            guard let authData = api.create(0, options as CFDictionary, &createError) else {
                let status = GSAStatus(error: createError?.takeRetainedValue())
                throw HostCommands.Failure(
                    message: status.failureMessage(
                        stage: "Apple Account SRP initialization failed",
                        fallback: "Unable to initialize Apple Account authentication"
                    )
                )
            }
            defer { Unmanaged<AnyObject>.fromOpaque(authData).release() }

            var authError: Unmanaged<CFError>?
            let succeeded = api.authenticate(authData, authURL as CFURL, &authError) != 0
            let cfError = authError?.takeRetainedValue()

            // AppleIDAuthSupportGetStatus follows Get Rule (+0); do not release.
            let statusDict = api.getStatus(authData)?.takeUnretainedValue() as? [String: Any]
            let status = GSAStatus(dictionary: statusDict, error: cfError)

            // AppleIDAuthSupportCopyProvidedData takes Boolean serverProvided (1 = spd, 0 = cpd).
            let spd = api.copyProvidedData(authData, 1)?.takeRetainedValue() as? [String: Any]
            let material = extractMasterTokenMaterial(from: spd, fallbackUsername: fallbackUsername, authURL: authURL)
            let tokens = spd?["t"] as? [String: Any]
            let directXcodeToken = (tokens?[xcodeServiceIdentifier] as? [String: Any])?["token"] as? String

            return SRPStepResult(
                succeeded: succeeded,
                status: status,
                material: material,
                directXcodeToken: directXcodeToken
            )
        }

        private static func extractMasterTokenMaterial(
            from spd: [String: Any]?,
            fallbackUsername: String,
            authURL: URL
        ) -> MasterTokenMaterial? {
            guard let spd,
                  let altDSID = spd["adsid"] as? String, !altDSID.isEmpty,
                  let gsIdmsToken = spd["GsIdmsToken"] as? String, !gsIdmsToken.isEmpty,
                  let sessionKey = spd["sk"] as? Data, !sessionKey.isEmpty,
                  let encryptedSessionKey = spd["c"] as? Data, !encryptedSessionKey.isEmpty
            else {
                return nil
            }
            let canonicalUsername = (spd["acname"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackUsername
            let tokens = spd["t"] as? [String: Any]
            let hbToken = (tokens?["com.apple.gs.idms.hb"] as? [String: Any])?["token"] as? String
            return MasterTokenMaterial(
                username: canonicalUsername,
                alternateDSID: altDSID,
                gsIdmsToken: gsIdmsToken,
                sessionKey: sessionKey,
                encryptedSessionKey: encryptedSessionKey,
                heartbeatToken: hbToken,
                authURL: authURL
            )
        }

        private static func fetchXcodeToken(
            material: MasterTokenMaterial,
            authURL initialURL: URL,
            anisette: any AnisetteProvider,
            clock: ServerClock
        ) async throws -> String {
            var authURL = initialURL

            for attempt in 0 ..< 4 {
                try Task.checkCancellation()
                let step = try await performAppTokenFetch(
                    material: material,
                    authURL: authURL,
                    identity: anisette.fetchIdentity(),
                    clock: clock
                )
                clock.observe(step.status.httpResponse)

                if let retryURL = try await handleAnisetteOrRedirectStatus(
                    step.status,
                    attempt: attempt,
                    altDSID: material.alternateDSID,
                    anisette: anisette
                ) {
                    if let redirect = retryURL {
                        authURL = redirect
                    }
                    continue
                }

                if let token = step.token, !token.isEmpty {
                    return token
                }
                throw TokenFetchFailure(
                    message: step.status.failureMessage(
                        stage: "Xcode token request failed",
                        fallback: "Apple did not return a token"
                    )
                )
            }
            throw HostCommands.Failure(message: "Xcode token request failed after retrying Anisette synchronization")
        }

        private struct AppTokenStepResult: Sendable {
            let token: String?
            let status: GSAStatus
        }

        private static func performAppTokenFetch(
            material: MasterTokenMaterial,
            authURL: URL,
            identity: AnisetteIdentity,
            clock: ServerClock
        ) async throws -> AppTokenStepResult {
            let metadata = makeRequestMetadata(identity: identity, clock: clock, mode: .appTokens)
            let checksum = appTokensChecksum(
                sessionKey: material.sessionKey,
                alternateDSID: material.alternateDSID,
                apps: [xcodeServiceIdentifier]
            )
            let body: [String: Any] = [
                "Header": ["Version": "1.0.1"],
                "Request": [
                    "o": "apptokens",
                    "u": material.alternateDSID,
                    "app": [xcodeServiceIdentifier],
                    "c": material.encryptedSessionKey,
                    "t": material.gsIdmsToken,
                    "checksum": checksum,
                    "cpd": metadata.cpd,
                ],
            ]
            let requestBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)

            // GrandSlam rejects reused keep-alive connections across requests.
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 120
            configuration.httpShouldSetCookies = false
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            var request = URLRequest(url: authURL)
            request.httpMethod = "POST"
            request.timeoutInterval = 60
            request.httpBody = requestBody

            for (key, value) in metadata.headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue(identity.macClientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
            request.setValue(xcodeTokenUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue("close", forHTTPHeaderField: "Connection")

            let (data, rawResponse) = try await session.data(for: request)
            guard let response = rawResponse as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }

            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            let responseDict = (plist?["Response"] as? [String: Any]) ?? plist
            let statusDict = (responseDict?["Status"] as? [String: Any]) ?? (plist?["Status"] as? [String: Any])
            let status = GSAStatus(
                dictionary: statusDict,
                httpResponse: response,
                fallbackDetails: plist == nil ? "Unexpected non-plist response" : nil
            )

            guard (200 ..< 300).contains(response.statusCode),
                  status.hsc == nil || status.hsc == 200,
                  status.ec == nil || status.ec == 0
            else {
                return AppTokenStepResult(token: nil, status: status)
            }

            guard let encryptedToken = responseDict?["et"] as? Data else {
                return AppTokenStepResult(
                    token: nil,
                    status: GSAStatus(
                        dictionary: statusDict,
                        httpResponse: response,
                        fallbackDetails: "Response did not include encrypted token data"
                    )
                )
            }

            do {
                let decrypted = try decryptAppTokens(encryptedToken, sessionKey: material.sessionKey)
                guard let decryptedPlist = try PropertyListSerialization.propertyList(
                    from: decrypted,
                    format: nil
                ) as? [String: Any] else {
                    return AppTokenStepResult(
                        token: nil,
                        status: GSAStatus(
                            dictionary: statusDict,
                            httpResponse: response,
                            fallbackDetails: "Decrypted app token payload was not a plist dictionary"
                        )
                    )
                }
                if let innerStatus = gsaInteger(decryptedPlist["status-code"]), innerStatus != 200 {
                    return AppTokenStepResult(
                        token: nil,
                        status: GSAStatus(
                            dictionary: statusDict,
                            httpResponse: response,
                            fallbackDetails: "Decrypted app token payload returned status-code=\(innerStatus)"
                        )
                    )
                }
                let tokens = decryptedPlist["t"] as? [String: Any]
                let token = (tokens?[xcodeServiceIdentifier] as? [String: Any])?["token"] as? String
                return AppTokenStepResult(token: token, status: status)
            } catch {
                return AppTokenStepResult(
                    token: nil,
                    status: GSAStatus(
                        dictionary: statusDict,
                        httpResponse: response,
                        fallbackDetails: "Failed to decrypt app token payload: \(error.localizedDescription)"
                    )
                )
            }
        }

        private static func appTokensChecksum(
            sessionKey: Data,
            alternateDSID: String,
            apps: [String]
        ) -> Data {
            var hmac = HMAC<SHA256>(key: SymmetricKey(data: sessionKey))
            hmac.update(data: Data("apptokens".utf8))
            hmac.update(data: Data(alternateDSID.utf8))
            for app in apps {
                hmac.update(data: Data(app.utf8))
            }
            return Data(hmac.finalize())
        }

        private static func decryptAppTokens(_ encrypted: Data, sessionKey: Data) throws -> Data {
            // AppleIDAuthSupport`_AppleIDAuthSupportCreateDecryptedData: "XYZ" (3B AAD) + 16B IV + ciphertext + 16B GCM tag.
            guard encrypted.count >= 3 + 16 + 16 else {
                throw HostCommands.Failure(message: "Encrypted app token payload is too short (\(encrypted.count) bytes)")
            }
            let start = encrypted.startIndex
            let aad = encrypted[start ..< start + 3]
            guard aad == Data("XYZ".utf8) else {
                throw HostCommands.Failure(message: "Unexpected encrypted app token header")
            }
            let iv = encrypted[start + 3 ..< start + 19]
            let ciphertext = encrypted[start + 19 ..< encrypted.endIndex - 16]
            let tag = encrypted[encrypted.endIndex - 16 ..< encrypted.endIndex]
            return try AES.GCM.open(
                AES.GCM.SealedBox(
                    nonce: AES.GCM.Nonce(data: iv),
                    ciphertext: ciphertext,
                    tag: tag
                ),
                using: SymmetricKey(data: sessionKey),
                authenticating: aad
            )
        }

        private static func handleAnisetteOrRedirectStatus(
            _ status: GSAStatus,
            attempt: Int,
            altDSID: String?,
            anisette: any AnisetteProvider
        ) async throws -> URL?? {
            guard attempt < 3 else {
                if status.hsc == 433, let advice = anisette.rejectionAdvice {
                    throw HostCommands.Failure(message: advice)
                }
                return nil
            }
            // AuthKit status codes: 433 reprovisions Anisette, 434 resyncs with X-Apple-I-MD-DATA,
            // and 435 switches AKURLBag using opaque X-Apple-I-Data.
            switch status.hsc {
            case 433:
                try await anisette.reprovision()
                return .some(nil)
            case 434:
                if let simData = status.anisetteSyncData {
                    try await anisette.sync(simData: simData)
                    return .some(nil)
                }
                return nil
            case 435:
                guard let switchData = status.urlSwitchData, !switchData.isEmpty else {
                    return nil
                }
                if let directURL = validatedHTTPSURL(from: switchData) {
                    return .some(directURL)
                }
                if let switchedURL = await anisette.switchAuthURL(using: switchData, altDSID: altDSID) {
                    return .some(switchedURL)
                }
                return nil
            case 436:
                return .some(nil)
            default:
                return nil
            }
        }

        private static func validatedHTTPSURL(from string: String) -> URL? {
            guard let url = URL(string: string),
                  url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty
            else {
                return nil
            }
            return url
        }

        // MARK: - Two-Factor Authentication

        private static func completeTwoFactor(
            material initialMaterial: MasterTokenMaterial,
            authMethod: String?,
            anisette: any AnisetteProvider,
            clock: ServerClock,
            prompt: XcodeAccountAuthPrompt
        ) async throws -> TwoFactorOutcome {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 120
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            var continuationHeaders: [String: String] = [:]
            var sessionHeaders: [String: String] = [:]

            if authMethod == "secondaryAuth" {
                return try await completeSMSTwoFactor(
                    material: initialMaterial,
                    anisette: anisette,
                    clock: clock,
                    session: session,
                    continuationHeaders: &continuationHeaders,
                    sessionHeaders: &sessionHeaders,
                    prompt: prompt
                )
            }

            let (_, triggerResponse) = try await performGSAHTTPRequest(
                url: trustedDeviceURL,
                method: "GET",
                accept: "application/x-buddyml",
                contentType: nil,
                body: nil,
                extraHeaders: [:],
                material: initialMaterial,
                anisette: anisette,
                clock: clock,
                session: session,
                continuationHeaders: &continuationHeaders,
                sessionHeaders: &sessionHeaders
            )
            if triggerResponse.statusCode >= 400 {
                return try await completeSMSTwoFactor(
                    material: initialMaterial,
                    anisette: anisette,
                    clock: clock,
                    session: session,
                    continuationHeaders: &continuationHeaders,
                    sessionHeaders: &sessionHeaders,
                    prompt: prompt
                )
            }

            try await prompt.inform("A verification code has been sent to your trusted devices.")
            let validateCodeURL = initialMaterial.authURL.appendingPathComponent("validate")

            while true {
                try Task.checkCancellation()
                let raw = try await prompt.readVerificationCode(true)
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.caseInsensitiveCompare("sms") == .orderedSame {
                    return try await completeSMSTwoFactor(
                        material: initialMaterial,
                        anisette: anisette,
                        clock: clock,
                        session: session,
                        continuationHeaders: &continuationHeaders,
                        sessionHeaders: &sessionHeaders,
                        prompt: prompt
                    )
                }

                let code = trimmed.filter(\.isNumber)
                guard !code.isEmpty else {
                    try await prompt.inform("Enter the 6-digit verification code, or type \"sms\" for a text message.")
                    continue
                }

                let (data, response) = try await performGSAHTTPRequest(
                    url: validateCodeURL,
                    method: "GET",
                    accept: "application/x-plist",
                    contentType: nil,
                    body: nil,
                    extraHeaders: ["security-code": code],
                    material: initialMaterial,
                    anisette: anisette,
                    clock: clock,
                    session: session,
                    continuationHeaders: &continuationHeaders,
                    sessionHeaders: &sessionHeaders
                )

                if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
                    let status = ((plist["Response"] as? [String: Any])?["Status"] as? [String: Any])
                        ?? (plist["Status"] as? [String: Any])
                        ?? plist
                    if let errorCode = gsaInteger(status["ec"]), errorCode != 0 {
                        if errorCode == invalidSecurityCodeError {
                            try await prompt.inform("Invalid verification code. Please try again.")
                            continue
                        }
                        let message = (status["em"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        let ed = (status["ed"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                        throw HostCommands.Failure(
                            message: formatHTTPError(
                                stage: "Trusted device verification failed",
                                response: response,
                                hsc: gsaInteger(status["hsc"]),
                                code: errorCode,
                                subCode: gsaInteger(status["sec"]),
                                detail: message,
                                errorDescription: ed
                            )
                        )
                    }
                }

                guard (200 ..< 300).contains(response.statusCode) else {
                    if response.statusCode == 400 || response.statusCode == 401 {
                        try await prompt.inform("Invalid verification code. Please try again.")
                        continue
                    }
                    throw HostCommands.Failure(
                        message: formatHTTPError(
                            stage: "Trusted device verification failed",
                            response: response
                        )
                    )
                }

                return applySecondaryAuthHeaders(from: response, to: initialMaterial)
            }
        }

        private static func completeSMSTwoFactor(
            material initialMaterial: MasterTokenMaterial,
            anisette: any AnisetteProvider,
            clock: ServerClock,
            session: URLSession,
            continuationHeaders: inout [String: String],
            sessionHeaders: inout [String: String],
            prompt: XcodeAccountAuthPrompt
        ) async throws -> TwoFactorOutcome {
            let (authData, authResponse) = try await performGSAHTTPRequest(
                url: smsAuthURL,
                method: "GET",
                accept: "application/json",
                contentType: "application/json",
                body: nil,
                extraHeaders: [:],
                material: initialMaterial,
                anisette: anisette,
                clock: clock,
                session: session,
                continuationHeaders: &continuationHeaders,
                sessionHeaders: &sessionHeaders
            )

            let phones = parseTrustedPhoneNumbers(from: authData)
            guard !phones.isEmpty else {
                if let serviceError = parseJSONServiceError(from: authData) {
                    throw HostCommands.Failure(
                        message: formatHTTPError(
                            stage: "SMS verification setup failed",
                            response: authResponse,
                            code: serviceError.code,
                            detail: serviceError.text
                        )
                    )
                }
                throw HostCommands.Failure(
                    message: formatHTTPError(
                        stage: "SMS verification setup failed",
                        response: authResponse,
                        detail: "No trusted phone numbers are available"
                    )
                )
            }

            let selectedPhone: TrustedPhoneNumber = if phones.count == 1 {
                phones[0]
            } else {
                try await prompt.choosePhoneNumber(phones)
            }

            if phones.count > 1 || authResponse.statusCode != 201 {
                let requestBody = try JSONSerialization.data(withJSONObject: [
                    "phoneNumber": ["id": selectedPhone.id],
                    "mode": "sms",
                ])
                let (sendData, sendResponse) = try await performGSAHTTPRequest(
                    url: smsRequestURL,
                    method: "PUT",
                    accept: "application/json",
                    contentType: "application/json",
                    body: requestBody,
                    extraHeaders: [:],
                    material: initialMaterial,
                    anisette: anisette,
                    clock: clock,
                    session: session,
                    continuationHeaders: &continuationHeaders,
                    sessionHeaders: &sessionHeaders
                )
                guard (200 ..< 300).contains(sendResponse.statusCode) else {
                    let serviceError = parseJSONServiceError(from: sendData)
                    throw HostCommands.Failure(
                        message: formatHTTPError(
                            stage: "SMS verification send failed",
                            response: sendResponse,
                            code: serviceError?.code,
                            detail: serviceError?.text ?? "Failed to send SMS verification code"
                        )
                    )
                }
            }

            try await prompt.inform("A verification code has been sent to \(selectedPhone.displayNumber).")

            while true {
                try Task.checkCancellation()
                let raw = try await prompt.readVerificationCode(false)
                let code = raw.filter(\.isNumber)
                guard !code.isEmpty else {
                    try await prompt.inform("Enter the 6-digit verification code.")
                    continue
                }

                let verifyBody = try JSONSerialization.data(withJSONObject: [
                    "phoneNumber": ["id": selectedPhone.id],
                    "securityCode": ["code": code],
                    "mode": "sms",
                ])
                let (verifyData, verifyResponse) = try await performGSAHTTPRequest(
                    url: smsVerifyURL,
                    method: "POST",
                    accept: "application/json",
                    contentType: "application/json",
                    body: verifyBody,
                    extraHeaders: [:],
                    material: initialMaterial,
                    anisette: anisette,
                    clock: clock,
                    session: session,
                    continuationHeaders: &continuationHeaders,
                    sessionHeaders: &sessionHeaders
                )

                if let serviceError = parseJSONServiceError(from: verifyData) {
                    if serviceError.code == invalidSecurityCodeError
                        || verifyResponse.statusCode == 400
                        || verifyResponse.statusCode == 401
                    {
                        try await prompt.inform("\(serviceError.promptMessage) Please try again.")
                        continue
                    }
                    throw HostCommands.Failure(
                        message: formatHTTPError(
                            stage: "SMS verification failed",
                            response: verifyResponse,
                            code: serviceError.code,
                            detail: serviceError.text
                        )
                    )
                }

                guard (200 ..< 300).contains(verifyResponse.statusCode) else {
                    if verifyResponse.statusCode == 400 || verifyResponse.statusCode == 401 {
                        try await prompt.inform("Invalid verification code. Please try again.")
                        continue
                    }
                    throw HostCommands.Failure(
                        message: formatHTTPError(
                            stage: "SMS verification failed",
                            response: verifyResponse
                        )
                    )
                }

                return applySecondaryAuthHeaders(from: verifyResponse, to: initialMaterial)
            }
        }

        private static func performGSAHTTPRequest(
            url: URL,
            method: String,
            accept: String,
            contentType: String?,
            body: Data?,
            extraHeaders: [String: String],
            material: MasterTokenMaterial,
            anisette: any AnisetteProvider,
            clock: ServerClock,
            session: URLSession,
            continuationHeaders: inout [String: String],
            sessionHeaders: inout [String: String]
        ) async throws -> (Data, HTTPURLResponse) {
            let identity = try await anisette.fetchIdentity()
            let metadata = makeRequestMetadata(identity: identity, clock: clock, mode: .twoFactor)

            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 60
            request.httpBody = body

            for (key, value) in metadata.headers {
                request.setValue(value, forHTTPHeaderField: key)
            }
            request.setValue(identity.clientInfo, forHTTPHeaderField: "X-MMe-Client-Info")
            request.setValue(metadata.acceptLanguage, forHTTPHeaderField: "Accept-Language")
            request.setValue(
                Data("\(material.alternateDSID):\(material.gsIdmsToken)".utf8).base64EncodedString(),
                forHTTPHeaderField: "X-Apple-Identity-Token"
            )
            if let hbToken = material.heartbeatToken, !hbToken.isEmpty {
                request.setValue(
                    Data("\(material.alternateDSID):\(hbToken)".utf8).base64EncodedString(),
                    forHTTPHeaderField: "X-Apple-HB-Token"
                )
            }
            request.setValue(accept, forHTTPHeaderField: "Accept")
            if let contentType {
                request.setValue(contentType, forHTTPHeaderField: "Content-Type")
            }
            for (key, value) in sessionHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }
            for (key, value) in continuationHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }
            continuationHeaders.removeAll(keepingCapacity: true)
            for (key, value) in extraHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }

            let (data, rawResponse) = try await session.data(for: request)
            guard let response = rawResponse as? HTTPURLResponse else {
                throw URLError(.badServerResponse)
            }
            clock.observe(response)
            for (rawKey, rawValue) in response.allHeaderFields {
                guard let key = rawKey as? String,
                      let value = rawValue as? String
                else {
                    continue
                }
                let lowercased = key.lowercased()
                if lowercased.hasPrefix(continuationHeaderPrefix) {
                    continuationHeaders[key] = value
                } else if let canonical = sessionHeaderCanonicalNames[lowercased], !value.isEmpty {
                    sessionHeaders[canonical] = value
                }
            }
            return (data, response)
        }

        // AKMasterToken only accepts an update when all three headers are present; token headers encode
        // base64("<name>:<token>[:<metadata>]"), where <name> is the token name rather than altDSID.
        private static func applySecondaryAuthHeaders(
            from response: HTTPURLResponse,
            to initialMaterial: MasterTokenMaterial
        ) -> TwoFactorOutcome {
            var material = initialMaterial
            var updated = false

            if let altDSID = response.value(forHTTPHeaderField: "X-Apple-I-AltDSID"), !altDSID.isEmpty {
                material.alternateDSID = altDSID
            }
            if let identity = decodeColonTokenHeader(response.value(forHTTPHeaderField: "X-Apple-Identity-Token")),
               let skHeader = response.value(forHTTPHeaderField: "X-Apple-Session-Key"),
               let newSK = Data(base64Encoded: skHeader), !newSK.isEmpty,
               let cHeader = response.value(forHTTPHeaderField: "X-Apple-Encrypted-Session-Key"),
               let newC = Data(base64Encoded: cHeader), !newC.isEmpty
            {
                material.gsIdmsToken = identity.token
                material.sessionKey = newSK
                material.encryptedSessionKey = newC
                updated = true
            }
            if let hb = decodeColonTokenHeader(response.value(forHTTPHeaderField: "X-Apple-HB-Token")) {
                material.heartbeatToken = hb.token
            }

            var directXcodeToken: String?
            if let gsTokensHeader = response.value(forHTTPHeaderField: "X-Apple-GS-Token") {
                for segment in gsTokensHeader.components(separatedBy: ",") {
                    let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard let entry = decodeColonTokenHeader(trimmed),
                          entry.name == xcodeServiceIdentifier
                    else {
                        continue
                    }
                    directXcodeToken = entry.token
                    break
                }
            }

            return TwoFactorOutcome(
                material: material,
                updatedMasterToken: updated,
                directXcodeToken: directXcodeToken
            )
        }

        private static func decodeColonTokenHeader(_ value: String?) -> (name: String, token: String)? {
            guard let value,
                  let decoded = Data(base64Encoded: value).flatMap({ String(data: $0, encoding: .utf8) })
            else {
                return nil
            }
            let parts = decoded.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count >= 2, !parts[0].isEmpty, !parts[1].isEmpty else {
                return nil
            }
            return (String(parts[0]), String(parts[1]))
        }

        private static func parseTrustedPhoneNumbers(from data: Data) -> [TrustedPhoneNumber] {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let entries = json["trustedPhoneNumbers"] as? [[String: Any]]
            else {
                return []
            }
            return entries.compactMap { entry in
                guard let id = entry["id"] as? Int else { return nil }
                let display = (entry["numberWithDialCode"] as? String)
                    ?? (entry["obfuscatedNumber"] as? String)
                    ?? (entry["number"] as? String)
                    ?? "Phone #\(id)"
                return TrustedPhoneNumber(id: id, displayNumber: display)
            }
        }

        private struct JSONServiceError {
            let text: String?
            let code: Int?

            var promptMessage: String {
                if let text {
                    if let code, code != 0 {
                        return "\(text) (ec=\(code))"
                    }
                    return text
                }
                if let code, code != 0 {
                    return "Invalid verification code (ec=\(code))."
                }
                return "Invalid verification code."
            }
        }

        private static func parseJSONServiceError(from data: Data) -> JSONServiceError? {
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let errors = json["serviceErrors"] as? [[String: Any]],
                  let first = errors.first
            else {
                return nil
            }
            let code = gsaInteger(first["code"])
            let text = (first["message"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (first["title"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            guard text != nil || (code != nil && code != 0) else {
                return nil
            }
            return JSONServiceError(text: text, code: code)
        }

        private static func formatHTTPError(
            stage: String,
            response: HTTPURLResponse,
            hsc: Int? = nil,
            code: Int? = nil,
            subCode: Int? = nil,
            detail: String? = nil,
            errorDescription: String? = nil
        ) -> String {
            var http = "HTTP \(response.statusCode)"
            if let mimeType = response.mimeType, !mimeType.isEmpty {
                http += " \(mimeType)"
            }
            var tags = [http]
            if let hsc {
                tags.append("hsc=\(hsc)")
            }
            if let code, code != 0 {
                tags.append("ec=\(code)")
            }
            if let subCode, subCode != 0 {
                tags.append("sec=\(subCode)")
            }
            let prefix = "\(stage) (\(tags.joined(separator: ", ")))"
            let combined: String? = switch (detail, errorDescription) {
            case let (em?, ed?) where !em.isEmpty && !ed.isEmpty && ed != em:
                "\(em) [ed: \(ed)]"
            case let (em?, _) where !em.isEmpty:
                em
            case let (_, ed?) where !ed.isEmpty:
                ed
            default:
                nil
            }
            if let combined {
                return "\(prefix): \(combined)"
            }
            return prefix
        }

        // MARK: - Request Metadata & Helpers

        private enum RequestMetadataMode {
            case srp
            case twoFactor
            case appTokens
        }

        private static func makeRequestMetadata(
            identity: AnisetteIdentity,
            clock: ServerClock,
            mode: RequestMetadataMode
        ) -> (cpd: [String: Any], headers: [String: String], acceptLanguage: String) {
            let utcTime = clock.clientTimeString()
            let (localeID, countryCode, language) = normalizedLocale()
            let timeZone = TimeZone.current.abbreviation() ?? "UTC"
            let requestUUID = UUID().uuidString

            let managedHeaderKeys: Set = [
                "x-mme-device-id",
                "x-apple-i-client-time",
                "x-apple-i-locale",
                "x-mme-country",
                "x-apple-i-timezone",
            ]

            var headers: [String: String] = [:]
            // AppleIDAuthSupport drops additional headers whose keys do not start with "X-".
            for (key, value) in identity.headers
                where key.hasPrefix("X-") && !managedHeaderKeys.contains(key.lowercased())
            {
                headers[key] = value
            }
            headers["X-Mme-Device-Id"] = identity.deviceID
            headers["X-Apple-I-Client-Time"] = utcTime
            headers["X-Apple-I-Locale"] = localeID
            headers["X-MMe-Country"] = countryCode
            headers["X-Apple-I-TimeZone"] = timeZone

            var cpd: [String: Any] = [:]
            for (key, value) in identity.headers
                where key.lowercased() != "x-apple-i-client-time" && key.lowercased() != "x-mme-device-id"
            {
                cpd[key] = value
            }
            cpd["X-Apple-I-Client-Time"] = utcTime
            cpd["loc"] = localeID
            cpd["cou"] = countryCode
            cpd["X-Mme-Device-Id"] = identity.deviceID
            cpd["X-Apple-I-Request-UUID"] = requestUUID
            cpd["pbe"] = false

            switch mode {
            case .srp:
                cpd["at"] = 2
                cpd["bootstrap"] = true
            case .appTokens:
                cpd["bootstrap"] = true
                cpd["icscrec"] = true
                cpd["prkgen"] = true
                cpd["svct"] = "iCloud"
            case .twoFactor:
                break
            }
            return (cpd, headers, "\(language)-\(countryCode)")
        }

        private static func makeXcodeTokenClientInfo() -> String {
            let productVersion = sysctlString("kern.osproductversion") ?? "17.0"
            let buildVersion = sysctlString("kern.osversion") ?? "21A329"
            return "<MacBookPro17,1> <Mac OS X;\(productVersion);\(buildVersion)> <com.apple.AuthKit/1 (com.apple.akd/1.0)>"
        }

        private static func sysctlString(_ name: String) -> String? {
            var size = 0
            guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
                return nil
            }
            var buffer = [UInt8](repeating: 0, count: size)
            guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
                return nil
            }
            let value = String(decoding: buffer.prefix { $0 != 0 }, as: UTF8.self)
            return value.isEmpty ? nil : value
        }

        private static func normalizedLocale() -> (locale: String, country: String, language: String) {
            let current = Locale.current as NSLocale
            let rawLanguage = current.languageCode
            let language = (!rawLanguage.isEmpty && rawLanguage.allSatisfy { $0.isASCII && $0.isLetter })
                ? rawLanguage.lowercased()
                : "en"
            let rawCountry = current.countryCode?.uppercased() ?? ""
            let country = (rawCountry.count == 2 && rawCountry.allSatisfy { $0.isASCII && $0.isLetter })
                ? rawCountry
                : "US"
            return ("\(language)_\(country)", country, language)
        }

        private static func runBlocking<T: Sendable>(
            _ work: @escaping @Sendable () throws -> T
        ) async throws -> T {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let result = try work()
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    // MARK: - GSA Status

    private nonisolated func gsaInteger(_ value: Any?) -> Int? {
        if let int = value as? Int {
            return int
        }
        if let text = value as? String {
            return Int(text)
        }
        return nil
    }

    private nonisolated struct GSAStatus: Sendable {
        let hsc: Int?
        let ec: Int?
        let sec: Int?
        let httpResponse: HTTPURLResponse?
        let serverMessage: String?
        let errorDescription: String?
        let fallbackDetails: String?
        let au: String?
        let anisetteSyncData: Data?
        let urlSwitchData: String?

        func failureMessage(stage: String, fallback: String) -> String {
            var tags: [String] = []
            if let response = httpResponse {
                var http = "HTTP \(response.statusCode)"
                if let mimeType = response.mimeType, !mimeType.isEmpty {
                    http += " \(mimeType)"
                }
                tags.append(http)
            }
            if let hsc {
                tags.append("hsc=\(hsc)")
            }
            if let ec, ec != 0 {
                tags.append("ec=\(ec)")
            }
            if let sec, sec != 0 {
                tags.append("sec=\(sec)")
            }
            let prefix = tags.isEmpty ? stage : "\(stage) (\(tags.joined(separator: ", ")))"
            let detail = switch (serverMessage, errorDescription) {
            case let (em?, ed?) where ed != em:
                "\(em) [ed: \(ed)]"
            case let (em?, _):
                em
            case let (nil, ed?):
                ed
            case (nil, nil):
                fallbackDetails ?? fallback
            }
            return "\(prefix): \(detail)"
        }

        init(
            dictionary: [String: Any]? = nil,
            httpResponse explicitResponse: HTTPURLResponse? = nil,
            error: CFError? = nil,
            fallbackDetails explicitFallback: String? = nil
        ) {
            var status = dictionary ?? [:]
            var cause = error as Error? as NSError?
            var response = explicitResponse
            var details: [String] = []
            if let explicitFallback, !explicitFallback.isEmpty {
                details.append(explicitFallback)
            }
            while let current = cause {
                if response == nil {
                    response = current.userInfo.values.first { $0 is HTTPURLResponse } as? HTTPURLResponse
                }
                if let fields = current.userInfo["Status"] as? [String: Any] {
                    status.merge(fields) { value, _ in value }
                }
                let message = (current.userInfo[kCFErrorDescriptionKey as String] as? String)
                    ?? (current.userInfo[NSDebugDescriptionErrorKey] as? String)
                    ?? current.localizedDescription
                if message != details.last {
                    details.append(message)
                }
                cause = current.userInfo[NSUnderlyingErrorKey] as? NSError
            }

            httpResponse = response
            let headerHSC = response.flatMap { (433 ... 436).contains($0.statusCode) ? $0.statusCode : nil }
            hsc = gsaInteger(status["hsc"]) ?? headerHSC
            ec = gsaInteger(status["ec"])
            sec = gsaInteger(status["sec"])
            au = status["au"] as? String
            if let raw = status["X-Apple-I-MD-DATA"] as? Data {
                anisetteSyncData = raw
            } else if let encoded = (status["X-Apple-I-MD-DATA"] as? String)
                ?? response?.value(forHTTPHeaderField: "X-Apple-I-MD-DATA")
            {
                anisetteSyncData = Data(base64Encoded: encoded)
            } else {
                anisetteSyncData = nil
            }
            urlSwitchData = (status["X-Apple-I-Data"] as? String)
                ?? response?.value(forHTTPHeaderField: "X-Apple-I-Data")
            serverMessage = (status["em"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            errorDescription = (status["ed"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            fallbackDetails = details.isEmpty ? nil : details.joined(separator: ": ")
        }
    }

    // MARK: - Adaptive Server Clock

    private final nonisolated class ServerClock: @unchecked Sendable {
        private let lock = NSLock()
        private var offset: TimeInterval = 0

        func clientTimeString() -> String {
            lock.lock()
            let currentOffset = offset
            lock.unlock()
            return ISO8601DateFormatter().string(from: Date().addingTimeInterval(currentOffset))
        }

        func probe(url: URL) async {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 5
            configuration.timeoutIntervalForResource = 10
            configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 5

            let startedAt = Date()
            guard let (_, rawResponse) = try? await session.data(for: request),
                  let response = rawResponse as? HTTPURLResponse
            else {
                return
            }
            let finishedAt = Date()
            let midpoint = startedAt.addingTimeInterval(finishedAt.timeIntervalSince(startedAt) / 2)
            observe(response, referenceDate: midpoint)
        }

        func observe(_ response: HTTPURLResponse?, referenceDate: Date = Date()) {
            guard let rawDate = response?.value(forHTTPHeaderField: "Date")?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !rawDate.isEmpty,
                let serverDate = Self.parseHTTPDate(rawDate)
            else {
                return
            }
            let measuredOffset = serverDate.timeIntervalSince(referenceDate)
            lock.lock()
            offset = measuredOffset
            lock.unlock()
        }

        private static func parseHTTPDate(_ value: String) -> Date? {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.calendar = Calendar(identifier: .gregorian)
            for format in [
                "EEE, dd MMM yyyy HH:mm:ss zzz",
                "EEEE, dd-MMM-yy HH:mm:ss zzz",
                "EEE MMM d HH:mm:ss yyyy",
            ] {
                formatter.dateFormat = format
                if let date = formatter.date(from: value) {
                    return date
                }
            }
            return nil
        }
    }

    // MARK: - AppleIDAuthSupport C ABI

    private nonisolated struct AppleIDAuthSupportAPI: @unchecked Sendable {
        typealias CreateFn = @convention(c) (
            UInt8, CFDictionary?, UnsafeMutablePointer<Unmanaged<CFError>?>?
        ) -> UnsafeMutableRawPointer?
        typealias AuthenticateFn = @convention(c) (
            UnsafeMutableRawPointer, CFURL, UnsafeMutablePointer<Unmanaged<CFError>?>?
        ) -> UInt8
        typealias CopyProvidedDataFn = @convention(c) (
            UnsafeMutableRawPointer, UInt8
        ) -> Unmanaged<CFDictionary>?
        typealias GetStatusFn = @convention(c) (
            UnsafeMutableRawPointer
        ) -> Unmanaged<CFDictionary>?

        let create: CreateFn
        let authenticate: AuthenticateFn
        let copyProvidedData: CopyProvidedDataFn
        let getStatus: GetStatusFn

        private nonisolated(unsafe) static let handle = dlopen(
            "/System/Library/PrivateFrameworks/AppleIDAuthSupport.framework/AppleIDAuthSupport",
            RTLD_NOW
        )

        static func load() throws -> AppleIDAuthSupportAPI {
            guard let handle else {
                throw HostCommands.Failure(message: "AppleIDAuthSupport is unavailable")
            }
            func symbol<T>(_ name: String, as _: T.Type) throws -> T {
                guard let pointer = dlsym(handle, name) else {
                    throw HostCommands.Failure(message: "Missing AppleIDAuthSupport symbol: \(name)")
                }
                return unsafeBitCast(pointer, to: T.self)
            }
            return try AppleIDAuthSupportAPI(
                create: symbol("AppleIDAuthSupportCreate", as: CreateFn.self),
                authenticate: symbol("AppleIDAuthSupportAuthenticate", as: AuthenticateFn.self),
                copyProvidedData: symbol("AppleIDAuthSupportCopyProvidedData", as: CopyProvidedDataFn.self),
                getStatus: symbol("AppleIDAuthSupportGetStatus", as: GetStatusFn.self)
            )
        }
    }

    // MARK: - Anisette

    /// What identifies a device in one request to Apple.
    nonisolated struct AnisetteIdentity: Sendable {
        let headers: [String: String]
        let deviceID: String
        let clientInfo: String
        /// The description of a Mac, for services that serve no other device.
        let macClientInfo: String
    }

    nonisolated protocol AnisetteProvider: Sendable {
        /// What to do when Apple keeps rejecting the device.
        var rejectionAdvice: String? { get }

        func fetchIdentity() async throws -> AnisetteIdentity
        func sync(simData: Data) async throws
        func reprovision() async throws
        func switchAuthURL(using urlSwitchData: String, altDSID: String?) async -> URL?
    }

    /// The virtual Mac of a user in a container, which the Xcode of the container uses too.
    final nonisolated class VirtualMacAnisette: AnisetteProvider {
        let rejectionAdvice: String? = """
        Apple rejected the virtual Mac. Try again, or use another server with "swipterm xcode account server <address>".
        """

        private let runtime: DarwinRuntime
        private let user: String

        init(runtime: DarwinRuntime, user: String) {
            self.runtime = runtime
            self.user = user
        }

        func fetchIdentity() async throws -> AnisetteIdentity {
            var headers = try await runtime.virtualMacHeaders(of: user)
            guard let deviceID = headers.removeValue(forKey: "X-Mme-Device-Id"),
                  let clientInfo = headers.removeValue(forKey: "X-MMe-Client-Info")
            else {
                throw HostCommands.Failure(message: "Incomplete Anisette data")
            }
            return AnisetteIdentity(headers: headers, deviceID: deviceID, clientInfo: clientInfo, macClientInfo: clientInfo)
        }

        /// Anisette servers have no common way to synchronize. Registering the Mac again does as well.
        func sync(simData _: Data) async throws {
            try await reprovision()
        }

        func reprovision() async throws {
            _ = try await runtime.virtualMacHeaders(of: user, renewing: true)
        }

        func switchAuthURL(using _: String, altDSID _: String?) async -> URL? {
            nil
        }
    }

    /// The device’s own identity, which akd keeps to entitled processes.
    final nonisolated class SystemAnisette: AnisetteProvider, @unchecked Sendable {
        static let isAvailable = AppEntitlements.value(for: "com.apple.authkit.client.private") as? Bool == true

        private static let authKitLoaded = dlopen(
            "/System/Library/PrivateFrameworks/AuthKit.framework/AuthKit",
            RTLD_NOW
        ) != nil

        let rejectionAdvice: String? = nil

        private let controller: NSObject
        private let deviceID: String
        private let clientInfo: String?

        init() throws {
            guard Self.authKitLoaded,
                  let controllerClass = NSClassFromString("AKAnisetteProvisioningController") as? NSObject.Type
            else {
                throw HostCommands.Failure(message: "AuthKit Anisette is unavailable")
            }
            controller = controllerClass.init()
            let device = NSClassFromString("AKDevice").flatMap {
                unsafeBitCast($0 as AnyObject, to: (any AuthKitDeviceClass).self).currentDevice()
            }.map {
                unsafeBitCast($0 as AnyObject, to: (any AuthKitDeviceObject).self)
            }
            deviceID = device?.uniqueDeviceIdentifier().flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? UUID().uuidString
            clientInfo = device?.serverFriendlyDescription().flatMap { $0.isEmpty ? nil : $0 }
        }

        func switchAuthURL(using urlSwitchData: String, altDSID: String?) async -> URL? {
            guard let bagClass = NSClassFromString("AKURLBag").map({
                unsafeBitCast($0 as AnyObject, to: (any AuthKitURLBagClass).self)
            }) else {
                return nil
            }
            let bagObject = altDSID.flatMap { bagClass.bag(forAltDSID: $0) } ?? bagClass.sharedBag()
            guard let bagObject else { return nil }
            let bag = unsafeBitCast(bagObject as AnyObject, to: (any AuthKitURLBagObject).self)
            let updated = await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                bag.forceUpdateBag(urlSwitchData: urlSwitchData) { ok, _ in
                    continuation.resume(returning: ok)
                }
            }
            guard updated,
                  let url = bag.basicAuthURL() as URL?,
                  url.scheme?.lowercased() == "https",
                  let host = url.host, !host.isEmpty
            else {
                return nil
            }
            return url
        }

        func fetchIdentity() async throws -> AnisetteIdentity {
            try await AnisetteIdentity(
                headers: fetchHeaders(),
                deviceID: deviceID,
                clientInfo: clientInfo ?? XcodeAccountAuth.xcodeTokenClientInfo,
                macClientInfo: XcodeAccountAuth.xcodeTokenClientInfo
            )
        }

        private func fetchHeaders() async throws -> [String: String] {
            let provider = unsafeBitCast(controller as AnyObject, to: (any AnisetteProvisioningControllerObject).self)
            return try await withCheckedThrowingContinuation { continuation in
                provider.fetchAnisetteData(provisionIfNecessary: true) { dataObject, error in
                    if let error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let dataObject else {
                        continuation.resume(throwing: HostCommands.Failure(message: "Unable to obtain Anisette data"))
                        return
                    }
                    var headers: [String: String] = [:]
                    if let raw = unsafeBitCast(NSMutableURLRequest.self as AnyObject, to: (any AuthKitRequestClass).self)
                        .anisetteHeaders(data: dataObject)
                    {
                        for (rawKey, rawValue) in raw {
                            if let key = rawKey as? String, let value = rawValue as? String, !value.isEmpty {
                                headers[key] = value
                            }
                        }
                    }
                    if headers["X-Apple-I-MD"] == nil || headers["X-Apple-I-MD-M"] == nil {
                        let anisette = unsafeBitCast(dataObject as AnyObject, to: (any AnisetteDataObject).self)
                        if let otp = anisette.oneTimePassword(), !otp.isEmpty {
                            headers["X-Apple-I-MD"] = otp
                        }
                        if let mid = anisette.machineID(), !mid.isEmpty {
                            headers["X-Apple-I-MD-M"] = mid
                        }
                        headers["X-Apple-I-MD-RINFO"] = String(anisette.routingInfo())
                    }
                    guard headers["X-Apple-I-MD"] != nil, headers["X-Apple-I-MD-M"] != nil else {
                        continuation.resume(throwing: HostCommands.Failure(message: "Incomplete Anisette data"))
                        return
                    }
                    continuation.resume(returning: headers)
                }
            }
        }

        func sync(simData: Data) async throws {
            let provider = unsafeBitCast(controller as AnyObject, to: (any AnisetteProvisioningControllerObject).self)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                provider.sync(simData: simData as NSData) { ok, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if ok {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: HostCommands.Failure(message: "Anisette synchronization failed"))
                    }
                }
            }
        }

        func reprovision() async throws {
            let provider = unsafeBitCast(controller as AnyObject, to: (any AnisetteProvisioningControllerObject).self)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                provider.erase { _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                provider.provision { ok, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if ok {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: HostCommands.Failure(message: "Anisette provisioning failed"))
                    }
                }
            }
        }
    }
#endif
