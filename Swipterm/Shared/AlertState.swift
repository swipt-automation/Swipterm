#if os(iOS)
    import SwiftUI
    import UIKit

    struct AlertState {
        struct Action {
            var label: String
            var role: ButtonRole?
            var keepsPresented = false
            var perform: () -> Void
        }

        var title: String
        var message: String
        var actions: [Action]

        init(title: String, message: String = "", actions: [Action] = [Action(label: String(localized: "OK"), role: .cancel) {}]) {
            self.title = title
            self.message = message
            self.actions = actions
        }

        init(_ failure: String, errorMessage: String, actions extraActions: [Action] = []) {
            self.init(failure, errorMessage: errorMessage, actions: extraActions, requiresRecovery: false)
        }

        init(_ failure: String, errorMessage: String, recoveryActions: [Action]) {
            self.init(failure, errorMessage: errorMessage, actions: recoveryActions, requiresRecovery: true)
        }

        private init(_ failure: String, errorMessage: String, actions: [Action], requiresRecovery: Bool) {
            let message = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
            var actions = actions
            if !message.isEmpty {
                actions.insert(Action(label: String(localized: "Copy"), role: nil, keepsPresented: requiresRecovery) {
                    UIPasteboard.general.string = "\(failure)\n\(message)"
                }, at: 0)
            }
            if requiresRecovery {
                // SwiftUI adds an implicit Cancel button to alerts with a destructive action.
                for index in actions.indices where actions[index].role == .destructive {
                    actions[index].role = nil
                }
            } else {
                actions.append(Action(label: String(localized: "OK"), role: .cancel) {})
            }
            self.init(title: failure, message: message, actions: actions)
        }

        static var noLocalNetworkAccess: AlertState {
            AlertState(
                title: String(localized: "No Local Network Access"),
                actions: [
                    Action(label: String(localized: "Open Settings"), role: nil) {
                        UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                    },
                    Action(label: String(localized: "OK"), role: .cancel) {},
                ]
            )
        }

        private static var pending: [AlertState] = []

        nonisolated static func report(_ title: String, error: any Error, context: String? = nil) {
            let message = (context.map { $0 + ": " } ?? "") + error.diagnosticMessage
            Task { @MainActor in
                report(AlertState(title, errorMessage: message))
            }
        }

        static func report(_ alert: AlertState) {
            guard !pending.contains(where: { $0.title == alert.title && $0.message == alert.message }) else { return }
            pending.append(alert)
            guard pending.count == 1 else { return }
            Task {
                while let next = pending.first {
                    if UIApplication.shared.applicationState == .background {
                        for await _ in NotificationCenter.default.notifications(named: UIApplication.didBecomeActiveNotification) {
                            break
                        }
                    }
                    guard let presenter = try? HostModalPresenter.topViewController(),
                          presenter.viewIfLoaded?.window != nil, presenter.presentedViewController == nil,
                          !(presenter is UIAlertController), !presenter.isBeingPresented
                    else {
                        try? await Task.sleep(seconds: 0.3)
                        continue
                    }
                    let controller = UIAlertController(title: next.title, message: next.message, preferredStyle: .alert)
                    let selected = await withCheckedContinuation { continuation in
                        for action in next.actions {
                            controller.addAction(UIAlertAction(title: action.label, style: action.role == .cancel ? .cancel : .default) { _ in
                                continuation.resume(returning: action)
                            })
                        }
                        ModalPresentations.app.present(controller, from: presenter)
                    }
                    ModalPresentations.app.didDismiss(controller)
                    if !selected.keepsPresented {
                        pending.removeFirst()
                    }
                    selected.perform()
                }
            }
        }
    }

    extension View {
        func alert(_ state: Binding<AlertState?>) -> some View {
            alert(
                state.wrappedValue?.title ?? "",
                isPresented: Binding { state.wrappedValue != nil } set: {
                    if !$0 {
                        state.wrappedValue = nil
                    }
                },
                presenting: state.wrappedValue
            ) { alert in
                ForEach(alert.actions.indices, id: \.self) { index in
                    let action = alert.actions[index]
                    Button(action.label, role: action.role) {
                        action.perform()
                        if action.keepsPresented {
                            DispatchQueue.main.async {
                                if state.wrappedValue == nil {
                                    state.wrappedValue = alert
                                }
                            }
                        }
                    }
                }
            } message: { alert in
                if !alert.message.isEmpty {
                    Text(verbatim: alert.message)
                }
            }
        }
    }
#else
    import Foundation
    import os

    struct AlertState {
        struct Action {
            enum Role {
                case cancel
                case destructive
            }

            var label: String
            var role: Role?
            var keepsPresented = false
            var perform: () -> Void
        }

        private nonisolated static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Swipterm", category: "alert")

        var title: String
        var message: String
        var actions: [Action]

        init(title: String, message: String = "", actions: [Action] = []) {
            self.title = title
            self.message = message
            self.actions = actions
        }

        init(_ failure: String, errorMessage: String, actions: [Action] = []) {
            self.init(title: failure, message: errorMessage.trimmingCharacters(in: .whitespacesAndNewlines), actions: actions)
        }

        init(_ failure: String, errorMessage: String, recoveryActions: [Action]) {
            self.init(failure, errorMessage: errorMessage, actions: recoveryActions)
        }

        nonisolated static func report(_ title: String, error: any Error, context: String? = nil) {
            write(title, message: (context.map { $0 + ": " } ?? "") + error.diagnosticMessage)
        }

        static func report(_ alert: AlertState) {
            write(alert.title, message: alert.message)
        }

        private nonisolated static func write(_ title: String, message: String) {
            let text = message.isEmpty ? title : "\(title): \(message)"
            logger.error("\(text, privacy: .public)")
            fputs(text + "\n", stderr)
        }
    }
#endif
