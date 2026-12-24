import Perception
import SwiftUI
import SwiptermKit
import UIKit
import UniformTypeIdentifiers

struct SetupView: View {
    private enum Field {
        case name
        case archiveURL
        case image
        case username
        case password
    }

    @Binding var draft: SetupDraft
    let onCreated: (ContainerCreation) -> Void

    @Environment(LinuxDistributionCatalogStore.self) private var catalog
    @Environment(ContainerSystem.self) private var system
    @Environment(ContainerStore.self) private var store
    #if DEBUG || SIDELOAD
        @Environment(DeveloperCertificateStore.self) private var certificates
    #endif

    @State private var showFileImporter = false
    @State private var importsContainer = false
    @State private var showSoftware = false
    @State private var errorMessage: String?
    @FocusState private var focusedField: Field?

    var body: some View {
        WithPerceptionTracking {
            Form {
                Section {
                    LabeledContentCompat("Name") {
                        TextField("Name", text: $draft.containerName, prompt: Text(verbatim: draft.platform.defaultContainerName))
                            .foregroundStyle(.primary)
                            .focused($focusedField, equals: .name)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .disableAutocorrection(true)
                            .textInputAutocapitalization(.never)
                        #if SWIPTERM_STORE_SCREENSHOTS && targetEnvironment(simulator)
                            .accessibilityIdentifier("store-screenshot-setup")
                        #endif
                    }

                    if ContainerPlatform.available.count > 1 {
                        Picker("Platform", selection: clearingFocus($draft.platform)) {
                            ForEach(ContainerPlatform.available, id: \.self) { platform in
                                Text(verbatim: platform.displayName)
                                    .tag(platform)
                            }
                        }
                    }

                    if draft.platform == .linux {
                        linuxSourceRows
                    }
                }

                Section {
                    if draft.platform == .linux, draft.linux.distribution?.kernelSource != KernelSource.none {
                        Picker("Kernel", selection: clearingFocus($draft.linux.kernel)) {
                            Text(verbatim: "Swipterm").tag(ContainerKernel.swipterm)
                            Text("Container").tag(ContainerKernel.container)
                        }
                    }
                    #if DEBUG || SIDELOAD
                        if isInitialSetup, draft.platform == .linux {
                            JITRow()
                        }
                        if draft.platform == .macOS, DarwinSupport.shared?.extensions != nil {
                            DeveloperCertificateRow()
                        }
                    #endif
                    if isInitialSetup {
                        Button {
                            focusedField = nil
                            showSoftware = true
                        } label: {
                            softwareLabel
                        }
                        .foregroundStyle(.primary)
                    } else {
                        NavigationLink {
                            softwareView
                        } label: {
                            softwareLabel
                        }
                    }
                } header: {
                    Text("Configuration")
                } footer: {
                    if let platformFailure {
                        Text(platformFailure)
                    }
                }

                Section("User") {
                    if draft.platform == .linux {
                        Toggle("Don’t Use Separate User", isOn: clearingFocus($draft.linux.usesRootUser))
                    }
                    if draft.platform != .linux || !draft.linux.usesRootUser {
                        LabeledContentCompat("Username") {
                            TextField("Username", text: $draft.username, prompt: Text(verbatim: Self.fallbackUsername))
                                .foregroundStyle(.primary)
                                .focused($focusedField, equals: .username)
                                .labelsHidden()
                                .multilineTextAlignment(.trailing)
                                .disableAutocorrection(true)
                                .textInputAutocapitalization(.never)
                                .submitLabel(.next)
                                .onSubmit { focusedField = .password }
                        }
                    }
                    LabeledContentCompat("Password") {
                        TextField("Password", text: $draft.password.masked { focusedField == .password }, prompt: Text("Optional"))
                            .foregroundStyle(.primary)
                            .focused($focusedField, equals: .password)
                            .labelsHidden()
                            .multilineTextAlignment(.trailing)
                            .textContentType(.oneTimeCode)
                            .keyboardType(.asciiCapable)
                            .textInputAutocapitalization(.never)
                            .disableAutocorrection(true)
                    }
                }

                if isInitialSetup {
                    if #available(iOS 17, *) {
                        Section {
                            createButton
                                .foregroundStyle(canInstall ? Color.white : Color(uiColor: .tertiaryLabel))
                                .listRowBackground(canInstall ? Color.accentColor : nil)
                        }

                        Section {
                            importButton
                        }
                        .listSectionSpacing(12)
                    } else {
                        Section {
                            VStack(spacing: 12) {
                                createButton
                                    .buttonStyle(LegacySetupButtonStyle(isPrimary: true, isEnabled: canInstall))
                                importButton
                                    .buttonStyle(LegacySetupButtonStyle(isPrimary: false, isEnabled: true))
                            }
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                        }
                    }
                }
            }
            .scrollDismissesKeyboardInteractivelyCompat()
            .modifier(FormColumnModifier())
            .navigationTitle(isInitialSetup ? "Swipterm Setup" : "New Container")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarItemCompat(isPresent: !isInitialSetup, placement: .confirmationAction) {
                Button("Create") {
                    startInstall()
                }
                .disabled(!canInstall)
            }
            .sheet(isPresented: $showSoftware) {
                WithPerceptionTracking {
                    NavigationStackCompat {
                        softwareView
                    }
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false
            ) { result in
                do {
                    let url = try result.get()[0]
                    if importsContainer {
                        try create(.importArchive(url))
                        return
                    }
                    draft.linux.customFileURL = url
                    applyAutoContainerName(Self.suggestedContainerName(fromArchive: url.lastPathComponent))
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
            .alert("Can’t Create Container", isPresented: Binding {
                errorMessage != nil
            } set: { presented in
                if !presented {
                    errorMessage = nil
                }
            }, presenting: errorMessage) { _ in
            } message: { message in
                Text(message)
            }
            .task {
                await catalog.loadIfNeeded()
                syncSelectedRelease()
            }
            .onChangeCompat(of: draft.platform) { platform in
                switch platform {
                case .linux:
                    applySource(draft.linux.source)
                case .macOS:
                    applyAutoContainerName(platform.defaultContainerName)
                }
            }
            .onChangeCompat(of: draft.linux.source) { newSource in
                applySource(newSource)
            }
            .onChangeCompat(of: draft.linux.customRemoteURLText) {
                if let url = draft.linux.remoteArchiveURL {
                    applyAutoContainerName(Self.suggestedContainerName(fromArchive: url.lastPathComponent))
                }
            }
            .onChangeCompat(of: draft.linux.customImageText) {
                if let imageReference = draft.linux.imageReference {
                    applyAutoContainerName(Self.suggestedContainerName(fromImage: imageReference))
                }
            }
            .onChangeCompat(of: draft.linux.distribution.map(catalog.releases(for:))) {
                syncSelectedRelease()
            }
            .onChangeCompat(of: draft.linux.release(in: catalog)) { release in
                guard let distribution = draft.linux.distribution else { return }
                if !distribution.shells(for: release).contains(draft.linux.software.shell!) {
                    draft.linux.software.shell = .bash
                }
                draft.linux.software.developerTools.formIntersection(distribution.developerTools)
                draft.linux.software.agents.formIntersection(distribution.agents)
            }
        }
    }

    private var isInitialSetup: Bool {
        store.containers.isEmpty
    }

    @ViewBuilder
    private var linuxSourceRows: some View {
        Picker("Distribution", selection: clearingFocus($draft.linux.source)) {
            ForEach(LinuxDistribution.allCases) { distribution in
                Text(verbatim: distribution.displayName)
                    .tag(SetupDraft.Linux.Source.distribution(distribution))
            }
            Section("Custom") {
                Text("Local Archive")
                    .tag(SetupDraft.Linux.Source.localArchive)
                Text("Archive URL")
                    .tag(SetupDraft.Linux.Source.archiveURL)
                Text("Container Image")
                    .tag(SetupDraft.Linux.Source.image)
            }
        }

        switch draft.linux.source {
        case let .distribution(distribution):
            let selectedReleaseID = draft.linux.release(in: catalog)?.id
            SetupReleasePicker(
                selectedReleaseID: clearingFocus(Binding {
                    selectedReleaseID
                } set: { newValue in
                    draft.linux.selectedReleaseID = newValue
                }),
                loadState: catalog.loadState(for: distribution),
                releases: catalog.releases(for: distribution),
                onRetry: {
                    catalog.retry(distribution)
                }
            )
        case .localArchive:
            Button {
                focusedField = nil
                importsContainer = false
                showFileImporter = true
            } label: {
                LabeledContentCompat("Archive") {
                    if let customFileURL = draft.linux.customFileURL {
                        Text(customFileURL.lastPathComponent)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    } else {
                        Text("Choose File…")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .foregroundStyle(.primary)
        case .archiveURL:
            TextField("Archive URL", text: $draft.linux.customRemoteURLText, prompt: Text(verbatim: "https://example.com/rootfs.tar.xz"))
                .focused($focusedField, equals: .archiveURL)
                .keyboardType(.URL)
                .textContentType(.URL)
                .disableAutocorrection(true)
                .textInputAutocapitalization(.never)
        case .image:
            TextField("Image", text: $draft.linux.customImageText, prompt: Text(verbatim: "docker.io/library/debian:trixie"))
                .focused($focusedField, equals: .image)
                .keyboardType(.URL)
                .disableAutocorrection(true)
                .textInputAutocapitalization(.never)
        }
    }

    private var createButton: some View {
        Button {
            startInstall()
        } label: {
            Text("Create")
                .frame(maxWidth: .infinity)
        }
        .disabled(!canInstall)
    }

    private var importButton: some View {
        Button {
            focusedField = nil
            importsContainer = true
            showFileImporter = true
        } label: {
            Text("Import…")
                .frame(maxWidth: .infinity)
        }
    }

    private func create(_ request: ContainerCreation.Request) throws {
        if let creation = try system.create(request) {
            onCreated(creation)
        }
    }

    private var softwareView: SetupSoftwareView {
        switch draft.platform {
        case .linux:
            SetupSoftwareView(
                platform: .linux,
                software: $draft.linux.software,
                ssh: $draft.linux.ssh,
                shells: draft.linux.distribution?.shells(for: draft.linux.release(in: catalog)) ?? [],
                developerTools: draft.linux.distribution?.developerTools ?? DeveloperTool.allCases,
                agents: draft.linux.distribution?.agents ?? CodingAgent.allCases
            )
        case .macOS:
            SetupSoftwareView(
                platform: .macOS,
                software: $draft.macOSSoftware,
                ssh: nil,
                shells: MacOSSoftware.shells,
                developerTools: MacOSSoftware.developerTools,
                agents: MacOSSoftware.agents
            )
        }
    }

    private var softwareLabel: some View {
        let (software, ssh) = switch draft.platform {
        case .linux: (draft.linux.software, draft.linux.ssh.isEnabled)
        case .macOS: (draft.macOSSoftware, false)
        }
        let shell = software.shell!.displayName
        let count = software.developerTools.count + software.agents.count + (ssh ? 1 : 0)
        return LabeledContentCompat("Software") {
            count == 0 ? Text(shell) : Text("\(shell) + \(count)")
        }
    }

    private var platformFailure: String? {
        #if DEBUG || SIDELOAD
            if draft.platform == .macOS {
                return DarwinSupport.shared?.extensions?.failure(with: certificates.certificate)?.localizedDescription
            }
        #endif
        return nil
    }

    private var canInstall: Bool {
        guard draft.platform == .linux else { return platformFailure == nil }
        let linux = draft.linux
        return switch linux.source {
        case .distribution:
            linux.release(in: catalog) != nil
        case .localArchive:
            linux.customFileURL != nil
        case .archiveURL:
            linux.remoteArchiveURL != nil
        case .image:
            linux.imageReference != nil
        }
    }

    private func clearingFocus<Value>(_ binding: Binding<Value>) -> Binding<Value> {
        Binding {
            binding.wrappedValue
        } set: { newValue in
            focusedField = nil
            binding.wrappedValue = newValue
        }
    }

    private func applyAutoContainerName(_ suggested: String) {
        let trimmed = draft.containerName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || draft.containerName == draft.lastAutoContainerName {
            draft.containerName = suggested
            draft.lastAutoContainerName = suggested
        }
    }

    private func applySource(_ source: SetupDraft.Linux.Source) {
        switch source {
        case let .distribution(distribution):
            applyAutoContainerName(distribution.defaultContainerName)
            if distribution.kernelSource == .none {
                draft.linux.kernel = .swipterm
            }
            syncSelectedRelease()
        case .localArchive:
            if let customFileURL = draft.linux.customFileURL {
                applyAutoContainerName(Self.suggestedContainerName(fromArchive: customFileURL.lastPathComponent))
            }
        case .archiveURL:
            if let url = draft.linux.remoteArchiveURL {
                applyAutoContainerName(Self.suggestedContainerName(fromArchive: url.lastPathComponent))
            }
        case .image:
            if let imageReference = draft.linux.imageReference {
                applyAutoContainerName(Self.suggestedContainerName(fromImage: imageReference))
            }
        }
    }

    private func syncSelectedRelease() {
        guard let distribution = draft.linux.distribution else { return }
        if let selectedReleaseID = draft.linux.selectedReleaseID,
           catalog.releases(for: distribution).contains(where: { $0.id == selectedReleaseID })
        {
            return
        }
        draft.linux.selectedReleaseID = catalog.defaultRelease(for: distribution)?.id
    }

    private func startInstall() {
        focusedField = nil
        do {
            try create(.create(draft.creation(
                release: draft.linux.release(in: catalog),
                defaultSSHPort: SSHServer.defaultPort(network: system.network),
                defaultUsername: Self.fallbackUsername
            )))
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    static var fallbackUsername: String {
        switch UIDevice.current.userInterfaceIdiom {
        case .phone: "iphone"
        case .pad: "ipad"
        default: "linux"
        }
    }

    private static func suggestedContainerName(fromArchive fileName: String) -> String {
        var name = fileName
        for suffix in [".tar.xz", ".tar.gz", ".tar.bz2", ".tar.lzma", ".txz", ".tgz", ".tbz2", ".tar"] {
            if name.lowercased().hasSuffix(suffix) {
                name = String(name.dropLast(suffix.count))
                break
            }
        }
        return Container.sanitizedName(name, platform: .linux)
    }

    private static func suggestedContainerName(fromImage reference: OCIReference) -> String {
        Container.sanitizedName(String(reference.repository.split(separator: "/").last!), platform: .linux)
    }
}

private struct SetupReleasePicker: View {
    @Binding var selectedReleaseID: String?
    let loadState: LinuxDistributionCatalogStore.LoadState
    let releases: [LinuxReleaseImage]
    let onRetry: () -> Void

    var body: some View {
        if !releases.isEmpty {
            Picker("Version", selection: $selectedReleaseID) {
                ForEach(releases) { release in
                    Group {
                        if let localizedTitle = release.localizedTitle {
                            Text(localizedTitle)
                        } else {
                            Text(release.displayTitle)
                        }
                    }
                    .tag(Optional(release.id))
                }
            }
        } else {
            switch loadState {
            case .loading:
                LabeledContentCompat("Version") {
                    ProgressView()
                }
            case .loaded:
                LabeledContentCompat("Version") {
                    Text("No Results")
                        .foregroundStyle(.secondary)
                }
            case let .failed(message):
                LabeledContentCompat {
                    Button("Retry", action: onRetry)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Version")
                        Text(message)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

struct FormColumnModifier: ViewModifier {
    private static let maxWidth: CGFloat = 640

    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        let margin = (width - Self.maxWidth) / 2
        content
            .scrollContentMarginsCompat(.horizontal, margin > 20 ? margin : nil)
            .onGeometryChangeCompat(for: CGFloat.self) { proxy in
                proxy.size.width
            } action: { newWidth in
                width = newWidth
            }
    }
}

private struct LegacySetupButtonStyle: ButtonStyle {
    let isPrimary: Bool
    let isEnabled: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .foregroundStyle(foregroundColor(isPressed: configuration.isPressed))
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(backgroundColor(isPressed: configuration.isPressed))
            )
    }

    private func foregroundColor(isPressed: Bool) -> Color {
        if isPrimary {
            guard isEnabled else { return Color(uiColor: .tertiaryLabel) }
            return isPressed ? Color.white.opacity(0.75) : .white
        }
        return isPressed ? Color.accentColor.opacity(0.5) : .accentColor
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPrimary {
            guard isEnabled else { return Color(uiColor: .secondarySystemGroupedBackground) }
            return isPressed ? Color.accentColor.opacity(0.8) : .accentColor
        }
        return Color(uiColor: isPressed ? .systemFill : .secondarySystemGroupedBackground)
    }
}

private extension Binding<String> {
    func masked(revealed: @escaping () -> Bool) -> Binding<String> {
        Binding {
            revealed() ? wrappedValue : String(repeating: "•", count: wrappedValue.count)
        } set: {
            if revealed() {
                wrappedValue = $0
            }
        }
    }
}
