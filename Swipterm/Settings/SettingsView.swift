import Perception
import SwiftUI
import UIKit

struct SettingsView: View {
    @Environment(ContainerStore.self) private var store
    @Environment(AppSettings.self) private var settings
    let dismiss: () -> Void
    @State private var path: [ContainerRoute] = []
    @State private var isImportingContainer = false

    var body: some View {
        WithPerceptionTracking {
            NavigationStackCompat(path: $path) {
                Form {
                    #if DEBUG || SIDELOAD
                        let platform = store.activeContainer?.metadata.platform
                        let showsJIT = platform?.supportsJIT == true
                        if showsJIT || AppSigning.teamIdentifier != nil {
                            Section("Engine") {
                                if showsJIT, let platform {
                                    JITRow(platform: platform)
                                }
                                if AppSigning.teamIdentifier != nil {
                                    DeveloperCertificateRow()
                                }
                            }
                        }
                    #endif
                    ContainerListSection {
                        path.append(.newContainer)
                    } onImport: {
                        isImportingContainer = true
                    } row: { container in
                        NavigationLinkCompat(value: ContainerRoute.container(container.id), path: $path) {
                            ContainerLabel(container: container)
                        }
                    } creationRow: { creation in
                        NavigationLinkCompat(value: ContainerRoute.creation(creation.id), path: $path) {
                            ContainerCreationLabel(creation: creation)
                        }
                    }
                    Section("Statistics") {
                        NavigationLink("Power Usage") {
                            PowerUsageView()
                        }
                    }
                    Section("Terminal") {
                        NavigationLink("Ghostty Configuration") {
                            GhosttyConfigurationView(settings: settings)
                        }
                    }
                }
                .navigationTitle("Settings")
                .navigationBarTitleDisplayMode(.inline)
                .modifier(ContainerDestinationModifier(path: $path, dismissSettings: dismiss))
                .modifier(ContainerImporterModifier(isPresented: $isImportingContainer) { creation in
                    path.append(.creation(creation.id))
                })
            }
            .interactiveDismissDisabled(!store.exportProgress.isEmpty)
            #if DEBUG || SIDELOAD
                .modifier(CertificateImportFailureModifier(isEnabled: true))
                .modifier(JITAlertModifier(isEnabled: true))
            #endif
        }
    }
}
