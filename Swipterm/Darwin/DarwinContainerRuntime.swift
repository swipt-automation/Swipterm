#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit

    extension DarwinProcess: GuestProcess {
        nonisolated func cancel() {
            // Homebrew runs commands in separate process groups and forwards SIGINT to them.
            try? send(ProcessSignal(rawValue: SIGINT))
            Task {
                let timeout = Task {
                    try await Task.sleep(seconds: 3)
                    try? send(.kill)
                }
                _ = await termination
                timeout.cancel()
            }
        }
    }

    extension DarwinUSBDevice: GuestUSBDevice {}

    final nonisolated class DarwinContainerRuntime: MacOSContainerRuntime {
        let runtime: DarwinRuntime
        let platform = ContainerPlatform.macOS
        let fileSystem: any GuestFileSystem
        let network: ContainerNetwork
        private let storage: MacOSStorage
        private let limitCASMappings: Bool

        init(_ runtime: DarwinRuntime, network: ContainerNetwork, storage: MacOSStorage, limitCASMappings: Bool) {
            self.runtime = runtime
            self.network = network
            self.storage = storage
            self.limitCASMappings = limitCASMappings
            fileSystem = DarwinGuestFileSystem(fileSystem: runtime.fileSystem)
        }

        func connect(clipboard: HostClipboard, pasteStaging _: HostPasteStaging, location: HostLocation) async throws {
            try await mount(HostPasteStaging.hostDirectory, at: HostPasteStaging.guestDirectory, readOnly: true)
            let pasteboard = DarwinPasteboard(clipboard: clipboard)
            try await registerHostCommand(named: "/usr/local/libexec/swipterm-pasteboard") { invocation in
                try await pasteboard.handleRequest(invocation)
            }
            for name in ["pbcopy", "pbpaste"] {
                try await registerHostCommand(named: name) { invocation in
                    try await pasteboard.handleCommand(name, invocation)
                }
            }
            try await registerHostCommand(named: "/usr/local/libexec/swipterm-caffeinate") { invocation in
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

        func run(_ command: String?, as user: String, in directory: String?, standardIO: StandardDescriptors) async throws -> Int32 {
            let process = try await spawnShell(command, as: user, in: directory, environment: [:], standardIO: standardIO, startsSession: false)
            return await withTaskCancellationHandler {
                await process.termination
            } onCancel: {
                try? process.send(ProcessSignal(rawValue: SIGHUP))
            }.exitStatus
        }

        private func spawnShell(
            _ command: String?,
            as user: String,
            in directory: String?,
            environment: [String: String],
            standardIO: StandardDescriptors,
            startsSession: Bool
        ) async throws -> DarwinProcess {
            let account = try await runtime.account(named: user)
            let directory = directory.map { path in
                path == "~" || path.hasPrefix("~/") ? account.home + path.dropFirst() : path
            }
            return try await runtime.spawn(DarwinProcess.Configuration(
                user: account.name,
                executablePath: account.shell,
                arguments: command.map { ["-l", "-c", $0] } ?? ["-l"],
                environment: runtime.environment(of: account, limitCASMappings: limitCASMappings).merging(environment) { $1 },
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

        func reclaimMemory() {
            let runtime = runtime
            Task.detached(priority: .utility) {
                runtime.handleMemoryPressure(critical: false)
            }
        }

        func shutdown() async throws {
            network.close()
            try await runtime.shutdown()
        }
    }

    nonisolated extension DarwinRuntime {
        func account(named name: String) async throws -> DarwinAccount {
            guard let account = try await fileSystem.account(named: name) else {
                throw POSIXError(.ENOENT, userInfo: [NSLocalizedDescriptionKey: "\(name): no such user"])
            }
            return account
        }

        func environment(of account: DarwinAccount, limitCASMappings: Bool = false) async throws -> [String: String] {
            // getconf also creates the directory, for the user that runs it.
            let temporaryDirectory = try await run("/usr/bin/getconf", arguments: ["DARWIN_USER_TEMP_DIR"], as: account.name)
            let homebrew = MacOSSoftware.homebrewPrefix
            var environment = [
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
            if limitCASMappings {
                environment["LLVM_CAS_MAX_MAPPING_SIZE"] = "4294967296"
            }
            return environment
        }

        func homebrewEnvironment(of account: DarwinAccount) async throws -> [String: String] {
            try await environment(of: account).merging(["SHELL": "/bin/bash", "HOMEBREW_NO_ASK": "1"]) { $1 }
        }
    }

    nonisolated extension DarwinContainerRuntime {
        func updateHomebrewEnvironment() async throws {
            let path = "/etc/homebrew/brew.env"
            let existing = try await String(decoding: fileSystem.contentsIfPresent(at: path) ?? Data(), as: UTF8.self)
            var lines = existing.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.hasPrefix("HOMEBREW_FAKE_MACOS=") }
            if lines.last == "" { lines.removeLast() }
            // Auto-update turns the release archive into a Git checkout before the first install.
            for key in ["HOMEBREW_NO_AUTO_UPDATE", "HOMEBREW_FORCE_API_AUTO_UPDATE"] {
                if lines.contains(where: { $0.hasPrefix("\(key)=") }) { continue }
                lines.append("\(key)=1")
            }
            if let version = try await homebrewSystemVersion() {
                lines.append("HOMEBREW_FAKE_MACOS=\(version)")
            }
            let contents = lines.joined(separator: "\n") + "\n"
            guard contents != existing else { return }
            try await fileSystem.createDirectory("/etc/homebrew", withIntermediateDirectories: true)
            try await fileSystem.writeFile(path, contents: Data(contents.utf8))
        }

        /// Homebrew builds from source on versions of macOS older than HOMEBREW_MACOS_OLDEST_SUPPORTED. The bottles for that
        /// version are installed when HOMEBREW_FAKE_MACOS names it.
        private func homebrewSystemVersion() async throws -> String? {
            guard let script = try await fileSystem.contentsIfPresent(at: "\(MacOSSoftware.homebrewPrefix)/Library/Homebrew/brew.sh") else {
                return nil
            }
            let declaration = "HOMEBREW_MACOS_OLDEST_SUPPORTED=\""
            guard let line = String(decoding: script, as: UTF8.self).split(separator: "\n").first(where: { $0.hasPrefix(declaration) }),
                  let oldest = Int(line.dropFirst(declaration.count).prefix(while: \.isNumber))
            else { return nil }
            let path = "/System/Library/CoreServices/SystemVersion.plist"
            let version = try await PropertyListDecoder().decode([String: String].self, from: fileSystem.contents(of: path))
            guard let product = version["ProductVersion"], let current = Int(product.prefix(while: \.isNumber)) else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: path, NSDebugDescriptionErrorKey: "Invalid ProductVersion"])
            }
            return current < oldest ? "\(oldest).0" : nil
        }
    }

    final nonisolated class DarwinPortHandoff: DevicePortHandoff, @unchecked Sendable {
        private weak var runtime: DarwinRuntime?

        init(runtime: DarwinRuntime) {
            self.runtime = runtime
        }

        func setPortBindings(_ bindings: [(udp: Bool, guestPort: UInt16, hostPort: UInt16)]) {
            runtime?.setPortBindings(bindings)
        }

        func handoffTCP(devicePort: UInt16, fileDescriptor: Int32) throws {
            guard let runtime else {
                throw POSIXError(.EIO)
            }
            try runtime.handoffTCP(devicePort: devicePort, fileDescriptor: fileDescriptor)
        }

        func addUDPRoute(
            devicePort: UInt16, guestPort: UInt16, relayAddress: String, relayPort: UInt16,
            peerAddress: String, peerPort: UInt16, localAddress: String, avoidCollision: Bool
        ) -> UInt32 {
            runtime?.addUDPRoute(
                devicePort: devicePort,
                guestPort: guestPort,
                relayAddress: relayAddress,
                relayPort: relayPort,
                peerAddress: peerAddress,
                peerPort: peerPort,
                localAddress: localAddress,
                avoidCollision: avoidCollision
            ) ?? 0
        }

        func removeUDPRoute(handle: UInt32, release: Bool) {
            runtime?.removeUDPRoute(handle: handle, release: release)
        }
    }

    nonisolated extension DevicePortListener {
        init(_ listener: DarwinListener) {
            self.init(
                port: ContainerPort(listener.isUDP ? .udp : .tcp, listener.port),
                address: listener.address,
                devicePort: listener.devicePort,
                isV6Only: listener.isV6Only,
                pid: listener.processID,
                name: listener.processName ?? "",
                isSession: listener.isSession
            )
        }
    }

    private nonisolated struct DarwinGuestFileSystem: GuestFileSystem {
        let fileSystem: DarwinFileSystem

        func fileType(at path: String) async throws -> GuestFileType? {
            switch try await fileSystem.fileType(at: path, followingLast: false) {
            case .regular: .regular
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            case .other: .other
            case nil: nil
            }
        }

        func hostURL(for path: String, writable: Bool, followingLast: Bool) async throws -> URL? {
            do {
                return try await fileSystem.hostURL(for: path, writable: writable, followingLast: followingLast)
            } catch let error as POSIXError where error.code == .ENOTSUP {
                return nil
            }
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

        func copyToHost(_ guestPath: String, to hostURL: URL) async throws {
            try await fileSystem.copyToHost(guestPath, to: hostURL)
        }

        func copyFromHost(_ hostURL: URL, to guestPath: String, permissions: UInt32) async throws {
            try await fileSystem.copyFromHost(hostURL, to: guestPath, permissions: mode_t(permissions))
        }

        func homeDirectory(of user: String) async throws -> String? {
            try await fileSystem.account(named: user)?.home
        }
    }
#endif
