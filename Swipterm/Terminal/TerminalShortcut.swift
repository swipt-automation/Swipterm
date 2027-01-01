import Foundation
#if os(iOS)
    import UIKit
#endif

nonisolated struct TerminalShortcut: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var name = ""
    var directory = ""
    var command = ""
    var icon: String?

    var symbolName: String {
        get { icon ?? "terminal" }
        set { icon = newValue }
    }

    var effectiveDirectory: String? {
        let trimmed = directory.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? nil : trimmed
    }

    var effectiveCommand: String? {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension TerminalShortcut {
    static func suggestions(fileSystem: (any GuestFileSystem)?, user: String) async throws -> [TerminalShortcut] {
        guard let fileSystem else { throw ContainerError.noMachine }
        guard let home = try await fileSystem.homeDirectory(of: user), !home.isEmpty else {
            throw TerminalFailure(errorDescription: String(localized: "No home directory for \(user)."))
        }

        var suggestions: [TerminalShortcut] = []
        #if DEBUG || SIDELOAD
            if UnsandboxedPlatform.isActive, HostExecution.defaultShell() != nil {
                #if os(iOS)
                    let icon = await MainActor.run {
                        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
                    }
                #else
                    let icon = "desktopcomputer"
                #endif
                suggestions.append(TerminalShortcut(name: "Host", command: "swipterm host", icon: icon))
            }
        #endif
        let path = "\(home)/.ssh/config"
        if let config = try await fileSystem.contentsIfPresent(at: path) {
            guard let contents = String(data: config, encoding: .utf8) else {
                throw CocoaError(.fileReadInapplicableStringEncoding, userInfo: [
                    NSFilePathErrorKey: path,
                    NSDebugDescriptionErrorKey: "The SSH configuration contains invalid UTF-8",
                ])
            }
            for host in sshHosts(in: contents) {
                suggestions.append(TerminalShortcut(name: "SSH \(host)", command: "ssh \(host)", icon: "network"))
            }
        }
        let binDirectories = [
            "\(home)/.local/share/pnpm/bin",
            "\(home)/.local/share/pnpm",
            "\(home)/.bun/bin",
            "\(home)/.local/bin",
            "\(MacOSSoftware.homebrewPrefix)/bin",
            "/usr/local/bin",
            "/usr/bin",
        ]
        for agent in CodingAgent.allCases {
            for directory in binDirectories {
                guard try await fileSystem.fileType(at: "\(directory)/\(agent.executableName)") != nil else { continue }
                suggestions.append(TerminalShortcut(name: agent.displayName, command: agent.executableName, icon: "sparkles"))
                break
            }
        }
        return suggestions
    }

    private static func sshHosts(in config: String) -> [String] {
        var hosts: [String] = []
        for line in config.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1) { $0 == " " || $0 == "\t" || $0 == "=" }
            guard fields.count == 2, fields[0].lowercased() == "host" else { continue }
            for pattern in fields[1].split(whereSeparator: \.isWhitespace) {
                let host = String(pattern)
                if !host.contains(where: { "*?!#=".contains($0) }), !hosts.contains(host) {
                    hosts.append(host)
                }
            }
        }
        return hosts
    }
}
