import Foundation

/// The timeline fold of each audio track a live session keeps but does not play.
///
/// The playing track's offset moves only when that track crosses a seam. A kept track that crosses it earlier
/// would be timed with the old offset, a whole jump away from its last packet, and lose its backlog. So each one
/// finds its own seams against the same video, by the same rule for short jumps. Both live loops use it: the
/// read loop without a ring for its backlog, and the DVR reader for the tracks it stores. Demux thread only.
struct LiveAlternateFolds {
    private var folds: [Int32: LiveTimelineFold]

    init(streams: [Int32]) {
        folds = Dictionary(uniqueKeysWithValues: streams.map { ($0, LiveTimelineFold(foldsShortForwardJumps: true)) })
    }

    var ignoresShortBackwardSteps = false {
        didSet {
            guard ignoresShortBackwardSteps != oldValue else { return }
            for stream in Array(folds.keys) { folds[stream]?.ignoresShortBackwardSteps = ignoresShortBackwardSteps }
        }
    }

    mutating func observeVideo(rawSeconds: Double) {
        for stream in folds.keys { folds[stream]?.observe(.video, rawSeconds: rawSeconds) }
    }

    /// The offset for this packet of `stream`, where `playing` is the fold of the picture and the playing track.
    ///
    /// A packet that reads next to the picture or the playing track on the source's clock takes that stream's
    /// offset, so a switch starts the track exactly on the timeline the picture is on. That also holds for a
    /// track that crossed a clock restart first, whose own estimate is off by however early its sound ended,
    /// and for one a reconnect stepped back alone: the replay guard does not look at kept tracks.
    /// A packet across a jump the others have not reached keeps the track's own fold.
    mutating func offsetSeconds(for stream: Int32, rawSeconds: Double, playing: LiveTimelineFold) -> Double {
        guard playing.hasObserved else { return 0 }
        var fold = folds[stream] ?? LiveTimelineFold(foldsShortForwardJumps: true)
        fold.ignoresShortBackwardSteps = ignoresShortBackwardSteps
        defer { folds[stream] = fold }
        if !fold.hasObserved, !playing.hasObservedVideo {
            fold.alignFirstAudio(to: playing, rawSeconds: rawSeconds)
        } else {
            fold.alignVideoOrigin(to: playing)
            fold.alignVideoClockShiftIfSameTimeline(to: playing)
            fold.observe(.audio, rawSeconds: rawSeconds)
        }
        let own = fold.offsetSeconds(for: .audio)
        if fold.isPastShortJumps(.audio, rawSeconds: rawSeconds),
           let seat = playing.sharedClockSeat(rawSeconds: rawSeconds) {
            if fold.currentSeat(for: .audio) != seat { fold.seat(.audio, on: seat) }
            fold.syncVideo(from: playing)
            return seat.totalOffset
        }
        let played = playing.offsetSeconds(for: .audio)
        return abs(own - played) < LiveTimelineFold.adoptToleranceSeconds ? played : own
    }

    func alignedRawSeconds(for stream: Int32, rawSeconds: Double) -> Double {
        folds[stream]?.alignedRawSeconds(for: .audio, rawSeconds: rawSeconds) ?? rawSeconds
    }

    /// `playing` leaves the kept tracks and `outgoing` joins them, with the fold it was played on. `fold` goes on
    /// with the new track's own clock: measured against the outgoing track's last packet, a track on the far side
    /// of a clock step would read as one more jump.
    mutating func swap(playing: Int32, outgoing: Int32, fold: inout LiveTimelineFold) {
        let incoming = folds.removeValue(forKey: playing)
        folds[outgoing] = fold
        if var incoming {
            incoming.alignVideoClockShiftIfSameTimeline(to: fold)
            fold.takeAudio(from: incoming)
        }
    }
}
