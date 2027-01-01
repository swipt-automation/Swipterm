import CoreLocation
import Foundation
import SwiptermKit

nonisolated enum SystemOperations {
    static func registerAll(on registry: OperationRegistry) {
        USBOperations.registerAll(on: registry)
        MountOperations.registerAll(on: registry)
        FileOperations.registerAll(on: registry)
        AppearanceOperations.registerAll(on: registry)
        registry.register(FontBootstrapOperation.self, cli: CLICommandSpec(
            path: ["font", "reload"],
            summary: "Load imported fonts that are not loaded yet"
        ))
        registry.register(USBLoadDevicesOperation.self, cli: CLICommandSpec(
            path: ["usb", "reload"],
            summary: "Reload remembered USB devices and attach them"
        ))
        registry.register(USBMarkSeenOperation.self, cli: CLICommandSpec(
            path: ["usb", "mark-seen"],
            summary: "Mark new USB devices as seen"
        ))

        #if DEBUG || SIDELOAD
            if UnsandboxedPlatform.isActive {
                registry.register(HostCommandOperation.self)
            }
        #endif

        registry.registerGroup(CLIGroupSpec(
            path: ["port"],
            summary: "Manage container port forwarding",
            defaultSubcommand: "list"
        ))
        registry.register(PortListOperation.self)
        registry.register(PortForwardOperation.self)
        registry.register(PortUnforwardOperation.self)

        registry.registerGroup(CLIGroupSpec(
            path: ["power"],
            summary: "Show or reset power usage statistics",
            defaultSubcommand: "status"
        ))
        registry.register(PowerStatusOperation.self)
        registry.register(PowerResetOperation.self)

        registry.register(LocationOperation.self)
        #if os(iOS) && !DEBUG && !SIDELOAD
            registry.register(CaffeinateOperation.self)
        #endif
        registry.register(ReclaimOperation.self)
    }
}

nonisolated enum PortOperations {
    static func parsePortSpec(
        _ spec: String,
        defaultTransport: ContainerPort.TransportProtocol
    ) throws -> ContainerPort {
        let parts = spec.split(separator: "/", omittingEmptySubsequences: false)
        guard (1 ... 2).contains(parts.count),
              let number = UInt16(parts[0]),
              number > 0
        else {
            throw OperationError(.invalidArgument, "invalid port: \(spec)")
        }
        let transport: ContainerPort.TransportProtocol
        if parts.count == 2 {
            switch parts[1].lowercased() {
            case "tcp":
                transport = .tcp
            case "udp":
                transport = .udp
            default:
                throw OperationError(.invalidArgument, "invalid protocol in \(spec): expected tcp or udp")
            }
        } else {
            transport = defaultTransport
        }
        return ContainerPort(transport, number)
    }

    static func completePorts(
        in context: CLICompletionContext,
        forwarded: Bool
    ) async -> [(value: String, description: String)] {
        let used = Set(context.words.dropLast().filter { !$0.hasPrefix("-") })
        let items = await MainActor.run { () -> [(String, String)] in
            var result: [(String, String)] = []
            for port in context.services.system.network.ports {
                let isCurrentlyForwarded = port.isForwarded && port.failure == nil
                guard isCurrentlyForwarded == forwarded else { continue }
                let spec = port.id.transportProtocol == .tcp ? String(port.id.number) : "\(port.id.number)/udp"
                guard !used.contains(spec) else { continue }
                let proc = port.processes.compactMap(\.name).first ?? port.id.transportProtocol.rawValue.uppercased()
                result.append((spec, proc))
            }
            return result
        }
        return items.filter { $0.0.hasPrefix(context.current) }
    }
}

