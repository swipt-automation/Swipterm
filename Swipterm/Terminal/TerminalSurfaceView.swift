import Combine
import GameController
import GhosttyTerminal
import Perception
import SwiftUI
import UIKit

extension UIView {
    var isCoveredByModalPresentation: Bool {
        let root = window?.rootViewController
        var responder = next
        while let current = responder, !(current is UIViewController) {
            responder = current.next
        }
        var controller = responder as? UIViewController ?? root
        while let current = controller {
            if let presented = current.presentedViewController, !presented.isBeingDismissed {
                return true
            }
            if current === root { break }
            controller = current.parent ?? root
        }
        return false
    }
}

struct TerminalSurfaceView: View {
    private let externalSurfaceView: SurfaceView?
    private let state: TerminalViewState
    private let delegate: TerminalExtras?
    private let pasteStaging: HostPasteStaging?
    private let onCommandKey: ((String, UIKeyModifierFlags) -> Bool)?
    private let isSessionSurface: Bool
    let isActive: Bool
    let isVisible: Bool

    @Environment(\.colorScheme) private var colorScheme

    init(
        surfaceView: SurfaceView,
        state: TerminalViewState,
        isActive: Bool,
        isVisible: Bool
    ) {
        externalSurfaceView = surfaceView
        self.state = state
        delegate = nil
        pasteStaging = nil
        onCommandKey = nil
        isSessionSurface = false
        self.isActive = isActive
        self.isVisible = isVisible
    }

    init(
        session: TerminalSession,
        isActive: Bool,
        isVisible: Bool,
        onCommandKey: ((String, UIKeyModifierFlags) -> Bool)? = nil
    ) {
        externalSurfaceView = nil
        state = session.state
        delegate = session.extras
        pasteStaging = session.services.pasteStaging
        self.onCommandKey = onCommandKey
        isSessionSurface = true
        self.isActive = isActive
        self.isVisible = isVisible
    }

    var body: some View {
        Representable(
            externalSurfaceView: externalSurfaceView,
            state: state,
            delegate: delegate,
            pasteStaging: pasteStaging,
            onCommandKey: onCommandKey,
            isSessionSurface: isSessionSurface,
            isActive: isActive,
            isVisible: isVisible
        )
        .onChangeCompat(of: colorScheme, initial: true) { colorScheme in
            let previousIssue = state.controller.lastConfigurationIssue
            state.adopt(colorScheme: colorScheme)
            if let issue = state.controller.lastConfigurationIssue, issue != previousIssue {
                AlertState.report(String(localized: "Ghostty Configuration"), error: TerminalFailure(errorDescription: issue))
            }
        }
    }

    private struct Representable: UIViewRepresentable {
        let externalSurfaceView: SurfaceView?
        let state: TerminalViewState
        let delegate: TerminalExtras?
        let pasteStaging: HostPasteStaging?
        let onCommandKey: ((String, UIKeyModifierFlags) -> Bool)?
        let isSessionSurface: Bool
        let isActive: Bool
        let isVisible: Bool

        func makeUIView(context _: Context) -> HostContainerView {
            let host = HostContainerView()
            _ = host.resolveSurface(
                external: externalSurfaceView,
                state: state,
                delegate: delegate,
                pasteStaging: pasteStaging,
                onCommandKey: onCommandKey,
                isSessionSurface: isSessionSurface
            )
            return host
        }

        func updateUIView(_ host: HostContainerView, context _: Context) {
            let surfaceView = host.resolveSurface(
                external: externalSurfaceView,
                state: state,
                delegate: delegate,
                pasteStaging: pasteStaging,
                onCommandKey: onCommandKey,
                isSessionSurface: isSessionSurface
            )
            surfaceView.setSurfaceVisible(isVisible)
            surfaceView.syncFocus(isActive: isActive && isVisible)
        }

        static func dismantleUIView(_ host: HostContainerView, coordinator _: ()) {
            host.detachIfOwned()
        }
    }

    final class HostContainerView: UIView {
        private weak var attachedSurface: SurfaceView?
        private var ownedSurface: SurfaceView?

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .clear
            isOpaque = false
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        func resolveSurface(
            external: SurfaceView?,
            state: TerminalViewState,
            delegate: TerminalExtras?,
            pasteStaging: HostPasteStaging?,
            onCommandKey: ((String, UIKeyModifierFlags) -> Bool)?,
            isSessionSurface: Bool
        ) -> SurfaceView {
            if let external {
                attach(external)
                return external
            }
            let surface: SurfaceView
            if let existing = ownedSurface {
                surface = existing
            } else {
                let created = SurfaceView(state: state, delegate: delegate!)
                #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
                    if isSessionSurface {
                        created.accessibilityIdentifier = "store-screenshot-terminal"
                        created.isAccessibilityElement = true
                    }
                #endif
                ownedSurface = created
                surface = created
            }
            surface.pasteStaging = pasteStaging
            surface.onCommandKey = onCommandKey
            surface.configuration = state.configuration
            attach(surface)
            return surface
        }

        func attach(_ surface: SurfaceView) {
            guard surface.superview !== self else {
                attachedSurface = surface
                return
            }
            surface.removeFromSuperview()
            surface.translatesAutoresizingMaskIntoConstraints = false
            addSubview(surface)
            NSLayoutConstraint.activate([
                surface.leadingAnchor.constraint(equalTo: leadingAnchor),
                surface.trailingAnchor.constraint(equalTo: trailingAnchor),
                surface.topAnchor.constraint(equalTo: topAnchor),
                surface.bottomAnchor.constraint(equalTo: bottomAnchor),
            ])
            attachedSurface = surface
        }

