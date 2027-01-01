import Foundation
import SwiptermKit
#if os(iOS)
    import SwiftUI

    private struct AppServicesEnvironmentKey: EnvironmentKey {
        static var defaultValue: AppServices? { nil }
    }

    extension EnvironmentValues {
        var appServices: AppServices {
            get {
                if let services = self[AppServicesEnvironmentKey.self] ?? AppServices.shared {
                    return services
                }
                preconditionFailure("AppServices missing from SwiftUI environment")
            }
            set { self[AppServicesEnvironmentKey.self] = newValue }
        }
    }
#endif

nonisolated enum OperationOrigin: String, Codable, Sendable {
    case gui
    case guest
    case host
    case task
}

nonisolated enum OperationOutputFormat: Sendable {
    case text
    case json
}

nonisolated struct OperationTextContext: Sendable {
    let displayPath: @Sendable (String) -> String

    init(displayPath: @escaping @Sendable (String) -> String = { $0 }) {
        self.displayPath = displayPath
    }

    init(invocation: HostCommands.Invocation?) {
        if let invocation {
            displayPath = { invocation.displayPath($0) }
        } else {
            displayPath = { $0 }
        }
    }
}

nonisolated protocol OperationOutput: Encodable, Sendable {
    var exitStatus: Int32 { get }
    var writesFormattedOutput: Bool { get }
    var appendsTrailingNewlineInTextMode: Bool { get }
    func renderText(context: OperationTextContext) -> String
}

nonisolated extension OperationOutput {
    var exitStatus: Int32 { 0 }
    var writesFormattedOutput: Bool { true }
    var appendsTrailingNewlineInTextMode: Bool { true }
}

nonisolated struct EmptyInput: Sendable, Equatable {
    init() {}
}

nonisolated struct EmptyOutput: OperationOutput, Equatable {
    init() {}

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode([String: String]())
    }

    func renderText(context _: OperationTextContext) -> String {
        ""
    }
}

nonisolated struct TextOutput: OperationOutput, Equatable {
    let text: String
    var appendsTrailingNewlineInTextMode = true

    init(_ text: String, appendsTrailingNewline: Bool = true) {
        self.text = text
        appendsTrailingNewlineInTextMode = appendsTrailingNewline
    }

    func renderText(context _: OperationTextContext) -> String {
        text
    }
}

nonisolated struct RawExitOutput: OperationOutput, Equatable {
    let exitStatus: Int32

    init(status: Int32 = 0) {
        exitStatus = status
    }

    var writesFormattedOutput: Bool {
        false
    }

    func renderText(context _: OperationTextContext) -> String {
        ""
    }
}

nonisolated struct OperationContext: Sendable {
    let services: AppServices
    let origin: OperationOrigin
    let prompt: any PromptChannel
    let invocation: HostCommands.Invocation?
    let outputFormat: OperationOutputFormat

    static func encodeJSONLine<Value: Encodable>(_ value: Value) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    func span<Result>(
        _ name: String,
        layer: String? = nil,
        inputs: [TraceAttribute] = [],
        targets: [TraceTarget] = [],
        _ body: () async throws -> Result
    ) async rethrows -> Result {
        try await Trace.span(name, layer: layer, inputs: inputs, targets: targets, body)
    }

    func decision(_ branch: String, outcome: String, inputs: [TraceAttribute] = []) {
        Trace.decision(branch, outcome: outcome, inputs: inputs)
    }

    func target(_ kind: String, id: String, name: String? = nil) {
        Trace.target(kind, id: id, name: name)
    }

    func input(_ key: String, _ value: TraceValue) {
        Trace.input(key, value)
    }

    func emit<Item: Encodable & Sendable>(_ item: Item, text: String) async throws {
        guard let invocation else { return }
        switch outputFormat {
        case .json:
            try await invocation.standardOutput.write(Self.encodeJSONLine(item))
        case .text:
            let line = text.hasSuffix("\n") ? text : text + "\n"
            try await invocation.standardOutput.write(Data(line.utf8))
        }
    }

    func requireActiveContainer(platform requiredPlatform: ContainerPlatform? = nil) async throws -> Container {
        try await span("precondition.active_container", layer: "precondition") {
            let active = await MainActor.run { services.containers.activeContainer }
            guard let active else {
                decision("active_container", outcome: "none")
                throw ContainerError.noMachine
            }
            target("container", id: active.id, name: active.metadata.name)
            if let requiredPlatform, active.metadata.platform != requiredPlatform {
                decision("container_platform", outcome: active.metadata.platform.rawValue, inputs: [
                    TraceAttribute("required", .string(requiredPlatform.rawValue)),
                ])
                throw OperationError(
                    .unsupportedPlatform,
                    "this operation requires a \(requiredPlatform.displayName) container (active: \(active.metadata.platform.displayName))"
                )
            }
            decision("active_container", outcome: active.metadata.platform.rawValue)
            return active
        }
    }

    func requireRunningRuntime() async throws -> any ContainerRuntime {
        try await span("precondition.running_runtime", layer: "precondition") {
            try await services.system.bootedRuntime()
        }
    }

    func requireLinuxRuntime() async throws -> LinuxRuntime {
        let runtime = try await requireRunningRuntime()
        guard let linux = runtime.linux else {
            decision("runtime_platform", outcome: runtime.platform.rawValue)
            throw OperationError(.unsupportedPlatform, "this operation requires a running Linux container")
        }
        decision("runtime_platform", outcome: "linux")
        return linux
    }

    #if DEBUG || SIDELOAD
        func requireMacOSRuntime() async throws -> DarwinContainerRuntime {
            let runtime = try await requireRunningRuntime()
            guard let darwin = runtime as? DarwinContainerRuntime else {
                decision("runtime_platform", outcome: runtime.platform.rawValue)
                throw OperationError(.unsupportedPlatform, "this operation requires a running macOS container")
            }
            decision("runtime_platform", outcome: "macos")
            return darwin
        }
    #endif
}

nonisolated protocol AppOperation: Sendable {
    associatedtype Input: Sendable = EmptyInput
    associatedtype Output: OperationOutput = EmptyOutput
    associatedtype Failure: OperationFailure = OperationError

    static var id: String { get }
    static var cli: CLICommandSpec? { get }
    static var recordsTrace: Bool { get }

    static func traceInputs(for input: Input) -> [TraceAttribute]
    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input
    static func perform(_ input: Input, context: OperationContext) async throws -> Output
}

nonisolated extension AppOperation {
    static var cli: CLICommandSpec? { nil }
    static var recordsTrace: Bool { true }
    static func traceInputs(for _: Input) -> [TraceAttribute] { [] }
    static func parseInput(_: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        throw OperationError(.internalError, "\(id) has no CLI parser")
    }
}

nonisolated extension AppOperation where Input == EmptyInput {
    static func parseInput(_: ParsedCommand, context _: OperationParseContext) async throws -> EmptyInput {
        EmptyInput()
    }
}
