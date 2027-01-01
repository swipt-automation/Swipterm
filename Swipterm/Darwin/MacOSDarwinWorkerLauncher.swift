#if os(macOS) && (DEBUG || SIDELOAD)
    import Darwin
    import Foundation
    import os
    import SwiptermDarwin

    @_silgen_name("_NSGetEnviron")
    private nonisolated func currentEnviron() -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>

    nonisolated struct MacOSDarwinWorkerLauncher: DarwinWorkerLauncher {
        private static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
            category: "darwin-worker"
        )
        private static let registeredPorts = NSLock()

        private let executable: String

        init() throws {
            executable = ProcessInfo.processInfo.environment["SWIPTERM_DARWIN_WORKER"]
                ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/DarwinWorker").path
            guard access(executable, X_OK) == 0 else {
                throw POSIXError(errno, operation: "DarwinWorker", path: executable)
            }
        }

        func launch(bootstrap: mach_port_t, ended: @escaping @Sendable () -> Void) -> any DarwinWorker {
            defer { mach_port_deallocate(mach_task_self_, bootstrap) }
            do {
                return try MacOSDarwinWorker(process: spawn(bootstrap: bootstrap), ended: ended)
            } catch {
                Self.logger.error("DarwinWorker could not be started: \(error.diagnosticMessage, privacy: .public)")
                Trace.recordError(error)
                DispatchQueue.global(qos: .userInitiated).async(execute: ended)
                return FailedDarwinWorker()
            }
        }

        private func spawn(bootstrap: mach_port_t) throws -> pid_t {
            var actions: posix_spawn_file_actions_t?
            posix_spawn_file_actions_init(&actions)
            defer { posix_spawn_file_actions_destroy(&actions) }
            posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
            posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
            posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO)

            var attributes: posix_spawnattr_t?
            posix_spawnattr_init(&attributes)
            defer { posix_spawnattr_destroy(&attributes) }
            var signals = sigset_t()
            sigemptyset(&signals)
            posix_spawnattr_setsigmask(&attributes, &signals)
            sigfillset(&signals)
            posix_spawnattr_setsigdefault(&attributes, &signals)
            posix_spawnattr_setflags(&attributes, Int16(
                POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT
            ))

            var arguments: [UnsafeMutablePointer<CChar>?] = [strdup(executable), nil]
            defer { free(arguments[0]) }

            return try Self.registeredPorts.withLock {
                var port = bootstrap
                let registered = mach_ports_register(mach_task_self_, &port, 1)
                guard registered == KERN_SUCCESS else {
                    throw NSError(domain: NSMachErrorDomain, code: Int(registered), userInfo: [
                        NSLocalizedDescriptionKey: "mach_ports_register: \(String(cString: mach_error_string(registered))) (\(registered))",
                    ])
                }
                defer { mach_ports_register(mach_task_self_, nil, 0) }
                var process: pid_t = 0
                let status = posix_spawn(&process, executable, &actions, &attributes, &arguments, currentEnviron().pointee)
                guard status == 0 else {
                    throw POSIXError(status, operation: "posix_spawn", path: executable)
                }
                return process
            }
        }
    }

    private final nonisolated class MacOSDarwinWorker: DarwinWorker, @unchecked Sendable {
        private let lock = NSLock()
        private let exit: any DispatchSourceProcess
        private var process: pid_t?

        init(process: pid_t, ended: @escaping @Sendable () -> Void) {
            self.process = process
            exit = DispatchSource.makeProcessSource(
                identifier: process, eventMask: .exit, queue: DispatchQueue.global(qos: .userInitiated)
            )
            exit.setEventHandler { [self] in
                lock.withLock {
                    waitpid(process, nil, 0)
                    self.process = nil
                }
                exit.cancel()
                ended()
            }
            exit.activate()
        }

        func kill() {
            lock.withLock {
                if let process {
                    _ = Darwin.kill(process, SIGKILL)
                }
            }
        }
    }

    private nonisolated struct FailedDarwinWorker: DarwinWorker {
        func kill() {}
    }
#endif
