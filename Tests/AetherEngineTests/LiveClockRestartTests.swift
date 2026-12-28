import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A live MPEG-TS source that starts its clock again from zero, on the native path. A source that
/// carries on with new media does that at a file boundary or in the middle of a program. An origin
/// that restarted its stream does it too, and sends pictures again that were already played (#405).
@Suite("Live clock restart: new media or a replay", .timeLimit(.minutes(3)))
struct LiveClockRestartTests {
    private static func keyframe(_ value: UInt8) -> [UInt8] {
        [0, 0, 0, 1, 0x65, value, value &+ 1, value &+ 2]
    }

    private static func remember(_ check: inout LiveClockRestartCheck, _ bytes: [UInt8]) {
        bytes.withUnsafeBytes { check.remember(keyframe: $0) }
    }

    @Test("keyframes that were not played before the restart are new media")
    func unseenKeyframesAreNewMedia() {
        var check = LiveClockRestartCheck()
        for value in UInt8(0)..<20 { Self.remember(&check, Self.keyframe(value)) }
        #expect(Self.replayIndex(&check, behindRestart: (UInt8(200)..<220).map(Self.keyframe)) == nil)
    }

    @Test("three keyframes in a row that were played in a row are the source repeating itself")
    func repeatedKeyframesAreAReplay() {
        var check = LiveClockRestartCheck()
        for value in UInt8(0)..<20 { Self.remember(&check, Self.keyframe(value)) }
        #expect(Self.replayIndex(&check, behindRestart: (UInt8(12)..<20).map(Self.keyframe)) == 2)
    }

    @Test("files that all open on the same picture are new media at every restart")
    func filesThatOpenOnTheSamePicture() {
        var check = LiveClockRestartCheck()
        for file in 0..<6 {
            let pictures = [Self.keyframe(0)] + (0..<8).map { Self.keyframe(UInt8(10 + file * 10 + $0)) }
            #expect(Self.replayIndex(&check, behindRestart: pictures) == nil)
        }
    }

    @Test("only the latest keyframes are remembered")
    func historyIsBounded() {
        func other(_ index: Int) -> [UInt8] { [UInt8(index & 0xFF), UInt8(index >> 8), 7] }
        for (others, isRemembered) in [(LiveClockRestartCheck.rememberedKeyframes - 3, true), (LiveClockRestartCheck.rememberedKeyframes, false)] {
            var check = LiveClockRestartCheck()
            Self.remember(&check, Self.keyframe(1))
            Self.remember(&check, Self.keyframe(2))
            Self.remember(&check, Self.keyframe(3))
            for index in 0..<others { Self.remember(&check, other(index)) }
            #expect((Self.replayIndex(&check, behindRestart: [Self.keyframe(1), Self.keyframe(2), Self.keyframe(3)]) == 2) == isRemembered)
        }
    }

    /// Feeds keyframes behind a restart the way the pump does and returns the index of the one called a replay.
    private static func replayIndex(_ check: inout LiveClockRestartCheck, behindRestart keyframes: [[UInt8]]) -> Int? {
        check.restartSeen()
        for (index, bytes) in keyframes.enumerated() {
            if bytes.withUnsafeBytes({ check.repeatsPlayedMedia(keyframe: $0) }) { return index }
            remember(&check, bytes)
        }
        return nil
    }

    @Test("an origin that restarts before the place where the session joined is a replay three keyframes later")
    func replayFromBeforeTheJoin() {
        var check = LiveClockRestartCheck()
        for value in UInt8(2)..<20 { Self.remember(&check, Self.keyframe(value)) }
        // The origin starts again at 0. 0 and 1 were never played here, 2 and 3 were.
        #expect(Self.replayIndex(&check, behindRestart: (UInt8(0)..<8).map(Self.keyframe)) == 4)
    }

