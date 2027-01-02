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
            let container = try await start(volume, hostname: metadata.name, defaultUser: user)
            do {
                if try await container.fileSystem.fileType(at: "\(MacOSSoftware.homebrewPrefix)/bin/brew") == nil {
                    try await installHomebrew(in: container, as: user, for: creation, console: console)
                }
                try await container.updateHomebrewEnvironment()
                let packages = setup.software.homebrewPackages
                if !packages.isEmpty {
                    console.appendStep(String(localized: "Installing Packages"))
                    try await container.runtime.install(packages, as: user, console: console)
                }
                if let ssh = setup.software.ssh {
                    console.appendStep(String(localized: "Configuring \("SSH")"))
                    try await configure(ssh, in: container, as: user, console: console)
                }
            } catch {
                try await container.shutdown()
                throw error
            }
            try await container.shutdown()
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
            let tagPath = Self.homebrewReleaseURL.deletingLastPathComponent().appendingPathComponent("tag").path
            guard let release = response.url, release.deletingLastPathComponent().path == tagPath else {
                throw URLError(.cannotParseResponse, userInfo: [
                    NSURLErrorFailingURLErrorKey: response.url ?? Self.homebrewReleaseURL,
                    NSDebugDescriptionErrorKey: "HEAD \(Self.homebrewReleaseURL.diagnosticLocation) returned HTTP \(response.statusCode), expected a redirect to \(tagPath)/<version>",
                ])
            }
            let url = URL(string: "https://github.com/Homebrew/brew/archive/refs/tags")!
                .appendingPathComponent("\(release.lastPathComponent).tar.gz")
            let archiveURL = FileManager.default.temporaryDirectory.appendingPathComponent("Homebrew-\(creation.id).tar.gz")
            defer {
                try? FileManager.default.removeItem(at: archiveURL)
            }
            try await creation.download(url, to: archiveURL, name: url.host!, console: console)

            let prefix = MacOSSoftware.homebrewPrefix
            let staging = "\(prefix).installing"
            try await container.runtime.run(
                "/bin/sh",
                arguments: ["-ec", "rm -rf \(staging); mkdir -p \(staging); /usr/sbin/chown \(user) \(staging)"],
                as: "root",
                console: console
            )
            let archive = try FileHandle(forReadingFrom: archiveURL)
            try await container.runtime.run(
                "/usr/bin/tar",
                arguments: ["-x", "-f", "-", "--strip-components", "1", "-C", staging],
                as: user,
                standardInput: .fileDescriptor(archive.fileDescriptor),
                console: console
            )
            try archive.close()
            for profile in ["/etc/zprofile", "/etc/profile"] {
                try await container.fileSystem.appendLineIfMissing(
                    "[ -x \(prefix)/bin/brew ] && eval \"$(\(prefix)/bin/brew shellenv)\"",
                    to: profile
                )
            }
            try await container.runtime.run("/bin/mv", arguments: [staging, prefix], as: "root", console: console)
        }

        private func configure(_ ssh: SSHServer, in container: DarwinContainerRuntime, as user: String, console: ConsoleBuffer) async throws {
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
                let directory = try await "\(container.runtime.account(named: user).home)/.ssh"
                try await fileSystem.createDirectory(directory, permissions: 0o700, withIntermediateDirectories: true)
                try await fileSystem.writeFile(
                    "\(directory)/authorized_keys",
                    contents: Data("\(ssh.authorizedKeys)\n".utf8),
                    permissions: 0o600
                )
            }
            let server = "\(prefix)/sbin/sshd"
            try await container.runtime.run(server, arguments: ["-t"], as: "root", console: console)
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

    extension ConsoleBuffer: DarwinCommandConsole {
        func run(_ command: String, in runtime: DarwinRuntime, spawn: @MainActor (Int32) async throws -> DarwinProcess) async throws {
            let (terminal, slave) = try runtime.openTerminal(size: terminalSize)
            try await run(command, terminal: terminal) {
                defer { Darwin.close(slave) }
                return try await spawn(slave)
            }
        }
    }

    @MainActor
    extension DarwinRuntime {
        func prepareXcodeDependencies(as user: String, progress: (any DarwinXcodeDependencyProgress)?) async throws {
            try Task.checkCancellation()
            if let progress {
                progress.step(String(localized: "Installing Dependencies"))
                try await installXcodeDependencies(as: user, console: progress.console)
                progress.step(String(localized: "Installing Packages"))
                return
            }
            do {
                try await installXcodeDependencies(as: user, console: ConsoleBuffer())
            } catch let error as ConsoleBuffer.Failure {
                throw ConsoleBuffer.Failure(summary: error.summary, output: String(error.output.suffix(2048)))
            } catch let error as DarwinCommandError {
                throw ConsoleBuffer.Failure(
                    summary: "\(error.executablePath): \(error.termination)",
                    output: String(error.diagnostics.suffix(2048))
                )
            }
        }

        private func installXcodeDependencies(as user: String, console: any DarwinCommandConsole) async throws {
            let groups = try await toolGroups()
            var packages: [String] = []
            for group in groups where ["perl", "ruby", "file"].contains(group.name) && group.active == nil {
                guard group.selection == "auto" else {
                    throw DarwinError(.toolUnavailable, "\(group.selection) is unavailable. Run 'swipterm select \(group.name) auto'.")
                }
                packages.append(group.formula)
            }
            if !packages.isEmpty {
                console.appendStep(String(localized: "Installing \(packages.joined(separator: ", "))"))
            }
            try await install(packages, gems: ["CFPropertyList", "sqlite3"], upgrade: false, as: user, console: console)
        }

        fileprivate func install(
            _ packages: [String],
            gems: [String] = [],
            upgrade: Bool = true,
            as user: String,
            console: any DarwinCommandConsole
        ) async throws {
            let account = try await account(named: user)
            var environment = try await homebrewEnvironment(of: account)
            if !upgrade {
                environment["HOMEBREW_NO_INSTALL_UPGRADE"] = "1"
            }

            if !packages.isEmpty {
                try await run(
                    "\(MacOSSoftware.homebrewPrefix)/bin/brew",
                    arguments: ["install"] + packages,
                    as: user,
                    environment: environment,
                    workingDirectory: account.home,
                    startsSession: true,
                    console: console
                )
            }
            if !gems.isEmpty {
                console.appendStep(String(localized: "Installing \(gems.joined(separator: ", "))"))
                // ipatool uses /usr/bin/ruby, whose gems can differ from those of the shell's Ruby.
                try await run(
                    "/usr/bin/gem",
                    arguments: ["install", "--conservative", "--no-document"] + gems,
                    as: user,
                    environment: environment,
                    workingDirectory: account.home,
                    startsSession: true,
                    console: console
                )
            }
        }

        fileprivate func run(
            _ path: String,
            arguments: [String],
            as user: String,
            environment: [String: String] = [:],
            workingDirectory: String? = nil,
            standardInput: DarwinProcess.StandardIO = .null,
            startsSession: Bool = false,
            console: any DarwinCommandConsole
        ) async throws {
            try Task.checkCancellation()
            let command = ([path] + arguments).joined(separator: " ")
            try await console.run(command, in: self) { slave in
                try await self.spawn(DarwinProcess.Configuration(
                    user: user,
                    executablePath: path,
                    arguments: arguments,
                    environment: environment,
                    workingDirectory: workingDirectory,
                    standardInput: standardInput,
                    standardOutput: .fileDescriptor(slave),
                    standardError: .fileDescriptor(slave),
                    startsSession: startsSession
                ))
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
            if ssh != nil {
                packages.append("openssh")
            }
            return packages
        }
    }
#endif
