import Foundation
import Perception
import SwiptermKit
#if os(iOS)
    import Combine
    import GhosttyTerminal
    import GhosttyTheme
    import UserNotifications
#endif

nonisolated struct TerminalFailure: LocalizedError {
    let errorDescription: String?
}

@Perceptible
final class TerminalSession: Identifiable {
    private nonisolated static let outputDrainTimeout: TimeInterval = 1
    #if os(iOS)
        private nonisolated static let maxSurfaceReadRows = 1_000_000
    #endif

    nonisolated struct Identifier: Codable, Hashable, Sendable {
        let id: UUID
        let number: Int
    }

    nonisolated enum Status: String, Codable, Hashable, Sendable {
        case starting
        case running
        case exited
        case failed
    }

    nonisolated struct Snapshot: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let number: Int
        let title: String
        let cwd: String?
        let status: Status
        let exitCode: Int32?
        let signal: Int32?
        let failureMessage: String?
        let isActive: Bool
        let columns: UInt16
        let rows: UInt16
        let shortcutID: UUID?

        var workingDirectory: String? { cwd }
    }

    nonisolated enum TextScope: Hashable, Sendable {
        case screen
        case scrollback(lastLines: Int? = nil)
    }

    nonisolated enum Phase: Equatable, Sendable {
        case starting
        case running
        case finished(EndReason)
    }

    nonisolated enum EndReason: Equatable, Sendable {
        case exited(code: Int32)
        case signaled(Int32)
        case failed(String, id: UUID = UUID())
    }

    let id = UUID()
    let number: Int
    let shortcut: TerminalShortcut?
    let configuredTitle: String?
    let initialWorkingDirectory: String?
    let command: String?
    #if os(iOS)
        let state: TerminalViewState
        let extras: TerminalExtras
    #endif
    let search: TerminalSearch

    private(set) var phase: Phase = .starting
    private(set) var hasVisibleOutput = false
    private var headlessTitle = ""
    private var headlessWorkingDirectory: String?

    @PerceptionIgnored var onCleanExit: (() -> Void)?

    @PerceptionIgnored unowned let manager: TerminalSessionManager
    @PerceptionIgnored unowned let services: AppServices
    @PerceptionIgnored private var inMemorySession: InMemoryTerminalSession
    @PerceptionIgnored private let relay: TerminalRelay
    @PerceptionIgnored private let headless: HeadlessTerminalBuffer
    @PerceptionIgnored private let configuredInitialInput: Data?
    @PerceptionIgnored private var startedAt = ProcessInfo.processInfo.systemUptime
    @PerceptionIgnored private var initialInput: Data?
    @PerceptionIgnored private var startTask: Task<Void, any Error>?
    @PerceptionIgnored private var cleanExitCloseTask: Task<Void, Never>?
    @PerceptionIgnored private var isClosed = false
    #if os(iOS)
        @PerceptionIgnored private var hadAttachedSurface = false
        @PerceptionIgnored private var cancellables: Set<AnyCancellable> = []
    #endif

    init(
        number: Int,
        shortcut: TerminalShortcut? = nil,
        title: String? = nil,
        workingDirectory: String? = nil,
        command: String? = nil,
        initialInput: String? = nil,
        manager: TerminalSessionManager
    ) {
        self.number = number
        self.shortcut = shortcut
        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        configuredTitle = trimmedTitle.isEmpty ? nil : trimmedTitle
        let trimmedDirectory = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        initialWorkingDirectory = trimmedDirectory.isEmpty ? shortcut?.effectiveDirectory : trimmedDirectory
        let trimmedCommand = command?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.command = trimmedCommand.isEmpty ? shortcut?.effectiveCommand : trimmedCommand
        configuredInitialInput = initialInput.map { Data($0.utf8) }
        self.initialInput = configuredInitialInput
        self.manager = manager
        services = manager.services

        let relay = TerminalRelay()
        self.relay = relay
        let initialSize = relay.size
        let headless = HeadlessTerminalBuffer(
            columns: Int(initialSize.columns),
            rows: Int(initialSize.rows)
        )
        headless.onQueryReply = { [relay] data in
            relay.sendInput(data)
        }
        self.headless = headless

        let session = Self.makeInMemorySession(relay: relay, headless: headless)
        inMemorySession = session
        #if os(iOS)
            let configured = TerminalAppearance.makeState(session: session, settings: manager.services.settings)
            state = configured.state
            if let issue = configured.issue {
                manager.configurationIssue = issue
            }
            extras = TerminalExtras(state: state)
            headless.setRepliesEnabled(state.surface == nil)
            weak var weakSession: TerminalSession?
            search = TerminalSearch(
                terminal: state,
                prepareSurface: { weakSession?.drainPendingSurfaceOutput() },
                headlessMatchCount: { [headless] needle in headless.searchMatchCount(for: needle) }
            )
            weakSession = self
        #else
            search = TerminalSearch(matchCount: { [headless] query in headless.searchMatchCount(for: query) })
        #endif

        headless.onMetadataChange = { [weak self] newTitle, newDirectory in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if headlessTitle != newTitle {
                    headlessTitle = newTitle
                }
                if headlessWorkingDirectory != newDirectory {
                    headlessWorkingDirectory = newDirectory
                }
            }
        }
        #if os(iOS)
            extras.onDesktopNotification = { [weak self] title, body in
                self?.postSystemNotification(title: title, body: body)
            }
            extras.onOpenURL = { [weak self] urlString, _ in
                self?.openURL(urlString)
            }
            extras.onPasteConfirmation = { [weak self] request in
                self?.manager.pendingPasteConfirmation = request
            }
            extras.onAttachSurface = { [weak self] _ in
                self?.surfaceDidAttach()
            }
            extras.onDetachSurface = { [weak self] in
                self?.surfaceDidDetach()
            }
            NotificationCenter.default.publisher(for: AppSettings.terminalAppearanceDidChange)
                .sink { [weak self] _ in self?.applySettings() }
                .store(in: &cancellables)
        #endif
    }

    private static func makeInMemorySession(
        relay: TerminalRelay,
        headless: HeadlessTerminalBuffer
    ) -> InMemoryTerminalSession {
        #if os(iOS)
            let session = InMemoryTerminalSession(
                write: { data in
                    relay.sendInput(data)
                },
                resize: { viewport in
                    relay.resize(columns: viewport.columns, rows: viewport.rows)
                    headless.resize(columns: Int(viewport.columns), rows: Int(viewport.rows))
                }
            )
            session.setOutputBacklogHandler(highWater: 4 << 20, lowWater: 1 << 20) { isBacklogged in
                relay.setOutputBacklogged(isBacklogged)
            }
            return session
        #else
            return InMemoryTerminalSession()
        #endif
    }

    var identifier: Identifier {
        Identifier(id: id, number: number)
    }

    var title: String {
        #if os(iOS)
            let liveTitle = extras.title.trimmingCharacters(in: .whitespaces)
            if !liveTitle.isEmpty {
                return liveTitle
            }
        #endif
        let fallbackTitle = (headlessTitle.isEmpty ? headless.currentTitle : headlessTitle)
            .trimmingCharacters(in: .whitespaces)
        if !fallbackTitle.isEmpty {
            return fallbackTitle
        }
        if let configuredTitle, !configuredTitle.isEmpty {
            return configuredTitle
        }
        if let name = shortcut?.name, !name.isEmpty {
            return name
        }
        return services.containers.activeContainer?.metadata.name ?? ""
    }

    var workingDirectory: String? {
        #if os(iOS)
            if let liveDirectory = extras.workingDirectory, !liveDirectory.isEmpty {
                return liveDirectory
            }
        #endif
        if let fallbackDirectory = headlessWorkingDirectory ?? headless.currentWorkingDirectory,
           !fallbackDirectory.isEmpty
        {
            return fallbackDirectory
        }
        return initialWorkingDirectory
    }

    var cwd: String? {
        workingDirectory
    }

    var size: TerminalSize {
        relay.size
    }

    var snapshot: Snapshot {
        snapshot(isActive: manager.activeSessionID == id)
    }

    func snapshot(isActive: Bool) -> Snapshot {
        let currentSize = relay.size
        let status: Status
        var exitCode: Int32?
        var signal: Int32?
        var failureMessage: String?
        switch phase {
        case .starting:
            status = .starting
        case .running:
            status = .running
        case let .finished(.exited(code)):
            status = .exited
            exitCode = code
        case let .finished(.signaled(sig)):
            status = .exited
            signal = sig
            exitCode = 128 + sig
        case let .finished(.failed(message, _)):
            status = .failed
            failureMessage = message
        }
        return Snapshot(
            id: id,
            number: number,
            title: title,
            cwd: workingDirectory,
            status: status,
            exitCode: exitCode,
            signal: signal,
            failureMessage: failureMessage,
            isActive: isActive,
            columns: currentSize.columns,
            rows: currentSize.rows,
            shortcutID: shortcut?.id
        )
    }

    func commandInput() -> AsyncStream<Data> {
        let (stream, continuation) = AsyncStream<Data>.makeStream()
        relay.setCommandInput(continuation)
        return stream
    }

    func endCommandInput() {
        relay.setCommandInput(nil)
    }

    func beginStart() {
        cleanExitCloseTask?.cancel()
        cleanExitCloseTask = nil
        startTask?.cancel()
        phase = .starting
        startedAt = ProcessInfo.processInfo.systemUptime
        let inMemorySession = inMemorySession
        let headless = headless
        startTask = Task {
            try await start(inMemorySession: inMemorySession, headless: headless)
        }
    }

    func retry() throws {
        guard case .finished = phase else {
            throw TerminalSessionError.sessionAlreadyRunning(id)
        }
        cleanExitCloseTask?.cancel()
        cleanExitCloseTask = nil
        startTask?.cancel()
        startTask = nil
        isClosed = false
        hasVisibleOutput = false
        #if os(iOS)
            hadAttachedSurface = false
        #endif
        initialInput = configuredInitialInput
        headlessTitle = ""
        headlessWorkingDirectory = nil
        let currentSize = relay.reset()
        headless.reset(columns: Int(currentSize.columns), rows: Int(currentSize.rows))
        let nextSession = Self.makeInMemorySession(relay: relay, headless: headless)
        inMemorySession = nextSession
        #if os(iOS)
            state.terminalDidChangeTitle("")
            state.terminalDidChangeWorkingDirectory("")
            state.configuration = TerminalSurfaceOptions(backend: .inMemory(nextSession))
            headless.setRepliesEnabled(state.surface == nil)
        #endif
        search.clear()
        beginStart()
    }

    func waitUntilStarted() async throws {
        guard let startTask else { throw CancellationError() }
        try await startTask.value
    }

    private func start(
        inMemorySession: InMemoryTerminalSession,
        headless: HeadlessTerminalBuffer
    ) async throws {
        let relay = relay
        let system = services.system
        let console = system.console
        var consoleSubscription: UUID?
        defer {
            if let consoleSubscription {
                console.unsubscribe(consoleSubscription)
            }
        }
        do {
            if system.state != .running {
                var showedBootConsole = false
                if number == 1, system.state == .booting || system.state == .shuttingDown {
                    consoleSubscription = console.subscribe { [weak self] data in
                        guard !data.isEmpty else { return }
                        showedBootConsole = true
                        if self?.hasVisibleOutput == false {
                            self?.hasVisibleOutput = true
                        }
                        headless.receive(data)
                        inMemorySession.receive(data)
                    }
                }
                try await system.waitUntilRunning()
                if let id = consoleSubscription {
                    console.unsubscribe(id)
                    consoleSubscription = nil
                }
                if showedBootConsole {
                    let clear = Data("\u{1B}[0m\u{1B}[2J\u{1B}[3J\u{1B}[H".utf8)
                    headless.receive(clear)
                    inMemorySession.receive(clear)
                }
            }
            guard !isClosed else { throw CancellationError() }
            let size = relay.size
            let handle = try await system.openSession(
                id: id,
                columns: size.columns,
                rows: size.rows,
                workingDirectory: initialWorkingDirectory,
                command: command
            )
            guard !isClosed else {
                handle.terminal.close()
                throw CancellationError()
            }
            relay.attach(handle.terminal, openedWith: size)
            phase = .running

            let terminal = handle.terminal
            let process = handle.process
            let inputStream = relay.currentInputStream
            let inputTask = Task.detached {
                for await data in inputStream {
                    await terminal.write(data)
                }
            }
            let outputTask = Task.detached { [weak self] in
                var isFirstOutput = true
                while !Task.isCancelled, let data = await terminal.read() {
                    await relay.waitWhileBacklogged()
                    guard !relay.isAborted else { break }
                    headless.receive(data)
                    inMemorySession.receive(data)
                    if isFirstOutput {
                        isFirstOutput = false
                        await self?.receivedFirstOutput()
                    }
                }
            }
            Task.detached { [weak self] in
                let termination = await process.termination
                inputTask.cancel()
                relay.releaseBacklogForExit()
                if termination == .exited(0) {
                    terminal.close()
                    await outputTask.value
                } else {
                    let drainDeadline = Task {
                        try await Task.sleep(seconds: Self.outputDrainTimeout)
                        outputTask.cancel()
                    }
                    await outputTask.value
                    drainDeadline.cancel()
                    terminal.close()
                }
                await self?.didTerminate(termination, inMemorySession: inMemorySession)
            }
        } catch {
            if !isClosed, !(error is CancellationError) {
                phase = .finished(.failed(error.diagnosticMessage))
            }
            throw error
        }
    }

    private func receivedFirstOutput() {
        if let initialInput {
            relay.sendInput(initialInput)
            self.initialInput = nil
        }
        hasVisibleOutput = true
    }

    func readText(scope: TextScope = .screen) -> String {
        let raw: String
        #if os(iOS)
            if let surface = state.surface {
                Trace.decision("read_backend", outcome: "ghostty_surface")
                drainPendingSurfaceOutput()
                let columns = Int(state.surfaceSize?.columns ?? relay.size.columns)
                let rows = Int(state.surfaceSize?.rows ?? relay.size.rows)
                switch scope {
                case .screen:
                    if columns > 0, rows > 0,
                       let cellText = surface.readCells(0 ... (rows * columns - 1), columns: columns, viewport: true)
                    {
                        raw = Self.trimTrailingEmptyLines(cellText.text)
                    } else if let viewport = inMemorySession.readViewportText() {
                        raw = Self.trimTrailingEmptyLines(viewport)
                    } else {
                        raw = headless.readText(includeScrollback: false)
                    }
                case .scrollback:
                    let maxRows = max(Int(state.scrollbar?.total ?? 0) + rows, Self.maxSurfaceReadRows)
                    if columns > 0,
                       let cellText = surface.readCells(0 ... (maxRows * columns - 1), columns: columns, viewport: false)
                    {
                        raw = Self.trimTrailingEmptyLines(cellText.text)
                    } else {
                        raw = headless.readText(includeScrollback: true)
                    }
                }
            } else {
                raw = readHeadlessText(scope: scope)
            }
        #else
            raw = readHeadlessText(scope: scope)
        #endif
        if case let .scrollback(lastLines?) = scope {
            guard lastLines > 0, !raw.isEmpty else { return "" }
            let lines = raw.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" })
            return lines.suffix(lastLines).joined(separator: "\n")
        }
        return raw
    }

    private func readHeadlessText(scope: TextScope) -> String {
        Trace.decision("read_backend", outcome: "headless_buffer")
        return switch scope {
        case .screen:
            headless.readText(includeScrollback: false)
        case .scrollback:
            headless.readText(includeScrollback: true)
        }
    }

    func readScreenText() -> String {
        readText(scope: .screen)
    }

    func readScrollbackText(lastLines: Int? = nil) -> String {
        readText(scope: .scrollback(lastLines: lastLines))
    }

    func write(_ data: Data) throws {
        if isClosed {
            throw TerminalSessionError.sessionNotRunning(id)
        }
        if case .finished = phase {
            throw TerminalSessionError.sessionNotRunning(id)
        }
        guard relay.writeProgrammaticInput(data) else {
            throw TerminalSessionError.sessionNotRunning(id)
        }
    }

    func write(_ text: String) throws {
        try write(Data(text.utf8))
    }

    func resize(columns: UInt16, rows: UInt16) {
        guard columns > 0, rows > 0 else { return }
        relay.resize(columns: columns, rows: rows)
        headless.resize(columns: Int(columns), rows: Int(rows))
    }

    @discardableResult
    func find(_ query: String) async -> TerminalSearch.Snapshot {
        await search.find(query)
    }

    @discardableResult
    func navigateFind(_ direction: TerminalSearch.Direction) async -> TerminalSearch.Snapshot {
        await search.navigateAsync(direction)
    }

    @discardableResult
    func findNext() async -> TerminalSearch.Snapshot {
        await search.navigateAsync(.older)
    }

    @discardableResult
    func findPrevious() async -> TerminalSearch.Snapshot {
        await search.navigateAsync(.newer)
    }

    func clearFind() {
        search.clear()
    }

    #if os(iOS)
        @discardableResult
        func findSelection() -> Bool {
            state.performBindingAction("search_selection")
        }
    #endif

    func scheduleCleanExitClose(after delay: TimeInterval = 1, action: @escaping @MainActor () -> Void) {
        cleanExitCloseTask?.cancel()
        cleanExitCloseTask = Task {
            do {
                try await Task.sleep(seconds: delay)
                guard !Task.isCancelled else { return }
                action()
            } catch {}
        }
    }

    func close() {
        isClosed = true
        cleanExitCloseTask?.cancel()
        cleanExitCloseTask = nil
        startTask?.cancel()
        startTask = nil
        #if os(iOS)
            state.isSurfaceVisible = false
        #endif
        relay.abort()?.close()
    }

    private func didTerminate(
        _ termination: ProcessTermination,
        inMemorySession: InMemoryTerminalSession
    ) {
        guard !isClosed, inMemorySession === self.inMemorySession else { return }
        let runtime = UInt64((ProcessInfo.processInfo.systemUptime - startedAt) * 1000)
        switch termination {
        case let .exited(code):
            inMemorySession.finish(exitCode: UInt32(code), runtimeMilliseconds: runtime)
            phase = .finished(.exited(code: code))
            if code == 0 {
                onCleanExit?()
            }
        case let .signaled(signal):
            inMemorySession.finish(exitCode: UInt32(128 + signal.rawValue), runtimeMilliseconds: runtime)
            phase = .finished(.signaled(signal.rawValue))
        }
        _ = relay.abort()
    }

    #if os(iOS)
        private func drainPendingSurfaceOutput() {
            _ = inMemorySession.waitForPendingOutput()
            state.controller.tick()
        }

        private func surfaceDidAttach() {
            headless.setRepliesEnabled(false)
            hadAttachedSurface = true
            search.surfaceDidAttach()
        }

        private func surfaceDidDetach() {
            headless.setRepliesEnabled(true)
            guard hadAttachedSurface, !isClosed else { return }
            let replay = headless.replayData()
            guard !replay.isEmpty else { return }
            _ = inMemorySession.discardPendingOutput()
            inMemorySession.receiveReplay(replay)
        }

        private func openURL(_ urlString: String) {
            guard let url = URL(string: urlString) else {
                AlertState.report(
                    String(localized: "Couldn’t Open URL"),
                    error: URLError(.badURL, userInfo: [
                        NSDebugDescriptionErrorKey: "URL(string:) could not parse the terminal link (\(urlString.utf8.count) bytes)",
                    ])
                )
                return
            }
            services.system.pendingOpenURL = url
        }

        private func applySettings() {
            let controller = state.controller
            var issue: String?
            do {
                let theme = try TerminalAppearance.theme(services.settings)
                if theme != controller.theme, !controller.setTheme(theme) {
                    issue = controller.lastConfigurationIssue
                }
            } catch {
                issue = error.diagnosticMessage
            }
            let font = TerminalAppearance.fontConfiguration(services.settings)
            if font != controller.terminalConfiguration, !controller.setTerminalConfiguration(font),
               let fontIssue = controller.lastConfigurationIssue
            {
                issue = [issue, fontIssue].compactMap(\.self).joined(separator: "\n")
            }
            if manager.activeSession === self {
                manager.configurationIssue = issue
            }
        }

        private func postSystemNotification(title: String, body: String) {
            let center = UNUserNotificationCenter.current()
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            Task {
                do {
                    guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                        manager.isNotificationAccessDenied = true
                        return
                    }
                    try await center.add(request)
                } catch {
                    AlertState.report(String(localized: "Couldn’t Show Notification"), error: error)
                }
            }
        }
    #endif

    fileprivate nonisolated static func trimTrailingEmptyLines(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        var lines = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" })
        while let last = lines.last, last.isEmpty {
            lines.removeLast()
        }
        return lines.joined(separator: "\n")
    }
}

