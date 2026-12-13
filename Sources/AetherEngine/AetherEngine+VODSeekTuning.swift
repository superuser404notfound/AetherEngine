import Foundation

extension AetherEngine {
    /// How long the native route's VOD segments are cut, in seconds. 4 by default.
    ///
    /// *Why a host would shorten it:* after a seek, and at the start, AVPlayer shows nothing until
    /// it holds the whole segment the target sits in, and does not roll until it holds a few
    /// seconds more. On a high-bitrate source that is the wait: measured on an 80 Mbit/s 4K remux
    /// over a ~270 Mbit/s connection, a seek took 2.4 s on average at 4 s segments (45 to 50 MB
    /// each, two of them before the picture moved), 1.7 s at 2 s, and 1.1 s at 1 s; the start fell
    /// from 4.3 s to 2.7 s. A source cut on a longer GOP is unaffected: a segment is never shorter
    /// than the distance between its keyframes.
    ///
    /// *What it costs:* proportionally more segments, so anything counted in segments covers
    /// proportionally less time. A host that shortens the segments should pass
    /// `LoadOptions.forwardBufferSegments` scaled to match (the default window of 10 segments is
    /// 40 s at 4 s and 10 s at 1 s; the window's ceiling of 2700 segments is 45 minutes at 1 s).
    ///
    /// Process-wide and read when a session plans its segments: set it once, before the first
    /// load. Values outside 1...6 are clamped.
    public static var vodSegmentDuration: Double {
        get { HLSVideoEngine.targetSegmentDuration }
        set { HLSVideoEngine.targetSegmentDuration = clampedSegmentDuration(newValue) }
    }

    nonisolated static func clampedSegmentDuration(_ seconds: Double) -> Double {
        seconds.isFinite ? min(max(seconds, 1), 6) : HLSVideoEngine.targetSegmentDuration
    }

    /// Whether a VOD item on the native route starts as soon as it holds a segment and the source
    /// has shown it delivers faster than the title plays, instead of waiting out AVPlayer's
    /// stall-avoidance hold (about three seconds of buffer after every start and seek). Off by
    /// default. See `VODPromptStart` for the evidence it asks for and what it costs.
    ///
    /// Process-wide; read at each decision.
    public static var vodStartsPromptly: Bool {
        get { VODPromptStart.isEnabled }
        set { VODPromptStart.isEnabled = newValue }
    }

    /// How many bytes of a source's tail are fetched beside its head when it is opened. 64 KB by
    /// default, which covers the small trailing objects of an MP4.
    ///
    /// *Why a host would raise it:* a Matroska file written by a disc remuxer keeps its index
    /// (Cues) at the end, and the native route reads it before it plans its segments. When the
    /// index is larger than this, that read is a seek to the end of the file: a second connection
    /// and its handshake, in series with the start. Measured on a 70 GB remux whose index is the
    /// last 164 KB: 240 to 370 ms of the start. An index holds about 27 bytes per keyframe, so
    /// 512 KB covers a three-hour title cut every second.
    ///
    /// *What it costs:* that many bytes on every open, fetched while the head is, whether or not
    /// the container keeps anything there.
    ///
    /// Process-wide and read when a source is opened: set it once, before the first load. Values
    /// outside 64 KB...4 MB are clamped.
    public static var sourceTailPrefetchBytes: Int {
        get { AVIOReader.tailPrefetchBytes }
        set { AVIOReader.tailPrefetchBytes = clampedTailPrefetchBytes(newValue) }
    }

    nonisolated static func clampedTailPrefetchBytes(_ bytes: Int) -> Int {
        min(max(bytes, 64 * 1024), 4 * 1024 * 1024)
    }
}

extension HLSVideoEngine {
    /// How short a planned segment may be before it is folded into its neighbour, for a session
    /// cut at `target` seconds.
    ///
    /// Upstream folds anything under `minSegmentDurationSeconds` (1 s) into the segment before it,
    /// which is meant for the 40 ms segments a cluster of keyframes produces. At upstream's 4 s
    /// cut no real segment is that short. At the 1 s cut a host may ask for, a source whose
    /// keyframes are a little under a second apart plans almost nothing but one-GOP segments, each
    /// of them "short", and every one folds into the same predecessor until a two-GOP segment
    /// ends the run: measured on a clip cut every 0.875 s, 600 planned segments became 86 of
    /// seven seconds and 60 MB each, and a resumed start took 3.3 s instead of 2.1 s; material at
    /// 25 fps cut every 24 frames (0.96 s) would get 24 s segments. So the floor follows the
    /// cut: half of it, and never above upstream's own. At 4 s that is upstream's 1 s exactly.
    static func shortSegmentFloorSeconds(target: Double) -> Double {
        min(minSegmentDurationSeconds, target / 2)
    }
}
