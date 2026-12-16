import AVFoundation
import AudioToolbox
import CoreAudio
import Foundation
import os

/// Apple's voice isolation (the AUSoundIsolation unit), applied to 16 kHz mono audio as it is recorded.
/// The unit delays audio by `latencyFrames`; `flush()` returns the delayed tail when recording stops.
/// Not thread-safe: use it from one queue.
final class VoiceIsolationProcessor {
    private var unit: AudioUnit?
    private let maxFrames: UInt32
    private let input: UnsafeMutablePointer<Float32>
    private let output: UnsafeMutablePointer<Float32>
    private var pendingFrames: UInt32 = 0
    private var sampleTime: Float64 = 0
    private(set) var latencyFrames = 0
    private let logger = Logger(subsystem: AppConstants.logSubsystem, category: "VoiceIsolation")

    init?(sampleRate: Double = 16_000, maxFrames: UInt32 = 4_096) {
        self.maxFrames = maxFrames
        input = .allocate(capacity: Int(maxFrames))
        output = .allocate(capacity: Int(maxFrames))
        input.initialize(repeating: 0, count: Int(maxFrames))
        output.initialize(repeating: 0, count: Int(maxFrames))

        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_AUSoundIsolation,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let component = AudioComponentFindNext(nil, &description) else { return nil }
        var instance: AudioUnit?
        guard AudioComponentInstanceNew(component, &instance) == noErr, let instance else { return nil }
        unit = instance

        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let formatSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var framesPerSlice = maxFrames
        var callback = AURenderCallbackStruct(
            inputProc: { context, _, _, _, frameCount, data -> OSStatus in
                let processor = Unmanaged<VoiceIsolationProcessor>.fromOpaque(context).takeUnretainedValue()
                guard let buffers = UnsafeMutableAudioBufferListPointer(data), let destination = buffers.first?.mData else {
                    return noErr
                }
                let count = Int(min(frameCount, processor.pendingFrames))
                let target = destination.assumingMemoryBound(to: Float32.self)
                target.update(from: processor.input, count: count)
                if count < Int(frameCount) { (target + count).initialize(repeating: 0, count: Int(frameCount) - count) }
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        let setup: [OSStatus] = [
            AudioUnitSetProperty(instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format, formatSize),
            AudioUnitSetProperty(instance, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 0, &format, formatSize),
            AudioUnitSetProperty(
                instance, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0, &framesPerSlice,
                UInt32(MemoryLayout<UInt32>.size)),
            AudioUnitSetProperty(
                instance, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
        ]
        // The high-quality model (macOS 15+), chosen before the unit loads its model.
        AudioUnitSetParameter(
            instance, AudioUnitParameterID(kAUSoundIsolationParam_SoundToIsolate), kAudioUnitScope_Global, 0,
            AudioUnitParameterValue(kAUSoundIsolationSoundType_HighQualityVoice), 0)
        let initialized = setup.allSatisfy { $0 == noErr } ? AudioUnitInitialize(instance) : noErr
        if let failure = (setup + [initialized]).first(where: { $0 != noErr }) {
            logger.error("Voice isolation unavailable: \(failure, privacy: .public)")
            AudioComponentInstanceDispose(instance)
            unit = nil
            return nil
        }
        AudioUnitSetParameter(
            instance, AudioUnitParameterID(kAUSoundIsolationParam_WetDryMixPercent), kAudioUnitScope_Global, 0, 100, 0)
        var latency: Float64 = 0
        var latencySize = UInt32(MemoryLayout<Float64>.size)
        AudioUnitGetProperty(instance, kAudioUnitProperty_Latency, kAudioUnitScope_Global, 0, &latency, &latencySize)
        latencyFrames = Int((latency * sampleRate).rounded())
    }

    deinit {
        if let unit {
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
        }
        input.deallocate()
        output.deallocate()
    }

    /// Clears the unit's state for a new recording.
    func reset() {
        guard let unit else { return }
        AudioUnitReset(unit, kAudioUnitScope_Global, 0)
        sampleTime = 0
    }

    /// Replaces `samples` with isolated audio (delayed by `latencyFrames`).
    func process(_ samples: UnsafeMutablePointer<Int16>, count: Int) {
        var offset = 0
        while offset < count {
            let frames = min(count - offset, Int(maxFrames))
            for i in 0..<frames { input[i] = Float32(samples[offset + i]) / 32_768 }
            render(frames)
            for i in 0..<frames {
                samples[offset + i] = Int16(max(-32_768, min(32_767, output[i] * 32_768)))
            }
            offset += frames
        }
    }

    /// The audio still inside the unit, rendered by feeding silence.
    func flush() -> [Int16] {
        var tail: [Int16] = []
        var remaining = latencyFrames
        while remaining > 0 {
            let frames = min(remaining, Int(maxFrames))
            input.update(repeating: 0, count: frames)
            render(frames)
            for i in 0..<frames { tail.append(Int16(max(-32_768, min(32_767, output[i] * 32_768)))) }
            remaining -= frames
        }
        return tail
    }

    private func render(_ frames: Int) {
        guard let unit else {
            output.update(from: input, count: frames)
            return
        }
        pendingFrames = UInt32(frames)
        var flags = AudioUnitRenderActionFlags()
        var timestamp = AudioTimeStamp()
        timestamp.mFlags = .sampleTimeValid
        timestamp.mSampleTime = sampleTime
        var bufferList = AudioBufferList(
            mNumberBuffers: 1,
            mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(frames * 4), mData: output)
        )
        let status = AudioUnitRender(unit, &flags, &timestamp, 0, UInt32(frames), &bufferList)
        if status != noErr {
            output.update(from: input, count: frames)
        } else if let rendered = bufferList.mBuffers.mData, rendered != UnsafeMutableRawPointer(output) {
            // The unit may hand back its own buffer instead of filling ours.
            output.update(from: rendered.assumingMemoryBound(to: Float32.self), count: frames)
        }
        sampleTime += Float64(frames)
    }
}
