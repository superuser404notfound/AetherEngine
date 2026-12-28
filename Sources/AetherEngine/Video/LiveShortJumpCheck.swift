import Foundation

/// Tells a short forward jump of a live source's clock from media that one stream alone has lost.
///
/// A live MPEG-TS source can step its clock a few seconds ahead in the middle of a program, with no
/// discontinuity flag and nothing missing, or lose a burst of every stream at once. Either way both
/// streams resume the same distance ahead. Written out as it is, that distance is a hole: picture and
/// sound stand still for its length. A gap in ONE stream is different. The other stream plays on
/// through it, so closing the gap would leave the two apart for good.
///
/// The native pump writes packets as it reads them and cannot take a decision back, so it decides
/// before it writes: on a jump in one stream it reads ahead until the other stream has answered, and
/// feeds what it read here. The software path's `LiveTimelineFold` folds first and takes the fold
/// back, which a decoder can absorb and a written segment cannot. Pump-thread-only.
struct LiveShortJumpCheck: Sendable {
    enum Verdict: Equatable, Sendable {
        /// The other stream made the jump too: the source's clock moved, or a burst of both was lost.
        case bothStreams
        /// The other stream played on: only the first one has a gap.
        case oneStream
        /// Not enough of the other stream has been read yet.
        case undecided
    }

    /// The shortest and the longest jump this check answers. From `longestSeconds` on the pump
    /// rebases without asking (`HLSSegmentProducer.discontinuityThresholdSeconds`).
    static let shortestSeconds = LiveTimelineFold.shortForwardSeconds
    static let longestSeconds = HLSSegmentProducer.discontinuityThresholdSeconds
    /// How close the two streams' jumps have to be in length to be the same one. They differ by the
    /// streams' packet spacing and by how far apart the two stood in the file.
    static let sameJumpToleranceSeconds = LiveTimelineFold.adoptToleranceSeconds
    /// How far the other stream plays on, without a jump, before the gap counts as the first one's alone.
    static let playedOnSeconds = LiveTimelineFold.lossEvidenceSeconds
    /// How far the stream that jumped runs on while the other one says nothing before the wait ends. That one
    /// has stopped, and nothing comes out while the pump reads ahead.
    static let longestWaitSeconds = 2.0
    /// Packets of the picture and the played sound the pump reads ahead for one decision, and packets of every
    /// stream. Past either the jump is left as it is.
    static let maximumLookaheadPackets = 512
    static let maximumPacketsRead = 4096

    static func isShortJump(_ seconds: Double) -> Bool {
        seconds >= shortestSeconds && seconds < longestSeconds
    }

    private let jumpSeconds: Double
    private let jumpedFrom: Double
    private var otherStartedAt: Double
    private var otherNewest: Double
    private var jumpedFirst = Double.nan

    /// `jumpSeconds` is how far the first stream jumped, `otherStreamSeconds` the newest source time
    /// of the other stream when it did (`.nan` when that stream has not delivered yet).
    /// `jumpedFromSeconds` is where the first stream stood before its jump. Broadcast streams send the
    /// picture a second or more ahead of its sound, and the sound up to that point is no playing on.
    init(jumpSeconds: Double, otherStreamSeconds: Double, jumpedFromSeconds: Double) {
        self.jumpSeconds = jumpSeconds
        jumpedFrom = jumpedFromSeconds
        otherStartedAt = otherStreamSeconds
        otherNewest = otherStreamSeconds
    }

    /// The next packet of the stream that jumped, at `seconds` of source time.
    mutating func jumpedStreamPacket(atSeconds seconds: Double) -> Verdict {
        guard seconds.isFinite else { return .undecided }
        if jumpedFirst.isNaN { jumpedFirst = seconds }
        return seconds - jumpedFirst >= Self.longestWaitSeconds ? .oneStream : .undecided
    }

    /// The next packet of the other stream, in read order, at `seconds` of source time.
    mutating func otherStreamPacket(atSeconds seconds: Double) -> Verdict {
        guard seconds.isFinite else { return .undecided }
        guard otherNewest.isFinite else {
            otherStartedAt = seconds
            otherNewest = seconds
            return .undecided
        }
        let step = seconds - otherNewest
        otherNewest = seconds
        if Self.isShortJump(step), abs(step - jumpSeconds) < Self.sameJumpToleranceSeconds { return .bothStreams }
        return seconds - max(otherStartedAt, jumpedFrom) >= Self.playedOnSeconds ? .oneStream : .undecided
    }
}
