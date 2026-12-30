#if DEBUG || SIDELOAD
    import CommonCrypto
    import CoreFoundation
    import CryptoKit
    import Foundation
    import SRP

    nonisolated enum VerificationAction: Sendable {
        case code(String)
        case resend
        case sms
    }

    nonisolated protocol AppleDeveloperPrompt: Sendable {
        func credentials() async throws -> (account: String, password: String)
        func verificationCodeSent(to phone: TrustedPhoneNumber?) async throws
        func verificationCode(allowSMS: Bool, incorrect: Bool) async throws -> VerificationAction
        func choosePhoneNumber(_ phones: [TrustedPhoneNumber]) async throws -> TrustedPhoneNumber
    }

    nonisolated extension HTTPURLResponse {
        var responseSummary: String {
            var status = "HTTP \(statusCode)"
            if statusCode >= 400 { status += " \(HTTPURLResponse.localizedString(forStatusCode: statusCode))" }
            return [status, mimeType, url?.host].compactMap { $0 }.joined(separator: ", ")
        }
    }

    nonisolated extension NSError {
        /// Authentication frameworks can include the request or response in NSDebugDescription.
        var appleServiceDiagnostics: [(cause: NSError, message: String)] {
            var result: [(cause: NSError, message: String)] = []
            var cause: NSError? = self
            while let error = cause, !result.contains(where: { $0.cause === error }) {
                var details = [error.localizedDescription]
                let fields = [
                    error.userInfo[kCFErrorDescriptionKey as String] as? String,
                    error.localizedFailureReason, error.localizedRecoverySuggestion,
                ]
                for case let text? in fields where !text.isEmpty && !details.contains(text) {
                    details.append(text)
                }
                var message = "\(error.domain) \(error.code): \(details.joined(separator: "\n"))"
                if let url = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
                    let location = url.diagnosticLocation
                    message = message.replacingOccurrences(of: url.absoluteString, with: location)
                    if !message.contains(location) { message += "\n\(location)" }
                }
                result.append((error, message))
                cause = error.userInfo[NSUnderlyingErrorKey] as? NSError
            }
            return result
        }

        func appleServiceFailure(_ operation: String) -> DarwinError {
            DarwinError(.appleAuthFailed, ([operation] + appleServiceDiagnostics.map(\.message)).joined(separator: "\n"), underlying: self)
        }
    }

    nonisolated struct AppleServiceResponse: Sendable {
        static let invalidSecurityCodeError = -21669

        let data: Data
        let http: HTTPURLResponse
        let operation: String
        let succeeded: Bool
        let errors: [ServiceError]

        struct ServiceError: Sendable {
            let code: String?
            let message: String

            init?(_ fields: [String: Any], context: [String: Any] = [:]) {
                let number = (fields["error"] as? NSNumber).flatMap { CFGetTypeID($0) == CFBooleanGetTypeID() ? nil : $0 }
                let value = fields["resultCode"] ?? fields["code"]
                let identifier = (value as? String) ?? (value as? Int).map(String.init) ?? number?.stringValue
                guard identifier != "0" else { return nil }
                code = identifier.flatMap(Self.diagnosticText)
                let keys = ["error", "title", "message", "detail", "description", "resultString", "userString", "error_description"]
                let values = keys.compactMap { (fields[$0] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) }
                guard code != nil || values.contains(where: { !$0.isEmpty }) else { return nil }
                var details: [String] = []
                if let code { details.append("code=\(code)") }
                let messages = values + keys.compactMap { context[$0] as? String }
                for text in messages.compactMap(Self.diagnosticText) where !details.contains(text) {
                    details.append(text)
                }
                message = details.joined(separator: ": ")
            }

            init?(plainText data: Data) {
                guard data.count <= 1024, let body = String(data: data, encoding: .utf8),
                      let text = Self.diagnosticText(body), text.contains(where: \.isLetter),
                      text.contains(where: \.isWhitespace) || text.contains(where: { !$0.isASCII }),
                      text.rangeOfCharacter(from: .controlCharacters) == nil,
                      text.rangeOfCharacter(from: CharacterSet(charactersIn: "<>{}[]=@\"")) == nil,
                      text.range(of: #"(?i)\S{32,}|\d{6,}|cookie|token|password|secret|authorization|x-apple-|scnt"#,
                                 options: .regularExpression) == nil
                else { return nil }
                code = nil
                message = text
            }

            private static func diagnosticText(_ value: String) -> String? {
                let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty, !text.hasPrefix("{"),
                      text.range(of: #"(?i)<(?:!doctype\s+html|html|head|body)\b"#, options: .regularExpression) == nil
                else { return nil }
                let headers = #"(?i)\b((?:set-cookie|cookie|authorization|x-apple-[\w-]+|scnt)[ \t]*[:=][ \t]*)[^\r\n]+"#
                let name = #"(?:[\w-]*token|password|secret|session[-_]?id|(?:verification|security)[-_ ]?code)"#
                let secrets = #"(?i)(\b(?:bearer|basic)[ \t]+|\b\#(name)["']?[ \t]*[:=][ \t]*)(?:"[^"]*"|'[^']*'|[^\s,;&]+)"#
                return text
                    .replacingOccurrences(of: headers, with: "$1[redacted]", options: .regularExpression)
                    .replacingOccurrences(of: secrets, with: "$1[redacted]", options: .regularExpression)
            }
        }

        init(
            for request: URLRequest, in session: URLSession, operation: String,
            accepting additionalStatus: Int? = nil, delegate: (any URLSessionTaskDelegate)? = nil
        ) async throws {
            self.operation = operation
            let response: URLResponse
            do {
                (data, response) = try await session.data(for: request, delegate: delegate)
            } catch {
                try Task.checkCancellation()
                throw (error as NSError).appleServiceFailure(operation)
            }
            guard let http = response as? HTTPURLResponse else {
                throw DarwinError(.appleAuthFailed, "\(operation): Expected HTTP, received \(type(of: response))")
            }
            self.http = http
            let accepted = (200 ..< 300).contains(http.statusCode) || http.statusCode == additionalStatus
            // Apple Account reports serviceErrors, while Developer downloads use resultCode and resultString.
            var errors: [ServiceError] = []
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                for key in ["serviceErrors", "errors"] {
                    if let entries = json[key] as? [[String: Any]] { errors += entries.compactMap { ServiceError($0) } }
                }
                if let fields = json["error"] as? [String: Any], let error = ServiceError(fields, context: json) {
                    errors.append(error)
                }
                let errorText = (json["error"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let reportsError = (errorText?.isEmpty == false && errorText != "0") || (json["error"] as? NSNumber)?.boolValue == true
                if reportsError || json["resultCode"] is Int || json["resultCode"] is String || (!accepted && errors.isEmpty),
                   let error = ServiceError(json)
                {
                    errors.append(error)
                }
            } else if !accepted, (400 ... 599).contains(http.statusCode), http.mimeType == "text/plain" || http.mimeType == nil,
                      let error = ServiceError(plainText: data)
            {
                errors.append(error)
            }
            self.errors = errors
            succeeded = accepted && errors.isEmpty
        }

        var incorrectVerificationCode: Bool {
            !errors.isEmpty && errors.allSatisfy { $0.code == String(Self.invalidSecurityCodeError) }
        }

        func failure(_ detail: String? = nil) -> DarwinError {
            var message = "\(operation) (\(http.responseSummary))"
            for error in errors where !error.message.isEmpty { message += "\n\(error.message)" }
            if let detail { message += "\n\(detail)" }
            return DarwinError(.appleAuthFailed, message)
        }

        func decode<Value: Decodable>(_ type: Value.Type) throws -> Value {
            do {
                return try JSONDecoder().decode(type, from: data)
            } catch {
                throw failure(error.diagnosticMessage)
            }
        }
    }

    nonisolated struct AppleDeveloperSignIn: Sendable {
        static let origin = "https://idmsa.apple.com"
        static let serviceURL = URL(string: "\(origin)/appleauth/auth")!
        /// Identifies developer.apple.com to the sign-in service.
        private static let widgetKey = "92f19b477c5c9be6ab17f3ec2b1b2b7db4d00a9a8c973e3d6c90dac08b91de71"

        private struct IncorrectVerificationCode: Error {}

        private struct UnsupportedAuthentication: LocalizedError {
            var errorDescription: String? {
                String(localized: "This Apple Account requires a different sign-in method.")
            }
        }

        private let session: URLSession
        private var headers: [String: String] = [
            "Accept": "application/json",
            "Content-Type": "application/json",
            "X-Requested-With": "XMLHttpRequest",
            "X-Apple-Widget-Key": widgetKey,
            "Origin": origin,
        ]

        init(session: URLSession) {
            self.session = session
        }

        @discardableResult
        mutating func request(
            _ method: String, _ path: String, body: (any Encodable & Sendable)? = nil, hashcash: String? = nil
        ) async throws -> AppleServiceResponse {
            try Task.checkCancellation()
            let url = URL(string: Self.serviceURL.absoluteString + path)!
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.allHTTPHeaderFields = headers
            if let body { request.httpBody = try JSONEncoder().encode(body) }
            if let hashcash { request.setValue(hashcash, forHTTPHeaderField: "X-Apple-HC") }
            // A completed password exchange returns 409 when Apple requires a second factor.
            let response = try await AppleServiceResponse(
                for: request, in: session, operation: "Apple Developer sign-in \(method) \(url.path)",
                accepting: hashcash == nil ? nil : 409
            )
            for name in ["scnt", "X-Apple-ID-Session-Id"] {
                if let value = response.http.value(forHTTPHeaderField: name) { headers[name] = value }
            }
            guard response.succeeded else {
                if method == "POST", path.hasSuffix("/securitycode"), response.incorrectVerificationCode {
                    throw IncorrectVerificationCode()
                }
                throw response.failure()
            }
            return response
        }

        @concurrent
        mutating func signIn(using prompt: any AppleDeveloperPrompt) async throws {
            let requiresVerification = try await authenticate(prompt.credentials())
            if requiresVerification {
                try await verify(using: prompt)
                try await request("GET", "/2sv/trust")
            }
        }

        private struct Account: Encodable {
            let accountName: String
            let rememberMe = false
        }

        private struct Federation: Decodable {
            let federated: Bool
        }

        private struct Start: Encodable {
            let accountName: String
            let a: Data
            let protocols = ["s2k", "s2k_fo"]
        }

        private struct Challenge: Decodable {
            enum ProtocolName: String, Decodable {
                case s2k
                case s2kFO = "s2k_fo"
            }

            let `protocol`: ProtocolName
            let iteration: UInt32
            let salt: Data
            let b: Data
            let c: String

            func deriveKey(from password: String) throws -> Data {
                let digest = SHA256.hash(data: Data(password.utf8))
                let input = switch `protocol` {
                case .s2k: Data(digest)
                case .s2kFO: Data(digest.map { String(format: "%02x", $0) }.joined().utf8)
                }
                var key = Data(count: SHA256.byteCount)
                let status = key.withUnsafeMutableBytes { output in
                    input.withUnsafeBytes { input in
                        salt.withUnsafeBytes { salt in
                            CCKeyDerivationPBKDF(
                                CCPBKDFAlgorithm(kCCPBKDF2), input.bindMemory(to: Int8.self).baseAddress, input.count,
                                salt.bindMemory(to: UInt8.self).baseAddress, salt.count, CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                                iteration, output.bindMemory(to: UInt8.self).baseAddress, output.count
                            )
                        }
                    }
                }
                guard status == kCCSuccess else {
                    throw DarwinError(.appleAuthFailed, "Apple Developer sign-in: CCKeyDerivationPBKDF returned \(status)")
                }
                return key
            }
        }

        private struct Proof: Encodable {
            let accountName: String
            let c: String
            let m1: Data
            let m2: Data
            let rememberMe = false
        }

        private mutating func authenticate(_ credentials: (account: String, password: String)) async throws -> Bool {
            let account = credentials.account
            let result = try await request("POST", "/federate", body: Account(accountName: account))
            if try result.decode(Federation.self).federated {
                throw UnsupportedAuthentication()
            }

            let response = try await request("GET", "/signin?widgetKey=\(Self.widgetKey)")
            let stamp = try Self.hashcash(for: response)
            let client = SRPClient(configuration: SRPConfiguration<SHA256>(.N2048))
            let keys = client.generateKeys()
            let start = try await request("POST", "/signin/init", body: Start(accountName: account, a: Data(keys.public.bytes)))
            let challenge = try start.decode(Challenge.self)
            let serverKey = SRPKey(Array(challenge.b))
            let salt = Array(challenge.salt)
            let secret = try client.calculateSharedSecret(
                password: challenge.deriveKey(from: credentials.password), salt: salt, clientKeys: keys, serverPublicKey: serverKey
            )
            let m1 = client.calculateClientProof(
                username: account, salt: salt, clientPublicKey: keys.public, serverPublicKey: serverKey, sharedSecret: secret
            )
            let m2 = client.calculateServerProof(clientPublicKey: keys.public, clientProof: m1, sharedSecret: secret)
            let completion = try await request(
                "POST", "/signin/complete?isRememberMeEnabled=false",
                body: Proof(accountName: account, c: challenge.c, m1: Data(m1), m2: Data(m2)), hashcash: stamp
            )
            return completion.http.statusCode == 409
        }

        private static func hashcash(for response: AppleServiceResponse) throws -> String {
            guard let challenge = response.http.value(forHTTPHeaderField: "X-Apple-HC-Challenge"), !challenge.isEmpty else {
                throw response.failure("Missing X-Apple-HC-Challenge")
            }
            guard let bits = response.http.value(forHTTPHeaderField: "X-Apple-HC-Bits").flatMap(Int.init),
                  (0 ..< UInt32.bitWidth).contains(bits)
            else { throw response.failure("Missing or invalid X-Apple-HC-Bits") }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyMMddHHmmss"
            let prefix = "1:\(bits):\(formatter.string(from: Date())):\(challenge)::"
            // Apple uses a decimal counter and omits the random field of a Hashcash stamp.
            for counter in 0... {
                try Task.checkCancellation()
                let stamp = prefix + String(counter)
                let digest = Insecure.SHA1.hash(data: Data(stamp.utf8))
                let first = digest.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self).bigEndian }
                if first.leadingZeroBitCount == bits { return stamp }
            }
            throw response.failure("Hashcash counter exhausted")
        }

        private struct VerificationOptions: Decodable {
            let trustedPhoneNumbers: [TrustedPhoneNumber]
            let noTrustedDevices: Bool?
        }

        private struct SMSVerification: Encodable {
            let phoneNumber: [String: Int]
            var securityCode: [String: String]?
            let mode = "sms"
        }

        private mutating func sendSMS(
            to phones: [TrustedPhoneNumber], using prompt: any AppleDeveloperPrompt
        ) async throws -> (request: SMSVerification, phone: TrustedPhoneNumber) {
            let phone = phones.count == 1 ? phones[0] : try await prompt.choosePhoneNumber(phones)
            let sms = SMSVerification(phoneNumber: ["id": phone.id])
            try await request("PUT", "/verify/phone", body: sms)
            return (sms, phone)
        }

        private mutating func verify(using prompt: any AppleDeveloperPrompt) async throws {
            let response = try await request("GET", "")
            let options = try response.decode(VerificationOptions.self)
            let phones = options.trustedPhoneNumbers
            var sms: (request: SMSVerification, phone: TrustedPhoneNumber)?
            if options.noTrustedDevices == true {
                guard !phones.isEmpty else { throw UnsupportedAuthentication() }
                // Apple sends a code automatically when the only option is a single phone.
                if phones.count == 1 {
                    sms = (SMSVerification(phoneNumber: ["id": phones[0].id]), phones[0])
                } else {
                    sms = try await sendSMS(to: phones, using: prompt)
                }
            }
            var incorrect = false
            while true {
                try Task.checkCancellation()
                if !incorrect {
                    try await prompt.verificationCodeSent(to: sms?.phone)
                }
                let action = try await prompt.verificationCode(allowSMS: sms == nil && !phones.isEmpty, incorrect: incorrect)
                incorrect = false
                switch action {
                case .sms:
                    sms = try await sendSMS(to: phones, using: prompt)
                case .resend:
                    if let sms {
                        try await request("PUT", "/verify/phone", body: sms.request)
                    } else {
                        try await request("PUT", "/verify/trusteddevice/securitycode")
                    }
                case let .code(code):
                    do {
                        if var request = sms?.request {
                            request.securityCode = ["code": code]
                            try await self.request("POST", "/verify/phone/securitycode", body: request)
                        } else {
                            try await request("POST", "/verify/trusteddevice/securitycode", body: ["securityCode": ["code": code]])
                        }
                        return
                    } catch is IncorrectVerificationCode {
                        incorrect = true
                    }
                }
            }
        }
    }
#endif
