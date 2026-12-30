import Foundation
import SwiptermKit
import UniformTypeIdentifiers

nonisolated enum ContainerOperations {
    static func registerAll(on registry: OperationRegistry) {
        registry.register(RestartOperation.self)
        registry.registerGroup(CLIGroupSpec(
            path: ["container"],
            summary: "Manage containers",
            defaultSubcommand: "list"
        ))
        registry.register(ContainerListOperation.self)
        registry.register(ContainerInspectOperation.self)
        registry.register(ContainerCatalogOperation.self)
        registry.register(ContainerCreateOperation.self)
        registry.register(ContainerImportOperation.self)
        registry.register(ContainerExportOperation.self)
        registry.register(ContainerMigrateOperation.self)
        registry.registerGroup(CLIGroupSpec(
            path: ["container", "creation"],
            aliases: ["creations"],
            summary: "Manage container creation and import tasks",
            defaultSubcommand: "list"
        ))
        registry.register(ContainerCreationListOperation.self)
        registry.register(ContainerCreationShowOperation.self)
        registry.register(ContainerCreationLogsOperation.self)
        registry.register(ContainerCreationWaitOperation.self)
        registry.register(ContainerCreationRetryOperation.self)
        registry.register(ContainerCreationCancelOperation.self)
        registry.register(ContainerSwitchOperation.self)
        registry.register(ContainerRestartOperation.self)
        registry.register(ContainerStopOperation.self)
        registry.register(ContainerShutdownOperation.self)
        registry.register(ContainerRecoverOperation.self)
        registry.register(ContainerKernelOperation.self)
        registry.register(ContainerDeleteOperation.self)
        registry.register(ContainerCheckOperation.self)
        registry.register(ContainerDiskMountOperation.self)
        registry.register(ContainerDiskUnmountOperation.self)
        registry.register(ContainerChrootOperation.self)
    }
}

nonisolated struct ContainerBootFailureSnapshot: Codable, Sendable, Equatable {
    let platform: String
    let message: String
    let stoppedAfterStartup: Bool
    let kernelAlternatives: [String]

    init(_ failure: ContainerSystem.BootFailure) {
        platform = failure.platform.rawValue
        message = failure.message
        stoppedAfterStartup = failure.stoppedAfterStartup
        kernelAlternatives = failure.kernelAlternatives.map(\.cliName)
    }
}

nonisolated struct ContainerSummarySnapshot: Codable, Sendable, Equatable {
    let id: String
    let shortID: String
    let name: String
    let platform: String
    let distribution: String?
    let fileSystem: String?
    let kernel: String?
    let defaultUser: String
    let installedAt: Date
    let isActive: Bool
    let status: String
    let mountPath: String?
    let isReadOnlyMount: Bool?
    let needsFileSystemMigration: Bool
    let dataSizeBytes: Int64?
}

nonisolated struct ContainerCreationSnapshot: Codable, Sendable, Equatable {
    let id: String
    let shortID: String
    let name: String
    let kind: String
    let status: String
    let attempt: Int
    let progress: Double?
    let step: String?
    let taskID: String?
    let errorMessage: String?
}

private nonisolated enum ContainerCompletionHelpers {
    static func allContainers(
        linuxOnly: Bool = false,
        excludeActive: Bool = false,
        fakefsOnly: Bool = false
    ) -> CLICompletion {
        .dynamic { context in
            let items = await MainActor.run {
                let store = context.services.containers
                return store.containers.compactMap { container -> (String, String)? in
                    if excludeActive, container.id == store.activeContainerID {
                        return nil
                    }
                    if linuxOnly, !container.metadata.platform.hasDisk {
                        return nil
                    }
                    if fakefsOnly, container.metadata.macOSFileSystem != .fakefs {
                        return nil
                    }
                    let label = container.metadata.linux?.distribution?.displayName ?? container.metadata.platform.displayName
                    return (container.metadata.name, label)
                }
            }
            return items.filter { $0.0.hasPrefix(context.current) }
        }
    }

    static func creations(failedOnly: Bool = false, runningOnly: Bool = false) -> CLICompletion {
        .dynamic { context in
            let items = await MainActor.run {
                context.services.containers.creations.compactMap { creation -> (String, String)? in
                    switch creation.state {
                    case .running where failedOnly:
                        return nil
                    case .failed where runningOnly:
                        return nil
                    case .running:
                        return (String(creation.id.prefix(8)), "\(creation.name) [initializing]")
                    case .failed:
                        return (String(creation.id.prefix(8)), "\(creation.name) [failed]")
                    case .canceled, .finished:
                        return nil
                    }
                }
            }
            return ([("last", "Most recent creation")] + items).filter { $0.0.hasPrefix(context.current) }
        }
    }

    static func kernelsForContainer(containerWordIndex: Int?) -> CLICompletion {
        .dynamic { context in
            let targetID: String? = await MainActor.run {
                let store = context.services.containers
                if let containerWordIndex {
                    let positionals = context.words.dropLast().filter { !$0.hasPrefix("-") }
                    if positionals.indices.contains(containerWordIndex),
                       let resolved = try? store.resolve(positionals[containerWordIndex]),
                       resolved.metadata.platform.hasDisk
                    {
                        return resolved.id
                    }
                    return nil
                }
                guard let active = store.activeContainer, active.metadata.platform.hasDisk else { return nil }
                return active.id
            }
            var candidates: [(value: String, description: String)] = [
                ("swipterm", "Swipterm built-in kernel"),
            ]
            if let targetID {
                let releases = (try? await ContainerStore.installedKernels(for: targetID)) ?? []
                if !releases.isEmpty {
                    candidates.append(("container", "Latest installed kernel"))
                    candidates.append(contentsOf: releases.map { (value: $0, description: "Installed kernel") })
                }
            } else {
                candidates.append(("container", "Latest installed kernel"))
            }
            return candidates.filter { $0.value.hasPrefix(context.current) }
        }
    }

    @MainActor
    static func makeContainerSummary(
        _ container: Container,
        store: ContainerStore,
        systemState: ContainerSystem.State,
        dataSizeBytes: Int64? = nil
    ) -> ContainerSummarySnapshot {
        let isActive = container.id == store.activeContainerID
        let occupancy = store.occupancy(of: container.id)
        let status: String
        var mountPath: String?
        var isReadOnlyMount: Bool?
        if isActive {
            switch systemState {
            case .running:
                status = "active"
            case .booting:
                status = "active (booting)"
            case .halted:
                status = "active (halted)"
            case .failed:
                status = "active (failed)"
            case .shuttingDown:
                status = "active (shutting down)"
            case .checking:
                status = "active (checking)"
            case .setup:
                status = "active"
            }
        } else {
            switch occupancy {
            case let .mounted(path, readOnly):
                status = "mounted \(readOnly ? "ro" : "rw") \(path)"
                mountPath = path
                isReadOnlyMount = readOnly
            case .entered:
                status = "in use"
            case .exporting:
                status = "exporting"
            case .converting:
                status = "converting"
            case nil:
                status = "stopped"
            }
        }
        let resolvedStatus: String
        if isActive, let occupancy {
            resolvedStatus = switch occupancy {
            case .exporting: "exporting"
            case .converting: "converting"
            default: status
            }
        } else {
            resolvedStatus = status
        }
        return ContainerSummarySnapshot(
            id: container.id,
            shortID: String(container.id.prefix(8)),
            name: container.metadata.name,
            platform: container.metadata.platform.rawValue,
            distribution: container.metadata.linux?.distributionID,
            fileSystem: container.metadata.macOSFileSystem?.rawValue,
            kernel: container.metadata.linux?.effectiveKernel.cliName,
            defaultUser: container.metadata.defaultUser,
            installedAt: container.metadata.installedAt,
            isActive: isActive,
            status: resolvedStatus,
            mountPath: mountPath,
            isReadOnlyMount: isReadOnlyMount,
            needsFileSystemMigration: container.metadata.macOSFileSystem == .fakefs,
            dataSizeBytes: dataSizeBytes
        )
    }

    @MainActor
    static func makeCreationSummary(_ creation: ContainerCreation) -> ContainerCreationSnapshot {
        let status: String
        let errorMessage: String?
        switch creation.state {
        case .running:
            status = "running"
            errorMessage = nil
        case let .failed(message):
            status = "failed"
            errorMessage = message
        case .canceled:
            status = "canceled"
            errorMessage = nil
        case .finished:
            status = "succeeded"
            errorMessage = nil
        }
        return ContainerCreationSnapshot(
            id: creation.id,
            shortID: String(creation.id.prefix(8)),
            name: creation.name,
            kind: creation.isImport ? "import" : "create",
            status: status,
            attempt: creation.attempt,
            progress: creation.operationTask?.progress,
            step: creation.operationTask?.step,
            taskID: creation.operationTask?.id,
            errorMessage: errorMessage
        )
    }

    @MainActor
    static func resolveCreation(_ reference: String, in store: ContainerStore) throws -> ContainerCreation {
        if reference == "last" || reference == "latest" {
            guard let last = store.creations.last else {
                throw OperationError(.notFound, "no active or failed container creations")
            }
            return last
        }
        let lowered = reference.lowercased()
        if let exact = store.creations.first(where: { $0.id.lowercased() == lowered }) {
            return exact
        }
        let byName = store.creations.filter { $0.name == reference }
        if let single = byName.first, byName.count == 1 {
            return single
        }
        let matches = byName.isEmpty
            ? store.creations.filter { $0.id.lowercased().hasPrefix(lowered) }
            : byName
        guard let first = matches.first else {
            throw OperationError(.notFound, "no container creation matching: \(reference)")
        }
        guard matches.count == 1 else {
            let ids = matches.map { String($0.id.prefix(8)) }.joined(separator: ", ")
            throw OperationError(.ambiguous, "creation \(reference) is ambiguous; use an ID: \(ids)")
        }
        return first
    }

    static func parseKernelSelection(_ raw: String, installedKernels: [String], containerName: String) throws -> ContainerKernel {
        if raw == "swipterm" {
            return .swipterm
        }
        if raw == "container" {
            guard !installedKernels.isEmpty else {
                throw OperationError(
                    code: "missing_kernel",
                    "no Linux kernel is installed in \(containerName)"
                )
            }
            return .container
        }
        guard installedKernels.contains(raw) else {
            throw OperationError(
                .notFound,
                "kernel \(raw) is not installed in \(containerName)"
            )
        }
        return .release(raw)
    }

    static func stageInputArchive(
        source: String,
        invocation: HostCommands.Invocation,
        prefix: String
    ) async throws -> (url: URL, temporaryDirectory: URL?) {
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(prefix, isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        if source == "-" {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            let target = stagingDir.appendingPathComponent("stdin.tar")
            FileManager.default.createFile(atPath: target.path, contents: nil)
            let handle = try FileHandle(forWritingTo: target)
            var total = 0
            do {
                while let chunk = try await invocation.standardInput.read() {
                    if !chunk.isEmpty {
                        try handle.write(contentsOf: chunk)
                        total += chunk.count
                    }
                }
                try handle.close()
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: stagingDir)
                throw error
            }
            guard total > 0 else {
                try? FileManager.default.removeItem(at: stagingDir)
                throw OperationError(.invalidArgument, "standard input archive is empty")
            }
            return (target, stagingDir)
        }

        let resolvedPath = invocation.path(source)
        guard let fileType = try await invocation.fileSystem.fileType(at: resolvedPath) else {
            throw OperationError(.notFound, "\(source): No such file or directory")
        }
        guard fileType != .directory else {
            throw OperationError(.invalidArgument, "\(source): Is a directory")
        }
        if let hostURL = try await invocation.fileSystem.hostURL(for: resolvedPath, writable: false, followingLast: true) {
            return (hostURL, nil)
        }
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedFile = stagingDir.appendingPathComponent((resolvedPath as NSString).lastPathComponent)
        do {
            try await invocation.fileSystem.copyToHost(resolvedPath, to: stagedFile)
            return (stagedFile, stagingDir)
        } catch {
            try? FileManager.default.removeItem(at: stagingDir)
            throw error
        }
    }

    static func awaitCreationOnCLI(
        _ creation: ContainerCreation,
        context: OperationContext
    ) async throws -> Container {
        if context.outputFormat == .text, let invocation = context.invocation {
            let stateBox = CancellationFlagBox()
            let finalState = try await showCreationConsole(creation, invocation: invocation, stateBox: stateBox)
            switch finalState {
            case let .finished(container):
                return container
            case let .failed(message):
                if stateBox.wasInterrupted {
                    await MainActor.run { creation.cancel() }
                    throw CancellationError()
                }
                let shortID = String(creation.id.prefix(8))
                throw OperationError(
                    .executionFailed,
                    "\(message)\nCreation task \(shortID) preserved; retry with 'swipterm container creation retry \(shortID)' or cancel with 'swipterm container creation cancel \(shortID)'."
                )
            case .canceled, .running:
                throw CancellationError()
            }
        }
        let stateBox = CancellationFlagBox()
        do {
            return try await withTaskCancellationHandler {
                try await creation.waitForContainer()
            } onCancel: {
                stateBox.markInterrupted()
                Task { @MainActor in
                    creation.cancel()
                }
            }
        } catch {
            if stateBox.wasInterrupted {
                await MainActor.run { creation.cancel() }
                throw CancellationError()
            }
            throw error
        }
    }

    @MainActor
    private static func showCreationConsole(
        _ creation: ContainerCreation,
        invocation: HostCommands.Invocation,
        stateBox: CancellationFlagBox
    ) async throws -> ContainerCreation.State {
        try await invocation.show(creation.console) {
            await withTaskCancellationHandler {
                await creation.completion()
            } onCancel: {
                stateBox.markInterrupted()
                Task { @MainActor in
                    creation.cancel()
                }
            }
        }
    }
}

