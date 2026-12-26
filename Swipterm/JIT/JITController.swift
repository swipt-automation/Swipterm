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

        var isAvailable: Bool {
            lock.withLock { handler != nil }
        }

        func setHandler(_ handler: Handler?) {
            lock.withLock { self.handler = handler }
        }

        func serveJIT(for process: pid_t, reason: DarwinDebugReason, attached: @escaping @Sendable () -> Void) async throws {
            guard let handler = lock.withLock({ handler }) else {
                throw CancellationError()
            }
            let session = try await handler(process, reason)
            attached()
            try await session.wait()
        }
    }

    @Perceptible
    final class JITController {
        private static let preferenceKey = "jitEnabled"
        private nonisolated static let csOpsStatus: UInt32 = 0
        private nonisolated static let csDebugged: UInt32 = 0x1000_0000
        private nonisolated static let ptTraceMe: CInt = 0
        private nonisolated static let ptDetach: CInt = 11
        private nonisolated static let jitChildArgument = "--swipterm-enable-jit"
        private static let framesBeforeEnabling = 2
        private static let framesTimeout: TimeInterval = 0.5

        private(set) var isEnabled: Bool
        var alert: AlertState?
        private var isPrepared = false
        private var operation: Task<Void, any Error>?

        @PerceptionIgnored private let store: PreferenceStore
        @PerceptionIgnored private let firstFrames = Task { await JITController.waitForFrames() }
        @PerceptionIgnored private var usesLinux = false
        @PerceptionIgnored private var usesMacOS = false
        @PerceptionIgnored private var needsForeground = false
        @PerceptionIgnored private var debugServer: DebugServer?
        @PerceptionIgnored private var debugServerConnection: Task<DebugServer, any Error>?

        init(store: PreferenceStore) {
            self.store = store
            isEnabled = store.value(Bool.self, for: Self.preferenceKey) ?? true
            LinuxRuntime.isJITEnabled = isEnabled
        }

        var isEnabling: Bool {
            operation != nil
        }

        func commandStatusDescription(for platform: ContainerPlatform) async -> String {
            guard isEnabled else { return "disabled" }
            if platform == .linux, isPrepared { return "enabled" }
            if isEnabling { return "enabling" }
            do {
                switch try await SwipDebug.availability() {
                case .notInstalled:
                    setExtensionJIT(false)
                    return "not enabled (SwipDebug not installed)"
                case .installed:
                    setExtensionJIT(false)
                    return "not enabled (SwipDebug not running)"
                case .unavailable(let reason):
                    return "not enabled (\(reason))"
                case .running:
                    break
                }
                switch try await refreshAuthorization() {
                case .authorized:
                    return platform == .macOS ? "enabled" : "not enabled"
                case .denied, .notDetermined:
                    return "not enabled (SwipDebug not authorized)"
                }
            } catch SwipDebugError.notInstalled {
                return "not enabled (SwipDebug not installed)"
            } catch SwipDebugError.notRunning {
                return "not enabled (SwipDebug not running)"
            } catch {
                return "unknown (SwipDebug unavailable)"
            }
        }

        func setEnabled(_ enabled: Bool, for platform: ContainerPlatform) {
            guard enabled else {
                disable()
                return
            }
            Task {
                do {
                    try await enable(for: platform)
                } catch is CancellationError {
                } catch SwipDebugError.canceled {
                } catch {
                    report(error)
                }
            }
        }

        func enable(for platform: ContainerPlatform) async throws {
            save(true)
            do {
                try await prepare(for: platform)
            } catch SwipDebugError.denied {
                throw SwipDebugError.denied
            } catch SwipDebugError.canceled {
                throw SwipDebugError.canceled
            } catch let error where !(error is CancellationError) {
                save(false)
                throw error
            }
        }

        func disable() {
            operation?.cancel()
            save(false)
        }

        func willBoot(_ platform: ContainerPlatform) async {
            let availability = isEnabled ? try? await SwipDebug.availability() : nil
            switch platform {
            case .linux:
                usesLinux = true
                guard !isPrepared, Self.isDebugged || availability == .running && !Self.isTraced else { return }
                Task { await prepareAutomatically(for: .linux) }
            case .macOS:
                guard platform.supportsJIT else { return }
                usesMacOS = true
                guard availability == .running else { return }
                await prepareAutomatically(for: .macOS)
            }
        }

        /// Asks for access before there is a container, whose first start would have to wait for the answer.
        func willSetUp() async {
            guard isEnabled, !Self.isDebugged,
                  (try? await SwipDebug.authorizationStatus()) == .notDetermined else { return }
            await prepareAutomatically(for: .linux)
        }

        func didBecomeActive() {
            guard isEnabled, !isEnabling else { return }
            let needsLinuxJIT = usesLinux && !isPrepared
            guard usesMacOS || needsLinuxJIT else { return }
            Task {
                if needsLinuxJIT, Self.isDebugged || needsForeground {
                    needsForeground = false
                    await prepareAutomatically(for: .linux)
                    if !usesMacOS { return }
                }
                if (try? await refreshAuthorization()) == .authorized, usesLinux, !isPrepared, isEnabled, !isEnabling {
                    await prepareAutomatically(for: .linux)
                }
            }
        }

        private func refreshAuthorization() async throws -> SwipDebug.AuthorizationStatus {
            do {
                let status = try await SwipDebug.authorizationStatus()
                setExtensionJIT(status == .authorized)
                return status
            } catch let error as SwipDebugError where error == .notInstalled || error == .notRunning {
                setExtensionJIT(false)
                throw error
            }
        }

        private func save(_ enabled: Bool) {
            isEnabled = enabled
            store.set(enabled, for: Self.preferenceKey)
            LinuxRuntime.isJITEnabled = enabled
            if !enabled { setExtensionJIT(false) }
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

        private func report(_ error: any Error) {
            alert = if error as? SwipDebugError == .localNetworkDenied {
                .noLocalNetworkAccess
            } else {
                AlertState(String(localized: "Couldn’t Enable JIT"), errorMessage: error.localizedDescription)
            }
        }

        private func reportAutomatic(_ error: any Error) {
            switch error {
            case is CancellationError, SwipDebugError.notInForeground, SwipDebugError.denied, SwipDebugError.notAuthorized, SwipDebugError.canceled:
                break
            default:
                if isEnabled {
                    report(error)
                }
            }
        }

        private func prepareAutomatically(for platform: ContainerPlatform) async {
            do {
                try await prepare(for: platform)
            } catch {
                if platform == .linux, error as? SwipDebugError == .notInForeground {
                    needsForeground = true
                }
                reportAutomatic(error)
            }
        }

        private func prepare(for platform: ContainerPlatform) async throws {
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
                            try await SwipDebug.enableJIT(in: memory)
                        } catch SwipDebugError.notAuthorized {
                            try await self.requestAuthorization()
                            try await SwipDebug.enableJIT(in: memory)
                        }
                    }
                    isPrepared = true
                } else if platform == .macOS || !Self.isDebugged {
                    try await requestAuthorization()
                    if platform == .macOS {
                        Task { _ = try? await connectedDebugServer() }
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
                try await SwipDebug.requestAuthorization(purpose: String(localized: "Enable JIT for containers."))
                setExtensionJIT(true)
            } catch let error as SwipDebugError where error == .denied || error == .canceled {
                setExtensionJIT(false)
                throw error
            }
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
