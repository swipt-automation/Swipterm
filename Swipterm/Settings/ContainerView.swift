import Perception
import SwiftUI

struct ContainerView: View {
    let container: Container
    let dismissSettings: () -> Void

    @Environment(\.appServices) private var services
    @Environment(ContainerSystem.self) private var system
    @Environment(ContainerStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var dataSize: Result<Int64, any Error>?
    @State private var installedKernels: Result<[String], any Error>?
    @State private var isConfirmingExport = false
    @State private var isPresentingMigration = false
    @State private var isConfirmingDelete = false
    @State private var exportTask: Task<Void, Never>?
    @State private var exportedArchiveURL: URL?
    @State private var isSavingArchive = false
    @State private var alert: AlertState?
    @State private var isPresentingExportAlert = false
    @State private var isPromptingRestart = false

    var body: some View {
        WithPerceptionTracking {
            let isActive = container.id == store.activeContainerID
            let occupancy = store.occupancy(of: container.id)
            Form {
                Section {
                    if ContainerPlatform.available.count > 1 {
                        LabeledContentCompat("Platform") {
                            Text(verbatim: container.metadata.platform.displayName)
                        }
                    }
                    if let distribution = container.metadata.linux?.distribution {
                        LabeledContentCompat("Distribution") {
                            Text(verbatim: distribution.displayName)
                        }
                    }
                    LabeledContentCompat("Data Size") {
                        switch dataSize {
                        case nil:
                            ProgressView()
                                .task { await loadInspection() }
                        case let .success(size):
                            Text(size.formatted(.byteCount(style: .file)))
                        case .failure:
                            Button("Retry") { dataSize = nil }
                        }
                    }
                    switch occupancy {
                    case let .mounted(path, readOnly):
                        LabeledContentCompat("Status") {
                            if readOnly {
                                Text("Mounted Read-Only at \(Text(verbatim: path))")
                            } else {
                                Text("Mounted at \(Text(verbatim: path))")
                            }
                        }
                    case .entered:
                        LabeledContentCompat("Status") {
                            Text("In Use")
                        }
                    case .exporting, .converting, nil:
                        EmptyView()
                    }
                }
                if let linux = container.metadata.linux {
                    Section("Configuration") {
                        switch installedKernels {
                        case nil:
                            LabeledContentCompat("Kernel") {
                                ProgressView()
                            }
                        case .failure:
                            LabeledContentCompat("Kernel") {
                                Button("Retry") {
                                    installedKernels = nil
                                    dataSize = nil
                                }
                            }
                        case let .success(releases):
                            Picker("Kernel", selection: Binding {
                                linux.effectiveKernel.resolved(in: releases)
                            } set: { kernel in
                                updateKernel(kernel)
                            }) {
                                Text(verbatim: "Swipterm").tag(ContainerKernel.swipterm)
                                Text("Container").tag(ContainerKernel.container)
                                if !releases.isEmpty {
                                    Section {
                                        ForEach(releases, id: \.self) { release in
                                            Text(verbatim: release).tag(ContainerKernel.release(release))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                Section("Actions") {
                    if container.metadata.macOSFileSystem == .fakefs {
                        Button("Migrate File System") {
                            isPresentingMigration = true
                        }
                        .disabled(occupancy != nil)
                    }
                    if !isActive {
                        Button("Set as Current", action: switchContainer)
                            .disabled(occupancy != nil)
                    }
                    Button("Export") {
                        isConfirmingExport = true
                    }
                    .disabled(occupancy != nil || (isActive && system.state == .booting))
                    Button("Delete", role: .destructive) {
                        isConfirmingDelete = true
                    }
                    .disabled(occupancy != nil)
                    .confirmationDialog("Delete Container?", isPresented: $isConfirmingDelete, titleVisibility: .visible) {
                        Button("Delete", role: .destructive, action: deleteContainer)
                    }
                }
            }
            .navigationTitle(Text(verbatim: container.metadata.name))
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $isPresentingMigration) {
                FileSystemMigrationSheet(
                    containerID: container.id,
                    dismissesStartupPrompt: false,
                    onDismiss: { isPresentingMigration = false },
                    onComplete: {
                        dataSize = nil
                        isPresentingMigration = false
                    }
                )
            }
            .alert("Export Container?", isPresented: $isConfirmingExport) {
                Button("Export", action: export)
                Button("Cancel", role: .cancel) {}
            } message: {
                if isActive, system.state == .running {
                    Text("Exporting takes a long time. The container shuts down during the export and restarts afterward.")
                } else {
                    Text("Exporting takes a long time.")
                }
            }
            .background {
                ExportProgressAlert(containerName: container.metadata.name, progress: store.exportProgress[container.id]) {
                    exportTask?.cancel()
                } onDismiss: {
                    isPresentingExportAlert = false
                    isSavingArchive = exportedArchiveURL != nil
                }
            }
            .onChangeCompat(of: store.exportProgress[container.id] != nil) { active in
                if active {
                    isPresentingExportAlert = true
                }
            }
            .interactiveDismissDisabled(store.exportProgress[container.id] != nil || isPresentingExportAlert)
            .fileMoverCompat(isPresented: $isSavingArchive, file: exportedArchiveURL) { result in
                switch result {
                case .success:
                    exportedArchiveURL = nil
                case let .failure(error):
                    alert = AlertState(String(localized: "Couldn’t Export Container"), errorMessage: error.diagnosticMessage, recoveryActions: [
                        .init(label: String(localized: "Retry"), role: nil) { isSavingArchive = true },
                        .init(label: String(localized: "Discard"), role: .destructive, perform: discardArchive),
                    ])
                }
            } onCancellation: { discardArchive() }
            .restartRequiredAlert(isPresented: $isPromptingRestart) {
                dismissSettings()
                Task {
                    _ = try? await services.perform(RestartOperation.self, input: .init(wait: false))
                }
            }
            .alert(isPresentingExportAlert || isSavingArchive ? .constant(nil) : $alert)
        }
    }

    private func loadInspection() async {
        do {
            let output = try await services.perform(
                ContainerInspectOperation.self,
                input: .init(reference: container.id)
            )
            guard !Task.isCancelled else { return }
            if let size = output.container?.dataSizeBytes {
                dataSize = .success(size)
            }
            if container.metadata.linux != nil {
                installedKernels = .success(output.installedKernels ?? [])
            }
        } catch {
            guard !Task.isCancelled else { return }
            dataSize = .failure(error)
            if container.metadata.linux != nil {
                installedKernels = .failure(error)
            }
            alert = AlertState(String(localized: "Container"), errorMessage: error.diagnosticMessage)
        }
    }

    private func updateKernel(_ kernel: ContainerKernel) {
        Task {
            do {
                let output = try await services.perform(
                    ContainerKernelOperation.self,
                    input: .init(reference: container.id, selection: kernel, restartNow: false)
                )
                if output.restartRequired {
                    isPromptingRestart = true
                }
            } catch let error as OperationError where error.errorCode == "missing_kernel" {
                alert = AlertState(
                    String(localized: "Missing Kernel in Container"),
                    errorMessage: error.message
                )
            } catch {
                alert = AlertState(String(localized: "Kernel"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private func switchContainer() {
        Task {
            do {
                _ = try await services.perform(
                    ContainerSwitchOperation.self,
                    input: .init(reference: container.id, wait: false)
                )
                dismissSettings()
            } catch {
                alert = AlertState(String(localized: "Couldn’t Switch Container"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private func deleteContainer() {
        Task {
            do {
                _ = try await services.perform(
                    ContainerDeleteOperation.self,
                    input: .init(reference: container.id)
                )
                dismiss()
            } catch {
                alert = AlertState(String(localized: "Couldn’t Delete Container"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private func export() {
        exportedArchiveURL = nil
        exportTask = Task {
            do {
                let output = try await services.perform(
                    ContainerExportOperation.self,
                    input: .init(reference: container.id, destinationPath: nil, detach: false)
                )
                if case let .exported(result) = output {
                    exportedArchiveURL = URL(fileURLWithPath: result.path)
                    if !isPresentingExportAlert {
                        isSavingArchive = true
                    }
                }
            } catch is CancellationError {
            } catch {
                alert = AlertState(String(localized: "Couldn’t Export Container"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private func discardArchive() {
        guard let exportedArchiveURL else { return }
        self.exportedArchiveURL = nil
        do {
            try FileManager.default.removeItem(at: exportedArchiveURL)
        } catch CocoaError.fileNoSuchFile {
        } catch {
            alert = AlertState(String(localized: "Couldn’t Delete Archive"), errorMessage: error.diagnosticMessage)
        }
    }
}

private struct ExportProgressAlert: UIViewControllerRepresentable {
    let containerName: String
    let progress: Double?
    let onCancel: () -> Void
    let onDismiss: () -> Void

    final class Presenter: UIViewController {
        var alert: ProgressAlert?
        var didPresent = false
        var isPresenting = false
        var pendingDismiss = false
        var onDismiss: () -> Void = {}

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            presentAlertIfNeeded()
        }

        func presentAlertIfNeeded() {
            guard let alert, !didPresent, !isPresenting, !pendingDismiss else {
                return
            }
            var host: UIViewController = self
            while let parent = host.parent {
                host = parent
            }
            guard host.viewIfLoaded?.window != nil else {
                return
            }
            if let presented = host.presentedViewController {
                presented.transitionCoordinator?.animate(alongsideTransition: nil) { [weak self] _ in
                    self?.presentAlertIfNeeded()
                }
                return
            }
            didPresent = true
            isPresenting = true
            host.present(alert.controller, animated: true) { [weak self] in
                guard let self else { return }
                isPresenting = false
                if pendingDismiss {
                    finishDismiss()
                }
            }
        }

        func dismissAlert() {
            guard alert != nil else { return }
            if isPresenting {
                pendingDismiss = true
                return
            }
            finishDismiss()
        }

        private func finishDismiss() {
            pendingDismiss = false
            didPresent = false
            guard let alert else { return }
            self.alert = nil
            if alert.controller.presentingViewController != nil {
                alert.controller.dismiss(animated: true, completion: onDismiss)
            } else {
                onDismiss()
            }
        }
    }

    func makeUIViewController(context _: Context) -> Presenter {
        Presenter()
    }

    func updateUIViewController(_ presenter: Presenter, context _: Context) {
        presenter.onDismiss = onDismiss
        guard let progress else {
            presenter.dismissAlert()
            return
        }
        if let alert = presenter.alert {
            alert.update(progress)
        } else {
            let alert = ProgressAlert(title: String(localized: "Exporting \(containerName)…"), onCancel: onCancel)
            alert.update(progress)
            presenter.alert = alert
            presenter.didPresent = false
            presenter.pendingDismiss = false
        }
        presenter.presentAlertIfNeeded()
    }
}