        func detachIfOwned() {
            if let owned = ownedSurface {
                owned.pasteStaging = nil
                owned.onCommandKey = nil
                owned.setSurfaceVisible(false)
                owned.syncFocus(isActive: false)
                if owned.superview === self {
                    owned.removeFromSuperview()
                }
                ownedSurface = nil
            } else if let surface = attachedSurface, surface.superview === self {
                surface.setSurfaceVisible(false)
                surface.removeFromSuperview()
            }
            attachedSurface = nil
        }
    }

    final class SurfaceView: UITerminalView {
        private static let accessoryPasteActionID = UIAction.Identifier("swipterm.accessory.paste")
        private static let accessoryArrowDownActionID = UIAction.Identifier("swipterm.accessory.arrowDown")
        private static let accessoryPreKeyActionID = UIAction.Identifier("swipterm.accessory.preKey")
        private static let accessoryPostKeyActionID = UIAction.Identifier("swipterm.accessory.postKey")
        private static let touchPasteActionID = UIAction.Identifier("terminal.paste")
        private static let documentAnchorLength = 1
        private static let modifierKeyCodes: Set<UIKeyboardHIDUsage> = [
            .keyboardLeftControl, .keyboardRightControl,
            .keyboardLeftShift, .keyboardRightShift,
            .keyboardLeftAlt, .keyboardRightAlt,
            .keyboardLeftGUI, .keyboardRightGUI,
            .keyboardCapsLock,
        ]
        private static let modifierAccessoryLabels: Set<String> = Set([
            TerminalInputAccessoryItem.ctrl.title,
            TerminalInputAccessoryItem.alt.title,
            TerminalInputAccessoryItem.command.title,
        ].compactMap(\.self))
        private static let arrowAccessoryKeys: [String: TerminalKey] = Dictionary(uniqueKeysWithValues: [
            (TerminalInputAccessoryItem.arrowLeft.title, TerminalKey.arrowLeft),
            (TerminalInputAccessoryItem.arrowUp.title, TerminalKey.arrowUp),
            (TerminalInputAccessoryItem.arrowDown.title, TerminalKey.arrowDown),
            (TerminalInputAccessoryItem.arrowRight.title, TerminalKey.arrowRight),
        ].compactMap { title, key in title.map { ($0, key) } })

        var pasteStaging: HostPasteStaging?
        var onCommandKey: ((String, UIKeyModifierFlags) -> Bool)?

        fileprivate var acceptsPaste: Bool {
            isInputActive && pasteStaging != nil
        }

        private var cancellables: Set<AnyCancellable> = []
        private var interceptedPresses: Set<UIPress> = []
        private var isInputActive = false
        private var needsFocusSync = false
        private var lastDirectTapPoint: CGPoint?
        private var accessoryArrowRepeatTask: Task<Void, Never>?
        private var accessoryArrowDidRepeat = false
        private var floatingCursorAnchor: CGPoint?
        private var floatingCursorModifiers: TerminalInputModifiers?
        private var floatingCursorDidMove = false
        private lazy var dropHandler = SurfaceDropDelegate(surfaceView: self)

        private weak var systemInputDelegate: (any UITextInputDelegate)?
        private let superInputDelegate = SuperInputDelegate()
        private var isRoutingToSuperInput = false
        private var document = "\n"
        private var markedRange: NSRange?
        private var selection = NSRange(location: 1, length: 0)
        private var typedText = ""

        init(state: TerminalViewState, delegate: TerminalExtras) {
            super.init(frame: .zero)
            _ = SoftwareKeyboardTracker.shared
            for interaction in interactions where interaction is UIDropInteraction {
                removeInteraction(interaction)
            }
            addInteraction(UIDropInteraction(delegate: dropHandler))
            NotificationCenter.default.addObserver(self, selector: #selector(hardwareKeyboardDidChange), name: .GCKeyboardDidConnect, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(hardwareKeyboardDidChange), name: .GCKeyboardDidDisconnect, object: nil)
            controller = state.controller
            configuration = state.configuration
            self.delegate = delegate
            state.$configuration
                .sink { [weak self] options in
                    self?.configuration = options
                }
                .store(in: &cancellables)
        }

        @available(*, unavailable)
        required init?(coder _: NSCoder) {
            fatalError()
        }

        func syncFocus(isActive: Bool) {
            let active = isActive && !isCoveredByModalPresentation
            guard isInputActive != active || (!active && isFirstResponder) else { return }
            isInputActive = active
            needsFocusSync = true
            guard window != nil else { return }
            applyPendingFocusSync()
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            if newWindow == nil {
                accessoryArrowRepeatTask?.cancel()
                accessoryArrowRepeatTask = nil
                accessoryArrowDidRepeat = false
                floatingCursorAnchor = nil
                floatingCursorModifiers = nil
                floatingCursorDidMove = false
                if isInputActive, isFirstResponder {
                    needsFocusSync = true
                }
            }
            super.willMove(toWindow: newWindow)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard window != nil else { return }
            if isCoveredByModalPresentation {
                syncFocus(isActive: false)
            } else if needsFocusSync {
                applyPendingFocusSync()
            }
        }

        private func applyPendingFocusSync() {
            // A keyboard hide posted while SwiftUI is updating the hosting view leaves that view laid out
            // with the old keyboard height as a fixed bottom edge, which ignoresSafeArea cannot extend past.
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil, needsFocusSync else { return }
                needsFocusSync = false
                if isCoveredByModalPresentation {
                    isInputActive = false
                }
                guard isInputActive != isFirstResponder else { return }
                _ = isInputActive ? becomeFirstResponder() : resignFirstResponder()
            }
        }

        override var canBecomeFirstResponder: Bool {
            isInputActive && !isCoveredByModalPresentation && super.canBecomeFirstResponder
        }

