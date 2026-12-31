import GhosttyTerminal
import Perception
import SwiftUI

struct ConsoleView: View {
    let console: ConsoleBuffer
    let isRunning: Bool

    @Environment(\.appServices) private var services
    @State private var terminal: ConsoleTerminal?

    var body: some View {
        WithPerceptionTracking {
            ZStack {
                backgroundColor
                    .ignoresSafeArea()
                if let terminal {
                    TerminalSurfaceView(
                        surfaceView: terminal.surfaceView,
                        state: terminal.state,
                        isActive: false,
                        isVisible: true
                    )
                }
                if terminal?.hasVisibleOutput != true, isRunning {
                    ProgressView()
                        .controlSize(.large)
                }
            }
            .onAppear {
                let terminal = ConsoleTerminal(console: console, settings: services.settings)
                terminal.attach()
                self.terminal = terminal
            }
            .onDisappear {
                terminal?.detach()
            }
        }
    }

    private var backgroundColor: Color {
        if let terminal {
            return Color(terminal.extras.backgroundColor)
        }
        return Color(uiColor: .systemBackground)
    }
}

@Perceptible
private final class ConsoleTerminal {
    let state: TerminalViewState
    let extras: TerminalExtras
    let surfaceView: TerminalSurfaceView.SurfaceView

    private(set) var hasVisibleOutput: Bool

    @PerceptionIgnored private let console: ConsoleBuffer
    @PerceptionIgnored private let session: InMemoryTerminalSession
    @PerceptionIgnored private var subscription: UUID?

    init(console: ConsoleBuffer, settings: AppSettings) {
        self.console = console
        hasVisibleOutput = !console.chunks.isEmpty
        session = InMemoryTerminalSession(
            write: { _ in },
            resize: { viewport in
                Task { @MainActor in
                    console.resize(columns: viewport.columns, rows: viewport.rows)
                }
            }
        )
        state = TerminalAppearance.state(session: session, settings: settings)
        extras = TerminalExtras(state: state)
        surfaceView = TerminalSurfaceView.SurfaceView(state: state, delegate: extras)
    }

    func attach() {
        let session = session
        subscription = console.subscribe { [weak self] data in
            session.receive(data)
            if self?.hasVisibleOutput == false {
                self?.hasVisibleOutput = true
            }
        }
    }

    func detach() {
        if let subscription {
            console.unsubscribe(subscription)
            self.subscription = nil
        }
        surfaceView.setSurfaceVisible(false)
    }
}
