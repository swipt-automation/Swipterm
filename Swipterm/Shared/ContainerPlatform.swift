import Foundation
import SwiptermKit

nonisolated enum ContainerPlatform: String, Codable, Sendable {
    case linux
    case macOS = "macos"

    static let macOSSupport: (any MacOSSupport)? = {
        #if DEBUG || SIDELOAD
            #if os(macOS)
                switch MacOSBackend.configured {
                case .worker, .runner: return DarwinSupport.shared
                }
            #else
                return DarwinSupport.shared
            #endif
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
                #if os(iOS)
                    if #available(iOS 26, *) {
                        return DarwinSupport.shared?.extensions != nil
                    }
                #endif
                return false
            }
        }

        var supportsSwipDebug: Bool {
            #if JAILBREAK || !os(iOS)
                return false
            #else
                guard #available(iOS 17, *), !UnsandboxedPlatform.isActive else { return false }
                return supportsJIT
            #endif
        }

        var supportsPagePreparation: Bool {
            #if JAILBREAK || !os(iOS)
                return false
            #else
                guard self == .macOS, #available(iOS 17, *), !UnsandboxedPlatform.isActive else { return false }
                return DarwinSupport.shared?.extensions != nil
            #endif
        }
    #endif

    static func requireMacOS() throws -> any MacOSSupport {
        guard let macOSSupport else {
            throw POSIXError(ENOTSUP, operation: "macOS container support")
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

/// What runs the programs of macOS containers.
nonisolated enum MacOSBackend: String, Sendable {
    case worker
    case runner

    #if os(macOS)
        static let configured = ProcessInfo.processInfo.environment["SWIPTERM_DARWIN_BACKEND"].flatMap(Self.init) ?? .worker
    #endif
}

/// How a macOS container stores its files.
nonisolated enum MacOSFileSystem: String, Codable, Sendable {
    case apfs
    case fakefs

    var displayName: String {
        switch self {
        case .apfs: "APFS"
        case .fakefs: "fakefs"
        }
    }
}

/// Which files of the device macOS containers can use.
nonisolated enum MacOSStorage: Sendable {
    case unrestricted
    case shared(URL)
    case unavailable

    static func containersDirectoryURL(in shared: URL) -> URL {
        shared.appendingPathComponent("Library/Application Support/Containers", isDirectory: true)
    }

    static func hasContainers(in shared: URL) -> Bool {
        let containers = try? FileManager.default.contentsOfDirectory(
            at: containersDirectoryURL(in: shared), includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )
        return containers?.isEmpty == false
    }
}

nonisolated protocol MacOSSupport: Sendable {
    var backend: MacOSBackend { get }
    var storage: MacOSStorage { get }

    func createVolume(at url: URL) async throws
    /// Leaves out the metadata of the archive.
    func importVolume(
        from archive: URL,
        to url: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws
    func exportVolume(at url: URL, to archive: URL, metadata: Data, progress: @escaping @Sendable (Double) -> Void) async throws
    func convertVolumeToAPFS(at url: URL, to destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws
    func volumeSize(at url: URL) throws -> Int64
    /// Calls `failureHandler` at most once, when the container can no longer store changes and has to be shut down.
    func boot(
        volume: URL,
        hostname: String,
        defaultUser: String,
        forwarding: [ContainerPort: Bool],
        failureHandler: @escaping @Sendable (any Error) -> Void
    ) async throws -> any MacOSContainerRuntime
    @MainActor
    func provision(_ metadata: ContainerMetadata, for creation: ContainerCreation, console: ConsoleBuffer) async throws
    /// Releases the volumes of all containers. What needs a volume waits until ``resume()``.
    func suspend() async
    func resume() async
}
