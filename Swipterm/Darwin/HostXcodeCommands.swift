#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    nonisolated extension HostCommands {
        static let xcodeArguments = "<command>"
        static let xcodeDescription = "Install Xcode or manage accounts"

        static let xcodeUsage = usage("swipterm xcode <command>", [
            ("commands", xcodeCommands.map { ($0.syntax, $0.description) }),
        ])

        private static let xcodeCommands: [(name: String, syntax: String, description: String)] = {
            var commands = [
                (name: "list", syntax: "list", description: "List installed versions"),
                (name: "install", syntax: "install [options]", description: "Install another version"),
                (name: "switch", syntax: "switch <version>", description: "Use another installed version"),
                (name: "delete", syntax: "delete <version>", description: "Delete an installed version"),
                (name: "account", syntax: "account [<command>]", description: "Manage Xcode developer accounts"),
            ]
            if AppleDeveloperAuth.isAvailable {
                commands[0].description = "List installed versions and those to download"
            }
            return commands
        }()

        private static let xcodeInstallUsage = usage(
            AppleDeveloperAuth.isAvailable ? "swipterm xcode install [options]" : "swipterm xcode install --file <file.xip>",
            [("options", xcodeInstallOptions.map { ("\($0.flag) \($0.value)", $0.description) })]
        )

        private static let xcodeInstallOptions: [(flag: String, value: String, description: String)] = {
            let file = (flag: "--file", value: "<file.xip>", description: "Install an Xcode archive")
            guard AppleDeveloperAuth.isAvailable else { return [file] }
            return [(flag: "--version", value: "<version>", description: "Download this version instead of the latest release"), file]
        }()

        private static let xcodeAccountUsage = usage("swipterm xcode account [<command>]", [
            ("commands", [
                ("list", "List signed-in Xcode accounts (default)"),
                ("login [<account>]", "Sign in with an Apple Account"),
                ("logout <account>", "Remove a signed-in Xcode account"),
                ("server [<address>]", "Show or change the anisette server"),
            ]),
        ])

        /// Public servers that run the software of macOS. Apple rejects what those with the software of other systems create.
        private static let anisetteServers: [(value: String, description: String)] = [
            ("ani.iloader.app", "iloader"),
            ("ani3.stikstore.app", "StikStore"),
            ("mac-ani.jkcoxson.com", "jkcoxson"),
            ("new.ani.sidestore.io", "SideStore"),
        ]

        static func xcodeCompletionCandidates(
            for words: [String],
            accounts: [String],
            versions: [(value: String, description: String)]
        ) -> [(value: String, description: String)] {
            let current = words.last ?? ""
            let prior = words.dropLast()
            if prior.contains("--") {
                return []
            }
            if words.count == 1 {
                if current.hasPrefix("-") {
                    return helpFlags.filter { $0.value.hasPrefix(current) }
                }
                return xcodeCommands.map { ($0.name, $0.description) }.filter { $0.0.hasPrefix(current) }
            }
            switch words[0] {
            case "install":
                if prior.last == "--version" {
                    return versions.filter { $0.value.hasPrefix(current) }
                }
                guard words.count == 2 else { return [] }
                return (xcodeInstallOptions.map { ($0.flag, $0.description) } + helpFlags).filter { $0.0.hasPrefix(current) }
            case "switch", "delete":
                guard words.count == 2 else { return [] }
                return versions.filter { $0.value.hasPrefix(current) }
            case "account":
                if words.count == 2 {
                    if current.hasPrefix("-") {
                        return helpFlags.filter { $0.value.hasPrefix(current) }
                    }
                    let actions: [(value: String, description: String)] = [
                        ("list", "List signed-in Xcode accounts"),
                        ("login", "Sign in with an Apple Account"),
                        ("logout", "Remove a signed-in Xcode account"),
                        ("server", "Show or change the anisette server"),
                    ]
                    return actions.filter { $0.value.hasPrefix(current) }
                }
                if words.count == 3 {
                    if current.hasPrefix("-") {
                        return helpFlags.filter { $0.value.hasPrefix(current) }
                    }
                    if words[1] == "login" || words[1] == "logout" {
                        return accounts
                            .filter { $0.localizedCaseInsensitiveContains(current) || current.isEmpty }
                            .map { ($0, "Xcode account") }
                    }
                    if words[1] == "server" {
                        return anisetteServers.filter { $0.value.hasPrefix(current) }
                    }
                }
                return []
            default:
                return []
            }
        }

        func handleXcode(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            var rest = arguments
            guard let command = rest.popFirst() else {
                try await invocation.standardError.write(Data(Self.xcodeUsage.utf8))
                return 2
            }
            if command == "help" || command == "-h" || command == "--help" {
                try await invocation.standardOutput.write(Data(Self.xcodeUsage.utf8))
                return 0
            }
            switch command {
            case "list", "ls":
                return try await handleXcodeList(invocation, arguments: rest)
            case "install":
                return try await handleXcodeInstall(invocation, arguments: rest)
            case "switch", "delete", "rm":
                return try await handleInstalledXcode(invocation, command: command, arguments: rest)
            case "account":
                return try await handleXcodeAccount(invocation, arguments: rest)
            default:
                try await invocation.standardError.write(Data(Self.xcodeUsage.utf8))
                return 2
            }
        }

        private func handleXcodeList(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            guard arguments.isEmpty else {
                try await invocation.standardError.write(Data(Self.xcodeUsage.utf8))
                return 2
            }
            do {
                try await xcode.refresh()
                let installed = await xcode.installed
                let releases = AppleDeveloperAuth.isAvailable ? try await XcodeRelease.available() : []
                var rows = [["VERSION", "BUILD", "STATUS", "DOWNLOAD"]]
                for xcode in installed where !releases.contains(where: { $0.build == xcode.build }) {
                    rows.append([xcode.version, xcode.build, xcode.isSelected ? "active" : "installed", "-"])
                }
                for release in releases {
                    let xcode = installed.first { $0.build == release.build }
                    let status = xcode.map { $0.isSelected ? "active" : "installed" } ?? "-"
                    rows.append([release.id, release.build, status, ConsoleFormat.size(release.archiveSize)])
                }
                try await invocation.standardOutput.write(Data(Self.table(rows).utf8))
                return 0
            } catch is CancellationError {
                return 1
            } catch {
                try await invocation.standardError.write(Data("swipterm xcode list: \(error.localizedDescription)\n".utf8))
                return 1
            }
        }

        private func handleXcodeInstall(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            if let first = arguments.first, first == "-h" || first == "--help" {
                try await invocation.standardOutput.write(Data(Self.xcodeInstallUsage.utf8))
                return 0
            }
            let flag = arguments.first
            guard flag == nil ? AppleDeveloperAuth.isAvailable
                : arguments.count == 2 && Self.xcodeInstallOptions.contains(where: { $0.flag == flag })
            else {
                try await invocation.standardError.write(Data(Self.xcodeInstallUsage.utf8))
                return 2
            }

            let installation: XcodeInstallation
            do {
                let source: XcodeInstallation.Source
                switch flag {
                case "--file":
                    let path = invocation.path(arguments.last!)
                    source = try await .archive(invocation.fileSystem.hostURL(for: path, writable: false, followingLast: true)!)
                case "--version":
                    let version = arguments.last!
                    guard let release = try await XcodeRelease.available().first(where: { [$0.id, $0.build].contains(version) }) else {
                        throw Failure(message: "no such version of Xcode: \(version)")
                    }
                    source = .release(release)
                default:
                    let latest = try await XcodeRelease.available().first { $0.channel == .release }!
                    try await xcode.refresh()
                    if let installed = await xcode.installed.first(where: { $0.build == latest.build }) {
                        try await invocation.standardOutput.write(
                            Data("The latest release, Xcode \(installed.displayName), is already installed\n".utf8)
                        )
                        return 0
                    }
                    source = .release(latest)
                }
                installation = try await xcode.install(source)
            } catch is CancellationError {
                return 1
            } catch {
                try await invocation.standardError.write(Data("swipterm xcode install: \(error.localizedDescription)\n".utf8))
                return 1
            }

            // The console shows why an installation fails.
            guard let xcode = try? await invocation.show(installation.console, during: { try await installation.xcode }) else {
                return 1
            }
            try await invocation.standardOutput.write(Data("Installed Xcode \(xcode.displayName) in \(xcode.path)\r\n".utf8))
            return 0
        }

        private func handleInstalledXcode(
            _ invocation: Invocation,
            command: String,
            arguments: ArraySlice<String>
        ) async throws -> Int32 {
            guard arguments.count == 1, let version = arguments.first, !version.hasPrefix("-") else {
                try await invocation.standardError.write(Data(Self.xcodeUsage.utf8))
                return 2
            }
            do {
                let target = try await installedXcode(version)
                if command == "switch" {
                    try await xcode.select(target)
                } else {
                    try await xcode.delete(target)
                }
                return 0
            } catch is CancellationError {
                return 1
            } catch {
                try await invocation.standardError.write(Data("swipterm xcode \(command): \(error.localizedDescription)\n".utf8))
                return 1
            }
        }

        func installedXcode(_ version: String) async throws -> DarwinXcode {
            try await xcode.refresh()
            let installed = await xcode.installed
            var matches = installed.filter { [$0.version, $0.build].contains(version) }
            if matches.isEmpty, version.contains("-"), let release = try? await XcodeRelease.available().first(where: { $0.id == version }) {
                matches = installed.filter { $0.build == release.build }
            }
            guard let match = matches.first else {
                throw Failure(message: "Xcode \(version) is not installed")
            }
            guard matches.count == 1 else {
                let builds = matches.map(\.build).joined(separator: ", ")
                throw Failure(message: "several installed versions are \(version), specify a build: \(builds)")
            }
            return match
        }

        private func handleXcodeAccount(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            var rest = arguments
            let subcommand = rest.popFirst()
            if subcommand == "help" || subcommand == "-h" || subcommand == "--help" {
                try await invocation.standardOutput.write(Data(Self.xcodeAccountUsage.utf8))
                return 0
            }
            let action = subcommand ?? "list"
            if let first = rest.first, first == "-h" || first == "--help" {
                try await invocation.standardOutput.write(Data(Self.xcodeAccountUsage.utf8))
                return 0
            }
            let endOptions = rest.first == "--"
            if endOptions {
                rest.removeFirst()
            }

            switch action {
            case "list", "ls":
                guard rest.isEmpty else {
                    try await invocation.standardError.write(Data(Self.xcodeAccountUsage.utf8))
                    return 2
                }
                do {
                    let (container, user) = try await activeDarwinContainer()
                    let accounts = try await container.runtime.xcodeAccounts(as: user)
                    if !accounts.isEmpty {
                        try await invocation.standardOutput.write(Data((accounts.joined(separator: "\n") + "\n").utf8))
                    }
                    return 0
                } catch is CancellationError {
                    return 1
                } catch {
                    try await invocation.standardError.write(Data("swipterm xcode account list: \(error.localizedDescription)\n".utf8))
                    return 1
                }

            case "login":
                guard rest.count <= 1, endOptions || rest.first?.hasPrefix("-") != true else {
                    try await invocation.standardError.write(Data(Self.xcodeAccountUsage.utf8))
                    return 2
                }
                let console = await XcodeTerminalConsole(invocation)
                do {
                    let (container, user) = try await activeDarwinContainer()
                    let virtualMac = try await container.runtime.virtualMac(of: user)
                    // Like the Xcode of the container, which uses the virtual Mac of its user if there is one.
                    let anisette: any AnisetteProvider = if SystemAnisette.isAvailable, !virtualMac.isRegistered {
                        try SystemAnisette()
                    } else {
                        VirtualMacAnisette(runtime: container.runtime, user: user)
                    }
                    if !SystemAnisette.isAvailable, !virtualMac.isRegistered {
                        try await console.writeError("""
                        Xcode will sign in as a virtual Mac, which the anisette server \(virtualMac.server) runs.
                        The server sees your IP address and the identity of the virtual Mac, but not your Apple Account or password.
                        To use another server, run "swipterm xcode account server <address>".

                        """)
                    }
                    let initialUsername = rest.first?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let username: String
                    if let initialUsername, !initialUsername.isEmpty {
                        username = initialUsername
                    } else {
                        let entered = try await console.readLine(prompt: "Apple Account: ", echo: true)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !entered.isEmpty else {
                            throw Failure(message: "Apple Account is required")
                        }
                        username = entered
                    }
                    let password = try await console.readLine(prompt: "Password: ", echo: false)
                    guard !password.isEmpty else {
                        throw Failure(message: "Password is required")
                    }

                    let prompt = XcodeAccountAuthPrompt(
                        inform: { message in
                            try await console.writeError(message + "\n")
                        },
                        readVerificationCode: { allowSMS in
                            let label = allowSMS
                                ? "Verification code (or \"sms\" for text message): "
                                : "Verification code: "
                            return try await console.readLine(prompt: label, echo: true)
                        },
                        choosePhoneNumber: { phones in
                            for (index, phone) in phones.enumerated() {
                                try await console.writeError("  \(index + 1)) \(phone.displayNumber)\n")
                            }
                            while true {
                                let reply = try await console.readLine(
                                    prompt: "Select phone number [1-\(phones.count)]: ",
                                    echo: true
                                ).trimmingCharacters(in: .whitespacesAndNewlines)
                                if let choice = Int(reply), (1 ... phones.count).contains(choice) {
                                    return phones[choice - 1]
                                }
                                try await console.writeError("Enter a number between 1 and \(phones.count).\n")
                            }
                        }
                    )

                    let credentials = try await XcodeAccountAuth.signIn(
                        username: username,
                        password: password,
                        anisette: anisette,
                        prompt: prompt
                    )
                    try Task.checkCancellation()
                    try await container.runtime.saveXcodeAccount(
                        username: credentials.username,
                        alternateDSID: credentials.alternateDSID,
                        token: credentials.token,
                        as: user
                    )
                    try await console.writeOutput("Signed in as \(credentials.username)\n")
                    return 0
                } catch is CancellationError {
                    return 1
                } catch {
                    try await console.writeError("swipterm xcode account login: \(error.localizedDescription)\n")
                    return 1
                }

            case "logout":
                guard rest.count == 1, let username = rest.first, endOptions || !username.hasPrefix("-") else {
                    try await invocation.standardError.write(Data(Self.xcodeAccountUsage.utf8))
                    return 2
                }
                do {
                    let (container, user) = try await activeDarwinContainer()
                    guard let removed = try await container.runtime.removeXcodeAccount(username: username, as: user) else {
                        try await invocation.standardError.write(
                            Data("swipterm xcode account logout: account not found: \(username)\n".utf8)
                        )
                        return 1
                    }
                    try await invocation.standardOutput.write(Data("Signed out of \(removed)\n".utf8))
                    return 0
                } catch is CancellationError {
                    return 1
                } catch {
                    try await invocation.standardError.write(Data("swipterm xcode account logout: \(error.localizedDescription)\n".utf8))
                    return 1
                }

            case "server":
                guard rest.count <= 1, endOptions || rest.first?.hasPrefix("-") != true else {
                    try await invocation.standardError.write(Data(Self.xcodeAccountUsage.utf8))
                    return 2
                }
                do {
                    let (container, user) = try await activeDarwinContainer()
                    if let server = rest.first {
                        try await container.runtime.setAnisetteServer(server, for: user)
                    } else {
                        let server = try await container.runtime.virtualMac(of: user).server
                        try await invocation.standardOutput.write(Data("\(server)\n".utf8))
                    }
                    return 0
                } catch is CancellationError {
                    return 1
                } catch {
                    try await invocation.standardError.write(Data("swipterm xcode account server: \(error.localizedDescription)\n".utf8))
                    return 1
                }

            default:
                try await invocation.standardError.write(Data(Self.xcodeAccountUsage.utf8))
                return 2
            }
        }

        func xcodeAccountCompletionNames() async -> [String] {
            guard let (container, user) = try? await activeDarwinContainer() else {
                return []
            }
            return (try? await container.runtime.xcodeAccounts(as: user)) ?? []
        }

        func xcodeVersionCompletions(for words: [String]) async -> [(value: String, description: String)] {
            guard words.first == "xcode" else { return [] }
            if words.count == 4, words[1] == "install", words[2] == "--version" {
                let releases = await (try? XcodeRelease.available()) ?? []
                return releases.map { ($0.id, "Xcode \($0.displayVersion)") }
            }
            if words.count == 3, ["switch", "delete", "rm"].contains(words[1]), await (try? xcode.refresh()) != nil {
                let installed = await xcode.installed
                return installed.map { ($0.selector(in: installed), "Xcode \($0.displayName)") }
            }
            return []
        }

        private func activeDarwinContainer() async throws -> (DarwinContainerRuntime, String) {
            try await MainActor.run {
                guard let container = system.runtime as? DarwinContainerRuntime,
                      let metadata = store.activeContainer?.metadata
                else {
                    throw ContainerError.noMachine
                }
                return (container, metadata.defaultUser)
            }
        }
    }

    private actor XcodeTerminalConsole {
        private let invocation: HostCommands.Invocation
        private let isRaw: Bool
        private var pending: [UInt8] = []
        private var offset = 0

        init(_ invocation: HostCommands.Invocation) async {
            self.invocation = invocation
            isRaw = (try? await invocation.enableRawTerminal()) != nil
        }

        func writeOutput(_ text: String) async throws {
            try await invocation.standardOutput.write(Data(formatted(text).utf8))
        }

        func writeError(_ text: String) async throws {
            try await invocation.standardError.write(Data(formatted(text).utf8))
        }

        func readLine(prompt: String, echo: Bool) async throws -> String {
            try await writeError(prompt)
            if isRaw {
                return try await readRawLine(echo: echo)
            }
            return try await readCookedLine()
        }

        private func formatted(_ text: String) -> String {
            guard isRaw else { return text }
            return text.replacingOccurrences(of: "\n", with: "\r\n")
        }

        private func nextByte() async throws -> UInt8? {
            if offset < pending.count {
                let byte = pending[offset]
                offset += 1
                return byte
            }
            guard let chunk = try await invocation.standardInput.read(), !chunk.isEmpty else {
                return nil
            }
            pending = Array(chunk)
            offset = 1
            return pending[0]
        }

        private func readCookedLine() async throws -> String {
            var bytes: [UInt8] = []
            while let byte = try await nextByte() {
                if byte == 0x0A {
                    if bytes.last == 0x0D {
                        bytes.removeLast()
                    }
                    return String(decoding: bytes, as: UTF8.self)
                }
                bytes.append(byte)
            }
            if bytes.isEmpty {
                throw CancellationError()
            }
            if bytes.last == 0x0D {
                bytes.removeLast()
            }
            return String(decoding: bytes, as: UTF8.self)
        }

        private func readRawLine(echo: Bool) async throws -> String {
            var bytes: [UInt8] = []
            var echoedChars = 0

            while let byte = try await nextByte() {
                switch byte {
                case 0x03: // Ctrl-C
                    try await invocation.standardError.write(Data("\r\n".utf8))
                    throw CancellationError()

                case 0x04: // Ctrl-D
                    if bytes.isEmpty {
                        try await invocation.standardError.write(Data("\r\n".utf8))
                        throw CancellationError()
                    }
                    try await invocation.standardError.write(Data("\r\n".utf8))
                    return String(decoding: bytes, as: UTF8.self)

                case 0x0D, 0x0A:
                    if byte == 0x0D, offset < pending.count, pending[offset] == 0x0A {
                        offset += 1
                    }
                    try await invocation.standardError.write(Data("\r\n".utf8))
                    return String(decoding: bytes, as: UTF8.self)

                case 0x7F, 0x08: // Delete / Backspace
                    guard !bytes.isEmpty else { continue }
                    // Pop a full UTF-8 scalar (continuation bytes are 10xxxxxx).
                    while let last = bytes.popLast(), (last & 0xC0) == 0x80 {}
                    if echo, echoedChars > 0 {
                        echoedChars -= 1
                        try await invocation.standardError.write(Data("\u{08} \u{08}".utf8))
                    }

                case 0x15: // Ctrl-U
                    bytes.removeAll(keepingCapacity: true)
                    if echo, echoedChars > 0 {
                        let erase = String(repeating: "\u{08} \u{08}", count: echoedChars)
                        echoedChars = 0
                        try await invocation.standardError.write(Data(erase.utf8))
                    }

                case 0x1B: // ESC sequence (e.g. arrow keys)
                    if offset < pending.count {
                        let lead = pending[offset]
                        if lead == 0x5B { // CSI: ESC [ ... finalByte
                            offset += 1
                            while offset < pending.count {
                                let next = pending[offset]
                                offset += 1
                                if next >= 0x40, next <= 0x7E { break }
                            }
                        } else if lead == 0x4F { // SS3: ESC O <char>
                            offset = min(offset + 2, pending.count)
                        }
                    }

                default:
                    guard byte >= 0x20 else { continue }
                    bytes.append(byte)
                    if echo {
                        if (byte & 0xC0) != 0x80 {
                            echoedChars += 1
                        }
                        try await invocation.standardError.write(Data([byte]))
                    }
                }
            }
            try await invocation.standardError.write(Data("\r\n".utf8))
            if bytes.isEmpty {
                throw CancellationError()
            }
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    nonisolated extension DarwinXcode {
        func selector(in installed: [DarwinXcode]) -> String {
            installed.contains { $0.version == version && $0.id != id } ? build : version
        }
    }
#endif
