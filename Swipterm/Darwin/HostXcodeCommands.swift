#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit
    import UniformTypeIdentifiers

    nonisolated extension HostCommands {
        static let xcodeArguments = "<command>"
        static let xcodeDescription = "Install Xcode or manage accounts"

        static let xcodeUsage = usage("swipterm xcode <command>", [
            ("commands", [
                ("install [<file.xip>]", "Install or update Xcode from an archive"),
                ("account [<command>]", "Manage Xcode developer accounts"),
            ]),
        ])

        private static let xcodeInstallUsage = usage("swipterm xcode install [<file.xip>]", [
            ("install or update Xcode", [
                ("install", "Choose an Xcode archive in Files"),
                ("install <file.xip>", "Use an archive in this container or a mounted folder"),
            ]),
        ])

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
            accounts: [String]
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
                let commands: [(value: String, description: String)] = [
                    ("install", "Install or update Xcode from an archive"),
                    ("account", "Manage Xcode developer accounts"),
                ]
                return commands.filter { $0.value.hasPrefix(current) }
            }
            switch words[0] {
            case "install":
                guard words.count == 2, current.hasPrefix("-") else { return [] }
                return helpFlags.filter { $0.value.hasPrefix(current) }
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
            case "install":
                return try await handleXcodeInstall(invocation, arguments: rest)
            case "account":
                return try await handleXcodeAccount(invocation, arguments: rest)
            default:
                try await invocation.standardError.write(Data(Self.xcodeUsage.utf8))
                return 2
            }
        }

        private func handleXcodeInstall(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            var rest = arguments
            if let first = rest.first, first == "-h" || first == "--help" {
                try await invocation.standardOutput.write(Data(Self.xcodeInstallUsage.utf8))
                return 0
            }
            let endOptions = rest.first == "--"
            if endOptions {
                rest.removeFirst()
            }
            guard rest.count <= 1, endOptions || rest.first?.hasPrefix("-") != true else {
                try await invocation.standardError.write(Data(Self.xcodeInstallUsage.utf8))
                return 2
            }

            do {
                let (container, user) = try await activeDarwinContainer()
                guard let archive = try await xcodeArchive(rest.first, for: invocation) else {
                    return 1
                }
                let file = try await Self.openArchive(archive)
                try Task.checkCancellation()

                let (progress, updates) = AsyncStream.makeStream(of: Int.self, bufferingPolicy: .bufferingNewest(1))
                async let installation: String = {
                    defer { updates.finish() }
                    return try await container.runtime.installXcode(from: file, as: user) { progress in
                        if case let .extracting(fraction) = progress {
                            updates.yield(Int(fraction * 100))
                        }
                    }
                }()
                var last = -1
                for await percent in progress where percent > last {
                    try await invocation.standardError.write(Data("\rInstalling Xcode… \(percent)%".utf8))
                    last = percent
                }
                if last >= 0 {
                    try await invocation.standardError.write(Data("\n".utf8))
                }
                let path = try await installation
                try await invocation.standardOutput.write(Data("Installed Xcode in \(path)\n".utf8))
                return 0
            } catch is CancellationError {
                return 1
            } catch {
                try await invocation.standardError.write(Data("swipterm xcode install: \(error.localizedDescription)\n".utf8))
                return 1
            }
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

        private func xcodeArchive(_ path: String?, for invocation: Invocation) async throws -> URL? {
            guard let path else {
                let archives = UTType(filenameExtension: "xip")!
                return try await HostModalPresenter.presentDocumentPicker(.openFiles(allowsMultiple: false, contentTypes: [archives]))?.first
            }
            return try await invocation.fileSystem.hostURL(for: invocation.path(path), writable: false, followingLast: true)
        }

        /// Coordination downloads the file when a file provider has not done so yet.
        @concurrent
        private static func openArchive(_ url: URL) async throws -> FileHandle {
            try url.withSecurityScopedAccess {
                var coordinationError: NSError?
                var result: Result<FileHandle, any Error>?
                NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { url in
                    result = Result { try FileHandle(forReadingFrom: url) }
                }
                if let coordinationError {
                    throw coordinationError
                }
                return try result!.get()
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
#endif
