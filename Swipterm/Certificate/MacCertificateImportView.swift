#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI
    import SwiptermKit

    struct MacCertificateImportView: View {
        private enum Field {
            case host
            case username
            case password
        }

        @Environment(\.appServices) private var services
        @Environment(\.dismiss) private var dismiss

        @State private var discovery = MacDiscovery()
        @State private var host = ""
        @State private var username = ""
        @State private var password = ""
        @State private var task: Task<Void, Never>?
        @State private var alert: AlertState?
        @FocusState private var focusedField: Field?

        private var isImporting: Bool { task != nil }

        private var parsedEndpoint: MacSSHEndpoint? {
            MacSSHEndpoint(parsing: host)
        }

        private var effectiveUsername: String {
            let typed = username.trimmingCharacters(in: .whitespacesAndNewlines)
            if !typed.isEmpty { return typed }
            return parsedEndpoint?.username ?? ""
        }

        private var canImport: Bool {
            !isImporting && parsedEndpoint != nil && !effectiveUsername.isEmpty && !password.isEmpty
        }

        var body: some View {
            WithPerceptionTracking {
                NavigationStackCompat {
                    Form {
                        Section {
                            LabeledContentCompat("Host") {
                                TextField("Host", text: $host, prompt: Text(verbatim: "mac.local"))
                                    .font(.body.monospaced())
                                    .foregroundStyle(.primary)
                                    .focused($focusedField, equals: .host)
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .keyboardType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .disableAutocorrection(true)
                                    .submitLabel(.next)
                                    .onSubmit { focusedField = .username }
                            }
                            LabeledContentCompat("Username") {
                                TextField("Username", text: $username, prompt: Text("Required"))
                                    .foregroundStyle(.primary)
                                    .focused($focusedField, equals: .username)
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .textContentType(.oneTimeCode)
                                    .textInputAutocapitalization(.never)
                                    .disableAutocorrection(true)
                                    .submitLabel(.next)
                                    .onSubmit { focusedField = .password }
                            }
                            LabeledContentCompat("Password") {
                                SecureField("Password", text: $password, prompt: Text("Required"))
                                    .foregroundStyle(.primary)
                                    .focused($focusedField, equals: .password)
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .textContentType(.oneTimeCode)
                                    .submitLabel(.go)
                                    .onSubmit(startImport)
                            }
                        } footer: {
                            if isImporting {
                                HStack(spacing: 8) {
                                    ProgressView()
                                        .controlSize(.small)
                                    Text("Importing…")
                                }
                            }
                        }
                        .disabled(isImporting)

                        if discovery.state == .browsing {
                            Section("Network") {
                                if discovery.computers.isEmpty {
                                    discoveryPlaceholder
                                }
                                ForEach(discovery.computers) { computer in
                                    Button {
                                        select(computer)
                                    } label: {
                                        HStack(spacing: 12) {
                                            Image(systemName: computer.systemImage)
                                                .foregroundStyle(.secondary)
                                                .frame(width: 24)
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(verbatim: computer.name)
                                                    .lineLimit(1)
                                                if let address = computer.displayAddress {
                                                    Text(verbatim: address)
                                                        .font(.footnote.monospaced())
                                                        .foregroundStyle(.secondary)
                                                        .lineLimit(1)
                                                }
                                            }
                                            Spacer()
                                            if let address = computer.displayAddress, address == parsedEndpoint?.displayAddress {
                                                Image(systemName: "checkmark")
                                                    .foregroundStyle(.tint)
                                            }
                                        }
                                    }
                                    .foregroundStyle(.primary)
                                    .disabled(computer.displayAddress == nil || isImporting)
                                }
                            }
                        }
                    }
                    .scrollDismissesKeyboardInteractivelyCompat()
                    .navigationTitle("Import from Mac")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", role: .cancel) {
                                task?.cancel()
                                dismiss()
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Import", action: startImport)
                                .disabled(!canImport)
                        }
                    }
                }
                .interactiveDismissDisabled(isImporting)
                .alert($alert)
                .onAppear { discovery.start() }
                .onDisappear {
                    task?.cancel()
                    task = nil
                    discovery.stop()
                }
                .onChangeCompat(of: discovery.state) { newState in
                    switch newState {
                    case .permissionDenied:
                        alert = .noLocalNetworkAccess
                    case let .failed(message):
                        alert = AlertState(
                            String(localized: "Search Failed"),
                            errorMessage: message,
                            actions: [
                                AlertState.Action(label: String(localized: "Try Again"), role: nil) {
                                    discovery.stop()
                                    discovery.start()
                                },
                            ]
                        )
                    case .idle, .browsing:
                        break
                    }
                }
            }
        }

        @ViewBuilder
        private var discoveryPlaceholder: some View {
            if discovery.hasSearched {
                Text("No Macs Found")
                    .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Looking for Macs…")
                }
                .foregroundStyle(.secondary)
            }
        }

        private func select(_ computer: MacDiscovery.Computer) {
            guard let address = computer.displayAddress else { return }
            host = address
            focusedField = username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .username : .password
        }

        private func startImport() {
            guard canImport else { return }
            let enteredHost = host
            let resolvedUsername = effectiveUsername
            let enteredPassword = password
            focusedField = nil
            task = Task {
                defer { task = nil }
                do {
                    _ = try await services.perform(
                        CertificateImportMacOperation.self,
                        input: .init(host: enteredHost, username: resolvedUsername, password: enteredPassword),
                        prompt: NonInteractivePromptChannel()
                    )
                    guard !Task.isCancelled else { return }
                    dismiss()
                } catch is CancellationError {
                    return
                } catch {
                    alert = AlertState(
                        String(localized: "Couldn’t Import Developer Certificate"),
                        errorMessage: error.diagnosticMessage
                    )
                }
            }
        }
    }
#endif
