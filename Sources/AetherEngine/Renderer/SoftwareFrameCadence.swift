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
    private var anchor: CMTime?

    /// Nil under the conditions of `CFRFrameGrid.make`: a fine time base, a rate that is not a standard one, or
    /// one that whole ticks carry exactly.
    init?(sourceTimeBase: AVRational, frameRate: AVRational) {
        guard let grid = CFRFrameGrid.make(sourceTimeBase: sourceTimeBase, frameRate: frameRate, startPts: 0) else {
            return nil
        }
        tick = CMTime(value: Int64(sourceTimeBase.num), timescale: sourceTimeBase.den)
        frame = CMTime(value: grid.frameTicks, timescale: grid.outputTimeBase.den)
    }

    /// The time to show the frame at. One that sits off the rhythm keeps its own and starts a new one, so a
    /// section at another rate passes through unchanged.
    mutating func place(_ pts: CMTime) -> CMTime {
        guard pts.isNumeric else { return pts }
        guard let anchor else {
            self.anchor = pts
            return pts
        }
        let steps = (CMTimeSubtract(pts, anchor).seconds / frame.seconds).rounded()
        guard abs(steps) < Double(Int32.max) else {
            self.anchor = pts
            return pts
        }
        let expected = CMTimeAdd(anchor, CMTimeMultiply(frame, multiplier: Int32(steps)))
        let late = CMTimeSubtract(pts, expected)
        guard late >= .zero, late <= tick else {
            // A little early means the anchor itself was rounded up. Either way the rhythm goes on from here.
            self.anchor = pts
            return pts
        }
        return expected
    }

    /// `duration` as one exact frame when it is one up to rounding.
    func duration(_ duration: CMTime) -> CMTime {
        guard duration.isNumeric, CMTimeAbsoluteValue(CMTimeSubtract(duration, frame)) <= tick else { return duration }
        return frame
    }
}
