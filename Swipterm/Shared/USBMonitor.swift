import Foundation
import Perception
import SwiptermKit

@Perceptible
final class USBMonitor {
    struct Entry: Identifiable, Equatable {
        let device: USBDevice
        let isAttached: Bool
        let isExported: Bool
        let failure: String?

        var id: USBDevice.ID {
            device.id
        }
    }

    private struct Attachment {
        let device: USBDevice
        let token = UUID()
        var handle: (any GuestUSBDevice)?
    }

    private struct LocalRelease {
        let device: USBDevice
        let deadline: TimeInterval
        let settling: Bool
        let expiry: Task<Void, Never>
    }

    private(set) var servers: [USBStore.Server]
    private(set) var serverStatus: [String: USBServer] = [:]
    private(set) var isExportEnabled = false
    private(set) var deviceLoadFailure: (any Error)?
    private var devices: [USBDevice] = []
    private var attached: [USBDevice.ID: Attachment] = [:]
    private var releasing: [USBDevice.ID: LocalRelease] = [:]
    private var exported: Set<USBDeviceKey> = []
    private var failures: [USBDeviceKey: any Error] = [:]
    private var seenFailures: Set<USBDeviceKey> = []
    private var seenDevices: Set<USBDeviceKey> = []
    private var remembered: Set<USBDeviceKey> = []

    @PerceptionIgnored private let store: USBStore
    @PerceptionIgnored private let host = USBHost()
    @PerceptionIgnored private var runtime: (any ContainerRuntime)?
    @PerceptionIgnored private var containerID: String?
    @PerceptionIgnored private var operations: [USBDevice.ID: (token: UUID, task: Task<Void, any Error>)] = [:]
    @PerceptionIgnored private var releaseDeadlines: [USBDeviceKey: TimeInterval] = [:]
    #if DEBUG || SIDELOAD
        private(set) var exportPort: UInt16
        private(set) var helperFailure: (any Error)?
        private(set) var exportFailure: (any Error)?
        @PerceptionIgnored private let helper: USBHelper?
    #endif

    init(store: USBStore) throws {
        self.store = store
        servers = try store.servers
        let exported = try store.exportedDevices
        #if DEBUG || SIDELOAD
            exportPort = try store.exportPort
            let shouldExport = try store.isExportEnabled
            do {
                helper = try USBHelper()
            } catch {
                helper = nil
                helperFailure = error
                AlertState.report(String(localized: "Couldn’t Start USB Helper"), error: error)
            }
        #endif
        self.exported = exported
        for server in servers where server.isEnabled {
            host.addServer(server.address)
        }
        #if DEBUG || SIDELOAD
            if let helper {
                helper.onFailure = { [weak self] error in
                    guard let self else { return }
                    self.isExportEnabled = false
                    self.helperFailure = error
                    AlertState.report(String(localized: "USB Helper Stopped"), error: error)
                }
                host.setLocalSocket(USBHelper.socketPath)
                isExportEnabled = shouldExport
                do {
                    try syncExports()
                    exportFailure = nil
                } catch {
                    isExportEnabled = false
                    exportFailure = error
                    AlertState.report(String(localized: "Couldn’t Start USB/IP Server"), error: error)
                }
            }
        #endif
        host.observe { [weak self] in
            Task { @MainActor in
                self?.refresh()
            }
        }
        refresh()
    }

    var canExport: Bool {
        #if DEBUG || SIDELOAD
            helper != nil && helperFailure == nil
        #else
            false
        #endif
    }

    var discoveryFailure: USBError? {
        var messages: [String] = []
        #if DEBUG || SIDELOAD
            if let helperFailure { messages.append(helperFailure.diagnosticMessage) }
        #endif
        for server in servers where server.isEnabled {
            if let failure = serverStatus[server.address]?.failure {
                messages.append("\(server.address): \(failure)")
            }
        }
        return messages.isEmpty ? nil : .failed(messages.joined(separator: "\n"))
    }

