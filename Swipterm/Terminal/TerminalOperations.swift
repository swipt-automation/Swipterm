import Foundation
import SwiftUI
import SwiptermSupport

nonisolated enum TerminalOperations {
    static func registerAll(on registry: OperationRegistry) {
        registry.registerGroup(CLIGroupSpec(
            path: ["tab"],
            summary: "Manage terminal tabs and shortcuts",
            defaultSubcommand: "list"
        ))
        registry.register(TabListOperation.self)
        registry.register(TabNewOperation.self)
        registry.register(TabSelectOperation.self)
        registry.register(TabMoveOperation.self)
        registry.register(TabReorderOperation.self)
        registry.register(TabCloseOperation.self)
        registry.register(TabRetryOperation.self)
        registry.register(TabReadOperation.self)
        registry.register(TabWriteOperation.self)
        registry.register(TabFindOperation.self)

        registry.registerGroup(CLIGroupSpec(
            path: ["tab", "shortcut"],
            aliases: ["shortcuts"],
            summary: "Manage terminal shortcuts",
            defaultSubcommand: "list"
        ))
        registry.register(TabShortcutListOperation.self)
        registry.register(TabShortcutAddOperation.self)
        registry.register(TabShortcutUpdateOperation.self)
        registry.register(TabShortcutDeleteOperation.self)
        registry.register(TabShortcutMoveOperation.self)
        registry.register(TabShortcutReorderOperation.self)
    }
}

nonisolated extension TerminalSession.Snapshot: OperationOutput {
    var statusLabel: String {
        let detail = switch status {
        case .starting:
            "starting"
        case .running:
            "running"
        case .exited:
            if let signal {
                "signal \(signal)"
            } else if let exitCode {
                "exited (\(exitCode))"
            } else {
                "exited"
            }
        case .failed:
            "failed"
        }
        if isActive {
            return status == .running ? "active" : "active (\(detail))"
        }
        return detail
    }

    func renderText(context _: OperationTextContext) -> String {
        "tab \(number) (\(id.uuidString.lowercased()))"
    }
}

nonisolated extension TerminalShortcut: OperationOutput {
    func renderText(context _: OperationTextContext) -> String {
        let dir = effectiveDirectory ?? "-"
        let cmd = effectiveCommand?
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "; ") ?? "-"
        return "\(name) (\(id.uuidString.lowercased()))  dir=\(dir)  cmd=\(cmd)"
    }
}

private nonisolated func requireSessionManager(_ services: AppServices) async throws -> TerminalSessionManager {
    guard let manager = await MainActor.run(body: { services.sessionManager }) else {
        throw OperationError(.missingPrecondition, "terminal sessions are unavailable")
    }
    return manager
}

private nonisolated func parseSessionSelector(_ raw: String?) throws -> TerminalSessionSelector {
    guard let raw else { return .active }
    guard let selector = TerminalSessionSelector(parsing: raw) else {
        throw TerminalSessionError.invalidSessionSelector(raw)
    }
    return selector
}

private nonisolated func parseShortcutSelector(_ raw: String) throws -> TerminalShortcutSelector {
    guard let selector = TerminalShortcutSelector(parsing: raw) else {
        throw TerminalSessionError.invalidShortcutSelector(raw)
    }
    return selector
}

private nonisolated func completeTabs(
    in context: CLICompletionContext,
    filter: @escaping @Sendable (TerminalSession.Snapshot) -> Bool = { _ in true }
) async -> [(value: String, description: String)] {
    let snapshots = await MainActor.run {
        context.services.sessionManager?.sessionSnapshots() ?? []
    }.filter(filter)
    let current = context.current.lowercased()
    let wantsUUID = current.contains("-") || current.contains(where: { $0.isLetter })
    var candidates: [(value: String, description: String)] = []
    for tab in snapshots {
        let label = tab.title.isEmpty ? tab.statusLabel : "\(tab.title) [\(tab.statusLabel)]"
        if !wantsUUID {
            let num = String(tab.number)
            if num.hasPrefix(context.current) {
                candidates.append((num, label))
            }
        }
        let uuid = tab.id.uuidString.lowercased()
        if wantsUUID || (!current.isEmpty && uuid.hasPrefix(current)), uuid.hasPrefix(current) {
            candidates.append((uuid, "#\(tab.number) \(label)"))
        }
    }
    return candidates
}

private nonisolated func completeShortcuts(
    in context: CLICompletionContext
) async -> [(value: String, description: String)] {
    let list = await MainActor.run {
        context.services.sessionManager?.shortcuts ?? []
    }
    let currentLower = context.current.lowercased()
    var candidates: [(value: String, description: String)] = []
    for item in list {
        let detail = item.effectiveCommand ?? item.effectiveDirectory ?? item.symbolName
        if item.name.lowercased().hasPrefix(currentLower) {
            candidates.append((item.name, detail))
        }
        let uuid = item.id.uuidString.lowercased()
        if !currentLower.isEmpty, uuid.hasPrefix(currentLower) {
            candidates.append((uuid, item.name))
        }
    }
    return candidates
}

nonisolated struct TabListOperation: AppOperation {
    static let id = "tab.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "list"],
        aliases: ["ls"],
        summary: "List open terminal tabs"
    )

    struct Output: OperationOutput {
        let tabs: [TerminalSession.Snapshot]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(tabs)
        }

        func renderText(context: OperationTextContext) -> String {
            guard !tabs.isEmpty else { return "" }
            var rows = [["ID", "UUID", "STATUS", "CWD", "TITLE"]]
            for tab in tabs {
                rows.append([
                    String(tab.number),
                    tab.id.uuidString.lowercased(),
                    tab.statusLabel,
                    tab.cwd.map(context.displayPath) ?? "-",
                    tab.title.isEmpty ? "-" : tab.title,
                ])
            }
            return HostCommands.table(rows)
        }
    }

    static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
        let manager = try await requireSessionManager(context.services)
        let snapshots = await MainActor.run { manager.sessionSnapshots() }
        return Output(tabs: snapshots)
    }
}

