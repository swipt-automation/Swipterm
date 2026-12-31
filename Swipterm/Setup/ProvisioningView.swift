import Perception
import SwiftUI

struct ProvisioningView: View {
    let creation: ContainerCreation

    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            ConsoleView(console: creation.console, isRunning: creation.state == .running)
                .navigationTitle(Text(verbatim: creation.name))
                .navigationBarTitleDisplayMode(.inline)
                .toolbarItemCompat(isPresent: creation.state == .running, placement: creation.activatesWhenFinished ? .cancellationAction : .primaryAction) {
                    Button("Cancel", role: .cancel, action: creation.cancel)
                }
                .alert($alert)
                .onChangeCompat(of: creation.state, initial: true) { state in
                    guard case let .failed(message) = state else {
                        alert = nil
                        return
                    }
                    alert = AlertState(String(localized: "Couldn’t Create Container"), errorMessage: message, recoveryActions: [
                        AlertState.Action(label: String(localized: "Retry"), role: nil, perform: creation.start),
                        AlertState.Action(label: String(localized: "Cancel"), role: .cancel, perform: creation.cancel),
                    ])
                }
        }
    }
}
