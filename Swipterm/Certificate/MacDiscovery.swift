#if DEBUG || SIDELOAD
    import dnssd
    import Foundation
    import Network
    import os
    import Perception

    @Perceptible
    final class MacDiscovery {
        private nonisolated static let logger = Logger(
            subsystem: Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm",
            category: "mac-discovery"
        )

        enum State: Equatable {
            case idle
            case browsing
            case permissionDenied
            case failed(String)
        }

        nonisolated struct Computer: Identifiable, Hashable, Codable, Sendable {
            let name: String
            var host: String?
            var port: Int?
            var model: String?

            var id: String { name }

            var displayAddress: String? {
                guard let host, let port else { return nil }
                return port == 22 ? host : "\(host):\(port)"
            }

            var systemImage: String {
                Self.systemImage(for: model ?? "")
            }

            var isNonMacAppleDevice: Bool {
                guard let model else { return false }
                for prefix in ["iPhone", "iPad", "Watch", "AppleTV", "AudioAccessory", "RealityDevice"] {
                    if model.hasPrefix(prefix) { return true }
                }
                return false
            }

            private static let appleSiliconSymbols: [String: String] = {
                var table: [String: String] = [:]
                func add(_ symbol: String, _ identifiers: String...) {
                    for identifier in identifiers { table[identifier] = symbol }
                }
                let studio = if #available(iOS 16, *) { "macstudio" } else { "macmini" }
                add(studio, "13,1", "13,2", "14,13", "14,14", "15,14", "16,9")
                add("macmini", "14,3", "14,12", "16,10", "16,11")
                add("macpro.gen3", "14,8")
                add(
                    "laptopcomputer",
                    "14,2", "14,5", "14,6", "14,7", "14,9", "14,10", "14,15",
                    "15,3", "15,6", "15,7", "15,8", "15,9", "15,10", "15,11", "15,12", "15,13",
                    "16,1", "16,5", "16,6", "16,7", "16,8", "16,12", "16,13", "17,2"
                )
                return table
            }()

            private static func systemImage(for model: String) -> String {
                let model = model.trimmingCharacters(in: .whitespaces)
                if model.hasPrefix("MacBook") { return "laptopcomputer" }
                if model.hasPrefix("Macmini") { return "macmini" }
                if model.hasPrefix("MacPro") {
                    let major = Int(model.dropFirst("MacPro".count).prefix { $0.isNumber }) ?? 0
                    return major >= 7 ? "macpro.gen3" : major == 6 ? "macpro.gen2" : "macpro.gen1"
                }
                if model.hasPrefix("Mac"), model.dropFirst(3).first?.isNumber == true {
                    return appleSiliconSymbols[String(model.dropFirst(3))] ?? "desktopcomputer"
                }
                return "desktopcomputer"
            }
        }

        private static let serviceType = "_ssh._tcp"
        // NWBrowser can reach .ready before delivering any results callback (observed on macOS 27.0.1 26A434).
        private static let searchPresentationDelay: TimeInterval = 2
        private static let restartDelay: TimeInterval = 1

        private(set) var computers: [Computer] = []
        private(set) var state: State = .idle
        private(set) var hasSearched = false

        @PerceptionIgnored private var browser: NWBrowser?
        @PerceptionIgnored private var resolvers: [String: ServiceResolver] = [:]
        @PerceptionIgnored private var restart: Task<Void, Never>?
        @PerceptionIgnored private var search: Task<Void, Never>?
        @PerceptionIgnored private var isReady = false

        isolated deinit {
            restart?.cancel()
            search?.cancel()
            browser?.cancel()
            for resolver in resolvers.values {
                resolver.cancel()
            }
        }

        static func discover(timeout: TimeInterval = 2.5) async throws -> [Computer] {
            try await Trace.span("MacDiscovery.discover", layer: "network", inputs: [
                TraceAttribute("timeout_seconds", .double(timeout)),
            ]) {
                let discovery = MacDiscovery()
                discovery.start()
                defer { discovery.stop() }
                let deadline = ProcessInfo.processInfo.systemUptime + max(0.5, timeout)
                while ProcessInfo.processInfo.systemUptime < deadline {
                    try Task.checkCancellation()
                    switch discovery.state {
                    case .permissionDenied:
                        throw DarwinError(.localNetworkDenied, "local network access is denied")
                    case let .failed(message):
                        throw OperationError(.networkError, message)
                    case .idle, .browsing:
                        break
                    }
                    try await Task.sleep(seconds: 0.15)
                }
                return discovery.computers.filter { $0.displayAddress != nil }
            }
        }

        func start() {
            guard browser == nil else { return }
            browse()
        }

        func stop() {
            restart?.cancel()
            restart = nil
            cancelBrowsing()
            state = .idle
        }

        private func browse() {
            isReady = false
            let parameters = NWParameters.tcp
            parameters.includePeerToPeer = true
            let browser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."), using: parameters)
            browser.stateUpdateHandler = { [weak self, weak browser] newState in
                Task { @MainActor in
                    guard let self, let browser, self.browser === browser else { return }
                    self.handle(newState)
                }
            }
            browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
                let names = results.compactMap { result -> String? in
                    guard case let .service(name, _, _, _) = result.endpoint,
                          !result.interfaces.contains(where: { $0.type == .loopback })
                    else { return nil }
                    return name
                }
                Task { @MainActor in
                    guard let self, let browser, self.browser === browser else { return }
                    self.update(Set(names))
                }
            }
            self.browser = browser
            state = .browsing
            browser.start(queue: .main)
        }

        private func cancelBrowsing() {
            search?.cancel()
            search = nil
            hasSearched = false
            computers.removeAll()
            browser?.cancel()
            browser = nil
            for resolver in resolvers.values {
                resolver.cancel()
            }
            resolvers.removeAll()
        }

        private func restartBrowsing() {
            restart?.cancel()
            restart = Task {
                try? await Task.sleep(seconds: Self.restartDelay)
                guard !Task.isCancelled else { return }
                cancelBrowsing()
                browse()
            }
        }

        private func handle(_ newState: NWBrowser.State) {
            switch newState {
            case let .failed(.dns(code))
                where isReady && (code == kDNSServiceErr_DefunctConnection || code == kDNSServiceErr_ServiceNotRunning):
                restartBrowsing()
            case let .failed(.dns(code)) where code == kDNSServiceErr_PolicyDenied,
                 let .waiting(.dns(code)) where code == kDNSServiceErr_PolicyDenied:
                state = .permissionDenied
            case let .failed(error), let .waiting(error):
                state = .failed("Bonjour discovery for \(Self.serviceType).local.: \(error.diagnosticMessage)")
            case .ready:
                isReady = true
                state = .browsing
                search?.cancel()
                hasSearched = false
                search = Task {
                    try? await Task.sleep(seconds: Self.searchPresentationDelay)
                    guard !Task.isCancelled else { return }
                    hasSearched = true
                }
            default:
                break
            }
        }

        private func update(_ names: Set<String>) {
            computers.removeAll { !names.contains($0.name) }
            for name in resolvers.keys where !names.contains(name) {
                resolvers.removeValue(forKey: name)?.cancel()
            }
            for name in names where resolvers[name] == nil {
                let resolver = ServiceResolver(name: name, type: Self.serviceType) { [weak self] host, port in
                    self?.update(name: name) { computer in
                        computer.host = host
                        computer.port = port
                    }
                } model: { [weak self] model in
                    self?.update(name: name) { computer in
                        computer.model = model
                    }
                } failed: { [weak self] code, operation in
                    guard let self else { return }
                    switch Int(code) {
                    case kDNSServiceErr_NoSuchName, kDNSServiceErr_NoSuchRecord:
                        computers.removeAll { $0.name == name }
                    case kDNSServiceErr_PolicyDenied, kDNSServiceErr_DefunctConnection, kDNSServiceErr_ServiceNotRunning:
                        handle(.failed(.dns(code)))
                    default:
                        let context = "\(operation) for \(name).\(Self.serviceType).local. (DNSServiceErrorType \(code))"
                        Self.logger.error("\(context, privacy: .public): \(NWError.dns(code).diagnosticMessage, privacy: .public)")
                        if computers.isEmpty {
                            state = .failed("\(context): \(NWError.dns(code).diagnosticMessage)")
                        }
                    }
                }
                resolvers[name] = resolver
                resolver.start()
            }
        }

        private func update(name: String, mutate: (inout Computer) -> Void) {
            let index = computers.firstIndex { $0.name == name }
            var computer = index.map { computers[$0] } ?? Computer(name: name)
            mutate(&computer)
            if computer.isNonMacAppleDevice {
                if let index { computers.remove(at: index) }
                return
            }
            if let index {
                computers[index] = computer
            } else {
                computers.append(computer)
                computers.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            }
        }
    }

    private final class ServiceResolver {
        private let name: String
        private let type: String
        private let resolved: (String, Int) -> Void
        private let modelChanged: (String) -> Void
        private let failed: (DNSServiceErrorType, String) -> Void
        private var reference: DNSServiceRef?
        private var modelReference: DNSServiceRef?

        init(
            name: String,
            type: String,
            resolved: @escaping (String, Int) -> Void,
            model: @escaping (String) -> Void,
            failed: @escaping (DNSServiceErrorType, String) -> Void
        ) {
            self.name = name
            self.type = type
            self.resolved = resolved
            modelChanged = model
            self.failed = failed
        }

        func start() {
            let context = Unmanaged.passUnretained(self).toOpaque()
            var serviceReference: DNSServiceRef?
            let code = DNSServiceResolve(
                &serviceReference, 0, 0, name, type, "local.",
                { _, _, _, errorCode, _, hostTarget, port, _, _, context in
                    guard let context else { return }
                    let resolver = Unmanaged<ServiceResolver>.fromOpaque(context).takeUnretainedValue()
                    MainActor.assumeIsolated {
                        guard errorCode == kDNSServiceErr_NoError else {
                            resolver.failed(errorCode, "DNSServiceResolve callback")
                            return
                        }
                        guard let hostTarget, port != 0 else { return }
                        var host = String(cString: hostTarget)
                        if host.hasSuffix(".") { host.removeLast() }
                        resolver.resolved(host, Int(UInt16(bigEndian: port)))
                    }
                },
                context
            )
            guard code == kDNSServiceErr_NoError, let serviceReference else {
                failed(code, code == kDNSServiceErr_NoError ? "DNSServiceResolve returned no service reference" : "DNSServiceResolve")
                return
            }
            let result = DNSServiceSetDispatchQueue(serviceReference, .main)
            guard result == kDNSServiceErr_NoError else {
                DNSServiceRefDeallocate(serviceReference)
                failed(result, "DNSServiceSetDispatchQueue")
                return
            }
            reference = serviceReference
            lookUpModel()
        }

        /// A Mac answers a named _device-info._tcp TXT query with its model while a service browse returns nothing
        /// (observed on macOS 27.0.1 26A434).
        private func lookUpModel() {
            var fullName = [CChar](repeating: 0, count: Int(kDNSServiceMaxDomainName))
            guard DNSServiceConstructFullName(&fullName, name, "_device-info._tcp", "local.") == kDNSServiceErr_NoError else {
                return
            }
            let context = Unmanaged.passUnretained(self).toOpaque()
            var serviceReference: DNSServiceRef?
            let code = DNSServiceQueryRecord(
                &serviceReference, 0, 0, fullName, UInt16(kDNSServiceType_TXT), UInt16(kDNSServiceClass_IN),
                { _, flags, _, errorCode, _, _, _, length, data, _, context in
                    guard let context else { return }
                    let resolver = Unmanaged<ServiceResolver>.fromOpaque(context).takeUnretainedValue()
                    guard errorCode == kDNSServiceErr_NoError else {
                        MainActor.assumeIsolated {
                            if let reference = resolver.modelReference {
                                DNSServiceRefDeallocate(reference)
                            }
                            resolver.modelReference = nil
                        }
                        return
                    }
                    guard flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let data else { return }
                    var valueLength: UInt8 = 0
                    guard let value = TXTRecordGetValuePtr(length, data, "model", &valueLength), valueLength > 0 else { return }
                    let model = String(decoding: UnsafeRawBufferPointer(start: value, count: Int(valueLength)), as: UTF8.self)
                    MainActor.assumeIsolated {
                        resolver.modelChanged(model)
                    }
                },
                context
            )
            guard code == kDNSServiceErr_NoError, let serviceReference else { return }
            guard DNSServiceSetDispatchQueue(serviceReference, .main) == kDNSServiceErr_NoError else {
                DNSServiceRefDeallocate(serviceReference)
                return
            }
            modelReference = serviceReference
        }

        func cancel() {
            if let reference {
                DNSServiceRefDeallocate(reference)
            }
            reference = nil
            if let modelReference {
                DNSServiceRefDeallocate(modelReference)
            }
            modelReference = nil
        }
    }
#endif
