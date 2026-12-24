import Foundation
import Perception
import SwiptermKit

@Perceptible
final class NetworkMonitor {
    private(set) var ports: [ContainerNetworkStatus.Port] = [] {
        didSet {
            seenFailures.formIntersection(ports.filter { $0.failure != nil }.map(\.id))
            let recovered = ports.filter { $0.isForwarded && $0.failure == nil && seenPorts.contains($0.id) }.map(\.id)
            if !recovered.isEmpty {
                seenPorts.subtract(recovered)
                if let containerID {
                    store.clearSeen(recovered, in: containerID)
                }
            }
        }
    }

    private var seenPorts: Set<ContainerPort> = []
    private var seenFailures: Set<ContainerPort> = []

    @PerceptionIgnored private let store: PortForwardingStore
    @PerceptionIgnored private var network: ContainerNetwork?
    @PerceptionIgnored private var containerID: String?

    init(store: PortForwardingStore) {
        self.store = store
    }

    var hasNewPorts: Bool {
        ports.contains(where: isNew)
    }

    func isNew(_ port: ContainerNetworkStatus.Port) -> Bool {
        if port.failure != nil {
            return !seenFailures.contains(port.id) && !seenPorts.contains(port.id)
        }
        guard !port.isForwarded, !seenPorts.contains(port.id) else {
            return false
        }
        return port.processes.contains { $0.isSession || $0.isUnspecified }
    }

    func attach(_ network: ContainerNetwork?, containerID: String?) {
        guard network !== self.network else { return }
        self.network = network
        self.containerID = containerID
        seenPorts = containerID.map(store.seenPorts(in:)) ?? []
        seenFailures = []
        guard let network else {
            ports = []
            return
        }
        network.observe { [weak network] in
            Task { @MainActor in
                guard let network, network === self.network else { return }
                self.ports = network.status.ports
            }
        }
        ports = network.status.ports
    }

    @discardableResult
    func setForwarding(_ port: ContainerPort, enabled: Bool) -> ContainerNetworkStatus.Binding.State? {
        guard let network, let containerID else { return nil }
        network.setForwarding(port, enabled: enabled)
        ports = network.status.ports
        if enabled, let failure = ports.first(where: { $0.id == port })?.failure {
            network.setForwarding(port, enabled: false)
            ports = network.status.ports
            return failure
        }
        if enabled {
            seenPorts.remove(port)
        } else {
            seenPorts.insert(port)
        }
        store.setForwarding(enabled, for: port, in: containerID)
        return nil
    }

    func markSeen() {
        let unseen = ports.filter(isNew)
        guard !unseen.isEmpty else { return }
        let ids = unseen.map(\.id)
        seenFailures.formUnion(unseen.filter { $0.failure != nil }.map(\.id))
        seenPorts.formUnion(ids)
        if let containerID {
            store.markSeen(ids, in: containerID)
        }
    }

    func isAvailable(_ port: ContainerPort) -> Bool {
        ports.contains { $0.id == port && $0.bindings.contains { $0.state == .bound } } || Self.canBind(port)
    }

    private static func canBind(_ port: ContainerPort) -> Bool {
        let type = port.transportProtocol == .tcp ? SOCK_STREAM : SOCK_DGRAM
        return [AF_INET, AF_INET6].allSatisfy { family in
            let descriptor = socket(family, type, 0)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            if family == AF_INET {
                var address = sockaddr_in()
                address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
                address.sin_family = sa_family_t(AF_INET)
                address.sin_port = port.number.bigEndian
                return withUnsafePointer(to: &address) {
                    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
                } == 0
            }
            var only: Int32 = 1
            setsockopt(descriptor, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in6()
            address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            address.sin6_family = sa_family_t(AF_INET6)
            address.sin6_port = port.number.bigEndian
            return withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            } == 0
        }
    }
}

extension ContainerNetworkStatus.Port {
    var failure: ContainerNetworkStatus.Binding.State? {
        guard isForwarded else { return nil }
        return bindings.lazy.map(\.state).first { $0 != .bound && $0 != .pending }
    }
}

private extension ContainerNetworkStatus.Process {
    var isUnspecified: Bool {
        address == "0.0.0.0" || address == "::"
    }
}
