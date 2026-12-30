import GhosttyTerminal
import Perception
import SwiftUI
import UIKit

struct TerminalContainerView: View {
    let sessionManager: TerminalSessionManager
    let isModalPresented: Bool
    let onOpenSettings: () -> Void

    @Binding var showSettings: Bool

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var splitState = TerminalSplitPresentationState()
    @State private var pendingPaste: TerminalClipboardConfirmationRequest?

    var body: some View {
        WithPerceptionTracking {
            let isRunning = sessionManager.services.system.state == .running
            TerminalSplitViewRepresentable(
                sessionManager: sessionManager,
                splitState: splitState,
                actualHorizontalSizeClass: horizontalSizeClass,
                isRunning: isRunning,
                onOpenSettings: { showSettings = true },
                onSetupCallbacks: setupCallbacks
            )
            .onGeometryChangeCompat(for: Bool.self) { window in
                window.size.width > window.size.height
            } action: { isLandscape in
                splitState.isLandscape = isLandscape
            }
            .ignoresSafeArea()
            .modifier(TerminalToolbarBehavior(allowsVertical: splitState.isLandscape))
            .background {
                if isRunning {
                    TerminalKeyboardShortcuts(
                        onNewSession: { sessionManager.addSession() },
                        onCloseSession: {
                            if let id = sessionManager.activeSessionID {
                                sessionManager.closeSession(id: id)
                            }
                        },
                        onPreviousSession: { sessionManager.selectAdjacentSession(offset: -1) },
                        onNextSession: { sessionManager.selectAdjacentSession(offset: 1) },
                        onOpenSettings: { showSettings = true },
                        onFind: { sessionManager.activeSession?.search.present() },
                        onFindNext: { sessionManager.activeSession?.search.navigate(.older) },
                        onFindPrevious: { sessionManager.activeSession?.search.navigate(.newer) }
                    )
                }
            }
            .alert(
                "Paste Potentially Unsafe Text?",
                isPresented: Binding {
                    pendingPaste != nil
                } set: { isPresented in
                    if !isPresented {
                        pendingPaste = nil
                    }
                },
                presenting: pendingPaste
            ) { request in
                Button("Paste") {
                    request.respond(allow: true)
                }
                Button("Cancel", role: .cancel) {
                    request.respond(allow: false)
                }
            } message: { _ in
                Text("This text contains line breaks and may run commands as soon as it is pasted.")
            }
            .alert("No Notification Access", isPresented: Perception.Bindable(sessionManager).isNotificationAccessDenied) {
                Button("Open Settings") {
                    let url = URL(string: UIApplication.openSettingsURLString)!
                    UIApplication.shared.open(url) { opened in
                        if !opened {
                            let failure = TerminalFailure(errorDescription: "UIApplication.open(\(url.absoluteString)) returned false")
                            AlertState.report(String(localized: "Couldn’t Open URL"), error: failure)
                        }
                    }
                }
                Button("OK", role: .cancel) {}
            } message: {
                Text("Allow notifications in Settings to receive alerts from programs in the terminal.")
            }
            .onChangeCompat(of: isModalPresented || isPresentingAlert, initial: true) { isPresented in
                splitState.isModalPresented = isPresented
            }
            .onChangeCompat(of: showSettings ? nil : sessionManager.configurationIssue, initial: true) { issue in
                guard let issue else { return }
                sessionManager.configurationIssue = nil
                AlertState.report(String(localized: "Ghostty Configuration"), error: TerminalFailure(errorDescription: issue))
            }
            .onChangeCompat(of: isRunning) { isRunning in
                if !isRunning {
                    splitState.sheet = nil
                }
            }
            .onChangeCompat(of: sessionManager.sessions.isEmpty) { isEmpty in
                guard isEmpty else { return }
                switch sessionManager.services.system.state {
                case .booting, .running, .shuttingDown, .failed:
                    sessionManager.ensureInitialSession()
                default:
                    break
                }
            }
            .onAppear {
                sessionManager.ensureInitialSession()
            }
        }
    }

