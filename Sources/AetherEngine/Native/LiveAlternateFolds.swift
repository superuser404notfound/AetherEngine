import Foundation

/// The timeline fold of each audio track a live session keeps but does not play.
///
/// The playing track's offset moves only when that track crosses a seam. A kept track that crosses it earlier
/// would be timed with the old offset, a whole jump away from its last packet, and lose its backlog. So each one
/// finds its own seams against the same video, by the same rule for short jumps. Demux thread only.
struct LiveAlternateFolds {
    private var folds: [Int32: LiveTimelineFold]

    init(streams: [Int32]) {
        folds = Dictionary(uniqueKeysWithValues: streams.map { ($0, LiveTimelineFold(foldsShortForwardJumps: true)) })
    }

    mutating func observeVideo(rawSeconds: Double) {
        for stream in folds.keys { folds[stream]?.observe(.video, rawSeconds: rawSeconds) }
    }

    /// The offset for this packet of `stream`. It is the playing track's own whenever the two agree, so a switch
    /// starts the track exactly on the timeline the picture is on.
    mutating func offsetSeconds(for stream: Int32, rawSeconds: Double, playing: Double) -> Double {
        folds[stream, default: LiveTimelineFold(foldsShortForwardJumps: true)].observe(.audio, rawSeconds: rawSeconds)
        let own = folds[stream]?.offsetSeconds(for: .audio) ?? playing
        return abs(own - playing) < LiveTimelineFold.adoptToleranceSeconds ? playing : own
    }

    /// `playing` leaves the kept tracks and `outgoing` joins them, with the fold it was played on.
    mutating func swap(playing: Int32, outgoing: Int32, fold: LiveTimelineFold) {
        folds[outgoing] = fold
        folds.removeValue(forKey: playing)
    }
}
