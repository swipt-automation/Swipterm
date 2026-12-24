#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    @MainActor
    extension DarwinSupport {
        private static let homebrewReleaseURL = URL(string: "https://github.com/Homebrew/brew/releases/latest")!

        func provision(_ metadata: ContainerMetadata, for creation: ContainerCreation, console: ConsoleBuffer) async throws {
            let setup = metadata.setup!
            let user = metadata.defaultUser
            let volume = ContainerStore.rootURL(for: creation.id, platform: .macOS)
            try await createUser(user, password: setup.password, shell: setup.software.macOSLoginShell, in: volume)
            let container = try await start(volume, hostname: metadata.name)
            do {
                if try await container.fileSystem.fileType(at: "\(MacOSSoftware.homebrewPrefix)/bin/brew") == nil {
                    try await installHomebrew(in: container, as: user, for: creation, console: console)
                }
                let packages = setup.software.homebrewPackages
                if !packages.isEmpty {
                    console.appendStep(String(localized: "Installing Packages"))
                    try await install(packages, in: container, as: user, for: creation, console: console)
                }
            } catch {
                await Task.detached { container.shutdown() }.value
                throw error
            }
            await Task.detached { container.shutdown() }.value
        }

        private func installHomebrew(
            in container: DarwinContainerRuntime,
            as user: String,
            for creation: ContainerCreation,
            console: ConsoleBuffer
        ) async throws {
            console.appendStep(String(localized: "Installing \("Homebrew")"))
            var request = URLRequest(url: Self.homebrewReleaseURL)
            request.httpMethod = "HEAD"
            let (_, response) = try await HTTPClient.data(for: request)
            try response.requireSuccess()
            let version = response.url!.lastPathComponent
            let url = URL(string: "https://github.com/Homebrew/brew/archive/refs/tags/\(version).tar.gz")!
            let archiveURL = FileManager.default.temporaryDirectory.appendingPathComponent("Homebrew-\(creation.id).tar.gz")
            defer {
                try? FileManager.default.removeItem(at: archiveURL)
            }
            try await creation.download(url, to: archiveURL, name: url.host!, console: console)

            let archive = try FileHandle(forReadingFrom: archiveURL)
            let prefix = MacOSSoftware.homebrewPrefix
            let staging = "\(prefix).installing"
            let runtime = container.runtime
            _ = try await runtime.run(
                "/bin/sh",
                arguments: ["-ec", "rm -rf \(staging); mkdir -p \(staging); /usr/sbin/chown \(user) \(staging)"],
                as: "root"
            )
            _ = try await runtime.run(
                "/usr/bin/tar",
                arguments: ["-x", "-f", "-", "--strip-components", "1", "-C", staging],
                as: user,
                standardInput: .fileDescriptor(archive.fileDescriptor)
            )
            for profile in ["/etc/zprofile", "/etc/profile"] {
                try await container.fileSystem.appendLineIfMissing(
                    "[ -x \(prefix)/bin/brew ] && eval \"$(\(prefix)/bin/brew shellenv)\"",
                    to: profile
                )
            }
            _ = try await runtime.run("/bin/mv", arguments: [staging, prefix], as: "root")
        }

        private func install(
            _ packages: [String],
            in container: DarwinContainerRuntime,
            as user: String,
            for creation: ContainerCreation,
            console: ConsoleBuffer
        ) async throws {
            let account = try await container.account(named: user)
            var environment = try await container.environment(of: account)
            environment["SHELL"] = "/bin/bash"
            environment["HOMEBREW_NO_ASK"] = "1"
            environment["HOMEBREW_NO_AUTO_UPDATE"] = "1"
            let (terminal, slave) = try container.runtime.openTerminal(size: creation.terminalSize)
            let configuration = DarwinProcess.Configuration(
                user: user,
                executablePath: "\(MacOSSoftware.homebrewPrefix)/bin/brew",
                arguments: ["install"] + packages,
                environment: environment,
                workingDirectory: account.home,
                standardOutput: .fileDescriptor(slave),
                standardError: .fileDescriptor(slave)
            )
            try await creation.initialize(terminal: terminal, console: console) {
                defer { Darwin.close(slave) }
                return try await container.runtime.spawn(configuration)
            }
        }
    }

    private nonisolated extension ContainerSoftware {
        var macOSLoginShell: String {
            switch shell {
            case .fish: "\(MacOSSoftware.homebrewPrefix)/bin/fish"
            case .nushell: "\(MacOSSoftware.homebrewPrefix)/bin/nu"
            case .bash: "/bin/bash"
            default: "/bin/zsh"
            }
        }

        var homebrewPackages: [String] {
            var packages = MacOSSoftware.developerTools.filter(developerTools.contains).map(\.rawValue)
            if let shell, shell == .fish || shell == .nushell {
                packages.append(shell.rawValue)
            }
            for agent in MacOSSoftware.agents where agents.contains(agent) {
                packages.append(agent == .antigravity ? "antigravity-cli" : agent.rawValue)
            }
            return packages
        }
    }
#endif
