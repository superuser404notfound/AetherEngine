import Foundation
import AVFoundation
import CoreMedia
import Testing
@testable import AetherEngine

@Suite("LiveFastJoin")
struct LiveFastJoinTests {

    @Test("fast-join shortens ringless pre-keyframe audio alignment wait to 0.45 s vs default 3.0 s")
    func directLiveFastJoinAlignmentWaitShortensPreKeyframeAudioDrop() {
        #expect(SoftwareLiveJoinPolicy.directLiveFastJoinAlignmentWaitSeconds == 0.45)
        #expect(SoftwareLiveJoinPolicy.maximumAlignmentWaitSeconds == 3.0)

        // Below 0.45 s both policies still drop pre-keyframe audio.
        #expect(SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
            waited: 0.40,
            droppedSpanSeconds: 0.4,
            maxWaitSeconds: SoftwareLiveJoinPolicy.directLiveFastJoinAlignmentWaitSeconds
        ))
        #expect(SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
            waited: 0.40,
            droppedSpanSeconds: 0.4
        ))

        // At and past 0.45 s, fast-join stops dropping while default (3.0 s) still drops.
        #expect(!SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
            waited: 0.45,
            droppedSpanSeconds: 0.45,
            maxWaitSeconds: SoftwareLiveJoinPolicy.directLiveFastJoinAlignmentWaitSeconds
        ))
        #expect(!SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
            waited: 0.50,
            droppedSpanSeconds: 0.5,
            maxWaitSeconds: SoftwareLiveJoinPolicy.directLiveFastJoinAlignmentWaitSeconds
        ))
        #expect(SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
            waited: 0.50,
            droppedSpanSeconds: 0.5
        ))

        // Default stops at 3.0 s.
        #expect(!SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
            waited: 3.0,
            droppedSpanSeconds: 0.5
        ))

        // Span cap still stops dropping early under fast-join as well.
        #expect(!SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
            waited: 0.1,
            droppedSpanSeconds: SoftwareLiveJoinPolicy.maximumAlignmentSkipSeconds,
            maxWaitSeconds: SoftwareLiveJoinPolicy.directLiveFastJoinAlignmentWaitSeconds
        ))
    }

    @Test("NativeAVPlayerHost fast-join witness constants and hold-ending classification")
    func nativeFastJoinConstantsAndHoldWitnessEndings() {
        #expect(NativeAVPlayerHost.liveFastJoinWitnessInterval == 0.03)
        #expect(NativeAVPlayerHost.liveFastJoinMinimumBufferAhead == 0.8)

        #expect(NativeAVPlayerHost.liveJoinHoldWitnessEnding(
            itemIsCurrent: false,
            waitWasCutShort: false,
            oneShotSpent: false,
            hostWantsToPlay: true,
            isWaitingToPlay: true
        ) == .itemReplaced)

        #expect(NativeAVPlayerHost.liveJoinHoldWitnessEnding(
            itemIsCurrent: true,
            waitWasCutShort: true,
            oneShotSpent: true,
            hostWantsToPlay: true,
            isWaitingToPlay: true
        ) == .cutShort)

        #expect(NativeAVPlayerHost.liveJoinHoldWitnessEnding(
            itemIsCurrent: true,
            waitWasCutShort: false,
            oneShotSpent: true,
            hostWantsToPlay: true,
            isWaitingToPlay: true
        ) == .holdEnded)

        #expect(NativeAVPlayerHost.liveJoinHoldWitnessEnding(
            itemIsCurrent: true,
            waitWasCutShort: false,
            oneShotSpent: false,
            hostWantsToPlay: false,
            isWaitingToPlay: true
        ) == .holdEnded)

        #expect(NativeAVPlayerHost.liveJoinHoldWitnessEnding(
            itemIsCurrent: true,
            waitWasCutShort: false,
            oneShotSpent: false,
            hostWantsToPlay: true,
            isWaitingToPlay: false
        ) == .holdEnded)

        #expect(NativeAVPlayerHost.liveJoinHoldWitnessEnding(
            itemIsCurrent: true,
            waitWasCutShort: false,
            oneShotSpent: false,
            hostWantsToPlay: true,
            isWaitingToPlay: true
        ) == nil)
    }

    private func makeSilentAudioBuffer(pts: Double, samples: Int = 512, sampleRate: Int32 = 48000) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRate),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0
        )
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0, layout: nil,
            magicCookieSize: 0, magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &format
        ) == noErr, let format else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: samples * 4,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: samples * 4,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &block
        ) == noErr, let block else { return nil }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: sampleRate),
            presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: sampleRate),
            decodeTimeStamp: .invalid
        )
        var out: CMSampleBuffer?
        guard CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: block, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format,
            sampleCount: CMItemCount(samples),
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &out
        ) == noErr else { return nil }
        return out
    }

    @Test("AudioOutput.silenceAndDisableForTeardown mutes output, retires epoch, ends preroll, and blocks clock starts")
    func audioOutputSilenceAndDisableForTeardown() throws {
        let output = AudioOutput()
        defer { output.stop() }
        let buffer = try #require(makeSilentAudioBuffer(pts: 1.0))
        let epochBefore = output.epoch
        #if DEBUG
        output.holdPrerollForTesting(rate: 1.0)
        #expect(output.prerollPending)
        #endif

        output.silenceAndDisableForTeardown()

        #expect(output.renderer.volume == 0)
        #expect(output.epoch != epochBefore)
        #expect(!output.prerollPending)
        #expect(output.enqueue(sampleBuffer: buffer, ifEpoch: epochBefore) == false)

        output.setRate(1.0)
        #expect(output.synchronizer.rate == 0)

        output.seekClock(to: CMTime(seconds: 2.0, preferredTimescale: 90000), rate: 1.0)
        #expect(output.synchronizer.rate == 0)
    }
}
