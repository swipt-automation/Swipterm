#if JAILBREAK || DEBUG || os(macOS)
    import Foundation
    import os
    import SwiptermKit

    final class CommandLineServer {
        nonisolated static let bundleIdentifier: String = {
            #if JAILBREAK
                return CommandLineConnection.bundleIdentifier
            #else
                return Bundle.main.bundleIdentifier ?? "io.nekohasekai.swipterm"
            #endif
        }()

        private nonisolated static let logger = Logger(subsystem: bundleIdentifier, category: "command-line")

        private let services: AppServices
        #if JAILBREAK || os(macOS)
            private var unixListener: (any DispatchSourceRead)?
        #endif
        #if DEBUG
            private var remoteServer: RemoteCommandServer?
        #endif

        init(services: AppServices) throws {
            self.services = services
            #if os(macOS)
                try startUnixListener()
            #elseif JAILBREAK
                do {
                    try startUnixListener()
                } catch {
                    AlertState.report(String(localized: "Command Line Error"), error: error)
                }
            #endif
            #if DEBUG
                do {
                    remoteServer = try RemoteCommandServer(services: services)
                } catch {
                    AlertState.report(String(localized: "Command Line Error"), error: error)
                }
            #endif
        }

        #if JAILBREAK || os(macOS)
            private func startUnixListener() throws {
                let descriptor = try CommandLineConnection.listen()
                let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: .global())
                source.setEventHandler { @Sendable [self] in
                    let connection = accept(descriptor, nil, nil)
                    guard connection >= 0 else {
                        if errno != EINTR, errno != EAGAIN, errno != ECONNABORTED {
                            let code = errno
                            Self.logger.error("accept: \(POSIXError.message(code), privacy: .public)")
                        }
                        return
                    }
                    DispatchQueue.global().async {
                        do {
                            try CommandLineConnection.configure(connection)
                            let (request, descriptors) = try CommandLineConnection.receive(from: connection)
                            Task { await self.serveUnix(request, descriptors: descriptors, over: connection) }
                        } catch {
                            Self.logger.error("receive request: \(error.diagnosticMessage, privacy: .public)")
                            close(connection)
                        }
                    }
                }
                source.activate()
                unixListener = source
            }

            private nonisolated func serveUnix(
                _ request: CommandLineRequest,
                descriptors: StandardDescriptors,
                over connection: Int32
            ) async {
                let (resizes, resizeContinuation) = AsyncStream.makeStream(
                    of: TerminalSize.self,
                    bufferingPolicy: .bufferingNewest(1)
                )
                let invocation = HostCommands.Invocation(
                    arguments: request.arguments,
                    environment: request.environment,
                    workingDirectory: request.workingDirectory,
                    descriptors: descriptors,
                    terminalResizes: resizes
                )
                let services = services
                let command = Task {
                    await services.location.withBackgroundAssertion {
                        await services.runCommand(invocation)
                    }
                }
                let events = PipeReader(fileDescriptor: connection)
                let monitor = Task {
                    do {
                        while try await events.read() != nil {
                            guard isatty(descriptors.input) != 0 else { continue }
                            try resizeContinuation.yield(TerminalSize(of: descriptors.input))
                        }
                    } catch POSIXError.ECONNRESET {
                    } catch {
                        await invocation.standardError.report(error, for: "swipterm")
                    }
                    command.cancel()
                }
                let status = await command.value
                do {
                    try CommandLineConnection.send(status: status, over: connection)
                } catch POSIXError.EPIPE, POSIXError.ECONNRESET {
                } catch {
                    Self.logger.error("send status: \(error.diagnosticMessage, privacy: .public)")
                }
                events.close()
                await monitor.value
                resizeContinuation.finish()
                invocation.standardInput.close()
                invocation.standardOutput.close()
                invocation.standardError.close()
            }
        #endif
    }
#endif
