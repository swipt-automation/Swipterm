import Foundation

nonisolated enum TraceStatus: String, Codable, Sendable {
    case running
    case succeeded
    case failed
    case canceled
}

nonisolated enum TraceValue: Codable, Sendable, Equatable,
    ExpressibleByStringLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByBooleanLiteral,
    ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral
{
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case list([TraceValue])
    case map([String: TraceValue])
    case redacted
    case null

    init(stringLiteral value: String) {
        self = .string(value)
    }

    init(integerLiteral value: Int64) {
        self = .int(value)
    }

    init(floatLiteral value: Double) {
        self = .double(value)
    }

    init(booleanLiteral value: Bool) {
        self = .bool(value)
    }

    init(arrayLiteral elements: TraceValue...) {
        self = .list(elements)
    }

    init(dictionaryLiteral elements: (String, TraceValue)...) {
        self = .map(Dictionary(elements) { _, last in last })
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else if let value = try? container.decode(String.self) {
            self = value == "<redacted>" ? .redacted : .string(value)
        } else if let value = try? container.decode([TraceValue].self) {
            self = .list(value)
        } else {
            self = try .map(container.decode([String: TraceValue].self))
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value):
            try container.encode(value)
        case let .int(value):
            try container.encode(value)
        case let .double(value):
            try container.encode(value)
        case let .bool(value):
            try container.encode(value)
        case let .list(values):
            try container.encode(values)
        case let .map(entries):
            try container.encode(entries)
        case .redacted:
            try container.encode("<redacted>")
        case .null:
            try container.encodeNil()
        }
    }

    var formattedText: String {
        switch self {
        case let .string(value):
            if value.isEmpty || value.contains(where: { $0.isWhitespace || $0 == "\"" || $0 == "=" }) {
                let escaped = value
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                    .replacingOccurrences(of: "\n", with: "\\n")
                return "\"\(escaped)\""
            }
            return value
        case let .int(value):
            return String(value)
        case let .double(value):
            return String(format: "%.3g", value)
        case let .bool(value):
            return value ? "true" : "false"
        case let .list(values):
            return "[" + values.map(\.formattedText).joined(separator: ", ") + "]"
        case let .map(entries):
            let body = entries.keys.sorted().map { "\($0): \(entries[$0]!.formattedText)" }.joined(separator: ", ")
            return "{\(body)}"
        case .redacted:
            return "<redacted>"
        case .null:
            return "null"
        }
    }
}

nonisolated struct TraceAttribute: Codable, Sendable, Equatable {
    let key: String
    let value: TraceValue

    init(_ key: String, _ value: TraceValue) {
        self.key = key
        self.value = value
    }

    var formattedText: String {
        "\(key)=\(value.formattedText)"
    }
}

nonisolated struct TraceTarget: Codable, Sendable, Equatable {
    let kind: String
    let id: String
    let name: String?

    init(kind: String, id: String, name: String? = nil) {
        self.kind = kind
        self.id = id
        self.name = name
    }

    var formattedText: String {
        if let name, !name.isEmpty, name != id {
            return "\(kind):\(name) (\(id))"
        }
        return "\(kind):\(id)"
    }
}

nonisolated struct TraceDecision: Codable, Sendable, Equatable {
    let branch: String
    let outcome: String
    let inputs: [TraceAttribute]
    let offsetMilliseconds: Double

    var formattedText: String {
        if inputs.isEmpty {
            return "\(branch) -> \(outcome)"
        }
        return "\(branch) -> \(outcome) (\(inputs.map(\.formattedText).joined(separator: ", ")))"
    }
}

