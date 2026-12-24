import SwiptermKit

protocol HostIntegration: AnyObject, Sendable {
    var clipboard: (any LinuxClipboard)? { get }
    var audio: (any LinuxAudio)? { get }
    var activeMounts: [HostMount] { get }
    func prepareBoot(of system: ContainerSystem) -> HostBoot
    func runtimeDidStop(_ runtime: any ContainerRuntime)
    func activeContainerDidChange()
}

struct HostBoot {
    let prepare: @Sendable (any ContainerRuntime) async throws -> Void
    let attach: (any ContainerRuntime) -> Void
}