        override func resignFirstResponder() -> Bool {
            let resigned = super.resignFirstResponder()
            if resigned {
                if window != nil {
                    needsFocusSync = false
                }
                accessoryArrowRepeatTask?.cancel()
                accessoryArrowRepeatTask = nil
                accessoryArrowDidRepeat = false
                floatingCursorAnchor = nil
                floatingCursorModifiers = nil
                floatingCursorDidMove = false
                dropTypedText()
            }
            return resigned
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if touches.contains(where: { $0.type == .indirectPointer }) {
                forgetTypedText()
            }
            if (event?.touches(for: self) ?? touches).count == 1,
               let touch = touches.first,
               touch.type == .direct
            {
                lastDirectTapPoint = touch.location(in: self)
            } else {
                lastDirectTapPoint = nil
            }
            super.touchesBegan(touches, with: event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if lastDirectTapPoint != nil,
               (event?.touches(for: self) ?? touches).count == 1,
               let touch = touches.first,
               touch.type == .direct
            {
                lastDirectTapPoint = touch.location(in: self)
            } else {
                lastDirectTapPoint = nil
            }
            super.touchesEnded(touches, with: event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            lastDirectTapPoint = nil
            super.touchesCancelled(touches, with: event)
        }

        override func toggleSoftwareKeyboard() {
            guard isInputActive, !isCoveredByModalPresentation else { return }
            forgetTypedText()
            let tapPoint = lastDirectTapPoint
            lastDirectTapPoint = nil
            let isKeyboardVisible = isFirstResponder && SoftwareKeyboardTracker.shared.isOnScreen
            if isMouseCaptured, let tapPoint {
                let caret = super.caretRect(for: super.beginningOfDocument)
                let isOnCaretRow: Bool = if caret.height > 0,
                                            let tapCell = viewportCell(at: tapPoint),
                                            let caretCell = viewportCell(at: CGPoint(x: caret.midX, y: caret.midY))
                {
                    tapCell.row == caretCell.row
                } else {
                    caret.height > 0 && tapPoint.y >= caret.minY && tapPoint.y <= caret.maxY
                }
                if isOnCaretRow {
                    if !isKeyboardVisible {
                        setSoftwareKeyboardVisible(true)
                    }
                    return
                }
            }
            setSoftwareKeyboardVisible(!isKeyboardVisible)
        }

        private func setSoftwareKeyboardVisible(_ visible: Bool) {
            if visible {
                if !isFirstResponder {
                    _ = becomeFirstResponder()
                } else if !SoftwareKeyboardTracker.shared.isOnScreen, GCKeyboard.coalesced == nil {
                    _ = resignFirstResponder()
                    _ = becomeFirstResponder()
                }
            } else if isFirstResponder {
                _ = resignFirstResponder()
            }
        }

        override var inputAccessoryItems: [TerminalInputAccessoryItem] {
            didSet {
                if let bar = super.inputAccessoryView {
                    rebindAccessoryButtons(in: bar)
                }
            }
        }

        override var inputAccessoryView: UIView? {
            if GCKeyboard.coalesced != nil {
                return nil
            }
            let bar = super.inputAccessoryView
            if let bar {
                rebindAccessoryButtons(in: bar)
            }
            return bar
        }

        @objc private func hardwareKeyboardDidChange() {
            reloadInputViews()
        }

        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            if action == #selector(paste(_:)) {
                return acceptsPaste && HostPasteStaging.hasPasteboardContent()
            }
            return super.canPerformAction(action, withSender: sender)
        }

        override func paste(_: Any?) {
            guard acceptsPaste else { return }
            if markedTextRange != nil {
                unmarkText()
            }
            forgetTypedText()
            let pasteboard = UIPasteboard.general
            let sources = pasteboard.itemProviders.compactMap(HostPasteStaging.Source.init(provider:))
            if !sources.isEmpty {
                receive(sources)
                return
            }

            do {
                let fileURLs = try HostPasteStaging.fileURLs(in: pasteboard)
                if !fileURLs.isEmpty {
                    receive(fileURLs.map(HostPasteStaging.Source.file))
                    return
                }
            } catch {
                AlertState.report(String(localized: "Couldn’t Paste"), error: error)
                return
            }

            if let text = HostPasteStaging.plainText(
                string: pasteboard.hasStrings ? pasteboard.string : nil,
                urls: pasteboard.hasURLs ? (pasteboard.urls ?? []) : []
            ) {
                receive(text: text)
            }
        }

        fileprivate func receive(text: String, protected: Bool = true) {
            guard pasteStaging != nil else { return }
            forgetTypedText()
            let accepted = protected ? pasteWithProtection(text: text) : paste(text: text)
            if !accepted {
                AlertState.report(String(localized: "Couldn’t Paste"), error: TerminalFailure(errorDescription: "No terminal surface is attached."))
            }
        }

        fileprivate func receive(_ sources: [HostPasteStaging.Source]) {
            guard let pasteStaging else { return }
            let progress = Progress()
            let alert = TransferProgressAlert(progress: progress)
            alert.present(from: self)
            pasteStaging.stage(sources, progress: progress) { [weak self] result in
                Task {
                    await alert.dismiss()
                    do {
                        let paths = try result.get()
                        if !progress.isCancelled {
                            self?.receive(text: paths, protected: false)
                        }
                    } catch CocoaError.userCancelled {
                    } catch {
                        AlertState.report(String(localized: "Couldn’t Paste"), error: error)
                    }
                }
            }
        }

        override func touchMenuItems(for context: TerminalTouchMenuContext) -> [UIMenuElement] {
            rewireTouchPasteMenu(super.touchMenuItems(for: context))
        }

        override func touchSelectionMenuItems(for context: TerminalTouchSelectionMenuContext) -> [UIMenuElement] {
            rewireTouchPasteMenu(super.touchSelectionMenuItems(for: context))
        }

