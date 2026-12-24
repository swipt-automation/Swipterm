import Perception
import SwiftUI
import SwiptermKit
import UIKit

private enum USBRoute: Hashable {
    case servers
    case addServer
    case export
}

struct USBPanel: View {
    let monitor: USBMonitor

    @State private var path: [USBRoute] = []
    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            let entries = monitor.entries
            let local = entries.filter { $0.device.source == .local }
            NavigationStackCompat(path: $path) {
                Group {
                    if entries.isEmpty {
                        ContentUnavailableViewCompat(title: "No USB Devices", systemImage: "cable.connector")
                    } else {
                        List {
                            if !local.isEmpty {
                                Section {
                                    rows(local)
                                } header: {
                                    Text(verbatim: UIDevice.current.localizedModel)
                                        .textCase(nil)
                                }
                            }
                            ForEach(monitor.servers, id: \.address) { server in
                                let devices = entries.filter { $0.device.source == .server(server.address) }
                                if !devices.isEmpty {
                                    Section {
                                        rows(devices)
                                    } header: {
                                        Text(verbatim: server.displayAddress)
                                            .textCase(nil)
                                    }
                                }
                            }
                        }
                        .listStyle(.insetGrouped)
                    }
                }
                .navigationTitle(Text(verbatim: "USB"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Menu {
                            Button {
                                path.append(.servers)
                            } label: {
                                Label("Import from USB/IP Server", systemImage: "square.and.arrow.down")
                            }
                            if monitor.canExport {
                                Button {
                                    path.append(.export)
                                } label: {
                                    Label("Export as USB/IP Server", systemImage: "square.and.arrow.up")
                                }
                            }
                        } label: {
                            Label("More", systemImage: "ellipsis.circle")
                        }
                    }
                }
                .navigationDestinationCompat(for: USBRoute.self, path: $path) { route in
                    switch route {
                    case .servers:
                        USBServersView(monitor: monitor, path: $path)
                    case .addServer:
                        USBAddServerView(monitor: monitor)
                    case .export:
                        #if DEBUG || SIDELOAD
                            USBExportView(monitor: monitor)
                        #else
                            EmptyView()
                        #endif
                    }
                }
            }
            .frame(idealWidth: 320, idealHeight: 420)
            .alert($alert)
            .onAppear {
                let failures = monitor.takeUnseenFailures()
                monitor.markDevicesSeen()
                if !failures.isEmpty {
                    alert = AlertState(
                        String(localized: "Couldn’t Attach Device"),
                        errorMessage: failures.map { "\($0.device.displayName): \($0.failure!)" }.joined(separator: "\n")
                    )
                }
            }
            .onDisappear {
                monitor.markDevicesSeen()
            }
        }
    }

    private func rows(_ entries: [USBMonitor.Entry]) -> some View {
        ForEach(entries) { entry in
            USBDeviceRow(device: entry.device, isOn: Binding {
                entry.isAttached
            } set: { enabled in
                if !enabled {
                    let operation = monitor.detach(entry.device)
                    Task {
                        do {
                            try await operation.value
                        } catch {
                            alert = AlertState(entry.device.displayName, errorMessage: USBMonitor.describe(error))
                        }
                    }
                } else if entry.isExported, entry.device.isBusy {
                    alert = AlertState(
                        title: String(localized: "Device in Use"),
                        actions: [
                            AlertState.Action(label: String(localized: "Attach Anyway"), role: nil) { attach(entry.device) },
                            AlertState.Action(label: String(localized: "Cancel"), role: .cancel) {},
                        ]
                    )
                } else {
                    attach(entry.device)
                }
            })
        }
    }

    private func attach(_ device: USBDevice) {
        Task {
            do {
                try await monitor.attach(device)
            } catch USBError.localNetworkDenied {
                alert = .noLocalNetworkAccess
            } catch {
                alert = AlertState(String(localized: "Couldn’t Attach Device"), errorMessage: USBMonitor.describe(error))
            }
        }
    }
}

private struct USBDeviceRow: View {
    let device: USBDevice
    @Binding var isOn: Bool

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                if let name = device.name {
                    Text(verbatim: name)
                        .lineLimit(1)
                } else {
                    Text("Unknown")
                }
                Text(verbatim: device.hardwareID)
                    .font(.footnote.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle(isOn: $isOn) {
                Text(verbatim: device.displayName)
            }
            .labelsHidden()
        }
    }
}

