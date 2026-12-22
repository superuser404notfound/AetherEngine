import CoreMedia

/// Presentation time of one muxed video frame on the native path, on both axes (#260).
///
/// A host that renders its own overlay (libass, a burned-in badge) needs two things the engine holds
/// together and nothing else does: the media instant a frame represents (`source`, the axis subtitle
/// cues and chapters live on) and the instant the compositor will show it (`item`, the axis
/// `AVPlayerItem.currentTime()` and its timebase read). Both are reported for the same frame so a
/// consumer never has to reconstruct one from the other through a convention. `PresentationAxisMap`
/// converts arbitrary positions between the axes; this reports the frames themselves.
///
/// Frames arrive in **decode order**, so with B-frames `source` is not monotonic across successive
/// callbacks. Sort by `source` before using the sequence as a frame-boundary list.
public struct NativeVideoFrameTime: Sendable, Equatable {

    /// Demuxed presentation timestamp, in the source video time base.
    public let source: CMTime

    /// Presentation timestamp as written into the segment, in the muxer time base. This is the value
    /// after the final-stage sanitizer, so on sources it repairs (SSAI splices with a restarting
    /// clock) it differs from a plain rescale of `source`.
    public let item: CMTime

    /// Absolute index of the segment this frame was muxed into, so a consumer can evict its own table
    /// alongside the segment bytes.
    public let segmentIndex: Int

    /// `AV_PKT_FLAG_KEY` on the source packet.
    public let isKeyframe: Bool

    /// Producer epoch. Moves on at every producer (re)start; a restart re-muxes segments from its
    /// start index forward under a fresh shift, so entries from an older epoch describe bytes AVPlayer
    /// may no longer be able to reach. Drop a table's older epochs when this changes.
    ///
    /// Strictly increasing process-wide, across `load()` calls as well as within one session (#314):
    /// the next item continues the sequence rather than restarting it, so a report that arrives from
    /// the superseded producer while the next session is coming up always ranks below that session's
    /// first, and the same "higher retires, lower is stale" rule sorts both cases. Successive epochs
    /// are not consecutive and the values carry no meaning beyond their order.
    public let epoch: UInt64

    public init(source: CMTime, item: CMTime, segmentIndex: Int, isKeyframe: Bool, epoch: UInt64) {
        self.source = source
        self.item = item
        self.segmentIndex = segmentIndex
        self.isKeyframe = isKeyframe
        self.epoch = epoch
    }
}

/// Called on the producer's pump thread, once per muxed video frame. In a session that reuses segments kept
/// by `LoadOptions.retainsSessionCacheAfterStop`, each producer first reports the frames of the segments
/// already stored, in one burst (AE#1319). Where it muxes one of them again, the later report counts. Must not block: the pump also
/// fetches and muxes, so time spent here is time the segment is not being produced.
public typealias NativeVideoFrameTimeObserver = @Sendable (NativeVideoFrameTime) -> Void
