#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit
    import UIKit

    nonisolated struct ToolGroup: Sendable {
        let name: String
        let formula: String
        let selection: String
        let active: String?
        let providers: [String]
    }

    nonisolated extension DarwinContainerRuntime {
        func toolGroups() async throws -> [ToolGroup] {
            let output = try await runtime.run("/usr/libexec/tool-select", as: "root")
            return try output.split(separator: "\n").map { line in
                let columns = line.split(separator: "\t").map(String.init)
                guard columns.count >= 4 else {
                    throw DarwinError(.toolUnavailable, "/usr/libexec/tool-select: expected at least 4 tab-separated fields, got \(columns.count)\n\(line)")
                }
                return ToolGroup(
                    name: columns[0], formula: columns[1], selection: columns[2],
                    active: columns.last == "-" ? nil : columns.last,
                    providers: columns.dropFirst(3).dropLast().sorted { $0.compare($1, options: .numeric) == .orderedAscending }
                )
            }
        }

        func selectableTools(named name: String?) async throws -> [ToolGroup] {
            if let name, name != "xcode" {
                return try await toolGroups().filter { $0.name == name }
            }
            let installed = try await runtime.installedXcodes()
            let current = installed.first(where: \.isSelected)?.selector(in: installed)
            let automatic = try await runtime.usesAutomaticXcodeSelection()
            let group = ToolGroup(
                name: "xcode", formula: "xcode", selection: automatic ? "auto" : current ?? "-",
                active: current, providers: installed.map { $0.selector(in: installed) }
            )
            if name != nil { return [group] }
            return try await [group] + toolGroups()
        }

        func select(_ provider: String, for group: ToolGroup) async throws {
            guard provider == "auto" || group.providers.contains(provider) else {
                throw DarwinError(.toolNotInstalled, "\(provider) is not installed for \(group.name)")
            }
            try await fileSystem.createDirectory("/var/select", withIntermediateDirectories: true)
            try await fileSystem.writeFile("/var/select/\(group.name)", contents: Data((provider == "auto" ? "" : provider).utf8))
        }
    }

    nonisolated struct ToolInstallationRequest {
        let sessionID: UUID
        let command: String
        let formula: String?

        var package: String { formula ?? "Xcode" }

        var shortcut: TerminalShortcut? {
            guard let formula else { return nil }
            let brew = "\(MacOSSoftware.homebrewPrefix)/bin/brew"
            let command = "/usr/bin/env HOMEBREW_NO_ASK=1 \(brew) install \(formula)"
            return TerminalShortcut(name: "Homebrew", command: command)
        }
    }

    nonisolated extension HostCommands {
        static let selectArguments = "[<group> [<provider>|auto]]"
        static let selectUsage = usage("swipterm select \(selectArguments)", [
            ("arguments", [
                ("<group>", "Show which tools provide the commands in /usr/bin"),
                ("<provider>", "Select an installed formula, xcode, or an Xcode version or build"),
                ("auto", "Resume automatic selection"),
            ]),
        ])

        @MainActor
        func requestToolInstallation(_ invocation: HostCommandInvocation) async throws -> Int32 {
            guard invocation.arguments.count == 2,
                  let id = invocation.environment["TERM_SESSION_ID"].flatMap(UUID.init(uuidString:)),
                  let sessionManager, sessionManager.activeSessionID == id,
                  UIApplication.shared.applicationState == .active,
                  let container = system.runtime as? DarwinContainerRuntime
            else { return 1 }
            let group = invocation.arguments[0]
            let command = invocation.arguments[1]
            let formula: String?
            if group == "xcode" {
                guard !xcode.isInstalling else { return 1 }
                formula = nil
            } else {
                guard let tool = try await container.toolGroups().first(where: { $0.name == group }),
                      tool.selection == "auto", tool.active == nil
                else { return 1 }
                formula = tool.formula
            }
            let request = ToolInstallationRequest(sessionID: id, command: command, formula: formula)
            guard sessionManager.pendingToolInstallation == nil, sessionManager.activeSessionID == id,
                  UIApplication.shared.applicationState == .active else { return 1 }
            if let shortcut = request.shortcut, sessionManager.sessions.contains(where: {
                $0.shortcut?.command == shortcut.command && ($0.phase == .starting || $0.phase == .running)
            }) {
                return 0
            }
            sessionManager.pendingToolInstallation = request
            return 0
        }

        func handleSelect(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            if let key = arguments.first, Self.helpFlags.contains(where: { $0.value == key }) {
                try await invocation.standardOutput.write(Data(Self.selectUsage.utf8))
                return 0
            }
            guard arguments.count <= 2 else {
                try await invocation.standardError.write(Data(Self.selectUsage.utf8))
                return 2
            }
            do {
                guard let container = await system.runtime as? DarwinContainerRuntime else { throw ContainerError.noMachine }
                if arguments.count == 2, arguments.first == "xcode", let choice = arguments.last {
                    if choice == "auto" {
                        try await container.runtime.selectXcodeAutomatically()
                        try await xcode.refresh()
                    } else {
                        try await xcode.select(installedXcode(choice))
                    }
                    return 0
                }
                let groups = try await container.selectableTools(named: arguments.first)
                guard let group = groups.first else {
                    throw Failure(message: "unknown group: \(arguments.first!)")
                }
                if arguments.count == 2, let choice = arguments.last {
                    try await container.select(choice, for: group)
                } else {
                    let rows = [["GROUP", "SELECTION", "ACTIVE", "AVAILABLE"]] + groups.map {
                        [$0.name, $0.selection, $0.active ?? "-", $0.providers.isEmpty ? "-" : $0.providers.joined(separator: ", ")]
                    }
                    try await invocation.standardOutput.write(Data(Self.table(rows).utf8))
                }
                return 0
            } catch POSIXError.EPIPE {
                return 0
            } catch {
                return await invocation.standardError.report(error, for: "swipterm select")
            }
        }

        func selectCompletions(_ words: [String]) async -> [(value: String, description: String)] {
            guard platform == .macOS, words.first == "select", (2 ... 3).contains(words.count),
                  let container = await system.runtime as? DarwinContainerRuntime,
                  let groups = try? await container.selectableTools(named: words.count == 3 ? words[1] : nil) else { return [] }
            if words.count == 2 {
                return (groups.map { ($0.name, $0.active ?? "") } + Self.helpFlags).filter { $0.0.hasPrefix(words[1]) }
            }
            guard let group = groups.first else { return [] }
            return ([("auto", "Select automatically")] + group.providers.map { ($0, $0 == group.active ? "Active" : "Installed") })
                .filter { $0.0.hasPrefix(words[2]) }
        }
    }
#endif