enum TerminalAppearance {
    #if os(iOS)
        static func state(session: InMemoryTerminalSession, settings: AppSettings) -> TerminalViewState {
            makeState(session: session, settings: settings).state
        }

        static func makeState(
            session: InMemoryTerminalSession,
            settings: AppSettings
        ) -> (state: TerminalViewState, issue: String?) {
            let appearance: TerminalTheme
            var issues: [String] = []
            do {
                appearance = try theme(settings)
            } catch {
                issues.append(error.diagnosticMessage)
                appearance = .default
            }
            let state = TerminalViewState(
                configSource: .none,
                theme: appearance,
                terminalConfiguration: fontConfiguration(settings)
            )
            if let issue = state.controller.lastConfigurationIssue {
                issues.append(issue)
            }
            state.configuration = TerminalSurfaceOptions(backend: .inMemory(session))
            let combinedIssue = issues.isEmpty ? nil : issues.joined(separator: "\n")
            return (state, combinedIssue)
        }

        static func theme(_ settings: AppSettings) throws -> TerminalTheme {
            try TerminalTheme(
                light: configuration(themeName: settings.lightTheme, customText: settings.lightConfig, title: "Light Custom Configuration"),
                dark: configuration(themeName: settings.darkTheme, customText: settings.darkConfig, title: "Dark Custom Configuration")
            )
        }

