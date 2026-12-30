import Perception
import SwiftUI
import SwiptermKit

struct NetworkPanel: View {
    let monitor: NetworkMonitor

    @Environment(\.appServices) private var services
    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            let groups = Self.groups(monitor.ports)
            NavigationStackCompat {
                Group {
                    if groups.isEmpty {
                        ContentUnavailableViewCompat(title: "No programs are listening on ports", systemImage: "network")
                    } else {
                        List(groups) { group in
                            Section {
                                ForEach(group.ports, id: \.port.id) { entry in
                                    PortRow(
                                        port: entry.port,
                                        addresses: entry.addresses,
                                        isForwarded: Binding {
                                            entry.port.isForwarded && entry.port.failure == nil
                                        } set: { enabled in
                                            if !enabled {
                                                unforward(entry.port.id)
                                            } else if entry.port.id.conflictsWithSystem {
                                                alert = AlertState(
                                                    title: String(localized: "May Conflict with iOS"),
                                                    message: String(localized: "iOS also uses this port. Forwarding it may cause system features to malfunction."),
                                                    actions: [
                                                        AlertState.Action(label: String(localized: "Forward Anyway"), role: nil) { forward(entry.port.id) },
                                                        AlertState.Action(label: String(localized: "Cancel"), role: .cancel) {},
                                                    ]
                                                )
                                            } else {
                                                forward(entry.port.id)
                                            }
                                        }
                                    )
                                }
                            } header: {
                                if let name = group.name {
                                    Text(verbatim: name)
                                } else {
                                    Text("Unknown")
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                }
                .navigationTitle("Network")
                .navigationBarTitleDisplayMode(.inline)
            }
            .alert($alert)
            .onChangeCompat(of: monitor.hasNewPorts && alert == nil, initial: true) { hasNewPorts in
                if hasNewPorts { showFailures(monitor.markSeen()) }
            }
        }
    }

    private func forward(_ port: ContainerPort) {
        Task {
            do {
                _ = try await services.perform(
                    PortForwardOperation.self,
                    input: .init(ports: [port])
                )
            } catch {
                let classified = OperationError.classify(error)
                if classified.errorCode == OperationError.Code.busy.rawValue {
                    showFailures([(port, .addressInUse)])
                } else {
                    alert = AlertState(String(localized: "Couldn’t Forward Port"), errorMessage: classified.message)
                }
            }
        }
    }

    private func unforward(_ port: ContainerPort) {
        Task {
            do {
                _ = try await services.perform(
                    PortUnforwardOperation.self,
                    input: .init(ports: [port])
                )
            } catch {
                alert = AlertState(String(localized: "Couldn’t Stop Port Forwarding"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private func showFailures(_ failures: [NetworkMonitor.Failure]) {
        guard let first = failures.first else { return }
        if failures.count == 1, first.state == .addressInUse {
            alert = AlertState(
                title: String(localized: "Port in Use"),
                message: String(localized: "Another program on this device is using port \(Int(first.port.number))."),
                actions: [
                    AlertState.Action(label: String(localized: "Try Again"), role: nil) { forward(first.port) },
                    AlertState.Action(label: String(localized: "Cancel"), role: .cancel) {},
                ]
            )
            return
        }
        let messages = failures.map { port, state in
            let reason = if case let .failed(message) = state { message } else { String(localized: "Port in Use") }
            return "\(port.number)/\(port.transportProtocol.rawValue): \(reason)"
        }
        alert = AlertState(String(localized: "Couldn’t Forward Port"), errorMessage: messages.joined(separator: "\n"))
    }

    private static func groups(_ ports: [ContainerNetworkStatus.Port]) -> [PortGroup] {
        var groups: [String?: [PortGroup.Entry]] = [:]
        for port in ports {
            var addresses: [String?: [String]] = [:]
            for process in port.processes where addresses[process.name]?.contains(process.address) != true {
                addresses[process.name, default: []].append(process.address)
            }
            for (name, addresses) in addresses {
                groups[name, default: []].append(PortGroup.Entry(port: port, addresses: addresses))
            }
        }
        return groups
            .map { PortGroup(name: $0.key, ports: $0.value) }
            .sorted { lhs, rhs in
                switch (lhs.name, rhs.name) {
                case let (lhs?, rhs?): lhs.localizedStandardCompare(rhs) == .orderedAscending
                case (_?, nil): true
                default: false
                }
            }
    }
}

private struct PortGroup: Identifiable {
    struct Entry {
        let port: ContainerNetworkStatus.Port
        let addresses: [String]
    }

    let name: String?
    let ports: [Entry]

    var id: String? {
        name
    }
}

private struct PortRow: View {
    let port: ContainerNetworkStatus.Port
    let addresses: [String]
    @Binding var isForwarded: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(verbatim: String(port.id.number))
                        .font(.body.monospacedDigit())
                    Text(verbatim: port.id.transportProtocol == .tcp ? "TCP" : "UDP")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: addresses.joined(separator: ", "))
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Toggle(isOn: $isForwarded) {
                Text(verbatim: "\(port.id.number)")
            }
            .labelsHidden()
        }
    }
}

private extension ContainerPort {
    var conflictsWithSystem: Bool {
        switch (transportProtocol, number) {
        case (.udp, 67), (.udp, 68), (.udp, 546), (_, 53), (.udp, 500), (.udp, 4500): true
        default: false
        }
    }
}
