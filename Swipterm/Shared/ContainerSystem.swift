import Foundation
import Perception
import SwiptermKit
#if canImport(UIKit)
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
    }

    struct BootFailure: Equatable, Identifiable {
        let id = UUID()
        let platform: ContainerPlatform
        let message: String
        var kernelAlternatives: [ContainerKernel] = []
    }

    static let loginTimeout: TimeInterval = 300
    private static let haltReasonTimeout: TimeInterval = 5
    private static let maxBootReboots = 2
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
    private var generation: UInt64 = 0
    private var activeTask: Task<Void, Never>?
    private var pendingTeardown: Task<Void, Never>?
    private var usageSamplingTask: Task<Void, Never>?
    private var pendingUsageFlush: Task<Void, Never>?
    private var isInBackground = false
    private var isSuspended = false
    private var suspendedAt: Date?
    #if canImport(UIKit)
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
    ) {
        self.store = store
        self.location = location
        self.powerUsage = powerUsage
        self.portForwarding = portForwarding
        self.host = host
        network = NetworkMonitor(store: portForwarding)
        usbStore = usb
        self.usb = USBMonitor(store: usb)
        #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
            state = StoreScreenshot.current == .setup ? .setup : .running
        #else
            isInBackground = UIApplication.shared.applicationState == .background
            observeApplicationLifecycle()
        #endif
    }

    func reclaimMemory() {
        runtime?.linux?.reclaimMemory()
    }

    var guestFileSystem: (any GuestFileSystem)? {
        runtime?.fileSystem
    }

    #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
        func create(_: ContainerCreation.Request) throws -> ContainerCreation? {
            state = .running
            return nil
        }
    #else
        func bootstrap(jobs: [ContainerCreation.Job]) {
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

        func create(_ request: ContainerCreation.Request) throws -> ContainerCreation? {
            let creation = try ContainerCreation(request: request, store: store, system: self)
            store.add(creation)
            creation.start()
            return creation
        }
    #endif

    func restart(kernel: ContainerKernel? = nil) {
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

    func shutDown() {
        guard state != .shuttingDown else { return }
        _ = beginOperation()
        console = ConsoleBuffer()
        consoleBoot = runtimeBoot
        state = .shuttingDown
        let target = detachRuntimeForShutdown()
        let previousTeardown = pendingTeardown
        activeTask = Task {
            await previousTeardown?.value
            if let target {
                await shutDownRuntime(target)
                try? await Task.sleep(seconds: 0.1)
            }
            console.close()
            exit(0)
        }
    }

    func activate(_ container: Container) {
        store.activate(container.id)
        host.activeContainerDidChange()
        restart()
    }

    func delete(_ container: Container) throws {
        let wasActive = container.id == store.activeContainerID
        try store.delete(container)
        portForwarding.removeAll(in: container.id)
        usbStore.removeAll(in: container.id)
        if wasActive {
            store.activate(store.containers.first?.id)
            host.activeContainerDidChange()
            restart()
        }
        store.emptyTrash(after: pendingTeardown)
    }

    func export(_ container: Container) async throws -> URL {
        let restarts = container.id == store.activeContainerID && state == .running
        var shutDown = false
        defer {
            if shutDown {
                restart()
            }
        }
        return try await store.export(container) {
            if restarts {
                shutDown = true
                _ = beginOperation()
                console = ConsoleBuffer()
                state = .halted
                await shutDownDetachedRuntime()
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
        #if !SWIPTERM_STORE_SCREENSHOTS || !targetEnvironment(simulator)
            location.updateContainerActive(state.runsGuest || store.creations.contains { $0.state == .running })
        #endif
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
            throw HostCommands.Failure(message: failure.message)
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

    private func shutDownRuntime(_ target: (runtime: any ContainerRuntime, isBackground: Bool), collectUsage: Bool = true) async {
        await pendingUsageFlush?.value
        let sampleDate = suspendedAt ?? Date()
        if let linux = target.runtime.linux, isSuspended {
            isSuspended = false
            suspendedAt = nil
            linux.resume()
        }
        if collectUsage, let samples = try? await target.runtime.collectProcessEnergy(minimumCPUNanoseconds: 0), !samples.isEmpty {
            powerUsage.record(samples, isBackground: target.isBackground, at: sampleDate)
        }
        await Task.detached {
            target.runtime.shutdown()
        }.value
        if target.runtime.linux != nil {
            releaseMachine()
        }
    }

    private func shutDownDetachedRuntime() async {
        if let previousRuntime = detachRuntimeForShutdown() {
            await shutDownRuntime(previousRuntime)
        }
    }

    private func tearDownInBackground(_ target: (runtime: any ContainerRuntime, isBackground: Bool)?, collectUsage: Bool = true) {
        if let target {
            let previousTeardown = pendingTeardown
            pendingTeardown = Task {
                await previousTeardown?.value
                await shutDownRuntime(target, collectUsage: collectUsage)
            }
        }
        store.emptyTrash(after: pendingTeardown)
    }

    @discardableResult
    private func enqueuePowerUsageFlush(isBackground: Bool, minimumCPUNanoseconds: UInt64 = 0, at date: Date = Date()) -> Task<Void, Never> {
        let previous = pendingUsageFlush
        let currentRuntime = runtime
        let suspended = isSuspended
        let task = Task {
            await previous?.value
            guard let currentRuntime, !suspended else { return }
            if let samples = try? await currentRuntime.collectProcessEnergy(minimumCPUNanoseconds: minimumCPUNanoseconds), !samples.isEmpty {
                powerUsage.record(samples, isBackground: isBackground, at: date)
            }
        }
        pendingUsageFlush = task
        return task
    }

    func flushPowerUsage(minimumCPUNanoseconds: UInt64 = 0) async {
        await enqueuePowerUsageFlush(isBackground: isInBackground, minimumCPUNanoseconds: minimumCPUNanoseconds).value
    }

    func resetPowerUsage() async {
        let previous = pendingUsageFlush
        let task = Task {
            await previous?.value
            if let currentRuntime = runtime, !isSuspended {
                _ = try? await currentRuntime.collectProcessEnergy(minimumCPUNanoseconds: 0)
            }
            powerUsage.reset()
        }
        pendingUsageFlush = task
        await task.value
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
                await flushPowerUsage(minimumCPUNanoseconds: Self.usageCheckpointMinimumCPUNanoseconds)
            }
        }
    }

    private func startRuntime(
        _ container: Container,
        kernel: LinuxRuntime.Configuration.Kernel,
        generation: UInt64
    ) async throws -> LinuxRuntime {
        await pendingTeardown?.value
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
        let removesLegacyMetadata = store.hasLegacyGuestMetadata(container.id)
        let configuration = LinuxRuntime.Configuration(
            root: ContainerStore.rootURL(for: container.id, platform: .linux),
            kernel: kernel,
            hostname: metadata.name,
            forwarding: portForwarding.forwarding(in: container.id),
            blocksDevicePairing: Self.blocksDevicePairing,
            consoleOutput: { data in
                let chunk = normalizer.normalize(data)
                guard !chunk.isEmpty else { return }
                Task { @MainActor in
                    if self.consoleBoot == boot {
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
        switch container.metadata.configuration {
        case let .linux(configuration):
            await bootLinux(container, configuration: configuration, kernel: kernel, generation: generation)
        case .macOS:
            await bootMacOS(container, generation: generation)
        }
    }

    private func bootLinux(
        _ container: Container,
        configuration linux: LinuxContainerConfiguration,
        kernel: ContainerKernel?,
        generation: UInt64
    ) async {
        var selectedKernel = kernel ?? linux.effectiveKernel
        if case .release = selectedKernel {
            let root = ContainerStore.rootURL(for: container.id, platform: .linux)
            let releases = await Task.detached { (try? LinuxRootImage.installedKernels(at: root)) ?? [] }.value
            guard self.generation == generation else { return }
            selectedKernel = selectedKernel.resolved(in: releases)
        }
        let runtimeKernel = selectedKernel.runtimeKernel
        do {
            try await bootRoot(container, kernel: runtimeKernel, generation: generation)
            store.runtime = runtime?.linux
            state = .running
            startUsageSampling()
            completeRunningWaiters()
        } catch {
            guard self.generation == generation else { return }
            cancelRunningWaiters()
            console = ConsoleBuffer()
            await shutDownDetachedRuntime()
            guard self.generation == generation else { return }
            let alternatives = await Task.detached { Self.kernelAlternatives(in: container, excluding: runtimeKernel) }.value
            guard self.generation == generation else { return }
            state = .failed(BootFailure(platform: .linux, message: error.localizedDescription, kernelAlternatives: alternatives))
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
                forwarding: portForwarding.forwarding(in: container.id)
            )
            let hostBoot = host.prepareBoot(of: self)
            do {
                try await hostBoot.prepare(booted)
                try await booted.startServices(for: container.metadata.defaultUser)
                try Task.checkCancellation()
            } catch {
                await Task.detached { booted.shutdown() }.value
                throw error
            }
            hostBoot.attach(booted)
            runtime = booted
            state = .running
            startUsageSampling()
            completeRunningWaiters()
        } catch {
            guard self.generation == generation else { return }
            cancelRunningWaiters()
            state = .failed(BootFailure(platform: .macOS, message: error.localizedDescription))
        }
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
            var halted = false
            do {
                try await bootedRuntime.waitReady(timeout: Self.loginTimeout)
            } catch let error as LinuxError where error == .ESRCH {
                halted = true
                await waitForBootHalt(boot)
            }
            guard self.generation == generation else { throw CancellationError() }
            if !halted, bootHalt == nil {
                return
            }
            guard bootHalt == .reboot, reboots < Self.maxBootReboots else { throw ContainerError.halted }
            reboots += 1
            await shutDownDetachedRuntime()
            guard self.generation == generation else { throw CancellationError() }
        }
    }

    private nonisolated static func kernelAlternatives(
        in container: Container,
        excluding kernel: LinuxRuntime.Configuration.Kernel
    ) -> [ContainerKernel] {
        let releases = (try? LinuxRootImage.installedKernels(at: ContainerStore.rootURL(for: container.id, platform: .linux))) ?? []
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
        case .powerOff, .exited:
            shutDown()
        }
    }

    #if canImport(UIKit)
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
                        let sampleDate = self.suspendedAt
                        self.isSuspended = false
                        self.suspendedAt = nil
                        self.runtime?.linux?.resume()
                        self.auxiliaryRuntime?.resume()
                        if let sampleDate {
                            self.enqueuePowerUsageFlush(isBackground: true, at: sampleDate)
                        }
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
                    if !self.location.isKeepingBackgroundAlive {
                        self.suspendRuntimeIfNeeded()
                    }
                    self.endBackgroundTaskIfNeeded()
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
            var flushDate = Date()
            if isSuspended {
                if let suspendedAt {
                    flushDate = suspendedAt
                }
                isSuspended = false
                suspendedAt = nil
                runtime?.linux?.resume()
                auxiliaryRuntime?.resume()
            }
            if wasInBackground {
                enqueuePowerUsageFlush(isBackground: true, at: flushDate)
            }
        }

        private func suspendRuntimeIfNeeded() {
            guard !isSuspended else { return }
            isSuspended = true
            suspendedAt = Date()
            runtime?.linux?.suspend()
            auxiliaryRuntime?.suspend()
        }

        private func endBackgroundTaskIfNeeded() {
            guard backgroundTaskID != .invalid else { return }
            let id = backgroundTaskID
            backgroundTaskID = .invalid
            UIApplication.shared.endBackgroundTask(id)
        }
    #endif
}
