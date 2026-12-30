import Combine
import Foundation
import GhosttyTerminal
import Perception

@Perceptible
final class TerminalExtras: NSObject,
    TerminalSurfaceTitleDelegate,
    TerminalSurfaceGridResizeDelegate,
    TerminalSurfaceFocusDelegate,
    TerminalSurfaceCloseDelegate,
    TerminalSurfaceBellDelegate,
    TerminalSurfaceDesktopNotificationDelegate,
    TerminalSurfacePwdDelegate,
    TerminalSurfaceScrollbarDelegate,
    TerminalSurfaceCommandFinishedDelegate,
    TerminalSurfaceLifecycleDelegate,
    TerminalSurfaceColorChangeDelegate,
    TerminalSurfaceFontSizeDelegate,
    TerminalSurfaceOpenURLDelegate,
    TerminalSurfaceClipboardConfirmationDelegate,
    TerminalSurfaceSearchDelegate
{
    @PerceptionIgnored let state: TerminalViewState
    @PerceptionIgnored var onOpenURL: ((String, TerminalOpenURLKind) -> Void)?
    @PerceptionIgnored var onPasteConfirmation: ((TerminalClipboardConfirmationRequest) -> Void)?
    @PerceptionIgnored var onDesktopNotification: ((String, String) -> Void)?
    @PerceptionIgnored var onAttachSurface: ((TerminalSurface) -> Void)?
    @PerceptionIgnored var onDetachSurface: (() -> Void)?

    private(set) var title = ""
    private(set) var workingDirectory: String?
    private(set) var backgroundColor: TerminalColor

    @PerceptionIgnored private var cancellables: Set<AnyCancellable> = []

    init(state: TerminalViewState) {
        self.state = state
        backgroundColor = state.backgroundColor
        workingDirectory = state.workingDirectory
        super.init()
        state.$title
            .sink { [weak self] title in
                self?.title = title
            }
            .store(in: &cancellables)
        state.$workingDirectory
            .sink { [weak self] directory in
                self?.workingDirectory = directory
            }
            .store(in: &cancellables)
        state.$backgroundColor
            .sink { [weak self] color in
                self?.backgroundColor = color
            }
            .store(in: &cancellables)
    }

    func terminalDidChangeTitle(_ title: String) {
        state.terminalDidChangeTitle(title)
    }

    func terminalDidResize(_ size: TerminalGridMetrics) {
        state.terminalDidResize(size)
    }

    func terminalDidChangeFocus(_ focused: Bool) {
        state.terminalDidChangeFocus(focused)
    }

    func terminalDidClose(processAlive: Bool) {
        state.terminalDidClose(processAlive: processAlive)
    }

    func terminalDidRingBell() {
        state.terminalDidRingBell()
    }

    func terminalDidRequestDesktopNotification(title: String, body: String) {
        state.terminalDidRequestDesktopNotification(title: title, body: body)
        onDesktopNotification?(title, body)
    }

    func terminalDidChangeWorkingDirectory(_ path: String) {
        state.terminalDidChangeWorkingDirectory(path)
    }

    func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        state.terminalDidUpdateScrollbar(scrollbar)
    }

    func terminalDidFinishCommand(exitCode: Int?, durationNanos: UInt64) {
        state.terminalDidFinishCommand(exitCode: exitCode, durationNanos: durationNanos)
    }

    func terminalDidAttachSurface(_ surface: TerminalSurface) {
        state.terminalDidAttachSurface(surface)
        onAttachSurface?(surface)
    }

    func terminalDidDetachSurface() {
        state.terminalDidDetachSurface()
        onDetachSurface?()
    }

    func terminalDidChangeColor(_ change: TerminalColorChange) {
        state.terminalDidChangeColor(change)
    }

    func terminalDidChangeFontSize(_ fontSize: Float) {
        state.terminalDidChangeFontSize(fontSize)
    }

    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        onOpenURL?(url, kind)
    }

    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardConfirmationRequest) {
        guard request.kind == .paste, let onPasteConfirmation else {
            request.respond(allow: false)
            return
        }
        onPasteConfirmation(request)
    }

    func terminalDidStartSearch(needle: String?) {
        state.terminalDidStartSearch(needle: needle)
    }

    func terminalDidEndSearch() {
        state.terminalDidEndSearch()
    }

    func terminalDidUpdateSearchTotal(_ total: Int?) {
        state.terminalDidUpdateSearchTotal(total)
    }

    func terminalDidUpdateSearchSelected(_ selected: Int?) {
        state.terminalDidUpdateSearchSelected(selected)
    }
}
