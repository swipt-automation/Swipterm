import Foundation
import GhosttyTerminal
import Perception

@Perceptible
final class TerminalSearch {
    nonisolated enum Direction: String, Codable, Hashable, Sendable {
        case older
        case newer

        fileprivate var bindingAction: String {
            switch self {
            case .older: "navigate_search:next"
            case .newer: "navigate_search:previous"
            }
        }
    }

    nonisolated struct Snapshot: Codable, Equatable, Sendable {
        let isPresented: Bool
        let query: String
        let total: Int
        let selected: Int?
    }

    private(set) var isPresented = false
    private(set) var query = ""
    private(set) var total: Int?
    private(set) var selected: Int?
    private(set) var showsNoResults = false
    private(set) var focusRequest = 0

    var isEditing = false {
        didSet {
            guard oldValue, !isEditing else { return }
            FindHistory.shared.fence()
        }
    }

    var hasMatches: Bool {
        (total ?? 0) > 0
    }

    var snapshot: Snapshot {
        Snapshot(
            isPresented: isPresented,
            query: query,
            total: total ?? 0,
            selected: selected
        )
    }

    private static let noResultsDelay: TimeInterval = 0.4
    private static let maximumQueryLength = 512
    private static let surfaceSettleAttempts = 50
    private static let surfaceSettlePollInterval: TimeInterval = 0.01

    @PerceptionIgnored private let terminal: TerminalViewState
    @PerceptionIgnored private let prepareSurface: () -> Void
    @PerceptionIgnored private let headlessMatchCount: (String) -> Int
    @PerceptionIgnored private var pacer = FindQueryPacer()
    @PerceptionIgnored private var needle = ""
    @PerceptionIgnored private var delayGeneration = 0
    @PerceptionIgnored private var searchGeneration = 0
    @PerceptionIgnored private var noResultsGeneration = 0

    @PerceptionIgnored private var pendingSelection: Direction?
    @PerceptionIgnored private var wantsFieldFocus = false

    @PerceptionIgnored private var reportedTotal: Int??
    @PerceptionIgnored private var reportedSelected: Int??
    @PerceptionIgnored private var isFlushScheduled = false

    init(
        terminal: TerminalViewState,
        prepareSurface: @escaping () -> Void = {},
        headlessMatchCount: @escaping (String) -> Int = { _ in 0 }
    ) {
        self.terminal = terminal
        self.prepareSurface = prepareSurface
        self.headlessMatchCount = headlessMatchCount
        terminal.onSearch = { [weak self] event in
            self?.surfaceDidReport(event)
        }
    }

    func present(needle: String? = nil, focusField: Bool = true) {
        if !isPresented {
            isPresented = true
        }
        if let needle = needle.map(Self.normalized), !needle.isEmpty {
            query = needle
            submit(selecting: .older)
        } else if query.isEmpty, let recent = FindHistory.shared.queries.first {
            query = recent
            submit(selecting: nil)
        } else if self.needle != query {
            submit(selecting: nil)
        }
        if focusField {
            requestFieldFocus()
        }
    }

    func takeFieldFocusRequest() -> Bool {
        defer { wantsFieldFocus = false }
        return wantsFieldFocus
    }

    private func requestFieldFocus() {
        wantsFieldFocus = true
        focusRequest += 1
    }

    func dismiss() {
        searchGeneration += 1
        guard isPresented else { return }
        isPresented = false
        isEditing = false
        wantsFieldFocus = false
        delayGeneration += 1
        pacer.reset()
        needle = ""
        clearResults()
        _ = terminal.performBindingAction("end_search")
    }

    func clear() {
        dismiss()
        if !query.isEmpty {
            query = ""
        }
        needle = ""
        clearResults()
    }

    func edit(_ text: String) {
        let text = Self.normalized(text)
        guard text != query else { return }
        query = text
        switch pacer.edited(text, at: ProcessInfo.processInfo.systemUptime) {
        case .search:
            submit(selecting: .older)
        case .wait:
            scheduleDelayedSearch()
        case .idle:
            break
        }
    }

    func search(for text: String, focusField: Bool = true) {
        if !isPresented {
            isPresented = true
        }
        query = Self.normalized(text)
        submit(selecting: .older)
        if focusField {
            requestFieldFocus()
        }
    }

    func navigate(_ direction: Direction) {
        navigate(direction, focusFieldWhenPresenting: true)
    }

    @discardableResult
    func find(_ text: String) async -> Snapshot {
        let normalized = Self.normalized(text)
        guard !normalized.isEmpty else {
            clear()
            return snapshot
        }
        if !isPresented {
            isPresented = true
        }
        query = normalized
        submit(selecting: .older)
        return await waitForSettledResult(
            generation: searchGeneration,
            expectingSelectionChangeFrom: nil
        )
    }