nonisolated struct TabNewOperation: AppOperation {
    static let id = "tab.new"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "new"],
        aliases: ["create", "open"],
        synopsisOverride: "[-d <dir>] [-n <title>] [-s <shortcut>] [--no-activate] [--] [<command...>]",
        summary: "Open a new terminal tab",
        options: [
            CLIOption(short: "d", long: "dir", aliases: ["directory", "cwd"], kind: .value(placeholder: "<dir>"), description: "Initial working directory"),
            CLIOption(short: "n", long: "title", aliases: ["name"], kind: .value(placeholder: "<title>"), description: "Tab title"),
            CLIOption(short: "s", long: "shortcut", kind: .value(placeholder: "<shortcut>"), description: "Open using a saved shortcut", completion: .dynamic { await completeShortcuts(in: $0) }),
            CLIOption(long: "input", kind: .value(placeholder: "<text>"), description: "Initial input sent after first output"),
            CLIOption(long: "no-activate", aliases: ["background"], kind: .flag, description: "Keep the current active tab selected"),
            CLIOption(long: "no-wait", kind: .flag, description: "Return without waiting for the session to finish starting"),
        ],
        arguments: [
            CLIArgument("command", description: "Command and arguments to execute", multiplicity: .zeroOrMore),
        ],
        stopsOptionParsingAtFirstPositional: true
    )

    struct Input: Sendable {
        var shortcut: TerminalShortcutSelector?
        var shortcutValue: TerminalShortcut?
        var title: String?
        var workingDirectory: String?
        var command: String?
        var initialInput: String?
        var activate = true
        var waitUntilStarted = true
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("activate", .bool(input.activate)),
            TraceAttribute("wait", .bool(input.waitUntilStarted)),
        ]
        if let shortcut = input.shortcutValue?.name ?? input.shortcut?.description {
            attrs.append(TraceAttribute("shortcut", .string(shortcut)))
        }
        if let title = input.title, !title.isEmpty {
            attrs.append(TraceAttribute("title", .string(title)))
        }
        if let dir = input.workingDirectory, !dir.isEmpty {
            attrs.append(TraceAttribute("dir", .string(dir)))
        }
        if let command = input.command, !command.isEmpty {
            attrs.append(TraceAttribute("command", .string(command)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
        let shortcutSelector = try parsed.value("shortcut").map(parseShortcutSelector)
        let workingDirectory: String?
        if let rawDir = parsed.value("dir") {
            workingDirectory = context.invocation.guestPath(rawDir)
        } else if shortcutSelector == nil {
            let guestDir = context.invocation.guestWorkingDirectory
            workingDirectory = guestDir == "/" ? nil : guestDir
        } else {
            workingDirectory = nil
        }

        let commandTokens = parsed.positionals
        let command = commandTokens.isEmpty ? nil : commandTokens.map(HostCommands.shellQuote).joined(separator: " ")
        let title: String?
        if let explicitTitle = parsed.value("title") {
            title = explicitTitle
        } else if shortcutSelector == nil, let firstToken = commandTokens.first {
            title = firstToken
        } else {
            title = nil
        }

        return Input(
            shortcut: shortcutSelector,
            title: title,
            workingDirectory: workingDirectory,
            command: command,
            initialInput: parsed.value("input"),
            activate: !parsed.flag("no-activate"),
            waitUntilStarted: !parsed.flag("no-wait")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TerminalSession.Snapshot {
        let manager = try await requireSessionManager(context.services)
        if input.waitUntilStarted {
            _ = try await context.requireRunningRuntime()
        }
        let session = try await MainActor.run { () throws -> TerminalSession in
            let resolvedShortcut: TerminalShortcut?
            if let direct = input.shortcutValue {
                resolvedShortcut = direct
            } else if let selector = input.shortcut {
                resolvedShortcut = try manager.resolveShortcut(selector)
            } else {
                resolvedShortcut = nil
            }
            return manager.createSession(
                shortcut: resolvedShortcut,
                title: input.title,
                workingDirectory: input.workingDirectory,
                command: input.command,
                initialInput: input.initialInput,
                activate: input.activate
            )
        }
        if input.waitUntilStarted {
            try await session.waitUntilStarted()
        }
        return await MainActor.run { session.snapshot }
    }
}

nonisolated struct TabSelectOperation: AppOperation {
    static let id = "tab.select"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "select"],
        aliases: ["activate", "focus"],
        summary: "Select the active terminal tab",
        options: [
            CLIOption(short: "n", long: "next", kind: .flag, description: "Select the next tab"),
            CLIOption(short: "p", long: "prev", aliases: ["previous"], kind: .flag, description: "Select the previous tab"),
            CLIOption(long: "index", kind: .value(placeholder: "<1..N>"), description: "Select tab by 1-based tab bar position"),
        ],
        arguments: [
            CLIArgument("tab", description: "Tab number or UUID", multiplicity: .optional, completion: .dynamic { await completeTabs(in: $0) }),
        ]
    )

    struct Input: Sendable {
        enum Target: Sendable {
            case selector(TerminalSessionSelector)
            case adjacent(offset: Int)
            case position(Int)
        }

        let target: Target
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        switch input.target {
        case let .selector(selector):
            [TraceAttribute("selector", .string(selector.description))]
        case let .adjacent(offset):
            [TraceAttribute("offset", .int(Int64(offset)))]
        case let .position(position):
            [TraceAttribute("position", .int(Int64(position)))]
        }
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let hasNext = parsed.flag("next")
        let hasPrev = parsed.flag("prev")
        let rawIndex = parsed.value("index")
        let positional = parsed.optionalPositional(0)
        let modeCount = (hasNext ? 1 : 0) + (hasPrev ? 1 : 0) + (rawIndex != nil ? 1 : 0) + (positional != nil ? 1 : 0)
        guard modeCount == 1 else {
            throw OperationError(.invalidArgument, modeCount == 0
                ? "specify a tab ID, --next, --prev, or --index"
                : "cannot combine tab ID with --next, --prev, or --index")
        }
        if hasNext {
            return Input(target: .adjacent(offset: 1))
        }
        if hasPrev {
            return Input(target: .adjacent(offset: -1))
        }
        if let rawIndex {
            guard let oneBased = Int(rawIndex), oneBased > 0 else {
                throw OperationError(.invalidArgument, "invalid tab index: \(rawIndex)")
            }
            return Input(target: .position(oneBased - 1))
        }
        return try Input(target: .selector(parseSessionSelector(positional)))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TerminalSession.Snapshot {
        let manager = try await requireSessionManager(context.services)
        return try await MainActor.run {
            switch input.target {
            case let .selector(selector):
                let selected = try manager.selectSession(selector)
                return selected.snapshot
            case let .adjacent(offset):
                guard !manager.sessions.isEmpty else {
                    throw TerminalSessionError.noActiveSession
                }
                manager.selectAdjacentSession(offset: offset)
                guard let active = manager.activeSession else {
                    throw TerminalSessionError.noActiveSession
                }
                return active.snapshot
            case let .position(zeroBased):
                guard manager.sessions.indices.contains(zeroBased) else {
                    throw TerminalSessionError.invalidSessionIndex(zeroBased + 1)
                }
                manager.selectSession(at: zeroBased)
                return manager.sessions[zeroBased].snapshot
            }
        }
    }
}

nonisolated struct TabMoveOperation: AppOperation {
    static let id = "tab.move"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "move"],
        summary: "Move a terminal tab to another position",
        options: [
            CLIOption(short: "t", long: "to", kind: .value(placeholder: "<1..N>"), description: "1-based destination position"),
            CLIOption(short: "b", long: "before", kind: .value(placeholder: "<tab>"), description: "Move before the specified tab", completion: .dynamic { await completeTabs(in: $0) }),
            CLIOption(short: "a", long: "after", kind: .value(placeholder: "<tab>"), description: "Move after the specified tab", completion: .dynamic { await completeTabs(in: $0) }),
        ],
        arguments: [
            CLIArgument("tab", description: "Tab number or UUID", multiplicity: .optional, completion: .dynamic { await completeTabs(in: $0) }),
            CLIArgument("position", description: "1-based destination position", multiplicity: .optional),
        ]
    )

    enum Input: Sendable {
        case toPosition(tab: TerminalSessionSelector, zeroBasedIndex: Int)
        case relativeToTab(tab: TerminalSessionSelector, anchor: TerminalSessionSelector, after: Bool)
        case moveBefore(ids: [UUID], before: UUID?)
        case moveOnto(ids: Set<UUID>, target: UUID)
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let toRaw = parsed.value("to")
        let beforeRaw = parsed.value("before")
        let afterRaw = parsed.value("after")
        let first = parsed.optionalPositional(0)
        let second = parsed.optionalPositional(1)

        let optionModes = (toRaw != nil ? 1 : 0) + (beforeRaw != nil ? 1 : 0) + (afterRaw != nil ? 1 : 0) + (second != nil ? 1 : 0)
        guard optionModes == 1 else {
            throw OperationError(.invalidArgument, optionModes == 0
                ? "specify a destination position or --to / --before / --after"
                : "specify only one of <position>, --to, --before, or --after")
        }

        let source = try parseSessionSelector(first)
        if let positionString = toRaw ?? second {
            guard let oneBased = Int(positionString), oneBased > 0 else {
                throw OperationError(.invalidArgument, "invalid position: \(positionString)")
            }
            return .toPosition(tab: source, zeroBasedIndex: oneBased - 1)
        }
        if let beforeRaw {
            return try .relativeToTab(tab: source, anchor: parseSessionSelector(beforeRaw), after: false)
        }
        return try .relativeToTab(tab: source, anchor: parseSessionSelector(afterRaw!), after: true)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TabListOperation.Output {
        let manager = try await requireSessionManager(context.services)
        let snapshots = try await MainActor.run { () throws -> [TerminalSession.Snapshot] in
            switch input {
            case let .toPosition(tab, zeroBasedIndex):
                guard (0 ..< manager.sessions.count).contains(zeroBasedIndex) else {
                    throw TerminalSessionError.invalidSessionIndex(zeroBasedIndex + 1)
                }
                try manager.moveSession(tab, to: zeroBasedIndex)
            case let .relativeToTab(tab, anchor, after):
                if after {
                    try manager.moveSession(tab, after: anchor)
                } else {
                    try manager.moveSession(tab, before: anchor)
                }
            case let .moveBefore(ids, before):
                manager.moveSessions(ids, before: before)
            case let .moveOnto(ids, target):
                withAnimation {
                    _ = manager.moveSessions(ids, onto: target)
                }
            }
            return manager.sessionSnapshots()
        }
        return TabListOperation.Output(tabs: snapshots)
    }
}

nonisolated struct TabReorderOperation: AppOperation {
    static let id = "tab.reorder"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "reorder"],
        summary: "Reorder terminal tabs",
        arguments: [
            CLIArgument("tabs", description: "Ordered tab numbers or UUIDs", multiplicity: .oneOrMore, completion: .dynamic { await completeTabs(in: $0) }),
        ]
    )

    struct Input: Sendable {
        let order: [TerminalSessionSelector]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let selectors = try parsed.positionals.map { try parseSessionSelector($0) }
        return Input(order: selectors)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TabListOperation.Output {
        let manager = try await requireSessionManager(context.services)
        let snapshots = try await MainActor.run {
            try manager.reorderSessions(input.order)
            return manager.sessionSnapshots()
        }
        return TabListOperation.Output(tabs: snapshots)
    }
}

