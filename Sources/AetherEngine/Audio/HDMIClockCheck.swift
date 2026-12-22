import AVFoundation
import Foundation
import os

/// Which clock tvOS runs the output mix on. Bursts only reach the receiver unchanged on the HDMI device's
/// own clock; on Apple's time-sync clock they arrive as noise or as plain PCM (AE#1302).
enum HDMIClockVerdict: Equatable, Sendable {
    case hdmi
    case timeSync
    /// Too few render cycles to tell.
    case unknown

    /// Enough cycles to call the time-sync clock.
    static let cyclesNeeded = 8
    /// On the HDMI clock the rate moves from the first cycles on. One odd cycle alone proves nothing.
    static let movedCyclesNeeded = 3

    /// `movedCycles` counts the cycles that `moved` said yes to.
    static func judge(cycles: Int, movedCycles: Int) -> HDMIClockVerdict {
        if movedCycles >= movedCyclesNeeded { return .hdmi }
        return cycles >= cyclesNeeded ? .timeSync : .unknown
    }

    /// The time-sync clock reports an `AudioTimeStamp.mRateScalar` of exactly 1 in every cycle, the HDMI
    /// clock a few millionths beside it.
    static func moved(rateScalar: Double) -> Bool {
        rateScalar != 1 && abs(rateScalar - 1) < 0.001
    }
}

#if os(tvOS)
/// Runs a silent Remote IO unit until the clock is known.
enum HDMIClockCheck {
    private static let timeoutSeconds = 1.0

    private final class Counter: Sendable {
        let state = OSAllocatedUnfairLock(initialState: (cycles: 0, moved: 0))
        var verdict: HDMIClockVerdict {
            let now = state.withLock { $0 }
            return HDMIClockVerdict.judge(cycles: now.cycles, movedCycles: now.moved)
        }
    }

    /// `patience`: how long the time-sync clock has to be seen before it counts.
    /// Blocks on the audio server and on up to a second of cycles, so it runs off the caller's actor.
    @concurrent
    static func run(channels: Int, sampleRate: Double, patience: Double = 0,
                    stillCurrent: @MainActor @Sendable () -> Bool) async -> HDMIClockVerdict {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_RemoteIO,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var made: AudioUnit?
        guard let component = AudioComponentFindNext(nil, &description),
              AudioComponentInstanceNew(component, &made) == noErr, let unit = made else { return .unknown }
        let counter = Counter()
        defer {
            AudioOutputUnitStop(unit)
            AudioUnitUninitialize(unit)
            AudioComponentInstanceDispose(unit)
            withExtendedLifetime(counter) {}
        }
        let bytesPerFrame = UInt32(2 * channels)
        var format = AudioStreamBasicDescription(
            mSampleRate: sampleRate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: bytesPerFrame, mFramesPerPacket: 1, mBytesPerFrame: bytesPerFrame,
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var callback = AURenderCallbackStruct(inputProc: { refCon, _, timeStamp, _, _, ioData in
            if timeStamp.pointee.mFlags.contains(.rateScalarValid) {
                let moved = HDMIClockVerdict.moved(rateScalar: timeStamp.pointee.mRateScalar)
                Unmanaged<Counter>.fromOpaque(refCon).takeUnretainedValue().state.withLockIfAvailable {
                    $0.cycles += 1
                    if moved { $0.moved += 1 }
                }
            }
            if let ioData {
                for buffer in UnsafeMutableAudioBufferListPointer(ioData) {
                    if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
                }
            }
            return noErr
        }, inputProcRefCon: Unmanaged.passUnretained(counter).toOpaque())
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &format,
                                   UInt32(MemoryLayout<AudioStreamBasicDescription>.size)) == noErr,
              AudioUnitSetProperty(unit, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &callback,
                                   UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(unit) == noErr, AudioOutputUnitStart(unit) == noErr else { return .unknown }
        let started = Date()
        func waited() -> Double { Date().timeIntervalSince(started) }
        while await stillCurrent() {
            let verdict = counter.verdict
            if verdict == .hdmi { break }
            if verdict == .timeSync, waited() >= patience { break }
            if waited() >= max(timeoutSeconds, patience) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        let verdict = counter.verdict
        let seen = counter.state.withLock { $0 }
        EngineLog.emit("[Passthrough] output clock: \(verdict) after \(Int(waited() * 1000))ms, "
                       + "\(seen.moved) of \(seen.cycles) cycles beside 1", category: .engine)
        return verdict
    }
}
#endif
