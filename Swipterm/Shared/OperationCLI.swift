import Foundation
import SwiptermKit

nonisolated struct CLICompletionContext: Sendable {
    let services: AppServices
    let invocation: HostCommands.Invocation
    let caller: HostCommands.Caller
    let words: [String]
    let current: String
}

nonisolated enum CLICompletion: Sendable {
    case none
    case values([(value: String, description: String)])
    case dynamic(@Sendable (CLICompletionContext) async -> [(value: String, description: String)])
    case hostFiles(extensions: [String] = [])
    case hostDirectories

    func candidates(in context: CLICompletionContext) async -> [(value: String, description: String)] {
        switch self {
        case .none:
            return []
        case let .values(items):
            return items.filter { $0.value.hasPrefix(context.current) }
        case let .dynamic(provider):
            return await provider(context)
        case let .hostFiles(extensions):
            return Self.completeHostPath(
                prefix: context.current,
                caller: context.caller,
                directoriesOnly: false,
                extensions: Set(extensions.map { $0.lowercased() })
            )
        case .hostDirectories:
            return Self.completeHostPath(
                prefix: context.current,
                caller: context.caller,
                directoriesOnly: true,
                extensions: []
            )
        }
    }

    private static func completeHostPath(
        prefix: String,
        caller: HostCommands.Caller,
        directoriesOnly: Bool,
        extensions: Set<String>
    ) -> [(value: String, description: String)] {
        guard prefix.hasPrefix("/") else { return [] }
        let fm = FileManager.default
        let directory: String
        let namePrefix: String
        if prefix.hasSuffix("/") {
            directory = prefix.count > 1 ? String(prefix.dropLast()) : "/"
            namePrefix = ""
        } else {
            let ns = prefix as NSString
            let parent = ns.deletingLastPathComponent
            directory = parent.isEmpty ? "/" : parent
            namePrefix = ns.lastPathComponent
        }
        let hostDirectory = caller == .host ? JailbreakRoot.hostPath(directory) : directory
        guard let entries = try? fm.contentsOfDirectory(atPath: hostDirectory) else { return [] }
        let showHidden = namePrefix.hasPrefix(".")
        var matches: [(String, String)] = []
        for name in entries.sorted() {
            if !showHidden, name.hasPrefix(".") { continue }
            guard name.hasPrefix(namePrefix) else { continue }
            let full = directory == "/" ? "/\(name)" : "\(directory)/\(name)"
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: "\(hostDirectory)/\(name)", isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                matches.append((full + "/", "Directory"))
            } else if !directoriesOnly {
                let ext = (name as NSString).pathExtension.lowercased()
                if extensions.isEmpty || extensions.contains(ext) {
                    matches.append((full, "File"))
                }
            }
            if matches.count >= 64 {
                break
            }
        }
        return matches
    }
}

nonisolated struct CLIOption: Sendable {
    enum Kind: Sendable {
        case flag
        case value(placeholder: String)
        case repeatable(placeholder: String)

        var placeholder: String? {
            switch self {
            case .flag: nil
            case let .value(placeholder), let .repeatable(placeholder): placeholder
            }
        }

        var takesValue: Bool {
            placeholder != nil
        }

        var isRepeatable: Bool {
            if case .repeatable = self { return true }
            return false
        }
    }

    let short: Character?
    let long: String
    var aliases: [String] = []
    let kind: Kind
    let description: String
    var helpDetails: String = ""
    var section: String = "options"
    var isSecret: Bool = false
    var completion: CLICompletion = .none

    init(
        short: Character? = nil,
        long: String,
        aliases: [String] = [],
        kind: Kind = .flag,
        description: String,
        helpDetails: String = "",
        section: String = "options",
        isSecret: Bool = false,
        completion: CLICompletion = .none
    ) {
        self.short = short
        self.long = long
        self.aliases = aliases
        self.kind = kind
        self.description = description
        self.helpDetails = helpDetails
        self.section = section
        self.isSecret = isSecret
        self.completion = completion
    }

    func matchesLong(_ name: Substring) -> Bool {
        long == name || aliases.contains { $0 == name }
    }

    var helpSyntax: String {
        var label = short.map { "-\($0), --\(long)" } ?? "--\(long)"
        if let placeholder = kind.placeholder {
            label += " \(placeholder)"
        }
        return label
    }
}

