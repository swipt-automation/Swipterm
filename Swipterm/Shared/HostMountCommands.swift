import Foundation
import SwiptermKit
import UniformTypeIdentifiers

nonisolated enum MountOperations {
    static func registerAll(on registry: OperationRegistry) {
        registry.register(MountCommandOperation.self)
        registry.register(MountRemoveOperation.self)
    }

    static func translateError(_ error: any Error) -> any Error {
        if error is LinuxError {
            return OperationError.classify(error).errorCode == OperationError.Code.busy.rawValue
                ? OperationError(.busy, HostMountStore.describe(error), underlying: error)
                : OperationError(.ioError, HostMountStore.describe(error), underlying: error)
        }
        return error
    }

    @MainActor
    static func makeSummary(_ entry: HostMountStore.Entry) -> HostMountSummary {
        HostMountSummary(
            hostPath: entry.mount.hostPath,
            displayHost: entry.mount.displayHost,
            guestPath: entry.mount.guestPath,
            isReadOnly: entry.mount.isReadOnly,
            isSaved: entry.isSaved,
            isMounted: entry.isMounted,
            failure: entry.failure
        )
    }

    static func completeActiveOrSavedMounts(
        in context: CLICompletionContext,
        failedOnly: Bool = false
    ) async -> [(value: String, description: String)] {
        let mounts = await MainActor.run {
            context.services.hostMounts.entries
                .filter { !failedOnly || $0.failure != nil || !$0.isMounted }
                .map { ($0.mount.guestPath, context.invocation.displayPath($0.mount.displayHost)) }
        }
        return mounts.filter { $0.0.hasPrefix(context.current) }
    }

    static func hostDirectoryDefaults(caller: HostCommands.Caller) -> [(value: String, description: String)] {
        let fm = FileManager.default
        var defaults: [(String, String)] = [
            (HostMount.homeDirectory + "/Documents", "Host Documents"),
            (HostMount.homeDirectory, "Host home directory"),
        ]
        if let root = JailbreakRoot.directory {
            defaults.append((root, "Jailbreak root"))
        }
        return defaults
            .filter { fm.fileExists(atPath: $0.0) }
            .map { (caller == .host ? JailbreakRoot.shellPath($0.0) : $0.0, $0.1) }
    }
}

nonisolated struct HostMountSummary: OperationOutput, Codable, Equatable {
    let hostPath: String
    let displayHost: String
    let guestPath: String
    let isReadOnly: Bool
    let isSaved: Bool
    let isMounted: Bool
    let failure: String?

    func renderText(context: OperationTextContext) -> String {
        let mode = isReadOnly ? "read-only" : "read-write"
        return "Mounted \(context.displayPath(displayHost)) \(mode) at \(guestPath)"
    }
}

nonisolated struct HostMountListOutput: OperationOutput, Equatable {
    let mounts: [HostMountSummary]

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(mounts)
    }

    func renderText(context: OperationTextContext) -> String {
        guard !mounts.isEmpty else { return "" }
        let hasFailures = mounts.contains { $0.failure != nil }
        var rows = [["HOST", "GUEST", "MODE", "PERSIST"] + (hasFailures ? ["ERROR"] : [])]
        for entry in mounts {
            let mode = entry.isMounted ? (entry.isReadOnly ? "ro" : "rw") : "unmounted"
            rows.append([
                context.displayPath(entry.displayHost),
                entry.guestPath,
                mode,
                entry.isSaved ? "yes" : "no",
            ] + (hasFailures ? [entry.failure ?? ""] : []))
        }
        return HostCommands.table(rows)
    }
}

nonisolated struct MountListOperation: AppOperation {
    static let id = "mount.list"

    static func perform(_: EmptyInput, context: OperationContext) async throws -> HostMountListOutput {
        let summaries = await MainActor.run {
            context.services.hostMounts.entries.map(MountOperations.makeSummary)
        }
        return HostMountListOutput(mounts: summaries)
    }
}

