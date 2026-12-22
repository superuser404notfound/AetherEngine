import Foundation
import AVFoundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// In-band closed-caption support: CEA-608 from a demuxable caption track (`eia_608` / QuickTime `c608`)
/// (#77), and CEA-608 and CEA-708 from caption data inside the video (#131).
///
/// Externalised tap: a read-only observer attached to the `HLSSegmentProducer`'s source demuxer (the
/// connection the engine already reads reliably). The producer keeps the `eia_608` caption stream, hands
/// each of its packets to the tap, then drops it (never muxed → output byte-identical). The tap decodes
/// on the pump thread
/// and **owns the cue buffer**, publishing an immutable snapshot to the MainActor whenever it changes.
/// The engine mirrors that snapshot into `subtitleCues` while the CC track is the active subtitle.
///
/// Because the tap holds the full buffer, enabling CC mid-playback shows captions instantly (mirror the
/// snapshot, no producer restart), and a seek that re-pumps an overlapping region can't create duplicate
/// cues (the single buffer owns them). `makeProducer` re-threads the observer onto every restart, so it
/// survives seek/reload/wedge with no second connection.
///
/// 608 is field-1 / CC1 only (see `CEA608Decoder`). CEA-708 services are decoded by `CEA708Decoder`
/// when `preference` asks for them, each into a cue buffer of its own. Decode state is guarded by an
/// internal lock (the restart path can briefly overlap two pumps on one tap); `@unchecked Sendable` for
/// the observer-closure boundary. Snapshot publication hops to the MainActor.
final class ClosedCaptionTap: @unchecked Sendable {
    private weak var engine: AetherEngine?
    /// Id of the main caption track: the demuxable stream's index, or
    /// `AetherEngine.a53ClosedCaptionTrackID` for captions inside the video.
    let ccStreamIndex: Int32
    /// Which formats the tap decodes and which track each lands on. `.prefer608` is the tap as it was
    /// before 708: type 2 and 3 triplets are dropped before any state is touched.
    let preference: EmbeddedClosedCaptionPreference

    /// Guards all decode state below. `ingest()` normally runs only on the single producer pump thread, but
    /// the restart path abandons an old pump after a 5 s join timeout (`HLSVideoEngine.performRestart`), so an
    /// abandoned old pump can briefly overlap the new one calling into the same tap. The lock keeps `decoder`
    /// (not thread-safe) and the cue buffer memory-safe under that overlap, mirroring `NativeSubtitleCueStore`
    /// (#55). Worst case during the rare overlap is a few garbled cues that self-correct on the next reset/EOC.
    private let lock = NSLock()

    private let decoder = CEA608Decoder()
    private var assembler = DTVCCPacketAssembler()
    private let decoder708 = CEA708Decoder()
    private var lastPTS: Double = -1

    /// The cues of one caption track. Guarded by `lock`.
    private struct CueBuffer {
        var cues: [SubtitleCue] = []
        var openCueID: Int?
        var nextID = 0
    }

    /// One buffer per track the tap feeds, by track id: the main track, and one per 708 service that
    /// has a track of its own. Guarded by `lock`.
    private var buffers: [Int32: CueBuffer] = [:]

    /// Keep this many seconds of decoded cues behind the furthest-decoded caption (the producer runs
    /// ahead of the playhead, so this window comfortably covers the visible region in both directions).
    private static let retentionSeconds: Double = 180
    /// Provisional dwell for a caption with no explicit end yet; trimmed by the next caption/erase.
    private static let provisionalDwell: Double = 12
    /// `.prefer708`: how long 708 service 1 may write no text before 608 feeds the main track again.
    /// Short enough that an advert break without 708 loses a few seconds of captions at most, long
    /// enough that 608 does not cut in between two captions of a 708 service that is alive.
    static let cea708FallbackSeconds: Double = 5

