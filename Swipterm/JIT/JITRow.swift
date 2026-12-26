#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI

    struct JITRow: View {
        let platform: ContainerPlatform
        @Environment(JITController.self) private var jit

        var body: some View {
            WithPerceptionTracking {
                let isEnabled = jit.isEnabled
                Toggle(isOn: Binding {
                    isEnabled
                } set: { enabled in
                    jit.setEnabled(enabled, for: platform)
                }) {
                    Text(verbatim: "JIT")
                }
            }
        }
    }

    struct JITAlertModifier: ViewModifier {
        let isEnabled: Bool

        @Environment(JITController.self) private var jit

        func body(content: Content) -> some View {
            WithPerceptionTracking {
                let alert = isEnabled ? jit.alert : nil
                content
                    .alert(Binding<AlertState?> {
                        alert
                    } set: { _ in
                        jit.alert = nil
                    })
            }
        }
    }
#endif