nonisolated struct MountCreateOperation: AppOperation {
    static let id = "mount.create"

    struct Input: Sendable {
        let mount: HostMount
        var persist: Bool
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("host", .string(input.mount.hostPath)),
            TraceAttribute("guest", .string(input.mount.guestPath)),
            TraceAttribute("read_only", .bool(input.mount.isReadOnly)),
            TraceAttribute("persist", .bool(input.persist)),
        ]
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> HostMountSummary {
        do {
            try await context.services.hostMounts.mount(input.mount, persist: input.persist)
            return await MainActor.run {
                if let entry = context.services.hostMounts.entries.first(where: { $0.mount.guestPath == input.mount.guestPath }) {
                    return MountOperations.makeSummary(entry)
                }
                return HostMountSummary(
                    hostPath: input.mount.hostPath,
                    displayHost: input.mount.displayHost,
                    guestPath: input.mount.guestPath,
                    isReadOnly: input.mount.isReadOnly,
                    isSaved: input.persist,
                    isMounted: true,
                    failure: nil
                )
            }
        } catch {
            throw MountOperations.translateError(error)
        }
    }
}

nonisolated struct MountUpdateOperation: AppOperation {
    static let id = "mount.update"

    struct Input: Sendable {
        let originalGuestPath: String
        let mount: HostMount
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("from", .string(input.originalGuestPath)),
            TraceAttribute("host", .string(input.mount.hostPath)),
            TraceAttribute("guest", .string(input.mount.guestPath)),
            TraceAttribute("read_only", .bool(input.mount.isReadOnly)),
        ]
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> HostMountSummary {
        do {
            try await context.services.hostMounts.update(from: input.originalGuestPath, to: input.mount)
            return await MainActor.run {
                if let entry = context.services.hostMounts.entries.first(where: { $0.mount.guestPath == input.mount.guestPath }) {
                    return MountOperations.makeSummary(entry)
                }
                return HostMountSummary(
                    hostPath: input.mount.hostPath,
                    displayHost: input.mount.displayHost,
                    guestPath: input.mount.guestPath,
                    isReadOnly: input.mount.isReadOnly,
                    isSaved: true,
                    isMounted: true,
                    failure: nil
                )
            }
        } catch {
            throw MountOperations.translateError(error)
        }
    }
}

