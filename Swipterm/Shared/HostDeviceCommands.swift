#if DEBUG || SIDELOAD
    import Foundation
    import SwiptermKit

    nonisolated extension HostCommands {
        static let deviceArguments = "<command>"
        static let deviceDescription = "Install apps on this device"

        static let deviceCommands: [(name: String, syntax: String, description: String)] = [
            ("list", "list", "Show whether this device can be reached"),
            ("pair", "pair", "Pair this device with Swipterm (iOS 27 or later)"),
            ("import", "import <file>", "Use a remote pairing file made elsewhere"),
            ("install", "install <app|ipa>", "Install a signed app on this device"),
        ]

        static let deviceUsage = usage("swipterm device <command>", [
            ("commands", deviceCommands.map { ($0.syntax, $0.description) }),
        ])

        func handleDevice(_ invocation: Invocation, arguments: ArraySlice<String>) async throws -> Int32 {
            let subcommand = arguments.first
            let rest = Array(arguments.dropFirst())
            do {
                switch (subcommand, rest.count) {
                case (nil, _), ("-h", 0), ("--help", 0), ("help", 0):
                    try await invocation.standardOutput.write(Data(Self.deviceUsage.utf8))
                    return subcommand == nil ? 2 : 0
                #if !targetEnvironment(simulator)
                    case ("list", 0):
                        return try await listDevice(invocation)
                    case ("pair", 0):
                        try await pairDevice(invocation)
                    case ("import", 1):
                        try await DeviceSupport.importRecord(from: deviceFile(invocation, rest[0]))
                        try await invocation.standardOutput.write(Data("Imported the pairing file\n".utf8))
                    case ("install", 1):
                        try await installOnDevice(invocation, rest[0])
                #endif
                default:
                    try await invocation.standardError.write(Data(Self.deviceUsage.utf8))
                    return 2
                }
                return 0
            } catch {
                return await invocation.standardError.report(error, for: "swipterm device")
            }
        }

        #if !targetEnvironment(simulator)
            private func deviceFile(_ invocation: Invocation, _ argument: String) async throws -> URL {
                let path = invocation.path(argument)
                guard let url = try await invocation.fileSystem.hostURL(for: path, writable: false, followingLast: true),
                      FileManager.default.fileExists(atPath: url.path)
                else {
                    throw Failure(message: "\(argument): no such file")
                }
                return url
            }

            private func listDevice(_ invocation: Invocation) async throws -> Int32 {
                guard DeviceSupport.isPaired else {
                    try await invocation.standardOutput.write(Data("This device: not paired\n".utf8))
                    return 1
                }
                _ = try await DeviceSupport.perform { _ = try DeviceTunnel() }
                try await invocation.standardOutput.write(Data("This device: paired, reachable\n".utf8))
                return 0
            }

            private func installOnDevice(_ invocation: Invocation, _ argument: String) async throws {
                let source = try await deviceFile(invocation, argument)
                guard ["app", "ipa"].contains(source.pathExtension.lowercased()) else {
                    throw Failure(message: "\(argument): not an .app or .ipa", status: 2)
                }
                let (messages, continuation) = AsyncStream.makeStream(of: String.self)
                async let installation: Void = {
                    defer { continuation.finish() }
                    try await DeviceSupport.perform {
                        try DeviceTunnel().install(source) { continuation.yield($0) }
                    }
                }()
                for await message in messages {
                    try await invocation.standardOutput.write(Data("\(message)...\n".utf8))
                }
                try await installation
                try await invocation.standardOutput.write(Data("Installed\n".utf8))
            }

            private func pairDevice(_ invocation: Invocation) async throws {
                guard DevicePairing.isSupported else {
                    throw Failure(message: "pairing on the device needs iOS 27, use `swipterm device import <file>`")
                }
                try await invocation.standardOutput.write(Data("""
                Open Settings > Privacy & Security > Developer Mode, then tap Pair with Swipterm.
                The PIN appears here and in a notification. Press Control-C to stop.

                """.utf8))

                try await DevicePairing.pair(location: location) { pin in
                    try await invocation.standardOutput.write(Data("PIN: \(pin)\n".utf8))
                }
                try await invocation.standardOutput.write(Data("Paired\n".utf8))
            }
        #endif
    }
#endif
