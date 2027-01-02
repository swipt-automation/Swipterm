import Foundation
import Perception
import SwiptermKit

nonisolated struct OperationTaskSnapshot: Codable, Sendable, Equatable {
    let id: String
    let kind: String
    let title: String
    let target: String?
    let status: String
    let isRetryable: Bool
    let attempt: Int
    let progress: Double?
    let step: String?
    let createdAt: Date
    let startedAt: Date?
    let endedAt: Date?
    let traceID: String?
    let errorCode: String?
    let errorMessage: String?
    let logs: String?

    var shortID: String {
        String(id.prefix(8))
    }
}

nonisolated struct OperationTaskContext: Sendable {
    let id: String
    let console: ConsoleBuffer
    fileprivate let task: OperationTask

    @MainActor
    func setTitle(_ title: String) {
        task.setTitle(title)
    }

    @MainActor
    func setTarget(_ target: String?) {
        task.setTarget(target)
    }

    @MainActor
    func step(_ text: String) {
        task.appendStep(text)
    }

    @MainActor
    func progress(_ fraction: Double?, step: String? = nil) {
        task.updateProgress(fraction, step: step)
    }

    @MainActor
    func download(_ url: URL, to destination: URL, name: String) async throws {
        let epoch = console.progressEpoch
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            console.endProgress()
        }
        try await HTTPClient.download(from: url, to: destination) { bytesWritten, totalBytes in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    console.updateDownload(
                        bytesWritten: bytesWritten,
                        totalBytes: totalBytes,
                        name: name,
                        start: start,
                        epoch: epoch
                    )
                    if let totalBytes, totalBytes > 0 {
                        task.updateProgress(Double(bytesWritten) / Double(totalBytes))
                    }
                }
            }
        }.requireSuccess()
    }

    @MainActor
    func unpack<Result>(
        _ name: String?,
        _ body: (@escaping @Sendable (Double) -> Void) async throws -> Result
    ) async throws -> Result {
        let epoch = console.progressEpoch
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            console.endProgress()
        }
        let result = try await body { fraction in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    console.updateProgress(
                        .extraction(name: name, fraction: fraction, elapsed: ProcessInfo.processInfo.systemUptime - start),
                        epoch: epoch
                    )
                    task.updateProgress(fraction)
                }
            }
        }
        console.updateProgress(
            .extraction(name: name, fraction: 1, elapsed: ProcessInfo.processInfo.systemUptime - start),
            epoch: epoch
        )
        task.updateProgress(1)
        return result
    }
}

@Perceptible
final class OperationTask: Identifiable {
    nonisolated enum State: Sendable, Equatable {
        case running
        case succeeded
        case failed(code: String, message: String)
        case canceled

        var statusName: String {
            switch self {
            case .running: "running"
            case .succeeded: "succeeded"
            case .failed: "failed"
            case .canceled: "canceled"
            }
        }

        var isTerminal: Bool {
            switch self {
            case .running: false
            case .succeeded, .failed, .canceled: true
            }
        }

        var allowsRetry: Bool {
            switch self {
            case .running, .succeeded: false
            case .failed, .canceled: true
            }
        }
    }

    nonisolated let id: String
    nonisolated let kind: String
    nonisolated let createdAt: Date

    private(set) var title: String
    private(set) var target: String?
    private(set) var startedAt: Date?
    private(set) var endedAt: Date?
    private(set) var attempt = 0
    private(set) var state: State = .running
    private(set) var progress: Double?
    private(set) var step: String?
    private(set) var console = ConsoleBuffer()
    private(set) var traceID: String?

    @PerceptionIgnored private let supportsRetry: Bool
    @PerceptionIgnored private let traces: TraceStore?
    @PerceptionIgnored private let body: @MainActor @Sendable (OperationTaskContext) async throws -> any Sendable
    @PerceptionIgnored private let onStateChange: (@MainActor (OperationTask) -> Void)?
    @PerceptionIgnored private let onCancel: (@MainActor (Task<Void, Never>?) -> Void)?
    @PerceptionIgnored private var runner: Task<Void, Never>?
    @PerceptionIgnored private var latestValue: (any Sendable)?
    @PerceptionIgnored private var latestError: (any Error)?
    @PerceptionIgnored private var waiters: [UUID: CheckedContinuation<State, Never>] = [:]

    init(
        id: String = UUID().uuidString,
        kind: String,
        title: String,
        target: String? = nil,
        isRetryable: Bool = true,
        traces: TraceStore? = nil,
        onStateChange: (@MainActor (OperationTask) -> Void)? = nil,
        onCancel: (@MainActor (Task<Void, Never>?) -> Void)? = nil,
        body: @escaping @MainActor @Sendable (OperationTaskContext) async throws -> any Sendable
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.target = target
        supportsRetry = isRetryable
        createdAt = Date()
        self.traces = traces
        self.onStateChange = onStateChange
        self.onCancel = onCancel
        self.body = body
    }