    private func setupCallbacks(for session: TerminalSession) {
        let system = sessionManager.services.system
        session.extras.onOpenURL = { urlString, _ in
            guard let url = URL(string: urlString) else {
                AlertState.report(String(localized: "Couldn’t Open URL"), error: URLError(.badURL, userInfo: [
                    NSDebugDescriptionErrorKey: "URL(string:) could not parse the terminal link (\(urlString.utf8.count) bytes)",
                ]))
                return
            }
            system.pendingOpenURL = url
        }
        session.extras.onPasteConfirmation = { request in
            pendingPaste = request
        }
        session.extras.onCommandKey = { key, modifiers in
            guard system.state == .running else { return false }
            if modifiers == [.command, .shift] {
                guard key == "g" else { return false }
                session.search.navigate(.newer)
                return true
            }
            switch key {
            case "n", "t":
                sessionManager.addSession()
                return true
            case "w":
                sessionManager.closeSession(id: session.id)
                return true
            case ",":
                showSettings = true
                return true
            case "f":
                session.search.present()
                return true
            case "g":
                session.search.navigate(.older)
                return true
            case "e":
                return session.state.performBindingAction("search_selection")
            case "1", "2", "3", "4", "5", "6", "7", "8", "9":
                sessionManager.selectSession(at: Int(key)! - 1)
                return true
            default:
                return false
            }
        }
    }
}

@Perceptible
private final class TerminalSplitPresentationState {
    enum Sheet: Identifiable {
        case shortcuts
        case network
        case usb
        case mount
        #if DEBUG || SIDELOAD
            case xcode
        #endif

        var id: Self { self }
    }

    var sheet: Sheet?
    var isLandscape = false
    var isSidebarOverlayVisible = false
    var isSidebarVisible = false
    var isModalPresented = true
    var isSessionAlertPresented = false
    @PerceptionIgnored weak var splitViewController: UISplitViewController?

    var isTerminalInputActive: Bool {
        !isSidebarOverlayVisible && !isModalPresented && sheet == nil
            && !isSessionAlertPresented && !ModalPresentations.terminal.isPresented
    }

    var window: UIWindow? {
        splitViewController?.view.window
    }

    func hideKeyboard() {
        splitViewController?.view.endEditing(true)
    }
}

private struct TerminalSplitViewRepresentable: UIViewControllerRepresentable {
    let sessionManager: TerminalSessionManager
    let splitState: TerminalSplitPresentationState
    let actualHorizontalSizeClass: UserInterfaceSizeClass?
    let isRunning: Bool
    let onOpenSettings: () -> Void
    let onSetupCallbacks: (TerminalSession) -> Void

    #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
        @Environment(StoreScreenshotLocalization.self) private var screenshotLocalization
    #endif

    func makeCoordinator() -> Coordinator {
        Coordinator(splitState: splitState)
    }

