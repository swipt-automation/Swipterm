import Foundation
import SwiptermKit

nonisolated enum USBOperations {
    static var supportsExport: Bool {
        #if DEBUG || SIDELOAD
            USBHelper.isAvailable
        #else
            false
        #endif
    }

    static func registerAll(on registry: OperationRegistry) {
        registry.registerGroup(CLIGroupSpec(
            path: ["usb"],
            summary: "Manage USB devices",
            defaultSubcommand: "list"
        ))
        registry.register(USBListOperation.self)
        registry.register(USBAttachOperation.self)
        registry.register(USBDetachOperation.self)
        #if DEBUG || SIDELOAD
            if supportsExport {
                registry.register(USBExportOperation.self)
                registry.register(USBUnexportOperation.self)
                registry.registerGroup(CLIGroupSpec(
                    path: ["usb", "export-server"],
                    aliases: ["daemon"],
                    summary: "Manage local USB/IP export server",
                    defaultSubcommand: "status"
                ))
                registry.register(USBExportServerStatusOperation.self)
                registry.register(USBExportServerEnableOperation.self)
                registry.register(USBExportServerDisableOperation.self)
                registry.register(USBExportServerPortOperation.self)
            }
        #endif

        registry.registerGroup(CLIGroupSpec(
            path: ["usb", "server"],
            aliases: ["servers"],
            summary: "Manage USB/IP servers",
            defaultSubcommand: "list"
        ))
        registry.register(USBServerListOperation.self)
        registry.register(USBServerAddOperation.self)
        registry.register(USBServerRemoveOperation.self)
        registry.register(USBServerStartOperation.self)
        registry.register(USBServerStopOperation.self)
        registry.register(USBServerReconnectOperation.self)
    }

    static func stateText(_ entry: USBMonitor.Entry) -> String {
        if entry.isAttached {
            "attached"
        } else if let failure = entry.failure {
            "failed (\(failure))"
        } else if entry.isExported {
            "exported"
        } else if entry.device.isBusy {
            "in-use"
        } else {
            "not attached"
        }
    }

    static func renderDeviceTable(_ entries: [USBDeviceSummary]) -> String {
        guard !entries.isEmpty else { return "" }
        var rows = [["ID", "NAME", "SOURCE", "STATE"]]
        for entry in entries {
            rows.append([
                entry.hardwareID,
                entry.name ?? "-",
                entry.source,
                entry.state == "not attached" ? "" : entry.state,
            ])
        }
        return HostCommands.table(rows)
    }

    @MainActor
    static func makeDeviceSummary(_ entry: USBMonitor.Entry) -> USBDeviceSummary {
        USBDeviceSummary(
            hardwareID: entry.device.hardwareID,
            vendorID: entry.device.vendorID,
            productID: entry.device.productID,
            name: entry.device.name,
            serial: entry.device.serial,
            busID: entry.device.busID,
            source: entry.device.source.address ?? "local",
            isBusy: entry.device.isBusy,
            isAttached: entry.isAttached,
            isExported: entry.isExported,
            failure: entry.failure,
            state: stateText(entry)
        )
    }

    @MainActor
    static func resolveDevice(
        matching selector: String,
        in monitor: USBMonitor,
        requiresExportHelper: Bool = false,
        where isCandidate: (USBMonitor.Entry) -> Bool
    ) throws -> USBDevice {
        if monitor.deviceLoadFailure != nil {
            try monitor.loadDevices()
        }
        #if DEBUG || SIDELOAD
            if requiresExportHelper, let failure = monitor.helperFailure {
                throw failure
            }
        #endif
        let entries = monitor.entries
        let matchers: [(USBDevice) -> Bool] = [
            { $0.hardwareID == selector.lowercased() },
            { $0.serial == selector },
            { $0.name == selector },
        ]
        guard let matches = matchers.lazy.map({ matcher in entries.filter { matcher($0.device) } }).first(where: { !$0.isEmpty }) else {
            if let failure = monitor.discoveryFailure {
                throw failure
            }
            throw OperationError(.notFound, "no such device: \(selector)")
        }
        let candidates = matches.filter(isCandidate)
        switch candidates.count {
        case 1:
            return candidates[0].device
        case 0:
            throw OperationError(.invalidState, "device is \(stateText(matches[0])): \(selector)")
        default:
            let table = renderDeviceTable(candidates.map(makeDeviceSummary))
            throw OperationError(.ambiguous, "ambiguous device: \(selector)\n\(table)")
        }
    }

    static func completeDevices(
        in context: CLICompletionContext,
        where filter: @escaping @Sendable (USBMonitor.Entry) -> Bool
    ) async -> [(value: String, description: String)] {
        let candidates = await MainActor.run {
            context.services.system.usb.entries
                .filter(filter)
                .map { ($0.device.hardwareID, $0.device.name ?? $0.device.source.address ?? "") }
        }
        return candidates.filter { $0.0.hasPrefix(context.current) }
    }

    static func completeServers(
        in context: CLICompletionContext,
        where filter: @escaping @Sendable (USBStore.Server) -> Bool = { _ in true }
    ) async -> [(value: String, description: String)] {
        let addresses = await MainActor.run {
            context.services.system.usb.servers
                .filter(filter)
                .map { ($0.address, $0.isEnabled ? "Enabled" : "Disabled") }
        }
        return addresses.filter { $0.0.hasPrefix(context.current) }
    }
}