        private static func configuration(themeName: String, customText: String, title: String.LocalizationValue) throws -> TerminalConfiguration {
            if !themeName.isEmpty {
                guard let theme = GhosttyThemeCatalog.theme(named: themeName) else {
                    throw TerminalFailure(errorDescription: "Unknown Ghostty theme: \(themeName)")
                }
                return theme.toTerminalConfiguration()
            }
            let options = try Self.options(in: customText, title: title)
            return TerminalConfiguration { builder in
                for (key, value) in options {
                    builder.withCustom(key, value)
                }
            }
        }
    #endif

    static func options(in customText: String, title: String.LocalizationValue) throws -> [(String, String)] {
        var options: [(String, String)] = []
        for (index, rawLine) in customText.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            guard let separator = line.firstIndex(of: "="), separator != line.startIndex else {
                let reason = String(localized: "Expected a setting in the form “key = value” on line \(index + 1).")
                throw TerminalFailure(errorDescription: "\(String(localized: title))\n\(reason)")
            }
            let key = line[..<separator].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            options.append((key, value))
        }
        return options
    }

    #if os(iOS)
        static func fontConfiguration(_ settings: AppSettings) -> TerminalConfiguration {
            let size = Float(settings.fontSize)
            let family = settings.fontFamily
            return TerminalConfiguration { builder in
                if !family.isEmpty {
                    builder.withFontFamily(family)
                }
                builder.withFontSize(size)
            }
        }
    #endif
}

