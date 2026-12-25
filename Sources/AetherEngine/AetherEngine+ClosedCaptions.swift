import Foundation
import AVFoundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// In-band CEA-608 closed-caption support for a demuxable caption track (`eia_608` / QuickTime `c608`) (#77).
///
/// Externalised tap: a read-only observer attached to the `HLSSegmentProducer`'s source demuxer (the
/// connection the engine already reads reliably). The producer keeps the `eia_608` caption stream, hands
/// each of its packets to the tap, then drops it (never muxed → output byte-identical). The tap decodes
/// on the pump thread
/// and **owns the cue buffer**, publishing an immutable snapshot to the MainActor whenever it changes.
/// The engine mirrors that snapshot into `subtitleCues` while the CC track is the active subtitle.
///
/// Because the tap holds the full buffer, enabling CC mid-playback shows captions instantly (mirror the
/// snapshot, no producer restart). `makeProducer` re-threads the observer onto every restart, so it
/// survives seek/reload/wedge with no second connection.
///
/// AE#1380: the tap is the only reader captions have, and a segment served from the cache is never
/// read again, so a cue dropped here is gone. A seek therefore drops nothing. Each producer opens a
/// new run (`beginRun`), which resets the decoder and keeps the cues.
///
/// First cut: 608 field-1 / CC1 only (see `CEA608Decoder`). Decode state is guarded by an internal lock
/// (the restart path can briefly overlap two pumps on one tap); `@unchecked Sendable` for the
/// observer-closure boundary. Snapshot publication hops to the MainActor.
final class ClosedCaptionTap: @unchecked Sendable {
    /// What one producer feeds. The tap refuses it once a later producer started.
    struct Feed: Sendable {
        var packet: (@Sendable (UnsafePointer<AVPacket>, AVRational) -> Void)?
        var a53: (@Sendable ([CCDataParser.CCTriplet], Int64, Int64, AVRational) -> Void)?
    }

    private weak var engine: AetherEngine?
    let ccStreamIndex: Int32

    /// Guards all decode state below. `ingest()` normally runs only on the single producer pump thread, but
    /// the restart path abandons an old pump after a 5 s join timeout (`HLSVideoEngine.performRestart`), so an
    /// abandoned old pump can briefly overlap the new one calling into the same tap. The lock keeps `decoder`
    /// (not thread-safe) and the cue buffer memory-safe under that overlap, mirroring `NativeSubtitleCueStore`
    /// (#55). What such a pump still delivers is refused by its run (`beginRun`).
    private let lock = NSLock()

    private let decoder = CEA608Decoder()
    private var lastPTS: Double = -1

    /// Cues and the stretches read for them, guarded by `lock`. Only the c608 route keeps coverage.
    private var harvest = ClosedCaptionHarvest()

    /// #98: the native rendition's store. Filled here rather than from the MainActor, so a `.vtt`
    /// request never sees a stretch as read before its cues are in. Set before the producer starts.
    var nativeStore: NativeSubtitleCueStore?

    /// A live source's clock can restart, so a jump back in time there is new content.
    private let isLive: Bool

    /// Monotonic snapshot sequence. The MainActor hops are unstructured Tasks with no ordering guarantee;
    /// the engine drops any snapshot whose seq is older than the last it applied.
    private var publishSeq = 0
    /// One hop carries whatever is newest when it runs. The buffer holds the whole session, and a pump
    /// filling the cache at full speed would otherwise queue a copy of it per caption.
    private var publishQueued = false

    /// Which producer is feeding. A restart gives up on an old pump after a join timeout, so one can
    /// still deliver packets, and its cues would now stay for the session.
    private var run = 0
    /// Where a software seek is headed, until the jump there arrives.
    private var announcedSeek: Double?

    /// #131 A53 mode (`ccStreamIndex == AetherEngine.a53ClosedCaptionTrackID`): triplets come from
    /// video-packet SEI (producer path, decode order) or decoded-frame side data (SW path,
    /// presentation order) instead of a demuxable caption stream. Guarded by `lock`.
    private var reorder = A53ReorderBuffer()
    private var reorderOverflowLogged = false
    private var a53Detected = false

    init(engine: AetherEngine, ccStreamIndex: Int32, isLive: Bool = false) {
        self.engine = engine
        self.ccStreamIndex = ccStreamIndex
        self.isLive = isLive
    }

    /// A producer is about to feed this tap, reading from `anchorSeconds` (nil when the source has no
    /// plan). The number goes with everything it delivers.
    @discardableResult
    func beginRun(at anchorSeconds: Double?) -> Int {
        lock.lock(); defer { lock.unlock() }
        run += 1
        beginRunLocked()
        if !isLive {
            lastPTS = -1
            if let anchorSeconds { harvest.coverage.noteAnchor(.pump, at: anchorSeconds) }
            // Before the first packet: a `.vtt` asked for right after a seek has to wait for this run.
            nativeStore?.replaceCues(nil, coverage: harvest.coverage)
        }
        return run
    }

