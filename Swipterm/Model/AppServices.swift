import Foundation

final class AppServices {
    nonisolated(unsafe) weak static var shared: AppServices?

    nonisolated let traces = TraceStore()
    nonisolated let operations: OperationRegistry
    let tasks = OperationTaskRegistry()
    let settings: AppSettings
    let location: HostLocation
    let audio = HostAudio()
    let pasteStaging = HostPasteStaging()
    let fonts: ImportedFontStore
    let catalog = LinuxDistributionCatalogStore()
    let containers: ContainerStore
    let powerUsage: PowerUsageStore
    let portForwarding: PortForwardingStore
    let hostMounts: HostMountStore
    let system: ContainerSystem
    let host: AppHostIntegration
    private(set) var sessionManager: TerminalSessionManager!
    #if DEBUG || SIDELOAD
        let jit: JITController
        let xcode: XcodeStore
        let devices: DeviceStore
        let certificates: DeveloperCertificateStore
    #endif

    #if JAILBREAK || DEBUG
        private var commandLine: CommandLineServer?
    #endif

    init() throws {
        let registry = OperationRegistry()
        CoreOperations.registerAll(on: registry)
        ContainerOperations.registerAll(on: registry)
        SystemOperations.registerAll(on: registry)
        TerminalOperations.registerAll(on: registry)
        #if DEBUG || SIDELOAD
            DarwinOperations.registerAll(on: registry)
        #endif
        operations = registry

        let database = try AppDatabase.queue
        let preferences = PreferenceStore(database: database)
        settings = AppSettings(store: preferences)
        location = HostLocation(settings: settings)
        fonts = ImportedFontStore(settings: settings)
        containers = ContainerStore(preferences: preferences, database: database)
        powerUsage = PowerUsageStore(database: database)
        portForwarding = PortForwardingStore(database: database)
        hostMounts = try HostMountStore(database: database)
        #if DEBUG || SIDELOAD
            certificates = .shared
            jit = JITController(store: preferences)
            xcode = XcodeStore(containers: containers)
            devices = DeviceStore(xcode: xcode)
        #endif
        let clipboard = HostClipboard()
        #if DEBUG || SIDELOAD
            host = AppHostIntegration(
                store: containers,
                settings: settings,
                fonts: fonts,
                location: location,
                audio: audio,
                jit: jit,
                xcode: xcode,
                devices: devices,
                hostMounts: hostMounts,
                clipboard: clipboard,
                pasteStaging: pasteStaging,
                catalog: catalog,
                powerUsage: powerUsage
            )
        #else
            host = AppHostIntegration(
                store: containers,
                settings: settings,
                fonts: fonts,
                location: location,
                audio: audio,
                hostMounts: hostMounts,
                clipboard: clipboard,
                pasteStaging: pasteStaging,
                catalog: catalog,
                powerUsage: powerUsage
            )
        #endif
        system = try ContainerSystem(
            store: containers,
            location: location,
            powerUsage: powerUsage,
            portForwarding: portForwarding,
            usb: USBStore(database: database, preferences: preferences),
            host: host
        )
        let sessionManager = TerminalSessionManager(services: self)
        self.sessionManager = sessionManager
        host.sessionManager = sessionManager
        host.services = self
        Self.shared = self
        #if JAILBREAK || DEBUG
            commandLine = CommandLineServer(services: self)
        #endif
    }

    func commands(caller: HostCommands.Caller) -> HostCommands {
        HostCommands(services: self, caller: caller)
    }

    @discardableResult
    func launchTask<Value: Sendable>(
        id: String = UUID().uuidString.lowercased(),
        kind: String,
        title: String,
        target: String? = nil,
        isRetryable: Bool = true,
        onStateChange: (@MainActor (OperationTask) -> Void)? = nil,
        onCancel: (@MainActor (Task<Void, Never>?) -> Void)? = nil,
        operation: @escaping @MainActor @Sendable (OperationTaskContext) async throws -> Value
    ) -> OperationTaskHandle<Value> {
        tasks.launch(
            id: id,
            kind: kind,
            title: title,
            target: target,
            isRetryable: isRetryable,
            traces: traces,
            onStateChange: onStateChange,
            onCancel: onCancel,
            operation: operation
        )
    }

    nonisolated func perform<Op: AppOperation>(
        _: Op.Type,
        input: Op.Input,
        prompt: (any PromptChannel)? = nil,
        origin: OperationOrigin = .gui
    ) async throws -> Op.Output {
        let activePrompt = prompt ?? GUIPromptChannel()
        return try await traces.execute(
            operation: Op.id,
            origin: origin.rawValue,
            inputs: Op.traceInputs(for: input),
            recordsTrace: Op.recordsTrace,
            statusOverride: { $0.exitStatus == 0 ? .succeeded : .failed }
        ) {
            let context = OperationContext(
                services: self,
                origin: origin,
                prompt: activePrompt,
                invocation: nil,
                outputFormat: .text
            )
            return try await Op.perform(input, context: context)
        }
    }

    nonisolated func perform<Op: AppOperation>(
        _ operation: Op.Type,
        prompt: (any PromptChannel)? = nil,
        origin: OperationOrigin = .gui
    ) async throws -> Op.Output where Op.Input == EmptyInput {
        try await perform(operation, input: EmptyInput(), prompt: prompt, origin: origin)
    }

    nonisolated func runCommand(_ invocation: HostCommands.Invocation) async -> Int32 {
        let caller: HostCommands.Caller = switch invocation.origin {
        case .guest: .guest
        case .host: .host
        }
        do {
            #if !SWIPTERM_STORE_SCREENSHOTS || !targetEnvironment(simulator)
                let first = invocation.arguments.first
                let allowsUnbootstrapped = first == nil
                    || first == "-h"
                    || first == "--help"
                    || first == "help"
                    || first == "__complete"
                    || first == "completion"
                    || first == "trace"
                if allowsUnbootstrapped {
                    try? await bootstrap()
                } else {
                    try await bootstrap()
                }
            #endif
            let dispatcher = await MainActor.run { commands(caller: caller) }
            return try await dispatcher.run(invocation)
        } catch POSIXError.EPIPE {
            return 1
        } catch {
            return await invocation.standardError.report(error, for: "swipterm")
        }
    }

    #if !SWIPTERM_STORE_SCREENSHOTS || !targetEnvironment(simulator)
        private var bootstrapping: Task<Void, any Error>?

        func bootstrap() async throws {
            if let bootstrapping {
                return try await bootstrapping.value
            }
            let task = Task {
                async let jobs = containers.load()
                #if DEBUG || SIDELOAD
                    system.onWillBoot = jit.willBoot
                    await certificates.refresh()
                #endif
                try? await fonts.bootstrap()
                try await system.bootstrap(jobs: jobs)
                await system.waitWhile { system.state == .checking }
            }
            bootstrapping = task
            do {
                try await task.value
            } catch {
                bootstrapping = nil
                throw error
            }
        }
    #endif
}