    var isRetryable: Bool {
        supportsRetry && state.allowsRetry
    }

    func setTitle(_ newTitle: String) {
        title = newTitle
    }

    func setTarget(_ newTarget: String?) {
        target = newTarget
    }

    func appendStep(_ text: String) {
        step = text
        console.appendStep(text)
    }

    func updateProgress(_ fraction: Double?, step newStep: String? = nil) {
        if let fraction {
            progress = min(max(fraction, 0), 1)
        } else {
            progress = nil
        }
        if let newStep {
            step = newStep
        }
    }

    func start() {
        runner?.cancel()
        attempt += 1
        let currentAttempt = attempt
        console = ConsoleBuffer(terminalSize: console.terminalSize)
        startedAt = Date()
        endedAt = nil
        progress = nil
        step = nil
        latestValue = nil
        latestError = nil
        state = .running
        onStateChange?(self)

        let activeConsole = console
        let context = OperationTaskContext(id: id, console: activeConsole, task: self)
        let taskID = id
        let taskKind = kind
        let taskTitle = title
        let taskTarget = target
        let body = body
        let traces = traces

        runner = Task {
            let executeAttempt = { @Sendable () async throws -> any Sendable in
                if let currentID = Trace.currentID {
                    await MainActor.run {
                        if self.attempt == currentAttempt {
                            self.traceID = currentID
                        }
                    }
                }
                return try await body(context)
            }
            do {
                var initialTargets = [TraceTarget(kind: "task", id: taskID, name: taskTitle)]
                if let taskTarget {
                    initialTargets.append(TraceTarget(kind: taskKind, id: taskTarget, name: taskTitle))
                }
                let output: any Sendable
                if let traces {
                    output = try await traces.execute(
                        operation: "task.\(taskKind)",
                        origin: "task",
                        inputs: [
                            TraceAttribute("task_id", .string(taskID)),
                            TraceAttribute("attempt", .int(Int64(currentAttempt))),
                        ],
                        targets: initialTargets,
                        executeAttempt
                    )
                } else {
                    output = try await executeAttempt()
                }
                guard !Task.isCancelled, self.attempt == currentAttempt, self.state == .running else { return }
                activeConsole.close()
                latestValue = output
                progress = 1
                endedAt = Date()
                state = .succeeded
                onStateChange?(self)
                resumeWaiters(with: .succeeded)
            } catch {
                guard self.attempt == currentAttempt, self.state == .running else { return }
                if Task.isCancelled || OperationError.isCancellation(error) {
                    activeConsole.appendStep(String(localized: "Canceled"))
                    activeConsole.close()
                    latestError = CancellationError()
                    endedAt = Date()
                    state = .canceled
                    onStateChange?(self)
                    resumeWaiters(with: .canceled)
                    return
                }
                let classified = OperationError.classify(error)
                activeConsole.appendError(error)
                activeConsole.close()
                latestError = error
                endedAt = Date()
                state = .failed(code: classified.errorCode, message: classified.message)
                onStateChange?(self)
                resumeWaiters(with: state)
            }
        }
    }

    func retry() throws {
        guard isRetryable else {
            throw OperationError(
                .invalidState,
                state.allowsRetry
                    ? "task \(id) cannot be retried"
                    : "only failed or canceled tasks can be retried; task \(id) is \(state.statusName)"
            )
        }
        start()
    }

    func cancel() {
        switch state {
        case .canceled, .succeeded:
            return
        case .running, .failed:
            break
        }
        let previousRunner = runner
        runner = nil
        previousRunner?.cancel()
        console.close()
        latestError = CancellationError()
        endedAt = Date()
        state = .canceled
        onCancel?(previousRunner)
        onStateChange?(self)
        resumeWaiters(with: .canceled)
    }

    func completion() async -> State {
        if state.isTerminal {
            return state
        }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if state.isTerminal {
                    continuation.resume(returning: state)
                } else {
                    waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                if let continuation = self.waiters.removeValue(forKey: waiterID) {
                    continuation.resume(returning: self.state)
                }
            }
        }
    }

    fileprivate func typedResult<Value: Sendable>(as _: Value.Type) async throws -> Value {
        let finalState = await completion()
        try Task.checkCancellation()
        switch finalState {
        case .succeeded:
            guard let value = latestValue as? Value else {
                throw OperationError(.internalError, "task \(id) produced unexpected result type")
            }
            return value
        case let .failed(code, message):
            if let latestError {
                throw latestError
            }
            throw OperationError(code: code, message)
        case .canceled:
            throw CancellationError()
        case .running:
            throw CancellationError()
        }
    }

    func wait() async throws -> OperationTaskSnapshot {
        _ = await completion()
        try Task.checkCancellation()
        return snapshot()
    }

    func plainLogs() async -> String {
        let chunks = console.chunks
        return await Task.detached {
            ConsoleText.plain(chunks)
        }.value
    }

    func snapshot(logs: String? = nil) -> OperationTaskSnapshot {
        let errorCode: String?
        let errorMessage: String?
        if case let .failed(code, message) = state {
            errorCode = code
            errorMessage = message
        } else {
            errorCode = nil
            errorMessage = nil
        }
        return OperationTaskSnapshot(
            id: id,
            kind: kind,
            title: title,
            target: target,
            status: state.statusName,
            isRetryable: isRetryable,
            attempt: attempt,
            progress: progress,
            step: step,
            createdAt: createdAt,
            startedAt: startedAt,
            endedAt: endedAt,
            traceID: traceID,
            errorCode: errorCode,
            errorMessage: errorMessage,
            logs: logs
        )
    }

    private func resumeWaiters(with finalState: State) {
        let activeWaiters = waiters
        waiters.removeAll()
        for waiter in activeWaiters.values {
            waiter.resume(returning: finalState)
        }
    }
}