    @discardableResult
    func navigateAsync(_ direction: Direction) async -> Snapshot {
        if !isPresented {
            present(focusField: false)
        }
        guard isPresented, !query.isEmpty else { return snapshot }
        if needle.isEmpty || !Self.isSameNeedle(needle, query) {
            submit(selecting: direction)
            return await waitForSettledResult(
                generation: searchGeneration,
                expectingSelectionChangeFrom: nil
            )
        }
        if terminal.surface == nil {
            navigate(direction, focusFieldWhenPresenting: false)
            return snapshot
        }
        if total == 0 {
            return snapshot
        }
        let previousSelected = selected
        let expectChange = (total ?? 0) > 1 ? previousSelected : nil
        searchGeneration += 1
        let generation = searchGeneration
        navigate(direction, focusFieldWhenPresenting: false)
        return await waitForSettledResult(
            generation: generation,
            expectingSelectionChangeFrom: expectChange
        )
    }

    func surfaceDidAttach() {
        guard isPresented, !needle.isEmpty else { return }
        if selected == nil {
            pendingSelection = .older
        }
        _ = terminal.performBindingAction("search:\(needle)")
    }

    private func navigate(_ direction: Direction, focusFieldWhenPresenting: Bool) {
        guard isPresented else {
            present(focusField: focusFieldWhenPresenting)
            if isPresented, !needle.isEmpty {
                if terminal.surface == nil {
                    applyHeadlessNavigation(direction)
                } else {
                    pendingSelection = direction
                }
            }
            return
        }
        guard !needle.isEmpty, Self.isSameNeedle(needle, query) else {
            submit(selecting: direction)
            return
        }
        needle = query
        guard terminal.surface != nil else {
            applyHeadlessNavigation(direction)
            return
        }
        if hasMatches {
            pendingSelection = nil
            _ = terminal.performBindingAction(direction.bindingAction)
        } else if total == nil {
            pendingSelection = direction
        }
    }

    private func scheduleDelayedSearch() {
        delayGeneration += 1
        let generation = delayGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + FindQueryPacer.delay) { [weak self] in
            guard let self, generation == delayGeneration, isPresented else { return }
            if pacer.delayElapsed(query) == .search {
                submit(selecting: .older)
            }
        }
    }

    private func submit(selecting direction: Direction?) {
        delayGeneration += 1
        searchGeneration += 1
        pacer.searched(query)
        needle = query
        FindHistory.shared.add(needle)
        clearResults()
        guard !needle.isEmpty else {
            _ = terminal.performBindingAction("search:")
            return
        }
        prepareSurface()
        pendingSelection = direction
        if terminal.performBindingAction("search:\(needle)") {
            Trace.decision("search_backend", outcome: "ghostty_surface")
        } else {
            Trace.decision("search_backend", outcome: "headless_buffer")
            applyHeadlessResults(selecting: direction)
        }
    }

    private func applyHeadlessResults(selecting direction: Direction?) {
        let count = headlessMatchCount(needle)
        pendingSelection = nil
        total = count
        if let direction, count > 0 {
            selected = direction == .newer ? count - 1 : 0
        } else {
            selected = nil
        }
        showsNoResults = count == 0
    }

    private func applyHeadlessNavigation(_ direction: Direction) {
        let count = headlessMatchCount(needle)
        pendingSelection = nil
        total = count
        showsNoResults = count == 0
        guard count > 0 else {
            selected = nil
            return
        }
        switch direction {
        case .older:
            selected = selected.map { ($0 + 1) % count } ?? 0
        case .newer:
            selected = selected.map { ($0 - 1 + count) % count } ?? (count - 1)
        }
    }

    private func waitForSettledResult(
        generation: Int,
        expectingSelectionChangeFrom previousSelected: Int?
    ) async -> Snapshot {
        for _ in 0 ..< Self.surfaceSettleAttempts {
            if searchGeneration != generation || !isPresented || terminal.surface == nil {
                break
            }
            if isFlushScheduled {
                flushReports()
            }
            if let total {
                if total == 0 {
                    return snapshot
                }
                if let selected, previousSelected == nil || selected != previousSelected {
                    return snapshot
                }
            }
            terminal.controller.tick()
            if isFlushScheduled {
                flushReports()
            }
            try? await Task.sleep(seconds: Self.surfaceSettlePollInterval)
        }
        if searchGeneration == generation, isPresented, !needle.isEmpty, total == nil {
            applyHeadlessResults(selecting: .older)
        }
        return snapshot
    }

    private func clearResults() {
        noResultsGeneration += 1
        pendingSelection = nil
        reportedTotal = nil
        reportedSelected = nil
        if total != nil {
            total = nil
        }
        if selected != nil {
            selected = nil
        }
        if showsNoResults {
            showsNoResults = false
        }
    }

    private static func normalized(_ text: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let printable = line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        return String(String(printable).prefix(maximumQueryLength))
    }

    private static func isSameNeedle(_ lhs: String, _ rhs: String) -> Bool {
        lhs.utf8.elementsEqual(rhs.utf8) { asciiLowercased($0) == asciiLowercased($1) }
    }

    private static func asciiLowercased(_ byte: UInt8) -> UInt8 {
        (0x41 ... 0x5A).contains(byte) ? byte + 0x20 : byte
    }

    private func requestPendingSelection() {
        guard let direction = pendingSelection, hasMatches, selected == nil else { return }
        pendingSelection = nil
        _ = terminal.performBindingAction(direction.bindingAction)
    }

    private func surfaceDidReport(_ event: TerminalSearchEvent) {
        switch event {
        case let .started(needle):
            present(needle: needle)
        case .ended:
            dismiss()
        case let .total(total):
            reportedTotal = .some(total)
            scheduleFlush()
        case let .selected(selected):
            reportedSelected = .some(selected)
            scheduleFlush()
        }
    }

    private func scheduleFlush() {
        guard !isFlushScheduled else { return }
        isFlushScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.flushReports()
        }
    }

    private func flushReports() {
        isFlushScheduled = false
        let newTotal = reportedTotal
        let newSelected = reportedSelected
        reportedTotal = nil
        reportedSelected = nil
        guard isPresented, !needle.isEmpty else { return }
        if let newSelected {
            if newSelected != selected {
                selected = newSelected
            }
            if newSelected != nil {
                pendingSelection = nil
            }
        }
        if let newTotal {
            if newTotal != total {
                total = newTotal
            }
            updateNoResults()
        }
        requestPendingSelection()
    }

    private func updateNoResults() {
        noResultsGeneration += 1
        guard total == 0 else {
            if showsNoResults {
                showsNoResults = false
            }
            return
        }
        guard !showsNoResults else { return }
        let generation = noResultsGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.noResultsDelay) { [weak self] in
            guard let self, generation == noResultsGeneration, total == 0 else { return }
            showsNoResults = true
        }
    }
}