nonisolated struct CLIArgument: Sendable {
    enum Multiplicity: Sendable {
        case required
        case optional
        case zeroOrMore
        case oneOrMore
    }

    let name: String
    var description: String = ""
    var multiplicity: Multiplicity = .required
    var completion: CLICompletion = .none

    init(
        _ name: String,
        description: String = "",
        multiplicity: Multiplicity = .required,
        completion: CLICompletion = .none
    ) {
        self.name = name
        self.description = description
        self.multiplicity = multiplicity
        self.completion = completion
    }

    var syntaxToken: String {
        switch multiplicity {
        case .required: "<\(name)>"
        case .optional: "[<\(name)>]"
        case .zeroOrMore: "[<\(name)...>]"
        case .oneOrMore: "<\(name)...>"
        }
    }
}

nonisolated struct CLICommandSpec: Sendable {
    let path: [String]
    var aliases: [String] = []
    var synopsisOverride: String?
    let summary: String
    var options: [CLIOption] = []
    var arguments: [CLIArgument] = []
    var extraSections: [(title: String, rows: [(syntax: String, description: String)])] = []
    var supportsJSON: Bool = true
    var stopsOptionParsingAtFirstPositional: Bool = false

    var leafName: String {
        path.last!
    }

    func resolvedOptions() -> [CLIOption] {
        var all = options
        if supportsJSON, !all.contains(where: { $0.long == "json" }) {
            let usesShortJ = all.contains { $0.short == "j" }
            all.append(CLIOption(
                short: usesShortJ ? nil : "j",
                long: "json",
                kind: .flag,
                description: "Format output as JSON"
            ))
        }
        if !all.contains(where: { $0.long == "help" }) {
            let usesShortH = all.contains { $0.short == "h" }
            all.append(CLIOption(
                short: usesShortH ? nil : "h",
                long: "help",
                kind: .flag,
                description: "Show help"
            ))
        }
        return all
    }

    var argumentsSyntax: String {
        if let synopsisOverride {
            return synopsisOverride
        }
        var parts: [String] = []
        if !options.isEmpty || supportsJSON {
            parts.append("[options]")
        }
        parts.append(contentsOf: arguments.map(\.syntaxToken))
        return parts.joined(separator: " ")
    }

    func rowSyntax(name: String? = nil) -> String {
        let commandName = name ?? leafName
        let args = argumentsSyntax
        return args.isEmpty ? commandName : "\(commandName) \(args)"
    }

    func usageText(invokedAs prefix: String? = nil) -> String {
        let commandPrefix = prefix ?? (["swipterm"] + path).joined(separator: " ")
        let args = argumentsSyntax
        let synopsis = args.isEmpty ? commandPrefix : "\(commandPrefix) \(args)"
        let opts = resolvedOptions()
        var sectionsByName: [(title: String, rows: [(syntax: String, description: String)])] = []
        for option in opts {
            let row = (option.helpSyntax, option.description + option.helpDetails)
            if let index = sectionsByName.firstIndex(where: { $0.title == option.section }) {
                sectionsByName[index].rows.append(row)
            } else {
                sectionsByName.append((option.section, [row]))
            }
        }
        sectionsByName.append(contentsOf: extraSections)
        if sectionsByName.isEmpty {
            return "usage: \(synopsis)\n"
        }
        return HostCommands.usage(synopsis, sectionsByName)
    }
}

nonisolated struct CLIGroupSpec: Sendable {
    let path: [String]
    var aliases: [String] = []
    let summary: String
    var defaultSubcommand: String?

    var leafName: String {
        path.last!
    }

    var argumentsSyntax: String {
        defaultSubcommand == nil ? "<command>" : "[<command>]"
    }

    var rowSyntax: String {
        "\(leafName) \(argumentsSyntax)"
    }
}

