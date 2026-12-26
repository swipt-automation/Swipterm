#if DEBUG || SIDELOAD
    import Perception
    import SwiftUI
    import SwiptermDarwin
    import UniformTypeIdentifiers

    private enum XcodeRoute: Hashable {
        case versions
        case major(String)
    }

    struct XcodePanel: View {
        let store: XcodeStore

        @Environment(\.dismiss) private var dismiss
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var path: [XcodeRoute] = []
        @State private var isLoading = true
        @State private var isImporting = false
        @State private var deletionTarget: DarwinXcode?
        @State private var alert: AlertState?

        var body: some View {
            WithPerceptionTracking {
                let installed = store.installed
                let deleting = store.deleting
                let releases = store.releases
                let installation = store.installation
                let isLoading = isLoading
                let latest = releases?.first { $0.channel == .release }
                NavigationStackCompat(path: $path) {
                    Form {
                        if !installed.isEmpty {
                            Section("Installed") {
                                ForEach(installed) { xcode in
                                    InstalledXcodeRow(
                                        xcode: xcode,
                                        version: version(of: xcode),
                                        isDeleting: deleting.contains(xcode.id)
                                    ) {
                                        select(xcode)
                                    } onDelete: {
                                        deletionTarget = xcode
                                    }
                                }
                            }
                        }
                        Section("Available") {
                            if let installation, latest == nil || installation.release?.id != latest?.id {
                                XcodeInstallationRow(installation: installation)
                            }
                            if let latest {
                                if !installed.contains(where: { $0.build == latest.build }) {
                                    XcodeReleaseRow(store: store, release: latest, isFeatured: true)
                                }
                            } else if AppleDeveloperAuth.isAvailable {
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
                            if AppleDeveloperAuth.isAvailable {
                                NavigationLinkCompat(value: XcodeRoute.versions, path: $path) {
                                    Text("All Versions")
                                }
                                .disabled(releases == nil)
                            }
                            Button("Import from File") {
                                isImporting = true
                            }
                            .disabled(installation != nil)
                        }
                    }
                    .navigationTitle(Text(verbatim: "Xcode"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarItemCompat(isPresent: horizontalSizeClass == .compact, placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                    .navigationDestinationCompat(for: XcodeRoute.self, path: $path) { route in
                        Group {
                            switch route {
                            case .versions:
                                XcodeVersionsView(store: store, path: $path)
                            case let .major(major):
                                XcodeMajorVersionView(store: store, major: major)
                            }
                        }
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbarItemCompat(isPresent: horizontalSizeClass == .compact, placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                        }
                    }
                }
                .frame(idealWidth: 320, idealHeight: 420)
                .presentationDetentsCompat([.medium, .large], dragIndicator: .visible)
                .fileImporter(isPresented: $isImporting, allowedContentTypes: [UTType(filenameExtension: "xip")!]) { result in
                    do {
                        try store.start(.archive(result.get()))
                    } catch {
                        alert = AlertState(String(localized: "Couldn’t Import File"), errorMessage: error.localizedDescription)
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
                .onChangeCompat(of: store.installationFailure != nil, initial: true) { _ in
                    guard let failure = store.takeInstallationFailure() else { return }
                    alert = AlertState(
                        String(localized: "Couldn’t Install Xcode"),
                        errorMessage: failure.message,
                        actions: [
                            AlertState.Action(label: String(localized: "Try Again"), role: nil) { store.start(failure.source) },
                        ]
                    )
                }
                .task {
                    await load()
                }
            }
        }

        private func version(of xcode: DarwinXcode) -> String {
            store.releases?.first { $0.build == xcode.build }?.displayVersion ?? xcode.version
        }

        private func displayName(of xcode: DarwinXcode) -> String {
            "\(version(of: xcode)) (\(xcode.build))"
        }

        private func load() async {
            isLoading = true
            defer { isLoading = false }
            do {
                try await store.refresh()
                if AppleDeveloperAuth.isAvailable {
                    try await store.refreshReleases()
                }
            } catch {
                guard !Task.isCancelled else { return }
                alert = AlertState(String(localized: "Couldn’t Load Versions"), errorMessage: error.localizedDescription)
            }
        }

        private func select(_ xcode: DarwinXcode) {
            Task {
                do {
                    try await store.select(xcode)
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Switch Xcode"), errorMessage: error.localizedDescription)
                }
            }
        }

        private func delete(_ xcode: DarwinXcode) {
            Task {
                do {
                    try await store.delete(xcode)
                } catch {
                    alert = AlertState(String(localized: "Couldn’t Delete Xcode"), errorMessage: error.localizedDescription)
                }
            }
        }
    }

    private struct InstalledXcodeRow: View {
        let xcode: DarwinXcode
        let version: String
        let isDeleting: Bool
        let onSelect: () -> Void
        let onDelete: () -> Void

        var body: some View {
            Button {
                if !xcode.isSelected { onSelect() }
            } label: {
                HStack(spacing: 12) {
                    XcodeLabel(title: version, detail: xcode.build)
                    Spacer(minLength: 0)
                    if isDeleting {
                        ProgressView()
                    } else if xcode.isSelected {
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
            .swipeActions {
                if !isDeleting {
                    Button("Delete", action: onDelete)
                        .tint(.red)
                }
            }
            .contextMenu {
                if !isDeleting {
                    Button("Delete", role: .destructive, action: onDelete)
                }
            }
        }
    }

    private struct XcodeVersionsView: View {
        let store: XcodeStore
        @Binding var path: [XcodeRoute]

        @State private var search = ""

        var body: some View {
            WithPerceptionTracking {
                let releases = store.releases ?? []
                let query = search.trimmingCharacters(in: .whitespaces)
                let matches = releases.filter {
                    "Xcode \($0.displayVersion)".localizedCaseInsensitiveContains(query) ||
                        $0.build.lowercased().hasPrefix(query.lowercased())
                }
                List {
                    if !query.isEmpty {
                        ForEach(matches) { release in
                            XcodeReleaseRow(store: store, release: release)
                        }
                    } else {
                        let prereleases = releases.filter { $0.channel != .release }
                        if !prereleases.isEmpty {
                            Section("Beta") {
                                ForEach(prereleases) { release in
                                    XcodeReleaseRow(store: store, release: release)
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
    }

    private struct XcodeMajorVersionView: View {
        let store: XcodeStore
        let major: String

        var body: some View {
            WithPerceptionTracking {
                List((store.releases ?? []).filter { $0.channel == .release && $0.major == major }) { release in
                    XcodeReleaseRow(store: store, release: release)
                }
                .listStyle(.insetGrouped)
                .navigationTitle(Text(verbatim: "Xcode \(major)"))
            }
        }
    }

    private struct XcodeLabel: View {
        let title: String
        let detail: String

        var body: some View {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title)
                Text(verbatim: detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private struct XcodeReleaseRow: View {
        let store: XcodeStore
        let release: XcodeRelease
        var isFeatured = false

        var body: some View {
            WithPerceptionTracking {
                if let installation = store.installation, installation.release?.id == release.id {
                    XcodeInstallationRow(installation: installation)
                } else {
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
                        if store.installed.contains(where: { $0.build == release.build }) {
                            Text("Installed")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        } else if isFeatured {
                            Button("Install", action: install)
                                .font(.subheadline.weight(.semibold))
                                .buttonStyle(.bordered)
                                .buttonBorderShape(.capsule)
                                .disabled(store.installation != nil)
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
                            .disabled(store.installation != nil)
                        }
                    }
                }
            }
        }

        private func install() {
            store.start(.release(release))
        }
    }

    private struct XcodeInstallationRow: View {
        let installation: XcodeInstallation

        var body: some View {
            WithPerceptionTracking {
                let progress = installation.progress
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(verbatim: installation.release?.displayVersion ?? installation.source.displayName)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        ProgressView(value: progress?.fractionCompleted ?? 0)
                        HStack {
                            if case let .download(meter) = progress {
                                Text(verbatim: meter.localizedTransfer)
                                Spacer(minLength: 0)
                                if let remainingTime = meter.localizedRemainingTime {
                                    Text(verbatim: remainingTime)
                                }
                            } else {
                                Text(verbatim: installation.phase.title)
                            }
                        }
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    }
                    Button("Cancel") {
                        installation.cancel()
                    }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .disabled(installation.phase == .canceling)
                }
            }
        }
    }

    private extension XcodeRelease {
        var major: String {
            String(number.prefix { $0 != "." })
        }
    }

    private extension XcodeInstallation {
        var release: XcodeRelease? {
            if case let .release(release) = source { release } else { nil }
        }
    }

    private extension ConsoleMeter {
        var fractionCompleted: Double? {
            switch self {
            case let .download(meter): meter.fractionCompleted
            case let .extraction(_, fraction, _): fraction
            }
        }
    }

    private extension DownloadMeter {
        var localizedTransfer: String {
            let progress = Progress(totalUnitCount: totalBytes ?? -1)
            progress.kind = .file
            progress.completedUnitCount = bytesWritten
            return progress.localizedAdditionalDescription
        }

        var localizedRemainingTime: String? {
            guard let remainingTime else { return nil }
            let formatter = DateComponentsFormatter()
            formatter.unitsStyle = .short
            formatter.allowedUnits = [.hour, .minute, .second]
            formatter.maximumUnitCount = 1
            formatter.includesTimeRemainingPhrase = true
            return formatter.string(from: remainingTime)
        }
    }
#endif
