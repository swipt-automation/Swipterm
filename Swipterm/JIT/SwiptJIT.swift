#if DEBUG || SIDELOAD
    import Darwin
    import Foundation
    import Network
    import Perception
    import QuartzCore
    import SwiptermKit

    @Perceptible
    final class SwiptJIT {
        enum Status: Equatable {
            case searching
            case notFound
            case connecting
            case unauthenticated
            case connected
            case enabling
            case unreachable
        }

        private enum Key {
            static let isEnabled = "jitEnabled"
            static let token = "swiptToken"
        }

        private static let serviceType = "_swipt._tcp"
        private static let csOpsStatus: UInt32 = 0
        private static let csDebugged: UInt32 = 0x1000_0000
        private static let framesBeforeHandshake = 2
        private static let framesTimeout: TimeInterval = 0.5

        private(set) var isPrepared = LinuxRuntime.isJITPrepared
        private(set) var isEnabled: Bool
        private(set) var token: String
        private(set) var status = Status.searching
        private(set) var requiresToken = false
        private(set) var errorMessage: String?
        private(set) var hidesSettings = false
        private var skipsSwipt = false

        var isActive: Bool {
            isPrepared && isEnabled
        }

        var isConnected: Bool {
            status == .connected || status == .enabling
        }

        @PerceptionIgnored private let store: PreferenceStore
        @PerceptionIgnored private var browser: NWBrowser?
        @PerceptionIgnored private var candidates: [NWBrowser.Result] = []
        @PerceptionIgnored private var server: URL?
        @PerceptionIgnored private var serverName: String?
        @PerceptionIgnored private var pendingReconnect = false
        @PerceptionIgnored private var pendingUserInitiated = false
        @PerceptionIgnored private var connection: Task<Void, Never>?
        @PerceptionIgnored private var enableTask: Task<Void, Never>?
        @PerceptionIgnored private var generation: UInt64 = 0

        init(store: PreferenceStore) {
            self.store = store
            let enabled = store.value(Bool.self, for: Key.isEnabled) ?? true
            isEnabled = enabled
            token = store.value(String.self, for: Key.token) ?? ""
            LinuxRuntime.isJITEnabled = enabled
        }

        func dismissError() {
            errorMessage = nil
        }

        func setEnabled(_ enabled: Bool) {
            isEnabled = enabled
            store.set(enabled, for: Key.isEnabled)
            LinuxRuntime.isJITEnabled = enabled
            if enabled {
                scheduleEnable()
            }
        }

        func updateToken(_ newToken: String) {
            token = newToken
            store.set(newToken, for: Key.token)
            connect(userInitiated: true)
        }

        func refresh() {
            guard !isPrepared, enableTask == nil else { return }
            let isTraced = Self.isTraced
            if #available(iOS 26, *) {
                skipsSwipt = isTraced
            } else {
                skipsSwipt = isTraced || Self.isCodeSigningDebugged
            }
            guard skipsSwipt else {
                startBrowser()
                return
            }
            stopBrowser()
            #if DEBUG && !targetEnvironment(simulator)
                if isTraced {
                    return
                }
            #endif
            scheduleEnable()
        }

        private static var isTraced: Bool {
            var name = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
            var info = kinfo_proc()
            var size = MemoryLayout<kinfo_proc>.size
            return sysctl(&name, UInt32(name.count), &info, &size, nil, 0) == 0 && info.kp_proc.p_flag & P_TRACED != 0
        }

        private static var isCodeSigningDebugged: Bool {
            typealias CSOps = @convention(c) (pid_t, UInt32, UnsafeMutableRawPointer, Int) -> Int32
            let csops = unsafeBitCast(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "csops"), to: CSOps.self)
            var flags: UInt32 = 0
            return csops(getpid(), csOpsStatus, &flags, MemoryLayout<UInt32>.size) == 0 && flags & csDebugged != 0
        }

        private func startBrowser() {
            guard browser == nil else { return }
            let browser = NWBrowser(for: .bonjourWithTXTRecord(type: Self.serviceType, domain: nil), using: .tcp)
            browser.stateUpdateHandler = { [weak browser] state in
                MainActor.assumeIsolated {
                    if let browser, self.browser === browser {
                        self.browserChanged(state)
                    }
                }
            }
            browser.browseResultsChangedHandler = { [weak browser] results, _ in
                MainActor.assumeIsolated {
                    if let browser, self.browser === browser {
                        self.resultsChanged(results)
                    }
                }
            }
            status = .searching
            browser.start(queue: .main)
            self.browser = browser
        }

        private func stopBrowser() {
            browser?.cancel()
            browser = nil
            generation &+= 1
            connection?.cancel()
            candidates = []
            server = nil
            serverName = nil
            requiresToken = false
            status = .unreachable
        }

        private func browserChanged(_ state: NWBrowser.State) {
            switch state {
            case .failed:
                browser?.cancel()
                browser = nil
                fallthrough
            case .waiting:
                generation &+= 1
                candidates = []
                server = nil
                serverName = nil
                connection?.cancel()
                status = .unreachable
            case .ready:
                if let browser, !browser.browseResults.isEmpty {
                    resultsChanged(browser.browseResults)
                } else if status == .searching || status == .unreachable {
                    status = .notFound
                }
            default:
                break
            }
        }

        private func resultsChanged(_ results: Set<NWBrowser.Result>) {
            let sorted = results
                .filter { Self.txtRecord($0)["udid"] == nil }
                .sorted { Self.name($0) < Self.name($1) }
            guard sorted != candidates else { return }
            candidates = sorted
            if status == .connected, candidatesContainServer {
                return
            }
            connect(userInitiated: false)
        }

        private var candidatesContainServer: Bool {
            candidates.contains { Self.name($0) == serverName && Self.requiresToken($0) == requiresToken }
        }

        private static func name(_ result: NWBrowser.Result) -> String {
            guard case let .service(name, _, _, _) = result.endpoint else { preconditionFailure() }
            return name
        }

        private static func txtRecord(_ result: NWBrowser.Result) -> NWTXTRecord {
            guard case let .bonjour(record) = result.metadata else { return NWTXTRecord() }
            return record
        }

        private static func requiresToken(_ result: NWBrowser.Result) -> Bool {
            txtRecord(result)["auth"] == "1"
        }

        private func connect(userInitiated: Bool) {
            guard enableTask == nil else {
                pendingReconnect = true
                if userInitiated {
                    pendingUserInitiated = true
                }
                return
            }
            pendingReconnect = false
            pendingUserInitiated = false
            generation &+= 1
            let generation = self.generation
            connection?.cancel()
            server = nil
            serverName = nil
            if userInitiated {
                errorMessage = nil
            }
            guard !candidates.isEmpty else {
                requiresToken = false
                status = .notFound
                return
            }
            let snapshot = candidates
            let currentToken = token
            status = .connecting
            connection = Task {
                var lastFailure: String?

                for candidate in snapshot {
                    if Task.isCancelled || self.generation != generation {
                        return
                    }
                    let candidateRequiresToken = Self.requiresToken(candidate)

                    do {
                        let resolved = try await Self.resolve(candidate.endpoint)
                        if Task.isCancelled || self.generation != generation {
                            return
                        }
                        guard try Self.localIPv4Addresses().contains(resolved.host) else { continue }
                        let url = URL(string: "http://127.0.0.1:\(resolved.port)")!
                        try await SwiptClient(server: url, token: candidateRequiresToken ? currentToken : nil).checkConnection()
                        if Task.isCancelled || self.generation != generation {
                            return
                        }
                        server = url
                        serverName = Self.name(candidate)
                        requiresToken = candidateRequiresToken
                        status = .connected
                        scheduleEnable()
                        return
                    } catch is CancellationError {
                        return
                    } catch let error as SwiptClient.StatusError where error.code == SwiptClient.StatusError.unauthenticated {
                        guard !Task.isCancelled, self.generation == generation else { return }
                        requiresToken = true
                        status = .unauthenticated
                        if userInitiated, !currentToken.isEmpty {
                            let detail = error.localizedDescription
                            errorMessage = detail.isEmpty ? String(localized: "Incorrect Token") : detail
                        }
                        return
                    } catch {
                        lastFailure = Self.describe(error)
                    }
                }

                guard self.generation == generation else { return }
                requiresToken = false
                if let lastFailure {
                    status = .unreachable
                    if userInitiated {
                        errorMessage = lastFailure
                    }
                } else {
                    status = .notFound
                }
            }
        }

        private func scheduleEnable() {
            guard !isPrepared, enableTask == nil, skipsSwipt || isEnabled && status == .connected else { return }
            let client = skipsSwipt ? nil : SwiptClient(server: server!, token: requiresToken ? token : nil)
            errorMessage = nil
            status = .enabling
            hidesSettings = skipsSwipt && isEnabled
            enableTask = Task {
                var failure: (any Error)?
                do {
                    await Self.waitForFrames()
                    if isEnabled || client == nil {
                        try await client?.enableJIT(bundleID: Bundle.main.bundleIdentifier!, pid: UInt64(getpid()))
                        try await Self.prepareMemory()
                    }
                } catch {
                    failure = error
                }
                isPrepared = LinuxRuntime.isJITPrepared
                enableTask = nil
                if let failure {
                    errorMessage = Self.describe(failure)
                }
                if client == nil {
                    status = .unreachable
                    hidesSettings = isActive
                } else if pendingReconnect {
                    connect(userInitiated: pendingUserInitiated)
                } else if status == .enabling, candidatesContainServer {
                    status = .connected
                } else if status == .enabling || !candidates.isEmpty {
                    connect(userInitiated: false)
                }
            }
        }

        private static func waitForFrames() async {
            await withCheckedContinuation { continuation in
                let counter = FrameCounter(remaining: framesBeforeHandshake, continuation: continuation)
                let link = CADisplayLink(target: counter, selector: #selector(FrameCounter.step))
                link.add(to: .main, forMode: .common)
                Task {
                    try? await Task.sleep(seconds: framesTimeout)
                    counter.finish(link)
                }
            }
        }

        private static func describe(_ error: any Error) -> String {
            let message = error.localizedDescription.trimmingCharacters(in: .whitespacesAndNewlines)
            if !message.isEmpty {
                return message
            }
            let bridged = error as NSError
            return "\(bridged.domain) (\(bridged.code))"
        }

        private nonisolated static let prepareQueue = DispatchQueue(label: "io.nekohasekai.swipterm.jit-prepare")

        private static func prepareMemory() async throws {
            try await withCheckedThrowingContinuation { continuation in
                prepareQueue.async {
                    continuation.resume(with: Result { try LinuxRuntime.prepareJIT() })
                }
            }
        }

        private static func localIPv4Addresses() throws -> Set<String> {
            var addresses: Set = ["127.0.0.1"]
            var first: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&first) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno)!)
            }
            let head = first!
            defer { freeifaddrs(head) }
            var pointer: UnsafeMutablePointer<ifaddrs>? = head
            while let current = pointer {
                if let sa = current.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
                    var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                    var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                    addresses.insert(String(cString: inet_ntop(AF_INET, &sin.sin_addr, &buffer, socklen_t(INET_ADDRSTRLEN))!))
                }
                pointer = current.pointee.ifa_next
            }
            return addresses
        }

        private static func resolve(_ endpoint: NWEndpoint) async throws -> (host: String, port: UInt16) {
            let parameters = NWParameters.tcp
            (parameters.defaultProtocolStack.internetProtocol as! NWProtocolIP.Options).version = .v4
            let connection = NWConnection(to: endpoint, using: parameters)
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    if Task.isCancelled {
                        connection.cancel()
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    connection.stateUpdateHandler = { state in
                        guard connection.stateUpdateHandler != nil else { return }
                        let result: Result<(host: String, port: UInt16), any Error>
                        switch state {
                        case .ready:
                            guard case let .hostPort(.ipv4(address), port) = connection.currentPath?.remoteEndpoint else {
                                result = .failure(URLError(.cannotFindHost))
                                break
                            }
                            let host = address.rawValue.map(String.init).joined(separator: ".")
                            result = .success((host, port.rawValue))
                        case let .failed(error), let .waiting(error):
                            result = .failure(error)
                        case .cancelled:
                            result = .failure(CancellationError())
                        default:
                            return
                        }
                        connection.stateUpdateHandler = nil
                        connection.cancel()
                        continuation.resume(with: result)
                    }
                    connection.start(queue: .main)
                }
            } onCancel: {
                connection.cancel()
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