nonisolated struct ParsedCommand: Sendable {
    let flags: Set<String>
    let optionValues: [String: [String]]
    let positionals: [String]
    let json: Bool
    let help: Bool

    func flag(_ long: String) -> Bool {
        flags.contains(long)
    }

    func value(_ long: String) -> String? {
        optionValues[long]?.last
    }

    func values(_ long: String) -> [String] {
        optionValues[long] ?? []
    }

    func optionalPositional(_ index: Int) -> String? {
        positionals.indices.contains(index) ? positionals[index] : nil
    }

    func requiredPositional(_ index: Int, name: String) throws -> String {
        guard positionals.indices.contains(index) else {
            throw OperationError(.invalidArgument, "missing required argument: <\(name)>")
        }
        return positionals[index]
    }
}

nonisolated struct OperationParseContext: Sendable {
    let services: AppServices
    let invocation: HostCommands.Invocation
}

nonisolated enum CLIParser {
    static func parse(_ arguments: [String], spec: CLICommandSpec) throws -> ParsedCommand {
        let options = spec.resolvedOptions()
        var flags: Set<String> = []
        var values: [String: [String]] = [:]
        var positionals: [String] = []
        var parsingOptions = true
        var index = 0

        func record(_ option: CLIOption, value: String?) throws {
            switch option.kind {
            case .flag:
                flags.insert(option.long)
            case .value:
                guard let value else {
                    throw OperationError(.invalidArgument, "missing value for --\(option.long)")
                }
                values[option.long] = [value]
            case .repeatable:
                guard let value else {
                    throw OperationError(.invalidArgument, "missing value for --\(option.long)")
                }
                values[option.long, default: []].append(value)
            }
        }

        while index < arguments.count {
            let token = arguments[index]
            index += 1
            if parsingOptions, token == "--" {
                parsingOptions = false
                continue
            }
            if parsingOptions, token.hasPrefix("--"), token.count > 2 {
                let body = token.dropFirst(2)
                if let eq = body.firstIndex(of: "=") {
                    let name = body[..<eq]
                    let inlineValue = String(body[body.index(after: eq)...])
                    guard let option = options.first(where: { $0.matchesLong(name) }) else {
                        throw OperationError(.invalidArgument, "unknown option: --\(name)")
                    }
                    guard option.kind.takesValue else {
                        throw OperationError(.invalidArgument, "option --\(option.long) takes no value")
                    }
                    try record(option, value: inlineValue)
                } else {
                    guard let option = options.first(where: { $0.matchesLong(body) }) else {
                        throw OperationError(.invalidArgument, "unknown option: \(token)")
                    }
                    if option.long == "help" {
                        flags.insert("help")
                        return ParsedCommand(flags: flags, optionValues: values, positionals: positionals, json: flags.contains("json"), help: true)
                    }
                    if option.kind.takesValue {
                        guard index < arguments.count else {
                            throw OperationError(.invalidArgument, "missing value for \(token)")
                        }
                        let next = arguments[index]
                        index += 1
                        try record(option, value: next)
                    } else {
                        try record(option, value: nil)
                    }
                }
                continue
            }
            if parsingOptions, token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 1 {
                var chars = token.dropFirst()[...]
                while let short = chars.popFirst() {
                    guard let option = options.first(where: { $0.short == short }) else {
                        throw OperationError(.invalidArgument, "unknown option: -\(short)")
                    }
                    if option.long == "help" {
                        flags.insert("help")
                        return ParsedCommand(flags: flags, optionValues: values, positionals: positionals, json: flags.contains("json"), help: true)
                    }
                    if option.kind.takesValue {
                        let optionValue: String
                        if !chars.isEmpty {
                            optionValue = String(chars)
                            chars = chars[chars.endIndex...]
                        } else {
                            guard index < arguments.count else {
                                throw OperationError(.invalidArgument, "missing value for -\(short)")
                            }
                            optionValue = arguments[index]
                            index = arguments.index(after: index)
                        }
                        try record(option, value: optionValue)
                    } else {
                        try record(option, value: nil)
                    }
                }
                continue
            }
            positionals.append(token)
            if spec.stopsOptionParsingAtFirstPositional {
                parsingOptions = false
            }
        }

        try validatePositionals(positionals, against: spec.arguments)
        return ParsedCommand(
            flags: flags,
            optionValues: values,
            positionals: positionals,
            json: spec.supportsJSON && flags.contains("json"),
            help: flags.contains("help")
        )
    }

    static func redactedArgv(_ arguments: [String], spec: CLICommandSpec) -> [String] {
        let secretOptions = spec.options.filter(\.isSecret)
        guard !secretOptions.isEmpty else { return arguments }
        var redacted: [String] = []
        var redactNext = false
        var endedOptions = false
        for token in arguments {
            if redactNext {
                redacted.append("<redacted>")
                redactNext = false
                continue
            }
            if !endedOptions, token == "--" {
                endedOptions = true
                redacted.append(token)
                continue
            }
            if !endedOptions, token.hasPrefix("--") {
                let body = token.dropFirst(2)
                if let eq = body.firstIndex(of: "=") {
                    let name = body[..<eq]
                    if secretOptions.contains(where: { $0.matchesLong(name) }) {
                        redacted.append("--\(name)=<redacted>")
                        continue
                    }
                } else if secretOptions.contains(where: { $0.matchesLong(body) }) {
                    redacted.append(token)
                    redactNext = true
                    continue
                }
            } else if !endedOptions, token.hasPrefix("-"), token.count >= 2 {
                let chars = token.dropFirst()
                if let secretShort = secretOptions.compactMap(\.short).first(where: { chars.contains($0) }) {
                    if chars.last == secretShort {
                        redacted.append(token)
                        redactNext = true
                        continue
                    } else if let idx = chars.firstIndex(of: secretShort) {
                        let prefix = String(chars[...idx])
                        redacted.append("-\(prefix)<redacted>")
                        continue
                    }
                }
            }
            redacted.append(token)
        }
        return redacted
    }

    private static func validatePositionals(_ positionals: [String], against specs: [CLIArgument]) throws {
        var minCount = 0
        var maxCount: Int? = 0
        for arg in specs {
            switch arg.multiplicity {
            case .required:
                minCount += 1
                maxCount = maxCount.map { $0 + 1 }
            case .optional:
                maxCount = maxCount.map { $0 + 1 }
            case .zeroOrMore:
                maxCount = nil
            case .oneOrMore:
                minCount += 1
                maxCount = nil
            }
        }
        if positionals.count < minCount {
            let missing = specs.dropFirst(positionals.count).first?.name ?? "argument"
            throw OperationError(.invalidArgument, "missing required argument: <\(missing)>")
        }
        if let maxCount, positionals.count > maxCount {
            throw OperationError(.invalidArgument, "unexpected argument: \(positionals[maxCount])")
        }
    }
}

