import CoreLocation
import Foundation
import SwiptermKit

nonisolated struct HostCommands: Sendable {
    let platform: ContainerPlatform
    let caller: Caller
    let system: ContainerSystem
    let store: ContainerStore
    let settings: AppSettings
    let fonts: ImportedFontStore
    let powerUsage: PowerUsageStore
    let sessionManager: TerminalSessionManager?
    let location: HostLocation
    #if DEBUG || SIDELOAD
        let jit: JITController
        let xcode: XcodeStore
    #endif
    let hostMounts: HostMountStore
    let catalog: LinuxDistributionCatalogStore

    struct Failure: LocalizedError {
        let message: String
        var status: Int32 = 1

        var errorDescription: String? {
            message
        }
    }

    static let helpFlags: [(value: String, description: String)] = [
        ("-h", "Show help"),
        ("--help", "Show help"),
    ]

    #if !DEBUG && !SIDELOAD
        private static let caffeinateModes: [(value: String, description: String)] = [
            ("on", "Enable background execution"),
            ("off", "Disable background execution"),
            ("status", "Show current status"),
        ]
    #endif

    private static let completionShells: [(value: String, description: String)] = [
        ("bash", "Bash completion script"),
        ("zsh", "Zsh completion script"),
        ("fish", "Fish completion script"),
        ("nushell", "Nushell completion script"),
    ]

    struct Command: Sendable {
        let name: String
        let arguments: String
        let description: String
        var platform: ContainerPlatform?
        var caller: Caller?
        var help: String?
        var alias: String?

        func matches(_ name: String) -> Bool {
            self.name == name || alias == name
        }

        func isAvailable(on platform: ContainerPlatform, to caller: Caller) -> Bool {
            (self.platform == nil || self.platform == platform) && (self.caller == nil || self.caller == caller)
        }

        var syntax: String {
            arguments.isEmpty ? name : "\(name) \(arguments)"
        }
    }

    private static let allCommands: [Command] = {
        var list: [Command] = []
        #if JAILBREAK
            list.append(Command(name: "exec", arguments: "[options] [<command> [arg...]]", description: "Run a command or shell in the active container", caller: .host, help: execUsage))
        #endif
        list.append(contentsOf: [
            Command(name: "open", arguments: "<url|file...>", description: "Open a URL or preview files on the host"),
            Command(name: "share", arguments: "<file|url...>", description: "Share files or URLs on the host"),
            Command(name: "save", arguments: "<file...>", description: "Save files to the host"),
            Command(name: "pick", arguments: "[options] [<dest>]", description: "Import files, folders or photos from the host", help: pickUsage),
            Command(name: "location", arguments: "[options]", description: "Read device location", help: locationUsage),
        ])
        #if !DEBUG && !SIDELOAD
            list.append(Command(name: "caffeinate", arguments: "[\(caffeinateModes.map(\.value).joined(separator: "|"))]", description: "Manage background execution"))
        #endif
        #if DEBUG || SIDELOAD
            list.append(Command(name: "select", arguments: selectArguments, description: "Select system tools", platform: .macOS, help: selectUsage))
            list.append(Command(name: "xcode", arguments: xcodeArguments, description: xcodeDescription, platform: .macOS, help: xcodeUsage))
            list.append(Command(name: "device", arguments: deviceArguments, description: deviceDescription, platform: .macOS, help: deviceUsage))
            list.append(Command(name: "jit", arguments: "[status|on|off]", description: "Manage JIT compilation", platform: ContainerPlatform.macOS.supportsJIT ? nil : .linux, help: jitUsage))
            if HostExecution.isAvailable {
                list.append(Command(name: "host", arguments: "[options] [<command> [arg...]]", description: "Run a command or shell on the host", caller: .guest, help: hostUsage))
            }
        #endif
        list.append(contentsOf: [
            Command(name: "mount", arguments: mountCommandArguments, description: "Mount or list host directories", help: mountUsage),
            Command(name: "umount", arguments: "<dir>", description: "Unmount a host directory", help: umountUsage, alias: "unmount"),
            Command(name: "port", arguments: "[<command>]", description: "Manage container port forwarding", help: portUsage),
            Command(name: "usb", arguments: "[<command>]", description: "Manage USB devices", help: usbUsage),
            Command(name: "container", arguments: "<command>", description: "Manage containers"),
            Command(name: "power", arguments: "[options|reset]", description: "Show or reset power usage statistics", help: powerUsageText),
            Command(name: "font", arguments: "[<command>]", description: "Manage terminal fonts", help: fontUsage),
            Command(name: "tab", arguments: "[<command>]", description: "Manage terminal tabs", help: tabUsage),
            Command(name: "reclaim", arguments: "", description: "Reclaim guest memory caches", platform: .linux),
            Command(name: "restart", arguments: "", description: "Restart the active container"),
            Command(name: "completion", arguments: "<\(completionShells.map(\.value).joined(separator: "|"))>", description: "Generate shell completion script"),
        ])
        return list
    }()

    private static func commands(for platform: ContainerPlatform, caller: Caller) -> [Command] {
        allCommands.filter { $0.isAvailable(on: platform, to: caller) }
    }

    private static let accuracyLevels: [(value: String, description: String)] = [
        ("reduced", "Reduced (~5 km, lowest power)"),
        ("3km", "Three kilometers"),
        ("1km", "One kilometer"),
        ("100m", "Hundred meters"),
        ("10m", "Nearest ten meters"),
        ("best", "Best accuracy"),
        ("nav", "Best for navigation"),
    ]

    private static let locationOptions: [(short: Character, long: String, value: String?, description: String)] = [
        ("w", "watch", nil, "Stream location updates continuously"),
        ("a", "accuracy", "<level>", "Desired location accuracy"),
        ("j", "json", nil, "Format output as JSON lines"),
        ("h", "help", nil, "Show help"),
    ]

    private var swiptermUsage: String {
        let rows = Self.commands(for: platform, caller: caller).map { ($0.syntax, $0.description) }
        return Self.usage("swipterm <command> [options]", [
            ("commands", rows + [("help [command]", "Show help for a command")]),
        ])
    }

    private static let locationUsage = usage("swipterm location [options]", [
        ("options", locationOptions.map { option in
            ("-\(option.short), --\(option.long)" + (option.value.map { " \($0)" } ?? ""), option.description)
        }),
        ("levels", accuracyLevels.map { ($0.value, $0.description) }),
    ])

    #if !DEBUG && !SIDELOAD
        private static let caffeinateUsage = commandUsage("caffeinate")
    #endif
    private static let completionUsage = commandUsage("completion")

    static func usage(_ synopsis: String, _ sections: [(title: String, rows: [(syntax: String, description: String)])]) -> String {
        let width = sections.flatMap(\.rows).map(\.syntax.count).max()! + 2
        var text = "usage: \(synopsis)\n"
        for section in sections {
            text += "\n\(section.title):\n"
            for row in section.rows {
                text += "  " + row.syntax.padding(toLength: width, withPad: " ", startingAt: 0) + row.description + "\n"
            }
        }
        return text
    }

    static func table(_ rows: [[String]]) -> String {
        let widths = rows[0].indices.map { column in rows.map { $0[column].count }.max()! }
        return rows.map { row in
            zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces) + "\n"
        }.joined()
    }

    static func commandUsage(_ name: String, invokedAs commandName: String? = nil) -> String {
        let command = allCommands.first { $0.name == name }!
        let prefix = commandName ?? "swipterm \(name)"
        return command.arguments.isEmpty ? "usage: \(prefix)\n" : "usage: \(prefix) \(command.arguments)\n"
    }

    private struct LocationOptions: Sendable {
        var watch = false
        var accuracy: HostLocation.Accuracy?
        var json = false
        var help = false
    }

    private struct LocationPayload: Encodable {
        let latitude: Double
        let longitude: Double
        let horizontalAccuracy: Double
        let altitude: Double?
        let verticalAccuracy: Double?
        let speed: Double?
        let speedAccuracy: Double?
        let course: Double?
        let courseAccuracy: Double?
        let floor: Int?
        let accuracyAuthorization: String
        let timestamp: String
    }

    func register(on runtime: any ContainerRuntime) async throws {
        let fileSystem = runtime.fileSystem
        try await runtime.registerHostCommand(named: "swipterm") { invocation in
            try await run(Invocation(invocation, fileSystem: fileSystem))
        }
        for name in ["open", "xdg-open"] {
            try await runtime.registerHostCommand(named: name) { invocation in
                try await handleOpen(Invocation(invocation, fileSystem: fileSystem), arguments: invocation.arguments[...], commandName: name, strictHelp: false)
            }
        }
        #if DEBUG || SIDELOAD
            if platform == .macOS {
                try await runtime.registerHostCommand(named: "/usr/local/libexec/swipterm-tool") { invocation in
                    try await requestToolInstallation(invocation)
                }
            }
        #endif
        try await HostFetchCommand.register(on: runtime, store: store)
        try await ShellCompletion.install(on: runtime.fileSystem, platform: platform)
    }

    func run(_ invocation: Invocation) async throws -> Int32 {
        guard let subcommand = invocation.arguments.first else {
            try await invocation.standardError.write(Data(swiptermUsage.utf8))
            return 2
        }
        let rest = invocation.arguments.dropFirst()
        let topic = subcommand == "help" ? rest.first : subcommand
        guard let topic, subcommand != "-h", subcommand != "--help" else {
            try await invocation.standardOutput.write(Data(swiptermUsage.utf8))
            return 0
        }
        if subcommand == "__complete" {
            return try await handleCompleteQuery(invocation, arguments: rest)
        }
        let command = Self.commands(for: platform, caller: caller).first { $0.matches(topic) }
        if subcommand == "help", let command {
            let help = command.name == "container" ? containerUsage : command.help ?? Self.commandUsage(command.name)
            try await invocation.standardOutput.write(Data(help.utf8))
            return 0
        }
        switch command?.name {
        #if JAILBREAK
            case "exec":
                return try await handleExec(invocation, arguments: rest)
        #endif
        case "open":
            return try await handleOpen(invocation, arguments: rest, commandName: "swipterm open", strictHelp: true)
        case "share":
            return try await handleShare(invocation, arguments: rest)
        case "save":
            return try await handleSave(invocation, arguments: rest)
        case "pick":
            return try await handlePick(invocation, arguments: rest)
        case "location":
            return try await handleLocation(invocation, arguments: rest)
        #if !DEBUG && !SIDELOAD
            case "caffeinate":
                return try await handleCaffeinate(invocation, arguments: rest)
        #endif
        #if DEBUG || SIDELOAD
            case "device":
                return try await handleDevice(invocation, arguments: rest)
            case "jit":
                return try await handleJIT(invocation, arguments: rest)
            case "host":
                return try await handleHost(invocation, arguments: rest)
        #endif
        #if DEBUG || SIDELOAD
            case "select":
                return try await handleSelect(invocation, arguments: rest)
            case "xcode":
                return try await handleXcode(invocation, arguments: rest)
        #endif
        case "mount":
            return try await handleMount(invocation, arguments: rest)
        case "umount":
            return try await handleUnmount(invocation, arguments: rest)
        case "port":
            return try await handlePort(invocation, arguments: rest)
        case "usb":
            return try await handleUSB(invocation, arguments: rest)
        case "container":
            return try await handleContainer(invocation, arguments: rest)
        case "power":
            return try await handlePower(invocation, arguments: rest)
        case "font":
            return try await handleFont(invocation, arguments: rest)
        case "tab":
            return try await handleTab(invocation, arguments: rest)
        case "reclaim":
            return try await handleReclaim(invocation, arguments: rest)
        case "restart":
            return try await handleRestart(invocation, arguments: rest)
        case "completion":
            return try await handleCompletion(invocation, arguments: rest)
        default:
            try await invocation.standardError.write(Data("swipterm: unknown command: \(topic)\n".utf8))
            return 2
        }
    }

    #if !DEBUG && !SIDELOAD
        private func handleCaffeinate(
            _ invocation: Invocation,
            arguments: ArraySlice<String>
        ) async throws -> Int32 {
            if arguments.count > 1 {
                try await invocation.standardError.write(Data(Self.caffeinateUsage.utf8))
                return 2
            }
            switch arguments.first {
            case nil, "on", "off":
                do {
                    if arguments.first == "off" {
                        try await location.setCaffeinateEnabled(false)
                    } else {
                        try await location.enableCaffeinateFromCommand()
                    }
                    return 0
                } catch {
                    return await invocation.standardError.report(error, for: "swipterm caffeinate")
                }
            case "status":
                let enabled = await MainActor.run { settings.isCaffeinateEnabled && location.isKeepingBackgroundAlive }
                try await invocation.standardOutput.write(Data((enabled ? "enabled\n" : "disabled\n").utf8))
                return 0
            case "-h", "--help":
                try await invocation.standardOutput.write(Data(Self.caffeinateUsage.utf8))
                return 0
            default:
                try await invocation.standardError.write(Data(Self.caffeinateUsage.utf8))
                return 2
            }
        }
    #endif

    private func handleCompletion(
        _ invocation: Invocation,
        arguments: ArraySlice<String>
    ) async throws -> Int32 {
        guard arguments.count == 1, let target = arguments.first else {
            try await invocation.standardError.write(Data(Self.completionUsage.utf8))
            return 2
        }
        switch target {
        case "-h", "--help":
            try await invocation.standardOutput.write(Data(Self.completionUsage.utf8))
            return 0
        case "bash":
            try await invocation.standardOutput.write(Data(ShellCompletion.bashScript.utf8))
            return 0
        case "zsh":
            try await invocation.standardOutput.write(Data(ShellCompletion.zshScript(for: platform).utf8))
            return 0
        case "fish":
            try await invocation.standardOutput.write(Data(ShellCompletion.fishScript.utf8))
            return 0
        case "nushell", "nu":
            try await invocation.standardOutput.write(Data(ShellCompletion.nushellScript.utf8))
            return 0
        default:
            try await invocation.standardError.write(Data("swipterm completion: unsupported shell: \(target)\n\(Self.completionUsage)".utf8))
            return 2
        }
    }

    private func handleCompleteQuery(
        _ invocation: Invocation,
        arguments: ArraySlice<String>
    ) async throws -> Int32 {
        var descriptions = false
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let arg = arguments[index]
            index = arguments.index(after: index)
            if arg == "--" {
                break
            }
            if arg == "--descriptions" {
                descriptions = true
            }
        }
        let words = index < arguments.endIndex ? Array(arguments[index...]) : [""]
        if words.first == "font" {
            try? await fonts.bootstrap()
        }
        let needsSystemFonts = words.count >= 2 && words[0] == "font" && words[1] == "use"
        #if DEBUG || SIDELOAD
            let needsXcodeAccounts = words.count >= 4 && words[0] == "xcode" && words[1] == "account"
                && (words[2] == "login" || words[2] == "logout")
            let xcodeAccounts = needsXcodeAccounts ? (try? await xcode.accounts()) ?? [] : []
            let xcodeVersions = await xcodeVersionCompletions(for: words)
            let tools = await selectCompletions(words)
        #else
            let xcodeAccounts: [String] = []
            let xcodeVersions: [(value: String, description: String)] = []
            let tools: [(value: String, description: String)] = []
        #endif
        let state = await MainActor.run {
            let otherContainers = store.containers.filter { $0.id != store.activeContainerID }.map { ($0.metadata.name, $0.metadata.platform) }
            let allContainers = store.containers.map { ($0.metadata.name, $0.id, $0.metadata.platform) }
            let activeMounts = hostMounts.entries.map { ($0.mount.guestPath, invocation.displayPath($0.mount.displayHost)) }
            var unforwardedPorts: [(String, String)] = []
            var forwardedPorts: [(String, String)] = []
            for port in system.network.ports {
                let spec = port.id.transportProtocol == .tcp ? String(port.id.number) : "\(port.id.number)/udp"
                let proc = port.processes.compactMap(\.name).first ?? port.id.transportProtocol.rawValue.uppercased()
                if port.isForwarded, port.failure == nil {
                    forwardedPorts.append((spec, proc))
                } else {
                    unforwardedPorts.append((spec, proc))
                }
            }
            let importedFonts = fonts.fonts.map(\.familyName)
            let allMonospace = needsSystemFonts ? Self.monospaceFontFamilies() : []
            let tabs = sessionManager?.sessions.map { (String($0.number), $0.title) } ?? []
            return CompletionState(
                otherContainers: otherContainers,
                allContainers: allContainers,
                mounts: activeMounts,
                unforwardedPorts: unforwardedPorts,
                forwardedPorts: forwardedPorts,
                importedFonts: importedFonts,
                allMonospaceFonts: allMonospace,
                tabs: tabs,
                usb: usbCompletionState(),
                xcodeAccounts: xcodeAccounts,
                xcodeVersions: xcodeVersions,
                tools: tools
            )
        }
        let items = Self.completionCandidates(for: words, state: state, platform: platform, caller: caller)
        guard !items.isEmpty else {
            return 0
        }
        var output = ""
        for item in items {
            if descriptions {
                output += "\(item.value)\t\(item.description)\n"
            } else {
                output += "\(item.value)\n"
            }
        }
        try await invocation.standardOutput.write(Data(output.utf8))
        return 0
    }

    private static func completionCandidates(
        for words: [String],
        state: CompletionState,
        platform: ContainerPlatform,
        caller: Caller
    ) -> [(value: String, description: String)] {
        let commands = commands(for: platform, caller: caller)
        let subcommands = commands.map { (value: $0.name, description: $0.description) }
        let first = words[0]
        if words.count == 1 {
            if first.hasPrefix("-") {
                return helpFlags.filter { $0.value.hasPrefix(first) }
            }
            return (subcommands + [("help", "Show help for a command")]).filter { $0.value.hasPrefix(first) }
        }

        let current = words[words.count - 1]
        let previous = words.count >= 3 ? words[words.count - 2] : nil
        let prior = words.dropFirst().dropLast()
        if prior.contains("--") {
            return []
        }
        if first == "help" {
            guard words.count == 2, !current.hasPrefix("-") else { return [] }
            return subcommands.filter { $0.value.hasPrefix(current) }
        }

        switch commands.first(where: { $0.matches(first) })?.name {
        case "completion":
            if current.hasPrefix("-") {
                return helpFlags.filter { $0.value.hasPrefix(current) }
            }
            guard words.count == 2 else { return [] }
            return completionShells.filter { $0.value.hasPrefix(current) }

        #if JAILBREAK
            case "exec":
                return execCompletionCandidates(for: Array(words.dropFirst()))
        #endif

        case "open", "share", "save", "reclaim", "restart":
            guard current.hasPrefix("-") else { return [] }
            return helpFlags.filter { $0.value.hasPrefix(current) }

        case "pick":
            return pickCompletionCandidates(for: Array(words.dropFirst()))

        case "container":
            return containerCompletionCandidates(
                for: Array(words.dropFirst()),
                platform: platform,
                caller: caller,
                otherContainers: state.otherContainers,
                allContainers: state.allContainers
            )

        case "mount":
            return mountCompletionCandidates(for: Array(words.dropFirst()), caller: caller)

        case "umount":
            return unmountCompletionCandidates(for: Array(words.dropFirst()), mounts: state.mounts)

        case "port":
            return portCompletionCandidates(
                for: Array(words.dropFirst()),
                unforwarded: state.unforwardedPorts,
                forwarded: state.forwardedPorts
            )

        case "usb":
            return usbCompletionCandidates(for: Array(words.dropFirst()), state: state.usb)

        case "power":
            return powerCompletionCandidates(for: Array(words.dropFirst()))

        case "font":
            return fontCompletionCandidates(
                for: Array(words.dropFirst()),
                imported: state.importedFonts,
                allMonospace: state.allMonospaceFonts
            )

        case "tab":
            return tabCompletionCandidates(for: Array(words.dropFirst()), tabs: state.tabs)

        #if DEBUG || SIDELOAD
            case "jit":
                if current.hasPrefix("-") {
                    return helpFlags.filter { $0.value.hasPrefix(current) }
                }
                guard words.count == 2 else { return [] }
                return jitModes.filter { $0.value.hasPrefix(current) }

            case "host":
                return hostCompletionCandidates(for: Array(words.dropFirst()))

            case "device":
                guard words.count == 2 else { return [] }
                return Self.deviceCommands.map { ($0.name, $0.description) }.filter { $0.0.hasPrefix(current) }
        #endif

        #if DEBUG || SIDELOAD
            case "select":
                return state.tools

            case "xcode":
                return xcodeCompletionCandidates(
                    for: Array(words.dropFirst()),
                    accounts: state.xcodeAccounts,
                    versions: state.xcodeVersions
                )
        #endif

        #if !DEBUG && !SIDELOAD
            case "caffeinate":
                if current.hasPrefix("-") {
                    return helpFlags.filter { $0.value.hasPrefix(current) }
                }
                guard words.count == 2 else { return [] }
                return caffeinateModes.filter { $0.value.hasPrefix(current) }
        #endif

        case "location":
            if let previous, previous == "--accuracy" || isShortAccuracyOption(previous) {
                return accuracyLevels.filter { $0.value.hasPrefix(current) }
            }
            if current.hasPrefix("--accuracy=") {
                let prefix = String(current.dropFirst("--accuracy=".count))
                return accuracyLevels
                    .filter { $0.value.hasPrefix(prefix) }
                    .map { ("--accuracy=\($0.value)", $0.description) }
            }
            if current.hasPrefix("-a"), !current.hasPrefix("--"), current.count > 2 {
                let prefix = String(current.dropFirst(2))
                return accuracyLevels
                    .filter { $0.value.hasPrefix(prefix) }
                    .map { ("-a\($0.value)", $0.description) }
            }

            func hasShortFlag(_ ch: Character) -> Bool {
                prior.contains { token in
                    guard token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 1 else { return false }
                    if let aIndex = token.dropFirst().firstIndex(of: "a") {
                        return token[token.index(after: token.startIndex) ... aIndex].contains(ch)
                    }
                    return token.dropFirst().contains(ch)
                }
            }

            let includeShort = current.hasPrefix("-") && !current.hasPrefix("--")
            var flags: [(value: String, description: String)] = []
            for option in locationOptions {
                let long = "--\(option.long)"
                guard !prior.contains(where: { $0 == long || $0.hasPrefix(long + "=") }), !hasShortFlag(option.short) else { continue }
                if includeShort {
                    flags.append(("-\(option.short)", option.description))
                }
                flags.append((long, option.description))
            }
            return flags.filter { $0.value.hasPrefix(current) }

        default:
            return []
        }
    }

    private func handleLocation(
        _ invocation: Invocation,
        arguments: ArraySlice<String>
    ) async throws -> Int32 {
        let options: LocationOptions
        do {
            options = try Self.parseLocationOptions(arguments)
        } catch let error as Failure {
            try await invocation.standardError.write(Data("swipterm location: \(error.message)\n\(Self.locationUsage)".utf8))
            return 2
        }
        if options.help {
            try await invocation.standardOutput.write(Data(Self.locationUsage.utf8))
            return 0
        }

        do {
            try await location.prepareAccess(accuracy: options.accuracy)
            if options.watch {
                try await streamLocations(invocation, options: options)
            } else {
                let (location, accuracyAuth) = try await location.nextLocation(accuracy: options.accuracy)
                try await Self.writeLocation(location, accuracyAuthorization: accuracyAuth, json: options.json, to: invocation.standardOutput)
            }
            return 0
        } catch let error as POSIXError where error.code == .EPIPE {
            return 0
        } catch {
            return await invocation.standardError.report(error, for: "swipterm location")
        }
    }

    private static func parseLocationOptions(_ arguments: ArraySlice<String>) throws -> LocationOptions {
        var options = LocationOptions()
        var index = arguments.startIndex
        while index < arguments.endIndex {
            let argument = arguments[index]
            index = arguments.index(after: index)
            if argument == "--" {
                if index < arguments.endIndex {
                    throw Failure(message: "unexpected argument: \(arguments[index])")
                }
                break
            }
            if argument.hasPrefix("--") {
                if let equals = argument.firstIndex(of: "=") {
                    let flag = argument[..<equals]
                    let value = String(argument[argument.index(after: equals)...])
                    guard flag == "--accuracy" else {
                        throw Failure(message: "unknown option: \(flag)")
                    }
                    guard let accuracy = HostLocation.Accuracy(argument: value) else {
                        throw Failure(message: "invalid accuracy: \(value)")
                    }
                    options.accuracy = accuracy
                    continue
                }
                switch argument {
                case "--watch":
                    options.watch = true
                case "--json":
                    options.json = true
                case "--help":
                    options.help = true
                case "--accuracy":
                    guard index < arguments.endIndex else {
                        throw Failure(message: "missing value for --accuracy")
                    }
                    let value = arguments[index]
                    index = arguments.index(after: index)
                    guard let accuracy = HostLocation.Accuracy(argument: value) else {
                        throw Failure(message: "invalid accuracy: \(value)")
                    }
                    options.accuracy = accuracy
                default:
                    throw Failure(message: "unknown option: \(argument)")
                }
                continue
            }
            if argument.hasPrefix("-"), argument.count > 1 {
                var chars = argument.dropFirst()[...]
                while let flag = chars.popFirst() {
                    switch flag {
                    case "w":
                        options.watch = true
                    case "j":
                        options.json = true
                    case "h":
                        options.help = true
                    case "a":
                        let value: String
                        if !chars.isEmpty {
                            value = String(chars)
                            chars = chars[chars.endIndex...]
                        } else {
                            guard index < arguments.endIndex else {
                                throw Failure(message: "missing value for -a")
                            }
                            value = arguments[index]
                            index = arguments.index(after: index)
                        }
                        guard let accuracy = HostLocation.Accuracy(argument: value) else {
                            throw Failure(message: "invalid accuracy: \(value)")
                        }
                        options.accuracy = accuracy
                    default:
                        throw Failure(message: "unknown option: -\(flag)")
                    }
                }
                continue
            }
            throw Failure(message: "unexpected argument: \(argument)")
        }
        return options
    }

    private static func isShortAccuracyOption(_ token: String) -> Bool {
        guard token.hasPrefix("-"), !token.hasPrefix("--"), token.count >= 2 else { return false }
        let flags = token.dropFirst()
        guard flags.last == "a" else { return false }
        return flags.dropLast().allSatisfy { flag in locationOptions.contains { $0.short == flag && $0.value == nil } }
    }

    private final class StreamLeaseState: @unchecked Sendable {
        private let lock = NSLock()
        private var leaseID: UUID?
        private var terminated = false

        func attach(_ id: UUID) -> Bool {
            lock.withLock {
                guard !terminated else { return false }
                leaseID = id
                return true
            }
        }

        func terminate() -> UUID? {
            lock.withLock {
                terminated = true
                let id = leaseID
                leaseID = nil
                return id
            }
        }
    }

    private func streamLocations(
        _ invocation: Invocation,
        options: LocationOptions
    ) async throws {
        let stream = AsyncThrowingStream<(CLLocation, CLAccuracyAuthorization), any Error> { continuation in
            let state = StreamLeaseState()
            continuation.onTermination = { _ in
                if let leaseID = state.terminate() {
                    Task { @MainActor in
                        location.removeLease(leaseID)
                    }
                }
            }
            Task { @MainActor in
                let leaseID = location.addLease(accuracy: options.accuracy) { result in
                    switch result {
                    case let .success(value):
                        continuation.yield(value)
                    case let .failure(error):
                        continuation.finish(throwing: error)
                    }
                }
                if !state.attach(leaseID) {
                    location.removeLease(leaseID)
                }
            }
        }
        for try await (location, accuracyAuth) in stream {
            try Task.checkCancellation()
            try await Self.writeLocation(location, accuracyAuthorization: accuracyAuth, json: options.json, to: invocation.standardOutput)
        }
    }

    private static func writeLocation(
        _ location: CLLocation,
        accuracyAuthorization: CLAccuracyAuthorization,
        json: Bool,
        to output: PipeWriter
    ) async throws {
        let line: Data
        if json {
            let hasVertical = location.verticalAccuracy >= 0
            let hasSpeed = location.speed >= 0
            let hasSpeedAccuracy = location.speedAccuracy >= 0
            let hasCourse = location.course >= 0
            let hasCourseAccuracy = location.courseAccuracy >= 0
            let payload = LocationPayload(
                latitude: location.coordinate.latitude,
                longitude: location.coordinate.longitude,
                horizontalAccuracy: location.horizontalAccuracy,
                altitude: hasVertical ? location.altitude : nil,
                verticalAccuracy: hasVertical ? location.verticalAccuracy : nil,
                speed: hasSpeed ? location.speed : nil,
                speedAccuracy: hasSpeedAccuracy ? location.speedAccuracy : nil,
                course: hasCourse ? location.course : nil,
                courseAccuracy: hasCourseAccuracy ? location.courseAccuracy : nil,
                floor: location.floor?.level,
                accuracyAuthorization: accuracyAuthorization == .fullAccuracy ? "full" : "reduced",
                timestamp: location.timestamp.ISO8601Format()
            )
            let encoder = JSONEncoder()
            var encoded = try encoder.encode(payload)
            encoded.append(0x0A)
            line = encoded
        } else {
            var parts = [
                String(format: "%.6f,%.6f", location.coordinate.latitude, location.coordinate.longitude),
                String(format: "±%.1fm", location.horizontalAccuracy),
            ]
            if location.verticalAccuracy >= 0 {
                parts.append(String(format: "alt %.1fm", location.altitude))
            }
            if accuracyAuthorization != .fullAccuracy {
                parts.append("(reduced)")
            }
            line = Data((parts.joined(separator: " ") + "\n").utf8)
        }
        try await output.write(line)
    }
}
