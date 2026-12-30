import SwiftUI

struct LegacyTabDrop: DropDelegate {
    let edgeScroller: TabEdgeScroller
    let sessionManager: TerminalSessionManager
    let spacing: CGFloat
    let layoutDirection: LayoutDirection

    func dropEntered(info: DropInfo) {
        edgeScroller.update(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        edgeScroller.update(at: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info _: DropInfo) {
        edgeScroller.stop()
    }

    func performDrop(info: DropInfo) -> Bool {
        defer { edgeScroller.stop() }
        let providers = info.itemProviders(for: [SessionDrag.contentType])
        let order = sessionManager.sessions.map(\.id)
        guard !providers.isEmpty, !order.isEmpty, let width = edgeScroller.contentWidth, width > 0 else { return false }

        let x = layoutDirection == .rightToLeft ? width - info.location.x : info.location.x
        let pitch = (width + spacing) / CGFloat(order.count)
        let target = Int(min(max((x + spacing / 2) / pitch, 0), CGFloat(order.count - 1)))

        let targetID = order[target]
        let services = sessionManager.services
        SessionDrag.load(from: providers, onFailure: { error in
            sessionManager.recordFailure(title: String(localized: "Couldn’t Move Session"), error: error)
        }) { dragged in
            Task {
                _ = try? await services.perform(
                    TabMoveOperation.self,
                    input: .moveOnto(ids: dragged, target: targetID)
                )
            }
        }
        return true
    }
}