private nonisolated struct AnyRegisteredOperation: Sendable {
    let id: String
    let cli: CLICommandSpec
    let recordsTrace: Bool
    let runCLI: @Sendable (
        _ remainingArgs: [String],
        _ invocation: HostCommands.Invocation,
        _ services: AppServices
    ) async throws -> Int32

    init<Op: AppOperation>(_: Op.Type, cli: CLICommandSpec) {
        id = Op.id
        self.cli = cli
        recordsTrace = Op.recordsTrace
        runCLI = { remainingArgs, invocation, services in
            let commandLabel = (["swipterm"] + cli.path).joined(separator: " ")
            let parsed: ParsedCommand
            do {
                parsed = try CLIParser.parse(remainingArgs, spec: cli)
            } catch {
                let classified = OperationError.classify(error)
                let wantsJSON = cli.supportsJSON && remainingArgs.contains { $0 == "--json" || $0 == "-j" }
                if wantsJSON {
                    try await invocation.standardError.write(OperationErrorEnvelope(classified).encodedLine())
                } else {
                    try await invocation.standardError.write(Data("\(commandLabel): \(classified.message)\n\(cli.usageText())".utf8))
                }
                return 2
            }
            if parsed.help {
                try await invocation.standardOutput.write(Data(cli.usageText().utf8))
                return 0
            }

            let outputFormat: OperationOutputFormat = parsed.json ? .json : .text
            let origin: OperationOrigin = switch invocation.origin {
            case .guest: .guest
            case .host: .host
            }
            let prompt = TerminalPromptChannel(invocation: invocation)
            let redactedArgs = ["swipterm"] + cli.path + CLIParser.redactedArgv(remainingArgs, spec: cli)

            do {
                let output = try await services.traces.execute(
                    operation: Op.id,
                    origin: origin.rawValue,
                    commandLine: redactedArgs,
                    recordsTrace: Op.recordsTrace,
                    statusOverride: { $0.exitStatus == 0 ? .succeeded : .failed }
                ) {
                    let parseContext = OperationParseContext(services: services, invocation: invocation)
                    let input = try await Trace.span("parse_input", layer: "cli") {
                        try await Op.parseInput(parsed, context: parseContext)
                    }
                    Trace.inputs(Op.traceInputs(for: input))
                    let context = OperationContext(
                        services: services,
                        origin: origin,
                        prompt: prompt,
                        invocation: invocation,
                        outputFormat: outputFormat
                    )
                    return try await Op.perform(input, context: context)
                }

                if output.writesFormattedOutput {
                    switch outputFormat {
                    case .json:
                        let data = try OperationContext.encodeJSONLine(output)
                        try await invocation.standardOutput.write(data)
                    case .text:
                        let rendered = output.renderText(context: OperationTextContext(invocation: invocation))
                        if !rendered.isEmpty {
                            let payload = output.appendsTrailingNewlineInTextMode && !rendered.hasSuffix("\n")
                                ? rendered + "\n"
                                : rendered
                            try await invocation.standardOutput.write(Data(payload.utf8))
                        }
                    }
                }
                return output.exitStatus
            } catch let error as POSIXError where error.code == .EPIPE {
                return 0
            } catch {
                let classified = OperationError.classify(error)
                if OperationError.isCancellation(error) {
                    return 1
                }
                if outputFormat == .json {
                    try await invocation.standardError.write(OperationErrorEnvelope(classified).encodedLine())
                } else {
                    let suffix = classified.errorCode == OperationError.Code.invalidArgument.rawValue ? "\n\(cli.usageText())" : "\n"
                    try await invocation.standardError.write(Data("\(commandLabel): \(classified.message)\(suffix)".utf8))
                }
                return classified.exitStatus
            }
        }
    }
}

