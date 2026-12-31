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
        /// The second stream's first packet was lined up with the first stream's clock. Not a clock step.
        var isInitialAlignment = false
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
            guard stream == .video, !takenBack, !isInitialAlignment else { return false }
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
    /// The same for streams whose clocks started apart. Lining them up at the start hides how far ahead of the
    /// other one stream is read, so the other can play on by that much and still make the jump.
    static let alignedLossEvidenceSeconds = 2.0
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
        var jumpedFrom: Double
        var resumedAt: Double
        var offsetBefore: Double
        /// Where the other stream stood when this one jumped.
        var otherRawAtSeam: Double
        /// How far apart the stream's packets lay before the jump.
        let spacing: Double
        /// The other stream has not made the jump yet.
        var provisional: Bool
        var isForward: Bool { resumedAt >= jumpedFrom }
        mutating func realign(by delta: Double, includingOther: Bool = true) {
            jumpedFrom -= delta
            resumedAt -= delta
            offsetBefore -= delta
            if includingOther { otherRawAtSeam -= delta }
        }
    }

    private struct Track {
        var previousRaw = Double.nan
        /// The raw timestamp range seen since this stream's last seam (in the same shifted frame as `previousRaw`).
        /// Keeps coarsely interleaved streams (such as a 12 s fMP4 segment whose video all arrives before audio)
        /// from treating the second stream's opening timestamp as a different clock.
        var minRawSinceSeam = Double.nan
        var maxRawSinceSeam = Double.nan
        var interval = 0.0
        private var earlierInterval = 0.0
        var offset = 0.0
        /// How far this stream's clock stood from the other one's when it started, taken off every raw time
        /// before the two are compared. 0 when they opened on one clock.
        var clockShift = 0.0
        var short: ShortFold?
        /// The usual distance between two packets: a gap is in `interval` once, so the smaller of the last two.
        var spacing: Double { earlierInterval > 0 ? min(earlierInterval, interval) : interval }
        mutating func note(interval delta: Double) {
            earlierInterval = interval
            interval = delta
        }
        mutating func recordRaw(_ raw: Double, resetRange: Bool = false) {
            previousRaw = raw
            if resetRange || minRawSinceSeam.isNaN {
                minRawSinceSeam = raw
                maxRawSinceSeam = raw
            } else {
                minRawSinceSeam = min(minRawSinceSeam, raw)
                maxRawSinceSeam = max(maxRawSinceSeam, raw)
            }
        }
        mutating func realign(by delta: Double, includingOther: Bool = true) {
            clockShift += delta
            offset -= delta
            previousRaw -= delta
            if !minRawSinceSeam.isNaN {
                minRawSinceSeam -= delta
                maxRawSinceSeam -= delta
            }
            short?.realign(by: delta, includingOther: includingOther)
        }
        var pending: ShortFold? { short.flatMap { $0.provisional ? $0 : nil } }
        func isPastShortJump(at rawSeconds: Double) -> Bool {
            short.map { abs(rawSeconds - $0.resumedAt) >= LiveTimelineFold.thresholdSeconds } ?? true
        }
        /// A packet at `rawSeconds` of another stream reads next to this stream's newest one.
        func isOnClock(of rawSeconds: Double) -> Bool {
            !previousRaw.isNaN && (interval == 0 || spacing < LiveTimelineFold.denseIntervalSeconds)
                && isPastShortJump(at: rawSeconds)
                && abs(rawSeconds - previousRaw) < LiveTimelineFold.sharedClockSeconds
        }
    }

    private struct RestartedAudio {
        let clockShift: Double
        let unshiftedPreviousRaw: Double
        let videoOffset: Double
        let videoClockShift: Double
    }

    private var video = Track()
    private var audio = Track()
    /// Remembered audio shift across `startAudioAgain()` when both streams had already been observed,
    /// so returning audio that has advanced within `thresholdSeconds` of video's opening range keeps its clock.
    private var restartedAudio: RestartedAudio?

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

    /// Whether at least one video or audio packet has been observed.
    var hasObserved: Bool { !video.previousRaw.isNaN || !audio.previousRaw.isNaN }
    /// Whether at least one video packet has been observed.
    var hasObservedVideo: Bool { !video.previousRaw.isNaN }

    struct SharedClockSeat: Equatable, Sendable {
        let offset: Double
        let clockShift: Double
        var totalOffset: Double { offset + clockShift }
    }

    func offsetSeconds(for stream: Stream) -> Double {
        let track = stream == .video ? video : audio
        return track.offset + track.clockShift
    }

    /// The packet's timestamp shifted onto the aligned raw clock (with initial `clockShift` removed).
    /// Program clock steps keep their exact magnitude while any initial inter-stream clock offset is gone.
    func alignedRawSeconds(for stream: Stream, rawSeconds: Double) -> Double {
        let track = stream == .video ? video : audio
        return rawSeconds - track.clockShift
    }

    /// The stream's current decomposed `(offset, clockShift)` seat.
    func currentSeat(for stream: Stream) -> SharedClockSeat {
        let track = stream == .video ? video : audio
        return SharedClockSeat(offset: track.offset, clockShift: track.clockShift)
    }

    private static func distanceOutside(_ rawSeconds: Double, lo: Double, hi: Double) -> Double {
        rawSeconds < lo ? lo - rawSeconds : (rawSeconds > hi ? rawSeconds - hi : 0)
    }

    /// Returns the clock-shift delta when a stream's first packet lies `thresholdSeconds` or more outside
    /// `other`'s raw range since its last seam (removing only a 33-bit wrap when shifting by one wrap lands
    /// within `thresholdSeconds` of that range), or nil when no initial alignment is needed.
    private static func initialAlignmentShift(for rawSeconds: Double, against other: Track) -> Double? {
        let lo = other.minRawSinceSeam + other.clockShift
        let hi = other.maxRawSinceSeam + other.clockShift
        guard distanceOutside(rawSeconds, lo: lo, hi: hi) >= thresholdSeconds else { return nil }
        if distanceOutside(rawSeconds - wrapSeconds, lo: lo, hi: hi) < thresholdSeconds {
            return wrapSeconds
        }
        if distanceOutside(rawSeconds + wrapSeconds, lo: lo, hi: hi) < thresholdSeconds {
            return -wrapSeconds
        }
        return rawSeconds - (other.previousRaw + other.clockShift)
    }

    /// Aligns this fold's first audio packet directly against `other.audio` when neither stream has seen video yet
    /// (audio-only multi-track sessions, or a kept track arriving after playing audio and before video).
    mutating func alignFirstAudio(to other: LiveTimelineFold, rawSeconds: Double) {
        guard !hasObserved, !other.hasObservedVideo, !other.audio.previousRaw.isNaN, rawSeconds.isFinite else { return }
        let deltaShift = Self.initialAlignmentShift(for: rawSeconds, against: other.audio) ?? 0
        let shift = other.audio.clockShift + deltaShift
        audio.clockShift = shift
        audio.offset = other.audio.offset
        audio.recordRaw(rawSeconds - shift, resetRange: true)
        restartedAudio = nil
    }

    /// Copies `other.video`'s coordinate frame before this fold has observed any audio packet, so late-discovered
    /// and post-jump alternate tracks share `playing`'s exact `clockShift`, `offset`, and `previousRaw`.
    mutating func alignVideoOrigin(to other: LiveTimelineFold) {
        guard audio.previousRaw.isNaN, !other.video.previousRaw.isNaN else { return }
        video = other.video
    }

    /// When this fold's video already maps raw timestamps to the same folded timeline as `other.video`,
    /// aligns `video.clockShift` to `other.video.clockShift` while keeping `offset + clockShift` invariant.
    /// If `audio` already carries the same `clockShift` as `video`, it moves along with `video` so sound
    /// and picture stay in one coordinate frame across a swap.
    mutating func alignVideoClockShiftIfSameTimeline(to other: LiveTimelineFold) {
        guard !video.previousRaw.isNaN, !other.video.previousRaw.isNaN,
              video.clockShift != other.video.clockShift else { return }
        let ownTotal = video.offset + video.clockShift
        let otherTotal = other.video.offset + other.video.clockShift
        let ownSettled = (video.pending?.offsetBefore ?? video.offset) + video.clockShift
        let otherSettled = (other.video.pending?.offsetBefore ?? other.video.offset) + other.video.clockShift
        guard abs(ownTotal - otherTotal) < Self.adoptToleranceSeconds
                || abs(ownSettled - otherSettled) < Self.adoptToleranceSeconds else { return }
        let delta = other.video.clockShift - video.clockShift
        let moveAudio = !audio.previousRaw.isNaN && audio.clockShift == video.clockShift
        video.realign(by: delta, includingOther: moveAudio)
        if moveAudio {
            audio.realign(by: delta, includingOther: true)
        }
    }

    /// Copies `other.video` so a seated alternate fold shares `playing.video`'s coordinate frame.
    /// While `other.video` holds an unconfirmed short fold, aligns `video.clockShift` (or seeds the
    /// settled pre-jump frame when video has not been observed yet) without copying the provisional jump.
    mutating func syncVideo(from other: LiveTimelineFold) {
        guard !other.video.previousRaw.isNaN else { return }
        if let pending = other.video.pending {
            if video.previousRaw.isNaN {
                var settled = other.video
                settled.offset = pending.offsetBefore
                settled.short = nil
                video = settled
            } else if video.clockShift != other.video.clockShift {
                video.realign(by: other.video.clockShift - video.clockShift, includingOther: false)
            }
            return
        }
        if video.previousRaw.isNaN || video.offset != other.video.offset || video.clockShift != other.video.clockShift {
            video = other.video
        }
    }

    /// The decomposed offset and clock shift of the stream a kept track's packet at `rawSeconds` reads next to,
    /// the picture first (`LiveAlternateFolds`). One program stamps every stream from one clock, so that seat is
    /// the packet's too. Nil when neither stream is that close: the kept track is across a jump they have not
    /// reached, or behind one. Nil too around a short jump, which the kept track has to make itself.
    ///
    /// libavformat corrects the 33-bit wrap per stream. A stream that first appears behind a clock restart is
    /// not lifted by 2^33 ticks the way the ones read before it are, so the same clock can read one wrap apart.
    func sharedClockSeat(rawSeconds: Double) -> SharedClockSeat? {
        for lift in [0, Self.wrapSeconds, -Self.wrapSeconds] {
            for track in [video, audio] where track.isOnClock(of: rawSeconds + lift - track.clockShift) {
                return SharedClockSeat(offset: track.offset, clockShift: track.clockShift - lift)
            }
        }
        return nil
    }

    /// Puts `stream` on `seat`: a kept track that reads on the playing streams' clock again, keeping jump `offset`
    /// and initial `clockShift` separate.
    mutating func seat(_ stream: Stream, on seat: SharedClockSeat) {
        var track = stream == .video ? video : audio
        if !track.previousRaw.isNaN {
            let shiftDelta = seat.clockShift - track.clockShift
            let movedTimeline = track.offset != seat.offset
            track.previousRaw -= shiftDelta
            if movedTimeline || track.minRawSinceSeam.isNaN {
                track.minRawSinceSeam = track.previousRaw
                track.maxRawSinceSeam = track.previousRaw
            } else {
                track.minRawSinceSeam -= shiftDelta
                track.maxRawSinceSeam -= shiftDelta
            }
        }
        track.clockShift = seat.clockShift
        track.offset = seat.offset
        track.short = nil
        if stream == .video { video = track } else {
            audio = track
            restartedAudio = nil
        }
    }

    /// The playing track is now the one `other` followed. Within the tolerance `LiveAlternateFolds` hands a kept
    /// track the playing one's offset, so its packets were timed with that one.
    mutating func takeAudio(from other: LiveTimelineFold) {
        let played = audio.offset + audio.clockShift
        var incoming = other.audio
        let shiftDelta = video.clockShift - other.video.clockShift
        if shiftDelta != 0, !video.previousRaw.isNaN, !other.video.previousRaw.isNaN, !incoming.previousRaw.isNaN {
            incoming.realign(by: shiftDelta)
        }
        audio = incoming
        restartedAudio = nil
        if abs((audio.offset + audio.clockShift) - played) < Self.adoptToleranceSeconds {
            audio.offset = played - audio.clockShift
        }
    }

    /// No short jump of `stream` is recent enough at `rawSeconds` for another stream to be still before it.
    func isPastShortJumps(_ stream: Stream, rawSeconds: Double) -> Bool {
        let track = stream == .video ? video : audio
        return track.isPastShortJump(at: rawSeconds - track.clockShift)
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
        if !audio.previousRaw.isNaN {
            restartedAudio = video.previousRaw.isNaN ? nil : RestartedAudio(
                clockShift: audio.clockShift,
                unshiftedPreviousRaw: audio.previousRaw + audio.clockShift,
                videoOffset: video.offset,
                videoClockShift: video.clockShift)
        }
        audio = Track()
    }

    /// Feeds one packet's raw presentation time (seconds) and returns the seam it opened, if any.
    ///
    /// Some providers' two clocks are minutes apart from the first packet, and FFmpeg reads the earlier one as
    /// a 33-bit wrap a day later. Neither stream jumps, so there is no seam to find, and a window drawn from
    /// both evicts everything the picture needs. Packets read together play together: the second stream starts
    /// where the first has got to, and both run on the first one's clock from there.
    @discardableResult
    mutating func observe(_ stream: Stream, rawSeconds: Double) -> Seam? {
        guard rawSeconds.isFinite else { return nil }
        var track = stream == .video ? video : audio
        let other = stream == .video ? audio : video
        if track.previousRaw.isNaN, !other.previousRaw.isNaN {
            if stream == .audio, let remembered = restartedAudio {
                restartedAudio = nil
                if video.offset == remembered.videoOffset,
                   video.clockShift == remembered.videoClockShift,
                   abs(rawSeconds - remembered.unshiftedPreviousRaw) < Self.thresholdSeconds {
                    audio.clockShift = remembered.clockShift
                    observeAligned(.audio, rawSeconds: rawSeconds - remembered.clockShift, unshiftedRaw: rawSeconds)
                    return nil
                }
            }
            if let deltaShift = Self.initialAlignmentShift(for: rawSeconds, against: other) {
                let otherRaw = other.previousRaw + other.clockShift
                let shift = other.clockShift + deltaShift
                if stream == .video { video.clockShift = shift } else { audio.clockShift = shift }
                observeAligned(stream, rawSeconds: rawSeconds - shift, unshiftedRaw: rawSeconds)
                return Seam(stream: stream, previousSeconds: otherRaw, rawSeconds: rawSeconds,
                            offsetSeconds: offsetSeconds(for: stream), adopted: false,
                            isInitialAlignment: true)
            }
            if other.clockShift != 0 {
                track.clockShift = other.clockShift
                if stream == .video { video.clockShift = other.clockShift } else { audio.clockShift = other.clockShift }
            }
        }
        let previousShifts = (video: video.clockShift, audio: audio.clockShift)
        guard let seam = observeAligned(stream, rawSeconds: rawSeconds - track.clockShift, unshiftedRaw: rawSeconds) else {
            return nil
        }
        // A fold taken back is reported by the stream that did not lose media.
        let oldShift = seam.stream == .video ? previousShifts.video : previousShifts.audio
        let newShift = seam.stream == .video ? video.clockShift : audio.clockShift
        guard oldShift != 0 || newShift != 0 else { return seam }
        return Seam(stream: seam.stream, previousSeconds: seam.previousSeconds + oldShift,
                    rawSeconds: seam.rawSeconds + oldShift, offsetSeconds: seam.offsetSeconds + newShift,
                    adopted: seam.adopted, takenBack: seam.takenBack, isInitialAlignment: seam.isInitialAlignment)
    }

    @discardableResult
    private mutating func observeAligned(_ stream: Stream, rawSeconds: Double, unshiftedRaw: Double) -> Seam? {
        var track = stream == .video ? video : audio
        var other = stream == .video ? audio : video
        var previousRawToStore = rawSeconds
        var resetRange = false
        defer {
            track.recordRaw(previousRawToStore, resetRange: resetRange)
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
                if !seam.takenBack { resetRange = true }
                return seam
            }
            if delta > 0 { track.note(interval: delta) }
            return nil
        }
        resetRange = true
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
        // If the streams opened apart and a splice moves both onto one shared raw clock, comparing shifted
        // times misses the match by their initial clockShift.
        let otherUnshiftedRaw = other.previousRaw + other.clockShift
        let rawSameClock = track.clockShift != other.clockShift
            && abs(other.offset - track.offset) >= Self.adoptToleranceSeconds
            && other.interval > 0 && other.spacing < Self.denseIntervalSeconds
            && abs(unshiftedRaw - otherUnshiftedRaw) < Self.sharedClockSeconds
        let shiftedAdopted = !other.previousRaw.isNaN
            && (abs(estimate - other.offset) < Self.adoptToleranceSeconds || sameClock)
        let adopted = shiftedAdopted || (!other.previousRaw.isNaN && rawSameClock)
        if adopted {
            track.offset = other.offset
            if !shiftedAdopted {
                track.clockShift = other.clockShift
                previousRawToStore = unshiftedRaw - other.clockShift
            }
        } else {
            track.offset = estimate
        }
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
            let evidence = track.clockShift == other.clockShift
                ? Self.lossEvidenceSeconds : Self.alignedLossEvidenceSeconds
            // A step of about the stream's own spacing is playing on, however far apart its packets lie.
            guard abs(estimate - track.offset) < Self.adoptToleranceSeconds,
                  rawSeconds - max(pending.otherRawAtSeam, pending.jumpedFrom) >= evidence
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