nonisolated struct PortListOperation: AppOperation {
    static let id = "port.list"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["port", "list"],
        aliases: ["ls"],
        summary: "List listening and forwarded ports"
    )

    struct ProcessInfo: Codable, Sendable, Equatable {
        let name: String?
        let address: String
    }

    struct Entry: Codable, Sendable, Equatable {
        let port: UInt16
        let transport: String
        let isForwarded: Bool
        let forwardState: String
        let failure: String?
        let processes: [ProcessInfo]
    }

    struct Output: OperationOutput, Equatable {
        let ports: [Entry]

        func encode(to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(ports)
        }

        func renderText(context _: OperationTextContext) -> String {
            guard !ports.isEmpty else { return "" }
            var rows = [["PORT", "PROTO", "FORWARD", "PROCESS", "ADDRESS"]]
            for entry in ports {
                var names: [String] = []
                var addresses: [String] = []
                for process in entry.processes {
                    let name = process.name ?? "-"
                    if !names.contains(name) {
                        names.append(name)
                    }
                    if !addresses.contains(process.address) {
                        addresses.append(process.address)
                    }
                }
                rows.append([
                    String(entry.port),
                    entry.transport,
                    entry.forwardState,
                    names.isEmpty ? "-" : names.joined(separator: ","),
                    addresses.isEmpty ? "-" : addresses.joined(separator: ","),
                ])
            }
            return HostCommands.table(rows)
        }
    }

    static func perform(_: EmptyInput, context: OperationContext) async throws -> Output {
        let entries = await MainActor.run {
            context.services.system.network.ports.map { entry in
                let proto = entry.id.transportProtocol == .tcp ? "tcp" : "udp"
                let (forwardState, failureText): (String, String?) = switch entry.failure {
                case .addressInUse:
                    ("in-use", "address in use")
                case let .failed(reason):
                    ("failed (\(reason))", reason)
                case nil:
                    (entry.isForwarded ? "yes" : "no", nil)
                case let .some(state):
                    ("failed (\(state))", String(describing: state))
                }
                return Entry(
                    port: entry.id.number,
                    transport: proto,
                    isForwarded: entry.isForwarded && entry.failure == nil,
                    forwardState: forwardState,
                    failure: failureText,
                    processes: entry.processes.map { ProcessInfo(name: $0.name, address: $0.address) }
                )
            }
        }
        return Output(ports: entries)
    }
}

nonisolated struct PortForwardOperation: AppOperation {
    static let id = "port.forward"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["port", "forward"],
        aliases: ["on", "enable"],
        summary: "Forward container ports to the host",
        options: [
            CLIOption(short: "u", long: "udp", kind: .flag, description: "Default to UDP ports"),
            CLIOption(short: "t", long: "tcp", kind: .flag, description: "Default to TCP ports (default)"),
        ],
        arguments: [
            CLIArgument("port[/tcp|/udp]", description: "Port specifications", multiplicity: .oneOrMore, completion: .dynamic { context in
                await PortOperations.completePorts(in: context, forwarded: false)
            }),
        ]
    )

    struct Input: Sendable {
        let ports: [ContainerPort]
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [TraceAttribute("ports", .list(input.ports.map { .string("\($0.number)/\($0.transportProtocol.rawValue)") }))]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        if parsed.flag("udp"), parsed.flag("tcp") {
            throw OperationError(.invalidArgument, "--udp and --tcp cannot be combined")
        }
        let defaultTransport: ContainerPort.TransportProtocol = parsed.flag("udp") ? .udp : .tcp
        let ports = try parsed.positionals.map {
            try PortOperations.parsePortSpec($0, defaultTransport: defaultTransport)
        }
        return Input(ports: ports)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        try await MainActor.run {
            for port in input.ports {
                context.target("port", id: "\(port.number)/\(port.transportProtocol.rawValue)")
                if let failure = context.services.system.network.setForwarding(port, enabled: true) {
                    switch failure {
                    case .addressInUse:
                        throw OperationError(.busy, "port \(port.number)/\(port.transportProtocol.rawValue) is already in use on host")
                    case let .failed(message):
                        throw OperationError(.ioError, "port \(port.number)/\(port.transportProtocol.rawValue): \(message)")
                    default:
                        throw OperationError(.ioError, "port \(port.number)/\(port.transportProtocol.rawValue): \(failure)")
                    }
                }
            }
        }
        return EmptyOutput()
    }
}