nonisolated struct TabCloseOperation: AppOperation {
    static let id = "tab.close"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "close"],
        aliases: ["rm", "kill"],
        summary: "Close a terminal tab or all tabs",
        options: [
            CLIOption(short: "a", long: "all", kind: .flag, description: "Close all open tabs"),
        ],
        arguments: [
            CLIArgument("tab", description: "Tab number or UUID (defaults to active tab)", multiplicity: .optional, completion: .dynamic { await completeTabs(in: $0) }),
        ]
    )

    struct Input: Sendable {
        enum Target: Sendable {
            case single(TerminalSessionSelector)
            case all
        }

        let target: Target
    }

    struct Output: OperationOutput {
        let closed: [TerminalSession.Identifier]

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        switch input.target {
        case let .single(selector):
            [TraceAttribute("target", .string(selector.description))]
        case .all:
            [TraceAttribute("all", .bool(true))]
        }
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        if parsed.flag("all") {
            if parsed.optionalPositional(0) != nil {
                throw OperationError(.invalidArgument, "--all cannot be combined with a tab ID")
            }
            return Input(target: .all)
        }
        return try Input(target: .single(parseSessionSelector(parsed.optionalPositional(0))))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let manager = try await requireSessionManager(context.services)
        let closed = try await MainActor.run { () throws -> [TerminalSession.Identifier] in
            switch input.target {
            case let .single(selector):
                return try [manager.closeSession(selector)]
            case .all:
                return manager.closeAllSessions(preservingInitialIfNeeded: true)
            }
        }
        return Output(closed: closed)
    }
}

