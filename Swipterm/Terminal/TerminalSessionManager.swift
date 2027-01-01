import Foundation
import Perception
#if os(iOS)
    import GhosttyTerminal
    import SwiftUI
#else
    private extension Array {
        mutating func move(fromOffsets source: IndexSet, toOffset destination: Int) {
            let moving = source.map { self[$0] }
            let insertion = destination - source.count(in: 0 ..< destination)
            remove(atOffsets: source)
            insert(contentsOf: moving, at: insertion)
        }

        mutating func remove(atOffsets offsets: IndexSet) {
            for index in offsets.reversed() {
                remove(at: index)
            }
        }
    }
#endif

nonisolated enum TerminalSessionSelector: Hashable, Sendable, CustomStringConvertible {
    case active
    case id(UUID)
    case number(Int)

    init?(parsing rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let id = UUID(uuidString: trimmed) {
            self = .id(id)
        } else if let number = Int(trimmed), number > 0 {
            self = .number(number)
        } else {
            return nil
        }
    }

    var description: String {
        switch self {
        case .active:
            "active"
        case let .id(id):
            id.uuidString
        case let .number(number):
            String(number)
        }
    }
}

nonisolated enum TerminalShortcutSelector: Hashable, Sendable, CustomStringConvertible {
    case id(UUID)
    case name(String)

    init?(parsing rawValue: String) {
        let trimmed = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let id = UUID(uuidString: trimmed) {
            self = .id(id)
        } else {
            self = .name(trimmed)
        }
    }

    var description: String {
        switch self {
        case let .id(id):
            id.uuidString
        case let .name(name):
            name
        }
    }
}

nonisolated enum TerminalSessionError: OperationFailure, Equatable {
    case noActiveSession
    case sessionNotFound(TerminalSessionSelector)
    case invalidSessionSelector(String)
    case invalidSessionIndex(Int)
    case sessionAlreadyRunning(UUID)
    case sessionNotRunning(UUID)
    case shortcutNotFound(TerminalShortcutSelector)
    case invalidShortcutSelector(String)
    case invalidShortcutName
    case invalidShortcutIndex(Int)

    var code: String {
        switch self {
        case .noActiveSession:
            "no_active_session"
        case .sessionNotFound:
            "session_not_found"
        case .invalidSessionSelector:
            "invalid_session_selector"
        case .invalidSessionIndex:
            "invalid_session_index"
        case .sessionAlreadyRunning:
            "session_already_running"
        case .sessionNotRunning:
            "session_not_running"
        case .shortcutNotFound:
            "shortcut_not_found"
        case .invalidShortcutSelector:
            "invalid_shortcut_selector"
        case .invalidShortcutName:
            "invalid_shortcut_name"
        case .invalidShortcutIndex:
            "invalid_shortcut_index"
        }
    }

    var errorCode: String {
        code
    }

    var exitStatus: Int32 {
        switch self {
        case .invalidSessionSelector, .invalidSessionIndex,
             .invalidShortcutSelector, .invalidShortcutName, .invalidShortcutIndex:
            2
        case .noActiveSession, .sessionNotFound,
             .sessionAlreadyRunning, .sessionNotRunning, .shortcutNotFound:
            1
        }
    }

    var errorDescription: String? {
        switch self {
        case .noActiveSession:
            "no active terminal tab"
        case let .sessionNotFound(.number(number)):
            "no tab with ID \(number)"
        case let .sessionNotFound(.id(id)):
            "no tab with ID \(id.uuidString)"
        case .sessionNotFound(.active):
            "no active terminal tab"
        case let .invalidSessionSelector(raw):
            "invalid tab ID: \(raw)"
        case let .invalidSessionIndex(index):
            "tab index out of range: \(index)"
        case let .sessionAlreadyRunning(id):
            "tab \(id.uuidString) is already running"
        case let .sessionNotRunning(id):
            "tab \(id.uuidString) is not running"
        case let .shortcutNotFound(selector):
            "no shortcut matching: \(selector)"
        case let .invalidShortcutSelector(raw):
            "invalid shortcut selector: \(raw)"
        case .invalidShortcutName:
            "shortcut name must not be empty"
        case let .invalidShortcutIndex(index):
            "shortcut index out of range: \(index)"
        }
    }
}