    /// Monotonic snapshot sequence, shared by every track of the tap. The MainActor hops are
    /// unstructured Tasks with no ordering guarantee, so a burst of rapid publishes (fast initial pump)
    /// could land a STALE snapshot after a fresh one and overwrite it, captions then render with
    /// un-trimmed provisional ends (too early / back-to-back). The engine drops any snapshot whose seq
    /// is older than the last it applied for the same track.
    private var publishSeq = 0
    /// Set from the MainActor on `seek()`; consumed on the next ingest to drop decoder + buffer state at a
    /// known discontinuity. A plain `Bool` write/read across threads is benign here, at worst a reset is
    /// applied one packet late. Preferred over a wall-clock PTS-gap heuristic, which false-fires on the
    /// long no-caption gaps (silence / music) that are normal for a sparse caption track.
    private var resetRequested = false

    /// #131 A53 mode (`ccStreamIndex == AetherEngine.a53ClosedCaptionTrackID`): triplets come from
    /// video-packet SEI (producer path, decode order) or decoded-frame side data (SW path,
    /// presentation order) instead of a demuxable caption stream. Guarded by `lock`.
    private var reorder = A53ReorderBuffer()
    private var reorderOverflowLogged = false
    /// Track ids already reported to the engine for its track list. Never cleared: a track stays in
    /// the menu once it has shown real data.
    private var surfacedTracks: Set<Int32> = []
    /// `.prefer708`: whether 708 fed the main track's last cue. nil until the first cue. For the log.
    private var mainTrackFedBy708: Bool?
    /// Whether 708 service 1 fed the main track's last cue. Read by a reload before the teardown,
    /// to know which format the viewer was reading on the main track.
    var mainTrackIsFedBy708: Bool { lock.withLock { mainTrackFedBy708 == true } }

    init(engine: AetherEngine, ccStreamIndex: Int32, preference: EmbeddedClosedCaptionPreference = .prefer608) {
        self.engine = engine
        self.ccStreamIndex = ccStreamIndex
        self.preference = preference
    }

    /// Track id of a 708 service: the main track for service 1 under `.prefer708`, where 708 and 608
    /// share one entry, and otherwise the service's own synthetic id.
    func trackID(forService service: Int) -> Int32 {
        preference == .prefer708 && service == 1
            ? ccStreamIndex
            : Int32(AetherEngine.cea708ClosedCaptionTrackIDBase + service)
    }

    /// The cues of one track as they stand, read under the lock. For tests and diagnostics: the
    /// engine gets its copies through `updateClosedCaptionCues`.
    func cues(forTrack track: Int32) -> [SubtitleCue] {
        lock.lock(); defer { lock.unlock() }
        return buffers[track]?.cues ?? []
    }

    /// Ids of the tracks the tap has reported to the engine's track list, ascending.
    var surfacedTrackIDs: [Int32] {
        lock.lock(); defer { lock.unlock() }
        return surfacedTracks.sorted()
    }

    /// Drop decoder + cue-buffer state on the next ingest. Called from `seek()` so a scrub starts clean.
    func requestReset() {
        lock.lock(); resetRequested = true; lock.unlock()
    }

    /// Drop every decoder's state and every track's cues. Caller holds `lock`.
    private func resetDecodeStateLocked() {
        decoder.reset()
        assembler.reset()
        decoder708.reset()
        for id in buffers.keys {
            buffers[id]?.cues.removeAll(keepingCapacity: true)
            buffers[id]?.openCueID = nil
        }
    }

    /// Consume a pending seek reset: drop decoder, cue-buffer, and reorder state at a known
    /// discontinuity so a scrub starts clean. Caller holds `lock`.
    private func consumeResetIfRequestedLocked() {
        guard resetRequested else { return }
        resetRequested = false
        reorder.reset()
        resetDecodeStateLocked()
    }

    /// The pairs the tap decodes out of a triplet list: 608 field 1 always, and the 708 packet
    /// triplets unless the preference is 608 only. Field 2 (type 1) is not decoded.
    private func pairs(from triplets: [CCDataParser.CCTriplet]) -> [A53ReorderBuffer.Pair] {
        let wants708 = preference != .prefer608
        return triplets.compactMap {
            $0.type == 0 || (wants708 && $0.type >= 2)
                ? A53ReorderBuffer.Pair(d0: $0.data0, d1: $0.data1, type: $0.type) : nil
        }
    }

