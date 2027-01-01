#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermDarwin
    import SwiptermKit
    #if os(iOS)
        import SwipDebugKit
    #endif

    nonisolated enum DeviceOperations {
        static func registerAll(on registry: OperationRegistry) {
            registry.registerGroup(CLIGroupSpec(
                path: ["device"],
                aliases: ["devices"],
                summary: "Manage paired Apple devices",
                defaultSubcommand: "list"
            ))
            registry.register(DeviceListOperation.self)
            registry.register(DeviceSelfOperation.self)
            registry.register(DevicePairOperation.self)
            registry.register(DeviceUnpairOperation.self)
            registry.register(DeviceBeaconOperation.self)
            registry.register(DeviceImportOperation.self)
            registry.register(DeviceExportOperation.self)
            registry.register(DeviceRegisterOperation.self)
        }

        fileprivate static func completeDevices(
            in context: CLICompletionContext,
            includeSelfKeyword: Bool = false,
            where predicate: @escaping @Sendable (ManagedDevice) -> Bool
        ) async -> [(value: String, description: String)] {
            let items = await MainActor.run {
                context.services.devices.devices
                    .filter(predicate)
                    .map { ($0.udid, $0.name) }
            }
            let all = (includeSelfKeyword ? [("self", "This device")] : []) + items
            return all.filter { $0.0.localizedCaseInsensitiveContains(context.current) || context.current.isEmpty }
        }
    }

    nonisolated struct ManagedDevicePayload: Codable, Equatable, Sendable {
        let udid: String
        let name: String
        let model: String?
        let marketingName: String?
        let osVersion: String?
        let transport: String
        let connectionState: String
        let authState: String
        let stateLabel: String
        let isSelf: Bool
        let isWired: Bool
        let isWireless: Bool
        let hasPairingRecord: Bool
        let ddiServicesAvailable: Bool

        init(_ device: ManagedDevice) {
            udid = device.udid
            name = device.name
            model = device.model
            marketingName = device.marketingName
            osVersion = device.osVersion
            transport = if device.isSelf {
                "sameMachine"
            } else if device.isWired {
                "wired"
            } else if device.isWireless {
                "localNetwork"
            } else {
                "-"
            }
            connectionState = device.connectionState.rawValue
            authState = device.authState.rawValue
            stateLabel = switch (device.connectionState, device.authState) {
            case (.connected, _): device.ddiServicesAvailable ? "connected" : "connected (no DDI)"
            case (.available, .authenticated): "available (paired)"
            case (.available, .manualPairingInProgress): "available (pairing)"
            case (.available, .unauthenticated): "available"
            case (.unavailable, _): "unavailable"
            }
            isSelf = device.isSelf
            isWired = device.isWired
            isWireless = device.isWireless
            hasPairingRecord = device.hasPairingRecord
            ddiServicesAvailable = device.ddiServicesAvailable
        }

        static func renderTable(_ devices: [ManagedDevicePayload]) -> String {
            guard !devices.isEmpty else { return "" }
            var rows = [["ID", "NAME", "MODEL", "OS", "TRANSPORT", "STATE"]]
            for device in devices {
                let modelText = if let model = device.model, let marketing = device.marketingName {
                    "\(marketing) (\(model))"
                } else {
                    device.model ?? "-"
                }
                rows.append([
                    device.udid,
                    device.name,
                    modelText,
                    device.osVersion ?? "-",
                    device.transport,
                    device.stateLabel,
                ])
            }
            return HostCommands.table(rows)
        }
    }

    nonisolated struct DeviceListOperation: AppOperation {
        static let id = "device.list"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "list"],
            aliases: ["ls"],
            summary: "List discovered and paired Apple devices"
        )

        struct Output: OperationOutput, Equatable {
            let devices: [ManagedDevicePayload]

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                try container.encode(devices)
            }

            func renderText(context _: OperationTextContext) -> String {
                ManagedDevicePayload.renderTable(devices)
            }
        }

        static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            _ = try? await context.services.devices.identifySelfDevice()
            let list = try await MainActor.run {
                _ = try context.services.devices.requireManager()
                return context.services.devices.devices.map(ManagedDevicePayload.init)
            }
            return Output(devices: list)
        }
    }

    nonisolated struct DeviceSelfStatusPayload: OperationOutput, Equatable {
        let supportsDirectRemoted: Bool
        let supportsSwipDebug: Bool
        let needsSwipDebug: Bool
        let device: ManagedDevicePayload?

        func renderText(context _: OperationTextContext) -> String {
            let mode = if supportsDirectRemoted {
                "direct"
            } else if supportsSwipDebug {
                "swipdebug"
            } else {
                "unsupported"
            }
            var lines = ["mode: \(mode)"]
            if let device {
                lines.append("device: \(device.name) (\(device.udid)) [\(device.stateLabel)]")
            } else if needsSwipDebug {
                lines.append("device: SwipDebug required")
            } else {
                lines.append("device: not found")
            }
            return lines.joined(separator: "\n")
        }
    }

    nonisolated struct DeviceSelfOperation: AppOperation {
        static let id = "device.self"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "self"],
            summary: "Show the status of this device"
        )

        static func perform(_: EmptyInput, context: OperationContext) async throws -> DeviceSelfStatusPayload {
            _ = try await context.requireMacOSRuntime()
            #if os(iOS)
                var needsSwipDebug = false
                do {
                    try await context.services.devices.identifySelfDevice()
                } catch let error as SwipDebugError where error.requiresSetup {
                    needsSwipDebug = true
                }
                let requiresSetup = needsSwipDebug
            #else
                let requiresSetup = false
            #endif
            return try await MainActor.run {
                let store = context.services.devices
                _ = try store.requireManager()
                let supportsSwipDebug = DeviceStore.supportsSelfDeviceViaSwipDebug
                let device = store.selfDevice
                return DeviceSelfStatusPayload(
                    supportsDirectRemoted: DeviceStore.supportsDirectRemoted,
                    supportsSwipDebug: supportsSwipDebug,
                    needsSwipDebug: requiresSetup && device == nil,
                    device: device.map(ManagedDevicePayload.init)
                )
            }
        }
    }

    nonisolated struct DevicePairOperation: AppOperation {
        static let id = "device.pair"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "pair"],
            summary: "Pair with a discovered Apple device",
            arguments: [
                CLIArgument("device", description: "Device UDID or name", completion: .dynamic {
                    await DeviceOperations.completeDevices(in: $0) { !$0.isSelf && $0.authState != .authenticated }
                }),
            ]
        )

        struct Input: Sendable {
            let selector: String
        }

        struct Output: OperationOutput, Equatable {
            let device: ManagedDevicePayload

            func encode(to encoder: any Encoder) throws {
                try device.encode(to: encoder)
            }

            func renderText(context _: OperationTextContext) -> String {
                "Paired with device: \(device.name) (\(device.udid))"
            }
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            [TraceAttribute("device", .string(input.selector))]
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(selector: parsed.requiredPositional(0, name: "device"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let target = try await MainActor.run {
                _ = try context.services.devices.requireManager()
                return try context.services.devices.resolve(input.selector)
            }
            if target.isSelf {
                throw DarwinError(.deviceUnsupported, "The selected device does not support pairing.")
            }
            context.target("device", id: target.udid, name: target.name)
            try await context.services.devices.pair(
                udid: target.udid,
                deviceName: target.name,
                isWired: target.isWired,
                prompt: context.prompt
            )
            let updated = await MainActor.run {
                (try? context.services.devices.resolve(target.udid)) ?? target
            }
            return Output(device: ManagedDevicePayload(updated))
        }
    }

    nonisolated struct DeviceUnpairOperation: AppOperation {
        static let id = "device.unpair"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "unpair"],
            aliases: ["rm", "remove"],
            summary: "Unpair a paired Apple device",
            arguments: [
                CLIArgument("device", description: "Device UDID or name", completion: .dynamic {
                    await DeviceOperations.completeDevices(in: $0) { !$0.isSelf && $0.authState == .authenticated }
                }),
            ]
        )

        struct Input: Sendable {
            let selector: String
        }

        struct Output: OperationOutput, Equatable {
            let udid: String
            let name: String

            func renderText(context _: OperationTextContext) -> String {
                "Device unpaired: \(name) (\(udid))"
            }
        }

        static func traceInputs(for input: Input) -> [TraceAttribute] {
            [TraceAttribute("device", .string(input.selector))]
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(selector: parsed.requiredPositional(0, name: "device"))
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let target = try await MainActor.run {
                _ = try context.services.devices.requireManager()
                return try context.services.devices.resolve(input.selector)
            }
            if target.isSelf, !target.hasPairingRecord {
                throw DarwinError(.deviceUnsupported, "The selected device does not support unpairing.")
            }
            context.target("device", id: target.udid, name: target.name)
            try await context.services.devices.unpair(udid: target.udid)
            return Output(udid: target.udid, name: target.name)
        }
    }

    nonisolated struct DeviceBeaconOperation: AppOperation {
        static let id = "device.beacon"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "beacon"],
            summary: "Advertise for wireless pairing and display the pairing code"
        )

        private struct PINEventPayload: Encodable, Sendable {
            let event = "pin"
            let pin: String
            let deviceName: String
        }

        struct Output: OperationOutput, Equatable {
            let pairedDevice: ManagedDevicePayload?

            func renderText(context _: OperationTextContext) -> String {
                guard let pairedDevice else { return "" }
                return "Paired with device: \(pairedDevice.name) (\(pairedDevice.udid))"
            }
        }

        static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let stream = try await MainActor.run {
                try context.services.devices.startBeaconing()
            }
            try await context.prompt.inform("Waiting to pair.")
            for await event in stream {
                try Task.checkCancellation()
                switch event {
                case let .showPIN(pin, sendingDevice):
                    let sender = sendingDevice.isEmpty ? "device" : sendingDevice
                    try await context.prompt.inform("Enter the code on \"\(sender)\" to complete pairing.")
                    try await context.emit(PINEventPayload(pin: pin, deviceName: sender), text: pin)
                case let .paired(device):
                    return Output(pairedDevice: ManagedDevicePayload(device))
                case let .failed(message):
                    throw DarwinError(.deviceUnavailable, message)
                case .ended:
                    return Output(pairedDevice: nil)
                }
            }
            return Output(pairedDevice: nil)
        }
    }

    nonisolated struct DeviceImportOperation: AppOperation {
        static let id = "device.import"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "import"],
            summary: "Import a device pairing record from a file or stdin",
            arguments: [
                CLIArgument("file", description: "Pairing record file or '-' for stdin", completion: .hostFiles(extensions: ["plist"])),
            ]
        )

        struct Input: Sendable {
            var sourcePath: String?
            var rawData: Data?
        }

        struct Output: OperationOutput, Equatable {
            let device: ManagedDevicePayload

            func encode(to encoder: any Encoder) throws {
                try device.encode(to: encoder)
            }

            func renderText(context _: OperationTextContext) -> String {
                "Imported \(device.name) (\(device.udid))"
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
            let arg = try parsed.requiredPositional(0, name: "file")
            if arg == "-" {
                return Input(sourcePath: "-", rawData: nil)
            }
            return Input(sourcePath: context.invocation.path(arg), rawData: nil)
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let data: Data
            if let raw = input.rawData {
                data = raw
            } else if input.sourcePath == "-" {
                guard let invocation = context.invocation else {
                    throw OperationError(.invalidArgument, "stdin is only available from CLI")
                }
                var buffer = Data()
                while let chunk = try await invocation.standardInput.read() {
                    buffer.append(chunk)
                }
                data = buffer
            } else if let path = input.sourcePath {
                if let invocation = context.invocation {
                    if try await invocation.fileSystem.fileType(at: path) == .directory {
                        throw OperationError(.invalidArgument, "\(path): Is a directory")
                    }
                    data = try await invocation.fileSystem.contents(of: path)
                } else {
                    let url = URL(fileURLWithPath: path)
                    data = try url.withSecurityScopedAccess { try Data(contentsOf: url) }
                }
            } else {
                throw OperationError(.invalidArgument, "missing pairing record input")
            }

            let imported = try await MainActor.run {
                try context.services.devices.importPairingRecord(data)
            }
            return Output(device: ManagedDevicePayload(imported))
        }
    }

    nonisolated struct DeviceExportOperation: AppOperation {
        static let id = "device.export"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "export"],
            summary: "Export a device pairing record to stdout or a file",
            arguments: [
                CLIArgument("device", description: "Paired device UDID or name", completion: .dynamic {
                    await DeviceOperations.completeDevices(in: $0, where: \.hasPairingRecord)
                }),
                CLIArgument("file", description: "Destination file or '-' for stdout", multiplicity: .optional, completion: .hostFiles(extensions: ["plist"])),
            ]
        )

        struct Input: Sendable {
            let selector: String
            var destinationPath: String?
        }

        struct Output: OperationOutput, Equatable {
            let udid: String
            let name: String
            let data: Data
            let wroteToFile: Bool
            let wroteRawToStdout: Bool

            var writesFormattedOutput: Bool {
                !wroteRawToStdout
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(udid, forKey: .udid)
                try container.encode(name, forKey: .name)
                try container.encode(data.base64EncodedString(), forKey: .pairingRecordBase64)
            }

            private enum CodingKeys: String, CodingKey {
                case udid, name, pairingRecordBase64
            }

            func renderText(context _: OperationTextContext) -> String {
                ""
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
            let selector = try parsed.requiredPositional(0, name: "device")
            let rawDest = parsed.optionalPositional(1)
            let resolvedDest = rawDest.map { $0 == "-" ? "-" : context.invocation.path($0) }
            return Input(selector: selector, destinationPath: resolvedDest)
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            let (target, data) = try await MainActor.run {
                let device = try context.services.devices.resolve(input.selector)
                let record = try context.services.devices.exportPairingRecord(udid: device.udid)
                return (device, record)
            }
            if let dest = input.destinationPath, dest != "-" {
                if let invocation = context.invocation {
                    if try await invocation.fileSystem.fileType(at: dest) == .directory {
                        throw OperationError(.invalidArgument, "\(dest): Is a directory")
                    }
                    try await invocation.fileSystem.writeFile(dest, contents: data, permissions: 0o600)
                } else {
                    try data.write(to: URL(fileURLWithPath: dest), options: .atomic)
                }
                return Output(udid: target.udid, name: target.name, data: data, wroteToFile: true, wroteRawToStdout: false)
            }
            if let invocation = context.invocation, context.outputFormat == .text {
                try await invocation.standardOutput.write(data)
                return Output(udid: target.udid, name: target.name, data: data, wroteToFile: false, wroteRawToStdout: true)
            }
            return Output(udid: target.udid, name: target.name, data: data, wroteToFile: false, wroteRawToStdout: false)
        }
    }

    nonisolated struct DeviceRegisterOperation: AppOperation {
        static let id = "device.register"

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["device", "register"],
            summary: "Register a device with an Apple Developer team",
            arguments: [
                CLIArgument("device", description: "Device UDID, name, or 'self'", completion: .dynamic {
                    await DeviceOperations.completeDevices(in: $0, includeSelfKeyword: true) {
                        !$0.isSelf && ($0.authState == .authenticated || $0.isWired)
                    }
                }),
                CLIArgument("account", description: "Signed-in Xcode account", completion: .dynamic {
                    await XcodeOperations.completeAccounts($0)
                }),
                CLIArgument("team", description: "Apple Developer team ID or name"),
            ]
        )

        struct Input: Sendable {
            let device: String
            let account: String
            let team: String
        }

        struct Output: OperationOutput, Equatable {
            let udid: String
            let deviceName: String
            let teamID: String
            let teamName: String

            func renderText(context _: OperationTextContext) -> String {
                "Registered \(deviceName) (\(udid)) with \(teamName)"
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
            try Input(
                device: parsed.requiredPositional(0, name: "device"),
                account: parsed.requiredPositional(1, name: "account"),
                team: parsed.requiredPositional(2, name: "team")
            )
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            _ = try await context.requireMacOSRuntime()
            if input.device == "self" {
                try await context.services.devices.identifySelfDevice()
            }
            let target = try await MainActor.run {
                _ = try context.services.devices.requireManager()
                return try context.services.devices.resolve(input.device, allowSelfKeyword: true)
            }
            guard target.isSelf || target.isWired || target.authState == .authenticated else {
                throw DarwinError(.deviceNotPaired, "Please pair the device or use another device that has been paired.")
            }
            let resolved = try await XcodeOperations.resolveTeam(
                selector: input.team,
                account: input.account,
                store: context.services.xcode
            )
            try await resolved.portal.registerDevice(
                udid: target.udid,
                name: target.name,
                platform: Self.portalPlatform(for: target.model),
                for: resolved.team
            )
            return Output(
                udid: target.udid,
                deviceName: target.name,
                teamID: resolved.team.id,
                teamName: resolved.team.name
            )
        }

        private static func portalPlatform(for model: String?) -> String {
            guard let model else { return "com.apple.platform.iphoneos" }
            if model.hasPrefix("Watch") { return "com.apple.platform.watchos" }
            if model.hasPrefix("AppleTV") { return "com.apple.platform.appletvos" }
            if model.hasPrefix("RealityDevice") { return "com.apple.platform.xros" }
            return "com.apple.platform.iphoneos"
        }
    }
#endif