nonisolated struct USBDeviceSummary: Codable, Sendable, Equatable {
    let hardwareID: String
    let vendorID: UInt16
    let productID: UInt16
    let name: String?
    let serial: String?
    let busID: String
    let source: String
    let isBusy: Bool
    let isAttached: Bool
    let isExported: Bool
    let failure: String?
    let state: String
}

nonisolated struct USBListOperation: AppOperation {
    static let id = "usb.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "list"],
        aliases: ["ls"],
        summary: "List USB devices"
    )

    struct Output: OperationOutput {
        let devices: [USBDeviceSummary]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(devices)
        }

        func renderText(context _: OperationTextContext) -> String {
            USBOperations.renderDeviceTable(devices)
        }
    }

    static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
        let list = try await MainActor.run {
            let usb = context.services.system.usb
            if usb.deviceLoadFailure != nil {
                try usb.loadDevices()
            }
            let entries = usb.entries
            if entries.isEmpty, let failure = usb.discoveryFailure {
                throw failure
            }
            return entries.map(USBOperations.makeDeviceSummary)
        }
        return Output(devices: list)
    }
}

nonisolated struct USBAttachOperation: AppOperation {
    static let id = "usb.attach"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "attach"],
        summary: "Attach a device to the container",
        arguments: [
            CLIArgument("device", description: "Hardware ID, serial, or name", completion: .dynamic { context in
                await USBOperations.completeDevices(in: context) { !$0.isAttached }
            }),
        ]
    )

    enum Target: Sendable {
        case selector(String)
        case device(USBDevice)

        var label: String {
            switch self {
            case let .selector(value): value
            case let .device(device): device.hardwareID
            }
        }
    }

    struct Input: Sendable {
        let target: Target
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("device", .string(input.target.label))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(target: .selector(parsed.requiredPositional(0, name: "device")))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        let device: USBDevice = try await MainActor.run {
            switch input.target {
            case let .device(explicit):
                return explicit
            case let .selector(selector):
                return try USBOperations.resolveDevice(matching: selector, in: context.services.system.usb) { !$0.isAttached }
            }
        }
        context.target("usb_device", id: device.hardwareID, name: device.name)
        try await context.services.system.usb.attach(device)
        return EmptyOutput()
    }
}

nonisolated struct USBDetachOperation: AppOperation {
    static let id = "usb.detach"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "detach"],
        summary: "Detach a device from the container",
        arguments: [
            CLIArgument("device", description: "Hardware ID, serial, or name", completion: .dynamic { context in
                await USBOperations.completeDevices(in: context) { $0.isAttached }
            }),
        ]
    )

    typealias Input = USBAttachOperation.Input

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("device", .string(input.target.label))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(target: .selector(parsed.requiredPositional(0, name: "device")))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        let task = try await MainActor.run {
            let usb = context.services.system.usb
            let device: USBDevice = switch input.target {
            case let .device(explicit):
                explicit
            case let .selector(selector):
                try USBOperations.resolveDevice(matching: selector, in: usb) { $0.isAttached }
            }
            context.target("usb_device", id: device.hardwareID, name: device.name)
            return usb.detach(device)
        }
        try await task.value
        return EmptyOutput()
    }
}