@Perceptible
final class TerminalSessionManager {
    private(set) var sessions: [TerminalSession] = [] {
        didSet { recomputeActiveSession() }
    }

    var activeSessionID: UUID? {
        didSet { recomputeActiveSession() }
    }

    private(set) var activeSession: TerminalSession?
    #if os(iOS)
        var pendingPasteConfirmation: TerminalClipboardConfirmationRequest?
        var isNotificationAccessDenied = false
        var configurationIssue: String?
    #endif
    #if DEBUG || SIDELOAD
        var pendingToolInstallation: ToolInstallationRequest?
    #endif

    unowned let services: AppServices
    @PerceptionIgnored private var isObservingSystemLifecycle = false

    init(services: AppServices) {
        self.services = services
        services.system.onWillShutdown = { [weak self] in
            self?.closeAll()
        }
        Task { [weak self] in
            self?.startObservingSystemLifecycle()
        }
    }

    private var shouldMaintainInitialSession: Bool {
        switch services.system.state {
        case .booting, .running, .shuttingDown, .failed:
            true
        case .checking, .setup, .halted:
            false
        }
    }

    private func startObservingSystemLifecycle() {
        guard !isObservingSystemLifecycle else { return }
        isObservingSystemLifecycle = true
        observeSystemLifecycle()
    }