nonisolated struct TabRetryOperation: AppOperation {
    static let id = "tab.retry"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "retry"],
        aliases: ["restart"],
        summary: "Retry an exited or failed terminal tab",
        options: [
            CLIOption(long: "no-wait", kind: .flag, description: "Return without waiting for the retried session to start"),
        ],
        arguments: [
            CLIArgument("tab", description: "Tab number or UUID (defaults to active tab)", multiplicity: .optional, completion: .dynamic {
                await completeTabs(in: $0) { $0.status == .exited || $0.status == .failed }
            }),
        ]
    )

    struct Input: Sendable {
        var target: TerminalSessionSelector = .active
        var waitUntilStarted = true
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("target", .string(input.target.description)),
            TraceAttribute("wait", .bool(input.waitUntilStarted)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(
            target: parseSessionSelector(parsed.optionalPositional(0)),
            waitUntilStarted: !parsed.flag("no-wait")
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TerminalSession.Snapshot {
        let manager = try await requireSessionManager(context.services)
        let session = try await MainActor.run {
            try manager.retrySession(input.target)
        }
        if input.waitUntilStarted {
            try await session.waitUntilStarted()
        }
        return await MainActor.run { session.snapshot }
    }
}

nonisolated struct TabReadOperation: AppOperation {
    static let id = "tab.read"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "read"],
        aliases: ["capture", "screen"],
        summary: "Read screen or scrollback text from a terminal tab",
        options: [
            CLIOption(short: "s", long: "scrollback", kind: .flag, description: "Include scrollback history"),
            CLIOption(short: "n", long: "lines", kind: .value(placeholder: "<count>"), description: "Limit output to the last N lines (implies --scrollback)"),
        ],
        arguments: [
            CLIArgument("tab", description: "Tab number or UUID (defaults to active tab)", multiplicity: .optional, completion: .dynamic { await completeTabs(in: $0) }),
        ]
    )

    struct Input: Sendable {
        var target: TerminalSessionSelector = .active
        var scope: TerminalSession.TextScope = .screen
    }

    struct Output: OperationOutput {
        let id: UUID
        let number: Int
        let scope: String
        let text: String

        func renderText(context _: OperationTextContext) -> String {
            text
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("target", .string(input.target.description)),
        ]
        switch input.scope {
        case .screen:
            attrs.append(TraceAttribute("scope", .string("screen")))
        case let .scrollback(lastLines):
            attrs.append(TraceAttribute("scope", .string("scrollback")))
            if let lastLines {
                attrs.append(TraceAttribute("lines", .int(Int64(lastLines))))
            }
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let target = try parseSessionSelector(parsed.optionalPositional(0))
        if let rawLines = parsed.value("lines") {
            guard let count = Int(rawLines), count >= 0 else {
                throw OperationError(.invalidArgument, "invalid line count: \(rawLines)")
            }
            return Input(target: target, scope: .scrollback(lastLines: count))
        }
        return Input(
            target: target,
            scope: parsed.flag("scrollback") ? .scrollback(lastLines: nil) : .screen
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let manager = try await requireSessionManager(context.services)
        return try await MainActor.run {
            let session = try manager.resolveSession(input.target)
            let text = session.readText(scope: input.scope)
            let scopeName = switch input.scope {
            case .screen: "screen"
            case .scrollback: "scrollback"
            }
            return Output(id: session.id, number: session.number, scope: scopeName, text: text)
        }
    }
}

nonisolated struct TabWriteOperation: AppOperation {
    static let id = "tab.write"

    private static let keyCompletions: [(value: String, description: String)] = [
        ("enter", "Carriage return (CR)"),
        ("tab", "Horizontal tab"),
        ("shift+tab", "Reverse tab"),
        ("esc", "Escape"),
        ("space", "Space"),
        ("backspace", "Backspace (DEL)"),
        ("delete", "Forward delete"),
        ("up", "Arrow up"),
        ("down", "Arrow down"),
        ("left", "Arrow left"),
        ("right", "Arrow right"),
        ("home", "Home"),
        ("end", "End"),
        ("pgup", "Page up"),
        ("pgdn", "Page down"),
        ("ctrl+c", "Interrupt (ETX)"),
        ("ctrl+d", "End of transmission (EOT)"),
        ("ctrl+z", "Suspend (SUB)"),
        ("ctrl+l", "Clear screen (FF)"),
        ("ctrl+u", "Kill line (NAK)"),
        ("ctrl+w", "Delete word (ETB)"),
        ("ctrl+r", "Reverse search (DC2)"),
    ]

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "write"],
        aliases: ["send", "input"],
        summary: "Write text, bytes, stdin, or keys to a terminal tab",
        options: [
            CLIOption(short: "t", long: "tab", kind: .value(placeholder: "<tab>"), description: "Target tab number or UUID (defaults to active tab)", completion: .dynamic { await completeTabs(in: $0) }),
            CLIOption(short: "n", long: "newline", aliases: ["enter"], kind: .flag, description: "Append carriage return (Enter) after input"),
            CLIOption(long: "stdin", kind: .flag, description: "Read bytes to send from standard input"),
            CLIOption(short: "x", long: "hex", kind: .repeatable(placeholder: "<hex>"), description: "Send raw hexadecimal bytes (e.g. 03 or 1b5b41)"),
            CLIOption(short: "k", long: "key", kind: .repeatable(placeholder: "<key>"), description: "Send named key or control chord (e.g. enter, esc, up, ctrl+c)", completion: .values(keyCompletions)),
        ],
        arguments: [
            CLIArgument("text", description: "Text to write to the session", multiplicity: .zeroOrMore),
        ]
    )

    struct Input: Sendable {
        var target: TerminalSessionSelector = .active
        var data = Data()
        var readStandardInput = false
        var appendCarriageReturn = false
    }

    struct Output: OperationOutput {
        let id: UUID
        let number: Int
        let bytesWritten: Int

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("target", .string(input.target.description)),
            TraceAttribute("inline_bytes", .int(Int64(input.data.count))),
            TraceAttribute("stdin", .bool(input.readStandardInput)),
            TraceAttribute("newline", .bool(input.appendCarriageReturn)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
        let target = try parseSessionSelector(parsed.value("tab"))
        var payload = Data()

        if !parsed.positionals.isEmpty {
            payload.append(Data(parsed.positionals.joined(separator: " ").utf8))
        }
        for rawHex in parsed.values("hex") {
            try payload.append(parseHexBytes(rawHex))
        }
        for rawKey in parsed.values("key") {
            try payload.append(parseNamedKey(rawKey))
        }

        let explicitStdin = parsed.flag("stdin")
        let appendCR = parsed.flag("newline")
        let implicitPipedStdin = !explicitStdin && payload.isEmpty && !appendCR && !context.invocation.isInputTerminal
        let readStdin = explicitStdin || implicitPipedStdin

        if payload.isEmpty, !readStdin, !appendCR {
            throw OperationError(.invalidArgument, "specify text, --stdin, --hex, --key, or --newline")
        }

        return Input(
            target: target,
            data: payload,
            readStandardInput: readStdin,
            appendCarriageReturn: appendCR
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let manager = try await requireSessionManager(context.services)
        var buffer = Data()
        if input.readStandardInput, let invocation = context.invocation {
            while let chunk = try await invocation.standardInput.read(), !chunk.isEmpty {
                buffer.append(chunk)
            }
        }
        buffer.append(input.data)
        if input.appendCarriageReturn {
            buffer.append(0x0D)
        }
        let payload = buffer
        return try await MainActor.run {
            let session = try manager.resolveSession(input.target)
            try session.write(payload)
            return Output(id: session.id, number: session.number, bytesWritten: payload.count)
        }
    }

    private static func parseHexBytes(_ raw: String) throws -> Data {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("0x") || cleaned.hasPrefix("0X") {
            cleaned.removeFirst(2)
        }
        let hexChars = cleaned.filter { !$0.isWhitespace && $0 != ":" && $0 != "-" && $0 != "_" }
        guard !hexChars.isEmpty, hexChars.count.isMultiple(of: 2) else {
            throw OperationError(.invalidArgument, "invalid hex byte sequence: \(raw)")
        }
        var bytes = Data(capacity: hexChars.count / 2)
        var index = hexChars.startIndex
        while index < hexChars.endIndex {
            let next = hexChars.index(index, offsetBy: 2)
            guard let byte = UInt8(hexChars[index ..< next], radix: 16) else {
                throw OperationError(.invalidArgument, "invalid hex byte sequence: \(raw)")
            }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    private static func parseNamedKey(_ raw: String) throws -> Data {
        let normalized = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "enter", "return", "cr":
            return Data([0x0D])
        case "lf", "newline":
            return Data([0x0A])
        case "tab":
            return Data([0x09])
        case "btab", "shift+tab", "s-tab":
            return Data("\u{1B}[Z".utf8)
        case "esc", "escape":
            return Data([0x1B])
        case "space":
            return Data([0x20])
        case "bs", "backspace":
            return Data([0x7F])
        case "del", "delete":
            return Data("\u{1B}[3~".utf8)
        case "ins", "insert":
            return Data("\u{1B}[2~".utf8)
        case "up":
            return Data("\u{1B}[A".utf8)
        case "down":
            return Data("\u{1B}[B".utf8)
        case "right":
            return Data("\u{1B}[C".utf8)
        case "left":
            return Data("\u{1B}[D".utf8)
        case "home":
            return Data("\u{1B}[H".utf8)
        case "end":
            return Data("\u{1B}[F".utf8)
        case "pgup", "pageup", "page-up":
            return Data("\u{1B}[5~".utf8)
        case "pgdn", "pagedown", "page-down":
            return Data("\u{1B}[6~".utf8)
        case "f1":
            return Data("\u{1B}OP".utf8)
        case "f2":
            return Data("\u{1B}OQ".utf8)
        case "f3":
            return Data("\u{1B}OR".utf8)
        case "f4":
            return Data("\u{1B}OS".utf8)
        case "f5":
            return Data("\u{1B}[15~".utf8)
        case "f6":
            return Data("\u{1B}[17~".utf8)
        case "f7":
            return Data("\u{1B}[18~".utf8)
        case "f8":
            return Data("\u{1B}[19~".utf8)
        case "f9":
            return Data("\u{1B}[20~".utf8)
        case "f10":
            return Data("\u{1B}[21~".utf8)
        case "f11":
            return Data("\u{1B}[23~".utf8)
        case "f12":
            return Data("\u{1B}[24~".utf8)
        default:
            break
        }

        let prefixes = ["ctrl+", "control+", "ctrl-", "c-"]
        if let prefix = prefixes.first(where: { normalized.hasPrefix($0) }) {
            let key = String(normalized.dropFirst(prefix.count))
            if key == "space" || key == "@" {
                return Data([0x00])
            }
            if key.count == 1, let ascii = key.utf8.first {
                switch ascii {
                case 0x61 ... 0x7A:
                    return Data([ascii - 0x60])
                case 0x5B:
                    return Data([0x1B])
                case 0x5C:
                    return Data([0x1C])
                case 0x5D:
                    return Data([0x1D])
                case 0x5E:
                    return Data([0x1E])
                case 0x5F, 0x2F:
                    return Data([0x1F])
                case 0x3F:
                    return Data([0x7F])
                default:
                    break
                }
            }
        }
        if normalized.count == 2, normalized.hasPrefix("^"),
           let ascii = normalized.uppercased().utf8.last,
           (0x40 ... 0x5F).contains(ascii)
        {
            return Data([ascii - 0x40])
        }
        throw OperationError(.invalidArgument, "unknown key: \(raw)")
    }
}

nonisolated struct TabFindOperation: AppOperation {
    static let id = "tab.find"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "find"],
        aliases: ["search"],
        summary: "Search terminal output, navigate matches, or clear search",
        options: [
            CLIOption(short: "t", long: "tab", kind: .value(placeholder: "<tab>"), description: "Target tab number or UUID (defaults to active tab)", completion: .dynamic { await completeTabs(in: $0) }),
            CLIOption(short: "n", long: "next", kind: .flag, description: "Select the next (older) match"),
            CLIOption(short: "p", long: "prev", aliases: ["previous"], kind: .flag, description: "Select the previous (newer) match"),
            CLIOption(short: "c", long: "clear", kind: .flag, description: "Clear and dismiss the active search"),
        ],
        arguments: [
            CLIArgument("query", description: "Search query text", multiplicity: .optional),
        ]
    )

    struct Input: Sendable {
        enum Action: Sendable {
            case status
            case query(String, focusField: Bool = false)
            case next
            case previous
            case clear
        }

        var target: TerminalSessionSelector = .active
        var action: Action = .status
    }

    struct Output: OperationOutput {
        let id: UUID
        let number: Int
        let isPresented: Bool
        let query: String
        let total: Int
        let selected: Int?

        func renderText(context _: OperationTextContext) -> String {
            if !isPresented || query.isEmpty {
                return "no active search"
            }
            if total == 0 {
                return "0 matches for \"\(query)\""
            }
            if let selected {
                return "match \(selected + 1)/\(total) for \"\(query)\""
            }
            return "\(total) \(total == 1 ? "match" : "matches") for \"\(query)\""
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs = [TraceAttribute("target", .string(input.target.description))]
        switch input.action {
        case .status:
            attrs.append(TraceAttribute("action", .string("status")))
        case let .query(query, _):
            attrs.append(TraceAttribute("action", .string("query")))
            attrs.append(TraceAttribute("query", .string(query)))
        case .next:
            attrs.append(TraceAttribute("action", .string("next")))
        case .previous:
            attrs.append(TraceAttribute("action", .string("previous")))
        case .clear:
            attrs.append(TraceAttribute("action", .string("clear")))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let target = try parseSessionSelector(parsed.value("tab"))
        let hasNext = parsed.flag("next")
        let hasPrev = parsed.flag("prev")
        let hasClear = parsed.flag("clear")
        let query = parsed.optionalPositional(0)

        if hasClear {
            if hasNext || hasPrev || query != nil {
                throw OperationError(.invalidArgument, "--clear cannot be combined with a query, --next, or --prev")
            }
            return Input(target: target, action: .clear)
        }
        if hasNext, hasPrev {
            throw OperationError(.invalidArgument, "cannot combine --next and --prev")
        }
        if let query {
            if hasNext || hasPrev {
                throw OperationError(.invalidArgument, "cannot combine a new query with --next or --prev")
            }
            return Input(target: target, action: .query(query, focusField: false))
        }
        if hasNext {
            return Input(target: target, action: .next)
        }
        if hasPrev {
            return Input(target: target, action: .previous)
        }
        return Input(target: target, action: .status)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let manager = try await requireSessionManager(context.services)
        let session = try await MainActor.run { try manager.resolveSession(input.target) }
        let snapshot: TerminalSearch.Snapshot = switch input.action {
        case .status:
            await MainActor.run { session.search.snapshot }
        case let .query(query, focusField):
            if focusField {
                await MainActor.run {
                    session.search.search(for: query, focusField: true)
                    return session.search.snapshot
                }
            } else {
                await session.find(query)
            }
        case .next:
            await session.findNext()
        case .previous:
            await session.findPrevious()
        case .clear:
            await MainActor.run {
                session.clearFind()
                return session.search.snapshot
            }
        }
        return await MainActor.run {
            Output(
                id: session.id,
                number: session.number,
                isPresented: snapshot.isPresented,
                query: snapshot.query,
                total: snapshot.total,
                selected: snapshot.selected
            )
        }
    }
}

nonisolated struct TabShortcutListOperation: AppOperation {
    static let id = "tab.shortcut.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "shortcut", "list"],
        aliases: ["ls"],
        summary: "List saved and suggested terminal shortcuts",
        options: [
            CLIOption(short: "s", long: "suggested", kind: .flag, description: "Include suggested shortcuts from the active container"),
            CLIOption(long: "suggested-only", kind: .flag, description: "List only suggested shortcuts from the active container"),
        ]
    )

    struct Input: Sendable {
        var includeSuggested = false
        var suggestedOnly = false
        var excludingConfiguredSuggestions = true
    }

    struct Output: OperationOutput {
        let shortcuts: [TerminalShortcut]
        let suggested: [TerminalShortcut]?

        func renderText(context _: OperationTextContext) -> String {
            var rows: [[String]] = []
            let showSource = suggested != nil && !shortcuts.isEmpty
            rows.append(showSource
                ? ["SOURCE", "NAME", "ICON", "DIR", "COMMAND"]
                : ["NAME", "ICON", "DIR", "COMMAND"])
            for item in shortcuts {
                let row = Self.formatRow(item)
                rows.append(showSource ? ["saved"] + row : row)
            }
            if let suggested {
                for item in suggested {
                    let row = Self.formatRow(item)
                    rows.append(showSource ? ["suggested"] + row : row)
                }
            }
            guard rows.count > 1 else { return "" }
            return HostCommands.table(rows)
        }

        private static func formatRow(_ item: TerminalShortcut) -> [String] {
            let cmd = item.effectiveCommand?
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .joined(separator: "; ") ?? "-"
            return [
                item.name,
                item.symbolName,
                item.effectiveDirectory ?? "-",
                cmd,
            ]
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("include_suggested", .bool(input.includeSuggested || input.suggestedOnly)),
            TraceAttribute("suggested_only", .bool(input.suggestedOnly)),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let suggestedOnly = parsed.flag("suggested-only")
        return Input(
            includeSuggested: parsed.flag("suggested") || suggestedOnly,
            suggestedOnly: suggestedOnly
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let manager = try await requireSessionManager(context.services)
        let saved = await MainActor.run { input.suggestedOnly ? [] : manager.shortcuts }
        let suggested: [TerminalShortcut]?
        if input.includeSuggested || input.suggestedOnly {
            suggested = try await manager.suggestedShortcuts(excludingConfigured: input.excludingConfiguredSuggestions)
        } else {
            suggested = nil
        }
        return Output(shortcuts: saved, suggested: suggested)
    }
}

nonisolated struct TabShortcutAddOperation: AppOperation {
    static let id = "tab.shortcut.add"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "shortcut", "add"],
        aliases: ["new", "create"],
        summary: "Add a terminal shortcut",
        options: [
            CLIOption(short: "n", long: "name", kind: .value(placeholder: "<name>"), description: "Shortcut display name"),
            CLIOption(short: "d", long: "dir", aliases: ["directory"], kind: .value(placeholder: "<dir>"), description: "Initial working directory"),
            CLIOption(short: "c", long: "command", kind: .value(placeholder: "<cmd>"), description: "Command to execute"),
            CLIOption(short: "i", long: "icon", kind: .value(placeholder: "<symbol>"), description: "SF Symbol icon name"),
        ],
        arguments: [
            CLIArgument("name", description: "Shortcut display name (if --name is omitted)", multiplicity: .optional),
            CLIArgument("command", description: "Command tokens (if --command is omitted)", multiplicity: .zeroOrMore),
        ]
    )

    enum Input: Sendable {
        case fields(name: String, directory: String, command: String, icon: String?)
        case value(TerminalShortcut)
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let explicitName = parsed.value("name")
        let explicitCommand = parsed.value("command")
        let name: String
        let commandPositionalOffset: Int
        if let explicitName {
            name = explicitName
            commandPositionalOffset = 0
        } else if let first = parsed.optionalPositional(0) {
            name = first
            commandPositionalOffset = 1
        } else {
            throw OperationError(.invalidArgument, "missing shortcut name (pass <name> or --name)")
        }

        let remainingPositionals = Array(parsed.positionals.dropFirst(commandPositionalOffset))
        if explicitCommand != nil, !remainingPositionals.isEmpty {
            throw OperationError(.invalidArgument, "cannot combine --command with positional command arguments")
        }
        let command = explicitCommand ?? remainingPositionals.joined(separator: " ")
        let directory = parsed.value("dir") ?? ""
        let rawIcon = parsed.value("icon")?.trimmingCharacters(in: .whitespacesAndNewlines)
        let icon = rawIcon?.isEmpty == true ? nil : rawIcon
        return .fields(name: name, directory: directory, command: command, icon: icon)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TerminalShortcut {
        let manager = try await requireSessionManager(context.services)
        return try await MainActor.run {
            switch input {
            case let .fields(name, directory, command, icon):
                try manager.addShortcut(name: name, directory: directory, command: command, icon: icon)
            case let .value(shortcut):
                try manager.addShortcut(shortcut)
            }
        }
    }
}

nonisolated struct TabShortcutUpdateOperation: AppOperation {
    static let id = "tab.shortcut.update"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "shortcut", "edit"],
        aliases: ["update", "set"],
        summary: "Update an existing terminal shortcut",
        options: [
            CLIOption(short: "n", long: "name", kind: .value(placeholder: "<name>"), description: "Updated display name"),
            CLIOption(short: "d", long: "dir", aliases: ["directory"], kind: .value(placeholder: "<dir>"), description: "Updated working directory (empty string clears)"),
            CLIOption(short: "c", long: "command", kind: .value(placeholder: "<cmd>"), description: "Updated command (empty string clears)"),
            CLIOption(short: "i", long: "icon", kind: .value(placeholder: "<symbol>"), description: "Updated SF Symbol icon name (empty string resets)"),
        ],
        arguments: [
            CLIArgument("shortcut", description: "Shortcut name or UUID", completion: .dynamic { await completeShortcuts(in: $0) }),
        ]
    )

    enum Input: Sendable {
        case patch(
            selector: TerminalShortcutSelector,
            name: String?,
            directory: String?,
            command: String?,
            icon: String??
        )
        case replace(TerminalShortcut)
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let selector = try parseShortcutSelector(parsed.requiredPositional(0, name: "shortcut"))
        let name = parsed.value("name")
        let directory = parsed.value("dir")
        let command = parsed.value("command")
        let iconOption: String??
        if let rawIcon = parsed.value("icon") {
            let trimmed = rawIcon.trimmingCharacters(in: .whitespacesAndNewlines)
            iconOption = .some(trimmed.isEmpty ? nil : trimmed)
        } else {
            iconOption = nil
        }
        guard name != nil || directory != nil || command != nil || iconOption != nil else {
            throw OperationError(.invalidArgument, "specify at least one of --name, --dir, --command, or --icon")
        }
        return .patch(selector: selector, name: name, directory: directory, command: command, icon: iconOption)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TerminalShortcut {
        let manager = try await requireSessionManager(context.services)
        return try await MainActor.run {
            switch input {
            case let .patch(selector, name, directory, command, icon):
                try manager.updateShortcut(selector, name: name, directory: directory, command: command, icon: icon)
            case let .replace(shortcut):
                try manager.updateShortcut(shortcut)
            }
        }
    }
}

nonisolated struct TabShortcutDeleteOperation: AppOperation {
    static let id = "tab.shortcut.delete"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "shortcut", "remove"],
        aliases: ["delete", "rm"],
        summary: "Delete one or more terminal shortcuts",
        arguments: [
            CLIArgument("shortcut", description: "Shortcut name or UUID", multiplicity: .oneOrMore, completion: .dynamic { await completeShortcuts(in: $0) }),
        ]
    )

    enum Input: Sendable {
        case selectors([TerminalShortcutSelector])
        case offsets(IndexSet)
    }

    struct Output: OperationOutput {
        let removed: [TerminalShortcut]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(removed)
        }

        func renderText(context _: OperationTextContext) -> String {
            ""
        }
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let selectors = try parsed.positionals.map(parseShortcutSelector)
        return .selectors(selectors)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        let manager = try await requireSessionManager(context.services)
        let removed = try await MainActor.run { () throws -> [TerminalShortcut] in
            switch input {
            case let .selectors(selectors):
                var deleted: [TerminalShortcut] = []
                for selector in selectors {
                    try deleted.append(manager.deleteShortcut(selector))
                }
                return deleted
            case let .offsets(offsets):
                let targets = offsets.compactMap { manager.shortcuts.indices.contains($0) ? manager.shortcuts[$0] : nil }
                manager.deleteShortcuts(atOffsets: offsets)
                return targets
            }
        }
        return Output(removed: removed)
    }
}