private struct USBServersView: View {
    let monitor: USBMonitor
    @Binding var path: [USBRoute]

    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            let servers = monitor.servers
            Group {
                if servers.isEmpty {
                    ContentUnavailableViewCompat(title: "No Servers", systemImage: "server.rack")
                } else {
                    let status = monitor.serverStatus
                    let deviceCounts = Dictionary(grouping: monitor.entries, by: { $0.device.source }).mapValues(\.count)
                    List {
                        Section {
                            ForEach(servers, id: \.address) { server in
                                USBServerRow(
                                    server: server,
                                    status: status[server.address],
                                    deviceCount: deviceCounts[.server(server.address), default: 0],
                                    onToggle: { monitor.setServerEnabled(server.address, $0) },
                                    onFailure: { showFailure($0, of: server.address) }
                                )
                            }
                            .onDelete { offsets in
                                for address in offsets.map({ servers[$0].address }) {
                                    monitor.removeServer(address)
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Import from USB/IP Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        path.append(.addServer)
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                }
            }
            .alert($alert)
        }
    }

    private func showFailure(_ failure: String, of address: String) {
        alert = AlertState(
            String(localized: "Couldn’t Connect to Server"),
            errorMessage: failure,
            actions: [
                AlertState.Action(label: String(localized: "Try Again"), role: nil) { reconnect(address) },
            ]
        )
    }

    private func reconnect(_ address: String) {
        Task {
            do {
                try await monitor.reconnectServer(address)
            } catch USBError.localNetworkDenied {
                alert = .noLocalNetworkAccess
            } catch {
                showFailure(USBMonitor.describe(error), of: address)
            }
        }
    }
}

private extension USBStore.Server {
    var displayAddress: String {
        let suffix = ":\(USBHost.defaultPort)"
        return address.hasSuffix(suffix) ? String(address.dropLast(suffix.count)) : address
    }
}

private struct USBServerRow: View {
    let server: USBStore.Server
    let status: USBServer?
    let deviceCount: Int
    let onToggle: @MainActor (Bool) -> Void
    let onFailure: (String) -> Void

    var body: some View {
        HStack(spacing: 12) {
            if let failure = status?.failure {
                Button { onFailure(failure) } label: {
                    details
                }
                .buttonStyle(.plain)
            } else {
                details
            }
            Toggle(isOn: Binding(get: { server.isEnabled }, set: onToggle)) {
                Text(verbatim: server.displayAddress)
            }
            .labelsHidden()
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: server.displayAddress)
                .font(.body.monospaced())
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 4) {
                Text(connectionStatus)
                Text(verbatim: "·")
                Text(deviceCount == 1 ? "1 device" : "\(deviceCount) devices")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private var connectionStatus: LocalizedStringKey {
        if !server.isEnabled { return "Off" }
        if status?.failure != nil { return "Not Connected" }
        return status?.isConnected == true ? "Connected" : "Connecting…"
    }
}

private struct USBAddServerView: View {
    let monitor: USBMonitor

    @Environment(\.dismiss) private var dismiss
    @State private var address = ""
    @State private var isBusy = false
    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            Form {
                Section {
                    LabeledContentCompat("Address") {
                        TextField("Address", text: $address, prompt: Text(verbatim: ""))
                            .font(.body.monospaced())
                            .foregroundStyle(.primary)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }
                }
            }
            .scrollDismissesKeyboardInteractivelyCompat()
            .navigationTitle("Add Server")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        add()
                    }
                    .disabled(isBusy || address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .alert($alert)
        }
    }

    private func add() {
        isBusy = true
        Task {
            defer { isBusy = false }
            do {
                try await monitor.addServer(address)
                dismiss()
            } catch USBError.localNetworkDenied {
                alert = .noLocalNetworkAccess
            } catch {
                alert = AlertState(String(localized: "Couldn’t Add Server"), errorMessage: USBMonitor.describe(error))
            }
        }
    }
}

#if DEBUG || SIDELOAD
    private struct USBExportView: View {
        let monitor: USBMonitor

        @State private var localHostName = LocalHostName()
        @State private var alert: AlertState?

        var body: some View {
            WithPerceptionTracking {
                let local = monitor.entries.filter { $0.device.source == .local }
                Form {
                    Section {
                        Toggle("Enabled", isOn: Binding {
                            monitor.isExportEnabled
                        } set: { enabled in
                            do {
                                try monitor.setExportEnabled(enabled)
                            } catch {
                                alert = AlertState(
                                    enabled ? String(localized: "Couldn’t Start USB/IP Server") : String(localized: "Couldn’t Stop USB/IP Server"),
                                    errorMessage: error.localizedDescription
                                )
                            }
                        })
                    }
                    Section("Configuration") {
                        EditableValueRow(title: String(localized: "Port"), value: String(monitor.exportPort), keyboard: .numberPad) { text in
                            guard let port = UInt16(text), port != 0 else { return }
                            do {
                                try monitor.setExportPort(port)
                            } catch {
                                alert = AlertState(String(localized: "Couldn’t Start USB/IP Server"), errorMessage: error.localizedDescription)
                            }
                        }
                    }
                    USBExportUsage(hosts: localHostName.hosts, port: monitor.exportPort)
                    if monitor.isExportEnabled, !local.isEmpty {
                        Section("Devices") {
                            ForEach(local) { entry in
                                USBDeviceRow(device: entry.device, isOn: Binding {
                                    entry.isExported
                                } set: { enabled in
                                    Task {
                                        do {
                                            try await monitor.setExported(entry.device, enabled)
                                        } catch {
                                            alert = AlertState(String(localized: "Couldn’t Export Device"), errorMessage: USBMonitor.describe(error))
                                        }
                                    }
                                })
                            }
                        }
                    }
                }
                .navigationTitle("Export as USB/IP Server")
                .navigationBarTitleDisplayMode(.inline)
                .alert($alert)
                .onAppear { localHostName.start() }
                .onDisappear { localHostName.stop() }
            }
        }
    }

    private struct USBExportUsage: View {
        let hosts: [String]
        let port: UInt16

        @State private var host = ""

        var body: some View {
            if let first = hosts.first {
                let selected = hosts.contains(host) ? host : first
                Section("Usage") {
                    Picker("Host", selection: Binding(get: { selected }, set: { host = $0 })) {
                        ForEach(hosts, id: \.self) { host in
                            Text(verbatim: host).tag(host)
                        }
                    }
                    .pickerStyle(.menu)
                }
                Section("Address") {
                    let address = port == USBHost.defaultPort ? selected : "\(selected):\(port)"
                    USBAddressRow(address: address)
                        .id(address)
                }
            }
        }
    }

    private struct USBAddressRow: View {
        let address: String

        @State private var isCopied = false

        var body: some View {
            HStack(spacing: 8) {
                Text(verbatim: address)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button {
                    UIPasteboard.general.string = address
                    isCopied = true
                    Task {
                        try? await Task.sleep(seconds: 1.5)
                        isCopied = false
                    }
                } label: {
                    Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(Text("Copy"))
            }
        }
    }
#endif