        private func rewireTouchPasteMenu(_ elements: [UIMenuElement]) -> [UIMenuElement] {
            elements.map { element in
                if let action = element as? UIAction, action.identifier == Self.touchPasteActionID {
                    return UIAction(
                        title: action.title,
                        image: action.image,
                        identifier: action.identifier,
                        attributes: action.attributes
                    ) { [weak self] _ in
                        self?.paste(nil)
                    }
                }
                if let menu = element as? UIMenu {
                    return menu.replacingChildren(rewireTouchPasteMenu(menu.children))
                }
                return element
            }
        }

        private func rebindAccessoryButtons(in root: UIView) {
            if let button = root as? UIButton {
                let label = button.accessibilityLabel
                if label == TerminalInputAccessoryItem.paste.title {
                    var hasCustomAction = false
                    var existingActions: [UIAction] = []
                    button.enumerateEventHandlers { action, _, event, _ in
                        guard let action, event.contains(.touchUpInside) else { return }
                        if action.identifier == Self.accessoryPasteActionID {
                            hasCustomAction = true
                        } else {
                            existingActions.append(action)
                        }
                    }
                    if !hasCustomAction {
                        for action in existingActions {
                            button.removeAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryPasteActionID) { [weak self] _ in
                            guard let self else { return }
                            for modifier in [TerminalPublicStickyModifier.ctrl, .alt, .command]
                                where stickyActivation(for: modifier) == .armed
                            {
                                resetStickyModifiers()
                                break
                            }
                            paste(nil)
                        }, for: .touchUpInside)
                    }
                } else if let label, let arrowKey = Self.arrowAccessoryKeys[label] {
                    var hasCustomAction = false
                    var existingActions: [UIAction] = []
                    button.enumerateEventHandlers { action, _, event, _ in
                        guard let action else { return }
                        if action.identifier == Self.accessoryArrowDownActionID {
                            hasCustomAction = true
                        } else if event.contains(.touchUpInside) {
                            existingActions.append(action)
                        }
                    }
                    if !hasCustomAction {
                        for action in existingActions {
                            button.removeAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryArrowDownActionID) { [weak self, weak button] _ in
                            guard let self, let button else { return }
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowDidRepeat = false
                            accessoryArrowRepeatTask = Task { [weak self, weak button] in
                                try? await Task.sleep(seconds: 0.35)
                                guard !Task.isCancelled,
                                      let self,
                                      let button,
                                      button.isTracking,
                                      button.isTouchInside,
                                      window != nil
                                else { return }
                                accessoryArrowDidRepeat = true
                                let modifiers = currentStickyModifiers()
                                while !Task.isCancelled,
                                      button.isTracking,
                                      button.isTouchInside,
                                      window != nil
                                {
                                    if markedRange != nil {
                                        unmarkText()
                                    }
                                    _ = withSuperInput { _ = sendKey(arrowKey, modifiers: modifiers) }
                                    forgetTypedText()
                                    try? await Task.sleep(seconds: 0.05)
                                }
                            }
                        }, for: .touchDown)
                        button.addAction(UIAction { [weak self] _ in
                            guard let self else { return }
                            let shouldSendTap = !accessoryArrowDidRepeat
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowRepeatTask = nil
                            accessoryArrowDidRepeat = false
                            if shouldSendTap {
                                if markedRange != nil {
                                    unmarkText()
                                }
                                _ = withSuperInput { _ = sendKey(arrowKey) }
                                forgetTypedText()
                            }
                        }, for: .touchUpInside)
                        button.addAction(UIAction { [weak self] _ in
                            guard let self else { return }
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowRepeatTask = nil
                        }, for: .touchDragExit)
                        button.addAction(UIAction { [weak self] _ in
                            guard let self else { return }
                            accessoryArrowRepeatTask?.cancel()
                            accessoryArrowRepeatTask = nil
                            accessoryArrowDidRepeat = false
                        }, for: [.touchUpOutside, .touchCancel])
                    }
                } else if let label, !Self.modifierAccessoryLabels.contains(label) {
                    var hasWrappedActions = false
                    var existingActions: [UIAction] = []
                    button.enumerateEventHandlers { action, _, event, _ in
                        guard let action, event.contains(.touchUpInside) else { return }
                        if action.identifier == Self.accessoryPreKeyActionID || action.identifier == Self.accessoryPostKeyActionID {
                            hasWrappedActions = true
                        } else {
                            existingActions.append(action)
                        }
                    }
                    if !hasWrappedActions, !existingActions.isEmpty {
                        for action in existingActions {
                            button.removeAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryPreKeyActionID) { [weak self] _ in
                            guard let self else { return }
                            if markedRange != nil {
                                unmarkText()
                            }
                            isRoutingToSuperInput = true
                        }, for: .touchUpInside)
                        for action in existingActions {
                            button.addAction(action, for: .touchUpInside)
                        }
                        button.addAction(UIAction(identifier: Self.accessoryPostKeyActionID) { [weak self] _ in
                            guard let self else { return }
                            isRoutingToSuperInput = false
                            forgetTypedText()
                        }, for: .touchUpInside)
                    }
                }
            }
            for subview in root.subviews {
                rebindAccessoryButtons(in: subview)
            }
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            var remaining = presses
            let onCommandKey = onCommandKey
            for press in presses {
                guard let key = press.key else { continue }
                let modifiers = key.modifierFlags.intersection([.command, .control, .alternate, .shift])
                guard modifiers == .command || modifiers == [.command, .shift] else { continue }
                let character = key.charactersIgnoringModifiers.lowercased()
                if modifiers == .command, character == "v" || (key.keyCode == .keyboardV && !character.allSatisfy(\.isASCII)) {
                    paste(nil)
                    interceptedPresses.insert(press)
                    remaining.remove(press)
                    continue
                }
                if onCommandKey?(character, modifiers) == true {
                    forgetTypedText()
                    interceptedPresses.insert(press)
                    remaining.remove(press)
                }
            }
            if !remaining.isEmpty {
                let sendsDirectHardwareKey = remaining.contains { press in
                    guard let key = press.key, !Self.modifierKeyCodes.contains(key.keyCode) else { return false }
                    return !shouldDeferHardwareKeyToInputMethod(key)
                }
                if sendsDirectHardwareKey {
                    if markedRange != nil {
                        unmarkText()
                    }
                    forgetTypedText()
                }
                super.pressesBegan(remaining, with: event)
            }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let remaining = presses.subtracting(interceptedPresses)
            interceptedPresses.subtract(presses)
            if !remaining.isEmpty {
                let endedDirectHardwareKey = markedRange == nil && remaining.contains { press in
                    guard let key = press.key, !Self.modifierKeyCodes.contains(key.keyCode) else { return false }
                    return !shouldDeferHardwareKeyToInputMethod(key)
                }
                if endedDirectHardwareKey {
                    forgetTypedText()
                }
                super.pressesEnded(remaining, with: event)
            }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let remaining = presses.subtracting(interceptedPresses)
            interceptedPresses.subtract(presses)
            if !remaining.isEmpty {
                super.pressesCancelled(remaining, with: event)
            }
        }

        private func shouldDeferHardwareKeyToInputMethod(_ key: UIKey) -> Bool {
            guard key.modifierFlags.isDisjoint(with: [.control, .command]) else { return false }
            if markedRange != nil {
                return true
            }
            guard let language = textInputMode?.primaryLanguage?.lowercased(),
                  language.hasPrefix("zh") || language.hasPrefix("ja") || language.hasPrefix("ko")
            else { return false }
            let characters = key.characters
            guard !characters.isEmpty, !characters.hasPrefix("UIKeyInput") else { return false }
            if characters.count == 1,
               let scalar = characters.unicodeScalars.first,
               scalar.value >= 0xF700, scalar.value <= 0xF8FF
            {
                return false
            }
            return !characters.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
        }

        override var inputDelegate: (any UITextInputDelegate)? {
            get { isRoutingToSuperInput ? superInputDelegate : systemInputDelegate }
            set { systemInputDelegate = newValue }
        }

        @available(iOS 18.0, *)
        var writingToolsBehavior: UIWritingToolsBehavior {
            get { .none }
            set {}
        }

        override func insertText(_ text: String) {
            if markedRange == nil, text == "\n" || text == "\r" {
                _ = withSuperInput { super.insertText(text) }
                forgetTypedText()
                return
            }
            if hasActiveStickyModifiers {
                if super.markedTextRange != nil {
                    _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
                }
                _ = withSuperInput { super.insertText(text) }
                markedRange = nil
                forgetTypedText()
                return
            }
            if markedRange == nil, selection == NSRange(location: documentLength, length: 0) {
                let sentAsText = withSuperInput { super.insertText(text) }
                guard sentAsText else {
                    forgetTypedText()
                    return
                }
                document += text
                selection = NSRange(location: documentLength, length: 0)
                typedText += text
                return
            }
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            let range = markedRange ?? selection
            document = (document as NSString).replacingCharacters(in: range, with: text)
            markedRange = nil
            selection = NSRange(location: range.location + (text as NSString).length, length: 0)
            syncTypedText()
        }

        override func deleteBackward() {
            if markedRange == nil, hasActiveStickyModifiers {
                _ = withSuperInput { super.deleteBackward() }
                forgetTypedText()
                return
            }
            var deleted = selection
            if deleted.length == 0 {
                guard deleted.location > Self.documentAnchorLength else {
                    if markedRange == nil {
                        if typedText.isEmpty {
                            _ = withSuperInput { super.deleteBackward() }
                        } else {
                            deleteBeforeTypedText()
                        }
                    }
                    return
                }
                deleted = (document as NSString).rangeOfComposedCharacterSequence(at: deleted.location - 1)
            }
            if let marked = markedRange {
                deleted = NSIntersectionRange(deleted, marked)
                guard deleted.length > 0 else { return }
                markedRange = marked.length > deleted.length
                    ? NSRange(location: marked.location, length: marked.length - deleted.length)
                    : nil
            }
            document = (document as NSString).replacingCharacters(in: deleted, with: "")
            selection = NSRange(location: deleted.location, length: 0)
            if let marked = markedRange {
                let markedText = (document as NSString).substring(with: marked)
                let markedSelection = NSRange(
                    location: min(max(selection.location - marked.location, 0), marked.length),
                    length: 0
                )
                _ = withSuperInput { super.setMarkedText(markedText, selectedRange: markedSelection) }
            } else if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            syncTypedText()
        }

        override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
            let text = markedText ?? ""
            if !text.isEmpty, hasActiveStickyModifiers {
                _ = withSuperInput { super.setMarkedText(text, selectedRange: selectedRange) }
                if super.markedTextRange == nil {
                    markedRange = nil
                    forgetTypedText()
                    return
                }
            }
            let range = markedRange ?? selection
            let length = (text as NSString).length
            document = (document as NSString).replacingCharacters(in: range, with: text)
            markedRange = length > 0 ? NSRange(location: range.location, length: length) : nil
            let clampedLocation = min(max(selectedRange.location, 0), length)
            let clampedLength = min(max(selectedRange.length, 0), length - clampedLocation)
            selection = NSRange(location: range.location + clampedLocation, length: clampedLength)
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            syncTypedText()
            if length > 0 {
                _ = withSuperInput {
                    super.setMarkedText(text, selectedRange: NSRange(location: clampedLocation, length: clampedLength))
                }
            }
        }

        override func unmarkText() {
            guard markedRange != nil else { return }
            markedRange = nil
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            syncTypedText()
        }

        override func replace(_ range: UITextRange, withText text: String) {
            guard let rawRange = nsRange(range) else { return }
            if NSMaxRange(rawRange) <= Self.documentAnchorLength {
                if rawRange.length > 0, text.isEmpty {
                    if typedText.isEmpty {
                        _ = withSuperInput { super.deleteBackward() }
                    } else {
                        deleteBeforeTypedText()
                    }
                }
                return
            }
            let editableRange: NSRange
            let replacement: String
            if rawRange.location < Self.documentAnchorLength {
                let start = Self.documentAnchorLength
                let end = max(NSMaxRange(rawRange), start)
                editableRange = NSRange(location: start, length: end - start)
                replacement = text.hasPrefix("\n") ? String(text.dropFirst()) : text
            } else {
                editableRange = rawRange
                replacement = text
            }
            if markedRange == nil,
               selection == NSRange(location: NSMaxRange(editableRange), length: 0),
               (document as NSString).substring(with: editableRange) == " ",
               replacement == "." || replacement == "。"
            {
                return
            }
            if super.markedTextRange != nil {
                _ = withSuperInput { super.setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0)) }
            }
            if hasActiveStickyModifiers {
                _ = withSuperInput { super.insertText(replacement) }
                markedRange = nil
                forgetTypedText()
                return
            }
            let length = (replacement as NSString).length
            document = (document as NSString).replacingCharacters(in: editableRange, with: replacement)
            markedRange = nil
            if NSMaxRange(editableRange) <= selection.location {
                selection.location += length - editableRange.length
            } else if editableRange.location < NSMaxRange(selection) {
                selection = NSRange(location: editableRange.location + length, length: 0)
            }
            selection = clampedEditableRange(selection)
            syncTypedText()
        }

        override func text(in range: UITextRange) -> String? {
            nsRange(range).map { (document as NSString).substring(with: $0) }
        }

        override var markedTextRange: UITextRange? {
            markedRange.map(SurfaceTextRange.init)
        }

        override var selectedTextRange: UITextRange? {
            get { SurfaceTextRange(selection) }
            set {
                if let range = newValue.flatMap(nsRange) {
                    selection = clampedEditableRange(range)
                } else {
                    selection = NSRange(location: documentLength, length: 0)
                }
            }
        }

        override var beginningOfDocument: UITextPosition {
            SurfaceTextPosition(0)
        }

        override var endOfDocument: UITextPosition {
            SurfaceTextPosition(documentLength)
        }

        override func textRange(from fromPosition: UITextPosition, to toPosition: UITextPosition) -> UITextRange? {
            guard let from = fromPosition as? SurfaceTextPosition,
                  let to = toPosition as? SurfaceTextPosition
            else { return nil }
            return SurfaceTextRange(
                NSRange(location: min(from.offset, to.offset), length: abs(to.offset - from.offset))
            )
        }

        override func position(from position: UITextPosition, offset: Int) -> UITextPosition? {
            guard let position = position as? SurfaceTextPosition else { return nil }
            let next = position.offset + offset
            return (0 ... documentLength).contains(next) ? SurfaceTextPosition(next) : nil
        }

        override func position(from position: UITextPosition, in direction: UITextLayoutDirection, offset: Int) -> UITextPosition? {
            switch direction {
            case .left, .up: self.position(from: position, offset: -offset)
            default: self.position(from: position, offset: offset)
            }
        }

        override func compare(_ position: UITextPosition, to other: UITextPosition) -> ComparisonResult {
            let delta = offset(from: other, to: position)
            return delta < 0 ? .orderedAscending : delta > 0 ? .orderedDescending : .orderedSame
        }

        override func offset(from: UITextPosition, to toPosition: UITextPosition) -> Int {
            guard let from = from as? SurfaceTextPosition,
                  let to = toPosition as? SurfaceTextPosition
            else { return 0 }
            return to.offset - from.offset
        }

        override func position(within range: UITextRange, farthestIn direction: UITextLayoutDirection) -> UITextPosition? {
            switch direction {
            case .left, .up: range.start
            default: range.end
            }
        }

        override func characterRange(byExtending position: UITextPosition, in direction: UITextLayoutDirection) -> UITextRange? {
            switch direction {
            case .left, .up: textRange(from: beginningOfDocument, to: position)
            default: textRange(from: position, to: endOfDocument)
            }
        }

        override func firstRect(for range: UITextRange) -> CGRect {
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            guard let marked = markedRange,
                  marked.length > 0,
                  let range = nsRange(range)
            else { return baseRect }
            let start = min(max(range.location - marked.location, 0), marked.length)
            let end = min(max(NSMaxRange(range) - marked.location, start), marked.length)
            let width = max(CGFloat(end - start) * baseRect.width, 2)
            return CGRect(
                x: baseRect.minX + CGFloat(start) * baseRect.width,
                y: baseRect.minY,
                width: width,
                height: baseRect.height
            )
        }

        override func caretRect(for position: UITextPosition) -> CGRect {
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            guard let marked = markedRange,
                  marked.length > 0,
                  let position = position as? SurfaceTextPosition
            else { return baseRect }
            let markedOffset = min(max(position.offset - marked.location, 0), marked.length)
            return CGRect(
                x: baseRect.minX + CGFloat(markedOffset) * baseRect.width,
                y: baseRect.minY,
                width: baseRect.width,
                height: baseRect.height
            )
        }

        override func closestPosition(to point: CGPoint) -> UITextPosition? {
            guard let marked = markedRange, marked.length > 0 else { return endOfDocument }
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            guard baseRect.width > 0 else { return SurfaceTextPosition(marked.location) }
            let rawIndex = Int(((point.x - baseRect.minX) / baseRect.width).rounded(.down))
            let clamped = min(max(rawIndex, 0), marked.length)
            return SurfaceTextPosition(marked.location + clamped)
        }

        override func closestPosition(to _: CGPoint, within range: UITextRange) -> UITextPosition? {
            range.end
        }

        override func characterRange(at _: CGPoint) -> UITextRange? {
            nil
        }

        @objc(beginFloatingCursorAtPoint:)
        func beginFloatingCursor(at point: CGPoint) {
            floatingCursorAnchor = point
            floatingCursorModifiers = nil
            floatingCursorDidMove = false
        }

        @objc(updateFloatingCursorAtPoint:)
        func updateFloatingCursor(at point: CGPoint) {
            guard markedRange == nil else {
                floatingCursorAnchor = point
                floatingCursorModifiers = nil
                return
            }
            guard var anchor = floatingCursorAnchor else {
                floatingCursorAnchor = point
                return
            }
            let baseRect = super.caretRect(for: super.beginningOfDocument)
            let stepX = max(baseRect.width, 9)
            let stepY = max(baseRect.height, 14)
            let dx = point.x - anchor.x
            let dy = point.y - anchor.y
            let normX = abs(dx) / stepX
            let normY = abs(dy) / stepY
            guard normX >= 1 || normY >= 1 else { return }

            let modifiers = floatingCursorModifiers ?? {
                let captured = currentStickyModifiers()
                floatingCursorModifiers = captured
                return captured
            }()

            if normX >= normY {
                let steps = Int((dx / stepX).rounded(.towardZero))
                guard steps != 0 else { return }
                let key: TerminalKey = steps > 0 ? .arrowRight : .arrowLeft
                for _ in 0 ..< abs(steps) {
                    _ = withSuperInput { _ = sendKey(key, modifiers: modifiers) }
                }
                floatingCursorDidMove = true
                anchor.x += CGFloat(steps) * stepX
                anchor.y = point.y
            } else {
                let steps = Int((dy / stepY).rounded(.towardZero))
                guard steps != 0 else { return }
                let key: TerminalKey = steps > 0 ? .arrowDown : .arrowUp
                for _ in 0 ..< abs(steps) {
                    _ = withSuperInput { _ = sendKey(key, modifiers: modifiers) }
                }
                floatingCursorDidMove = true
                anchor.y += CGFloat(steps) * stepY
                anchor.x = point.x
            }
            floatingCursorAnchor = anchor
        }

        @objc(endFloatingCursor)
        func endFloatingCursor() {
            let didMove = floatingCursorDidMove
            floatingCursorAnchor = nil
            floatingCursorModifiers = nil
            floatingCursorDidMove = false
            if didMove {
                forgetTypedText()
            }
        }

        private func currentStickyModifiers() -> TerminalInputModifiers {
            var modifiers: TerminalInputModifiers = []
            if stickyActivation(for: .ctrl) != .inactive {
                modifiers.insert(.ctrl)
            }
            if stickyActivation(for: .alt) != .inactive {
                modifiers.insert(.alt)
            }
            if stickyActivation(for: .command) != .inactive {
                modifiers.insert(.super_)
            }
            return modifiers
        }

        fileprivate func forgetTypedText() {
            guard !typedText.isEmpty else { return }
            guard markedRange == nil else {
                dropTypedText()
                return
            }
            systemInputDelegate?.selectionWillChange(self)
            systemInputDelegate?.textWillChange(self)
            dropTypedText()
            systemInputDelegate?.textDidChange(self)
            systemInputDelegate?.selectionDidChange(self)
        }

        private func dropTypedText() {
            typedText = ""
            guard let marked = markedRange else {
                document = "\n"
                selection = NSRange(location: Self.documentAnchorLength, length: 0)
                return
            }
            document = "\n" + (document as NSString).substring(with: marked)
            markedRange = NSRange(location: Self.documentAnchorLength, length: marked.length)
            selection = clampedEditableRange(
                NSRange(
                    location: Self.documentAnchorLength + selection.location - marked.location,
                    length: selection.length
                )
            )
        }

        private func deleteBeforeTypedText() {
            let count = typedText.count + 1
            for _ in 0 ..< count {
                _ = sendKey(.backspace)
            }
            if typedText.contains(where: \.isNewline) {
                _ = paste(text: typedText)
            } else if !withSuperInput({ super.insertText(typedText) }) {
                dropTypedText()
            }
        }

        private func syncTypedText() {
            let text = committedDocumentText()
            guard text != typedText else { return }
            let kept = zip(typedText, text).prefix { $0 == $1 }.count
            let deleting = typedText.count - kept
            let inserted = String(text.dropFirst(kept))
            typedText = text
            for _ in 0 ..< deleting {
                _ = sendKey(.backspace)
            }
            guard !inserted.isEmpty else { return }
            if inserted.contains(where: \.isNewline) {
                _ = paste(text: inserted)
            } else if !withSuperInput({ super.insertText(inserted) }) {
                dropTypedText()
            }
        }

        private func committedDocumentText() -> String {
            let withoutMarked = markedRange.map { (document as NSString).replacingCharacters(in: $0, with: "") } ?? document
            return String(withoutMarked.dropFirst())
        }

        @discardableResult
        private func withSuperInput(_ body: () -> Void) -> Bool {
            let previous = isRoutingToSuperInput
            isRoutingToSuperInput = true
            superInputDelegate.didMutateText = false
            body()
            isRoutingToSuperInput = previous
            return superInputDelegate.didMutateText
        }

        private var documentLength: Int {
            (document as NSString).length
        }

        private func clampedDocumentRange(_ range: NSRange) -> NSRange {
            let location = min(max(range.location, 0), documentLength)
            return NSRange(location: location, length: min(max(range.length, 0), documentLength - location))
        }

        private func clampedEditableRange(_ range: NSRange) -> NSRange {
            let location = min(max(range.location, Self.documentAnchorLength), documentLength)
            return NSRange(location: location, length: min(max(range.length, 0), documentLength - location))
        }

        private func nsRange(_ range: UITextRange) -> NSRange? {
            guard let range = range as? SurfaceTextRange else { return nil }
            return clampedDocumentRange(range.range)
        }
    }

    private final class SurfaceDropDelegate: NSObject, UIDropInteractionDelegate {
        weak var surfaceView: SurfaceView?

        init(surfaceView: SurfaceView) {
            self.surfaceView = surfaceView
        }

        func dropInteraction(_: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
            guard surfaceView?.acceptsPaste == true else { return false }
            return session.items.contains { HostPasteStaging.stageableType(of: $0.itemProvider) != nil }
                || session.canLoadObjects(ofClass: NSURL.self)
                || session.canLoadObjects(ofClass: NSString.self)
        }

        func dropInteraction(_: UIDropInteraction, sessionDidUpdate _: any UIDropSession) -> UIDropProposal {
            UIDropProposal(operation: .copy)
        }

        func dropInteraction(_: UIDropInteraction, performDrop session: any UIDropSession) {
            guard let surfaceView else { return }
            let sources = session.items.compactMap { HostPasteStaging.Source(provider: $0.itemProvider) }
            if !sources.isEmpty {
                session.progressIndicatorStyle = .none
                surfaceView.receive(sources)
                return
            }

            let providers = session.items.map(\.itemProvider)
            let urlProviders = providers.filter { $0.canLoadObject(ofClass: URL.self) }
            let textProviders = providers.filter { $0.canLoadObject(ofClass: String.self) }
            var urls = [URL?](repeating: nil, count: urlProviders.count)
            var strings = [String?](repeating: nil, count: textProviders.count)
            var pending = urls.count + strings.count
            let receive: @MainActor @Sendable (Int, URL?, String?, (any Error)?) -> Void = { [weak surfaceView] index, url, text, error in
                if let error {
                    AlertState.report(String(localized: "Couldn’t Paste"), error: error)
                    return
                } else if let url {
                    urls[index] = url
                } else if let text {
                    strings[index] = text
                } else {
                    AlertState.report(String(localized: "Couldn’t Paste"), error: CocoaError(.fileReadUnknown, userInfo: [
                        NSDebugDescriptionErrorKey: "NSItemProvider.loadObject returned neither a URL nor text for dropped item \(index)",
                    ]))
                    return
                }
                pending -= 1
                guard pending == 0, let surfaceView else { return }
                let allURLs = urls.compactMap(\.self)
                let files = allURLs.filter(\.isFileURL)
                if !files.isEmpty {
                    surfaceView.receive(files.map(HostPasteStaging.Source.file))
                } else if let text = HostPasteStaging.plainText(string: strings.compactMap(\.self).joined(), urls: allURLs) {
                    surfaceView.receive(text: text)
                }
            }
            for (index, provider) in urlProviders.enumerated() {
                _ = provider.loadObject(ofClass: URL.self) { url, error in
                    Task { @MainActor in receive(index, url, nil, error) }
                }
            }
            for (index, provider) in textProviders.enumerated() {
                _ = provider.loadObject(ofClass: String.self) { text, error in
                    Task { @MainActor in receive(index, nil, text, error) }
                }
            }
        }
    }
}