nonisolated struct PortUnforwardOperation: AppOperation {
    static let id = "port.unforward"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["port", "unforward"],
        aliases: ["off", "disable"],
        summary: "Stop forwarding container ports",
        options: [
            CLIOption(short: "u", long: "udp", kind: .flag, description: "Default to UDP ports"),
            CLIOption(short: "t", long: "tcp", kind: .flag, description: "Default to TCP ports (default)"),
        ],
        arguments: [
            CLIArgument("port[/tcp|/udp]", description: "Port specifications", multiplicity: .oneOrMore, completion: .dynamic { context in
                await PortOperations.completePorts(in: context, forwarded: true)
            }),
        ]
    )

    typealias Input = PortForwardOperation.Input

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        PortForwardOperation.traceInputs(for: input)
    }

    static func parseInput(_ parsed: ParsedCommand, context: OperationParseContext) async throws -> Input {
        try await PortForwardOperation.parseInput(parsed, context: context)
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> EmptyOutput {
        try await MainActor.run {
            for port in input.ports {
                context.target("port", id: "\(port.number)/\(port.transportProtocol.rawValue)")
                if let failure = context.services.system.network.setForwarding(port, enabled: false) {
                    switch failure {
                    case .addressInUse:
                        throw OperationError(.busy, "port \(port.number)/\(port.transportProtocol.rawValue) is already in use on host")
                    case let .failed(message):
                        throw OperationError(.ioError, "port \(port.number)/\(port.transportProtocol.rawValue): \(message)")
                    default:
                        throw OperationError(.ioError, "port \(port.number)/\(port.transportProtocol.rawValue): \(failure)")
                    }
                }
            }
        }
        return EmptyOutput()
    }
}

