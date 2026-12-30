import Foundation
import SwiptermKit

nonisolated enum CoreOperations {
    static func registerAll(on registry: OperationRegistry) {
        registry.register(ExecOperation.self)
        registry.register(TraceOperation.self)
        registry.registerGroup(CLIGroupSpec(
            path: ["task"],
            summary: "Manage long-running tasks",
            defaultSubcommand: "list"
        ))
        registry.register(TaskListOperation.self)
        registry.register(TaskShowOperation.self)
        registry.register(TaskLogsOperation.self)
        registry.register(TaskWaitOperation.self)
        registry.register(TaskCancelOperation.self)
        registry.register(TaskRetryOperation.self)
        registry.register(CompletionOperation.self)
    }
}

nonisolated struct TraceOperation: AppOperation {
    static let id = "trace.inspect"
    static let recordsTrace = false

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["trace"],
        summary: "Inspect causal operation traces",
        options: [
            CLIOption(short: "l", long: "last", kind: .flag, description: "Show only the most recent trace"),
            CLIOption(short: "f", long: "failed", kind: .flag, description: "Show only failed traces"),
            CLIOption(short: "n", long: "limit", kind: .value(placeholder: "<count>"), description: "Maximum number of traces to show (default: 20)"),
            CLIOption(long: "clear", kind: .flag, description: "Clear completed traces"),
        ],
        arguments: [
            CLIArgument("id", description: "Trace ID, 'last', or 'clear'", multiplicity: .optional, completion: .dynamic { context in
                var candidates: [(value: String, description: String)] = [
                    ("last", "Most recent trace"),
                    ("clear", "Clear completed traces"),
                ]
                for snapshot in context.services.traces.snapshots(limit: 50).reversed() {
                    candidates.append((snapshot.shortID, "\(snapshot.operation) [\(snapshot.status.rawValue)]"))
                }
                return candidates.filter { $0.value.hasPrefix(context.current) }
            }),
        ]
    )

    struct Input: Sendable {
        enum Target: Sendable {
            case list(limit: Int, failedOnly: Bool)
            case single(String)
            case latest(failedOnly: Bool)
            case clear
        }

        let target: Target
    }

    enum Output: OperationOutput {
        case list([TraceTreeSnapshot])
        case single(TraceTreeSnapshot)
        case cleared(Int)

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .list(trees):
                try container.encode(trees)
            case let .single(tree):
                try container.encode(tree)
            case let .cleared(count):
                try container.encode(["cleared": count])
            }
        }

        func renderText(context _: OperationTextContext) -> String {
            switch self {
            case let .list(trees):
                return trees.map { $0.renderText() }.joined(separator: "\n\n")
            case let .single(tree):
                return tree.renderText()
            case let .cleared(count):
                return "Cleared \(count) \(count == 1 ? "trace" : "traces")."
            }
        }
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let positional = parsed.optionalPositional(0)
        if parsed.flag("clear") || positional == "clear" {
            if parsed.flag("last") || parsed.flag("failed") || parsed.value("limit") != nil {
                throw OperationError(.invalidArgument, "--clear cannot be combined with filter options")
            }
            return Input(target: .clear)
        }
        if let positional {
            if parsed.value("limit") != nil {
                throw OperationError(.invalidArgument, "--limit cannot be combined with a trace ID")
            }
            return Input(target: .single(positional))
        }
        let failedOnly = parsed.flag("failed")
        if parsed.flag("last") {
            return Input(target: .latest(failedOnly: failedOnly))
        }
        var limit = 20
        if let rawLimit = parsed.value("limit") {
            guard let parsedLimit = Int(rawLimit), parsedLimit > 0 else {
                throw OperationError(.invalidArgument, "invalid limit: \(rawLimit)")
            }
            limit = parsedLimit
        }
        return Input(target: .list(limit: limit, failedOnly: failedOnly))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        switch input.target {
        case let .list(limit, failedOnly):
            return .list(context.services.traces.snapshots(limit: limit, failedOnly: failedOnly))
        case let .single(reference):
            return try .single(context.services.traces.resolve(reference))
        case let .latest(failedOnly):
            guard let latest = context.services.traces.latestSnapshot(failedOnly: failedOnly) else {
                throw OperationError(.notFound, failedOnly ? "no failed traces" : "no recorded traces")
            }
            return .single(latest)
        case .clear:
            return .cleared(context.services.traces.clearCompleted())
        }
    }
}