    /// `beginRun`, as the observers a producer takes.
    func beginFeed(at anchorSeconds: Double?) -> Feed {
        let run = beginRun(at: anchorSeconds)
        guard ccStreamIndex == Int32(AetherEngine.a53ClosedCaptionTrackID) else {
            return Feed(packet: { [weak self] packet, tb in self?.ingest(packet, timeBase: tb, run: run) })
        }
        return Feed(a53: { [weak self] triplets, pts, dts, tb in
            guard pts != Int64.min, tb.num > 0, tb.den > 0 else { return }
            let scale = Double(tb.num) / Double(tb.den)
            self?.ingestA53(triplets, ptsSeconds: Double(pts) * scale,
                            dtsSeconds: dts != Int64.min ? Double(dts) * scale : nil, run: run)
        })
    }

    /// The software host seeks inside one reader, so no producer announces the move. Frames from the
    /// old position can still arrive, which is why the run only starts at the jump itself.
    func announceSeek(to seconds: Double) {
        lock.lock(); defer { lock.unlock() }
        announcedSeek = abs(seconds - lastPTS) > 1.0 ? seconds : nil
    }

    private func beginRunAtAnnouncedJumpLocked(to pts: Double) {
        guard let target = announcedSeek, lastPTS >= 0, abs(pts - lastPTS) > 1.0,
              abs(pts - target) < abs(lastPTS - target) else { return }
        announcedSeek = nil
        beginRunLocked()
        lastPTS = -1
    }

    private func beginRunLocked() {
        reorder.reset()
        decoder.reset()
        harvest.timeline.beginRun()
    }

    /// The captions of the segments a stopped session parked, for the session that adopts them.
    func harvestForParking() -> ClosedCaptionHarvest {
        lock.lock(); defer { lock.unlock() }
        return harvest
    }

    func adopt(_ parked: ClosedCaptionHarvest) {
        lock.lock(); defer { lock.unlock() }
        harvest = parked
        harvest.timeline.beginRun()
        nativeStore?.replaceCues(harvest.timeline.cues, coverage: harvest.coverage)
        publishSnapshot()
        // The new pump may never meet another caption, and an A53 track is only listed once one is seen.
        if ccStreamIndex == Int32(AetherEngine.a53ClosedCaptionTrackID), !harvest.timeline.cues.isEmpty {
            surfaceA53TrackLocked()
        }
    }

    /// Shared decode feed at a known presentation PTS; returns true when the cue buffer changed.
    /// A backward PTS jump nobody announced means the source's timestamps restarted (live reopen, a
    /// chunk seam): the buffered cues belong to another clock and go. A forward PTS gap is NOT treated
    /// as a seek; it's a normal silence/music gap in a sparse caption track. Caller holds `lock`.
    private func feedLocked(pairs: [A53ReorderBuffer.Pair], pts: Double) -> Bool {
        var changed = false
        if lastPTS >= 0, pts < lastPTS - 1.0 {
            changed = !harvest.timeline.cues.isEmpty
            decoder.reset()
            harvest.timeline.removeAll()
            harvest.coverage = SubtitleHarvestCoverage()
        }
        lastPTS = pts
        for p in pairs {
            for action in decoder.feed(p.d0, p.d1) {
                harvest.timeline.apply(action, pts: pts)
                changed = true
            }
        }
        return changed
    }

    /// #131 lazy track surfacing: the first non-null field-1 pair (parity bits stripped) proves a
    /// real 608 service. Padding-only cc_data never surfaces a track.
    static func containsRealCaptionData(_ pairs: [A53ReorderBuffer.Pair]) -> Bool {
        pairs.contains { ($0.d0 & 0x7F) != 0 || ($0.d1 & 0x7F) != 0 }
    }

    /// Caller holds `lock`. Fires the engine's synthetic-track surfacing exactly once.
    private func detectCaptionDataLocked(_ pairs: [A53ReorderBuffer.Pair]) {
        guard Self.containsRealCaptionData(pairs) else { return }
        surfaceA53TrackLocked()
    }

    private func surfaceA53TrackLocked() {
        guard !a53Detected else { return }
        a53Detected = true
        Task { @MainActor [weak engine, weak self] in
            guard let self else { return }
            engine?.notifyA53CaptionsDetected(from: self)
        }
    }

