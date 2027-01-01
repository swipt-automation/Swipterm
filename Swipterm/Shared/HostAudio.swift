#if os(iOS)
    import AVFoundation
    import Perception
    import SwiftUI
    import SwiptermKit
    import UIKit

    /// The microphone and the speaker of the device for programs in containers.
    @Perceptible
    final class HostAudio {
        private enum Event {
            case start(LinuxAudioStream)
            case stop(LinuxAudioStream)
        }

        var isPresentingDeniedAlert = false

        @PerceptionIgnored let session = HostAudioSession()
        @PerceptionIgnored private nonisolated let events: AsyncStream<Event>.Continuation
        @PerceptionIgnored private var hasAskedForMicrophone = false

        init() {
            let (stream, continuation) = AsyncStream.makeStream(of: Event.self)
            events = continuation
            let center = NotificationCenter.default
            center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: nil) { [session] notification in
                let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                Task {
                    if type == AVAudioSession.InterruptionType.ended.rawValue {
                        await session.resume()
                    } else {
                        await session.pause()
                    }
                }
            }
            // The system does not let an app in the background begin to record.
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { [session] _ in
                Task { await session.startStopped() }
            }
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil) { [session] _ in
                Task { await session.reset() }
            }
            Task { await handle(stream) }
        }

        private func handle(_ events: AsyncStream<Event>) async {
            var units: [ObjectIdentifier: LinuxAudioUnit] = [:]
            for await event in events {
                switch event {
                case let .start(stream):
                    let unit = LinuxAudioUnit(stream)
                    units[ObjectIdentifier(stream)] = unit
                    await session.add(unit)
                    // PulseAudio records each time it starts, even if no program does.
                    if stream.isRecording, !hasAskedForMicrophone {
                        hasAskedForMicrophone = true
                        Task { await authorizeRecording() }
                    }
                case let .stop(stream):
                    let unit = units.removeValue(forKey: ObjectIdentifier(stream))!
                    Task {
                        await unit.drain()
                        await session.remove(unit)
                    }
                }
            }
        }

        // MARK: - Authorization

        var authorization: AVAuthorizationStatus {
            AVCaptureDevice.authorizationStatus(for: .audio)
        }

        func requestAuthorization() async -> Bool {
            let isAuthorized = await AVCaptureDevice.requestAccess(for: .audio)
            if !isAuthorized {
                isPresentingDeniedAlert = true
            }
            return isAuthorized
        }

        /// Programs go on while the user decides, and record silence until then.
        func authorizeRecording() async {
            guard authorization != .authorized else { return }
            if await requestAuthorization() {
                await session.resume()
            }
        }
    }

    extension HostAudio: LinuxAudio {
        nonisolated func start(_ stream: LinuxAudioStream) {
            events.yield(.start(stream))
        }

        nonisolated func stop(_ stream: LinuxAudioStream) {
            events.yield(.stop(stream))
        }
    }

    /// Runs a stream of a program on the hardware.
    nonisolated protocol HostAudioDriver: AnyObject, Sendable {
        var capturesInput: Bool { get }
        /// The length of the audio that the program handles at once.
        var period: TimeInterval { get }
        /// Whether it uses the hardware.
        var isRunning: Bool { get }

        /// Starts it anew if it runs already, because a unit has only the input that was available when it started.
        func start() throws
        func fail(_ error: any Error)
        /// Another app has taken the hardware over.
        func pause()
        /// The audio services of the system have restarted, and know nothing of the stream.
        func reset() throws
        func stop()
    }

    actor HostAudioSession {
        private var drivers: [ObjectIdentifier: any HostAudioDriver] = [:]

        func add(_ driver: any HostAudioDriver) {
            drivers[ObjectIdentifier(driver)] = driver
            start([driver])
        }

        func remove(_ driver: any HostAudioDriver) {
            drivers[ObjectIdentifier(driver)] = nil
            driver.stop()
            do {
                if drivers.isEmpty {
                    try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                } else {
                    try activate()
                }
            } catch {
                AlertState.report(String(localized: "Audio Error"), error: error, context: drivers.isEmpty ? "Deactivating AVAudioSession" : "Reconfiguring AVAudioSession")
            }
        }

        func resume() {
            start(drivers.values)
        }

        func startStopped() {
            start(drivers.values.filter { !$0.isRunning })
        }

        func pause() {
            for driver in drivers.values {
                driver.pause()
            }
        }

        func reset() {
            start(drivers.values, afterReset: true)
        }

        private func start(_ drivers: some Collection<any HostAudioDriver>, afterReset: Bool = false) {
            guard !drivers.isEmpty else { return }
            let activation = Result { try activate() }
            for driver in drivers {
                do {
                    try activation.get()
                    if afterReset {
                        try driver.reset()
                    } else {
                        try driver.start()
                    }
                } catch {
                    driver.fail(error)
                }
            }
        }

        private func activate() throws {
            let session = AVAudioSession.sharedInstance()
            let capturesInput = drivers.values.contains { $0.capturesInput }
            let category: AVAudioSession.Category = capturesInput ? .playAndRecord : .playback
            let options: AVAudioSession.CategoryOptions = capturesInput
                ? [.mixWithOthers, .defaultToSpeaker, .allowBluetoothHFP, .allowBluetoothA2DP]
                : .mixWithOthers
            if session.category != category || session.categoryOptions != options {
                try session.setCategory(category, options: options)
            }
            if let period = drivers.values.map(\.period).min() {
                try session.setPreferredIOBufferDuration(min(max(period, 0.005), 0.02))
            }
            try session.setActive(true)
        }
    }

    struct MicrophoneAccessModifier: ViewModifier {
        let audio: HostAudio

        func body(content: Content) -> some View {
            WithPerceptionTracking {
                @Perception.Bindable var audio = audio
                content
                    .alert("No Microphone Access", isPresented: $audio.isPresentingDeniedAlert) {
                        Button("Open Settings") {
                            UIApplication.shared.open(URL(string: UIApplication.openSettingsURLString)!)
                        }
                        Button("OK", role: .cancel) {}
                    }
            }
        }
    }
#else
    import Foundation
    import SwiptermKit

    final nonisolated class HostAudio: LinuxAudio, @unchecked Sendable {
        private let lock = NSLock()
        private var units: [ObjectIdentifier: LinuxAudioUnit] = [:]

        func start(_ stream: LinuxAudioStream) {
            let unit = LinuxAudioUnit(stream)
            lock.withLock { units[ObjectIdentifier(stream)] = unit }
        }

        func stop(_ stream: LinuxAudioStream) {
            lock.withLock { units.removeValue(forKey: ObjectIdentifier(stream)) }?.stop()
        }
    }
#endif
