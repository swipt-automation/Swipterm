import Foundation
import Perception
import SwiptermKit
#if os(iOS)
    import UIKit
#endif

@Perceptible
final class ContainerSystem {
    enum State: Equatable {
        case checking
        case setup
        case booting
        case running
        case shuttingDown
        case halted
        case failed(BootFailure)

        var runsGuest: Bool {
            self == .booting || self == .running || self == .shuttingDown
        }

        nonisolated var statusName: String {
            switch self {
            case .checking: "checking"
            case .setup: "setup"
            case .booting: "booting"
            case .running: "running"
            case .shuttingDown: "shutting_down"
            case .halted: "halted"
            case .failed: "failed"
            }
        }
    }

    struct BootFailure: Equatable, Identifiable {
        let id = UUID()
        let platform: ContainerPlatform
        let message: String
        var kernelAlternatives: [ContainerKernel] = []
        var stoppedAfterStartup = false
    }

    static let loginTimeout: TimeInterval = 300
    private static let haltReasonTimeout: TimeInterval = 5
    private static let maxBootReboots = 2
    private static let runtimeConsoleLimit = 64 * 1024
    private static let usageCheckpointInterval: TimeInterval = 120
    private static let usageCheckpointMinimumCPUNanoseconds: UInt64 = 100_000_000
    #if DEBUG || SIDELOAD
        private static let blocksDevicePairing = false
    #else
        private static let blocksDevicePairing = true
    #endif

    private(set) var state: State = .checking {
        didSet {
            guestActivityDidChange()
        }
    }

    private(set) var console = ConsoleBuffer()
    private var migratingContainerIDs: Set<String> = []
    var pendingOpenURL: URL?
    var onWillBoot: ((ContainerPlatform) async -> Void)?
    var onWillShutdown: (() -> Void)?
    let network: NetworkMonitor
    let portForwarding: PortForwardingStore
    let usb: USBMonitor
    private let usbStore: USBStore

    private(set) var runtime: (any ContainerRuntime)? {
        didSet {
            network.attach(runtime?.network, containerID: store.activeContainerID)
            usb.attach(runtime, containerID: store.activeContainerID)
        }
    }

    @PerceptionIgnored private var auxiliaryRuntime: LinuxRuntime?
    @PerceptionIgnored private var machineBusy = false
    @PerceptionIgnored private var machineWaiters: [CheckedContinuation<Void, Never>] = []
    @PerceptionIgnored private var runningWaiters: [UUID: CheckedContinuation<Void, any Error>] = [:]
    @PerceptionIgnored private var awaitingBootReadiness = false
    @PerceptionIgnored private var bootHalt: LinuxRuntime.HaltReason?
    @PerceptionIgnored private var bootHaltWaiter: (boot: UInt64, continuation: CheckedContinuation<Void, Never>)?
    @PerceptionIgnored private var bootCount: UInt64 = 0
    @PerceptionIgnored private var runtimeBoot: UInt64 = 0
    @PerceptionIgnored private var consoleBoot: UInt64 = 0
    // Only the system console, never the contents of an interactive terminal.
    @PerceptionIgnored private var runtimeConsoleTail = Data()
    private var generation: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var pendingTeardown: Task<Void, Never>?
    private var usageSamplingTask: Task<Void, Never>?
    private var pendingUsageFlush: Task<Void, any Error>?
    @PerceptionIgnored private var pendingLifecycle: Task<Void, Never>?
    private var isInBackground = false
    private var isSuspended = false
    private var suspendedAt: Date?
    #if os(iOS)
        private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    @PerceptionIgnored private let store: ContainerStore
    @PerceptionIgnored private let location: HostLocation
    @PerceptionIgnored private let powerUsage: PowerUsageStore
    @PerceptionIgnored private let host: any HostIntegration

    init(
        store: ContainerStore,
        location: HostLocation,
        powerUsage: PowerUsageStore,
        portForwarding: PortForwardingStore,
        usb: USBStore,
        host: any HostIntegration
    ) throws {
        self.store = store
        self.location = location
        self.powerUsage = powerUsage
        self.portForwarding = portForwarding
        self.host = host
        network = NetworkMonitor(store: portForwarding)
        usbStore = usb
        self.usb = try USBMonitor(store: usb)
        #if os(iOS)
            isInBackground = UIApplication.shared.applicationState == .background
            observeApplicationLifecycle()
        #endif
    }

    func reclaimMemory() {
        runtime?.reclaimMemory()
    }

    var isMigratingActiveContainer: Bool {
        store.activeContainerID.map(migratingContainerIDs.contains) ?? false
    }

    var guestFileSystem: (any GuestFileSystem)? {
        runtime?.fileSystem
    }

    var appServices: AppServices? {
        (host as? AppHostIntegration)?.services
    }

