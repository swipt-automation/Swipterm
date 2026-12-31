#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    nonisolated enum XcodeOperations {
        static func registerAll(on registry: OperationRegistry) {
            registry.registerGroup(CLIGroupSpec(
                path: ["xcode"],
                summary: "Install Xcode or manage developer accounts, teams, certificates, and profiles",
                defaultSubcommand: "list"
            ))
            registry.register(XcodeListOperation.self)
            registry.register(XcodeInstallOperation.self)
            registry.register(XcodeSwitchOperation.self)
            registry.register(XcodeDeleteOperation.self)

            registry.registerGroup(CLIGroupSpec(
                path: ["xcode", "account"],
                aliases: ["accounts"],
                summary: "Manage Xcode developer accounts",
                defaultSubcommand: "list"
            ))
            registry.register(XcodeAccountListOperation.self)
            registry.register(XcodeAccountLoginOperation.self)
            registry.register(XcodeAccountLogoutOperation.self)
            registry.register(XcodeAccountServerOperation.self)

            registry.registerGroup(CLIGroupSpec(
                path: ["xcode", "team"],
                aliases: ["teams"],
                summary: "Inspect Apple Developer teams",
                defaultSubcommand: "list"
            ))
            registry.register(XcodeTeamListOperation.self)
            registry.register(XcodeTeamShowOperation.self)

            registry.registerGroup(CLIGroupSpec(
                path: ["xcode", "certificate"],
                aliases: ["cert", "certificates"],
                summary: "Manage Xcode signing certificates",
                defaultSubcommand: "list"
            ))
            registry.register(XcodeSigningCertListOperation.self)
            registry.register(XcodeSigningCertCreateOperation.self)
            registry.register(XcodeSigningCertRevokeOperation.self)
            registry.register(XcodeSigningCertSyncOperation.self)

            registry.registerGroup(CLIGroupSpec(
                path: ["xcode", "profile"],
                aliases: ["profiles"],
                summary: "Manage installed Xcode provisioning profiles",
                defaultSubcommand: "list"
            ))
            registry.register(XcodeProfileListOperation.self)
            registry.register(XcodeProfileShowOperation.self)
            registry.register(XcodeProfileDownloadOperation.self)
            registry.register(XcodeProfileDeleteOperation.self)
            registry.register(XcodeProfileCleanOperation.self)
        }

        static func completeInstalledVersions(_ context: CLICompletionContext) async -> [(value: String, description: String)] {
            guard let installed = try? await context.services.xcode.refresh() else { return [] }
            return installed
                .map { ($0.selector(in: installed), "Xcode \($0.displayName)") }
                .filter { $0.0.hasPrefix(context.current) }
        }

        static func completeCatalogVersions(_ context: CLICompletionContext) async -> [(value: String, description: String)] {
            let releases = (try? await XcodeRelease.available()) ?? []
            return releases
                .map { ($0.id, "Xcode \($0.displayVersion) (\($0.build))") }
                .filter { $0.0.hasPrefix(context.current) }
        }

        static func completeAccounts(_ context: CLICompletionContext) async -> [(value: String, description: String)] {
            let accounts = (try? await context.services.xcode.accounts()) ?? []
            return accounts
                .filter { $0.localizedCaseInsensitiveContains(context.current) || context.current.isEmpty }
                .map { ($0, "Xcode account") }
        }

        static func resolveAccounts(explicit: String?, store: XcodeStore) async throws -> [String] {
            let signedIn = try await store.accounts()
            if let explicit {
                guard let matched = signedIn.first(where: { $0.caseInsensitiveCompare(explicit) == .orderedSame }) else {
                    throw XcodeStore.Failure.accountNotFound(explicit)
                }
                return [matched]
            }
            guard !signedIn.isEmpty else {
                throw DarwinError(.accountNotFound, "no signed-in Xcode accounts; sign in with 'swipterm xcode account login'")
            }
            return signedIn
        }

        static func resolveTeam(
            selector: String?,
            account: String?,
            store: XcodeStore
        ) async throws -> (account: String, portal: XcodeDeveloperPortal, team: XcodeTeam) {
            let accounts = try await resolveAccounts(explicit: account, store: store)
            var candidates: [(account: String, portal: XcodeDeveloperPortal, team: XcodeTeam)] = []
            for username in accounts {
                let portal = try await store.portal(for: username)
                let teams = try await portal.teams()
                for team in teams {
                    if let selector {
                        if team.id == selector || team.name.localizedCaseInsensitiveCompare(selector) == .orderedSame {
                            candidates.append((username, portal, team))
                        }
                    } else {
                        candidates.append((username, portal, team))
                    }
                }
            }
            guard let first = candidates.first else {
                if let selector {
                    throw DarwinError(.teamNotFound, "no such team: \(selector)")
                }
                throw DarwinError(.teamNotFound, "no developer teams found")
            }
            guard candidates.count == 1 else {
                let summary = candidates.map { "\($0.team.name) (\($0.team.id))" }.joined(separator: ", ")
                throw DarwinError(.ambiguousTeam, "specify --team (<id>): \(summary)")
            }
            return first
        }
    }

    nonisolated struct InstalledXcodePayload: Codable, Equatable, Sendable {
        let version: String
        let build: String
        let path: String
        let isSelected: Bool

        init(_ xcode: DarwinXcode) {
            version = xcode.version
            build = xcode.build
            path = xcode.path
            isSelected = xcode.isSelected
        }
    }

    nonisolated struct XcodeReleasePayload: Codable, Equatable, Sendable {
        let id: String
        let version: String
        let displayVersion: String
        let build: String
        let channel: String
        let date: Date
        let archiveSize: Int64
        let status: String

        init(_ release: XcodeRelease, status: String) {
            id = release.id
            version = release.number
            displayVersion = release.displayVersion
            build = release.build
            channel = switch release.channel {
            case .release: "release"
            case .releaseCandidate: "rc"
            case .beta: "beta"
            }
            date = release.date
            archiveSize = release.archiveSize
            self.status = status
        }
    }

    nonisolated struct XcodeListOperation: AppOperation {
        static let id = "xcode.list"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "list"],
            aliases: ["ls"],
            summary: "List installed Xcode versions and available downloads",
            options: [
                CLIOption(long: "installed", kind: .flag, description: "List only installed Xcode versions"),
                CLIOption(long: "releases", kind: .flag, description: "List available catalog releases (does not require a running container)"),
                CLIOption(long: "beta", kind: .flag, description: "Show only prerelease catalog versions"),
            ]
        )

        struct Input: Sendable {
            var installedOnly = false
            var releasesOnly = false
            var betaOnly = false
        }

        struct Output: OperationOutput, Equatable {
            let installed: [InstalledXcodePayload]
            let releases: [XcodeReleasePayload]
            let installedOnly: Bool

            func renderText(context _: OperationTextContext) -> String {
                if installedOnly {
                    guard !installed.isEmpty else { return "" }
                    var rows = [["VERSION", "BUILD", "STATUS", "PATH"]]
                    for item in installed {
                        rows.append([item.version, item.build, item.isSelected ? "active" : "installed", item.path])
                    }
                    return HostCommands.table(rows)
                }
                var rows = [["VERSION", "BUILD", "STATUS", "DOWNLOAD"]]
                for item in installed where !releases.contains(where: { $0.build == item.build }) {
                    rows.append([item.version, item.build, item.isSelected ? "active" : "installed", "-"])
                }
                for release in releases {
                    rows.append([
                        release.id,
                        release.build,
                        release.status,
                        ConsoleFormat.size(release.archiveSize),
                    ])
                }
                return rows.count > 1 ? HostCommands.table(rows) : ""
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            let installedOnly = parsed.flag("installed")
            let releasesOnly = parsed.flag("releases")
            if installedOnly, releasesOnly {
                throw OperationError(.invalidArgument, "--installed and --releases cannot be combined")
            }
            return Input(
                installedOnly: installedOnly,
                releasesOnly: releasesOnly,
                betaOnly: parsed.flag("beta")
            )
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            let installed: [DarwinXcode]
            if input.releasesOnly {
                installed = (try? await context.services.xcode.refresh()) ?? []
            } else {
                _ = try await context.requireMacOSRuntime()
                installed = try await context.services.xcode.refresh()
            }
            if input.installedOnly {
                return Output(installed: installed.map(InstalledXcodePayload.init), releases: [], installedOnly: true)
            }
            var releases = try await context.services.xcode.refreshReleases()
            if input.betaOnly {
                releases = releases.filter { $0.channel != .release }
            }
            let releasePayloads = releases.map { release in
                let match = installed.first { $0.build == release.build }
                let status = match.map { $0.isSelected ? "active" : "installed" } ?? "-"
                return XcodeReleasePayload(release, status: status)
            }
            return Output(
                installed: input.releasesOnly ? [] : installed.map(InstalledXcodePayload.init),
                releases: releasePayloads,
                installedOnly: false
            )
        }
    }

    nonisolated struct XcodeInstallOperation: AppOperation {
        static let id = "xcode.install"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "install"],
            summary: "Install an Xcode release or .xip archive",
            options: [
                CLIOption(long: "version", kind: .value(placeholder: "<version>"), description: "Version or build (default: latest release)", completion: .dynamic {
                    await XcodeOperations.completeCatalogVersions($0)
                }),
                CLIOption(long: "file", kind: .value(placeholder: "<file.xip>"), description: "Install from a local .xip archive", completion: .hostFiles(extensions: ["xip"])),
                CLIOption(short: "d", long: "detach", kind: .flag, description: "Run installation in the background and print task details"),
            ]
        )

        struct Input: Sendable {
            enum Source: Sendable {
                case latestRelease
                case version(String)
                case release(XcodeRelease)
                case archiveURL(URL)
                case invocationFile(String)
            }

            enum AuthenticationMode: Sendable {
                case savedOrPasskeyThenPrompt
                case promptOnly
            }

            var source: Source = .latestRelease
            var authentication: AuthenticationMode = .promptOnly
            var detach = false
        }

        enum Output: OperationOutput {
            case installed(InstalledXcodePayload, streamedConsole: Bool)
            case alreadyInstalled(InstalledXcodePayload)
            case detached(OperationTaskSnapshot)

            var writesFormattedOutput: Bool {
                true
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case let .installed(xcode, _), let .alreadyInstalled(xcode):
                    try container.encode(xcode)
                case let .detached(task):
                    try container.encode(task)
                }
            }

            func renderText(context _: OperationTextContext) -> String {
                switch self {
                case let .installed(xcode, _):
                    "Installed Xcode \(xcode.version) (\(xcode.build)) in \(xcode.path)"
                case let .alreadyInstalled(xcode):
                    "The latest release, Xcode \(xcode.version) (\(xcode.build)), is already installed"
                case let .detached(task):
                    task.renderText(context: OperationTextContext())
                }
            }
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            var attrs = [TraceAttribute("detach", .bool(input.detach))]
            switch input.source {
            case .latestRelease:
                attrs.append(TraceAttribute("source", .string("latest")))
            case let .version(version):
                attrs.append(TraceAttribute("version", .string(version)))
            case let .release(release):
                attrs.append(TraceAttribute("release", .string(release.id)))
            case let .archiveURL(url):
                attrs.append(TraceAttribute("archive", .string(url.lastPathComponent)))
            case let .invocationFile(path):
                attrs.append(TraceAttribute("file", .string(path)))
            }
            return attrs
        }

        static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
            let version = parsed.value("version")
            let file = parsed.value("file")
            if version != nil, file != nil {
                throw OperationError(.invalidArgument, "--version and --file cannot be combined")
            }
            let source: Input.Source
            if let file {
                source = .invocationFile(context.invocation.path(file))
            } else if let version {
                source = .version(version)
            } else {
                source = .latestRelease
            }
            return Input(source: source, authentication: .promptOnly, detach: parsed.flag("detach"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let store = context.services.xcode
            let installSource: XcodeInstallation.Source
            var signInNotice: String?

            switch input.source {
            case .latestRelease:
                guard let latest = try await store.refreshReleases().first(where: { $0.channel == .release }) else {
                    throw DarwinError(.catalogFailed, "the Xcode catalog contains no stable release")
                }
                if let existing = try await store.refresh().first(where: { $0.build == latest.build }) {
                    return .alreadyInstalled(InstalledXcodePayload(existing))
                }
                signInNotice = String(localized: "Sign in to download Xcode \(latest.displayVersion).")
                installSource = .release(latest)
            case let .version(version):
                guard let release = try await store.refreshReleases().first(where: { [$0.id, $0.build].contains(version) }) else {
                    throw DarwinError(.notInstalled, "no such version of Xcode: \(version)")
                }
                signInNotice = String(localized: "Sign in to download Xcode \(release.displayVersion).")
                installSource = .release(release)
            case let .release(release):
                signInNotice = String(localized: "Sign in to download Xcode \(release.displayVersion).")
                installSource = .release(release)
            case let .archiveURL(url):
                installSource = .archive(url)
            case let .invocationFile(path):
                if let invocation = context.invocation,
                   let hostURL = try await invocation.fileSystem.hostURL(for: path, writable: false, followingLast: true)
                {
                    installSource = .archive(hostURL)
                } else if context.invocation != nil {
                    installSource = .guestArchive(path)
                } else {
                    installSource = .archive(URL(fileURLWithPath: path))
                }
            }

            let prepared: XcodeInstallation.Input
            switch input.authentication {
            case .savedOrPasskeyThenPrompt:
                do {
                    prepared = try await store.prepare(
                        installSource,
                        authentication: AppleDeveloperAuth.supportsPasskeys ? .passkey : .saved
                    )
                } catch is AppleDeveloperAuth.SignInRequired {
                    let adapter = context.prompt.appleDeveloperPrompt(notice: signInNotice)
                    prepared = try await store.prepare(installSource, authentication: .password(adapter))
                }
            case .promptOnly:
                let adapter = context.prompt.appleDeveloperPrompt(notice: signInNotice)
                prepared = try await store.prepare(installSource, authentication: .password(adapter))
            }

            let handle = try await MainActor.run {
                try store.launchInstallation(prepared, services: context.services, reportsFailure: input.detach)
            }
            context.target("task", id: handle.id, name: prepared.displayName)

            if input.detach {
                let snapshot = await MainActor.run { handle.task.snapshot() }
                return .detached(snapshot)
            }

            if let invocation = context.invocation, context.outputFormat == .text {
                let session = await Self.virtualTerminal(for: invocation, services: context.services)
                let installed = try await handle.attach(to: invocation, in: session, cancelsTaskOnInterrupt: true)
                return .installed(InstalledXcodePayload(installed), streamedConsole: true)
            }

            let installed = try await handle.value()
            return .installed(InstalledXcodePayload(installed), streamedConsole: false)
        }

        @MainActor
        private static func virtualTerminal(for invocation: HostCommands.Invocation, services: AppServices) -> TerminalSession? {
            guard case .guest = invocation.origin, !UnsandboxedPlatform.isActive,
                  let id = invocation.environment["TERM_SESSION_ID"].flatMap(UUID.init(uuidString:))
            else { return nil }
            return services.sessionManager?.sessions.first { $0.id == id }
        }
    }

    nonisolated struct XcodeSwitchOperation: AppOperation {
        static let id = "xcode.switch"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "switch"],
            aliases: ["select"],
            summary: "Select an installed Xcode version or 'auto'",
            arguments: [
                CLIArgument("version", description: "Installed version, build, or 'auto'", completion: .dynamic { context in
                    let installed = await XcodeOperations.completeInstalledVersions(context)
                    return ([("auto", "Select automatically")] + installed).filter { $0.0.hasPrefix(context.current) }
                }),
            ]
        )

        struct Input: Sendable {
            let selector: String
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            [TraceAttribute("selector", .string(input.selector))]
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(selector: parsed.requiredPositional(0, name: "version"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
            _ = try await context.requireMacOSRuntime()
            if input.selector == "auto" {
                try await context.services.xcode.selectAutomatically()
            } else {
                let target = try await context.services.xcode.resolveInstalled(input.selector)
                try await context.services.xcode.select(target)
            }
            return EmptyOutput()
        }
    }

    nonisolated struct XcodeDeleteOperation: AppOperation {
        static let id = "xcode.delete"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "delete"],
            aliases: ["rm", "remove"],
            summary: "Delete an installed Xcode version",
            arguments: [
                CLIArgument("version", description: "Installed version or build", completion: .dynamic {
                    await XcodeOperations.completeInstalledVersions($0)
                }),
            ]
        )

        struct Input: Sendable {
            let selector: String
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            [TraceAttribute("selector", .string(input.selector))]
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(selector: parsed.requiredPositional(0, name: "version"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
            _ = try await context.requireMacOSRuntime()
            let target = try await context.services.xcode.resolveInstalled(input.selector)
            try await context.services.xcode.delete(target)
            return EmptyOutput()
        }
    }

    nonisolated struct XcodeAccountEntry: Codable, Equatable, Sendable {
        let username: String
        let name: String?
    }

    nonisolated struct XcodeAccountListOperation: AppOperation {
        static let id = "xcode.account.list"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "account", "list"],
            aliases: ["ls"],
            summary: "List signed-in Xcode accounts"
        )

        struct Output: OperationOutput, Equatable {
            let accounts: [XcodeAccountEntry]

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(accounts)
            }

            func renderText(context _: OperationTextContext) -> String {
                accounts.map(\.username).joined(separator: "\n")
            }
        }

        static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let usernames = try await context.services.xcode.accounts()
            let entries = await MainActor.run {
                usernames.map { username in
                    XcodeAccountEntry(
                        username: username,
                        name: context.services.xcode.rawAccountName(for: username)
                    )
                }
            }
            return Output(accounts: entries)
        }
    }

    nonisolated struct XcodeAccountLoginOperation: AppOperation {
        static let id = "xcode.account.login"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "account", "login"],
            summary: "Sign in to Xcode with an Apple Account",
            options: [
                CLIOption(long: "server", kind: .value(placeholder: "<address>"), description: "Anisette server address", completion: .values(XcodeStore.anisetteServers)),
            ],
            arguments: [
                CLIArgument("account", description: "Apple Account email", multiplicity: .optional, completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
            ]
        )

        struct Input: Sendable {
            var account: String?
            var anisetteServer: String?
        }

        struct Output: OperationOutput, Equatable {
            let username: String

            func renderText(context _: OperationTextContext) -> String {
                "Signed in as \(username)"
            }
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            var attrs: [TraceAttribute] = []
            if let account = input.account { attrs.append(TraceAttribute("account", .string(account))) }
            if let server = input.anisetteServer { attrs.append(TraceAttribute("server", .string(server))) }
            return attrs
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(account: parsed.optionalPositional(0), anisetteServer: parsed.value("server"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let adapter = context.prompt.appleDeveloperPrompt(account: input.account)
            let username = try await context.services.xcode.signIn(using: adapter, anisetteServer: input.anisetteServer)
            return Output(username: username)
        }
    }

    nonisolated struct XcodeAccountLogoutOperation: AppOperation {
        static let id = "xcode.account.logout"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "account", "logout"],
            aliases: ["rm", "remove"],
            summary: "Remove a signed-in Xcode account",
            arguments: [
                CLIArgument("account", description: "Signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
            ]
        )

        struct Input: Sendable {
            let account: String
        }

        struct Output: OperationOutput, Equatable {
            let username: String

            func renderText(context _: OperationTextContext) -> String {
                "Signed out of \(username)"
            }
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            [TraceAttribute("account", .string(input.account))]
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(account: parsed.requiredPositional(0, name: "account"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let removed = try await context.services.xcode.signOut(input.account)
            return Output(username: removed)
        }
    }

    nonisolated struct XcodeAccountServerOperation: AppOperation {
        static let id = "xcode.account.server"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "account", "server"],
            summary: "Show or change the virtual Mac Anisette server",
            arguments: [
                CLIArgument("address", description: "Anisette server hostname or URL", multiplicity: .optional, completion: .values(XcodeStore.anisetteServers)),
            ]
        )

        struct Input: Sendable {
            var server: String?
        }

        struct Output: OperationOutput, Equatable {
            let server: String
            let isRegistered: Bool
            let usesAnisetteServer: Bool
            let updated: Bool

            func renderText(context _: OperationTextContext) -> String {
                updated ? "" : server
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(server: parsed.optionalPositional(0))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            if let server = input.server {
                try await context.services.xcode.setAnisetteServer(server)
            }
            let mac = try await context.services.xcode.virtualMac()
            return Output(
                server: mac.server,
                isRegistered: mac.isRegistered,
                usesAnisetteServer: mac.usesAnisetteServer,
                updated: input.server != nil
            )
        }
    }

    nonisolated struct XcodeTeamEntry: Codable, Equatable, Sendable {
        let account: String
        let id: String
        let name: String
        let role: String
        let kind: String

        init(account: String, team: XcodeTeam) {
            self.account = account
            id = team.id
            name = team.name
            role = team.role
            kind = team.kind.rawValue
        }
    }

    nonisolated struct XcodeTeamListOperation: AppOperation {
        static let id = "xcode.team.list"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "team", "list"],
            aliases: ["ls"],
            summary: "List Apple Developer teams for signed-in accounts",
            options: [
                CLIOption(short: "a", long: "account", kind: .value(placeholder: "<account>"), description: "Filter by signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
            ]
        )

        struct Input: Sendable {
            var account: String?
        }

        struct Output: OperationOutput, Equatable {
            let teams: [XcodeTeamEntry]

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(teams)
            }

            func renderText(context _: OperationTextContext) -> String {
                guard !teams.isEmpty else { return "" }
                var rows = [["ID", "NAME", "KIND", "ROLE", "ACCOUNT"]]
                for item in teams {
                    rows.append([item.id, item.name, item.kind, item.role.isEmpty ? "-" : item.role, item.account])
                }
                return HostCommands.table(rows)
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(account: parsed.value("account"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let accounts = try await XcodeOperations.resolveAccounts(explicit: input.account, store: context.services.xcode)
            var entries: [XcodeTeamEntry] = []
            for account in accounts {
                let portal = try await context.services.xcode.portal(for: account)
                let teams = try await portal.teams()
                entries.append(contentsOf: teams.map { XcodeTeamEntry(account: account, team: $0) })
            }
            return Output(teams: entries)
        }
    }

    nonisolated struct XcodeTeamShowOperation: AppOperation {
        static let id = "xcode.team.show"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "team", "show"],
            aliases: ["inspect"],
            summary: "Inspect an Apple Developer team",
            options: [
                CLIOption(short: "a", long: "account", kind: .value(placeholder: "<account>"), description: "Signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
            ],
            arguments: [
                CLIArgument("team", description: "Team ID or name"),
            ]
        )

        struct Input: Sendable {
            let team: String
            var account: String?
        }

        struct Output: OperationOutput, Equatable {
            let team: XcodeTeamEntry

            func encode(to encoder: any Encoder) throws {
                try team.encode(to: encoder)
            }

            func renderText(context _: OperationTextContext) -> String {
                [
                    "id: \(team.id)",
                    "name: \(team.name)",
                    "kind: \(team.kind)",
                    "role: \(team.role.isEmpty ? "-" : team.role)",
                    "account: \(team.account)",
                ].joined(separator: "\n")
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(team: parsed.requiredPositional(0, name: "team"), account: parsed.value("account"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let resolved = try await XcodeOperations.resolveTeam(
                selector: input.team,
                account: input.account,
                store: context.services.xcode
            )
            return Output(team: XcodeTeamEntry(account: resolved.account, team: resolved.team))
        }
    }

    nonisolated struct XcodeSigningCertListOperation: AppOperation {
        static let id = "xcode.certificate.list"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "certificate", "list"],
            aliases: ["ls"],
            summary: "List Xcode signing certificates for a team",
            options: [
                CLIOption(short: "a", long: "account", kind: .value(placeholder: "<account>"), description: "Signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
                CLIOption(short: "t", long: "team", kind: .value(placeholder: "<team>"), description: "Team ID or name"),
            ]
        )

        struct Input: Sendable {
            var account: String?
            var team: String?
        }

        struct Output: OperationOutput {
            let account: String
            let team: XcodeTeam
            let certificates: XcodeCertificateList

            func renderText(context _: OperationTextContext) -> String {
                var lines = ""
                if !certificates.items.isEmpty {
                    var rows = [["SERIAL", "TYPE", "NAME", "STATUS", "EXPIRES"]]
                    for cert in certificates.items {
                        rows.append([
                            cert.id,
                            cert.typeName,
                            cert.title.isEmpty ? cert.name : cert.title,
                            cert.status.codeName,
                            cert.expires.ISO8601Format(),
                        ])
                    }
                    lines += HostCommands.table(rows)
                }
                if let warning = certificates.warning, !warning.isEmpty {
                    if !lines.isEmpty { lines += "\n" }
                    lines += "warning: \(warning)"
                }
                return lines
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(account: parsed.value("account"), team: parsed.value("team"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let resolved = try await XcodeOperations.resolveTeam(
                selector: input.team,
                account: input.account,
                store: context.services.xcode
            )
            let list = try await resolved.portal.certificates(for: resolved.team)
            return Output(account: resolved.account, team: resolved.team, certificates: list)
        }
    }

    nonisolated struct XcodeSigningCertCreateOperation: AppOperation {
        static let id = "xcode.certificate.create"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "certificate", "create"],
            summary: "Create and install a signing certificate for a team",
            options: [
                CLIOption(short: "a", long: "account", kind: .value(placeholder: "<account>"), description: "Signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
                CLIOption(short: "t", long: "team", kind: .value(placeholder: "<team>"), description: "Team ID or name"),
            ],
            arguments: [
                CLIArgument("type", description: "Certificate type ID or name (e.g. 'Apple Development')", multiplicity: .optional),
            ]
        )

        struct Input: Sendable {
            var type: String?
            var team: String?
            var account: String?
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(type: parsed.optionalPositional(0), team: parsed.value("team"), account: parsed.value("account"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> XcodeSigningCertListOperation.Output {
            _ = try await context.requireMacOSRuntime()
            let resolved = try await XcodeOperations.resolveTeam(
                selector: input.team,
                account: input.account,
                store: context.services.xcode
            )
            let current = try await resolved.portal.certificates(for: resolved.team)
            guard !current.creationTypes.isEmpty else {
                throw DarwinError(.portalFailed, "no certificate types can be created for team \(resolved.team.name)")
            }
            let targetType: XcodeCertificateList.CreationType
            if let requested = input.type {
                guard let matched = current.creationTypes.first(where: {
                    $0.id.caseInsensitiveCompare(requested) == .orderedSame
                        || $0.name.caseInsensitiveCompare(requested) == .orderedSame
                }) else {
                    let available = current.creationTypes.map { "\($0.name) (\($0.id))" }.joined(separator: ", ")
                    throw DarwinError(.certificateNotFound, "unknown certificate type '\(requested)'; available: \(available)")
                }
                targetType = matched
            } else {
                targetType = try await context.prompt.choose(
                    title: String(localized: "Create Certificate"),
                    from: current.creationTypes.sorted { $0.name < $1.name },
                    label: \.name,
                    subtitle: \.id
                )
            }
            try await resolved.portal.create(targetType, for: resolved.team)
            let updated = try await resolved.portal.certificates(for: resolved.team)
            return XcodeSigningCertListOperation.Output(account: resolved.account, team: resolved.team, certificates: updated)
        }
    }

    nonisolated struct XcodeSigningCertRevokeOperation: AppOperation {
        static let id = "xcode.certificate.revoke"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "certificate", "revoke"],
            summary: "Revoke a signing certificate on the Apple Developer portal",
            options: [
                CLIOption(short: "a", long: "account", kind: .value(placeholder: "<account>"), description: "Signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
                CLIOption(short: "t", long: "team", kind: .value(placeholder: "<team>"), description: "Team ID or name"),
            ],
            arguments: [
                CLIArgument("serial", description: "Certificate serial number"),
            ]
        )

        struct Input: Sendable {
            let serial: String
            var team: String?
            var account: String?
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(
                serial: parsed.requiredPositional(0, name: "serial"),
                team: parsed.value("team"),
                account: parsed.value("account")
            )
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
            _ = try await context.requireMacOSRuntime()
            let resolved = try await XcodeOperations.resolveTeam(
                selector: input.team,
                account: input.account,
                store: context.services.xcode
            )
            let list = try await resolved.portal.certificates(for: resolved.team)
            guard let target = list.items.first(where: { $0.id.caseInsensitiveCompare(input.serial) == .orderedSame }) else {
                throw DarwinError(.certificateNotFound, "no certificate with serial \(input.serial)")
            }
            guard target.canRevoke else {
                throw OperationError(.permissionDenied, "certificate \(target.id) cannot be revoked")
            }
            try await resolved.portal.revoke(target, for: resolved.team)
            return EmptyOutput()
        }
    }

    nonisolated struct XcodeSigningCertSyncOperation: AppOperation {
        static let id = "xcode.certificate.sync"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "certificate", "sync"],
            summary: "Synchronize signing certificates and manual profiles for a team",
            options: [
                CLIOption(short: "a", long: "account", kind: .value(placeholder: "<account>"), description: "Signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
                CLIOption(short: "t", long: "team", kind: .value(placeholder: "<team>"), description: "Team ID or name"),
            ]
        )

        struct Input: Sendable {
            var account: String?
            var team: String?
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(account: parsed.value("account"), team: parsed.value("team"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> XcodeSigningCertListOperation.Output {
            _ = try await context.requireMacOSRuntime()
            let resolved = try await XcodeOperations.resolveTeam(
                selector: input.team,
                account: input.account,
                store: context.services.xcode
            )
            if resolved.team.kind != .appStoreConnect {
                try await resolved.portal.downloadManualProfiles(for: resolved.team)
            }
            let list = try await resolved.portal.certificates(for: resolved.team)
            return XcodeSigningCertListOperation.Output(account: resolved.account, team: resolved.team, certificates: list)
        }
    }

    nonisolated extension XcodeProvisioningProfile: OperationOutput {
        func renderText(context _: OperationTextContext) -> String {
            var lines = [
                "uuid: \(uuid)",
                "name: \(name)",
                "status: \(isExpired ? "expired" : "valid")",
            ]
            if let teamName {
                let teamDisplay = teamID.map { "\(teamName) (\($0))" } ?? teamName
                lines.append("team: \(teamDisplay)")
            } else if let teamID {
                lines.append("team: \(teamID)")
            }
            if let applicationIdentifier {
                lines.append("app-id: \(applicationIdentifier)")
            }
            if !platforms.isEmpty {
                lines.append("platforms: \(platforms.joined(separator: ", "))")
            }
            if let creationDate {
                lines.append("created: \(creationDate.ISO8601Format())")
            }
            if let expirationDate {
                lines.append("expires: \(expirationDate.ISO8601Format())")
            }
            lines.append("devices: \(provisionsAllDevices ? "all" : String(provisionedDevices.count))")
            lines.append("path: \(path)")
            return lines.joined(separator: "\n")
        }
    }

    private nonisolated func completeInstalledProfiles(_ context: CLICompletionContext) async -> [(value: String, description: String)] {
        guard let container = await context.services.system.runtime as? DarwinContainerRuntime,
              let user = await MainActor.run(body: { context.services.containers.activeContainer?.metadata.defaultUser }),
              let profiles = try? await XcodeProvisioningProfile.list(in: container, user: user)
        else { return [] }
        return profiles
            .map { ($0.uuid, $0.name) }
            .filter { $0.0.lowercased().hasPrefix(context.current.lowercased()) || context.current.isEmpty }
    }

    nonisolated struct XcodeProfileListOperation: AppOperation {
        static let id = "xcode.profile.list"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "profile", "list"],
            aliases: ["ls"],
            summary: "List installed provisioning profiles"
        )

        struct Output: OperationOutput, Equatable {
            let profiles: [XcodeProvisioningProfile]

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(profiles)
            }

            func renderText(context _: OperationTextContext) -> String {
                guard !profiles.isEmpty else { return "" }
                var rows = [["UUID", "NAME", "TEAM", "STATUS", "EXPIRES"]]
                for profile in profiles {
                    rows.append([
                        profile.uuid,
                        profile.name,
                        profile.teamName ?? profile.teamID ?? "-",
                        profile.isExpired ? "expired" : "valid",
                        profile.expirationDate?.ISO8601Format() ?? "-",
                    ])
                }
                return HostCommands.table(rows)
            }
        }

        static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
            let container = try await context.requireMacOSRuntime()
            let active = try await context.requireActiveContainer(platform: .macOS)
            let profiles = try await XcodeProvisioningProfile.list(in: container, user: active.metadata.defaultUser)
            return Output(profiles: profiles)
        }
    }

    nonisolated struct XcodeProfileShowOperation: AppOperation {
        static let id = "xcode.profile.show"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "profile", "show"],
            aliases: ["inspect"],
            summary: "Inspect an installed provisioning profile",
            arguments: [
                CLIArgument("profile", description: "Profile UUID or name", completion: .dynamic {
                    await completeInstalledProfiles($0)
                }),
            ]
        )

        struct Input: Sendable {
            let selector: String
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(selector: parsed.requiredPositional(0, name: "profile"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> XcodeProvisioningProfile {
            let container = try await context.requireMacOSRuntime()
            let active = try await context.requireActiveContainer(platform: .macOS)
            let profiles = try await XcodeProvisioningProfile.list(in: container, user: active.metadata.defaultUser)
            return try XcodeProvisioningProfile.resolve(input.selector, in: profiles)
        }
    }

    nonisolated struct XcodeProfileDownloadOperation: AppOperation {
        static let id = "xcode.profile.download"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "profile", "download"],
            aliases: ["sync"],
            summary: "Download manual provisioning profiles for a team",
            options: [
                CLIOption(short: "a", long: "account", kind: .value(placeholder: "<account>"), description: "Signed-in Apple Account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
                CLIOption(short: "t", long: "team", kind: .value(placeholder: "<team>"), description: "Team ID or name"),
            ]
        )

        struct Input: Sendable {
            var account: String?
            var team: String?
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(account: parsed.value("account"), team: parsed.value("team"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> XcodeProfileListOperation.Output {
            let container = try await context.requireMacOSRuntime()
            let active = try await context.requireActiveContainer(platform: .macOS)
            let resolved = try await XcodeOperations.resolveTeam(
                selector: input.team,
                account: input.account,
                store: context.services.xcode
            )
            try await resolved.portal.downloadManualProfiles(for: resolved.team)
            let profiles = try await XcodeProvisioningProfile.list(in: container, user: active.metadata.defaultUser)
            return XcodeProfileListOperation.Output(profiles: profiles)
        }
    }

    nonisolated struct XcodeProfileDeleteOperation: AppOperation {
        static let id = "xcode.profile.delete"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "profile", "delete"],
            aliases: ["rm", "remove"],
            summary: "Delete an installed provisioning profile",
            arguments: [
                CLIArgument("profile", description: "Profile UUID or name", completion: .dynamic {
                    await completeInstalledProfiles($0)
                }),
            ]
        )

        struct Input: Sendable {
            let selector: String
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(selector: parsed.requiredPositional(0, name: "profile"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
            let container = try await context.requireMacOSRuntime()
            let active = try await context.requireActiveContainer(platform: .macOS)
            let profiles = try await XcodeProvisioningProfile.list(in: container, user: active.metadata.defaultUser)
            let target = try XcodeProvisioningProfile.resolve(input.selector, in: profiles)
            context.target("provisioning_profile", id: target.uuid, name: target.name)
            try await container.runtime.fileSystem.removeIfPresent(target.path)
            return EmptyOutput()
        }
    }

    nonisolated struct XcodeProfileCleanOperation: AppOperation {
        static let id = "xcode.profile.clean"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["xcode", "profile", "clean"],
            summary: "Remove expired (or all) provisioning profiles",
            options: [
                CLIOption(short: "a", long: "all", kind: .flag, description: "Remove all installed provisioning profiles"),
            ]
        )

        struct Input: Sendable {
            var removeAll = false
        }

        struct Output: OperationOutput, Equatable {
            let removed: [String]

            func renderText(context _: OperationTextContext) -> String {
                removed.isEmpty ? "No provisioning profiles to remove." : "Removed \(removed.count) provisioning \(removed.count == 1 ? "profile" : "profiles")."
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            Input(removeAll: parsed.flag("all"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            let container = try await context.requireMacOSRuntime()
            let active = try await context.requireActiveContainer(platform: .macOS)
            let profiles = try await XcodeProvisioningProfile.list(in: container, user: active.metadata.defaultUser)
            let targets = input.removeAll ? profiles : profiles.filter(\.isExpired)
            for profile in targets {
                try await container.runtime.fileSystem.removeIfPresent(profile.path)
            }
            return Output(removed: targets.map(\.uuid))
        }
    }
#endif
