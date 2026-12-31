import Foundation

/// The software path's PTS-discontinuity fold, per stream. A jump of `thresholdSeconds` or more on a
/// stream's own raw timeline moves that stream's offset by the jump, so everything downstream (decoders,
/// renderers, the DVR ring, the live edge) sees one continuous timeline.
///
/// AE#1053: the fold used to be detected on video packets only and applied to audio in read order. An
/// MPEG-TS splice does not put the two streams' seams at the same byte, so the audio packets read between
/// the video seam and the audio seam landed a whole jump off the clock: on a +347 s spike, the AC-3 read
/// just before the first spiked video packet went to the renderer 347 s ahead and muted the session for
/// good, and the audio that returned before the video did went 347 s into the past. Each stream now finds
/// its own seams. A seam the other stream has already crossed adopts that stream's offset exactly, so a
/// splice that moves both streams keeps them in sync to the tick; a stream whose timestamps jump on their
/// own keeps its own continuity.
///
/// The two streams do not always cross a seam next to each other. When a live MPEG-TS source restarts its
/// clock, the old program's sound can end a second before its picture, and the new program's sound can start
/// seconds after its picture. The second stream's own estimate is then off by that distance. One program
/// stamps both streams from one clock, so a packet that reads within `sharedClockSeconds` of the other
/// stream's newest raw time after its own jump is on that stream's clock and takes its offset.
///
/// A live source can also skip a few seconds ahead: a provider that reconnects upstream resumes 7 s later,
/// and the clock then ran those 7 s over a frozen picture. With `foldsShortForwardJumps` a forward jump of
/// `shortForwardSeconds` or more is folded too. A gap that short can also be loss in one stream alone, and
/// folding that would leave sound and picture apart for good. So the fold is provisional until the other
/// stream makes the jump as well and takes over its offset. When the other stream instead plays on past the
/// point the jump left from, for `lossEvidenceSeconds` without a jump, the fold is taken back. The packets
/// folded until then were timed a gap early, which is the price of not holding every jump back.
/// A jump that returns within `thresholdSeconds` (a short run of packets stamped ahead) undoes its fold.
///
/// The source's clock can also step back a few seconds while the program carries on. Unfolded, the renderer
/// dropped every picture older than the one on screen until the timestamps had caught up, so that many seconds
/// of program were skipped. A backward step of `shortBackwardSeconds` or more is folded by the same rule: at
/// once, provisionally, and for good when the other stream steps back as well.
struct LiveTimelineFold: Sendable {
    enum Stream: Sendable { case video, audio }

    struct Seam: Equatable, Sendable {
        let stream: Stream
        let previousSeconds: Double
        let rawSeconds: Double
        let offsetSeconds: Double
        /// The offset was taken over from the other stream, which had already crossed this seam.
        let adopted: Bool
        /// A short fold was undone because the gap was loss in `stream` alone. The decoders saw no jump here.
        var takenBack = false
        var deltaSeconds: Double { rawSeconds - previousSeconds }

        /// Whether the decoders are flushed at this seam, given the time of the last damaged video packet
        /// on the same raw timeline (`-.infinity` when there was none).
        ///
        /// Behind a jump of `thresholdSeconds` or more comes other media, which needs a clean decoder. A
        /// short jump ahead can be media the provider lost upstream. A provider that remuxes sends whole
        /// packets around that hole, so nothing marks it, and the pictures behind it would be decoded against
        /// the wrong references. It is flushed too, at the price of the pictures up to the next keyframe
        /// where only the clock stepped. A short step back loses nothing unless the demuxer marked a packet
        /// just before it.
        func flushesDecoders(lastDamagedVideoSeconds: Double) -> Bool {
            guard stream == .video, !takenBack else { return false }
            return deltaSeconds > 0 || abs(deltaSeconds) >= LiveTimelineFold.thresholdSeconds
                || previousSeconds - lastDamagedVideoSeconds < LiveTimelineFold.damageWindowSeconds
        }
    }

