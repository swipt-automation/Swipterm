import Foundation
import SwiptermKit

nonisolated enum LoginShell: String, Codable, CaseIterable, Identifiable, Sendable {
    case ash
    case bash
    case zsh
    case fish
    case nushell

    var id: Self {
        self
    }

    var displayName: String {
        switch self {
        case .ash: "ash"
        case .bash: "Bash"
        case .zsh: "Zsh"
        case .fish: "Fish"
        case .nushell: "Nushell"
        }
    }
}

nonisolated enum SSHAuthentication: String, Codable, Sendable {
    case password
    case publicKey
    case passwordAndPublicKey

    var allowsPassword: Bool {
        self != .publicKey
    }

    var allowsPublicKey: Bool {
        self != .password
    }
}

nonisolated struct SSHServer: Codable, Equatable, Sendable {
    static let ports = 1 ... 65535

    @MainActor
    static func defaultPort(network: NetworkMonitor) -> Int {
        network.isAvailable(ContainerPort(.tcp, 22)) ? 22 : 10022
    }

    var port: Int
    var authentication: SSHAuthentication
    var authorizedKeys: String
}

nonisolated enum DeveloperTool: String, Codable, CaseIterable, Sendable {
    case buildEssentials = "build-essentials"
    case docker
    case git
    case gnupg
    case node
    case npm
    case pnpm
    case bun
    case go
    case python
    case rust

    func displayName(for platform: ContainerPlatform) -> String {
        switch self {
        case .buildEssentials: String(localized: "Build Essentials")
        case .docker: platform == .linux ? String(localized: "Docker") : "Docker CLI"
        case .git: String(localized: "Git")
        case .gnupg: String(localized: "GnuPG")
        case .node: platform == .linux ? String(localized: "Node.js") : "Node.js + npm"
        case .npm: String(localized: "npm")
        case .pnpm: String(localized: "pnpm")
        case .bun: String(localized: "Bun")
        case .go: String(localized: "Go")
        case .python: String(localized: "Python")
        case .rust: String(localized: "Rust")
        }
    }
}

nonisolated enum CodingAgent: String, Codable, CaseIterable, Sendable {
    case claudeCode = "claude-code"
    case codex
    case antigravity

    var displayName: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity CLI"
        }
    }

    var executableName: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }
}

nonisolated struct ContainerSoftware: Codable, Equatable, Sendable {
    var shell: LoginShell?
    var ssh: SSHServer?
    var developerTools: Set<DeveloperTool> = []
    var agents: Set<CodingAgent> = []

    mutating func setDeveloperTool(_ tool: DeveloperTool, isEnabled: Bool, platform: ContainerPlatform = .linux) {
        if isEnabled {
            developerTools.insert(tool)
            switch tool {
            case .npm:
                developerTools.insert(.node)
            case .rust where platform == .linux:
                developerTools.insert(.buildEssentials)
            default:
                break
            }
        } else {
            developerTools.remove(tool)
            switch tool {
            case .node:
                developerTools.remove(.npm)
            case .buildEssentials:
                developerTools.remove(.rust)
            default:
                break
            }
        }
    }

    mutating func setAgent(_ agent: CodingAgent, isEnabled: Bool) {
        if isEnabled {
            agents.insert(agent)
        } else {
            agents.remove(agent)
        }
    }
}

nonisolated enum MacOSSoftware {
    static let homebrewPrefix = "/opt/homebrew"
    static let searchPath = "\(homebrewPrefix)/bin:\(homebrewPrefix)/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    static let shells: [LoginShell] = [.zsh, .bash, .fish, .nushell]
    static let developerTools = DeveloperTool.allCases.filter { ![.buildEssentials, .npm].contains($0) }
    static let agents = CodingAgent.allCases
}

nonisolated extension LinuxDistribution {
    func shells(for release: LinuxReleaseImage?) -> [LoginShell] {
        switch self {
        case .alpine:
            let version = release?.releaseKey.split(separator: ".").compactMap { Int($0) } ?? []
            let hasNushell = release?.releaseKey == "edge" || !version.lexicographicallyPrecedes([3, 22])
            return hasNushell ? [.ash, .bash, .zsh, .fish, .nushell] : [.ash, .bash, .zsh, .fish]
        case .openWrt:
            return [.ash, .bash, .zsh, .fish]
        case .sles:
            let major = release?.releaseKey.split(separator: ".").first.flatMap { Int($0) } ?? 0
            return major >= 16 ? [.bash, .zsh, .fish] : [.bash, .zsh]
        case .alma, .amazon, .azure, .centos, .oracle, .rhel, .rocky, .slackware:
            return [.bash, .zsh]
        case .debian, .devuan, .gentoo, .kali, .mageia, .openMandriva, .parrot, .ubuntu:
            return [.bash, .zsh, .fish]
        case .alt, .aosc, .arch, .artix, .chimera, .fedora, .nixos, .openSUSE, .void:
            return [.bash, .zsh, .fish, .nushell]
        }
    }

    var kernelSource: KernelSource {
        switch self {
        case .alma, .alpine, .arch, .azure, .centos, .debian, .devuan, .fedora, .kali, .openSUSE, .oracle, .parrot, .rocky,
             .ubuntu, .void:
            .host
        case .alt, .amazon, .aosc, .chimera, .gentoo, .mageia, .nixos, .openMandriva, .openWrt, .slackware:
            .container
        case .artix:
            .bundled
        case .rhel, .sles:
            .none
        }
    }

    var installsInit: Bool {
        switch self {
        case .alma, .alpine, .amazon, .arch, .azure, .centos, .debian, .devuan, .fedora, .kali, .mageia, .openMandriva,
             .openSUSE, .oracle, .parrot, .rhel, .rocky, .sles, .ubuntu:
            true
        case .alt, .aosc, .artix, .chimera, .gentoo, .nixos, .openWrt, .slackware, .void:
            false
        }
    }

    var developerTools: [DeveloperTool] {
        switch self {
        case .chimera:
            DeveloperTool.allCases.filter { $0 != .bun }
        case .slackware:
            DeveloperTool.allCases.filter { $0 != .docker }
        case .openWrt:
            DeveloperTool.allCases.filter { ![.buildEssentials, .node, .npm, .rust].contains($0) }
        default:
            DeveloperTool.allCases
        }
    }

    var agents: [CodingAgent] {
        switch self {
        case .chimera:
            CodingAgent.allCases.filter { $0 != .claudeCode }
        default:
            CodingAgent.allCases
        }
    }
}