    private func observeSystemLifecycle() {
        var shouldEnsure = false
        withPerceptionTracking {
            let isEmpty = sessions.isEmpty
            let maintainsInitial = shouldMaintainInitialSession
            shouldEnsure = isEmpty && maintainsInitial
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.observeSystemLifecycle()
            }
        }
        if shouldEnsure {
            ensureInitialSession()
        }
    }

    func ensureInitialSession() {
        if sessions.isEmpty, shouldMaintainInitialSession {
            createSession()
        }
    }

    @discardableResult
    func addSession(shortcut: TerminalShortcut? = nil, initialInput: String? = nil) -> TerminalSession {
        createSession(shortcut: shortcut, initialInput: initialInput)
    }

    @discardableResult
    func createSession(
        shortcut: TerminalShortcut? = nil,
        title: String? = nil,
        workingDirectory: String? = nil,
        command: String? = nil,
        initialInput: String? = nil,
        activate: Bool = true
    ) -> TerminalSession {
        Trace.spanSync("terminal.session.create", layer: "session_manager", inputs: [
            TraceAttribute("activate", .bool(activate)),
        ]) {
            let numbers = Set(sessions.map(\.number))
            let number = (1...).first { !numbers.contains($0) }!
            let session = TerminalSession(
                number: number,
                shortcut: shortcut,
                title: title,
                workingDirectory: workingDirectory,
                command: command,
                initialInput: initialInput,
                manager: self
            )
            let id = session.id
            Trace.target("tab", id: id.uuidString.lowercased(), name: "#\(number)")
            if let shortcut {
                Trace.target("shortcut", id: shortcut.id.uuidString.lowercased(), name: shortcut.name)
            }
            session.onCleanExit = { [weak self, weak session] in
                session?.scheduleCleanExitClose { [weak self] in
                    self?.closeSession(id: id)
                }
            }
            sessions.append(session)
            let shouldActivate = activate || activeSessionID == nil
            Trace.decision("activate_tab", outcome: shouldActivate ? "activated" : "kept_current")
            if shouldActivate {
                activeSessionID = id
            }
            session.beginStart()
            return session
        }
    }

    @discardableResult
    func createSession(
        shortcut selector: TerminalShortcutSelector,
        initialInput: String? = nil,
        activate: Bool = true
    ) throws -> TerminalSession {
        let resolved = try resolveShortcut(selector)
        return createSession(shortcut: resolved, initialInput: initialInput, activate: activate)
    }

    func session(id: UUID) -> TerminalSession? {
        sessions.first { $0.id == id }
    }

    func session(number: Int) -> TerminalSession? {
        sessions.first { $0.number == number }
    }

    func session(_ selector: TerminalSessionSelector) -> TerminalSession? {
        switch selector {
        case .active:
            activeSession
        case let .id(id):
            session(id: id)
        case let .number(number):
            session(number: number)
        }
    }

    func session(matching rawSelector: String) -> TerminalSession? {
        guard let selector = TerminalSessionSelector(parsing: rawSelector) else { return nil }
        return session(selector)
    }

    func resolveSession(_ selector: TerminalSessionSelector = .active) throws -> TerminalSession {
        if let resolved = session(selector) {
            Trace.target("tab", id: resolved.id.uuidString.lowercased(), name: "#\(resolved.number)")
            return resolved
        }
        if selector == .active {
            throw TerminalSessionError.noActiveSession
        }
        throw TerminalSessionError.sessionNotFound(selector)
    }

    func resolveSession(matching rawSelector: String?) throws -> TerminalSession {
        guard let rawSelector else {
            return try resolveSession(.active)
        }
        guard let selector = TerminalSessionSelector(parsing: rawSelector) else {
            throw TerminalSessionError.invalidSessionSelector(rawSelector)
        }
        return try resolveSession(selector)
    }

    func sessionSnapshots() -> [TerminalSession.Snapshot] {
        let activeID = activeSessionID
        return sessions.map { $0.snapshot(isActive: $0.id == activeID) }
    }

    @discardableResult
    func selectSession(_ selector: TerminalSessionSelector) throws -> TerminalSession {
        try Trace.spanSync("terminal.session.select", layer: "session_manager") {
            let target = try resolveSession(selector)
            activeSessionID = target.id
            return target
        }
    }

    func selectSession(id: UUID) {
        guard let target = session(id: id) else { return }
        Trace.target("tab", id: target.id.uuidString.lowercased(), name: "#\(target.number)")
        activeSessionID = target.id
    }

    func selectSession(at index: Int) {
        guard sessions.indices.contains(index) else { return }
        let target = sessions[index]
        Trace.target("tab", id: target.id.uuidString.lowercased(), name: "#\(target.number)")
        activeSessionID = target.id
    }

    func selectAdjacentSession(offset: Int) {
        guard sessions.count > 1,
              let currentIndex = sessions.firstIndex(where: { $0.id == activeSessionID })
        else { return }
        let nextIndex = ((currentIndex + offset) % sessions.count + sessions.count) % sessions.count
        let target = sessions[nextIndex]
        Trace.target("tab", id: target.id.uuidString.lowercased(), name: "#\(target.number)")
        activeSessionID = target.id
    }

    func moveSessions(_ ids: [UUID], before nextID: UUID?) {
        Trace.spanSync("terminal.session.move_before", layer: "session_manager") {
            let moving = Set(ids)
            let offsets = IndexSet(sessions.indices.filter { moving.contains(sessions[$0].id) })
            guard !offsets.isEmpty else { return }
            let destination: Int
            if let nextID {
                guard let index = sessions.firstIndex(where: { $0.id == nextID }) else { return }
                destination = index
            } else {
                destination = sessions.endIndex
            }
            sessions.move(fromOffsets: offsets, toOffset: destination)
        }
    }

    @discardableResult
    func moveSessions(_ ids: Set<UUID>, onto targetID: UUID) -> Bool {
        Trace.spanSync("terminal.session.move_onto", layer: "session_manager") {
            let order = sessions.map(\.id)
            guard let source = order.firstIndex(where: ids.contains),
                  let target = order.firstIndex(of: targetID)
            else { return false }
            if !ids.contains(targetID) {
                let insertion = source < target ? target + 1 : target
                moveSessions(order.filter(ids.contains), before: order[insertion...].first { !ids.contains($0) })
            }
            return true
        }
    }

    func moveSession(_ selector: TerminalSessionSelector, to index: Int) throws {
        try Trace.spanSync("terminal.session.move_index", layer: "session_manager", inputs: [
            TraceAttribute("index", .int(Int64(index))),
        ]) {
            let target = try resolveSession(selector)
            guard (0 ..< sessions.count).contains(index) else {
                throw TerminalSessionError.invalidSessionIndex(index)
            }
            guard let currentIndex = sessions.firstIndex(where: { $0.id == target.id }),
                  currentIndex != index
            else { return }
            let destination = index > currentIndex ? index + 1 : index
            sessions.move(fromOffsets: IndexSet(integer: currentIndex), toOffset: destination)
        }
    }

    func moveSession(_ selector: TerminalSessionSelector, before nextSelector: TerminalSessionSelector?) throws {
        try Trace.spanSync("terminal.session.move", layer: "session_manager") {
            let moving = try resolveSession(selector)
            let nextID = try nextSelector.map { try resolveSession($0).id }
            if nextID != moving.id {
                moveSessions([moving.id], before: nextID)
            }
        }
    }

    func moveSession(_ selector: TerminalSessionSelector, after previousSelector: TerminalSessionSelector) throws {
        try Trace.spanSync("terminal.session.move_after", layer: "session_manager") {
            let moving = try resolveSession(selector)
            let anchor = try resolveSession(previousSelector)
            guard moving.id != anchor.id,
                  let anchorIndex = sessions.firstIndex(where: { $0.id == anchor.id })
            else { return }
            let nextID = sessions[(anchorIndex + 1)...].first { $0.id != moving.id }?.id
            moveSessions([moving.id], before: nextID)
        }
    }

    func reorderSessions(_ order: [TerminalSessionSelector]) throws {
        try Trace.spanSync("terminal.session.reorder", layer: "session_manager") {
            var resolved: [TerminalSession] = []
            var seen: Set<UUID> = []
            for selector in order {
                let session = try resolveSession(selector)
                if seen.insert(session.id).inserted {
                    resolved.append(session)
                }
            }
            for session in sessions where !seen.contains(session.id) {
                resolved.append(session)
            }
            sessions = resolved
        }
    }

    func canCloseSession(_ session: TerminalSession) -> Bool {
        session.shortcut != nil || sessions.count > 1
    }

    func closeSession(id: UUID) {
        Trace.spanSync("terminal.session.close", layer: "session_manager") {
            guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
            let removed = sessions.remove(at: index)
            Trace.target("tab", id: removed.id.uuidString.lowercased(), name: "#\(removed.number)")
            removed.close()
            if sessions.isEmpty {
                if shouldMaintainInitialSession {
                    Trace.decision("replacement_initial_session", outcome: "created")
                    createSession()
                } else {
                    Trace.decision("replacement_initial_session", outcome: "none")
                    activeSessionID = nil
                }
            } else if activeSessionID == id {
                activeSessionID = sessions[min(index, sessions.count - 1)].id
            }
        }
    }

    @discardableResult
    func closeSession(_ selector: TerminalSessionSelector = .active) throws -> TerminalSession.Identifier {
        let target = try resolveSession(selector)
        let identifier = target.identifier
        closeSession(id: target.id)
        return identifier
    }

    func closeAllSessions(preservingInitialIfNeeded: Bool) -> [TerminalSession.Identifier] {
        Trace.spanSync("terminal.session.close_all", layer: "session_manager", inputs: [
            TraceAttribute("preserve_initial", .bool(preservingInitialIfNeeded)),
        ]) {
            let identifiers = sessions.map(\.identifier)
            closeAll()
            if preservingInitialIfNeeded, shouldMaintainInitialSession {
                Trace.decision("replacement_initial_session", outcome: "created")
                createSession()
            }
            return identifiers
        }
    }

    func closeAll() {
        #if DEBUG || SIDELOAD
            pendingToolInstallation = nil
        #endif
        #if os(iOS)
            pendingPasteConfirmation?.respond(allow: false)
            pendingPasteConfirmation = nil
        #endif
        for session in sessions {
            session.close()
        }
        sessions.removeAll()
        activeSessionID = nil
    }

    @discardableResult
    func retrySession(_ selector: TerminalSessionSelector = .active) throws -> TerminalSession {
        try Trace.spanSync("terminal.session.retry", layer: "session_manager") {
            let target = try resolveSession(selector)
            try target.retry()
            return target
        }
    }

    func readText(
        from selector: TerminalSessionSelector = .active,
        scope: TerminalSession.TextScope = .screen
    ) throws -> String {
        try Trace.spanSync("terminal.session.read", layer: "session_manager") {
            try resolveSession(selector).readText(scope: scope)
        }
    }

    func write(_ data: Data, to selector: TerminalSessionSelector = .active) throws {
        try Trace.spanSync("terminal.session.write", layer: "session_manager", inputs: [
            TraceAttribute("bytes", .int(Int64(data.count))),
        ]) {
            try resolveSession(selector).write(data)
        }
    }

    func write(_ text: String, to selector: TerminalSessionSelector = .active) throws {
        try write(Data(text.utf8), to: selector)
    }

    @discardableResult
    func find(
        _ query: String,
        in selector: TerminalSessionSelector = .active
    ) async throws -> TerminalSearch.Snapshot {
        try await Trace.span("terminal.session.find", layer: "session_manager", inputs: [
            TraceAttribute("query", .string(query)),
        ]) {
            let target = try resolveSession(selector)
            return await target.find(query)
        }
    }

    @discardableResult
    func navigateFind(
        _ direction: TerminalSearch.Direction,
        in selector: TerminalSessionSelector = .active
    ) async throws -> TerminalSearch.Snapshot {
        try await Trace.span("terminal.session.find_navigate", layer: "session_manager", inputs: [
            TraceAttribute("direction", .string(direction.rawValue)),
        ]) {
            let target = try resolveSession(selector)
            return await target.navigateFind(direction)
        }
    }

    @discardableResult
    func findNext(in selector: TerminalSessionSelector = .active) async throws -> TerminalSearch.Snapshot {
        try await navigateFind(.older, in: selector)
    }

    @discardableResult
    func findPrevious(in selector: TerminalSessionSelector = .active) async throws -> TerminalSearch.Snapshot {
        try await navigateFind(.newer, in: selector)
    }

    func clearFind(in selector: TerminalSessionSelector = .active) throws {
        try Trace.spanSync("terminal.session.find_clear", layer: "session_manager") {
            try resolveSession(selector).clearFind()
        }
    }

    var shortcuts: [TerminalShortcut] {
        services.settings.shortcuts
    }

    func shortcut(_ selector: TerminalShortcutSelector) -> TerminalShortcut? {
        switch selector {
        case let .id(id):
            services.settings.shortcuts.first { $0.id == id }
        case let .name(name):
            services.settings.shortcuts.first { $0.name == name }
                ?? services.settings.shortcuts.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        }
    }

    func resolveShortcut(_ selector: TerminalShortcutSelector) throws -> TerminalShortcut {
        guard let found = shortcut(selector) else {
            throw TerminalSessionError.shortcutNotFound(selector)
        }
        Trace.target("shortcut", id: found.id.uuidString.lowercased(), name: found.name)
        return found
    }

    func resolveShortcut(matching rawSelector: String) throws -> TerminalShortcut {
        guard let selector = TerminalShortcutSelector(parsing: rawSelector) else {
            throw TerminalSessionError.invalidShortcutSelector(rawSelector)
        }
        return try resolveShortcut(selector)
    }

    func suggestedShortcuts(excludingConfigured: Bool = true) async throws -> [TerminalShortcut] {
        try await Trace.span("terminal.shortcut.suggest", layer: "session_manager", inputs: [
            TraceAttribute("excluding_configured", .bool(excludingConfigured)),
        ]) {
            guard let container = services.containers.activeContainer else {
                throw ContainerError.noMachine
            }
            Trace.target("container", id: container.id, name: container.metadata.name)
            let all = try await TerminalShortcut.suggestions(
                fileSystem: services.system.guestFileSystem,
                user: container.metadata.defaultUser
            )
            guard excludingConfigured else { return all }
            let configuredCommands = Set(services.settings.shortcuts.map(\.command))
            return all.filter { !configuredCommands.contains($0.command) }
        }
    }

    @discardableResult
    func addShortcut(_ shortcut: TerminalShortcut) throws -> TerminalShortcut {
        try Trace.spanSync("terminal.shortcut.add", layer: "session_manager") {
            let trimmedName = shortcut.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw TerminalSessionError.invalidShortcutName
            }
            var added = shortcut
            added.name = trimmedName
            if services.settings.shortcuts.contains(where: { $0.id == added.id }) {
                added.id = UUID()
            }
            Trace.target("shortcut", id: added.id.uuidString.lowercased(), name: added.name)
            services.settings.shortcuts.append(added)
            return added
        }
    }

    @discardableResult
    func addShortcut(
        name: String,
        directory: String = "",
        command: String = "",
        icon: String? = nil
    ) throws -> TerminalShortcut {
        try addShortcut(TerminalShortcut(name: name, directory: directory, command: command, icon: icon))
    }

    @discardableResult
    func updateShortcut(_ shortcut: TerminalShortcut) throws -> TerminalShortcut {
        try Trace.spanSync("terminal.shortcut.update", layer: "session_manager") {
            let trimmedName = shortcut.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty else {
                throw TerminalSessionError.invalidShortcutName
            }
            guard let index = services.settings.shortcuts.firstIndex(where: { $0.id == shortcut.id }) else {
                throw TerminalSessionError.shortcutNotFound(.id(shortcut.id))
            }
            var updated = shortcut
            updated.name = trimmedName
            Trace.target("shortcut", id: updated.id.uuidString.lowercased(), name: updated.name)
            services.settings.shortcuts[index] = updated
            return updated
        }
    }

    @discardableResult
    func updateShortcut(
        _ selector: TerminalShortcutSelector,
        name: String? = nil,
        directory: String? = nil,
        command: String? = nil,
        icon: String?? = nil
    ) throws -> TerminalShortcut {
        var existing = try resolveShortcut(selector)
        if let name {
            existing.name = name
        }
        if let directory {
            existing.directory = directory
        }
        if let command {
            existing.command = command
        }
        if let icon {
            existing.icon = icon
        }
        return try updateShortcut(existing)
    }

    @discardableResult
    func deleteShortcut(_ selector: TerminalShortcutSelector) throws -> TerminalShortcut {
        try Trace.spanSync("terminal.shortcut.delete", layer: "session_manager") {
            let target = try resolveShortcut(selector)
            guard let index = services.settings.shortcuts.firstIndex(where: { $0.id == target.id }) else {
                throw TerminalSessionError.shortcutNotFound(selector)
            }
            return services.settings.shortcuts.remove(at: index)
        }
    }

    func deleteShortcuts(atOffsets offsets: IndexSet) {
        Trace.spanSync("terminal.shortcut.delete_offsets", layer: "session_manager") {
            services.settings.shortcuts.remove(atOffsets: offsets)
        }
    }

    func moveShortcut(_ selector: TerminalShortcutSelector, to index: Int) throws {
        try Trace.spanSync("terminal.shortcut.move_index", layer: "session_manager", inputs: [
            TraceAttribute("index", .int(Int64(index))),
        ]) {
            let target = try resolveShortcut(selector)
            let list = services.settings.shortcuts
            guard (0 ..< list.count).contains(index) else {
                throw TerminalSessionError.invalidShortcutIndex(index)
            }
            guard let currentIndex = list.firstIndex(where: { $0.id == target.id }),
                  currentIndex != index
            else { return }
            let destination = index > currentIndex ? index + 1 : index
            services.settings.shortcuts.move(fromOffsets: IndexSet(integer: currentIndex), toOffset: destination)
        }
    }

    func reorderShortcuts(_ order: [TerminalShortcutSelector]) throws {
        try Trace.spanSync("terminal.shortcut.reorder", layer: "session_manager") {
            var resolved: [TerminalShortcut] = []
            var seen: Set<UUID> = []
            for selector in order {
                let item = try resolveShortcut(selector)
                if seen.insert(item.id).inserted {
                    resolved.append(item)
                }
            }
            for item in services.settings.shortcuts where !seen.contains(item.id) {
                resolved.append(item)
            }
            services.settings.shortcuts = resolved
        }
    }

    private func recomputeActiveSession() {
        activeSession = sessions.first { $0.id == activeSessionID }
    }
}
