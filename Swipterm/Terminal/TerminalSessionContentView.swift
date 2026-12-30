import GhosttyTerminal
import Perception
import SwiftUI
import UIKit

struct TerminalSessionAlertPreference: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

struct TerminalSessionContentView: View {
    let session: TerminalSession
    let isActive: Bool
    let isVisible: Bool
    var onCommandKey: ((String, UIKeyModifierFlags) -> Bool)?
    let onClose: () -> Void

    @Environment(\.appServices) private var services
    @State private var alert: AlertState?
    @State private var isViewingOutput = false

    var body: some View {
        WithPerceptionTracking {
            ZStack {
                Color(session.extras.backgroundColor)
                    .ignoresSafeArea()
                TerminalSurfaceView(
                    session: session,
                    isActive: isActive,
                    isVisible: isVisible,
                    onCommandKey: onCommandKey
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
            .preference(key: TerminalSessionAlertPreference.self, value: isVisible && alert != nil)
            .alert($alert)
            .onChangeCompat(of: endReason, initial: true) { reason in
                if reason == nil {
                    isViewingOutput = false
                    alert = nil
                }
            }
            .onChangeCompat(of: isVisible ? endReason : nil, initial: true) { reason in
                guard let reason, !isViewingOutput else {
                    alert = nil
                    return
                }
                #if DEBUG || SIDELOAD
                    if session.manager.pendingToolInstallation?.sessionID == session.id {
                        isViewingOutput = true
                        return
                    }
                #endif
                alert = endAlert(for: reason)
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

    private func endAlert(for reason: TerminalSession.EndReason) -> AlertState {
        let services = services
        let sessionID = session.id
        let retry = AlertState.Action(label: String(localized: "Retry"), role: nil) {
            Task {
                _ = try? await services.perform(
                    TabRetryOperation.self,
                    input: .init(target: .id(sessionID), waitUntilStarted: false)
                )
            }
        }
        let close = AlertState.Action(label: String(localized: "Close Session"), role: nil, perform: onClose)
        let message: String
        switch reason {
        case let .failed(error, _):
            let canClose = session.manager.canCloseSession(session)
            let poweroff = AlertState.Action(label: String(localized: "Poweroff"), role: .destructive, perform: session.services.system.shutDown)
            return AlertState(String(localized: "Couldn’t Start Session"), errorMessage: error, recoveryActions: [
                retry,
                canClose ? close : poweroff,
            ])
        case let .exited(code):
            message = "exit status \(code)"
        case let .signaled(signal):
            message = "signal \(signal)"
        }
        return AlertState(String(localized: "Session Ended"), errorMessage: message, recoveryActions: [
            retry,
            close,
            .init(label: String(localized: "View Output"), role: nil) { isViewingOutput = true },
        ])
    }
}

extension TerminalColor {
    /// The appearance that reads well over this color.
    var colorScheme: ColorScheme {
        let luminance = 0.2126 * Double(red) + 0.7152 * Double(green) + 0.0722 * Double(blue)
        return luminance < 128 ? .dark : .light
    }
}