nonisolated struct PowerStatusOperation: AppOperation {
    static let id = "power.status"

    private static let ranges: [(value: String, description: String)] = [
        ("24h", "Last 24 hours"),
        ("10d", "Last 10 days"),
    ]

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["power", "status"],
        summary: "Show power usage statistics and time-bucketed breakdown",
        options: [
            CLIOption(
                short: "r",
                long: "range",
                kind: .value(placeholder: "<24h|10d>"),
                description: "Statistics time window (default: 24h)",
                completion: .values(ranges)
            ),
            CLIOption(
                short: "b",
                long: "buckets",
                kind: .flag,
                description: "Include time-bucketed breakdown in text output"
            ),
            CLIOption(
                long: "bucket",
                kind: .value(placeholder: "<index|ISO8601>"),
                description: "Filter process breakdown to a single bucket"
            ),
        ]
    )

    struct Input: Sendable {
        var range: PowerUsageRange = .day
        var showBucketsInText = false
        var selectedBucketStart: Date?
        var selectedBucketSelector: String?
        var flushRuntime = true
    }

    struct BucketEntry: Codable, Sendable, Equatable {
        let index: Int
        let start: Date
        let end: Date
        let totalEnergyNanojoules: UInt64
        let foregroundEnergyNanojoules: UInt64
        let backgroundEnergyNanojoules: UInt64
        let totalMilliwattHours: Double
        let foregroundMilliwattHours: Double
        let backgroundMilliwattHours: Double
    }

    struct ProcessEntry: Codable, Sendable, Equatable {
        let process: String
        let energyNanojoules: UInt64
        let foregroundEnergyNanojoules: UInt64
        let backgroundEnergyNanojoules: UInt64
        let energyMilliwattHours: Double
        let foregroundCPUMicroseconds: UInt64
        let backgroundCPUMicroseconds: UInt64
        let share: Double
    }

    struct Output: OperationOutput {
        let range: String
        let selectedBucket: Date?
        let totalEnergyNanojoules: UInt64
        let foregroundEnergyNanojoules: UInt64
        let backgroundEnergyNanojoules: UInt64
        let totalMilliwattHours: Double
        let buckets: [BucketEntry]
        let processes: [ProcessEntry]
        let snapshot: PowerUsageSnapshot
        let showBucketsInText: Bool

        private enum CodingKeys: String, CodingKey {
            case range
            case selectedBucket
            case totalEnergyNanojoules
            case foregroundEnergyNanojoules
            case backgroundEnergyNanojoules
            case totalMilliwattHours
            case buckets
            case processes
        }

        func renderText(context _: OperationTextContext) -> String {
            let totalText = PowerStatusOperation.formatEnergyCLI(totalEnergyNanojoules)
            let fgText = PowerStatusOperation.formatEnergyCLI(foregroundEnergyNanojoules)
            let bgText = PowerStatusOperation.formatEnergyCLI(backgroundEnergyNanojoules)
            var output = "total: \(totalText) (foreground: \(fgText), background: \(bgText))"

            if showBucketsInText, !buckets.isEmpty {
                var rows = [["#", "START", "END", "TOTAL", "FG", "BG"]]
                for bucket in buckets {
                    rows.append([
                        String(bucket.index),
                        bucket.start.ISO8601Format(),
                        bucket.end.ISO8601Format(),
                        PowerStatusOperation.formatEnergyCLI(bucket.totalEnergyNanojoules),
                        PowerStatusOperation.formatEnergyCLI(bucket.foregroundEnergyNanojoules),
                        PowerStatusOperation.formatEnergyCLI(bucket.backgroundEnergyNanojoules),
                    ])
                }
                output += "\n\n" + HostCommands.table(rows).trimmingCharacters(in: .newlines)
            }

            if !processes.isEmpty {
                var rows = [["PROCESS", "ENERGY", "FG CPU", "BG CPU", "SHARE"]]
                for item in processes {
                    rows.append([
                        item.process.isEmpty ? "-" : item.process,
                        PowerStatusOperation.formatEnergyCLI(item.energyNanojoules),
                        PowerStatusOperation.formatDurationCLI(item.foregroundCPUMicroseconds),
                        PowerStatusOperation.formatDurationCLI(item.backgroundCPUMicroseconds),
                        PowerStatusOperation.formatShareCLI(item.share),
                    ])
                }
                output += "\n\n" + HostCommands.table(rows).trimmingCharacters(in: .newlines)
            }
            return output
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        var attrs: [TraceAttribute] = [
            TraceAttribute("range", .string(input.range.rawValue)),
            TraceAttribute("flush", .bool(input.flushRuntime)),
        ]
        if let selector = input.selectedBucketSelector {
            attrs.append(TraceAttribute("bucket", .string(selector)))
        }
        return attrs
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        var range: PowerUsageRange = .day
        if let rawRange = parsed.value("range") {
            switch rawRange.lowercased() {
            case "24h", "1d", "day":
                range = .day
            case "10d", "10days":
                range = .tenDays
            default:
                throw OperationError(.invalidArgument, "invalid range: \(rawRange) (expected 24h or 10d)")
            }
        }
        return Input(
            range: range,
            showBucketsInText: parsed.flag("buckets"),
            selectedBucketStart: nil,
            selectedBucketSelector: parsed.value("bucket"),
            flushRuntime: true
        )
    }

    static func perform(_ input: Input, context: OperationContext) async throws -> Output {
        if input.flushRuntime {
            try await context.services.system.flushPowerUsage()
        }
        let now = Date()
        let (resolvedBucketStart, snapshot) = try await MainActor.run { () -> (Date?, PowerUsageSnapshot) in
            let store = context.services.powerUsage
            var targetBucket = input.selectedBucketStart
            if targetBucket == nil, let selector = input.selectedBucketSelector {
                let preliminary = try store.snapshot(range: input.range, selectedBucket: nil, now: now)
                if let index = Int(selector), preliminary.buckets.indices.contains(index) {
                    targetBucket = preliminary.buckets[index].start
                } else if let isoDate = ISO8601DateFormatter().date(from: selector),
                          let hit = preliminary.buckets.first(where: { isoDate >= $0.start && isoDate < $0.end })
                {
                    targetBucket = hit.start
                } else {
                    throw OperationError(
                        .invalidArgument,
                        "invalid bucket: \(selector) (expected index 0..\(max(0, preliminary.buckets.count - 1)) or ISO8601 timestamp)"
                    )
                }
            }
            let snap = try store.snapshot(range: input.range, selectedBucket: targetBucket, now: now)
            return (targetBucket, snap)
        }

        let bucketEntries = snapshot.buckets.enumerated().map { index, bucket in
            BucketEntry(
                index: index,
                start: bucket.start,
                end: bucket.end,
                totalEnergyNanojoules: bucket.totalEnergyNanojoules,
                foregroundEnergyNanojoules: bucket.foregroundEnergyNanojoules,
                backgroundEnergyNanojoules: bucket.backgroundEnergyNanojoules,
                totalMilliwattHours: bucket.totalMilliwattHours,
                foregroundMilliwattHours: bucket.foregroundMilliwattHours,
                backgroundMilliwattHours: bucket.backgroundMilliwattHours
            )
        }
        let processEntries = snapshot.processes.map { item in
            ProcessEntry(
                process: item.process,
                energyNanojoules: item.energyNanojoules,
                foregroundEnergyNanojoules: item.foregroundEnergyNanojoules,
                backgroundEnergyNanojoules: item.backgroundEnergyNanojoules,
                energyMilliwattHours: Double(item.energyNanojoules) / 3_600_000_000,
                foregroundCPUMicroseconds: item.foregroundCPUMicroseconds,
                backgroundCPUMicroseconds: item.backgroundCPUMicroseconds,
                share: item.share
            )
        }

        return Output(
            range: input.range == .day ? "24h" : "10d",
            selectedBucket: resolvedBucketStart,
            totalEnergyNanojoules: snapshot.totalEnergyNanojoules,
            foregroundEnergyNanojoules: snapshot.foregroundEnergyNanojoules,
            backgroundEnergyNanojoules: snapshot.backgroundEnergyNanojoules,
            totalMilliwattHours: Double(snapshot.totalEnergyNanojoules) / 3_600_000_000,
            buckets: bucketEntries,
            processes: processEntries,
            snapshot: snapshot,
            showBucketsInText: input.showBucketsInText
        )
    }

    static func formatEnergyCLI(_ nanojoules: UInt64) -> String {
        let mWh = Double(nanojoules) / 3_600_000_000
        if mWh >= 1000 {
            return String(format: "%.2f Wh", mWh / 1000)
        }
        if mWh >= 10 {
            return String(format: "%.1f mWh", mWh)
        }
        if mWh >= 0.01 {
            return String(format: "%.2f mWh", mWh)
        }
        return nanojoules > 0 ? "<0.01 mWh" : "0 mWh"
    }

    static func formatDurationCLI(_ microseconds: UInt64) -> String {
        if microseconds == 0 {
            return "0ms"
        }
        if microseconds < 1_000_000 {
            return "\(Int((Double(microseconds) / 1000).rounded()))ms"
        }
        let totalSeconds = microseconds / 1_000_000
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return "\(hours)h\(minutes)m"
        }
        if minutes > 0 {
            return "\(minutes)m\(seconds)s"
        }
        return "\(seconds)s"
    }

    static func formatShareCLI(_ share: Double) -> String {
        if share > 0, share < 0.01 {
            return "<1%"
        }
        return "\(Int((share * 100).rounded()))%"
    }
}