    /// Shared decode feed at a known presentation PTS; returns the ids of the tracks whose cue buffer
    /// changed. A backward PTS jump means the producer re-anchored (live reopen / restart): drop stale
    /// decoder state AND the cue buffers so the old region can't bleed across the cut (or duplicate
    /// when the new region is re-pumped). A forward PTS gap is NOT treated as a seek; it's a normal
    /// silence/music gap in a sparse caption track. Caller holds `lock`.
    private func feedLocked(pairs: [A53ReorderBuffer.Pair], pts: Double) -> Set<Int32> {
        if lastPTS >= 0, pts < lastPTS - 1.0 {
            resetDecodeStateLocked()
        }
        lastPTS = pts
        var changed: Set<Int32> = []
        for p in pairs {
            if p.type == 0 {
                for action in decoder.feed(p.d0, p.d1) {
                    guard admits608Locked(action, at: pts) else { continue }
                    switch action {
                    case .display(let text): applyLocked(text: text, pts: pts, track: ccStreamIndex)
                    case .clear: applyLocked(text: nil, pts: pts, track: ccStreamIndex)
                    }
                    changed.insert(ccStreamIndex)
                }
            } else if let packet = assembler.push(type: p.type, p.d0, p.d1) {
                decoder708.feed(packet, pts: pts)
            }
        }
        guard preference != .prefer608 else { return changed }
        // Once per frame, whether or not it carried 708 bytes: this call is also the decoder's clock.
        for event in decoder708.advance(to: pts) {
            let track = trackID(forService: event.service)
            if track == ccStreamIndex {
                // While 608 holds the main track, a 708 clear has nothing of its own to clear: it
                // would blank the 608 caption on screen. Seen when 708 returns after a gap: the
                // sequence break deletes the (empty) windows before any 708 text arrives.
                if event.action == .clear, mainTrackFedBy708 == false { continue }
                noteMainTrackSourceLocked(is708: true)
            }
            switch event.action {
            case .display(let text): applyLocked(text: text, pts: event.pts, track: track)
            case .clear: applyLocked(text: nil, pts: event.pts, track: track)
            }
            changed.insert(track)
        }
        for service in decoder708.servicesWithText {
            surfaceLocked(track: trackID(forService: service), service: service)
        }
        return changed
    }

    /// Whether a 608 action reaches the main track. Always, except under `.prefer708` while 708
    /// service 1 is alive: it has written text within `cea708FallbackSeconds`. A 608 clear still
    /// gets through while the caption on screen is a 608 one: 708 counts as alive from its first
    /// character, which can sit in a hidden window for a while, and its own clears are not applied
    /// to a 608 caption (see `feedLocked`), so nothing else would take that caption down.
    /// Caller holds `lock`.
    private func admits608Locked(_ action: CEA608Decoder.Action, at pts: Double) -> Bool {
        guard preference == .prefer708 else { return true }
        if let last708 = decoder708.lastTextPTS(service: 1), pts - last708 <= Self.cea708FallbackSeconds {
            return action == .clear && mainTrackFedBy708 == false
        }
        noteMainTrackSourceLocked(is708: false)
        return true
    }

    /// Log which format feeds the main track when it changes (`.prefer708` only). Caller holds `lock`.
    private func noteMainTrackSourceLocked(is708: Bool) {
        guard preference == .prefer708, mainTrackFedBy708 != is708 else { return }
        mainTrackFedBy708 = is708
        EngineLog.emit("[AetherEngine] closed captions: main track fed by "
                       + (is708 ? "CEA-708 service 1" : "CEA-608 (no CEA-708 text)"), category: .engine)
    }

    /// #131 lazy track surfacing: the first non-null field-1 pair (parity bits stripped) proves a
    /// real 608 service. Padding-only cc_data never surfaces a track.
    static func containsRealCaptionData(_ pairs: [A53ReorderBuffer.Pair]) -> Bool {
        pairs.contains { $0.type == 0 && (($0.d0 & 0x7F) != 0 || ($0.d1 & 0x7F) != 0) }
    }

