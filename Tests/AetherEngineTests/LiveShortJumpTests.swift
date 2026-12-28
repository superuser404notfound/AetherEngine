import Testing
@testable import AetherEngine

/// A live MPEG-TS clock that jumps a few seconds ahead in the middle of a program, on the native path:
/// the pump closes the hole when both streams make the jump, and leaves a gap in one stream alone.
@Suite("Live short forward jump: both streams or one", .timeLimit(.minutes(3)))
struct LiveShortJumpTests {
    /// The other stream's packets behind the first stream's jump: `before` of them on the old clock, then
    /// its own jump of `jump` seconds, 32 ms apart like AC-3.
    private static func verdict(firstJumped: Double, otherJumps jump: Double?, afterPackets before: Int,
                                otherKnown: Bool = true, jumpedFrom: Double = 100) -> LiveShortJumpCheck.Verdict {
        var check = LiveShortJumpCheck(jumpSeconds: firstJumped, otherStreamSeconds: otherKnown ? 100 : .nan,
                                       jumpedFromSeconds: jumpedFrom)
        var time = 100.0
        for index in 0..<200 {
            time += 0.032
            if let jump, index == before { time += jump }
            let verdict = check.otherStreamPacket(atSeconds: time)
            if verdict != .undecided { return verdict }
        }
        return .undecided
    }

    @Test("the other stream making the same jump within its next packets is the clock jumping",
          arguments: [2.0, 5.0, 8.0], [0, 1, 12])
    func bothStreamsJump(seconds: Double, after: Int) {
        #expect(Self.verdict(firstJumped: seconds, otherJumps: seconds, afterPackets: after) == .bothStreams)
        // The two jumps differ by the streams' own spacing.
        #expect(Self.verdict(firstJumped: seconds, otherJumps: seconds + 0.3, afterPackets: after) == .bothStreams)
    }

    @Test("the other stream playing on for a second is a gap in the first one alone")
    func otherStreamPlaysOn() {
        #expect(Self.verdict(firstJumped: 5, otherJumps: nil, afterPackets: 0) == .oneStream)
        // It jumps too, but only after it had played on past the first one's gap.
        #expect(Self.verdict(firstJumped: 5, otherJumps: 5, afterPackets: 40) == .oneStream)
    }

    @Test("sound that was sent behind its picture is not playing on until it has caught up")
    func pictureAheadOfItsSound() {
        // The picture jumped from 101.5 s with its sound at 100 s: 47 packets of sound still belong before the step.
        #expect(Self.verdict(firstJumped: 5, otherJumps: 5, afterPackets: 47, jumpedFrom: 101.5) == .bothStreams)
        #expect(Self.verdict(firstJumped: 5, otherJumps: nil, afterPackets: 0, jumpedFrom: 101.5) == .oneStream)
    }

    @Test("a jump of another length in the other stream is not the same jump")
    func differentLengths() {
        #expect(Self.verdict(firstJumped: 3, otherJumps: 7, afterPackets: 2) == .oneStream)
    }

    @Test("a stream that had not delivered before the jump is judged from its first packet on")
    func otherStreamStartsLate() {
        #expect(Self.verdict(firstJumped: 5, otherJumps: 5, afterPackets: 3, otherKnown: false) == .bothStreams)
        #expect(Self.verdict(firstJumped: 5, otherJumps: nil, afterPackets: 0, otherKnown: false) == .oneStream)
    }

    @Test("only jumps from two seconds up to the rebase threshold are asked about")
    func range() {
        #expect(!LiveShortJumpCheck.isShortJump(LiveShortJumpCheck.shortestSeconds - 0.01))
        #expect(LiveShortJumpCheck.isShortJump(LiveShortJumpCheck.shortestSeconds))
        #expect(LiveShortJumpCheck.isShortJump(LiveShortJumpCheck.longestSeconds - 0.01))
        #expect(!LiveShortJumpCheck.isShortJump(LiveShortJumpCheck.longestSeconds))
        #expect(!LiveShortJumpCheck.isShortJump(-5))
        // A step of the other stream under two seconds is its own spacing or a small loss, never the jump.
        #expect(Self.verdict(firstJumped: 2.2, otherJumps: 1.9, afterPackets: 0) == .oneStream)
    }

    @Test("a jump while the other stream says nothing is decided after two seconds")
    func otherStreamHasStopped() {
        var check = LiveShortJumpCheck(jumpSeconds: 5, otherStreamSeconds: 100, jumpedFromSeconds: 100)
        #expect(check.jumpedStreamPacket(atSeconds: 105) == .undecided)
        #expect(check.jumpedStreamPacket(atSeconds: 106.9) == .undecided)
        #expect(check.jumpedStreamPacket(atSeconds: 107) == .oneStream)
    }
}
