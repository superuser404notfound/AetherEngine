import Foundation
import CommonCrypto
import os

/// Live HLS ingest as a forward-only `IOReader`. Resolves master -> highest-BANDWIDTH variant, polls the media playlist, fetches MPEG-TS segments through a bounded prefetch pipeline (#177: up to `maxConcurrentSegmentFetches` in flight, committed in playlist order), and exposes a single TS byte stream for `AetherEngine.load(source: .custom(reader, formatHint: "mpegts"), options: <isLive>)`.
///
/// MPEG-TS or fMP4 (`EXT-X-MAP`) segments on the main variant, clear or AES-128 clear-key (decrypted by `HLSSegmentDecryptor`). An fMP4 stream is its init section followed by its segments, read by FFmpeg's `mp4` demuxer; the reader names that demuxer itself (`resolveSegmentFormatHint`), so a host's `"mpegts"` hint does not have to change. SAMPLE-AES, unreachable and stalled streams go terminal with `HLSIngestError`, and the host falls back to another route.
///
/// Demuxed-audio (ARD-style video-only variants + separate EXT-X-MEDIA:TYPE=AUDIO,URI=...): the resolver spins up a companion `HLSLiveIngestReader` on the rendition playlist and exposes it as `companionAudioReader`. The companion accepts TS, fMP4 and Apple packed audio (ADTS AAC, AC-3 or E-AC-3 with ID3v2 PRIV program-clock timestamp; ARD masteraudio1 style). `resolveSegmentFormatHint` blocks until the first segment is classified so the engine picks the right FFmpeg demuxer. `packedAudioTimestampOffset90k` anchors the synthesized side-audio clock.
///
/// FIFO caps at 16 MB plus at most one segment of overshoot.
public final class HLSLiveIngestReader: IOReader, LiveIngestSourceInfo, FragmentedSegmentBoundarySource,
    @unchecked Sendable {

    /// Governs first-segment acceptance: `.mainVideo` requires TS; `.companionAudio` also accepts Apple packed audio.
    enum Role {
        case mainVideo
        case companionAudio
    }

    private let playlistURL: URL
    private let httpHeaders: [String: String]
    /// Audit LOAD-208: an ingest the engine built for its own reroute reads the session's header
    /// store, so `updateRequestHeaders` reaches it. A host-built reader keeps the headers it was given.
    let followsSessionHeaders: Bool
    private var _headerStore: RequestHeaderStore?
    /// The URL the host gave `httpHeaders` for. A companion inherits its parent's, since its own
    /// playlist URL is one the master named (audit NET-7).
    let credentialOrigin: URL
    /// Tracks active origins and open state for a main video reader and its companion audio reader.
    /// Kept behind its own lock so queries snapshot URLs and release the lock before calling into
    /// `OriginRequestBudget`.
    private final class PartnerCoordination: @unchecked Sendable {
        private struct RoleState {
            var isStarted = false
            var isOpen = true
            var originsByKey: [String: URL] = [:]
        }

        private let lock = NSLock()
        private var mainVideo = RoleState()
        private var companionAudio = RoleState()

        private func state(for role: Role) -> RoleState {
            switch role {
            case .mainVideo: return mainVideo
            case .companionAudio: return companionAudio
            }
        }

        private func updateState(for role: Role, _ mutate: (inout RoleState) -> Void) {
            switch role {
            case .mainVideo: mutate(&mainVideo)
            case .companionAudio: mutate(&companionAudio)
            }
        }

        func markStarted(role: Role) {
            lock.withLock {
                updateState(for: role) { state in
                    state.isStarted = true
                }
            }
        }

        func record(_ urls: [URL], for role: Role) {
            let keyed = urls.compactMap { url -> (String, URL)? in
                guard let key = OriginRequestBudget.originKey(for: url) else { return nil }
                return (key, url)
            }
            guard !keyed.isEmpty else { return }
            lock.withLock {
                updateState(for: role) { state in
                    for (key, url) in keyed where state.originsByKey[key] == nil {
                        state.originsByKey[key] = url
                    }
                }
            }
        }

        func markClosed(role: Role) {
            lock.withLock {
                updateState(for: role) { state in
                    state.isOpen = false
                }
            }
        }

        func partnerOriginsIfOpen(for callerRole: Role) -> [URL] {
            let partnerRole: Role = callerRole == .mainVideo ? .companionAudio : .mainVideo
            return lock.withLock {
                let partner = state(for: partnerRole)
                guard partner.isStarted, partner.isOpen else { return [] }
                return Array(partner.originsByKey.values)
            }
        }
    }

    private let role: Role
    private let allowsCompanionAudio: Bool
    static let maximumQueuedBytes = 16 * 1024 * 1024
    private let fifo = ByteFIFO(capacity: maximumQueuedBytes)
    /// Wider than the VOD reader's 2 MB: a live window with hours of DVR at short segments is a
    /// legitimately long playlist, and this one is refetched every few seconds rather than once.
    static let maximumPlaylistBytes = 8 * 1024 * 1024
    private let transport: TuneTransport
    var session: URLSession { transport.session }
    private var ingestTask: Task<Void, Never>?
    private let startLock = NSLock()
    private var started = false
    private var consumerAttached = false
    private var closed = false
    // All _-prefixed vars are protected by startLock.
    private var _partnerCoordination: PartnerCoordination?
    private var _activeBudgetAborts: [UInt64: OriginRequestBudget.AbortSignal] = [:]
    private var _nextBudgetAbortID: UInt64 = 0
    private var _budgetSlotWaitSecondsForTesting: TimeInterval?
    private var _terminalFailure: Error?
    /// Written before any segment byte reaches the FIFO; first write wins.
    private var _upstreamTargetDuration: Double?
    /// Tracks observed segment-arrival cadence for LL-HLS shaping (AetherEngine#167). Updated whenever new
    /// upstream segments appear; read via `observedLiveCadenceSeconds`.
    private var _cadenceMeter = LiveArrivalCadenceMeter()
    /// AE#447: longest EXTINF the upstream has actually served, the measured counterpart to
    /// `_upstreamTargetDuration`. Monotonic; read via `upstreamSegmentDurationSeconds`.
    private var _upstreamSegmentDurationSeconds: Double?
    /// AE#684: summed EXTINF of the join batch. Written with the join line, before its bytes flow.
    private var _joinBacklogSeconds: Double?
    /// AE#684: the join batch has been committed to the FIFO in full / has been seen consumed.
    private var _joinBatchCommitted = false
    /// A segment has gone into the FIFO. Past this point a request that cannot reach the origin
    /// gets `midStreamNetworkLossRetryBudget` instead of the tune's budget.
    private var _hasDeliveredSegment = false
    private var _joinSpent = false
    /// Installed by the resolver before the first FIFO byte; nil = muxed audio.
    private var _companionAudioReader: HLSLiveIngestReader?
    /// AE#359: SUBTITLES renditions of the picked variant, resolved to absolute URLs. Metadata only.
    private var _subtitleRenditions: [LiveSubtitleRenditionInfo] = []
    /// AE#359: EXT-X-PROGRAM-DATE-TIME of the first segment this reader joined at, i.e. the wall time
    /// the engine's own timeline starts at. The anchor a sibling rendition is placed against.
    private var _joinWallClock: Date?
    /// "mpegts", "mp4", or "aac", "ac3" or "eac3" for packed audio, classified from the first segment's leading bytes (and its init section), written before that segment's first FIFO byte.
    private var _segmentFormatHint: String?
    private var _packedAudioTimestampOffset90k: Int64?
    private var _packedAudioCodec: PackedAudioCodec?
    /// `LoadOptions.liveEdgeCushionSeconds`, validated, set by the engine before the first read: the
    /// join takes enough of the upstream listing to cover it (`HLSPlaylistTracker.joining(cushion:)`).
    private var _joinCushionSeconds: Double?
    /// AE#1090: where the first batch begins (`LoadOptions.liveJoinsAtPlaylistStart`, or the reopen of
    /// a session that joined there). Set before the first read.
    private var _joinPoint: HLSPlaylistTracker.JoinPoint = .liveEdge
    /// AE#1090: media sequence of the first segment not yet delivered to the FIFO, so a reopen of a
    /// session behind the edge resumes there instead of jumping to live.
    private var _nextUndeliveredSequence: Int?
    /// The Retry-After of the last refused playlist request, taken by the refresh loop as it waits.
    private var _playlistRetryAfter: TimeInterval?
    /// The budget the last failed playlist refresh ran under. Tests read it instead of timing the
    /// give-up, which a starved runner stretches (AetherEngine#1291).
    private var _refreshRetryBudgetInForce: TimeInterval?

    /// `formatResolved` flips after classification OR on any ingest exit, so `resolveSegmentFormatHint` never outwait a dead ingest.
    private let formatCondition = NSCondition()
    private var formatResolved = false

    /// Tune-scoped AES-128 key cache and in-flight coalescing live on `TuneTransport` so main video,
    /// companion audio, and live reopens share warm keys and coalesce concurrent cold misses, while
    /// `keyCacheClosed` gates new key fetches after `close()` on this reader.
    private var keyCacheClosed = false
    /// The playlist window names only a handful of key URIs at once (audit NET-208).
    static let maximumCachedKeys = 16

    /// Coalesced state for one in-flight AES-128 key fetch. Accessed exclusively under `TuneTransport.keyLock`;
    /// continuations are always resumed outside the lock. Cancelling one waiter wakes only that waiter
    /// while sibling segments or companion readers still wait on the shared fetch; cancelling the last
    /// active waiter aborts the fetch task too so a hung key URI does not hold an origin slot.
    /// Internal only so tests can drive it; any caller outside a single-threaded test must hold the lock.
    final class InFlightKeyFetch: @unchecked Sendable {
        let id: UInt64
        var task: Task<Void, Never>?
        private var result: Result<Data, Error>?
        private var waiters: [UInt64: Waiter] = [:]
        private var nextWaiterID: UInt64 = 0

        private struct Waiter {
            let owner: ObjectIdentifier
            weak var reader: HLSLiveIngestReader?
            var continuation: CheckedContinuation<Data, Error>?
        }

        init(id: UInt64) { self.id = id }

        var waiterCount: Int { waiters.count }

        func reserveWaiterID(owner: HLSLiveIngestReader) -> UInt64 {
            nextWaiterID &+= 1
            waiters[nextWaiterID] = Waiter(owner: ObjectIdentifier(owner), reader: owner)
            return nextWaiterID
        }

        func attachWaiter(_ waiterID: UInt64, continuation: CheckedContinuation<Data, Error>) -> Result<Data, Error>? {
            guard waiters[waiterID] != nil else {
                return .failure(CancellationError())
            }
            if let result {
                waiters.removeValue(forKey: waiterID)
                return result
            }
            waiters[waiterID]?.continuation = continuation
            return nil
        }

        func cancelWaiter(_ waiterID: UInt64) -> (continuation: CheckedContinuation<Data, Error>?, shouldAbortTask: Bool) {
            guard result == nil, let waiter = waiters.removeValue(forKey: waiterID) else { return (nil, false) }
            return (waiter.continuation, waiters.isEmpty)
        }

        func cancelWaiters(forOwner owner: ObjectIdentifier) -> (continuations: [CheckedContinuation<Data, Error>], shouldAbortTask: Bool) {
            guard result == nil else { return ([], false) }
            let matchingIDs = waiters.compactMap { $0.value.owner == owner ? $0.key : nil }
            guard !matchingIDs.isEmpty else { return ([], false) }
            var cancelled: [CheckedContinuation<Data, Error>] = []
            var abortTask = false
            for id in matchingIDs {
                let outcome = cancelWaiter(id)
                if let cont = outcome.continuation { cancelled.append(cont) }
                if outcome.shouldAbortTask { abortTask = true }
            }
            return (cancelled, abortTask)
        }

        func anyOpenReader() -> HLSLiveIngestReader? {
            for waiter in waiters.values {
                if let reader = waiter.reader, !reader.isClosed {
                    return reader
                }
            }
            return nil
        }

        func finish(with result: Result<Data, Error>) -> [CheckedContinuation<Data, Error>] {
            guard self.result == nil else { return [] }
            self.result = result
            let pending = waiters.values.compactMap(\.continuation)
            // A reserved waiter may attach after completion; only a still-registered ID gets the result.
            waiters = waiters.filter { $0.value.continuation == nil }
            return pending
        }
    }

    /// #177: bounded prefetch window. Serial fetch paid a connection + TTFB round-trip per segment
    /// with no bytes flowing, capping ingest near real-time on high-bitrate streams. Four in-flight
    /// fetches saturate the link while bounding in-memory segment bytes to the window size.
    static let maxConcurrentSegmentFetches = 4

    /// AE#678: the prefetch window narrowed to the origin's request budget. A host that declares
    /// `maxConcurrentSourceRequests = 1` for a single-connection provider meant every request this
    /// reader makes, and four parallel segment fetches were four connections to it. When main video
    /// and a demuxed companion audio reader share a multi-slot capped origin, partition the cap across
    /// both pipelines so their combined segment fetches stay within `budgetLimit`.
    static func segmentFetchConcurrency(
        budgetLimit: Int?,
        sharesOriginWithPartner: Bool = false,
        role: Role = .mainVideo
    ) -> Int {
        guard let budgetLimit else { return maxConcurrentSegmentFetches }
        let effectiveLimit = effectiveReaderSlotLimit(
            budgetLimit: budgetLimit,
            sharesOriginWithPartner: sharesOriginWithPartner,
            role: role
        ) ?? maxConcurrentSegmentFetches
        return max(1, min(maxConcurrentSegmentFetches, effectiveLimit))
    }

    static func effectiveReaderSlotLimit(
        budgetLimit: Int?,
        sharesOriginWithPartner: Bool,
        role: Role
    ) -> Int? {
        guard let budgetLimit else { return nil }
        guard sharesOriginWithPartner, budgetLimit > 1 else { return max(1, budgetLimit) }
        let half = budgetLimit / 2
        return role == .mainVideo ? half + budgetLimit % 2 : half
    }

    /// The URL the host loaded, which is what `OriginRequestBudget` keys the declared ceiling on.
    var budgetOriginURL: URL { playlistURL }

    /// First-segment classification latch; touched only from the ingest task's ordered commit path.
    private var sniffedFirstSegment = false

    /// AE#1221: leading segments a companion stepped over because their PMT names no audio. Touched
    /// only from the ingest task's ordered commit path.
    private var skippedSilentLeadingSegments = 0

    /// AE#1221: at most this many leading segments without audio are stepped over. A bumper is a few
    /// seconds; a rendition that stays silent longer than this fails the open as before.
    static let maxSilentLeadingSegments = 4

    /// The init section (EXT-X-MAP) the byte stream carries and its bytes, nil for MPEG-TS. Touched
    /// only from the ingest task's ordered commit path.
    private var streamInitSection: (section: HLSInitSection, bytes: Data)?

    /// Set when the ingest ended at a segment whose init section changed (or whose carriage did): the
    /// media sequence of that segment, where a fresh reader picks up. Guarded by `startLock`.
    private var _carriageSeamSequence: Int?
    /// The join point a reader built for a seam hands on to the readers after it: the session's own,
    /// not the one-off `.sequence` it started at. Nil uses `_joinPoint`. Guarded by `startLock`.
    private var _reopenJoinPoint: HLSPlaylistTracker.JoinPoint?

    public var terminalError: HLSIngestError? {
        // Keep the public terminal-state contract; the engine consumes the original cause below.
        terminalFailure.map { ($0 as? HLSIngestError) ?? .playlistUnreachable(status: -1) }
    }

    var terminalFailure: Error? {
        startLock.withLock { _terminalFailure }
    }

    public var upstreamTargetDuration: Double? {
        startLock.withLock { _upstreamTargetDuration }
    }

    public var observedLiveCadenceSeconds: Double? {
        let now = Self.monotonicNow()
        return startLock.withLock { _cadenceMeter.observedCadence(at: now) }
    }

    public var upstreamSegmentDurationSeconds: Double? {
        startLock.withLock { _upstreamSegmentDurationSeconds }
    }

    private var _announcedClockRestarts = 0
    var announcedClockRestarts: Int { startLock.withLock { _announcedClockRestarts } }

    var joinBacklogSeconds: Double? {
        startLock.withLock { _joinBacklogSeconds }
    }

    var joinIsSpent: Bool {
        let (spent, committed, companion) = startLock.withLock {
            (_joinSpent, _joinBatchCommitted, _companionAudioReader)
        }
        if spent { return true }
        guard Self.pumpJoinIsSpent(
            main: (committed, fifo.isEmptyWithReaderParked),
            companion: companion?.pumpJoinState
        ) else { return false }
        startLock.withLock { _joinSpent = true }
        return true
    }

    /// One reader's half of `joinIsSpent`: whether a consumer is reading an open ingest, whether its
    /// join batch is committed, and whether it is empty with its consumer parked on it. Eager prefetch
    /// before a consumer attaches (`consumerAttached == false`) and closed companions (`closed == true`,
    /// such as after a muxed-audio fallback) do not count against the pump's join seal.
    var pumpJoinState: (started: Bool, committed: Bool, parked: Bool) {
        let (activeConsumer, committed) = startLock.withLock {
            (started && consumerAttached && !closed, _joinBatchCommitted)
        }
        return (activeConsumer, committed, fifo.isEmptyWithReaderParked)
    }

    /// AE#684: the fact is the PUMP's, not one reader's. With a demuxed audio rendition the cutter
    /// merges two readers on one thread and parks on whichever runs dry first, and a rendition whose
    /// segments end a little before the video's runs dry first every time: the video reader is then
    /// never parked, and a fact read off it alone never becomes true (measured: the full seal over a
    /// window that cannot hold it, 2.2 s to first picture under `.fastZap` and 10.4 s under
    /// `.standard`, where 7.25.1 took 0.18 s). So both join batches have to be committed, and the
    /// cutter has to be parked on EITHER empty reader: it holds a packet of the other one it cannot
    /// place until the dry one delivers, so nothing more is cut either way. A companion that was
    /// never started is not being read at all and does not count.
    static func pumpJoinIsSpent(main: (committed: Bool, parked: Bool),
                                companion: (started: Bool, committed: Bool, parked: Bool)?) -> Bool {
        guard main.committed else { return false }
        guard let companion, companion.started else { return main.parked }
        guard companion.committed else { return false }
        return main.parked || companion.parked
    }

    public var closedLiveCadenceSeconds: Double? {
        startLock.withLock { _cadenceMeter.closedCadence }
    }

    /// Monotonic seconds (uptime); immune to wall-clock jumps that would corrupt interval measurement.
    private static func monotonicNow() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    public var companionAudioReader: IOReader? {
        startLock.withLock { _companionAudioReader }
    }

    var subtitleRenditions: [LiveSubtitleRenditionInfo] {
        startLock.withLock { _subtitleRenditions }
    }

    var joinWallClock: Date? {
        startLock.withLock { _joinWallClock }
    }

    public var packedAudioTimestampOffset90k: Int64? {
        startLock.withLock { _packedAudioTimestampOffset90k }
    }

    /// Blocks (bounded by `formatResolveTimeout`) until the first segment is classified. Classification happens before any FIFO byte, so the demuxer that opens immediately after reads from byte 0. Returns nil when the ingest went terminal or timed out.
    public func resolveSegmentFormatHint() -> String? {
        resolveSegmentFormatHint(abortingWhen: { false })
    }

    /// The same wait, given up (returning nil) as soon as `shouldAbort` says so: it is checked at least
    /// every `formatResolveAbortPoll`. A demuxer open waits here before it has a provider a close
    /// could cancel, so this is how a close reaches it.
    func resolveSegmentFormatHint(abortingWhen shouldAbort: () -> Bool) -> String? {
        startIfNeeded(attachingConsumer: true)
        let deadline = Date().addingTimeInterval(Self.formatResolveTimeout)
        formatCondition.lock()
        while !formatResolved, Date() < deadline, !shouldAbort() {
            _ = formatCondition.wait(until: min(deadline, Date().addingTimeInterval(Self.formatResolveAbortPoll)))
        }
        formatCondition.unlock()
        return startLock.withLock { _segmentFormatHint }
    }

    static let formatResolveAbortPoll: TimeInterval = 0.05

    /// 30s: ingest's per-fetch timeouts (10s request / 30s resource, 3 attempts) keep healthy streams inside this; anything slower is dead and should fail fast to the server-muxed route.
    private static let formatResolveTimeout: TimeInterval = 30

    /// Install companion under startLock. If close() raced the resolver, the new companion is closed immediately so no loop or URLSession outlives the parent.
    /// Set before the first read; a reader already ingesting keeps the depth it joined at.
    func setJoinCushion(_ seconds: Double?) {
        startLock.lock()
        _joinCushionSeconds = seconds
        startLock.unlock()
    }

    private var joinCushionSeconds: Double? {
        startLock.lock()
        defer { startLock.unlock() }
        return _joinCushionSeconds
    }

    /// AE#1090: `LoadOptions.liveJoinsAtPlaylistStart`. Set before the first read.
    func setJoinsAtPlaylistStart(_ joinsAtStart: Bool) {
        setJoinPoint(joinsAtStart ? .playlistStart : .liveEdge)
    }

    func setJoinPoint(_ point: HLSPlaylistTracker.JoinPoint) {
        startLock.withLock { _joinPoint = point }
    }

    var joinPoint: HLSPlaylistTracker.JoinPoint {
        startLock.withLock { _joinPoint }
    }

    private func installCompanion(_ companion: HLSLiveIngestReader, mainOrigins: [URL]) {
        companion.setJoinCushion(joinCushionSeconds)
        // The companion never reopens on its own, and the engine builds no reopen for a session that
        // has one (`ingestReopenFactory`), so a `.sequence` resume never reaches here. Only the first
        // join point carries over; the rendition's own sequence axis would not match anyway.
        if joinPoint != .liveEdge { companion.setJoinPoint(.playlistStart) }
        startLock.lock()
        let raceClosed = closed
        if !raceClosed { _companionAudioReader = companion }
        startLock.unlock()
        if raceClosed {
            companion.close()
        } else if mainOrigins.allSatisfy({
            Self.allowsSpeculativeOverlap(readerOriginURL: $0, targetURL: companion.budgetOriginURL)
        }) {
            // Overlap the companion's playlist fetch, first segment, and format classification with
            // the main video variant fetch, video join, and Demuxer.open. Skip eager start when
            // any main or companion origin is serialized to a single request slot or actively paced.
            companion.startIfNeeded(attachingConsumer: false)
        }
    }

    var budgetSlotWaitSecondsForTesting: TimeInterval? {
        get { startLock.withLock { _budgetSlotWaitSecondsForTesting } }
        set { startLock.withLock { _budgetSlotWaitSecondsForTesting = newValue } }
    }

    var refreshRetryBudgetInForce: TimeInterval? {
        startLock.withLock { _refreshRetryBudgetInForce }
    }

    /// True when `OriginRequestBudget` allows speculative parallel requests for `targetURL` on this
    /// reader: neither `readerOriginURL` nor `targetURL` is serialized to a single slot or actively
    /// request-rate paced after a refusal.
    static func allowsSpeculativeOverlap(readerOriginURL: URL, targetURL: URL) -> Bool {
        let budget = OriginRequestBudget.shared
        if budget.requiresSerialRequests(readerOriginURL) || budget.isPaced(readerOriginURL) {
            return false
        }
        if budget.requiresSerialRequests(targetURL) || budget.isPaced(targetURL) {
            return false
        }
        return true
    }

    public convenience init(playlistURL: URL) {
        self.init(playlistURL: playlistURL, httpHeaders: [:], role: .mainVideo)
    }

    /// `httpHeaders` ride on every fetch (playlist, segment, AES key) and inherit to the companion audio
    /// reader, so header-enforcing IPTV origins (Referer / User-Agent / Authorization, #119) accept the
    /// ingest the same way they accept the AVPlayer bypass (AetherEngine#168). Credential headers go
    /// only to `playlistURL`'s origin with no TLS downgrade (audit NET-7).
    public convenience init(playlistURL: URL, httpHeaders: [String: String],
                            diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context) {
        self.init(playlistURL: playlistURL, httpHeaders: httpHeaders, role: .mainVideo,
                  diagnosticContext: diagnosticContext)
    }

    /// #199: fresh reader over the same playlist URL and headers, for the in-engine live reopen of an
    /// engine-created ingest session (the dead reader's construction inputs are immutable, so the fresh
    /// one rejoins the same channel at its current live edge). Main-video role only: the companion
    /// audio reader's lifetime is owned by its parent and never reopens independently.
    func makeFreshMainReader() -> HLSLiveIngestReader? {
        guard role == .mainVideo else { return nil }
        let activeTransport = transport.isInvalidated ? TuneTransport(deadlines: transport.deadlines) : transport
        let fresh = HLSLiveIngestReader(playlistURL: playlistURL, httpHeaders: currentHeaders, role: .mainVideo,
                                        partnerCoordination: nil, transport: activeTransport,
                                        allowsCompanionAudio: false, diagnosticContext: diagnosticContext,
                                        followsSessionHeaders: followsSessionHeaders)
        if let store = startLock.withLock({ _headerStore }) { fresh.adoptSessionHeaderStore(store) }
        fresh.budgetSlotWaitSecondsForTesting = budgetSlotWaitSecondsForTesting
        fresh.setJoinCushion(joinCushionSeconds)
        // AE#1090: a session behind the edge picks up where this reader stopped delivering. The bytes
        // still in the dead FIFO are lost either way, which is a few seconds at 1x pacing, against the
        // whole delay a live-edge rejoin would throw away.
        let (point, resume, seam, ownPoint) = startLock.withLock {
            (_reopenJoinPoint ?? _joinPoint, _nextUndeliveredSequence, _carriageSeamSequence, _joinPoint)
        }
        if let seam {
            // The old stream ended at an init section change; the fresh one starts with the new init
            // at that segment, so nothing between the two is lost. Later reopens keep the session's
            // own join point (a live-edge session still rejoins at the edge).
            fresh.setJoinPoint(.sequence(seam))
            fresh.startLock.withLock { fresh._reopenJoinPoint = point }
        } else if point != .liveEdge {
            // A seam reader that died before its first segment still starts at the seam, never back
            // at the session's own join point, which would replay what played before the seam.
            fresh.setJoinPoint(resume.map { .sequence($0) } ?? ownPoint)
        }
        return fresh
    }

    private let diagnosticContext: SourceNetworkDiagnostics.Context?

    /// The reader the engine builds for its own live reroutes (AE#168 / AE#363 / AE#199).
    static func engineIngest(playlistURL: URL, httpHeaders: [String: String],
                             diagnosticContext: SourceNetworkDiagnostics.Context?) -> HLSLiveIngestReader {
        HLSLiveIngestReader(playlistURL: playlistURL, httpHeaders: httpHeaders, role: .mainVideo,
                            diagnosticContext: diagnosticContext, followsSessionHeaders: true)
    }

    /// Called by the engine once the session's store exists, which is after the reader was built.
    func adoptSessionHeaderStore(_ store: RequestHeaderStore) {
        guard followsSessionHeaders else { return }
        startLock.withLock { _headerStore = store }
    }

    private var currentHeaders: [String: String] {
        startLock.withLock { _headerStore }?.current ?? httpHeaders
    }

    /// Leave room for concurrent video, audio and key requests within one tune.
    /// OriginRequestBudget enforces provider limits across tunes.
    static let sharedSessionConnectionsPerHost = 64

    /// The real-time limits a tune runs under. Production always uses the shipped values.
    ///
    /// Tests that hold a request at a gated origin set longer ones through `deadlinesForTesting`. A
    /// held request with no bytes ends after `request` seconds, and a CI runner can leave a test
    /// unscheduled for longer than that between holding it and looking at what the reader did.
    struct Deadlines: Sendable, Equatable {
        var request: TimeInterval = 10
        var resource: TimeInterval = 30
        var admissionRetry: TimeInterval = HLSLiveIngestReader.refreshRetryBudget
        /// One admission wait. Past it a learned cap may be gone over. `budgetSlotWaitSecondsForTesting`
        /// still wins where a test sets it.
        var slotWait: TimeInterval = HLSLiveIngestReader.budgetSlotWaitSeconds
        /// Playlist refreshes in a row without a new segment before the ingest ends as stalled. At
        /// most 6 s apart, so this is a clock too. Behind a segment shorter than the longest listed one, or on
        /// an upstream that lists several at a time, it takes more of them (`HLSPlaylistTracker.stallIsTerminal`).
        var stalledRefreshes: Int = 6

        static let shipped = Deadlines()
    }

    /// Read once, when a tune's transport is built, on the task that builds it. Companion readers and
    /// in-session reopens share or inherit that transport, so they keep the same limits. A reader
    /// built off that task (a detached thread or task, a dispatch queue) gets the shipped limits.
    @TaskLocal static var deadlinesForTesting: Deadlines?

    /// Configuration factory for a tune's ephemeral `URLSession`. Internal so tests can verify the
    /// exact shipped per-tune connection pool and private cookie-jar settings directly.
    static func makeSharedSessionConfiguration(deadlines: Deadlines = .shipped) -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = sharedSessionConnectionsPerHost
        config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = deadlines.request
        // 30s resource ceiling: one-shot fetches must fail fast so the host can fall back. The c7592ed no-ceiling lesson applies to long-lived stream connections, not bounded one-shot fetches.
        config.timeoutIntervalForResource = deadlines.resource
        return EngineNetwork.configure(config)
    }

    /// Tune-scoped ephemeral `URLSession`, private cookie jar, and bounded AES-128 key cache shared
    /// by the main video reader, its companion audio reader, and in-session live reopens.
    private final class TuneTransport: @unchecked Sendable {
        let session: URLSession
        let cookieStorage: HTTPCookieStorage?
        private let sessionDelegate = EngineTLS.SessionTrustDelegate(mergesIsolatedCookieJar: true)
        let keyLock = NSLock()
        private var invalidated = false
        private var activeFetches = 0
        var keyCache: [String: Data] = [:]
        var keyCacheOrder: [String] = []
        var inFlightKeyFetches: [String: InFlightKeyFetch] = [:]
        var nextKeyFetchID: UInt64 = 0
        let deadlines: HLSLiveIngestReader.Deadlines

        init(deadlines: HLSLiveIngestReader.Deadlines? = nil) {
            let deadlines = deadlines ?? HLSLiveIngestReader.deadlinesForTesting ?? .shipped
            self.deadlines = deadlines
            let config = HLSLiveIngestReader.makeSharedSessionConfiguration(deadlines: deadlines)
            self.cookieStorage = (config.httpShouldSetCookies
                && config.httpCookieAcceptPolicy != .never
                && config.httpCookieStorage !== HTTPCookieStorage.shared) ? config.httpCookieStorage : nil
            self.session = URLSession(configuration: config,
                                      delegate: sessionDelegate, delegateQueue: nil)
        }

        var isInvalidated: Bool {
            keyLock.withLock { invalidated }
        }

        func beginFetch() throws {
            try keyLock.withLock {
                if invalidated { throw CancellationError() }
                activeFetches += 1
            }
        }

        func endFetch() {
            let shouldInvalidateNow = keyLock.withLock { () -> Bool in
                activeFetches = max(0, activeFetches - 1)
                return invalidated && activeFetches == 0
            }
            if shouldInvalidateNow {
                session.invalidateAndCancel()
            }
        }

        func invalidate() {
            let shouldInvalidateNow = keyLock.withLock { () -> Bool in
                guard !invalidated else { return false }
                invalidated = true
                return activeFetches == 0
            }
            if shouldInvalidateNow {
                session.invalidateAndCancel()
            }
        }

        deinit { invalidate() }
    }

    private init(playlistURL: URL, httpHeaders: [String: String] = [:], role: Role,
                 credentialOrigin: URL? = nil,
                 partnerCoordination: PartnerCoordination?, transport: TuneTransport = TuneTransport(),
                 allowsCompanionAudio: Bool = true,
                 diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context,
                 followsSessionHeaders: Bool = false) {
        self.followsSessionHeaders = followsSessionHeaders
        self.diagnosticContext = diagnosticContext
        self.playlistURL = playlistURL
        self.httpHeaders = httpHeaders
        self.credentialOrigin = credentialOrigin ?? playlistURL
        self._partnerCoordination = partnerCoordination
        self.role = role
        self.allowsCompanionAudio = allowsCompanionAudio
        self.transport = transport
    }

    convenience init(playlistURL: URL, httpHeaders: [String: String] = [:], role: Role,
                     credentialOrigin: URL? = nil,
                     diagnosticContext: SourceNetworkDiagnostics.Context? = SourceNetworkDiagnostics.context,
                     followsSessionHeaders: Bool = false,
                     allowsCompanionAudio: Bool = true) {
        self.init(
            playlistURL: playlistURL,
            httpHeaders: httpHeaders,
            role: role,
            credentialOrigin: credentialOrigin,
            partnerCoordination: nil,
            allowsCompanionAudio: allowsCompanionAudio,
            diagnosticContext: diagnosticContext,
            followsSessionHeaders: followsSessionHeaders
        )
    }

    private var partnerCoordination: PartnerCoordination? {
        startLock.withLock { _partnerCoordination }
    }

    // MARK: - IOReader

    public func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let buffer, size > 0 else { return -1 }
        startIfNeeded(attachingConsumer: true)
        let n = fifo.read(into: buffer, maxLength: Int(size))
        return Int32(n)
    }

    public func seek(offset: Int64, whence: Int32) -> Int64 {
        -1 // forward-only, unknown length; reject including AVSEEK_SIZE
    }

    var endedAtCarriageSeam: Bool { startLock.withLock { _carriageSeamSequence != nil } }

    /// fMP4: the bytes read so far end where a segment does (`FragmentedSegmentBoundarySource`).
    public var deliveredUpToSegmentBoundary: Bool { fifo.lastReadEndedOnSegmentBoundary }

    public func close() {
        startLock.lock()
        closed = true
        let task = ingestTask
        ingestTask = nil
        task?.cancel()
        let companion = _companionAudioReader
        let coordination = _partnerCoordination
        let budgetAborts = Array(_activeBudgetAborts.values)
        _activeBudgetAborts.removeAll()
        startLock.unlock()

        for abortSignal in budgetAborts { abortSignal.abort() }
        coordination?.markClosed(role: role)
        cancelInFlightKeyFetches(markClosed: true)
        companion?.close() // companion lifetime bound to main reader; engine closes only the reader it holds
        fifo.cancel()
        wakeFormatResolveWaiters() // prevent resolveSegmentFormatHint from sleeping its full bound when never started
    }

    /// Permanently tears down the reader and invalidates its tune-scoped `URLSession` so pooled
    /// keep-alive sockets close immediately even when the reader reference remains attached to a
    /// backgrounded or failed engine load. In-session live reopens use `close()` instead so the
    /// shared `TuneTransport` stays warm across `makeFreshMainReader()`.
    func invalidateTransport() {
        close()
        transport.invalidate()
    }

    public func cancel() {
        // CAVEAT: FIFO cancel is permanent (all subsequent reads return -1), which violates the IOReader "unblock only" contract. Safe because forward-only sources never re-enter read after cancel; delegate to close() so ingestTask, active budget waits, in-flight key fetches, and any companion are aborted immediately too.
        close()
    }

    // MARK: - Ingest loop

    private func startIfNeeded(attachingConsumer: Bool) {
        startLock.lock()
        guard !closed else {
            startLock.unlock()
            return
        }
        if attachingConsumer {
            consumerAttached = true
        }
        guard !started else {
            startLock.unlock()
            return
        }
        started = true
        let coordination = _partnerCoordination
        // Strong capture: the ingest loop must keep the reader and FIFO alive until close() cancels it.
        let task = BlockingWork.detached(priority: .userInitiated) { [self] in
            await runIngest()
        }
        ingestTask = task
        startLock.unlock()
        coordination?.markStarted(role: role)
    }

    private func runIngest() async {
        defer {
            partnerCoordination?.markClosed(role: role)
            cancelInFlightKeyFetches(markClosed: false)
            wakeFormatResolveWaiters() // wake any pending format resolve regardless of exit path
        }
        do {
            let (resolvedURL, seedPlaylist) = try await resolveMediaPlaylistURL()
            partnerCoordination?.record([playlistURL, resolvedURL], for: role)
            var mediaURL = resolvedURL
            // A media playlist the host's URL led to directly (through redirects, as an IPTV panel's
            // tokenized session URL), which that URL can lead to afresh when the session expires.
            let mediaURLIsReresolvable = seedPlaylist != nil && mediaURL != playlistURL
            let joinPoint = self.joinPoint
            var tracker = HLSPlaylistTracker.joining(cushion: joinCushionSeconds, at: joinPoint)
            // AE#1090: set by a join behind the live edge, dropped when the tracker loses that position.
            var pacer: LiveBacklogPacer?
            var loggedEncryptedDirectPlay = false
            var refreshInterval: Double = 2
            var pendingPlaylist: HLSMediaPlaylist? = seedPlaylist

            while !Task.isCancelled {
                let media: HLSMediaPlaylist
                if let seeded = pendingPlaylist {
                    media = seeded // reuse playlist parsed during resolve to avoid a redundant fetch
                    pendingPlaylist = nil
                } else {
                    let (fetched, refreshedURL) = try await refreshMediaPlaylist(
                        mediaURL, canReresolve: mediaURLIsReresolvable)
                    partnerCoordination?.record([refreshedURL], for: role)
                    mediaURL = refreshedURL
                    media = fetched
                }
                startLock.withLock { // publish before any segment byte reaches the FIFO; first write wins
                    if _upstreamTargetDuration == nil {
                        _upstreamTargetDuration = media.targetDuration
                    }
                }
                if media.hasUnsupportedEncryption { throw HLSIngestError.encryptedNotSupported }
                if let invalidMap = media.invalidMap { throw invalidMap }
                if media.isEncrypted, !loggedEncryptedDirectPlay {
                    loggedEncryptedDirectPlay = true
                    EngineLog.emit(
                        "[HLSIngest] AES-128 clear-key stream: decrypting segments inline (direct play)",
                        category: .engine
                    )
                }
                // AE#447: sample at half the SERVED segment duration, not half the advertised target.
                // A padded advert (`segment + 1`, which the RFC allows and packagers habitually serve)
                // makes the poll coarser than the source's real cadence, and arrivals then quantize
                // upward: a 2.000 s source polled every 1.5 s shows 3 s inter-arrival gaps, and that is
                // what the served TARGETDURATION gets sealed from. Never above the advert, which stays
                // the upper bound a conforming origin promises.
                let servedSegment = media.segments.last?.duration ?? media.targetDuration
                refreshInterval = min(6, max(1, min(servedSegment, media.targetDuration) / 2))

                // A batch a companion stepped over whole (AE#1221) delivered nothing, so the next one
                // is the join: its first segment is where the stream really starts.
                let isJoin = !sniffedFirstSegment
                let fresh = tracker.newSegments(in: media)
                if HLSPlaylistTracker.stallIsTerminal(
                    stallCount: tracker.stallCount, limit: transport.deadlines.stalledRefreshes,
                    refreshInterval: refreshInterval, segmentDurations: media.segments.map(\.duration),
                    targetDuration: media.targetDuration, growthSeconds: tracker.listedAtATime
                ) { throw HLSIngestError.ingestStalled }
                if pacer != nil, !fresh.isEmpty, tracker.lastBatchRejoinedAtEdge {
                    pacer = nil
                    EngineLog.emit(
                        "[HLSIngest] AE#1090: the playlist dropped the segments behind the delayed position; "
                        + "rejoined at the live edge, backlog pacing off",
                        category: .engine
                    )
                }
                // AE#1090: the burst a join behind the edge delivers at once; the rest of the batch is paced.
                var joinBurst: Int?
                if isJoin, !fresh.isEmpty, joinPoint != .liveEdge {
                    let coverage = tracker.joinCoverageSeconds(in: media)
                    let burst = HLSPlaylistTracker.behindEdgeJoinBurstDepth(
                        durations: fresh.map(\.duration), coverage: coverage, limit: tracker.edgeOffset)
                    let lead = fresh.prefix(burst).reduce(0.0) { $0 + $1.duration }
                    pacer = LiveBacklogPacer(anchor: Self.monotonicNow(), leadSeconds: lead)
                    joinBurst = burst
                }
                // AE#1090: a paced batch arrives as it is released (in the delivery callback below), so
                // the cadence the engine shapes its playlist around is the release cadence, not one
                // batch per refresh. Its join burst is the one arrival that happens here.
                let arrivedNow = joinBurst.map { Array(fresh.prefix($0)) } ?? (pacer == nil ? fresh : [])
                if !arrivedNow.isEmpty {
                    // Real arrival of new content: the interval since the previous arrival is the observed
                    // cadence the engine shapes the local playlist around (AetherEngine#167). The longest
                    // segment served rides along, because it bounds that cadence from below before any
                    // interval has closed, which is when the served TARGETDURATION is sealed (AE#447).
                    let now = Self.monotonicNow()
                    let longest = arrivedNow.reduce(0.0) { max($0, $1.duration) }
                    startLock.withLock {
                        _cadenceMeter.recordArrival(at: now)
                        if longest > 0 {
                            _upstreamSegmentDurationSeconds = max(_upstreamSegmentDurationSeconds ?? 0, longest)
                        }
                    }
                }
                if isJoin, !fresh.isEmpty {
                    // AE#359: the wall time the engine's timeline begins at. Sibling renditions carry the
                    // same PDT for the same content, which is what makes their cues placeable.
                    if let joinDate = fresh.first?.programDateTime {
                        startLock.withLock { _joinWallClock = joinDate }
                    }
                    let backlog = fresh.reduce(0.0) { $0 + $1.duration }
                    if let joinBurst, let pacer {
                        // AE#684 reads the join as what is delivered before the first serve, which here
                        // is the burst, not the listing.
                        startLock.withLock { _joinBacklogSeconds = pacer.leadSeconds }
                        EngineLog.emit(
                            "[HLSIngest] AE#1090: joined at the \(joinPoint == .playlistStart ? "playlist start" : "resume point"): "
                            + "\(fresh.count) segment(s), ~\(String(format: "%.0f", backlog))s behind the live edge; "
                            + "first \(joinBurst) (~\(String(format: "%.0f", pacer.leadSeconds))s) at once, the rest at 1x"
                            + " pdt=\(fresh.first?.programDateTime.map { "\($0)" } ?? "nil")",
                            category: .engine
                        )
                    } else {
                        startLock.withLock { _joinBacklogSeconds = backlog }
                        EngineLog.emit(
                            "[HLSIngest] joined \(fresh.count) segment(s), ~\(String(format: "%.0f", backlog))s behind the live edge"
                            + " pdt=\(fresh.first?.programDateTime.map { "\($0)" } ?? "nil")",
                            category: .engine
                        )
                    }
                }

                if !fresh.isEmpty {
                    var dueTimes: [Double]?
                    if var schedule = pacer {
                        dueTimes = fresh.map { schedule.dueTime(forNextSegmentOfDuration: $0.duration) }
                        pacer = schedule
                    }
                    let firstSequence = tracker.lastBatchFirstSequence
                    let pacedArrivalsFrom = joinBurst ?? 0
                    let durations = fresh.map(\.duration)
                    let outcome = try await ingestSegmentBatch(fresh, mediaURL: mediaURL, dueTimes: dueTimes,
                                                       onDelivered: { [self] index in
                        let now = Self.monotonicNow()
                        startLock.withLock {
                            _hasDeliveredSegment = true
                            if let firstSequence { _nextUndeliveredSequence = firstSequence + index + 1 }
                            if dueTimes != nil, index >= pacedArrivalsFrom {
                                _cadenceMeter.recordArrival(at: now)
                                if durations[index] > 0 {
                                    _upstreamSegmentDurationSeconds = max(_upstreamSegmentDurationSeconds ?? 0,
                                                                          durations[index])
                                }
                            }
                            // The first serve waits on the join being committed, which for a paced join
                            // is its burst.
                            if isJoin, let joinBurst, index + 1 == joinBurst { _joinBatchCommitted = true }
                        }
                    })
                    switch outcome {
                    case .committed: break
                    case .closed: return // FIFO closed underneath us
                    case .carriageSeam(let index):
                        let seam = firstSequence.map { $0 + index }
                        startLock.withLock { _carriageSeamSequence = seam }
                        EngineLog.emit(
                            "[HLSIngest] init section changed at segment \(fresh[index].uri) "
                            + "(sequence \(seam.map(String.init) ?? "unknown")); ending this stream there so a fresh "
                            + "demuxer opens on the new init" + (role == .companionAudio ? " (demuxed audio rendition)" : ""),
                            category: .engine
                        )
                        fifo.finish()
                        return
                    }
                    if isJoin { startLock.withLock { _joinBatchCommitted = true } }
                }

                if media.hasEndList {
                    fifo.finish()
                    return
                }
                if fresh.isEmpty {
                    try await Task.sleep(nanoseconds: UInt64(refreshInterval * 1_000_000_000))
                }
            }
        } catch is CancellationError {
            // teardown
        } catch let error as HLSIngestError {
            startLock.withLock { _terminalFailure = error }
            EngineLog.emit("[HLSIngest] terminal: \(error)", category: .engine)
            closeCompanionOnTerminalFailure()
            fifo.cancel()
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled {
                return // teardown rides through as cancellation, not a terminal error
            }
            startLock.withLock { _terminalFailure = error }
            EngineLog.emit("[HLSIngest] terminal (transport): \(error.localizedDescription)", category: .engine)
            closeCompanionOnTerminalFailure()
            fifo.cancel()
        }
    }

    private func closeCompanionOnTerminalFailure() {
        startLock.withLock { _companionAudioReader }?.close()
    }

    /// #177: bounded prefetch pipeline over one batch of fresh segments. Up to
    /// `maxConcurrentSegmentFetches` fetches (and decrypts) run concurrently; results are committed
    /// to the FIFO strictly in playlist order, so every downstream ordering contract (first-segment
    /// classification before any FIFO byte, discontinuity logging, demuxer pacing via the blocking
    /// FIFO write) is unchanged. In-flight bytes are held in memory, decoupled from FIFO
    /// backpressure; the window is anchored at the commit point, bounding buffered segments to the
    /// window size even when the head segment is slow. Returns false when the FIFO was closed.
    ///
    /// AE#1090: `dueTimes` (monotonic seconds, one per segment) holds each fetch back until its time;
    /// nil fetches as fast as the window allows. `onDelivered` runs for every segment in playlist order
    /// once it is in the FIFO or was skipped as gone.
    static func distinctBatchOrigins(_ urls: [URL]) -> [URL] {
        var seen: Set<String> = []
        return urls.filter { url in
            guard let key = OriginRequestBudget.originKey(for: url) else { return false }
            return seen.insert(key).inserted
        }
    }

    /// How a batch ended: committed in full, the FIFO closed underneath it, or the segment at the
    /// index needs an init section other than the one the stream carries.
    enum BatchOutcome: Equatable {
        case committed
        case closed
        case carriageSeam(index: Int)
    }

    /// fMP4: the init section of a segment (`EXT-X-MAP`) is fetched alongside the batch's first
    /// segments, outside the window, and written once, in front of the first segment. A later MAP
    /// whose bytes are the same continues the stream. One whose bytes differ, or a change between
    /// MPEG-TS and fMP4, cannot: FFmpeg's `mp4` demuxer reads one `moov` per stream and skips any
    /// later one. The batch then stops in front of that segment (`carriageSeam`).
    private func ingestSegmentBatch(_ segments: [HLSMediaSegment], mediaURL: URL,
                                    dueTimes: [Double]? = nil,
                                    onDelivered: (Int) -> Void = { _ in }) async throws -> BatchOutcome {
        // Resolve request origins before choosing the window. A bad segment URI fails the batch;
        // a bad key URI still matters only if its segment is present.
        let resolved: [(segment: HLSMediaSegment, url: URL, keyURL: URL?)] = try segments.map { segment in
            guard let url = HLSPlaylistParser.resolve(uri: segment.uri, against: mediaURL) else {
                throw HLSIngestError.playlistInvalid(reason: "unresolvable segment URI")
            }
            let keyURL = segment.crypt.flatMap { HLSPlaylistParser.resolve(uri: $0.keyURI, against: mediaURL) }
            return (segment, url, keyURL)
        }
        let origins = Self.distinctBatchOrigins(
            [credentialOrigin, budgetOriginURL, mediaURL] + resolved.map(\.url) + resolved.compactMap(\.keyURL)
        )
        partnerCoordination?.record(origins, for: role)
        let budget = OriginRequestBudget.shared
        func concurrency(for url: URL) -> Int {
            guard let limit = budget.limit(for: url) else { return Self.maxConcurrentSegmentFetches }
            return Self.segmentFetchConcurrency(
                budgetLimit: limit, sharesOriginWithPartner: hasActiveSharedOriginPartner(for: url), role: role
            )
        }
        // Recompute dynamically so mid-batch origin discovery or closure on the partner reader
        // updates slot partitioning on the very next spawn.
        func currentWindow() -> Int {
            // A task can make one request at a time to any capped origin, including an off-playlist
            // key host. Bound the whole window by the tightest cap so even distinct cold keys fit.
            var window = Self.maxConcurrentSegmentFetches
            for origin in origins {
                window = min(window, concurrency(for: origin))
                if window == 1 { break }
            }
            return window
        }
        // The init sections this batch needs whose bytes are not in hand, in playlist order. Only the
        // one the stream carries is; a batch can leave it and come back to it (X, Y with X's bytes, X).
        var pendingInits: [HLSInitSection] = []
        for item in resolved {
            guard let section = item.segment.initSection, section != streamInitSection?.section,
                  !pendingInits.contains(section) else { continue }
            pendingInits.append(section)
        }
        let carried = streamInitSection
        let canStreamJoinSegment0 = !sniffedFirstSegment
            && role == .mainVideo
            && resolved.first.map {
                $0.segment.crypt == nil && $0.segment.initSection == nil && $0.segment.byteRange == nil
            } == true
        return try await withThrowingTaskGroup(of: BatchFetchItem.self) { group -> BatchOutcome in
            var nextToSpawn = 0
            var nextToCommit = 0
            var ready: [Int: (bytes: Data, streamedToFIFO: Bool)] = [:]
            // Init sections land under negative keys, -1 - their index in `pendingInits`.
            var initBytes: [HLSInitSection: Data] = [:]
            if let carried { initBytes[carried.section] = carried.bytes }

            func isDue(_ index: Int) -> Bool {
                guard let dueTimes else { return true }
                return dueTimes[index] <= Self.monotonicNow()
            }
            func spawnDue() {
                while nextToSpawn < resolved.count,
                      nextToSpawn < nextToCommit + currentWindow(),
                      isDue(nextToSpawn) {
                    if nextToSpawn == 0, canStreamJoinSegment0 {
                        spawnProgressiveJoinFetch(into: &group, index: 0, item: resolved[0])
                    } else {
                        spawnFetch(
                            into: &group,
                            index: nextToSpawn,
                            item: resolved[nextToSpawn]
                        )
                    }
                    nextToSpawn += 1
                }
            }

            // An init that fails lands as empty bytes (a fetched init is never empty). Only the init the
            // stream starts with fails the ingest. A later one ends the stream at its segment like a
            // changed init, so a packager that lists the playlist before the ad's init reached the CDN
            // costs a reopen, not the session.
            let initFailures = OSAllocatedUnfairLock<[HLSInitSection: Error]>(initialState: [:])
            for (offset, section) in pendingInits.enumerated() {
                group.addTask {
                    do {
                        return BatchFetchItem(
                            index: -1 - offset,
                            bytes: try await self.fetchInitSection(section, mediaURL: mediaURL),
                            streamedToFIFO: false,
                            closedFIFO: false
                        )
                    } catch {
                        if Task.isCancelled || error is CancellationError { throw error }
                        initFailures.withLock { $0[section] = error }
                        return BatchFetchItem(index: -1 - offset, bytes: Data(), streamedToFIFO: false, closedFIFO: false)
                    }
                }
            }
            spawnDue()
            while nextToCommit < resolved.count {
                if nextToSpawn == nextToCommit, let dueTimes {
                    // Nothing in flight and the next segment is not due: sleep until it is.
                    let wait = dueTimes[nextToSpawn] - Self.monotonicNow()
                    if wait > 0 { try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
                    spawnDue()
                    continue
                }
                guard let item = try await group.next() else { break }
                if item.closedFIFO {
                    group.cancelAll()
                    return .closed
                }
                if item.index < 0 {
                    initBytes[pendingInits[-1 - item.index]] = item.bytes
                } else {
                    ready[item.index] = (item.bytes, item.streamedToFIFO)
                }
                while let entry = ready[nextToCommit] {
                    let head = entry.bytes
                    let segment = resolved[nextToCommit].segment
                    if !entry.streamedToFIFO, !head.isEmpty, let section = segment.initSection, initBytes[section] == nil {
                        break // its init section is still in flight
                    }
                    ready[nextToCommit] = nil
                    nextToCommit += 1
                    if segment.discontinuityBefore {
                        if !segment.isRejoin { startLock.withLock { _announcedClockRestarts += 1 } }
                        // Phase 1 decision (design spec): the seam is logged, the actual
                        // timestamp handling rides on the producer's PTS-leap rebase
                        // heuristic downstream; a deterministic force-cut hint is a P2 item.
                        EngineLog.emit("[HLSIngest] discontinuity seam before segment \(segment.uri)", category: .engine)
                    }
                    if entry.streamedToFIFO {
                        // Bytes were already streamed in order into `fifo` after format publication.
                        sniffedFirstSegment = true
                        onDelivered(nextToCommit - 1)
                        continue
                    }
                    if head.isEmpty { // 404: slid out of the provider window
                        onDelivered(nextToCommit - 1)
                        continue
                    }
                    let initToWrite: Data?
                    if !sniffedFirstSegment, role == .companionAudio, segment.initSection == nil,
                       skippedSilentLeadingSegments < Self.maxSilentLeadingSegments,
                       TransportStreamAudioPresence.classify(head) == .noAudio {
                        // AE#1221: the side demuxer would open on this segment alone and find no audio.
                        skippedSilentLeadingSegments += 1
                        EngineLog.emit("[HLSIngest] demuxed audio rendition: leading segment \(segment.uri) "
                                       + "declares no audio stream (a bumper?); skipping it "
                                       + "(\(skippedSilentLeadingSegments)/\(Self.maxSilentLeadingSegments))",
                                       category: .engine)
                        onDelivered(nextToCommit - 1)
                        continue
                    }
                    if !sniffedFirstSegment {
                        sniffedFirstSegment = true
                        let section = segment.initSection
                        let sectionBytes = section.flatMap { initBytes[$0] }
                        if let section, let failure = initFailures.withLock({ $0[section] }) { throw failure }
                        try classifyFirstSegment(head, initSection: sectionBytes)
                        if let section, let sectionBytes {
                            streamInitSection = (section, sectionBytes)
                            initToWrite = sectionBytes
                        } else {
                            initToWrite = nil
                        }
                    } else if segment.initSection != streamInitSection?.section {
                        guard let section = segment.initSection, let current = streamInitSection,
                              initBytes[section] == current.bytes else {
                            if let section = segment.initSection, let failure = initFailures.withLock({ $0[section] }) {
                                EngineLog.emit("[HLSIngest] init section \(section.uri) failed (\(failure)); "
                                               + "ending the stream at its segment for a fresh reader to retry",
                                               category: .engine)
                            }
                            group.cancelAll()
                            return .carriageSeam(index: nextToCommit - 1)
                        }
                        // The same init under another URI or range (a packager that versions the URI
                        // per discontinuity): the stream already carries it.
                        streamInitSection = (section, current.bytes)
                        initToWrite = nil
                    } else {
                        initToWrite = nil
                    }
                    if let initToWrite, !fifo.write(initToWrite) {
                        group.cancelAll()
                        return .closed
                    }
                    let stripsTags = startLock.withLock { _packedAudioCodec?.needsTagsStripped ?? false }
                    let payload = stripsTags ? PackedAudioID3.strippingLeadingTags(from: head) : head
                    // An fMP4 segment ends a read, so a demuxer can tell where the next one starts.
                    guard fifo.write(payload, endsSegment: streamInitSection != nil) else { // closed underneath us
                        group.cancelAll()
                        return .closed
                    }
                    onDelivered(nextToCommit - 1)
                }
                spawnDue()
            }
            // Every segment and init section was spawned, so a drained group with segments left would
            // be a bookkeeping fault; fail loudly rather than report the batch as delivered.
            guard nextToCommit == resolved.count else {
                EngineLog.emit("[HLSIngest] batch ended with \(resolved.count - nextToCommit) segment(s) not delivered",
                               category: .engine)
                throw HLSIngestError.ingestStalled
            }
            return .committed
        }
    }

    private func hasActiveSharedOriginPartner(for url: URL) -> Bool {
        if let coordination = partnerCoordination {
            let partnerURLs = coordination.partnerOriginsIfOpen(for: role)
            guard !partnerURLs.isEmpty else { return false }
            let budget = OriginRequestBudget.shared
            return partnerURLs.contains { budget.sharesBudget(between: url, and: $0) }
        }
        if role == .mainVideo,
           let companion = startLock.withLock({ _companionAudioReader }),
           companion.hasStartedIngest {
            let budget = OriginRequestBudget.shared
            return budget.sharesBudget(between: url, and: companion.budgetOriginURL)
                || budget.sharesBudget(between: url, and: companion.credentialOrigin)
        }
        return false
    }

    static func allowsSpeculativeKeyOverlap(
        credentialOriginURL: URL? = nil,
        readerOriginURL: URL,
        segmentURL: URL,
        keyURL: URL
    ) -> Bool {
        let budget = OriginRequestBudget.shared
        // Spare room for one key is not enough when every concurrent segment can have a
        // different key URI. Keep capped requests sequential within each segment task.
        if let credentialOriginURL,
           budget.limit(for: credentialOriginURL) != nil || budget.isPaced(credentialOriginURL) {
            return false
        }
        guard budget.limit(for: readerOriginURL) == nil,
              budget.limit(for: segmentURL) == nil,
              budget.limit(for: keyURL) == nil else {
            return false
        }
        return !budget.isPaced(readerOriginURL)
            && !budget.isPaced(segmentURL)
            && allowsSpeculativeOverlap(readerOriginURL: readerOriginURL, targetURL: keyURL)
    }

    private struct BatchFetchItem: Sendable {
        let index: Int
        let bytes: Data
        let streamedToFIFO: Bool
        let closedFIFO: Bool
    }

    /// Leading bytes buffered before deciding whether a clear main-video join segment can stream
    /// progressively into `ByteFIFO` while the rest of the segment downloads.
    static let progressiveTSProbeBytes = 4096

    /// Validates aligned 188-byte MPEG-TS sync bytes (`0x47`) and confirms both a PAT (PID 0x0000)
    /// and a referenced PMT (table_id 0x02) are present in the leading probe prefix.
    static func passesProgressiveTSProbe(_ bytes: Data) -> Bool {
        let stride = 188
        guard bytes.count >= stride * 3 else { return false }
        let buf = [UInt8](bytes)
        let packetCount = buf.count / stride
        var pmtPIDs: Set<Int> = []

        for packet in 0..<packetCount {
            let off = packet * stride
            guard buf[off] == 0x47 else { return false }
            let tei = (buf[off + 1] & 0x80) != 0
            let afc = (buf[off + 3] >> 4) & 0x03
            if packet < 3, tei || afc == 0 { return false }
            guard !tei, (afc & 0x01) != 0 else { continue }

            let pid = (Int(buf[off + 1] & 0x1F) << 8) | Int(buf[off + 2])
            let pusi = (buf[off + 1] & 0x40) != 0
            guard pid == 0x0000, pusi else { continue }

            var pos = off + 4
            if (afc & 0x02) != 0 {
                guard pos < off + stride else { continue }
                pos += 1 + Int(buf[pos])
            }
            guard pos < off + stride else { continue }
            pos += 1 + Int(buf[pos]) // pointer field
            let packetEnd = off + stride
            guard pos + 8 <= packetEnd, buf[pos] == 0x00 else { continue }
            let sectionLength = (Int(buf[pos + 1] & 0x0F) << 8) | Int(buf[pos + 2])
            let entriesStart = pos + 8
            let entriesEnd = min(packetEnd, pos + 3 + max(0, sectionLength - 4))
            var entry = entriesStart
            while entry + 4 <= entriesEnd {
                let programNumber = (Int(buf[entry]) << 8) | Int(buf[entry + 1])
                let pmtPID = (Int(buf[entry + 2] & 0x1F) << 8) | Int(buf[entry + 3])
                if programNumber != 0 { pmtPIDs.insert(pmtPID) }
                entry += 4
            }
        }
        guard !pmtPIDs.isEmpty else { return false }

        for packet in 0..<packetCount {
            let off = packet * stride
            let tei = (buf[off + 1] & 0x80) != 0
            let afc = (buf[off + 3] >> 4) & 0x03
            guard !tei, (afc & 0x01) != 0 else { continue }
            let pid = (Int(buf[off + 1] & 0x1F) << 8) | Int(buf[off + 2])
            let pusi = (buf[off + 1] & 0x40) != 0
            guard pmtPIDs.contains(pid), pusi else { continue }

            var pos = off + 4
            if (afc & 0x02) != 0 {
                guard pos < off + stride else { continue }
                pos += 1 + Int(buf[pos])
            }
            guard pos < off + stride else { continue }
            pos += 1 + Int(buf[pos]) // pointer field
            if pos < off + stride, buf[pos] == 0x02 {
                return true
            }
        }
        return false
    }

    /// Streams clear `.mainVideo` join segment 0 into `ByteFIFO` as chunks arrive once the first
    /// 4 KB passes TS sync + PAT/PMT validation, while sibling tasks prefetch `index >= 1` in parallel.
    private func spawnProgressiveJoinFetch(
        into group: inout ThrowingTaskGroup<BatchFetchItem, Error>,
        index: Int,
        item: (segment: HLSMediaSegment, url: URL, keyURL: URL?)
    ) {
        group.addTask {
            let result = try await self.streamFirstMainVideoSegment(item.url, duration: item.segment.duration)
            return BatchFetchItem(
                index: index,
                bytes: result.bytes,
                streamedToFIFO: result.streamedToFIFO,
                closedFIFO: result.closedFIFO
            )
        }
    }

    /// One in-flight prefetch: fetch plus (for AES-128 sources) inline decrypt. When both origins
    /// allow overlap and the key is not cached, the key fetch starts in parallel with the
    /// segment download and coalesces with sibling tasks sharing the same key URI. Classification
    /// stays on the ordered commit path (TS sync byte is only visible in plaintext).
    private func spawnFetch(
        into group: inout ThrowingTaskGroup<BatchFetchItem, Error>,
        index: Int,
        item: (segment: HLSMediaSegment, url: URL, keyURL: URL?)
    ) {
        group.addTask {
            let prefetchedKey: Task<Data, Error>?
            if let keyURL = item.keyURL,
               Self.allowsSpeculativeKeyOverlap(
                   credentialOriginURL: self.credentialOrigin,
                   readerOriginURL: self.budgetOriginURL,
                   segmentURL: item.url,
                   keyURL: keyURL
               ),
               !self.hasCachedKey(for: keyURL) {
                prefetchedKey = Task { try await self.fetchKeyInternal(keyURL, allowLeafOvercommit: false) }
            } else {
                prefetchedKey = nil
            }
            defer { prefetchedKey?.cancel() }

            let fetched = try await self.fetchSegment(item.url, duration: item.segment.duration,
                                                      byteRange: item.segment.byteRange)
            guard !fetched.isEmpty, let crypt = item.segment.crypt else {
                return BatchFetchItem(index: index, bytes: fetched, streamedToFIFO: false, closedFIFO: false)
            }
            guard let keyURL = item.keyURL else {
                throw HLSIngestError.segmentDecryptFailed(reason: "unresolvable key URI")
            }
            let key = try await self.fetchKeyForSegment(keyURL, initialAttempt: prefetchedKey.map { task in
                {
                    try await withTaskCancellationHandler {
                        try await task.value
                    } onCancel: {
                        task.cancel()
                    }
                }
            })
            return BatchFetchItem(
                index: index,
                bytes: try self.decryptSegment(fetched, key: key, crypt: crypt),
                streamedToFIFO: false,
                closedFIFO: false
            )
        }
    }

    /// An `EXT-X-MAP` init section: fetched with the segments' headers and budget, its sub-range cut
    /// like a segment's, decrypted when a key covers it. Unlike a segment it cannot be skipped, so a
    /// 404 is terminal. An init section that arrives as ISO BMFF is used as it is, even under a key: a
    /// packager that writes the key before the map does not always encrypt the init. One that does
    /// not, and has no IV to decrypt it with, fails rather than reach the demuxer as ciphertext.
    private func fetchInitSection(_ section: HLSInitSection, mediaURL: URL) async throws -> Data {
        guard let url = HLSPlaylistParser.resolve(uri: section.uri, against: mediaURL) else {
            throw HLSIngestError.playlistInvalid(reason: "unresolvable segment URI")
        }
        let fetched = try await fetchSegment(url, duration: 0, byteRange: section.byteRange)
        guard !fetched.isEmpty else { throw HLSIngestError.playlistUnreachable(status: 404) }
        if LiveSegmentFormat.isFragmentedMP4(fetched) { return fetched }
        if let crypt = section.crypt {
            guard crypt.iv.count == kCCBlockSizeAES128 else {
                EngineLog.emit("[HLSIngest] EXT-X-MAP init section is encrypted and its key has no IV; failing fast for host fallback",
                               category: .engine)
                throw HLSIngestError.encryptedNotSupported
            }
            guard let keyURL = HLSPlaylistParser.resolve(uri: crypt.keyURI, against: mediaURL) else {
                throw HLSIngestError.segmentDecryptFailed(reason: "unresolvable key URI")
            }
            let key = try await fetchKeyForSegment(keyURL)
            let clear = try decryptSegment(fetched, key: key, crypt: crypt)
            if LiveSegmentFormat.isFragmentedMP4(clear) { return clear }
        }
        EngineLog.emit("[HLSIngest] EXT-X-MAP init section is not fMP4 (\(fetched.count) B); failing fast for host fallback",
                       category: .engine)
        throw HLSIngestError.unsupportedSegmentFormat
    }

    /// Classify the first segment and publish format + PRIV timestamp before any byte is written to the FIFO (ordering contract). Companion packed audio without a parsable PRIV timestamp goes terminal: no way to align side audio without risking silent A/V desync. A segment under an init section is fMP4 for both roles, read by the `mp4` demuxer.
    private func classifyFirstSegment(_ bytes: Data, initSection: Data?) throws {
        if initSection != nil {
            guard LiveSegmentFormat.isFragmentedMP4(bytes) else {
                EngineLog.emit("[HLSIngest] EXT-X-MAP playlist whose first segment is not fMP4; failing fast for host fallback",
                               category: .engine)
                throw HLSIngestError.unsupportedSegmentFormat
            }
            EngineLog.emit("[HLSIngest] fMP4 segments (EXT-X-MAP): init section + fragments to the mp4 demuxer",
                           category: .engine)
            publishSegmentFormat(hint: "mp4", packedOffset90k: nil)
            return
        }
        let format = LiveSegmentFormat.classify(bytes)
        switch role {
        case .mainVideo:
            guard format == .mpegts else {
                throw HLSIngestError.unsupportedSegmentFormat
            }
            publishSegmentFormat(hint: "mpegts", packedOffset90k: nil)
        case .companionAudio:
            switch format {
            case .mpegts:
                publishSegmentFormat(hint: "mpegts", packedOffset90k: nil)
            case .id3PackedAudio:
                guard let offset = PackedAudioID3.transportStreamTimestamp90k(in: bytes) else {
                    EngineLog.emit(
                        "[HLSIngest] packed-audio companion: first segment has no parsable "
                        + "\"\(PackedAudioID3.appleTimestampOwner)\" PRIV timestamp; cannot "
                        + "align to the program clock, failing fast for host fallback",
                        category: .engine
                    )
                    throw HLSIngestError.demuxedAudioNotSupported
                }
                let codec = PackedAudioCodec.detect(in: bytes)
                EngineLog.emit(
                    "[HLSIngest] packed-audio companion: \(codec.rawValue) with ID3 PRIV timestamp "
                    + "\(offset) (90 kHz, \(String(format: "%.3f", Double(offset) / 90000.0))s)",
                    category: .engine
                )
                startLock.withLock { _packedAudioCodec = codec }
                publishSegmentFormat(hint: codec.rawValue, packedOffset90k: offset)
            case .adtsAAC:
                EngineLog.emit(
                    "[HLSIngest] packed-audio companion: raw ADTS first segment without the "
                    + "spec-required leading ID3 tag, no program-clock timestamp to align on; "
                    + "failing fast for host fallback",
                    category: .engine
                )
                throw HLSIngestError.demuxedAudioNotSupported
            case nil:
                throw HLSIngestError.unsupportedSegmentFormat
            }
        }
    }

    private func publishSegmentFormat(hint: String, packedOffset90k: Int64?) {
        startLock.withLock {
            _segmentFormatHint = hint
            _packedAudioTimestampOffset90k = packedOffset90k
        }
        wakeFormatResolveWaiters()
    }

    private func wakeFormatResolveWaiters() {
        formatCondition.lock()
        formatResolved = true
        formatCondition.broadcast()
        formatCondition.unlock()
    }

    /// Resolves the variant URL. Returns the parsed media playlist when the input is already a direct media playlist (avoids a redundant fetch); nil for the master-playlist case.
    private func resolveMediaPlaylistURL() async throws -> (URL, HLSMediaPlaylist?) {
        let (playlist, finalURL) = try await fetchInitialPlaylist(playlistURL)
        switch playlist {
        case .media(let media):
            return (finalURL, media) // direct media playlist: reuse parsed result
        case .master(let master):
            // An audio rendition URI must name a media playlist. Only the main reader
            // may resolve a master and install a companion.
            guard role == .mainVideo else { throw HLSIngestError.demuxedAudioNotSupported }
            guard let best = master.variants.max(by: { $0.bandwidth < $1.bandwidth }),
                  let url = HLSPlaylistParser.resolve(uri: best.uri, against: finalURL) else {
                throw HLSIngestError.playlistInvalid(reason: "no usable variant")
            }
            // Demuxed-audio variant: companion reader ingests the rendition playlist for the side demuxer (ARD-style channels). Installed before this function returns so the ordering guarantee holds.
            if allowsCompanionAudio, let group = best.audioGroupID, master.demuxedAudioGroupIDs.contains(group) {
                let groupRenditions = master.audioRenditions.filter { $0.groupID == group }
                // DEFAULT=YES is the provider's pick; first entry is the fallback (groups with URI entries are non-empty by construction).
                guard let rendition = groupRenditions.first(where: { $0.isDefault })
                        ?? groupRenditions.first,
                      let audioURL = HLSPlaylistParser.resolve(uri: rendition.uri, against: finalURL) else {
                    EngineLog.emit(
                        "[HLSIngest] variant audio is a separate rendition (group \"\(group)\") "
                        + "but its URI is unresolvable; failing fast for host fallback",
                        category: .engine
                    )
                    throw HLSIngestError.demuxedAudioNotSupported
                }
                EngineLog.emit(
                    "[HLSIngest] demuxed audio rendition (group \"\(group)\", default=\(rendition.isDefault)): "
                    + "starting companion reader on \(audioURL.lastPathComponent)",
                    category: .engine
                )
                let coordination = PartnerCoordination()
                coordination.markStarted(role: .mainVideo)
                coordination.record([credentialOrigin, playlistURL, finalURL, url], for: .mainVideo)
                coordination.record([credentialOrigin, audioURL], for: .companionAudio)
                let alreadyClosed = startLock.withLock { () -> Bool in
                    if closed { return true }
                    _partnerCoordination = coordination
                    return false
                }
                if alreadyClosed {
                    coordination.markClosed(role: .mainVideo)
                }
                let companion = HLSLiveIngestReader(
                    playlistURL: audioURL, httpHeaders: currentHeaders, role: .companionAudio,
                    credentialOrigin: credentialOrigin, partnerCoordination: coordination, transport: transport,
                    diagnosticContext: diagnosticContext,
                    followsSessionHeaders: followsSessionHeaders)
                if let store = startLock.withLock({ _headerStore }) { companion.adoptSessionHeaderStore(store) }
                companion.budgetSlotWaitSecondsForTesting = budgetSlotWaitSecondsForTesting
                installCompanion(companion, mainOrigins: [credentialOrigin, playlistURL, finalURL, url])
            }
            // AE#359: the variant's SUBTITLES group, resolved to absolute playlist URLs and published as
            // metadata. Nothing is fetched here; the host decides whether a subtitle track is ever wanted.
            if let group = best.subtitleGroupID {
                let resolved = master.subtitleRenditions
                    .filter { $0.groupID == group }
                    .compactMap { rendition -> LiveSubtitleRenditionInfo? in
                        guard let url = HLSPlaylistParser.resolve(uri: rendition.uri, against: finalURL) else {
                            return nil
                        }
                        return LiveSubtitleRenditionInfo(name: rendition.name, language: rendition.language,
                                                         isDefault: rendition.isDefault,
                                                         isForced: rendition.isForced, playlistURL: url)
                    }
                startLock.withLock { _subtitleRenditions = resolved }
                // Logged including the empty case: a group that resolves to nothing is a routing answer,
                // and a silent diagnostic there is indistinguishable from a resolver that never ran.
                EngineLog.emit(
                    "[HLSIngest] subtitle renditions in group \"\(group)\": \(resolved.count)"
                    + (resolved.isEmpty ? "" : " (" + resolved.map { $0.language ?? "und" }.joined(separator: ", ") + ")"),
                    category: .engine
                )
            }
            EngineLog.emit("[HLSIngest] master playlist: picked variant bandwidth=\(best.bandwidth)", category: .engine)
            return (url, nil)
        }
    }

    /// How long a live refresh is retried while the origin refuses it (`refusalStatuses`: 429, 503,
    /// 509). It outlasts what a session holds ahead of the playhead, so a refusal that
    /// ends while the picture is still playing from it is never seen: the host's own stall handling
    /// steps in once that runs dry. A connection-limited IPTV panel answers 509 for as long as another
    /// device on the account holds its last slot, which is seconds to tens of seconds when that device
    /// changes channels, and then serves again at once. The 7.36.0 ladder (1, 2, 4 s within 12 s) went
    /// terminal well inside such a window, and on the software path that ended the session.
    static let refreshRetryBudget: TimeInterval = 60

    /// How long a refresh or segment is retried when the origin cannot be reached or answers with any
    /// other 5xx. That is not a refusal that lifts by itself: a dead channel would otherwise sit
    /// behind a spinner for a minute before the host's reopen or fallback gets a turn. FIFO and
    /// producer buffer give 10 to 20 s of slack, so 12 s still bridges a single CDN timeout. A lost
    /// link after the first delivered segment gets `midStreamNetworkLossRetryBudget` instead.
    static let unreachableRetryBudget: TimeInterval = 12

    /// The retry budget for a failure with this HTTP status, nil for a transport error. A retry loop
    /// keeps the longest budget it has seen, so one transport blip inside a refusal does not end it.
    /// The retry loops ask `retryBudget(forStatus:error:afterDelivery:)`, which lifts a link outage
    /// mid-stream to `midStreamNetworkLossRetryBudget`.
    static func retryBudget(forStatus status: Int?) -> TimeInterval {
        guard let status, refusalStatuses.contains(status) else { return unreachableRetryBudget }
        return refreshRetryBudget
    }

    /// How long a request is retried on a link-outage transport error (`isLinkOutageError`) after
    /// this reader has delivered a segment. Mid-stream, that is usually the viewer's own network:
    /// a satellite link handing over between beams (airplane Wi-Fi) goes silent for 10 to 15 s and
    /// then carries on. `unreachableRetryBudget` ran out just before such a gap ended and ended a
    /// channel that was about to resume. A tune, a 5xx, and origin-side transport failures such as
    /// `cannotConnectToHost` or TLS errors keep the short 12 s budget so a dead channel still fails
    /// over fast.
    static let midStreamNetworkLossRetryBudget: TimeInterval = 28

    /// Transport errors produced by a lost or stalled client link rather than a dead origin.
    static func isLinkOutageError(_ error: Error) -> Bool {
        guard let code = (error as? URLError)?.code else { return false }
        switch code {
        case .timedOut, .networkConnectionLost, .notConnectedToInternet,
             .cannotFindHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
            return true
        default:
            return false
        }
    }

    /// `retryBudget(forStatus:)`, with a link-outage transport error after the first delivered
    /// segment given `midStreamNetworkLossRetryBudget`.
    static func retryBudget(forStatus status: Int?, error: Error? = nil, afterDelivery: Bool) -> TimeInterval {
        if status == nil, afterDelivery, let error, isLinkOutageError(error) {
            return midStreamNetworkLossRetryBudget
        }
        return retryBudget(forStatus: status)
    }

    private var hasDeliveredSegment: Bool {
        startLock.withLock { _hasDeliveredSegment }
    }

    /// The steady wait between those retries. One small request a second, never growing: a refusal of
    /// this kind lifts the moment the other device lets its slot go, and a growing backoff only adds
    /// to the wait after that. An origin's own Retry-After stretches it, up to `maximumRetryWait`.
    static let refusedRefreshRetryInterval: TimeInterval = 1
    static let maximumRetryWait: TimeInterval = 5

    /// Failed refreshes that are each logged; past these, one line every `retryLogStride`.
    private static let loggedRetries = 3
    private static let retryLogStride = 10

    /// Refusals of a session URL after which it is asked for again through the URL the host loaded.
    /// An IPTV panel that let another device's connection take the account's last slot keeps refusing
    /// the session it evicted, for as long as that lasts, while a fresh session from the loaded URL is
    /// admitted at once. Two lets a refusal that lifts by itself within a second or two keep the
    /// session it has.
    static let sessionURLRefusalsBeforeReresolve = 2

    private struct BudgetAdmissionTimeoutError: Error {
        let hasExplicitHostLimit: Bool
    }

    private struct KeyHTTPFailure: Error {
        let error: HLSIngestError
        let retryAfter: TimeInterval?
    }

    private static func admissionRetryDelay(attempt: Int, slotWaitOverride: TimeInterval?) -> TimeInterval {
        if let slotWaitOverride {
            return min(0.25, max(0.02, slotWaitOverride * 0.5))
        }
        return attempt <= 2 ? 0.25 * Double(attempt) : refusedRefreshRetryInterval
    }

    /// One request's admission retries. It keeps its place in the budget queue across attempts
    /// (`position`), so a request whose wait timed out is not sent to the back of the line again on
    /// every retry. A learned cap is gone over after the first timed-out wait, as before the retry
    /// loop existed; only an explicit `maxConcurrentSourceRequests` ceiling waits out the contention
    /// budget and then ends the request.
    private struct AdmissionRetry {
        enum Next { case now, after(TimeInterval), giveUp }

        private(set) var position = OriginRequestBudget.QueuePosition()
        private(set) var allowLeafOvercommit = false
        private var startedAt: Date?
        private var attempts = 0
        private let retryBudget: TimeInterval

        init(retryBudget: TimeInterval) { self.retryBudget = retryBudget }

        mutating func next(after admission: BudgetAdmissionTimeoutError, slotWaitOverride: TimeInterval?) -> Next {
            if !admission.hasExplicitHostLimit, !allowLeafOvercommit {
                allowLeafOvercommit = true
                return .now
            }
            let start = startedAt ?? Date()
            startedAt = start
            attempts += 1
            let delay = HLSLiveIngestReader.admissionRetryDelay(attempt: attempts, slotWaitOverride: slotWaitOverride)
            guard Date().addingTimeInterval(delay) < start.addingTimeInterval(retryBudget)
            else { return .giveUp }
            return .after(delay)
        }

        /// After an admitted attempt: the next wait is a new request and queues as one.
        mutating func reset() {
            position = OriginRequestBudget.QueuePosition()
            startedAt = nil
            attempts = 0
            allowLeafOvercommit = false
        }
    }

    /// Initial playlist fetch at startup: retries local `OriginRequestBudget` slot contention within
    /// `refreshRetryBudget` so a previous session unwinding or a single-slot companion overlap does not
    /// kill the new tune on its first admission wait, while keeping HTTP/parse failures fail-fast.
    private func fetchInitialPlaylist(_ url: URL) async throws -> (HLSPlaylist, URL) {
        var contention = AdmissionRetry(retryBudget: transport.deadlines.admissionRetry)
        while true {
            try Task.checkCancellation()
            do {
                return try await fetchPlaylist(
                    url, allowLeafOvercommit: contention.allowLeafOvercommit, position: contention.position)
            } catch let admission as BudgetAdmissionTimeoutError {
                switch contention.next(after: admission, slotWaitOverride: budgetSlotWaitSecondsForTesting) {
                case .now: continue
                case .after(let delay): try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                case .giveUp: throw URLError(.timedOut)
                }
            }
        }
    }

    /// The live refresh, retried steadily while the origin refuses it or cannot be reached. When the
    /// URL the host loaded led to this media playlist through redirects (`canReresolve`: an IPTV
    /// panel's tokenized session URL), a playlist that answers as gone (a 4xx other than 429 and 408:
    /// the session expired or was revoked) is asked for again through the loaded URL at once, and one
    /// refused `sessionURLRefusalsBeforeReresolve` times in a row after that, for a fresh session URL;
    /// the loaded URL is then asked at the same steady pace. The playlist tracker follows
    /// MEDIA-SEQUENCE, so the segments it hands out continue where they left off. Parse errors throw at
    /// once. Returns the playlist and the URL it was read from, which later refreshes use.
    private func refreshMediaPlaylist(_ mediaURL: URL, canReresolve: Bool) async throws -> (HLSMediaPlaylist, URL) {
        var networkStartedAt: Date?
        var contention = AdmissionRetry(retryBudget: transport.deadlines.admissionRetry)
        var budget = Self.unreachableRetryBudget
        var url = mediaURL
        var failures = 0
        while true {
            try Task.checkCancellation()
            startLock.withLock { _playlistRetryAfter = nil }
            do {
                let (playlist, finalURL) = try await fetchPlaylist(
                    url, allowLeafOvercommit: contention.allowLeafOvercommit, position: contention.position)
                guard case .media(let media) = playlist else {
                    throw HLSIngestError.playlistInvalid(reason: "expected media playlist on refresh")
                }
                if failures > 0 || url != mediaURL {
                    let elapsed = networkStartedAt.map { Date().timeIntervalSince($0) } ?? 0
                    EngineLog.emit(
                        "[HLSIngest] playlist refresh recovered after \(failures) failed attempt(s) in "
                        + "\(String(format: "%.1f", elapsed))s"
                        + (url != mediaURL ? " through the loaded URL" : ""),
                        category: .engine
                    )
                }
                return (media, finalURL)
            } catch let admission as BudgetAdmissionTimeoutError {
                switch contention.next(after: admission, slotWaitOverride: budgetSlotWaitSecondsForTesting) {
                case .now: continue
                case .after(let delay): try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                case .giveUp: throw URLError(.timedOut)
                }
            } catch let error as HLSIngestError {
                contention.reset()
                guard case .playlistUnreachable(let status) = error else { throw error }
                if Self.isGoneStatus(status) {
                    guard canReresolve, url == mediaURL else { throw error }
                    EngineLog.emit(
                        "[HLSIngest] media playlist answered \(status); asking the loaded URL for a fresh one",
                        category: .engine
                    )
                    url = playlistURL
                    continue
                }
                let netStart = networkStartedAt ?? Date()
                networkStartedAt = netStart
                failures += 1
                budget = max(budget, Self.retryBudget(forStatus: status))
                startLock.withLock { _refreshRetryBudgetInForce = budget }
                try await waitBeforeRetrying(error, failures: failures, deadline: netStart.addingTimeInterval(budget))
                url = Self.nextRefreshURL(after: failures, current: url, sessionURL: mediaURL,
                                          loadedURL: playlistURL, canReresolve: canReresolve)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if (error as? URLError)?.code == .cancelled { throw error }
                let netStart = networkStartedAt ?? Date()
                networkStartedAt = netStart
                failures += 1
                budget = max(budget, Self.retryBudget(forStatus: nil, error: error, afterDelivery: hasDeliveredSegment))
                startLock.withLock { _refreshRetryBudgetInForce = budget }
                try await waitBeforeRetrying(error, failures: failures, deadline: netStart.addingTimeInterval(budget))
                url = Self.nextRefreshURL(after: failures, current: url, sessionURL: mediaURL,
                                          loadedURL: playlistURL, canReresolve: canReresolve)
            }
        }
    }

    /// Where the next refresh goes after `failures` in a row: the loaded URL, for a fresh session,
    /// once the session URL has been refused `sessionURLRefusalsBeforeReresolve` times; otherwise
    /// where the last one went.
    static func nextRefreshURL(after failures: Int, current: URL, sessionURL: URL, loadedURL: URL,
                               canReresolve: Bool) -> URL {
        guard canReresolve, current == sessionURL, failures >= sessionURLRefusalsBeforeReresolve else {
            return current
        }
        EngineLog.emit(
            "[HLSIngest] session URL refused \(failures) times; asking the loaded URL for a fresh one",
            category: .engine
        )
        return loadedURL
    }

    /// A status that says the playlist will not be served at this URL again, rather than not now:
    /// any 4xx but 429 (Too Many Requests) and 408 (Request Timeout).
    static func isGoneStatus(_ status: Int) -> Bool {
        (400..<500).contains(status) && status != 429 && status != 408
    }

    /// The wait before the next retry, or the error once the budget would be overrun.
    static func retryWait(retryAfter: TimeInterval?) -> TimeInterval {
        min(max(retryAfter ?? refusedRefreshRetryInterval, refusedRefreshRetryInterval), maximumRetryWait)
    }

    private func waitBeforeRetrying(_ error: Error, failures: Int, deadline: Date) async throws {
        let retryAfter = startLock.withLock { _playlistRetryAfter }
        let delay = Self.retryWait(retryAfter: retryAfter)
        guard Date().addingTimeInterval(delay) < deadline else { throw error }
        if failures <= Self.loggedRetries || failures % Self.retryLogStride == 0 {
            EngineLog.emit(
                "[HLSIngest] playlist refresh failed (attempt \(failures): \(EngineLog.summary(of: error))); "
                + "retrying in \(String(format: "%.1f", delay))s",
                category: .engine
            )
        }
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
    }

    private func registerBudgetAbort(_ abortSignal: OriginRequestBudget.AbortSignal) throws -> UInt64 {
        try startLock.withLock {
            if closed { throw CancellationError() }
            _nextBudgetAbortID &+= 1
            let id = _nextBudgetAbortID
            _activeBudgetAborts[id] = abortSignal
            return id
        }
    }

    private func unregisterBudgetAbort(_ id: UInt64) {
        startLock.withLock {
            _ = _activeBudgetAborts.removeValue(forKey: id)
        }
    }

    /// Reserve all applicable origin slots atomically under one bounded slot wait so a cross-host
    /// request never holds a parent portal slot idle while waiting on a media or key CDN.
    private func budgeted(
        _ url: URL, label: String, allowLeafOvercommit: Bool = false,
        position: OriginRequestBudget.QueuePosition? = nil,
        _ fetch: () async throws -> (Data, URLResponse)
    ) async throws -> (Data, URLResponse) {
        try await withBudgetSlot(url, label: label, allowLeafOvercommit: allowLeafOvercommit, position: position) {
            let result = try await fetch()
            return (result, result.1)
        }
    }

    private func withBudgetSlot<T>(
        _ url: URL, label: String, allowLeafOvercommit: Bool = false,
        position: OriginRequestBudget.QueuePosition? = nil,
        _ work: () async throws -> (T, URLResponse?)
    ) async throws -> T {
        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }
        let budget = OriginRequestBudget.shared
        let parents = [budgetOriginURL, credentialOrigin]
        let abortSignal = OriginRequestBudget.AbortSignal()
        let abortID = try registerBudgetAbort(abortSignal)
        let slotWait = budgetSlotWaitSecondsForTesting ?? transport.deadlines.slotWait
        let overcommit: OriginRequestBudget.OvercommitPolicy = allowLeafOvercommit ? .learnedOnly : .pacerOnly
        let tickets: [OriginRequestBudget.Ticket]?
        do {
            defer { unregisterBudgetAbort(abortID) }
            tickets = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    Thread.detachNewThread { [weak self] in
                        let acquired = budget.acquireAll(
                            for: url, parents: parents, label: label,
                            timeout: slotWait,
                            overcommit: overcommit,
                            abortSignal: abortSignal,
                            shouldAbort: { abortSignal.isAborted || (self?.isClosed ?? true) },
                            position: position
                        )
                        if let acquired, (abortSignal.isAborted || (self?.isClosed ?? true)) {
                            for ticket in acquired { budget.release(ticket) }
                            continuation.resume(returning: nil)
                            return
                        }
                        continuation.resume(returning: acquired)
                    }
                }
            } onCancel: {
                abortSignal.abort()
            }
        }
        defer { for ticket in tickets ?? [] { budget.release(ticket) } }
        try Task.checkCancellation()
        guard !isClosed, !abortSignal.isAborted else { throw CancellationError() }
        if tickets == nil {
            let blockedByExplicit = budget.isBlockedByExplicitHostLimit(for: url, parents: parents)
            throw BudgetAdmissionTimeoutError(hasExplicitHostLimit: blockedByExplicit)
        }
        try transport.beginFetch()
        defer { transport.endFetch() }
        let (value, response) = try await work()
        if let http = response as? HTTPURLResponse {
            if let responseURL = http.url,
               let cookieStorage = transport.cookieStorage,
               let headerFields = http.allHeaderFields as? [String: String] {
                let received = HTTPCookie.cookies(withResponseHeaderFields: headerFields, for: responseURL)
                if !received.isEmpty {
                    cookieStorage.setCookies(received, for: responseURL, mainDocumentURL: nil)
                }
            }
            if let finalURL = http.url, finalURL != url {
                OriginRequestBudget.shared.noteRedirect(from: url, to: finalURL)
            }
            // A refusal here is not charged to the origin's books. A live ingest asks at most once a
            // second while refused (`refusedRefreshRetryInterval`), and a connection-limited IPTV panel
            // refuses on behalf of another device holding the account's last slot, not of our request
            // rate. Charged, its 509 armed a quiet period of up to 15 s and halved the request budget
            // for the rest of the process, so the refresh that would have been served the moment the
            // slot freed, and every reopen or reload after it, waited up to 10 s for the pacer instead.
            if Self.refusalStatuses.contains(http.statusCode), label == "ingest-playlist" {
                let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                startLock.withLock { _playlistRetryAfter = retryAfter }
            }
        }
        return value
    }

    /// Bounded per-attempt admission wait (`10 s`, shorter than `unreachableRetryBudget = 12 s` and
    /// `formatResolveTimeout = 30 s`). Local slot contention retries under `refreshRetryBudget` (`60 s`)
    /// without burning the `12 s` network-unreachable budget.
    static let budgetSlotWaitSeconds: TimeInterval = 10
    static let refusalStatuses: Set<Int> = [429, 503, 509]

    private var isClosed: Bool { startLock.withLock { closed } }
    private var hasStartedIngest: Bool { startLock.withLock { started && !closed } }
    var isIngestClosed: Bool { isClosed }
    var isTransportInvalidated: Bool { transport.isInvalidated }
    var bufferedByteCount: Int { fifo.queuedByteCount }

    /// Applies the configured origin headers to every ingest fetch, credentials only where the host's
    /// origin is (audit NET-7), merges any per-tune `Set-Cookie` jar entries when a caller `Cookie`
    /// header is present (so manual `Cookie` headers do not suppress `HTTPCookieStorage`), and adds a
    /// segment's sub-range when it has one. Internal for the header-contract tests.
    func makeRequest(_ url: URL, byteRange: HLSByteRange? = nil) -> URLRequest {
        var request = URLRequest(engineURL: url)
        let allowed = RedirectHeaderPolicy.credentialsAllowed(from: credentialOrigin, to: url)
        if !RedirectHeaderPolicy.jarCookiesAllowed(from: credentialOrigin, to: url) {
            request.httpShouldHandleCookies = false
        }
        for (field, value) in RedirectHeaderPolicy.scoped(
            currentHeaders, grantedFor: credentialOrigin, sentTo: url) {
            request.setValue(value, forHTTPHeaderField: field)
        }
        if allowed,
           let callerCookieHeader = request.value(forHTTPHeaderField: "Cookie"),
           let jarCookies = transport.cookieStorage?.cookies(for: url),
           !jarCookies.isEmpty {
            request.setValue(
                RedirectHeaderPolicy.mergeCookieHeader(callerCookieHeader: callerCookieHeader, jarCookies: jarCookies),
                forHTTPHeaderField: "Cookie"
            )
        }
        if let byteRange {
            request.setValue(byteRange.requestHeaderValue, forHTTPHeaderField: "Range")
        }
        return SourceNetworkDiagnostics.request(request, context: diagnosticContext)
    }

    /// Fetch + parse a playlist. Returns parsed playlist and final URL after redirects (relative segment URIs resolve against it).
    private func fetchPlaylist(
        _ url: URL, allowLeafOvercommit: Bool = false, position: OriginRequestBudget.QueuePosition? = nil
    ) async throws -> (HLSPlaylist, URL) {
        let (data, response) = try await budgeted(
            url, label: "ingest-playlist", allowLeafOvercommit: allowLeafOvercommit, position: position
        ) {
            try await BoundedPlaylistFetch.data(
                for: self.makeRequest(url),
                session: self.session,
                limit: Self.maximumPlaylistBytes,
                mergesIsolatedCookieJar: true
            )
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            throw HLSIngestError.playlistUnreachable(status: status)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw HLSIngestError.playlistInvalid(reason: "non-UTF8 playlist")
        }
        return (try HLSPlaylistParser.parse(text), response.url ?? url)
    }

    private struct StreamedPartialSegmentFailure: Error {
        let underlying: Error
    }

    /// Progressively streams clear `.mainVideo` join segment 0 into `fifo` once its leading 4 KB
    /// passes TS sync + PAT/PMT validation. Falls back cleanly to buffered delivery if the segment
    /// is shorter than 4 KB, returns 404, or does not pass the TS probe within the first 4 KB. If a
    /// transport error drops the connection after partial bytes reached the FIFO, retries resume from
    /// `streamedBytes` via `Range` and fail terminally if the origin declines partial content.
    private func streamFirstMainVideoSegment(
        _ url: URL,
        duration: Double
    ) async throws -> (bytes: Data, streamedToFIFO: Bool, closedFIFO: Bool) {
        var lastFailure: Error = HLSIngestError.playlistUnreachable(status: -1)
        let limit = BoundedFetch.segmentLimit(forDuration: duration)
        var networkStartedAt: Date?
        var contention = AdmissionRetry(retryBudget: transport.deadlines.admissionRetry)
        var budget = Self.unreachableRetryBudget
        var attempt = 0
        var streamedBytes = 0
        while true {
            if Task.isCancelled { throw CancellationError() }
            var retryAfter: TimeInterval?
            var status: Int?
            do {
                let remainingLimit = limit - streamedBytes
                guard remainingLimit > 0 else {
                    throw HLSIngestError.playlistInvalid(reason: "segment exceeds \(limit) bytes")
                }
                var request = self.makeRequest(url, byteRange: nil)
                if streamedBytes > 0 {
                    request.setValue("bytes=\(streamedBytes)-", forHTTPHeaderField: "Range")
                }
                let attemptStartBytes = streamedBytes
                let outcome: ProgressiveJoinOutcome = try await withBudgetSlot(
                    url, label: "ingest-segment", allowLeafOvercommit: contention.allowLeafOvercommit,
                    position: contention.position
                ) {
                    let (stream, streamContinuation) = AsyncStream.makeStream(of: ProgressiveTSSegmentEvent.self)
                    let delegate = ProgressiveTSSegmentDelegate(
                        limit: remainingLimit,
                        probeBytes: Self.progressiveTSProbeBytes,
                        resumeOffset: attemptStartBytes,
                        context: SourceNetworkDiagnostics.context(for: request),
                        continuation: streamContinuation
                    )
                    defer { withExtendedLifetime(delegate) {} }
                    let task = self.session.dataTask(with: request)
                    task.delegate = delegate
                    return try await withTaskCancellationHandler {
                        task.resume()
                        var terminal: ProgressiveJoinOutcome = .failed(URLError(.badServerResponse))
                        var observedResponse: URLResponse?
                        for await event in stream {
                            switch event {
                            case .chunk(let data):
                                if streamedBytes == 0 {
                                    self.publishSegmentFormat(hint: "mpegts", packedOffset90k: nil)
                                }
                                if !self.fifo.write(data) {
                                    task.cancel()
                                    return (.closedFIFO, observedResponse)
                                }
                                streamedBytes += data.count
                            case .completedStreamed(let response, let expectedTotal):
                                observedResponse = response
                                if let expectedTotal, Int64(streamedBytes) < expectedTotal {
                                    if streamedBytes > attemptStartBytes {
                                        terminal = .failed(URLError(.networkConnectionLost))
                                    } else {
                                        terminal = .rangeUnsupported
                                    }
                                } else {
                                    terminal = .streamed
                                }
                            case .completedBuffered(let data, let response):
                                observedResponse = response
                                terminal = .buffered(data, response)
                            case .refused(let response):
                                observedResponse = response
                                terminal = .refused(response)
                            case .rangeUnsupported:
                                terminal = .rangeUnsupported
                            case .exceeded:
                                throw HLSIngestError.playlistInvalid(reason: "segment exceeds \(limit) bytes")
                            case .failed(let error):
                                terminal = .failed(error)
                            }
                        }
                        return (terminal, observedResponse)
                    } onCancel: {
                        task.cancel()
                    }
                }
                contention.reset()
                switch outcome {
                case .streamed:
                    return (Data(), true, false)
                case .closedFIFO:
                    return (Data(), true, true)
                case .buffered(let data, let response):
                    let lastStatus = (response as? HTTPURLResponse)?.statusCode ?? -1
                    if (200..<300).contains(lastStatus) {
                        return (data, false, false)
                    }
                    lastFailure = HLSIngestError.playlistUnreachable(status: lastStatus)
                    status = lastStatus
                case .rangeUnsupported:
                    // The origin ignored Range or returned a non-matching Content-Range after partial
                    // bytes were already pushed to the FIFO; fail without replaying byte 0.
                    throw StreamedPartialSegmentFailure(underlying: lastFailure)
                case .refused(let response):
                    let lastStatus = (response as? HTTPURLResponse)?.statusCode ?? -1
                    lastFailure = HLSIngestError.playlistUnreachable(status: lastStatus)
                    status = lastStatus
                    if lastStatus == 404 {
                        if streamedBytes > 0 {
                            throw HLSIngestError.playlistUnreachable(status: lastStatus)
                        }
                        return (Data(), false, false)
                    }
                    if (400..<500).contains(lastStatus) && lastStatus != 429 {
                        throw HLSIngestError.playlistUnreachable(status: lastStatus)
                    }
                    retryAfter = (response as? HTTPURLResponse)?
                        .value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
                case .failed(let error):
                    if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw error }
                    lastFailure = error
                }
            } catch let admission as BudgetAdmissionTimeoutError {
                switch contention.next(after: admission, slotWaitOverride: budgetSlotWaitSecondsForTesting) {
                case .now: continue
                case .after(let delay): try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                case .giveUp: throw URLError(.timedOut)
                }
                continue
            } catch let partial as StreamedPartialSegmentFailure {
                throw partial.underlying
            } catch let error as HLSIngestError {
                throw error
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw error }
                lastFailure = error
            }
            let netStart = networkStartedAt ?? Date()
            networkStartedAt = netStart
            attempt += 1
            let delay = attempt <= 2 ? 0.5 * Double(attempt) : Self.retryWait(retryAfter: retryAfter)
            budget = max(budget, Self.retryBudget(forStatus: status, error: lastFailure, afterDelivery: hasDeliveredSegment))
            guard Date().addingTimeInterval(delay) < netStart.addingTimeInterval(budget) else {
                throw lastFailure
            }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func fetchSegment(_ url: URL, duration: Double, byteRange: HLSByteRange?) async throws -> Data {
        var lastFailure: Error = HLSIngestError.playlistUnreachable(status: -1)
        let limit = BoundedFetch.segmentLimit(forDuration: duration)
        var networkStartedAt: Date?
        var contention = AdmissionRetry(retryBudget: transport.deadlines.admissionRetry)
        var budget = Self.unreachableRetryBudget
        var attempt = 0
        while true {
            if Task.isCancelled { throw CancellationError() }
            var retryAfter: TimeInterval?
            var status: Int?
            do {
                let (data, response): (Data, URLResponse)
                do {
                    (data, response) = try await budgeted(
                        url, label: "ingest-segment", allowLeafOvercommit: contention.allowLeafOvercommit,
                        position: contention.position
                    ) {
                        try await BoundedFetch.data(
                            for: self.makeRequest(url, byteRange: byteRange),
                            session: self.session,
                            limit: limit,
                            role: .hlsSegment,
                            mergesIsolatedCookieJar: true
                        )
                    }
                } catch is BoundedFetch.Exceeded {
                    // Audit NET-112: an endless body is the origin's answer, not a blip to retry.
                    throw HLSIngestError.playlistInvalid(reason: "segment exceeds \(limit) bytes")
                }
                contention.reset()
                let lastStatus = (response as? HTTPURLResponse)?.statusCode ?? -1
                lastFailure = HLSIngestError.playlistUnreachable(status: lastStatus)
                status = lastStatus
                if (200..<300).contains(lastStatus) {
                    guard let byteRange else { return data }
                    return try byteRange.segmentBytes(
                        from: data, status: lastStatus,
                        contentRange: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"))
                }
                if lastStatus == 404 { return Data() } // slid out of provider window; tracker advances regardless
                if (400..<500).contains(lastStatus) && lastStatus != 429 {
                    throw HLSIngestError.playlistUnreachable(status: lastStatus)
                }
                retryAfter = (response as? HTTPURLResponse)?
                    .value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            } catch let admission as BudgetAdmissionTimeoutError {
                switch contention.next(after: admission, slotWaitOverride: budgetSlotWaitSecondsForTesting) {
                case .now: continue
                case .after(let delay): try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                case .giveUp: throw URLError(.timedOut)
                }
                continue
            } catch let error as HLSIngestError {
                throw error
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw error }
                lastFailure = error
            }
            let netStart = networkStartedAt ?? Date()
            networkStartedAt = netStart
            attempt += 1
            // Two quick retries for a blip, as before; then the steady pace of a refused refresh,
            // within the same budget the refresh would get for this failure.
            let delay = attempt <= 2 ? 0.5 * Double(attempt) : Self.retryWait(retryAfter: retryAfter)
            budget = max(budget, Self.retryBudget(forStatus: status, error: lastFailure, afterDelivery: hasDeliveredSegment))
            guard Date().addingTimeInterval(delay) < netStart.addingTimeInterval(budget) else {
                throw lastFailure
            }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    private func decryptSegment(_ ciphertext: Data, key: Data, crypt: HLSSegmentCrypt) throws -> Data {
        guard let plaintext = HLSSegmentDecryptor.decryptAES128CBC(ciphertext, key: key, iv: crypt.iv) else {
            throw HLSIngestError.segmentDecryptFailed(
                reason: "AES-128-CBC failed (key=\(key.count)B iv=\(crypt.iv.count)B ct=\(ciphertext.count)B)"
            )
        }
        return plaintext
    }

    private func hasCachedKey(for url: URL) -> Bool {
        transport.keyLock.withLock { transport.keyCache[url.absoluteString] != nil }
    }

    private func cancelInFlightKeyFetches(markClosed: Bool) {
        let owner = ObjectIdentifier(self)
        let (pendingTasks, pendingWaiters): ([Task<Void, Never>], [CheckedContinuation<Data, Error>]) =
            transport.keyLock.withLock {
                if markClosed { keyCacheClosed = true }
                var tasks: [Task<Void, Never>] = []
                var waiters: [CheckedContinuation<Data, Error>] = []
                for (cacheKey, entry) in Array(transport.inFlightKeyFetches) {
                    let outcome = entry.cancelWaiters(forOwner: owner)
                    waiters.append(contentsOf: outcome.continuations)
                    if outcome.shouldAbortTask {
                        if transport.inFlightKeyFetches[cacheKey]?.id == entry.id {
                            transport.inFlightKeyFetches.removeValue(forKey: cacheKey)
                        }
                        if let task = entry.task { tasks.append(task) }
                    }
                }
                return (tasks, waiters)
            }
        for keyTask in pendingTasks { keyTask.cancel() }
        for continuation in pendingWaiters { continuation.resume(throwing: CancellationError()) }
    }

    private func awaitSharedKeyFetch(
        _ entry: InFlightKeyFetch,
        waiterID: UInt64,
        cacheKey: String
    ) async throws -> Data {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate: Result<Data, Error>? = transport.keyLock.withLock {
                    entry.attachWaiter(waiterID, continuation: continuation)
                }
                if let immediate {
                    continuation.resume(with: immediate)
                }
            }
        } onCancel: {
            let (cancelled, taskToAbort): (CheckedContinuation<Data, Error>?, Task<Void, Never>?) =
                transport.keyLock.withLock {
                    let outcome = entry.cancelWaiter(waiterID)
                    guard outcome.shouldAbortTask else {
                        return (outcome.continuation, nil)
                    }
                    if transport.inFlightKeyFetches[cacheKey]?.id == entry.id {
                        transport.inFlightKeyFetches.removeValue(forKey: cacheKey)
                    }
                    return (outcome.continuation, entry.task)
                }
            taskToAbort?.cancel()
            cancelled?.resume(throwing: CancellationError())
        }
    }

    /// Bounded segment-level key retry for transient errors, refusals (429/503/509), and admission
    /// timeouts while keeping `fetchKey(_:)` itself single-attempt.
    private func fetchKeyForSegment(
        _ url: URL,
        initialAttempt: (() async throws -> Data)? = nil
    ) async throws -> Data {
        var networkStartedAt: Date?
        var contention = AdmissionRetry(retryBudget: transport.deadlines.admissionRetry)
        var budget = Self.unreachableRetryBudget
        var attempt = 0
        var usedInitialAttempt = false
        while true {
            if Task.isCancelled || isClosed { throw CancellationError() }
            var status: Int?
            var retryAfter: TimeInterval?
            let lastFailure: Error
            do {
                if !usedInitialAttempt, let initialAttempt {
                    usedInitialAttempt = true
                    return try await initialAttempt()
                }
                return try await fetchKeyInternal(
                    url, allowLeafOvercommit: contention.allowLeafOvercommit, position: contention.position)
            } catch let admission as BudgetAdmissionTimeoutError {
                switch contention.next(after: admission, slotWaitOverride: budgetSlotWaitSecondsForTesting) {
                case .now: continue
                case .after(let delay): try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                case .giveUp: throw URLError(.timedOut)
                }
                continue
            } catch is CancellationError {
                throw CancellationError()
            } catch let httpFailure as KeyHTTPFailure {
                contention.reset()
                if Task.isCancelled || isClosed { throw httpFailure.error }
                guard case .playlistUnreachable(let code) = httpFailure.error else {
                    throw httpFailure.error
                }
                if (400..<500).contains(code) && code != 429 && code != 408 {
                    throw httpFailure.error
                }
                status = code
                retryAfter = httpFailure.retryAfter
                lastFailure = httpFailure.error
            } catch let error as HLSIngestError {
                contention.reset()
                if Task.isCancelled || isClosed { throw error }
                switch error {
                case .segmentDecryptFailed:
                    throw error
                case .playlistUnreachable(let code):
                    if (400..<500).contains(code) && code != 429 && code != 408 {
                        throw error
                    }
                    status = code
                    lastFailure = error
                default:
                    throw error
                }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled || isClosed {
                    throw error
                }
                lastFailure = error
            }
            let netStart = networkStartedAt ?? Date()
            networkStartedAt = netStart
            attempt += 1
            let delay = attempt <= 2 ? 0.5 * Double(attempt) : Self.retryWait(retryAfter: retryAfter)
            budget = max(budget, Self.retryBudget(forStatus: status, error: lastFailure, afterDelivery: hasDeliveredSegment))
            guard Date().addingTimeInterval(delay) < netStart.addingTimeInterval(budget) else {
                throw lastFailure
            }
            try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        }
    }

    /// Fetches and caches an AES-128 key, coalescing concurrent callers for the same URI onto a
    /// single HTTP request. Failures are never cached and clear the in-flight entry so later attempts
    /// retry cleanly. Internal for unit tests.
    func fetchKey(_ url: URL) async throws -> Data {
        do {
            return try await fetchKeyInternal(url, allowLeafOvercommit: false)
        } catch is BudgetAdmissionTimeoutError {
            throw URLError(.timedOut)
        } catch let httpFailure as KeyHTTPFailure {
            throw httpFailure.error
        }
    }

    private func fetchKeyInternal(
        _ url: URL, allowLeafOvercommit: Bool, position: OriginRequestBudget.QueuePosition? = nil
    ) async throws -> Data {
        try Task.checkCancellation()
        let cacheKey = url.absoluteString

        enum Lookup {
            case cached(Data)
            case inFlight(InFlightKeyFetch, UInt64)
        }

        let lookup: Lookup = try transport.keyLock.withLock {
            if let cached = transport.keyCache[cacheKey] {
                return .cached(cached)
            }
            if keyCacheClosed {
                throw CancellationError()
            }
            if !allowLeafOvercommit, let existing = transport.inFlightKeyFetches[cacheKey] {
                return .inFlight(existing, existing.reserveWaiterID(owner: self))
            }
            transport.nextKeyFetchID &+= 1
            let fetchID = transport.nextKeyFetchID
            let entry = InFlightKeyFetch(id: fetchID)
            let waiterID = entry.reserveWaiterID(owner: self)
            transport.inFlightKeyFetches[cacheKey] = entry
            let transportRef = self.transport
            let task = Task<Void, Never> { [weak self] in
                var currentReader = self
                let result: Result<Data, Error>
                while true {
                    guard let activeReader = currentReader else {
                        result = .failure(CancellationError())
                        break
                    }
                    do {
                        let data = try await activeReader.fetchKeyUncached(
                            url, cacheKey: cacheKey, allowLeafOvercommit: allowLeafOvercommit, position: position)
                        result = .success(data)
                        break
                    } catch is CancellationError where !Task.isCancelled && activeReader.isClosed {
                        // Initiator reader closed (e.g. companion fallback) while a sibling reader on
                        // this TuneTransport still awaits the key: hand the fetch to an open waiter.
                        let fallback = transportRef.keyLock.withLock { entry.anyOpenReader() }
                        if let fallback, fallback !== activeReader {
                            currentReader = fallback
                            continue
                        }
                        result = .failure(CancellationError())
                        break
                    } catch {
                        result = .failure(error)
                        break
                    }
                }
                let waiters: [CheckedContinuation<Data, Error>] = transportRef.keyLock.withLock {
                    if transportRef.inFlightKeyFetches[cacheKey]?.id == fetchID {
                        transportRef.inFlightKeyFetches.removeValue(forKey: cacheKey)
                    }
                    return entry.finish(with: result)
                }
                for continuation in waiters {
                    continuation.resume(with: result)
                }
            }
            entry.task = task
            return .inFlight(entry, waiterID)
        }

        switch lookup {
        case .cached(let data):
            return data
        case .inFlight(let entry, let waiterID):
            let data = try await awaitSharedKeyFetch(entry, waiterID: waiterID, cacheKey: cacheKey)
            try Task.checkCancellation()
            return data
        }
    }

    private func fetchKeyUncached(
        _ url: URL, cacheKey: String, allowLeafOvercommit: Bool,
        position: OriginRequestBudget.QueuePosition? = nil
    ) async throws -> Data {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await budgeted(
                url, label: "ingest-key", allowLeafOvercommit: allowLeafOvercommit, position: position
            ) {
                try await BoundedFetch.data(
                    for: self.makeRequest(url),
                    session: self.session,
                    limit: BoundedFetch.keyLimit,
                    role: .hlsKey,
                    mergesIsolatedCookieJar: true
                )
            }
        } catch is BoundedFetch.Exceeded {
            throw HLSIngestError.segmentDecryptFailed(reason: "key exceeds \(BoundedFetch.keyLimit) bytes")
        }
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? -1
        guard (200..<300).contains(status) else {
            let retryAfter = http?.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            throw KeyHTTPFailure(error: .playlistUnreachable(status: status), retryAfter: retryAfter)
        }
        guard data.count == kCCKeySizeAES128 else {
            throw HLSIngestError.segmentDecryptFailed(reason: "key length \(data.count) != 16")
        }
        storeKey(data, for: cacheKey)
        return data
    }

    func storeKey(_ data: Data, for cacheKey: String) {
        transport.keyLock.withLock {
            if transport.keyCache.updateValue(data, forKey: cacheKey) == nil {
                transport.keyCacheOrder.append(cacheKey)
            }
            while transport.keyCacheOrder.count > Self.maximumCachedKeys {
                transport.keyCache[transport.keyCacheOrder.removeFirst()] = nil
            }
        }
    }

    var cachedKeyCount: Int { transport.keyLock.withLock { transport.keyCache.count } }
    var inFlightKeyFetchCount: Int { transport.keyLock.withLock { transport.inFlightKeyFetches.count } }
    var inFlightKeyWaiterCount: Int {
        transport.keyLock.withLock { transport.inFlightKeyFetches.values.reduce(0) { $0 + $1.waiterCount } }
    }
}

