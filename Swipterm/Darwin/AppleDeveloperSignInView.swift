#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI

    @MainActor
    @Perceptible
    private final class AppleDeveloperSignInSession: AppleDeveloperPrompt {
        enum Step {
            case credentials
            case signingIn
            case verificationCode(allowSMS: Bool, reply: (VerificationAction) -> Void)
            case phoneNumber([TrustedPhoneNumber], reply: (TrustedPhoneNumber) -> Void)

            var showsConfirmation: Bool {
                switch self {
                case .credentials, .verificationCode: true
                case .signingIn, .phoneNumber: false
                }
            }
        }

        private let enteredCredentials: (account: String, password: String)
        private(set) var step: Step = .signingIn
        private(set) var verificationNotice: String?
        private(set) var incorrectCodeRevision = 0

        init(account: String, password: String) {
            enteredCredentials = (account, password)
        }

        func credentials() async throws -> (account: String, password: String) {
            try Task.checkCancellation()
            return enteredCredentials
        }

        func verificationCodeSent(to phone: TrustedPhoneNumber?) {
            if let phone {
                verificationNotice = String(localized: "A verification code was sent to \(phone.displayNumber).")
            } else {
                verificationNotice = String(localized: "Enter the verification code sent to your other devices.")
            }
        }

        @MainActor
        func verificationCode(allowSMS: Bool, incorrect: Bool) async throws -> VerificationAction {
            if incorrect {
                incorrectCodeRevision += 1
            }
            return try await waitForAnswer { reply in
                .verificationCode(allowSMS: allowSMS, reply: reply)
            }
        }

        @MainActor
        func choosePhoneNumber(_ phones: [TrustedPhoneNumber]) async throws -> TrustedPhoneNumber {
            try await waitForAnswer { reply in
                .phoneNumber(phones, reply: reply)
            }
        }

        private func waitForAnswer<Value: Sendable>(
            _ prompt: (@escaping (Value) -> Void) -> Step
        ) async throws -> Value {
            try Task.checkCancellation()
            let (answers, continuation) = AsyncStream<Value>.makeStream()
            var answered = false
            step = prompt { [weak self] value in
                guard !answered else { return }
                answered = true
                self?.step = .signingIn
                continuation.yield(value)
                continuation.finish()
            }
            defer { continuation.finish() }
            for await answer in answers {
                return answer
            }
            throw CancellationError()
        }
    }

    struct AppleDeveloperSignInView: View {
        private enum Field {
            case account, password, server, code
        }

        private enum ServerSelection: Hashable {
            case preset(String)
            case custom
        }

        private enum ServerState: Equatable {
            case loading
            case notNeeded
            case ready
            case failed
        }

        private let loadAnisetteServer: (() async throws -> String?)?
        private let signIn: @MainActor (any AppleDeveloperPrompt, String?) async throws -> Void
        private let onSuccess: () -> Void

        @Environment(\.dismiss) private var dismiss
        @State private var account = ""
        @State private var password = ""
        @State private var code = ""
        @State private var serverState: ServerState
        @State private var serverSelection: ServerSelection = .preset(XcodeStore.anisetteServers[0].value)
        @State private var customServer = ""
        @State private var session: AppleDeveloperSignInSession?
        @State private var task: Task<Void, Never>?
        @State private var alert: AlertState?
        @FocusState private var focusedField: Field?

        init(
            anisetteServer: (() async throws -> String?)? = nil,
            signIn: @escaping @MainActor (any AppleDeveloperPrompt, String?) async throws -> Void,
            onSuccess: @escaping () -> Void = {}
        ) {
            loadAnisetteServer = anisetteServer
            self.signIn = signIn
            self.onSuccess = onSuccess
            _serverState = State(initialValue: anisetteServer == nil ? .notNeeded : .loading)
        }

        private var accountName: String {
            account.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        private var showsServerSection: Bool {
            switch serverState {
            case .ready:
                true
            case .loading:
                !SystemAnisette.isAvailable
            case .notNeeded, .failed:
                false
            }
        }

        private var selectedAnisetteServer: String? {
            guard serverState == .ready else { return nil }
            switch serverSelection {
            case let .preset(host):
                return host
            case .custom:
                let address = customServer.trimmingCharacters(in: .whitespacesAndNewlines)
                return address.isEmpty ? nil : address
            }
        }

        private var needsCustomServerInput: Bool {
            serverState == .ready && serverSelection == .custom
                && customServer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        private var canSignIn: Bool {
            guard task == nil, !accountName.isEmpty, !password.isEmpty else { return false }
            switch serverState {
            case .notNeeded:
                return true
            case .ready:
                return selectedAnisetteServer != nil
            case .loading, .failed:
                return false
            }
        }

        private var serverSelectionBinding: Binding<ServerSelection> {
            Binding {
                serverSelection
            } set: { selection in
                serverSelection = selection
                if selection == .custom {
                    focusedField = .server
                } else if focusedField == .server {
                    focusedField = nil
                }
            }
        }

        var body: some View {
            WithPerceptionTracking {
                let step = session?.step ?? .credentials
                let verificationNotice = session?.verificationNotice
                let incorrectCodeRevision = session?.incorrectCodeRevision ?? 0
                let canSignIn = canSignIn

                NavigationStackCompat {
                    Form {
                        switch step {
                        case .credentials:
                            credentials
                        case .signingIn:
                            EmptyView()
                        case let .verificationCode(allowSMS, reply):
                            Section {
                                LabeledContentCompat("Verification Code") {
                                    TextField("Verification Code", text: $code, prompt: Text("Required"))
                                        .foregroundStyle(.primary)
                                        .labelsHidden()
                                        .multilineTextAlignment(.trailing)
                                        .textContentType(.oneTimeCode)
                                        .keyboardType(.numberPad)
                                        .focused($focusedField, equals: .code)
                                        .submitLabel(.go)
                                        .onSubmit { submitVerification(.code(code), to: reply) }
                                        .onAppear { focusedField = .code }
                                        .onChangeCompat(of: code) { newValue in
                                            let filtered = String(newValue.filter(\.isNumber).prefix(6))
                                            if filtered != newValue {
                                                code = filtered
                                            }
                                        }
                                }
                            } footer: {
                                if let verificationNotice {
                                    Text(verificationNotice)
                                }
                            }

                            Section {
                                Button("Send Another Code") { submitVerification(.resend, to: reply) }
                                if allowSMS {
                                    Button("Send Text Message") { submitVerification(.sms, to: reply) }
                                }
                            }
                        case let .phoneNumber(phones, reply):
                            Section("Phone Number") {
                                ForEach(phones, id: \.id) { phone in
                                    Button(phone.displayNumber) { reply(phone) }
                                }
                            }
                        }
                    }
                    .overlay {
                        if case .signingIn = step {
                            ProgressView().accessibilityLabel("Signing In")
                        }
                    }
                    .scrollDismissesKeyboardInteractivelyCompat()
                    .navigationTitle(Text(verbatim: "Apple Developer"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Cancel", role: .cancel, action: cancel)
                        }
                    }
                    .toolbarItemCompat(isPresent: step.showsConfirmation, placement: .confirmationAction) {
                        switch step {
                        case .credentials:
                            Button("Sign In", action: submitCredentials)
                                .disabled(!canSignIn)
                        case let .verificationCode(_, reply):
                            Button("Continue") { submitVerification(.code(code), to: reply) }
                                .disabled(code.count != 6)
                        case .phoneNumber, .signingIn:
                            EmptyView()
                        }
                    }
                }
                .interactiveDismissDisabled(task != nil)
                .alert($alert)
                .onAppear {
                    focusedField = .account
                }
                .onDisappear {
                    task?.cancel()
                    task = nil
                    session = nil
                    password = ""
                    code = ""
                }
                .onChangeCompat(of: incorrectCodeRevision) { revision in
                    guard revision > 0 else { return }
                    code = ""
                    alert = AlertState(
                        title: String(localized: "Verification Failed"),
                        message: String(localized: "The code you entered was not valid."),
                        actions: [
                            .init(label: String(localized: "OK"), role: .cancel) {
                                focusedField = .code
                            },
                        ]
                    )
                }
                .task {
                    await loadServer()
                }
            }
        }

        @ViewBuilder
        private var credentials: some View {
            Section {
                LabeledContentCompat("Apple Account") {
                    TextField("Apple Account", text: $account, prompt: Text("Required"))
                        .foregroundStyle(.primary)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .focused($focusedField, equals: .account)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .password }
                }
                LabeledContentCompat("Password") {
                    SecureField("Password", text: $password, prompt: Text("Required"))
                        .foregroundStyle(.primary)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .textContentType(.password)
                        .focused($focusedField, equals: .password)
                        .submitLabel(needsCustomServerInput ? .next : .go)
                        .onSubmit {
                            if needsCustomServerInput {
                                focusedField = .server
                            } else {
                                submitCredentials()
                            }
                        }
                }
            }

            if showsServerSection {
                Section("Configuration") {
                    if serverState == .ready {
                        Picker("Anisette Server", selection: serverSelectionBinding) {
                            ForEach(XcodeStore.anisetteServers, id: \.value) { preset in
                                Text(verbatim: preset.description)
                                    .tag(ServerSelection.preset(preset.value))
                            }
                            Section {
                                Text("Custom")
                                    .tag(ServerSelection.custom)
                            }
                        }
                        if serverSelection == .custom {
                            LabeledContentCompat("Anisette Server URL") {
                                TextField("Anisette Server URL", text: $customServer, prompt: Text(verbatim: "https://..."))
                                    .font(.body.monospaced())
                                    .foregroundStyle(.primary)
                                    .labelsHidden()
                                    .multilineTextAlignment(.trailing)
                                    .keyboardType(.URL)
                                    .textContentType(.URL)
                                    .textInputAutocapitalization(.never)
                                    .disableAutocorrection(true)
                                    .focused($focusedField, equals: .server)
                                    .submitLabel(accountName.isEmpty || password.isEmpty ? .next : .go)
                                    .onSubmit {
                                        if accountName.isEmpty {
                                            focusedField = .account
                                        } else if password.isEmpty {
                                            focusedField = .password
                                        } else {
                                            submitCredentials()
                                        }
                                    }
                            }
                        }
                    } else {
                        LabeledContentCompat("Anisette Server") {
                            ProgressView()
                        }
                    }
                }
            }
        }

        private func loadServer() async {
            guard let loadAnisetteServer else { return }
            serverState = .loading
            do {
                if let server = try await loadAnisetteServer() {
                    if let preset = XcodeStore.anisetteServers.first(where: { server == "https://\($0.value)" }) {
                        serverSelection = .preset(preset.value)
                    } else {
                        serverSelection = .custom
                        customServer = server
                    }
                    serverState = .ready
                } else {
                    serverState = .notNeeded
                }
            } catch {
                guard !Task.isCancelled else { return }
                focusedField = nil
                serverState = .failed
                alert = .xcodeLoadFailure(
                    String(localized: "Couldn’t Load Anisette Server"),
                    error: error,
                    retry: loadServer,
                    dismiss: dismiss,
                    dismissLabel: String(localized: "Cancel")
                )
            }
        }

        private func cancel() {
            task?.cancel()
            dismiss()
        }

        private func submitCredentials() {
            guard canSignIn else { return }
            let server = selectedAnisetteServer
            let activeSession = AppleDeveloperSignInSession(account: accountName, password: password)
            focusedField = nil
            code = ""
            session = activeSession
            task = Task {
                do {
                    try await signIn(activeSession, server)
                    guard !Task.isCancelled else { return }
                    onSuccess()
                    dismiss()
                } catch {
                    guard !Task.isCancelled else { return }
                    task = nil
                    session = nil
                    code = ""
                    guard !(error is CancellationError) else { return }
                    alert = AlertState(String(localized: "Unable to Sign In"), errorMessage: error.diagnosticMessage)
                }
            }
        }

        private func submitVerification(_ action: VerificationAction, to reply: (VerificationAction) -> Void) {
            if case let .code(value) = action, value.count != 6 { return }
            code = ""
            focusedField = nil
            reply(action)
        }
    }
#endif