#if os(macOS)
    private final nonisolated class InMemoryTerminalSession: Sendable {
        func receive(_: Data) {}
        func finish(exitCode _: UInt32, runtimeMilliseconds _: UInt64) {}
    }

    final class TerminalSearch {
        nonisolated enum Direction: String, Codable, Hashable, Sendable {
            case older
            case newer
        }

        nonisolated struct Snapshot: Codable, Equatable, Sendable {
            var isPresented = false
            var query = ""
            var total = 0
            var selected: Int?
        }

        private(set) var snapshot = Snapshot()
        private let matchCount: (String) -> Int

        init(matchCount: @escaping (String) -> Int) {
            self.matchCount = matchCount
        }

        func search(for text: String, focusField _: Bool = false) {
            let line = text.split(whereSeparator: \.isNewline).first ?? ""
            let query = String(String.UnicodeScalarView(line.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
            guard !query.isEmpty else {
                clear()
                return
            }
            let total = matchCount(query)
            snapshot = Snapshot(isPresented: true, query: query, total: total, selected: total > 0 ? 0 : nil)
        }

        func find(_ text: String) async -> Snapshot {
            search(for: text)
            return snapshot
        }

        func navigateAsync(_ direction: Direction) async -> Snapshot {
            guard !snapshot.query.isEmpty else { return snapshot }
            let total = matchCount(snapshot.query)
            snapshot.total = total
            if total == 0 {
                snapshot.selected = nil
            } else {
                switch direction {
                case .older: snapshot.selected = snapshot.selected.map { ($0 + 1) % total } ?? 0
                case .newer: snapshot.selected = snapshot.selected.map { ($0 - 1 + total) % total } ?? total - 1
                }
            }
            return snapshot
        }

        func clear() {
            snapshot = Snapshot()
        }
    }
#endif

private final nonisolated class TerminalRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var currentTerminal: (any TerminalEndpoint)?
    private var currentSize = TerminalSize(columns: 80, rows: 24)
    private var backlogged = false
    private var aborted = false
    private var drainingExit = false
    private var backlogWaiter: CheckedContinuation<Void, Never>?

    private var stream: AsyncStream<Data>
    private var inputContinuation: AsyncStream<Data>.Continuation
    private var commandInput: AsyncStream<Data>.Continuation?

    init() {
        let (stream, continuation) = AsyncStream.makeStream(of: Data.self)
        self.stream = stream
        inputContinuation = continuation
    }

    var currentInputStream: AsyncStream<Data> {
        lock.withLock { stream }
    }

    var size: TerminalSize {
        lock.withLock { currentSize }
    }

    var isAborted: Bool {
        lock.withLock { aborted }
    }

    func sendInput(_ data: Data) {
        let destination = lock.withLock {
            currentTerminal != nil && !aborted ? commandInput ?? inputContinuation : nil
        }
        destination?.yield(data)
    }

    func writeProgrammaticInput(_ data: Data) -> Bool {
        let destination = lock.withLock {
            !aborted ? commandInput ?? inputContinuation : nil
        }
        guard let destination else { return false }
        destination.yield(data)
        return true
    }

    func setCommandInput(_ input: AsyncStream<Data>.Continuation?) {
        let previous = lock.withLock {
            defer { commandInput = input }
            return commandInput
        }
        previous?.finish()
    }

    func resize(columns: UInt16, rows: UInt16) {
        let size = TerminalSize(columns: columns, rows: rows)
        let terminal = lock.withLock {
            currentSize = size
            return currentTerminal
        }
        terminal?.resize(size)
    }

    func setOutputBacklogged(_ isBacklogged: Bool) {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            backlogged = isBacklogged
            guard !isBacklogged, let waiter = backlogWaiter else { return nil }
            backlogWaiter = nil
            return waiter
        }
        waiter?.resume()
    }

    func waitWhileBacklogged() async {
        let needsWait = lock.withLock { backlogged && !aborted && !drainingExit }
        guard needsWait else { return }
        await withCheckedContinuation { continuation in
            let shouldResume = lock.withLock {
                guard backlogged, !aborted, !drainingExit else { return true }
                backlogWaiter = continuation
                return false
            }
            if shouldResume {
                continuation.resume()
            }
        }
    }

    func releaseBacklogForExit() {
        let waiter: CheckedContinuation<Void, Never>? = lock.withLock {
            drainingExit = true
            backlogged = false
            defer { backlogWaiter = nil }
            return backlogWaiter
        }
        waiter?.resume()
    }

    func attach(_ terminal: any TerminalEndpoint, openedWith size: TerminalSize) {
        let currentSize = lock.withLock {
            currentTerminal = terminal
            return self.currentSize
        }
        if currentSize != size {
            terminal.resize(currentSize)
        }
    }

    func abort() -> (any TerminalEndpoint)? {
        let (oldInput, oldCommand, terminal, waiter) = lock.withLock {
            aborted = true
            backlogged = false
            let oldCommand = commandInput
            commandInput = nil
            defer {
                currentTerminal = nil
                backlogWaiter = nil
            }
            return (inputContinuation, oldCommand, currentTerminal, backlogWaiter)
        }
        oldInput.finish()
        oldCommand?.finish()
        waiter?.resume()
        return terminal
    }

    func reset() -> TerminalSize {
        abort()?.close()
        let (nextStream, nextContinuation) = AsyncStream.makeStream(of: Data.self)
        return lock.withLock {
            stream = nextStream
            inputContinuation = nextContinuation
            aborted = false
            drainingExit = false
            backlogged = false
            return currentSize
        }
    }
}