private enum ProgressiveJoinOutcome: Sendable {
    case streamed
    case closedFIFO
    case buffered(Data, URLResponse)
    case refused(URLResponse)
    case rangeUnsupported
    case failed(Error)
}

private enum ProgressiveTSSegmentEvent: Sendable {
    case chunk(Data)
    case completedStreamed(URLResponse?, expectedTotal: Int64?)
    case completedBuffered(Data, URLResponse)
    case refused(URLResponse)
    case rangeUnsupported
    case exceeded
    case failed(Error)
}

/// URLSessionDataDelegate for progressive delivery of clear `.mainVideo` join segment 0.
/// Buffers the first `probeBytes` (4 KB) to verify TS sync (`0x47`) + PAT/PMT; once verified,
/// yields chunks immediately to the consumer task (without blocking URLSession's delegate queue).
/// When `resumeOffset > 0`, validates `206` `Content-Range` starting at `resumeOffset` and streams
/// remaining bytes directly without re-probing.
/// Reuses `EngineTLS.TaskDelegate` for redirects, TLS trust, and network trace metrics.
private final class ProgressiveTSSegmentDelegate: EngineTLS.TaskDelegate, URLSessionDataDelegate,
    @unchecked Sendable
{
    private enum Verdict {
        case refused
        case rangeUnsupported
        case exceeded
    }

    private let limit: Int
    private let probeBytes: Int
    private let resumeOffset: Int
    private let continuation: AsyncStream<ProgressiveTSSegmentEvent>.Continuation
    private var prefixBuffer = Data()
    private var totalBytes = 0
    private var probeDecided = false
    private var streaming = false
    private var expectedResumeTotal: Int64?
    private var response: URLResponse?
    private var verdict: Verdict?

    init(
        limit: Int,
        probeBytes: Int,
        resumeOffset: Int = 0,
        context: SourceNetworkDiagnostics.Context?,
        continuation: AsyncStream<ProgressiveTSSegmentEvent>.Continuation
    ) {
        self.limit = limit
        self.probeBytes = probeBytes
        self.resumeOffset = resumeOffset
        self.continuation = continuation
        super.init(
            mergesIsolatedCookieJar: true,
            sourceTrace: .init(role: .hlsSegment, context: context)
        )
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        self.response = response
        sourceTrace?.response(task: dataTask, response: response)
        let http = response as? HTTPURLResponse
        let status = http?.statusCode ?? -1
        if resumeOffset > 0 {
            if status == 206 {
                guard let header = http?.value(forHTTPHeaderField: "Content-Range"),
                      let cr = ContentRange(header),
                      cr.start == Int64(resumeOffset) else {
                    verdict = .rangeUnsupported
                    completionHandler(.cancel)
                    return
                }
                let declared = response.expectedContentLength
                if let total = cr.total, total > Int64(resumeOffset) + Int64(limit) {
                    verdict = .exceeded
                    completionHandler(.cancel)
                    return
                }
                guard declared <= Int64(limit) else {
                    verdict = .exceeded
                    completionHandler(.cancel)
                    return
                }
                expectedResumeTotal = cr.total
                probeDecided = true
                streaming = true
                completionHandler(.allow)
                return
            }
            if (200..<300).contains(status) {
                verdict = .rangeUnsupported
                completionHandler(.cancel)
                return
            }
            verdict = .refused
            completionHandler(.cancel)
            return
        }
        guard (200..<300).contains(status) else {
            verdict = .refused
            completionHandler(.cancel)
            return
        }
        let declared = response.expectedContentLength
        guard declared <= Int64(limit) else {
            verdict = .exceeded
            completionHandler(.cancel)
            return
        }
        if declared > 0 {
            prefixBuffer.reserveCapacity(Int(min(declared, Int64(max(probeBytes, BoundedFetchReserve.ceiling)))))
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard verdict == nil, !data.isEmpty else { return }
        guard totalBytes + data.count <= limit else {
            verdict = .exceeded
            prefixBuffer = Data()
            dataTask.cancel()
            return
        }
        totalBytes += data.count
        if streaming {
            continuation.yield(.chunk(data))
            return
        }
        prefixBuffer.append(data)
        if !probeDecided, prefixBuffer.count >= probeBytes {
            probeDecided = true
            if HLSLiveIngestReader.passesProgressiveTSProbe(prefixBuffer) {
                streaming = true
                let initial = prefixBuffer
                prefixBuffer = Data()
                continuation.yield(.chunk(initial))
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        sourceTrace?.completed(task: task, error: verdict == nil ? error : nil,
                               phase: verdict == .exceeded ? .bodyLimitExceeded : .completed)
        switch verdict {
        case .refused?:
            if let response {
                continuation.yield(.refused(response))
            } else {
                continuation.yield(.failed(URLError(.badServerResponse)))
            }
        case .rangeUnsupported?:
            continuation.yield(.rangeUnsupported)
        case .exceeded?:
            continuation.yield(.exceeded)
        case nil:
            if let error {
                continuation.yield(.failed(error))
            } else if streaming {
                continuation.yield(.completedStreamed(response, expectedTotal: expectedResumeTotal))
            } else if let response {
                continuation.yield(.completedBuffered(prefixBuffer, response))
            } else {
                continuation.yield(.failed(URLError(.badServerResponse)))
            }
        }
        continuation.finish()
    }
}
