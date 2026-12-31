#if DEBUG || SIDELOAD
    import SwiftUI

    private extension XcodeCertificate.Status {
        var title: LocalizedStringKey? {
            switch self {
            case .valid: nil
            case .missingPrivateKey: "Missing Private Key"
            case .revoked: "Revoked"
            case .expired: "Expired"
            case .notInKeychain: "Not in Keychain"
            }
        }
    }

    struct XcodeCertificatesView: View {
        let store: XcodeStore
        let account: String
        let team: XcodeTeam
        @Binding var path: [XcodeRoute]
        @Binding var alert: AlertState?
        @Binding var revokedCertificateID: String?

        @Environment(\.appServices) private var services
        @Environment(\.dismiss) private var dismiss
        @State private var certificates: XcodeCertificateList?
        @State private var isLoading = false
        @State private var isCreating = false
        @State private var choosingType = false

        var body: some View {
            Form {
                if let certificates {
                    let groups = Dictionary(grouping: certificates.items, by: \.typeName)
                    ForEach(groups.keys.sorted(), id: \.self) { type in
                        Section {
                            ForEach(groups[type]!) { certificate in
                                NavigationLinkCompat(value: XcodeRoute.certificate(account, team, certificate), path: $path) {
                                    CertificateLabel(certificate: certificate)
                                }
                            }
                        } header: {
                            Text(verbatim: type).textCase(nil)
                        }
                    }
                }
            }
            .overlay {
                if certificates == nil, isLoading {
                    ProgressView()
                } else if let certificates, certificates.items.isEmpty {
                    ContentUnavailableViewCompat(
                        title: certificates.warning == nil ? "No Signing Certificates" : "Unavailable",
                        systemImage: "checkmark.seal"
                    )
                }
            }
            .navigationTitle("Certificates")
            .toolbarItemCompat(isPresent: certificates?.creationTypes.isEmpty == false, placement: .navigationBarTrailing) {
                if isCreating {
                    ProgressView()
                } else {
                    Button {
                        choosingType = true
                    } label: {
                        Label("Create Certificate", systemImage: "plus")
                    }
                    .disabled(isLoading)
                    .confirmationDialog("Create Certificate", isPresented: $choosingType, titleVisibility: .visible) {
                        ForEach((certificates?.creationTypes ?? []).sorted { $0.name < $1.name }) { type in
                            Button(type.name) { create(type) }
                        }
                    }
                }
            }
            .disabled(isCreating)
            .refreshable { if !isCreating { await load() } }
            .onChangeCompat(of: revokedCertificateID, initial: true) { id in
                guard let id else { return }
                certificates?.items.removeAll { $0.id == id }
                revokedCertificateID = nil
            }
            .task { if certificates == nil { await load() } }
        }

        private func load() async {
            guard !isLoading else { return }
            isLoading = true
            defer { isLoading = false }
            do {
                let output = try await services.perform(
                    XcodeSigningCertListOperation.self,
                    input: .init(account: account, team: team.id)
                )
                guard !Task.isCancelled else { return }
                certificates = output.certificates
                if let warning = output.certificates.warning {
                    alert = .xcodeLoadFailure(
                        String(localized: "Couldn’t Load Certificates"),
                        error: DarwinError(.portalFailed, warning),
                        retry: load
                    )
                }
            } catch {
                guard !Task.isCancelled else { return }
                alert = .xcodeLoadFailure(
                    String(localized: "Couldn’t Load Certificates"), error: error, retry: load,
                    dismiss: certificates == nil ? dismiss : nil
                )
            }
        }

        private func create(_ type: XcodeCertificateList.CreationType) {
            isCreating = true
            Task {
                defer { isCreating = false }
                do {
                    let output = try await services.perform(
                        XcodeSigningCertCreateOperation.self,
                        input: .init(type: type.id, team: team.id, account: account)
                    )
                    certificates = output.certificates
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Create Certificate"), errorMessage: error.diagnosticMessage)
                }
            }
        }
    }

    struct XcodeCertificateView: View {
        let store: XcodeStore
        let account: String
        let team: XcodeTeam
        let certificate: XcodeCertificate
        @Binding var alert: AlertState?
        let didRevoke: () -> Void

        @Environment(\.appServices) private var services
        @Environment(\.dismiss) private var dismiss
        @State private var confirmingRevoke = false
        @State private var isRevoking = false

        var body: some View {
            Form {
                Section {
                    LabeledContentCompat("Name", value: certificate.name)
                    if !certificate.creator.isEmpty {
                        LabeledContentCompat("Creator", value: certificate.creator)
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("Serial Number")
                        Text(verbatim: certificate.id)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if certificate.issued.timeIntervalSince1970 > 0 {
                        LabeledContentCompat("Date Created") {
                            Text(certificate.issued, format: .dateTime.year().month().day())
                        }
                    }
                    LabeledContentCompat("Expiration Date") {
                        Text(certificate.expires, format: .dateTime.year().month().day())
                    }
                    if let status = certificate.status.title {
                        LabeledContentCompat("Status") {
                            Text(status)
                        }
                    }
                }
                if certificate.canRevoke {
                    Section {
                        Button(role: .destructive) {
                            confirmingRevoke = true
                        } label: {
                            HStack {
                                Text("Revoke")
                                if isRevoking {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isRevoking)
                        .alert("Revoke Certificate?", isPresented: $confirmingRevoke) {
                            Button("Revoke", role: .destructive) { revoke() }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            Text("Apps and provisioning profiles that use this certificate may stop working.")
                        }
                    }
                }
            }
            .navigationTitle("Details")
            .navigationBarTitleDisplayMode(.inline)
        }

        private func revoke() {
            isRevoking = true
            Task {
                defer { isRevoking = false }
                do {
                    _ = try await services.perform(
                        XcodeSigningCertRevokeOperation.self,
                        input: .init(serial: certificate.id, team: team.id, account: account)
                    )
                    didRevoke()
                    dismiss()
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Revoke Certificate"), errorMessage: error.diagnosticMessage)
                }
            }
        }
    }

    private struct CertificateLabel: View {
        let certificate: XcodeCertificate

        var body: some View {
            HStack(spacing: 12) {
                XcodeLabel(
                    title: certificate.title.isEmpty ? certificate.name : certificate.title,
                    detail: String(localized: "Expires \(certificate.expires.formatted(date: .abbreviated, time: .omitted))")
                )
                .lineLimit(1)
                .truncationMode(.middle)
                if let status = certificate.status.title {
                    Spacer(minLength: 0)
                    Text(status)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .layoutPriority(1)
                }
            }
        }
    }
#endif
