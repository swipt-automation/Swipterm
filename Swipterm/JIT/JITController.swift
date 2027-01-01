#if DEBUG || SIDELOAD
    import Darwin
    import Foundation
    import os
    import Perception
    import SwiptermKit
    #if os(iOS)
        import QuartzCore
        import SwipDebugKit
        import SwiptermDarwin
        import UIKit
    #endif

    #if os(iOS)
        final nonisolated class ExtensionJIT: DarwinJITDebugger, @unchecked Sendable {
            typealias Handler = @Sendable (_ process: pid_t, _ reason: DarwinDebugReason) async throws -> JITSession
            typealias PagePreparationHandler = @Sendable (_ process: pid_t, _ ranges: [Range<UInt64>]) async throws -> Void

            static let shared = ExtensionJIT()
            private static let logger = Logger(
                subsystem: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
                category: "jit"
            )

            private let lock = NSLock()
            private var handler: Handler?
            private var pagePreparationHandler: PagePreparationHandler?

            var isAvailable: Bool {
                lock.withLock { handler != nil }
            }

            func setHandler(_ handler: Handler?) {
                lock.withLock {
                    self.handler = handler
                }
            }

            func setPagePreparationHandler(_ handler: PagePreparationHandler?) {
                lock.withLock {
                    pagePreparationHandler = handler
                }
            }

            func serveJIT(for process: pid_t, reason: DarwinDebugReason, attached: @escaping @Sendable () -> Void) async throws {
                guard let handler = lock.withLock({ self.handler }) else { throw CancellationError() }
                let session = try await handler(process, reason)
                attached()
                do {
                    try await session.wait()
                } catch {
                    if !Task.isCancelled, !(error is CancellationError) {
                        Self.logger.error("JITSession.wait pid=\(process): \(error.diagnosticMessage, privacy: .public)")
                    }
                    throw error
                }
            }

            func preparePages(in process: pid_t, ranges: [Range<UInt64>]) async throws {
                guard let handler = lock.withLock({ pagePreparationHandler }) else { throw POSIXError(.EPERM) }
                try await handler(process, ranges)
            }
        }
    #endif

    @Perceptible
    final class JITController {
        #if os(iOS)
            nonisolated static let purpose = String(localized: "Swipterm uses SwipDebug to enable JIT execution in macOS and Linux containers.")
        #endif

        private nonisolated static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
            category: "jit"
        )
        private static let preferenceKey = "jitEnabled"
        #if os(iOS)
            private nonisolated static let csOpsStatus: UInt32 = 0
            private nonisolated static let csDebugged: UInt32 = 0x1000_0000
            private nonisolated static let ptTraceMe: CInt = 0
            private nonisolated static let ptDetach: CInt = 11
            private nonisolated static let jitChildArgument = "--swipterm-enable-jit"
            private static let framesBeforeEnabling = 2
            private static let framesTimeout: TimeInterval = 0.5
        #endif

        private(set) var isEnabled: Bool
        private(set) var lastFailure: (any Error)?
        private(set) var isPrepared = false
        private var operation: Task<Void, any Error>?

        @PerceptionIgnored private let store: PreferenceStore
        @PerceptionIgnored private var preferenceFailure: (any Error)?
        @PerceptionIgnored private var usesLinux = false
        #if os(iOS)
            @PerceptionIgnored private let firstFrames = Task { await JITController.waitForFrames() }
            @PerceptionIgnored private var usesMacOS = false
            @PerceptionIgnored private var isSwipDebugAuthorized = false
            @PerceptionIgnored private var debugServer: DebugServer?
            @PerceptionIgnored private var debugServerConnection: Task<DebugServer, any Error>?
        #endif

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

        func clearLastFailure() {
            lastFailure = nil
        }

        #if os(iOS)
            func needsSwipDebug(for platform: ContainerPlatform) -> Bool {
                guard platform.supportsSwipDebug else { return false }
                return platform == .macOS || !(isPrepared || Self.isDebugged)
            }

            func swipDebugAuthorizationChanged(_ authorized: Bool) {
                setSwipDebugAuthorized(authorized)
                if authorized, isEnabled, usesLinux, !isPrepared, !isEnabling {
                    Task { await prepareAutomatically(for: .linux) }
                }
            }
        #endif

        func commandStatusDescription(for platform: ContainerPlatform) async throws -> String {
            try await Trace.span("JITController.status", layer: "jit", inputs: [
                TraceAttribute("platform", .string(platform.rawValue)),
            ]) {
                if let preferenceFailure { throw preferenceFailure }
                guard isEnabled else {
                    Trace.decision("jit_preference", outcome: "disabled")
                    return "disabled"
                }
                guard platform.supportsJIT else {
                    Trace.decision("jit_support", outcome: "unsupported")
                    return "unsupported"
                }
                if platform == .linux, isPrepared {
                    Trace.decision("jit_state", outcome: "prepared_linux")
                    return "enabled"
                }
                if isEnabling {
                    Trace.decision("jit_state", outcome: "enabling")
                    return "enabling"
                }
                #if os(iOS)
                    if Self.isDebugged, platform == .linux {
                        Trace.decision("jit_state", outcome: "cs_debugged")
                        return "enabled"
                    }
                    guard platform.supportsSwipDebug else {
                        Trace.decision("swipdebug_support", outcome: "unsupported")
                        return "not enabled"
                    }
                    do {
                        try await SwipDebug.checkAuthorization()
                        setSwipDebugAuthorized(true)
                        let status = platform == .macOS ? "enabled" : "not enabled"
                        Trace.decision("swipdebug_auth", outcome: status)
                        return status
                    } catch {
                        setSwipDebugAuthorized(false)
                        switch error {
                        case SwipDebugError.notInstalled:
                            Trace.decision("swipdebug_auth", outcome: "not_installed")
                            return "not enabled (SwipDebug not installed)"
                        case SwipDebugError.notRunning:
                            Trace.decision("swipdebug_auth", outcome: "not_running")
                            return "not enabled (SwipDebug not running)"
                        case let SwipDebugError.notReady(reason):
                            Trace.decision("swipdebug_auth", outcome: "not_ready")
                            return "not enabled (\(reason))"
                        case SwipDebugError.denied, SwipDebugError.notAuthorized:
                            Trace.decision("swipdebug_auth", outcome: "not_authorized")
                            return "not enabled (SwipDebug not authorized)"
                        default:
                            throw error
                        }
                    }
                #else
                    return "not enabled"
                #endif
            }
        }

        func enable(for platform: ContainerPlatform) async throws {
            try await Trace.span("JITController.enable", layer: "jit", inputs: [
                TraceAttribute("platform", .string(platform.rawValue)),
            ]) {
                let wasEnabled = isEnabled
                if !wasEnabled { try setPreference(true) }
                do {
                    try await prepare(for: platform, requestingAuthorization: true)
                    lastFailure = nil
                } catch let cause where !wasEnabled && isEnabled {
                    do {
                        try setPreference(false)
                    } catch {
                        throw PreferenceRollbackFailure(cause: cause, rollback: error)
                    }
                    throw cause
                }
            }
        }

        private nonisolated struct PreferenceRollbackFailure: OperationFailure {
            let cause: any Error
            let rollback: any Error

            var errorCode: String {
                OperationError.classify(cause).errorCode
            }

            var underlyingError: (any Error)? {
                cause
            }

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
                    #if os(iOS)
                        if !Self.isDebugged {
                            guard !Self.isTraced, await swipDebugIsAuthorized() else { return }
                        }
                    #endif
                    await prepareAutomatically(for: .linux)
                }
            case .macOS:
                #if os(iOS)
                    guard platform.supportsPagePreparation else { return }
                    usesMacOS = true
                    let authorized = await swipDebugIsAuthorized()
                    setSwipDebugAuthorized(authorized)
                    guard authorized else { return }
                    if isEnabled, platform.supportsJIT {
                        await prepareAutomatically(for: .macOS)
                    } else {
                        Task {
                            await firstFrames.value
                            do {
                                _ = try await connectedDebugServer()
                            } catch where !Self.isCancellation(error) {
                                Self.logger.error("connecting to the debug server failed: \(error.diagnosticMessage, privacy: .public)")
                            } catch {}
                        }
                    }
                #else
                    break
                #endif
            }
        }

        #if os(iOS)
            func swipDebugIsAuthorized() async -> Bool {
                guard ContainerPlatform.linux.supportsSwipDebug || ContainerPlatform.macOS.supportsPagePreparation else {
                    return false
                }
                return (try? await SwipDebug.checkAuthorization()) != nil
            }

            func didBecomeActive() {
                guard !isEnabling else { return }
                let needsLinuxJIT = isEnabled && usesLinux && !isPrepared
                guard usesMacOS || needsLinuxJIT else { return }
                Task {
                    if needsLinuxJIT, Self.isDebugged {
                        await prepareAutomatically(for: .linux)
                        guard usesMacOS else { return }
                    }
                    guard ContainerPlatform.linux.supportsSwipDebug || ContainerPlatform.macOS.supportsPagePreparation else {
                        return
                    }
                    swipDebugAuthorizationChanged(await swipDebugIsAuthorized())
                }
            }
        #endif

        func setPreference(_ enabled: Bool) throws {
            try Trace.spanSync("JITController.setPreference", layer: "jit", inputs: [
                TraceAttribute("enabled", .bool(enabled)),
            ]) {
                try store.update(enabled, for: Self.preferenceKey)
                preferenceFailure = nil
                isEnabled = enabled
                LinuxRuntime.isJITEnabled = enabled
                if !enabled {
                    lastFailure = nil
                    operation?.cancel()
                }
                #if os(iOS)
                    updateExtensionHandlers()
                #endif
            }
        }

        #if os(iOS)
            private func setSwipDebugAuthorized(_ authorized: Bool) {
                guard usesMacOS else { return }
                isSwipDebugAuthorized = authorized
                if !authorized {
                    debugServerConnection?.cancel()
                    debugServer = nil
                }
                updateExtensionHandlers()
            }

            private func updateExtensionHandlers() {
                guard isSwipDebugAuthorized else {
                    ExtensionJIT.shared.setPagePreparationHandler(nil)
                    ExtensionJIT.shared.setHandler(nil)
                    return
                }
                ExtensionJIT.shared.setPagePreparationHandler { [weak self] process, ranges in
                    guard let self else { throw CancellationError() }
                    do {
                        try await self.withDebugServer { try await $0.preparePages(in: process, ranges: ranges) }
                    } catch {
                        try Task.checkCancellation()
                        if !Self.isCancellation(error) {
                            Self.logger.error("DebugServer.preparePages pid=\(process): \(error.diagnosticMessage, privacy: .public)")
                        }
                        throw error
                    }
                }
                guard isEnabled, ContainerPlatform.macOS.supportsJIT else {
                    ExtensionJIT.shared.setHandler(nil)
                    return
                }
                ExtensionJIT.shared.setHandler { [weak self] process, reason in
                    guard let self else { throw CancellationError() }
                    if reason == .ahead {
                        return try await self.openedDebugServer().attachJIT(to: process)
                    }
                    do {
                        return try await self.withDebugServer { try await $0.attachJIT(to: process) }
                    } catch {
                        try Task.checkCancellation()
                        await self.recordAutomaticFailure(error)
                        throw error
                    }
                }
            }

            private func withDebugServer<T: Sendable>(_ body: @Sendable (DebugServer) async throws -> T) async throws -> T {
                let server = try await connectedDebugServer()
                do {
                    return try await body(server)
                } catch where server.isClosed {
                    // It closes after a while without sessions, or with the network.
                    try Task.checkCancellation()
                    return try await body(connectedDebugServer())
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
                guard isSwipDebugAuthorized else { throw CancellationError() }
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
                    setSwipDebugAuthorized(false)
                    throw error
                }
            }
        #endif

        private func recordAutomaticFailure(_ error: any Error) {
            guard isEnabled, !Self.isCancellation(error) else { return }
            Self.logger.error("automatic JIT enable failed: \(error.diagnosticMessage, privacy: .public)")
            lastFailure = error
        }

        private nonisolated static func isCancellation(_ error: any Error) -> Bool {
            if error is CancellationError { return true }
            #if os(iOS)
                if case SwipDebugError.canceled = error { return true }
            #endif
            return false
        }

        private func prepareAutomatically(for platform: ContainerPlatform) async {
            do {
                try await prepare(for: platform, requestingAuthorization: false)
            } catch {
                recordAutomaticFailure(error)
            }
        }

        private func prepare(for platform: ContainerPlatform, requestingAuthorization: Bool) async throws {
            let previous = operation
            let operation = Task {
                _ = await previous?.result
                #if os(iOS)
                    await firstFrames.value
                #endif
                try Task.checkCancellation()
                guard isEnabled else { throw CancellationError() }
                if platform == .linux, usesLinux {
                    guard !isPrepared else { return }
                    #if os(iOS)
                        try await LinuxRuntime.prepareJIT { memory in
                            guard !Self.isDebugged else { return }
                            do {
                                try await Self.enableJIT(in: memory)
                            } catch SwipDebugError.notAuthorized where requestingAuthorization {
                                try await self.requestAuthorization()
                                try await Self.enableJIT(in: memory)
                            }
                        }
                    #else
                        try await LinuxRuntime.prepareJIT { _ in }
                    #endif
                    isPrepared = true
                    return
                }
                #if os(iOS)
                    if platform.supportsSwipDebug, platform == .macOS || !Self.isDebugged {
                        if requestingAuthorization {
                            try await requestAuthorization()
                        }
                        if platform == .macOS, usesMacOS {
                            Task {
                                do {
                                    _ = try await connectedDebugServer()
                                } catch {
                                    recordAutomaticFailure(error)
                                }
                            }
                        }
                    }
                #endif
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

        #if os(iOS)
            private func requestAuthorization() async throws {
                do {
                    try await SwipDebug.requestAuthorization(purpose: Self.purpose)
                    setSwipDebugAuthorized(true)
                } catch {
                    if !Task.isCancelled, !Self.isCancellation(error) {
                        setSwipDebugAuthorized(false)
                    }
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
                if #available(iOS 26, *) {
                    return false
                }
                return isTraced || isCodeSigningDebugged || isJailbreakDebugged
            }

            /// Dopamine's systemhook exports jbclient_platform_set_process_debugged(uint64_t pid, bool fullyDebugged), and on arm64 its csops hook hides the resulting CS_DEBUGGED.
            private nonisolated static let isJailbreakDebugged: Bool = {
                guard UnsandboxedPlatform.isActive,
                      let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "jbclient_platform_set_process_debugged")
                else { return false }
                typealias SetProcessDebugged = @convention(c) (UInt64, Bool) -> Int32
                let status = unsafeBitCast(symbol, to: SetProcessDebugged.self)(UInt64(getpid()), true)
                if status != 0 {
                    logger.error("jbclient_platform_set_process_debugged returned \(status)")
                }
                return status == 0
            }()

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
                guard UnsandboxedPlatform.isActive, !isDebugged, let executable = CommandLine.unsafeArgv[0] else {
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
        #endif
    }

    #if os(iOS)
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
#endif
