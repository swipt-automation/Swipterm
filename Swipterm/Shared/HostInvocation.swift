import Darwin
import Foundation
import os
import SwiptermKit

nonisolated extension PipeWriter {
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Swipterm", category: "command-line")

    @discardableResult
    func report(_ error: any Error, for command: String) async -> Int32 {
        let status = (error as? any OperationFailure)?.exitStatus ?? 1
        guard !Task.isCancelled, !OperationError.isCancellation(error) else { return status }
        let message = "\(command): \(error.diagnosticMessage)"
        do {
            try await write(Data((message + "\n").utf8))
        } catch is CancellationError {
        } catch {
            Self.logger.error("\(message); stderr: \(error.diagnosticMessage, privacy: .public)")
        }
        return status
    }
}

nonisolated extension HostCommandRegistry {
    func registerHostCommand(named name: String, handler: @escaping HostCommandHandler) async throws {
        try await registerCommand(named: name) { invocation in
            do {
                return try await handler(invocation)
            } catch POSIXError.EPIPE {
                return 1
            } catch {
                return await invocation.standardError.report(error, for: name)
            }
        }
    }
}

nonisolated extension HostCommands {
    enum Caller: Sendable {
        case guest, host
    }

    struct Invocation: Sendable {
        enum Origin: Sendable {
            case guest(HostCommandInvocation)
            case host(StandardDescriptors)
        }

        let origin: Origin
        let arguments: [String]
        let environment: [String: String]
        let workingDirectory: String
        let fileSystem: any GuestFileSystem
        let standardInput: PipeReader
        let standardOutput: PipeWriter
        let standardError: PipeWriter
        let terminalResizes: AsyncStream<TerminalSize>
        let isInputTerminal: Bool
        let isOutputTerminal: Bool
        let isErrorTerminal: Bool
        private let rawTerminalHandler: (@Sendable () async throws -> TerminalSize?)?

        init(_ invocation: HostCommandInvocation, fileSystem: any GuestFileSystem) {
            origin = .guest(invocation)
            arguments = invocation.arguments
            environment = invocation.environment
            workingDirectory = invocation.workingDirectory
            self.fileSystem = fileSystem
            standardInput = invocation.standardInput
            standardOutput = invocation.standardOutput
            standardError = invocation.standardError
            terminalResizes = invocation.terminalResizes
            isInputTerminal = isatty(invocation.standardInput.fileDescriptor) != 0
            isOutputTerminal = isatty(invocation.standardOutput.fileDescriptor) != 0
            isErrorTerminal = isatty(invocation.standardError.fileDescriptor) != 0
            rawTerminalHandler = nil
        }

        init(
            arguments: [String],
            environment: [String: String],
            workingDirectory: String,
            descriptors: StandardDescriptors,
            terminalResizes: AsyncStream<TerminalSize>,
            isTerminal: (input: Bool, output: Bool, error: Bool)? = nil,
            enableRawTerminal: (@Sendable () async throws -> TerminalSize?)? = nil
        ) {
            origin = .host(descriptors)
            self.arguments = arguments
            self.environment = environment
            self.workingDirectory = JailbreakRoot.shellPath(workingDirectory)
            fileSystem = HostFileSystem()
            standardInput = PipeReader(fileDescriptor: descriptors.input)
            standardOutput = PipeWriter(fileDescriptor: descriptors.output)
            standardError = PipeWriter(fileDescriptor: descriptors.error)
            self.terminalResizes = terminalResizes
            let tty = isTerminal ?? (
                input: isatty(descriptors.input) != 0,
                output: isatty(descriptors.output) != 0,
                error: isatty(descriptors.error) != 0
            )
            isInputTerminal = tty.input
            isOutputTerminal = tty.output
            isErrorTerminal = tty.error
            rawTerminalHandler = enableRawTerminal
        }

        var guestWorkingDirectory: String {
            switch origin {
            case .guest: workingDirectory
            case .host: "/"
            }
        }

        func path(_ raw: String) -> String {
            let path = Self.resolve(raw, in: workingDirectory, home: environment["HOME"])
            return switch origin {
            case .guest: path
            case .host: JailbreakRoot.hostPath(path)
            }
        }

        func displayPath(_ path: String) -> String {
            switch origin {
            case .guest: path
            case .host: JailbreakRoot.shellPath(path)
            }
        }

        func hostPath(_ raw: String) -> String? {
            switch origin {
            case .guest: HostMount.normalizedHostPath(raw)
            case .host: path(raw)
            }
        }

        func guestPath(_ raw: String) -> String {
            switch origin {
            case .guest: path(raw)
            case .host: raw == "~" || raw.hasPrefix("~/") ? raw : Self.resolve(raw, in: "/", home: nil)
            }
        }

        func enableRawTerminal() async throws -> TerminalSize? {
            if let rawTerminalHandler {
                return try await rawTerminalHandler()
            }
            switch origin {
            case let .guest(invocation):
                return try await invocation.enableRawTerminal()
            case let .host(descriptors):
                var attributes = termios()
                guard isOutputTerminal else { return nil }
                guard tcgetattr(descriptors.input, &attributes) == 0 else {
                    if errno == ENOTTY { return nil }
                    throw POSIXError(errno, operation: "tcgetattr(stdin)")
                }
                let size = try TerminalSize(of: descriptors.input)
                cfmakeraw(&attributes)
                guard tcsetattr(descriptors.input, TCSANOW, &attributes) == 0 else {
                    throw POSIXError(errno, operation: "tcsetattr(stdin, TCSANOW)")
                }
                return size
            }
        }

        private static func resolve(_ raw: String, in directory: String, home: String?) -> String {
            let expanded: String
            if let home, raw == "~" {
                expanded = home
            } else if let home, raw.hasPrefix("~/") {
                expanded = home + "/" + raw.dropFirst(2)
            } else {
                expanded = raw
            }
            return URL(
                fileURLWithPath: expanded,
                isDirectory: false,
                relativeTo: URL(fileURLWithPath: directory, isDirectory: true)
            ).standardizedFileURL.path
        }
    }
}

nonisolated extension TerminalSize {
    init(of descriptor: Int32) throws {
        var window = winsize()
        guard ioctl(descriptor, TIOCGWINSZ, &window) == 0 else {
            throw POSIXError(errno, operation: "ioctl(\(descriptor), TIOCGWINSZ)")
        }
        self.init(columns: window.ws_col, rows: window.ws_row)
    }
}

nonisolated extension ProcessTermination {
    var exitStatus: Int32 {
        switch self {
        case let .exited(code): code
        case let .signaled(signal): 128 + signal.rawValue
        }
    }
}

private nonisolated struct HostFileSystem: GuestFileSystem {
    func fileType(at path: String) async throws -> GuestFileType? {
        try GuestFileType.hostFileType(at: path)
    }

    func hostURL(for path: String, writable _: Bool, followingLast _: Bool) async throws -> URL? {
        URL(fileURLWithPath: path)
    }

    func contentsIfPresent(at path: String) async throws -> Data? {
        do {
            return try Data(contentsOf: URL(fileURLWithPath: path))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }

    func writeFile(_ path: String, contents: Data, permissions: UInt32) async throws {
        try contents.write(to: URL(fileURLWithPath: path), options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: path)
    }

    func createDirectory(_ path: String, permissions: UInt32, withIntermediateDirectories: Bool) async throws {
        try FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: withIntermediateDirectories,
            attributes: [.posixPermissions: permissions]
        )
    }

    func homeDirectory(of user: String) async throws -> String? {
        NSHomeDirectoryForUser(user)
    }
}