    func validateMacOSPreconditions() async throws {
        try await Trace.span("ContainerSystem.validateMacOSPreconditions", layer: "system") {
            _ = try ContainerPlatform.requireMacOS()
            #if DEBUG || SIDELOAD
                if let extensions = DarwinSupport.shared?.extensions {
                    if let configFailure = extensions.configurationFailure {
                        Trace.decision("macos_extension_config", outcome: "failed")
                        throw configFailure
                    }
                    await DeveloperCertificateStore.shared.refresh()
                    guard DeveloperCertificateStore.shared.isConfigured else {
                        Trace.decision("developer_certificate", outcome: "missing")
                        throw DarwinExtensionError.missingCertificate
                    }
                    Trace.decision("developer_certificate", outcome: "configured")
                }
            #endif
        }
    }

    func validateSwitchPreconditions(to target: Container, allowActiveWhenStopped: Bool = false) async throws {
        try await Trace.span(
            "ContainerSystem.validateSwitchPreconditions",
            layer: "system",
            targets: [TraceTarget(kind: "container", id: target.id, name: target.metadata.name)]
        ) {
            if target.id == store.activeContainerID {
                let isStopped = state == .halted || state == .setup || {
                    if case .failed = state { return true }
                    return false
                }()
                if !(allowActiveWhenStopped && isStopped) {
                    Trace.decision("switch_target", outcome: "already_active")
                    throw ContainerError.active(target.metadata.name)
                }
            }
            guard store.occupancy(of: target.id) == nil else {
                Trace.decision("target_occupancy", outcome: "busy")
                throw ContainerError.busy(target.metadata.name)
            }
            if let runningCreation = store.creations.first(where: { $0.state == .running }) {
                Trace.decision("global_busy", outcome: "creation_running", inputs: [
                    TraceAttribute("creation_id", .string(runningCreation.id)),
                ])
                throw OperationError(
                    .busy,
                    String(localized: "\(runningCreation.name) is initializing; wait for it to finish or cancel it before switching containers.")
                )
            }
            if !store.exportProgress.isEmpty {
                Trace.decision("global_busy", outcome: "export_running")
                throw OperationError(.busy, String(localized: "A container export is in progress."))
            }
            if !migratingContainerIDs.isEmpty {
                Trace.decision("global_busy", outcome: "migration_running")
                throw OperationError(.busy, String(localized: "A file system migration is in progress."))
            }
            if store.hasEnteredContainers {
                Trace.decision("global_busy", outcome: "container_entered")
                throw OperationError(.busy, String(localized: "Another container is currently entered."))
            }
            if target.metadata.platform == .macOS {
                try await validateMacOSPreconditions()
            }
            Trace.decision("switch_preconditions", outcome: "ok")
        }
    }

    func bootstrap(jobs: [ContainerCreation.Job]) {
        #if os(iOS)
            #if DEBUG || SIDELOAD
                if UnsandboxedPlatform.isActive {
                    UnsandboxedPlatform.allowNetworkAccess()
                } else {
                    URLSession.shared.dataTask(with: URL(string: "https://captive.apple.com")!) { _, _, _ in }.resume()
                }
            #else
                URLSession.shared.dataTask(with: URL(string: "https://captive.apple.com")!) { _, _, _ in }.resume()
            #endif

            isInBackground = UIApplication.shared.applicationState == .background
        #endif
        let generation = beginOperation()
        activeTask = Task {
            guard self.generation == generation else { return }
            for job in jobs {
                let creation = ContainerCreation(job: job, name: job.metadata?.name ?? job.source!.displayName, store: store, system: self)
                store.add(creation)
                creation.start()
            }
            if let container = store.activeContainer {
                await bootInstalledRoot(container, generation: generation)
            } else {
                state = .setup
            }
        }
    }

    func create(_ request: ContainerCreation.Request) throws -> ContainerCreation {
        let creation = try ContainerCreation(request: request, store: store, system: self)
        store.add(creation)
        creation.start()
        return creation
    }

    func restart(kernel: ContainerKernel? = nil) {
        Trace.decision("system_restart", outcome: store.activeContainer?.metadata.name ?? "no_active_container", inputs: [
            TraceAttribute("kernel_override", kernel.map { .string($0.cliName) } ?? .null),
        ])
        let generation = beginOperation()
        console = ConsoleBuffer()
        tearDownInBackground(detachRuntimeForShutdown())
        guard let container = store.activeContainer else {
            state = .setup
            return
        }
        state = .booting
        activeTask = Task {
            await bootInstalledRoot(container, kernel: kernel, generation: generation)
        }
    }

    func halt() async {
        await Trace.span("ContainerSystem.halt", layer: "system") {
            let generation = beginOperation()
            console = ConsoleBuffer()
            let targetState: State = store.activeContainer == nil ? .setup : .halted
            Trace.decision("target_state", outcome: targetState.statusName)
            state = targetState
            tearDownInBackground(detachRuntimeForShutdown())
            await pendingTeardown?.value
            guard self.generation == generation else { return }
            console.close()
        }
    }

