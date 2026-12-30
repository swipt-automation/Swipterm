import Foundation
import SwiptermKit

nonisolated struct ExecOperation: AppOperation {
    static let id = "container.exec"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["exec"],
        synopsisOverride: "[options] [--] [<command> [arg...]]",
        summary: "Run a command or shell in the active container",
        options: [
            CLIOption(
                short: "d",
                long: "dir",
                kind: .value(placeholder: "<dir>"),
                description: "Working directory in the container"
            ),
            CLIOption(
                short: "u",
                long: "user",
                kind: .value(placeholder: "<name>"),
                description: "Run as a user (default: the default user)"
            ),
        ],
        arguments: [
            CLIArgument("command", multiplicity: .zeroOrMore),
        ],
        supportsJSON: false,
        stopsOptionParsingAtFirstPositional: true
    )

    struct Input: Sendable {
        var directory: String?
        var user: String?
        var command: [String] = []
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = []
        if let directory = input.directory {
            attrs.append(TraceAttribute("dir", .string(directory)))
        }
        if let user = input.user {
            attrs.append(TraceAttribute("user", .string(user)))
        }
        if !input.command.isEmpty {
            attrs.append(TraceAttribute("command", .list(input.command.map(TraceValue.string))))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
        Input(
            directory: parsed.value("dir").map { context.invocation.guestPath($0) },
            user: parsed.value("user"),
            command: parsed.positionals
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> RawExitOutput {
        guard let invocation = context.invocation else {
            throw OperationError(.missingPrecondition, "exec requires a command invocation stream")
        }
        let directory = input.directory ?? "~"
        let command = input.command.isEmpty ? nil : input.command.map(HostCommands.shellQuote).joined(separator: " ")
        let descriptors = StandardDescriptors(
            input: invocation.standardInput.fileDescriptor,
            output: invocation.standardOutput.fileDescriptor,
            error: invocation.standardError.fileDescriptor
        )

        let runtime = try await context.requireRunningRuntime()
        if let user = input.user, try await runtime.fileSystem.homeDirectory(of: user) == nil {
            throw OperationError(.notFound, "no such user: \(user)")
        }
        let account: String
        if let user = input.user {
            account = user
        } else {
            let active = try await context.requireActiveContainer()
            account = active.metadata.defaultUser
        }

        do {
            guard let size = try await invocation.enableRawTerminal() else {
                context.decision("exec_terminal_mode", outcome: "pipes")
                let status = try await runtime.run(command, as: account, in: directory, standardIO: descriptors)
                return RawExitOutput(status: status)
            }
            context.decision("exec_terminal_mode", outcome: "pty")
            let session = try await runtime.openSession(GuestSession.Request(
                id: UUID(),
                user: account,
                size: size,
                workingDirectory: directory,
                command: command
            ))
            let status = try await Self.attach(session, to: invocation)
            return RawExitOutput(status: status)
        } catch POSIXError.EPIPE {
            return RawExitOutput(status: 1)
        }
    }

    private static func attach(_ session: GuestSession, to invocation: HostCommands.Invocation) async throws -> Int32 {
        let terminal = session.terminal
        let process = Task {
            await withTaskCancellationHandler {
                await session.process.termination
            } onCancel: {
                session.process.cancel()
                terminal.close()
            }
        }
        let input = Task {
            do {
                while let data = try await invocation.standardInput.read() {
                    await terminal.write(data)
                }
            } catch is CancellationError {
                return
            } catch {
                process.cancel()
                throw error
            }
        }
        let output = Task {
            do {
                while let data = await terminal.read() {
                    try await invocation.standardOutput.write(data)
                }
            } catch {
                process.cancel()
                throw error
            }
        }
        let resizes = Task {
            for await size in invocation.terminalResizes {
                terminal.resize(size)
            }
        }
        return try await withTaskCancellationHandler {
            let termination = await process.value
            terminal.close()
            input.cancel()
            resizes.cancel()
            let inputResult = await input.result
            try await output.value
            try inputResult.get()
            return termination.exitStatus
        } onCancel: {
            process.cancel()
            input.cancel()
            output.cancel()
        }
    }
}
