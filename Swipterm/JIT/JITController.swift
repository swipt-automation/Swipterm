#if DEBUG || SIDELOAD
    import Darwin
    import Foundation
    import Perception
    import QuartzCore
    import SwipDebugKit
    import SwiptermDarwin
    import SwiptermKit
    import UIKit

    final nonisolated class ExtensionJIT: DarwinJITDebugger, @unchecked Sendable {
        typealias Handler = @Sendable (_ process: pid_t, _ reason: DarwinDebugReason) async throws -> JITSession

        static let shared = ExtensionJIT()

        private let lock = NSLock()
        private var handler: Handler?
        private var revision: UInt64 = 0

        var isAvailable: Bool {
            lock.withLock { handler != nil }
        }

        func setHandler(_ handler: Handler?) {
            lock.withLock {
                self.handler = handler
                revision &+= 1
            }
        }

        func serveJIT(for process: pid_t, reason: DarwinDebugReason, attached: @escaping @Sendable () -> Void) async throws {
            let (handler, revision) = lock.withLock { (self.handler, self.revision) }
            guard let handler else { throw CancellationError() }
            let session = try await handler(process, reason)
            attached()
            do {
                try await session.wait()
            } catch {
                if !Task.isCancelled, !(error is CancellationError), lock.withLock({ self.revision == revision }) {
                    AlertState.report("JITSession.wait", error: error)
                }
                throw error
            }
        }
    }

    @Perceptible
    final class JITController {
        static let purpose = String(localized: "Swipterm uses SwipDebug to enable JIT execution in macOS and Linux containers.")

        private static let preferenceKey = "jitEnabled"
        private nonisolated static let csOpsStatus: UInt32 = 0
        private nonisolated static let csDebugged: UInt32 = 0x1000_0000
        private nonisolated static let ptTraceMe: CInt = 0
        private nonisolated static let ptDetach: CInt = 11
        private nonisolated static let jitChildArgument = "--swipterm-enable-jit"
        private static let framesBeforeEnabling = 2
        private static let framesTimeout: TimeInterval = 0.5

        private var isEnabled: Bool
        var alert: AlertState?
        private var isPrepared = false
        private var operation: Task<Void, any Error>?

        @PerceptionIgnored private let store: PreferenceStore
        @PerceptionIgnored private var preferenceFailure: (any Error)?
        @PerceptionIgnored private let firstFrames = Task { await JITController.waitForFrames() }
        @PerceptionIgnored private var usesLinux = false
        @PerceptionIgnored private var usesMacOS = false
        @PerceptionIgnored private var debugServer: DebugServer?
        @PerceptionIgnored private var debugServerConnection: Task<DebugServer, any Error>?

        init(store: PreferenceStore) {
            self.store = store
            do {
                isEnabled = try store.read(Bool.self, for: Self.preferenceKey) ?? true
            } catch {
                isEnabled = false
                preferenceFailure = error
                AppDatabase.report(error)
            }
            LinuxRuntime.isJITEnabled = isEnabled
        }

        var isEnabling: Bool {
            operation != nil
        }

        func needsSwipDebug(for platform: ContainerPlatform) -> Bool {
            guard platform.supportsSwipDebug else { return false }
            return platform == .macOS || !(isPrepared || Self.isDebugged)
        }

        func swipDebugAuthorizationChanged(_ authorized: Bool) {
            setExtensionJIT(authorized)
            if authorized, isEnabled, usesLinux, !isPrepared, !isEnabling {
                Task { await prepareAutomatically(for: .linux) }
            }
        }

        func commandStatusDescription(for platform: ContainerPlatform) async throws -> String {
            if let preferenceFailure { throw preferenceFailure }
            guard isEnabled else { return "disabled" }
            if platform == .linux, isPrepared { return "enabled" }
            if isEnabling { return "enabling" }
            do {
                try await SwipDebug.checkAuthorization()
                setExtensionJIT(true)
                return platform == .macOS ? "enabled" : "not enabled"
            } catch {
                setExtensionJIT(false)
                switch error {
                case SwipDebugError.notInstalled:
                    return "not enabled (SwipDebug not installed)"
                case SwipDebugError.notRunning:
                    return "not enabled (SwipDebug not running)"
                case let SwipDebugError.notReady(reason):
                    return "not enabled (\(reason))"
                case SwipDebugError.denied, SwipDebugError.notAuthorized:
                    return "not enabled (SwipDebug not authorized)"
                default:
                    throw error
                }
            }
        }

        func enable(for platform: ContainerPlatform) async throws {
            let wasEnabled = isEnabled
            if !wasEnabled { try setPreference(true) }
            do {
                try await prepare(for: platform, requestingAuthorization: true)
            } catch let cause where !wasEnabled && isEnabled {
                do {
                    try setPreference(false)
                } catch {
                    throw PreferenceRollbackFailure(cause: cause, rollback: error)
                }
                throw cause
            }
        }

        private nonisolated struct PreferenceRollbackFailure: LocalizedError {
            let cause: any Error
            let rollback: any Error

            var errorDescription: String? {
                "\(cause.diagnosticMessage)\nRestoring the JIT preference: \(rollback.diagnosticMessage)"
            }
        }

        func willBoot(_ platform: ContainerPlatform) async {
            switch platform {
            case .linux:
                usesLinux = true
                guard isEnabled, !isPrepared else { return }
                Task {
                    if !Self.isDebugged {
                        guard !Self.isTraced, await swipDebugIsAuthorized() else { return }
                    }
                    await prepareAutomatically(for: .linux)
                }
            case .macOS:
                guard platform.supportsJIT else { return }
                usesMacOS = true
                guard isEnabled else { return }
                let authorized = await swipDebugIsAuthorized()
                setExtensionJIT(authorized)
                guard authorized else { return }
                await prepareAutomatically(for: .macOS)
            }
        }

        func swipDebugIsAuthorized() async -> Bool {
            (try? await SwipDebug.checkAuthorization()) != nil
        }

        func didBecomeActive() {
            guard isEnabled, !isEnabling else { return }
            let needsLinuxJIT = usesLinux && !isPrepared
            guard usesMacOS || needsLinuxJIT else { return }
            Task {
                if needsLinuxJIT, Self.isDebugged {
                    await prepareAutomatically(for: .linux)
                    guard usesMacOS else { return }
                }
                swipDebugAuthorizationChanged(await swipDebugIsAuthorized())
            }
        }

        func setPreference(_ enabled: Bool) throws {
            try store.update(enabled, for: Self.preferenceKey)
            preferenceFailure = nil
            isEnabled = enabled
            LinuxRuntime.isJITEnabled = enabled
            if !enabled {
                operation?.cancel()
                setExtensionJIT(false)
            }
        }

        private func setExtensionJIT(_ enabled: Bool) {
            guard usesMacOS else { return }
            guard enabled, isEnabled else {
                ExtensionJIT.shared.setHandler(nil)
                debugServerConnection?.cancel()
                debugServer = nil
                return
            }
            guard !ExtensionJIT.shared.isAvailable else { return }
            ExtensionJIT.shared.setHandler { [weak self] process, reason in
                guard let self else { throw CancellationError() }
                if reason == .ahead {
                    return try await self.openedDebugServer().attachJIT(to: process)
                }
                do {
                    return try await self.attachJIT(to: process)
                } catch {
                    try Task.checkCancellation()
                    await self.reportAutomatic(error)
                    throw error
                }
            }
        }

        private func attachJIT(to process: pid_t) async throws -> JITSession {
            let server = try await connectedDebugServer()
            do {
                return try await server.attachJIT(to: process)
            } catch where server.isClosed {
                // It closes after a while without sessions, or with the network.
                try Task.checkCancellation()
                return try await connectedDebugServer().attachJIT(to: process)
            }
        }

        /// Never opens SwipDebug.
        private func openedDebugServer() async throws -> DebugServer {
            if let debugServer, !debugServer.isClosed {
                return debugServer
            }
            guard let debugServerConnection else { throw CancellationError() }
            return try await debugServerConnection.value
        }

        private func connectedDebugServer() async throws -> DebugServer {
            guard ExtensionJIT.shared.isAvailable else { throw CancellationError() }
            if let debugServer, !debugServer.isClosed {
                return debugServer
            }
            let connection = debugServerConnection ?? Task {
                defer { debugServerConnection = nil }
                let server = try await DebugServer(device: SwipDebug.openDevice())
                try Task.checkCancellation()
                debugServer = server
                return server
            }
            debugServerConnection = connection
            do {
                return try await connection.value
            } catch let error as SwipDebugError where error == .denied || error == .notAuthorized {
                setExtensionJIT(false)
                throw error
            }
        }

        private func reportAutomatic(_ error: any Error) {
            guard isEnabled else { return }
            switch error {
            case is CancellationError, SwipDebugError.canceled:
                break
            case SwipDebugError.localNetworkDenied:
                alert = .noLocalNetworkAccess
            default:
                alert = AlertState(String(localized: "Couldn’t Enable JIT"), errorMessage: error.diagnosticMessage)
            }
        }

        private func prepareAutomatically(for platform: ContainerPlatform) async {
            do {
                try await prepare(for: platform, requestingAuthorization: false)
            } catch {
                reportAutomatic(error)
            }
        }

        private func prepare(for platform: ContainerPlatform, requestingAuthorization: Bool) async throws {
            let previous = operation
            let operation = Task {
                _ = await previous?.result
                await firstFrames.value
                try Task.checkCancellation()
                guard isEnabled else { throw CancellationError() }
                if platform == .linux, usesLinux {
                    guard !isPrepared else { return }
                    try await LinuxRuntime.prepareJIT { memory in
                        guard !Self.isDebugged else { return }
                        do {
                            try await Self.enableJIT(in: memory)
                        } catch SwipDebugError.notAuthorized where requestingAuthorization {
                            try await self.requestAuthorization()
                            try await Self.enableJIT(in: memory)
                        }
                    }
                    isPrepared = true
                } else if platform == .macOS || !Self.isDebugged {
                    if requestingAuthorization {
                        try await requestAuthorization()
                    }
                    if platform == .macOS, usesMacOS {
                        Task {
                            do {
                                _ = try await connectedDebugServer()
                            } catch {
                                reportAutomatic(error)
                            }
                        }
                    }
                }
            }
            self.operation = operation
            defer {
                if self.operation == operation {
                    self.operation = nil
                }
            }
            try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
            }
        }

        private func requestAuthorization() async throws {
            do {
                try await SwipDebug.requestAuthorization(purpose: Self.purpose)
                setExtensionJIT(true)
            } catch {
                setExtensionJIT(false)
                throw error
            }
        }

        private nonisolated static func enableJIT(in memory: [Range<UInt64>]) async throws {
            let regions = memory.filter { $0.lowerBound < $0.upperBound }
            guard !regions.isEmpty else {
                try await SwipDebug.enableJIT()
                return
            }
            var lines = ["send_command(`vAttach;${get_pid().toString(16)}`);"]
            for region in regions {
                lines.append("prepare_memory_region(\(region.lowerBound)n, \(region.upperBound - region.lowerBound)n);")
            }
            lines.append("send_command(\"D\");")
            let session = try await SwipDebug.enableJIT(script: lines.joined(separator: "\n"))
            try await session.wait()
        }

        private nonisolated static var isDebugged: Bool {
            #if !targetEnvironment(simulator)
                if #available(iOS 26, *) {
                    return false
                }
            #endif
            return isTraced || isCodeSigningDebugged
        }

        #if !targetEnvironment(simulator)
            /// On iOS < 26, a child calling ptrace(PT_TRACE_ME) causes XNU to mark both child and parent CS_DEBUGGED.
            nonisolated static func enableUnsandboxedJIT() {
                let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
                guard let ptraceSymbol = dlsym(rtldDefault, "ptrace") else { return }
                typealias PTrace = @convention(c) (CInt, pid_t, UnsafeMutableRawPointer?, CInt) -> CInt
                let ptrace = unsafeBitCast(ptraceSymbol, to: PTrace.self)

                if CommandLine.argc == 2,
                   let argument = CommandLine.unsafeArgv[1],
                   String(cString: argument) == jitChildArgument
                {
                    _exit(ptrace(ptTraceMe, 0, nil, 0) == 0 ? 0 : 1)
                }

                if #available(iOS 26, *) {
                    return
                }
                guard !isTraced, !isCodeSigningDebugged, UnsandboxedPlatform.isActive, let executable = CommandLine.unsafeArgv[0] else {
                    return
                }
                var childArgument = Array(jitChildArgument.utf8CString)
                var pid: pid_t = 0
                let spawned = childArgument.withUnsafeMutableBufferPointer { buffer in
                    var argv: [UnsafeMutablePointer<CChar>?] = [executable, buffer.baseAddress, nil]
                    return posix_spawn(&pid, executable, nil, nil, &argv, currentEnviron())
                }
                guard spawned == 0 else {
                    return
                }
                var status: CInt = 0
                guard waitpid(pid, &status, WUNTRACED) == pid else {
                    return
                }
                if (status & 0x7F) == 0x7F {
                    _ = ptrace(ptDetach, pid, nil, 0)
                    _ = kill(pid, SIGTERM)
                    _ = waitpid(pid, nil, 0)
                }
            }

            private nonisolated static func currentEnviron() -> UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>? {
                guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_NSGetEnviron") else {
                    return nil
                }
                typealias GetEnviron = @convention(c) () -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>
                return unsafeBitCast(symbol, to: GetEnviron.self)().pointee
            }
        #endif

        private nonisolated static var isTraced: Bool {
            var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            return sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 && info.kp_proc.p_flag & P_TRACED != 0
        }

        private nonisolated static var isCodeSigningDebugged: Bool {
            typealias CSOps = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer, Int) -> Int32
            let csops = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops"), to: CSOps.self)
            var flags: UInt32 = 0
            return csops(getpid(), csOpsStatus, &flags, MemoryLayout<UInt32>.size) == 0 && flags & csDebugged != 0
        }

        private static func waitForFrames() async {
            await withCheckedContinuation { continuation in
                let counter = FrameCounter(remaining: framesBeforeEnabling, continuation: continuation)
                let link = CADisplayLink(target: counter, selector: #selector(FrameCounter.step))
                link.add(to: .main, forMode: .common)
                Task {
                    try? await Task.sleep(seconds: framesTimeout)
                    counter.finish(link)
                }
            }
        }
    }

    private final class FrameCounter: NSObject {
        private var remaining: Int
        private var continuation: CheckedContinuation<Void, Never>?

        init(remaining: Int, continuation: CheckedContinuation<Void, Never>) {
            self.remaining = remaining
            self.continuation = continuation
        }

        @objc func step(_ link: CADisplayLink) {
            remaining -= 1
            if remaining == 0 {
                finish(link)
            }
        }

        func finish(_ link: CADisplayLink) {
            link.invalidate()
            continuation?.resume()
            continuation = nil
        }
    }
#endif