    /// #131 producer-path ingest: decode-order SEI triplet groups, reordered to presentation order
    /// before decode (see `A53ReorderBuffer`). Runs on the producer pump thread.
    func ingestA53(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double, dtsSeconds: Double?, run: Int) {
        let pairs = triplets.filter { $0.type == 0 }
            .map { A53ReorderBuffer.Pair(d0: $0.data0, d1: $0.data1) }
        guard !pairs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        guard run == self.run else { return }
        detectCaptionDataLocked(pairs)
        let ready = reorder.insert(pts: ptsSeconds, pairs: pairs, dts: dtsSeconds)
        if reorder.overflowed, !reorderOverflowLogged {
            reorderOverflowLogged = true
            EngineLog.emit("[AetherEngine] A53 reorder buffer overflow (non-monotonic video DTS?)",
                           category: .engine)
        }
        var changed = false
        for group in ready {
            changed = feedLocked(pairs: group.pairs, pts: group.pts) || changed
        }
        guard changed else { return }
        publishSnapshot()
    }

    /// #131 SW-path ingest: decoded frames arrive in presentation order; bypasses the reorder
    /// buffer. Runs on the SW host's demux thread.
    func ingestA53Ordered(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double) {
        let pairs = triplets.filter { $0.type == 0 }
            .map { A53ReorderBuffer.Pair(d0: $0.data0, d1: $0.data1) }
        guard !pairs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        detectCaptionDataLocked(pairs)
        beginRunAtAnnouncedJumpLocked(to: ptsSeconds)
        guard feedLocked(pairs: pairs, pts: ptsSeconds) else { return }
        publishSnapshot()
    }

    /// Called on the producer pump thread for each CC-stream packet.
    func ingest(_ packet: UnsafePointer<AVPacket>, timeBase tb: AVRational, run: Int) {
        let triplets = CCDataParser.parseCCDataTriplets(packet: packet).filter { $0.type == 0 }

        // Parsing above touches only the packet; everything below mutates shared decode state.
        lock.lock()
        defer { lock.unlock() }
        guard run == self.run else { return }

        let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        let pts: Double
        if raw != Int64.min, tb.num > 0, tb.den > 0 {
            pts = Double(raw) * Double(tb.num) / Double(tb.den)
        } else if lastPTS >= 0 {
            pts = lastPTS
        } else {
            return
        }

        let changed = !triplets.isEmpty
            && feedLocked(pairs: triplets.map { A53ReorderBuffer.Pair(d0: $0.data0, d1: $0.data1) }, pts: pts)
        if !isLive { harvest.coverage.noteReach(.pump, through: pts) }
        nativeStore?.replaceCues(changed ? harvest.timeline.cues : nil,
                                 coverage: isLive ? nil : harvest.coverage)
        guard changed else { return }
        publishSnapshot()
    }

    /// Caller holds `lock`.
    private func publishSnapshot() {
        publishSeq += 1
        guard !publishQueued else { return }
        publishQueued = true
        Task { @MainActor [weak self] in self?.deliverSnapshot() }
    }

    @MainActor
    private func deliverSnapshot() {
        lock.lock()
        publishQueued = false
        let snapshot = harvest.timeline.cues
        let seq = publishSeq
        lock.unlock()
        engine?.updateClosedCaptionCues(snapshot, seq: seq, ccStreamIndex: ccStreamIndex, from: self)
    }
}

extension AetherEngine {

    /// True when the subtitle stream at `streamIndex` is an in-band CEA-608/708 track (rendered by the CC
    /// tap rather than the side-demuxer `EmbeddedSubtitleDecoder`).
    func activeSubtitleStreamIsClosedCaption(_ streamIndex: Int32) -> Bool {
        guard let codec = subtitleTracks.first(where: { $0.id == Int(streamIndex) })?.codec else { return false }
        return Self.isEmbeddedClosedCaptionCodec(codec)
    }

    /// Synthetic `TrackInfo.id` for A53/SEI-embedded captions (#131): no AVStream exists for them.
    /// Far above any real stream index, below `externalSubtitleTrackIDBase`.
    nonisolated public static let a53ClosedCaptionTrackID = 99_608

    /// First subtitle track that is a REAL demuxable in-band CC stream. Excludes the synthetic A53
    /// entry (#131): reload paths that rebuild a session without re-probing still carry it in
    /// `subtitleTracks`, and it has no AVStream to tap or serve; session-arming code must never
    /// key on it (the #98 rendition and the c608 tap would bind to nonexistent stream 99608).
    var demuxableClosedCaptionTrack: TrackInfo? {
        subtitleTracks.first { Self.isEmbeddedClosedCaptionCodec($0.codec) && $0.id != Self.a53ClosedCaptionTrackID }
    }