nonisolated struct TraceRawError: Codable, Sendable, Equatable {
    let typeName: String
    let domain: String
    let code: Int
    let errorCode: String?
    let message: String
    let debugDescription: String?
    let underlying: [TraceRawError]

    init(_ error: any Error) {
        var visited: [ObjectIdentifier] = []
        self = Self.capture(error, visited: &visited)
    }

    private init(
        typeName: String,
        domain: String,
        code: Int,
        errorCode: String?,
        message: String,
        debugDescription: String?,
        underlying: [TraceRawError]
    ) {
        self.typeName = typeName
        self.domain = domain
        self.code = code
        self.errorCode = errorCode
        self.message = message
        self.debugDescription = debugDescription
        self.underlying = underlying
    }

    private static func capture(_ error: any Error, visited: inout [ObjectIdentifier]) -> TraceRawError {
        let nsError = error as NSError
        let identifier = ObjectIdentifier(nsError)
        let alreadyVisited = visited.contains(identifier)
        if !alreadyVisited {
            visited.append(identifier)
        }
        var children: [TraceRawError] = []
        if !alreadyVisited {
            if let opUnderlying = (error as? any OperationFailure)?.underlyingError {
                let childNS = opUnderlying as NSError
                if childNS !== nsError {
                    children.append(capture(opUnderlying, visited: &visited))
                }
            }
            if let nsUnderlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error {
                let childNS = nsUnderlying as NSError
                if !visited.contains(ObjectIdentifier(childNS)) {
                    children.append(capture(nsUnderlying, visited: &visited))
                }
            }
            if #available(iOS 14.5, *) {
                for extra in nsError.underlyingErrors {
                    let childNS = extra as NSError
                    if !visited.contains(ObjectIdentifier(childNS)) {
                        children.append(capture(extra, visited: &visited))
                    }
                }
            }
        }
        let rawMessage: String
        if nsError.domain == String(reflecting: type(of: error)), !(error is any LocalizedError) {
            rawMessage = String(describing: error)
        } else {
            rawMessage = error.diagnosticMessage
        }
        return TraceRawError(
            typeName: String(reflecting: type(of: error)),
            domain: nsError.domain,
            code: nsError.code,
            errorCode: (error as? any OperationFailure)?.errorCode,
            message: rawMessage,
            debugDescription: nsError.userInfo[NSDebugDescriptionErrorKey] as? String,
            underlying: children
        )
    }

    func formattedLines(prefix: String) -> [String] {
        let codeTag = errorCode.map { " [\($0)]" } ?? ""
        let singleLine = message.replacingOccurrences(of: "\n", with: " | ")
        var lines = ["\(prefix)error: \(typeName) (\(domain) \(code))\(codeTag): \(singleLine)"]
        if let debugDescription, !debugDescription.isEmpty, !message.contains(debugDescription) {
            lines.append("\(prefix)  debug: \(debugDescription.replacingOccurrences(of: "\n", with: " | "))")
        }
        for child in underlying {
            lines.append(contentsOf: child.formattedLines(prefix: prefix + "  caused by "))
        }
        return lines
    }
}

nonisolated struct TraceSpanSnapshot: Codable, Sendable, Equatable {
    let name: String
    let layer: String?
    let offsetMilliseconds: Double
    let durationMilliseconds: Double
    let status: TraceStatus
    let inputs: [TraceAttribute]
    let targets: [TraceTarget]
    let decisions: [TraceDecision]
    let rawError: TraceRawError?
    let children: [TraceSpanSnapshot]

    static func formatDuration(_ milliseconds: Double) -> String {
        if milliseconds < 1 {
            return String(format: "%.2fms", milliseconds)
        }
        if milliseconds < 1000 {
            return String(format: "%.1fms", milliseconds)
        }
        return String(format: "%.2fs", milliseconds / 1000)
    }

    fileprivate func renderBody(prefix: String, commandLine: [String]? = nil) -> [String] {
        var lines: [String] = []
        if let commandLine, !commandLine.isEmpty {
            lines.append("\(prefix)argv: \(commandLine.joined(separator: " "))")
        }
        if !inputs.isEmpty {
            lines.append("\(prefix)inputs: \(inputs.map(\.formattedText).joined(separator: ", "))")
        }
        for target in targets {
            lines.append("\(prefix)target: \(target.formattedText)")
        }
        for decision in decisions {
            lines.append("\(prefix)decision: \(decision.formattedText)")
        }
        if let rawError {
            lines.append(contentsOf: rawError.formattedLines(prefix: prefix))
        }
        for (index, child) in children.enumerated() {
            let isLast = index == children.count - 1
            let connector = isLast ? "└─ " : "├─ "
            let childPrefix = prefix + (isLast ? "   " : "│  ")
            let layerTag = child.layer.map { "\($0):" } ?? ""
            lines.append("\(prefix)\(connector)\(layerTag)\(child.name)  [\(child.status.rawValue)]  \(Self.formatDuration(child.durationMilliseconds))")
            lines.append(contentsOf: child.renderBody(prefix: childPrefix))
        }
        return lines
    }
}

