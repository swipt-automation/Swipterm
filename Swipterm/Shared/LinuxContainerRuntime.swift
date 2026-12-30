import Foundation
import SwiptermKit

final nonisolated class LinuxContainerRuntime: ContainerRuntime {
    let runtime: LinuxRuntime
    let platform = ContainerPlatform.linux
    let fileSystem: any GuestFileSystem

    var network: ContainerNetwork {
        runtime.network
    }

    private static var sessionEnvironment: [String: String] {
        [
            "LANG": "C.UTF-8",
            "TZ": TimeZone.current.identifier,
            "BROWSER": "/run/host-bin/xdg-open",
            "WAYLAND_DISPLAY": "/run/host/wayland-0",
        ]
    }

    init(_ runtime: LinuxRuntime, activeMounts: @escaping @Sendable () async -> [HostMount]) {
        self.runtime = runtime
        fileSystem = LinuxGuestFileSystem(fileSystem: runtime.fileSystem, activeMounts: activeMounts)
    }

    func connect(clipboard: HostClipboard, pasteStaging: HostPasteStaging, location _: HostLocation) async throws {
        var mountedVirtioFS = false
        do {
            try await runtime.mount(HostPasteStaging.hostDirectory, at: HostPasteStaging.guestDirectory, readOnly: true)
            mountedVirtioFS = true
        } catch let error as LinuxError where error == .ENODEV {
            try await fileSystem.createDirectory(HostPasteStaging.guestDirectory, withIntermediateDirectories: true)
        }
        pasteStaging.attach(to: runtime, usesVirtioFS: mountedVirtioFS)
        do {
            try await runtime.registerDevice(at: "/dev/clipboard", handler: ClipboardDevice(clipboard: clipboard))
        } catch let error as LinuxError where error == .ENODEV {}
        clipboard.attach(to: runtime)
    }

    func registerCommand(named name: String, handler: @escaping HostCommandHandler) async throws {
        try await runtime.registerCommand(named: name, handler: handler)
    }

    func mount(_ hostDirectory: URL, at guestPath: String, readOnly: Bool) async throws {
        try await runtime.mount(hostDirectory, at: guestPath, readOnly: readOnly)
    }

    func unmount(at guestPath: String) async throws {
        try await runtime.unmount(at: guestPath)
    }

    func attach(_ connection: USBConnection, disconnectHandler: @escaping @Sendable () -> Void) async throws -> any GuestUSBDevice {
        try await runtime.attach(connection, disconnectHandler: disconnectHandler)
    }

    func openSession(_ request: GuestSession.Request) async throws -> GuestSession {
        let terminal = try await runtime.makeTerminal(size: request.size)
        do {
            let process = try await runtime.login(
                user: request.user,
                on: terminal,
                workingDirectory: request.workingDirectory,
                command: request.command,
                environment: Self.sessionEnvironment.merging(["TERM": "xterm-256color", "COLORTERM": "truecolor"]) { $1 }
            )
            return GuestSession(terminal: terminal, process: process)
        } catch {
            terminal.close()
            throw error
        }
    }

    func collectProcessEnergy(minimumCPUNanoseconds: UInt64) async throws -> [ProcessEnergySample] {
        try await runtime.collectProcessEnergy(minimumCPUNanoseconds: minimumCPUNanoseconds)
    }

    func run(_ command: String?, as user: String, in directory: String?, standardIO: StandardDescriptors) async throws -> Int32 {
        func duplicate(_ descriptor: Int32) throws -> Int32 {
            let copy = fcntl(descriptor, F_DUPFD_CLOEXEC, 0)
            guard copy >= 0 else { throw POSIXError(errno, operation: "fcntl(\(descriptor), F_DUPFD_CLOEXEC)") }
            return copy
        }
        let input = try PipeReader(fileDescriptor: duplicate(standardIO.input))
        defer { input.close() }
        let output = try PipeWriter(fileDescriptor: duplicate(standardIO.output))
        defer { output.close() }
        let error = try PipeWriter(fileDescriptor: duplicate(standardIO.error))
        defer { error.close() }
        let process = try await runtime.login(
            user: user,
            standardInput: input,
            standardOutput: output,
            standardError: error,
            workingDirectory: directory,
            command: command,
            environment: Self.sessionEnvironment
        )
        return await withTaskCancellationHandler {
            await process.termination
        } onCancel: {
            try? process.send(ProcessSignal(rawValue: SIGHUP))
            output.close()
            error.close()
        }.exitStatus
    }

    func reclaimMemory() {
        runtime.reclaimMemory()
    }

    func shutdown() async {
        let runtime = runtime
        await Task.detached {
            runtime.shutdown()
        }.value
    }
}

private nonisolated struct LinuxGuestFileSystem: GuestFileSystem {
    let fileSystem: LinuxFileSystem
    let activeMounts: @Sendable () async -> [HostMount]

    func fileType(at path: String) async throws -> GuestFileType? {
        if let url = try await hostURL(for: path, writable: false, followingLast: false) {
            return try GuestFileType.hostFileType(at: url.path)
        }
        do {
            return switch try await fileSystem.stat(path) {
            case .regular: .regular
            case .directory: .directory
            case .symbolicLink: .symbolicLink
            default: .other
            }
        } catch let error as LinuxError where error == .ENOENT {
            return nil
        }
    }

    func hostURL(for path: String, writable: Bool, followingLast _: Bool) async throws -> URL? {
        if !writable, path.hasPrefix(HostPasteStaging.guestDirectory + "/") {
            return HostPasteStaging.hostDirectory.appendingPathComponent(String(path.dropFirst(HostPasteStaging.guestDirectory.count + 1)))
        }
        let mount = await activeMounts()
            .filter { path == $0.guestPath || path.hasPrefix($0.guestPath + "/") }
            .max { $0.guestPath.count < $1.guestPath.count }
        guard let mount else { return nil }
        if writable, mount.isReadOnly {
            throw POSIXError(EROFS, operation: "write to read-only mount \(mount.guestPath)", path: path)
        }
        return URL(fileURLWithPath: mount.hostPath, isDirectory: true)
            .appendingPathComponent(String(path.dropFirst(mount.guestPath.count)))
            .standardizedFileURL
    }

    func contentsIfPresent(at path: String) async throws -> Data? {
        do {
            return try await fileSystem.contents(of: path)
        } catch let error as LinuxError where error == .ENOENT {
            return nil
        }
    }

    func writeFile(_ path: String, contents: Data, permissions: UInt32) async throws {
        try await fileSystem.writeFile(path, contents: contents, permissions: permissions)
    }

    func createDirectory(_ path: String, permissions: UInt32, withIntermediateDirectories: Bool) async throws {
        try await fileSystem.createDirectory(path, permissions: permissions, withIntermediateDirectories: withIntermediateDirectories)
    }

    func homeDirectory(of user: String) async throws -> String? {
        let passwd = try await fileSystem.contents(of: "/etc/passwd")
        return String(decoding: passwd, as: UTF8.self)
            .split(separator: "\n")
            .map { $0.split(separator: ":", omittingEmptySubsequences: false) }
            .first { $0.count >= 6 && $0[0] == user }
            .map { String($0[5]) }
    }
}