nonisolated struct PowerResetOperation: AppOperation {
    static let id = "power.reset"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["power", "reset"],
        summary: "Reset recorded power usage statistics"
    )

    static func perform(_: EmptyInput, context: OperationContext) async throws -> EmptyOutput {
        try await context.services.system.resetPowerUsage()
        return EmptyOutput()
    }
}

nonisolated struct LocationReading: OperationOutput, Codable, Sendable, Equatable {
    let latitude: Double
    let longitude: Double
    let horizontalAccuracy: Double
    let altitude: Double?
    let verticalAccuracy: Double?
    let speed: Double?
    let speedAccuracy: Double?
    let course: Double?
    let courseAccuracy: Double?
    let floor: Int?
    let accuracyAuthorization: String
    let timestamp: String

    init(_ location: CLLocation, accuracyAuthorization auth: CLAccuracyAuthorization) {
        let hasVertical = location.verticalAccuracy >= 0
        let hasSpeed = location.speed >= 0
        let hasSpeedAccuracy = location.speedAccuracy >= 0
        let hasCourse = location.course >= 0
        let hasCourseAccuracy = location.courseAccuracy >= 0
        latitude = location.coordinate.latitude
        longitude = location.coordinate.longitude
        horizontalAccuracy = location.horizontalAccuracy
        altitude = hasVertical ? location.altitude : nil
        verticalAccuracy = hasVertical ? location.verticalAccuracy : nil
        speed = hasSpeed ? location.speed : nil
        speedAccuracy = hasSpeedAccuracy ? location.speedAccuracy : nil
        course = hasCourse ? location.course : nil
        courseAccuracy = hasCourseAccuracy ? location.courseAccuracy : nil
        floor = location.floor?.level
        accuracyAuthorization = auth == .fullAccuracy ? "full" : "reduced"
        timestamp = location.timestamp.ISO8601Format()
    }

    var formattedLine: String {
        var parts = [
            String(format: "%.6f,%.6f", latitude, longitude),
            String(format: "±%.1fm", horizontalAccuracy),
        ]
        if let altitude {
            parts.append(String(format: "alt %.1fm", altitude))
        }
        if accuracyAuthorization != "full" {
            parts.append("(reduced)")
        }
        return parts.joined(separator: " ")
    }

    func renderText(context _: OperationTextContext) -> String {
        formattedLine
    }
}