    var entries: [Entry] {
        let listed = Set(devices.map(\.id))
        let unlisted = attached.values.map(\.device).filter { device in
            guard case let .server(address) = device.source, !listed.contains(device.id) else { return false }
            return serverStatus[address]?.isConnected == true
        }
        let reenumerating = releasing.values.map(\.device).filter { !listed.contains($0.id) }
        return (devices + reenumerating + unlisted).map { device in
            let key = USBDeviceKey(device)
            let isAttached = attached[device.id].map { USBDeviceKey($0.device) == key } ?? false
            return Entry(
                device: device,
                isAttached: isAttached,
                isExported: isExportEnabled && !isAttached && exported.contains(key),
                failure: failures[key].map(Self.describe)
            )
        }
    }

    var hasNewDevices: Bool {
        deviceLoadFailure == nil && entries.contains(where: isNew)
    }

    func attach(_ runtime: (any ContainerRuntime)?, containerID: String?) {
        guard runtime !== self.runtime else { return }
        self.runtime = runtime
        self.containerID = containerID
        for release in releasing.values {
            release.expiry.cancel()
        }
        releasing = [:]
        attached = [:]
        failures = [:]
        seenFailures = []
        remembered = []
        seenDevices = []
        deviceLoadFailure = nil
        guard runtime != nil else { return }
        do {
            try loadDevices()
        } catch {
            AppDatabase.report(error)
        }
    }

    func loadDevices() throws {
        guard let containerID else { return }
        do {
            (remembered, seenDevices) = try store.devices(in: containerID)
            deviceLoadFailure = nil
            attachRemembered()
        } catch {
            deviceLoadFailure = error
            throw error
        }
    }

    func attach(_ device: USBDevice) async throws {
        try await enqueue(device) {
            try await self.connect(device)
        }.value
    }

    @discardableResult
    func detach(_ device: USBDevice) -> Task<Void, any Error> {
        enqueue(device) {
            try await self.release(device)
            try self.forget(device)
        }
    }

    private func release(_ device: USBDevice) async throws {
        guard let current = attached[device.id] else { return }
        guard USBDeviceKey(current.device) == USBDeviceKey(device) else { throw LinuxError.ENODEV }
        let runtime = runtime
        if device.source == .local {
            trackRelease(current.device)
        }
        do {
            try await current.handle?.detach()
        } catch {
            releasing.removeValue(forKey: device.id)?.expiry.cancel()
            throw error
        }
        guard runtime === self.runtime else { throw LinuxError.ENODEV }
        if let remaining = attached[device.id], remaining.token != current.token {
            throw LinuxError.ENODEV
        }
        attached[device.id] = nil
    }

    /// IOUSBHost can publish a short-lived device between two removals when returning it to iOS.
    private func trackRelease(_ device: USBDevice, deadline: TimeInterval? = nil, settling: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime
        let deadline = deadline ?? now + 1.5
        let delay = max(0, deadline - now)
        releasing[device.id]?.expiry.cancel()
        let expiry = Task { [weak self] in
            try? await Task.sleep(seconds: settling ? min(0.35, delay) : delay)
            guard !Task.isCancelled else { return }
            self?.releasing[device.id] = nil
        }
        releasing[device.id] = LocalRelease(device: device, deadline: deadline, settling: settling, expiry: expiry)
    }

    func resolveServerAddress(_ raw: String) throws -> String {
        let normalized = try USBHost.normalizedAddress(raw)
        guard servers.contains(where: { $0.address == normalized }) else {
            throw OperationError(.notFound, "no such server: \(raw)")
        }
        return normalized
    }

    func addServer(_ address: String) async throws -> USBStore.Server {
        try await Trace.span("USBMonitor.addServer", layer: "usb", inputs: [
            TraceAttribute("address", .string(address)),
        ]) {
            let normalized = try USBHost.normalizedAddress(address)
            Trace.target("usb_server", id: normalized)
            if let existing = servers.first(where: { $0.address == normalized }) {
                Trace.decision("server_exists", outcome: "true")
                return existing
            }
            try await host.probe(normalized)
            if let existing = servers.first(where: { $0.address == normalized }) {
                return existing
            }
            let server = USBStore.Server(address: normalized, isEnabled: true)
            try store.saveServer(server)
            servers.append(server)
            host.addServer(normalized)
            refresh()
            return server
        }
    }