#if DEBUG || SIDELOAD
    nonisolated struct USBExportOperation: AppOperation {
        static let id = "usb.export"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["usb", "export"],
            summary: "Export a local device over USB/IP",
            options: [
                CLIOption(short: "e", long: "enable", kind: .flag, description: "Enable the local USB/IP server if disabled"),
            ],
            arguments: [
                CLIArgument("device", description: "Hardware ID, serial, or name", completion: .dynamic { context in
                    await USBOperations.completeDevices(in: context) { $0.device.source == .local && !$0.isExported }
                }),
            ]
        )

        struct Input: Sendable {
            let target: USBAttachOperation.Target
            var enableServer = false
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            [
                TraceAttribute("device", .string(input.target.label)),
                TraceAttribute("enable_server", .bool(input.enableServer)),
            ]
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(
                target: .selector(parsed.requiredPositional(0, name: "device")),
                enableServer: parsed.flag("enable")
            )
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
            let device: USBDevice = try await MainActor.run {
                let usb = context.services.system.usb
                if input.enableServer, !usb.isExportEnabled {
                    context.decision("auto_enable_export_server", outcome: "true")
                    try usb.setExportEnabled(true)
                }
                guard usb.isExportEnabled else {
                    throw OperationError(
                        .missingPrecondition,
                        "USB/IP server is disabled (enable it with 'swipterm usb export-server on' or pass --enable)"
                    )
                }
                switch input.target {
                case let .device(explicit):
                    return explicit
                case let .selector(selector):
                    return try USBOperations.resolveDevice(
                        matching: selector,
                        in: usb,
                        requiresExportHelper: true
                    ) { $0.device.source == .local && !$0.isExported }
                }
            }
            context.target("usb_device", id: device.hardwareID, name: device.name)
            try await context.services.system.usb.setExported(device, true)
            return EmptyOutput()
        }
    }

    nonisolated struct USBUnexportOperation: AppOperation {
        static let id = "usb.unexport"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["usb", "unexport"],
            summary: "Stop exporting a device over USB/IP",
            arguments: [
                CLIArgument("device", description: "Hardware ID, serial, or name", completion: .dynamic { context in
                    await USBOperations.completeDevices(in: context) { $0.isExported }
                }),
            ]
        )

        typealias Input = USBAttachOperation.Input

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            [TraceAttribute("device", .string(input.target.label))]
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(target: .selector(parsed.requiredPositional(0, name: "device")))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
            let device: USBDevice = try await MainActor.run {
                let usb = context.services.system.usb
                switch input.target {
                case let .device(explicit):
                    return explicit
                case let .selector(selector):
                    return try USBOperations.resolveDevice(
                        matching: selector,
                        in: usb,
                        requiresExportHelper: true
                    ) { $0.isExported }
                }
            }
            context.target("usb_device", id: device.hardwareID, name: device.name)
            try await context.services.system.usb.setExported(device, false)
            return EmptyOutput()
        }
    }

    nonisolated struct USBExportServerStatus: OperationOutput, Equatable {
        let isAvailable: Bool
        let isEnabled: Bool
        let port: UInt16
        let exportedDevices: [String]
        let failure: String?

        func renderText(context _: OperationTextContext) -> String {
            var lines = [
                "status: \(isEnabled ? "enabled" : "disabled")",
                "port: \(port)",
            ]
            if !exportedDevices.isEmpty {
                lines.append("exported: \(exportedDevices.joined(separator: ", "))")
            }
            if let failure {
                lines.append("error: \(failure)")
            }
            return lines.joined(separator: "\n")
        }

        @MainActor
        static func capture(from usb: USBMonitor) -> USBExportServerStatus {
            USBExportServerStatus(
                isAvailable: usb.canExport,
                isEnabled: usb.isExportEnabled,
                port: usb.exportPort,
                exportedDevices: usb.entries.filter(\.isExported).map { $0.device.hardwareID },
                failure: (usb.helperFailure ?? usb.exportFailure)?.diagnosticMessage
            )
        }
    }

    nonisolated struct USBExportServerStatusOperation: AppOperation {
        static let id = "usb.export_server.status"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["usb", "export-server", "status"],
            summary: "Show local USB/IP export server status"
        )

        static func perform(_: EmptyInput, context: OperationContext) async throws -> USBExportServerStatus {
            await MainActor.run {
                USBExportServerStatus.capture(from: context.services.system.usb)
            }
        }
    }

    nonisolated struct USBExportServerEnableOperation: AppOperation {
        static let id = "usb.export_server.enable"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["usb", "export-server", "on"],
            aliases: ["enable", "start"],
            summary: "Enable the local USB/IP export server",
            options: [
                CLIOption(short: "p", long: "port", kind: .value(placeholder: "<port>"), description: "TCP port from 1 to 65535"),
            ]
        )

        struct Input: Sendable {
            var port: UInt16?
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            if let port = input.port {
                return [TraceAttribute("port", .int(Int64(port)))]
            }
            return []
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            if let rawPort = parsed.value("port") {
                guard let port = UInt16(rawPort), port != 0 else {
                    throw OperationError(.invalidArgument, "port must be from 1 to 65535: \(rawPort)")
                }
                return Input(port: port)
            }
            return Input()
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> USBExportServerStatus {
            try await MainActor.run {
                let usb = context.services.system.usb
                if let port = input.port {
                    try usb.setExportPort(port)
                }
                try usb.setExportEnabled(true)
                return USBExportServerStatus.capture(from: usb)
            }
        }
    }

    nonisolated struct USBExportServerDisableOperation: AppOperation {
        static let id = "usb.export_server.disable"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["usb", "export-server", "off"],
            aliases: ["disable", "stop"],
            summary: "Disable the local USB/IP export server"
        )

        static func perform(_: EmptyInput, context: OperationContext) async throws -> USBExportServerStatus {
            try await MainActor.run {
                let usb = context.services.system.usb
                try usb.setExportEnabled(false)
                return USBExportServerStatus.capture(from: usb)
            }
        }
    }

    nonisolated struct USBExportServerPortOperation: AppOperation {
        static let id = "usb.export_server.port"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["usb", "export-server", "port"],
            summary: "Show or set the local USB/IP export server port",
            arguments: [
                CLIArgument("port", description: "TCP port from 1 to 65535", multiplicity: .optional),
            ]
        )

        struct Input: Sendable {
            let port: UInt16?
        }

        struct Output: OperationOutput, Equatable {
            let port: UInt16

            func renderText(context _: OperationTextContext) -> String {
                String(port)
            }
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            if let port = input.port {
                return [TraceAttribute("port", .int(Int64(port)))]
            }
            return []
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            guard let raw = parsed.optionalPositional(0) else {
                return Input(port: nil)
            }
            guard let port = UInt16(raw), port != 0 else {
                throw OperationError(.invalidArgument, "port must be from 1 to 65535: \(raw)")
            }
            return Input(port: port)
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            try await MainActor.run {
                let usb = context.services.system.usb
                if let port = input.port {
                    try usb.setExportPort(port)
                }
                return Output(port: usb.exportPort)
            }
        }
    }