nonisolated extension OperationTaskSnapshot: OperationOutput {
    var exitStatus: Int32 {
        switch status {
        case "failed", "canceled": 1
        default: 0
        }
    }

    func renderText(context _: OperationTextContext) -> String {
        var lines = [
            "id: \(id)",
            "kind: \(kind)",
            "title: \(title)",
            "status: \(status)",
            "attempt: \(attempt)",
        ]
        if let target {
            lines.append("target: \(target)")
        }
        if let progress {
            lines.append("progress: \(Int((progress * 100).rounded()))%")
        }
        if let step, !step.isEmpty {
            lines.append("step: \(step)")
        }
        if let startedAt {
            lines.append("started: \(startedAt.ISO8601Format())")
        }
        if let endedAt {
            lines.append("ended: \(endedAt.ISO8601Format())")
        }
        if let traceID {
            lines.append("trace: \(String(traceID.prefix(8)))")
        }
        if let errorCode, let errorMessage {
            lines.append("error [\(errorCode)]: \(errorMessage)")
        }
        if let logs, !logs.isEmpty {
            let trimmed = logs.trimmingCharacters(in: .newlines)
            if !trimmed.isEmpty {
                lines.append("\nlogs:\n\(trimmed)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

private nonisolated func completeTasks(
    in context: CLICompletionContext,
    filter: @escaping @Sendable (OperationTask.State) -> Bool = { _ in true }
) async -> [(value: String, description: String)] {
    let items = await MainActor.run {
        context.services.tasks.tasks
            .filter { filter($0.state) }
            .reversed()
            .map { (String($0.id.prefix(8)), "\($0.title) [\($0.state.statusName)]") }
    }
    return ([("last", "Most recent task")] + items).filter { $0.0.hasPrefix(context.current) }
}

nonisolated struct TaskListOperation: AppOperation {
    static let id = "task.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["task", "list"],
        aliases: ["ls"],
        summary: "List long-running tasks",
        options: [
            CLIOption(short: "r", long: "running", kind: .flag, description: "Show only currently running tasks"),
        ]
    )

    struct Input: Sendable {
        var runningOnly = false
    }

    struct Output: OperationOutput {
        let tasks: [OperationTaskSnapshot]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(tasks)
        }

        func renderText(context _: OperationTextContext) -> String {
            guard !tasks.isEmpty else { return "" }
            var rows = [["ID", "KIND", "STATUS", "PROGRESS", "TITLE"]]
            for task in tasks {
                let progressText = task.progress.map { "\(Int(($0 * 100).rounded()))%" } ?? "-"
                rows.append([task.shortID, task.kind, task.status, progressText, task.title])
            }
            return HostCommands.table(rows)
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("running_only", .bool(input.runningOnly))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        Input(runningOnly: parsed.flag("running"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let snapshots = await MainActor.run {
            let list = input.runningOnly ? context.services.tasks.activeTasks : context.services.tasks.tasks
            return list.map { $0.snapshot() }
        }
        return Output(tasks: snapshots)
    }
}

nonisolated struct TaskShowOperation: AppOperation {
    static let id = "task.show"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["task", "show"],
        aliases: ["inspect"],
        summary: "Inspect a task and its state",
        options: [
            CLIOption(long: "logs", kind: .flag, description: "Include captured console output"),
        ],
        arguments: [
            CLIArgument("id", description: "Task ID or 'last'", completion: .dynamic { await completeTasks(in: $0) }),
        ]
    )

    struct Input: Sendable {
        let id: String
        var includeLogs = false
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("id", .string(input.id)),
            TraceAttribute("logs", .bool(input.includeLogs)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(
            id: parsed.requiredPositional(0, name: "id"),
            includeLogs: parsed.flag("logs")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> OperationTaskSnapshot {
        let task = try await MainActor.run { try context.services.tasks.resolve(input.id) }
        context.target("task", id: task.id)
        let logs = input.includeLogs ? await task.plainLogs() : nil
        return await MainActor.run { task.snapshot(logs: logs) }
    }
}

nonisolated struct TaskLogsOperation: AppOperation {
    static let id = "task.logs"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["task", "logs"],
        summary: "Read or follow task console output",
        options: [
            CLIOption(short: "f", long: "follow", kind: .flag, description: "Follow live output while running"),
        ],
        arguments: [
            CLIArgument("id", description: "Task ID or 'last'", completion: .dynamic { await completeTasks(in: $0) }),
        ]
    )

    struct Input: Sendable {
        let id: String
        var follow = false
    }

    struct Output: OperationOutput {
        let id: String
        let logs: String
        let streamedLive: Bool

        var writesFormattedOutput: Bool {
            !streamedLive
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(id, forKey: .id)
            try container.encode(logs, forKey: .logs)
        }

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
        let (task, isRunning) = try await MainActor.run {
            let resolved = try context.services.tasks.resolve(input.id)
            return (resolved, resolved.state == .running)
        }
        context.target("task", id: task.id)
        if input.follow, isRunning, context.outputFormat == .text, let invocation = context.invocation {
            context.decision("follow_mode", outcome: "live_console")
            try await Self.followLive(task, invocation: invocation)
            return Output(id: task.id, logs: "", streamedLive: true)
        }
        if input.follow, isRunning {
            _ = await task.completion()
        }
        let logs = await task.plainLogs()
        return Output(id: task.id, logs: logs, streamedLive: false)
    }

    @MainActor
    private static func followLive(_ task: OperationTask, invocation: HostCommands.Invocation) async throws {
        _ = try await invocation.show(task.console) {
            await task.completion()
        }
    }
}

nonisolated struct TaskWaitOperation: AppOperation {
    static let id = "task.wait"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["task", "wait"],
        summary: "Wait for a running task to finish",
        arguments: [
            CLIArgument("id", description: "Task ID or 'last'", completion: .dynamic {
                await completeTasks(in: $0) { $0 == .running }
            }),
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

    static func perform(_ input: Input, context: OperationContext) async throws -> OperationTaskSnapshot {
        let task = try await MainActor.run { try context.services.tasks.resolve(input.id) }
        context.target("task", id: task.id)
        return try await task.wait()
    }
}

nonisolated struct TaskCancelOperation: AppOperation {
    static let id = "task.cancel"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["task", "cancel"],
        summary: "Cancel a running or failed task",
        arguments: [
            CLIArgument("id", description: "Task ID or 'last'", completion: .dynamic {
                await completeTasks(in: $0) { state in
                    if case .running = state { return true }
                    if case .failed = state { return true }
                    return false
                }
            }),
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

    static func perform(_ input: Input, context: OperationContext) async throws -> OperationTaskSnapshot {
        try await MainActor.run {
            let task = try context.services.tasks.resolve(input.id)
            context.target("task", id: task.id)
            task.cancel()
            return task.snapshot()
        }
    }
}

nonisolated struct TaskRetryOperation: AppOperation {
    static let id = "task.retry"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["task", "retry"],
        summary: "Retry a failed or canceled task",
        options: [
            CLIOption(short: "w", long: "wait", kind: .flag, description: "Wait for the retried attempt to complete"),
        ],
        arguments: [
            CLIArgument("id", description: "Task ID or 'last'", completion: .dynamic { context in
                let items = await MainActor.run {
                    context.services.tasks.tasks
                        .filter { $0.isRetryable && $0.state != .running }
                        .reversed()
                        .map { (String($0.id.prefix(8)), "\($0.title) [\($0.state.statusName)]") }
                }
                return items.filter { $0.0.hasPrefix(context.current) }
            }),
        ]
    )

    struct Input: Sendable {
        let id: String
        var wait = false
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

    static func perform(_ input: Input, context: OperationContext) async throws -> OperationTaskSnapshot {
        let task = try await MainActor.run {
            let resolved = try context.services.tasks.resolve(input.id)
            context.target("task", id: resolved.id)
            try resolved.retry()
            return resolved
        }
        if input.wait {
            return try await task.wait()
        }
        return await MainActor.run { task.snapshot() }
    }
}

nonisolated struct CompletionOperation: AppOperation {
    static let id = "cli.completion"
    static let recordsTrace = false

    private static let shells: [(value: String, description: String)] = [
        ("bash", "Bash completion script"),
        ("zsh", "Zsh completion script"),
        ("fish", "Fish completion script"),
        ("nushell", "Nushell completion script"),
    ]

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["completion"],
        synopsisOverride: "<bash|zsh|fish|nushell>",
        summary: "Generate shell completion script",
        arguments: [
            CLIArgument("shell", description: "Target shell", completion: .values(shells)),
        ],
        supportsJSON: false
    )

    enum Shell: String, Sendable {
        case bash
        case zsh
        case fish
        case nushell

        init?(argument: String) {
            switch argument {
            case "bash": self = .bash
            case "zsh": self = .zsh
            case "fish": self = .fish
            case "nushell", "nu": self = .nushell
            default: return nil
            }
        }

        var script: String {
            switch self {
            case .bash: ShellCompletion.bashScript
            case .zsh: ShellCompletion.zshScript
            case .fish: ShellCompletion.fishScript
            case .nushell: ShellCompletion.nushellScript
            }
        }
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Shell {
        let raw = try parsed.requiredPositional(0, name: "shell")
        guard let shell = Shell(argument: raw) else {
            throw OperationError(.invalidArgument, "unsupported shell: \(raw)")
        }
        return shell
    }

    static func perform(_ input: Shell, context _: OperationContext) async throws -> TextOutput {
        TextOutput(input.script, appendsTrailingNewline: false)
    }
}
