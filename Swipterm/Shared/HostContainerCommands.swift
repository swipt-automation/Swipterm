import Foundation
import SwiptermKit

nonisolated extension HostCommands {
    private static let containerCommands: [Command] = [
        Command(name: "list", arguments: "", description: "List containers", alias: "ls"),
        Command(name: "create", arguments: "<name> [options]", description: "Create a container"),
        Command(name: "switch", arguments: "<container>", description: "Stop the active container and start another"),
        Command(name: "kernel", arguments: "[<container>] [<kernel>]", description: "Show or set the kernel of a container"),
        Command(name: "check", arguments: "<container>", description: "Check that a container can start on its own"),
        Command(name: "mount", arguments: "[--rw] <container> [<dir>]", description: "Mount the disk of another container (default: /mnt/<name>)", platform: .linux),
        Command(name: "umount", arguments: "<container|dir>", description: "Unmount the disk of another container", platform: .linux, alias: "unmount"),
        Command(name: "chroot", arguments: "<container> [command...]", description: "Run a command or a shell in another container", platform: .linux, caller: .guest),
        Command(name: "delete", arguments: "<container>", description: "Delete another container", alias: "rm"),
    ]

    private static let sshAuthentications: [(name: String, value: SSHAuthentication)] = [
        ("password", .password),
        ("public-key", .publicKey),
        ("both", .passwordAndPublicKey),
    ]

    private typealias SoftwareOptions = (shells: [LoginShell], defaultShell: LoginShell, tools: [DeveloperTool], agents: [CodingAgent])

    private static func softwareOptions(for platform: ContainerPlatform) -> SoftwareOptions {
        switch platform {
        case .linux:
            (LoginShell.allCases, .bash, DeveloperTool.allCases, CodingAgent.allCases)
        case .macOS:
            (MacOSSoftware.shells, .zsh, MacOSSoftware.developerTools, MacOSSoftware.agents)
        }
    }

    private static func createPlatform(in arguments: [String]) -> ContainerPlatform {
        guard let option = arguments.dropLast().lastIndex(of: "--platform") else { return .linux }
        return ContainerPlatform.available.first { $0.rawValue == arguments[option + 1] } ?? .linux
    }

    private static func createOptions(for platform: ContainerPlatform) -> [(title: String, options: [(flag: String, value: String, description: String, details: String)])] {
        let software = softwareOptions(for: platform)
        let platforms = ContainerPlatform.available.map(\.rawValue)
        let platformOptions = platforms.count > 1 ? [
            ("--platform", "<platform>", "Platform of the container", ": \(platforms.joined(separator: ", ")) (default: linux)"),
        ] : []
        let softwareSection = ("software", [
            ("--shell", "<shell>", "Login shell", ": \(software.shells.map(\.rawValue).joined(separator: ", ")) (default: \(software.defaultShell.rawValue))"),
            ("--tool", "<tool>", "Install a developer tool", " (repeatable): \(software.tools.map(\.rawValue).joined(separator: ", "))"),
            ("--agent", "<agent>", "Install a coding agent", " (repeatable): \(software.agents.map(\.executableName).joined(separator: ", "))"),
        ])
        let sshSection = ("ssh", [
            ("--ssh-port", "<port>", "Run an SSH server on a port", " from \(SSHServer.ports.lowerBound) to \(SSHServer.ports.upperBound)"),
            ("--ssh-auth", "<method>", "SSH authentication method", ": \(sshAuthentications.map(\.name).joined(separator: ", ")) (default: password, or both with --ssh-key)"),
            ("--ssh-key", "<file>", "Public key file to authorize", " (repeatable)"),
        ])
        switch platform {
        case .linux:
            return [
                ("sources", [
                    ("--blank", "", "An empty disk to install a system on", " (default)"),
                    ("--distribution", "<id>", "A distribution", ": \(LinuxDistribution.allCases.map(\.rawValue).joined(separator: ", "))"),
                    ("--version", "<version>", "Version of the distribution", " (default: recommended)"),
                    ("--url", "<url>", "A root file system or container image archive", ""),
                    ("--image", "<reference>", "A container image in a registry", ""),
                ]),
                ("options", platformOptions + [
                    ("--kernel", "<kernel>", "Kernel to boot", ": swipterm, container (default: swipterm)"),
                    ("--user", "<name>", "Default user", " (default: root)"),
                    ("--password", "<password>", "Password of the default user", ""),
                ]),
                softwareSection,
                sshSection,
            ]
        case .macOS:
            return [
                ("options", platformOptions + [
                    ("--user", "<name>", "Default user", " (required)"),
                    ("--password", "<password>", "Password of the default user", ""),
                ]),
                softwareSection,
                sshSection,
            ]
        }
    }

    var containerUsage: String {
        Self.usage("swipterm container <command>", [
            ("commands", Self.containerCommands(for: platform, caller: caller).map { ($0.syntax, $0.description) }),
        ])
    }

    static let kernelUsage = usage("swipterm container kernel [<container>] [<kernel>]", [
        ("kernels", [
            ("swipterm", "Swipterm built-in kernel"),
            ("container", "Latest kernel installed in the container"),
            ("<release>", "Installed kernel release"),
        ]),
    ])

    private static func createUsage(for platform: ContainerPlatform, defaultSSHPort: Int) -> String {
        usage("swipterm container \(containerCommandSyntax("create"))", createOptions(for: platform).map { section in
            (section.title, section.options.map { option in
                let details = option.flag == "--ssh-port" ? option.details + " (default: \(defaultSSHPort))" : option.details
                return (option.value.isEmpty ? option.flag : "\(option.flag) \(option.value)", option.description + details)
            })
        })
    }

    private static func containerCommandSyntax(_ name: String) -> String {
        containerCommands.first { $0.name == name }!.syntax
    }

    func handleContainer(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
        guard let command = arguments.first else {
            try await invocation.standardError.write(Data(containerUsage.utf8))
            return 2
        }
        let rest = Array(arguments.dropFirst())
        do {
            if command == "-h" || command == "--help" || command == "help" {
                try await invocation.standardOutput.write(Data(containerUsage.utf8))
                return 0
            }
            switch Self.containerCommands(for: platform, caller: caller).first(where: { $0.matches(command) })?.name {
            case "list":
                try await invocation.standardOutput.write(Data(await listContainers().utf8))
                return 0
            case "create":
                return try await createContainer(invocation, arguments: rest)
            case "switch":
                try await MainActor.run {
                    let container = try other(Self.single(rest, command: "switch"))
                    guard store.occupancy(of: container.id) == nil else {
                        throw ContainerError.busy(container.metadata.name)
                    }
                    system.activate(container)
                }
                if caller == .host {
                    _ = try await system.bootedRuntime()
                }
                return 0
            case "kernel":
                return try await handleContainerKernel(invocation, arguments: rest)
            case "check":
                return try await checkContainer(invocation, arguments: rest)
            case "mount":
                try await mountContainer(invocation, arguments: rest)
                return 0
            case "umount":
                try await unmountContainer(invocation, arguments: rest)
                return 0
            case "chroot":
                return try await enterContainer(invocation, arguments: rest)
            case "delete":
                let container = try await other(Self.single(rest, command: "delete"))
                try await MainActor.run { try system.delete(container) }
                return 0
            default:
                throw Failure(message: "unknown command: \(command)\n\(containerUsage)", status: 2)
            }
        } catch let error as POSIXError where error.code == .EPIPE {
            return 0
        } catch is CancellationError {
            return 1
        } catch {
            let status = (error as? Failure)?.status ?? 1
            try await invocation.standardError.write(Data("swipterm container: \(Self.describe(error))\n".utf8))
            return status
        }
    }

    private static func containerCommands(for platform: ContainerPlatform, caller: Caller) -> [Command] {
        containerCommands.filter { $0.isAvailable(on: platform, to: caller) }
    }

    static func containerCompletionCandidates(
        for words: [String],
        platform: ContainerPlatform,
        caller: Caller,
        otherContainers: [(name: String, platform: ContainerPlatform)],
        allContainers: [(name: String, id: String, platform: ContainerPlatform)]
    ) -> [(value: String, description: String)] {
        let current = words[words.count - 1]
        let commands = containerCommands(for: platform, caller: caller)
        if words.count == 1 {
            return commands.filter { $0.name.hasPrefix(current) }.map { ($0.name, $0.description) }
        }
        let positional = words.dropFirst().dropLast().filter { !$0.hasPrefix("-") }
        switch commands.first(where: { $0.matches(words[0]) })?.name {
        case "create":
            let target = createPlatform(in: words)
            guard current.hasPrefix("-") else {
                let software = softwareOptions(for: target)
                let candidates: [(value: String, description: String)] = switch words[words.count - 2] {
                case "--platform":
                    ContainerPlatform.available.map { ($0.rawValue, $0.displayName) }
                case "--distribution" where target == .linux:
                    LinuxDistribution.allCases.map { ($0.rawValue, $0.displayName) }
                case "--kernel" where target == .linux:
                    [("swipterm", "Swipterm kernel"), ("container", "Container kernel")]
                case "--shell":
                    software.shells.map { ($0.rawValue, $0.displayName) }
                case "--tool":
                    software.tools.map { ($0.rawValue, $0.displayName(for: target)) }
                case "--agent":
                    software.agents.map { ($0.executableName, $0.displayName) }
                case "--ssh-auth":
                    sshAuthentications.map { ($0.name, "SSH authentication") }
                default:
                    []
                }
                return candidates.filter { $0.value.hasPrefix(current) }
            }
            return createOptions(for: target).flatMap(\.options).map { ($0.flag, $0.description) }.filter { $0.0.hasPrefix(current) }
        case "kernel":
            if current.hasPrefix("-") {
                return [("-h", "Show help"), ("--help", "Show help")].filter { $0.0.hasPrefix(current) }
            }
            if positional.isEmpty {
                return allContainers.filter { $0.platform.hasDisk && $0.name.hasPrefix(current) }.map { ($0.name, "Container") }
            }
            if positional.count == 1, let match = allContainers.first(where: { $0.platform.hasDisk && $0.name == positional[0] }) {
                let releases = (try? LinuxRootImage.installedKernels(at: ContainerStore.rootURL(for: match.id, platform: .linux))) ?? []
                var kernels = [("swipterm", "Swipterm built-in kernel")]
                if !releases.isEmpty {
                    kernels.append(("container", "Latest installed kernel"))
                    kernels.append(contentsOf: releases.map { ($0, "Installed kernel") })
                }
                return kernels.filter { $0.0.hasPrefix(current) }
            }
            return []
        case "mount" where current.hasPrefix("-"):
            return [("--rw", "Mount read-write")].filter { $0.0.hasPrefix(current) }
        case "check", "mount", "umount", "chroot":
            guard positional.isEmpty else { return [] }
            return otherContainers.filter { $0.platform.hasDisk && $0.name.hasPrefix(current) }.map { ($0.name, "Container") }
        case "switch", "delete":
            guard positional.isEmpty else { return [] }
            return otherContainers.filter { $0.name.hasPrefix(current) }.map { ($0.name, "Container") }
        default:
            return []
        }
    }

    @MainActor
    private func listContainers() -> String {
        var rows = [["NAME", "STATUS", "SYSTEM", "ID"]]
        for container in store.containers {
            let status: String
            if container.id == store.activeContainerID {
                status = "active"
            } else {
                switch store.occupancy(of: container.id) {
                case let .mounted(path, readOnly):
                    status = "mounted \(readOnly ? "ro" : "rw") \(path)"
                case .entered:
                    status = "in use"
                case .exporting:
                    status = "exporting"
                case nil:
                    status = "stopped"
                }
            }
            let system = container.metadata.linux.map { $0.distributionID ?? "-" } ?? container.metadata.platform.rawValue
            rows.append([container.metadata.name, status, system, String(container.id.prefix(8))])
        }
        for creation in store.creations {
            rows.append([creation.name, creation.state == .running ? "initializing" : "failed", "-", String(creation.id.prefix(8))])
        }
        let widths = (0 ..< 4).map { column in rows.map { $0[column].count }.max()! }
        return rows.map { row in
            zip(row, widths).map { $0.padding(toLength: $1, withPad: " ", startingAt: 0) }
                .joined(separator: "  ").trimmingCharacters(in: .whitespaces) + "\n"
        }.joined()
    }

    private struct CreateOptions {
        var platform: ContainerPlatform
        var name = ""
        var user: String?
        var password: String?
        var software = ContainerSoftware()
        var ssh = SSHOptions()
        var linux = LinuxCreateOptions()
    }

    private struct SSHOptions {
        var port: String?
        var authentication: SSHAuthentication?
        var keyFiles: [String] = []

        var isEnabled: Bool { port != nil || authentication != nil || !keyFiles.isEmpty }
    }

    private struct LinuxCreateOptions {
        var distribution: String?
        var version: String?
        var url: String?
        var image: String?
        var kernel = ContainerKernel.swipterm
    }

    private func createContainer(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        var options = CreateOptions(platform: Self.createPlatform(in: arguments))
        let defaultSSHPort = await MainActor.run { SSHServer.defaultPort(network: system.network) }
        let usage = Self.createUsage(for: options.platform, defaultSSHPort: defaultSSHPort)
        let flags = Self.createOptions(for: options.platform).flatMap(\.options).map(\.flag)
        var name: String?
        var index = 0
        func value(for option: String) throws -> String {
            index += 1
            guard index < arguments.count else {
                throw Failure(message: "missing value for \(option)\n\(usage)", status: 2)
            }
            return arguments[index]
        }
        while index < arguments.count {
            let argument = arguments[index]
            switch argument {
            case "-h", "--help":
                try await invocation.standardOutput.write(Data(usage.utf8))
                return 0
            case _ where !argument.hasPrefix("-") && name == nil:
                name = argument
            case _ where !flags.contains(argument):
                throw Failure(message: "unexpected argument: \(argument)\n\(usage)", status: 2)
            case "--platform":
                let platform = try value(for: argument)
                guard platform == options.platform.rawValue else {
                    throw Failure(message: "unknown platform: \(platform)\n\(usage)", status: 2)
                }
            case "--distribution":
                options.linux.distribution = try value(for: argument)
            case "--version":
                options.linux.version = try value(for: argument)
            case "--url":
                options.linux.url = try value(for: argument)
            case "--image":
                options.linux.image = try value(for: argument)
            case "--user":
                options.user = try value(for: argument)
            case "--password":
                options.password = try value(for: argument)
            case "--kernel":
                let selection = try value(for: argument)
                switch selection {
                case "swipterm":
                    options.linux.kernel = .swipterm
                case "container":
                    options.linux.kernel = .container
                default:
                    throw Failure(message: "unknown kernel: \(selection)\n\(usage)", status: 2)
                }
            case "--shell":
                let name = try value(for: argument)
                guard let loginShell = LoginShell(rawValue: name) else {
                    throw Failure(message: "unknown shell: \(name)\n\(usage)", status: 2)
                }
                options.software.shell = loginShell
            case "--tool":
                let name = try value(for: argument)
                guard let tool = DeveloperTool(rawValue: name) else {
                    throw Failure(message: "unknown tool: \(name)\n\(usage)", status: 2)
                }
                options.software.setDeveloperTool(tool, isEnabled: true, platform: options.platform)
            case "--agent":
                let name = try value(for: argument)
                guard let agent = CodingAgent.allCases.first(where: { $0.executableName == name }) else {
                    throw Failure(message: "unknown agent: \(name)\n\(usage)", status: 2)
                }
                options.software.setAgent(agent, isEnabled: true)
            case "--ssh-port":
                options.ssh.port = try value(for: argument)
            case "--ssh-auth":
                let name = try value(for: argument)
                guard let method = Self.sshAuthentications.first(where: { $0.name == name })?.value else {
                    throw Failure(message: "unknown SSH authentication: \(name)\n\(usage)", status: 2)
                }
                options.ssh.authentication = method
            case "--ssh-key":
                try options.ssh.keyFiles.append(value(for: argument))
            case "--blank":
                break
            default:
                preconditionFailure()
            }
            index += 1
        }
        guard let name, name == Container.sanitizedName(name, platform: options.platform) else {
            throw Failure(
                message: "the name must consist of lowercase letters, digits and hyphens\n\(usage)",
                status: 2
            )
        }
        guard await MainActor.run(body: { !store.containers.contains { $0.metadata.name == name } }) else {
            throw Failure(message: "a container named \(name) exists")
        }
        if let user = options.user, !Container.isValidUsername(user) {
            throw Failure(message: "invalid user name: \(user)\n\(usage)", status: 2)
        }
        options.name = name
        switch options.platform {
        case .linux:
            return try await createLinuxContainer(invocation, options: options, defaultSSHPort: defaultSSHPort)
        case .macOS:
            return try await createMacOSContainer(invocation, options: options, defaultSSHPort: defaultSSHPort)
        }
    }

    private static func resolve(_ software: ContainerSoftware, on system: String, options: SoftwareOptions) throws -> ContainerSoftware {
        if let tool = DeveloperTool.allCases.first(where: { software.developerTools.contains($0) && !options.tools.contains($0) }) {
            throw Failure(message: "\(tool.rawValue) isn’t available on \(system)", status: 2)
        }
        if let agent = CodingAgent.allCases.first(where: { software.agents.contains($0) && !options.agents.contains($0) }) {
            throw Failure(message: "\(agent.executableName) isn’t available on \(system)", status: 2)
        }
        if let shell = software.shell, !options.shells.contains(shell) {
            let available = options.shells.map(\.rawValue).joined(separator: ", ")
            throw Failure(message: "\(shell.rawValue) isn’t available on \(system); available: \(available)", status: 2)
        }
        var software = software
        software.shell = software.shell ?? options.defaultShell
        return software
    }

    private func createMacOSContainer(_ invocation: Invocation, options: CreateOptions, defaultSSHPort: Int) async throws -> Int32 {
        guard let user = options.user else {
            throw Failure(message: "macOS containers require --user", status: 2)
        }
        guard !Container.macOSSystemUsers.contains(user) else {
            throw Failure(message: "\(user) is a system account; choose another name with --user", status: 2)
        }
        var software = try Self.resolve(options.software, on: options.platform.displayName, options: Self.softwareOptions(for: options.platform))
        software.ssh = try await sshServer(invocation, options: options, defaultPort: defaultSSHPort)
        return try await runCreation(.create(ContainerCreation.Request.Creation(
            containerName: options.name,
            user: user,
            password: options.password,
            system: .macOS(software)
        )), invocation: invocation)
    }

    private func createLinuxContainer(_ invocation: Invocation, options: CreateOptions, defaultSSHPort: Int) async throws -> Int32 {
        let linux = options.linux
        let user = options.user ?? "root"
        var software = options.software
        if linux.distribution == nil, linux.url == nil, linux.image == nil {
            guard software == ContainerSoftware(), !options.ssh.isEnabled else {
                throw Failure(message: "software and SSH options require --distribution, --url or --image", status: 2)
            }
            _ = try await store.createBlank(name: options.name, user: user, kernel: linux.kernel)
            var output = "Created \(options.name) with an empty disk.\n"
            if Self.containerCommands(for: platform, caller: caller).contains(where: { $0.name == "mount" }) {
                output += """
                Install a system on it with: swipterm container mount --rw \(options.name)
                Then check it with: swipterm container check \(options.name)

                """
            }
            try await invocation.standardOutput.write(Data(output.utf8))
            return 0
        }

        guard [linux.distribution, linux.url, linux.image].compactMap(\.self).count == 1 else {
            throw Failure(message: "use only one of --distribution, --url and --image", status: 2)
        }
        let source: ContainerCreation.Request.Creation.Linux.Source
        if let name = linux.distribution {
            guard let distribution = LinuxDistribution(rawValue: name) else {
                let available = LinuxDistribution.allCases.map(\.rawValue).joined(separator: ", ")
                throw Failure(message: "unknown distribution: \(name); available: \(available)", status: 2)
            }
            let release = try await release(of: distribution, version: linux.version)
            guard linux.kernel == .swipterm || distribution.kernelSource != .none else {
                throw Failure(message: "\(distribution.rawValue) has no kernel to install; use --kernel swipterm", status: 2)
            }
            let shells = distribution.shells(for: release)
            software = try Self.resolve(software, on: distribution.rawValue, options: (
                shells, shells.contains(.bash) ? .bash : shells[0], distribution.developerTools, distribution.agents
            ))
            source = .catalog(release)
        } else {
            guard linux.version == nil else {
                throw Failure(message: "--version requires --distribution", status: 2)
            }
            guard software.shell == nil else {
                throw Failure(message: "--shell requires --distribution", status: 2)
            }
            if let image = linux.image {
                do {
                    source = try .image(OCIReference(parsing: image))
                } catch {
                    throw Failure(message: error.localizedDescription, status: 2)
                }
            } else {
                let url = linux.url!
                guard let archive = URL(string: url), ["http", "https"].contains(archive.scheme?.lowercased()), archive.host != nil else {
                    throw Failure(message: "invalid URL: \(url)")
                }
                source = .remoteArchive(archive)
            }
        }
        software.ssh = try await sshServer(invocation, options: options, defaultPort: defaultSSHPort)

        return try await runCreation(.create(ContainerCreation.Request.Creation(
            containerName: options.name,
            user: user,
            password: options.password,
            system: .linux(ContainerCreation.Request.Creation.Linux(source: source, software: software, kernel: linux.kernel))
        )), invocation: invocation)
    }

    private func release(of distribution: LinuxDistribution, version: String?) async throws -> LinuxReleaseImage {
        await catalog.loadIfNeeded(for: distribution)
        if case let .failed(message) = await catalog.loadState(for: distribution) {
            throw Failure(message: "cannot load versions of \(distribution.rawValue): \(message)")
        }
        let releases = await catalog.releases(for: distribution)
        var release = await catalog.defaultRelease(for: distribution)
        if let version {
            release = releases.first { $0.releaseKey == version || $0.displayTitle == version }
        }
        guard let release else {
            let available = releases.map(\.releaseKey).joined(separator: ", ")
            throw Failure(message: "no such version of \(distribution.rawValue); available: \(available)")
        }
        return release
    }

    private func sshServer(_ invocation: Invocation, options: CreateOptions, defaultPort: Int) async throws -> SSHServer? {
        let ssh = options.ssh
        guard ssh.isEnabled else { return nil }
        guard let port = Int(ssh.port ?? String(defaultPort)), SSHServer.ports.contains(port) else {
            throw Failure(message: "use an SSH port from \(SSHServer.ports.lowerBound) to \(SSHServer.ports.upperBound)", status: 2)
        }
        let authentication = ssh.authentication ?? (ssh.keyFiles.isEmpty ? .password : .passwordAndPublicKey)
        if !authentication.allowsPublicKey, !ssh.keyFiles.isEmpty {
            throw Failure(message: "--ssh-key requires public-key or both authentication", status: 2)
        }
        if !authentication.allowsPublicKey, options.password == nil {
            throw Failure(message: "set --password or allow public key authentication to sign in over SSH", status: 2)
        }
        var keys: [String] = []
        for keyFile in ssh.keyFiles {
            let data: Data
            do {
                data = try await invocation.fileSystem.contents(of: invocation.path(keyFile))
            } catch {
                throw Failure(message: "\(keyFile): \(error.localizedDescription)")
            }
            let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty else {
                throw Failure(message: "\(keyFile): public key file is empty")
            }
            keys.append(key)
        }
        return SSHServer(port: port, authentication: authentication, authorizedKeys: keys.joined(separator: "\n"))
    }

    private func runCreation(_ request: ContainerCreation.Request, invocation: Invocation) async throws -> Int32 {
        let (output, continuation) = AsyncStream.makeStream(of: Data.self)
        let creation = try await MainActor.run {
            let creation = try system.create(request)!
            _ = creation.console.subscribe { continuation.yield($0) }
            return creation
        }
        let writer = Task {
            for await chunk in output {
                try? await invocation.standardOutput.write(chunk)
            }
        }
        let state = await withTaskCancellationHandler {
            await creation.completion()
        } onCancel: {
            Task { @MainActor in creation.cancel() }
        }
        continuation.finish()
        await writer.value
        if case .finished = state {
            return 0
        }
        await creation.cancel()
        return 1
    }

    private func handleContainerKernel(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        var positional: [String] = []
        var parsingOptions = true
        for argument in arguments {
            if parsingOptions, argument == "--" {
                parsingOptions = false
                continue
            }
            if parsingOptions, argument == "-h" || argument == "--help" {
                try await invocation.standardOutput.write(Data(Self.kernelUsage.utf8))
                return 0
            }
            if parsingOptions, argument.hasPrefix("-"), argument.count > 1 {
                throw Failure(message: "unknown option: \(argument)\n\(Self.kernelUsage)", status: 2)
            }
            positional.append(argument)
        }
        guard positional.count <= 2 else {
            throw Failure(message: Self.kernelUsage, status: 2)
        }

        var container: Container = try await MainActor.run {
            if let reference = positional.first {
                return try resolve(reference)
            }
            guard let active = store.activeContainer else {
                throw ContainerError.noMachine
            }
            return active
        }
        var linux = try Self.requireLinux(container)
        let containerID = container.id
        let installedKernels = await Task.detached {
            (try? LinuxRootImage.installedKernels(at: ContainerStore.rootURL(for: containerID, platform: .linux))) ?? []
        }.value

        if positional.count <= 1 {
            let resolved = linux.effectiveKernel.resolved(in: installedKernels)
            if resolved != linux.effectiveKernel {
                linux.kernel = resolved
                container.metadata.configuration = .linux(linux)
                let updated = container
                await MainActor.run { store.update(updated) }
            }
            let currentName = switch resolved {
            case .swipterm: "swipterm"
            case .container: "container"
            case let .release(release): release
            }
            var available = ["swipterm"]
            if !installedKernels.isEmpty {
                available.append("container")
                available.append(contentsOf: installedKernels)
            }
            let output = """
            kernel: \(currentName)
            available: \(available.joined(separator: ", "))
            """ + "\n"
            try await invocation.standardOutput.write(Data(output.utf8))
            return 0
        }

        let selection = positional[1]
        let targetKernel: ContainerKernel
        switch selection {
        case "swipterm":
            targetKernel = .swipterm
        case "container":
            guard !installedKernels.isEmpty else {
                throw Failure(message: "no Linux kernel is installed in \(container.metadata.name)")
            }
            targetKernel = .container
        default:
            guard installedKernels.contains(selection) else {
                throw Failure(message: "kernel \(selection) is not installed in \(container.metadata.name)")
            }
            targetKernel = .release(selection)
        }

        linux.kernel = targetKernel
        container.metadata.configuration = .linux(linux)
        let updated = container
        let needsRestart = await MainActor.run {
            store.update(updated)
            return updated.id == store.activeContainerID && system.state == .running
        }
        if needsRestart {
            try await invocation.standardOutput.write(Data("Updated kernel to \(selection). Run 'swipterm restart' to apply.\n".utf8))
        }
        return 0
    }

    private func checkContainer(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        var container = try await resolve(Self.single(arguments, command: "check"))
        var linux = try Self.requireLinux(container)
        let readiness = try await store.readiness(of: container, linux: linux)
        let user = container.metadata.defaultUser
        let kernelLine = switch readiness.kernel.resolved(in: readiness.kernels) {
        case .swipterm:
            "kernel: Swipterm"
        case .container:
            readiness.kernels.isEmpty
                ? "kernel: missing; install an ARM64 kernel package with its modules"
                : "kernel: \(readiness.kernels.joined(separator: ", "))"
        case let .release(release):
            "kernel: \(release)"
        }
        let lines = [
            kernelLine,
            readiness.hasInit ? "init: /sbin/init" : "init: /sbin/init is missing; install an init system",
            readiness.hasDefaultUser ? "user: \(user)" : "user: \(user) is missing from /etc/passwd",
            readiness.isReady ? "\(container.metadata.name) is ready to start." : "\(container.metadata.name) can’t start yet.",
        ]
        if linux.distributionID == nil, let distribution = readiness.release?.distribution {
            linux.distributionID = distribution.rawValue
            container.metadata.configuration = .linux(linux)
            await store.update(container)
        }
        try await invocation.standardOutput.write(Data((lines.joined(separator: "\n") + "\n").utf8))
        return readiness.isReady ? 0 : 1
    }

    private func mountContainer(_ invocation: Invocation, arguments: [String]) async throws {
        let usage = "usage: swipterm container \(Self.containerCommandSyntax("mount"))"
        var readOnly = true
        var positional: [String] = []
        for argument in arguments {
            switch argument {
            case "--rw", "-w":
                readOnly = false
            case "--ro", "-r":
                readOnly = true
            default:
                guard !argument.hasPrefix("-") else {
                    throw Failure(message: "unknown option: \(argument)\n\(usage)", status: 2)
                }
                positional.append(argument)
            }
        }
        guard (1 ... 2).contains(positional.count) else {
            throw Failure(message: usage, status: 2)
        }
        let container = try await other(positional[0])
        try Self.requireLinux(container)
        let path = positional.count == 2
            ? invocation.guestPath(positional[1])
            : "/mnt/\(container.metadata.name)"
        try await store.mount(container, at: path, readOnly: readOnly)
        try await invocation.standardOutput.write(Data("Mounted \(container.metadata.name) \(readOnly ? "read-only" : "read-write") at \(path)\n".utf8))
    }

    private func unmountContainer(_ invocation: Invocation, arguments: [String]) async throws {
        let reference = try Self.single(arguments, command: "umount")
        var container = await store.container(mountedAt: invocation.guestPath(reference))
        if container == nil {
            container = try await other(reference)
        }
        try await store.unmount(container!)
    }

    private func enterContainer(_ invocation: Invocation, arguments: [String]) async throws -> Int32 {
        guard case let .guest(guest) = invocation.origin else { preconditionFailure() }
        guard let reference = arguments.first, !reference.hasPrefix("-") else {
            throw Failure(message: "usage: swipterm container \(Self.containerCommandSyntax("chroot"))", status: 2)
        }
        var command = Array(arguments.dropFirst())
        if command.first == "--" {
            command.removeFirst()
        }
        let container = try await other(reference)
        try Self.requireLinux(container)
        let name = container.metadata.name
        return try await store.withDisk(id: container.id, name: name) { disk in
            let process: LinuxProcess
            if command.isEmpty {
                process = try await disk.shell(environment: invocation.environment, hostname: name, attachedTo: guest)
            } else {
                var environment = invocation.environment.filter { key, _ in
                    ["TERM", "COLORTERM", "LANG", "LANGUAGE", "TZ"].contains(key) || key.hasPrefix("LC_")
                }
                environment["PATH"] = ContainerProvisioner.path
                environment["HOME"] = "/root"
                process = try await disk.spawn(
                    LinuxProcess.Configuration(
                        executablePath: command[0],
                        arguments: Array(command.dropFirst()),
                        environment: environment,
                        workingDirectory: "/"
                    ),
                    hostname: name,
                    attachedTo: guest
                )
            }
            return await withTaskCancellationHandler {
                await process.termination
            } onCancel: {
                try? process.send(.kill)
            }.exitStatus
        }
    }

    @MainActor
    private func resolve(_ reference: String) throws -> Container {
        if let container = store.containers.first(where: { $0.id == reference }) {
            return container
        }
        let named = store.containers.filter { $0.metadata.name == reference }
        let matches = named.isEmpty ? store.containers.filter { $0.id.lowercased().hasPrefix(reference.lowercased()) } : named
        guard let container = matches.first else {
            throw Failure(message: "no such container: \(reference)")
        }
        guard matches.count == 1 else {
            let ids = matches.map { String($0.id.prefix(8)) }.joined(separator: ", ")
            throw Failure(message: "\(reference) is ambiguous; use an ID: \(ids)")
        }
        return container
    }

    @MainActor
    private func other(_ reference: String) throws -> Container {
        let container = try resolve(reference)
        guard container.id != store.activeContainerID else {
            throw ContainerError.active(container.metadata.name)
        }
        return container
    }

    @discardableResult
    private static func requireLinux(_ container: Container) throws -> LinuxContainerConfiguration {
        guard let linux = container.metadata.linux else {
            throw Failure(message: "\(container.metadata.name) isn’t a Linux container")
        }
        return linux
    }

    private static func single(_ arguments: [String], command: String) throws -> String {
        guard arguments.count == 1, !arguments[0].hasPrefix("-") else {
            throw Failure(message: "usage: swipterm container \(containerCommandSyntax(command))", status: 2)
        }
        return arguments[0]
    }

    private static func describe(_ error: any Error) -> String {
        guard let error = error as? LinuxError else {
            return error.localizedDescription
        }
        switch error {
        case .EBUSY:
            return "the container or the directory is in use"
        case .ENOTEMPTY:
            return "the directory isn’t empty"
        case .ENOSPC:
            return "too many disks are attached"
        default:
            return error.localizedDescription
        }
    }
}