private final nonisolated class SuperInputDelegate: NSObject, UITextInputDelegate, @unchecked Sendable {
    var didMutateText = false

    func selectionWillChange(_: (any UITextInput)?) {}
    func selectionDidChange(_: (any UITextInput)?) {}
    func textWillChange(_: (any UITextInput)?) {
        didMutateText = true
    }

    func textDidChange(_: (any UITextInput)?) {
        didMutateText = true
    }

    @available(iOS 18.4, *)
    func conversationContext(_: UIConversationContext?, didChange _: (any UITextInput)?) {}
}

private final class SurfaceTextPosition: UITextPosition {
    nonisolated let offset: Int

    init(_ offset: Int) {
        self.offset = offset
        super.init()
    }

    override nonisolated func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? SurfaceTextPosition else { return false }
        return offset == other.offset
    }

    override nonisolated var hash: Int {
        offset.hashValue
    }
}

private final class SurfaceTextRange: UITextRange {
    nonisolated let range: NSRange

    init(_ range: NSRange) {
        self.range = range
        super.init()
    }

    override var start: UITextPosition {
        SurfaceTextPosition(range.location)
    }

    override var end: UITextPosition {
        SurfaceTextPosition(NSMaxRange(range))
    }

    override var isEmpty: Bool {
        range.length == 0
    }