#endif

nonisolated struct USBServerSummary: Codable, Sendable, Equatable {
    let address: String
    let isEnabled: Bool
    let isConnected: Bool
    let deviceCount: Int
    let failure: String?
}

nonisolated struct USBServerListOperation: AppOperation {
    static let id = "usb.server.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "server", "list"],
        aliases: ["ls"],
        summary: "List USB/IP servers"
    )

    struct Output: OperationOutput {
        let servers: [USBServerSummary]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(servers)
        }

        func renderText(context _: OperationTextContext) -> String {
            servers.map { server in
                guard server.isEnabled else { return "\(server.address)  disabled" }
                return server.failure.map { "\(server.address)  failed (\($0))" } ?? server.address
            }.joined(separator: "\n")
        }
    }

    static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
        let list = await MainActor.run {
            let usb = context.services.system.usb
            let counts = Dictionary(grouping: usb.entries, by: { $0.device.source }).mapValues(\.count)
            return usb.servers.map { server in
                let status = usb.serverStatus[server.address]
                return USBServerSummary(
                    address: server.address,
                    isEnabled: server.isEnabled,
                    isConnected: server.isEnabled && status?.isConnected == true,
                    deviceCount: counts[.server(server.address), default: 0],
                    failure: server.isEnabled ? status?.failure : nil
                )
            }
        }
        return Output(servers: list)
    }
}

