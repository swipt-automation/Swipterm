import Perception
import SwiftUI

struct FileSystemMigrationSheet: View {
    let containerID: String?
    let dismissesStartupPrompt: Bool
    let onDismiss: () -> Void
    let onComplete: () -> Void

    @Environment(\.appServices) private var services
    @State private var isMigrating = false
    @State private var activeTaskID: String?
    @State private var alert: AlertState?
    @State private var hasFailed = false
    @State private var migrationTask: Task<Void, Never>?

    var body: some View {
        WithPerceptionTracking {
            let liveProgress = activeTaskID.flatMap { id in
                services.tasks.tasks.first(where: { $0.id == id })?.progress
            } ?? 0
            NavigationStackCompat {
                page(
                    description: Text("Swipterm’s macOS containers now use a faster native file system. Migration may take a few minutes.")
                ) {
                    EmptyView()
                }
                .safeAreaInset(edge: .bottom) {
                    VStack(spacing: 8) {
                        Button(action: startMigration) {
                            Text("Migrate")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MigrationButtonStyle(primary: true))
                        Button(action: dismissSheet) {
                            Text("Not Now")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(MigrationButtonStyle(primary: false))
                    }
                    .controlSize(.large)
                    .frame(maxWidth: 480)
                    .padding(.horizontal, 32)
                    .padding(.vertical, 8)
                }
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestinationCompat(isPresented: $isMigrating) {
                    page(
                        description: Text("This may take a few minutes and can continue in the background.")
                    ) {
                        ProgressView(value: liveProgress)
                            .progressViewStyle(.linear)
                            .frame(maxWidth: 320)
                    }
                    .navigationBarTitleDisplayMode(.inline)
                    .navigationBarBackButtonHidden(true)
                    .interactiveDismissDisabled(true)
                    .alert($alert)
                    .onChangeCompat(of: alert == nil) { dismissed in
                        if dismissed, hasFailed {
                            hasFailed = false
                            isMigrating = false
                        }
                    }
                }
            }
            .interactiveDismissDisabled(isMigrating)
            .alert(isMigrating ? .constant(nil) : $alert)
        }
    }

    private func page<Content: View>(
        description: Text,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let extra = content()
        return GeometryReader { proxy in
            ScrollView {
                VStack(spacing: 24) {
                    Image(systemName: "internaldrive")
                        .font(.system(size: 56))
                        .foregroundStyle(.tint)
                        .accessibilityHidden(true)
                    Text("Migrate File System")
                        .font(.largeTitle.bold())
                    description
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 520)
                    extra
                }
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
                .padding(.vertical, 24)
                .frame(maxWidth: .infinity, minHeight: proxy.size.height)
            }
        }
    }

    private func dismissSheet() {
        if dismissesStartupPrompt {
            Task {
                do {
                    _ = try await services.perform(
                        ContainerMigrateOperation.self,
                        input: .init(dismissPrompt: true)
                    )
                    onDismiss()
                } catch {
                    alert = AlertState(
                        String(localized: "Couldn’t Migrate File System"),
                        errorMessage: error.diagnosticMessage
                    )
                }
            }
        } else {
            onDismiss()
        }
    }

    private func startMigration() {
        guard migrationTask == nil else { return }
        activeTaskID = nil
        hasFailed = false
        isMigrating = true
        migrationTask = Task {
            do {
                let launched = try await services.perform(
                    ContainerMigrateOperation.self,
                    input: .init(reference: containerID, all: containerID == nil, detach: true)
                )
                switch launched {
                case .completed:
                    migrationTask = nil
                    onComplete()
                case let .detached(taskSnapshot):
                    activeTaskID = taskSnapshot.id
                    let finalSnapshot = try await services.perform(
                        TaskWaitOperation.self,
                        input: .init(id: taskSnapshot.id)
                    )
                    if let errorMessage = finalSnapshot.errorMessage {
                        throw OperationError(code: finalSnapshot.errorCode ?? "execution_failed", errorMessage)
                    }
                    if finalSnapshot.status == "canceled" {
                        throw CancellationError()
                    }
                    migrationTask = nil
                    onComplete()
                }
            } catch {
                migrationTask = nil
                hasFailed = true
                alert = AlertState(
                    String(localized: "Couldn’t Migrate File System"),
                    errorMessage: error.diagnosticMessage
                )
            }
        }
    }
}

private struct MigrationButtonStyle: PrimitiveButtonStyle {
    let primary: Bool

    @ViewBuilder
    func makeBody(configuration: Configuration) -> some View {
        if #available(iOS 26, *) {
            if primary {
                Button(configuration).buttonStyle(.glassProminent)
            } else {
                Button(configuration).buttonStyle(.glass)
            }
        } else if primary {
            Button(configuration).buttonStyle(.borderedProminent)
        } else {
            Button(configuration).buttonStyle(.bordered)
        }
    }
}