nonisolated struct LocationOperation: AppOperation {
    static let id = "system.location"

    private static let accuracyLevels: [(value: String, description: String)] = [
        ("reduced", "Reduced (~5 km, lowest power)"),
        ("3km", "Three kilometers"),
        ("1km", "One kilometer"),
        ("100m", "Hundred meters"),
        ("10m", "Nearest ten meters"),
        ("best", "Best accuracy"),
        ("nav", "Best for navigation"),
    ]

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["location"],
        summary: "Read device location",
        options: [
            CLIOption(short: "w", long: "watch", kind: .flag, description: "Stream location updates continuously"),
            CLIOption(
                short: "a",
                long: "accuracy",
                kind: .value(placeholder: "<level>"),
                description: "Desired location accuracy",
                completion: .values(accuracyLevels)
            ),
        ],
        extraSections: [
            ("levels", accuracyLevels.map { ($0.value, $0.description) }),
        ]
    )

    struct Input: Sendable {
        var watch = false
        var accuracy: HostLocation.Accuracy?
    }

    enum Output: OperationOutput {
        case single(LocationReading)
        case streamed

        var writesFormattedOutput: Bool {
            if case .streamed = self { return false }
            return true
        }

        func encode(to encoder: any Encoder) throws {
            switch self {
            case let .single(reading):
                try reading.encode(to: encoder)
            case .streamed:
                var container = encoder.singleValueContainer()
                try container.encode([String: String]())
            }
        }

        func renderText(context: OperationTextContext) -> String {
            switch self {
            case let .single(reading):
                reading.renderText(context: context)
            case .streamed:
                ""
            }
        }
    }

    static func traceInputs(for input: Input) -> [TraceAttribute] {
        [
            TraceAttribute("watch", .bool(input.watch)),
            TraceAttribute("accuracy", input.accuracy.map { .string($0.rawValue) } ?? .null),
        ]
    }

    static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Input {
        var accuracy: HostLocation.Accuracy?
        if let raw = parsed.value("accuracy") {
            guard let level = HostLocation.Accuracy(argument: raw) else {
                throw OperationError(.invalidArgument, "invalid accuracy: \(raw)")
            }
            accuracy = level
        }
        return Input(watch: parsed.flag("watch"), accuracy: accuracy)
    }

    #if os(iOS)
        private final class StreamLeaseBox: @unchecked Sendable {
            private let lock = NSLock()
            private var leaseID: UUID?
            private var terminated = false

            func attach(_ id: UUID) -> Bool {
                lock.withLock {
                    guard !terminated else { return false }
                    leaseID = id
                    return true
                }
            }

            func terminate() -> UUID? {
                lock.withLock {
                    terminated = true
                    let id = leaseID
                    leaseID = nil
                    return id
                }
            }
        }

        static func perform(_ input: Input, context: OperationContext) async throws -> Output {
            let hostLocation = context.services.location
            try await hostLocation.prepareAccess(accuracy: input.accuracy)
            if !input.watch {
                let (fix, auth) = try await hostLocation.nextLocation(accuracy: input.accuracy)
                return .single(LocationReading(fix, accuracyAuthorization: auth))
            }

            let stream = AsyncThrowingStream<(CLLocation, CLAccuracyAuthorization), any Error> { continuation in
                let state = StreamLeaseBox()
                continuation.onTermination = { _ in
                    if let leaseID = state.terminate() {
                        Task { @MainActor in
                            hostLocation.removeLease(leaseID)
                        }
                    }
                }
                Task { @MainActor in
                    let leaseID = hostLocation.addLease(accuracy: input.accuracy) { result in
                        switch result {
                        case let .success(value):
                            continuation.yield(value)
                        case let .failure(error):
                            continuation.finish(throwing: error)
                        }
                    }
                    if !state.attach(leaseID) {
                        hostLocation.removeLease(leaseID)
                    }
                }
            }

            for try await (fix, auth) in stream {
                try Task.checkCancellation()
                let reading = LocationReading(fix, accuracyAuthorization: auth)
                try await context.emit(reading, text: reading.formattedLine)
            }
            return .streamed
        }
    #else
        static func perform(_: Input, context _: OperationContext) async throws -> Output {
            throw OperationError(.unsupportedPlatform, "location is not supported on this host")
        }
    #endif
}