    @Test("a repeated ident or a still picture behind a restart is not a replay")
    func lookAlikesBehindARestart() {
        let ident = Self.keyframe(100), still = Self.keyframe(150)
        var check = LiveClockRestartCheck()
        for bytes in [Self.keyframe(1), ident, Self.keyframe(2), still, still, still] { Self.remember(&check, bytes) }
        #expect(Self.replayIndex(&check, behindRestart: [Self.keyframe(200), ident, Self.keyframe(201), still, still,
                                                         still, Self.keyframe(202)]) == nil)
    }

    /// x264 flips `idr_pic_id` on every IDR, so the keyframes of one still picture come as two that alternate.
    @Test("a still picture whose keyframes alternate is not a replay", arguments: [false, true], [2, 4, 9])
    func alternatingStill(wasOnScreenBefore: Bool, length: Int) {
        let still = (0..<length).map { Self.keyframe($0.isMultiple(of: 2) ? 100 : 150) }
        var check = LiveClockRestartCheck()
        for bytes in (UInt8(0)..<10).map(Self.keyframe) + (wasOnScreenBefore ? still : []) { Self.remember(&check, bytes) }
        #expect(Self.replayIndex(&check, behindRestart: still + (UInt8(200)..<210).map(Self.keyframe)) == nil)
    }

    @Test("a program that repeats pictures of its own behind the restart is not a replay")
    func programThatRepeatsItself() {
        var check = LiveClockRestartCheck()
        for value in UInt8(0)..<10 { Self.remember(&check, Self.keyframe(value)) }
        let opening = (UInt8(100)..<104).map(Self.keyframe)
        #expect(Self.replayIndex(&check, behindRestart: opening + opening + opening) == nil)
        // Behind the next restart they were played before.
        #expect(Self.replayIndex(&check, behindRestart: opening) == 2)
    }

    @Test("the comparison ends a few keyframes behind the restart, and without a restart it never runs")
    func comparisonIsBounded() {
        let played = (UInt8(0)..<20).map(Self.keyframe)
        var check = LiveClockRestartCheck()
        for bytes in played { Self.remember(&check, bytes) }
        for bytes in played { #expect(!bytes.withUnsafeBytes { check.repeatsPlayedMedia(keyframe: $0) }) }
        let fresh = (0..<LiveClockRestartCheck.followedKeyframes).map { Self.keyframe(UInt8(100 + $0)) }
        #expect(Self.replayIndex(&check, behindRestart: fresh + played) == nil)
    }

    // MARK: The no-cut watchdog across a clock step

    @Test("a window that crosses a backward clock step still reads the video time it covered")
    func watchdogWindowAcrossAStep() {
        // 4 s of pictures, then the clock steps back 95443.7 s and 6 s more arrive.
        let tb = 1.0 / 90_000
        let before: Int64 = 4 * 90_000
        let first: Int64 = 100 * 90_000
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: first, last: first + 6 * 90_000, beforeSeam: before,
                                                     timeBaseSeconds: tb) == 10)
        // Read straight across the step, the same window went backwards.
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: 8_589_934_592 + first, last: first, beforeSeam: 0,
                                                     timeBaseSeconds: tb) < 0)
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: Int64.min, last: Int64.min, beforeSeam: 0,
                                                     timeBaseSeconds: tb) == -1)
        #expect(NoCutStallWatchdog.ptsAdvanceSeconds(first: Int64.min, last: Int64.min, beforeSeam: before,
                                                     timeBaseSeconds: tb) == 4)
    }

    // MARK: Sound that starts late after the step

    @Test("sound that starts seconds after a clock step keeps its place against the picture")
    func lateSoundKeepsItsPlace() {
        let tb = AVRational(num: 1, den: 90_000)
        // The picture restarted at 1.48 s of the new clock and is 12 s in; the step put it at 40 s of output.
        let videoShift: Int64 = 8_589_934_592 + 133_200 - 3_600_000
        let lastVideo: Int64 = 8_589_934_592 + 133_200 + 1_080_000
        // The sound starts at 11.38 s of the new clock: silent until then, or a stream followed late.
        let firstSound: Int64 = 8_589_934_592 + 1_024_200
        let shift = HLSSegmentProducer.sharedClockAudioShift(
            audioDts: firstSound, videoShift: videoShift, lastVideoSourceDts: lastVideo,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10)
        #expect(shift == videoShift)
        // Snapped onto the step itself, that packet would play 9.9 s before the picture it belongs to.
        #expect(HLSSegmentProducer.seamDerivedAudioShift(audioBoundarySrcDts: firstSound, seamOutAudioTb: 3_600_000)
                - videoShift == 891_000)
        // A stream that first appears behind the restart is not lifted by 2^33: same clock, one wrap lower.
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: 1_024_200, videoShift: videoShift, lastVideoSourceDts: lastVideo,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10) == videoShift - 8_589_934_592)
        // Sound that crosses a step of a few seconds first lands the step away from a picture still before
        // it. Half the step is the most it may be off to count as next to the picture.
        #expect(HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: 3) == 1.5)
        #expect(HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: -5) == 2.5)
        #expect(HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: 94_100)
                == HLSSegmentProducer.maximumSharedClockSeconds)
        let before: Int64 = 100 * 90_000, shiftBefore: Int64 = 40 * 90_000
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: before + 3 * 90_000, videoShift: shiftBefore, lastVideoSourceDts: before,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 1.5) == nil)
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: before + 3 * 90_000, videoShift: shiftBefore + 3 * 90_000,
            lastVideoSourceDts: before + 3 * 90_000 + 3_000, videoTimeBase: tb, audioTimeBase: tb,
            toleranceSeconds: 1.5) == shiftBefore + 3 * 90_000)
        // Sound an hour from its picture behind a step of hours is on a clock of its own.
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: 6 * 3_600 * 90_000, videoShift: 0, lastVideoSourceDts: 5 * 3_600 * 90_000,
            videoTimeBase: tb, audioTimeBase: tb,
            toleranceSeconds: HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: 20_600)) == nil)
        // An audio packet that is across a step the picture has not reached is not on its clock yet.
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: firstSound, videoShift: 117_564_919, lastVideoSourceDts: 120_984_585,
            videoTimeBase: tb, audioTimeBase: tb, toleranceSeconds: 10) == nil)
    }

    @Test("on a source that announces its discontinuities, sound on the picture's clock keeps its place")
    func announcedDiscontinuity() {
        let tb = AVRational(num: 1, den: 90_000), wrap: Int64 = 8_589_934_592
        func shift(sound: Int64, picture: Int64, videoShift: Int64, step: Double) -> Int64? {
            HLSSegmentProducer.sharedClockAudioShift(
                audioDts: sound, videoShift: videoShift, lastVideoSourceDts: picture, videoTimeBase: tb, audioTimeBase: tb,
                toleranceSeconds: HLSSegmentProducer.sharedClockToleranceSeconds(
                    audioStepSeconds: step, sourceAnnouncesDiscontinuities: true))
        }
        // libavformat takes its wrap correction back: the first sound behind the step comes 303 ms after the first
        // picture. Snapped onto the step it would play that much early.
        #expect(shift(sound: 4_015_740, picture: 3_988_500, videoShift: -2_574_000, step: -95_443.7) == -2_574_000)
        // Sound that starts 3 s into the new program arrives next to the picture of that moment.
        #expect(shift(sound: 403_200, picture: 399_600, videoShift: -2_574_000, step: 94_100) == -2_574_000)
        // An ad creative whose sound runs 5 s off its picture has a clock of its own and is left to the snap.
        #expect(shift(sound: 850_000, picture: 400_000, videoShift: -15_675_000, step: 94_100) == nil)
        // The picture has not crossed the step yet.
        #expect(shift(sound: wrap + 131_580, picture: 121_074_750, videoShift: 119_278_500, step: 94_100) == nil)
    }

    @Test("the tolerance for announced discontinuities is the smaller one")
    func announcedTolerance() {
        func tolerance(_ step: Double?, _ announces: Bool) -> Double {
            HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: step, sourceAnnouncesDiscontinuities: announces)
        }
        #expect(tolerance(nil, true) == HLSSegmentProducer.announcedSharedClockSeconds)
        #expect(tolerance(94_100, true) == HLSSegmentProducer.announcedSharedClockSeconds)
        #expect(tolerance(3, true) == 1.5)
        #expect(tolerance(nil, false) == HLSSegmentProducer.discontinuityThresholdSeconds)
        #expect(tolerance(94_100, false) == HLSSegmentProducer.maximumSharedClockSeconds)
    }

    @Test("a jump of a bridge's timeline is not applied again at the next seam")
    func bridgeJumpIsAppliedOnce() {
        // The new program's sound starts 2 s late: the bridge is fed on without a gap and jumps by 2 s.
        let first = HLSSegmentProducer.bridgeJumpTicks(fedShift: 1_180_000, wantedShift: 1_000_000, leadTicks: 0)
        #expect(first == 180_000)
        // The next seam moves picture and sound alike. What it is fed is still 2 s short, and it has jumped those.
        #expect(HLSSegmentProducer.bridgeJumpTicks(fedShift: 5_180_000, wantedShift: 5_000_000, leadTicks: first) == 0)
        #expect(HLSSegmentProducer.bridgeJumpTicks(fedShift: 5_198_000, wantedShift: 5_000_000, leadTicks: first) == 18_000)
        #expect(HLSSegmentProducer.bridgeJumpTicks(fedShift: 5_100_000, wantedShift: 5_000_000, leadTicks: first) < 0)
    }

    @Test("sound one 33-bit wrap from the picture has a clock of its own where discontinuities are announced")
    func announcedWrap() {
        let tb = AVRational(num: 1, den: 90_000), wrap: Int64 = 8_589_934_592
        func shift(_ acrossWrap: Bool) -> Int64? {
            HLSSegmentProducer.sharedClockAudioShift(
                audioDts: wrap - 45_000, videoShift: -15_675_000, lastVideoSourceDts: 3_000, videoTimeBase: tb, audioTimeBase: tb,
                toleranceSeconds: 2, acrossWrap: acrossWrap)
        }
        #expect(shift(true) == wrap - 15_675_000)
        #expect(shift(false) == nil)
    }

    @Test("sound that is first across a step to a higher clock waits for the picture")
    func soundFirstOntoAHigherClock() {
        let tb = AVRational(num: 1, den: 90_000)
        // The picture is at the end of a program libavformat lifted by one wrap. The next one starts at 1321 s.
        let step = Double(118_924_080 - 8_597_258_672) / 90_000
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: 118_924_080, videoShift: 8_566_661_636, lastVideoSourceDts: 8_597_258_451, videoTimeBase: tb, audioTimeBase: tb,
            toleranceSeconds: HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: step)) == nil)
        // The step back when libavformat ends its correction is one wrap exactly, and needs no picture.
        let wrap: Int64 = 8_589_934_592
        #expect(HLSSegmentProducer.sharedClockAudioShift(
            audioDts: 3_990_000, videoShift: 8_587_170_205, lastVideoSourceDts: wrap + 3_988_000, videoTimeBase: tb, audioTimeBase: tb,
            toleranceSeconds: HLSSegmentProducer.sharedClockToleranceSeconds(audioStepSeconds: -95_443.7)) == 8_587_170_205 - wrap)
    }
}
