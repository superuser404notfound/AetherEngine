import AetherLibavutil
import CoreMedia

/// AE#1466: even spacing for a constant-rate film whose container rounds its timestamps. Matroska stores whole
/// milliseconds, so 23.976 fps arrives in steps of 41 and 42 ms, and near a refresh boundary that rounding
/// decides which refresh shows the frame. The native path has `CFRFrameGrid` for this. The renderer sees
/// single frames instead of segments, so a running anchor is enough here.
///
/// A frame moves by at most one container tick and only ever earlier: a paused clock stands on the
/// source's timestamp, and a frame stamped after it would not be shown.
struct SoftwareFrameCadence {
    /// One container tick, the most rounding can span.
    let tick: CMTime
    let frame: CMTime
    /// Half a frame, because the deinterlacer can turn each frame into two.
    let step: CMTime
    private var anchor: CMTime?
    private var last: (source: CMTime, shown: CMTime)?

    /// Nil under the conditions of `CFRFrameGrid.make`: a fine time base, a rate that is not a standard one, or
    /// one that whole ticks carry exactly. Nil as well where a tick is no rounding: an AVI ticks in whole
    /// frames, and "within a tick" would take in any time at all.
    init?(sourceTimeBase: AVRational, frameRate: AVRational) {
        guard let grid = CFRFrameGrid.make(sourceTimeBase: sourceTimeBase, frameRate: frameRate, startPts: 0) else {
            return nil
        }
        tick = CMTime(value: Int64(sourceTimeBase.num), timescale: sourceTimeBase.den)
        frame = CMTime(value: grid.frameTicks, timescale: grid.outputTimeBase.den)
        step = CMTime(value: grid.frameTicks, timescale: grid.outputTimeBase.den * 2)
        guard CMTimeMultiply(tick, multiplier: 4) <= step else { return nil }
    }

    /// The time to show the frame at. One that sits off the rhythm keeps its own and starts a new one, so a
    /// section at another rate plays as before.
    mutating func place(_ pts: CMTime) -> CMTime {
        guard pts.isNumeric else { return pts }
        let shown = onRhythm(pts)
        // Two frames a tick apart belong to one step, and the second would replace the first.
        if let last, last.source != pts, last.shown == shown {
            self.last = (pts, pts)
            return pts
        }
        last = (pts, shown)
        return shown
    }

    private mutating func onRhythm(_ pts: CMTime) -> CMTime {
        if let anchor {
            let steps = (CMTimeSubtract(pts, anchor).seconds / step.seconds).rounded()
            if abs(steps) < Double(Int32.max) {
                let expected = CMTimeAdd(anchor, CMTimeMultiply(step, multiplier: Int32(steps)))
                let late = CMTimeSubtract(pts, expected)
                if late >= .zero, late <= tick { return expected }
            }
        }
        // A little early means the anchor itself was rounded up. Either way the rhythm goes on from here.
        anchor = pts
        return pts
    }

    /// `duration` as one exact frame, or half of one, when it is that up to rounding.
    func duration(_ duration: CMTime) -> CMTime {
        guard duration.isNumeric else { return duration }
        return [frame, step].first { CMTimeAbsoluteValue(CMTimeSubtract(duration, $0)) <= tick } ?? duration
    }
}