    func shutDown() {
        guard state != .shuttingDown else { return }
        Trace.decision("system_shutdown", outcome: "poweroff")
        let generation = beginOperation()
        console = ConsoleBuffer()
        consoleBoot = runtimeBoot
        state = .shuttingDown
        tearDownInBackground(detachRuntimeForShutdown())
        activeTask = Task {
            await pendingTeardown?.value
            guard self.generation == generation else { return }
            try? await Task.sleep(seconds: 0.15)
            console.close()
            exit(0)
        }
    }

    func shutDownAndScheduleExit() async {
        await Trace.span("ContainerSystem.shutDown", layer: "system") {
            guard state != .shuttingDown else { return }
            let generation = beginOperation()
            console = ConsoleBuffer()
            consoleBoot = runtimeBoot
            state = .shuttingDown
            tearDownInBackground(detachRuntimeForShutdown())
            await pendingTeardown?.value
            guard self.generation == generation else { return }
            console.close()
            activeTask = Task {
                try? await Task.sleep(seconds: 0.15)
                guard self.generation == generation else { return }
                exit(0)
            }
        }
    }

    func activate(_ container: Container) throws {
        try Trace.spanSync(
            "ContainerSystem.activate",
            layer: "system",
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            try store.activate(container.id)
            host.activeContainerDidChange()
            restart()
        }
    }

    func delete(_ container: Container) throws {
        try Trace.spanSync(
            "ContainerSystem.delete",
            layer: "system",
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            let wasActive = container.id == store.activeContainerID
            Trace.decision("deleting_active_container", outcome: wasActive ? "true" : "false")
            guard !wasActive || migratingContainerIDs.isEmpty else {
                throw OperationError(.busy, String(localized: "A file system migration is in progress."))
            }
            try store.delete(container)
            portForwarding.removeAll(in: container.id)
            usbStore.removeAll(in: container.id)
            if wasActive {
                tearDownInBackground(detachRuntimeForShutdown(), reportsFailure: false)
                host.activeContainerDidChange()
                restart()
            }
            store.emptyTrash(after: pendingTeardown)
        }
    }