    /// Report a track to the engine's track list, once. `service` is nil for the main track on 608
    /// data. The main track of a demuxable caption stream is already in the list. Caller holds `lock`.
    private func surfaceLocked(track: Int32, service: Int?) {
        guard !surfacedTracks.contains(track) else { return }
        surfacedTracks.insert(track)
        guard track != ccStreamIndex || track == Int32(AetherEngine.a53ClosedCaptionTrackID) else { return }
        let dedicatedService = track == ccStreamIndex ? nil : service
        Task { @MainActor [weak engine, weak self] in
            guard let self else { return }
            if let dedicatedService {
                engine?.notifyCEA708ServiceDetected(dedicatedService, from: self)
            } else {
                engine?.notifyA53CaptionsDetected(from: self)
            }
        }
    }

    /// Caller holds `lock`. Fires the engine's synthetic-track surfacing exactly once.
    private func detectCaptionDataLocked(_ pairs: [A53ReorderBuffer.Pair]) {
        guard !surfacedTracks.contains(ccStreamIndex), Self.containsRealCaptionData(pairs) else { return }
        surfaceLocked(track: ccStreamIndex, service: nil)
    }

    /// #131 producer-path ingest: decode-order SEI triplet groups, reordered to presentation order
    /// before decode (see `A53ReorderBuffer`). Runs on the producer pump thread.
    func ingestA53(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double, dtsSeconds: Double?) {
        let pairs = pairs(from: triplets)
        guard !pairs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        consumeResetIfRequestedLocked()
        detectCaptionDataLocked(pairs)
        let ready = reorder.insert(pts: ptsSeconds, pairs: pairs, dts: dtsSeconds)
        if reorder.overflowed, !reorderOverflowLogged {
            reorderOverflowLogged = true
            EngineLog.emit("[AetherEngine] A53 reorder buffer overflow (non-monotonic video DTS?)",
                           category: .engine)
        }
        var changed: Set<Int32> = []
        for group in ready {
            changed.formUnion(feedLocked(pairs: group.pairs, pts: group.pts))
        }
        publishLocked(changed, referencePTS: lastPTS)
    }

