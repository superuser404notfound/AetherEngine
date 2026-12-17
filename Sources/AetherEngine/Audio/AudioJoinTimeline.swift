import Foundation

/// Where a joined item sits on the renderer timeline of the FFmpeg audio host (AE#1288).
///
/// The renderer timeline does not restart at a join. The next item's samples are stamped right after
/// the last one of the item before, so the clock runs on without a re-anchor. Published time restarts
/// per item, so everything a host sees is converted through this.
struct AudioJoinTimeline: Equatable, Sendable {
    /// Timeline second where the next item's first sample plays (= last enqueued end of the current one).
    var boundarySeconds: Double
    /// Added to every next-item PTS so it lands right after the boundary.
    var ptsOffsetSeconds: Double

    static func make(lastEnqueuedEnd: Double, nextFirstPTS: Double) -> AudioJoinTimeline {
        AudioJoinTimeline(boundarySeconds: lastEnqueuedEnd, ptsOffsetSeconds: lastEnqueuedEnd - nextFirstPTS)
    }

    /// Published currentTime after the boundary.
    func itemTime(timeline: Double) -> Double {
        max(0, timeline - boundarySeconds)
    }

    func hasCrossed(timeline: Double) -> Bool {
        timeline >= boundarySeconds
    }

    /// The clock position for a published item time.
    func timelineSeconds(itemTime: Double) -> Double {
        boundarySeconds + itemTime
    }

    /// The item's own timestamp for a published item time, which is what its demuxer seeks to.
    func sourceSeconds(itemTime: Double) -> Double {
        timelineSeconds(itemTime: itemTime) - ptsOffsetSeconds
    }
}
