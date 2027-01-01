#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit
    import UniformTypeIdentifiers
    #if os(iOS)
        import SwipDebugKit
    #endif

    nonisolated enum DarwinOperations {
        static func registerAll(on registry: OperationRegistry) {
            registry.registerGroup(CLIGroupSpec(
                path: ["jit"],
                summary: "Manage JIT compilation",
                defaultSubcommand: "status"
            ))
            registry.register(JITStatusOperation.self)
            registry.register(JITOnOperation.self)
            registry.register(JITOffOperation.self)

            #if os(iOS)
                registry.registerGroup(CLIGroupSpec(
                    path: ["swipdebug"],
                    summary: "Inspect or authorize SwipDebug",
                    defaultSubcommand: "status"
                ))
                registry.register(SwipDebugStatusOperation.self)
                registry.register(SwipDebugAuthorizeOperation.self)
                registry.register(SwipDebugOpenOperation.self)
            #endif

            registry.register(SelectToolOperation.self)

            registry.registerGroup(CLIGroupSpec(
                path: ["certificate"],
                aliases: ["cert"],
                summary: "Manage the developer certificate for macOS containers",
                defaultSubcommand: "status"
            ))
            registry.register(CertificateStatusOperation.self)
            registry.register(CertificateDiscoverMacsOperation.self)
            registry.registerGroup(CLIGroupSpec(
                path: ["certificate", "import"],
                summary: "Import a developer certificate"
            ))
            registry.register(CertificateImportFileOperation.self)
            #if os(iOS)
                registry.register(CertificateImportSideStoreOperation.self)
            #endif
            registry.register(CertificateImportMacOperation.self)

            XcodeOperations.registerAll(on: registry)
            DeviceOperations.registerAll(on: registry)
        }
    }

    nonisolated struct JITStatusOutput: OperationOutput, Equatable {
        let status: String
        let preferenceEnabled: Bool
        let isPrepared: Bool
        let isEnabling: Bool
        let platform: String

        func renderText(context _: OperationTextContext) -> String {
            status
        }
    }

    private nonisolated func makeJITStatusOutput(services: AppServices) async throws -> JITStatusOutput {
        let platform = await MainActor.run {
            services.containers.activeContainer?.metadata.platform ?? .linux
        }
        let status = try await services.jit.commandStatusDescription(for: platform)
        let (pref, prepared, enabling) = await MainActor.run {
            (services.jit.isEnabled, services.jit.isPrepared, services.jit.isEnabling)
        }
        return JITStatusOutput(
            status: status,
            preferenceEnabled: pref,
            isPrepared: prepared,
            isEnabling: enabling,
            platform: platform.rawValue
        )
    }

    nonisolated struct JITStatusOperation: AppOperation {
        static let id = "jit.status"
        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["jit", "status"],
            summary: "Show current JIT status"
        )

        static func perform(_: EmptyInput, context: OperationContext) async throws -> JITStatusOutput {
            try await makeJITStatusOutput(services: context.services)
        }
    }

    nonisolated struct JITOnOperation: AppOperation {
        static let id = "jit.on"
        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["jit", "on"],
            aliases: ["enable"],
            summary: "Enable JIT compilation"
        )

        struct Output: OperationOutput, Equatable {
            let status: JITStatusOutput

            func encode(to encoder: any Encoder) throws {
                try status.encode(to: encoder)
            }

            func renderText(context _: OperationTextContext) -> String {
                ""
            }
        }

        static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
            let platform = await MainActor.run {
                context.services.containers.activeContainer?.metadata.platform ?? .linux
            }
            if platform == .macOS, !platform.supportsJIT {
                throw OperationError(.unsupportedPlatform, "JIT compilation is not supported on this macOS container runtime")
            }
            try await context.services.jit.enable(for: platform)
            return try await Output(status: makeJITStatusOutput(services: context.services))
        }
    }

    nonisolated struct JITOffOperation: AppOperation {
        static let id = "jit.off"
        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["jit", "off"],
            aliases: ["disable"],
            summary: "Disable JIT compilation"
        )

        struct Output: OperationOutput, Equatable {
            let status: JITStatusOutput

            func encode(to encoder: any Encoder) throws {
                try status.encode(to: encoder)
            }

            func renderText(context _: OperationTextContext) -> String {
                ""
            }
        }

        static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
            try await context.services.jit.setPreference(false)
            return try await Output(status: makeJITStatusOutput(services: context.services))
        }
    }

    #if os(iOS)
        nonisolated struct SwipDebugStatusOutput: OperationOutput, Equatable {
            let supported: Bool
            let installed: Bool
            let availability: String
            let authorization: String
            let detail: String?

            func renderText(context _: OperationTextContext) -> String {
                var lines = [
                    "supported: \(supported ? "yes" : "no")",
                    "installed: \(installed ? "yes" : "no")",
                    "availability: \(availability)",
                    "authorization: \(authorization)",
                ]
                if let detail, !detail.isEmpty {
                    lines.append("detail: \(detail)")
                }
                return lines.joined(separator: "\n")
            }
        }

        private nonisolated func querySwipDebugStatus() async throws -> SwipDebugStatusOutput {
            #if JAILBREAK
                return SwipDebugStatusOutput(
                    supported: false,
                    installed: false,
                    availability: "not_needed",
                    authorization: "not_needed",
                    detail: "jailbreak build uses direct host privileges"
                )
            #else
                if UnsandboxedPlatform.isActive {
                    return SwipDebugStatusOutput(
                        supported: false,
                        installed: false,
                        availability: "not_needed",
                        authorization: "not_needed",
                        detail: "unsandboxed runtime active"
                    )
                }
                let installed = await SwipDebug.isInstalled
                let availability = try await SwipDebug.availability()
                let availabilityName: String
                var detail: String?
                switch availability {
                case .notInstalled:
                    availabilityName = "not_installed"
                case .installed:
                    availabilityName = "installed"
                case let .unavailable(reason):
                    availabilityName = "unavailable"
                    detail = reason
                case .running:
                    availabilityName = "running"
                }
                var authName = "unknown"
                if case .running = availability {
                    let auth = try await SwipDebug.authorizationStatus()
                    authName = switch auth {
                    case .notDetermined: "not_determined"
                    case .denied: "denied"
                    case .authorized: "authorized"
                    }
                }
                return SwipDebugStatusOutput(
                    supported: true,
                    installed: installed,
                    availability: availabilityName,
                    authorization: authName,
                    detail: detail
                )
            #endif
        }

        nonisolated struct SwipDebugStatusOperation: AppOperation {
            static let id = "swipdebug.status"
            static let cli: CLICommandSpec? = CLICommandSpec(
                path: ["swipdebug", "status"],
                aliases: ["inspect", "show"],
                summary: "Show SwipDebug availability and authorization status"
            )

            static func perform(_: EmptyInput, context _: OperationContext) async throws -> SwipDebugStatusOutput {
                try await querySwipDebugStatus()
            }
        }

        nonisolated struct SwipDebugAuthorizeOperation: AppOperation {
            static let id = "swipdebug.authorize"
            static let cli: CLICommandSpec? = CLICommandSpec(
                path: ["swipdebug", "authorize"],
                aliases: ["auth"],
                summary: "Request SwipDebug authorization",
                options: [
                    CLIOption(short: "p", long: "purpose", kind: .value(placeholder: "<text>"), description: "Purpose string shown in SwipDebug"),
                ]
            )

            struct Input: Sendable {
                var purpose: String?
            }

            static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
                Input(purpose: parsed.value("purpose"))
            }

            static func perform(_ input: Input, context: OperationContext) async throws -> SwipDebugStatusOutput {
                #if JAILBREAK
                    throw OperationError(.unsupportedPlatform, "SwipDebug is not used on jailbreak builds")
                #else
                    if UnsandboxedPlatform.isActive {
                        throw OperationError(.unsupportedPlatform, "SwipDebug is not used on unsandboxed platforms")
                    }
                    let purpose = input.purpose ?? JITController.purpose
                    try await SwipDebug.requestAuthorization(purpose: purpose)
                    await context.services.jit.swipDebugAuthorizationChanged(true)
                    await context.services.devices.identifySelfDeviceInBackground()
                    return try await querySwipDebugStatus()
                #endif
            }
        }

        nonisolated struct SwipDebugOpenOperation: AppOperation {
            static let id = "swipdebug.open"
            static let cli: CLICommandSpec? = CLICommandSpec(
                path: ["swipdebug", "open"],
                summary: "Open the SwipDebug app"
            )

            static func perform(_: EmptyInput, context _: OperationContext) async throws -> EmptyOutput {
                #if JAILBREAK
                    throw OperationError(.unsupportedPlatform, "SwipDebug is not used on jailbreak builds")
                #else
                    try await SwipDebug.open()
                    return EmptyOutput()
                #endif
            }
        }
    #endif

    nonisolated struct ToolGroupPayload: Codable, Equatable, Sendable {
        let name: String
        let formula: String
        let selection: String
        let active: String?
        let providers: [String]

        init(_ group: ToolGroup) {
            name = group.name
            formula = group.formula
            selection = group.selection
            active = group.active
            providers = group.providers
        }
    }

    nonisolated struct SelectToolOperation: AppOperation {
        static let id = "darwin.select"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["select"],
            summary: "Select system tools in a macOS container",
            arguments: [
                CLIArgument("group", description: "Tool group name", multiplicity: .optional, completion: .dynamic { context in
                    guard let container = await context.services.system.runtime as? DarwinContainerRuntime,
                          let groups = try? await container.selectableTools(named: nil)
                    else { return [] }
                    return groups
                        .map { ($0.name, $0.active ?? "") }
                        .filter { $0.0.hasPrefix(context.current) }
                }),
                CLIArgument("provider", description: "Provider version/formula or 'auto'", multiplicity: .optional, completion: .dynamic { context in
                    let positionals = context.words.dropLast().filter { !$0.hasPrefix("-") }
                    guard let groupName = positionals.first,
                          let container = await context.services.system.runtime as? DarwinContainerRuntime,
                          let group = try? await container.selectableTools(named: groupName).first
                    else { return [] }
                    let items = [("auto", "Select automatically")]
                        + group.providers.map { ($0, $0 == group.active ? "Active" : "Installed") }
                    return items.filter { $0.0.hasPrefix(context.current) }
                }),
            ]
        )

        struct Input: Sendable {
            var group: String?
            var provider: String?
        }

        enum Output: OperationOutput, Equatable {
            case list([ToolGroupPayload])
            case updated(ToolGroupPayload)

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case let .list(groups):
                    try container.encode(groups)
                case let .updated(group):
                    try container.encode(group)
                }
            }

            func renderText(context _: OperationTextContext) -> String {
                switch self {
                case let .list(groups):
                    let rows = [["GROUP", "SELECTION", "ACTIVE", "AVAILABLE"]] + groups.map {
                        [$0.name, $0.selection, $0.active ?? "-", $0.providers.isEmpty ? "-" : $0.providers.joined(separator: ", ")]
                    }
                    return HostCommands.table(rows)
                case .updated:
                    return ""
                }
            }
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            var attrs: [TraceAttribute] = []
            if let group = input.group { attrs.append(TraceAttribute("group", .string(group))) }
            if let provider = input.provider { attrs.append(TraceAttribute("provider", .string(provider))) }
            return attrs
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(group: parsed.optionalPositional(0), provider: parsed.optionalPositional(1))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            let container = try await context.requireMacOSRuntime()
            if let groupName = input.group, let choice = input.provider {
                if groupName == "xcode" {
                    if choice == "auto" {
                        try await context.services.xcode.selectAutomatically()
                    } else {
                        let target = try await context.services.xcode.resolveInstalled(choice)
                        try await context.services.xcode.select(target)
                    }
                    guard let updated = try await container.selectableTools(named: "xcode").first else {
                        throw DarwinError(.toolGroupNotFound, "unknown group: xcode")
                    }
                    return .updated(ToolGroupPayload(updated))
                }
                let groups = try await container.selectableTools(named: groupName)
                guard let group = groups.first else {
                    throw DarwinError(.toolGroupNotFound, "unknown group: \(groupName)")
                }
                try await container.select(choice, for: group)
                let refreshed = try await container.selectableTools(named: groupName).first ?? group
                return .updated(ToolGroupPayload(refreshed))
            }
            let groups = try await container.selectableTools(named: input.group)
            if let groupName = input.group, groups.isEmpty {
                throw DarwinError(.toolGroupNotFound, "unknown group: \(groupName)")
            }
            return .list(groups.map(ToolGroupPayload.init))
        }
    }

    nonisolated extension DeveloperCertificateStatus: OperationOutput {
        func renderText(context _: OperationTextContext) -> String {
            var lines = [
                "status: \(isConfigured ? "configured" : "not configured")",
                "stored: \(hasStoredCertificate ? "yes" : "no")",
            ]
            if let commonName {
                lines.append("name: \(commonName)")
            }
            if let teamIdentifier {
                lines.append("team: \(teamIdentifier)")
            } else if let requiredTeamIdentifier {
                lines.append("required team: \(requiredTeamIdentifier)")
            }
            if let sha1Fingerprint {
                lines.append("sha1: \(sha1Fingerprint)")
            }
            if let notBefore {
                lines.append("valid from: \(notBefore.ISO8601Format())")
            }
            if let notAfter {
                lines.append("expires: \(notAfter.ISO8601Format())")
            }
            if let lastError {
                lines.append("error: \(lastError)")
            }
            return lines.joined(separator: "\n")
        }
    }

    nonisolated struct CertificateStatusOperation: AppOperation {
        static let id = "certificate.status"
        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["certificate", "status"],
            aliases: ["inspect", "show"],
            summary: "Show developer certificate configuration status"
        )

        static func perform(_: EmptyInput, context: OperationContext) async throws -> DeveloperCertificateStatus {
            await context.services.certificates.statusSnapshot()
        }
    }

    nonisolated struct CertificateDiscoverMacsOperation: AppOperation {
        static let id = "certificate.discover_macs"
        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["certificate", "macs"],
            aliases: ["discover"],
            summary: "Discover Macs offering SSH on the local network",
            options: [
                CLIOption(short: "t", long: "timeout", kind: .value(placeholder: "<seconds>"), description: "Browse duration in seconds (default: 2.5)"),
            ]
        )

        struct Input: Sendable {
            var timeout: TimeInterval = 2.5
        }

        struct Output: OperationOutput {
            let computers: [MacDiscovery.Computer]

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(computers)
            }

            func renderText(context _: OperationTextContext) -> String {
                guard !computers.isEmpty else { return "" }
                var rows = [["NAME", "ADDRESS", "MODEL"]]
                for computer in computers {
                    rows.append([
                        computer.name,
                        computer.displayAddress ?? "-",
                        computer.model ?? "-",
                    ])
                }
                return HostCommands.table(rows)
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            var timeout = 2.5
            if let raw = parsed.value("timeout") {
                guard let seconds = Double(raw), seconds > 0 else {
                    throw OperationError(.invalidArgument, "invalid timeout: \(raw)")
                }
                timeout = seconds
            }
            return Input(timeout: timeout)
        }

        static func perform(_ input: Input, context _: OperationContext) async throws -> Output {
            let found = try await MacDiscovery.discover(timeout: input.timeout)
            return Output(computers: found)
        }
    }

    nonisolated struct CertificateImportFileOperation: AppOperation {
        static let id = "certificate.import_file"
        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["certificate", "import", "file"],
            summary: "Import a PKCS#12 (.p12) developer certificate file",
            options: [
                CLIOption(short: "p", long: "password", kind: .value(placeholder: "<password>"), description: "Certificate archive password", isSecret: true),
            ],
            arguments: [
                CLIArgument("file", description: "Path to .p12 file", multiplicity: .optional, completion: .hostFiles(extensions: ["p12", "pfx"])),
            ]
        )

        struct Input: Sendable {
            var filePath: String?
            var pkcs12Data: Data?
            var password: String?
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            var attrs: [TraceAttribute] = []
            if let filePath = input.filePath {
                attrs.append(TraceAttribute("file", .string(filePath)))
            } else if input.pkcs12Data != nil {
                attrs.append(TraceAttribute("data", .string("inline_pkcs12")))
            }
            if input.password != nil {
                attrs.append(TraceAttribute("password", .redacted))
            }
            return attrs
        }

        static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
            let rawFile = parsed.optionalPositional(0)
            let resolvedPath = rawFile.map { context.invocation.path($0) }
            return Input(filePath: resolvedPath, pkcs12Data: nil, password: parsed.value("password"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> DeveloperCertificateStatus {
            let data: Data
            if let pkcs12 = input.pkcs12Data {
                data = pkcs12
            } else if let path = input.filePath {
                if let invocation = context.invocation {
                    if try await invocation.fileSystem.fileType(at: path) == .directory {
                        throw OperationError(.invalidArgument, "\(path): Is a directory")
                    }
                    data = try await invocation.fileSystem.contents(of: path)
                } else {
                    let url = URL(fileURLWithPath: path)
                    data = try url.withSecurityScopedAccess { try Data(contentsOf: url) }
                }
            } else {
                let picked = try await context.prompt.requestFiles(FilePromptRequest(
                    title: String(localized: "Developer Certificate"),
                    mode: .openFiles(allowsMultiple: false, contentTypes: [.pkcs12]),
                    usesSystemPickerWhenForeground: true
                ))
                guard let first = picked.first else {
                    throw CancellationError()
                }
                switch first {
                case let .hostURL(url):
                    data = try url.withSecurityScopedAccess { try Data(contentsOf: url) }
                case let .invocationPath(path):
                    if let invocation = context.invocation {
                        data = try await invocation.fileSystem.contents(of: path)
                    } else {
                        data = try Data(contentsOf: URL(fileURLWithPath: path))
                    }
                case .photo:
                    throw OperationError(.invalidArgument, "expected a PKCS#12 file")
                }
            }

            let password: String
            if let provided = input.password {
                password = provided
            } else {
                password = try await context.prompt.requestText(TextPromptRequest(
                    title: String(localized: "Password"),
                    label: String(localized: "Password"),
                    isSecret: true,
                    allowsEmpty: true
                ))
            }

            try await context.services.certificates.saveImportedCertificate(data, password: password)
            return await context.services.certificates.statusSnapshot()
        }
    }

    #if os(iOS)
        nonisolated struct CertificateImportSideStoreOperation: AppOperation {
            static let id = "certificate.import_sidestore"
            static let cli: CLICommandSpec? = CLICommandSpec(
                path: ["certificate", "import", "sidestore"],
                summary: "Request developer certificate import from SideStore"
            )

            static func perform(_: EmptyInput, context: OperationContext) async throws -> TextOutput {
                try await context.services.certificates.openSideStore()
                return TextOutput("Opened SideStore to import the developer certificate.")
            }
        }
    #endif

    nonisolated struct MacSSHEndpoint: Sendable, Equatable {
        let username: String?
        let host: String
        let port: UInt16

        var displayAddress: String {
            port == 22 ? host : "\(host):\(port)"
        }

        init?(parsing raw: String) {
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            if let schemeEnd = value.range(of: "://") {
                guard value[..<schemeEnd.lowerBound].lowercased() == "ssh" else { return nil }
                value = String(value[schemeEnd.upperBound...])
            }
            if let slash = value.firstIndex(of: "/") {
                value = String(value[..<slash])
            }
            var parsedUser: String?
            if let at = value.lastIndex(of: "@") {
                let user = String(value[..<at]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !user.isEmpty { parsedUser = user }
                value = String(value[value.index(after: at)...])
            }
            guard !value.isEmpty else { return nil }
            let parsedHost: String
            var parsedPort: UInt16 = 22
            if value.hasPrefix("[") {
                guard let closing = value.firstIndex(of: "]") else { return nil }
                parsedHost = String(value[value.index(after: value.startIndex) ..< closing])
                let remainder = value[value.index(after: closing)...]
                if !remainder.isEmpty {
                    guard remainder.hasPrefix(":"),
                          let port = UInt16(remainder.dropFirst()),
                          port != 0
                    else { return nil }
                    parsedPort = port
                }
            } else if let colon = value.lastIndex(of: ":"), value.firstIndex(of: ":") == colon {
                parsedHost = String(value[..<colon])
                guard let port = UInt16(value[value.index(after: colon)...]), port != 0 else { return nil }
                parsedPort = port
            } else {
                parsedHost = value
            }
            guard !parsedHost.isEmpty, !parsedHost.contains(where: \.isWhitespace) else { return nil }
            username = parsedUser
            host = parsedHost
            port = parsedPort
        }
    }

    nonisolated struct CertificateImportMacOperation: AppOperation {
        static let id = "certificate.import_mac"
        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["certificate", "import", "mac"],
            summary: "Import a developer certificate over SSH from a Mac",
            options: [
                CLIOption(short: "u", long: "user", kind: .value(placeholder: "<username>"), description: "SSH username on the Mac"),
                CLIOption(short: "p", long: "password", kind: .value(placeholder: "<password>"), description: "Mac login/keychain password", isSecret: true),
            ],
            arguments: [
                CLIArgument("host", description: "Mac host ([user@]host[:port])", multiplicity: .optional),
            ]
        )

        struct Input: Sendable {
            var host: String?
            var username: String?
            var password: String?
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            var attrs: [TraceAttribute] = []
            if let host = input.host { attrs.append(TraceAttribute("host", .string(host))) }
            if let username = input.username { attrs.append(TraceAttribute("username", .string(username))) }
            if input.password != nil { attrs.append(TraceAttribute("password", .redacted)) }
            return attrs
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(
                host: parsed.optionalPositional(0),
                username: parsed.value("user"),
                password: parsed.value("password")
            )
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> DeveloperCertificateStatus {
            guard !AppSigning.requiredCertificateSHA1s.isEmpty else {
                throw DeveloperCertificate.Failure.incompatible
            }

            let rawEndpoint: String
            if let explicitHost = input.host {
                rawEndpoint = explicitHost
            } else {
                let discovered = (try? await MacDiscovery.discover(timeout: 2.5)) ?? []
                if !discovered.isEmpty {
                    let chosen = try await context.prompt.choose(
                        title: String(localized: "Import from Mac"),
                        from: discovered,
                        label: \.name,
                        subtitle: \.displayAddress
                    )
                    rawEndpoint = chosen.displayAddress!
                } else {
                    rawEndpoint = try await context.prompt.requestText(TextPromptRequest(
                        title: String(localized: "Host"),
                        placeholder: "mac.local"
                    ))
                }
            }

            guard let endpoint = MacSSHEndpoint(parsing: rawEndpoint) else {
                throw OperationError(.invalidArgument, "invalid Mac host: \(rawEndpoint)")
            }
            context.target("mac", id: endpoint.displayAddress)

            let resolvedUsername: String
            let resolvedPassword: String
            let prefilledUser = input.username ?? endpoint.username
            if let user = prefilledUser, let password = input.password {
                resolvedUsername = user
                resolvedPassword = password
            } else if let user = prefilledUser, input.password == nil {
                resolvedUsername = user
                resolvedPassword = try await context.prompt.requestText(TextPromptRequest(
                    title: String(localized: "Password"),
                    message: endpoint.displayAddress,
                    label: String(localized: "Password"),
                    isSecret: true
                ))
            } else {
                let creds = try await context.prompt.requestCredentials(CredentialsPromptRequest(
                    title: String(localized: "Import from Mac"),
                    message: endpoint.displayAddress,
                    prefilledAccount: prefilledUser,
                    accountLabel: String(localized: "Username"),
                    passwordLabel: String(localized: "Password")
                ))
                resolvedUsername = creds.account
                resolvedPassword = input.password ?? creds.password
            }

            let imported: MacCertificateImport.Imported
            do {
                imported = try await context.span("MacCertificateImport.fetch", layer: "network") {
                    try await MacCertificateImport.fetch(
                        host: endpoint.host,
                        port: endpoint.port,
                        username: resolvedUsername,
                        password: resolvedPassword,
                        teamIdentifier: AppSigning.teamIdentifier,
                        preferredSHA1Fingerprints: AppSigning.requiredCertificateSHA1s
                    )
                }
            } catch MacCertificateError.certificateNotFound {
                let message = if let teamIdentifier = AppSigning.teamIdentifier {
                    String(localized: "No matching developer certificate for team \(teamIdentifier) was found on this Mac.")
                } else {
                    String(localized: "No matching developer certificate was found on this Mac.")
                }
                throw OperationError(code: MacCertificateError.certificateNotFound.errorCode, message, underlying: MacCertificateError.certificateNotFound)
            } catch MacCertificateError.keychainLocked {
                throw OperationError(
                    code: MacCertificateError.keychainLocked.errorCode,
                    String(localized: "The keychain on this Mac couldn’t be unlocked."),
                    underlying: MacCertificateError.keychainLocked
                )
            }

            try await context.services.certificates.saveImportedCertificate(imported.pkcs12, password: imported.password)
            return await context.services.certificates.statusSnapshot()
        }
    }
#endif