#if os(iOS) && !DEBUG && !SIDELOAD
    nonisolated struct CaffeinateOperation: AppOperation {
        static let id = "system.caffeinate"

        private static let modes: [(value: String, description: String)] = [
            ("on", "Enable background execution"),
            ("off", "Disable background execution"),
            ("status", "Show current status"),
        ]

        static let cli: CLICommandSpec? = CLICommandSpec(
            path: ["caffeinate"],
            synopsisOverride: "[on|off|status]",
            summary: "Manage background execution",
            arguments: [
                CLIArgument("mode", multiplicity: .optional, completion: .values(modes)),
            ]
        )

        enum Mode: String, Sendable {
            case on
            case off
            case status
        }

        struct Output: OperationOutput, Equatable {
            let enabled: Bool
            let printsStatus: Bool

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(enabled, forKey: .enabled)
            }

            private enum CodingKeys: String, CodingKey {
                case enabled
            }

            func renderText(context _: OperationTextContext) -> String {
                guard printsStatus else { return "" }
                return enabled ? "enabled" : "disabled"
            }
        }

        static func parseInput(_ parsed: ParsedCommand, context _: OperationParseContext) async throws -> Mode {
            guard let raw = parsed.optionalPositional(0) else {
                return .on
            }
            guard let mode = Mode(rawValue: raw) else {
                throw OperationError(.invalidArgument, "unknown mode: \(raw) (expected on, off, or status)")
            }
            return mode
        }

        static func perform(_ input: Mode, context: OperationContext) async throws -> Output {
            switch input {
            case .on:
                try await context.services.location.enableCaffeinateFromCommand()
                return Output(enabled: true, printsStatus: false)
            case .off:
                try await context.services.location.setCaffeinateEnabled(false)
                return Output(enabled: false, printsStatus: false)
            case .status:
                let active = await MainActor.run {
                    context.services.settings.isCaffeinateEnabled && context.services.location.isKeepingBackgroundAlive
                }
                return Output(enabled: active, printsStatus: true)
            }
        }
    }
#endif

nonisolated struct ReclaimOperation: AppOperation {
    static let id = "system.reclaim"

    static let cli: CLICommandSpec? = CLICommandSpec(
        path: ["reclaim"],
        summary: "Reclaim guest memory caches"
    )

    static func perform(_: EmptyInput, context: OperationContext) async throws -> EmptyOutput {
        let linux = try await context.requireLinuxRuntime()
        linux.reclaimMemory()
        return EmptyOutput()
    }
}
