#if JAILBREAK
    import Darwin
    import Foundation
    import ObjectiveC

    do {
        try exit(CommandLineClient.run())
    } catch {
        fputs("swipterm: \(error.localizedDescription)\n", stderr)
        exit(1)
    }

    enum CommandLineClient {
        private struct Failure: LocalizedError {
            let errorDescription: String?
        }

        private static let launchTimeout: TimeInterval = 15

        static func run() throws -> Int32 {
            let (connection, assertion) = try connect()
            defer { assertion.setActive(false) }

            var attributes = termios()
            let restoresTerminal = isatty(STDOUT_FILENO) != 0 && tcgetattr(STDIN_FILENO, &attributes) == 0
            let restoreTerminal = { @Sendable [attributes] in
                guard restoresTerminal else { return }
                signal(SIGTTOU, SIG_IGN)
                _ = withUnsafePointer(to: attributes) { tcsetattr(STDIN_FILENO, TCSANOW, $0) }
            }
            defer { restoreTerminal() }

            let resizes = DispatchSource.makeSignalSource(signal: SIGWINCH, queue: .global())
            resizes.setEventHandler { @Sendable in
                var event: UInt8 = 0
                _ = write(connection, &event, 1)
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
                do {
                    return try CommandLineConnection.receiveStatus(from: connection)
                } catch POSIXError.ECONNRESET {
                    throw Failure(errorDescription: "Swipterm quit")
                }
            }
        }

        private static func connect() throws -> (connection: Int32, assertion: BackgroundAssertion) {
            if let connection = try? CommandLineConnection.connect() {
                let assertion = try BackgroundAssertion(processID: CommandLineConnection.peerProcess(of: connection))
                assertion.setActive(true)
                return (connection, assertion)
            }
            let assertion = try BackgroundAssertion(processID: launch())
            assertion.setActive(true)
            let deadline = Date(timeIntervalSinceNow: launchTimeout)
            while true {
                do {
                    return try (CommandLineConnection.connect(), assertion)
                } catch where Date() < deadline {
                    usleep(20000)
                } catch {
                    assertion.setActive(false)
                    throw Failure(errorDescription: "Swipterm did not respond: \(error.localizedDescription)")
                }
            }
        }

        /// FrontBoard starts the app in the background with __ActivateSuspended and requires
        /// com.apple.frontboard.launchapplications. RunningBoard suspends the app about 1.5 s later without an assertion.
        private static func launch() throws -> pid_t {
            dlopen("/System/Library/PrivateFrameworks/FrontBoardServices.framework/FrontBoardServices", RTLD_NOW)
            typealias CreateOptions = @convention(c) (AnyClass, Selector, NSDictionary) -> AnyObject
            typealias CreateService = @convention(c) (AnyClass, Selector) -> AnyObject
            typealias Completion = @convention(block) (AnyObject?, NSError?) -> Void
            typealias Open = @convention(c) (AnyObject, Selector, NSString, AnyObject, Completion) -> Void
            typealias ProcessID = @convention(c) (AnyObject, Selector) -> pid_t

            let optionsClass: AnyClass = NSClassFromString("FBSOpenApplicationOptions")!
            let serviceClass: AnyClass = NSClassFromString("FBSOpenApplicationService")!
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
            nonisolated(unsafe) var result: Result<pid_t, any Error> = .failure(Failure(errorDescription: "timed out launching Swipterm"))
            let completion: Completion = { @Sendable process, error in
                if let process {
                    let selector = NSSelectorFromString("pid")
                    result = .success(unsafeBitCast(class_getMethodImplementation(object_getClass(process), selector), to: ProcessID.self)(process, selector))
                } else {
                    result = .failure(Failure(errorDescription: "cannot launch Swipterm: \(error!.localizedDescription)"))
                }
                finished.signal()
            }
            unsafeBitCast(class_getMethodImplementation(object_getClass(service), openSelector), to: Open.self)(
                service, openSelector, CommandLineConnection.bundleIdentifier as NSString, options, completion
            )
            _ = finished.wait(timeout: .now() + launchTimeout)
            return try result.get()
        }
    }
#endif
