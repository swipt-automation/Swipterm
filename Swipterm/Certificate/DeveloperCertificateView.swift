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
            store.isConfigured ? "Configured (certificate)" : "Not Configured (certificate)"
        }
    }

    struct DeveloperCertificateView: View {
        @Environment(DeveloperCertificateStore.self) private var store
        @Environment(\.appServices) private var services

        @State private var isReimporting = false
        @State private var confirmingClear = false
        @State private var alert: AlertState?

        var body: some View {
            WithPerceptionTracking {
                Group {
                    if store.isConfigured {
                        CertificatePage(isConfigured: true) {
                            Button {
                                isReimporting = true
                            } label: {
                                Text("Reimport…")
                                    .frame(maxWidth: .infinity)
                            }
                            Button(role: .destructive) {
                                confirmingClear = true
                            } label: {
                                Text("Remove")
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .navigationDestinationCompat(isPresented: $isReimporting) {
                            DeveloperCertificateSetupView {
                                isReimporting = false
                            }
                        }
                        .confirmationDialog(
                            "Remove Developer Certificate?",
                            isPresented: $confirmingClear,
                            titleVisibility: .visible
                        ) {
                            Button("Remove", role: .destructive) {
                                Task {
                                    do {
                                        _ = try await services.perform(CertificateClearOperation.self)
                                    } catch {
                                        alert = AlertState(
                                            String(localized: "Couldn’t Remove Developer Certificate"),
                                            errorMessage: error.diagnosticMessage
                                        )
                                    }
                                }
                            }
                        }
                        .alert($alert)
                    } else {
                        DeveloperCertificateSetupView()
                    }
                }
            }
        }
    }

    struct DeveloperCertificateSetupView: View {
        var onImported: (() -> Void)?

        @Environment(DeveloperCertificateStore.self) private var store
        @Environment(\.appServices) private var services
        @State private var isPresentingFileImporter = false
        @State private var isPresentingMacImporter = false
        @State private var revisionBeforeMacSheet: Int?
        @State private var isPresentingPassword = false
        @State private var pendingFile = Data()
        @State private var alert: AlertState?

        var body: some View {
            WithPerceptionTracking {
                CertificatePage(isConfigured: false) {
                    Button {
                        isPresentingFileImporter = true
                    } label: {
                        Text("Import from File")
                            .frame(maxWidth: .infinity)
                    }
                    if store.canImportFromSideStore {
                        Button(action: importFromSideStore) {
                            Text("Import from SideStore")
                                .frame(maxWidth: .infinity)
                        }
                    }
                    Button {
                        revisionBeforeMacSheet = store.revision
                        isPresentingMacImporter = true
                    } label: {
                        Text("Import from Mac")
                            .frame(maxWidth: .infinity)
                    }
                }
                .fileImporter(isPresented: $isPresentingFileImporter, allowedContentTypes: [.pkcs12]) { result in
                    do {
                        let url = try result.get()
                        pendingFile = try url.withSecurityScopedAccess { try Data(contentsOf: url) }
                        isPresentingPassword = true
                    } catch {
                        alert = AlertState(
                            String(localized: "Couldn’t Import Developer Certificate"),
                            errorMessage: error.diagnosticMessage
                        )
                    }
                }
                .sheet(isPresented: $isPresentingMacImporter, onDismiss: { revisionBeforeMacSheet = nil }) {
                    MacCertificateImportView()
                }
                .valueAlert(String(localized: "Password"), isPresented: $isPresentingPassword) { password in
                    let data = pendingFile
                    pendingFile = Data()
                    Task {
                        do {
                            _ = try await services.perform(
                                CertificateImportFileOperation.self,
                                input: .init(filePath: nil, pkcs12Data: data, password: password)
                            )
                        } catch is CancellationError {
                        } catch {
                            alert = AlertState(
                                String(localized: "Couldn’t Import Developer Certificate"),
                                errorMessage: error.diagnosticMessage
                            )
                        }
                    }
                }
                .alert($alert)
                .onChangeCompat(of: revisionBeforeMacSheet ?? store.revision) {
                    if store.isConfigured { onImported?() }
                }
            }
        }

        private func importFromSideStore() {
            Task {
                do {
                    _ = try await services.perform(CertificateImportSideStoreOperation.self)
                } catch {
                    alert = AlertState(
                        String(localized: "Couldn’t Import Developer Certificate"),
                        errorMessage: error.diagnosticMessage
                    )
                }
            }
        }
    }

    private struct CertificatePage<Actions: View>: View {
        let isConfigured: Bool
        @ViewBuilder let actions: () -> Actions

        var body: some View {
            GeometryReader { proxy in
                ScrollView {
                    VStack(spacing: 24) {
                        Image(systemName: "signature")
                            .font(.system(size: 56))
                            .foregroundStyle(.tint)
                            .overlay(alignment: .bottomTrailing) {
                                if isConfigured {
                                    Image(systemName: "checkmark.circle.fill")
                                        .font(.system(size: 27))
                                        .foregroundStyle(.white, .green)
                                        .background(.background, in: Circle().inset(by: -2))
                                        .offset(x: 4, y: 4)
                                }
                            }
                            .accessibilityHidden(true)
                        let title = isConfigured ? Text("Developer Certificate Configured") : Text("Set Up Developer Certificate")
                        title.font(.largeTitle.bold())
                        let message = isConfigured
                            ? Text("Swipterm can run macOS containers at native speed.")
                            : Text("Swipterm uses a developer certificate to run macOS containers at native speed.")
                        message
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: 520)
                    }
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity, minHeight: proxy.size.height)
                }
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8, content: actions)
                    .buttonStyle(CertificateButtonStyle(prominent: isConfigured))
                    .controlSize(.large)
                    .frame(maxWidth: 480)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 8)
            }
            .navigationBarTitleDisplayMode(.inline)
        }
    }

    private struct CertificateButtonStyle: PrimitiveButtonStyle {
        let prominent: Bool

        @ViewBuilder
        func makeBody(configuration: Configuration) -> some View {
            if #available(iOS 26, *) {
                if prominent {
                    Button(configuration).buttonStyle(.glassProminent)
                } else {
                    Button(configuration).buttonStyle(.glass)
                }
            } else if prominent {
                Button(configuration).buttonStyle(.borderedProminent)
            } else {
                Button(configuration).buttonStyle(.bordered)
            }
        }
    }

    struct CertificateImportFailureModifier: ViewModifier {
        let isEnabled: Bool

        @Environment(DeveloperCertificateStore.self) private var store

        func body(content: Content) -> some View {
            WithPerceptionTracking {
                let alert = isEnabled ? store.callbackFailure.map {
                    AlertState(String(localized: "Couldn’t Import Developer Certificate"), errorMessage: $0.diagnosticMessage)
                } : nil
                content
                    .alert(Binding<AlertState?> {
                        alert
                    } set: { _ in
                        store.clearCallbackFailure()
                    })
            }
        }
    }
#endif