    func export(
        _ container: Container,
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> URL {
        try await Trace.span(
            "ContainerSystem.export",
            layer: "system",
            targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)]
        ) {
            try await withStoppedContainers([container]) { prepare in
                try await store.export(container, prepare: prepare, onProgress: onProgress)
            }
        }
    }

    func migrateToAPFS(
        _ containerIDs: [String],
        progress: @escaping @MainActor (Double) -> Void
    ) async throws -> [Container] {
        let targets = store.containersNeedingMigration.filter { containerIDs.contains($0.id) }
        guard !targets.isEmpty else {
            progress(1)
            return []
        }
        if let busy = targets.first(where: { migratingContainerIDs.contains($0.id) }) {
            throw ContainerError.busy(busy.metadata.name)
        }
        let targetIDs = Set(targets.map(\.id))
        migratingContainerIDs.formUnion(targetIDs)
        defer { migratingContainerIDs.subtract(targetIDs) }
        #if os(iOS)
            var migrationTaskID: UIBackgroundTaskIdentifier = .invalid
            migrationTaskID = UIApplication.shared.beginBackgroundTask(withName: "Swipterm.FileSystemMigration") {
                MainActor.assumeIsolated {
                    if migrationTaskID != .invalid {
                        UIApplication.shared.endBackgroundTask(migrationTaskID)
                        migrationTaskID = .invalid
                    }
                }
            }
            defer {
                if migrationTaskID != .invalid {
                    UIApplication.shared.endBackgroundTask(migrationTaskID)
                    migrationTaskID = .invalid
                }
            }
        #endif
        let weights = await Task.detached(priority: .utility) {
            targets.map { max(Int64(1), (try? ContainerStore.dataSize(of: $0)) ?? 1) }
        }.value
        let totalWeight = Double(weights.reduce(0, +))
        var completedWeight: Double = 0
        var migrated: [Container] = []
        try await withStoppedContainers(targets) { prepare in
            var prepared = false
            for (index, target) in targets.enumerated() {
                let weight = Double(weights[index])
                let base = completedWeight
                if let container = store.containersNeedingMigration.first(where: { $0.id == target.id }) {
                    try await store.convertToAPFS(container, prepare: {
                        if !prepared {
                            prepared = true
                            guestActivityDidChange()
                            try await prepare()
                        }
                    }) { fraction in
                        progress((base + weight * min(max(fraction, 0), 1)) / totalWeight)
                    }
                    migrated.append(container)
                }
                completedWeight += weight
                progress(completedWeight / totalWeight)
            }
        }
        guestActivityDidChange()
        return migrated
    }

    private func withStoppedContainers<Result>(
        _ containers: [Container],
        _ body: (() async throws -> Void) async throws -> Result
    ) async throws -> Result {
        let affectsActive = containers.contains { $0.id == store.activeContainerID }
        let restarts = affectsActive && (state == .booting || state == .running)
        var stoppedGeneration: UInt64?
        defer {
            guestActivityDidChange()
            if stoppedGeneration == generation {
                restart()
            }
        }
        return try await body {
            if restarts {
                stoppedGeneration = beginOperation()
                console = ConsoleBuffer()
                state = .halted
                try await shutDownDetachedRuntime()
                await pendingTeardown?.value
            } else {
                await pendingTeardown?.value
            }
        }
    }

    func runningRuntime() async -> LinuxRuntime? {
        if state == .booting {
            try? await waitUntilRunning()
        }
        return state == .running ? runtime?.linux : nil
    }

    func withManagedRuntime<Result>(
        root: URL,
        hostname: String,
        _ body: (LinuxRuntime) async throws -> Result
    ) async throws -> Result {
        await acquireMachine()
        defer { releaseMachine() }
        try Task.checkCancellation()
        #if DEBUG || SIDELOAD
            UnsandboxedPlatform.removeMemoryLimit()
        #endif
        let configuration = LinuxRuntime.Configuration(
            root: root,
            initMode: .managed,
            kernel: ContainerKernel.swipterm.runtimeKernel,
            hostname: hostname,
            blocksDevicePairing: Self.blocksDevicePairing
        )
        let store = store
        let managed = try await LinuxRuntime.boot(configuration) { runtime in
            try await runtime.fileSystem.writeFile("/etc/hostname", contents: Data("\(hostname)\n".utf8), permissions: 0o644)
            try await HostFetchCommand.register(on: runtime, store: store)
        }
        auxiliaryRuntime = managed
        if isSuspended {
            managed.suspend()
        }
        do {
            let result = try await body(managed)
            await shutDownAuxiliaryRuntime(managed)
            return result
        } catch {
            await shutDownAuxiliaryRuntime(managed)
            throw error
        }
    }

    func guestActivityDidChange() {
        location.updateContainerActive(
            state.runsGuest
                || store.creations.contains { $0.state == .running }
                || !store.conversionProgress.isEmpty
        )
        #if DEBUG || SIDELOAD
            UnsandboxedPlatform.removeMemoryLimit()
        #endif
    }

    func waitUntilRunning() async throws {
        if state == .running {
            return
        }
        guard awaitsRunning else {
            throw CancellationError()
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if state == .running {
                    continuation.resume()
                } else if !awaitsRunning {
                    continuation.resume(throwing: CancellationError())
                } else {
                    runningWaiters[id] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.runningWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
    }

    func waitWhile(_ isPending: () -> Bool) async {
        while isPending() {
            await withCheckedContinuation { continuation in
                withPerceptionTracking {
                    _ = isPending()
                } onChange: {
                    continuation.resume()
                }
            }
        }
    }

    func bootedRuntime() async throws -> any ContainerRuntime {
        await waitWhile { state == .checking || state == .booting || state == .shuttingDown }
        if case let .failed(failure) = state {
            throw OperationError(code: "container_boot_failed", failure.message)
        }
        guard let runtime, state == .running else {
            throw ContainerError.noMachine
        }
        return runtime
    }

    func openSession(
        id: UUID,
        columns: UInt16,
        rows: UInt16,
        workingDirectory: String? = nil,
        command: String? = nil
    ) async throws -> GuestSession {
        guard let runtime, state == .running else {
            throw ContainerError.noMachine
        }
        return try await runtime.openSession(GuestSession.Request(
            id: id,
            user: store.activeContainer!.metadata.defaultUser,
            size: TerminalSize(columns: columns, rows: rows),
            workingDirectory: workingDirectory,
            command: command
        ))
    }

    private var awaitsRunning: Bool {
        switch state {
        case .booting, .shuttingDown, .failed:
            true
        default:
            false
        }
    }

    private func beginOperation() -> UInt64 {
        generation &+= 1
        consoleBoot = 0
        runtimeConsoleTail.removeAll()
        activeTask?.cancel()
        activeTask = nil
        cancelRunningWaiters()
        return generation
    }

    private func acquireMachine() async {
        if machineBusy {
            await withCheckedContinuation { machineWaiters.append($0) }
        } else {
            machineBusy = true
        }
        await onWillBoot?(.linux)
    }

    private func releaseMachine() {
        if machineWaiters.isEmpty {
            machineBusy = false
        } else {
            machineWaiters.removeFirst().resume()
        }
    }

    private func shutDownAuxiliaryRuntime(_ managed: LinuxRuntime) async {
        auxiliaryRuntime = nil
        if isSuspended {
            managed.resume()
        }
        await Task.detached {
            managed.shutdown()
        }.value
    }

    private func cancelRunningWaiters() {
        let waiters = runningWaiters
        runningWaiters.removeAll()
        for waiter in waiters.values {
            waiter.resume(throwing: CancellationError())
        }
    }

    private func completeRunningWaiters() {
        let waiters = runningWaiters
        runningWaiters.removeAll()
        console.close()
        for waiter in waiters.values {
            waiter.resume()
        }
    }

    private func detachRuntimeForShutdown() -> (runtime: any ContainerRuntime, isBackground: Bool)? {
        onWillShutdown?()
        if isSuspended {
            runtime?.linux?.resume()
        }
        usageSamplingTask?.cancel()
        usageSamplingTask = nil
        let current = runtime
        let wasBackground = isInBackground
        runtime = nil
        if let current {
            store.runtimeDidStop()
            host.runtimeDidStop(current)
            return (current, wasBackground)
        }
        return nil
    }

    private func shutDownRuntime(_ target: (runtime: any ContainerRuntime, isBackground: Bool), collectUsage: Bool = true) async throws {
        await pendingLifecycle?.value
        _ = await pendingUsageFlush?.result
        let sampleDate = suspendedAt ?? Date()
        if collectUsage {
            do {
                let samples = try await target.runtime.collectProcessEnergy(minimumCPUNanoseconds: 0)
                try powerUsage.record(samples, isBackground: target.isBackground, at: sampleDate)
            } catch {
                powerUsage.samplingFailure = error
            }
        }
        defer {
            if target.runtime.linux != nil {
                releaseMachine()
            }
        }
        try await target.runtime.shutdown()
    }

    private func shutDownDetachedRuntime() async throws {
        if let previousRuntime = detachRuntimeForShutdown() {
            try await shutDownRuntime(previousRuntime)
        }
    }

    private func tearDownInBackground(
        _ target: (runtime: any ContainerRuntime, isBackground: Bool)?,
        collectUsage: Bool = true,
        reportsFailure: Bool = true
    ) {
        if let target {
            let previousTeardown = pendingTeardown
            pendingTeardown = Task {
                await previousTeardown?.value
                do {
                    try await shutDownRuntime(target, collectUsage: collectUsage)
                } catch {
                    if reportsFailure {
                        macOSDidFail(error, stoppedAfterStartup: true)
                    }
                }
            }
        }
        store.emptyTrash(after: pendingTeardown)
    }

    @discardableResult
    private func enqueuePowerUsageFlush(isBackground: Bool, minimumCPUNanoseconds: UInt64 = 0, at date: Date = Date()) -> Task<Void, any Error> {
        let previous = pendingUsageFlush
        let currentRuntime = runtime
        let suspended = isSuspended
        let task = Task {
            _ = await previous?.result
            guard let currentRuntime, !suspended else { return }
            do {
                let samples = try await currentRuntime.collectProcessEnergy(minimumCPUNanoseconds: minimumCPUNanoseconds)
                try powerUsage.record(samples, isBackground: isBackground, at: date)
                powerUsage.samplingFailure = nil
            } catch {
                powerUsage.samplingFailure = error
                throw error
            }
        }
        pendingUsageFlush = task
        return task
    }

    func flushPowerUsage() async throws {
        try await enqueuePowerUsageFlush(isBackground: isInBackground).value
    }

    func resetPowerUsage() async throws {
        let previous = pendingUsageFlush
        let task = Task {
            _ = await previous?.result
            if let currentRuntime = runtime, !isSuspended {
                _ = try await currentRuntime.collectProcessEnergy(minimumCPUNanoseconds: 0)
            }
            try powerUsage.reset()
        }
        pendingUsageFlush = task
        try await task.value
    }

    private func startUsageSampling() {
        usageSamplingTask?.cancel()
        usageSamplingTask = Task {
            while !Task.isCancelled {
                if #available(iOS 16, *) {
                    try? await Task.sleep(for: .seconds(Self.usageCheckpointInterval), tolerance: .seconds(30))
                } else {
                    try? await Task.sleep(seconds: Self.usageCheckpointInterval)
                }
                guard !Task.isCancelled else { return }
                _ = await enqueuePowerUsageFlush(isBackground: isInBackground, minimumCPUNanoseconds: Self.usageCheckpointMinimumCPUNanoseconds).result
            }
        }
    }

    private func startRuntime(
        _ container: Container,
        kernel: LinuxRuntime.Configuration.Kernel,
        generation: UInt64
    ) async throws -> LinuxRuntime {
        await pendingTeardown?.value
        guard self.generation == generation else { throw CancellationError() }
        let removesLegacyMetadata = try store.hasLegacyGuestMetadata(container.id)
        let forwarding = try portForwarding.forwarding(in: container.id)
        await acquireMachine()
        guard self.generation == generation else {
            releaseMachine()
            throw CancellationError()
        }
        bootCount &+= 1
        let boot = bootCount
        consoleBoot = boot
        let normalizer = ConsoleNewlineNormalizer()
        let metadata = container.metadata
        #if DEBUG || SIDELOAD
            UnsandboxedPlatform.removeMemoryLimit()
        #endif
        let hostBoot = host.prepareBoot(of: self)
        let prepareHost = hostBoot.prepare
        let configuration = LinuxRuntime.Configuration(
            root: ContainerStore.rootURL(for: container.id, platform: .linux),
            kernel: kernel,
            hostname: metadata.name,
            forwarding: forwarding,
            blocksDevicePairing: Self.blocksDevicePairing,
            consoleOutput: { data in
                let chunk = normalizer.normalize(data)
                guard !chunk.isEmpty else { return }
                Task { @MainActor in
                    guard self.consoleBoot == boot else { return }
                    if self.state == .running {
                        self.runtimeConsoleTail.append(chunk)
                        if self.runtimeConsoleTail.count > Self.runtimeConsoleLimit {
                            self.runtimeConsoleTail.removeFirst(self.runtimeConsoleTail.count - Self.runtimeConsoleLimit)
                        }
                    } else {
                        self.console.append(chunk)
                    }
                }
            },
            haltHandler: { reason in
                Task { @MainActor in
                    self.runtimeDidHalt(reason, generation: generation, boot: boot)
                }
            },
            clipboard: host.clipboard,
            audio: host.audio
        )
        let host = host
        let makeContainerRuntime = { @Sendable (runtime: LinuxRuntime) in
            LinuxContainerRuntime(runtime, activeMounts: { await host.activeMounts })
        }
        let bootedRuntime: LinuxRuntime
        do {
            bootedRuntime = try await LinuxRuntime.boot(configuration) { runtime in
                if removesLegacyMetadata {
                    do {
                        try await runtime.fileSystem.removeFile(ContainerStore.archiveMetadataPath)
                    } catch let error as LinuxError where error == .ENOENT {}
                }
                try await prepareHost(makeContainerRuntime(runtime))
            }
        } catch {
            releaseMachine()
            throw error
        }
        let containerRuntime = makeContainerRuntime(bootedRuntime)
        guard self.generation == generation else {
            tearDownInBackground((containerRuntime, isInBackground), collectUsage: false)
            throw CancellationError()
        }
        if removesLegacyMetadata {
            store.didRemoveLegacyGuestMetadata(container.id)
        }
        hostBoot.attach(containerRuntime)
        runtime = containerRuntime
        runtimeBoot = boot
        if isSuspended {
            bootedRuntime.suspend()
        }
        return bootedRuntime
    }

    private func bootInstalledRoot(
        _ container: Container,
        kernel: ContainerKernel? = nil,
        generation: UInt64
    ) async {
        console = ConsoleBuffer()
        state = .booting
        let bootAction = { @MainActor () async in
            Trace.decision("boot_platform", outcome: container.metadata.platform.rawValue)
            switch container.metadata.configuration {
            case let .linux(configuration):
                await self.bootLinux(container, configuration: configuration, kernel: kernel, generation: generation)
            case .macOS:
                await self.bootMacOS(container, generation: generation)
            }
        }
        if let traces = appServices?.traces {
            await Trace.$activeSpan.withValue(nil) {
                await Trace.$activeTree.withValue(nil) {
                    await traces.execute(
                        operation: "system.boot",
                        origin: "task",
                        inputs: [
                            TraceAttribute("platform", .string(container.metadata.platform.rawValue)),
                            TraceAttribute("kernel_override", kernel.map { .string($0.cliName) } ?? .null),
                        ],
                        targets: [TraceTarget(kind: "container", id: container.id, name: container.metadata.name)],
                        statusOverride: { _ in
                            if case .running = self.state { return .succeeded }
                            if self.generation != generation { return .canceled }
                            return .failed
                        }
                    ) {
                        await bootAction()
                    }
                }
            }
        } else {
            await bootAction()
        }
    }

    private func bootLinux(
        _ container: Container,
        configuration linux: LinuxContainerConfiguration,
        kernel: ContainerKernel?,
        generation: UInt64
    ) async {
        var selectedKernel = kernel ?? linux.effectiveKernel
        do {
            let root = ContainerStore.rootURL(for: container.id, platform: .linux)
            guard try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw CocoaError(.fileReadCorruptFile, userInfo: [
                    NSFilePathErrorKey: root.path,
                    NSDebugDescriptionErrorKey: "Expected a directory at the Linux container root",
                ])
            }
            if case .release = selectedKernel {
                let releases = try await ContainerStore.installedKernels(for: container.id)
                guard self.generation == generation else { return }
                selectedKernel = selectedKernel.resolved(in: releases)
            }
            Trace.decision("selected_kernel", outcome: selectedKernel.cliName)
            try await bootRoot(container, kernel: selectedKernel.runtimeKernel, generation: generation)
            store.runtime = runtime?.linux
            state = .running
            startUsageSampling()
            completeRunningWaiters()
        } catch {
            Trace.recordError(error)
            guard self.generation == generation else { return }
            cancelRunningWaiters()
            let bootConsole = console
            console = ConsoleBuffer()
            tearDownInBackground(detachRuntimeForShutdown())
            await pendingTeardown?.value
            guard self.generation == generation else { return }
            let runtimeKernel = selectedKernel.runtimeKernel
            var message = error.diagnosticMessage
            let chunks = bootConsole.chunks
            let output = await Task.detached {
                ConsoleText.plain(chunks).trimmingCharacters(in: .whitespacesAndNewlines)
            }.value
            if !output.isEmpty, !message.contains(output) {
                message += "\n\n" + output
            }
            let alternatives: [ContainerKernel]
            do {
                let releases = try await ContainerStore.installedKernels(for: container.id)
                alternatives = Self.kernelAlternatives(in: releases, excluding: runtimeKernel)
            } catch {
                let reason = error.diagnosticMessage
                if reason != message {
                    message += "\n\n" + String(localized: "Kernel") + ": " + reason
                }
                alternatives = Self.kernelAlternatives(in: [], excluding: runtimeKernel)
            }
            guard self.generation == generation else { return }
            state = .failed(BootFailure(platform: .linux, message: message, kernelAlternatives: alternatives))
        }
    }

    private func bootMacOS(_ container: Container, generation: UInt64) async {
        await pendingTeardown?.value
        guard self.generation == generation else { return }
        // A cancelled boot uses the volume until it has shut its runtime down.
        let (use, end) = AsyncStream<Void>.makeStream()
        pendingTeardown = Task { for await _ in use {} }
        defer { end.finish() }
        await onWillBoot?(.macOS)
        guard self.generation == generation else { return }
        do {
            let booted = try await ContainerPlatform.requireMacOS().boot(
                volume: ContainerStore.rootURL(for: container.id, platform: .macOS),
                hostname: container.metadata.name,
                defaultUser: container.metadata.defaultUser,
                forwarding: portForwarding.forwarding(in: container.id),
                failureHandler: { error in
                    Task { @MainActor in
                        self.macOSRuntimeDidFail(error, generation: generation)
                    }
                }
            )
            let hostBoot = host.prepareBoot(of: self)
            do {
                try await hostBoot.prepare(booted)
                try await booted.startServices(for: container.metadata.defaultUser)
                try Task.checkCancellation()
            } catch {
                do {
                    try await booted.shutdown()
                } catch {
                    if store.containers.contains(where: { $0.id == container.id }) {
                        macOSDidFail(error, stoppedAfterStartup: false)
                    }
                    return
                }
                throw error
            }
            hostBoot.attach(booted)
            runtime = booted
            state = .running
            startUsageSampling()
            completeRunningWaiters()
        } catch {
            Trace.recordError(error)
            guard self.generation == generation else { return }
            cancelRunningWaiters()
            state = .failed(BootFailure(platform: .macOS, message: error.diagnosticMessage))
        }
    }

    private func macOSRuntimeDidFail(_ error: any Error, generation: UInt64) {
        guard self.generation == generation else { return }
        guard state == .running else {
            // The boot then shuts the runtime down, which throws the error.
            activeTask?.cancel()
            return
        }
        macOSDidFail(error, stoppedAfterStartup: true)
    }

    /// Takes precedence over what the user asked for in the meantime, for the user to learn that changes are lost.
    private func macOSDidFail(_ error: any Error, stoppedAfterStartup: Bool) {
        _ = beginOperation()
        console = ConsoleBuffer()
        tearDownInBackground(detachRuntimeForShutdown(), reportsFailure: false)
        state = .failed(BootFailure(platform: .macOS, message: error.diagnosticMessage, stoppedAfterStartup: stoppedAfterStartup))
    }

    private func bootRoot(_ container: Container, kernel: LinuxRuntime.Configuration.Kernel, generation: UInt64) async throws {
        var reboots = 0
        while true {
            let bootedRuntime = try await startRuntime(container, kernel: kernel, generation: generation)
            let boot = runtimeBoot

            awaitingBootReadiness = true
            bootHalt = nil
            defer {
                if self.generation == generation {
                    awaitingBootReadiness = false
                }
            }
            var readinessError: LinuxError?
            do {
                try await bootedRuntime.waitReady(timeout: Self.loginTimeout)
            } catch let error as LinuxError where error == .ESRCH {
                readinessError = error
                await waitForBootHalt(boot)
            }
            guard self.generation == generation else { throw CancellationError() }
            guard let bootHalt else {
                if let readinessError { throw readinessError }
                return
            }
            guard bootHalt == .reboot, reboots < Self.maxBootReboots else {
                throw ContainerError.halted(bootHalt, readinessError: readinessError)
            }
            reboots += 1
            try await shutDownDetachedRuntime()
            guard self.generation == generation else { throw CancellationError() }
        }
    }

    private nonisolated static func kernelAlternatives(
        in releases: [String],
        excluding kernel: LinuxRuntime.Configuration.Kernel
    ) -> [ContainerKernel] {
        let failed: ContainerKernel? = switch kernel {
        case .installed:
            releases.first.map(ContainerKernel.release)
        case let .release(release):
            .release(release)
        case .native:
            .swipterm
        }
        let kernels = [.swipterm] + releases.map(ContainerKernel.release)
        return kernels.filter { $0 != failed }
    }

    private func waitForBootHalt(_ boot: UInt64) async {
        guard bootHalt == nil else { return }
        let timeout = Task {
            try? await Task.sleep(seconds: Self.haltReasonTimeout)
            resumeBootHaltWaiter(boot)
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                bootHaltWaiter = (boot, continuation)
            }
        } onCancel: {
            Task { @MainActor in
                self.resumeBootHaltWaiter(boot)
            }
        }
        timeout.cancel()
    }

    private func resumeBootHaltWaiter(_ boot: UInt64) {
        guard let waiter = bootHaltWaiter, waiter.boot == boot else { return }
        bootHaltWaiter = nil
        waiter.continuation.resume()
    }

    private func runtimeDidHalt(_ reason: LinuxRuntime.HaltReason, generation: UInt64, boot: UInt64) {
        guard self.generation == generation, runtime != nil, runtimeBoot == boot else { return }
        if state == .booting, awaitingBootReadiness {
            bootHalt = reason
            resumeBootHaltWaiter(boot)
            return
        }
        switch reason {
        case .reboot:
            restart()
        case .powerOff, .exited(.exited(0)):
            shutDown()
        case .exited:
            var message = ContainerError.halted(reason, readinessError: nil).diagnosticMessage
            let output = ConsoleText.plain([runtimeConsoleTail]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !output.isEmpty {
                message += "\n\n" + output
            }
            _ = beginOperation()
            tearDownInBackground(detachRuntimeForShutdown(), collectUsage: false)
            state = .failed(BootFailure(platform: .linux, message: message, stoppedAfterStartup: true))
        }
    }

    func suspendRuntimeIfNeeded(onComplete: (() -> Void)? = nil) {
        guard !isSuspended else {
            if let onComplete {
                if let pending = pendingLifecycle {
                    Task {
                        await pending.value
                        onComplete()
                    }
                } else {
                    onComplete()
                }
            }
            return
        }
        isSuspended = true
        suspendedAt = Date()
        runtime?.linux?.suspend()
        auxiliaryRuntime?.suspend()
        let previous = pendingLifecycle
        pendingLifecycle = Task {
            await previous?.value
            await ContainerPlatform.macOSSupport?.suspend()
            onComplete?()
        }
    }

    func resumeRuntimeIfNeeded(flushAt sampleDate: Date?) {
        guard isSuspended else { return }
        isSuspended = false
        suspendedAt = nil
        runtime?.linux?.resume()
        auxiliaryRuntime?.resume()
        let previous = pendingLifecycle
        pendingLifecycle = Task {
            await previous?.value
            await ContainerPlatform.macOSSupport?.resume()
            if let sampleDate {
                self.enqueuePowerUsageFlush(isBackground: true, at: sampleDate)
            }
        }
    }

    #if os(iOS)
        private func observeApplicationLifecycle() {
            let center = NotificationCenter.default
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    self.handleDidEnterBackground()
                }
            }
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    self.handleWillEnterForeground()
                }
            }
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    self.location.reconcile()
                }
            }
            location.onBackgroundKeepAliveChange = {
                if self.location.isKeepingBackgroundAlive {
                    if self.isSuspended {
                        self.resumeRuntimeIfNeeded(flushAt: self.suspendedAt)
                    }
                } else if self.isInBackground {
                    self.suspendAfterBackgroundTask()
                }
            }
        }

        private func handleDidEnterBackground() {
            #if DEBUG || SIDELOAD
                UnsandboxedPlatform.removeMemoryLimit()
            #endif
            let wasInBackground = isInBackground
            isInBackground = true
            enqueuePowerUsageFlush(isBackground: wasInBackground)
            suspendAfterBackgroundTask()
        }

        private func suspendAfterBackgroundTask() {
            guard backgroundTaskID == .invalid else { return }
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "Swipterm.LinuxRuntime") {
                MainActor.assumeIsolated {
                    let expiringID = self.backgroundTaskID
                    if !self.location.isKeepingBackgroundAlive {
                        self.suspendRuntimeIfNeeded {
                            self.endBackgroundTaskIfNeeded(expiringID)
                        }
                    } else {
                        self.endBackgroundTaskIfNeeded(expiringID)
                    }
                }
            }
            if backgroundTaskID == .invalid, !location.isKeepingBackgroundAlive {
                suspendRuntimeIfNeeded()
            }
        }

        private func handleWillEnterForeground() {
            #if DEBUG || SIDELOAD
                UnsandboxedPlatform.removeMemoryLimit()
            #endif
            let wasInBackground = isInBackground
            isInBackground = false
            endBackgroundTaskIfNeeded()
            if isSuspended {
                resumeRuntimeIfNeeded(flushAt: wasInBackground ? (suspendedAt ?? Date()) : nil)
            } else if wasInBackground {
                enqueuePowerUsageFlush(isBackground: true, at: Date())
            }
        }

        private func endBackgroundTaskIfNeeded(_ expected: UIBackgroundTaskIdentifier? = nil) {
            guard backgroundTaskID != .invalid else { return }
            if let expected, backgroundTaskID != expected { return }
            let id = backgroundTaskID
            backgroundTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    #endif
}
