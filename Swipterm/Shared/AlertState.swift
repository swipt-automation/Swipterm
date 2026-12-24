import SwiftUI
import UIKit

struct AlertState {
    struct Action {
        var label: String
        var role: ButtonRole?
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
        let message = errorMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        var actions = extraActions + [Action(label: String(localized: "OK"), role: .cancel) {}]
        if !message.isEmpty {
            actions.insert(Action(label: String(localized: "Copy"), role: nil) {
                UIPasteboard.general.string = "\(failure)\n\(message)"
            }, at: 0)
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
                Button(action.label, role: action.role, action: action.perform)
            }
        } message: { alert in
            if !alert.message.isEmpty {
                Text(alert.message)
            }
        }
    }
}
