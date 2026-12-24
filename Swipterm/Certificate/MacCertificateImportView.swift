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

        @Environment(DeveloperCertificateStore.self) private var store
        @Environment(\.dismiss) private var dismiss

        @State private var discovery = MacDiscovery()
        @State private var host = ""
        @State private var username = ""
        @State private var password = ""
        @State private var task: Task<Void, Never>?
        @State private var alert: AlertState?
        @FocusState private var focusedField: Field?

        private var isImporting: Bool { task != nil }

        private var parsedEndpoint: Endpoint? {
            Endpoint(parsing: host)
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
                    if newState == .permissionDenied {
                        alert = .noLocalNetworkAccess
                    }
                }
            }
        }

        @ViewBuilder
        private var discoveryPlaceholder: some View {
            if case let .failed(message) = discovery.state {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Search Failed")
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else if discovery.hasSearched || discovery.state == .permissionDenied {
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
            guard canImport, let endpoint = parsedEndpoint else { return }
            let resolvedUsername = effectiveUsername
            let enteredPassword = password
            focusedField = nil
            task = Task {
                defer { task = nil }
                do {
                    let imported = try await MacCertificateImport.fetch(
                        host: endpoint.host,
                        port: endpoint.port,
                        username: resolvedUsername,
                        password: enteredPassword,
                        teamIdentifier: AppSigning.teamIdentifier,
                        preferredSHA1Fingerprints: AppSigning.requiredCertificateSHA1s
                    )
                    guard !Task.isCancelled else { return }
                    try store.saveImportedCertificate(imported.pkcs12, password: imported.password)
                    dismiss()
                } catch is CancellationError {
                    return
                } catch MacCertificateError.localNetworkDenied {
                    alert = .noLocalNetworkAccess
                } catch {
                    alert = AlertState(
                        String(localized: "Couldn’t Import Developer Certificate"),
                        errorMessage: Self.describe(error)
                    )
                }
            }
        }

        private static func describe(_ error: Error) -> String {
            switch error {
            case MacCertificateError.authenticationFailed:
                String(localized: "The username or password is incorrect.")
            case MacCertificateError.certificateNotFound:
                if let teamIdentifier = AppSigning.teamIdentifier {
                    String(localized: "No matching developer certificate for team \(teamIdentifier) was found on this Mac.")
                } else {
                    String(localized: "No matching developer certificate was found on this Mac.")
                }
            case MacCertificateError.keychainLocked:
                String(localized: "The keychain on this Mac couldn’t be unlocked.")
            default:
                error.localizedDescription
            }
        }
    }

    private struct Endpoint {
        let username: String?
        let host: String
        let port: UInt16

        var displayAddress: String {
            port == 22 ? host : "\(host):\(port)"
        }

        init?(parsing raw: String) {
            var value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { return nil }
            if let schemeEnd = value.range(of: "://") {
                guard value[..<schemeEnd.lowerBound].lowercased() == "ssh" else { return nil }
                value = String(value[schemeEnd.upperBound...])
            }
            if let slash = value.firstIndex(of: "/") {
                value = String(value[..<slash])
            }
            var parsedUser: String?
            if let at = value.lastIndex(of: "@") {
                let user = String(value[..<at]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !user.isEmpty { parsedUser = user }
                value = String(value[value.index(after: at)...])
            }
            guard !value.isEmpty else { return nil }
            let parsedHost: String
            var parsedPort: UInt16 = 22
            if value.hasPrefix("[") {
                guard let closing = value.firstIndex(of: "]") else { return nil }
                parsedHost = String(value[value.index(after: value.startIndex) ..< closing])
                let remainder = value[value.index(after: closing)...]
                if !remainder.isEmpty {
                    guard remainder.hasPrefix(":"),
                          let port = UInt16(remainder.dropFirst()),
                          port != 0
                    else { return nil }
                    parsedPort = port
                }
            } else if let colon = value.lastIndex(of: ":"), value.firstIndex(of: ":") == colon {
                parsedHost = String(value[..<colon])
                guard let port = UInt16(value[value.index(after: colon)...]), port != 0 else { return nil }
                parsedPort = port
            } else {
                parsedHost = value
            }
            guard !parsedHost.isEmpty, !parsedHost.contains(where: \.isWhitespace) else { return nil }
            username = parsedUser
            host = parsedHost
            port = parsedPort
        }
    }
#endif