    func setServerEnabled(_ address: String, _ enabled: Bool) async throws {
        try await Trace.span("USBMonitor.setServerEnabled", layer: "usb", inputs: [
            TraceAttribute("address", .string(address)),
            TraceAttribute("enabled", .bool(enabled)),
        ]) {
            Trace.target("usb_server", id: address)
            guard let index = servers.firstIndex(where: { $0.address == address }) else {
                throw OperationError(.notFound, "no such server: \(address)")
            }
            guard servers[index].isEnabled != enabled else { return }
            let server = USBStore.Server(address: address, isEnabled: enabled)
            try store.saveServer(server)
            servers[index] = server
            if enabled {
                host.addServer(address)
                refresh()
            } else {
                try await disconnectServer(address)
            }
        }
    }

    func reconnectServer(_ address: String) async throws {
        try await Trace.span("USBMonitor.reconnectServer", layer: "usb", inputs: [
            TraceAttribute("address", .string(address)),
        ]) {
            Trace.target("usb_server", id: address)
            guard let index = servers.firstIndex(where: { $0.address == address }) else {
                throw OperationError(.notFound, "no such server: \(address)")
            }
            if !servers[index].isEnabled {
                try await setServerEnabled(address, true)
                return
            }
            try await host.probe(address)
            guard serverStatus[address] != nil else { return }
            host.reconnectServer(address)
            refresh()
        }
    }

    func removeServer(_ address: String) async throws {
        try await Trace.span("USBMonitor.removeServer", layer: "usb", inputs: [
            TraceAttribute("address", .string(address)),
        ]) {
            Trace.target("usb_server", id: address)
            try store.removeServer(address)
            servers.removeAll { $0.address == address }
            remembered = remembered.filter { $0.source != address }
            seenDevices = seenDevices.filter { $0.source != address }
            try await disconnectServer(address)
        }
    }

    private func disconnectServer(_ address: String) async throws {
        host.removeServer(address)
        let removed = attached.values.filter { $0.device.source == .server(address) }
        for attachment in removed {
            attached[attachment.device.id] = nil
        }
        refresh()
        var failures: [String] = []
        for attachment in removed {
            do {
                try await attachment.handle?.detach()
            } catch {
                failures.append("\(attachment.device.displayName): \(Self.describe(error))")
            }
        }
        if !failures.isEmpty { throw USBError.failed(failures.joined(separator: "\n")) }
    }

    #if DEBUG || SIDELOAD
        func setExportEnabled(_ isEnabled: Bool) throws {
            guard isEnabled != isExportEnabled else { return }
            try syncExports(enabled: isEnabled) {
                try store.setExportEnabled(isEnabled)
            }
            isExportEnabled = isEnabled
            exportFailure = nil
        }

        func setExportPort(_ port: UInt16) throws {
            guard port != exportPort else { return }
            try syncExports(port: port) {
                try store.setExportPort(port)
            }
            exportPort = port
            exportFailure = nil
        }

        func setExported(_ device: USBDevice, _ isExported: Bool) async throws {
            let key = USBDeviceKey(device)
            try await enqueue(device) {
                try self.requireExportServer()
                if isExported {
                    try await self.release(device)
                    try self.requireExportServer()
                }
                var selection = self.exported
                if isExported {
                    selection.insert(key)
                } else {
                    selection.remove(key)
                }
                try self.syncExports(selection) {
                    if isExported {
                        try self.forget(device, exportedDevices: selection)
                    } else {
                        try self.store.setExportedDevices(selection)
                    }
                }
                self.exported = selection
            }.value
        }

        private func requireExportServer() throws {
            if let helperFailure { throw helperFailure }
            guard isExportEnabled else { throw USBError.failed("USB/IP server is disabled") }
        }

        private func syncExports(
            _ selection: Set<USBDeviceKey>? = nil,
            port: UInt16? = nil,
            enabled: Bool? = nil,
            persist: () throws -> Void = {}
        ) throws {
            if let helperFailure { throw helperFailure }
            guard let helper else { throw USBError.failed("usb-helper is unavailable") }
            let shared = (selection ?? exported).subtracting(attached.values.map { USBDeviceKey($0.device) })
            let nextPort = port ?? exportPort
            let nextEnabled = enabled ?? isExportEnabled
            let previous = helper.tcpExport
            try helper.setTCPExport(nextEnabled ? USBHelper.TCPExport(port: nextPort, devices: shared) : nil)
            do {
                try persist()
            } catch let cause {
                do {
                    try helper.setTCPExport(previous)
                } catch {
                    throw USBError.failed("\(cause.diagnosticMessage)\nRestoring the USB/IP export configuration: \(error.diagnosticMessage)")
                }
                throw cause
            }
            let now = ProcessInfo.processInfo.systemUptime
            releaseDeadlines = releaseDeadlines.filter { $0.value > now }
            for device in devices where device.source == .local && device.isBusy {
                let key = USBDeviceKey(device)
                if exported.contains(key), !nextEnabled || nextPort != exportPort || !shared.contains(key) {
                    releaseDeadlines[key] = now + 5
                    trackRelease(device)
                }
            }
        }
    #endif