nonisolated struct TraceTreeSnapshot: Codable, Sendable, Equatable {
    let id: String
    let operation: String
    let origin: String
    let commandLine: [String]?
    let startedAt: Date
    let durationMilliseconds: Double
    let status: TraceStatus
    let root: TraceSpanSnapshot

    var shortID: String {
        String(id.prefix(8))
    }

    func renderText() -> String {
        let header = "trace \(shortID)  \(operation)  [\(status.rawValue)]  \(TraceSpanSnapshot.formatDuration(durationMilliseconds))  \(startedAt.ISO8601Format())  origin=\(origin)"
        let body = root.renderBody(prefix: "  ", commandLine: commandLine)
        return ([header] + body).joined(separator: "\n")
    }
}

final nonisolated class TraceSpanNode: @unchecked Sendable {
    private let lock = NSLock()
    let name: String
    let layer: String?
    private let treeStartUptime: TimeInterval
    private let spanStartUptime: TimeInterval
    private var endUptime: TimeInterval?
    private var status: TraceStatus = .running
    private var inputs: [TraceAttribute]
    private var targets: [TraceTarget]
    private var decisions: [TraceDecision] = []
    private var rawError: TraceRawError?
    private var children: [TraceSpanNode] = []

    init(
        name: String,
        layer: String?,
        treeStartUptime: TimeInterval,
        inputs: [TraceAttribute],
        targets: [TraceTarget]
    ) {
        self.name = name
        self.layer = layer
        self.treeStartUptime = treeStartUptime
        spanStartUptime = ProcessInfo.processInfo.systemUptime
        self.inputs = inputs
        self.targets = targets
    }

    func makeChild(
        name: String,
        layer: String?,
        inputs: [TraceAttribute],
        targets: [TraceTarget]
    ) -> TraceSpanNode {
        let child = TraceSpanNode(
            name: name,
            layer: layer,
            treeStartUptime: treeStartUptime,
            inputs: inputs,
            targets: targets
        )
        lock.withLock {
            children.append(child)
        }
        return child
    }

    func addInput(_ attribute: TraceAttribute) {
        lock.withLock {
            if let index = inputs.firstIndex(where: { $0.key == attribute.key }) {
                inputs[index] = attribute
            } else {
                inputs.append(attribute)
            }
        }
    }

    func addInputs(_ attributes: [TraceAttribute]) {
        guard !attributes.isEmpty else { return }
        lock.withLock {
            for attribute in attributes {
                if let index = inputs.firstIndex(where: { $0.key == attribute.key }) {
                    inputs[index] = attribute
                } else {
                    inputs.append(attribute)
                }
            }
        }
    }

    func addTarget(_ target: TraceTarget) {
        lock.withLock {
            if !targets.contains(target) {
                targets.append(target)
            }
        }
    }

    func addDecision(_ branch: String, outcome: String, inputs: [TraceAttribute]) {
        let offset = max(0, (ProcessInfo.processInfo.systemUptime - treeStartUptime) * 1000)
        lock.withLock {
            decisions.append(TraceDecision(
                branch: branch,
                outcome: outcome,
                inputs: inputs,
                offsetMilliseconds: offset
            ))
        }
    }

    func recordError(_ error: any Error) {
        let captured = TraceRawError(error)
        lock.withLock {
            rawError = captured
        }
    }

    func finish(status finalStatus: TraceStatus, error: (any Error)? = nil) {
        let now = ProcessInfo.processInfo.systemUptime
        let captured = error.map(TraceRawError.init)
        lock.withLock {
            if endUptime == nil {
                endUptime = now
            }
            status = finalStatus
            if let captured, rawError == nil {
                rawError = captured
            }
        }
    }

    func snapshot(now: TimeInterval) -> TraceSpanSnapshot {
        let (end, currentStatus, currentInputs, currentTargets, currentDecisions, currentError, currentChildren) = lock.withLock {
            (endUptime, status, inputs, targets, decisions, rawError, children)
        }
        let resolvedEnd = end ?? now
        return TraceSpanSnapshot(
            name: name,
            layer: layer,
            offsetMilliseconds: max(0, (spanStartUptime - treeStartUptime) * 1000),
            durationMilliseconds: max(0, (resolvedEnd - spanStartUptime) * 1000),
            status: currentStatus,
            inputs: currentInputs,
            targets: currentTargets,
            decisions: currentDecisions,
            rawError: currentError,
            children: currentChildren.map { $0.snapshot(now: now) }
        )
    }
}

