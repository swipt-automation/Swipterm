import GhosttyTerminal
import Perception
import SwiftUI

struct TerminalSessionContentView: View {
    let session: TerminalSession
    let isActive: Bool
    let isVisible: Bool
    let onClose: () -> Void

    @State private var isPresentingEnd = false
    @State private var isEndAcknowledged = false

    var body: some View {
        WithPerceptionTracking {
            ZStack {
                Color(session.extras.backgroundColor)
                    .ignoresSafeArea()
                TerminalSurfaceView(
                    surfaceView: session.surfaceView,
                    state: session.state,
                    isActive: isActive,
                    isVisible: isVisible
                )
                .padding(.horizontal, UIDevice.current.userInterfaceIdiom == .pad ? 4 : 0)
                if session.phase == .starting || session.phase == .running, !session.hasVisibleOutput || isEnablingJIT, !isBootFailed {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.large)
                        if let startupStatus {
                            Text(startupStatus)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .environment(\.colorScheme, session.extras.backgroundColor.colorScheme)
                }
            }
            .accessibilityHidden(!isVisible)
            .alert(endTitle, isPresented: $isPresentingEnd, presenting: endReason) { reason in
                if case let .failed(message) = reason {
                    Button("Copy Error") {
                        UIPasteboard.general.string = message
                    }
                }
                Button("Close Session", action: onClose)
                Button("Cancel", role: .cancel) {}
            } message: { reason in
                switch reason {
                case let .exited(code):
                    Text("The session exited with status \(code).")
                case let .signaled(signal):
                    Text("The session was terminated by signal \(signal).")
                case let .failed(message):
                    Text(message)
                }
            }
            .onChangeCompat(of: endReason, initial: true) { endReason in
                if endReason == nil {
                    isPresentingEnd = false
                    isEndAcknowledged = false
                } else {
                    #if DEBUG || SIDELOAD
                        if session.services.sessionManager.pendingToolInstallation?.sessionID == session.id {
                            isEndAcknowledged = true
                        }
                    #endif
                    isPresentingEnd = isVisible && !isEndAcknowledged
                }
            }
            .onChangeCompat(of: isVisible) { isVisible in
                isPresentingEnd = isVisible && endReason != nil && !isEndAcknowledged
            }
            .onChangeCompat(of: isPresentingEnd) { isPresentingEnd in
                if !isPresentingEnd, isVisible, endReason != nil {
                    isEndAcknowledged = true
                }
            }
        }
    }

    private var isBootFailed: Bool {
        if case .failed = session.services.system.state {
            return true
        }
        return false
    }

    private var isEnablingJIT: Bool {
        #if DEBUG || SIDELOAD
            session.services.jit.isEnabling
        #else
            false
        #endif
    }

    private var startupStatus: LocalizedStringKey? {
        if isEnablingJIT {
            return "Enabling JIT…"
        }
        if session.services.system.state == .booting {
            return session.services.containers.activeContainer?.metadata.platform == .macOS ? "Starting macOS…" : "Starting Linux…"
        }
        if session.services.system.state == .shuttingDown {
            return "Shutting Down…"
        }
        return nil
    }

    private var endReason: TerminalSession.EndReason? {
        guard case let .finished(reason) = session.phase, reason != .exited(code: 0) else { return nil }
        return reason
    }

    private var endTitle: Text {
        if case .finished(.failed) = session.phase {
            return Text("Couldn’t Start Session")
        }
        return Text("Session Ended")
    }
}

extension TerminalColor {
    /// The appearance that reads well over this color.
    var colorScheme: ColorScheme {
        let luminance = 0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue)
        return luminance < 128 ? .dark : .light
    }
}