    func markDevicesSeen() -> [String] {
        var keys: [USBDeviceKey] = []
        var messages: [String] = []
        for entry in entries where isNew(entry) {
            let key = USBDeviceKey(entry.device)
            if let failure = entry.failure {
                seenFailures.insert(key)
                messages.append("\(entry.device.displayName): \(failure)")
            } else {
                keys.append(key)
            }
        }
        seenDevices.formUnion(keys)
        if let containerID, !keys.isEmpty {
            store.markSeen(keys, in: containerID)
        }
        return messages
    }

    private func isNew(_ entry: Entry) -> Bool {
        let key = USBDeviceKey(entry.device)
        if entry.failure != nil {
            return !seenFailures.contains(key)
        }
        return !entry.isAttached && !remembered.contains(key) && !seenDevices.contains(key)
    }

    private func refresh() {
        let status = host.status
        let busy = Set(devices.filter(\.isBusy).map(USBDeviceKey.init))
        devices = status.devices
        serverStatus = Dictionary(uniqueKeysWithValues: status.servers.map { ($0.address, $0) })
        let present = Set(devices.map(USBDeviceKey.init))
        for (id, release) in releasing {
            let key = USBDeviceKey(release.device)
            let current = devices.first { $0.id == id }
            if current.map(USBDeviceKey.init) != key, current != nil || present.contains(key) {
                releasing.removeValue(forKey: id)?.expiry.cancel()
                continue
            }
            let settling = current?.isBusy == false
            if settling != release.settling {
                trackRelease(release.device, deadline: release.deadline, settling: settling)
            }
        }
        let released = busy.intersection(devices.filter { !$0.isBusy }.map(USBDeviceKey.init))
        failures = failures.filter { key, error in
            if case USBError.deviceInUse = error, released.contains(key) {
                return false
            }
            return present.contains(key)
        }
        seenFailures.formIntersection(failures.keys)
        attachRemembered()
    }

    @discardableResult
    private func enqueue(_ device: USBDevice, operation: @escaping @MainActor () async throws -> Void) -> Task<Void, any Error> {
        let previous = operations[device.id]?.task
        let token = UUID()
        let runtime = runtime
        let task = Task {
            _ = await previous?.result
            defer {
                if operations[device.id]?.token == token {
                    operations[device.id] = nil
                    attachRemembered()
                }
            }
            guard runtime === self.runtime else { throw LinuxError.ENODEV }
            if let deviceLoadFailure { throw deviceLoadFailure }
            try await operation()
        }
        operations[device.id] = (token, task)
        return task
    }

    private func attachRemembered() {
        guard runtime != nil else { return }
        for device in devices where !device.isBusy && attached[device.id] == nil && operations[device.id] == nil {
            let key = USBDeviceKey(device)
            guard remembered.contains(key), !exported.contains(key), failures[key] == nil else { continue }
            enqueue(device) {
                guard self.remembered.contains(key), !self.exported.contains(key) else { return }
                try await self.connect(device, automatically: true)
            }
        }
    }