final nonisolated class TraceTreeNode: @unchecked Sendable {
    let id: String
    let operation: String
    let origin: String
    let commandLine: [String]?
    let startedAt: Date
    let startUptime: TimeInterval
    let root: TraceSpanNode

    init(
        id: String = UUID().uuidString.lowercased(),
        operation: String,
        origin: String,
        commandLine: [String]?,
        inputs: [TraceAttribute],
        targets: [TraceTarget]
    ) {
        self.id = id
        self.operation = operation
        self.origin = origin
        self.commandLine = commandLine
        startedAt = Date()
        startUptime = ProcessInfo.processInfo.systemUptime
        root = TraceSpanNode(
            name: operation,
            layer: "operation",
            treeStartUptime: startUptime,
            inputs: inputs,
            targets: targets
        )
    }

    func snapshot() -> TraceTreeSnapshot {
        let now = ProcessInfo.processInfo.systemUptime
        let rootSnapshot = root.snapshot(now: now)
        return TraceTreeSnapshot(
            id: id,
            operation: operation,
            origin: origin,
            commandLine: commandLine,
            startedAt: startedAt,
            durationMilliseconds: rootSnapshot.durationMilliseconds,
            status: rootSnapshot.status,
            root: rootSnapshot
        )
    }
}

nonisolated enum Trace {
    @TaskLocal static var activeTree: TraceTreeNode?
    @TaskLocal static var activeSpan: TraceSpanNode?

    static var currentID: String? {
        activeTree?.id
    }

    static func input(_ key: String, _ value: TraceValue) {
        activeSpan?.addInput(TraceAttribute(key, value))
    }

    static func inputs(_ attributes: [TraceAttribute]) {
        activeSpan?.addInputs(attributes)
    }

    static func target(_ kind: String, id: String, name: String? = nil) {
        activeSpan?.addTarget(TraceTarget(kind: kind, id: id, name: name))
    }

    static func decision(_ branch: String, outcome: String, inputs: [TraceAttribute] = []) {
        activeSpan?.addDecision(branch, outcome: outcome, inputs: inputs)
    }

    static func recordError(_ error: any Error) {
        activeSpan?.recordError(error)
    }

    static func span<Result>(
        _ name: String,
        layer: String? = nil,
        inputs: [TraceAttribute] = [],
        targets: [TraceTarget] = [],
        _ body: () async throws -> Result
    ) async rethrows -> Result {
        guard let parent = activeSpan else {
            return try await body()
        }
        let child = parent.makeChild(name: name, layer: layer, inputs: inputs, targets: targets)
        return try await $activeSpan.withValue(child) {
            do {
                let result = try await body()
                child.finish(status: .succeeded)
                return result
            } catch {
                let status: TraceStatus = OperationError.isCancellation(error) ? .canceled : .failed
                child.finish(status: status, error: error)
                throw error
            }
        }
    }

    static func spanSync<Result>(
        _ name: String,
        layer: String? = nil,
        inputs: [TraceAttribute] = [],
        targets: [TraceTarget] = [],
        _ body: () throws -> Result
    ) rethrows -> Result {
        guard let parent = activeSpan else {
            return try body()
        }
        let child = parent.makeChild(name: name, layer: layer, inputs: inputs, targets: targets)
        return try $activeSpan.withValue(child) {
            do {
                let result = try body()
                child.finish(status: .succeeded)
                return result
            } catch {
                let status: TraceStatus = OperationError.isCancellation(error) ? .canceled : .failed
                child.finish(status: status, error: error)
                throw error
            }
        }
    }
}