    override nonisolated func isEqual(_ object: Any?) -> Bool {
        guard let other = object as? SurfaceTextRange else { return false }
        return range == other.range
    }

    override nonisolated var hash: Int {
        var hasher = Hasher()
        hasher.combine(range.location)
        hasher.combine(range.length)
        return hasher.finalize()
    }
}

@Perceptible
final class SoftwareKeyboardTracker {
    static let shared = SoftwareKeyboardTracker()
    private(set) var frame: CGRect?

    var isOnScreen: Bool { frame != nil }

    private init() {
        let center = NotificationCenter.default
        for name in [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardDidShowNotification,
            UIResponder.keyboardWillHideNotification,
            UIResponder.keyboardDidHideNotification,
            UIResponder.keyboardWillChangeFrameNotification,
        ] {
            center.addObserver(self, selector: #selector(keyboardFrameDidChange(_:)), name: name, object: nil)
        }
    }

    @objc private func keyboardFrameDidChange(_ notification: Notification) {
        if notification.name == UIResponder.keyboardWillHideNotification
            || notification.name == UIResponder.keyboardDidHideNotification,
           GCKeyboard.coalesced == nil
        {
            frame = nil
            return
        }
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else {
            frame = nil
            return
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let screenBounds = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.screen.bounds else {
            frame = nil
            return
        }
        frame = endFrame.height > 0 && endFrame.intersects(screenBounds) ? endFrame : nil
    }
}
