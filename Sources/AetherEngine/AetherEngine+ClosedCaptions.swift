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
/// snapshot, no producer restart). `makeProducer` re-threads the observer onto every restart, so it
/// survives seek/reload/wedge with no second connection.
///
/// AE#1380: the tap is the only reader captions have, and a segment served from the cache is never
/// read again, so a cue dropped here is gone. A seek therefore drops nothing. Each producer opens a
/// new run (`beginRun`), which resets the decoder and keeps the cues.
///
/// 608 is field-1 / CC1 only (see `CEA608Decoder`). CEA-708 services are decoded by `CEA708Decoder`
/// when `preference` asks for them, each into a timeline of its own. Decode state is guarded by an
/// internal lock (the restart path can briefly overlap two pumps on one tap); `@unchecked Sendable` for
/// the observer-closure boundary. Snapshot publication hops to the MainActor.
final class ClosedCaptionTap: @unchecked Sendable {
    /// What one producer feeds. The tap refuses it once a later producer started.
    struct Feed: Sendable {
        var packet: (@Sendable (UnsafePointer<AVPacket>, AVRational) -> Void)?
        var a53: (@Sendable ([CCDataParser.CCTriplet], Int64, Int64, AVRational) -> Void)?
    }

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
    /// (#55). What such a pump still delivers is refused by its run (`beginRun`).
    private let lock = NSLock()

    private let decoder = CEA608Decoder()
    private var assembler = DTVCCPacketAssembler()
    private let decoder708 = CEA708Decoder()
    private var lastPTS: Double = -1

    /// Cues and the stretches read for them, guarded by `lock`. Only the c608 route keeps coverage.
    private var harvest = ClosedCaptionHarvest()

    /// `.prefer708`: how long 708 service 1 may write no text before 608 feeds the main track again.
    /// Short enough that an advert break without 708 loses a few seconds of captions at most, long
    /// enough that 608 does not cut in between two captions of a 708 service that is alive.
    static let cea708FallbackSeconds: Double = 5

    /// #98: the native rendition's store. Filled here rather than from the MainActor, so a `.vtt`
    /// request never sees a stretch as read before its cues are in. Set before the producer starts.
    var nativeStore: NativeSubtitleCueStore?

    /// A live source's clock can restart, so a jump back in time there is new content.
    private let isLive: Bool

    /// Monotonic snapshot sequence. The MainActor hops are unstructured Tasks with no ordering guarantee;
    /// the engine drops any snapshot whose seq is older than the last it applied for the same track.
    private var publishSeq = 0
    /// One hop carries whatever is newest when it runs. The buffer holds the whole session, and a pump
    /// filling the cache at full speed would otherwise queue a copy of it per caption.
    private var publishQueued = false
    /// Tracks whose cues changed since the last hop.
    private var unpublishedTracks: Set<Int32> = []

    /// Which producer is feeding. A restart gives up on an old pump after a join timeout, so one can
    /// still deliver packets, and its cues would now stay for the session.
    private var run = 0

    /// #131 A53 mode (`ccStreamIndex == AetherEngine.a53ClosedCaptionTrackID`): triplets come from
    /// video-packet SEI (producer path, decode order) or decoded-frame side data (SW path,
    /// presentation order) instead of a demuxable caption stream. Guarded by `lock`.
    private var reorder = A53ReorderBuffer()
    private var reorderOverflowLogged = false
    /// Track ids already reported to the engine for its track list. Never cleared: a track stays in
    /// the menu once it has shown real data.
    private var surfacedTracks: Set<Int32> = []
    /// Whether 708 service 1 fed the main track's last cue. Read by a reload before the teardown,
    /// to know which format the viewer was reading on the main track.
    var mainTrackIsFedBy708: Bool {
        lock.withLock { harvest.mainTrackFedBy708 ?? mainTrackWasFedBy708BeforeReload }
    }
    /// The previous session's answer, for a second reload before this one has shown a caption.
    private var mainTrackWasFedBy708BeforeReload = false
    /// Whether the video has carried any 708 packet data. Pictures without caption data only matter then.
    private var has708Data = false
    /// `.prefer708`: last time 708 service 1 put text on the main track. After a seek, the time the
    /// run started if 708 fed the track there, so 608 has to wait out the fallback time again.
    private var last708Display: Double?
    private var runJustStarted = false