struct FindQueryPacer {
    enum Step: Equatable {
        case search
        case wait
        case idle
    }

    static let delay: TimeInterval = 0.5
    static let staleAfter: TimeInterval = 3

    private enum State {
        case empty
        case delaying
        case activeShort
        case activeMedium
        case activeLong
    }

    private enum Length {
        case short
        case medium
        case long
    }

    private var state = State.empty
    private var lastEdit: TimeInterval?

    mutating func edited(_ query: String, at time: TimeInterval) -> Step {
        let isStale = lastEdit.map { time - $0 > Self.staleAfter } ?? false
        lastEdit = time
        guard !query.isEmpty else {
            let hadSearch = state != .empty
            state = .empty
            return hadSearch ? .search : .idle
        }
        let length = Self.length(of: query)
        switch state {
        case .empty:
            return length == .short ? startDelay() : activate(length)
        case .delaying:
            return length == .short ? .idle : activate(length)
        case .activeShort, .activeMedium:
            if length == .short, isStale {
                return startDelay()
            }
            if state == .activeMedium, length == .short {
                return .search
            }
            return activate(length)
        case .activeLong:
            return length == .short ? startDelay() : activate(length)
        }
    }

    mutating func delayElapsed(_ query: String) -> Step {
        guard state == .delaying, !query.isEmpty else { return .idle }
        return activate(Self.length(of: query))
    }

    mutating func searched(_ query: String) {
        state = query.isEmpty ? .empty : Self.state(for: Self.length(of: query))
    }

    mutating func reset() {
        state = .empty
        lastEdit = nil
    }

    private static func length(of query: String) -> Length {
        switch query.count {
        case ...2: .short
        case 3 ... 4: .medium
        default: .long
        }
    }

    private static func state(for length: Length) -> State {
        switch length {
        case .short: .activeShort
        case .medium: .activeMedium
        case .long: .activeLong
        }
    }

    private mutating func startDelay() -> Step {
        state = .delaying
        return .wait
    }

    private mutating func activate(_ length: Length) -> Step {
        state = Self.state(for: length)
        return .search
    }
}

@Perceptible
final class FindHistory {
    static let shared = FindHistory()

    private static let capacity = 10
    private static let minimumLength = 3

    private(set) var queries: [String] = []
    @PerceptionIgnored private var canCoalesce = false

    private init() {}

    func add(_ query: String) {
        guard query.count >= Self.minimumLength else {
            canCoalesce = false
            return
        }
        var queries = self.queries
        if canCoalesce, let last = queries.first {
            if query.hasPrefix(last) {
                queries.removeFirst()
            } else if last.hasPrefix(query) {
                return
            }
        }
        queries.removeAll { $0 == query }
        queries.insert(query, at: 0)
        if queries.count > Self.capacity {
            queries.removeLast(queries.count - Self.capacity)
        }
        canCoalesce = true
        if queries != self.queries {
            self.queries = queries
        }
    }

    func fence() {
        canCoalesce = false
    }

    func removeAll() {
        canCoalesce = false
        if !queries.isEmpty {
            queries = []
        }
    }
}
