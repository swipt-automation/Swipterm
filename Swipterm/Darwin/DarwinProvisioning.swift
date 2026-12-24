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
                if let ssh = setup.software.ssh {
                    console.appendStep(String(localized: "Configuring \("SSH")"))
                    try await configure(ssh, in: container, as: user)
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
            try await container.updateHomebrewEnvironment()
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

        private func configure(_ ssh: SSHServer, in container: DarwinContainerRuntime, as user: String) async throws {
            let fileSystem = container.fileSystem
            let prefix = MacOSSoftware.homebrewPrefix
            let configurationPath = "\(prefix)/etc/ssh/sshd_config"
            let additions = "\(configurationPath).d"
            try await fileSystem.createDirectory(additions, withIntermediateDirectories: true)
            try await fileSystem.writeFile("\(additions)/10-swipterm.conf", contents: Data("""
            PasswordAuthentication \(ssh.authentication.allowsPassword ? "yes" : "no")
            KbdInteractiveAuthentication no
            PubkeyAuthentication \(ssh.authentication.allowsPublicKey ? "yes" : "no")
            AcceptEnv LANG LC_*
            SetEnv PATH=\(MacOSSoftware.searchPath)

            """.utf8))
            // The first value of an option applies.
            let include = Data("Include \(additions)/*\n".utf8)
            let configuration = try await fileSystem.contents(of: configurationPath)
            if !configuration.starts(with: include) {
                try await fileSystem.writeFile(configurationPath, contents: include + configuration)
            }
            if !ssh.authorizedKeys.isEmpty {
                let directory = try await "\(container.account(named: user).home)/.ssh"
                try await fileSystem.createDirectory(directory, permissions: 0o700, withIntermediateDirectories: true)
                try await fileSystem.writeFile(
                    "\(directory)/authorized_keys",
                    contents: Data("\(ssh.authorizedKeys)\n".utf8),
                    permissions: 0o600
                )
            }
            let server = "\(prefix)/sbin/sshd"
            _ = try await container.runtime.run(server, arguments: ["-t"], as: "root")
            let job: [String: Any] = [
                "Label": "com.openssh.sshd",
                "ProgramArguments": [server, "-i"],
                "Sockets": ["Listeners": ["SockServiceName": String(ssh.port)]],
                "inetdCompatibility": ["Wait": false],
                "StandardErrorPath": "/dev/null",
            ]
            try await fileSystem.writeFile(
                "/Library/LaunchDaemons/com.openssh.sshd.plist",
                contents: PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
            )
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
            if ssh != nil {
                packages.append("openssh")
            }
            return packages
        }
    }
#endif
