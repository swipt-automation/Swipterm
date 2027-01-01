#if os(iOS) && (DEBUG || SIDELOAD)
    import AudioToolbox
    import AVFoundation

    /// An audio unit of the app whose cycles drive the devices of a process in a macOS container over two pipes. Samples
    /// are interleaved 32-bit float at the rate of the process.
    final nonisolated class HostAudioStream: HostAudioDriver, @unchecked Sendable {
        struct Configuration: Sendable {
            let inputChannels: UInt32
            let outputChannels: UInt32
            let sampleRate: Double
            /// The number of frames that the process handles at once.
            let frames: Int
            let processesVoice: Bool
            let controlsGain: Bool

            init?(arguments: ArraySlice<String>) {
                let arguments = Array(arguments)
                guard arguments.count >= 4,
                      let inputChannels = UInt32(arguments[0]), let outputChannels = UInt32(arguments[1]),
                      let sampleRate = Double(arguments[2]), let frames = Int(arguments[3]),
                      inputChannels <= 2, outputChannels <= 2, inputChannels + outputChannels > 0,
                      (8000 ... 192_000).contains(sampleRate), (1 ... 8192).contains(frames)
                else { return nil }
                self.inputChannels = inputChannels
                self.outputChannels = outputChannels
                self.sampleRate = sampleRate
                self.frames = frames
                let mode = arguments.dropFirst(4).first
                processesVoice = mode != nil
                controlsGain = mode == "voice-agc"
            }

            fileprivate func format(channels: UInt32) -> AudioStreamBasicDescription {
                AudioStreamBasicDescription(
                    mSampleRate: sampleRate,
                    mFormatID: kAudioFormatLinearPCM,
                    mFormatFlags: kAudioFormatFlagsNativeFloatPacked,
                    mBytesPerPacket: channels * 4,
                    mFramesPerPacket: 1,
                    mBytesPerFrame: channels * 4,
                    mChannelsPerFrame: channels,
                    mBitsPerChannel: 32,
                    mReserved: 0
                )
            }
        }

        /// What a process receives before the first cycle, in seconds. Until then it does not know whether the stream runs.
        private struct Latency: BitwiseCopyable {
            let input: Float
            let output: Float
        }

        /// What precedes the input of each cycle.
        private struct Cycle: BitwiseCopyable {
            var hostTime: UInt64
            var sampleTime: UInt64
            var frames: UInt32
            var reserved: UInt32 = 0
        }

        /// _IOR('f', 127, int), which Swift does not import.
        private static let availableBytesRequest: UInt = 0x4004_667F

        /// Ends with the audio services of the system.
        let end: AsyncThrowingStream<Void, any Error>

        private let configuration: Configuration
        private let input: Int32
        private let output: Int32
        private let endContinuation: AsyncThrowingStream<Void, any Error>.Continuation
        private var unit: HostAudioUnit?

        // The rest belongs to the thread of the audio unit.
        private let packet: UnsafeMutableRawPointer
        private var packetSize = 0
        private var packetOffset = 0
        private var sampleTime: UInt64 = 0
        /// The number of frames of output that the process has been asked for and has not returned, before the ones that
        /// wait in the pipe are subtracted.
        private var requestedFrames = 0
        private var isPlaying = false

        init(_ configuration: Configuration, input: Int32, output: Int32) throws {
            self.configuration = configuration
            self.input = input
            self.output = output
            (end, endContinuation) = AsyncThrowingStream.makeStream()
            for descriptor in [input, output] {
                let flags = fcntl(descriptor, F_GETFL)
                guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                    throw POSIXError(errno, operation: "fcntl(\(descriptor), \(flags < 0 ? "F_GETFL" : "F_SETFL, O_NONBLOCK"))")
                }
            }
            packet = .allocate(byteCount: MemoryLayout<Cycle>.size + HostAudioUnit.maximumFrames * Int(max(configuration.inputChannels, 1)) * 4, alignment: 16)
        }

        deinit {
            packet.deallocate()
        }

        var capturesInput: Bool {
            configuration.inputChannels > 0
        }

        var period: TimeInterval {
            Double(configuration.frames) / configuration.sampleRate
        }

        var isRunning: Bool {
            unit != nil
        }

        func start() throws {
            if unit == nil {
                try makeUnit()
            }
            try unit!.start()
        }

        func fail(_ error: any Error) {
            endContinuation.finish(throwing: error)
        }

        func pause() {}

        func reset() {
            endContinuation.finish()
        }

        /// Afterwards the stream no longer uses the pipes and cannot start again.
        func stop() {
            unit?.dispose()
        }

        private func makeUnit() throws {
            let session = AVAudioSession.sharedInstance()
            packetSize = MemoryLayout<Latency>.size
            packet.storeBytes(
                of: Latency(
                    input: Float(session.inputLatency + session.ioBufferDuration),
                    output: Float(session.outputLatency + session.ioBufferDuration) + Float(Double(cushion) / configuration.sampleRate)
                ),
                as: Latency.self
            )
            let unit = try HostAudioUnit(configuration.processesVoice ? kAudioUnitSubType_VoiceProcessingIO : kAudioUnitSubType_RemoteIO)
            self.unit = unit
            if configuration.processesVoice {
                try unit.set(kAUVoiceIOProperty_VoiceProcessingEnableAGC, kAudioUnitScope_Global, 1, to: UInt32(configuration.controlsGain ? 1 : 0))
            }
            try unit.initialize(
                input: capturesInput ? .init(format: configuration.format(channels: configuration.inputChannels), callback: { context, flags, time, _, frames, _ in
                    Unmanaged<HostAudioStream>.fromOpaque(context).takeUnretainedValue().capture(flags, time, Int(frames))
                }) : nil,
                output: configuration.outputChannels > 0 ? .init(format: configuration.format(channels: configuration.outputChannels), callback: { context, _, time, _, frames, data in
                    Unmanaged<HostAudioStream>.fromOpaque(context).takeUnretainedValue().play(time, Int(frames), data!)
                }) : nil,
                context: Unmanaged.passUnretained(self).toOpaque()
            )
        }

        // MARK: - Cycles

        /// The number of frames that wait in the pipe before playback begins. The process answers in units of its own
        /// size, which do not line up with the cycles of the hardware.
        private var cushion: Int {
            max(configuration.frames, Int(configuration.sampleRate / 200))
        }

        private func capture(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>, _ frames: Int) -> OSStatus {
            let samples = packet + MemoryLayout<Cycle>.size
            let size = frames * Int(configuration.inputChannels) * 4
            guard flushPacket(), frames <= HostAudioUnit.maximumFrames else {
                // The process does not keep up, and misses this cycle.
                sampleTime += UInt64(frames)
                return noErr
            }
            let status = unit!.capture(frames, of: configuration.format(channels: configuration.inputChannels), into: samples, flags, time)
            guard status == noErr else {
                fail(NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                    NSDebugDescriptionErrorKey: "AudioUnitRender(\(frames) frames) returned OSStatus \(status)",
                ]))
                return status
            }
            sendCycle(time, frames, size: size)
            return noErr
        }

        private func play(_ time: UnsafePointer<AudioTimeStamp>, _ frames: Int, _ data: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
            let frameSize = Int(configuration.outputChannels) * 4
            let samples = data.pointee.mBuffers.mData!
            let size = frames * frameSize
            var availableSize: Int32 = 0
            guard ioctl(input, Self.availableBytesRequest, &availableSize) == 0 else {
                handlePipeError(errno, operation: "ioctl(audio input, FIONREAD)")
                memset(samples, 0, size)
                return noErr
            }
            var available = Int(availableSize) / frameSize
            let limit = frames + 2 * cushion + Int(configuration.sampleRate / 20)
            if !capturesInput {
                // A process that does not keep up is asked for less, so that nothing it plays is lost.
                if requestedFrames - available <= limit, flushPacket() {
                    requestedFrames += frames
                    sendCycle(time, frames, size: 0)
                } else {
                    sampleTime += UInt64(frames)
                }
            }
            // Input arrives in any case, whose output is late after the process has stalled.
            while available > limit {
                let count = read(input, samples, min(size, (available - frames - cushion) * frameSize))
                guard count > 0 else {
                    handlePipeError(count == 0 ? 0 : errno, operation: "read audio input while discarding frames")
                    break
                }
                available -= count / frameSize
            }
            if !isPlaying {
                isPlaying = available >= frames + cushion
            }
            // The frames that are missing are played later, which makes the cushion as large as the process needs it.
            var filled = 0
            while isPlaying, filled < size {
                let count = read(input, samples + filled, size - filled)
                guard count > 0 else {
                    handlePipeError(count == 0 ? 0 : errno, operation: "read audio input")
                    break
                }
                filled += count
            }
            requestedFrames -= filled / frameSize
            memset(samples + filled, 0, size - filled)
            return noErr
        }

        private func sendCycle(_ time: UnsafePointer<AudioTimeStamp>, _ frames: Int, size: Int) {
            packet.storeBytes(
                of: Cycle(hostTime: time.pointee.mHostTime, sampleTime: sampleTime, frames: UInt32(frames)),
                as: Cycle.self
            )
            sampleTime += UInt64(frames)
            packetOffset = 0
            packetSize = MemoryLayout<Cycle>.size + size
            _ = flushPacket()
        }

        /// Whether the process has room for another cycle.
        private func flushPacket() -> Bool {
            while packetOffset < packetSize {
                let count = write(output, packet + packetOffset, packetSize - packetOffset)
                guard count > 0 else {
                    handlePipeError(count == 0 ? 0 : errno, operation: "write audio output")
                    return false
                }
                packetOffset += count
            }
            return true
        }

        private func handlePipeError(_ code: Int32, operation: String) {
            switch code {
            case EINTR, EAGAIN:
                break
            case 0, EPIPE, ECONNRESET:
                endContinuation.finish()
            default:
                fail(POSIXError(code, operation: operation))
            }
        }
    }
#endif