    static let thresholdSeconds = 10.0
    // The numbers shared with `HLSSegmentProducer` live here, because this file is also compiled without the package.
    static let mpegTSWrapTicks: Int64 = 8_589_934_592
    /// 2^33 ticks of the 90 kHz MPEG-TS clock.
    static let wrapSeconds = Double(mpegTSWrapTicks) / 90_000
    /// How close a seam's own estimate has to come to the other stream's offset to count as the same
    /// seam. The estimate is off by one packet's spacing at most on a clean splice, and the
    /// shortest jump folded (`shortForwardSeconds`) is twice this, so a second leaves room either way.
    static let adoptToleranceSeconds = 1.0
    /// How close a packet behind its jump has to read to the other stream's newest raw time for the two to be
    /// on one raw clock again. Sound and picture of one program are interleaved well inside this, and it is
    /// well under `thresholdSeconds`, so the first stream across a jump never matches one still before it.
    static let sharedClockSeconds = 3.0
    /// How long before a short step back a damaged video packet still says that media was lost there. The
    /// demuxer marks the packet a loss cut into, which is read just ahead of the jump.
    static let damageWindowSeconds = 1.0
    /// The shortest forward jump folded under `foldsShortForwardJumps`.
    static let shortForwardSeconds = 2.0
    /// The shortest backward step folded under `foldsShortForwardJumps`, the native path's own
    /// (`HLSSegmentProducer.discontinuityBackwardThresholdSeconds`). Packets are read in decode order, where
    /// B-frames step back by their reorder depth (16 frames are 0.67 s at 24 fps), and this stays clear of it.
    static let shortBackwardSeconds = 1.5
    /// How far past the jump's starting point the other stream plays on without a jump before a short fold
    /// counts as loss.
    static let lossEvidenceSeconds = 1.0
    /// A stream whose packets lie this far apart or more (a radio channel's still picture) opens no short fold
    /// of its own. It takes over the other stream's.
    static let denseIntervalSeconds = 1.0

    let foldsShortForwardJumps: Bool
    /// Set while a new connection may be sending again what was played. Its step back is no step of the clock, and
    /// folded it would show those seconds twice. Unfolded they are late and dropped.
    var ignoresShortBackwardSteps = false

    init(foldsShortForwardJumps: Bool = false) {
        self.foldsShortForwardJumps = foldsShortForwardJumps
    }

    /// A short fold, kept so it can be undone.
    private struct ShortFold {
        let jumpedFrom: Double
        let resumedAt: Double
        let offsetBefore: Double
        /// Where the other stream stood when this one jumped.
        let otherRawAtSeam: Double
        /// How far apart the stream's packets lay before the jump.
        let spacing: Double
        /// The other stream has not made the jump yet.
        var provisional: Bool
        var isForward: Bool { resumedAt >= jumpedFrom }
    }

    private struct Track {
        var previousRaw = Double.nan
        var interval = 0.0
        private var earlierInterval = 0.0
        var offset = 0.0
        var short: ShortFold?
        /// The usual distance between two packets: a gap is in `interval` once, so the smaller of the last two.
        var spacing: Double { earlierInterval > 0 ? min(earlierInterval, interval) : interval }
        mutating func note(interval delta: Double) {
            earlierInterval = interval
            interval = delta
        }
        var pending: ShortFold? { short.flatMap { $0.provisional ? $0 : nil } }
        func isPastShortJump(at rawSeconds: Double) -> Bool {
            short.map { abs(rawSeconds - $0.resumedAt) >= LiveTimelineFold.thresholdSeconds } ?? true
        }
        /// A packet at `rawSeconds` of another stream reads next to this stream's newest one.
        func isOnClock(of rawSeconds: Double) -> Bool {
            interval > 0 && spacing < LiveTimelineFold.denseIntervalSeconds && isPastShortJump(at: rawSeconds)
                && abs(rawSeconds - previousRaw) < LiveTimelineFold.sharedClockSeconds
        }
    }

    private var video = Track()
    private var audio = Track()

    /// Seams logged per session. A chunked archive seams every minute or two and each seam now logs
    /// once per stream, so the cap keeps a pathological source from flooding the log.
    static let loggedSeamCap = 40

    static func logLine(_ seam: Seam, number: Int, route: String) -> String {
        if seam.takenBack {
            return "[SWHost] PTS discontinuity #\(number) (\(route), \(seam.stream == .video ? "video" : "audio")): "
                + "the gap was loss in this stream alone, fold taken back -> "
                + "offset=\(String(format: "%.2f", seam.offsetSeconds))s"
                + (number == loggedSeamCap ? " [further seams unlogged]" : "")
        }
        return "[SWHost] PTS discontinuity #\(number) (\(route), \(seam.stream == .video ? "video" : "audio")): "
            + "prevPts=\(String(format: "%.2f", seam.previousSeconds))s "
            + "rawPts=\(String(format: "%.2f", seam.rawSeconds))s "
            + "delta=\(String(format: "%.2f", seam.deltaSeconds))s -> "
            + "offset=\(String(format: "%.2f", seam.offsetSeconds))s"
            + (seam.adopted ? " (adopted from the other stream)" : "")
            + " (timeline held continuous)"
            + (number == loggedSeamCap ? " [further seams unlogged]" : "")
    }

