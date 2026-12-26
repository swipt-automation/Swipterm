#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    extension DarwinProcess: GuestProcess {}
    extension DarwinUSBDevice: GuestUSBDevice {}

    final nonisolated class DarwinContainerRuntime: MacOSContainerRuntime {
        let runtime: DarwinRuntime
        let platform = ContainerPlatform.macOS
        let fileSystem: any GuestFileSystem
        let network: ContainerNetwork
        private let storage: MacOSStorage

        init(_ runtime: DarwinRuntime, network: ContainerNetwork, storage: MacOSStorage) {
            self.runtime = runtime
            self.network = network
            self.storage = storage
            fileSystem = DarwinGuestFileSystem(fileSystem: runtime.fileSystem)
        }

        func connect(clipboard: HostClipboard, pasteStaging _: HostPasteStaging, location: HostLocation) async throws {
            try await mount(HostPasteStaging.hostDirectory, at: HostPasteStaging.guestDirectory, readOnly: true)
            let pasteboard = DarwinPasteboard(clipboard: clipboard)
            try await registerCommand(named: "/usr/local/libexec/swipterm-pasteboard") { invocation in
                try await pasteboard.handleRequest(invocation)
            }
            for name in ["pbcopy", "pbpaste"] {
                try await registerCommand(named: name) { invocation in
                    try await pasteboard.handleCommand(name, invocation)
                }
            }
            try await registerCommand(named: "/usr/local/libexec/swipterm-caffeinate") { invocation in
                try await location.holdBackgroundAssertion(invocation)
            }
            try await updateHomebrewEnvironment()
        }

        func startServices(for user: String) async throws {
            try await runtime.startServices(for: user)
        }

        func registerCommand(named name: String, handler: @escaping HostCommandHandler) async throws {
            try await runtime.registerCommand(named: name, handler: handler)
        }

        func mount(_ hostDirectory: URL, at guestPath: String, readOnly: Bool) async throws {
            if case let .shared(shared) = storage {
                let path = hostDirectory.resolvingSymlinksInPath().path
                guard path.hasPrefix(shared.resolvingSymlinksInPath().path + "/") else {
                    throw HostMountError.inaccessibleToMacOS
                }
            }
            try await runtime.mount(
                hostDirectory,
                at: guestPath,
                readOnly: readOnly,
                owner: DarwinSupport.userID,
                group: DarwinSupport.groupID
            )
        }

        func unmount(at guestPath: String) async throws {
            try await runtime.unmount(at: guestPath)
        }

        func openSession(_ request: GuestSession.Request) async throws -> GuestSession {
            let (terminal, slave) = try runtime.openTerminal(size: request.size)
            defer { Darwin.close(slave) }
            do {
                let process = try await spawnShell(
                    request.command,
                    as: request.user,
                    in: request.workingDirectory,
                    environment: ["TERM_SESSION_ID": request.id.uuidString],
                    standardIO: StandardDescriptors(input: slave, output: slave, error: slave),
                    startsSession: true
                )
                return GuestSession(terminal: terminal, process: process)
            } catch {
                terminal.close()
                throw error
            }
        }

        func collectProcessEnergy(minimumCPUNanoseconds: UInt64) async throws -> [ProcessEnergySample] {
            try await runtime.collectProcessEnergy(minimumCPUNanoseconds: minimumCPUNanoseconds)
        }

        #if JAILBREAK
            func run(_ command: String?, as user: String, in directory: String?, standardIO: StandardDescriptors) async throws -> Int32 {
                let process = try await spawnShell(command, as: user, in: directory, environment: [:], standardIO: standardIO, startsSession: false)
                return await withTaskCancellationHandler {
                    await process.termination
                } onCancel: {
                    try? process.send(ProcessSignal(rawValue: SIGHUP))
                }.exitStatus
            }
        #endif

        private func spawnShell(
            _ command: String?,
            as user: String,
            in directory: String?,
            environment: [String: String],
            standardIO: StandardDescriptors,
            startsSession: Bool
        ) async throws -> DarwinProcess {
            let account = try await account(named: user)
            let directory = directory.map { path in
                path == "~" || path.hasPrefix("~/") ? account.home + path.dropFirst() : path
            }
            return try await runtime.spawn(DarwinProcess.Configuration(
                user: account.name,
                executablePath: account.shell,
                arguments: command.map { ["-l", "-c", $0] } ?? ["-l"],
                environment: self.environment(of: account).merging(environment) { $1 },
                workingDirectory: directory ?? account.home,
                standardInput: .fileDescriptor(standardIO.input),
                standardOutput: .fileDescriptor(standardIO.output),
                standardError: .fileDescriptor(standardIO.error),
                startsSession: startsSession
            ))
        }

        func attach(
            _ connection: USBConnection,
            disconnectHandler: @escaping @Sendable () -> Void
        ) async throws -> any GuestUSBDevice {
            try await runtime.attachUSBDevice(
                fileDescriptor: connection.fileDescriptor,
                deviceID: connection.deviceID,
                speed: connection.speed,
                disconnectHandler: disconnectHandler
            )
        }

        func shutdown() {
            runtime.shutdown()
            network.close()
        }

        func account(named name: String) async throws -> DarwinAccount {
            guard let account = try await runtime.fileSystem.account(named: name) else {
                throw POSIXError(.ENOENT)
            }
            return account
        }

        func environment(of account: DarwinAccount) async throws -> [String: String] {
            // getconf also creates the directory, for the user that runs it.
            let temporaryDirectory = try await runtime.run("/usr/bin/getconf", arguments: ["DARWIN_USER_TEMP_DIR"], as: account.name)
            let homebrew = MacOSSoftware.homebrewPrefix
            return [
                "HOME": account.home,
                "USER": account.name,
                "LOGNAME": account.name,
                "SHELL": account.shell,
                "PATH": MacOSSoftware.searchPath,
                "HOMEBREW_PREFIX": homebrew,
                "HOMEBREW_CELLAR": "\(homebrew)/Cellar",
                "HOMEBREW_REPOSITORY": homebrew,
                "TMPDIR": temporaryDirectory.trimmingCharacters(in: .newlines),
                "TERM": "xterm-256color",
                "COLORTERM": "truecolor",
                "LANG": "en_US.UTF-8",
                "TZ": TimeZone.current.identifier,
                "BROWSER": "/usr/local/bin/open",
            ]
        }

        func homebrewEnvironment(of account: DarwinAccount) async throws -> [String: String] {
            // Homebrew updates itself with git, which comes with Xcode.
            try await environment(of: account).merging([
                "SHELL": "/bin/bash", "HOMEBREW_NO_ASK": "1", "HOMEBREW_NO_AUTO_UPDATE": "1",
            ]) { $1 }
        }

        /// Homebrew builds from source on versions of macOS older than HOMEBREW_MACOS_OLDEST_SUPPORTED. The bottles for that
        /// version are installed when HOMEBREW_FAKE_MACOS names it.
        func updateHomebrewEnvironment() async throws {
            let path = "/etc/homebrew/brew.env"
            let existing = try await String(decoding: fileSystem.contentsIfPresent(at: path) ?? Data(), as: UTF8.self)
            var lines = existing.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("HOMEBREW_FAKE_MACOS=") }
            if let version = try await homebrewSystemVersion() {
                let end = lines.last == "" ? lines.endIndex - 1 : lines.endIndex
                lines.replaceSubrange(end..., with: ["HOMEBREW_FAKE_MACOS=\(version)", ""])
            }
            let contents = lines.joined(separator: "\n")
            guard contents != existing else { return }
            try await fileSystem.createDirectory("/etc/homebrew", withIntermediateDirectories: true)
            try await fileSystem.writeFile(path, contents: Data(contents.utf8))
        }

        private func homebrewSystemVersion() async throws -> String? {
            guard let script = try await fileSystem.contentsIfPresent(at: "\(MacOSSoftware.homebrewPrefix)/Library/Homebrew/brew.sh") else {
                return nil
            }
            let declaration = "HOMEBREW_MACOS_OLDEST_SUPPORTED=\""
            let version = try await PropertyListDecoder().decode(
                [String: String].self,
                from: fileSystem.contents(of: "/System/Library/CoreServices/SystemVersion.plist")
            )
            guard let line = String(decoding: script, as: UTF8.self).split(separator: "\n").first(where: { $0.hasPrefix(declaration) }),
                  let oldest = Int(line.dropFirst(declaration.count).prefix(while: \.isNumber)),
                  let current = Int(version["ProductVersion"]!.prefix(while: \.isNumber)),
                  current < oldest
            else { return nil }
            return "\(oldest).0"
        }
    }

    nonisolated extension DevicePortListener {
        init(_ listener: DarwinListener) {
            self.init(
                port: ContainerPort(listener.isUDP ? .udp : .tcp, listener.port),
                address: listener.address,
                devicePort: listener.devicePort,
                pid: listener.processID,
                name: listener.processName ?? "",
                isSession: listener.isSession
            )
        }
    }

    private nonisolated struct DarwinGuestFileSystem: GuestFileSystem {
        let fileSystem: DarwinFileSystem

        func fileType(at path: String) async throws -> GuestFileType? {
            do {
                return try await GuestFileType.hostFileType(at: fileSystem.hostURL(for: path, followingLast: false).path)
            } catch let error as POSIXError where error.code == .ENOENT {
                return nil
            }
        }

        func hostURL(for path: String, writable: Bool, followingLast: Bool) async throws -> URL? {
            try await fileSystem.hostURL(for: path, writable: writable, followingLast: followingLast)
        }

        func contentsIfPresent(at path: String) async throws -> Data? {
            do {
                return try await fileSystem.contents(of: path)
            } catch let error as POSIXError where error.code == .ENOENT {
                return nil
            }
        }

        func writeFile(_ path: String, contents: Data, permissions: UInt32) async throws {
            try await fileSystem.writeFile(path, contents: contents, permissions: mode_t(permissions))
        }

        func createDirectory(_ path: String, permissions: UInt32, withIntermediateDirectories: Bool) async throws {
            try await fileSystem.createDirectory(
                path,
                permissions: mode_t(permissions),
                withIntermediateDirectories: withIntermediateDirectories
            )
        }

        func homeDirectory(of user: String) async throws -> String? {
            try await fileSystem.account(named: user)?.home
        }
    }
#endif
