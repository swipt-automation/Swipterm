#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI
    import SwiptermDarwin
    import UniformTypeIdentifiers

    enum XcodeRoute: Hashable {
        case accounts
        case account(String)
        case team(String, XcodeTeam)
        case certificates(String, XcodeTeam)
        case certificate(String, XcodeTeam, XcodeCertificate)
        case versions
        case major(String)
        case installation
    }

    extension AlertState {
        static func xcodeLoadFailure(
            _ title: String,
            error: any Error,
            retry: @escaping @MainActor () async -> Void,
            dismiss: DismissAction? = nil,
            dismissLabel: String = String(localized: "Back")
        ) -> AlertState {
            let retryAction = Action(label: String(localized: "Retry"), role: nil) {
                Task { await retry() }
            }
            guard let dismiss else {
                return AlertState(title, errorMessage: error.diagnosticMessage, actions: [retryAction])
            }
            return AlertState(title, errorMessage: error.diagnosticMessage, recoveryActions: [
                retryAction,
                Action(label: dismissLabel, role: nil) { dismiss() },
            ])
        }
    }

    struct XcodePanel: View {
        let store: XcodeStore

        @Environment(\.appServices) private var services
        @Environment(\.dismiss) private var dismiss
        @State private var editMode: EditMode = .inactive
        @State private var path: [XcodeRoute] = []
        @State private var accounts: [String] = []
        @State private var isLoadingAccounts = false
        @State private var isSigningIn = false
        @State private var revokedCertificateID: String?
        @State private var isLoading = false
        @State private var isImporting = false
        @State private var preparation: Task<Void, Never>?
        @State private var signInRelease: XcodeRelease?
        @State private var deletionTarget: DarwinXcode?
        @State private var alert: AlertState?

        init(store: XcodeStore, onInstall _: ((XcodeInstallation.Input) -> Void)? = nil) {
            self.store = store
        }

        var body: some View {
            WithPerceptionTracking {
                let installed = store.installed
                let hasInstallations = store.hasInstallations
                let deleting = store.deleting
                let releases = store.releases
                let isInstalling = store.isInstalling
                let installationTask = store.installationTask
                let isLoading = isLoading
                let latest = releases?.first { $0.channel == .release }
                NavigationStackCompat(path: $path) {
                    Form {
                        if let installationTask {
                            Section {
                                NavigationLinkCompat(value: XcodeRoute.installation, path: $path) {
                                    XcodeInstallationRow(task: installationTask)
                                }
                                if installationTask.state == .running {
                                    Button("Cancel", role: .destructive) {
                                        installationTask.cancel()
                                    }
                                }
                            }
                        }
                        if let installed {
                            if !installed.isEmpty {
                                Section("Installed") {
                                    ForEach(installed) { xcode in
                                        InstalledXcodeRow(
                                            xcode: xcode,
                                            version: version(of: xcode),
                                            isDeleting: deleting.contains(xcode.id)
                                        ) {
                                            if !editMode.isEditing { select(xcode) }
                                        }
                                        .deleteDisabled(editMode != .active || deleting.contains(xcode.id))
                                    }
                                    .onDelete { offsets in
                                        if let index = offsets.first { deletionTarget = installed[index] }
                                    }
                                }
                            }
                            Section("Available") {
                                if let latest {
                                    if !installed.contains(where: { $0.build == latest.build }) {
                                        XcodeReleaseRow(store: store, release: latest, isFeatured: true, onInstall: install)
                                    }
                                } else if releases == nil {
                                    LabeledContentCompat("Version") {
                                        if isLoading {
                                            ProgressView()
                                        } else {
                                            Button("Retry") {
                                                Task { await load() }
                                            }
                                        }
                                    }
                                    .frame(minHeight: 39)
                                }
                                NavigationLinkCompat(value: XcodeRoute.versions, path: $path) {
                                    Text("All Versions")
                                }
                                .disabled(releases == nil)
                                Button("Import from File") {
                                    isImporting = true
                                }
                                .disabled(isInstalling)
                            }
                        }
                    }
                    .overlay {
                        if installed == nil, isLoading { ProgressView() }
                    }
                    .refreshable { await load() }
                    .navigationTitle(Text(verbatim: "Xcode"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .navigationBarLeading) {
                            Button {
                                Task { await loadAccounts() }
                            } label: {
                                if isLoadingAccounts {
                                    ProgressView()
                                } else {
                                    Label("Accounts", systemImage: "person.crop.circle")
                                }
                            }
                            .disabled(editMode.isEditing || installed == nil || isLoadingAccounts)
                        }
                    }
                    .toolbarItemCompat(isPresent: hasInstallations, placement: .navigationBarTrailing) {
                        EditButton()
                    }
                    .environment(\.editMode, $editMode)
                    .onChangeCompat(of: hasInstallations) { hasInstallations in
                        if !hasInstallations { editMode = .inactive }
                    }
                    .navigationDestinationCompat(for: XcodeRoute.self, path: $path) { route in
                        Group {
                            switch route {
                            case .accounts:
                                XcodeAccountsView(
                                    store: store, path: $path, alert: $alert, accounts: accounts,
                                    isLoading: isLoadingAccounts, refresh: loadAccounts,
                                    addAccount: { isSigningIn = true }, didSignOut: didSignOut
                                )
                            case let .account(account):
                                XcodeAccountView(store: store, account: account, path: $path, alert: $alert, didSignOut: didSignOut)
                            case let .team(account, team):
                                XcodeTeamView(store: store, account: account, team: team, path: $path, alert: $alert)
                            case let .certificates(account, team):
                                XcodeCertificatesView(
                                    store: store, account: account, team: team,
                                    path: $path, alert: $alert, revokedCertificateID: $revokedCertificateID
                                )
                            case let .certificate(account, team, certificate):
                                XcodeCertificateView(store: store, account: account, team: team, certificate: certificate, alert: $alert) {
                                    revokedCertificateID = certificate.id
                                }
                            case .versions:
                                if let releases {
                                    XcodeVersionsView(store: store, releases: releases, path: $path, onInstall: install)
                                }
                            case let .major(major):
                                if let releases {
                                    XcodeMajorVersionView(store: store, releases: releases, major: major, onInstall: install)
                                }
                            case .installation:
                                if let installationTask {
                                    XcodeInstallationConsoleView(task: installationTask)
                                }
                            }
                        }
                        .navigationBarTitleDisplayMode(.inline)
                    }
                }
                .sheet(isPresented: $isSigningIn) {
                    AppleDeveloperSignInView(
                        anisetteServer: {
                            let mac = try await store.virtualMac()
                            return mac.usesAnisetteServer ? mac.server : nil
                        },
                        signIn: { prompt, server in
                            try await store.signIn(using: prompt, anisetteServer: server)
                        },
                        onSuccess: {
                            Task { await loadAccounts() }
                        }
                    )
                }
                .sheet(item: $signInRelease) { release in
                    AppleDeveloperSignInView { prompt, _ in
                        let prepared = try await store.prepare(.release(release), authentication: .password(prompt))
                        _ = try store.launchInstallation(prepared, services: services)
                    }
                }
                .fileImporter(isPresented: $isImporting, allowedContentTypes: [UTType(filenameExtension: "xip")!]) { result in
                    do {
                        try install(.archive(result.get()))
                    } catch {
                        alert = AlertState(String(localized: "Couldn’t Import File"), errorMessage: error.diagnosticMessage)
                    }
                }
                .confirmationDialog(
                    "Delete Xcode \(deletionTarget.map(displayName) ?? "")?",
                    isPresented: Binding { deletionTarget != nil } set: { if !$0 { deletionTarget = nil } },
                    titleVisibility: .visible,
                    presenting: deletionTarget
                ) { xcode in
                    Button("Delete", role: .destructive) {
                        delete(xcode)
                    }
                }
                .alert($alert)
                .onChangeCompat(of: installationTask?.state) { newState in
                    if case let .failed(_, message) = newState, let task = store.installationTask {
                        alert = AlertState(
                            String(localized: "Couldn’t Install Xcode"),
                            errorMessage: message,
                            recoveryActions: [
                                AlertState.Action(label: String(localized: "Retry"), role: nil) {
                                    try? task.retry()
                                },
                                AlertState.Action(label: String(localized: "Cancel"), role: .cancel) {
                                    task.cancel()
                                    store.dismissInstallationTask()
                                },
                            ]
                        )
                    }
                }
                .onChangeCompat(of: store.repairFailure != nil, initial: true) { hasRepairFailure in
                    if hasRepairFailure, let failure = store.repairFailure {
                        store.clearRepairFailure()
                        alert = AlertState(
                            String(localized: "Couldn’t Install System Components"),
                            errorMessage: failure.diagnosticMessage
                        )
                    }
                }
                .onDisappear {
                    preparation?.cancel()
                }
                .task {
                    await load()
                }
            }
        }

        private func loadAccounts() async {
            guard !isLoadingAccounts else { return }
            isLoadingAccounts = true
            defer { isLoadingAccounts = false }
            let origin = path
            do {
                let output = try await services.perform(XcodeAccountListOperation.self)
                guard !Task.isCancelled, path == origin else { return }
                showAccounts(output.accounts.map(\.username))
            } catch {
                guard !Task.isCancelled, path == origin else { return }
                alert = .xcodeLoadFailure(String(localized: "Couldn’t Load Accounts"), error: error, retry: loadAccounts)
            }
        }

        private func didSignOut(_ account: String) {
            showAccounts(accounts.filter { $0 != account })
        }

        private func showAccounts(_ accounts: [String]) {
            self.accounts = accounts
            if accounts.isEmpty, store.hasInstallations {
                path = []
                isSigningIn = true
            } else {
                path = [.accounts]
            }
        }

        private func version(of xcode: DarwinXcode) -> String {
            store.releases?.first { $0.build == xcode.build }?.displayVersion ?? xcode.version
        }

        private func displayName(of xcode: DarwinXcode) -> String {
            "\(version(of: xcode)) (\(xcode.build))"
        }

        private func load() async {
            guard !isLoading else { return }
            isLoading = true
            defer { isLoading = false }
            do {
                _ = try await services.perform(XcodeListOperation.self, input: .init(installedOnly: true))
            } catch {
                guard !Task.isCancelled else { return }
                alert = .xcodeLoadFailure(
                    String(localized: "Couldn’t Load Installed Versions"), error: error, retry: load,
                    dismiss: store.installed == nil ? dismiss : nil, dismissLabel: String(localized: "Close")
                )
                return
            }
            do {
                try await store.refreshReleases()
            } catch {
                guard !Task.isCancelled else { return }
                alert = AlertState(String(localized: "Couldn’t Load Versions"), errorMessage: error.diagnosticMessage)
            }
        }

        private func install(_ source: XcodeInstallation.Source) {
            guard preparation == nil else { return }
            preparation = Task {
                defer { preparation = nil }
                do {
                    switch source {
                    case let .archive(url):
                        _ = try await services.perform(
                            XcodeInstallOperation.self,
                            input: .init(source: .archiveURL(url), authentication: .savedOrPasskeyThenPrompt, detach: true)
                        )
                    case let .guestArchive(guestPath):
                        _ = try await services.perform(
                            XcodeInstallOperation.self,
                            input: .init(source: .invocationFile(guestPath), authentication: .savedOrPasskeyThenPrompt, detach: true)
                        )
                    case let .release(release):
                        do {
                            let prepared = try await store.prepare(
                                .release(release),
                                authentication: AppleDeveloperAuth.supportsPasskeys ? .passkey : .saved
                            )
                            _ = try store.launchInstallation(prepared, services: services)
                        } catch is AppleDeveloperAuth.SignInRequired {
                            signInRelease = release
                        }
                    }
                    if path == [.versions] || path.count > 1 {
                        path = []
                    }
                } catch is CancellationError {
                } catch {
                    if !Task.isCancelled {
                        alert = AlertState(String(localized: "Couldn’t Install Xcode"), errorMessage: error.diagnosticMessage)
                    }
                }
            }
        }

        private func select(_ xcode: DarwinXcode) {
            Task {
                do {
                    _ = try await services.perform(XcodeSwitchOperation.self, input: .init(selector: xcode.build))
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Switch Xcode"), errorMessage: error.diagnosticMessage)
                }
            }
        }

        private func delete(_ xcode: DarwinXcode) {
            Task {
                do {
                    _ = try await services.perform(XcodeDeleteOperation.self, input: .init(selector: xcode.build))
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Delete Xcode"), errorMessage: error.diagnosticMessage)
                }
            }
        }
    }

    private struct XcodeInstallationRow: View {
        let task: OperationTask

        var body: some View {
            WithPerceptionTracking {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        XcodeLabel(title: task.title, detail: task.step)
                        Spacer(minLength: 0)
                        if task.state == .running, task.progress == nil {
                            ProgressView()
                        }
                    }
                    if let progress = task.progress, task.state == .running {
                        ProgressView(value: progress)
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private struct XcodeInstallationConsoleView: View {
        let task: OperationTask

        @State private var text = ""
        @State private var subscription: UUID?

        var body: some View {
            WithPerceptionTracking {
                ScrollView {
                    Text(verbatim: text)
                        .font(.footnote.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(16)
                }
                .navigationTitle(Text(verbatim: task.title))
                .toolbarItemCompat(isPresent: task.state == .running, placement: .navigationBarTrailing) {
                    Button("Cancel", role: .destructive) {
                        task.cancel()
                    }
                }
                .onAppear {
                    attach(to: task.console)
                }
                .onChangeCompat(of: task.attempt) { _ in
                    detach()
                    text = ""
                    attach(to: task.console)
                }
                .onDisappear {
                    detach()
                }
            }
        }

        private func attach(to console: ConsoleBuffer) {
            text = ConsoleText.plain(console.chunks)
            subscription = console.subscribe(showsProgress: false) { _ in
                text = ConsoleText.plain(console.chunks)
            }
        }

        private func detach() {
            if let subscription {
                task.console.unsubscribe(subscription)
                self.subscription = nil
            }
        }
    }

    private struct InstalledXcodeRow: View {
        let xcode: DarwinXcode
        let version: String
        let isDeleting: Bool
        let onSelect: () -> Void

        var body: some View {
            Button {
                if !xcode.isSelected { onSelect() }
            } label: {
                HStack(spacing: 12) {
                    XcodeLabel(title: version, detail: xcode.build)
                    Spacer(minLength: 0)
                    if xcode.isSelected {
                        Image(systemName: "checkmark")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isDeleting)
            .accessibilityAddTraits(xcode.isSelected ? .isSelected : [])
        }
    }

    private struct XcodeVersionsView: View {
        let store: XcodeStore
        let releases: [XcodeRelease]
        @Binding var path: [XcodeRoute]
        let onInstall: (XcodeInstallation.Source) -> Void

        @State private var search = ""

        var body: some View {
            let query = search.trimmingCharacters(in: .whitespaces)
            let matches = releases.filter {
                "Xcode \($0.displayVersion)".localizedCaseInsensitiveContains(query) ||
                    $0.build.lowercased().hasPrefix(query.lowercased())
            }
            List {
                if !query.isEmpty {
                    ForEach(matches) { release in
                        XcodeReleaseRow(store: store, release: release, onInstall: onInstall)
                    }
                } else {
                    let prereleases = releases.filter { $0.channel != .release }
                    if !prereleases.isEmpty {
                        Section("Beta") {
                            ForEach(prereleases) { release in
                                XcodeReleaseRow(store: store, release: release, onInstall: onInstall)
                            }
                        }
                    }
                    Section("Release") {
                        let majors = Set(releases.filter { $0.channel == .release }.map(\.major))
                            .sorted { $0.localizedStandardCompare($1) == .orderedDescending }
                        ForEach(majors, id: \.self) { major in
                            NavigationLinkCompat(value: XcodeRoute.major(major), path: $path) {
                                Text(verbatim: "Xcode \(major)")
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .overlay {
                if #available(iOS 17, *), !query.isEmpty, matches.isEmpty {
                    ContentUnavailableView.search(text: query)
                }
            }
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always))
            .navigationTitle("All Versions")
        }
    }

    private struct XcodeMajorVersionView: View {
        let store: XcodeStore
        let releases: [XcodeRelease]
        let major: String
        let onInstall: (XcodeInstallation.Source) -> Void

        var body: some View {
            List(releases.filter { $0.channel == .release && $0.major == major }) { release in
                XcodeReleaseRow(store: store, release: release, onInstall: onInstall)
            }
            .listStyle(.insetGrouped)
            .navigationTitle(Text(verbatim: "Xcode \(major)"))
        }
    }

    struct XcodeLabel: View {
        let title: String
        let detail: String?

        var body: some View {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                if let detail {
                    Text(verbatim: detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private struct XcodeReleaseRow: View {
        let store: XcodeStore
        let release: XcodeRelease
        var isFeatured = false
        let onInstall: (XcodeInstallation.Source) -> Void

        var body: some View {
            WithPerceptionTracking {
                HStack(spacing: 12) {
                    XcodeLabel(
                        title: release.displayVersion,
                        detail: [
                            release.build,
                            release.date.formatted(date: .abbreviated, time: .omitted),
                            release.archiveSize.formatted(.byteCount(style: .file)),
                        ].joined(separator: " · ")
                    )
                    Spacer(minLength: 0)
                    if store.installed?.contains(where: { $0.build == release.build }) == true {
                        Text("Installed")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else if case let .release(pending) = store.preparing, pending.build == release.build {
                        ProgressView()
                            .accessibilityLabel("Signing In")
                    } else if isFeatured {
                        Button("Install", action: install)
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.bordered)
                            .buttonBorderShape(.capsule)
                            .disabled(store.isInstalling)
                    } else {
                        Button(action: install) {
                            Image(systemName: "icloud.and.arrow.down")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .padding(.vertical, -4)
                        .padding(.trailing, -10)
                        .accessibilityLabel("Install")
                        .disabled(store.isInstalling)
                    }
                }
            }
        }

        private func install() {
            onInstall(.release(release))
        }
    }

    private extension XcodeRelease {
        var major: String {
            String(number.prefix { $0 != "." })
        }
    }
#endif
