import Foundation
import SwiptermKit

nonisolated enum ContainerPlatform: String, Codable, Sendable {
    case linux
    case macOS = "macos"

    static let macOSSupport: (any MacOSSupport)? = {
        #if DEBUG || SIDELOAD
            return DarwinSupport.shared
        #else
            return nil
        #endif
    }()

    static let available: [Self] = macOSSupport == nil ? [.linux] : [.linux, .macOS]

    #if DEBUG || SIDELOAD
        var supportsJIT: Bool {
            switch self {
            case .linux:
                return true
            case .macOS:
                if #available(iOS 26, *) {
                    return DarwinSupport.shared?.extensions != nil
                }
                return false
            }
        }
    #endif

    static func requireMacOS() throws -> any MacOSSupport {
        guard let macOSSupport else {
            throw POSIXError(.ENOTSUP)
        }
        return macOSSupport
    }

    var displayName: String {
        switch self {
        case .linux: "Linux"
        case .macOS: "macOS"
        }
    }

    var defaultContainerName: String {
        rawValue
    }

    var hasDisk: Bool {
        self == .linux
    }
}

/// Which files of the device macOS containers can use.
nonisolated enum MacOSStorage: Sendable {
    case unrestricted
    case shared(URL)
    case unavailable
}

nonisolated protocol MacOSSupport: Sendable {
    var storage: MacOSStorage { get }

    func createVolume(at url: URL) throws
    func importVolume(from archive: URL, to url: URL, progress: @escaping @Sendable (Double) -> Void) async throws
    func exportVolume(at url: URL, to archive: URL, metadata: Data, progress: @escaping @Sendable (Double) -> Void) async throws
    func volumeSize(at url: URL) throws -> Int64
    func boot(volume: URL, hostname: String, forwarding: [ContainerPort: Bool]) async throws -> any MacOSContainerRuntime
    @MainActor
    func provision(_ metadata: ContainerMetadata, for creation: ContainerCreation, console: ConsoleBuffer) async throws
}