    /// #131: an A53-mode tap saw its first real caption data. Surface the synthetic `eia_608` track
    /// once; every existing CC selection/mirroring path (and host menus) keys off the codec + id.
    @MainActor
    func notifyA53CaptionsDetected(from tap: ClosedCaptionTap) {
        // A stale tap's pending notify (queued before a teardown/successor session swapped
        // `closedCaptionTap` out) must not resurrect the track on the wrong session.
        guard closedCaptionTap === tap else { return }
        guard !subtitleTracks.contains(where: { $0.id == Self.a53ClosedCaptionTrackID }) else { return }
        subtitleTracks.append(TrackInfo(
            id: Self.a53ClosedCaptionTrackID, name: "Closed Captions", codec: "eia_608",
            language: nil, isDefault: false))
        EngineLog.emit("[AetherEngine] A53 captions detected, surfaced synthetic CC track id=\(Self.a53ClosedCaptionTrackID)",
                       category: .engine)
    }

    /// Create the CC tap and wire it onto the video session before `start()` so the first producer keeps
    /// the CC stream. The tap runs for the whole session (CC packets are sparse, negligible cost) and
    /// maintains the cue buffer; cues are mirrored into `subtitleCues` only while CC is the active subtitle.
    /// #131: when the source has NO demuxable CC track, arm an A53-mode tap instead: the producer scans
    /// video-packet SEI for GA94 cc_data (H.264/HEVC only; the producer self-gates on codec) and the
    /// synthetic eia_608 track surfaces lazily on first real caption data (`notifyA53CaptionsDetected`).
    /// The tap buffers from packet 1, so no cues are lost before the menu entry exists.
    func setupClosedCaptionTapIfNeeded(session: HLSVideoEngine) {
        closedCaptionTap = nil
        ccCueSnapshot = []
        ccLastSnapshotSeq = 0
        // Excludes the synthetic A53 entry via `demuxableClosedCaptionTrack` (see its doc comment):
        // a reload that rebuilds the session without re-probing (audio switch, custom-source reload)
        // still carries it in subtitleTracks, and treating it as a real stream would arm a dead
        // observer, silently dropping captions after the reload.
        if let ccTrack = demuxableClosedCaptionTrack {
            let idx = Int32(ccTrack.id)
            let tap = ClosedCaptionTap(engine: self, ccStreamIndex: idx, isLive: loadedOptions.isLive)
            closedCaptionTap = tap
            wireRuns(of: tap, to: session)
            session.closedCaptionStreamIndexForSession = idx
            EngineLog.emit("[AetherEngine] CC tap armed on source stream=\(idx)", category: .engine)
            return
        }
        let tap = ClosedCaptionTap(engine: self, ccStreamIndex: Int32(Self.a53ClosedCaptionTrackID),
                                   isLive: loadedOptions.isLive)
        closedCaptionTap = tap
        wireRuns(of: tap, to: session)
        EngineLog.emit("[AetherEngine] A53 SEI caption tap armed (synthetic id \(Self.a53ClosedCaptionTrackID))",
                       category: .engine)
    }

    private func wireRuns(of tap: ClosedCaptionTap, to session: HLSVideoEngine) {
        session.closedCaptionFeedForSession = { [weak tap] anchor in tap?.beginFeed(at: anchor) ?? .init() }
        // Held strongly: the parking asks once the pump is done, when the engine may be on its next tap.
        session.closedCaptionHarvestForParking = { [tap] in tap.harvestForParking() }
        session.onParkedClosedCaptions = { [weak tap] in tap?.adopt($0) }
    }

    /// Receive the tap's latest cue snapshot (off the pump thread). Drops out-of-order snapshots (the
    /// MainActor hops aren't FIFO) so a stale one can't overwrite a fresher one. Mirror into `subtitleCues`
    /// only while the CC track is the active primary subtitle.
    ///
    /// Audit SUB-203: `seq` counts per tap and setup resets the engine's side to 0, so a replaced tap
    /// still ingesting on an abandoned pump would pass the order check with its old count, and the new
    /// tap's snapshots would then be dropped until they caught up. Only the current tap is heard.
    @MainActor
    func updateClosedCaptionCues(_ snapshot: [SubtitleCue], seq: Int, ccStreamIndex: Int32,
                                 from tap: ClosedCaptionTap) {
        guard closedCaptionTap === tap else { return }
        guard seq > ccLastSnapshotSeq else { return }
        ccLastSnapshotSeq = seq
        ccCueSnapshot = snapshot
        guard isSubtitleActive(for: .primary), activeEmbeddedSubtitleStreamIndex == ccStreamIndex else { return }
        subtitleCues = snapshot
    }
}