nonisolated struct TabShortcutMoveOperation: AppOperation {
    static let id = "tab.shortcut.move"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "shortcut", "move"],
        summary: "Move a terminal shortcut to another position",
        options: [
            CLIOption(short: "t", long: "to", kind: .value(placeholder: "<1..N>"), description: "1-based destination position"),
        ],
        arguments: [
            CLIArgument("shortcut", description: "Shortcut name or UUID", completion: .dynamic { await completeShortcuts(in: $0) }),
            CLIArgument("position", description: "1-based destination position", multiplicity: .optional),
        ]
    )

    enum Input: Sendable {
        case toPosition(selector: TerminalShortcutSelector, zeroBasedIndex: Int)
        case offsets(source: IndexSet, destination: Int)
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let selector = try parseShortcutSelector(parsed.requiredPositional(0, name: "shortcut"))
        let toOption = parsed.value("to")
        let toPositional = parsed.optionalPositional(1)
        if toOption != nil, toPositional != nil {
            throw OperationError(.invalidArgument, "cannot combine --to with positional <position>")
        }
        guard let rawPosition = toOption ?? toPositional else {
            throw OperationError(.invalidArgument, "specify <position> or --to <position>")
        }
        guard let oneBased = Int(rawPosition), oneBased > 0 else {
            throw OperationError(.invalidArgument, "invalid position: \(rawPosition)")
        }
        return .toPosition(selector: selector, zeroBasedIndex: oneBased - 1)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TabShortcutListOperation.Output {
        let manager = try await requireSessionManager(context.services)
        let shortcuts = try await MainActor.run { () throws -> [TerminalShortcut] in
            switch input {
            case let .toPosition(selector, zeroBasedIndex):
                guard (0 ..< manager.shortcuts.count).contains(zeroBasedIndex) else {
                    throw TerminalSessionError.invalidShortcutIndex(zeroBasedIndex + 1)
                }
                try manager.moveShortcut(selector, to: zeroBasedIndex)
            case let .offsets(source, destination):
                manager.moveShortcuts(fromOffsets: source, toOffset: destination)
            }
            return manager.shortcuts
        }
        return TabShortcutListOperation.Output(shortcuts: shortcuts, suggested: nil)
    }
}

nonisolated struct TabShortcutReorderOperation: AppOperation {
    static let id = "tab.shortcut.reorder"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["tab", "shortcut", "reorder"],
        summary: "Reorder saved terminal shortcuts",
        arguments: [
            CLIArgument("shortcuts", description: "Ordered shortcut names or UUIDs", multiplicity: .oneOrMore, completion: .dynamic { await completeShortcuts(in: $0) }),
        ]
    )

    struct Input: Sendable {
        let order: [TerminalShortcutSelector]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        let order = try parsed.positionals.map(parseShortcutSelector)
        return Input(order: order)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> TabShortcutListOperation.Output {
        let manager = try await requireSessionManager(context.services)
        let shortcuts = try await MainActor.run {
            try manager.reorderShortcuts(input.order)
            return manager.shortcuts
        }
        return TabShortcutListOperation.Output(shortcuts: shortcuts, suggested: nil)
    }
}
