import Perception
import SwiftUI
import SwiptermKit

struct NetworkPanel: View {
    let monitor: NetworkMonitor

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
                                                monitor.setForwarding(entry.port.id, enabled: false)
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
            .frame(idealWidth: 320, idealHeight: 420)
            .alert($alert)
            .onAppear {
                monitor.markSeen()
            }
            .onDisappear {
                monitor.markSeen()
            }
        }
    }

    private func forward(_ port: ContainerPort) {
        switch monitor.setForwarding(port, enabled: true) {
        case .addressInUse:
            Task {
                alert = AlertState(
                    title: String(localized: "Port in Use"),
                    message: String(localized: "Another program on iPhone is using port \(Int(port.number))."),
                    actions: [
                        AlertState.Action(label: String(localized: "Try Again"), role: nil) { forward(port) },
                        AlertState.Action(label: String(localized: "Cancel"), role: .cancel) {},
                    ]
                )
            }
        case let .failed(message):
            Task {
                alert = AlertState(String(localized: "Couldn’t Forward Port"), errorMessage: message)
            }
        default:
            break
        }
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