    init(engine: AetherEngine, ccStreamIndex: Int32, isLive: Bool = false,
         preference: EmbeddedClosedCaptionPreference = .prefer608) {
        self.engine = engine
        self.ccStreamIndex = ccStreamIndex
        self.isLive = isLive
        self.preference = preference
    }

    func noteMainTrackSourceBeforeReload(is708: Bool) {
        guard preference == .prefer708 else { return }   // elsewhere the main track is 608 only
        lock.withLock { mainTrackWasFedBy708BeforeReload = is708 }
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
        return cuesLocked(track)
    }

    private func cuesLocked(_ track: Int32) -> [SubtitleCue] {
        track == ccStreamIndex ? harvest.timeline.cues : harvest.services[track]?.cues ?? []
    }

    /// Ids of the tracks the tap has reported to the engine's track list, ascending.
    var surfacedTrackIDs: [Int32] {
        lock.lock(); defer { lock.unlock() }
        return surfacedTracks.sorted()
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

    /// The software host moved its one reader and dropped every frame of the old position. The cues
    /// stay, on live too: a rewind there reads the same stretch of the same clock again.
    func beginRunAfterSoftwareSeek() {
        lock.lock(); defer { lock.unlock() }
        beginRunLocked()
        lastPTS = -1
    }

    private func beginRunLocked() {
        reorder.reset()
        resetDecodersLocked()
        harvest.beginRun()
        runJustStarted = true
    }

    private func resetDecodersLocked() {
        decoder.reset()
        assembler.reset()
        decoder708.reset()
        last708Display = nil
        runJustStarted = false
    }

    /// The captions of the segments a stopped session parked, for the session that adopts them.
    func harvestForParking() -> ClosedCaptionHarvest {
        lock.lock(); defer { lock.unlock() }
        return harvest
    }

    func adopt(_ parked: ClosedCaptionHarvest) {
        lock.lock(); defer { lock.unlock() }
        harvest = parked
        harvest.beginRun()
        nativeStore?.replaceCues(harvest.timeline.cues, coverage: harvest.coverage)
        publishLocked(harvest.tracks(main: ccStreamIndex))
        // The new pump may never meet another caption, and a synthetic track is only listed once one is seen.
        for track in harvest.tracks(main: ccStreamIndex) where !cuesLocked(track).isEmpty {
            surfaceLocked(track: track)
        }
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

    /// Shared decode feed at a known presentation PTS; returns the ids of the tracks whose cues changed.
    /// A backward PTS jump nobody announced means the source's timestamps restarted (live reopen, a
    /// chunk seam): the buffered cues belong to another clock and go. A forward PTS gap is NOT treated
    /// as a seek; it's a normal silence/music gap in a sparse caption track. Caller holds `lock`.
    private func feedLocked(pairs: [A53ReorderBuffer.Pair], pts: Double) -> Set<Int32> {
        var changed: Set<Int32> = []
        if lastPTS >= 0, pts < lastPTS - 1.0 {
            changed = harvest.tracks(main: ccStreamIndex).filter { !cuesLocked($0).isEmpty }
            resetDecodersLocked()
            harvest.removeAll()
        }
        lastPTS = pts
        if runJustStarted {
            runJustStarted = false
            settleMainTrackSourceLocked(at: pts)
        }
        for p in pairs {
            if p.type == 0 {
                for action in decoder.feed(p.d0, p.d1) {
                    guard admits608Locked(action, at: pts) else { continue }
                    harvest.timeline.apply(action, pts: pts)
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
                // The same before 708 has shown anything: a service that only sends commands must
                // not claim the track.
                if event.action == .clear {
                    guard harvest.mainTrackFedBy708 == true else { continue }
                } else {
                    noteMainTrackSourceLocked(is708: true)
                    last708Display = event.pts
                }
            }
            switch event.action {
            case .display(let text): showLocked(text, at: event.pts, track: track)
            case .clear: showLocked(nil, at: event.pts, track: track)
            }
            changed.insert(track)
            if track == ccStreamIndex, event.action != .clear, let id = harvest.timeline.openCueID {
                harvest.mainCuesFrom708.insert(id)
            }
        }
        for service in decoder708.servicesWithText {
            surfaceLocked(track: trackID(forService: service))
        }
        return changed
    }

    /// Whether a 608 action reaches the main track. Always, except under `.prefer708` while 708
    /// service 1 is alive: it has written or shown text within `cea708FallbackSeconds`. A 608 clear still
    /// gets through while the caption on screen is a 608 one: 708 counts as alive from its first
    /// character, which can sit in a hidden window for a while, and its own clears are not applied
    /// to a 608 caption (see `feedLocked`), so nothing else would take that caption down.
    /// Caller holds `lock`.
    private func admits608Locked(_ action: CEA608Decoder.Action, at pts: Double) -> Bool {
        guard preference == .prefer708 else { return true }
        if let last708 = [decoder708.lastTextPTS(service: 1), last708Display].compactMap({ $0 }).max(),
           pts - last708 <= Self.cea708FallbackSeconds {
            return action == .clear && harvest.mainTrackFedBy708 == false
        }
        if action != .clear { noteMainTrackSourceLocked(is708: false) }
        return true
    }

    /// A new run starts at `pts`. Which format feeds the main track is set to what its last caption
    /// there came from; where none is known, the format that fed the track last stays. On a 708
    /// stretch 608 is then held back, erases included. Caller holds `lock`.
    private func settleMainTrackSourceLocked(at pts: Double) {
        guard preference == .prefer708 else { return }
        let cues = harvest.timeline.cues
        let next = AetherEngine.upperBoundByStartTime(pts, in: cues)
        if next > 0 { noteMainTrackSourceLocked(is708: harvest.mainCuesFrom708.contains(cues[next - 1].id)) }
        if harvest.mainTrackFedBy708 == true { last708Display = pts }
    }

    /// Log which format feeds the main track when it changes (`.prefer708` only). Caller holds `lock`.
    private func noteMainTrackSourceLocked(is708: Bool) {
        guard preference == .prefer708, harvest.mainTrackFedBy708 != is708 else { return }
        harvest.mainTrackFedBy708 = is708
        EngineLog.emit("[AetherEngine] closed captions: main track fed by "
                       + (is708 ? "CEA-708 service 1" : "CEA-608 (no CEA-708 text)"), category: .engine)
    }

    /// One display change of a track: `text` is the caption now showing, nil when the screen was
    /// cleared. Caller holds `lock`.
    private func showLocked(_ text: String?, at pts: Double, track: Int32) {
        if track == ccStreamIndex {
            harvest.timeline.show(text, at: pts)
        } else {
            harvest.services[track, default: ClosedCaptionTimeline()].show(text, at: pts)
        }
    }

    /// #131 lazy track surfacing: the first non-null field-1 pair (parity bits stripped) proves a
    /// real 608 service. Padding-only cc_data never surfaces a track.
    static func containsRealCaptionData(_ pairs: [A53ReorderBuffer.Pair]) -> Bool {
        pairs.contains { $0.type == 0 && (($0.d0 & 0x7F) != 0 || ($0.d1 & 0x7F) != 0) }
    }

    /// Report a track to the engine's track list, once. The main track of a demuxable caption stream
    /// is already in the list. Caller holds `lock`.
    private func surfaceLocked(track: Int32) {
        guard surfacedTracks.insert(track).inserted else { return }
        let isMain = track == ccStreamIndex
        guard !isMain || track == Int32(AetherEngine.a53ClosedCaptionTrackID) else { return }
        Task { @MainActor [weak engine, weak self] in
            guard let self else { return }
            if isMain {
                engine?.notifyA53CaptionsDetected(from: self)
            } else {
                engine?.notifyCEA708ServiceDetected(
                    Int(track) - AetherEngine.cea708ClosedCaptionTrackIDBase, from: self)
            }
        }
    }

    /// Caller holds `lock`. Fires the engine's synthetic-track surfacing exactly once.
    private func detectCaptionDataLocked(_ pairs: [A53ReorderBuffer.Pair]) {
        guard !surfacedTracks.contains(ccStreamIndex), Self.containsRealCaptionData(pairs) else { return }
        surfaceLocked(track: ccStreamIndex)
    }

    /// #131 producer-path ingest: decode-order SEI triplet groups, reordered to presentation order
    /// before decode (see `A53ReorderBuffer`). Runs on the producer pump thread.
    func ingestA53(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double, dtsSeconds: Double?, run: Int) {
        let pairs = pairs(from: triplets)
        guard !pairs.isEmpty || preference != .prefer608 else { return }
        lock.lock()
        defer { lock.unlock() }
        if !has708Data { has708Data = pairs.contains { $0.type >= 2 } }
        guard !pairs.isEmpty || has708Data else { return }
        guard run == self.run else { return }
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
        publishLocked(changed)
    }

    /// #131 SW-path ingest: decoded frames arrive in presentation order; bypasses the reorder
    /// buffer. Runs on the SW host's demux thread.
    func ingestA53Ordered(_ triplets: [CCDataParser.CCTriplet], ptsSeconds: Double) {
        let pairs = pairs(from: triplets)
        guard !pairs.isEmpty || preference != .prefer608 else { return }
        lock.lock()
        defer { lock.unlock() }
        if !has708Data { has708Data = pairs.contains { $0.type >= 2 } }
        guard !pairs.isEmpty || has708Data else { return }
        detectCaptionDataLocked(pairs)
        publishLocked(feedLocked(pairs: pairs, pts: ptsSeconds))
    }

    /// Called on the producer pump thread for each CC-stream packet.
    func ingest(_ packet: UnsafePointer<AVPacket>, timeBase tb: AVRational, run: Int) {
        let pairs = pairs(from: CCDataParser.parseCCDataTriplets(packet: packet))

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

        let changed = pairs.isEmpty ? [] : feedLocked(pairs: pairs, pts: pts)
        if !isLive { harvest.coverage.noteReach(.pump, through: pts) }
        nativeStore?.replaceCues(changed.contains(ccStreamIndex) ? harvest.timeline.cues : nil,
                                 coverage: isLive ? nil : harvest.coverage)
        publishLocked(changed)
    }

    /// Caller holds `lock`.
    private func publishLocked(_ changed: Set<Int32>) {
        guard !changed.isEmpty else { return }
        unpublishedTracks.formUnion(changed)
        publishSeq += 1
        guard !publishQueued else { return }
        publishQueued = true
        Task { @MainActor [weak self] in self?.deliverSnapshot() }
    }

    @MainActor
    private func deliverSnapshot() {
        lock.lock()
        publishQueued = false
        let snapshots = unpublishedTracks.sorted().map { ($0, cuesLocked($0)) }
        unpublishedTracks.removeAll()
        let seq = publishSeq
        lock.unlock()
        for (track, cues) in snapshots {
            engine?.updateClosedCaptionCues(cues, seq: seq, ccStreamIndex: track, from: self)
        }
    }
}

extension TrackInfo {
    /// Whether this is a CEA-608 or CEA-708 caption track, one with its own stream or one inside the video.
    /// False for a caption track of an HLS playlist that AVPlayer plays itself: AVFoundation lists those as
    /// ordinary subtitles (see `isHearingImpaired`).
    public var isClosedCaption: Bool { AetherEngine.isEmbeddedClosedCaptionCodec(codec) }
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
        closedCaptionTap?.noteMainTrackSourceBeforeReload(is708: mainTrackWasFedBy708)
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
            let tap = ClosedCaptionTap(engine: self, ccStreamIndex: idx, isLive: loadedOptions.isLive,
                                       preference: preference)
            closedCaptionTap = tap
            wireRuns(of: tap, to: session)
            session.closedCaptionStreamIndexForSession = idx
            EngineLog.emit("[AetherEngine] CC tap armed on source stream=\(idx)", category: .engine)
            return
        }
        let tap = ClosedCaptionTap(engine: self, ccStreamIndex: Int32(Self.a53ClosedCaptionTrackID),
                                   isLive: loadedOptions.isLive, preference: preference)
        closedCaptionTap = tap
        wireRuns(of: tap, to: session)
        EngineLog.emit("[AetherEngine] A53 SEI caption tap armed (synthetic id \(Self.a53ClosedCaptionTrackID), "
                       + "preference \(preference.rawValue))", category: .engine)
    }

    private func wireRuns(of tap: ClosedCaptionTap, to session: HLSVideoEngine) {
        session.closedCaptionFeedForSession = { [weak tap] anchor in tap?.beginFeed(at: anchor) ?? .init() }
        // Held strongly: the parking asks once the pump is done, when the engine may be on its next tap.
        session.closedCaptionHarvestForParking = { [tap] in tap.harvestForParking() }
        session.onParkedClosedCaptions = { [weak tap] in tap?.adopt($0) }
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
        guard isSubtitleActive(for: .primary), activeEmbeddedSubtitleStreamIndex == ccStreamIndex else { return }
        subtitleCues = snapshot
    }
}
