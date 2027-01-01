#if os(iOS)
    import AVFoundation
    import SwiptermKit

    /// Drives a stream of the sound card of a Linux container.
    ///
    /// Linux gives up on a sound card that stands still for 100 ms, or a little longer than its buffer lasts. The hardware
    /// takes longer than that to start or to change its route, so a clock moves the stream on in the meantime.
    final nonisolated class LinuxAudioUnit: HostAudioDriver, @unchecked Sendable {
        let capturesInput: Bool
        let period: TimeInterval

        private let stream: LinuxAudioStream
        private let clock = DispatchSource.makeTimerSource()
        private let samples: UnsafeMutableRawPointer
        private let lock = NSLock()
        private var unit: HostAudioUnit?
        private var hardwareLatency: TimeInterval = 0
        /// How long the hardware may be silent until the clock takes over.
        private var patience: TimeInterval
        private var lastTransfer = DispatchTime.now()
        /// What the program has played while the hardware was not ready.
        private var backlog: [UInt8] = []

        init(_ stream: LinuxAudioStream) {
            self.stream = stream
            capturesInput = stream.isRecording
            period = Double(stream.periodFrames) / stream.format.mSampleRate
            patience = max(period, 0.05)
            samples = .allocate(byteCount: max(stream.periodFrames, HostAudioUnit.maximumFrames) * Int(stream.format.mBytesPerFrame), alignment: 16)
            clock.setEventHandler { [weak self] in
                self?.advance()
            }
            clock.schedule(deadline: .now(), repeating: .milliseconds(10))
            clock.activate()
        }

        deinit {
            samples.deallocate()
        }

        var isRunning: Bool {
            lock.withLock { unit != nil }
        }

        func start() throws {
            pause()
            try startUnit()
        }

        func fail(_ error: any Error) {
            pause()
            guard !capturesInput || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else { return }
            AlertState.report(String(localized: "Audio Error"), error: error, context: capturesInput ? "Starting Linux audio capture" : "Starting Linux audio playback")
        }

        func pause() {
            let unit = lock.withLock {
                defer { self.unit = nil }
                return self.unit
            }
            unit?.dispose()
        }

        func reset() throws {
            try start()
        }

        func stop() {
            clock.cancel()
            pause()
        }

        /// Waits until the last samples have reached the speaker.
        func drain() async {
            guard !capturesInput else { return }
            while !Task.isCancelled, lock.withLock({ !backlog.isEmpty }) {
                try? await Task.sleep(seconds: 0.01)
            }
            try? await Task.sleep(seconds: lock.withLock { unit != nil ? hardwareLatency : 0 })
        }

        private func startUnit() throws {
            let session = AVAudioSession.sharedInstance()
            let unit = try HostAudioUnit()
            lock.withLock {
                hardwareLatency = (capturesInput ? session.inputLatency : session.outputLatency) + session.ioBufferDuration
                patience = max(period, 0.05, 2 * session.ioBufferDuration)
                self.unit = unit
            }
            try unit.initialize(
                input: capturesInput ? .init(format: stream.format, callback: { context, flags, time, _, frames, _ in
                    Unmanaged<LinuxAudioUnit>.fromOpaque(context).takeUnretainedValue().record(Int(frames), flags, time)
                }) : nil,
                output: capturesInput ? nil : .init(format: stream.format, callback: { context, _, _, _, frames, data in
                    Unmanaged<LinuxAudioUnit>.fromOpaque(context).takeUnretainedValue().play(Int(frames), data!.pointee.mBuffers.mData!)
                    return noErr
                }),
                context: Unmanaged.passUnretained(self).toOpaque()
            )
            try unit.start()
        }

        private func play(_ frames: Int, _ data: UnsafeMutableRawPointer) {
            lock.withLock {
                let size = frames * frameSize
                var filled = min(backlog.count, size)
                UnsafeMutableRawBufferPointer(start: data, count: filled).copyBytes(from: backlog.prefix(filled))
                backlog.removeFirst(filled)
                if filled < size {
                    filled += stream.transfer(data + filled, frames: (size - filled) / frameSize, latency: latency) * frameSize
                    lastTransfer = .now()
                }
                memset(data + filled, 0, size - filled)
            }
        }

        private func record(
            _ frames: Int,
            _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
            _ time: UnsafePointer<AudioTimeStamp>
        ) -> OSStatus {
            lock.withLock {
                guard let unit else { return noErr }
                let status = unit.capture(frames, of: stream.format, into: samples, flags, time)
                guard status == noErr else { return status }
                _ = stream.transfer(samples, frames: frames, latency: latency)
                lastTransfer = .now()
                return noErr
            }
        }

        private func advance() {
            lock.withLock {
                let now = DispatchTime.now()
                let elapsed = Double(now.uptimeNanoseconds - lastTransfer.uptimeNanoseconds) / 1_000_000_000
                guard unit == nil || elapsed >= patience else { return }
                lastTransfer = now
                if unit != nil, !capturesInput {
                    let count = stream.transfer(samples, frames: stream.periodFrames, latency: latency + stream.periodFrames)
                    backlog.append(contentsOf: UnsafeRawBufferPointer(start: samples, count: count * frameSize))
                } else {
                    backlog.removeAll()
                    let sampleRate = stream.format.mSampleRate
                    let frames = min(Int(elapsed * sampleRate), max(stream.periodFrames, Int(sampleRate / 100)))
                    memset(samples, 0, frames * frameSize)
                    _ = stream.transfer(samples, frames: frames, latency: 0)
                }
            }
        }

        private var frameSize: Int {
            Int(stream.format.mBytesPerFrame)
        }

        /// The time until the hardware plays what it takes from the program now, or since it has recorded it, in frames.
        private var latency: Int {
            Int(hardwareLatency * stream.format.mSampleRate) + backlog.count / frameSize
        }
    }
#else
    import CoreAudioTypes
    import Foundation
    import SwiptermKit

    /// Moves a stream on at its sample rate without hardware: playback is discarded, and recordings are silent.
    final nonisolated class LinuxAudioUnit: @unchecked Sendable {
        private let stream: LinuxAudioStream
        private let clock = DispatchSource.makeTimerSource()
        private let samples: UnsafeMutableRawPointer
        private let maximumFrames: Int
        private var lastTransfer = DispatchTime.now()

        init(_ stream: LinuxAudioStream) {
            self.stream = stream
            maximumFrames = max(stream.periodFrames, Int(stream.format.mSampleRate / 100))
            samples = .allocate(byteCount: maximumFrames * Int(stream.format.mBytesPerFrame), alignment: 16)
            clock.setEventHandler { [weak self] in
                self?.advance()
            }
            clock.schedule(deadline: .now(), repeating: .milliseconds(10))
            clock.activate()
        }

        deinit {
            samples.deallocate()
        }

        func stop() {
            clock.cancel()
        }

        private func advance() {
            let now = DispatchTime.now()
            let elapsed = Double(now.uptimeNanoseconds - lastTransfer.uptimeNanoseconds) / 1_000_000_000
            lastTransfer = now
            let frames = min(Int(elapsed * stream.format.mSampleRate), maximumFrames)
            memset(samples, 0, frames * Int(stream.format.mBytesPerFrame))
            _ = stream.transfer(samples, frames: frames, latency: 0)
        }
    }
#endif