private final nonisolated class HeadlessTerminalBuffer: @unchecked Sendable {
    private static let maxScrollbackRows = 10000
    private static let maxReplayBytes = 1 << 20
    private static let maxOscBytes = 8192

    private struct Cell {
        var text = ""
        var isContinuation = false
    }

    private struct Row {
        var cells: [Cell]
        var writtenLength = 0
        var wrapped = false

        init(columns: Int) {
            cells = Array(repeating: Cell(), count: max(columns, 1))
        }
    }

    private enum ParserMode {
        case ground
        case escape
        case charset
        case csi(prefix: UInt8?, intermediate: UInt8?, params: String)
        case osc(bytes: [UInt8], sawEscape: Bool)
        case ignoredString(sawEscape: Bool)
    }

    private let lock = NSLock()
    private var columns: Int
    private var rows: Int
    private var primaryGrid: [Row]
    private var alternateGrid: [Row]
    private var scrollback: [Row] = []
    private var isAlternateScreen = false
    private var cursorRow = 0
    private var cursorCol = 0
    private var pendingWrap = false
    private var savedPrimaryCursor = (row: 0, col: 0)
    private var savedAlternateCursor = (row: 0, col: 0)
    private var scrollTop = 0
    private var scrollBottom: Int
    private var lastPrintedScalar: UnicodeScalar?
    private var mode: ParserMode = .ground
    private var utf8Pending: [UInt8] = []
    private var replayChunks: [Data] = []
    private var replayByteCount = 0
    private var repliesEnabled = true
    private var pendingReplies: [Data] = []
    private var title = ""
    private var workingDirectory: String?

    var onMetadataChange: (@Sendable (String, String?) -> Void)?
    var onQueryReply: (@Sendable (Data) -> Void)?

    init(columns: Int, rows: Int) {
        let cols = max(columns, 1)
        let lineCount = max(rows, 1)
        self.columns = cols
        self.rows = lineCount
        primaryGrid = (0 ..< lineCount).map { _ in Row(columns: cols) }
        alternateGrid = (0 ..< lineCount).map { _ in Row(columns: cols) }
        scrollBottom = lineCount - 1
    }

    var currentTitle: String {
        lock.withLock { title }
    }

    var currentWorkingDirectory: String? {
        lock.withLock { workingDirectory }
    }

    func setRepliesEnabled(_ enabled: Bool) {
        lock.withLock {
            repliesEnabled = enabled
        }
    }

    func reset(columns: Int, rows: Int) {
        let callback: (@Sendable (String, String?) -> Void)? = lock.withLock {
            let cols = max(columns, 1)
            let lineCount = max(rows, 1)
            self.columns = cols
            self.rows = lineCount
            primaryGrid = (0 ..< lineCount).map { _ in Row(columns: cols) }
            alternateGrid = (0 ..< lineCount).map { _ in Row(columns: cols) }
            scrollback.removeAll()
            isAlternateScreen = false
            cursorRow = 0
            cursorCol = 0
            pendingWrap = false
            savedPrimaryCursor = (0, 0)
            savedAlternateCursor = (0, 0)
            scrollTop = 0
            scrollBottom = lineCount - 1
            lastPrintedScalar = nil
            mode = .ground
            utf8Pending.removeAll()
            replayChunks.removeAll()
            replayByteCount = 0
            pendingReplies.removeAll()
            title = ""
            workingDirectory = nil
            return onMetadataChange
        }
        callback?("", nil)
    }

    func resize(columns newColumns: Int, rows newRows: Int) {
        let cols = max(newColumns, 1)
        let lineCount = max(newRows, 1)
        lock.withLock {
            guard cols != columns || lineCount != rows else { return }
            Self.resizeGrid(&primaryGrid, toColumns: cols, toRows: lineCount, pushingOverflowTo: &scrollback)
            var discarded: [Row] = []
            Self.resizeGrid(&alternateGrid, toColumns: cols, toRows: lineCount, pushingOverflowTo: &discarded)
            columns = cols
            rows = lineCount
            cursorRow = min(max(cursorRow, 0), lineCount - 1)
            cursorCol = min(max(cursorCol, 0), cols - 1)
            pendingWrap = false
            scrollTop = 0
            scrollBottom = lineCount - 1
        }
    }

    private static func resizeGrid(
        _ grid: inout [Row],
        toColumns cols: Int,
        toRows lineCount: Int,
        pushingOverflowTo history: inout [Row]
    ) {
        for index in grid.indices {
            if grid[index].cells.count < cols {
                grid[index].cells.append(contentsOf: repeatElement(Cell(), count: cols - grid[index].cells.count))
            } else if grid[index].cells.count > cols {
                grid[index].cells.removeLast(grid[index].cells.count - cols)
                grid[index].writtenLength = min(grid[index].writtenLength, cols)
            }
        }
        if grid.count > lineCount {
            let overflow = grid.count - lineCount
            history.append(contentsOf: grid.prefix(overflow))
            if history.count > maxScrollbackRows {
                history.removeFirst(history.count - maxScrollbackRows)
            }
            grid.removeFirst(overflow)
        } else if grid.count < lineCount {
            grid.append(contentsOf: (0 ..< (lineCount - grid.count)).map { _ in Row(columns: cols) })
        }
    }

    func replayData() -> Data {
        lock.withLock {
            var combined = Data(capacity: replayByteCount)
            for chunk in replayChunks {
                combined.append(chunk)
            }
            return combined
        }
    }

    func receive(_ data: Data) {
        guard !data.isEmpty else { return }
        var metadataUpdate: (String, String?, @Sendable (String, String?) -> Void)?
        var replies: ([Data], @Sendable (Data) -> Void)?
        lock.withLock {
            let previousTitle = title
            let previousDirectory = workingDirectory
            appendReplay(data)
            for byte in data {
                consume(byte)
            }
            if !pendingReplies.isEmpty {
                let outgoing = pendingReplies
                pendingReplies.removeAll(keepingCapacity: true)
                if let onQueryReply {
                    replies = (outgoing, onQueryReply)
                }
            }
            if title != previousTitle || workingDirectory != previousDirectory,
               let onMetadataChange
            {
                metadataUpdate = (title, workingDirectory, onMetadataChange)
            }
        }
        if let (outgoing, reply) = replies {
            for item in outgoing {
                reply(item)
            }
        }
        if let (newTitle, newDirectory, notify) = metadataUpdate {
            notify(newTitle, newDirectory)
        }
    }

    func readText(includeScrollback: Bool) -> String {
        lock.withLock {
            let sourceRows: [Row] = if includeScrollback, !isAlternateScreen {
                scrollback + primaryGrid
            } else {
                isAlternateScreen ? alternateGrid : primaryGrid
            }
            var output = ""
            var lastOccupiedLineEnd = 0
            var hasAnyContent = false
            for (index, row) in sourceRows.enumerated() {
                let limit = min(row.writtenLength, row.cells.count)
                if limit > 0 {
                    for col in 0 ..< limit where !row.cells[col].isContinuation {
                        let cellText = row.cells[col].text
                        output.append(cellText.isEmpty ? " " : cellText)
                    }
                    hasAnyContent = true
                    lastOccupiedLineEnd = output.utf8.count
                }
                if index < sourceRows.count - 1, !row.wrapped {
                    output.append("\n")
                }
            }
            guard hasAnyContent else { return "" }
            if lastOccupiedLineEnd < output.utf8.count {
                let endIndex = output.utf8.index(output.utf8.startIndex, offsetBy: lastOccupiedLineEnd)
                return TerminalSession.trimTrailingEmptyLines(String(output[..<endIndex]))
            }
            return TerminalSession.trimTrailingEmptyLines(output)
        }
    }

    func searchMatchCount(for needle: String) -> Int {
        guard !needle.isEmpty else { return 0 }
        let haystack = readText(includeScrollback: true)
        guard !haystack.isEmpty else { return 0 }
        var count = 0
        var searchRange = haystack.startIndex ..< haystack.endIndex
        while let found = haystack.range(of: needle, options: [.caseInsensitive], range: searchRange) {
            count += 1
            searchRange = found.upperBound ..< haystack.endIndex
        }
        return count
    }

    private func appendReplay(_ data: Data) {
        replayChunks.append(data)
        replayByteCount += data.count
        while replayByteCount > Self.maxReplayBytes, replayChunks.count > 1 {
            let removed = replayChunks.removeFirst()
            replayByteCount -= removed.count
        }
        if replayByteCount > Self.maxReplayBytes, let single = replayChunks.first {
            replayChunks = [Data(single.suffix(Self.maxReplayBytes))]
            replayByteCount = Self.maxReplayBytes
        }
    }

    private var activeGrid: [Row] {
        get { isAlternateScreen ? alternateGrid : primaryGrid }
        set {
            if isAlternateScreen {
                alternateGrid = newValue
            } else {
                primaryGrid = newValue
            }
        }
    }

    private func consume(_ byte: UInt8) {
        switch mode {
        case let .osc(bytes, sawEscape):
            flushPendingUTF8()
            if byte == 0x07 {
                mode = .ground
                handleOSC(bytes)
            } else if sawEscape {
                if byte == 0x5C {
                    mode = .ground
                    handleOSC(bytes)
                } else {
                    var next = bytes
                    if next.count < Self.maxOscBytes {
                        next.append(0x1B)
                        next.append(byte)
                    }
                    mode = .osc(bytes: next, sawEscape: false)
                }
            } else if byte == 0x1B {
                mode = .osc(bytes: bytes, sawEscape: true)
            } else if byte == 0x18 || byte == 0x1A {
                mode = .ground
            } else {
                var next = bytes
                if next.count < Self.maxOscBytes {
                    next.append(byte)
                }
                mode = .osc(bytes: next, sawEscape: false)
            }
            return

        case let .ignoredString(sawEscape):
            flushPendingUTF8()
            if byte == 0x07 || (sawEscape && byte == 0x5C) || byte == 0x18 || byte == 0x1A {
                mode = .ground
            } else {
                mode = .ignoredString(sawEscape: byte == 0x1B)
            }
            return

        default:
            break
        }

        if byte < 0x20 || byte == 0x7F {
            if byte != 0x1B {
                consumeControl(byte)
                return
            }
            flushPendingUTF8()
            mode = .escape
            return
        }

        switch mode {
        case .ground:
            consumeUTF8Byte(byte)

        case .charset:
            mode = .ground

        case .escape:
            mode = .ground
            switch byte {
            case 0x5B:
                mode = .csi(prefix: nil, intermediate: nil, params: "")
            case 0x5D:
                mode = .osc(bytes: [], sawEscape: false)
            case 0x50, 0x58, 0x5E, 0x5F:
                mode = .ignoredString(sawEscape: false)
            case 0x28 ... 0x2B, 0x2D ... 0x2F, 0x23:
                mode = .charset
            case 0x37:
                saveCursor()
            case 0x38:
                restoreCursor()
            case 0x44:
                lineFeed()
            case 0x45:
                carriageReturn()
                lineFeed()
            case 0x4D:
                reverseIndex()
            case 0x63:
                fullReset()
            default:
                break
            }

        case let .csi(prefix, intermediate, params):
            if params.isEmpty, prefix == nil, intermediate == nil, byte == 0x3F || byte == 0x3E || byte == 0x3D || byte == 0x21 {
                mode = .csi(prefix: byte, intermediate: nil, params: "")
            } else if intermediate == nil, byte >= 0x30, byte <= 0x3F {
                var next = params
                if next.utf8.count < 128 {
                    next.append(Character(UnicodeScalar(byte)))
                }
                mode = .csi(prefix: prefix, intermediate: nil, params: next)
            } else if byte >= 0x20, byte <= 0x2F {
                mode = .csi(prefix: prefix, intermediate: intermediate ?? byte, params: params)
            } else if byte >= 0x40, byte <= 0x7E {
                mode = .ground
                handleCSI(prefix: prefix, intermediate: intermediate, params: params, finalByte: byte)
            } else {
                mode = .ground
            }

        case .osc, .ignoredString:
            break
        }
    }

    private func consumeControl(_ byte: UInt8) {
        switch byte {
        case 0x08:
            flushPendingUTF8()
            pendingWrap = false
            if cursorCol > 0 {
                cursorCol -= 1
            }
        case 0x09:
            flushPendingUTF8()
            pendingWrap = false
            cursorCol = min(((cursorCol / 8) + 1) * 8, columns - 1)
        case 0x0A, 0x0B, 0x0C:
            flushPendingUTF8()
            lineFeed()
        case 0x0D:
            flushPendingUTF8()
            carriageReturn()
        case 0x18, 0x1A:
            flushPendingUTF8()
            mode = .ground
        default:
            break
        }
    }

    private func consumeUTF8Byte(_ byte: UInt8) {
        if byte < 0x80 {
            flushPendingUTF8()
            putScalar(UnicodeScalar(byte))
            return
        }
        if (byte & 0xC0) == 0x80 {
            guard !utf8Pending.isEmpty else { return }
            utf8Pending.append(byte)
            let expected = Self.expectedUTF8Length(lead: utf8Pending[0])
            if utf8Pending.count >= expected {
                flushPendingUTF8()
            }
        } else {
            flushPendingUTF8()
            let expected = Self.expectedUTF8Length(lead: byte)
            if expected > 1 {
                utf8Pending.append(byte)
            }
        }
    }

    private static func expectedUTF8Length(lead: UInt8) -> Int {
        if (lead & 0xE0) == 0xC0 { return 2 }
        if (lead & 0xF0) == 0xE0 { return 3 }
        if (lead & 0xF8) == 0xF0 { return 4 }
        return 1
    }

    private func flushPendingUTF8() {
        guard !utf8Pending.isEmpty else { return }
        let decoded = String(decoding: utf8Pending, as: UTF8.self)
        utf8Pending.removeAll(keepingCapacity: true)
        for scalar in decoded.unicodeScalars {
            putScalar(scalar)
        }
    }

    private func putScalar(_ scalar: UnicodeScalar) {
        let width = Self.displayWidth(of: scalar)
        if width == 0 {
            var grid = activeGrid
            let targetCol = pendingWrap ? columns - 1 : max(cursorCol - 1, 0)
            let baseCol = grid[cursorRow].cells[targetCol].isContinuation ? max(targetCol - 1, 0) : targetCol
            if grid[cursorRow].cells[baseCol].text.isEmpty {
                grid[cursorRow].cells[baseCol].text = " " + String(scalar)
            } else {
                grid[cursorRow].cells[baseCol].text.unicodeScalars.append(scalar)
            }
            grid[cursorRow].writtenLength = max(grid[cursorRow].writtenLength, baseCol + 1)
            activeGrid = grid
            return
        }

        var grid = activeGrid
        if pendingWrap || (width == 2 && cursorCol == columns - 1 && columns > 1) {
            if width == 2, !pendingWrap, cursorCol == columns - 1 {
                clearCell(in: &grid[cursorRow], at: cursorCol)
            }
            grid[cursorRow].wrapped = true
            activeGrid = grid
            cursorCol = 0
            pendingWrap = false
            lineFeed()
            grid = activeGrid
        }

        let effectiveWidth = min(width, columns)
        clearCell(in: &grid[cursorRow], at: cursorCol)
        if effectiveWidth == 2, cursorCol + 1 < columns {
            clearCell(in: &grid[cursorRow], at: cursorCol + 1)
        }
        grid[cursorRow].cells[cursorCol] = Cell(text: String(scalar), isContinuation: false)
        if effectiveWidth == 2, cursorCol + 1 < columns {
            grid[cursorRow].cells[cursorCol + 1] = Cell(text: "", isContinuation: true)
        }
        grid[cursorRow].writtenLength = max(grid[cursorRow].writtenLength, cursorCol + effectiveWidth)
        activeGrid = grid
        lastPrintedScalar = scalar

        if cursorCol + effectiveWidth >= columns {
            cursorCol = columns - 1
            pendingWrap = true
        } else {
            cursorCol += effectiveWidth
        }
    }

    private func clearCell(in row: inout Row, at col: Int) {
        guard row.cells.indices.contains(col) else { return }
        if row.cells[col].isContinuation, col > 0 {
            row.cells[col - 1] = Cell(text: " ", isContinuation: false)
        } else if col + 1 < row.cells.count, row.cells[col + 1].isContinuation {
            row.cells[col + 1] = Cell(text: " ", isContinuation: false)
        }
        row.cells[col] = Cell()
    }

    private func carriageReturn() {
        cursorCol = 0
        pendingWrap = false
    }

    private func lineFeed() {
        pendingWrap = false
        if cursorRow == scrollBottom {
            scrollUp(in: scrollTop ... scrollBottom, count: 1, pushToScrollback: !isAlternateScreen && scrollTop == 0)
        } else if cursorRow < rows - 1 {
            cursorRow += 1
        }
    }

    private func reverseIndex() {
        pendingWrap = false
        if cursorRow == scrollTop {
            scrollDown(in: scrollTop ... scrollBottom, count: 1)
        } else if cursorRow > 0 {
            cursorRow -= 1
        }
    }

    private func scrollUp(in region: ClosedRange<Int>, count: Int, pushToScrollback: Bool) {
        let lower = max(region.lowerBound, 0)
        let upper = min(region.upperBound, rows - 1)
        guard lower <= upper, count > 0 else { return }
        var grid = activeGrid
        let steps = min(count, upper - lower + 1)
        if pushToScrollback {
            scrollback.append(contentsOf: grid[lower ..< (lower + steps)])
            if scrollback.count > Self.maxScrollbackRows {
                scrollback.removeFirst(scrollback.count - Self.maxScrollbackRows)
            }
        }
        grid.removeSubrange(lower ..< (lower + steps))
        for offset in 0 ..< steps {
            grid.insert(Row(columns: columns), at: upper - steps + 1 + offset)
        }
        activeGrid = grid
    }

    private func scrollDown(in region: ClosedRange<Int>, count: Int) {
        let lower = max(region.lowerBound, 0)
        let upper = min(region.upperBound, rows - 1)
        guard lower <= upper, count > 0 else { return }
        var grid = activeGrid
        let steps = min(count, upper - lower + 1)
        grid.removeSubrange((upper - steps + 1) ... upper)
        for offset in 0 ..< steps {
            grid.insert(Row(columns: columns), at: lower + offset)
        }
        activeGrid = grid
    }

    private func saveCursor() {
        if isAlternateScreen {
            savedAlternateCursor = (cursorRow, cursorCol)
        } else {
            savedPrimaryCursor = (cursorRow, cursorCol)
        }
    }

    private func restoreCursor() {
        let saved = isAlternateScreen ? savedAlternateCursor : savedPrimaryCursor
        cursorRow = min(max(saved.row, 0), rows - 1)
        cursorCol = min(max(saved.col, 0), columns - 1)
        pendingWrap = false
    }

    private func fullReset() {
        primaryGrid = (0 ..< rows).map { _ in Row(columns: columns) }
        alternateGrid = (0 ..< rows).map { _ in Row(columns: columns) }
        scrollback.removeAll()
        isAlternateScreen = false
        cursorRow = 0
        cursorCol = 0
        pendingWrap = false
        scrollTop = 0
        scrollBottom = rows - 1
    }

    private func enqueueReply(_ sequence: String) {
        guard repliesEnabled else { return }
        pendingReplies.append(Data(sequence.utf8))
    }

    private func handleCSI(prefix: UInt8?, intermediate: UInt8?, params: String, finalByte: UInt8) {
        let values = params.isEmpty
            ? []
            : params.split(separator: ";", omittingEmptySubsequences: false).map { part -> Int in
                let primary = part.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
                return Int(primary) ?? 0
            }
        func param(_ index: Int, default fallback: Int) -> Int {
            guard values.indices.contains(index), values[index] > 0 else { return fallback }
            return values[index]
        }

        if prefix == 0x3F {
            if intermediate == nil, finalByte == 0x68 || finalByte == 0x6C {
                let enable = finalByte == 0x68
                for code in values {
                    switch code {
                    case 47, 1047, 1049:
                        if enable, !isAlternateScreen {
                            if code == 1049 {
                                savedPrimaryCursor = (cursorRow, cursorCol)
                            }
                            alternateGrid = (0 ..< rows).map { _ in Row(columns: columns) }
                            isAlternateScreen = true
                            cursorRow = 0
                            cursorCol = 0
                            pendingWrap = false
                            scrollTop = 0
                            scrollBottom = rows - 1
                        } else if !enable, isAlternateScreen {
                            isAlternateScreen = false
                            scrollTop = 0
                            scrollBottom = rows - 1
                            if code == 1049 {
                                restoreCursor()
                            } else {
                                pendingWrap = false
                            }
                        }
                    default:
                        break
                    }
                }
            }
            return
        }

        if prefix == 0x3E {
            if intermediate == nil, finalByte == 0x63, values.isEmpty || (values.count == 1 && values[0] == 0) {
                enqueueReply("\u{1B}[>1;10;0c")
            }
            return
        }

        guard prefix == nil, intermediate == nil else { return }

        switch finalByte {
        case 0x41:
            pendingWrap = false
            let limit = cursorRow >= scrollTop ? scrollTop : 0
            cursorRow = max(cursorRow - param(0, default: 1), limit)
        case 0x42:
            pendingWrap = false
            let limit = cursorRow <= scrollBottom ? scrollBottom : rows - 1
            cursorRow = min(cursorRow + param(0, default: 1), limit)
        case 0x43:
            pendingWrap = false
            cursorCol = min(cursorCol + param(0, default: 1), columns - 1)
        case 0x44:
            pendingWrap = false
            cursorCol = max(cursorCol - param(0, default: 1), 0)
        case 0x45:
            pendingWrap = false
            cursorCol = 0
            cursorRow = min(cursorRow + param(0, default: 1), rows - 1)
        case 0x46:
            pendingWrap = false
            cursorCol = 0
            cursorRow = max(cursorRow - param(0, default: 1), 0)
        case 0x47, 0x60:
            pendingWrap = false
            cursorCol = min(max(param(0, default: 1) - 1, 0), columns - 1)
        case 0x48, 0x66:
            pendingWrap = false
            cursorRow = min(max(param(0, default: 1) - 1, 0), rows - 1)
            cursorCol = min(max(param(1, default: 1) - 1, 0), columns - 1)
        case 0x64:
            pendingWrap = false
            cursorRow = min(max(param(0, default: 1) - 1, 0), rows - 1)
        case 0x4A:
            pendingWrap = false
            eraseInDisplay(values.first ?? 0)
        case 0x4B:
            pendingWrap = false
            eraseInLine(values.first ?? 0)
        case 0x4C:
            pendingWrap = false
            if cursorRow >= scrollTop, cursorRow <= scrollBottom {
                scrollDown(in: cursorRow ... scrollBottom, count: param(0, default: 1))
            }
        case 0x4D:
            pendingWrap = false
            if cursorRow >= scrollTop, cursorRow <= scrollBottom {
                scrollUp(in: cursorRow ... scrollBottom, count: param(0, default: 1), pushToScrollback: false)
            }
        case 0x40:
            pendingWrap = false
            insertBlankCharacters(param(0, default: 1))
        case 0x50:
            pendingWrap = false
            deleteCharacters(param(0, default: 1))
        case 0x58:
            pendingWrap = false
            eraseCharacters(param(0, default: 1))
        case 0x53:
            scrollUp(in: scrollTop ... scrollBottom, count: param(0, default: 1), pushToScrollback: !isAlternateScreen && scrollTop == 0)
        case 0x54:
            scrollDown(in: scrollTop ... scrollBottom, count: param(0, default: 1))
        case 0x62:
            if let lastPrintedScalar {
                let count = min(param(0, default: 1), columns * rows)
                for _ in 0 ..< count {
                    putScalar(lastPrintedScalar)
                }
            }
        case 0x72:
            let top = min(max(param(0, default: 1) - 1, 0), rows - 1)
            let bottom = min(max(param(1, default: rows) - 1, 0), rows - 1)
            if top < bottom {
                scrollTop = top
                scrollBottom = bottom
            } else {
                scrollTop = 0
                scrollBottom = rows - 1
            }
            cursorRow = 0
            cursorCol = 0
            pendingWrap = false
        case 0x63:
            if values.isEmpty || (values.count == 1 && values[0] == 0) {
                enqueueReply("\u{1B}[?62;22c")
            }
        case 0x6E:
            if values.count == 1 {
                switch values[0] {
                case 5:
                    enqueueReply("\u{1B}[0n")
                case 6:
                    enqueueReply("\u{1B}[\(cursorRow + 1);\(cursorCol + 1)R")
                default:
                    break
                }
            }
        case 0x73:
            saveCursor()
        case 0x75:
            restoreCursor()
        default:
            break
        }
    }

    private func eraseInDisplay(_ mode: Int) {
        var grid = activeGrid
        switch mode {
        case 0:
            eraseLineRange(in: &grid[cursorRow], range: cursorCol ..< columns, clearsWrap: true)
            for r in (cursorRow + 1) ..< rows {
                grid[r] = Row(columns: columns)
            }
        case 1:
            for r in 0 ..< cursorRow {
                grid[r] = Row(columns: columns)
            }
            eraseLineRange(in: &grid[cursorRow], range: 0 ..< min(cursorCol + 1, columns), clearsWrap: false)
        case 2:
            grid = (0 ..< rows).map { _ in Row(columns: columns) }
        case 3:
            if !isAlternateScreen {
                scrollback.removeAll()
            }
        default:
            break
        }
        activeGrid = grid
    }

    private func eraseInLine(_ mode: Int) {
        var grid = activeGrid
        switch mode {
        case 0:
            eraseLineRange(in: &grid[cursorRow], range: cursorCol ..< columns, clearsWrap: true)
        case 1:
            eraseLineRange(in: &grid[cursorRow], range: 0 ..< min(cursorCol + 1, columns), clearsWrap: false)
        case 2:
            grid[cursorRow] = Row(columns: columns)
        default:
            break
        }
        activeGrid = grid
    }

    private func eraseLineRange(in row: inout Row, range: Range<Int>, clearsWrap: Bool) {
        for col in range where row.cells.indices.contains(col) {
            clearCell(in: &row, at: col)
            if range.upperBound < columns {
                row.cells[col] = Cell(text: " ", isContinuation: false)
            }
        }
        if clearsWrap {
            row.wrapped = false
            row.writtenLength = min(row.writtenLength, range.lowerBound)
        } else {
            row.writtenLength = max(row.writtenLength, min(range.upperBound, columns))
        }
    }

    private func insertBlankCharacters(_ count: Int) {
        var grid = activeGrid
        let steps = min(max(count, 1), columns - cursorCol)
        clearCell(in: &grid[cursorRow], at: cursorCol)
        grid[cursorRow].cells.insert(contentsOf: repeatElement(Cell(text: " "), count: steps), at: cursorCol)
        grid[cursorRow].cells.removeLast(steps)
        grid[cursorRow].writtenLength = min(columns, grid[cursorRow].writtenLength + steps)
        grid[cursorRow].wrapped = false
        activeGrid = grid
    }

    private func deleteCharacters(_ count: Int) {
        var grid = activeGrid
        let steps = min(max(count, 1), columns - cursorCol)
        for offset in 0 ..< steps {
            clearCell(in: &grid[cursorRow], at: cursorCol + offset)
        }
        grid[cursorRow].cells.removeSubrange(cursorCol ..< (cursorCol + steps))
        grid[cursorRow].cells.append(contentsOf: repeatElement(Cell(), count: steps))
        if grid[cursorRow].writtenLength > cursorCol {
            grid[cursorRow].writtenLength = max(cursorCol, grid[cursorRow].writtenLength - steps)
        }
        grid[cursorRow].wrapped = false
        activeGrid = grid
    }

    private func eraseCharacters(_ count: Int) {
        let end = min(cursorCol + max(count, 1), columns)
        var grid = activeGrid
        eraseLineRange(in: &grid[cursorRow], range: cursorCol ..< end, clearsWrap: end == columns)
        activeGrid = grid
    }

    private func handleOSC(_ bytes: [UInt8]) {
        guard let separator = bytes.firstIndex(of: 0x3B) else { return }
        let code = String(decoding: bytes[..<separator], as: UTF8.self)
        let payload = String(decoding: bytes[bytes.index(after: separator)...], as: UTF8.self)
        switch code {
        case "0", "2":
            title = payload
        case "7":
            if let directory = Self.parseOSC7WorkingDirectory(payload) {
                workingDirectory = directory
            }
        default:
            break
        }
    }

    private static func parseOSC7WorkingDirectory(_ payload: String) -> String? {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("file://") {
            let afterScheme = trimmed.dropFirst("file://".count)
            guard let slash = afterScheme.firstIndex(of: "/") else { return nil }
            let rawPath = String(afterScheme[slash...])
            return rawPath.removingPercentEncoding ?? rawPath
        }
        if trimmed.hasPrefix("/") {
            return trimmed
        }
        return URL(string: trimmed)?.path
    }

    private static func displayWidth(of scalar: UnicodeScalar) -> Int {
        let v = scalar.value
        if v < 0x20 || (v >= 0x7F && v < 0xA0) { return 0 }
        if scalar.properties.isDefaultIgnorableCodePoint
            || scalar.properties.generalCategory == .nonspacingMark
            || scalar.properties.generalCategory == .enclosingMark
        {
            return 0
        }
        if (0x1100 ... 0x115F).contains(v)
            || v == 0x2329 || v == 0x232A
            || (0x2E80 ... 0x303E).contains(v)
            || (0x3040 ... 0xA4CF).contains(v)
            || (0xAC00 ... 0xD7A3).contains(v)
            || (0xF900 ... 0xFAFF).contains(v)
            || (0xFE10 ... 0xFE19).contains(v)
            || (0xFE30 ... 0xFE6F).contains(v)
            || (0xFF01 ... 0xFF60).contains(v)
            || (0xFFE0 ... 0xFFE6).contains(v)
            || (0x1F300 ... 0x1F64F).contains(v)
            || (0x1F680 ... 0x1F6FF).contains(v)
            || (0x1F900 ... 0x1F9FF).contains(v)
            || (0x1FA70 ... 0x1FAFF).contains(v)
            || (0x20000 ... 0x3FFFD).contains(v)
        {
            return 2
        }
        return 1
    }
}