private final nonisolated class CancellationFlagBox: @unchecked Sendable {
    private let lock = NSLock()
    private var interrupted = false

    var wasInterrupted: Bool {
        lock.withLock { interrupted }
    }

    func markInterrupted() {
        lock.withLock { interrupted = true }
    }
}

nonisolated struct ContainerLifecycleOutput: OperationOutput, Equatable {
    let state: String
    let activeContainerID: String?
    let activeContainerName: String?
    var textSummary: String = ""

    private enum CodingKeys: String, CodingKey {
        case state
        case activeContainerID
        case activeContainerName
    }

    func renderText(context _: OperationTextContext) -> String {
        textSummary
    }
}

nonisolated struct RestartOperation: AppOperation {
    static let id = "container.restart"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["restart"],
        summary: "Restart the active container",
        options: [
            CLIOption(
                short: "k",
                long: "kernel",
                kind: .value(placeholder: "<kernel>"),
                description: "Boot with a specific Linux kernel",
                completion: ContainerCompletionHelpers.kernelsForContainer(containerWordIndex: nil)
            ),
            CLIOption(long: "persist-kernel", kind: .flag, description: "Save --kernel as the container's configured kernel"),
            CLIOption(long: "no-wait", kind: .flag, description: "Do not wait for boot completion"),
        ]
    )

    struct Input: Sendable {
        var kernelName: String?
        var kernel: ContainerKernel?
        var persistKernel = false
        var wait: Bool?

        init(kernelName: String? = nil, kernel: ContainerKernel? = nil, persistKernel: Bool = false, wait: Bool? = nil) {
            self.kernelName = kernelName
            self.kernel = kernel
            self.persistKernel = persistKernel
            self.wait = wait
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("persist_kernel", .bool(input.persistKernel)),
        ]
        if let kernel = input.kernel?.cliName ?? input.kernelName {
            attrs.append(TraceAttribute("kernel", .string(kernel)))
        }
        if let wait = input.wait {
            attrs.append(TraceAttribute("wait", .bool(wait)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(
            kernelName: parsed.value("kernel"),
            persistKernel: parsed.flag("persist-kernel"),
            wait: parsed.flag("no-wait") ? false : nil
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> ContainerLifecycleOutput {
        let active = await MainActor.run { context.services.containers.activeContainer }
        if let active {
            context.target("container", id: active.id, name: active.metadata.name)
        }
        var resolvedKernel = input.kernel
        if let rawKernel = input.kernelName {
            guard let active else {
                throw ContainerError.noMachine
            }
            guard var linux = active.metadata.linux else {
                throw OperationError(.unsupportedPlatform, "--kernel requires a Linux container")
            }
            let installed = try await ContainerStore.installedKernels(for: active.id)
            let selected = try ContainerCompletionHelpers.parseKernelSelection(
                rawKernel,
                installedKernels: installed,
                containerName: active.metadata.name
            )
            resolvedKernel = selected
            if input.persistKernel {
                linux.kernel = selected
                var updated = active
                updated.metadata.configuration = .linux(linux)
                try await MainActor.run {
                    try context.services.containers.update(updated)
                }
            }
        } else if input.persistKernel, let selected = resolvedKernel {
            guard let active, var linux = active.metadata.linux else {
                throw OperationError(.unsupportedPlatform, "--persist-kernel requires a Linux container")
            }
            linux.kernel = selected
            var updated = active
            updated.metadata.configuration = .linux(linux)
            try await MainActor.run {
                try context.services.containers.update(updated)
            }
        }

        if let active, active.metadata.platform == .macOS {
            try await context.services.system.validateMacOSPreconditions()
        }

        let kernelToBoot = resolvedKernel
        await MainActor.run {
            context.services.system.restart(kernel: kernelToBoot)
        }

        let shouldWait = input.wait ?? (context.origin == .host)
        context.decision("wait_for_boot", outcome: shouldWait ? "true" : "false")
        if shouldWait {
            _ = try await context.span("wait_for_boot", layer: "system") {
                try await context.services.system.bootedRuntime()
            }
        }

        return await MainActor.run {
            let current = context.services.containers.activeContainer
            return ContainerLifecycleOutput(
                state: context.services.system.state.statusName,
                activeContainerID: current?.id,
                activeContainerName: current?.metadata.name
            )
        }
    }
}

nonisolated struct ContainerRestartOperation: AppOperation {
    static let id = "container.restart_subcommand"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "restart"],
        summary: "Restart the active container",
        options: RestartOperation.cli!.options
    )

    static func traceInputs(for input: RestartOperation.Input) -> [TraceAttribute] {
        RestartOperation.traceInputs(for: input)
    }

    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> RestartOperation.Input {
        try await RestartOperation.parseInput(parsed, context: context)
    }

    static func perform(_ input: RestartOperation.Input, context: OperationContext) async throws -> ContainerLifecycleOutput {
        try await RestartOperation.perform(input, context: context)
    }
}

nonisolated struct ContainerListOperation: AppOperation {
    static let id = "container.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "list"],
        aliases: ["ls"],
        summary: "List containers and runtime status",
        options: [
            CLIOption(short: "s", long: "size", kind: .flag, description: "Calculate disk usage for each container"),
        ]
    )

    struct Input: Sendable {
        var includeSizes = false

        init(includeSizes: Bool = false) {
            self.includeSizes = includeSizes
        }
    }

    struct Output: OperationOutput, Equatable {
        let systemState: String
        let activeContainerID: String?
        let activeContainerName: String?
        let bootFailure: ContainerBootFailureSnapshot?
        let needsFileSystemMigration: Bool
        let containers: [ContainerSummarySnapshot]
        let creations: [ContainerCreationSnapshot]
        var includesSizes = false

        private enum CodingKeys: String, CodingKey {
            case systemState
            case activeContainerID
            case activeContainerName
            case bootFailure
            case needsFileSystemMigration
            case containers
            case creations
        }

        func renderText(context _: OperationTextContext) -> String {
            var rows: [[String]] = includesSizes
                ? [["NAME", "STATUS", "SYSTEM", "SIZE", "ID"]]
                : [["NAME", "STATUS", "SYSTEM", "ID"]]
            for container in containers {
                let systemLabel = container.distribution ?? container.platform
                if includesSizes {
                    let sizeLabel = container.dataSizeBytes.map { ConsoleFormat.size($0) } ?? "-"
                    rows.append([container.name, container.status, systemLabel, sizeLabel, container.shortID])
                } else {
                    rows.append([container.name, container.status, systemLabel, container.shortID])
                }
            }
            for creation in creations {
                let stateLabel = creation.status == "running" ? "initializing" : creation.status
                if includesSizes {
                    rows.append([creation.name, stateLabel, "-", "-", creation.shortID])
                } else {
                    rows.append([creation.name, stateLabel, "-", creation.shortID])
                }
            }
            var text = HostCommands.table(rows)
            if let bootFailure {
                let firstLine = bootFailure.message.split(whereSeparator: \.isNewline).first.map(String.init) ?? bootFailure.message
                text += "boot failure (\(bootFailure.platform)): \(firstLine)\n"
            }
            return text
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("include_sizes", .bool(input.includeSizes))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(includeSizes: parsed.flag("size"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let rawContainers = await MainActor.run { context.services.containers.containers }
        var sizes: [String: Int64] = [:]
        if input.includeSizes, !rawContainers.isEmpty {
            sizes = await context.span("calculate_data_sizes", layer: "store") {
                await Task.detached(priority: .utility) {
                    var result: [String: Int64] = [:]
                    for container in rawContainers {
                        if let bytes = try? ContainerStore.dataSize(of: container) {
                            result[container.id] = bytes
                        }
                    }
                    return result
                }.value
            }
        }
        let computedSizes = sizes
        return await MainActor.run {
            let store = context.services.containers
            let system = context.services.system
            let bootFailure: ContainerBootFailureSnapshot? = if case let .failed(failure) = system.state {
                ContainerBootFailureSnapshot(failure)
            } else {
                nil
            }
            let summaries = store.containers.map { container in
                ContainerCompletionHelpers.makeContainerSummary(
                    container,
                    store: store,
                    systemState: system.state,
                    dataSizeBytes: input.includeSizes ? computedSizes[container.id] : nil
                )
            }
            let creationSummaries = store.creations.map(ContainerCompletionHelpers.makeCreationSummary)
            return Output(
                systemState: system.state.statusName,
                activeContainerID: store.activeContainerID,
                activeContainerName: store.activeContainer?.metadata.name,
                bootFailure: bootFailure,
                needsFileSystemMigration: store.needsFileSystemMigration,
                containers: summaries,
                creations: creationSummaries,
                includesSizes: input.includeSizes
            )
        }
    }
}

nonisolated struct ContainerInspectOperation: AppOperation {
    static let id = "container.inspect"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "inspect"],
        aliases: ["status", "info", "show"],
        summary: "Inspect runtime state or a container's configuration and disk usage",
        arguments: [
            CLIArgument("container", description: "Container name or ID (default: active container)", multiplicity: .optional, completion: ContainerCompletionHelpers.allContainers()),
        ]
    )

    struct Input: Sendable {
        var reference: String?

        init(reference: String? = nil) {
            self.reference = reference
        }
    }

    struct Output: OperationOutput, Equatable {
        let systemState: String
        let activeContainerID: String?
        let bootFailure: ContainerBootFailureSnapshot?
        let container: ContainerSummarySnapshot?
        let resolvedKernel: String?
        let installedKernels: [String]?
        let creations: [ContainerCreationSnapshot]

        func renderText(context _: OperationTextContext) -> String {
            var lines: [String] = []
            if let container {
                lines.append("name: \(container.name)")
                lines.append("id: \(container.id)")
                lines.append("platform: \(container.platform)")
                if let distribution = container.distribution {
                    lines.append("distribution: \(distribution)")
                }
                if let fileSystem = container.fileSystem {
                    lines.append("filesystem: \(fileSystem)")
                }
                lines.append("user: \(container.defaultUser)")
                lines.append("status: \(container.status)")
                if let bytes = container.dataSizeBytes {
                    lines.append("size: \(ConsoleFormat.size(bytes)) (\(bytes) bytes)")
                }
                if let resolvedKernel {
                    lines.append("kernel: \(resolvedKernel)")
                }
                if let installedKernels {
                    lines.append("installed kernels: \(installedKernels.isEmpty ? "none" : installedKernels.joined(separator: ", "))")
                }
            } else {
                lines.append("system state: \(systemState)")
                lines.append("active container: none")
                if !creations.isEmpty {
                    lines.append("creations: \(creations.map { "\($0.name) (\($0.status))" }.joined(separator: ", "))")
                }
            }
            if let bootFailure {
                lines.append("boot error (\(bootFailure.platform)): \(bootFailure.message)")
                if !bootFailure.kernelAlternatives.isEmpty {
                    lines.append("kernel alternatives: \(bootFailure.kernelAlternatives.joined(separator: ", "))")
                }
            }
            return lines.joined(separator: "\n")
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        input.reference.map { [TraceAttribute("container", .string($0))] } ?? []
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(reference: parsed.optionalPositional(0))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let target: Container? = try await MainActor.run {
            if let reference = input.reference {
                return try context.services.containers.resolve(reference)
            }
            return context.services.containers.activeContainer
        }
        var sizeBytes: Int64?
        var installedKernels: [String]?
        var resolvedKernel: String?
        if let target {
            context.target("container", id: target.id, name: target.metadata.name)
            sizeBytes = try await context.span("data_size", layer: "store") {
                try await Task.detached(priority: .utility) {
                    try ContainerStore.dataSize(of: target)
                }.value
            }
            if let linux = target.metadata.linux {
                let kernels = try await context.span("installed_kernels", layer: "store") {
                    try await ContainerStore.installedKernels(for: target.id)
                }
                installedKernels = kernels
                resolvedKernel = linux.effectiveKernel.resolved(in: kernels).cliName
            }
        }
        let finalSize = sizeBytes
        let finalKernels = installedKernels
        let finalKernel = resolvedKernel
        return await MainActor.run {
            let store = context.services.containers
            let system = context.services.system
            let bootFailure: ContainerBootFailureSnapshot? = if case let .failed(failure) = system.state {
                ContainerBootFailureSnapshot(failure)
            } else {
                nil
            }
            let summary = target.map {
                ContainerCompletionHelpers.makeContainerSummary($0, store: store, systemState: system.state, dataSizeBytes: finalSize)
            }
            return Output(
                systemState: system.state.statusName,
                activeContainerID: store.activeContainerID,
                bootFailure: bootFailure,
                container: summary,
                resolvedKernel: finalKernel,
                installedKernels: finalKernels,
                creations: store.creations.map(ContainerCompletionHelpers.makeCreationSummary)
            )
        }
    }
}

nonisolated struct ContainerCatalogOperation: AppOperation {
    static let id = "container.catalog"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "catalog"],
        aliases: ["distributions"],
        summary: "List supported Linux distributions or available versions",
        arguments: [
            CLIArgument(
                "distribution",
                description: "Linux distribution ID",
                multiplicity: .optional,
                completion: .values(LinuxDistribution.allCases.map { ($0.rawValue, $0.displayName) })
            ),
        ]
    )

    struct Input: Sendable {
        var distribution: LinuxDistribution?

        init(distribution: LinuxDistribution? = nil) {
            self.distribution = distribution
        }
    }

    struct DistributionEntry: Codable, Sendable, Equatable {
        let id: String
        let name: String
        let kernelSource: String
    }

    struct ReleaseEntry: Codable, Sendable, Equatable {
        let id: String
        let version: String
        let title: String
        let serial: String
        let channel: String?
        let isRecommended: Bool
    }

    enum Output: OperationOutput, Equatable {
        case distributions([DistributionEntry])
        case releases(distribution: String, defaultReleaseID: String?, releases: [ReleaseEntry])

        private enum CodingKeys: String, CodingKey {
            case distribution
            case defaultReleaseID
            case releases
        }

        func encode(to encoder: any Encoder) throws {
            switch self {
            case let .distributions(entries):
                var single = encoder.singleValueContainer()
                try single.encode(entries)
            case let .releases(distribution, defaultID, releases):
                var keyed = encoder.container(keyedBy: CodingKeys.self)
                try keyed.encode(distribution, forKey: .distribution)
                try keyed.encodeIfPresent(defaultID, forKey: .defaultReleaseID)
                try keyed.encode(releases, forKey: .releases)
            }
        }

        func renderText(context _: OperationTextContext) -> String {
            switch self {
            case let .distributions(entries):
                var rows = [["ID", "NAME", "KERNEL"]]
                for entry in entries {
                    rows.append([entry.id, entry.name, entry.kernelSource])
                }
                return HostCommands.table(rows)
            case let .releases(_, _, releases):
                guard !releases.isEmpty else { return "" }
                var rows = [["VERSION", "TITLE", "CHANNEL", "DEFAULT"]]
                for release in releases {
                    rows.append([
                        release.version,
                        release.title,
                        release.channel ?? "stable",
                        release.isRecommended ? "yes" : "",
                    ])
                }
                return HostCommands.table(rows)
            }
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        input.distribution.map { [TraceAttribute("distribution", .string($0.rawValue))] } ?? []
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        guard let raw = parsed.optionalPositional(0) else {
            return Input(distribution: nil)
        }
        guard let distribution = LinuxDistribution(rawValue: raw) else {
            let available = LinuxDistribution.allCases.map(\.rawValue).joined(separator: ", ")
            throw OperationError(.invalidArgument, "unknown distribution: \(raw); available: \(available)")
        }
        return Input(distribution: distribution)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        guard let distribution = input.distribution else {
            return .distributions(LinuxDistribution.allCases.map {
                DistributionEntry(id: $0.rawValue, name: $0.displayName, kernelSource: $0.kernelSource.rawValue)
            })
        }
        await context.span("catalog.load", layer: "catalog") {
            await context.services.catalog.loadIfNeeded(for: distribution)
        }
        let (state, releases, defaultRelease) = await MainActor.run {
            (
                context.services.catalog.loadState(for: distribution),
                context.services.catalog.releases(for: distribution),
                context.services.catalog.defaultRelease(for: distribution)
            )
        }
        if case let .failed(message) = state {
            throw OperationError(.networkError, "cannot load versions of \(distribution.rawValue): \(message)")
        }
        return .releases(
            distribution: distribution.rawValue,
            defaultReleaseID: defaultRelease?.id,
            releases: releases.map {
                ReleaseEntry(
                    id: $0.id,
                    version: $0.releaseKey,
                    title: $0.displayTitle,
                    serial: $0.buildSerial,
                    channel: $0.channel?.rawValue,
                    isRecommended: $0.id == defaultRelease?.id
                )
            }
        )
    }
}

nonisolated struct ContainerCreateOperation: AppOperation {
    static let id = "container.create"

    private static let sshAuthentications: [(name: String, value: SSHAuthentication)] = [
        ("password", .password),
        ("public-key", .publicKey),
        ("both", .passwordAndPublicKey),
    ]

    private static func selectedPlatform(in words: [String]) -> ContainerPlatform {
        for (index, word) in words.enumerated() {
            if word == "--platform", index + 1 < words.count,
               let match = ContainerPlatform.available.first(where: { $0.rawValue == words[index + 1] })
            {
                return match
            }
            if word.hasPrefix("--platform="),
               let match = ContainerPlatform.available.first(where: { $0.rawValue == String(word.dropFirst("--platform=".count)) })
            {
                return match
            }
        }
        return .linux
    }

    static let cli: CLICommandSpec? = {
        var options: [CLIOption] = [
            CLIOption(long: "blank", kind: .flag, description: "An empty disk to install a system on", helpDetails: " (default)", section: "sources"),
            CLIOption(
                long: "distribution",
                kind: .value(placeholder: "<id>"),
                description: "A Linux distribution",
                section: "sources",
                completion: .values(LinuxDistribution.allCases.map { ($0.rawValue, $0.displayName) })
            ),
            CLIOption(
                long: "version",
                kind: .value(placeholder: "<version>"),
                description: "Version of the distribution",
                helpDetails: " (default: recommended)",
                section: "sources",
                completion: .dynamic { context in
                    var distroName: String?
                    for (idx, word) in context.words.enumerated() {
                        if word == "--distribution", idx + 1 < context.words.count {
                            distroName = context.words[idx + 1]
                        } else if word.hasPrefix("--distribution=") {
                            distroName = String(word.dropFirst("--distribution=".count))
                        }
                    }
                    guard let distroName, let distro = LinuxDistribution(rawValue: distroName) else { return [] }
                    await context.services.catalog.loadIfNeeded(for: distro)
                    let releases = await MainActor.run { context.services.catalog.releases(for: distro) }
                    return releases
                        .map { ($0.releaseKey, $0.displayTitle) }
                        .filter { $0.0.hasPrefix(context.current) }
                }
            ),
            CLIOption(long: "file", kind: .value(placeholder: "<archive>"), description: "A local root file system or OCI archive (or '-' for stdin)", section: "sources", completion: .hostFiles()),
            CLIOption(long: "url", kind: .value(placeholder: "<url>"), description: "A remote root file system or container image archive", section: "sources"),
            CLIOption(long: "image", kind: .value(placeholder: "<reference>"), description: "A container image in a registry", section: "sources"),
        ]
        if ContainerPlatform.available.count > 1 {
            options.append(CLIOption(
                long: "platform",
                kind: .value(placeholder: "<platform>"),
                description: "Platform of the container",
                helpDetails: ": \(ContainerPlatform.available.map(\.rawValue).joined(separator: ", ")) (default: linux)",
                section: "options",
                completion: .values(ContainerPlatform.available.map { ($0.rawValue, $0.displayName) })
            ))
        }
        options.append(contentsOf: [
            CLIOption(
                long: "kernel",
                kind: .value(placeholder: "<kernel>"),
                description: "Kernel to boot",
                helpDetails: ": swipterm, container (default: swipterm)",
                section: "options",
                completion: .values([("swipterm", "Swipterm kernel"), ("container", "Container kernel")])
            ),
            CLIOption(long: "user", kind: .value(placeholder: "<name>"), description: "Default user (Linux default: root; required on macOS)", section: "options"),
            CLIOption(long: "password", kind: .value(placeholder: "<password>"), description: "Password of the default user", section: "options", isSecret: true),
            CLIOption(short: "d", long: "detach", kind: .flag, description: "Start creation in the background and return its task ID", section: "options"),
            CLIOption(
                long: "shell",
                kind: .value(placeholder: "<shell>"),
                description: "Login shell",
                section: "software",
                completion: .dynamic { context in
                    let target = selectedPlatform(in: context.words)
                    let shells = target == .macOS ? MacOSSoftware.shells : LoginShell.allCases
                    return shells.map { ($0.rawValue, $0.displayName) }.filter { $0.0.hasPrefix(context.current) }
                }
            ),
            CLIOption(
                long: "tool",
                kind: .repeatable(placeholder: "<tool>"),
                description: "Install a developer tool (repeatable)",
                section: "software",
                completion: .dynamic { context in
                    let target = selectedPlatform(in: context.words)
                    let tools = target == .macOS ? MacOSSoftware.developerTools : DeveloperTool.allCases
                    return tools.map { ($0.rawValue, $0.displayName(for: target)) }.filter { $0.0.hasPrefix(context.current) }
                }
            ),
            CLIOption(
                long: "agent",
                kind: .repeatable(placeholder: "<agent>"),
                description: "Install a coding agent (repeatable)",
                section: "software",
                completion: .dynamic { context in
                    let target = selectedPlatform(in: context.words)
                    let agents = target == .macOS ? MacOSSoftware.agents : CodingAgent.allCases
                    return agents.map { ($0.executableName, $0.displayName) }.filter { $0.0.hasPrefix(context.current) }
                }
            ),
            CLIOption(long: "ssh-port", kind: .value(placeholder: "<port>"), description: "Run an SSH server on a port (\(SSHServer.ports.lowerBound)-\(SSHServer.ports.upperBound))", section: "ssh"),
            CLIOption(
                long: "ssh-auth",
                kind: .value(placeholder: "<method>"),
                description: "SSH authentication method: password, public-key, both",
                section: "ssh",
                completion: .values(sshAuthentications.map { ($0.name, "SSH authentication") })
            ),
            CLIOption(long: "ssh-key", kind: .repeatable(placeholder: "<file>"), description: "Public key file to authorize (repeatable)", section: "ssh", completion: .hostFiles()),
        ])
        return CLICommandSpec(
            path: ["container", "create"],
            synopsisOverride: "<name> [options]",
            summary: "Create a container",
            options: options,
            arguments: [
                CLIArgument("name", description: "Container name"),
            ]
        )
    }()

    enum LinuxSourceInput: Sendable {
        case blank
        case distribution(name: String, version: String?, preselectedRelease: LinuxReleaseImage?)
        case localArchivePath(String)
        case localArchiveURL(URL)
        case remoteURL(String)
        case image(String)
    }

    struct SSHInput: Sendable {
        var portText: String?
        var authentication: SSHAuthentication?
        var keyFilePaths: [String] = []
        var inlineAuthorizedKeys: String?

        var isEnabled: Bool {
            portText != nil || authentication != nil || !keyFilePaths.isEmpty || (inlineAuthorizedKeys?.isEmpty == false)
        }
    }

    struct Input: Sendable {
        var name: String
        var platform: ContainerPlatform = .linux
        var linuxSource: LinuxSourceInput = .blank
        var kernel: ContainerKernel = .swipterm
        var user: String?
        var rejectExplicitRootOnLinux = false
        var password: String?
        var shell: LoginShell?
        var developerTools: [DeveloperTool] = []
        var agents: [CodingAgent] = []
        var ssh: SSHInput?
        var detach = false
    }

    enum Output: OperationOutput, Equatable {
        case blankCreated(ContainerSummarySnapshot)
        case created(ContainerSummarySnapshot)
        case detached(ContainerCreationSnapshot)

        func encode(to encoder: any Encoder) throws {
            var single = encoder.singleValueContainer()
            switch self {
            case let .blankCreated(summary), let .created(summary):
                try single.encode(summary)
            case let .detached(creation):
                try single.encode(creation)
            }
        }

        func renderText(context _: OperationTextContext) -> String {
            switch self {
            case let .blankCreated(summary):
                return """
                Created \(summary.name) with an empty disk.
                Install a system on it with: swipterm container mount --rw \(summary.name)
                Then check it with: swipterm container check \(summary.name)
                """
            case let .created(summary):
                return "Created \(summary.name) (\(summary.shortID))."
            case let .detached(creation):
                return "Started creating \(creation.name) (task \(creation.shortID))."
            }
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("name", .string(input.name)),
            TraceAttribute("platform", .string(input.platform.rawValue)),
            TraceAttribute("detach", .bool(input.detach)),
        ]
        if let user = input.user {
            attrs.append(TraceAttribute("user", .string(user)))
        }
        if input.password != nil {
            attrs.append(TraceAttribute("password", .redacted))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let name = try parsed.requiredPositional(0, name: "name")
        let platform: ContainerPlatform
        if let rawPlatform = parsed.value("platform") {
            guard let matched = ContainerPlatform.available.first(where: { $0.rawValue == rawPlatform }) else {
                throw OperationError(.invalidArgument, "unknown platform: \(rawPlatform)")
            }
            platform = matched
        } else {
            platform = .linux
        }

        var kernel: ContainerKernel = .swipterm
        if let rawKernel = parsed.value("kernel") {
            guard platform == .linux else {
                throw OperationError(.invalidArgument, "--kernel is only valid for Linux containers")
            }
            switch rawKernel {
            case "swipterm": kernel = .swipterm
            case "container": kernel = .container
            default: throw OperationError(.invalidArgument, "unknown kernel: \(rawKernel) (expected swipterm or container)")
            }
        }

        var shell: LoginShell?
        if let rawShell = parsed.value("shell") {
            guard let parsedShell = LoginShell(rawValue: rawShell) else {
                throw OperationError(.invalidArgument, "unknown shell: \(rawShell)")
            }
            shell = parsedShell
        }

        var tools: [DeveloperTool] = []
        for rawTool in parsed.values("tool") {
            guard let tool = DeveloperTool(rawValue: rawTool) else {
                throw OperationError(.invalidArgument, "unknown tool: \(rawTool)")
            }
            tools.append(tool)
        }

        var agents: [CodingAgent] = []
        for rawAgent in parsed.values("agent") {
            guard let agent = CodingAgent.allCases.first(where: { $0.executableName == rawAgent || $0.rawValue == rawAgent }) else {
                throw OperationError(.invalidArgument, "unknown agent: \(rawAgent)")
            }
            agents.append(agent)
        }

        var sshInput = SSHInput(portText: parsed.value("ssh-port"), keyFilePaths: parsed.values("ssh-key"))
        if let rawAuth = parsed.value("ssh-auth") {
            guard let method = sshAuthentications.first(where: { $0.name == rawAuth })?.value else {
                throw OperationError(.invalidArgument, "unknown SSH authentication: \(rawAuth)")
            }
            sshInput.authentication = method
        }

        let explicitBlank = parsed.flag("blank")
        let distro = parsed.value("distribution")
        let version = parsed.value("version")
        let localFile = parsed.value("file")
        let remoteURL = parsed.value("url")
        let image = parsed.value("image")

        let sourceCount = [
            explicitBlank ? "blank" : nil,
            distro,
            localFile,
            remoteURL,
            image,
        ].compactMap(\.self).count

        if platform == .macOS {
            if sourceCount > 0 || version != nil {
                throw OperationError(.invalidArgument, "Linux source options cannot be used with --platform macos")
            }
        } else if sourceCount > 1 {
            throw OperationError(.invalidArgument, "use only one of --blank, --distribution, --file, --url, and --image")
        }

        if version != nil, distro == nil {
            throw OperationError(.invalidArgument, "--version requires --distribution")
        }

        let linuxSource: LinuxSourceInput
        if let distro {
            linuxSource = .distribution(name: distro, version: version, preselectedRelease: nil)
        } else if let localFile {
            linuxSource = .localArchivePath(localFile)
        } else if let remoteURL {
            linuxSource = .remoteURL(remoteURL)
        } else if let image {
            linuxSource = .image(image)
        } else {
            linuxSource = .blank
        }

        return Input(
            name: name,
            platform: platform,
            linuxSource: linuxSource,
            kernel: kernel,
            user: parsed.value("user"),
            password: parsed.value("password"),
            shell: shell,
            developerTools: tools,
            agents: agents,
            ssh: sshInput.isEnabled ? sshInput : nil,
            detach: parsed.flag("detach")
        )
    }

    private typealias SoftwareSpec = (shells: [LoginShell], defaultShell: LoginShell, tools: [DeveloperTool], agents: [CodingAgent])

    private static func resolveSoftware(
        shell: LoginShell?,
        tools: [DeveloperTool],
        agents: [CodingAgent],
        platform: ContainerPlatform,
        systemLabel: String,
        allowed: SoftwareSpec,
        allowsExplicitShell: Bool = true
    ) throws -> ContainerSoftware {
        if !allowsExplicitShell, shell != nil {
            throw OperationError(.invalidArgument, "--shell requires --distribution")
        }
        var software = ContainerSoftware()
        for tool in tools {
            software.setDeveloperTool(tool, isEnabled: true, platform: platform)
        }
        for agent in agents {
            software.setAgent(agent, isEnabled: true)
        }
        if let unsupportedTool = DeveloperTool.allCases.first(where: { software.developerTools.contains($0) && !allowed.tools.contains($0) }) {
            throw OperationError(.invalidArgument, "\(unsupportedTool.rawValue) isn’t available on \(systemLabel)")
        }
        if let unsupportedAgent = CodingAgent.allCases.first(where: { software.agents.contains($0) && !allowed.agents.contains($0) }) {
            throw OperationError(.invalidArgument, "\(unsupportedAgent.executableName) isn’t available on \(systemLabel)")
        }
        if let shell {
            guard allowed.shells.contains(shell) else {
                let available = allowed.shells.map(\.rawValue).joined(separator: ", ")
                throw OperationError(.invalidArgument, "\(shell.rawValue) isn’t available on \(systemLabel); available: \(available)")
            }
            software.shell = shell
        } else if allowsExplicitShell {
            software.shell = allowed.defaultShell
        }
        return software
    }

    private static func resolveSSH(
        _ ssh: SSHInput?,
        password: String?,
        defaultPort: Int,
        invocation: HostCommands.Invocation?
    ) async throws -> SSHServer? {
        guard let ssh, ssh.isEnabled else { return nil }
        let portString = (ssh.portText?.isEmpty == false) ? ssh.portText! : String(defaultPort)
        guard let port = Int(portString), SSHServer.ports.contains(port) else {
            throw OperationError(.invalidArgument, String(localized: "Use a port from \(SSHServer.ports.lowerBound) to \(SSHServer.ports.upperBound)."))
        }
        let hasKeys = !ssh.keyFilePaths.isEmpty || (ssh.inlineAuthorizedKeys?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
        let authentication = ssh.authentication ?? (hasKeys ? .passwordAndPublicKey : .password)
        if !authentication.allowsPublicKey, !ssh.keyFilePaths.isEmpty {
            throw OperationError(.invalidArgument, "--ssh-key requires public-key or both authentication")
        }
        if !authentication.allowsPublicKey, password == nil || password?.isEmpty == true {
            throw OperationError(.invalidArgument, String(localized: "Set a password or allow public key authentication to sign in over SSH."))
        }
        var keys: [String] = []
        if authentication.allowsPublicKey {
            if let inline = ssh.inlineAuthorizedKeys?.trimmingCharacters(in: .whitespacesAndNewlines), !inline.isEmpty {
                keys.append(inline)
            }
            for keyFile in ssh.keyFilePaths {
                guard let invocation else {
                    throw OperationError(.invalidArgument, "SSH key file paths require a CLI invocation")
                }
                let data: Data
                do {
                    data = try await invocation.fileSystem.contents(of: invocation.path(keyFile))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw OperationError(.ioError, "\(keyFile): \(error.diagnosticMessage)", underlying: error)
                }
                let key = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !key.isEmpty else {
                    throw OperationError(.invalidArgument, "\(keyFile): public key file is empty")
                }
                keys.append(key)
            }
        }
        return SSHServer(port: port, authentication: authentication, authorizedKeys: keys.joined(separator: "\n"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        try Container.validateName(input.name)
        try Container.validatePassword(input.password)
        try await MainActor.run {
            try context.services.containers.validateUniqueName(input.name)
        }

        let normalizedPassword = (input.password?.isEmpty == false) ? input.password : nil
        let defaultSSHPort = await MainActor.run { SSHServer.defaultPort(network: context.services.system.network) }

        switch input.platform {
        case .macOS:
            context.decision("create_platform", outcome: "macos")
            guard let user = input.user, !user.isEmpty else {
                throw OperationError(.invalidArgument, "macOS containers require --user")
            }
            try Container.validateUsername(user, platform: .macOS)
            var software = try resolveSoftware(
                shell: input.shell,
                tools: input.developerTools,
                agents: input.agents,
                platform: .macOS,
                systemLabel: ContainerPlatform.macOS.displayName,
                allowed: (MacOSSoftware.shells, .zsh, MacOSSoftware.developerTools, MacOSSoftware.agents)
            )
            software.ssh = try await resolveSSH(input.ssh, password: normalizedPassword, defaultPort: defaultSSHPort, invocation: context.invocation)
            try await context.services.system.validateMacOSPreconditions()

            let request = ContainerCreation.Request.create(ContainerCreation.Request.Creation(
                containerName: input.name,
                user: user,
                password: normalizedPassword,
                system: .macOS(ContainerCreation.Request.Creation.MacOS(software: software))
            ))
            return try await launchAndResolveCreation(request, input: input, context: context)

        case .linux:
            context.decision("create_platform", outcome: "linux")
            let user = (input.user?.isEmpty == false) ? input.user! : "root"
            if user != "root" || input.rejectExplicitRootOnLinux {
                try Container.validateUsername(user, platform: .linux, rejectExplicitRootOnLinux: input.rejectExplicitRootOnLinux)
            }

            if case .blank = input.linuxSource {
                context.decision("linux_source", outcome: "blank")
                guard input.shell == nil, input.developerTools.isEmpty, input.agents.isEmpty, input.ssh?.isEnabled != true else {
                    throw OperationError(.invalidArgument, "software and SSH options require --distribution, --file, --url, or --image")
                }
                let created = try await context.services.containers.createBlank(name: input.name, user: user, kernel: input.kernel)
                let summary = await MainActor.run {
                    ContainerCompletionHelpers.makeContainerSummary(
                        created,
                        store: context.services.containers,
                        systemState: context.services.system.state
                    )
                }
                return .blankCreated(summary)
            }

            var temporaryStagingDir: URL?
            defer {
                if let temporaryStagingDir {
                    try? FileManager.default.removeItem(at: temporaryStagingDir)
                }
            }

            let source: ContainerCreation.Request.Creation.Linux.Source
            var software: ContainerSoftware

            switch input.linuxSource {
            case .blank:
                preconditionFailure()

            case let .distribution(distroName, version, preselected):
                context.decision("linux_source", outcome: "distribution", inputs: [TraceAttribute("distribution", .string(distroName))])
                guard let distribution = LinuxDistribution(rawValue: distroName) else {
                    let available = LinuxDistribution.allCases.map(\.rawValue).joined(separator: ", ")
                    throw OperationError(.invalidArgument, "unknown distribution: \(distroName); available: \(available)")
                }
                let release: LinuxReleaseImage
                if let preselected {
                    release = preselected
                } else {
                    await context.services.catalog.loadIfNeeded(for: distribution)
                    let (loadState, releases, defaultRelease) = await MainActor.run {
                        (
                            context.services.catalog.loadState(for: distribution),
                            context.services.catalog.releases(for: distribution),
                            context.services.catalog.defaultRelease(for: distribution)
                        )
                    }
                    if case let .failed(message) = loadState {
                        throw OperationError(.networkError, "cannot load versions of \(distribution.rawValue): \(message)")
                    }
                    var matched = defaultRelease
                    if let version {
                        matched = releases.first { $0.releaseKey == version || $0.displayTitle == version || $0.id == version }
                    }
                    guard let matched else {
                        let available = releases.map(\.releaseKey).joined(separator: ", ")
                        throw OperationError(.notFound, "no such version of \(distribution.rawValue); available: \(available)")
                    }
                    release = matched
                }
                guard input.kernel == .swipterm || distribution.kernelSource != .none else {
                    throw OperationError(.invalidArgument, "\(distribution.rawValue) has no kernel to install; use --kernel swipterm")
                }
                let shells = distribution.shells(for: release)
                software = try resolveSoftware(
                    shell: input.shell,
                    tools: input.developerTools,
                    agents: input.agents,
                    platform: .linux,
                    systemLabel: distribution.rawValue,
                    allowed: (shells, shells.contains(.bash) ? .bash : shells[0], distribution.developerTools, distribution.agents)
                )
                source = .catalog(release)

            case let .localArchiveURL(url):
                context.decision("linux_source", outcome: "local_archive_url")
                software = try resolveSoftware(
                    shell: input.shell,
                    tools: input.developerTools,
                    agents: input.agents,
                    platform: .linux,
                    systemLabel: ContainerPlatform.linux.displayName,
                    allowed: (LoginShell.allCases, .bash, DeveloperTool.allCases, CodingAgent.allCases),
                    allowsExplicitShell: false
                )
                source = .localArchive(url)

            case let .localArchivePath(rawPath):
                context.decision("linux_source", outcome: "local_archive_path")
                guard let invocation = context.invocation else {
                    throw OperationError(.invalidArgument, "--file requires a CLI invocation")
                }
                software = try resolveSoftware(
                    shell: input.shell,
                    tools: input.developerTools,
                    agents: input.agents,
                    platform: .linux,
                    systemLabel: ContainerPlatform.linux.displayName,
                    allowed: (LoginShell.allCases, .bash, DeveloperTool.allCases, CodingAgent.allCases),
                    allowsExplicitShell: false
                )
                let staged = try await ContainerCompletionHelpers.stageInputArchive(
                    source: rawPath,
                    invocation: invocation,
                    prefix: "SwiptermCreateArchive"
                )
                temporaryStagingDir = staged.temporaryDirectory
                source = .localArchive(staged.url)

            case let .remoteURL(rawURL):
                context.decision("linux_source", outcome: "remote_archive")
                guard let url = URL(string: rawURL), ["http", "https"].contains(url.scheme?.lowercased()), url.host != nil else {
                    throw OperationError(.invalidArgument, "invalid URL: \(rawURL)")
                }
                software = try resolveSoftware(
                    shell: input.shell,
                    tools: input.developerTools,
                    agents: input.agents,
                    platform: .linux,
                    systemLabel: ContainerPlatform.linux.displayName,
                    allowed: (LoginShell.allCases, .bash, DeveloperTool.allCases, CodingAgent.allCases),
                    allowsExplicitShell: false
                )
                source = .remoteArchive(url)

            case let .image(rawImage):
                context.decision("linux_source", outcome: "oci_image")
                let reference: OCIReference
                do {
                    reference = try OCIReference(parsing: rawImage)
                } catch {
                    throw OperationError(.invalidArgument, error.diagnosticMessage, underlying: error)
                }
                software = try resolveSoftware(
                    shell: input.shell,
                    tools: input.developerTools,
                    agents: input.agents,
                    platform: .linux,
                    systemLabel: ContainerPlatform.linux.displayName,
                    allowed: (LoginShell.allCases, .bash, DeveloperTool.allCases, CodingAgent.allCases),
                    allowsExplicitShell: false
                )
                source = .image(reference)
            }

            software.ssh = try await resolveSSH(input.ssh, password: normalizedPassword, defaultPort: defaultSSHPort, invocation: context.invocation)
            let request = ContainerCreation.Request.create(ContainerCreation.Request.Creation(
                containerName: input.name,
                user: user,
                password: normalizedPassword,
                system: .linux(ContainerCreation.Request.Creation.Linux(source: source, software: software, kernel: input.kernel))
            ))
            return try await launchAndResolveCreation(request, input: input, context: context)
        }
    }

    private static func launchAndResolveCreation(
        _ request: ContainerCreation.Request,
        input: Input,
        context: OperationContext
    ) async throws -> Output {
        let created = try await MainActor.run {
            try context.services.system.create(request).map { ($0, $0.name) }
        }
        guard let (creation, creationName) = created else {
            let fallback = ContainerSummarySnapshot(
                id: UUID().uuidString.lowercased(),
                shortID: "00000000",
                name: input.name,
                platform: input.platform.rawValue,
                distribution: nil,
                fileSystem: nil,
                kernel: nil,
                defaultUser: input.user ?? "root",
                installedAt: Date(),
                isActive: true,
                status: "active",
                mountPath: nil,
                isReadOnlyMount: nil,
                needsFileSystemMigration: false,
                dataSizeBytes: nil
            )
            return .created(fallback)
        }
        context.target("container_creation", id: creation.id, name: creationName)

        if input.detach {
            let summary = await MainActor.run { ContainerCompletionHelpers.makeCreationSummary(creation) }
            return .detached(summary)
        }

        let container = try await ContainerCompletionHelpers.awaitCreationOnCLI(creation, context: context)
        let summary = await MainActor.run {
            ContainerCompletionHelpers.makeContainerSummary(
                container,
                store: context.services.containers,
                systemState: context.services.system.state
            )
        }
        return .created(summary)
    }
}

nonisolated struct ContainerImportOperation: AppOperation {
    static let id = "container.import"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "import"],
        summary: "Import an exported Swipterm container archive",
        options: [
            CLIOption(long: "name", kind: .value(placeholder: "<name>"), description: "Override imported container name"),
            CLIOption(short: "c", long: "pick", kind: .flag, description: "Choose an archive file interactively"),
            CLIOption(short: "d", long: "detach", kind: .flag, description: "Start import in the background and return its task ID"),
        ],
        arguments: [
            CLIArgument("file", description: "Archive path or '-' for stdin", multiplicity: .optional, completion: .hostFiles()),
        ]
    )

    enum Source: Sendable {
        case hostURL(URL)
        case cliPath(String)
        case promptPicker
    }

    struct Input: Sendable {
        let source: Source
        var nameOverride: String?
        var detach = false

        init(source: Source, nameOverride: String? = nil, detach: Bool = false) {
            self.source = source
            self.nameOverride = nameOverride
            self.detach = detach
        }
    }

    enum Output: OperationOutput, Equatable {
        case imported(ContainerSummarySnapshot)
        case detached(ContainerCreationSnapshot)

        func encode(to encoder: any Encoder) throws {
            var single = encoder.singleValueContainer()
            switch self {
            case let .imported(summary):
                try single.encode(summary)
            case let .detached(creation):
                try single.encode(creation)
            }
        }

        func renderText(context _: OperationTextContext) -> String {
            switch self {
            case let .imported(summary):
                return "Imported \(summary.name) (\(summary.shortID))."
            case let .detached(creation):
                return "Started importing \(creation.name) (task \(creation.shortID))."
            }
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs = [TraceAttribute("detach", .bool(input.detach))]
        if let nameOverride = input.nameOverride {
            attrs.append(TraceAttribute("name_override", .string(nameOverride)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let pick = parsed.flag("pick")
        let path = parsed.optionalPositional(0)
        if pick, path != nil {
            throw OperationError(.invalidArgument, "--pick cannot be combined with a file argument")
        }
        let source: Source
        if pick {
            source = .promptPicker
        } else if let path {
            source = .cliPath(path)
        } else {
            source = .promptPicker
        }
        return Input(
            source: source,
            nameOverride: parsed.value("name"),
            detach: parsed.flag("detach")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        if let override = input.nameOverride {
            try Container.validateName(override)
            try await MainActor.run {
                try context.services.containers.validateUniqueName(override)
            }
        }

        var temporaryDir: URL?
        defer {
            if let temporaryDir {
                try? FileManager.default.removeItem(at: temporaryDir)
            }
        }

        let archiveURL: URL
        switch input.source {
        case let .hostURL(url):
            archiveURL = url
        case let .cliPath(rawPath):
            guard let invocation = context.invocation else {
                throw OperationError(.invalidArgument, "file path resolution requires a CLI invocation")
            }
            let staged = try await ContainerCompletionHelpers.stageInputArchive(
                source: rawPath,
                invocation: invocation,
                prefix: "SwiptermImportArchive"
            )
            archiveURL = staged.url
            temporaryDir = staged.temporaryDirectory
        case .promptPicker:
            let selected = try await context.prompt.requestFiles(FilePromptRequest(
                title: String(localized: "Import Container"),
                mode: .openFiles(allowsMultiple: false, contentTypes: [.data]),
                usesSystemPickerWhenForeground: true
            ))
            guard let first = selected.first else {
                throw CancellationError()
            }
            switch first {
            case let .hostURL(url):
                archiveURL = url
            case let .invocationPath(path):
                guard let invocation = context.invocation else {
                    archiveURL = URL(fileURLWithPath: path)
                    break
                }
                let staged = try await ContainerCompletionHelpers.stageInputArchive(
                    source: path,
                    invocation: invocation,
                    prefix: "SwiptermImportArchive"
                )
                archiveURL = staged.url
                temporaryDir = staged.temporaryDirectory
            case .photo:
                throw OperationError(.invalidArgument, "photo items cannot be imported as container archives")
            }
        }

        let created = try await MainActor.run {
            try context.services.system.create(.importArchive(archiveURL, nameOverride: input.nameOverride)).map { ($0, $0.name) }
        }
        guard let (creation, creationName) = created else {
            throw OperationError(.invalidState, "container import is unavailable in screenshot mode")
        }
        context.target("container_creation", id: creation.id, name: creationName)

        if input.detach {
            let summary = await MainActor.run { ContainerCompletionHelpers.makeCreationSummary(creation) }
            return .detached(summary)
        }

        let container = try await ContainerCompletionHelpers.awaitCreationOnCLI(creation, context: context)
        let summary = await MainActor.run {
            ContainerCompletionHelpers.makeContainerSummary(
                container,
                store: context.services.containers,
                systemState: context.services.system.state
            )
        }
        return .imported(summary)
    }
}

nonisolated struct ContainerExportOperation: AppOperation {
    static let id = "container.export"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "export"],
        summary: "Export a container to a .tar.gz archive",
        options: [
            CLIOption(short: "o", long: "output", kind: .value(placeholder: "<file>"), description: "Output archive path (or '-' for stdout)", completion: .hostFiles()),
            CLIOption(short: "d", long: "detach", kind: .flag, description: "Run export in the background and return its task ID"),
        ],
        arguments: [
            CLIArgument("container", description: "Container name or ID", completion: ContainerCompletionHelpers.allContainers()),
            CLIArgument("file", description: "Output archive path (default: <name>.tar.gz)", multiplicity: .optional, completion: .hostFiles()),
        ]
    )

    struct Input: Sendable {
        let reference: String
        var destinationPath: String?
        var detach = false

        init(reference: String, destinationPath: String? = nil, detach: Bool = false) {
            self.reference = reference
            self.destinationPath = destinationPath
            self.detach = detach
        }
    }

    struct ExportResult: Encodable, Sendable, Equatable {
        let containerID: String
        let containerName: String
        let path: String
        let sizeBytes: Int64
        let taskID: String
        let streamedToStandardOutput: Bool

        private enum CodingKeys: String, CodingKey {
            case containerID
            case containerName
            case path
            case sizeBytes
            case taskID
        }
    }

    enum Output: OperationOutput, Equatable {
        case exported(ExportResult)
        case detached(OperationTaskSnapshot)

        var writesFormattedOutput: Bool {
            if case let .exported(result) = self, result.streamedToStandardOutput {
                return false
            }
            return true
        }

        func encode(to encoder: any Encoder) throws {
            var single = encoder.singleValueContainer()
            switch self {
            case let .exported(result):
                try single.encode(result)
            case let .detached(task):
                try single.encode(task)
            }
        }

        func renderText(context _: OperationTextContext) -> String {
            switch self {
            case let .exported(result):
                return "Exported \(result.containerName) to \(result.path) (\(ConsoleFormat.size(result.sizeBytes)))."
            case let .detached(task):
                return "Started exporting \(task.title) (task \(task.shortID))."
            }
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("container", .string(input.reference)),
            TraceAttribute("detach", .bool(input.detach)),
        ]
        if let dest = input.destinationPath {
            attrs.append(TraceAttribute("destination", .string(dest)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let container = try parsed.requiredPositional(0, name: "container")
        let explicitOutput = parsed.value("output")
        let positionalOutput = parsed.optionalPositional(1)
        if explicitOutput != nil, positionalOutput != nil {
            throw OperationError(.invalidArgument, "specify output archive either positionally or with --output, not both")
        }
        let dest = explicitOutput ?? positionalOutput
        if dest == "-", parsed.flag("detach") {
            throw OperationError(.invalidArgument, "cannot combine '-' stdout output with --detach")
        }
        return Input(reference: container, destinationPath: dest, detach: parsed.flag("detach"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let container = try await MainActor.run {
            let store = context.services.containers
            let system = context.services.system
            let target = try store.resolve(input.reference)
            guard store.occupancy(of: target.id) == nil else {
                throw ContainerError.busy(target.metadata.name)
            }
            if target.id == store.activeContainerID, system.state == .booting {
                throw OperationError(.busy, "\(target.metadata.name) is currently booting")
            }
            return target
        }
        context.target("container", id: container.id, name: container.metadata.name)

        let invocation = context.invocation
        let cliDestination = input.destinationPath ?? (invocation != nil ? "\(container.metadata.name).tar.gz" : nil)
        let streamsToStdout = cliDestination == "-"

        let handle = await MainActor.run {
            context.services.launchTask(
                kind: "container.export",
                title: "Export \(container.metadata.name)",
                target: container.id,
                isRetryable: false
            ) { taskContext -> (url: URL, displayPath: String, sizeBytes: Int64) in
                taskContext.step(String(localized: "Exporting \(container.metadata.name)"))
                let epoch = taskContext.console.progressEpoch
                let start = ProcessInfo.processInfo.systemUptime
                defer { taskContext.console.endProgress() }
                let stagedURL = try await context.services.system.export(container) { fraction in
                    taskContext.console.updateProgress(
                        .extraction(name: container.metadata.name, fraction: fraction, elapsed: ProcessInfo.processInfo.systemUptime - start),
                        epoch: epoch
                    )
                    taskContext.progress(fraction)
                }
                taskContext.console.updateProgress(
                    .extraction(name: container.metadata.name, fraction: 1, elapsed: ProcessInfo.processInfo.systemUptime - start),
                    epoch: epoch
                )
                taskContext.progress(1)

                let sizeBytes = Int64((try? stagedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard let invocation, let cliDestination, !streamsToStdout else {
                    return (stagedURL, stagedURL.path, sizeBytes)
                }
                defer {
                    try? FileManager.default.removeItem(at: stagedURL)
                }
                var resolvedDest = invocation.path(cliDestination)
                if try await invocation.fileSystem.fileType(at: resolvedDest) == .directory {
                    resolvedDest = (resolvedDest as NSString).appendingPathComponent("\(container.metadata.name).tar.gz")
                }
                if let hostDest = try await invocation.fileSystem.hostURL(for: resolvedDest, writable: true, followingLast: false) {
                    if FileManager.default.fileExists(atPath: hostDest.path) {
                        try FileManager.default.removeItem(at: hostDest)
                    }
                    try FileManager.default.moveItem(at: stagedURL, to: hostDest)
                    return (hostDest, invocation.displayPath(resolvedDest), sizeBytes)
                }
                try await invocation.fileSystem.copyFromHost(stagedURL, to: resolvedDest, permissions: 0o644)
                return (URL(fileURLWithPath: resolvedDest), invocation.displayPath(resolvedDest), sizeBytes)
            }
        }

        if input.detach {
            let snapshot = await MainActor.run { handle.task.snapshot() }
            return .detached(snapshot)
        }

        let exported: (url: URL, displayPath: String, sizeBytes: Int64)
        if !streamsToStdout, context.outputFormat == .text, let invocation {
            exported = try await handle.attach(to: invocation)
        } else {
            exported = try await withTaskCancellationHandler {
                try await handle.value()
            } onCancel: {
                Task { await handle.cancel() }
            }
        }

        if streamsToStdout, let invocation {
            defer {
                try? FileManager.default.removeItem(at: exported.url)
            }
            let reader = try FileHandle(forReadingFrom: exported.url)
            defer { try? reader.close() }
            while true {
                let chunk = try reader.read(upToCount: 64 * 1024) ?? Data()
                if chunk.isEmpty { break }
                try await invocation.standardOutput.write(chunk)
            }
            return .exported(ExportResult(
                containerID: container.id,
                containerName: container.metadata.name,
                path: "-",
                sizeBytes: exported.sizeBytes,
                taskID: handle.id,
                streamedToStandardOutput: true
            ))
        }

        return .exported(ExportResult(
            containerID: container.id,
            containerName: container.metadata.name,
            path: exported.displayPath,
            sizeBytes: exported.sizeBytes,
            taskID: handle.id,
            streamedToStandardOutput: false
        ))
    }
}

nonisolated struct ContainerMigrateOperation: AppOperation {
    static let id = "container.migrate"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "migrate"],
        summary: "Migrate legacy macOS fakefs containers to APFS",
        options: [
            CLIOption(short: "a", long: "all", kind: .flag, description: "Migrate all macOS containers needing APFS migration"),
            CLIOption(short: "d", long: "detach", kind: .flag, description: "Run migration in the background and return its task ID"),
            CLIOption(long: "dismiss-prompt", kind: .flag, description: "Dismiss the startup migration prompt without migrating"),
        ],
        arguments: [
            CLIArgument(
                "container",
                description: "Container name or ID (default: all containers needing migration)",
                multiplicity: .optional,
                completion: ContainerCompletionHelpers.allContainers(fakefsOnly: true)
            ),
        ]
    )

    struct Input: Sendable {
        var reference: String?
        var all = false
        var detach = false
        var dismissPrompt = false

        init(reference: String? = nil, all: Bool = false, detach: Bool = false, dismissPrompt: Bool = false) {
            self.reference = reference
            self.all = all
            self.detach = detach
            self.dismissPrompt = dismissPrompt
        }
    }

    struct MigrationResult: Codable, Sendable, Equatable {
        let migratedContainerIDs: [String]
        let migratedContainerNames: [String]
        let dismissedPrompt: Bool
        let taskID: String?
    }

    enum Output: OperationOutput, Equatable {
        case completed(MigrationResult)
        case detached(OperationTaskSnapshot)

        func encode(to encoder: any Encoder) throws {
            var single = encoder.singleValueContainer()
            switch self {
            case let .completed(result):
                try single.encode(result)
            case let .detached(task):
                try single.encode(task)
            }
        }

        func renderText(context _: OperationTextContext) -> String {
            switch self {
            case let .completed(result):
                if result.dismissedPrompt {
                    return "Dismissed APFS migration prompt."
                }
                if result.migratedContainerNames.isEmpty {
                    return "No containers require APFS migration."
                }
                return "Migrated to APFS: \(result.migratedContainerNames.joined(separator: ", "))."
            case let .detached(task):
                return "Started APFS migration (task \(task.shortID))."
            }
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("all", .bool(input.all)),
            TraceAttribute("detach", .bool(input.detach)),
            TraceAttribute("dismiss_prompt", .bool(input.dismissPrompt)),
        ]
        if let ref = input.reference {
            attrs.append(TraceAttribute("container", .string(ref)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let ref = parsed.optionalPositional(0)
        if parsed.flag("dismiss-prompt"), ref != nil || parsed.flag("all") || parsed.flag("detach") {
            throw OperationError(.invalidArgument, "--dismiss-prompt cannot be combined with migration targets")
        }
        if ref != nil, parsed.flag("all") {
            throw OperationError(.invalidArgument, "--all cannot be combined with a container name")
        }
        return Input(
            reference: ref,
            all: parsed.flag("all") || ref == nil,
            detach: parsed.flag("detach"),
            dismissPrompt: parsed.flag("dismiss-prompt")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        if input.dismissPrompt {
            try await MainActor.run {
                try context.services.containers.dismissFileSystemMigrationPrompt()
            }
            return .completed(MigrationResult(migratedContainerIDs: [], migratedContainerNames: [], dismissedPrompt: true, taskID: nil))
        }

        let targets: [Container] = try await MainActor.run {
            let store = context.services.containers
            if let reference = input.reference {
                let container = try store.resolve(reference)
                guard container.metadata.platform == .macOS else {
                    throw OperationError(.unsupportedPlatform, "\(container.metadata.name) is not a macOS container")
                }
                guard container.metadata.macOSFileSystem == .fakefs else {
                    return []
                }
                guard store.occupancy(of: container.id) == nil else {
                    throw ContainerError.busy(container.metadata.name)
                }
                return [container]
            }
            let candidates = store.containersNeedingMigration
            for candidate in candidates where store.occupancy(of: candidate.id) != nil {
                throw ContainerError.busy(candidate.metadata.name)
            }
            return candidates
        }

        if targets.isEmpty {
            return .completed(MigrationResult(migratedContainerIDs: [], migratedContainerNames: [], dismissedPrompt: false, taskID: nil))
        }

        for target in targets {
            context.target("container", id: target.id, name: target.metadata.name)
        }

        let title = targets.count == 1
            ? "Migrate \(targets[0].metadata.name) to APFS"
            : "Migrate \(targets.count) Containers to APFS"

        let handle = await MainActor.run {
            context.services.launchTask(
                kind: "container.migrate",
                title: title,
                target: targets.count == 1 ? targets[0].id : nil,
                isRetryable: true
            ) { taskContext -> MigrationResult in
                taskContext.step(String(localized: "Migrate File System"))
                let epoch = taskContext.console.progressEpoch
                let start = ProcessInfo.processInfo.systemUptime
                defer { taskContext.console.endProgress() }
                try await context.services.system.migrateToAPFS(targets) { fraction in
                    taskContext.console.updateProgress(
                        .extraction(name: "APFS", fraction: fraction, elapsed: ProcessInfo.processInfo.systemUptime - start),
                        epoch: epoch
                    )
                    taskContext.progress(fraction)
                }
                taskContext.console.updateProgress(
                    .extraction(name: "APFS", fraction: 1, elapsed: ProcessInfo.processInfo.systemUptime - start),
                    epoch: epoch
                )
                taskContext.progress(1)
                return MigrationResult(
                    migratedContainerIDs: targets.map(\.id),
                    migratedContainerNames: targets.map(\.metadata.name),
                    dismissedPrompt: false,
                    taskID: taskContext.id
                )
            }
        }

        if input.detach {
            let snapshot = await MainActor.run { handle.task.snapshot() }
            return .detached(snapshot)
        }

        let result: MigrationResult
        if context.outputFormat == .text, let invocation = context.invocation {
            result = try await handle.attach(to: invocation)
        } else {
            result = try await withTaskCancellationHandler {
                try await handle.value()
            } onCancel: {
                Task { await handle.cancel() }
            }
        }
        return .completed(result)
    }
}

nonisolated struct ContainerCreationListOperation: AppOperation {
    static let id = "container.creation.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "creation", "list"],
        aliases: ["ls"],
        summary: "List active and failed container creation tasks"
    )

    struct Output: OperationOutput, Equatable {
        let creations: [ContainerCreationSnapshot]

        func encode(to encoder: any Encoder) throws {
            var single = encoder.singleValueContainer()
            try single.encode(creations)
        }

        func renderText(context _: OperationTextContext) -> String {
            guard !creations.isEmpty else { return "" }
            var rows = [["ID", "NAME", "KIND", "STATUS", "ATTEMPT"]]
            for item in creations {
                rows.append([item.shortID, item.name, item.kind, item.status, String(item.attempt)])
            }
            return HostCommands.table(rows)
        }
    }

    static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
        let items = await MainActor.run {
            context.services.containers.creations.map(ContainerCompletionHelpers.makeCreationSummary)
        }
        return Output(creations: items)
    }
}

nonisolated struct ContainerCreationShowOperation: AppOperation {
    static let id = "container.creation.show"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "creation", "show"],
        aliases: ["inspect"],
        summary: "Inspect a container creation or import task",
        options: [
            CLIOption(long: "logs", kind: .flag, description: "Include captured provisioning output"),
        ],
        arguments: [
            CLIArgument("id", description: "Creation ID, name, or 'last'", completion: ContainerCompletionHelpers.creations()),
        ]
    )

    struct Input: Sendable {
        let id: String
        var includeLogs = false
    }

    struct Output: OperationOutput, Equatable {
        let creation: ContainerCreationSnapshot
        let logs: String?

        func renderText(context _: OperationTextContext) -> String {
            var lines = [
                "id: \(creation.id)",
                "name: \(creation.name)",
                "kind: \(creation.kind)",
                "status: \(creation.status)",
                "attempt: \(creation.attempt)",
            ]
            if let progress = creation.progress {
                lines.append("progress: \(Int((progress * 100).rounded()))%")
            }
            if let step = creation.step, !step.isEmpty {
                lines.append("step: \(step)")
            }
            if let error = creation.errorMessage {
                lines.append("error: \(error)")
            }
            if let logs, !logs.trimmingCharacters(in: .newlines).isEmpty {
                lines.append("\nlogs:\n\(logs.trimmingCharacters(in: .newlines))")
            }
            return lines.joined(separator: "\n")
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("id", .string(input.id)),
            TraceAttribute("logs", .bool(input.includeLogs)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(id: parsed.requiredPositional(0, name: "id"), includeLogs: parsed.flag("logs"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let (creation, creationName, chunks) = try await MainActor.run {
            let found = try ContainerCompletionHelpers.resolveCreation(input.id, in: context.services.containers)
            return (found, found.name, input.includeLogs ? found.console.chunks : nil)
        }
        context.target("container_creation", id: creation.id, name: creationName)
        let logs: String?
        if let chunks {
            logs = await Task.detached { ConsoleText.plain(chunks) }.value
        } else {
            logs = nil
        }
        let summary = await MainActor.run { ContainerCompletionHelpers.makeCreationSummary(creation) }
        return Output(creation: summary, logs: logs)
    }
}

nonisolated struct ContainerCreationLogsOperation: AppOperation {
    static let id = "container.creation.logs"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "creation", "logs"],
        summary: "Read or follow live console output of a creation task",
        options: [
            CLIOption(short: "f", long: "follow", kind: .flag, description: "Follow live output while running"),
        ],
        arguments: [
            CLIArgument("id", description: "Creation ID, name, or 'last'", completion: ContainerCompletionHelpers.creations()),
        ]
    )

    struct Input: Sendable {
        let id: String
        var follow = false
    }

    struct Output: OperationOutput, Equatable {
        let id: String
        let logs: String
        let streamedLive: Bool

        var writesFormattedOutput: Bool { !streamedLive }

        private enum CodingKeys: String, CodingKey {
            case id, logs
        }

        func renderText(context _: OperationTextContext) -> String {
            logs
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("id", .string(input.id)),
            TraceAttribute("follow", .bool(input.follow)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(id: parsed.requiredPositional(0, name: "id"), follow: parsed.flag("follow"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let (creation, creationName, isRunning) = try await MainActor.run {
            let resolved = try ContainerCompletionHelpers.resolveCreation(input.id, in: context.services.containers)
            return (resolved, resolved.name, resolved.state == .running)
        }
        context.target("container_creation", id: creation.id, name: creationName)
        if input.follow, isRunning, context.outputFormat == .text, let invocation = context.invocation {
            try await Self.followLive(creation, invocation: invocation)
            return Output(id: creation.id, logs: "", streamedLive: true)
        }
        if input.follow, isRunning {
            _ = await creation.completion()
        }
        let chunks = await MainActor.run { creation.console.chunks }
        let logs = await Task.detached { ConsoleText.plain(chunks) }.value
        return Output(id: creation.id, logs: logs, streamedLive: false)
    }

    @MainActor
    private static func followLive(_ creation: ContainerCreation, invocation: HostCommands.Invocation) async throws {
        _ = try await invocation.show(creation.console) {
            await creation.completion()
        }
    }
}

nonisolated struct ContainerCreationWaitOperation: AppOperation {
    static let id = "container.creation.wait"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "creation", "wait"],
        summary: "Wait for a container creation task to finish",
        arguments: [
            CLIArgument("id", description: "Creation ID, name, or 'last'", completion: ContainerCompletionHelpers.creations(runningOnly: true)),
        ]
    )

    struct Input: Sendable {
        let id: String
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("id", .string(input.id))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(id: parsed.requiredPositional(0, name: "id"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> ContainerCreateOperation.Output {
        let (creation, creationName) = try await MainActor.run {
            let resolved = try ContainerCompletionHelpers.resolveCreation(input.id, in: context.services.containers)
            return (resolved, resolved.name)
        }
        context.target("container_creation", id: creation.id, name: creationName)
        let container = try await creation.waitForContainer()
        let summary = await MainActor.run {
            ContainerCompletionHelpers.makeContainerSummary(
                container,
                store: context.services.containers,
                systemState: context.services.system.state
            )
        }
        return .created(summary)
    }
}

nonisolated struct ContainerCreationRetryOperation: AppOperation {
    static let id = "container.creation.retry"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "creation", "retry"],
        summary: "Retry a failed container creation or import task",
        options: [
            CLIOption(short: "w", long: "wait", kind: .flag, description: "Wait and stream output until completion"),
        ],
        arguments: [
            CLIArgument("id", description: "Creation ID, name, or 'last'", completion: ContainerCompletionHelpers.creations(failedOnly: true)),
        ]
    )

    struct Input: Sendable {
        let id: String
        var wait = false

        init(id: String, wait: Bool = false) {
            self.id = id
            self.wait = wait
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("id", .string(input.id)),
            TraceAttribute("wait", .bool(input.wait)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(id: parsed.requiredPositional(0, name: "id"), wait: parsed.flag("wait"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> ContainerCreateOperation.Output {
        let (creation, creationName) = try await MainActor.run {
            let resolved = try ContainerCompletionHelpers.resolveCreation(input.id, in: context.services.containers)
            try resolved.retry()
            return (resolved, resolved.name)
        }
        context.target("container_creation", id: creation.id, name: creationName)
        if !input.wait {
            let summary = await MainActor.run { ContainerCompletionHelpers.makeCreationSummary(creation) }
            return .detached(summary)
        }
        let container = try await ContainerCompletionHelpers.awaitCreationOnCLI(creation, context: context)
        let summary = await MainActor.run {
            ContainerCompletionHelpers.makeContainerSummary(
                container,
                store: context.services.containers,
                systemState: context.services.system.state
            )
        }
        return .created(summary)
    }
}

nonisolated struct ContainerCreationCancelOperation: AppOperation {
    static let id = "container.creation.cancel"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "creation", "cancel"],
        summary: "Cancel and clean up a running or failed container creation task",
        arguments: [
            CLIArgument("id", description: "Creation ID, name, or 'last'", completion: ContainerCompletionHelpers.creations()),
        ]
    )

    struct Input: Sendable {
        let id: String

        init(id: String) {
            self.id = id
        }
    }

    struct Output: OperationOutput, Equatable {
        let id: String
        let name: String

        func renderText(context _: OperationTextContext) -> String {
            "Canceled creation of \(name) (\(String(id.prefix(8))))."
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("id", .string(input.id))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(id: parsed.requiredPositional(0, name: "id"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        try await MainActor.run {
            let creation = try ContainerCompletionHelpers.resolveCreation(input.id, in: context.services.containers)
            context.target("container_creation", id: creation.id, name: creation.name)
            let targetID = creation.id
            let targetName = creation.name
            try creation.cancelThrowing()
            return Output(id: targetID, name: targetName)
        }
    }
}

nonisolated struct ContainerSwitchOperation: AppOperation {
    static let id = "container.switch"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "switch"],
        aliases: ["activate"],
        summary: "Stop the active container and start another",
        options: [
            CLIOption(long: "no-wait", kind: .flag, description: "Do not wait for the switched container to finish booting"),
        ],
        arguments: [
            CLIArgument("container", description: "Container name or ID", completion: ContainerCompletionHelpers.allContainers(excludeActive: true)),
        ]
    )

    struct Input: Sendable {
        let reference: String
        var wait: Bool?

        init(reference: String, wait: Bool? = nil) {
            self.reference = reference
            self.wait = wait
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs = [TraceAttribute("container", .string(input.reference))]
        if let wait = input.wait {
            attrs.append(TraceAttribute("wait", .bool(wait)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(
            reference: parsed.requiredPositional(0, name: "container"),
            wait: parsed.flag("no-wait") ? false : nil
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> ContainerLifecycleOutput {
        let target = try await MainActor.run {
            try context.services.containers.resolve(input.reference)
        }
        context.target("container", id: target.id, name: target.metadata.name)
        try await context.services.system.validateSwitchPreconditions(to: target)
        try await MainActor.run {
            try context.services.system.activate(target)
        }
        let shouldWait = input.wait ?? (context.origin == .host)
        context.decision("wait_for_boot", outcome: shouldWait ? "true" : "false")
        if shouldWait {
            _ = try await context.span("wait_for_boot", layer: "system") {
                try await context.services.system.bootedRuntime()
            }
        }
        let finalState = await MainActor.run { context.services.system.state.statusName }
        return ContainerLifecycleOutput(
            state: finalState,
            activeContainerID: target.id,
            activeContainerName: target.metadata.name
        )
    }
}

nonisolated struct ContainerStopOperation: AppOperation {
    static let id = "container.stop"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "stop"],
        aliases: ["halt"],
        summary: "Stop the active container without exiting Swipterm"
    )

    static func perform(_: EmptyInput, context: OperationContext) async throws -> ContainerLifecycleOutput {
        let active = await MainActor.run { context.services.containers.activeContainer }
        if let active {
            context.target("container", id: active.id, name: active.metadata.name)
        }
        await context.services.system.halt()
        return await MainActor.run {
            ContainerLifecycleOutput(
                state: context.services.system.state.statusName,
                activeContainerID: context.services.containers.activeContainerID,
                activeContainerName: context.services.containers.activeContainer?.metadata.name
            )
        }
    }
}

nonisolated struct ContainerShutdownOperation: AppOperation {
    static let id = "container.shutdown"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "shutdown"],
        aliases: ["poweroff"],
        summary: "Shut down the active container and exit Swipterm"
    )

    static func perform(_: EmptyInput, context: OperationContext) async throws -> ContainerLifecycleOutput {
        let active = await MainActor.run { context.services.containers.activeContainer }
        if let active {
            context.target("container", id: active.id, name: active.metadata.name)
        }
        await context.services.system.shutDownAndScheduleExit()
        return ContainerLifecycleOutput(
            state: "shutting_down",
            activeContainerID: active?.id,
            activeContainerName: active?.metadata.name
        )
    }
}

nonisolated struct ContainerRecoverOperation: AppOperation {
    static let id = "container.recover"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "recover"],
        summary: "Inspect boot failures or recover by retrying, replacing kernel, or switching container",
        options: [
            CLIOption(long: "retry", kind: .flag, description: "Retry starting the active container"),
            CLIOption(
                short: "k",
                long: "kernel",
                kind: .value(placeholder: "<kernel>"),
                description: "Replace the active Linux container's kernel and restart",
                completion: ContainerCompletionHelpers.kernelsForContainer(containerWordIndex: nil)
            ),
            CLIOption(
                short: "s",
                long: "switch",
                kind: .value(placeholder: "<container>"),
                description: "Switch to another container",
                completion: ContainerCompletionHelpers.allContainers(excludeActive: true)
            ),
            CLIOption(long: "no-wait", kind: .flag, description: "Do not wait for boot completion"),
        ]
    )

    enum Action: Sendable {
        case inspect
        case retry
        case kernel(String)
        case switchContainer(String)
    }

    struct Input: Sendable {
        let action: Action
        var wait: Bool?

        init(action: Action = .inspect, wait: Bool? = nil) {
            self.action = action
            self.wait = wait
        }
    }

    struct RecoveryStatusOutput: Codable, Sendable, Equatable {
        let state: String
        let activeContainerID: String?
        let activeContainerName: String?
        let bootFailure: ContainerBootFailureSnapshot?
        let otherContainers: [String]
    }

    enum Output: OperationOutput, Equatable {
        case status(RecoveryStatusOutput)
        case recovered(ContainerLifecycleOutput)

        func encode(to encoder: any Encoder) throws {
            var single = encoder.singleValueContainer()
            switch self {
            case let .status(status):
                try single.encode(status)
            case let .recovered(result):
                try single.encode(result)
            }
        }

        func renderText(context: OperationTextContext) -> String {
            switch self {
            case let .status(status):
                var lines = [
                    "state: \(status.state)",
                    "active: \(status.activeContainerName ?? "none")",
                ]
                if let failure = status.bootFailure {
                    lines.append("platform: \(failure.platform)")
                    lines.append("error: \(failure.message)")
                    if !failure.kernelAlternatives.isEmpty {
                        lines.append("kernel alternatives: \(failure.kernelAlternatives.joined(separator: ", "))")
                    }
                }
                if !status.otherContainers.isEmpty {
                    lines.append("other containers: \(status.otherContainers.joined(separator: ", "))")
                }
                return lines.joined(separator: "\n")
            case let .recovered(result):
                return result.renderText(context: context)
            }
        }
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let retry = parsed.flag("retry")
        let kernel = parsed.value("kernel")
        let switchTarget = parsed.value("switch")
        let count = (retry ? 1 : 0) + (kernel != nil ? 1 : 0) + (switchTarget != nil ? 1 : 0)
        guard count <= 1 else {
            throw OperationError(.invalidArgument, "use at most one of --retry, --kernel, and --switch")
        }
        let wait: Bool? = parsed.flag("no-wait") ? false : nil
        if retry {
            return Input(action: .retry, wait: wait)
        }
        if let kernel {
            return Input(action: .kernel(kernel), wait: wait)
        }
        if let switchTarget {
            return Input(action: .switchContainer(switchTarget), wait: wait)
        }
        return Input(action: .inspect, wait: wait)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        switch input.action {
        case .inspect:
            let snapshot = await MainActor.run {
                let store = context.services.containers
                let system = context.services.system
                let failure: ContainerBootFailureSnapshot? = if case let .failed(bootFailure) = system.state {
                    ContainerBootFailureSnapshot(bootFailure)
                } else {
                    nil
                }
                let others = store.containers
                    .filter { $0.id != store.activeContainerID }
                    .map(\.metadata.name)
                return RecoveryStatusOutput(
                    state: system.state.statusName,
                    activeContainerID: store.activeContainerID,
                    activeContainerName: store.activeContainer?.metadata.name,
                    bootFailure: failure,
                    otherContainers: others
                )
            }
            return .status(snapshot)

        case .retry:
            let result = try await RestartOperation.perform(
                RestartOperation.Input(wait: input.wait),
                context: context
            )
            return .recovered(result)

        case let .kernel(kernelName):
            let result = try await RestartOperation.perform(
                RestartOperation.Input(kernelName: kernelName, persistKernel: true, wait: input.wait),
                context: context
            )
            return .recovered(result)

        case let .switchContainer(reference):
            let result = try await ContainerSwitchOperation.perform(
                ContainerSwitchOperation.Input(reference: reference, wait: input.wait),
                context: context
            )
            return .recovered(result)
        }
    }
}

nonisolated struct ContainerKernelOperation: AppOperation {
    static let id = "container.kernel"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "kernel"],
        synopsisOverride: "[<container>] [<kernel>] [options]",
        summary: "Show or set the kernel of a Linux container",
        options: [
            CLIOption(
                long: "set",
                kind: .value(placeholder: "<kernel>"),
                description: "Set the kernel (swipterm, container, or <release>)",
                completion: ContainerCompletionHelpers.kernelsForContainer(containerWordIndex: 0)
            ),
            CLIOption(short: "r", long: "restart", kind: .flag, description: "Restart immediately if updating the active container"),
            CLIOption(long: "no-wait", kind: .flag, description: "Do not wait for restart boot completion"),
        ],
        arguments: [
            CLIArgument("container", description: "Container name or ID (default: active container)", multiplicity: .optional, completion: ContainerCompletionHelpers.allContainers(linuxOnly: true)),
            CLIArgument("kernel", description: "Kernel selection", multiplicity: .optional, completion: ContainerCompletionHelpers.kernelsForContainer(containerWordIndex: 0)),
        ],
        extraSections: [
            ("kernels", [
                ("swipterm", "Swipterm built-in kernel"),
                ("container", "Latest kernel installed in the container"),
                ("<release>", "Installed kernel release"),
            ]),
        ]
    )

    struct Input: Sendable {
        var reference: String?
        var kernelName: String?
        var selection: ContainerKernel?
        var restartNow = false
        var wait: Bool?

        init(
            reference: String? = nil,
            kernelName: String? = nil,
            selection: ContainerKernel? = nil,
            restartNow: Bool = false,
            wait: Bool? = nil
        ) {
            self.reference = reference
            self.kernelName = kernelName
            self.selection = selection
            self.restartNow = restartNow
            self.wait = wait
        }
    }

    struct Output: OperationOutput, Equatable {
        let containerID: String
        let containerName: String
        let kernel: String
        let configuredKernel: String
        let availableKernels: [String]
        let installedReleases: [String]
        let updated: Bool
        let restartRequired: Bool
        let restarted: Bool

        func renderText(context _: OperationTextContext) -> String {
            if !updated {
                return """
                kernel: \(kernel)
                available: \(availableKernels.joined(separator: ", "))
                """
            }
            if restartRequired {
                return "Updated kernel to \(configuredKernel). Run 'swipterm restart' to apply."
            }
            return ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("restart_now", .bool(input.restartNow)),
        ]
        if let ref = input.reference {
            attrs.append(TraceAttribute("container", .string(ref)))
        }
        if let selection = input.selection?.cliName ?? input.kernelName {
            attrs.append(TraceAttribute("kernel", .string(selection)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let explicitSet = parsed.value("set")
        if explicitSet != nil, parsed.positionals.count > 1 {
            throw OperationError(.invalidArgument, "cannot combine --set with a positional <kernel> argument")
        }
        let reference = parsed.optionalPositional(0)
        let kernelArg = explicitSet ?? parsed.optionalPositional(1)
        return Input(
            reference: reference,
            kernelName: kernelArg,
            restartNow: parsed.flag("restart"),
            wait: parsed.flag("no-wait") ? false : nil
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        var container: Container = try await MainActor.run {
            if let reference = input.reference {
                return try context.services.containers.resolve(reference)
            }
            guard let active = context.services.containers.activeContainer else {
                throw ContainerError.noMachine
            }
            return active
        }
        context.target("container", id: container.id, name: container.metadata.name)
        guard var linux = container.metadata.linux else {
            throw OperationError(.unsupportedPlatform, "\(container.metadata.name) is not a Linux container")
        }

        let installedKernels = try await context.span("installed_kernels", layer: "store") {
            try await ContainerStore.installedKernels(for: container.id)
        }
        var available = ["swipterm"]
        if !installedKernels.isEmpty {
            available.append("container")
            available.append(contentsOf: installedKernels)
        }

        let requestedKernel: ContainerKernel?
        if let explicit = input.selection {
            guard explicit.isInstalled(in: installedKernels) else {
                throw OperationError(
                    code: "missing_kernel",
                    String(localized: "No Linux kernel is installed in this container. Install one and try again.")
                )
            }
            requestedKernel = explicit
        } else if let rawName = input.kernelName {
            requestedKernel = try ContainerCompletionHelpers.parseKernelSelection(
                rawName,
                installedKernels: installedKernels,
                containerName: container.metadata.name
            )
        } else {
            requestedKernel = nil
        }

        guard let targetKernel = requestedKernel else {
            let resolved = linux.effectiveKernel.resolved(in: installedKernels)
            return Output(
                containerID: container.id,
                containerName: container.metadata.name,
                kernel: resolved.cliName,
                configuredKernel: linux.effectiveKernel.cliName,
                availableKernels: available,
                installedReleases: installedKernels,
                updated: false,
                restartRequired: false,
                restarted: false
            )
        }

        linux.kernel = targetKernel
        container.metadata.configuration = .linux(linux)
        let updatedContainer = container

        let (isActive, wasRunning, didRestart) = try await MainActor.run {
            let store = context.services.containers
            let system = context.services.system
            if linux.effectiveKernel != targetKernel || store.containers.first(where: { $0.id == updatedContainer.id })?.metadata.linux?.kernel != targetKernel {
                try store.update(updatedContainer)
            }
            let isActive = updatedContainer.id == store.activeContainerID
            let wasRunning = system.state == .running
            if isActive, input.restartNow {
                system.restart(kernel: targetKernel)
                return (isActive, wasRunning, true)
            }
            return (isActive, wasRunning, false)
        }

        if didRestart {
            let shouldWait = input.wait ?? (context.origin == .host)
            if shouldWait {
                _ = try await context.services.system.bootedRuntime()
            }
        }

        let resolved = targetKernel.resolved(in: installedKernels)
        return Output(
            containerID: updatedContainer.id,
            containerName: updatedContainer.metadata.name,
            kernel: resolved.cliName,
            configuredKernel: targetKernel.cliName,
            availableKernels: available,
            installedReleases: installedKernels,
            updated: true,
            restartRequired: isActive && wasRunning && !didRestart,
            restarted: didRestart
        )
    }
}

nonisolated struct ContainerDeleteOperation: AppOperation {
    static let id = "container.delete"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "delete"],
        aliases: ["rm"],
        summary: "Delete a container",
        arguments: [
            CLIArgument("container", description: "Container name or ID", completion: ContainerCompletionHelpers.allContainers()),
        ]
    )

    struct Input: Sendable {
        let reference: String

        init(reference: String) {
            self.reference = reference
        }
    }

    struct Output: OperationOutput, Equatable {
        let deletedID: String
        let deletedName: String
        let wasActive: Bool
        let activeContainerID: String?
        let activeContainerName: String?

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("container", .string(input.reference))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(reference: parsed.requiredPositional(0, name: "container"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        try await MainActor.run {
            let store = context.services.containers
            let system = context.services.system
            let target = try store.resolve(input.reference)
            context.target("container", id: target.id, name: target.metadata.name)
            let wasActive = target.id == store.activeContainerID
            try system.delete(target)
            return Output(
                deletedID: target.id,
                deletedName: target.metadata.name,
                wasActive: wasActive,
                activeContainerID: store.activeContainerID,
                activeContainerName: store.activeContainer?.metadata.name
            )
        }
    }
}

nonisolated struct ContainerCheckOperation: AppOperation {
    static let id = "container.check"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "check"],
        summary: "Check that a Linux container can start on its own",
        arguments: [
            CLIArgument("container", description: "Container name or ID", completion: ContainerCompletionHelpers.allContainers(linuxOnly: true, excludeActive: true)),
        ]
    )

    struct Input: Sendable {
        let reference: String
    }

    struct Output: OperationOutput, Equatable {
        let containerID: String
        let containerName: String
        let isReady: Bool
        let resolvedKernel: String
        let installedKernels: [String]
        let hasInit: Bool
        let defaultUser: String
        let hasDefaultUser: Bool
        let distribution: String?

        var exitStatus: Int32 {
            isReady ? 0 : 1
        }

        func renderText(context _: OperationTextContext) -> String {
            let kernelLine: String
            switch resolvedKernel {
            case "swipterm":
                kernelLine = "kernel: Swipterm"
            case "container":
                kernelLine = installedKernels.isEmpty
                    ? "kernel: missing; install an ARM64 kernel package with its modules"
                    : "kernel: \(installedKernels.joined(separator: ", "))"
            default:
                kernelLine = "kernel: \(resolvedKernel)"
            }
            return [
                kernelLine,
                hasInit ? "init: /sbin/init" : "init: /sbin/init is missing; install an init system",
                hasDefaultUser ? "user: \(defaultUser)" : "user: \(defaultUser) is missing from /etc/passwd",
                isReady ? "\(containerName) is ready to start." : "\(containerName) can’t start yet.",
            ].joined(separator: "\n")
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("container", .string(input.reference))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(reference: parsed.requiredPositional(0, name: "container"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        var container = try await MainActor.run {
            try context.services.containers.resolve(input.reference)
        }
        context.target("container", id: container.id, name: container.metadata.name)
        guard var linux = container.metadata.linux else {
            throw OperationError(.unsupportedPlatform, "\(container.metadata.name) is not a Linux container")
        }
        let readiness = try await context.services.containers.readiness(of: container, linux: linux)
        if linux.distributionID == nil, let detected = readiness.release?.distribution {
            linux.distributionID = detected.rawValue
            container.metadata.configuration = .linux(linux)
            let updated = container
            try await MainActor.run {
                try context.services.containers.update(updated)
            }
        }
        let resolvedKernel = readiness.kernel.resolved(in: readiness.kernels)
        return Output(
            containerID: container.id,
            containerName: container.metadata.name,
            isReady: readiness.isReady,
            resolvedKernel: resolvedKernel.cliName,
            installedKernels: readiness.kernels,
            hasInit: readiness.hasInit,
            defaultUser: container.metadata.defaultUser,
            hasDefaultUser: readiness.hasDefaultUser,
            distribution: linux.distributionID
        )
    }
}

nonisolated struct ContainerDiskMountOperation: AppOperation {
    static let id = "container.mount"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "mount"],
        synopsisOverride: "[--rw|--ro] <container> [<dir>]",
        summary: "Mount the disk of another Linux container (default: /mnt/<name>)",
        options: [
            CLIOption(short: "w", long: "rw", kind: .flag, description: "Mount read-write"),
            CLIOption(short: "r", long: "ro", kind: .flag, description: "Mount read-only (default)"),
        ],
        arguments: [
            CLIArgument("container", description: "Container name or ID", completion: ContainerCompletionHelpers.allContainers(linuxOnly: true, excludeActive: true)),
            CLIArgument("dir", description: "Guest mount directory", multiplicity: .optional),
        ]
    )

    struct Input: Sendable {
        let reference: String
        let guestPath: String?
        let readOnly: Bool
    }

    struct Output: OperationOutput, Equatable {
        let containerID: String
        let containerName: String
        let mountPath: String
        let readOnly: Bool

        func renderText(context _: OperationTextContext) -> String {
            "Mounted \(containerName) \(readOnly ? "read-only" : "read-write") at \(mountPath)"
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("container", .string(input.reference)),
            TraceAttribute("read_only", .bool(input.readOnly)),
        ]
        if let path = input.guestPath {
            attrs.append(TraceAttribute("path", .string(path)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
        if parsed.flag("rw"), parsed.flag("ro") {
            throw OperationError(.invalidArgument, "--rw and --ro cannot be combined")
        }
        let readOnly = !parsed.flag("rw")
        let container = try parsed.requiredPositional(0, name: "container")
        let dir = parsed.optionalPositional(1).map { context.invocation.guestPath($0) }
        return Input(reference: container, guestPath: dir, readOnly: readOnly)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        _ = try await context.requireLinuxRuntime()
        let container = try await MainActor.run {
            let store = context.services.containers
            let resolved = try store.resolve(input.reference)
            guard resolved.id != store.activeContainerID else {
                throw ContainerError.active(resolved.metadata.name)
            }
            guard resolved.metadata.linux != nil else {
                throw OperationError(.unsupportedPlatform, "\(resolved.metadata.name) is not a Linux container")
            }
            return resolved
        }
        context.target("container", id: container.id, name: container.metadata.name)
        let mountPath = input.guestPath ?? "/mnt/\(container.metadata.name)"
        do {
            try await context.services.containers.mount(container, at: mountPath, readOnly: input.readOnly)
        } catch let error as LinuxError {
            switch error {
            case .EBUSY:
                throw OperationError(.busy, "the container or the directory is in use", underlying: error)
            case .ENOTEMPTY:
                throw OperationError(.invalidState, "the directory isn’t empty", underlying: error)
            default:
                throw error
            }
        }
        return Output(
            containerID: container.id,
            containerName: container.metadata.name,
            mountPath: mountPath,
            readOnly: input.readOnly
        )
    }
}

nonisolated struct ContainerDiskUnmountOperation: AppOperation {
    static let id = "container.umount"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "umount"],
        aliases: ["unmount"],
        summary: "Unmount the disk of another Linux container",
        arguments: [
            CLIArgument("target", description: "Container name, ID, or guest directory", completion: ContainerCompletionHelpers.allContainers(linuxOnly: true, excludeActive: true)),
        ]
    )

    struct Input: Sendable {
        let reference: String
        let guestPathCandidate: String
    }

    struct Output: OperationOutput, Equatable {
        let containerID: String
        let containerName: String

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("target", .string(input.reference))]
    }

    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
        let target = try parsed.requiredPositional(0, name: "target")
        return Input(reference: target, guestPathCandidate: context.invocation.guestPath(target))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let container: Container = try await MainActor.run {
            let store = context.services.containers
            if let byPath = store.container(mountedAt: input.guestPathCandidate) {
                return byPath
            }
            let resolved = try store.resolve(input.reference)
            guard resolved.id != store.activeContainerID else {
                throw ContainerError.active(resolved.metadata.name)
            }
            return resolved
        }
        context.target("container", id: container.id, name: container.metadata.name)
        do {
            try await context.services.containers.unmount(container)
        } catch let error as LinuxError where error == .EBUSY {
            throw OperationError(.busy, "the container or the directory is in use", underlying: error)
        }
        return Output(containerID: container.id, containerName: container.metadata.name)
    }
}

nonisolated struct ContainerChrootOperation: AppOperation {
    static let id = "container.chroot"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["container", "chroot"],
        synopsisOverride: "<container> [--] [<command...>]",
        summary: "Run a command or shell in another Linux container",
        arguments: [
            CLIArgument("container", description: "Container name or ID", completion: ContainerCompletionHelpers.allContainers(linuxOnly: true, excludeActive: true)),
            CLIArgument("command", description: "Command and arguments", multiplicity: .zeroOrMore),
        ],
        supportsJSON: false,
        stopsOptionParsingAtFirstPositional: true
    )

    struct Input: Sendable {
        let reference: String
        let command: [String]
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs = [TraceAttribute("container", .string(input.reference))]
        if !input.command.isEmpty {
            attrs.append(TraceAttribute("command", .list(input.command.map(TraceValue.string))))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let container = try parsed.requiredPositional(0, name: "container")
        var tail = Array(parsed.positionals.dropFirst())
        if tail.first == "--" {
            tail.removeFirst()
        }
        return Input(reference: container, command: tail)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> RawExitOutput {
        guard let invocation = context.invocation, case let .guest(guest) = invocation.origin else {
            throw OperationError(
                .missingPrecondition,
                "container chroot requires an in-container guest session (run via 'swipterm exec -- swipterm container chroot \(input.reference)')"
            )
        }
        _ = try await context.requireLinuxRuntime()
        let container = try await MainActor.run {
            let store = context.services.containers
            let resolved = try store.resolve(input.reference)
            guard resolved.id != store.activeContainerID else {
                throw ContainerError.active(resolved.metadata.name)
            }
            guard resolved.metadata.linux != nil else {
                throw OperationError(.unsupportedPlatform, "\(resolved.metadata.name) is not a Linux container")
            }
            return resolved
        }
        context.target("container", id: container.id, name: container.metadata.name)
        let name = container.metadata.name
        let status = try await context.services.containers.withDisk(id: container.id, name: name) { disk in
            let process: LinuxProcess
            if input.command.isEmpty {
                process = try await disk.shell(environment: invocation.environment, hostname: name, attachedTo: guest)
            } else {
                var environment = invocation.environment.filter { key, _ in
                    ["TERM", "COLORTERM", "LANG", "LANGUAGE", "TZ"].contains(key) || key.hasPrefix("LC_")
                }
                environment["PATH"] = ContainerProvisioner.path
                environment["HOME"] = "/root"
                process = try await disk.spawn(
                    LinuxProcess.Configuration(
                        executablePath: input.command[0],
                        arguments: Array(input.command.dropFirst()),
                        environment: environment,
                        workingDirectory: "/"
                    ),
                    hostname: name,
                    attachedTo: guest
                )
            }
            return await withTaskCancellationHandler {
                await process.termination
            } onCancel: {
                try? process.send(.kill)
            }.exitStatus
        }
        return RawExitOutput(status: status)
    }
}