nonisolated struct OperationTaskHandle<Value: Sendable>: Sendable {
    let task: OperationTask

    var id: String {
        task.id
    }

    func value() async throws -> Value {
        try await task.typedResult(as: Value.self)
    }

    func cancel() async {
        await task.cancel()
    }

    func retry() async throws {
        try await task.retry()
    }

    @MainActor
    func attach(
        to invocation: HostCommands.Invocation,
        in session: TerminalSession? = nil,
        cancelsTaskOnInterrupt: Bool = true
    ) async throws -> Value {
        let console = task.console
        let task = task
        do {
            _ = try await invocation.show(console, in: session) {
                await withTaskCancellationHandler {
                    await task.completion()
                } onCancel: {
                    if cancelsTaskOnInterrupt {
                        Task { @MainActor in
                            task.cancel()
                        }
                    }
                }
            }
        } catch {
            if cancelsTaskOnInterrupt {
                task.cancel()
            }
            throw error
        }
        return try await task.typedResult(as: Value.self)
    }
}

@Perceptible
final class OperationTaskRegistry {
    private(set) var tasks: [OperationTask] = []
    @PerceptionIgnored private let completedRetentionLimit: Int

    init(completedRetentionLimit: Int = 64) {
        self.completedRetentionLimit = max(8, completedRetentionLimit)
    }

    var activeTasks: [OperationTask] {
        tasks.filter { $0.state == .running }
    }

    @discardableResult
    func launch<Value: Sendable>(
        id: String = UUID().uuidString.lowercased(),
        kind: String,
        title: String,
        target: String? = nil,
        isRetryable: Bool = true,
        traces: TraceStore? = nil,
        onStateChange: (@MainActor (OperationTask) -> Void)? = nil,
        onCancel: (@MainActor (Task<Void, Never>?) -> Void)? = nil,
        operation: @escaping @MainActor @Sendable (OperationTaskContext) async throws -> Value
    ) -> OperationTaskHandle<Value> {
        let entry = OperationTask(
            id: id,
            kind: kind,
            title: title,
            target: target,
            isRetryable: isRetryable,
            traces: traces,
            onStateChange: { [weak self] updated in
                onStateChange?(updated)
                if updated.state.isTerminal {
                    self?.pruneCompletedIfNeeded()
                }
            },
            onCancel: onCancel,
            body: { context in
                try await operation(context)
            }
        )
        tasks.removeAll { $0.id == entry.id }
        tasks.append(entry)
        entry.start()
        pruneCompletedIfNeeded()
        return OperationTaskHandle(task: entry)
    }

    func resolve(_ reference: String) throws -> OperationTask {
        if reference == "last" || reference == "latest" {
            guard let latest = tasks.last else {
                throw OperationError(.notFound, "no tasks")
            }
            return latest
        }
        let lowered = reference.lowercased()
        if let exact = tasks.first(where: { $0.id.lowercased() == lowered }) {
            return exact
        }
        let matches = tasks.filter { $0.id.lowercased().hasPrefix(lowered) }
        guard let first = matches.first else {
            throw OperationError(.notFound, "no task matching: \(reference)")
        }
        guard matches.count == 1 else {
            let ids = matches.map { String($0.id.prefix(8)) }.joined(separator: ", ")
            throw OperationError(.ambiguous, "task prefix \(reference) is ambiguous: \(ids)")
        }
        return first
    }

    func remove(_ id: String) {
        tasks.removeAll { $0.id == id }
    }

    private func pruneCompletedIfNeeded() {
        let completedCount = tasks.filter { $0.state.isTerminal }.count
        guard completedCount > completedRetentionLimit else { return }
        var overflow = completedCount - completedRetentionLimit
        tasks.removeAll { candidate in
            guard overflow > 0, candidate.state.isTerminal else { return false }
            overflow -= 1
            return true
        }
    }
}