    /// #131 SW-path ingest: decoded frames arrive in presentation order; bypasses the reorder
    /// buffer. Runs on the SW host's demux thread.
    func ingestA53Ordered(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double) {
        let pairs = pairs(from: triplets)
        guard !pairs.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }
        consumeResetIfRequestedLocked()
        detectCaptionDataLocked(pairs)
        publishLocked(feedLocked(pairs: pairs, pts: ptsSeconds), referencePTS: ptsSeconds)
    }

    /// Called on the producer pump thread for each CC-stream packet.
    func ingest(_ packet: UnsafePointer<AVPacket>, timeBase tb: AVRational) {
        let pairs = pairs(from: CCDataParser.parseCCDataTriplets(packet: packet))
        guard !pairs.isEmpty else { return }

        // Parsing above touches only the packet; everything below mutates shared decode state.
        lock.lock()
        defer { lock.unlock() }

        let raw = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        let pts: Double
        if raw != Int64.min, tb.num > 0, tb.den > 0 {
            pts = Double(raw) * Double(tb.num) / Double(tb.den)
        } else {
            pts = lastPTS >= 0 ? lastPTS : 0
        }

        consumeResetIfRequestedLocked()
        publishLocked(feedLocked(pairs: pairs, pts: pts), referencePTS: pts)
    }

    /// Put one display change into a track's cue buffer: `text` is the caption now showing, nil when
    /// the screen was cleared. Caller holds `lock`.
    private func applyLocked(text: String?, pts: Double, track: Int32) {
        var buffer = buffers[track] ?? CueBuffer()
        defer { buffers[track] = buffer }
        // Close the currently-displayed caption at this PTS.
        if let id = buffer.openCueID, let idx = buffer.cues.firstIndex(where: { $0.id == id }) {
            let c = buffer.cues[idx]
            if c.endTime > pts, c.startTime <= pts {
                buffer.cues[idx] = c.with(endTime: pts)
            }
            buffer.openCueID = nil
        }
        guard let text, !text.isEmpty else { return }
        // Dedupe: an in-buffer re-decode of the same caption adopts the existing cue instead of stacking.
        if let existing = buffer.cues.first(where: { abs($0.startTime - pts) < 0.10 && $0.text == text }) {
            buffer.openCueID = existing.id
            return
        }
        let id = buffer.nextID
        buffer.nextID += 1
        let cue = SubtitleCue(id: id, startTime: pts, endTime: pts + Self.provisionalDwell, body: .text(text))
        buffer.cues.insert(cue, at: AetherEngine.upperBoundByStartTime(cue.startTime, in: buffer.cues))
        buffer.openCueID = id
    }

    /// Prune and publish the buffers that changed. Caller holds `lock`.
    private func publishLocked(_ changed: Set<Int32>, referencePTS: Double) {
        for track in changed.sorted() {
            guard var buffer = buffers[track] else { continue }
            let cutoff = referencePTS - Self.retentionSeconds
            if cutoff > 0 {
                buffer.cues.removeAll { $0.endTime < cutoff && $0.id != buffer.openCueID }
                buffers[track] = buffer
            }
            publishSeq += 1
            let snapshot = buffer.cues
            let seq = publishSeq
            Task { @MainActor [weak engine, weak self] in
                guard let self else { return }
                engine?.updateClosedCaptionCues(snapshot, seq: seq, ccStreamIndex: track, from: self)
            }
        }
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
    public nonisolated static let a53ClosedCaptionTrackID = 99_608

    /// Base of the synthetic `TrackInfo.id`s for CEA-708 caption services inside the video: service
    /// N (1 to 63) is this plus N, with codec `eia_708`. Under `EmbeddedClosedCaptionPreference.prefer708`
    /// service 1 has no id of its own; it feeds the track `a53ClosedCaptionTrackID`.
    public nonisolated static let cea708ClosedCaptionTrackIDBase = 99_700

    /// True for the ids the engine makes up for captions inside the video, which have no AVStream.
    nonisolated static func isSyntheticClosedCaptionTrackID(_ id: Int) -> Bool {
        id == a53ClosedCaptionTrackID
            || (id > cea708ClosedCaptionTrackIDBase && id <= cea708ClosedCaptionTrackIDBase + 63)
    }

    /// First subtitle track that is a REAL demuxable in-band CC stream. Excludes the synthetic A53
    /// entries (#131): reload paths that rebuild a session without re-probing still carry them in
    /// `subtitleTracks`, and they have no AVStream to tap or serve; session-arming code must never
    /// key on one (the #98 rendition and the c608 tap would bind to nonexistent stream 99608).
    var demuxableClosedCaptionTrack: TrackInfo? {
        subtitleTracks.first {
            Self.isEmbeddedClosedCaptionCodec($0.codec) && !Self.isSyntheticClosedCaptionTrackID($0.id)
        }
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

    /// A tap saw the first text of a CEA-708 service that has a track of its own. Surface it once,
    /// with the same stale-tap guard as `notifyA53CaptionsDetected`.
    @MainActor
    func notifyCEA708ServiceDetected(_ service: Int, from tap: ClosedCaptionTap) {
        guard closedCaptionTap === tap, (1...63).contains(service) else { return }
        let id = Self.cea708ClosedCaptionTrackIDBase + service
        guard !subtitleTracks.contains(where: { $0.id == id }) else { return }
        subtitleTracks.append(TrackInfo(
            id: id, name: "Closed Captions (CEA-708 service \(service))", codec: "eia_708",
            language: nil, isDefault: false))
        EngineLog.emit("[AetherEngine] CEA-708 service \(service) carries text, surfaced synthetic CC track id=\(id)",
                       category: .engine)
    }

    /// Reset the caption state a session start owns, and drop synthetic 708 tracks the new session's
    /// preference cannot feed: a reload that keeps `subtitleTracks` may follow a changed
    /// `embeddedClosedCaptionPreference`, and a track nothing feeds is a dead menu entry.
    func resetClosedCaptionStateForSessionStart(preference: EmbeddedClosedCaptionPreference) {
        closedCaptionTap = nil
        ccCueSnapshots = [:]
        ccLastSnapshotSeqs = [:]
        ccNativeStore = nil
        let base = Self.cea708ClosedCaptionTrackIDBase
        switch preference {
        case .both: break
        case .prefer708:
            // Service 1 feeds the main track from here on. The service has shown text, so the main
            // track is listed now: a selection that moves to it (`closedCaptionSelectionAfterReload`)
            // must find it. With a demuxable caption track the main track is that one, already listed.
            if let index = subtitleTracks.firstIndex(where: { $0.id == base + 1 }) {
                let hasMainTrack = demuxableClosedCaptionTrack != nil
                    || subtitleTracks.contains { $0.id == Self.a53ClosedCaptionTrackID }
                subtitleTracks.remove(at: index)
                if !hasMainTrack {
                    subtitleTracks.insert(TrackInfo(
                        id: Self.a53ClosedCaptionTrackID, name: "Closed Captions", codec: "eia_608",
                        language: nil, isDefault: false), at: index)
                }
            }
        case .prefer608: subtitleTracks.removeAll { $0.id > base && $0.id <= base + 63 }
        }
    }

    /// Where a subtitle selection goes after a reload, given the preference the reload runs under.
    /// A selection moves only when its text does. Two cases:
    ///
    /// - A selected CEA-708 service lost its own track. Service 1 goes to the main caption track:
    ///   the same service feeds it under `.prefer708`, and the 608 copy of the same programme does
    ///   under `.prefer608`. Another service has no 608 counterpart, so under `.prefer608` it
    ///   returns nil and subtitles go off.
    /// - The main track was selected and 708 service 1 fed it (`mainTrackFedBy708`, read before the
    ///   teardown), and the reload runs under `.both`. That text is on the service's own track now,
    ///   and the main track carries 608 only, which a stream may not have.
    ///
    /// Staying on the old id in either case would read as active and never deliver a cue.
    nonisolated static func closedCaptionSelectionAfterReload(
        _ index: Int, preference: EmbeddedClosedCaptionPreference, mainTrack: Int,
        mainTrackFedBy708: Bool = false
    ) -> Int? {
        let base = cea708ClosedCaptionTrackIDBase
        if preference == .both, mainTrackFedBy708, index == a53ClosedCaptionTrackID { return base + 1 }
        guard index > base, index <= base + 63, preference != .both else { return index }
        if index == base + 1 { return mainTrack }
        return preference == .prefer608 ? nil : index
    }

    /// Select the embedded subtitle track a reload found active, at the id it has under the reload's
    /// preference (`closedCaptionSelectionAfterReload`), or turn subtitles off when it has none.
    /// Every reload path that restores an embedded selection goes through here: the session
    /// rebuild (custom sources, audio switches) and the load-based reload (URLs). `preference` is
    /// the loaded options' value; tests pass their own. `mainTrackWasFedBy708` is the old tap's
    /// `mainTrackIsFedBy708`, read before the teardown.
    func reselectEmbeddedSubtitleAfterReload(index: Int, startAt: Double, mainTrackWasFedBy708: Bool,
                                             preference: EmbeddedClosedCaptionPreference? = nil) {
        guard let target = Self.closedCaptionSelectionAfterReload(
            index, preference: preference ?? loadedOptions.embeddedClosedCaptionPreference,
            mainTrack: demuxableClosedCaptionTrack?.id ?? Self.a53ClosedCaptionTrackID,
            mainTrackFedBy708: mainTrackWasFedBy708) else {
            clearSubtitle()
            return
        }
        selectSubtitleTrack(index: target, startAt: startAt)
    }

    /// Create the CC tap and wire it onto the video session before `start()` so the first producer keeps
    /// the CC stream. The tap runs for the whole session (CC packets are sparse, negligible cost) and
    /// maintains the cue buffer; cues are mirrored into `subtitleCues` only while CC is the active subtitle.
    /// #131: when the source has NO demuxable CC track, arm an A53-mode tap instead: the producer scans
    /// video-packet SEI for GA94 cc_data (H.264/HEVC only; the producer self-gates on codec) and the
    /// synthetic eia_608 track surfaces lazily on first real caption data (`notifyA53CaptionsDetected`).
    /// The tap buffers from packet 1, so no cues are lost before the menu entry exists.
    func setupClosedCaptionTapIfNeeded(session: HLSVideoEngine) {
        let preference = loadedOptions.embeddedClosedCaptionPreference
        resetClosedCaptionStateForSessionStart(preference: preference)
        // Excludes the synthetic A53 entry via `demuxableClosedCaptionTrack` (see its doc comment):
        // a reload that rebuilds the session without re-probing (audio switch, custom-source reload)
        // still carries it in subtitleTracks, and treating it as a real stream would arm a dead
        // observer, silently dropping captions after the reload.
        if let ccTrack = demuxableClosedCaptionTrack {
            let idx = Int32(ccTrack.id)
            let tap = ClosedCaptionTap(engine: self, ccStreamIndex: idx, preference: preference)
            closedCaptionTap = tap
            session.closedCaptionStreamIndexForSession = idx
            session.closedCaptionObserverForSession = { [weak tap] packet, tb in
                tap?.ingest(packet, timeBase: tb)
            }
            EngineLog.emit("[AetherEngine] CC tap armed on source stream=\(idx)", category: .engine)
            return
        }
        let tap = ClosedCaptionTap(engine: self, ccStreamIndex: Int32(Self.a53ClosedCaptionTrackID),
                                   preference: preference)
        closedCaptionTap = tap
        session.a53CaptionObserverForSession = { [weak tap] triplets, pts, dts, tb in
            guard pts != Int64.min, tb.num > 0, tb.den > 0 else { return }
            let scale = Double(tb.num) / Double(tb.den)
            tap?.ingestA53(triplets, ptsSeconds: Double(pts) * scale,
                           dtsSeconds: dts != Int64.min ? Double(dts) * scale : nil)
        }
        EngineLog.emit("[AetherEngine] A53 SEI caption tap armed (synthetic id \(Self.a53ClosedCaptionTrackID), "
                       + "preference \(preference.rawValue))", category: .engine)
    }

    /// Receive the tap's latest cue snapshot for one caption track (off the pump thread). Drops
    /// out-of-order snapshots (the MainActor hops aren't FIFO) so a stale one can't overwrite a fresher
    /// one of the same track. Mirror into `subtitleCues` only while that track is the active primary subtitle.
    ///
    /// Audit SUB-203: `seq` counts per tap and setup resets the engine's side to 0, so a replaced tap
    /// still ingesting on an abandoned pump would pass the order check with its old count, and the new
    /// tap's snapshots would then be dropped until they caught up. Only the current tap is heard.
    @MainActor
    func updateClosedCaptionCues(_ snapshot: [SubtitleCue], seq: Int, ccStreamIndex: Int32,
                                 from tap: ClosedCaptionTap) {
        guard closedCaptionTap === tap else { return }
        guard seq > ccLastSnapshotSeqs[ccStreamIndex, default: 0] else { return }
        ccLastSnapshotSeqs[ccStreamIndex] = seq
        ccCueSnapshots[ccStreamIndex] = snapshot
        // #98: keep the native rendition store current with the full tap buffer (replaceCues handles
        // roll-up end-time updates), independent of which subtitle is actively selected, so the
        // rendition is ready the moment the user selects 608. The store belongs to the main track.
        if ccStreamIndex == tap.ccStreamIndex { ccNativeStore?.replaceCues(snapshot) }
        guard isSubtitleActive(for: .primary), activeEmbeddedSubtitleStreamIndex == ccStreamIndex else { return }
        subtitleCues = snapshot
    }
}
