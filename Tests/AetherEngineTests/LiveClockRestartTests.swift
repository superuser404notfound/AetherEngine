import Foundation
import Testing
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

    @Test("two keyframes in a row that were played in a row are the source repeating itself")
    func repeatedKeyframesAreAReplay() {
        var check = LiveClockRestartCheck()
        for value in UInt8(0)..<20 { Self.remember(&check, Self.keyframe(value)) }
        #expect(Self.replayIndex(&check, behindRestart: (UInt8(12)..<20).map(Self.keyframe)) == 1)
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
        for (others, isRemembered) in [(LiveClockRestartCheck.rememberedKeyframes - 2, true), (LiveClockRestartCheck.rememberedKeyframes, false)] {
            var check = LiveClockRestartCheck()
            Self.remember(&check, Self.keyframe(1))
            Self.remember(&check, Self.keyframe(2))
            for index in 0..<others { Self.remember(&check, other(index)) }
            #expect((Self.replayIndex(&check, behindRestart: [Self.keyframe(1), Self.keyframe(2)]) == 1) == isRemembered)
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

    @Test("an origin that restarts before the place where the session joined is a replay two keyframes later")
    func replayFromBeforeTheJoin() {
        var check = LiveClockRestartCheck()
        for value in UInt8(2)..<20 { Self.remember(&check, Self.keyframe(value)) }
        // The origin starts again at 0. 0 and 1 were never played here, 2 and 3 were.
        #expect(Self.replayIndex(&check, behindRestart: (UInt8(0)..<8).map(Self.keyframe)) == 3)
    }

    @Test("a repeated ident or a still picture behind a restart is not a replay")
    func lookAlikesBehindARestart() {
        let ident = Self.keyframe(100), still = Self.keyframe(150)
        var check = LiveClockRestartCheck()
        for bytes in [Self.keyframe(1), ident, Self.keyframe(2), still, still, still] { Self.remember(&check, bytes) }
        #expect(Self.replayIndex(&check, behindRestart: [Self.keyframe(200), ident, Self.keyframe(201), still, still,
                                                         still, Self.keyframe(202)]) == nil)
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
}