nonisolated struct USBServerAddOperation: AppOperation {
    static let id = "usb.server.add"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "server", "add"],
        summary: "Add a USB/IP server",
        arguments: [
            CLIArgument("address", description: "Host or host:port"),
        ]
    )

    struct Input: Sendable {
        let address: String
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("address", .string(input.address))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(address: parsed.requiredPositional(0, name: "address"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        _ = try await context.services.system.usb.addServer(input.address)
        return EmptyOutput()
    }
}

nonisolated struct USBServerRemoveOperation: AppOperation {
    static let id = "usb.server.remove"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "server", "remove"],
        aliases: ["rm", "delete"],
        summary: "Remove a USB/IP server",
        arguments: [
            CLIArgument("address", description: "Server address", completion: .dynamic { context in
                await USBOperations.completeServers(in: context)
            }),
        ]
    )

    struct Input: Sendable {
        let address: String
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("address", .string(input.address))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(address: parsed.requiredPositional(0, name: "address"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        let normalized = try await MainActor.run {
            try context.services.system.usb.resolveServerAddress(input.address)
        }
        try await context.services.system.usb.removeServer(normalized)
        return EmptyOutput()
    }
}

nonisolated struct USBServerStartOperation: AppOperation {
    static let id = "usb.server.start"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "server", "start"],
        aliases: ["enable", "on"],
        summary: "Enable and connect to a USB/IP server",
        arguments: [
            CLIArgument("address", description: "Server address", completion: .dynamic { context in
                await USBOperations.completeServers(in: context) { !$0.isEnabled }
            }),
        ]
    )

    struct Input: Sendable {
        let address: String
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("address", .string(input.address))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(address: parsed.requiredPositional(0, name: "address"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        let normalized = try await MainActor.run {
            try context.services.system.usb.resolveServerAddress(input.address)
        }
        try await context.services.system.usb.setServerEnabled(normalized, true)
        return EmptyOutput()
    }
}

nonisolated struct USBServerStopOperation: AppOperation {
    static let id = "usb.server.stop"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "server", "stop"],
        aliases: ["disable", "off"],
        summary: "Disable and disconnect from a USB/IP server",
        arguments: [
            CLIArgument("address", description: "Server address", completion: .dynamic { context in
                await USBOperations.completeServers(in: context) { $0.isEnabled }
            }),
        ]
    )

    struct Input: Sendable {
        let address: String
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("address", .string(input.address))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(address: parsed.requiredPositional(0, name: "address"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        let normalized = try await MainActor.run {
            try context.services.system.usb.resolveServerAddress(input.address)
        }
        try await context.services.system.usb.setServerEnabled(normalized, false)
        return EmptyOutput()
    }
}

nonisolated struct USBServerReconnectOperation: AppOperation {
    static let id = "usb.server.reconnect"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["usb", "server", "reconnect"],
        aliases: ["retry"],
        summary: "Reconnect to a USB/IP server",
        arguments: [
            CLIArgument("address", description: "Server address", completion: .dynamic { context in
                await USBOperations.completeServers(in: context)
            }),
        ]
    )

    struct Input: Sendable {
        let address: String
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("address", .string(input.address))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        try Input(address: parsed.requiredPositional(0, name: "address"))
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        let normalized = try await MainActor.run {
            try context.services.system.usb.resolveServerAddress(input.address)
        }
        try await context.services.system.usb.reconnectServer(normalized)
        return EmptyOutput()
    }
}

nonisolated struct USBLoadDevicesOperation: AppOperation {
    static let id = "usb.load_devices"

    static func perform(_: EmptyInput, context: OperationContext) async throws -> EmptyOutput {
        try await MainActor.run {
            try context.services.system.usb.loadDevices()
        }
        return EmptyOutput()
    }
}

nonisolated struct USBMarkSeenOperation: AppOperation {
    static let id = "usb.mark_seen"
    static let recordsTrace = false

    struct Output: OperationOutput, Equatable {
        let failures: [String]

        func renderText(context _: OperationTextContext) -> String {
            failures.joined(separator: "\n")
        }
    }

    static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
        let failures = await MainActor.run {
            context.services.system.usb.markDevicesSeen()
        }
        return Output(failures: failures)
    }
}
