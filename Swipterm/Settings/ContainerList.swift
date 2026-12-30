import Perception
import SwiftUI
import UniformTypeIdentifiers

enum ContainerRoute: Hashable {
    case container(String)
    case creation(String)
    case newContainer
}

struct ContainerListSection<Row: View, CreationRow: View>: View {
    let onCreate: () -> Void
    let onImport: () -> Void
    @ViewBuilder let row: (Container) -> Row
    @ViewBuilder let creationRow: (ContainerCreation) -> CreationRow

    @Environment(ContainerStore.self) private var store

    var body: some View {
        WithPerceptionTracking {
            Section {
                ForEach(store.containers, content: row)
                ForEach(store.creations, content: creationRow)
            } header: {
                HStack {
                    Text("Containers")
                    Spacer()
                    Menu {
                        Button(action: onCreate) {
                            Label("Create", systemImage: "plus")
                        }
                        Button(action: onImport) {
                            Label("Import…", systemImage: "square.and.arrow.down")
                        }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel(Text("New Container"))
                }
            }
        }
    }
}

struct ContainerLabel: View {
    let container: Container

    @Environment(ContainerStore.self) private var store

    var body: some View {
        WithPerceptionTracking {
            HStack(spacing: 8) {
                Text(verbatim: container.metadata.name)
                    .lineLimit(1)
                if container.id == store.activeContainerID {
                    ContainerBadge(title: "Current", foreground: .tint, background: .tint.opacity(0.15))
                } else {
                    switch store.occupancy(of: container.id) {
                    case .mounted:
                        ContainerBadge(title: "Mounted", foreground: .secondary, background: .gray.opacity(0.2))
                    case .entered:
                        ContainerBadge(title: "In Use", foreground: .secondary, background: .gray.opacity(0.2))
                    case .exporting, .converting, nil:
                        EmptyView()
                    }
                }
                if container.metadata.macOSFileSystem == .fakefs {
                    ContainerBadge(title: "Needs Migration", foreground: .orange, background: .orange.opacity(0.15))
                }
            }
        }
    }
}

struct ContainerCreationLabel: View {
    let creation: ContainerCreation

    var body: some View {
        WithPerceptionTracking {
            HStack(spacing: 8) {
                Text(verbatim: creation.name)
                    .lineLimit(1)
                if creation.state == .running {
                    ContainerBadge(title: "Initializing…", foreground: .secondary, background: .gray.opacity(0.2))
                } else {
                    ContainerBadge(title: "Failed", foreground: .red, background: .red.opacity(0.15))
                }
            }
        }
    }
}

private struct ContainerBadge<Foreground: ShapeStyle, Background: ShapeStyle>: View {
    let title: LocalizedStringKey
    let foreground: Foreground
    let background: Background

    var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(background, in: Capsule())
            .fixedSize()
    }
}

struct ContainerDestinationModifier: ViewModifier {
    @Binding var path: [ContainerRoute]
    let dismissSettings: () -> Void

    @Environment(ContainerStore.self) private var store
    @State private var draft = SetupDraft()
    @State private var followed: ContainerCreation?

    func body(content: Content) -> some View {
        WithPerceptionTracking {
            content
                .navigationDestinationCompat(for: ContainerRoute.self, path: $path) { route in
                    WithPerceptionTracking {
                        switch route {
                        case let .container(id):
                            if let container = store.containers.first(where: { $0.id == id }) {
                                ContainerView(container: container, dismissSettings: dismissSettings)
                            }
                        case let .creation(id):
                            if let creation = store.creations.first(where: { $0.id == id }) {
                                ProvisioningView(creation: creation)
                                    .id(creation.attempt)
                            }
                        case .newContainer:
                            SetupView(draft: $draft) { creation in
                                draft = SetupDraft()
                                path = path.dropLast() + [.creation(creation.id)]
                            }
                        }
                    }
                }
                .onChangeCompat(of: path, initial: true) { path in
                    if case let .creation(id) = path.last,
                       let creation = store.creations.first(where: { $0.id == id })
                    {
                        followed = creation
                    }
                }
                .onChangeCompat(of: store.creations.map(\.id)) { ids in
                    guard case let .creation(id) = path.last, !ids.contains(id) else { return }
                    if let followed, followed.id == id, case let .finished(container) = followed.state {
                        path = path.dropLast() + [.container(container.id)]
                    } else {
                        path.removeLast()
                    }
                }
        }
    }
}

struct ContainerImporterModifier: ViewModifier {
    @Binding var isPresented: Bool
    let onCreated: (ContainerCreation) -> Void

    @Environment(\.appServices) private var services
    @Environment(ContainerStore.self) private var store
    @State private var alert: AlertState?

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isPresented, allowedContentTypes: [.data]) { result in
                Task {
                    do {
                        let url = try result.get()
                        let output = try await services.perform(
                            ContainerImportOperation.self,
                            input: .init(source: .hostURL(url), detach: true)
                        )
                        if case let .detached(snapshot) = output,
                           let creation = store.creations.first(where: { $0.id == snapshot.id })
                        {
                            onCreated(creation)
                        }
                    } catch {
                        alert = AlertState(String(localized: "Can’t Create Container"), errorMessage: error.diagnosticMessage)
                    }
                }
            }
            .alert($alert)
    }
}