nonisolated struct MountRetryOperation: AppOperation {
    static let id = "mount.retry"

    struct Input: Sendable {
        var guestPath: String?
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        if let guestPath = input.guestPath {
            return [TraceAttribute("guest", .string(guestPath))]
        }
        return []
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> HostMountListOutput {
        do {
            let entries = try await context.services.hostMounts.retry(guestPath: input.guestPath)
            let summaries = await MainActor.run { entries.map(MountOperations.makeSummary) }
            return HostMountListOutput(mounts: summaries)
        } catch {
            throw MountOperations.translateError(error)
        }
    }
}

nonisolated struct MountCommandOperation: AppOperation {
    static let id = "mount.command"

    private static var synopsisArguments: String {
        HostMount.allowsArbitraryPaths
            ? "[options] [<host-dir> [<dir>]]"
            : "[options] [<dir>]"
    }

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["mount"],
        synopsisOverride: synopsisArguments,
        summary: "Mount, edit, retry, or list host directories",
        options: [
            CLIOption(short: "l", long: "list", kind: .flag, description: "List active and saved mounts"),
            CLIOption(short: "c", long: "pick", aliases: ["choose"], kind: .flag, description: "Choose a host folder interactively"),
            CLIOption(short: "r", long: "ro", kind: .flag, description: "Mount read-only"),
            CLIOption(short: "w", long: "rw", kind: .flag, description: "Mount read-write (default)"),
            CLIOption(short: "p", long: "persist", kind: .flag, description: "Mount automatically on startup"),
            CLIOption(
                short: "e",
                long: "edit",
                kind: .value(placeholder: "<dir>"),
                description: "Update an existing saved mount",
                completion: .dynamic { context in
                    await MountOperations.completeActiveOrSavedMounts(in: context)
                }
            ),
            CLIOption(
                long: "retry",
                kind: .flag,
                description: "Retry failed startup mounts (or the specified <dir>)"
            ),
        ],
        arguments: [
            CLIArgument("path", multiplicity: .zeroOrMore, completion: .dynamic { context in
                let prior = Array(context.words.dropLast())
                if prior.contains("--retry") {
                    return await MountOperations.completeActiveOrSavedMounts(in: context, failedOnly: true)
                }
                let usedPick = prior.contains("--pick") || prior.contains("--choose") || prior.contains { token in
                    token.hasPrefix("-") && !token.hasPrefix("--") && token.dropFirst().contains("c")
                }
                let nonFlagPrior = prior.filter { !$0.hasPrefix("-") }
                guard HostMount.allowsArbitraryPaths, !usedPick, nonFlagPrior.isEmpty else {
                    return []
                }
                if context.current.isEmpty {
                    return MountOperations.hostDirectoryDefaults(caller: context.caller)
                }
                return await CLICompletion.hostDirectories.candidates(in: context)
            }),
        ]
    )

    enum Input: Sendable {
        case list
        case retry(guestPath: String?)
        case edit(
            originalTarget: String,
            pick: Bool,
            rawHost: String?,
            rawGuest: String?,
            readOnlyOverride: Bool?
        )
        case create(
            pick: Bool,
            rawHost: String?,
            rawGuest: String?,
            readOnly: Bool,
            persist: Bool
        )
    }

    enum Output: OperationOutput {
        case list(HostMountListOutput)
        case single(HostMountSummary)

        func encode(to encoder: any Encoder) throws {
            switch self {
            case let .list(list):
                try list.encode(to: encoder)
            case let .single(item):
                try item.encode(to: encoder)
            }
        }

        func renderText(context: OperationTextContext) -> String {
            switch self {
            case let .list(list):
                list.renderText(context: context)
            case let .single(item):
                item.renderText(context: context)
            }
        }
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let pick = parsed.flag("pick")
        let roFlag = parsed.flag("ro")
        let rwFlag = parsed.flag("rw")
        let persist = parsed.flag("persist")
        let listFlag = parsed.flag("list")
        let retryFlag = parsed.flag("retry")
        let editTarget = parsed.value("edit")

        if roFlag, rwFlag {
            throw OperationError(.invalidArgument, "--ro and --rw cannot be combined")
        }

        if listFlag {
            guard !pick, !roFlag, !rwFlag, !persist, !retryFlag, editTarget == nil, parsed.positionals.isEmpty else {
                throw OperationError(.invalidArgument, "--list cannot be combined with mount modification options")
            }
            return .list
        }

        if retryFlag {
            guard !pick, !roFlag, !rwFlag, !persist, editTarget == nil, parsed.positionals.count <= 1 else {
                throw OperationError(.invalidArgument, "--retry takes at most one mount point")
            }
            return .retry(guestPath: parsed.optionalPositional(0))
        }

        if let editTarget {
            guard parsed.positionals.count <= 2 else {
                throw OperationError(.invalidArgument, "unexpected argument: \(parsed.positionals[2])")
            }
            let readOnlyOverride: Bool? = roFlag ? true : (rwFlag ? false : nil)
            if !HostMount.allowsArbitraryPaths || pick {
                guard parsed.positionals.count <= 1 else {
                    throw OperationError(.invalidArgument, "--pick takes at most one destination mount point")
                }
                return .edit(
                    originalTarget: editTarget,
                    pick: pick,
                    rawHost: nil,
                    rawGuest: parsed.optionalPositional(0),
                    readOnlyOverride: readOnlyOverride
                )
            }
            if parsed.positionals.count == 2 {
                return .edit(
                    originalTarget: editTarget,
                    pick: false,
                    rawHost: parsed.positionals[0],
                    rawGuest: parsed.positionals[1],
                    readOnlyOverride: readOnlyOverride
                )
            }
            return .edit(
                originalTarget: editTarget,
                pick: false,
                rawHost: parsed.optionalPositional(0),
                rawGuest: nil,
                readOnlyOverride: readOnlyOverride
            )
        }

        let hasCreateOptions = pick || roFlag || rwFlag || persist
        if parsed.positionals.isEmpty, !hasCreateOptions {
            return .list
        }

        let readOnly = roFlag
        if !HostMount.allowsArbitraryPaths || pick {
            guard parsed.positionals.count <= 1 else {
                throw OperationError(.invalidArgument, "too many arguments")
            }
            return .create(
                pick: true,
                rawHost: nil,
                rawGuest: parsed.optionalPositional(0),
                readOnly: readOnly,
                persist: persist
            )
        }

        guard !parsed.positionals.isEmpty, parsed.positionals.count <= 2 else {
            throw OperationError(.invalidArgument, "expected <host-dir> [<dir>]")
        }
        return .create(
            pick: false,
            rawHost: parsed.positionals[0],
            rawGuest: parsed.optionalPositional(1),
            readOnly: readOnly,
            persist: persist
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let guestWorkingDirectory = context.invocation?.guestWorkingDirectory ?? "/"

        switch input {
        case .list:
            let hasActiveOrSaved = await MainActor.run {
                context.services.containers.activeContainerID != nil || !context.services.hostMounts.savedMounts.isEmpty
            }
            if !hasActiveOrSaved {
                throw ContainerError.noMachine
            }
            return try await .list(MountListOperation.perform(EmptyInput(), context: context))

        case let .retry(rawTarget):
            let resolvedTarget: String?
            if let rawTarget {
                let candidateHost = context.invocation?.hostPath(rawTarget)
                resolvedTarget = try await MainActor.run {
                    try context.services.hostMounts.resolveUnmountTarget(
                        rawTarget,
                        hostPath: candidateHost,
                        workingDirectory: guestWorkingDirectory
                    )
                }
            } else {
                resolvedTarget = nil
            }
            return try await .list(MountRetryOperation.perform(.init(guestPath: resolvedTarget), context: context))

        case let .create(pick, rawHost, rawGuest, readOnly, persist):
            let explicitGuest: String?
            if let rawGuest {
                guard let normalized = HostMount.normalizedGuestPath(rawGuest, relativeTo: guestWorkingDirectory) else {
                    throw HostMountError.invalidGuestPath(rawGuest)
                }
                explicitGuest = normalized
            } else {
                explicitGuest = nil
            }

            let item: HostMount
            if pick {
                let selected = try await context.prompt.requestFiles(FilePromptRequest(
                    title: "Mount Directory",
                    mode: .openDirectory,
                    usesSystemPickerWhenForeground: true
                ))
                guard case let .hostURL(url) = selected.first else {
                    throw OperationError(.invalidArgument, "expected a host folder selection")
                }
                let folder = try HostMount.Folder(url)
                let guestPath = explicitGuest ?? HostMount.defaultGuestPath(forHostPath: folder.path, displayName: folder.displayName)
                item = HostMount(
                    hostPath: folder.path,
                    guestPath: guestPath,
                    isReadOnly: readOnly,
                    displayName: HostMount.allowsArbitraryPaths ? nil : folder.displayName,
                    bookmark: folder.bookmark
                )
            } else {
                guard let rawHost, let hostPath = context.invocation?.hostPath(rawHost) ?? HostMount.normalizedHostPath(rawHost) else {
                    throw HostMountError.invalidHostPath(rawHost ?? "")
                }
                let guestPath = explicitGuest ?? HostMount.defaultGuestPath(forHostPath: hostPath)
                item = HostMount(hostPath: hostPath, guestPath: guestPath, isReadOnly: readOnly)
            }
            return try await .single(MountCreateOperation.perform(.init(mount: item, persist: persist), context: context))

        case let .edit(originalTarget, pick, rawHost, rawGuest, readOnlyOverride):
            let candidateHost = context.invocation?.hostPath(originalTarget)
            let existing = try await MainActor.run { () -> HostMount in
                let guestPath = try context.services.hostMounts.resolveUnmountTarget(
                    originalTarget,
                    hostPath: candidateHost,
                    workingDirectory: guestWorkingDirectory
                )
                guard let entry = context.services.hostMounts.entries.first(where: { $0.mount.guestPath == guestPath }) else {
                    throw HostMountError.notMounted(originalTarget)
                }
                return entry.mount
            }

            var updated = existing
            if let readOnlyOverride {
                updated.isReadOnly = readOnlyOverride
            }
            if pick {
                let selected = try await context.prompt.requestFiles(FilePromptRequest(
                    title: "Mount Directory",
                    mode: .openDirectory,
                    usesSystemPickerWhenForeground: true
                ))
                guard case let .hostURL(url) = selected.first else {
                    throw OperationError(.invalidArgument, "expected a host folder selection")
                }
                let folder = try HostMount.Folder(url)
                updated.hostPath = folder.path
                updated.displayName = HostMount.allowsArbitraryPaths ? nil : folder.displayName
                updated.bookmark = folder.bookmark
            } else if let rawHost {
                guard let hostPath = context.invocation?.hostPath(rawHost) ?? HostMount.normalizedHostPath(rawHost) else {
                    throw HostMountError.invalidHostPath(rawHost)
                }
                updated.hostPath = hostPath
                updated.displayName = nil
                updated.bookmark = nil
            }
            if let rawGuest {
                guard let normalized = HostMount.normalizedGuestPath(rawGuest, relativeTo: guestWorkingDirectory) else {
                    throw HostMountError.invalidGuestPath(rawGuest)
                }
                updated.guestPath = normalized
            }
            return try await .single(MountUpdateOperation.perform(
                .init(originalGuestPath: existing.guestPath, mount: updated),
                context: context
            ))
        }
    }
}

nonisolated struct MountRemoveOperation: AppOperation {
    static let id = "mount.remove"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["umount"],
        aliases: ["unmount"],
        summary: "Unmount a host directory",
        options: [
            CLIOption(long: "keep-saved", kind: .flag, description: "Keep saved startup mount configuration"),
        ],
        arguments: [
            CLIArgument("dir", description: "Guest mount point or host directory", completion: .dynamic { context in
                await MountOperations.completeActiveOrSavedMounts(in: context)
            }),
        ]
    )

    struct Input: Sendable {
        let target: String
        var removeSaved = true
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("target", .string(input.target)),
            TraceAttribute("remove_saved", .bool(input.removeSaved)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(
            target: parsed.requiredPositional(0, name: "dir"),
            removeSaved: !parsed.flag("keep-saved")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        let workingDirectory = context.invocation?.guestWorkingDirectory ?? "/"
        let hostCandidate = context.invocation?.hostPath(input.target) ?? HostMount.normalizedHostPath(input.target)
        let guestPath = try await MainActor.run {
            if !input.removeSaved, context.services.containers.activeContainerID == nil {
                throw ContainerError.noMachine
            }
            if context.services.containers.activeContainerID == nil,
               context.services.hostMounts.savedMounts.isEmpty
            {
                throw ContainerError.noMachine
            }
            return try context.services.hostMounts.resolveUnmountTarget(
                input.target,
                hostPath: hostCandidate,
                workingDirectory: workingDirectory
            )
        }
        do {
            try await context.services.hostMounts.unmount(guestPath: guestPath, removeSaved: input.removeSaved)
            return EmptyOutput()
        } catch {
            throw MountOperations.translateError(error)
        }
    }
}
