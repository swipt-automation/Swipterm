#if os(iOS) && (DEBUG || SIDELOAD)
    import AVFoundation
    import MediaPlayer
    import SwiptermKit
    import UIKit

    extension HostAudio {
        /// Processes of macOS containers cannot use the hardware themselves.
        func register(on registry: any HostCommandRegistry) async throws {
            try await registry.registerHostCommand(named: "/usr/local/libexec/swipterm-audio") { invocation in
                try await self.handleCommand(invocation)
            }
        }

        private func handleCommand(_ invocation: HostCommandInvocation) async throws -> Int32 {
            let arguments = invocation.arguments
            switch arguments.first {
            case "stream":
                guard let configuration = HostAudioStream.Configuration(arguments: arguments.dropFirst()) else {
                    throw DarwinError(.invalidArgument, "invalid stream configuration: \(arguments.dropFirst().joined(separator: " "))")
                }
                let stream = try HostAudioStream(
                    configuration,
                    input: invocation.standardInput.fileDescriptor,
                    output: invocation.standardOutput.fileDescriptor
                )
                if stream.capturesInput {
                    Task { await authorizeRecording() }
                }
                await session.add(stream)
                do {
                    for try await _ in stream.end {}
                } catch {
                    await session.remove(stream)
                    throw error
                }
                await session.remove(stream)
                return 0
            case "volume":
                if arguments.count > 1 {
                    guard arguments.count == 2, let volume = Float(arguments[1]) else {
                        throw DarwinError(.invalidArgument, "invalid volume: \(arguments.dropFirst().joined(separator: " "))")
                    }
                    try await setVolume(volume)
                }
                try await Self.write(AVAudioSession.sharedInstance().outputVolume, to: invocation.standardOutput)
                return 0
            case "authorization":
                if arguments.dropFirst().first == "request" {
                    _ = await requestAuthorization()
                }
                try await Self.write(authorization.rawValue, to: invocation.standardOutput)
                return 0
            default:
                throw DarwinError(.invalidArgument, "expected stream, volume or authorization")
            }
        }

        private static func write<Value: BitwiseCopyable>(_ value: Value, to output: PipeWriter) async throws {
            try await output.write(withUnsafeBytes(of: value) { Data($0) })
        }

        /// The slider of the system is the only interface that changes the volume.
        private func setVolume(_ volume: Float) async throws {
            let windows = UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.windows.first }
            guard let window = windows.first else { throw DarwinError(.audioFailed, "no active window") }
            let view = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 100, height: 40))
            window.addSubview(view)
            defer { view.removeFromSuperview() }
            view.layoutIfNeeded()
            // It takes the volume of the system over asynchronously, and passes changes on in the same way.
            try await Task.sleep(nanoseconds: 100_000_000)
            guard let slider = view.subviews.lazy.compactMap({ $0 as? UISlider }).first else {
                throw DarwinError(.audioFailed, "MPVolumeView has no volume slider")
            }
            slider.value = volume
            slider.sendActions(for: .valueChanged)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
#elseif DEBUG || SIDELOAD
    import SwiptermKit

    nonisolated extension HostAudio {
        func register(on registry: any HostCommandRegistry) async throws {
            try await registry.registerHostCommand(named: "/usr/local/libexec/swipterm-audio") { _ in
                throw OperationError(.unsupportedPlatform, "audio is not supported on this host")
            }
        }
    }
#endif