    func makeUIViewController(context: Context) -> UIViewController {
        let splitViewController = UISplitViewController(style: .doubleColumn)
        splitViewController.delegate = context.coordinator
        splitViewController.primaryBackgroundStyle = .sidebar
        splitViewController.preferredDisplayMode = .secondaryOnly
        splitViewController.minimumPrimaryColumnWidth = 260
        splitViewController.preferredPrimaryColumnWidth = 320
        splitViewController.maximumPrimaryColumnWidth = 320

        let coordinator = context.coordinator
        let presentSheet = { (sheet: TerminalSplitPresentationState.Sheet) in
            coordinator.hideSidebarIfOverlay()
            sessionManager.activeSession?.surfaceView.endEditing(true)
            coordinator.splitState.sheet = sheet
        }
        let primaryHosting = UIHostingController(
            rootView: TerminalSidebarView(
                sessionManager: sessionManager,
                showsHideButton: { splitState.isSidebarOverlayVisible },
                onHideSidebar: { coordinator.splitViewController?.hide(.primary) },
                onSelectSession: { coordinator.hideSidebarIfOverlay() },
                onManageShortcuts: { presentSheet(.shortcuts) }
            )
            #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
            .modifier(StoreScreenshotLocaleModifier(localization: screenshotLocalization))
            #endif
        )
        primaryHosting.view.backgroundColor = .clear
        if #available(iOS 16.4, *) {
            primaryHosting.safeAreaRegions = .container
        }
        let secondaryHosting = UIHostingController(
            rootView: TerminalDetailView(
                sessionManager: sessionManager,
                splitState: splitState,
                onToggleSidebar: { coordinator.toggleSidebar() },
                onAdd: { coordinator.hideSidebarIfOverlay() },
                presentSheet: presentSheet,
                onOpenSettings: onOpenSettings,
                onSetupCallbacks: onSetupCallbacks
            )
            #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
            .modifier(StoreScreenshotLocaleModifier(localization: screenshotLocalization))
            #endif
        )

        coordinator.splitViewController = splitViewController
        coordinator.secondaryHosting = secondaryHosting

        splitViewController.setViewController(primaryHosting, for: .primary)
        if #unavailable(iOS 26.0) {
            primaryHosting.navigationController?.view.backgroundColor = .secondarySystemBackground
        }
        if #available(iOS 17, *) {
            splitViewController.setViewController(secondaryHosting, for: .secondary)
            return splitViewController
        }
        splitViewController.setViewController(UINavigationController(rootViewController: secondaryHosting), for: .secondary)
        let container = UIViewController()
        container.addChild(splitViewController)
        splitViewController.view.frame = container.view.bounds
        splitViewController.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.view.addSubview(splitViewController.view)
        splitViewController.didMove(toParent: container)
        return container
    }

    func updateUIViewController(_: UIViewController, context: Context) {
        let splitViewController = context.coordinator.splitViewController!
        #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
            let isRTL = context.environment.layoutDirection == .rightToLeft
            splitViewController.view.semanticContentAttribute = isRTL ? .forceRightToLeft : .forceLeftToRight
            if #available(iOS 17, *) {
                splitViewController.traitOverrides.layoutDirection = isRTL ? .rightToLeft : .leftToRight
            }
        #endif
        applyLayoutBehavior(to: splitViewController, coordinator: context.coordinator)
        applyRunningState(to: splitViewController)
    }

    private func applyRunningState(to splitViewController: UISplitViewController) {
        if splitViewController.presentsWithGesture != isRunning {
            splitViewController.presentsWithGesture = isRunning
        }
        let buttonVisibility: UISplitViewController.DisplayModeButtonVisibility =
            isRunning && ToolbarSymbolLabel.usesSystemStyle ? .always : .never
        if splitViewController.displayModeButtonVisibility != buttonVisibility {
            splitViewController.displayModeButtonVisibility = buttonVisibility
        }
        if !isRunning, splitViewController.displayMode != .secondaryOnly {
            splitViewController.hide(.primary)
        }
    }

    private func applyLayoutBehavior(to splitViewController: UISplitViewController, coordinator: Coordinator) {
        let isCompact = actualHorizontalSizeClass == .compact
        guard coordinator.lastIsCompact != isCompact else { return }
        coordinator.lastIsCompact = isCompact

        if #available(iOS 17, *) {
            if isCompact {
                splitViewController.traitOverrides.horizontalSizeClass = .regular
                splitViewController.preferredSplitBehavior = .overlay
                coordinator.secondaryHosting?.traitOverrides.horizontalSizeClass = .compact
            } else {
                splitViewController.traitOverrides.remove(UITraitHorizontalSizeClass.self)
                splitViewController.preferredSplitBehavior = .automatic
                coordinator.secondaryHosting?.traitOverrides.remove(UITraitHorizontalSizeClass.self)
            }
        } else {
            let secondaryHosting = coordinator.secondaryHosting!
            splitViewController.parent!.setOverrideTraitCollection(
                isCompact ? UITraitCollection(horizontalSizeClass: .regular) : nil,
                forChild: splitViewController
            )
            splitViewController.preferredSplitBehavior = isCompact ? .overlay : .automatic
            secondaryHosting.navigationController!.setOverrideTraitCollection(
                isCompact ? UITraitCollection(horizontalSizeClass: .compact) : nil,
                forChild: secondaryHosting
            )
        }
    }

    final class Coordinator: NSObject, UISplitViewControllerDelegate {
        let splitState: TerminalSplitPresentationState
        weak var splitViewController: UISplitViewController?
        weak var secondaryHosting: UIViewController?
        var lastIsCompact: Bool?

        init(splitState: TerminalSplitPresentationState) {
            self.splitState = splitState
        }

        func toggleSidebar() {
            guard let svc = splitViewController else { return }
            if splitState.isSidebarVisible {
                svc.hide(.primary)
            } else {
                svc.show(.primary)
            }
        }

        func hideSidebarIfOverlay() {
            guard let svc = splitViewController, svc.splitBehavior == .overlay else { return }
            svc.hide(.primary)
        }

        func splitViewController(
            _: UISplitViewController,
            willChangeTo displayMode: UISplitViewController.DisplayMode
        ) {
            splitState.isSidebarOverlayVisible = (displayMode == .oneOverSecondary || displayMode == .twoOverSecondary)
            splitState.isSidebarVisible = displayMode != .secondaryOnly
        }

        func splitViewController(_ svc: UISplitViewController, willShow column: UISplitViewController.Column) {
            if column == .primary, svc.splitBehavior == .overlay {
                splitState.isSidebarOverlayVisible = true
            }
        }

        func splitViewController(_ svc: UISplitViewController, willHide column: UISplitViewController.Column) {
            if column == .primary, svc.splitBehavior == .overlay {
                splitState.isSidebarOverlayVisible = false
            }
        }
    }
}

