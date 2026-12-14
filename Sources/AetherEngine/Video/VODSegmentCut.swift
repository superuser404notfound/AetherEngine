import Foundation

/// How a keyframe-indexed VOD session cuts its segments (`LoadOptions.vodSegmentDuration`), and what
/// follows from the cut: how short a planned segment may be, and how many segments cover the time the
/// engine's windows were sized for.
///
/// Only `buildKeyframeSegmentPlan` follows it. Every other plan keeps `targetSegmentDuration`. The
/// uniform grid has to: its boundaries sit on no known keyframe, and a grid finer than the GOP
/// advertises segments the cutter cannot open (#358).
struct VODSegmentCut: Sendable, Equatable {
    /// The documented range. Below 1 s most sources are cut by their keyframes anyway, and every segment
    /// is one more playlist entry, cache file and loopback request.
    static let allowedSeconds: ClosedRange<Double> = 1...HLSVideoEngine.targetSegmentDuration

    /// The engine's own cut, for every session and every plan that asked for no other.
    static let standard = VODSegmentCut(requestedSeconds: nil)

    let targetSeconds: Double

    init(requestedSeconds: Double?) {
        guard let requestedSeconds, requestedSeconds.isFinite else {
            targetSeconds = HLSVideoEngine.targetSegmentDuration
            return
        }
        targetSeconds = min(max(requestedSeconds, Self.allowedSeconds.lowerBound), Self.allowedSeconds.upperBound)
    }

    /// Planned segments under this are folded into a neighbour (`collapseShortSegments`).
    ///
    /// The fold exists for the 40 ms segments of a keyframe cluster. At a 1 s cut its 1 s floor would
    /// meet real segments: a source with a keyframe every 0.875 s plans mostly one-GOP segments, and each
    /// of them folds into the one before until a two-GOP segment ends the run. So the floor follows the
    /// cut, at half of it, and is the engine's 1 s from a 2 s cut up.
    var shortSegmentFloorSeconds: Double {
        min(HLSVideoEngine.minSegmentDurationSeconds, targetSeconds / 2)
    }

    /// How many planned segments stand for one the windows were sized for. 1 unless the plan really is
    /// finer than the engine's cut: a source with a keyframe every 5 s is cut every 5 s whatever was
    /// asked, and its window must not grow.
    func windowScale(plan: [HLSVideoEngine.Segment]) -> Double {
        guard !plan.isEmpty else { return 1 }
        let mean = plan.reduce(0) { $0 + $1.durationSeconds } / Double(plan.count)
        guard mean.isFinite else { return 1 }
        return max(1, HLSVideoEngine.targetSegmentDuration / max(targetSeconds, mean))
    }
}
