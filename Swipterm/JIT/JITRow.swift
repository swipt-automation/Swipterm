#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI
    import SwipDebugKit

    struct JITRow: View {
        @Environment(JITController.self) private var jit
        @Environment(\.scenePhase) private var scenePhase
        @State private var isConfigured: Bool?

        var body: some View {
            NavigationLink {
                SwipDebugSetupView(
                    purpose: JITController.purpose,
                    authorizedMessage: String(localized: "Swipterm can enable JIT execution in macOS and Linux containers."),
                    onAuthorized: { authorizationChanged(true) },
                    onBlocked: { _ in authorizationChanged(false) }
                )
            } label: {
                LabeledContentCompat {
                    if let isConfigured {
                        isConfigured ? Text("Configured") : Text("Not Configured")
                    }
                } label: {
                    Text(verbatim: "JIT")
                }
            }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                let authorized = await jit.swipDebugIsAuthorized()
                guard !Task.isCancelled else { return }
                isConfigured = authorized
            }
        }

        private func authorizationChanged(_ authorized: Bool) {
            isConfigured = authorized
            jit.swipDebugAuthorizationChanged(authorized)
        }
    }

    struct JITAlertModifier: ViewModifier {
        let isEnabled: Bool

        @Environment(JITController.self) private var jit

        func body(content: Content) -> some View {
            WithPerceptionTracking {
                let alert: AlertState? = if isEnabled, let failure = jit.lastFailure {
                    if (failure as? SwipDebugError) == .localNetworkDenied {
                        .noLocalNetworkAccess
                    } else {
                        AlertState(String(localized: "Couldn’t Enable JIT"), errorMessage: failure.diagnosticMessage)
                    }
                } else {
                    nil
                }
                content
                    .alert(Binding<AlertState?> {
                        alert
                    } set: { _ in
                        jit.clearLastFailure()
                    })
            }
        }
    }
#endif
