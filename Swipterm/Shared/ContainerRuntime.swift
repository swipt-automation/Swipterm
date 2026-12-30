import Foundation
import SwiptermKit

nonisolated protocol ContainerRuntime: HostCommandRegistry, AnyObject {
    var platform: ContainerPlatform { get }
    var fileSystem: any GuestFileSystem { get }
    var network: ContainerNetwork { get }

    func connect(clipboard: HostClipboard, pasteStaging: HostPasteStaging, location: HostLocation) async throws
    func mount(_ hostDirectory: URL, at guestPath: String, readOnly: Bool) async throws
    func unmount(at guestPath: String) async throws
    func openSession(_ request: GuestSession.Request) async throws -> GuestSession
    func collectProcessEnergy(minimumCPUNanoseconds: UInt64) async throws -> [ProcessEnergySample]
    func attach(_ connection: USBConnection, disconnectHandler: @escaping @Sendable () -> Void) async throws -> any GuestUSBDevice
    func run(_ command: String?, as user: String, in directory: String?, standardIO: StandardDescriptors) async throws -> Int32
    func reclaimMemory()
    /// Throws when the container couldn’t store all of its changes, though it is shut down nevertheless.
    func shutdown() async throws
}

nonisolated protocol MacOSContainerRuntime: ContainerRuntime {
    /// Starts the daemons and the agents of `user` that the container has property lists for.
    func startServices(for user: String) async throws
}

nonisolated extension ContainerRuntime {
    var linux: LinuxRuntime? {
        (self as? LinuxContainerRuntime)?.runtime
    }
}

nonisolated struct GuestSession: Sendable {
    struct Request: Sendable {
        let id: UUID
        let user: String
        let size: TerminalSize
        let workingDirectory: String?
        let command: String?
    }

    let terminal: any TerminalEndpoint
    let process: any GuestProcess
}

nonisolated protocol GuestProcess: AnyObject, Sendable {
    var termination: ProcessTermination { get async }
    func cancel()
}

extension LinuxProcess: GuestProcess {
    nonisolated func cancel() {
        try? send(.kill)
    }
}

nonisolated protocol GuestUSBDevice: Sendable {
    func detach() async throws
}

extension LinuxUSBDevice: GuestUSBDevice {}

nonisolated protocol GuestFileSystem: Sendable {
    func fileType(at path: String) async throws -> GuestFileType?
    func hostURL(for path: String, writable: Bool, followingLast: Bool) async throws -> URL?
    func contentsIfPresent(at path: String) async throws -> Data?
    func writeFile(_ path: String, contents: Data, permissions: UInt32) async throws
    func createDirectory(_ path: String, permissions: UInt32, withIntermediateDirectories: Bool) async throws
    func copyToHost(_ guestPath: String, to hostURL: URL) async throws
    func copyFromHost(_ hostURL: URL, to guestPath: String, permissions: UInt32) async throws
    func homeDirectory(of user: String) async throws -> String?
}

nonisolated extension GuestFileSystem {
    func contents(of path: String) async throws -> Data {
        guard let contents = try await contentsIfPresent(at: path) else { throw POSIXError(ENOENT, operation: "read", path: path) }
        return contents
    }

    func writeFile(_ path: String, contents: Data) async throws {
        try await writeFile(path, contents: contents, permissions: 0o644)
    }

    func createDirectory(_ path: String, withIntermediateDirectories: Bool) async throws {
        try await createDirectory(path, permissions: 0o755, withIntermediateDirectories: withIntermediateDirectories)
    }

    func copyToHost(_ guestPath: String, to hostURL: URL) async throws {
        let data = try await contents(of: guestPath)
        try data.write(to: hostURL, options: .atomic)
    }

    func copyFromHost(_ hostURL: URL, to guestPath: String, permissions: UInt32) async throws {
        let data = try Data(contentsOf: hostURL, options: .alwaysMapped)
        try await writeFile(guestPath, contents: data, permissions: permissions)
    }

    func appendLineIfMissing(_ line: String, to path: String) async throws {
        let existing = try await String(decoding: contentsIfPresent(at: path) ?? Data(), as: UTF8.self)
        guard !existing.contains(line) else { return }
        let separator = existing.isEmpty || existing.hasSuffix("\n") ? "" : "\n"
        try await writeFile(path, contents: Data((existing + separator + line + "\n").utf8))
    }
}

nonisolated enum GuestFileType: Sendable {
    case regular, directory, symbolicLink, other

    static func hostFileType(at path: String) throws -> GuestFileType? {
        var info = Darwin.stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT {
                return nil
            }
            throw POSIXError(errno, operation: "lstat", path: path)
        }
        return switch info.st_mode & S_IFMT {
        case S_IFREG: .regular
        case S_IFDIR: .directory
        case S_IFLNK: .symbolicLink
        default: .other
        }
    }
}