private struct TerminalDetailView: View {
    let sessionManager: TerminalSessionManager
    let splitState: TerminalSplitPresentationState
    let onToggleSidebar: () -> Void
    let onAdd: () -> Void
    let presentSheet: (TerminalSplitPresentationState.Sheet) -> Void
    let onOpenSettings: () -> Void
    let onSetupCallbacks: (TerminalSession) -> Void

    @Environment(\.supportsVerticalToolbar) private var supportsVerticalToolbar
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var usesVerticalToolbar: Bool {
        splitState.isLandscape && supportsVerticalToolbar
    }

    var body: some View {
        WithPerceptionTracking {
            let isRunning = sessionManager.services.system.state == .running
            GeometryReader { column in
                WithPerceptionTracking {
                    if #available(iOS 16, *) {
                        terminalContent
                            .toolbar { toolbar(columnWidth: column.size.width, isRunning: isRunning) }
                    } else {
                        terminalContent
                            .toolbar { legacyToolbar(columnWidth: column.size.width, isRunning: isRunning) }
                    }
                }
            }
            .navigationTitle(isRunning && horizontalSizeClass == .regular ? "" : (sessionManager.activeSession?.title ?? ""))
            .navigationBarTitleDisplayMode(.inline)
            .modifier(TerminalToolbarBehavior(allowsVertical: splitState.isLandscape))
            .sheet(item: Perception.Bindable(splitState).sheet) { sheet in
                Group {
                    switch sheet {
                    case .shortcuts:
                        NavigationStackCompat {
                            ManageShortcutsView(services: sessionManager.services)
                        }
                    case .network:
                        NetworkPanel(monitor: sessionManager.services.system.network)
                    case .usb:
                        USBPanel(monitor: sessionManager.services.system.usb)
                    case .mount:
                        MountPanel()
                            .environment(sessionManager.services.hostMounts)
                    #if DEBUG || SIDELOAD
                        case .xcode:
                            XcodePanel(store: sessionManager.services.xcode) { installation in
                                splitState.sheet = nil
                                let session = sessionManager.addSession(initialInput: installation.command + "\r")
                                session.preparedXcodeInstallation = installation
                            }
                    #endif
                    }
                }
                .presentationDetentsCompat([.large], dragIndicator: .visible)
            }
            #if DEBUG || SIDELOAD
            .alert(
                "Install \(sessionManager.pendingToolInstallation?.package ?? "")?",
                isPresented: Binding {
                    sessionManager.pendingToolInstallation != nil
                } set: { presented in
                    if !presented {
                        sessionManager.pendingToolInstallation = nil
                    }
                },
                presenting: sessionManager.pendingToolInstallation
            ) { request in
                if let shortcut = request.shortcut {
                    Button("Install") { sessionManager.addSession(shortcut: shortcut) }
                } else {
                    Button("Continue") { presentSheet(.xcode) }
                }
                Button("Cancel", role: .cancel) {}
            } message: { request in
                Text("“\(request.command)” requires \(request.package).")
            }
            #endif
        }
    }

    private var terminalContent: some View {
        ZStack {
            ForEach(sessionManager.sessions) { session in
                WithPerceptionTracking {
                    let isSelected = session.id == sessionManager.activeSessionID
                    TerminalSessionContentView(
                        session: session,
                        isActive: isSelected && splitState.isTerminalInputActive && session.phase == .running && !session.search.isEditing,
                        isVisible: isSelected
                    ) {
                        sessionManager.closeSession(id: session.id)
                    }
                    .opacity(isSelected ? 1 : 0)
                    .zIndex(isSelected ? 1 : 0)
                    .allowsHitTesting(isSelected)
                    .onAppear {
                        onSetupCallbacks(session)
                    }
                    .onChangeCompat(of: isSelected, initial: true) { isSelected in
                        session.search.setSurfaceActive(isSelected)
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if horizontalSizeClass != .regular, let session = sessionManager.activeSession {
                FindDock(search: session.search, isFloating: false)
                    .id(session.id)
            }
        }
        .overlay {
            if horizontalSizeClass == .regular, let session = sessionManager.activeSession {
                FindDock(search: session.search, isFloating: true)
                    .id(session.id)
            }
        }
    }

    @available(iOS 16, *)
    @ToolbarContentBuilder
    private func toolbar(columnWidth: CGFloat, isRunning: Bool) -> some ToolbarContent {
        if isRunning {
            if !ToolbarSymbolLabel.usesSystemStyle {
                ToolbarItem(placement: .navigationBarLeading) {
                    sidebarToggle
                }
            }
            if #available(iOS 27.1, *), usesVerticalToolbar {
                if horizontalSizeClass == .regular, splitState.isTerminalInputActive,
                   let keyboardFrame = SoftwareKeyboardTracker.shared.frame, let session = sessionManager.activeSession
                {
                    let showsMenu = fitsKeyboardMenu(above: keyboardFrame, in: session.surfaceView.window)
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        if showsMenu {
                            moreMenu
                                .menuOrder(.fixed)
                        }
                        Button("Hide Keyboard", systemImage: "keyboard.chevron.compact.down", action: session.surfaceView.hideKeyboard)
                    }
                    .axisBehavior(.verticalPreferred)
                } else {
                    verticalActions
                }
            } else {
                ToolbarItem(placement: .navigationBarTrailing) {
                    moreMenu
                        .menuOrder(.fixed)
                }
            }
            if horizontalSizeClass == .regular {
                let tabBar = TerminalTabBar(
                    sessionManager: sessionManager,
                    showsActiveSessionOnly: splitState.isSidebarVisible,
                    columnWidth: columnWidth
                )
                if #available(iOS 27.1, *) {
                    ToolbarItem(placement: .principal) { tabBar }
                        .sharedBackgroundVisibility(.hidden)
                        .axisBehavior(.horizontalOnly)
                } else if #available(iOS 26.0, *) {
                    ToolbarItem(placement: .principal) { tabBar }
                        .sharedBackgroundVisibility(.hidden)
                } else {
                    ToolbarItem(placement: .principal) { tabBar }
                }
            }
        }
    }

    @available(iOS 27.1, *)
    private func fitsKeyboardMenu(above keyboardFrame: CGRect, in window: UIWindow?) -> Bool {
        guard let window, let scene = window.windowScene else { return false }
        let region: UIView.LayoutRegion = if #available(iOS 27.2, *) {
            .bar(onEdge: .trailing)
        } else {
            .bar(onEdge: .trailing, extent: 48)
        }
        let bar = window.bounds.inset(by: window.edgeInsets(for: region))
        let keyboardTop = window.convert(keyboardFrame, from: scene.screen.coordinateSpace).minY
        // A two-item vertical group needs 4 pt between buttons and 8 pt clear of the keyboard.
        return keyboardTop - bar.minY >= 2 * bar.width + 12
    }

    @ToolbarContentBuilder
    private func legacyToolbar(columnWidth: CGFloat, isRunning: Bool) -> some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarLeading) {
            if isRunning {
                sidebarToggle
            }
        }
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            if isRunning {
                moreMenu
            }
        }
        ToolbarItemGroup(placement: .principal) {
            if isRunning, horizontalSizeClass == .regular {
                TerminalTabBar(
                    sessionManager: sessionManager,
                    showsActiveSessionOnly: splitState.isSidebarVisible,
                    columnWidth: columnWidth
                )
            }
        }
    }

    private var sidebarToggle: some View {
        Button(action: onToggleSidebar) {
            ToolbarSymbolLabel(
                title: splitState.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar",
                symbol: "sidebar.leading"
            )
        }
        .toolbarSymbolTint()
    }

    @available(iOS 27.1, *)
    @ToolbarContentBuilder
    private var verticalActions: some ToolbarContent {
        let system = sessionManager.services.system
        let needsMigration = sessionManager.services.containers.needsFileSystemMigration
        ToolbarItemGroup(placement: .topBarTrailing) {
            NewSessionMenu(sessionManager: sessionManager, onAdd: onAdd) {
                presentSheet(.shortcuts)
            }
            .menuOrder(.fixed)
            Button {
                presentSheet(.network)
            } label: {
                Label("Network", systemImage: "network")
            }
            .badge(system.network.hasNewPorts ? Text("") : nil)
            Button {
                presentSheet(.usb)
            } label: {
                Label("USB", systemImage: "cable.connector")
            }
            .badge(system.usb.hasNewDevices ? Text("") : nil)
            Menu {
                Section {
                    findAndSettings
                }
                Section("Management") {
                    mountAndXcode
                }
                powerSection
            } label: {
                Label("More", systemImage: "ellipsis")
            }
            .badge(needsMigration ? Text("") : nil)
            .menuOrder(.fixed)
        }
        .axisBehavior(.verticalPreferred)
    }

    private var moreMenu: some View {
        WithPerceptionTracking {
            let system = sessionManager.services.system
            let hasNewPorts = system.network.hasNewPorts
            let hasNewDevices = system.usb.hasNewDevices
            let needsMigration = sessionManager.services.containers.needsFileSystemMigration
            Menu {
                Section("New") {
                    NewSessionMenuItems(sessionManager: sessionManager, onAdd: onAdd)
                }
                Section {
                    Button {
                        presentSheet(.shortcuts)
                    } label: {
                        Label("Manage Shortcuts", systemImage: "slider.horizontal.3")
                    }
                    findAndSettings
                }
                Section("Management") {
                    Button {
                        presentSheet(.network)
                    } label: {
                        Label("Network", systemImage: "network")
                        if hasNewPorts {
                            Text("New Ports")
                        }
                    }
                    Button {
                        presentSheet(.usb)
                    } label: {
                        Label("USB", systemImage: "cable.connector")
                        if hasNewDevices {
                            Text("New Devices")
                        }
                    }
                    mountAndXcode
                }
                powerSection
            } label: {
                ToolbarSymbolLabel(title: "More", symbol: "ellipsis")
            }
            .toolbarSymbolTint()
            .badge(needsMigration ? Text("") : nil)
        }
    }

    private var mountAndXcode: some View {
        WithPerceptionTracking {
            Button {
                presentSheet(.mount)
            } label: {
                Label("Mount", systemImage: "folder")
            }
            #if DEBUG || SIDELOAD
                let xcode = sessionManager.services.xcode
                if xcode.isAvailable {
                    Button {
                        presentSheet(.xcode)
                    } label: {
                        Label {
                            Text(verbatim: "Xcode")
                        } icon: {
                            Image(systemName: "hammer")
                        }
                    }
                }
            #endif
        }
    }

    @ViewBuilder
    private var findAndSettings: some View {
        let needsMigration = sessionManager.services.containers.needsFileSystemMigration
        Button {
            sessionManager.activeSession?.search.present()
        } label: {
            Label("Find", systemImage: "magnifyingglass")
        }
        Button(action: onOpenSettings) {
            Label("Settings", systemImage: "gearshape")
            if needsMigration {
                Text("Needs Migration")
            }
        }
    }

    private var powerSection: some View {
        let system = sessionManager.services.system
        return Section("Power") {
            Button(action: system.shutDown) {
                Label("Poweroff", systemImage: "power")
            }
            Button {
                system.restart()
            } label: {
                Label("Reboot", systemImage: "arrow.clockwise")
            }
        }
    }
}

