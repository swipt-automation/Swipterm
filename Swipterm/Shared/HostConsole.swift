import Foundation
import SwiptermKit

nonisolated extension HostCommands.Invocation {
    /// Shows `console` until `operation` ends, and cancels the operation on Control-C.
    func show<Success: Sendable>(
        _ console: ConsoleBuffer,
        during operation: @escaping @Sendable () async throws -> Success
    ) async throws -> Success {
        let terminalSize = try await enableRawTerminal()
        let (output, continuation) = AsyncStream.makeStream(of: Data.self)
        await MainActor.run {
            if let terminalSize {
                console.resize(columns: terminalSize.columns)
            }
            _ = console.subscribe(showsProgress: terminalSize != nil) { continuation.yield($0) }
        }
        let writer = Task {
            for await chunk in output {
                try? await standardOutput.write(chunk)
            }
        }
        let task = Task { try await operation() }
        let terminal = Task {
            guard terminalSize != nil else { return }
            async let resizing: Void = {
                for await size in terminalResizes {
                    await console.resize(columns: size.columns)
                }
            }()
            while let input = try? await standardInput.read() {
                if input.contains(0x03) {
                    task.cancel()
                }
            }
            await resizing
        }
        let result = await withTaskCancellationHandler {
            await task.result
        } onCancel: {
            task.cancel()
        }
        terminal.cancel()
        continuation.finish()
        await writer.value
        return try result.get()
    }
}