final nonisolated class OperationRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var groups: [CLIGroupSpec] = []
    private var operations: [AnyRegisteredOperation] = []

    init() {}

    func registerGroup(_ group: CLIGroupSpec) {
        lock.withLock {
            groups.removeAll { $0.path == group.path }
            groups.append(group)
        }
    }

    func register<Op: AppOperation>(_ operation: Op.Type, cli: CLICommandSpec? = Op.cli) {
        guard let cli else { return }
        let entry = AnyRegisteredOperation(operation, cli: cli)
        lock.withLock {
            operations.removeAll { $0.cli.path == cli.path || $0.id == entry.id }
            operations.append(entry)
        }
    }

    func ownsTopLevelCommand(_ token: String) -> Bool {
        let (currentGroups, currentOps) = snapshot()
        return currentGroups.contains { $0.path.count == 1 && Self.matches(token, name: $0.leafName, aliases: $0.aliases) }
            || currentOps.contains { $0.cli.path.count == 1 && Self.matches(token, name: $0.cli.leafName, aliases: $0.cli.aliases) }
    }

    func topLevelCommandRows() -> [(name: String, aliases: [String], syntax: String, description: String)] {
        let (currentGroups, currentOps) = snapshot()
        var rows: [(name: String, aliases: [String], syntax: String, description: String)] = []
        for group in currentGroups where group.path.count == 1 {
            rows.append((group.leafName, group.aliases, group.rowSyntax, group.summary))
        }
        for op in currentOps where op.cli.path.count == 1 {
            rows.append((op.cli.leafName, op.cli.aliases, op.cli.rowSyntax(), op.cli.summary))
        }
        return rows
    }

    func helpText(for tokens: [String]) -> String? {
        guard !tokens.isEmpty else { return nil }
        let (currentGroups, currentOps) = snapshot()
        switch resolve(tokens: tokens, groups: currentGroups, operations: currentOps) {
        case let .operation(op, remaining) where remaining.isEmpty:
            return op.cli.usageText()
        case let .group(group, remaining) where remaining.isEmpty:
            return groupUsageText(group, groups: currentGroups, operations: currentOps)
        default:
            return nil
        }
    }

    func dispatch(
        tokens: [String],
        invocation: HostCommands.Invocation,
        services: AppServices
    ) async throws -> Int32? {
        guard let first = tokens.first, ownsTopLevelCommand(first) else {
            return nil
        }
        let (currentGroups, currentOps) = snapshot()
        switch resolve(tokens: tokens, groups: currentGroups, operations: currentOps) {
        case let .operation(op, remaining):
            return try await op.runCLI(remaining, invocation, services)
        case let .group(group, remaining):
            if let firstRemaining = remaining.first {
                if firstRemaining == "-h" || firstRemaining == "--help" || firstRemaining == "help" {
                    if remaining.count >= 2,
                       let nestedHelp = helpText(for: group.path + Array(remaining.dropFirst()))
                    {
                        try await invocation.standardOutput.write(Data(nestedHelp.utf8))
                        return 0
                    }
                    let usage = groupUsageText(group, groups: currentGroups, operations: currentOps)
                    try await invocation.standardOutput.write(Data(usage.utf8))
                    return 0
                }
                if let defaultSub = group.defaultSubcommand,
                   firstRemaining.hasPrefix("-"),
                   let defaultOp = currentOps.first(where: { $0.cli.path == group.path + [defaultSub] })
                {
                    return try await defaultOp.runCLI(remaining, invocation, services)
                }
                let label = (["swipterm"] + group.path).joined(separator: " ")
                let usage = groupUsageText(group, groups: currentGroups, operations: currentOps)
                try await invocation.standardError.write(Data("\(label): unknown command: \(firstRemaining)\n\(usage)".utf8))
                return 2
            }
            if let defaultSub = group.defaultSubcommand,
               let defaultOp = currentOps.first(where: { $0.cli.path == group.path + [defaultSub] })
            {
                return try await defaultOp.runCLI([], invocation, services)
            }
            let usage = groupUsageText(group, groups: currentGroups, operations: currentOps)
            try await invocation.standardError.write(Data(usage.utf8))
            return 2
        case .unmatched:
            return nil
        }
    }

    func complete(
        words: [String],
        invocation: HostCommands.Invocation,
        caller: HostCommands.Caller,
        services: AppServices
    ) async -> [(value: String, description: String)]? {
        guard let first = words.first else { return nil }
        let (currentGroups, currentOps) = snapshot()

        if first == "help", words.count >= 3 {
            let prefixTokens = Array(words.dropFirst().dropLast())
            let current = words.last!
            guard ownsTopLevelCommand(prefixTokens[0]), !current.hasPrefix("-") else { return nil }
            if case let .group(group, remaining) = resolve(tokens: prefixTokens, groups: currentGroups, operations: currentOps),
               remaining.isEmpty
            {
                return childEntries(of: group.path, groups: currentGroups, operations: currentOps)
                    .map { ($0.name, $0.description) }
                    .filter { $0.0.hasPrefix(current) }
            }
            return []
        }

        guard ownsTopLevelCommand(first) else { return nil }
        let priorTokens = Array(words.dropLast())
        let current = words.last!

        switch resolve(tokens: priorTokens, groups: currentGroups, operations: currentOps) {
        case let .group(group, remaining):
            guard remaining.isEmpty else { return [] }
            if current.hasPrefix("-") {
                if let defaultSub = group.defaultSubcommand,
                   let defaultOp = currentOps.first(where: { $0.cli.path == group.path + [defaultSub] })
                {
                    return await completeOperation(
                        defaultOp.cli,
                        opWords: [current],
                        invocation: invocation,
                        caller: caller,
                        services: services
                    )
                }
                return HostCommands.helpFlags.filter { $0.value.hasPrefix(current) }
            }
            return childEntries(of: group.path, groups: currentGroups, operations: currentOps)
                .map { ($0.name, $0.description) }
                .filter { $0.0.hasPrefix(current) }

        case let .operation(op, remaining):
            return await completeOperation(
                op.cli,
                opWords: remaining + [current],
                invocation: invocation,
                caller: caller,
                services: services
            )

        case .unmatched:
            return []
        }
    }

    private func completeOperation(
        _ spec: CLICommandSpec,
        opWords: [String],
        invocation: HostCommands.Invocation,
        caller: HostCommands.Caller,
        services: AppServices
    ) async -> [(value: String, description: String)] {
        let current = opWords.last ?? ""
        let prior = Array(opWords.dropLast())
        let options = spec.resolvedOptions()
        let context = CLICompletionContext(
            services: services,
            invocation: invocation,
            caller: caller,
            words: opWords,
            current: current
        )

        var usedLongs: Set<String> = []
        var positionalCount = 0
        var pendingOption: CLIOption?
        var parsingOptions = true

        for token in prior {
            if let waiting = pendingOption {
                pendingOption = nil
                if !waiting.kind.isRepeatable {
                    usedLongs.insert(waiting.long)
                }
                continue
            }
            if parsingOptions, token == "--" {
                parsingOptions = false
                continue
            }
            if parsingOptions, token.hasPrefix("--"), token.count > 2 {
                let body = token.dropFirst(2)
                if let eq = body.firstIndex(of: "=") {
                    let name = body[..<eq]
                    if let matched = options.first(where: { $0.matchesLong(name) }), !matched.kind.isRepeatable {
                        usedLongs.insert(matched.long)
                    }
                } else if let matched = options.first(where: { $0.matchesLong(body) }) {
                    if matched.kind.takesValue {
                        pendingOption = matched
                    } else if !matched.kind.isRepeatable {
                        usedLongs.insert(matched.long)
                    }
                }
                continue
            }
            if parsingOptions, token.hasPrefix("-"), !token.hasPrefix("--"), token.count > 1 {
                var chars = token.dropFirst()[...]
                while let ch = chars.popFirst() {
                    guard let matched = options.first(where: { $0.short == ch }) else { break }
                    if matched.kind.takesValue {
                        if chars.isEmpty {
                            pendingOption = matched
                        } else if !matched.kind.isRepeatable {
                            usedLongs.insert(matched.long)
                        }
                        break
                    } else if !matched.kind.isRepeatable {
                        usedLongs.insert(matched.long)
                    }
                }
                continue
            }
            positionalCount += 1
            if spec.stopsOptionParsingAtFirstPositional {
                parsingOptions = false
            }
        }

        if let pendingOption {
            return await pendingOption.completion.candidates(in: context)
        }

        if parsingOptions, current.hasPrefix("--"), let eq = current.dropFirst(2).firstIndex(of: "=") {
            let body = current.dropFirst(2)
            let name = body[..<eq]
            let valuePrefix = String(body[body.index(after: eq)...])
            guard let matched = options.first(where: { $0.matchesLong(name) && $0.kind.takesValue }) else {
                return []
            }
            let subContext = CLICompletionContext(
                services: services,
                invocation: invocation,
                caller: caller,
                words: opWords,
                current: valuePrefix
            )
            return await matched.completion.candidates(in: subContext)
                .map { ("--\(name)=\($0.value)", $0.description) }
        }

        if parsingOptions, current.hasPrefix("-"), !current.hasPrefix("--"), current.count > 2 {
            let firstChar = current[current.index(after: current.startIndex)]
            if let matched = options.first(where: { $0.short == firstChar && $0.kind.takesValue }) {
                let valuePrefix = String(current.dropFirst(2))
                let subContext = CLICompletionContext(
                    services: services,
                    invocation: invocation,
                    caller: caller,
                    words: opWords,
                    current: valuePrefix
                )
                return await matched.completion.candidates(in: subContext)
                    .map { ("-\(firstChar)\($0.value)", $0.description) }
            }
        }

        if parsingOptions, current.hasPrefix("-") {
            let includeShort = !current.hasPrefix("--")
            var flags: [(value: String, description: String)] = []
            for option in options where !usedLongs.contains(option.long) {
                if includeShort, let short = option.short {
                    flags.append(("-\(short)", option.description))
                }
                flags.append(("--\(option.long)", option.description))
            }
            return flags.filter { $0.value.hasPrefix(current) }
        }

        guard !spec.arguments.isEmpty else { return [] }
        let argSpec: CLIArgument?
        if positionalCount < spec.arguments.count {
            argSpec = spec.arguments[positionalCount]
        } else if let last = spec.arguments.last,
                  last.multiplicity == .zeroOrMore || last.multiplicity == .oneOrMore
        {
            argSpec = last
        } else {
            argSpec = nil
        }
        guard let argSpec else { return [] }
        return await argSpec.completion.candidates(in: context)
    }

    private enum Resolution {
        case operation(AnyRegisteredOperation, remaining: [String])
        case group(CLIGroupSpec, remaining: [String])
        case unmatched
    }

    private func resolve(
        tokens: [String],
        groups: [CLIGroupSpec],
        operations: [AnyRegisteredOperation]
    ) -> Resolution {
        var matchedPath: [String] = []
        var matchedGroup: CLIGroupSpec?
        var index = 0

        while index < tokens.count {
            let token = tokens[index]
            let candidateDepth = matchedPath.count + 1
            if let op = operations.first(where: {
                $0.cli.path.count == candidateDepth
                    && Array($0.cli.path.dropLast()) == matchedPath
                    && Self.matches(token, name: $0.cli.leafName, aliases: $0.cli.aliases)
            }) {
                return .operation(op, remaining: Array(tokens.dropFirst(index + 1)))
            }
            if let subgroup = groups.first(where: {
                $0.path.count == candidateDepth
                    && Array($0.path.dropLast()) == matchedPath
                    && Self.matches(token, name: $0.leafName, aliases: $0.aliases)
            }) {
                matchedPath = subgroup.path
                matchedGroup = subgroup
                index += 1
                continue
            }
            break
        }

        if let matchedGroup {
            return .group(matchedGroup, remaining: Array(tokens.dropFirst(index)))
        }
        return .unmatched
    }

    private func childEntries(
        of parentPath: [String],
        groups: [CLIGroupSpec],
        operations: [AnyRegisteredOperation]
    ) -> [(name: String, syntax: String, description: String)] {
        let depth = parentPath.count + 1
        var rows: [(name: String, syntax: String, description: String)] = []
        for group in groups where group.path.count == depth && Array(group.path.dropLast()) == parentPath {
            rows.append((group.leafName, group.rowSyntax, group.summary))
        }
        for op in operations where op.cli.path.count == depth && Array(op.cli.path.dropLast()) == parentPath {
            rows.append((op.cli.leafName, op.cli.rowSyntax(), op.cli.summary))
        }
        return rows
    }

    private func groupUsageText(
        _ group: CLIGroupSpec,
        groups: [CLIGroupSpec],
        operations: [AnyRegisteredOperation]
    ) -> String {
        let synopsis = (["swipterm"] + group.path + [group.argumentsSyntax]).joined(separator: " ")
        let children = childEntries(of: group.path, groups: groups, operations: operations)
        var sections: [(title: String, rows: [(syntax: String, description: String)])] = [
            ("commands", children.map { ($0.syntax, $0.description) }),
        ]
        if let defaultSub = group.defaultSubcommand,
           let defaultOp = operations.first(where: { $0.cli.path == group.path + [defaultSub] })
        {
            let opts = defaultOp.cli.resolvedOptions()
            if !opts.isEmpty {
                sections.append(("options", opts.map { ($0.helpSyntax, $0.description + $0.helpDetails) }))
            }
        }
        return HostCommands.usage(synopsis, sections)
    }

    private func snapshot() -> ([CLIGroupSpec], [AnyRegisteredOperation]) {
        lock.withLock { (groups, operations) }
    }

    private static func matches(_ token: String, name: String, aliases: [String]) -> Bool {
        token == name || aliases.contains(token)
    }
}
