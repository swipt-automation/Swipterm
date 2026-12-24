import Foundation
import SwiptermKit
import UIKit

nonisolated extension HostCommands {
    static let portCommands: [(name: String, arguments: String, description: String)] = [
        ("list", "", "List listening and forwarded ports"),
        ("forward", "[-u] <port[/tcp|/udp]>...", "Forward container ports to the host"),
        ("unforward", "[-u] <port[/tcp|/udp]>...", "Stop forwarding container ports"),
    ]

    static let portUsage = usage("swipterm port [<command>]", [
        ("commands", portCommands.map { ($0.arguments.isEmpty ? $0.name : "\($0.name) \($0.arguments)", $0.description) }),
    ])

    static let powerOptions: [(short: Character, long: String, value: String?, description: String)] = [
        ("r", "range", "<24h|10d>", "Statistics time window (default: 24h)"),
        ("j", "json", nil, "Format output as JSON"),
        ("h", "help", nil, "Show help"),
    ]

    static let powerUsageText = usage("swipterm power [options|reset]", [
        ("commands", [("reset", "Reset recorded power usage statistics")]),
        ("options", powerOptions.map { ("-\($0.short), --\($0.long)" + ($0.value.map { " \($0)" } ?? ""), $0.description) }),
    ])

    static let fontCommands: [(name: String, arguments: String, description: String)] = [
        ("list", "[-a|--all]", "List current and imported fonts"),
        ("import", "[-u|--use] <file...>", "Import font files from the container"),
        ("use", "<family|theme>", "Set the terminal font family"),
        ("size", "[<8..32>]", "Show or set the terminal font size"),
        ("remove", "<family>", "Remove an imported font family"),
    ]

    static let fontUsage = usage("swipterm font [<command>]", [
        ("commands", fontCommands.map { ($0.arguments.isEmpty ? $0.name : "\($0.name) \($0.arguments)", $0.description) }),
    ])

    static let tabCommands: [(name: String, arguments: String, description: String)] = [
        ("new", "[-d <dir>] [-n <title>] [--] [command...]", "Open a new terminal tab"),
        ("list", "", "List open terminal tabs"),
        ("close", "[<id>]", "Close a terminal tab"),
    ]

    static let tabUsage = usage("swipterm tab [<command>]", [
        ("commands", tabCommands.map { ($0.arguments.isEmpty ? $0.name : "\($0.name) \($0.arguments)", $0.description) }),
    ])

    #if DEBUG || SIDELOAD
        static let jitModes: [(value: String, description: String)] = [
            ("status", "Show current JIT status"),
            ("on", "Enable JIT compilation"),
            ("off", "Disable JIT compilation"),
            ("token", "Set Swipt authentication token"),
        ]

        static let jitUsage = usage("swipterm jit [command]", [
            ("commands", [
                ("status", "Show current JIT status (default)"),
                ("on", "Enable JIT compilation"),
                ("off", "Disable JIT compilation"),
                ("token <token>", "Set Swipt authentication token"),
            ]),
        ])
    #endif

    private struct PowerPayload: Encodable {
        struct ProcessEntry: Encodable {
            let process: String
            let energyNanojoules: UInt64
            let energyMilliwattHours: Double
            let foregroundCPUMicroseconds: UInt64
            let backgroundCPUMicroseconds: UInt64
            let share: Double
        }

        let range: String
        let totalEnergyNanojoules: UInt64
        let foregroundEnergyNanojoules: UInt64
        let backgroundEnergyNanojoules: UInt64
        let totalMilliwattHours: Double
        let processes: [ProcessEntry]
    }

    struct CompletionState: Sendable {
        let otherContainers: [(name: String, platform: ContainerPlatform)]
        let allContainers: [(name: String, id: String, platform: ContainerPlatform)]
        let mounts: [(guestPath: String, hostLabel: String)]
        let unforwardedPorts: [(value: String, description: String)]
        let forwardedPorts: [(value: String, description: String)]
        let importedFonts: [String]
        let allMonospaceFonts: [String]
        let tabs: [(value: String, description: String)]
        let usb: USBCompletionState
        let xcodeAccounts: [String]
    }

    #if DEBUG || SIDELOAD
        func handleJIT(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            switch arguments.first {
            case nil, "status":
                guard arguments.count <= 1 else {
                    try await invocation.standardError.write(Data(Self.jitUsage.utf8))
                    return 2
                }
                let text = await jit.commandStatusDescription
                try await invocation.standardOutput.write(Data((text + "\n").utf8))
                return 0
            case "on":
                guard arguments.count == 1 else {
                    try await invocation.standardError.write(Data(Self.jitUsage.utf8))
                    return 2
                }
                do {
                    try await jit.enableFromCommand()
                    return 0
                } catch is CancellationError {
                    return 1
                } catch {
                    try await invocation.standardError.write(Data("swipterm jit: \(error.localizedDescription)\n".utf8))
                    return 1
                }
            case "off":
                guard arguments.count == 1 else {
                    try await invocation.standardError.write(Data(Self.jitUsage.utf8))
                    return 2
                }
                await MainActor.run { jit.setEnabled(false) }
                return 0
            case "token":
                guard arguments.count == 2 else {
                    try await invocation.standardError.write(Data("usage: swipterm jit token <token>\n".utf8))
                    return 2
                }
                let value = arguments[arguments.index(after: arguments.startIndex)]
                await MainActor.run { jit.updateToken(value) }
                return 0
            case "-h", "--help":
                try await invocation.standardOutput.write(Data(Self.jitUsage.utf8))
                return 0
            default:
                try await invocation.standardError.write(Data(Self.jitUsage.utf8))
                return 2
            }
        }
    #endif

    func handleReclaim(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        let usageText = Self.commandUsage("reclaim")
        if let first = arguments.first {
            if arguments.count == 1, first == "-h" || first == "--help" {
                try await invocation.standardOutput.write(Data(usageText.utf8))
                return 0
            }
            try await invocation.standardError.write(Data(usageText.utf8))
            return 2
        }
        await MainActor.run {
            system.reclaimMemory()
        }
        return 0
    }

    func handleRestart(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        let usageText = Self.commandUsage("restart")
        if let first = arguments.first {
            if arguments.count == 1, first == "-h" || first == "--help" {
                try await invocation.standardOutput.write(Data(usageText.utf8))
                return 0
            }
            try await invocation.standardError.write(Data(usageText.utf8))
            return 2
        }
        await MainActor.run {
            system.restart()
        }
        if caller == .host {
            _ = try await system.bootedRuntime()
        }
        return 0
    }

    func handlePort(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        let subcommand = arguments.first
        let rest = Array(arguments.dropFirst())
        do {
            switch subcommand {
            case nil, "list", "ls":
                if let first = rest.first {
                    if rest.count == 1, first == "-h" || first == "--help" {
                        try await invocation.standardOutput.write(Data(Self.portUsage.utf8))
                        return 0
                    }
                    throw Failure(message: Self.portUsage, status: 2)
                }
                let output = await MainActor.run { listPorts() }
                if !output.isEmpty {
                    try await invocation.standardOutput.write(Data(output.utf8))
                }
                return 0
            case "-h", "--help", "help":
                try await invocation.standardOutput.write(Data(Self.portUsage.utf8))
                return 0
            case "forward", "on", "enable":
                return try await setPortsForwarding(invocation, arguments: rest, enabled: true)
            case "unforward", "off", "disable":
                return try await setPortsForwarding(invocation, arguments: rest, enabled: false)
            default:
                throw Failure(message: "unknown command: \(subcommand!)\n\(Self.portUsage)", status: 2)
            }
        } catch let error as POSIXError where error.code == .EPIPE {
            return 0
        } catch is CancellationError {
            return 1
        } catch let error as Failure {
            let suffix = error.message.hasSuffix("\n") ? "" : "\n"
            try await invocation.standardError.write(Data("swipterm port: \(error.message)\(suffix)".utf8))
            return error.status
        }
    }

    @MainActor
    private func listPorts() -> String {
        let ports = system.network.ports
        guard !ports.isEmpty else { return "" }
        var rows = [["PORT", "PROTO", "FORWARD", "PROCESS", "ADDRESS"]]
        for entry in ports {
            let proto = entry.id.transportProtocol == .tcp ? "tcp" : "udp"
            let forwardState: String = switch entry.failure {
            case .addressInUse:
                "in-use"
            case let .failed(reason):
                "failed (\(reason))"
            case nil:
                entry.isForwarded ? "yes" : "no"
            default:
                entry.isForwarded ? "yes" : "no"
            }
            var names: [String] = []
            var addresses: [String] = []
            for process in entry.processes {
                let name = process.name ?? "-"
                if !names.contains(name) {
                    names.append(name)
                }
                if !addresses.contains(process.address) {
                    addresses.append(process.address)
                }
            }
            rows.append([
                String(entry.id.number),
                proto,
                forwardState,
                names.isEmpty ? "-" : names.joined(separator: ","),
                addresses.isEmpty ? "-" : addresses.joined(separator: ","),
            ])
        }
        let widths = (0 ..< 5).map { column in rows.map { $0[column].count }.max()! }
        return rows.map { row in
            zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces) + "\n"
        }.joined()
    }

    private func setPortsForwarding(
        _ invocation: Invocation,
        arguments: [String],
        enabled: Bool
    ) async throws -> Int32 {
        let name = enabled ? "forward" : "unforward"
        let usageText = "usage: swipterm port \(name) [-u|--udp] <port[/tcp|/udp]>...\n"
        var defaultTransport = ContainerPort.TransportProtocol.tcp
        var specs: [String] = []
        var parsingOptions = true

        for argument in arguments {
            if parsingOptions, argument == "--" {
                parsingOptions = false
                continue
            }
            if parsingOptions, argument == "-h" || argument == "--help" {
                try await invocation.standardOutput.write(Data(usageText.utf8))
                return 0
            }
            if parsingOptions, argument == "-u" || argument == "--udp" {
                defaultTransport = .udp
                continue
            }
            if parsingOptions, argument == "-t" || argument == "--tcp" {
                defaultTransport = .tcp
                continue
            }
            if parsingOptions, argument.hasPrefix("-"), argument.count > 1 {
                throw Failure(message: "unknown option: \(argument)\n\(usageText)", status: 2)
            }
            specs.append(argument)
        }

        guard !specs.isEmpty else {
            throw Failure(message: usageText, status: 2)
        }

        var ports: [ContainerPort] = []
        for spec in specs {
            try ports.append(Self.parsePortSpec(spec, defaultTransport: defaultTransport))
        }

        let targetPorts = ports
        let failureMessage: String? = await MainActor.run {
            for port in targetPorts {
                if let failure = system.network.setForwarding(port, enabled: enabled) {
                    return switch failure {
                    case .addressInUse:
                        "port \(port.number)/\(port.transportProtocol.rawValue) is already in use on host"
                    case let .failed(message):
                        "port \(port.number)/\(port.transportProtocol.rawValue): \(message)"
                    default:
                        nil
                    }
                }
            }
            return nil
        }
        if let failureMessage {
            throw Failure(message: failureMessage)
        }
        return 0
    }

    private static func parsePortSpec(
        _ spec: String,
        defaultTransport: ContainerPort.TransportProtocol
    ) throws -> ContainerPort {
        let parts = spec.split(separator: "/", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(parts.count),
              let number = UInt16(parts[0]),
              number > 0
        else {
            throw Failure(message: "invalid port: \(spec)", status: 2)
        }
        let transport: ContainerPort.TransportProtocol
        if parts.count == 2 {
            switch parts[1].lowercased() {
            case "tcp":
                transport = .tcp
            case "udp":
                transport = .udp
            default:
                throw Failure(message: "invalid protocol in \(spec): expected tcp or udp", status: 2)
            }
        } else {
            transport = defaultTransport
        }
        return ContainerPort(transport, number)
    }

    func handlePower(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        if arguments.count == 1, arguments.first == "reset" {
            await system.resetPowerUsage()
            return 0
        }

        var range = PowerUsageRange.day
        var json = false
        var help = false
        var index = arguments.startIndex

        do {
            while index < arguments.endIndex {
                let argument = arguments[index]
                index = arguments.index(after: index)
                if argument == "--" {
                    if index < arguments.endIndex {
                        throw Failure(message: "unexpected argument: \(arguments[index])\n\(Self.powerUsageText)", status: 2)
                    }
                    break
                }
                if argument.hasPrefix("--range=") {
                    let value = String(argument.dropFirst("--range=".count))
                    range = try Self.parsePowerRange(value)
                    continue
                }
                switch argument {
                case "-r", "--range":
                    guard index < arguments.endIndex else {
                        throw Failure(message: "missing value for \(argument)\n\(Self.powerUsageText)", status: 2)
                    }
                    range = try Self.parsePowerRange(arguments[index])
                    index = arguments.index(after: index)
                case "-j", "--json":
                    json = true
                case "-h", "--help":
                    help = true
                default:
                    if argument.hasPrefix("-"), !argument.hasPrefix("--"), argument.count > 1 {
                        var chars = argument.dropFirst()[...]
                        while let flag = chars.popFirst() {
                            switch flag {
                            case "j":
                                json = true
                            case "h":
                                help = true
                            case "r":
                                let value: String
                                if !chars.isEmpty {
                                    value = String(chars)
                                    chars = chars[chars.endIndex...]
                                } else {
                                    guard index < arguments.endIndex else {
                                        throw Failure(message: "missing value for -r\n\(Self.powerUsageText)", status: 2)
                                    }
                                    value = arguments[index]
                                    index = arguments.index(after: index)
                                }
                                range = try Self.parsePowerRange(value)
                            default:
                                throw Failure(message: "unknown option: -\(flag)\n\(Self.powerUsageText)", status: 2)
                            }
                        }
                        continue
                    }
                    throw Failure(message: "unexpected argument: \(argument)\n\(Self.powerUsageText)", status: 2)
                }
            }

            if help {
                try await invocation.standardOutput.write(Data(Self.powerUsageText.utf8))
                return 0
            }

            await system.flushPowerUsage()
            let selectedRange = range
            let snapshot = await MainActor.run {
                powerUsage.snapshot(range: selectedRange, selectedBucket: nil)
            }

            if json {
                let payload = PowerPayload(
                    range: selectedRange == .day ? "24h" : "10d",
                    totalEnergyNanojoules: snapshot.totalEnergyNanojoules,
                    foregroundEnergyNanojoules: snapshot.foregroundEnergyNanojoules,
                    backgroundEnergyNanojoules: snapshot.backgroundEnergyNanojoules,
                    totalMilliwattHours: Double(snapshot.totalEnergyNanojoules) / 3_600_000_000,
                    processes: snapshot.processes.map { item in
                        PowerPayload.ProcessEntry(
                            process: item.process,
                            energyNanojoules: item.energyNanojoules,
                            energyMilliwattHours: Double(item.energyNanojoules) / 3_600_000_000,
                            foregroundCPUMicroseconds: item.foregroundCPUMicroseconds,
                            backgroundCPUMicroseconds: item.backgroundCPUMicroseconds,
                            share: item.share
                        )
                    }
                )
                let encoder = JSONEncoder()
                var data = try encoder.encode(payload)
                data.append(0x0A)
                try await invocation.standardOutput.write(data)
                return 0
            }

            let totalText = Self.formatEnergyCLI(snapshot.totalEnergyNanojoules)
            let fgText = Self.formatEnergyCLI(snapshot.foregroundEnergyNanojoules)
            let bgText = Self.formatEnergyCLI(snapshot.backgroundEnergyNanojoules)
            var output = "total: \(totalText) (foreground: \(fgText), background: \(bgText))\n"
            if !snapshot.processes.isEmpty {
                var rows = [["PROCESS", "ENERGY", "FG CPU", "BG CPU", "SHARE"]]
                for item in snapshot.processes {
                    rows.append([
                        item.process,
                        Self.formatEnergyCLI(item.energyNanojoules),
                        Self.formatDurationCLI(item.foregroundCPUMicroseconds),
                        Self.formatDurationCLI(item.backgroundCPUMicroseconds),
                        Self.formatShareCLI(item.share),
                    ])
                }
                let widths = (0 ..< 5).map { column in rows.map { $0[column].count }.max()! }
                output += "\n" + rows.map { row in
                    zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                        .joined(separator: "  ").trimmingCharacters(in: .whitespaces) + "\n"
                }.joined()
            }
            try await invocation.standardOutput.write(Data(output.utf8))
            return 0
        } catch let error as POSIXError where error.code == .EPIPE {
            return 0
        } catch is CancellationError {
            return 1
        } catch let error as Failure {
            let suffix = error.message.hasSuffix("\n") ? "" : "\n"
            try await invocation.standardError.write(Data("swipterm power: \(error.message)\(suffix)".utf8))
            return error.status
        }
    }

    private static func parsePowerRange(_ value: String) throws -> PowerUsageRange {
        switch value.lowercased() {
        case "24h", "1d", "day":
            .day
        case "10d", "10days":
            .tenDays
        default:
            throw Failure(message: "invalid range: \(value) (expected 24h or 10d)", status: 2)
        }
    }

    private static func formatEnergyCLI(_ nanojoules: UInt64) -> String {
        let mWh = Double(nanojoules) / 3_600_000_000
        if mWh >= 1000 {
            return String(format: "%.2f Wh", mWh / 1000)
        }
        if mWh >= 10 {
            return String(format: "%.1f mWh", mWh)
        }
        if mWh >= 0.01 {
            return String(format: "%.2f mWh", mWh)
        }
        return nanojoules > 0 ? "<0.01 mWh" : "0 mWh"
    }

    private static func formatDurationCLI(_ microseconds: UInt64) -> String {
        if microseconds == 0 {
            return "0ms"
        }
        if microseconds < 1_000_000 {
            return "\(Int((Double(microseconds) / 1000).rounded()))ms"
        }
        let totalSeconds = microseconds / 1_000_000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return "\(hours)h\(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m\(seconds)s"
        }
        return "\(seconds)s"
    }

    private static func formatShareCLI(_ share: Double) -> String {
        if share > 0, share < 0.01 {
            return "<1%"
        }
        return "\(Int((share * 100).rounded()))%"
    }

    func handleFont(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        await fonts.bootstrap()
        let subcommand = arguments.first
        let rest = Array(arguments.dropFirst())
        do {
            switch subcommand {
            case nil, "list", "ls":
                return try await listFonts(invocation, arguments: rest)
            case "-h", "--help", "help":
                try await invocation.standardOutput.write(Data(Self.fontUsage.utf8))
                return 0
            case "import":
                return try await importFonts(invocation, arguments: rest)
            case "use":
                return try await useFont(invocation, arguments: rest)
            case "size":
                return try await fontSizeCommand(invocation, arguments: rest)
            case "remove", "rm", "delete":
                return try await removeFont(invocation, arguments: rest)
            default:
                throw Failure(message: "unknown command: \(subcommand!)\n\(Self.fontUsage)", status: 2)
            }
        } catch let error as POSIXError where error.code == .EPIPE {
            return 0
        } catch is CancellationError {
            return 1
        } catch let error as Failure {
            let suffix = error.message.hasSuffix("\n") ? "" : "\n"
            try await invocation.standardError.write(Data("swipterm font: \(error.message)\(suffix)".utf8))
            return error.status
        } catch {
            try await invocation.standardError.write(Data("swipterm font: \(error.localizedDescription)\n".utf8))
            return 1
        }
    }

    private func listFonts(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        var showAll = false
        for argument in arguments {
            switch argument {
            case "-a", "--all":
                showAll = true
            case "-h", "--help":
                try await invocation.standardOutput.write(Data("usage: swipterm font list [-a|--all]\n".utf8))
                return 0
            default:
                throw Failure(message: "usage: swipterm font list [-a|--all]", status: 2)
            }
        }
        let includeAll = showAll
        let output = await MainActor.run { () -> String in
            let currentFamily = settings.fontFamily.isEmpty ? "theme" : settings.fontFamily
            var text = "family: \(currentFamily)\nsize: \(Int(settings.fontSize))\n"
            let imported = fonts.fonts
            if !imported.isEmpty {
                text += "\nimported:\n"
                for font in imported {
                    text += "  \(font.familyName) (\(font.fileURL.lastPathComponent))\n"
                }
            }
            if includeAll {
                let importedNames = Set(imported.map(\.familyName))
                let systemFamilies = Self.monospaceFontFamilies().filter { !importedNames.contains($0) }
                if !systemFamilies.isEmpty {
                    text += "\nsystem:\n"
                    for family in systemFamilies {
                        text += "  \(family)\n"
                    }
                }
            }
            return text
        }
        try await invocation.standardOutput.write(Data(output.utf8))
        return 0
    }

    private func importFonts(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        let usageText = "usage: swipterm font import [-u|--use] <file...>\n"
        var activate = false
        var files: [String] = []
        var parsingOptions = true
        for argument in arguments {
            if parsingOptions, argument == "--" {
                parsingOptions = false
                continue
            }
            if parsingOptions, argument == "-h" || argument == "--help" {
                try await invocation.standardOutput.write(Data(usageText.utf8))
                return 0
            }
            if parsingOptions, argument == "-u" || argument == "--use" {
                activate = true
                continue
            }
            if parsingOptions, argument.hasPrefix("-"), argument.count > 1 {
                throw Failure(message: "unknown option: \(argument)\n\(usageText)", status: 2)
            }
            files.append(argument)
        }
        guard !files.isEmpty else {
            throw Failure(message: usageText, status: 2)
        }

        let batchDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SwiptermFonts", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: batchDirectory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: batchDirectory)
        }

        var importedFamilies: [String] = []
        for (index, rawPath) in files.enumerated() {
            let stagedURL = try await stageFile(rawPath, invocation: invocation, in: batchDirectory, index: index)
            let beforeURLs = await MainActor.run { Set(fonts.fonts.map(\.fileURL)) }
            try await fonts.importFile(from: stagedURL)
            let added = await MainActor.run {
                fonts.fonts.first { !beforeURLs.contains($0.fileURL) }?.familyName
            }
            if let added {
                importedFamilies.append(added)
            }
        }

        if activate, let lastFamily = importedFamilies.last {
            await MainActor.run {
                settings.fontFamily = lastFamily
            }
        }
        if !importedFamilies.isEmpty {
            try await invocation.standardOutput.write(Data((importedFamilies.joined(separator: "\n") + "\n").utf8))
        }
        return 0
    }

    private func useFont(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        let usageText = "usage: swipterm font use <family|theme>\n"
        if arguments.count == 1, arguments[0] == "-h" || arguments[0] == "--help" {
            try await invocation.standardOutput.write(Data(usageText.utf8))
            return 0
        }
        guard !arguments.isEmpty else {
            throw Failure(message: usageText, status: 2)
        }
        let requested = arguments.joined(separator: " ")
        if requested.lowercased() == "theme" || requested.lowercased() == "default" {
            await MainActor.run {
                settings.fontFamily = ""
            }
            return 0
        }
        let resolved: String? = await MainActor.run {
            let candidates = fonts.fonts.map(\.familyName) + UIFont.familyNames
            return candidates.first { $0.caseInsensitiveCompare(requested) == .orderedSame }
        }
        guard let resolved else {
            throw Failure(message: "font family not found: \(requested)")
        }
        await MainActor.run {
            settings.fontFamily = resolved
        }
        return 0
    }

    private func fontSizeCommand(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        let usageText = "usage: swipterm font size [<8..32>]\n"
        if arguments.isEmpty {
            let size = await MainActor.run { Int(settings.fontSize) }
            try await invocation.standardOutput.write(Data("\(size)\n".utf8))
            return 0
        }
        if arguments.count == 1, arguments[0] == "-h" || arguments[0] == "--help" {
            try await invocation.standardOutput.write(Data(usageText.utf8))
            return 0
        }
        guard arguments.count == 1, let value = Int(arguments[0]), (8 ... 32).contains(value) else {
            throw Failure(message: "font size must be an integer from 8 to 32\n\(usageText)", status: 2)
        }
        await MainActor.run {
            settings.fontSize = Double(value)
        }
        return 0
    }

    private func removeFont(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        let usageText = "usage: swipterm font remove <family>\n"
        if arguments.count == 1, arguments[0] == "-h" || arguments[0] == "--help" {
            try await invocation.standardOutput.write(Data(usageText.utf8))
            return 0
        }
        guard !arguments.isEmpty else {
            throw Failure(message: usageText, status: 2)
        }
        let requested = arguments.joined(separator: " ")
        let matching = await MainActor.run {
            fonts.fonts.filter {
                $0.familyName.caseInsensitiveCompare(requested) == .orderedSame
                    || $0.fileURL.lastPathComponent.caseInsensitiveCompare(requested) == .orderedSame
            }
        }
        guard !matching.isEmpty else {
            throw Failure(message: "no imported font matching: \(requested)")
        }
        for font in matching {
            try await fonts.delete(font)
        }
        return 0
    }

    @MainActor
    static func monospaceFontFamilies() -> [String] {
        UIFont.familyNames
            .filter { family in
                UIFont.fontNames(forFamilyName: family).contains { name in
                    UIFont(name: name, size: 12)?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true
                }
            }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func handleTab(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        let subcommand = arguments.first
        let rest = Array(arguments.dropFirst())
        do {
            switch subcommand {
            case nil:
                return try await openNewTab(invocation, arguments: [])
            case "new":
                return try await openNewTab(invocation, arguments: rest)
            case "list", "ls":
                guard rest.isEmpty else {
                    if rest.count == 1, rest[0] == "-h" || rest[0] == "--help" {
                        try await invocation.standardOutput.write(Data("usage: swipterm tab list\n".utf8))
                        return 0
                    }
                    throw Failure(message: "usage: swipterm tab list", status: 2)
                }
                let output = try await MainActor.run { try listTabs() }
                try await invocation.standardOutput.write(Data(output.utf8))
                return 0
            case "close":
                return try await closeTab(invocation, arguments: rest)
            case "-h", "--help", "help":
                try await invocation.standardOutput.write(Data(Self.tabUsage.utf8))
                return 0
            default:
                throw Failure(message: "unknown command: \(subcommand!)\n\(Self.tabUsage)", status: 2)
            }
        } catch let error as POSIXError where error.code == .EPIPE {
            return 0
        } catch is CancellationError {
            return 1
        } catch let error as Failure {
            let suffix = error.message.hasSuffix("\n") ? "" : "\n"
            try await invocation.standardError.write(Data("swipterm tab: \(error.message)\(suffix)".utf8))
            return error.status
        }
    }

    @MainActor
    private func listTabs() throws -> String {
        guard let sessionManager else {
            throw Failure(message: "terminal sessions are unavailable")
        }
        var rows = [["ID", "STATUS", "TITLE"]]
        for session in sessionManager.sessions {
            let isActive = session.id == sessionManager.activeSessionID
            let status: String = switch session.phase {
            case .starting:
                isActive ? "active (starting)" : "starting"
            case .running:
                isActive ? "active" : "running"
            case .finished:
                isActive ? "active (exited)" : "exited"
            }
            rows.append([String(session.number), status, session.title])
        }
        let widths = (0 ..< 3).map { column in rows.map { $0[column].count }.max()! }
        return rows.map { row in
            zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces) + "\n"
        }.joined()
    }

    private func openNewTab(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        let usageText = "usage: swipterm tab new [-d <dir>] [-n <title>] [--] [command...]\n"
        var directory = invocation.guestWorkingDirectory
        var title = ""
        var commandTokens: [String] = []
        var index = 0
        var parsingOptions = true

        while index < arguments.count {
            let argument = arguments[index]
            if parsingOptions, argument == "--" {
                parsingOptions = false
                index += 1
                continue
            }
            if parsingOptions, argument == "-h" || argument == "--help" {
                try await invocation.standardOutput.write(Data(usageText.utf8))
                return 0
            }
            if parsingOptions, argument == "-d" || argument == "--dir" {
                index += 1
                guard index < arguments.count else {
                    throw Failure(message: "missing value for \(argument)\n\(usageText)", status: 2)
                }
                directory = invocation.guestPath(arguments[index])
                index += 1
                continue
            }
            if parsingOptions, argument == "-n" || argument == "--name" {
                index += 1
                guard index < arguments.count else {
                    throw Failure(message: "missing value for \(argument)\n\(usageText)", status: 2)
                }
                title = arguments[index]
                index += 1
                continue
            }
            if parsingOptions, argument.hasPrefix("-") {
                throw Failure(message: "unknown option: \(argument)\n\(usageText)", status: 2)
            }
            parsingOptions = false
            commandTokens.append(argument)
            index += 1
        }

        let commandLine = commandTokens.map(Self.shellQuote).joined(separator: " ")
        let effectiveTitle = title.isEmpty ? (commandTokens.first ?? "") : title
        let shortcut = TerminalShortcut(
            name: effectiveTitle,
            directory: directory == "/" ? "" : directory,
            command: commandLine
        )
        try await MainActor.run {
            guard let sessionManager else {
                throw Failure(message: "terminal sessions are unavailable")
            }
            sessionManager.addSession(shortcut: shortcut)
        }
        return 0
    }

    private func closeTab(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        let usageText = "usage: swipterm tab close [<id>]\n"
        if arguments.count == 1, arguments[0] == "-h" || arguments[0] == "--help" {
            try await invocation.standardOutput.write(Data(usageText.utf8))
            return 0
        }
        guard arguments.count <= 1 else {
            throw Failure(message: usageText, status: 2)
        }
        let targetNumber: Int?
        if let raw = arguments.first {
            guard let parsed = Int(raw), parsed > 0 else {
                throw Failure(message: "invalid tab ID: \(raw)\n\(usageText)", status: 2)
            }
            targetNumber = parsed
        } else {
            targetNumber = nil
        }

        try await MainActor.run {
            guard let sessionManager else {
                throw Failure(message: "terminal sessions are unavailable")
            }
            if let targetNumber {
                guard let session = sessionManager.sessions.first(where: { $0.number == targetNumber }) else {
                    throw Failure(message: "no tab with ID \(targetNumber)")
                }
                sessionManager.closeSession(id: session.id)
            } else if let activeID = sessionManager.activeSessionID {
                sessionManager.closeSession(id: activeID)
            }
        }
        return 0
    }

    static func shellQuote(_ token: String) -> String {
        guard !token.isEmpty else { return "''" }
        let safe = token.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isNumber || "-._/:=@+,".contains(ch))
        }
        if safe {
            return token
        }
        return "'" + token.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func portCompletionCandidates(
        for words: [String],
        unforwarded: [(value: String, description: String)],
        forwarded: [(value: String, description: String)]
    ) -> [(value: String, description: String)] {
        let current = words[words.count - 1]
        if words.count == 1 {
            if current.hasPrefix("-") {
                return [("-h", "Show help"), ("--help", "Show help")].filter { $0.0.hasPrefix(current) }
            }
            return portCommands.map { ($0.name, $0.description) }.filter { $0.0.hasPrefix(current) }
        }
        switch words[0] {
        case "forward", "on", "enable":
            if current.hasPrefix("-") {
                return [("-u", "Default to UDP"), ("--udp", "Default to UDP"), ("-h", "Show help"), ("--help", "Show help")]
                    .filter { $0.0.hasPrefix(current) }
            }
            let used = Set(words.dropFirst().dropLast())
            return unforwarded.filter { !used.contains($0.value) && $0.value.hasPrefix(current) }
        case "unforward", "off", "disable":
            if current.hasPrefix("-") {
                return [("-u", "Default to UDP"), ("--udp", "Default to UDP"), ("-h", "Show help"), ("--help", "Show help")]
                    .filter { $0.0.hasPrefix(current) }
            }
            let used = Set(words.dropFirst().dropLast())
            return forwarded.filter { !used.contains($0.value) && $0.value.hasPrefix(current) }
        default:
            return []
        }
    }

    static func powerCompletionCandidates(for words: [String]) -> [(value: String, description: String)] {
        let current = words[words.count - 1]
        let previous = words.count >= 2 ? words[words.count - 2] : nil
        let prior = words.dropLast()
        let ranges = [("24h", "Last 24 hours"), ("10d", "Last 10 days")]

        if previous == "--range" || previous == "-r" {
            return ranges.filter { $0.0.hasPrefix(current) }
        }
        if current.hasPrefix("--range=") {
            let prefix = String(current.dropFirst("--range=".count))
            return ranges.filter { $0.0.hasPrefix(prefix) }.map { ("--range=\($0.0)", $0.1) }
        }
        if words.count == 1, !current.hasPrefix("-") {
            return [("reset", "Reset recorded power usage statistics")].filter { $0.0.hasPrefix(current) }
        }
        guard current.hasPrefix("-") else { return [] }
        let includeShort = !current.hasPrefix("--")
        var flags: [(value: String, description: String)] = []
        for option in powerOptions {
            let long = "--\(option.long)"
            let used = prior.contains { $0 == long || $0.hasPrefix(long + "=") } || prior.contains { token in
                token.hasPrefix("-") && !token.hasPrefix("--") && token.dropFirst().contains(option.short)
            }
            guard !used else { continue }
            if includeShort {
                flags.append(("-\(option.short)", option.description))
            }
            flags.append((long, option.description))
        }
        return flags.filter { $0.value.hasPrefix(current) }
    }

    static func fontCompletionCandidates(
        for words: [String],
        imported: [String],
        allMonospace: [String]
    ) -> [(value: String, description: String)] {
        let current = words[words.count - 1]
        if words.count == 1 {
            if current.hasPrefix("-") {
                return [("-h", "Show help"), ("--help", "Show help")].filter { $0.0.hasPrefix(current) }
            }
            return fontCommands.map { ($0.name, $0.description) }.filter { $0.0.hasPrefix(current) }
        }
        let positional = words.dropFirst().dropLast().filter { !$0.hasPrefix("-") }
        switch words[0] {
        case "list", "ls":
            guard current.hasPrefix("-") else { return [] }
            return [("-a", "Include system fonts"), ("--all", "Include system fonts"), ("-h", "Show help"), ("--help", "Show help")]
                .filter { $0.0.hasPrefix(current) }
        case "import":
            guard current.hasPrefix("-") else { return [] }
            return [("-u", "Use imported font immediately"), ("--use", "Use imported font immediately"), ("-h", "Show help"), ("--help", "Show help")]
                .filter { $0.0.hasPrefix(current) }
        case "use":
            guard positional.isEmpty else { return [] }
            var candidates = [("theme", "Follow theme font")]
            var seen = Set<String>(["theme"])
            for family in imported where seen.insert(family).inserted {
                candidates.append((family, "Imported font"))
            }
            for family in allMonospace where seen.insert(family).inserted {
                candidates.append((family, "System monospace font"))
            }
            return candidates.filter { $0.0.lowercased().hasPrefix(current.lowercased()) }
        case "remove", "rm", "delete":
            guard positional.isEmpty else { return [] }
            return imported.filter { $0.lowercased().hasPrefix(current.lowercased()) }.map { ($0, "Imported font") }
        default:
            return []
        }
    }

    static func tabCompletionCandidates(
        for words: [String],
        tabs: [(value: String, description: String)]
    ) -> [(value: String, description: String)] {
        let current = words[words.count - 1]
        if words.count == 1 {
            if current.hasPrefix("-") {
                return [("-h", "Show help"), ("--help", "Show help")].filter { $0.0.hasPrefix(current) }
            }
            return tabCommands.map { ($0.name, $0.description) }.filter { $0.0.hasPrefix(current) }
        }
        switch words[0] {
        case "new":
            guard current.hasPrefix("-") else { return [] }
            return [
                ("-d", "Working directory"),
                ("--dir", "Working directory"),
                ("-n", "Tab title"),
                ("--name", "Tab title"),
                ("-h", "Show help"),
                ("--help", "Show help"),
            ].filter { $0.0.hasPrefix(current) }
        case "close":
            let positional = words.dropFirst().dropLast().filter { !$0.hasPrefix("-") }
            guard positional.isEmpty, !current.hasPrefix("-") else { return [] }
            return tabs.filter { $0.value.hasPrefix(current) }
        default:
            return []
        }
    }
}
