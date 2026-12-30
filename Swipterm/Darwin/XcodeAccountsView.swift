#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI
    import SwiptermDarwin

    private extension XcodeTeam {
        var displayName: String {
            kind == .personal ? String(localized: "Personal Team") : name
        }

        var displayRole: String? {
            kind == .personal || role.isEmpty ? nil : role
        }
    }

    struct XcodeAccountsView: View {
        let store: XcodeStore
        @Binding var path: [XcodeRoute]
        @Binding var alert: AlertState?
        let accounts: [String]
        let isLoading: Bool
        let refresh: @MainActor () async -> Void
        let addAccount: () -> Void
        let didSignOut: (String) -> Void

        @State private var isSigningOut = false
        @State private var signingOut: String?

        var body: some View {
            WithPerceptionTracking {
                let hasXcode = store.hasInstallations
                Form {
                    ForEach(accounts, id: \.self) { account in
                        let label = WithPerceptionTracking {
                            XcodeLabel(title: store.accountName(for: account), detail: account)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        Group {
                            if hasXcode {
                                NavigationLinkCompat(value: XcodeRoute.account(account), path: $path) {
                                    label
                                }
                            } else {
                                label
                            }
                        }
                        .swipeActions(allowsFullSwipe: false) {
                            Button("Sign Out") { signingOut = account }
                                .tint(.red)
                                .disabled(isLoading)
                        }
                    }
                }
                .overlay {
                    if accounts.isEmpty, !hasXcode {
                        ContentUnavailableViewCompat(
                            title: "Xcode Required", systemImage: "icloud.and.arrow.down",
                            description: "You can sign in after installing Xcode."
                        )
                    }
                }
                .disabled(isSigningOut)
                .navigationTitle("Accounts")
                .toolbarItemCompat(isPresent: hasXcode, placement: .navigationBarTrailing) {
                    Button(action: addAccount) {
                        Label("Add Account", systemImage: "plus")
                    }
                    .disabled(isLoading || isSigningOut)
                }
                .modifier(SignOutConfirmation(
                    account: $signingOut, isSigningOut: $isSigningOut, alert: $alert, didSignOut: didSignOut
                ))
                .refreshable { if !isSigningOut { await refresh() } }
            }
        }
    }

    struct XcodeAccountView: View {
        let store: XcodeStore
        let account: String
        @Binding var path: [XcodeRoute]
        @Binding var alert: AlertState?
        let didSignOut: (String) -> Void

        @Environment(\.appServices) private var services
        @State private var teams: [XcodeTeam]?
        @State private var isLoading = false
        @State private var didFail = false
        @State private var isSigningOut = false

        var body: some View {
            Form {
                if let teams {
                    if teams.isEmpty {
                        ContentUnavailableViewCompat(title: "No Teams", systemImage: "person.3")
                            .listRowBackground(Color.clear)
                    } else {
                        Section("Teams") {
                            ForEach(teams) { team in
                                NavigationLinkCompat(value: XcodeRoute.team(account, team), path: $path) {
                                    XcodeLabel(title: team.displayName, detail: team.displayRole)
                                }
                            }
                        }
                    }
                }
                if teams != nil || didFail {
                    SignOutSection(
                        account: account, isSigningOut: $isSigningOut, alert: $alert, didSignOut: didSignOut
                    )
                    .disabled(isLoading)
                }
            }
            .overlay {
                if teams == nil, !didFail { ProgressView() }
            }
            .disabled(isSigningOut)
            .modifier(XcodeAccountTitle(store: store, account: account))
            .refreshable { if !isSigningOut { await load() } }
            .task { if teams == nil { await load() } }
        }

        private func load() async {
            guard !isLoading else { return }
            isLoading = true
            didFail = false
            defer { isLoading = false }
            do {
                let output = try await services.perform(XcodeTeamListOperation.self, input: .init(account: account))
                teams = output.teams.map {
                    XcodeTeam(id: $0.id, name: $0.name, role: $0.role, kind: XcodeTeam.Kind(rawValue: $0.kind) ?? .developer)
                }
            } catch {
                guard !Task.isCancelled else { return }
                didFail = true
                alert = .xcodeLoadFailure(String(localized: "Couldn’t Load Teams"), error: error, retry: load)
            }
        }
    }

    private struct XcodeAccountTitle: ViewModifier {
        let store: XcodeStore
        let account: String

        func body(content: Content) -> some View {
            WithPerceptionTracking {
                let name = Text(verbatim: store.accountName(for: account))
                let email = Text(verbatim: account)
                if #available(iOS 26, *) {
                    content
                        .navigationTitle(name)
                        .navigationSubtitle(email)
                } else {
                    content
                        .navigationTitle(name)
                        .toolbar {
                            ToolbarItem(placement: .principal) {
                                VStack(spacing: 0) {
                                    name.font(.headline)
                                    email.font(.caption).foregroundStyle(.secondary)
                                }
                                .lineLimit(1)
                                .truncationMode(.middle)
                            }
                        }
                }
            }
        }
    }

    private struct SignOutSection: View {
        let account: String
        @Binding var isSigningOut: Bool
        @Binding var alert: AlertState?
        let didSignOut: (String) -> Void

        @State private var signingOut: String?

        var body: some View {
            Section {
                Button(role: .destructive) {
                    signingOut = account
                } label: {
                    HStack {
                        Text("Sign Out")
                        if isSigningOut {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .modifier(SignOutConfirmation(
                    account: $signingOut, isSigningOut: $isSigningOut, alert: $alert, didSignOut: didSignOut
                ))
            }
        }
    }

    private struct SignOutConfirmation: ViewModifier {
        @Binding var account: String?
        @Binding var isSigningOut: Bool
        @Binding var alert: AlertState?
        let didSignOut: (String) -> Void

        @Environment(\.appServices) private var services

        func body(content: Content) -> some View {
            content.confirmationDialog(
                "Sign Out of \(account ?? "")?",
                isPresented: Binding { account != nil } set: { if !$0 { account = nil } },
                titleVisibility: .visible,
                presenting: account
            ) { account in
                Button("Sign Out", role: .destructive) {
                    isSigningOut = true
                    Task {
                        defer { isSigningOut = false }
                        do {
                            let removed = try await services.perform(
                                XcodeAccountLogoutOperation.self,
                                input: .init(account: account)
                            )
                            didSignOut(removed.username)
                        } catch {
                            alert = AlertState(String(localized: "Couldn’t Sign Out"), errorMessage: error.diagnosticMessage)
                        }
                    }
                }
            }
        }
    }

    struct XcodeTeamView: View {
        let store: XcodeStore
        let account: String
        let team: XcodeTeam
        @Binding var path: [XcodeRoute]
        @Binding var alert: AlertState?

        @Environment(\.appServices) private var services
        @State private var isDownloading = false

        var body: some View {
            Form {
                if let role = team.displayRole {
                    Section {
                        LabeledContentCompat("Role", value: role)
                    }
                }
                if team.kind != .appStoreConnect {
                    Section {
                        NavigationLinkCompat(value: XcodeRoute.certificates(account, team), path: $path) {
                            Text("Manage Certificates")
                        }
                        Button(action: downloadProfiles) {
                            HStack {
                                Text("Download Manual Profiles")
                                if isDownloading {
                                    Spacer()
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(isDownloading)
                    }
                }
            }
            .navigationTitle(Text(verbatim: team.displayName))
        }

        private func downloadProfiles() {
            isDownloading = true
            Task {
                defer { isDownloading = false }
                do {
                    _ = try await services.perform(
                        XcodeProfileDownloadOperation.self,
                        input: .init(account: account, team: team.id)
                    )
                } catch {
                    alert = AlertState(String(localized: "Error Downloading Profiles"), errorMessage: error.diagnosticMessage)
                }
            }
        }
    }
#endif