    private func connect(_ device: USBDevice, automatically: Bool = false) async throws {
        guard let runtime, let containerID else {
            throw ContainerError.noMachine
        }
        let key = USBDeviceKey(device)
        if let current = attached[device.id] {
            guard USBDeviceKey(current.device) == key else { throw LinuxError.ENODEV }
            return
        }
        let session = Attachment(device: device)
        let token = session.token
        attached[device.id] = session
        failures[key] = nil
        seenFailures.remove(key)
        let wasExported = exported.contains(key)
        #if DEBUG || SIDELOAD
            var restoreExport = false
        #endif
        do {
            #if DEBUG || SIDELOAD
                if wasExported {
                    try syncExports()
                    restoreExport = true
                }
            #endif
            let connection = try await open(device, token: token)
            let attachment = try await runtime.attach(connection) { [weak self] in
                Task { @MainActor in
                    guard let self, self.attached[device.id]?.token == token else { return }
                    self.attached[device.id] = nil
                    self.attachRemembered()
                }
            }
            guard attached[device.id]?.token == token else {
                try await attachment.detach()
                throw LinuxError.ENODEV
            }
            attached[device.id]?.handle = attachment
            if wasExported || !remembered.contains(key) {
                do {
                    try store.setAttached(
                        true, for: key, in: containerID,
                        exportedDevices: wasExported ? exported.subtracting([key]) : nil
                    )
                } catch let cause {
                    do {
                        try await release(device)
                    } catch {
                        throw USBError.failed("\(cause.diagnosticMessage)\nDetaching \(device.hardwareID): \(Self.describe(error))")
                    }
                    throw cause
                }
            }
        } catch let cause {
            if attached[device.id]?.token == token, attached[device.id]?.handle == nil {
                attached[device.id] = nil
            }
            if runtime === self.runtime, remembered.contains(key), devices.contains(where: { USBDeviceKey($0) == key }) {
                failures[key] = cause
                if !automatically {
                    seenFailures.insert(key)
                }
            }
            #if DEBUG || SIDELOAD
                if restoreExport {
                    do {
                        try syncExports()
                    } catch {
                        throw USBError.failed("\(Self.describe(cause))\nRestoring USB/IP export for \(device.hardwareID): \(error.diagnosticMessage)")
                    }
                }
            #endif
            throw cause
        }
        exported.remove(key)
        seenDevices.remove(key)
        remembered.insert(key)
    }

    private func open(_ device: USBDevice, token: UUID) async throws -> USBConnection {
        let key = USBDeviceKey(device)
        let now = ProcessInfo.processInfo.systemUptime
        var deadline = releaseDeadlines.removeValue(forKey: key) ?? 0
        var lastError: (any Error)?
        if device.source == .local, device.isBusy {
            deadline = now + 5
        }
        while attached[device.id]?.token == token {
            if let release = releasing[device.id] {
                guard USBDeviceKey(release.device) == key else { throw LinuxError.ENODEV }
                await release.expiry.value
                continue
            }
            let current = host.status.devices.first { $0.id == device.id }
            if let current {
                guard USBDeviceKey(current) == key else { throw LinuxError.ENODEV }
                if current.source == .local, current.isBusy {
                    lastError = USBError.deviceInUse
                    deadline = now + 5
                } else {
                    do {
                        return try await host.open(current)
                    } catch {
                        guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                        lastError = error
                    }
                }
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            try await Task.sleep(seconds: 0.1)
        }
        throw lastError ?? LinuxError.ENODEV
    }

    private func forget(_ device: USBDevice, exportedDevices: Set<USBDeviceKey>? = nil) throws {
        let key = USBDeviceKey(device)
        if let containerID {
            try store.setAttached(false, for: key, in: containerID, exportedDevices: exportedDevices)
        } else if let exportedDevices {
            try store.setExportedDevices(exportedDevices)
        }
        failures[key] = nil
        remembered.remove(key)
        seenDevices.insert(key)
    }
}

extension USBMonitor {
    nonisolated static func describe(_ error: any Error) -> String {
        guard case let USBError.missingDrivers(drivers) = error else {
            return error.diagnosticMessage
        }
        let list = ListFormatter.localizedString(byJoining: drivers)
        return drivers.count == 1
            ? String(localized: "This kernel is missing the \(list) driver.")
            : String(localized: "This kernel is missing the \(list) drivers.")
    }
}

extension USBDevice {
    nonisolated var hardwareID: String {
        String(format: "%04x:%04x", vendorID, productID)
    }

    nonisolated var displayName: String {
        name ?? hardwareID
    }
}

nonisolated extension USBError: OperationFailure {
    var errorCode: String {
        switch self {
        case .deviceInUse: OperationError.Code.busy.rawValue
        case .missingDrivers: "usb_missing_drivers"
        default: "usb_error"
        }
    }

    var errorDescription: String? {
        USBMonitor.describe(self)
    }
}