    func offsetSeconds(for stream: Stream) -> Double {
        stream == .video ? video.offset : audio.offset
    }

    /// The offset of the stream a kept track's packet at `rawSeconds` reads next to, the picture first
    /// (`LiveAlternateFolds`). One program stamps every stream from one clock, so that offset is the packet's
    /// too. Nil when neither stream is that close: the kept track is across a jump they have not reached,
    /// or behind one. Nil too around a short jump, which the kept track has to make itself.
    ///
    /// libavformat corrects the 33-bit wrap per stream. A stream that first appears behind a clock restart is
    /// not lifted by 2^33 ticks the way the ones read before it are, so the same clock can read one wrap apart.
    func offsetOnSharedClock(rawSeconds: Double) -> Double? {
        for lift in [0, Self.wrapSeconds, -Self.wrapSeconds] {
            for track in [video, audio] where track.isOnClock(of: rawSeconds + lift) { return track.offset - lift }
        }
        return nil
    }

    /// Puts `stream` on `offset`: a kept track that reads on the playing streams' clock again.
    mutating func seat(_ stream: Stream, onOffset offset: Double) {
        if stream == .video { video.offset = offset; video.short = nil } else { audio.offset = offset; audio.short = nil }
    }

    /// The playing track is now the one `other` followed. Within the tolerance `LiveAlternateFolds` hands a kept
    /// track the playing one's offset, so its packets were timed with that one.
    mutating func takeAudio(from other: LiveTimelineFold) {
        let played = audio.offset
        audio = other.audio
        if abs(audio.offset - played) < Self.adoptToleranceSeconds { audio.offset = played }
    }

    /// No short jump of `stream` is recent enough at `rawSeconds` for another stream to be still before it.
    func isPastShortJumps(_ stream: Stream, rawSeconds: Double) -> Bool {
        (stream == .video ? video : audio).isPastShortJump(at: rawSeconds)
    }

    /// Whether the audio sits on a short fold that the video has not confirmed. After a hole in the audio
    /// it does for about a second, and its timestamps are then behind the picture by the hole's length.
    var audioFoldIsProvisional: Bool { audio.pending != nil }

    /// Forgets what the audio did so far, for audio that was observed and then dropped. The next audio
    /// packet is a first one again: it takes the video's offset, and its distance to the dropped audio
    /// is no jump.
    ///
    /// Does nothing while only one stream has crossed a jump of the source. The next audio packet can then
    /// still belong to the other side of it, and the video's offset would put it, and the clock it starts, a
    /// whole jump away from the picture. A short fold the video has not confirmed is what a hole leaves, so
    /// that one is forgotten.
    mutating func startAudioAgain() {
        guard audio.offset == video.offset || audio.pending != nil else { return }
        audio = Track()
    }

    /// Feeds one packet's raw presentation time (seconds) and returns the seam it opened, if any.
    @discardableResult
    mutating func observe(_ stream: Stream, rawSeconds: Double) -> Seam? {
        guard rawSeconds.isFinite else { return nil }
        var track = stream == .video ? video : audio
        var other = stream == .video ? audio : video
        defer {
            track.previousRaw = rawSeconds
            video = stream == .video ? track : other
            audio = stream == .video ? other : track
        }
        guard !track.previousRaw.isNaN else {
            // A stream's first packet starts on whatever axis the other one already folded onto, which is
            // what a single shared offset gave it before.
            track.offset = other.offset
            return nil
        }
        let delta = rawSeconds - track.previousRaw
        guard abs(delta) >= Self.thresholdSeconds else {
            if foldsShortForwardJumps, !other.previousRaw.isNaN,
               let seam = observeShort(stream, delta: delta, rawSeconds: rawSeconds, track: &track, other: &other) {
                return seam
            }
            if delta > 0 { track.note(interval: delta) }
            return nil
        }
        // Judged on the estimate, not on the bare step: a still picture's step is its own spacing plus the jump.
        let confirms = other.pending != nil
            && abs(Self.estimate(track, rawSeconds: rawSeconds) - other.offset) < Self.adoptToleranceSeconds
        if confirms {
            other.short?.provisional = false
        } else {
            if let pending = other.pending { other.offset = pending.offsetBefore }
            other.short = nil
        }
        if let pending = track.pending { track.offset = pending.offsetBefore }
        track.short = nil
        let estimate = Self.estimate(track, rawSeconds: rawSeconds)
        // The other stream is past this jump when the estimate lands on its offset, or when this packet reads
        // next to its newest one. The estimate alone misses a stream that stopped early or starts late: at a
        // clock restart the old program's sound can end a second before its picture, and the new one's can
        // begin seconds after it. Only a dense stream is read that way, a still picture's newest time is old.
        let sameClock = other.interval > 0 && other.spacing < Self.denseIntervalSeconds
            && abs(rawSeconds - other.previousRaw) < Self.sharedClockSeconds
        let adopted = !other.previousRaw.isNaN
            && (abs(estimate - other.offset) < Self.adoptToleranceSeconds || sameClock)
        track.offset = adopted ? other.offset : estimate
        return Seam(stream: stream, previousSeconds: track.previousRaw, rawSeconds: rawSeconds,
                    offsetSeconds: track.offset, adopted: adopted)
    }

