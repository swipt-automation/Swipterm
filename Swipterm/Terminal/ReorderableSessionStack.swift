import Perception
import SwiftUI
import UniformTypeIdentifiers

struct ReorderableSessionStack<Content: View>: View {
    let sessionManager: TerminalSessionManager
    let axis: Axis
    let spacing: CGFloat
    var edgeScroller: TabEdgeScroller?
    @ViewBuilder let content: (TerminalSession) -> Content
    @Environment(\.appServices) private var services
    @Environment(\.layoutDirection) private var layoutDirection

    var body: some View {
        WithPerceptionTracking {
            let services = services
            if #available(iOS 27.0, *) {
                let container = stack {
                    ForEach(sessionManager.sessions, content: content)
                        .reorderable()
                }
                .reorderContainer(for: TerminalSession.self) { difference in
                    let target: UUID? = switch difference.destination.position {
                    case let .before(id): id
                    case .end: nil
                    }
                    let sources = difference.sources
                    Task {
                        _ = try? await services.perform(
                            TabMoveOperation.self,
                            input: .moveBefore(ids: sources, before: target)
                        )
                    }
                }
                if let edgeScroller {
                    container.onDropSessionUpdated { drop in
                        switch drop.phase {
                        case .entering, .active:
                            if drop.localSession != nil {
                                edgeScroller.update(at: drop.location)
                            }
                        default:
                            edgeScroller.stop()
                        }
                    }
                } else {
                    container
                }
            } else if #available(iOS 16, *) {
                if let edgeScroller {
                    stack {
                        ForEach(sessionManager.sessions) { session in
                            content(session).draggable(SessionDrag(id: session.id))
                        }
                    }
                    .onDrop(of: [SessionDrag.contentType], delegate: LegacyTabDrop(
                        edgeScroller: edgeScroller,
                        sessionManager: sessionManager,
                        spacing: spacing,
                        layoutDirection: layoutDirection
                    ))
                } else {
                    stack {
                        ForEach(sessionManager.sessions) { session in
                            content(session)
                                .draggable(SessionDrag(id: session.id))
                                .dropDestination(for: SessionDrag.self) { items, _ in
                                    let ids = Set(items.map(\.id))
                                    guard let source = sessionManager.sessions.firstIndex(where: { ids.contains($0.id) }),
                                          let target = sessionManager.sessions.firstIndex(where: { $0.id == session.id })
                                    else { return false }
                                    _ = (source, target)
                                    Task {
                                        _ = try? await services.perform(
                                            TabMoveOperation.self,
                                            input: .moveOnto(ids: ids, target: session.id)
                                        )
                                    }
                                    return true
                                }
                        }
                    }
                }
            } else if let edgeScroller {
                stack {
                    ForEach(sessionManager.sessions) { session in
                        content(session).onDrag { SessionDrag(id: session.id).itemProvider }
                    }
                }
                .onDrop(of: [SessionDrag.contentType], delegate: LegacyTabDrop(
                    edgeScroller: edgeScroller,
                    sessionManager: sessionManager,
                    spacing: spacing,
                    layoutDirection: layoutDirection
                ))
            } else {
                stack {
                    ForEach(sessionManager.sessions) { session in
                        content(session)
                            .onDrag { SessionDrag(id: session.id).itemProvider }
                            .onDrop(of: [SessionDrag.contentType], isTargeted: nil) { providers in
                                SessionDrag.load(from: providers, onFailure: { error in
                                    sessionManager.recordFailure(title: String(localized: "Couldn’t Move Session"), error: error)
                                }) { dragged in
                                    Task {
                                        _ = try? await services.perform(
                                            TabMoveOperation.self,
                                            input: .moveOnto(ids: dragged, target: session.id)
                                        )
                                    }
                                }
                                return true
                            }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func stack(@ViewBuilder items: () -> some View) -> some View {
        if axis == .horizontal {
            HStack(spacing: spacing, content: items)
        } else {
            LazyVStack(spacing: spacing, content: items)
        }
    }
}

nonisolated struct SessionDrag: Codable {
    let id: UUID
    static let contentType = UTType(exportedAs: "io.nekohasekai.swipterm.session", conformingTo: .item)

    var itemProvider: NSItemProvider {
        let provider = NSItemProvider()
        provider.registerDataRepresentation(forTypeIdentifier: Self.contentType.identifier, visibility: .ownProcess) { completion in
            do {
                try completion(JSONEncoder().encode(self), nil)
            } catch {
                completion(nil, error)
            }
            return nil
        }
        return provider
    }

    @MainActor
    static func load(
        from providers: [NSItemProvider],
        onFailure: @escaping @MainActor (any Error) -> Void,
        completion: @escaping @MainActor (Set<UUID>) -> Void
    ) {
        var pending = providers.count
        var dragged = Set<UUID>()
        let receive: @MainActor @Sendable (Result<SessionDrag, any Error>) -> Void = { result in
            switch result {
            case let .success(item):
                dragged.insert(item.id)
                pending -= 1
                if pending == 0 {
                    completion(dragged)
                }
            case let .failure(error):
                onFailure(error)
            }
        }
        for provider in providers {
            _ = provider.loadDataRepresentation(forTypeIdentifier: contentType.identifier) { data, error in
                let result = Result {
                    if let error { throw error }
                    guard let data else {
                        throw CocoaError(.fileReadUnknown, userInfo: [
                            NSDebugDescriptionErrorKey: "NSItemProvider.loadDataRepresentation returned no data for \(contentType.identifier)",
                        ])
                    }
                    return try JSONDecoder().decode(SessionDrag.self, from: data)
                }
                Task { @MainActor in receive(result) }
            }
        }
    }
}

@available(iOS 16, *)
nonisolated extension SessionDrag: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: contentType)
            .visibility(.ownProcess)
    }
}
