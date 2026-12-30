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
        let name: PersonNameComponents
        let alternateDSID: String
        let token: String
    }

    nonisolated struct TrustedPhoneNumber: Sendable, Decodable {
        private enum CodingKeys: String, CodingKey {
            case id
            case numberWithDialCode, obfuscatedNumber, number
        }

        let id: Int
        let displayNumber: String

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(Int.self, forKey: .id)
            displayNumber = try values.decodeIfPresent(String.self, forKey: .numberWithDialCode)
                ?? values.decodeIfPresent(String.self, forKey: .obfuscatedNumber)
                ?? values.decodeIfPresent(String.self, forKey: .number)
                ?? "Phone #\(id)"
        }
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

        private static let continuationHeaderPrefix = "x-apple-i-cont"
        private static let sessionHeaderCanonicalNames: [String: String] = [
            "scnt": "scnt",
            "x-apple-id-session-id": "X-Apple-ID-Session-Id",
        ]

        @concurrent
        static func signIn(anisette: any AnisetteProvider, prompt: any AppleDeveloperPrompt) async throws -> XcodeAccountCredentials {
            let api = try AppleIDAuthSupportAPI.shared.get()
            let (username, password) = try await prompt.credentials()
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
                do {
                    return try await resolveCredentials(
                        material: result.material,
                        directToken: result.directXcodeToken,
                        anisette: anisette,
                        clock: clock
                    )
                } catch let tokenError as TokenFetchFailure {
                    // Secondary auth endpoints may omit updated master token headers or require a fresh SRP after trust is established.
                    do {
                        let retry = try await authenticateSRP(
                            username: username,
                            password: password,
                            authURL: result.material.authURL,
                            api: api,
                            anisette: anisette,
                            clock: clock
                        )
                        if case let .authenticated(refreshed, directToken) = retry {
                            return try await resolveCredentials(
                                material: refreshed,
                                directToken: directToken,
                                anisette: anisette,
                                clock: clock
                            )
                        }
                    } catch {
                        guard !(error is CancellationError), error.diagnosticMessage != tokenError.diagnosticMessage else { throw error }
                        throw DarwinError(.appleAuthFailed, "\(tokenError.diagnosticMessage)\n\(error.diagnosticMessage)", underlying: error)
                    }
                    throw tokenError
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
                name: material.name,
                alternateDSID: material.alternateDSID,
                token: token
            )
        }

        // MARK: - SRP & App Token Exchange

        private struct MasterTokenMaterial: Sendable {
            var username: String
            let name: PersonNameComponents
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
            var attempt = 1
            while true {
                try Task.checkCancellation()
                let identity = try await anisette.fetchIdentity()
                try Task.checkCancellation()
                let step = try await performSRP(
                    username: username, password: password, authURL: authURL,
                    identity: identity, clock: clock, api: api
                )
                try Task.checkCancellation()

                if try await retryAuthentication(
                    step.status,
                    attempt: attempt,
                    authURL: &authURL,
                    stage: .srp,
                    anisette: anisette
                ) {
                    attempt += 1
                    continue
                }

                if step.status.hsc == 409, !step.status.isServiceFailure {
                    guard let material = step.material else {
                        throw DarwinError(.appleAuthFailed, step.status.failureMessage(stage: "Apple Account 2FA challenge incomplete"))
                    }
                    clock.observe(step.status.httpResponse)
                    return .twoFactorRequired(material, authMethod: step.status.au)
                }

                if step.succeeded, !step.status.failed, let material = step.material {
                    clock.observe(step.status.httpResponse)
                    return .authenticated(material, directToken: step.directXcodeToken)
                }

                throw DarwinError(.appleAuthFailed, step.status.failureMessage(stage: "Apple Account SRP sign-in failed"))
            }
        }

        private struct SRPStepResult: Sendable {
            let succeeded: Bool
            let status: GSAStatus
            let material: MasterTokenMaterial?
            let directXcodeToken: String?
        }

        private static func performSRP(
            username: String,
            password: String,
            authURL: URL,
            identity: AnisetteIdentity,
            clock: ServerClock,
            api: AppleIDAuthSupportAPI
        ) async throws -> SRPStepResult {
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
            var createError: Unmanaged<CFError>?
            guard let authData = api.create(0, options as CFDictionary, &createError) else {
                let status = GSAStatus(error: createError?.takeRetainedValue())
                throw DarwinError(.appleAuthFailed, status.failureMessage(stage: "AppleIDAuthSupportCreate failed"))
            }
            defer { Unmanaged<AnyObject>.fromOpaque(authData).release() }

            let succeeded: Bool
            var status: GSAStatus
            if let userAgent = identity.userAgent, let transport = api.virtualMac {
                (succeeded, status) = try await transport.authenticate(
                    authData, url: authURL, clientInfo: identity.clientInfo, userAgent: userAgent, headers: metadata.headers
                )
            } else {
                nonisolated(unsafe) let context = authData
                (succeeded, status) = await runBlocking {
                    var authError: Unmanaged<CFError>?
                    let authenticated = api.authenticate(context, authURL as CFURL, &authError) != 0
                    let statusDict = api.getStatus(context)?.takeUnretainedValue() as? [String: Any]
                    return (authenticated, GSAStatus(dictionary: statusDict, error: authError?.takeRetainedValue()))
                }
            }

            // AppleIDAuthSupportCopyProvidedData takes Boolean serverProvided (1 = spd, 0 = cpd).
            let spd = api.copyProvidedData(authData, 1)?.takeRetainedValue() as? [String: Any]
            let material: MasterTokenMaterial?
            if succeeded || status.hsc == 409 {
                do {
                    material = try extractMasterTokenMaterial(from: spd, fallbackUsername: username, authURL: authURL)
                } catch {
                    status.details.append(error.diagnosticMessage)
                    material = nil
                }
            } else {
                material = nil
            }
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
        ) throws -> MasterTokenMaterial {
            guard let spd else { throw DarwinError(.appleAuthFailed, "AppleIDAuthSupport returned no server-provided data") }
            func required<Value: Collection>(_ key: String) throws -> Value {
                guard let value = spd[key] as? Value, !value.isEmpty else {
                    throw DarwinError(.appleAuthFailed, "Missing or invalid AppleIDAuthSupport field: \(key)")
                }
                return value
            }
            let canonicalUsername = (spd["acname"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? fallbackUsername
            let tokens = spd["t"] as? [String: Any]
            let hbToken = (tokens?["com.apple.gs.idms.hb"] as? [String: Any])?["token"] as? String
            return try MasterTokenMaterial(
                username: canonicalUsername,
                name: PersonNameComponents(givenName: spd["fn"] as? String, familyName: spd["ln"] as? String),
                alternateDSID: required("adsid"),
                gsIdmsToken: required("GsIdmsToken"),
                sessionKey: required("sk"),
                encryptedSessionKey: required("c"),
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
            var gatewayRetries = 0
            var attempt = 1

            while true {
                try Task.checkCancellation()
                let step = try await performAppTokenFetch(
                    material: material,
                    authURL: authURL,
                    identity: anisette.fetchIdentity(),
                    clock: clock
                )
                try Task.checkCancellation()
                if let code = step.status.httpResponse?.statusCode, (502 ... 504).contains(code), gatewayRetries < 2 {
                    gatewayRetries += 1
                    try await Task.sleep(seconds: TimeInterval(gatewayRetries))
                    continue
                }
                if step.status.isServiceFailure {
                    throw DarwinError(.appleAuthFailed, step.status.failureMessage(stage: "Xcode token request failed"))
                }
                if try await retryAuthentication(
                    step.status,
                    attempt: attempt,
                    authURL: &authURL,
                    stage: .appTokens(altDSID: material.alternateDSID),
                    anisette: anisette
                ) {
                    attempt += 1
                    continue
                }

                if let token = step.token, !token.isEmpty {
                    clock.observe(step.status.httpResponse)
                    return token
                }
                throw TokenFetchFailure(message: step.status.failureMessage(stage: "Xcode token request failed"))
            }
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
            try Task.checkCancellation()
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
            let requestBody: Data
            do {
                requestBody = try PropertyListSerialization.data(fromPropertyList: body, format: .xml, options: 0)
            } catch {
                throw (error as NSError).appleServiceFailure("Encoding the Xcode token request")
            }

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
            request.setValue(identity.userAgent ?? xcodeTokenUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/x-xml-plist", forHTTPHeaderField: "Content-Type")
            request.setValue("*/*", forHTTPHeaderField: "Accept")
            request.setValue("close", forHTTPHeaderField: "Connection")

            let response = try await AppleServiceResponse(for: request, in: session, operation: "Xcode token request")
            let plist: [String: Any]
            do {
                plist = try gsaPropertyList(response.data)
            } catch {
                var status = GSAStatus(response: response)
                if response.succeeded { status.details.append(error.diagnosticMessage) }
                return AppTokenStepResult(token: nil, status: status)
            }
            let payload = (plist["Response"] as? [String: Any]) ?? plist
            var status = GSAStatus(dictionary: plist, response: response)
            guard response.succeeded, !status.failed else {
                return AppTokenStepResult(token: nil, status: status)
            }

            guard let encrypted = payload["et"] as? Data else {
                status.details.append("Missing encrypted token data (et)")
                return AppTokenStepResult(token: nil, status: status)
            }
            do {
                let decrypted = try decryptAppTokens(encrypted, sessionKey: material.sessionKey)
                let tokens = try gsaPropertyList(decrypted)
                if let code = gsaInteger(tokens["status-code"]), code != 200 {
                    status.details.append("App token status-code=\(code)")
                    if let message = tokens["status-message"] as? String { status.details.append(message) }
                    return AppTokenStepResult(token: nil, status: status)
                }
                let apps = tokens["t"] as? [String: Any]
                let token = (apps?[xcodeServiceIdentifier] as? [String: Any])?["token"] as? String
                if token?.isEmpty != false { status.details.append("Missing token for \(xcodeServiceIdentifier)") }
                return AppTokenStepResult(token: token, status: status)
            } catch {
                status.details.append("Decoding the app token payload: \(error.diagnosticMessage)")
                return AppTokenStepResult(token: nil, status: status)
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
                throw DarwinError(.appleAuthFailed, "Encrypted app token payload is too short (\(encrypted.count) bytes)")
            }
            let start = encrypted.startIndex
            let aad = encrypted[start ..< start + 3]
            guard aad == Data("XYZ".utf8) else {
                throw DarwinError(.appleAuthFailed, "Unexpected encrypted app token header")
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

        private enum AuthenticationStage {
            case srp
            case appTokens(altDSID: String)
        }

        private enum AuthKitAction: Int {
            case reprovision = 433
            case sync = 434
            case switchURL = 435
            case retry = 436
        }

        private static func retryAuthentication(
            _ status: GSAStatus,
            attempt: Int,
            authURL: inout URL,
            stage: AuthenticationStage,
            anisette: any AnisetteProvider
        ) async throws -> Bool {
            guard !status.isServiceFailure else { return false }
            let virtualMacSRP = if case .srp = stage { anisette is VirtualMacAnisette } else { false }
            let action = virtualMacSRP && status.ec == -29004 ? .reprovision : status.hsc.flatMap(AuthKitAction.init)
            guard let action else { return false }
            guard attempt < (virtualMacSRP ? 6 : 4) else {
                if action == .reprovision, let advice = anisette.rejectionAdvice {
                    throw DarwinError(.anisetteFailed, "\(advice)\n\(status.failureMessage(stage: "Anisette provisioning"))")
                }
                return false
            }
            if virtualMacSRP { try await Task.sleep(seconds: 2) }
            try Task.checkCancellation()
            do {
                switch action {
                case .reprovision:
                    try await anisette.reprovision()
                case .sync:
                    guard let simData = status.anisetteSyncData else {
                        throw DarwinError(.anisetteFailed, "Missing or invalid X-Apple-I-MD-DATA")
                    }
                    try await anisette.sync(simData: simData)
                case .switchURL:
                    guard let switchData = status.urlSwitchData, !switchData.isEmpty else {
                        throw DarwinError(.appleAuthFailed, "Missing X-Apple-I-Data")
                    }
                    if let directURL = validatedHTTPSURL(from: switchData) {
                        authURL = directURL
                    } else {
                        let altDSID: String? = if case let .appTokens(id) = stage { id } else { nil }
                        guard let url = try await anisette.switchAuthURL(using: switchData, altDSID: altDSID) else { return false }
                        authURL = url
                    }
                case .retry:
                    break
                }
                return true
            } catch {
                guard !(error is CancellationError) else { throw error }
                throw DarwinError(.appleAuthFailed, "\(status.failureMessage(stage: "Apple Account authentication"))\n\(error.diagnosticMessage)", underlying: error)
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
            prompt: any AppleDeveloperPrompt
        ) async throws -> TwoFactorOutcome {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 60
            configuration.timeoutIntervalForResource = 120
            let session = URLSession(configuration: configuration)
            defer { session.invalidateAndCancel() }

            var continuationHeaders: [String: String] = [:]
            var sessionHeaders: [String: String] = [:]

            let validateCodeURL = initialMaterial.authURL.appendingPathComponent("validate")
            var action: VerificationAction = authMethod == "secondaryAuth" ? .sms : .resend
            var sentToDevices = false
            var deviceFailure: VerificationFailure?
            while true {
                try Task.checkCancellation()
                switch action {
                case .sms:
                    do {
                        return try await completeSMSTwoFactor(
                            material: initialMaterial,
                            anisette: anisette,
                            clock: clock,
                            session: session,
                            continuationHeaders: &continuationHeaders,
                            sessionHeaders: &sessionHeaders,
                            prompt: prompt
                        )
                    } catch {
                        guard let deviceFailure, !(error is CancellationError) else { throw error }
                        throw DarwinError(.appleAuthFailed, "\(deviceFailure.message)\n\(error.diagnosticMessage)", underlying: error)
                    }
                case .resend:
                    do {
                        try await performGSAHTTPRequest(
                            operation: "Trusted device verification request",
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
                    } catch let failure as VerificationFailure where !sentToDevices {
                        deviceFailure = failure
                        action = .sms
                        continue
                    }
                    sentToDevices = true
                    try await prompt.verificationCodeSent(to: nil)
                    action = try await prompt.verificationCode(allowSMS: true, incorrect: false)
                case let .code(code):
                    do {
                        let response = try await performGSAHTTPRequest(
                            operation: "Trusted device verification",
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
                        return applySecondaryAuthHeaders(from: response.http, to: initialMaterial)
                    } catch let failure as VerificationFailure where failure.incorrectCode {
                        action = try await prompt.verificationCode(allowSMS: true, incorrect: true)
                    }
                }
            }
        }

        private struct SMSOptions: Decodable {
            let trustedPhoneNumbers: [TrustedPhoneNumber]
        }

        private static func completeSMSTwoFactor(
            material initialMaterial: MasterTokenMaterial,
            anisette: any AnisetteProvider,
            clock: ServerClock,
            session: URLSession,
            continuationHeaders: inout [String: String],
            sessionHeaders: inout [String: String],
            prompt: any AppleDeveloperPrompt
        ) async throws -> TwoFactorOutcome {
            let authResponse = try await performGSAHTTPRequest(
                operation: "SMS verification setup",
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

            let phones = try authResponse.decode(SMSOptions.self).trustedPhoneNumbers
            guard !phones.isEmpty else {
                throw authResponse.failure("No trusted phone numbers are available")
            }

            let selectedPhone: TrustedPhoneNumber = if phones.count == 1 {
                phones[0]
            } else {
                try await prompt.choosePhoneNumber(phones)
            }

            func sendCode() async throws {
                let requestBody = try JSONSerialization.data(withJSONObject: [
                    "phoneNumber": ["id": selectedPhone.id],
                    "mode": "sms",
                ])
                try await performGSAHTTPRequest(
                    operation: "SMS verification request",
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
            }

            if phones.count > 1 || authResponse.http.statusCode != 201 {
                try await sendCode()
            }
            var incorrect = false
            while true {
                try Task.checkCancellation()
                if !incorrect {
                    try await prompt.verificationCodeSent(to: selectedPhone)
                }
                let code: String
                switch try await prompt.verificationCode(allowSMS: false, incorrect: incorrect) {
                case .resend, .sms:
                    try await sendCode()
                    incorrect = false
                    continue
                case let .code(value):
                    code = value
                }

                let verifyBody = try JSONSerialization.data(withJSONObject: [
                    "phoneNumber": ["id": selectedPhone.id],
                    "securityCode": ["code": code],
                    "mode": "sms",
                ])
                do {
                    let response = try await performGSAHTTPRequest(
                        operation: "SMS verification",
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
                    return applySecondaryAuthHeaders(from: response.http, to: initialMaterial)
                } catch let failure as VerificationFailure where failure.incorrectCode {
                    incorrect = true
                }
            }
        }

        private struct VerificationFailure: LocalizedError {
            let message: String
            let incorrectCode: Bool

            var errorDescription: String? { message }
        }

        @discardableResult
        private static func performGSAHTTPRequest(
            operation: String,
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
        ) async throws -> AppleServiceResponse {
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
            request.setValue(identity.userAgent, forHTTPHeaderField: "User-Agent")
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

            let response = try await AppleServiceResponse(for: request, in: session, operation: operation)
            for (rawKey, rawValue) in response.http.allHeaderFields {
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
            let plist: [String: Any]?
            if response.succeeded, accept == "application/x-plist", !response.data.isEmpty {
                do {
                    plist = try gsaPropertyList(response.data)
                } catch {
                    throw response.failure(error.diagnosticMessage)
                }
            } else {
                plist = try? gsaPropertyList(response.data)
            }
            let status = GSAStatus(dictionary: plist, response: response)
            guard response.succeeded, !status.failed else {
                let message = status.failureMessage(stage: operation)
                if status.isServiceFailure { throw DarwinError(.appleAuthFailed, message) }
                throw VerificationFailure(
                    message: message,
                    incorrectCode: status.ec == AppleServiceResponse.invalidSecurityCodeError || response.incorrectVerificationCode
                )
            }
            clock.observe(response.http)
            return response
        }

        // AKMasterToken only accepts an update when all three headers are present; token headers encode
        // base64("<name>:<token>[:<metadata>]"), where <name> is the token name rather than altDSID.
        private static func applySecondaryAuthHeaders(
            from response: HTTPURLResponse,
            to initialMaterial: MasterTokenMaterial
        ) -> TwoFactorOutcome {
            var material = initialMaterial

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

            return TwoFactorOutcome(material: material, directXcodeToken: directXcodeToken)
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
            headers["X-Apple-Client-App-Name"] = "Xcode"
            headers["X-Apple-I-Client-Bundle-Id"] = "com.apple.dt.Xcode"
            headers["X-Apple-App-Info"] = xcodeServiceIdentifier
            headers["X-Xcode-Version"] = "27.0 (27A5218g)"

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
            cpd["capp"] = "Xcode"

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
    }

    private nonisolated func runBlocking<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: work())
            }
        }
    }

    // MARK: - GSA Status

    private nonisolated func gsaPropertyList(_ data: Data) throws -> [String: Any] {
        let value: Any
        do {
            value = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw (error as NSError).appleServiceFailure("Decoding the GrandSlam property list")
        }
        guard let plist = value as? [String: Any] else {
            throw DarwinError(.appleAuthFailed, "Expected a property list dictionary")
        }
        return plist
    }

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
        let au: String?
        let anisetteSyncData: Data?
        let urlSwitchData: String?
        var details: [String] = []

        var failed: Bool {
            if let httpResponse, !(200 ..< 300).contains(httpResponse.statusCode) { return true }
            if let hsc, hsc != 0, !(200 ..< 300).contains(hsc) { return true }
            return (ec ?? 0) != 0
        }

        var isServiceFailure: Bool {
            [httpResponse?.statusCode, hsc].contains { $0 == 429 || (500 ..< 600).contains($0 ?? 0) }
        }

        func failureMessage(stage: String) -> String {
            var tags: [String] = []
            if let httpResponse { tags.append(httpResponse.responseSummary) }
            if let hsc { tags.append("hsc=\(hsc)") }
            if let ec, ec != 0 { tags.append("ec=\(ec)") }
            if let sec, sec != 0 { tags.append("sec=\(sec)") }
            let prefix = tags.isEmpty ? stage : "\(stage) (\(tags.joined(separator: ", ")))"
            return ([prefix] + details).joined(separator: "\n")
        }

        init(dictionary: [String: Any]? = nil, response: AppleServiceResponse) {
            self.init(dictionary: dictionary, http: response.http)
            details += response.errors.map(\.message)
        }

        init(dictionary: [String: Any]? = nil, http response: HTTPURLResponse? = nil, error: CFError? = nil) {
            let payload = (dictionary?["Response"] as? [String: Any]) ?? dictionary
            var status = (payload?["Status"] as? [String: Any]) ?? (dictionary?["Status"] as? [String: Any]) ?? payload ?? [:]
            var http = response
            let causes = (error as Error? as NSError?)?.appleServiceDiagnostics ?? []
            for (current, message) in causes {
                if http == nil {
                    http = current.userInfo.values.first { $0 is HTTPURLResponse } as? HTTPURLResponse
                }
                if let fields = current.userInfo["Status"] as? [String: Any] {
                    status.merge(fields) { value, _ in value }
                }
                details.append(message)
            }

            httpResponse = http
            let headerHSC = http.flatMap { (433 ... 436).contains($0.statusCode) ? $0.statusCode : nil }
            hsc = gsaInteger(status["hsc"]) ?? headerHSC
            ec = gsaInteger(status["ec"])
            sec = gsaInteger(status["sec"])
            au = status["au"] as? String
            if let raw = status["X-Apple-I-MD-DATA"] as? Data {
                anisetteSyncData = raw
            } else if let encoded = (status["X-Apple-I-MD-DATA"] as? String)
                ?? http?.value(forHTTPHeaderField: "X-Apple-I-MD-DATA")
            {
                anisetteSyncData = Data(base64Encoded: encoded)
            } else {
                anisetteSyncData = nil
            }
            urlSwitchData = (status["X-Apple-I-Data"] as? String)
                ?? http?.value(forHTTPHeaderField: "X-Apple-I-Data")
            for key in ["ed", "em"] {
                if let text = status[key] as? String, !text.isEmpty, !details.contains(text) {
                    details.insert(text, at: 0)
                }
            }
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
            guard let response, (200 ..< 300).contains(response.statusCode),
                  let rawDate = response.value(forHTTPHeaderField: "Date")?.trimmingCharacters(in: .whitespacesAndNewlines),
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

    @objc private nonisolated protocol AppleIDAuthSession: URLSessionDelegate {
        @objc(setURLSession:)
        func setSession(_ session: URLSession)

        @objc(requestWithURL:data:clientInfo:proxiedClientInfo:companionClientInfo:appleITeamId:appleIClientId:additionalHeaders:)
        func request(
            url: URL, data: CFDictionary, clientInfo: String, proxiedClientInfo: String?, companionClientInfo: String?,
            teamID: String?, clientID: String?, additionalHeaders: [String: String]
        ) -> (any AppleIDAuthRequest)?

        func invalidateAndCancel()
    }

    @objc private nonisolated protocol AppleIDAuthRequest {
        var task: URLSessionDataTask { get }
        var sema: DispatchSemaphore { get }
        var data: Data? { get }
        var error: NSError? { get }
    }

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
        let virtualMac: VirtualMacSRP?

        /// AppleIDAuthSupportAuthenticate only forwards X- headers. AIASSession preserves the
        /// framework's trust checks while its URLSessionConfiguration supplies the Mac's User-Agent.
        struct VirtualMacSRP {
            typealias Step = @convention(c) (
                UnsafeMutableRawPointer, CFDictionary?, UnsafeMutablePointer<Unmanaged<CFDictionary>?>,
                UnsafeMutablePointer<Unmanaged<CFError>?>
            ) -> UInt8
            typealias State = @convention(c) (UnsafeMutableRawPointer) -> UInt8

            let sessionClass: NSObject.Type
            let step: Step
            let isDone: State
            let success: State

            func authenticate(
                _ authData: UnsafeMutableRawPointer, url: URL, clientInfo: String, userAgent: String, headers: [String: String]
            ) async throws -> (Bool, GSAStatus) {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.timeoutIntervalForRequest = 60
                configuration.timeoutIntervalForResource = 120
                configuration.httpAdditionalHeaders = ["User-Agent": userAgent]

                var payload: [String: Any]?
                var http: HTTPURLResponse?
                var error: Unmanaged<CFError>?
                while isDone(authData) == 0 {
                    try Task.checkCancellation()
                    var output: Unmanaged<CFDictionary>?
                    let advanced = step(authData, payload as CFDictionary?, &output, &error)
                    guard let data = output?.takeRetainedValue(), advanced != 0 else { break }

                    let session = unsafeBitCast(sessionClass.init(), to: (any AppleIDAuthSession).self)
                    session.setSession(URLSession(configuration: configuration, delegate: session, delegateQueue: nil))
                    defer { session.invalidateAndCancel() }
                    guard let request = session.request(
                        url: url, data: data, clientInfo: clientInfo, proxiedClientInfo: nil, companionClientInfo: nil,
                        teamID: nil, clientID: nil, additionalHeaders: headers
                    ) else {
                        throw DarwinError(.appleAuthFailed, "AppleIDAuthSupport could not create the SRP request")
                    }
                    let task = request.task
                    let completion = request.sema
                    await withTaskCancellationHandler {
                        task.resume()
                        await runBlocking { completion.wait() }
                    } onCancel: {
                        task.cancel()
                    }
                    try Task.checkCancellation()
                    if let error = request.error { throw error.appleServiceFailure("Apple Account SRP sign-in") }
                    http = task.response as? HTTPURLResponse
                    do {
                        let plist = try gsaPropertyList(request.data ?? Data())
                        let status = GSAStatus(dictionary: plist, http: http)
                        guard let response = plist["Response"] as? [String: Any],
                              !status.isServiceFailure, !status.failed || status.hsc == 409
                        else { return (false, status) }
                        payload = response
                    } catch {
                        var status = GSAStatus(http: http)
                        if !status.failed { status.details.append(error.diagnosticMessage) }
                        return (false, status)
                    }
                }
                return (success(authData) != 0, GSAStatus(dictionary: payload, http: http, error: error?.takeRetainedValue()))
            }
        }

        static let shared = Result<AppleIDAuthSupportAPI, any Error> {
            let path = "/System/Library/PrivateFrameworks/AppleIDAuthSupport.framework/AppleIDAuthSupport"
            guard let handle = dlopen(path, RTLD_NOW) else {
                throw DarwinError(.appleAuthFailed, dlerror().map { String(cString: $0) } ?? "dlopen failed for \(path)")
            }
            func symbol<T>(_ name: String, as _: T.Type) throws -> T {
                guard let pointer = dlsym(handle, name) else {
                    throw DarwinError(.appleAuthFailed, dlerror().map { String(cString: $0) } ?? "Missing AppleIDAuthSupport symbol: \(name)")
                }
                return unsafeBitCast(pointer, to: T.self)
            }
            let virtualMac: VirtualMacSRP? = if let sessionClass = NSClassFromString("AIASSession") as? NSObject.Type,
                                                sessionClass.instancesRespond(to: #selector(AppleIDAuthSession.request)),
                                                sessionClass.instancesRespond(to: #selector(AppleIDAuthSession.setSession)),
                                                let requestClass = NSClassFromString("AIASRequest") as? NSObject.Type,
                                                requestClass.instancesRespond(to: #selector(getter: AppleIDAuthRequest.sema))
            {
                try? VirtualMacSRP(
                    sessionClass: sessionClass,
                    step: symbol("AppleIDAuthSupportStep", as: VirtualMacSRP.Step.self),
                    isDone: symbol("AppleIDAuthSupportIsDone", as: VirtualMacSRP.State.self),
                    success: symbol("AppleIDAuthSupportSuccess", as: VirtualMacSRP.State.self)
                )
            } else {
                nil
            }
            return try AppleIDAuthSupportAPI(
                create: symbol("AppleIDAuthSupportCreate", as: CreateFn.self),
                authenticate: symbol("AppleIDAuthSupportAuthenticate", as: AuthenticateFn.self),
                copyProvidedData: symbol("AppleIDAuthSupportCopyProvidedData", as: CopyProvidedDataFn.self),
                getStatus: symbol("AppleIDAuthSupportGetStatus", as: GetStatusFn.self),
                virtualMac: virtualMac
            )
        }
    }

    // MARK: - Anisette

    /// What identifies a device in one request to Apple.
    nonisolated struct AnisetteIdentity: Sendable {
        let headers: [String: String]
        let deviceID: String
        let clientInfo: String
        let userAgent: String?
        /// The description of a Mac, for services that serve no other device.
        let macClientInfo: String

        init(headers: [String: String], deviceID: String, clientInfo: String, macClientInfo: String, userAgent: String? = nil) {
            var headers = headers
            let serial = headers["X-Apple-I-SRL-NO"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            headers["X-Apple-I-SRL-NO"] = serial.isEmpty || serial == "0" ? "C02000000000" : serial
            self.headers = headers
            self.deviceID = deviceID
            self.clientInfo = clientInfo
            self.macClientInfo = macClientInfo
            self.userAgent = userAgent.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    nonisolated protocol AnisetteProvider: Sendable {
        /// What to do when Apple keeps rejecting the device.
        var rejectionAdvice: String? { get }

        func fetchIdentity() async throws -> AnisetteIdentity
        func sync(simData: Data) async throws
        func reprovision() async throws
        func switchAuthURL(using urlSwitchData: String, altDSID: String?) async throws -> URL?
    }

    /// The virtual Mac of a user in a container, which the Xcode of the container uses too.
    final nonisolated class VirtualMacAnisette: AnisetteProvider {
        let rejectionAdvice: String? = String(localized: "Apple rejected the virtual Mac. Try again or choose a different Anisette server.")

        private let runtime: DarwinRuntime
        private let user: String

        init(runtime: DarwinRuntime, user: String) {
            self.runtime = runtime
            self.user = user
        }

        func fetchIdentity() async throws -> AnisetteIdentity {
            var headers = try await runtime.virtualMacHeaders(of: user)
            guard let deviceID = headers.removeValue(forKey: "X-Mme-Device-Id"), !deviceID.isEmpty else {
                throw DarwinError(.anisetteFailed, "Anisette data is missing X-Mme-Device-Id")
            }
            guard let clientInfo = headers.removeValue(forKey: "X-MMe-Client-Info"), !clientInfo.isEmpty else {
                throw DarwinError(.anisetteFailed, "Anisette data is missing X-MMe-Client-Info")
            }
            guard clientInfo.contains("<Mac OS X;"), clientInfo.contains("com.apple.akd/1.0"),
                  !clientInfo.localizedCaseInsensitiveContains("Xcode")
            else {
                throw DarwinError(.anisetteFailed, "Invalid virtual Mac X-MMe-Client-Info")
            }
            let userAgent = headers.removeValue(forKey: "User-Agent")?.trimmingCharacters(in: .whitespacesAndNewlines)
            return AnisetteIdentity(
                headers: headers, deviceID: deviceID, clientInfo: clientInfo, macClientInfo: clientInfo, userAgent: userAgent
            )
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

        private static let controllerClass = Result<NSObject.Type, any Error> {
            let path = "/System/Library/PrivateFrameworks/AuthKit.framework/AuthKit"
            guard dlopen(path, RTLD_NOW) != nil else {
                throw DarwinError(.anisetteFailed, dlerror().map { String(cString: $0) } ?? "dlopen failed for \(path)")
            }
            guard let controllerClass = NSClassFromString("AKAnisetteProvisioningController") as? NSObject.Type else {
                throw DarwinError(.anisetteFailed, "AuthKit is missing AKAnisetteProvisioningController")
            }
            return controllerClass
        }

        let rejectionAdvice: String? = nil

        private let controller: NSObject
        private let deviceID: String
        private let clientInfo: String?

        init() throws {
            controller = try Self.controllerClass.get().init()
            let device = NSClassFromString("AKDevice").flatMap {
                unsafeBitCast($0 as AnyObject, to: (any AuthKitDeviceClass).self).currentDevice()
            }.map {
                unsafeBitCast($0 as AnyObject, to: (any AuthKitDeviceObject).self)
            }
            deviceID = device?.uniqueDeviceIdentifier().flatMap { $0.isEmpty ? nil : $0.uppercased() } ?? UUID().uuidString
            clientInfo = device?.serverFriendlyDescription().flatMap {
                $0.isEmpty || $0.localizedCaseInsensitiveContains("Xcode") ? nil : $0
            }
        }

        func switchAuthURL(using urlSwitchData: String, altDSID: String?) async throws -> URL? {
            guard let bagClass = NSClassFromString("AKURLBag").map({
                unsafeBitCast($0 as AnyObject, to: (any AuthKitURLBagClass).self)
            }) else {
                return nil
            }
            let bagObject = altDSID.flatMap { bagClass.bag(forAltDSID: $0) } ?? bagClass.sharedBag()
            guard let bagObject else { return nil }
            let bag = unsafeBitCast(bagObject as AnyObject, to: (any AuthKitURLBagObject).self)
            let updated = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Bool, any Error>) in
                bag.forceUpdateBag(urlSwitchData: urlSwitchData) { ok, error in
                    if let error {
                        continuation.resume(throwing: error.appleServiceFailure("AKURLBag update"))
                    } else {
                        continuation.resume(returning: ok)
                    }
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
                        continuation.resume(throwing: error.appleServiceFailure("Fetching Anisette data"))
                        return
                    }
                    guard let dataObject else {
                        continuation.resume(throwing: DarwinError(.anisetteFailed, "Unable to obtain Anisette data"))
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
                    let missing = ["X-Apple-I-MD", "X-Apple-I-MD-M"].filter { headers[$0] == nil }
                    guard missing.isEmpty else {
                        continuation.resume(throwing: DarwinError(.anisetteFailed, "Anisette data is missing \(missing.joined(separator: ", "))"))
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
                        continuation.resume(throwing: error.appleServiceFailure("Anisette synchronization"))
                    } else if ok {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: DarwinError(.anisetteFailed, "Anisette synchronization failed"))
                    }
                }
            }
        }

        func reprovision() async throws {
            let provider = unsafeBitCast(controller as AnyObject, to: (any AnisetteProvisioningControllerObject).self)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                provider.erase { _, error in
                    if let error {
                        continuation.resume(throwing: error.appleServiceFailure("Erasing Anisette data"))
                    } else {
                        continuation.resume()
                    }
                }
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                provider.provision { ok, error in
                    if let error {
                        continuation.resume(throwing: error.appleServiceFailure("Anisette provisioning"))
                    } else if ok {
                        continuation.resume()
                    } else {
                        continuation.resume(throwing: DarwinError(.anisetteFailed, "Anisette provisioning failed"))
                    }
                }
            }
        }
    }
#endif
