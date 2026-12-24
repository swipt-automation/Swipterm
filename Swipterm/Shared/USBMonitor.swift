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
        @PerceptionIgnored private let helper = USBHelper()
    #endif

    init(store: USBStore) {
        self.store = store
        servers = store.servers
        #if DEBUG || SIDELOAD
            exportPort = store.exportPort
        #endif
        exported = store.exportedDevices
        for server in servers where server.isEnabled {
            host.addServer(server.address)
        }
        #if DEBUG || SIDELOAD
            if helper != nil {
                host.setLocalSocket(USBHelper.socketPath)
                isExportEnabled = store.isExportEnabled
                do {
                    try syncExports()
                } catch {
                    isExportEnabled = false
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
            helper != nil
        #else
            false
        #endif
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
        entries.contains(where: isNew)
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
        remembered = containerID.map(store.attachedDevices(in:)) ?? []
        seenDevices = containerID.map(store.seenDevices(in:)) ?? []
        attachRemembered()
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
            self.forget(device)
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

    func addServer(_ address: String) async throws {
        let normalized = try USBHost.normalizedAddress(address)
        guard !servers.contains(where: { $0.address == normalized }) else { return }
        try await host.probe(normalized)
        guard !servers.contains(where: { $0.address == normalized }) else { return }
        let server = USBStore.Server(address: normalized, isEnabled: true)
        store.saveServer(server)
        servers.append(server)
        host.addServer(normalized)
        refresh()
    }

    func setServerEnabled(_ address: String, _ enabled: Bool) {
        guard let index = servers.firstIndex(where: { $0.address == address }), servers[index].isEnabled != enabled else { return }
        servers[index].isEnabled = enabled
        store.saveServer(servers[index])
        if enabled {
            host.addServer(address)
        } else {
            disconnectServer(address)
        }
        refresh()
    }

    func reconnectServer(_ address: String) async throws {
        try await host.probe(address)
        guard serverStatus[address] != nil else { return }
        host.reconnectServer(address)
        refresh()
    }

    func removeServer(_ address: String) {
        disconnectServer(address)
        servers.removeAll { $0.address == address }
        store.removeServer(address)
        remembered = remembered.filter { $0.source != address }
        seenDevices = seenDevices.filter { $0.source != address }
        refresh()
    }

    private func disconnectServer(_ address: String) {
        host.removeServer(address)
        for (id, attachment) in attached where attachment.device.source == .server(address) {
            attached[id] = nil
            if let handle = attachment.handle {
                Task { try? await handle.detach() }
            }
        }
    }

    #if DEBUG || SIDELOAD
        func setExportEnabled(_ isEnabled: Bool) throws {
            isExportEnabled = isEnabled
            do {
                try syncExports()
            } catch {
                isExportEnabled = !isEnabled
                throw error
            }
            store.isExportEnabled = isEnabled
        }

        func setExportPort(_ port: UInt16) throws {
            guard port != exportPort else { return }
            if isExportEnabled {
                try syncExports(port: port)
            }
            exportPort = port
            store.exportPort = port
        }

        func setExported(_ device: USBDevice, _ isExported: Bool) async throws {
            let key = USBDeviceKey(device)
            try await enqueue(device) {
                guard self.isExportEnabled else { throw LinuxError.ENODEV }
                if isExported {
                    try await self.release(device)
                    guard self.isExportEnabled else { throw LinuxError.ENODEV }
                }
                var selection = self.exported
                if isExported {
                    selection.insert(key)
                } else {
                    selection.remove(key)
                }
                try self.syncExports(selection)
                self.exported = selection
                self.store.exportedDevices = selection
                if isExported {
                    self.forget(device)
                }
            }.value
        }

        private func syncExports(_ selection: Set<USBDeviceKey>? = nil, port: UInt16? = nil) throws {
            let shared = (selection ?? exported).subtracting(attached.values.map { USBDeviceKey($0.device) })
            let nextPort = port ?? exportPort
            try helper!.setTCPExport(isExportEnabled ? USBHelper.TCPExport(port: nextPort, devices: shared) : nil)
            let now = ProcessInfo.processInfo.systemUptime
            releaseDeadlines = releaseDeadlines.filter { $0.value > now }
            for device in devices where device.source == .local && device.isBusy {
                let key = USBDeviceKey(device)
                if exported.contains(key), !isExportEnabled || nextPort != exportPort || !shared.contains(key) {
                    releaseDeadlines[key] = now + 5
                    trackRelease(device)
                }
            }
        }
    #endif

    func markDevicesSeen() {
        let keys = entries.filter { $0.failure == nil && isNew($0) }.map { USBDeviceKey($0.device) }
        guard !keys.isEmpty else { return }
        seenDevices.formUnion(keys)
        if let containerID {
            store.markSeen(keys, in: containerID)
        }
    }

    func takeUnseenFailures() -> [Entry] {
        let unseen = entries.filter { $0.failure != nil && !seenFailures.contains(USBDeviceKey($0.device)) }
        seenFailures.formUnion(unseen.map { USBDeviceKey($0.device) })
        return unseen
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
            throw LinuxError.ENODEV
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
        do {
            #if DEBUG || SIDELOAD
                if wasExported {
                    try syncExports()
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
                Task { try? await attachment.detach() }
                throw LinuxError.ENODEV
            }
            attached[device.id]?.handle = attachment
        } catch {
            if attached[device.id]?.token == token {
                attached[device.id] = nil
            }
            if runtime === self.runtime, remembered.contains(key), devices.contains(where: { USBDeviceKey($0) == key }) {
                failures[key] = error
                if !automatically {
                    seenFailures.insert(key)
                }
            }
            #if DEBUG || SIDELOAD
                if wasExported {
                    try syncExports()
                }
            #endif
            throw error
        }
        if wasExported {
            exported.remove(key)
            store.exportedDevices = exported
        }
        remembered.insert(key)
        seenDevices.remove(key)
        store.setAttached(true, for: key, in: containerID)
    }

    private func open(_ device: USBDevice, token: UUID) async throws -> USBConnection {
        let key = USBDeviceKey(device)
        let now = ProcessInfo.processInfo.systemUptime
        var deadline = releaseDeadlines.removeValue(forKey: key) ?? 0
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
                    deadline = now + 5
                } else {
                    do {
                        return try await host.open(current)
                    } catch {
                        guard ProcessInfo.processInfo.systemUptime < deadline else { throw error }
                    }
                }
            }
            guard ProcessInfo.processInfo.systemUptime < deadline else { break }
            try await Task.sleep(seconds: 0.1)
        }
        throw LinuxError.ENODEV
    }

    private func forget(_ device: USBDevice) {
        let key = USBDeviceKey(device)
        failures[key] = nil
        remembered.remove(key)
        seenDevices.insert(key)
        if let containerID {
            store.setAttached(false, for: key, in: containerID)
        }
    }
}

extension USBMonitor {
    nonisolated static func describe(_ error: any Error) -> String {
        guard case let USBError.missingDrivers(drivers) = error else {
            return error.localizedDescription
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
