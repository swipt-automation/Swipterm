import Foundation
import SwiptermKernel
import SwiptermKit

nonisolated enum KernelSource: String, Sendable {
    case host
    case container
    case bundled
    case none
}

nonisolated enum ContainerKernel: Hashable, Sendable {
    case swipterm
    case container
    case release(String)

    var runtimeKernel: LinuxRuntime.Configuration.Kernel {
        switch self {
        case .swipterm:
            .native(.swipterm)
        case .container:
            .installed
        case let .release(release):
            .release(release)
        }
    }

    var cliName: String {
        switch self {
        case .swipterm: "swipterm"
        case .container: "container"
        case let .release(release): release
        }
    }

    var displayTitle: String {
        switch self {
        case .swipterm: "Swipterm"
        case .container: String(localized: "Container")
        case let .release(release): release
        }
    }

    func resolved(in releases: [String]) -> ContainerKernel {
        if case let .release(release) = self, !releases.contains(release) {
            .container
        } else {
            self
        }
    }

    func isInstalled(in releases: [String]) -> Bool {
        switch self {
        case .swipterm:
            true
        case .container:
            !releases.isEmpty
        case let .release(release):
            releases.contains(release)
        }
    }
}

extension ContainerKernel: Codable {
    nonisolated init(from decoder: any Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        switch rawValue {
        case "swipterm":
            self = .swipterm
        case "container":
            self = .container
        default:
            self = .release(rawValue)
        }
    }

    nonisolated func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(cliName)
    }
}
