#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI
    import UniformTypeIdentifiers

    struct DeveloperCertificateRow: View {
        @Environment(DeveloperCertificateStore.self) private var store

        var body: some View {
            WithPerceptionTracking {
                NavigationLink {
                    DeveloperCertificateView()
                } label: {
                    LabeledContentCompat("Developer Certificate") {
                        Text(statusText)
                    }
                }
            }
        }

        private var statusText: LocalizedStringKey {
            switch store.status {
            case .notConfigured: "Not Configured (certificate)"
            case .valid: "Configured (certificate)"
            case .expired: "Expired"
            case .teamMismatch: "Team Mismatch"
            }
        }
    }

    struct DeveloperCertificateView: View {
        @Environment(DeveloperCertificateStore.self) private var store

        @State private var isPresentingFileImporter = false
        @State private var isPresentingMacImporter = false
        @State private var isPresentingPassword = false
        @State private var isConfirmingDelete = false
        @State private var pendingFile = Data()
        @State private var alert: AlertState?

        var body: some View {
            WithPerceptionTracking {
                Form {
                    if let certificate = store.certificate {
                        Section {
                            LabeledContentCompat("Name", value: certificate.name)
                            LabeledContentCompat("Team ID", value: certificate.teamIdentifier)
                            LabeledContentCompat("Expiration Date") {
                                Text(certificate.expirationDate, format: .dateTime.year().month().day())
                            }
                        }
                    }
                    Section("Actions") {
                        Button("Import from File") {
                            isPresentingFileImporter = true
                        }
                        Button("Import from Mac") {
                            isPresentingMacImporter = true
                        }
                        if store.canImportFromSideStore {
                            Button("Import from SideStore") {
                                store.importFromSideStore()
                            }
                        }
                        if store.certificate != nil {
                            Button("Delete", role: .destructive) {
                                isConfirmingDelete = true
                            }
                            .confirmationDialog("Delete Developer Certificate?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                                Button("Delete", role: .destructive) {
                                    do {
                                        try store.delete()
                                    } catch {
                                        alert = AlertState(
                                            String(localized: "Couldn’t Delete Developer Certificate"),
                                            errorMessage: error.localizedDescription
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
                .navigationTitle("Developer Certificate")
                .navigationBarTitleDisplayMode(.inline)
                .fileImporter(isPresented: $isPresentingFileImporter, allowedContentTypes: [.pkcs12]) { result in
                    do {
                        let url = try result.get()
                        pendingFile = try url.withSecurityScopedAccess { try Data(contentsOf: url) }
                        isPresentingPassword = true
                    } catch {
                        store.importFailure = error.localizedDescription
                    }
                }
                .sheet(isPresented: $isPresentingMacImporter) {
                    MacCertificateImportView()
                }
                .valueAlert(String(localized: "Password"), isPresented: $isPresentingPassword) { password in
                    store.importCertificate(pendingFile, password: password)
                }
                .alert($alert)
            }
        }
    }

    struct CertificateImportFailureModifier: ViewModifier {
        let isEnabled: Bool

        @Environment(DeveloperCertificateStore.self) private var store

        func body(content: Content) -> some View {
            WithPerceptionTracking {
                let alert = isEnabled ? store.importFailure.map {
                    AlertState(String(localized: "Couldn’t Import Developer Certificate"), errorMessage: $0)
                } : nil
                content
                    .alert(Binding<AlertState?> {
                        alert
                    } set: { _ in
                        store.importFailure = nil
                    })
            }
        }
    }
#endif
