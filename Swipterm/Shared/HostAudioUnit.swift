#if os(iOS)
    import AudioToolbox
    import Foundation

    /// A unit that plays or records interleaved linear PCM, which it converts from and to the one of the hardware.
    nonisolated struct HostAudioUnit {
        static let maximumFrames = 4096

        struct Direction {
            let format: AudioStreamBasicDescription
            let callback: AURenderCallback
        }

        private let unit: AudioUnit

        init(_ subtype: OSType = kAudioUnitSubType_RemoteIO) throws {
            var description = AudioComponentDescription(
                componentType: kAudioUnitType_Output,
                componentSubType: subtype,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0,
                componentFlagsMask: 0
            )
            var instance: AudioUnit?
            try Self.check(AudioComponentInstanceNew(AudioComponentFindNext(nil, &description)!, &instance), "AudioComponentInstanceNew(subtype: \(subtype))")
            unit = instance!
        }

        /// - Parameter context: What both callbacks receive.
        func initialize(
            input: Direction?,
            output: Direction?,
            context: UnsafeMutableRawPointer
        ) throws {
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, to: UInt32(input != nil ? 1 : 0))
            try set(kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, to: UInt32(output != nil ? 1 : 0))
            try set(kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, to: UInt32(Self.maximumFrames))
            if let input {
                try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, to: input.format)
                try set(
                    kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 1,
                    to: AURenderCallbackStruct(inputProc: input.callback, inputProcRefCon: context)
                )
            }
            if let output {
                try set(kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, to: output.format)
                try set(
                    kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0,
                    to: AURenderCallbackStruct(inputProc: output.callback, inputProcRefCon: context)
                )
            }
            try Self.check(AudioUnitInitialize(unit), "AudioUnitInitialize")
        }

        func set<Value: BitwiseCopyable>(_ property: AudioUnitPropertyID, _ scope: AudioUnitScope, _ element: AudioUnitElement, to value: Value) throws {
            var value = value
            try Self.check(
                AudioUnitSetProperty(unit, property, scope, element, &value, UInt32(MemoryLayout<Value>.size)),
                "AudioUnitSetProperty(property: \(property), scope: \(scope), element: \(element))"
            )
        }

        /// Starts it anew if it runs already.
        func start() throws {
            try Self.check(AudioOutputUnitStop(unit), "AudioOutputUnitStop")
            try Self.check(AudioOutputUnitStart(unit), "AudioOutputUnitStart")
        }

        /// Records in the callback of the input.
        func capture(
            _ frames: Int,
            of format: AudioStreamBasicDescription,
            into samples: UnsafeMutableRawPointer,
            _ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
            _ time: UnsafePointer<AudioTimeStamp>
        ) -> OSStatus {
            var buffers = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: format.mChannelsPerFrame, mDataByteSize: UInt32(frames) * format.mBytesPerFrame, mData: samples)
            )
            return AudioUnitRender(unit, flags, time, 1, UInt32(frames), &buffers)
        }

        /// Afterwards no callback runs, and the unit cannot be used again.
        func dispose() {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }

        private static func check(_ status: OSStatus, _ operation: @autoclosure () -> String) throws {
            guard status == noErr else {
                throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [
                    NSDebugDescriptionErrorKey: "\(operation()) returned OSStatus \(status)",
                ])
            }
        }
    }
#endif
