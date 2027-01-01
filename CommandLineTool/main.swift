#if JAILBREAK || os(macOS)
    import Darwin
    import Foundation
    #if os(iOS)
        import ObjectiveC
    #endif

    #if os(macOS)
        @_silgen_name("_NSGetEnviron")
        private nonisolated func currentEnviron() -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>
    #endif

    do {
        try exit(CommandLineClient.run())
    } catch {
        fputs("swipterm: \(error.diagnosticMessage)\n", stderr)
        exit(1)
    }

    enum CommandLineClient {
        private struct Failure: LocalizedError {
            let errorDescription: String?
        }

        private static let launchTimeout: TimeInterval = 15

        static func run() throws -> Int32 {
            #if os(iOS)
                let (connection, assertion) = try connect()
                defer { assertion.setActive(false) }
            #else
                let connection = try connect()
            #endif

            var attributes = termios()
            let restoresTerminal = isatty(STDOUT_FILENO) != 0 && isatty(STDIN_FILENO) != 0
            if restoresTerminal, tcgetattr(STDIN_FILENO, &attributes) != 0 {
                throw POSIXError(errno, operation: "tcgetattr(stdin)")
            }
            let restoreTerminal = { @Sendable [attributes] in
                guard restoresTerminal else { return }
                signal(SIGTTOU, SIG_IGN)
                if withUnsafePointer(to: attributes, { tcsetattr(STDIN_FILENO, TCSANOW, $0) }) != 0 {
                    let code = errno
                    fputs("swipterm: tcsetattr(stdin, TCSANOW): \(POSIXError.message(code))\n", stderr)
                }
            }
            defer { restoreTerminal() }

            let resizes = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
            resizes.setEventHandler { @Sendable in
                var event: UInt8 = 0
                if write(connection, &event, 1) < 0, errno != EPIPE, errno != ECONNRESET {
                    let code = errno
                    fputs("swipterm: write resize event: \(POSIXError.message(code))\n", stderr)
                }
            }
            let terminations = [SIGHUP, SIGINT, SIGTERM].map { number in
                signal(number, SIG_IGN)
                let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
                source.setEventHandler { @Sendable in
                    restoreTerminal()
                    exit(128 + number)
                }
                return source
            }

            try CommandLineConnection.send(
                CommandLineRequest(
                    arguments: Array(CommandLine.arguments.dropFirst()),
                    environment: ProcessInfo.processInfo.environment,
                    workingDirectory: FileManager.default.currentDirectoryPath
                ),
                over: connection
            )
            resizes.activate()
            for source in terminations {
                source.activate()
            }
            return try withExtendedLifetime((resizes, terminations)) {
                try CommandLineConnection.receiveStatus(from: connection)
            }
        }

        #if os(iOS)
            private static func connect() throws -> (connection: Int32, assertion: BackgroundAssertion) {
                let connection: Int32?
                do {
                    connection = try CommandLineConnection.connect()
                } catch POSIXError.ENOENT, POSIXError.ECONNREFUSED {
                    connection = nil
                }
                let processID = if let connection { try CommandLineConnection.peerProcess(of: connection) } else { try launch() }
                let assertion = BackgroundAssertion(processID: processID)
                if !assertion.setActive(true), let error = assertion.lastError {
                    throw error
                }
                if let connection { return (connection, assertion) }
                let deadline = Date(timeIntervalSinceNow: launchTimeout)
                while true {
                    do {
                        return try (CommandLineConnection.connect(), assertion)
                    } catch let error as POSIXError where (error.code == .ENOENT || error.code == .ECONNREFUSED) && Date() < deadline {
                        usleep(20000)
                    } catch {
                        assertion.setActive(false)
                        throw Failure(errorDescription: "Swipterm did not respond: \(error.diagnosticMessage)")
                    }
                }
            }

            /// FrontBoard starts the app in the background with __ActivateSuspended and requires
            /// com.apple.frontboard.launchapplications. RunningBoard suspends the app about 1.5 s later without an assertion.
            private static func launch() throws -> pid_t {
                guard dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW) != nil else {
                    throw Failure(errorDescription: "dlopen FrontBoardServices: \(String(cString: dlerror()))")
                }
                typealias CreateOptions = @convention(c) (AnyClass, Selector, NSDictionary) -> AnyObject
                typealias CreateService = @convention(c) (AnyClass, Selector) -> AnyObject
                typealias Completion = @convention(block) (AnyObject?, NSError?) -> Void
                typealias Open = @convention(c) (AnyObject, Selector, NSString, AnyObject, Completion) -> Void
                typealias ProcessID = @convention(c) (AnyObject, Selector) -> pid_t

                guard let optionsClass: AnyClass = NSClassFromString("FBSOpenApplicationOptions"),
                      let serviceClass: AnyClass = NSClassFromString("FBSOpenApplicationService")
                else {
                    throw Failure(errorDescription: "FrontBoardServices is missing FBSOpenApplicationOptions or FBSOpenApplicationService")
                }
                let optionsSelector = NSSelectorFromString("optionsWithDictionary:")
                let serviceSelector = NSSelectorFromString("serviceWithDefaultShellEndpoint")
                let openSelector = NSSelectorFromString("openApplication:withOptions:completion:")
                let options = unsafeBitCast(class_getMethodImplementation(object_getClass(optionsClass), optionsSelector), to: CreateOptions.self)(
                    optionsClass, optionsSelector, ["__ActivateSuspended": true]
                )
                let service = unsafeBitCast(class_getMethodImplementation(object_getClass(serviceClass), serviceSelector), to: CreateService.self)(
                    serviceClass, serviceSelector
                )

                let finished = DispatchSemaphore(value: 0)
                nonisolated(unsafe) var result: Result<pid_t, any Error>!
                let completion: Completion = { @Sendable process, error in
                    if let error {
                        result = .failure(Failure(errorDescription: "FBSOpenApplicationService.openApplication(\(CommandLineConnection.bundleIdentifier)): \(error.diagnosticMessage)"))
                    } else if let process {
                        let selector = NSSelectorFromString("pid")
                        result = .success(unsafeBitCast(class_getMethodImplementation(object_getClass(process), selector), to: ProcessID.self)(process, selector))
                    } else {
                        result = .failure(Failure(errorDescription: "FBSOpenApplicationService returned no process"))
                    }
                    finished.signal()
                }
                unsafeBitCast(class_getMethodImplementation(object_getClass(service), openSelector), to: Open.self)(
                    service, openSelector, CommandLineConnection.bundleIdentifier as NSString, options, completion
                )
                guard finished.wait(timeout: .now() + launchTimeout) == .success else {
                    throw Failure(errorDescription: "FBSOpenApplicationService.openApplication(\(CommandLineConnection.bundleIdentifier)) timed out after \(launchTimeout) seconds")
                }
                return try result.get()
            }
        #else
            private static func connect() throws -> Int32 {
                do {
                    return try CommandLineConnection.connect()
                } catch POSIXError.ENOENT, POSIXError.ECONNREFUSED {
                    // Launch the host daemon below.
                }
                try CommandLineConnection.createDirectory()
                let lockPath = CommandLineConnection.path + ".launch.lock"
                let lockDescriptor = open(lockPath, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
                guard lockDescriptor >= 0 else {
                    throw POSIXError(errno, operation: "open", path: lockPath)
                }
                defer { close(lockDescriptor) }
                guard flock(lockDescriptor, LOCK_EX) == 0 else {
                    throw POSIXError(errno, operation: "flock", path: lockPath)
                }
                do {
                    return try CommandLineConnection.connect()
                } catch POSIXError.ENOENT, POSIXError.ECONNREFUSED {
                    // Still not listening while we hold the launch lock.
                }
                let executable = try resolveHostExecutable()
                _ = try launch(executable)
                let deadline = Date(timeIntervalSinceNow: launchTimeout)
                while true {
                    do {
                        return try CommandLineConnection.connect()
                    } catch let error as POSIXError where (error.code == .ENOENT || error.code == .ECONNREFUSED) && Date() < deadline {
                        usleep(20000)
                    } catch {
                        throw Failure(errorDescription: "SwiptermHost did not respond: \(error.diagnosticMessage)")
                    }
                }
            }

            private static func resolveHostExecutable() throws -> String {
                if let configured = ProcessInfo.processInfo.environment["SWIPTERM_HOST_BIN"], !configured.isEmpty {
                    let candidate = hostBinary(for: configured)
                    guard access(candidate, X_OK) == 0 else {
                        throw POSIXError(errno, operation: "SwiptermHost", path: candidate)
                    }
                    return candidate
                }
                let cliDirectory = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
                    .resolvingSymlinksInPath()
                    .deletingLastPathComponent()
                let candidates = [
                    cliDirectory.appendingPathComponent("SwiptermHost.app/Contents/MacOS/SwiptermHost").path,
                    cliDirectory.deletingLastPathComponent().appendingPathComponent("MacOS/SwiptermHost").path,
                ]
                for candidate in candidates where access(candidate, X_OK) == 0 {
                    return candidate
                }
                throw Failure(errorDescription: "SwiptermHost was not found next to swipterm-cli; set SWIPTERM_HOST_BIN")
            }

            private static func hostBinary(for path: String) -> String {
                if path.hasSuffix(".app") {
                    return URL(fileURLWithPath: path).appendingPathComponent("Contents/MacOS/SwiptermHost").path
                }
                return path
            }

            private static func launch(_ executable: String) throws -> pid_t {
                var attributes: posix_spawnattr_t?
                posix_spawnattr_init(&attributes)
                defer { posix_spawnattr_destroy(&attributes) }
                posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
                var actions: posix_spawn_file_actions_t?
                posix_spawn_file_actions_init(&actions)
                defer { posix_spawn_file_actions_destroy(&actions) }
                posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
                posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
                posix_spawn_file_actions_addopen(&actions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)
                let arguments = [strdup(executable), nil]
                defer { free(arguments[0]) }
                var processID: pid_t = 0
                let status = posix_spawn(&processID, executable, &actions, &attributes, arguments, currentEnviron().pointee)
                guard status == 0 else { throw POSIXError(status, operation: "posix_spawn", path: executable) }
                return processID
            }
        #endif
    }
#endif