    /// The offset that would keep `track` continuous across a step to `rawSeconds`.
    private static func estimate(_ track: Track, rawSeconds: Double) -> Double {
        track.offset + (rawSeconds - (track.previousRaw + track.interval))
    }

    /// A step between two packets of one stream that a short fold answers.
    private static func isShortJump(_ delta: Double) -> Bool {
        delta >= shortForwardSeconds || delta <= -shortBackwardSeconds
    }

    /// The short half of `observe`: opens, confirms, undoes or takes back a short fold.
    private func observeShort(_ stream: Stream, delta: Double, rawSeconds: Double,
                              track: inout Track, other: inout Track) -> Seam? {
        let estimate = Self.estimate(track, rawSeconds: rawSeconds)
        func seam(_ adopted: Bool) -> Seam {
            Seam(stream: stream, previousSeconds: track.previousRaw, rawSeconds: rawSeconds,
                 offsetSeconds: track.offset, adopted: adopted)
        }
        // The jump returns to where it left from. Measured on the usual spacing: after a gap of a second or two
        // in a dense stream, the next packet falls short of `interval` and would read as a step back.
        let returned = track.offset + delta - min(track.spacing, track.short?.spacing ?? track.spacing)
        if let short = track.short,
           (returned - track.offset) * (short.isForward ? 1 : -1) <= -Self.adoptToleranceSeconds,
           abs(rawSeconds - short.jumpedFrom) < Self.thresholdSeconds,
           abs(returned - short.offsetBefore) < Self.adoptToleranceSeconds {
            track.offset = short.offsetBefore
            track.short = nil
            return seam(false)
        }
        // The other stream has already made this jump. It is the same one when it is as long, or when both
        // resume at the same point after ending apart.
        if abs(estimate - track.offset) >= Self.adoptToleranceSeconds {
            let sameLength = Self.isShortJump(delta)
                && abs(other.offset - track.offset) >= Self.adoptToleranceSeconds
                && abs(estimate - other.offset) < Self.adoptToleranceSeconds
            let samePoint = other.pending.map { abs(rawSeconds - $0.resumedAt) < Self.adoptToleranceSeconds } ?? false
            if sameLength || samePoint {
                track.short = ShortFold(jumpedFrom: track.previousRaw, resumedAt: rawSeconds,
                                        offsetBefore: track.offset, otherRawAtSeam: other.previousRaw, spacing: track.spacing,
                                        provisional: false)
                track.offset = other.offset
                other.short?.provisional = false
                return seam(true)
            }
        }
        if let pending = other.pending {
            // A step of about the stream's own spacing is playing on, however far apart its packets lie.
            guard abs(estimate - track.offset) < Self.adoptToleranceSeconds,
                  rawSeconds - max(pending.otherRawAtSeam, pending.jumpedFrom) >= Self.lossEvidenceSeconds
            else { return nil }
            other.offset = pending.offsetBefore
            other.short = nil
            return Seam(stream: stream == .video ? .audio : .video, previousSeconds: pending.jumpedFrom,
                        rawSeconds: pending.resumedAt, offsetSeconds: other.offset, adopted: false, takenBack: true)
        }
        guard Self.isShortJump(delta), !(ignoresShortBackwardSteps && delta < 0), track.pending == nil,
              track.interval > 0, track.interval < Self.denseIntervalSeconds else { return nil }
        track.short = ShortFold(jumpedFrom: track.previousRaw, resumedAt: rawSeconds, offsetBefore: track.offset,
                                otherRawAtSeam: other.previousRaw, spacing: track.spacing, provisional: true)
        track.offset = estimate
        return seam(false)
    }
}