private extension EnvironmentValues {
    var supportsVerticalToolbar: Bool {
        if #available(iOS 27.1, *) {
            return toolbarVerticalEdge != nil
        }
        return false
    }
}

private struct TerminalToolbarBehavior: ViewModifier {
    let allowsVertical: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content
                .toolbarVerticalBehavior(allowsVertical ? .automatic : .disabled)
                .toolbarMinimizationBehavior(.never, for: .navigationBar)
        } else {
            content
        }
    }
}

private struct TerminalKeyboardShortcuts: View {
    let onNewSession: () -> Void
    let onCloseSession: () -> Void
    let onPreviousSession: () -> Void
    let onNextSession: () -> Void
    let onOpenSettings: () -> Void
    let onFind: () -> Void
    let onFindNext: () -> Void
    let onFindPrevious: () -> Void

    var body: some View {
        Group {
            Button("New Session", action: onNewSession)
                .keyboardShortcut("n", modifiers: .command)
            Button("New Tab", action: onNewSession)
                .keyboardShortcut("t", modifiers: .command)
            Button("Close Session", action: onCloseSession)
                .keyboardShortcut("w", modifiers: .command)
            Button("Previous Session", action: onPreviousSession)
                .keyboardShortcut("[", modifiers: [.command, .shift])
            Button("Next Session", action: onNextSession)
                .keyboardShortcut("]", modifiers: [.command, .shift])
            Button("Settings", action: onOpenSettings)
                .keyboardShortcut(",", modifiers: .command)
            Button("Find", action: onFind)
                .keyboardShortcut("f", modifiers: .command)
            Button("Find Next", action: onFindNext)
                .keyboardShortcut("g", modifiers: .command)
            Button("Find Previous", action: onFindPrevious)
                .keyboardShortcut("g", modifiers: [.command, .shift])
        }
        .opacity(0)
        .frame(width: 0, height: 0)
        .accessibilityHidden(true)
    }
}