final nonisolated class TraceStore: @unchecked Sendable {
    private let lock = NSLock()
    private let capacity: Int
    private var trees: [TraceTreeNode] = []

    init(capacity: Int = 200) {
        self.capacity = max(16, capacity)
    }

    func execute<Result>(
        operation: String,
        origin: String,
        commandLine: [String]? = nil,
        inputs: [TraceAttribute] = [],
        targets: [TraceTarget] = [],
        recordsTrace: Bool = true,
        statusOverride: ((Result) -> TraceStatus)? = nil,
        _ body: () async throws -> Result
    ) async rethrows -> Result {
        if !recordsTrace {
            return try await body()
        }
        if Trace.activeSpan != nil {
            return try await Trace.span(operation, layer: "operation", inputs: inputs, targets: targets, body)
        }
        let tree = TraceTreeNode(
            operation: operation,
            origin: origin,
            commandLine: commandLine,
            inputs: inputs,
            targets: targets
        )
        insert(tree)
        return try await Trace.$activeTree.withValue(tree) {
            try await Trace.$activeSpan.withValue(tree.root) {
                do {
                    let result = try await body()
                    tree.root.finish(status: statusOverride?(result) ?? .succeeded)
                    return result
                } catch {
                    let status: TraceStatus = OperationError.isCancellation(error) ? .canceled : .failed
                    tree.root.finish(status: status, error: error)
                    throw error
                }
            }
        }
    }

    private func insert(_ tree: TraceTreeNode) {
        lock.withLock {
            trees.append(tree)
            if trees.count > capacity {
                var overflow = trees.count - capacity
                trees.removeAll { candidate in
                    guard overflow > 0 else { return false }
                    if candidate.snapshot().status != .running {
                        overflow -= 1
                        return true
                    }
                    return false
                }
                if trees.count > capacity {
                    trees.removeFirst(trees.count - capacity)
                }
            }
        }
    }

    func snapshots(limit: Int? = nil, failedOnly: Bool = false) -> [TraceTreeSnapshot] {
        let all = lock.withLock { trees }
        var mapped = all.map { $0.snapshot() }
        if failedOnly {
            mapped = mapped.filter { $0.status == .failed }
        }
        if let limit, limit > 0, mapped.count > limit {
            return Array(mapped.suffix(limit))
        }
        return mapped
    }

    func latestSnapshot(failedOnly: Bool = false) -> TraceTreeSnapshot? {
        snapshots(limit: 1, failedOnly: failedOnly).last
    }

    func resolve(_ reference: String) throws -> TraceTreeSnapshot {
        let all = lock.withLock { trees }.map { $0.snapshot() }
        if reference == "last" || reference == "latest" {
            guard let latest = all.last else {
                throw OperationError(.notFound, "no recorded traces")
            }
            return latest
        }
        let lowered = reference.lowercased()
        if let exact = all.first(where: { $0.id == lowered }) {
            return exact
        }
        let matches = all.filter { $0.id.hasPrefix(lowered) }
        guard let first = matches.first else {
            throw OperationError(.notFound, "no trace matching: \(reference)")
        }
        guard matches.count == 1 else {
            let ids = matches.map(\.shortID).joined(separator: ", ")
            throw OperationError(.ambiguous, "trace prefix \(reference) is ambiguous: \(ids)")
        }
        return first
    }

    @discardableResult
    func clearCompleted() -> Int {
        lock.withLock {
            let before = trees.count
            trees.removeAll { $0.snapshot().status != .running }
            return before - trees.count
        }
    }
}
