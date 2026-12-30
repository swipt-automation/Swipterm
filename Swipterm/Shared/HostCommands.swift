import Foundation
import SwiptermKit

nonisolated struct HostCommands: Sendable {
    let services: AppServices
    let activePlatform: ContainerPlatform?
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
        let devices: DeviceStore
    #endif
    let hostMounts: HostMountStore
    let catalog: LinuxDistributionCatalogStore

    @MainActor
    init(services: AppServices, caller: Caller) {
        self.services = services
        activePlatform = services.containers.activeContainer?.metadata.platform
        self.caller = caller
        system = services.system
        store = services.containers
        settings = services.settings
        fonts = services.fonts
        powerUsage = services.powerUsage
        sessionManager = services.sessionManager
        location = services.location
        #if DEBUG || SIDELOAD
            jit = services.jit
            xcode = services.xcode
            devices = services.devices
        #endif
        hostMounts = services.hostMounts
        catalog = services.catalog
    }

    static let helpFlags: [(value: String, description: String)] = [
        ("-h", "Show help"),
        ("--help", "Show help"),
    ]

    private static let preferredCommandOrder: [String] = [
        "exec",
        "open",
        "share",
        "save",
        "pick",
        "location",
        "caffeinate",
        "select",
        "xcode",
        "device",
        "certificate",
        "swipdebug",
        "jit",
        "host",
        "mount",
        "umount",
        "port",
        "usb",
        "container",
        "power",
        "font",
        "theme",
        "config",
        "tab",
        "task",
        "trace",
        "reclaim",
        "restart",
        "completion",
    ]

    private func unifiedCommandEntries() -> [(name: String, syntax: String, description: String)] {
        var byName: [String: (name: String, syntax: String, description: String)] = [:]
        var extraOrder: [String] = []
        for registered in services.operations.topLevelCommandRows() {
            byName[registered.name] = (registered.name, registered.syntax, registered.description)
            if !Self.preferredCommandOrder.contains(registered.name) {
                extraOrder.append(registered.name)
            }
        }
        return (Self.preferredCommandOrder + extraOrder).compactMap { byName[$0] }
    }

    private var swiptermUsage: String {
        let rows = unifiedCommandEntries().map { ($0.syntax, $0.description) }
        return Self.usage("swipterm <command> [options]", [
            ("commands", rows + [("help [command]", "Show help for a command")]),
        ])
    }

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

    func register(on runtime: any ContainerRuntime) async throws {
        let fileSystem = runtime.fileSystem
        let runtimePlatform = runtime.platform
        let services = services
        try await runtime.registerHostCommand(named: "swipterm") { invocation in
            let live = await MainActor.run { services.commands(caller: .guest) }
            return try await live.run(Invocation(invocation, fileSystem: fileSystem))
        }
        for name in ["open", "xdg-open"] {
            try await runtime.registerHostCommand(named: name) { invocation in
                let live = await MainActor.run { services.commands(caller: .guest) }
                return try await live.handleGuestOpenAlias(
                    Invocation(invocation, fileSystem: fileSystem),
                    commandName: name,
                    runtimePlatform: runtimePlatform
                )
            }
        }
        #if DEBUG || SIDELOAD
            if runtimePlatform == .macOS {
                try await runtime.registerHostCommand(named: "/usr/local/libexec/swipterm-tool") { invocation in
                    let live = await MainActor.run { services.commands(caller: .guest) }
                    return try await live.requestToolInstallation(invocation)
                }
            }
        #endif
        try await HostFetchCommand.register(on: runtime, store: store)
        try await ShellCompletion.install(on: runtime.fileSystem, platform: runtimePlatform)
    }

    func run(_ invocation: Invocation) async throws -> Int32 {
        guard let subcommand = invocation.arguments.first else {
            try await invocation.standardError.write(Data(swiptermUsage.utf8))
            return 2
        }
        let rest = invocation.arguments.dropFirst()
        if subcommand == "-h" || subcommand == "--help" || (subcommand == "help" && rest.isEmpty) {
            try await invocation.standardOutput.write(Data(swiptermUsage.utf8))
            return 0
        }
        if subcommand == "__complete" {
            return try await handleCompleteQuery(invocation, arguments: rest)
        }
        if subcommand == "help" {
            let helpTokens = Array(rest)
            if let registeredHelp = services.operations.helpText(for: helpTokens) {
                try await invocation.standardOutput.write(Data(registeredHelp.utf8))
                return 0
            }
            try await invocation.standardError.write(Data("swipterm: unknown command: \(helpTokens[0])\n".utf8))
            return 2
        }

        if let status = try await services.operations.dispatch(
            tokens: invocation.arguments,
            invocation: invocation,
            services: services
        ) {
            return status
        }

        try await invocation.standardError.write(Data("swipterm: unknown command: \(subcommand)\n".utf8))
        return 2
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
        let items = await resolveCompletions(for: words, invocation: invocation)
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

    private func resolveCompletions(
        for words: [String],
        invocation: Invocation
    ) async -> [(value: String, description: String)] {
        let unified = unifiedCommandEntries().map { (value: $0.name, description: $0.description) }
        let first = words[0]
        if words.count == 1 {
            if first.hasPrefix("-") {
                return Self.helpFlags.filter { $0.value.hasPrefix(first) }
            }
            return (unified + [("help", "Show help for a command")]).filter { $0.value.hasPrefix(first) }
        }

        if first == "help", words.count == 2 {
            let current = words[1]
            guard !current.hasPrefix("-") else { return [] }
            return unified.filter { $0.value.hasPrefix(current) }
        }

        return await services.operations.complete(
            words: words,
            invocation: invocation,
            caller: caller,
            services: services
        ) ?? []
    }
}
