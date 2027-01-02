import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import os


/// The stages an `open()` passes through, reported as each one finishes (#361). Deliberately the
/// three boundaries the open really has: the source coming up (connection, redirects, first bytes),
/// the container being identified, and the stream analysis that follows it. There is nothing
/// finer-grained to report without reaching inside `avformat_find_stream_info`, which is exactly the
/// stretch a host most wants to see move, and exactly the one FFmpeg does not narrate.
enum DemuxerOpenStage: Sendable {
    /// The AVIO provider is open: the connection stands and its first bytes have arrived.
    case sourceOpened
    /// `avformat_open_input` returned.
    case containerOpened
    /// The stream-info pass returned (or was skipped by profile).
    case streamsProbed
}

/// Open-time tuning for the demuxer + its AVIO reader. `.playback` is
/// the default everywhere; `.stillExtraction` switches AVIO to a
/// random-access profile (no read-ahead prefetch, small seek chunk) and
/// a minimal probe budget for fast single-keyframe fetches.
struct DemuxerOpenProfile: Sendable {
    var probesize: Int64
    var maxAnalyzeDuration: Int64
    /// Cap on the frames `avformat_find_stream_info` reads to estimate frame rate on containers
    /// with unreliable time bases (such as MPEG-TS, where FFmpeg's default `-1` reads 20 video
    /// frames). `nil` keeps FFmpeg's default.
    var fpsProbeSize: Int32? = nil
    var avioPrefetch: Bool
    var avioChunkSize: Int
    /// Per-chunk Range-request budget for the seekable (still-extraction) AVIO path.
    /// Caps how long a single cold/stalled chunk read can park before it aborts.
    /// Playback keeps the generous default (its reads go through the persistent
    /// reader; this only bounds open-time size probes). Still extraction shrinks it
    /// so a disposable scrub thumbnail never freezes the decode queue (issue #27).
    var avioRequestTimeout: TimeInterval
    /// Retry passes for a failed seekable chunk fetch. Still extraction drops this
    /// to a single attempt: a scrub thumbnail is disposable and must fail fast
    /// rather than ride a 3-retry-times-2-URL storm (issue #27).
    var avioMaxRetries: Int
    /// Skip the open-time `avformat_find_stream_info` pass (#87). The subtitle side demuxer
    /// needs only `codec_id` / `codec_type`, which `avformat_open_input` already resolves from the
    /// container header / MPEG-TS PMT; find_stream_info would then chase sparse PGS/DVB tracks to the
    /// probe cap (they keep `has_codec_parameters` false, the #75 pattern) for nothing, landing as a
    /// flat ~5 s startup stall on a slow remote source. The side reader runs a bounded find_stream_info
    /// on demand only if its target subtitle stream's codec is genuinely unresolved at open.
    var skipStreamInfo: Bool

    /// Bound the open-time data connection to a finite byte range (`bytes=0-N`) instead of the
    /// open-ended `bytes=0-` streaming request (#93 residual). Only the wedge-restart reopen sets
    /// it: that open reads the container header plus the bounded find_stream_info probe and nothing
    /// more (the producer seeks to the target and streams from there on its own connection), so an
    /// open-ended full-file GET is both wasteful and, on origins that serve `bytes=0-` as a slow
    /// dribble while answering finite ranges instantly, the whole 22 s reopen cost (device trace:
    /// one offset=0 read, stallWaits=14/20.5 s, next to a bounded sibling range that answered in
    /// ~300 ms). nil keeps the open-ended behaviour for every other path (playback streams from 0).
    var boundedInitialFetch: Int64? = nil

    /// Where playback begins, in seconds, so the reader knows whether a warm's start span is for this load.
    var startPosition: Double? = nil

    /// `LoadOptions.sequentialOrigin`: the origin fabricates range answers, so the AVIO reader must
    /// run its forward-only streaming mode (one unranged GET from byte 0) and never issue a ranged
    /// request. Lives in the profile so the probe demuxer, the session demuxer, and every fresh
    /// reopen (wedge restart, revive) inherit it together.
    var avioSequentialOnly: Bool = false

    /// `LoadOptions.heldSourceConnection` (#377): the playback reader asks the origin once and
    /// pulls, rather than ending at the window high water and asking again at low water. Rides in
    /// the profile next to `avioSequentialOnly` so every reopen of the session (wedge restart,
    /// revive) inherits it. The side demuxers build their own profiles from `playback` and are
    /// deliberately left on the pushed path: their readers park for minutes at a time, which is
    /// the one shape a held connection must not take.
    var avioHeldConnection: Bool = false

    /// AE#956: open a Matroska source without reading its attachments (`skip_attachments`). Only two
    /// opens read them: the session's probe demuxer when the load's `AttachmentReadPlan` says
    /// `.atOpen`, and the attachment side reader that fetches them after the first frame (AE#1129).
    /// Every other side reader and reopen skips them.
    var skipsAttachments: Bool = false

    /// `LoadOptions.declaredDurationSeconds`: caller-trusted duration override consumed by
    /// `Demuxer.duration`. Rides in the profile next to `avioSequentialOnly` because the two are a
    /// pair: without the ranged tail read the container resolves no duration of its own.
    var declaredDurationSeconds: Double? = nil

    /// #240: what to call this demuxer's network reader in the log. Several readers run against the
    /// same origin at once (the pump, the subtitle forward prefetcher, the native subtitle readers),
    /// and a connection line without a name cannot say which one opened it: the reporter of #240 read
    /// one reader's generation counter as several concurrent connections, because nothing in the line
    /// distinguished them. Defaults to the pump, since every other path builds its profile explicitly.
    var readerLabel: String = "pump"

    /// How this profile's reader ranks in the session's source byte store. A `.playback` reader takes
    /// a side reader's range over, never reads store-only on a one-request origin, and is the reader
    /// `playbackWillReach` waits for. Only `playback` sets it, and the profiles made from it for the
    /// pump (`livePlayback`, `restartReopen`, the probe without limits) keep it. Every side reader
    /// made from `playback` goes through `asSideReader(label:)`. Never derived from `readerLabel`.
    var sourceStorePriority: SourceByteStore.Priority = .side
    var sourceOpenPolicy: SourceOpenPolicy = .init()

    /// `LoadOptions.detourBlockBudgetSeconds`: the load's cap on one detour block fetch, for every reader
    /// of the session that reads the origin itself, reopens included. nil keeps the reader's own cap.
    var avioDetourBlockCap: TimeInterval? = nil

    /// `LoadOptions.sourceTailPrefetchBytes`, unclamped: how much of the tail an open fetches beside the
    /// head. nil keeps the reader's own size.
    var avioTailPrefetchBytes: Int? = nil

    /// Captured by the load before detached opens; retained by each fresh session reader.
    var diagnosticContext: SourceNetworkDiagnostics.Context? = nil
    /// AE#792: the session's live header set. A reader opened with one reads its headers from it per
    /// request instead of keeping the `extraHeaders` it was opened with, so a session-scoped open (the
    /// playback demuxer, the producer's reopens) follows `updateRequestHeaders(_:)`. Nil everywhere else.
    var requestHeaders: RequestHeaderStore? = nil
    /// AE#1100: `AetherEngine.liveReopenURL` for a live URL session. The reader asks it before each
    /// reconnect of a dropped live connection, so a one-shot live URL is not opened twice. Nil
    /// everywhere else.
    var liveReopenURL: (@Sendable (URL) -> URL?)? = nil

    /// `LoadOptions.untaggedVideoColor` (AE#1103). In the profile so the session's probe, its own
    /// open, every reopen and rebuild, and `probe(url:options:)` all read the same stream.
    var untaggedVideoColor: UntaggedVideoColor = .standard

    func withUntaggedVideoColor(_ assumption: UntaggedVideoColor) -> DemuxerOpenProfile {
        var copy = self
        copy.untaggedVideoColor = assumption
        return copy
    }

    /// `LoadOptions.decryption` (AE#1180). In the profile for the same reason as the colour above: the
    /// probe, the session's own open, every reopen and rebuild, the scrub readers and
    /// `probe(url:options:)` all have to read clear samples, or all refuse the source alike.
    var decryption: ClearKeyDecryption? = nil

    /// AE#1180: whether an open with keys decodes its first samples to prove the key. Off for the
    /// readers that reopen a source the load already checked, where it would only repeat the decode.
    var checksDecryptionKey = true

    func withDecryption(_ keys: ClearKeyDecryption?) -> DemuxerOpenProfile {
        var copy = self
        copy.decryption = keys
        return copy
    }

    func withoutDecryptionKeyCheck() -> DemuxerOpenProfile {
        var copy = self
        copy.checksDecryptionKey = false
        return copy
    }

    func withLiveReopenURL(_ provider: (@Sendable (URL) -> URL?)?) -> DemuxerOpenProfile {
        var copy = self
        copy.liveReopenURL = provider
        return copy
    }

    func withSourceOpenPolicy(_ policy: SourceOpenPolicy) -> DemuxerOpenProfile {
        var copy = self
        copy.sourceOpenPolicy = policy
        return copy
    }

    func withDetourBlockCap(_ seconds: TimeInterval?) -> DemuxerOpenProfile {
        var copy = self
        copy.avioDetourBlockCap = seconds
        return copy
    }

    func withTailPrefetchBytes(_ bytes: Int?) -> DemuxerOpenProfile {
        var copy = self
        copy.avioTailPrefetchBytes = bytes
        return copy
    }

    /// What `LoadOptions.boundsResumedHeadFetch` asks of the head. It holds a header and the stream
    /// probe many times over on most files.
    static let resumedHeadFetchBytes: Int64 = 4 * 1024 * 1024

    /// Bounds the open's first request when playback begins somewhere else. Not for a start from zero
    /// (the bytes behind the head are the ones wanted next), not for live, and not for a held connection,
    /// which is one open-ended request by definition. A bound the profile already carries stays.
    func withResumedHeadBound(_ enabled: Bool, resumingAt startPosition: Double?, isLive: Bool) -> DemuxerOpenProfile {
        guard enabled, let startPosition, startPosition > 0, !isLive, !avioHeldConnection,
              boundedInitialFetch == nil else { return self }
        var copy = self
        copy.boundedInitialFetch = Self.resumedHeadFetchBytes
        return copy
    }

    func withStartPosition(_ seconds: Double?) -> DemuxerOpenProfile {
        var copy = self
        copy.startPosition = seconds
        return copy
    }

    func withDiagnosticContext(_ context: SourceNetworkDiagnostics.Context?) -> DemuxerOpenProfile {
        var copy = self
        copy.diagnosticContext = context
        return copy
    }

    /// Shared source bytes: the session's source byte store. Every reader opened with it reads the
    /// store before the origin and writes what it fetches into it. nil (the default) is the reader as
    /// it was before the store existed.
    var sourceByteStore: SourceByteStore? = nil

    func withSourceByteStore(_ store: SourceByteStore?) -> DemuxerOpenProfile {
        var copy = self
        copy.sourceByteStore = store
        return copy
    }

    func withRequestHeaders(_ store: RequestHeaderStore?) -> DemuxerOpenProfile {
        var copy = self
        copy.requestHeaders = store
        return copy
    }

    /// Whether a probe of an untagged 10-bit HEVC source may read its first RPU to find a Dolby Vision
    /// Profile 5 the container never recorded (`DolbyVisionRecordAudit.addRecordIfProfile5`). On for every
    /// playback open, so the probe, the HLS producer's own open and every rebuild agree; off for the
    /// disposable still extractor.
    var auditsRecordlessDolbyVision: Bool = true

    /// A copy of `self` under a different reader name, for two call sites that share a profile. The
    /// name is only for the log: the copy keeps `sourceStorePriority`. A side reader uses `asSideReader(label:)`.
    func withReaderLabel(_ label: String) -> DemuxerOpenProfile {
        var copy = self
        copy.readerLabel = label
        return copy
    }

    /// A copy of `self` for a side reader: its own name in the log, and `.side` in the session's
    /// source byte store. The one way a profile made from `playback` stops being the pump's.
    func asSideReader(label: String) -> DemuxerOpenProfile {
        var copy = self
        copy.readerLabel = label
        copy.sourceStorePriority = .side
        return copy
    }

    static let playback: DemuxerOpenProfile = {
        var profile = DemuxerOpenProfile(
            probesize: 50 * 1024 * 1024,
            maxAnalyzeDuration: 60 * 1_000_000,
            avioPrefetch: true,
            avioChunkSize: 4 * 1024 * 1024,
            avioRequestTimeout: 35,
            avioMaxRetries: 3,
            skipStreamInfo: false
        )
        profile.sourceStorePriority = .playback
        return profile
    }()

    /// Live playback open profile for sources that may join mid-GOP. This includes raw streams,
    /// custom readers, and HLS ingest: joining at a segment boundary does not guarantee an IDR.
    ///
    /// `fpsProbeSize` (6) cuts FFmpeg's default 20-frame MPEG-TS `tb_unreliable` wait to 6 frames
    /// on healthy streams while preserving frame-rate and interlaced `field_order` probing.
    /// Keep playback's byte allowance: a 36 Mb/s HEVC join can need over 32 MiB before the
    /// next parameter sets supply the dimensions required by the segment muxer.
    static let livePlayback: DemuxerOpenProfile = {
        var profile = playback
        profile.maxAnalyzeDuration = 15 * 1_000_000
        profile.fpsProbeSize = 6
        return profile
    }()

    /// Tighter live HLS probe for an explicit audio-only load or a companion audio rendition,
    /// where routing does not depend on finding video parameters at the next keyframe.
    /// The 5 s analysis ceiling stays above the 2.5 s missing-PMT release window.
    static let liveHLSAudioIngest: DemuxerOpenProfile = {
        var profile = playback.withProbeBudget(
            probesize: 8 * 1024 * 1024,
            maxAnalyzeDuration: 5 * 1_000_000
        )
        profile.fpsProbeSize = 6
        return profile
    }()

    static let stillExtraction = DemuxerOpenProfile(
        probesize: 2 * 1024 * 1024,
        maxAnalyzeDuration: 2 * 1_000_000,
        avioPrefetch: false,
        avioChunkSize: 1 * 1024 * 1024,
        avioRequestTimeout: 8,
        avioMaxRetries: 1,
        skipStreamInfo: false,
        skipsAttachments: true,
        readerLabel: "extract",
        auditsRecordlessDolbyVision: false
    ).withoutDecryptionKeyCheck()

    /// AE#682: the I-frame rendition's side reader. Reads one keyframe per request, so it takes the
    /// still extractor's tuning under a name of its own (#240: a connection line without a name
    /// cannot say which reader opened it).
    static let iFrameSideDemuxer = stillExtraction.asSideReader(label: "iframe")

    /// Readers that fetch single keyframes and publish no timestamp axis, so the #409 repair's
    /// sample window would be packets read for nothing.
    static let labelsWithoutCompositionRepair: Set<String> = [
        stillExtraction.readerLabel, iFrameSideDemuxer.readerLabel,
    ]

    /// A copy of `self` with only the open-time probe budget overridden (#68).
    /// A non-nil `probesize` / `maxAnalyzeDuration` replaces the matching field;
    /// nil keeps the receiver's value. The AVIO tuning (prefetch, chunk size,
    /// per-chunk read budget, retries) always rides through untouched so a caller
    /// can shrink find_stream_info on a slow remote source without disturbing the
    /// streaming reader.
    func withProbeBudget(probesize: Int64?, maxAnalyzeDuration: Int64?) -> DemuxerOpenProfile {
        var copy = self
        if let probesize { copy.probesize = probesize }
        if let maxAnalyzeDuration { copy.maxAnalyzeDuration = maxAnalyzeDuration }
        return copy
    }

    /// A copy of `self` carrying the sequential-origin declaration and its paired trusted
    /// duration (no-op when `sequential` is false and `declaredDuration` is nil), in the style
    /// of `withProbeBudget` so call sites can chain it onto their existing profile.
    func withSequentialOrigin(_ sequential: Bool, declaredDuration: Double?) -> DemuxerOpenProfile {
        var copy = self
        copy.avioSequentialOnly = sequential
        if let declaredDuration { copy.declaredDurationSeconds = declaredDuration }
        return copy
    }

    /// A copy of `self` carrying the host's held-connection request (#377), chainable in the style
    /// of `withSequentialOrigin` so a call site can add it to the profile it already built.
    func withHeldSourceConnection(_ held: Bool) -> DemuxerOpenProfile {
        var copy = self
        copy.avioHeldConnection = held
        return copy
    }

    /// A copy of `self` that does or does not read Matroska attachments (AE#956), chainable like
    /// `withHeldSourceConnection`.
    func skippingAttachments(_ skip: Bool = true) -> DemuxerOpenProfile {
        var copy = self
        copy.skipsAttachments = skip
        return copy
    }

    /// Open profile for the #79 wedged-restart fresh reopen (#93 residual). The 44 s device
    /// restart was find_stream_info re-paying the FULL playback probe budget (50 MB / 60 s)
    /// over an already-starved link, so the reopen shrinks the budget instead of skipping the
    /// pass. It must NOT set `skipStreamInfo`: without find_stream_info the video stream's
    /// reorder depth stays unresolved (codecpar.video_delay == 0) and FFmpeg's generic layer
    /// cannot reconstruct decode-order dts for matroska B-frame content. Packets then arrive
    /// with NOPTS or presentation-ordered (dts == pts, non-monotonic) dts, and the producer's
    /// dts repair telescopes sample durations or drops every reordered frame it cannot bump
    /// past the dts <= pts muxer invariant: sustained video judder after every wedge recovery
    /// while stream-copied audio stays clean (#93 post-recovery judder, device-traced 07-02).
    /// The bounded budget resolves video_delay from the first few packets (HEVC/H.264 parser
    /// reads it from SPS) at a small bounded read cost. Keeps the playback AVIO tuning for the
    /// sustained pump reads that follow.
    static let restartReopen: DemuxerOpenProfile = {
        var profile = playback.withProbeBudget(probesize: 4 * 1024 * 1024,
                                               maxAnalyzeDuration: 5 * 1_000_000)
        // Bound the open connection to comfortably above the 4 MB probe budget (header + probe +
        // margin for the AVIO buffer straddling the 4 MB boundary). The producer reconnects
        // open-ended at the seek target immediately after, so sustained reads are untouched.
        profile.boundedInitialFetch = 8 * 1024 * 1024
        profile.skipsAttachments = true
        profile.checksDecryptionKey = false
        return profile
    }()

    /// AE#1129: the reader that fetches a Matroska source's attachments once playback is up. It
    /// needs `avformat_open_input` only (the header and the Attachments element, found through the
    /// SeekHead wherever it sits), so the stream analysis is skipped. Keeps the playback AVIO tuning:
    /// the attachments are one sequential read of up to tens of megabytes.
    static let attachmentSideReader: DemuxerOpenProfile = {
        var profile = playback.asSideReader(label: "attachments")
        profile.skipStreamInfo = true
        profile.skipsAttachments = false
        profile.auditsRecordlessDolbyVision = false
        return profile
    }()

    /// Open profile for the embedded subtitle side-demuxer (#76, #87). `EmbeddedSubtitleDecoder`
    /// needs only `codec_id` / `codec_type` (carried in the container header / MPEG-TS PMT,
    /// resolved by `avformat_open_input` itself) and seeds bitmap (PGS/DVB/DVD) canvas dims
    /// from the source video size, so the `find_stream_info` chase after sparse, never-resolving
    /// subtitle streams is pure cost. Every PGS track keeps `has_codec_parameters` false to the
    /// budget cap (the #75 pattern), so even the #76 5 s ceiling is paid in full on a remote URL
    /// source, landing as a flat ~5 s startup stall when the track is selected at load (#87). So
    /// `skipStreamInfo` opts out of the chase entirely; the side reader runs a bounded find_stream_info
    /// on demand only if its target subtitle stream's codec is genuinely unresolved at open. The probe
    /// ceiling still bounds that fallback pass and honors an even tighter caller budget (#68). Keeps the
    /// playback AVIO tuning (prefetch, chunk size, per-chunk timeout): the reader does sustained paced
    /// reads, not a one-shot still fetch.
    static func subtitleSideDemuxer(callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?) -> DemuxerOpenProfile {
        let probeCeiling: Int64 = 4 * 1024 * 1024
        let analyzeCeiling: Int64 = 5 * 1_000_000
        let probesize = min(callerProbesize ?? probeCeiling, probeCeiling)
        let analyze = min(callerMaxAnalyzeDuration ?? analyzeCeiling, analyzeCeiling)
        var profile = playback.withProbeBudget(probesize: probesize, maxAnalyzeDuration: analyze)
            .asSideReader(label: "subs")
        profile.skipStreamInfo = true
        profile.skipsAttachments = true
        return profile
    }

    /// Open profile for the `LoadOptions.confirmAtmos` side demuxer (#214 follow-up). The pass needs only
    /// `codec_id` / `codec_type` on the audio streams, which `avformat_open_input` resolves from the
    /// container header (matroska CodecID, MP4 sample entry, MPEG-TS PMT), so `find_stream_info` would be
    /// pure cost on a remote source for a background enrichment nobody is waiting on. Keeps the playback
    /// AVIO tuning: the pass does sustained paced reads until it has enough audio packets, not a one-shot
    /// fetch, and `boundedInitialFetch` stays nil because reaching the audio in an interleaved UHD remux
    /// can span well past any header-sized bound.
    static func atmosConfirmationDemuxer(callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?)
        -> DemuxerOpenProfile {
        subtitleSideDemuxer(callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration)
    }

    /// Open profile for the AE#532 Dolby Vision record audit. Same shape and the same reasoning as the
    /// Atmos pass above: the audit wants packets, not stream info, and the sample entry the framing is
    /// read from is already resolved by `avformat_open_input`. It reaches its answer in the first video
    /// packet rather than deep in the interleave, so it is the cheaper of the two by construction.
    static func dolbyVisionRecordAuditDemuxer(callerProbesize: Int64?, callerMaxAnalyzeDuration: Int64?)
        -> DemuxerOpenProfile {
        subtitleSideDemuxer(callerProbesize: callerProbesize, callerMaxAnalyzeDuration: callerMaxAnalyzeDuration)
    }
}

/// AVFormatContext wrapper. HTTP(S) uses custom AVIO via URLSession (no built-in
/// network stack in FFmpegBuild); file:// uses FFmpeg's file protocol directly.
/// `readPacket()` and `seek()` serialized via `accessLock` for thread safety.
public final class Demuxer: @unchecked Sendable {
    private var formatContext: UnsafeMutablePointer<AVFormatContext>? {
        didSet {
            spanLatchLock.withLock { containerSpanLatch = nil; tailSpanRead = false }
            matroskaIndexedThrough = nil
            matroskaIndexHasHoles = false
        }
    }

    // Serializes formatContext access between readPacket() and seek();
    // concurrent access triggers assertion failures in matroskadec.c.
    private let accessLock = NSLock()
    /// AE#1236: the corrected container span of the current `formatContext` (see `containerSpanSeconds`),
    /// cleared whenever the context changes. Its own lock, because `duration` must not wait on `accessLock`.
    private let spanLatchLock = NSLock()
    private var containerSpanLatch: Double?
    /// Whether this context's tail was read for the span already, decided or not, so it is read once.
    private var tailSpanRead = false
    /// AE#1320: the last keyframe, in seconds, that a Matroska index reaches without a gap, latched before the
    /// first jump past it. nil until then. Guarded by `accessLock`, like `matroskaIndexHasHoles`.
    var matroskaIndexedThrough: Double?
    /// AE#1320: a jump put entries behind a gap, so a search past `matroskaIndexedThrough` can skip over it.
    var matroskaIndexHasHoles = false
    /// AE#1320: how long a seek to a keyframe reads for one. Past that it lands further back unchecked, and the
    /// caller reads up to the keyframe itself. A variable for the tests, which must not depend on the clock.
    var matroskaKeyframeReadSeconds = 3.0
    /// AE#1320: the video stream a seek landed on without a keyframe there. Its packets are dropped up to the next
    /// one, or up to the seek's target: libavformat does that only for a stream it does not parse, and H.264 is
    /// parsed. Guarded by `accessLock`.
    var dropsUntilKeyframe: (stream: Int32, target: Int64)?
    /// The caller holds a read deadline of its own over the seek, which a seek must not replace. Demux thread
    /// only, like the deadline itself.
    private(set) var callerArmedReadDeadline = false

    /// Audit DMX-11: `markClosed()` is the lock-free cross-thread abort, so it loads this reference
    /// while the demux thread may be clearing it in `close()` or a failed open. A leaf lock of its
    /// own (never `accessLock`, which `av_read_frame` holds for a whole network read) makes that
    /// load a retained snapshot instead of a race.
    private let providerLock = NSLock()
    /// AE#818: the URL error the source reader last recorded when the open gave up. Diagnostic data
    /// for a live start's give-up to name as its cause; nil when the open succeeded, failed for
    /// another reason, or the source is not an HTTP reader.
    private(set) var openTransportFailureCode: Int?
    /// Test seam: invoked with `Thread.isMainThread` whenever this `Demuxer` tears down a live
    /// `formatContext` or `avioProvider` (either in `close()` or when `probeStreams` unwinds).
    var onResourceTeardownForTesting: (@Sendable (_ onMainThread: Bool) -> Void)?
    /// An fMP4 source that says where its segments end, set at open when the `mp4` demuxer reads it.
    /// Read on the demux thread under `accessLock`; see `FragmentedLiveIndexTrim`.
    private weak var fragmentedSegmentSource: FragmentedSegmentBoundarySource?
    /// Test seam: whether the live index trim is armed for this source. Only a forward-only
    /// conforming reader arms it; the trim then resets the byte axis at a reported segment end.
    var isFragmentIndexTrimArmed: Bool { fragmentedSegmentSource != nil }
    /// How many times the `mp4` demuxer's index was dropped at a segment boundary. Diagnostics and tests.
    private(set) var fragmentIndexTrimCount = 0
    private var _avioProvider: AVIOProvider?
    var avioProvider: AVIOProvider? {
        get {
            providerLock.lock()
            defer { providerLock.unlock() }
            return _avioProvider
        }
        set {
            providerLock.lock()
            _avioProvider = newValue
            providerLock.unlock()
        }
    }

    /// Audit NET-110: the disc reader `openHTTP` builds for a remote disc image. The disc adapter's
    /// `ConcatIOReader.close()` is a no-op and the bridge does not own its reader, so this is the only
    /// owner left to end the reader's `URLSession`. Guarded by `providerLock`.
    private var _ownedSourceReader: IOReader?
    /// AE#859: the DASH open in flight, so `markClosed()` reaches its manifest fetch and the
    /// representation readers it has opened before any of them belongs to a provider. Guarded by
    /// `providerLock`.
    private var pendingDASHOpener: DASHSourceOpener?
    /// Audit DMX-201: the remote disc image's size probe, cancellable before any reader exists.
    private var pendingDiscOpen: HTTPDiscIOReader.OpenHandle?

    private func adoptOwnedSourceReader(_ reader: IOReader) {
        providerLock.lock()
        let previous = _ownedSourceReader
        _ownedSourceReader = reader
        providerLock.unlock()
        previous?.close()
    }

    private func releaseOwnedSourceReader() {
        providerLock.lock()
        let reader = _ownedSourceReader
        _ownedSourceReader = nil
        providerLock.unlock()
        reader?.close()
    }

    /// Audit DMX-102: unblocks the disc reader while `DiscReader.wrap` is still reading through it,
    /// before any provider exists for `markClosed()` to reach.
    private func cancelOwnedSourceReader() {
        providerLock.lock()
        let reader = _ownedSourceReader
        let dash = pendingDASHOpener
        let discOpen = pendingDiscOpen
        providerLock.unlock()
        reader?.cancel()
        dash?.cancel()
        discOpen?.cancel()
    }

    /// Audit HLS-2: `markClosed()` before the provider exists used to be a no-op, so a teardown
    /// that raced an in-flight open let it finish its connect and probe.
    private let closeRequestLock = NSLock()
    private var closeRequested = false
    var isCloseRequested: Bool { closeRequestLock.withLock { closeRequested } }
    #if DEBUG
    var isCloseRequestedForTesting: Bool { isCloseRequested }
    /// Whether an `av_read_frame` is running on this demuxer right now.
    var isReadInFlightForTesting: Bool { packetReadState.withLock { $0.inFlight } }
    /// Set when `markClosed()` found a read running, the abort the AE#1288 demux loop must never see.
    private let markedClosedDuringReadLock = OSAllocatedUnfairLock<Bool>(initialState: false)
    var markedClosedDuringReadForTesting: Bool { markedClosedDuringReadLock.withLock { $0 } }
    #endif
    private(set) var openProfile: DemuxerOpenProfile = .playback

    /// Audit NAT-7: the stream pointers `stream(at:)` hands out, copied out of `formatContext`
    /// under `accessLock`. MPEG-TS adds streams inside `av_read_frame`, which reallocates the
    /// `streams` array, so a caller on another thread must not index the live array while a read
    /// holds the lock. The `AVStream`s themselves live until `avformat_close_input`. Guarded by
    /// `streamTableLock`, a leaf lock; `streamTableSize` is its length, guarded by `accessLock`.
    ///
    /// Audit DMX-108: also the gate `withStream` and `close()` meet at. A caller inside
    /// `withStream` counts itself in `streamUsers`, and `close()` empties the table (so no new one
    /// can start) and waits for the count to reach zero before `avformat_close_input` frees the
    /// `AVStream`s. The condition is on the leaf lock, so the wait never holds `accessLock`'s
    /// network reads against anyone.
    private let streamTableLock = NSCondition()
    private var streamTable: [UnsafeMutablePointer<AVStream>] = []
    private var streamTableSize = 0
    private var streamUsers = 0

    /// Audit DMX-108: what the track accessors answer with when a read holds `accessLock`.
    /// MPEG-TS adds streams inside `av_read_frame`, which reallocates `streams`, so the accessors
    /// walk the live array only under the lock, and the lock can be held for a whole network read.
    /// An accessor that finds it busy answers from the last snapshot instead of waiting, the same
    /// contract NAT-7 gave `stream(at:)`. Guarded by `streamTableLock`.
    private struct TrackSnapshot {
        var videoStreamIndex: Int32 = -1
        var audioStreamIndex: Int32 = -1
        var firstAudioStreamIndexByType: Int32 = -1
        var audioTracks: [TrackInfo] = []
        var subtitleTracks: [TrackInfo] = []
        var subtitleStreamIndices: Set<Int32> = []
        var splitDisplaySetSubtitleStreamIndices: Set<Int32> = []
    }
    private var trackSnapshot = TrackSnapshot()

    /// The URL and headers this demuxer was opened from, kept for the recordless Dolby Vision audit's
    /// second open. nil for a custom reader (no second open to give) and for a live source.
    private var auditSource: (url: URL, headers: [String: String])?

    /// #409: rewrites the timestamps of an MP4 whose writer dropped the composition-offset table.
    /// Lives here rather than in a playback host so that every consumer of this demuxer (the fMP4
    /// producer, the segment plan, the software decoder, the still extractor) reads the same axis;
    /// a repair applied per host would have them disagree by the reorder delay. nil for every stream
    /// that is not the exact defect shape, which is decided once, on the first read.
    private var compositionRepair: (any H264TimestampRepairSession)?
    private var compositionRepairEvaluated = false
    /// Set by the probe on MPEG-TS: unnamed data streams stay at `AVDISCARD_ALL` for the whole session,
    /// including ones a later PMT version adds. (#1087)
    private var keepsUnnamedDataDiscarded = false

    /// Audit HLS-103: packets `peekPackets` read ahead of the cursor on a source that cannot rewind.
    /// They are already through everything `readPacket` does to a packet (the #409 repair, the
    /// timestamp bound), so `readPacket` hands them out first and as they are. Freed by a
    /// reposition and by `close()`. Guarded by `accessLock`.
    private var peekedPackets: [UnsafeMutablePointer<AVPacket>] = []

    /// How many packets the open-time checks hold back for playback.
    var heldPacketCount: Int {
        accessLock.lock()
        defer { accessLock.unlock() }
        return peekedPackets.count
    }

    /// One already requested key packet, not a read-ahead. Guarded by accessLock.
    private var packingSample: (index: Int32, receive: @Sendable ([UInt8]) -> Void)?

    /// #407: video streams whose PTS `+genpts` invented out of decode order, because the container
    /// carries none of its own. Cleared on the way out of `readPacketLocked` so the decoder's reorder
    /// owns the presentation axis. Decided once at open, see `armGeneratedPTSSuppression`.
    private var aviMPEG4CacheTimingStreams: Set<Int32> = []
    func usesAVIMPEG4CacheTiming(at index: Int32) -> Bool {
        streamTableLock.lock(); defer { streamTableLock.unlock() }
        return aviMPEG4CacheTimingStreams.contains(index)
    }
    private var generatedPTSStreams: Set<Int32> = []

    /// #112 round 11: whether `seekByteEstimate` has what it needs (a resolved byte size and a positive
    /// duration). The side reader caps the timestamp-seek attempt tight when this is true, because the
    /// verified estimate is a cheaper, bounded way to position on an index-less source.
    func canByteEstimate(knownDuration: Double) -> Bool {
        guard knownDuration > 0 else { return false }
        accessLock.lock()
        defer { accessLock.unlock() }
        return avioProvider?.resolvedByteSize != nil
    }

    /// The source's size in bytes as the reader resolved it, nil when the origin never said.
    var resolvedSourceByteSize: Int64? {
        accessLock.lock()
        defer { accessLock.unlock() }
        return avioProvider?.resolvedByteSize
    }

    /// Number of attached-picture (cover-art) streams reclassified to ATTACHMENT before
    /// stream-info probing on the most recent open. See `reclassifyAttachedPictures`. (#75)
    private(set) var attachedPictureStreamsReclassified: Int = 0

    /// Attachment streams the most recent open kept out of stream-info probing because the demuxer
    /// could not name their codec. See `parkUnnamedAttachments`. (AE#1129)
    private(set) var unnamedAttachmentsParked: Int = 0

    // Memory probe: compare against RSS growth; 0 for file:// sources.
    var avioBytesFetched: Int64 { avioProvider?.cumulativeBytesFetched ?? 0 }

    /// Measured throughput of recent source reads in bytes per second, or 0 when unavailable.
    var measuredBytesPerSecond: Double { avioProvider?.measuredBytesPerSecond ?? 0 }

    /// Source bytes already held ahead of the read position (`AVIOProvider.residentBytesAhead`).
    var residentBytesAhead: Int64 { avioProvider?.residentBytesAhead ?? 0 }

    // Forward-only custom sources report false.
    var isSourceSeekable: Bool { avioProvider?.isSeekable ?? true }

    /// True when the source carries its Dolby Vision enhancement layer as a stream of its own, a UHD Blu-ray clip's
    /// second PID (`BluRayDolbyVisionLayers`) or a second video track (`SeparateDolbyVisionLayers`): the video packets
    /// carry the RPU, folded in from the enhancement layer, but not the enhancement layer itself.
    private(set) var foldsBluRayDolbyVisionLayers = false

    /// Whether the enhancement layer can be joined into the video packets for the dual-layer route
    /// (`enableDolbyVisionEnhancementLayerJoin`): a split source whose enhancement layer is no larger than its base layer.
    var canJoinDolbyVisionEnhancementLayer: Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        return doviLayers != nil
    }

    /// True once `enableDolbyVisionEnhancementLayerJoin` switched the video packets from the folded RPU to the joined
    /// single-track unit.
    var joinsDolbyVisionEnhancementLayer: Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        return doviJoinsEnhancement
    }

    /// True when libavformat opened the source itself, which it does only for a local path
    /// (`openLocal`). Every network, disc and custom source is read through an `AVIOProvider`.
    /// A caller that only wants to spend disk to avoid a re-READ asks this: re-reading a local
    /// file costs a page-cache hit, so a second copy of it in the temporary directory buys nothing.
    var readsSourceDirectly: Bool { avioProvider == nil }

    /// Forwarded to the network reader (`AVIOReader.setRangeSizeCap`); a no-op for other providers.
    func capSourceRangeSize(_ bytes: Int?) {
        (avioProvider as? AVIOReader)?.setRangeSizeCap(bytes)
    }

    /// Shared source bytes: the next bytes this demuxer reads cost the link nothing (see
    /// `AVIOReader.nextReadIsShared`). False for every provider without a store.
    var nextSourceReadIsShared: Bool {
        (avioProvider as? AVIOReader)?.nextReadIsShared ?? false
    }

    /// Shared source bytes: run an index prewarm with store-only waits bounded as during the open
    /// (`AVIOReader.withBoundedStoreWaits`). Matroska parses its Cues at the first seek, from the tail,
    /// which a sequential playback reader reaches only after the whole file.
    @discardableResult
    func withBoundedSourceStoreWaits<T>(_ body: () throws -> T) rethrows -> T {
        guard let reader = avioProvider as? AVIOReader else { return try body() }
        return try reader.withBoundedStoreWaits(body)
    }

    /// Shared source bytes: end this side demuxer's request on the link while it waits for the video
    /// path (`AVIOReader.parkForLinkYield`). A no-op for every provider without a store.
    func parkSourceForLinkYield() {
        (avioProvider as? AVIOReader)?.parkForLinkYield()
    }

    /// Timestamp of last unplanned reconnect (drop/stall, not a seek).
    /// Live producer correlates with backward source-PTS reset to detect
    /// Jellyfin transcode respawn. See `AVIOReader.lastUnplannedReconnectAt`.
    var lastUnplannedSourceReconnectAt: Date? {
        (avioProvider as? AVIOReader)?.lastUnplannedReconnectAt
    }

    /// When the connection of a live source was last replaced. See `AVIOReader.liveConnectionReplacedAt`.
    var liveConnectionReplacedAt: Date? {
        (avioProvider as? AVIOReader)?.liveConnectionReplacedAt
    }

    /// #220: sliding-window snapshot of this demuxer's network reader, nil for disc / custom /
    /// file providers that have no window. Surfaced per demuxer (pump and subtitle side reader
    /// are separate readers against the same origin) in the periodic memprobe.
    var ioWindowDiagnostics: (windowBytes: Int, aheadBytes: Int, parked: Bool)? {
        (avioProvider as? AVIOReader)?.windowDiagnostics
    }

    /// Forwarded to the playback `AVIOReader` so source stall/reconnect transitions reach the engine (#85).
    /// `didSet` re-forwards so it works whether set before or after `open()`. Set only on the playback
    /// demuxer; the subtitle side-demuxer leaves it nil so its stalls never move `playbackPhase`. Disc /
    /// custom providers without an `AVIOReader` simply never emit.
    var onNetworkPhaseChanged: (@Sendable (ReaderNetworkPhase) -> Void)? {
        didSet { (avioProvider as? AVIOReader)?.onNetworkPhaseChanged = onNetworkPhaseChanged }
    }

    /// Passed to the source reader so a held connection can tell a parked producer from a paused
    /// viewer. Same provider the segment producer reads. `didSet` re-forwards for the same reason
    /// `onNetworkPhaseChanged` does: it may be set before or after `open()`.
    var playIntentProvider: (@Sendable () -> Bool)? {
        didSet { (avioProvider as? AVIOReader)?.playIntentProvider = playIntentProvider }
    }

    /// #361: emitted as each stage of `open()` finishes, so the engine can publish startup progress
    /// through the one stretch of a load a host cannot otherwise see. Called on whatever thread the
    /// open runs on (the playback open is detached off the main actor), never after `open()` returns.
    /// Set only on the playback probe demuxer; every other demuxer (side readers, still extraction)
    /// leaves it nil and emits nothing.
    var onOpenProgress: (@Sendable (DemuxerOpenStage) -> Void)?

    /// AE#678: when this open started and when each stage finished, for the one timing line an open
    /// emits. `#361`'s checkpoints carry the same boundaries to the host, but only as a ladder with no
    /// durations, and a downstream integrator had to guess whether the connect, the container or the
    /// stream analysis was the slow leg.
    private var openStartedAt: DispatchTime?
    private var openStageTimes: [DemuxerOpenStage: DispatchTime] = [:]

    private func beginOpenTiming() {
        openStartedAt = DispatchTime.now()
        openStageTimes = [:]
        probeReport = nil
    }

    private func reportOpenStage(_ stage: DemuxerOpenStage) {
        openStageTimes[stage] = DispatchTime.now()
        onOpenProgress?(stage)
        if stage == .streamsProbed { emitOpenTimings(outcome: nil) }
    }

    /// Stills and the subtitle side reader open far too often to narrate, and the latter skips the
    /// stream analysis the line exists to time.
    private var reportsOpenTimings: Bool {
        openProfile.readerLabel != DemuxerOpenProfile.stillExtraction.readerLabel && !openProfile.skipStreamInfo
    }

    private func emitOpenTimings(outcome: String?) {
        guard reportsOpenTimings, let start = openStartedAt else { return }
        openStartedAt = nil
        func ms(_ from: DispatchTime?, _ to: DispatchTime?) -> String {
            guard let from, let to, to.uptimeNanoseconds >= from.uptimeNanoseconds else { return "-" }
            return "\((to.uptimeNanoseconds - from.uptimeNanoseconds) / 1_000_000)ms"
        }
        let source = openStageTimes[.sourceOpened]
        let container = openStageTimes[.containerOpened]
        let probed = openStageTimes[.streamsProbed] ?? (outcome == nil ? nil : DispatchTime.now())
        let streams = formatContext.map { Int($0.pointee.nb_streams) } ?? 0
        EngineLog.emit(
            "[Demuxer] open timings (\(openProfile.readerLabel)): connect \(ms(start, source)), "
            + "open_input \(ms(source ?? start, container)), find_stream_info \(ms(container, probed)), "
            + "total \(ms(start, probed)); \(streams) stream(s), probesize \(openProfile.probesize / 1_048_576) MiB, "
            + "analyzeduration \(openProfile.maxAnalyzeDuration / 1_000_000) s"
            + (probeReport.map { "; \($0.logFields)" } ?? "")
            + (outcome.map { "; \($0)" } ?? ""),
            category: .demux
        )
    }

    // MARK: - Disc titles / chapters (#67)

    private(set) var discTitles: [DiscTitle] = []
    private(set) var selectedDiscTitleIndex: Int = 0
    /// Blu-ray: the playlists the title list leaves out, and why (AE#1255). Nil for DVD and non-disc sources.
    private(set) var discPlaylistInventory: DiscPlaylistInventory?

    /// Language codes the selected disc title declares for its elementary streams, keyed by `AVStream.id`
    /// (MPEG-TS PID on Blu-ray, MPEG-PS stream / substream id on DVD). Neither disc format repeats the
    /// language inside the stream, so `trackInfo` backfills undetermined tracks from this; empty for every
    /// non-disc source, where it is a no-op (#527).
    private(set) var discStreamLanguages: [Int: String] = [:]
    /// #651: the selected DVD title's declared subpicture substream ids, created before the probe.
    private var discSubpictureStreamIDs: [Int]?
    /// #651: one assembler per stream `declareDiscSubpictureStreams` created, keyed by stream index.
    /// Those streams have no libavformat parser, so their fragments are joined here. Under `accessLock`.
    private var subpictureAssemblers: [Int32: DVDSubpictureAssembler] = [:]
    /// A split source's two Dolby Vision layers (a UHD Blu-ray clip's PIDs, or a file's two tracks), folded or joined
    /// into one Profile 7 stream as they are read (`SeparateDolbyVisionLayers`); nil for every other source.
    private var doviLayers: SeparateDolbyVisionLayers?
    /// How each layer's packets frame their NAL units, and the enhancement layer's own parameter sets.
    private var doviBaseFraming: VideoNALFraming = .annexB
    private var doviEnhancementFraming: VideoNALFraming = .annexB
    private var doviEnhancementParameterSets: [[UInt8]] = []
    /// The dual-layer route joins the enhancement layer into the packets instead of folding in its RPUs.
    private var doviJoinsEnhancement = false
    /// The base layer's own Annex-B record, kept while the join replaces it with an hvcC.
    private var doviOriginalBaseExtradata: [UInt8]?
    private var doviJoin = DolbyVisionLayerJoin<UnsafeMutablePointer<AVPacket>>()
    /// The next joined unit is the first after a (re)start of the join: the enhancement layer's parameter sets go in.
    private var doviJoinNeedsParameterSets = true
    /// Base-layer packets waiting for the enhancement-layer unit with their PTS, and RPUs that came before their
    /// picture. The enhancement unit usually follows its base unit, sometimes a picture or two later.
    private var doviPairing = DolbyVisionLayerPairing<UnsafeMutablePointer<AVPacket>>(
        tolerance: DolbyVisionLayerJoin<UnsafeMutablePointer<AVPacket>>.timeToleranceMicros)
    /// Base-layer pictures that went out without an RPU (no matching enhancement unit), for the log.
    private var doviUnpairedBase = 0

    /// Per-clip presentation-offset spans for a selected multi-clip Blu-ray title (empty otherwise). When
    /// non-empty, `readPacket` and `indexedKeyframes` fold each clip's timestamps onto one contiguous
    /// timeline so the playhead does not leap at clip boundaries (AE#105). Guarded by `accessLock`.
    private var clipTimeline: [ClipSpan] = []
    /// Last clip index resolved from a packet byte position; reused when a packet reports pos < 0
    /// (reads are sequential, so the clip only advances). Guarded by `accessLock`.
    private var lastClipIndex: Int = 0
    /// Clip index of the previous packet READ (not the pos<0 fallback), reset to -1 on adopt and on seek.
    /// A clip's observed base is only trusted on a clean forward crossing (`idx == lastReadClipIdx + 1`),
    /// so a seek landing mid-clip cannot mis-anchor that clip's fold offset. AE#105.
    private var lastReadClipIdx: Int = -1
    /// The selected Blu-ray title's EP-map seek table, when every clip has one: a seek then goes to the
    /// keyframe's byte instead of searching by timestamp (`seekByDiscTableLocked`). Under `accessLock`.
    private var discSeekTable: DiscSeekTable?
    /// Observed raw STC base (seconds) of clip 0's first read packet. The fold anchors every clip to this so
    /// the folded timeline stays in clip 0's raw domain (the producer gate then zero-bases it). NaN until the
    /// first packet is read. Guarded by `accessLock`. AE#105.
    private var clipBase0Sec: Double = .nan
    /// Per-clip fold offset actually applied to packets (seconds), resolved from the clip's OBSERVED raw base
    /// the first time it is read and cached (stable across seeks). NaN = not yet resolved. Guarded by
    /// `accessLock`. AE#105.
    private var clipResolvedShiftSec: [Double] = []
    /// The selected DVD title is folded by cell (`DiscReader.dvdCellTimeline`): each cell's timestamp base
    /// comes from its navigation packs (`adoptDVDNav`). Under `accessLock`.
    private var dvdCellFold = false
    /// The selected DVD title's time map: a seek goes to the VOBU's byte (`seekByDVDTimeMapLocked`).
    private var dvdTimeMap: DVDTimeMap?
    /// AE#105 diag: last clip index we logged a boundary crossing for, and the last folded PTS
    /// (seconds) seen, so a crossing can print the true raw jump against the applied offset.
    private var diagLastLoggedClipIndex: Int = -1
    private var diagPrevFoldedSec: Double = .nan

    private func adoptDiscInfo(_ info: DiscInfo) {
        discTitles = info.titles
        selectedDiscTitleIndex = info.selectedTitleIndex
        discPlaylistInventory = info.playlistInventory
        discStreamLanguages = info.selectedTitle?.streamLanguages ?? [:]
        discSubpictureStreamIDs = info.selectedTitle?.dvdSubpictureStreamIDs
        clipTimeline = info.clipTimeline
        discSeekTable = info.seekTable
        dvdTimeMap = info.dvdTimeMap
        dvdCellFold = info.formatHint == "mpeg" && !info.clipTimeline.isEmpty
        lastClipIndex = 0
        lastReadClipIdx = -1
        clipBase0Sec = .nan
        clipResolvedShiftSec = info.clipTimeline.isEmpty
            ? []
            : [0] + Array(repeating: Double.nan, count: info.clipTimeline.count - 1)
        diagLastLoggedClipIndex = -1
        diagPrevFoldedSec = .nan
    }

    /// Predicted (MPLS-derived) seconds to subtract from a raw timestamp/index entry at byte position `pos`.
    /// Used only by `normalizedTimestamp` for the keyframe-index hint; actual packet folding uses the
    /// OBSERVED offset in `readPacket`. 0 when normalization is off or `pos` is in clip 0. Under `accessLock`.
    private func clipSubtractSeconds(forPos pos: Int64) -> Double {
        guard !clipTimeline.isEmpty else { return 0 }
        let idx = ClipSpan.index(forPos: pos, in: clipTimeline, fallback: lastClipIndex)
        lastClipIndex = idx
        return clipTimeline[idx].predictedShiftSec
    }

    /// Fold a raw timestamp onto the contiguous presentation timeline given its byte position and time base.
    /// Must be called under `accessLock`.
    private func normalizedTimestamp(_ ts: Int64, pos: Int64, timeBase: AVRational) -> Int64? {
        guard ts != Int64.min, !clipTimeline.isEmpty else { return ts }
        return Self.foldedIndexTimestamp(ts, subtractSeconds: clipSubtractSeconds(forPos: pos), timeBase: timeBase)
    }

    /// The AE#105 fold of one index entry, nil when the shift or the result leaves the tick range. The
    /// shift comes from the disc's own playlist, and a wrapped entry is worse than a missing one: the
    /// plan built from it lands wherever the wrap put it (audit HLS-102).
    static func foldedIndexTimestamp(_ ts: Int64, subtractSeconds sub: Double, timeBase: AVRational) -> Int64? {
        guard sub != 0, timeBase.num > 0, timeBase.den > 0 else { return ts }
        let subTicks = (sub * Double(timeBase.den) / Double(timeBase.num)).rounded()
        guard subTicks.isFinite, abs(subTicks) < Self.maxPlausibleIndexTicks else { return nil }
        let (folded, overflow) = ts.subtractingReportingOverflow(Int64(subTicks))
        return overflow ? nil : folded
    }

    /// The #409 decode-ladder offset applied to one index entry, nil on overflow (audit HLS-102).
    static func offsetIndexTimestamp(_ ts: Int64, by offset: Int64?) -> Int64? {
        guard let offset else { return ts }
        let (placed, overflow) = ts.addingReportingOverflow(offset)
        return overflow ? nil : placed
    }

    /// Whether an index entry can be a real position (audit HLS-102), by the same rule the packet
    /// funnel applies (`SourceTimestampBounds.plausible(_:timeBase:)`). libavformat rejects only NOPTS
    /// and the relative-timestamp band near `Int64.max`; entries near `Int64.min` and just below the
    /// band reach the plan builders otherwise.
    static func isPlausibleIndexTimestamp(_ ts: Int64, timeBase: AVRational) -> Bool {
        guard timeBase.num > 0, timeBase.den > 0 else { return false }
        return SourceTimestampBounds.plausible(ts, timeBase: timeBase) != Int64.min
    }

    static let maxPlausibleIndexTicks = Double(SourceTimestampBounds.demuxedMagnitude)

    /// Seconds as ticks on `timeBase`, nil unless the result is finite and under 2^62 ticks (audit
    /// DMX-113, BIT-105). This is where every seconds-based reposition becomes an integer, and
    /// `Int64(_:)` traps on NaN, infinity and anything past `Int64`; every caller already treats a
    /// failed seek as one. Truncates like the plain conversion it replaces.
    nonisolated static func ticks(forSeconds seconds: Double, timeBase: AVRational) -> Int64? {
        guard timeBase.num > 0, timeBase.den > 0 else { return nil }
        let ticks = seconds * Double(timeBase.den) / Double(timeBase.num)
        guard ticks.isFinite, abs(ticks) < maxPlausibleIndexTicks else { return nil }
        return Int64(ticks)
    }

    nonisolated static let avTimeBase = AVRational(num: 1, den: AV_TIME_BASE)

    /// True once a disc structure (BD/DVD/UDF) was recognized at open. Disc sources concat
    /// MPEG-TS / VOB clips and have no EOF cue index, so the MKV cue-index prewarm seek is
    /// useless there and a cold mid-disc range read is expensive on a remote ISO (#76).
    var isDiscSource: Bool { !discTitles.isEmpty }

    /// The disc's titles mapped to the public model (empty for non-disc sources).
    func discTitleInfos() -> [TitleInfo] { discTitles.map { $0.titleInfo() } }
    /// Chapters of the currently selected title (empty until BD/DVD chapters are populated).
    func discChapterInfos() -> [ChapterInfo] { discTitles.chapterInfos(selectedIndex: selectedDiscTitleIndex) }
    /// The id of the selected title, or nil for a non-disc source.
    var selectedDiscTitleID: Int? {
        discTitles.indices.contains(selectedDiscTitleIndex) ? discTitles[selectedDiscTitleIndex].id : nil
    }

    /// Authoritative playlist/IFO duration of the selected disc title, or nil when there is no disc
    /// title or its duration is unparsed (ticks 0). This is trusted over FFmpeg's container estimate
    /// (see `duration`).
    var selectedDiscTitleDurationSeconds: Double? {
        guard discTitles.indices.contains(selectedDiscTitleIndex) else { return nil }
        let ticks = discTitles[selectedDiscTitleIndex].durationTicks
        return ticks > 0 ? Double(ticks) / discTickRate : nil
    }

    /// Pick the trustworthy duration for a disc-backed source. FFmpeg's mpegts estimate over
    /// concatenated multi-clip Blu-ray m2ts with discontinuous PTS is unreliable (AE#105: a 42s title
    /// probed as 25.5h, a 35s title as 5s), so the MPLS/IFO playlist duration wins whenever it is
    /// present (> 0). Non-disc sources (`discTitle == nil`) keep the container estimate verbatim.
    static func effectiveDurationSeconds(discTitle: Double?, container: Double) -> Double {
        if let discTitle, discTitle > 0 { return discTitle }
        return container
    }

    /// Full duration-precedence chain: a caller-declared duration
    /// (`DemuxerOpenProfile.declaredDurationSeconds`, the sequential-origin pair) outranks
    /// everything - the non-seekable pb ran no tail estimate, so the container value is 0 or
    /// garbage from fabricated range data - then a custom time-seekable reader's own duration,
    /// then the disc/container resolution above.
    ///
    /// The result is clamped to `[0, MediaDurationCeiling.seconds]` (audit HLS-102): a corrupt header
    /// can state about 9.2e12 s, which the segment plan turned into a trapping tick conversion or a
    /// multi-terabyte reservation. Clamped rather than zeroed, so a slightly broken header still plays.
    static func effectiveDurationSeconds(
        declared: Double?, readerDuration: Double?, discTitle: Double?, container: Double
    ) -> Double {
        let resolved: Double
        if let declared, declared > 0 {
            resolved = declared
        } else if let readerDuration, readerDuration > 0 {
            resolved = readerDuration
        } else {
            resolved = effectiveDurationSeconds(discTitle: discTitle, container: container)
        }
        guard resolved.isFinite, resolved > 0 else { return 0 }
        return min(resolved, MediaDurationCeiling.seconds)
    }

    /// Open a media URL and probe its streams.
    /// - Parameters:
    ///   - extraHeaders: Attached to every HTTP request (ignored for file:// URLs, except a `.mpd`
    ///     file's representation requests).
    ///   - isLive: Suppresses EOF synthesis and surfaces terminal error on reconnect cap.
    func open(url: URL, extraHeaders: [String: String] = [:], profile: DemuxerOpenProfile = .playback, isLive: Bool = false, selectTitleID: Int? = nil, selectPlaylist: String? = nil) throws {
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        self.openProfile = profile
        beginOpenTiming()
        self.auditSource = isLive ? nil : (url, extraHeaders)
        let isHTTP = ["http", "https"].contains(url.scheme?.lowercased() ?? "")

        if isHTTP {
            try openHTTP(url: url, extraHeaders: extraHeaders, isLive: isLive, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist)
        } else if !isLive, Self.isLocalDASHManifest(url) {
            // AE#1181: a manifest the host wrote to a file. FFmpeg has no DASH demuxer, so it takes
            // the same opener as a remote one; only the manifest read differs.
            try openDASH(manifestURL: url, extraHeaders: extraHeaders)
        } else {
            // Route a local DVD ISO through the disc adapter (FileIOReader keeps it
            // out of RAM). Falls back to the normal local open when not a disc.
            if url.isFileURL, let fileReader = FileIOReader(url: url),
               let discInfo = try DiscReader.wrap(fileReader, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist,
                                                  cacheKey: url.absoluteString) {
                adoptDiscInfo(discInfo)
                auditSource = nil
                let bridge = CustomIOReaderBridge(reader: discInfo.reader)
                let inputFormat = av_find_input_format(discInfo.formatHint)
                try openWithProvider(bridge, inputFormat: inputFormat, isLive: isLive)
                return
            }
            try openLocal(url: url)
        }
    }

    // MARK: - Open Strategies

    private func openLocal(url: URL) throws {
        var ctx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        guard let allocated = ctx else {
            throw DemuxerError.openFailed(code: -1)
        }
        applyProbeBudget(allocated)

        let urlString = url.isFileURL ? url.path : url.absoluteString
        var opts: OpaquePointer? = nil
        Self.applyDemuxerOptions(&opts, skipAttachments: openProfile.skipsAttachments,
                                 decryption: openProfile.decryption)
        let ret = avformat_open_input(&ctx, urlString, nil, &opts)
        av_dict_free(&opts)
        guard ret == 0, let openedCtx = ctx else {
            throw DemuxerError.openFailed(code: ret)
        }
        formatContext = openedCtx
        // #361: a local file has no connection to come up, so the source stage is credited by this
        // one rather than reported separately.
        reportOpenStage(.containerOpened)

        do {
            try probeStreams(openedCtx)
            try refuseEncryptedSamplesWithoutKey(openedCtx)
            try refuseKeysThatDoNotDecrypt(openedCtx)
        } catch {
            var closingCtx: UnsafeMutablePointer<AVFormatContext>? = openedCtx
            avformat_close_input(&closingCtx)
            formatContext = nil
            onResourceTeardownForTesting?(Thread.isMainThread)
            throw error
        }
        accessLock.lock()
        refreshStreamTableLocked()
        accessLock.unlock()
        reportOpenStage(.streamsProbed)
        promoteAlternativeTransferHLG()
        applyUntaggedVideoColor()
        applyStandardDefinitionColor()
        applyStandardGamutTransfer()
    }

    /// Open a custom `IOReader` source. `formatHint` disambiguates probing when
    /// no filename is available. `isLive` suppresses SEEK_END that latches EOF
    /// on forward-only readers (38ad60b). AetherEngine#36: DiscReader adapts
    /// DVD/BD ISOs to VOB/MPEGTS concat streams unless the reader opts out via
    /// `discImageProbeEnabled`. A `DiscDirectoryReader` is a disc whatever that flag
    /// says (AE#1028): the flag gates signature reads, and a folder has no bytes to read.
    func open(reader: IOReader, formatHint: String? = nil, profile: DemuxerOpenProfile = .playback, isLive: Bool = false, selectTitleID: Int? = nil, selectPlaylist: String? = nil, discCacheKey: String? = nil) throws {
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        self.openProfile = profile
        beginOpenTiming()
        self.auditSource = nil
        // A controlled probe hands the folder in behind its counting wrapper, which hides the conformance.
        let counted = reader as? ProbeIOReader
        let scan = counted.flatMap { probe in probe.discDirectory.map { probe.countingScan(of: $0) } }
        let folder: DiscDirectoryReader? = scan ?? reader as? DiscDirectoryReader
        let wrapped = try (folder ?? (reader.discImageProbeEnabled ? reader : nil)).flatMap {
            try DiscReader.wrap($0, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist, cacheKey: discCacheKey)
        }
        scan?.endScan()
        if let discInfo = wrapped {
            adoptDiscInfo(discInfo)
            var stream = discInfo.reader
            if folder != nil {
                // The folder's clips are files of their own, opened behind the wrapper: count them
                // here, and own their reader, since neither the bridge nor the host closes it.
                adoptOwnedSourceReader(discInfo.reader)
                if let counted { stream = counted.counting(discInfo.reader) }
            }
            let bridge = CustomIOReaderBridge(reader: stream, preservesSourcePosition: isLive)
            let inputFormat = av_find_input_format(discInfo.formatHint)
            do {
                try openWithProvider(bridge, inputFormat: inputFormat, isLive: isLive)
            } catch {
                if folder != nil { releaseOwnedSourceReader() }
                throw error
            }
            return
        }
        // A live HLS ingest knows its own carriage (MPEG-TS, packed audio or fMP4) once its first
        // segment is in, before the first byte reaches this open; its answer wins over the caller's
        // hint, which the engine's own reroutes and existing hosts pass as "mpegts".
        let source = (reader as? ProbeIOReader)?.wrappedReader ?? reader
        var hint = formatHint
        liveIngest = source as? LiveIngestSourceInfo
        if let ingest = source as? LiveIngestSourceInfo,
           let resolved = ingest.resolveSegmentFormatHint(abortingWhen: { self.isCloseRequested }) {
            if resolved != formatHint {
                EngineLog.emit("[Demuxer] live ingest names its own demuxer: \(resolved) (hint was \(formatHint ?? "nil"))",
                               category: .demux)
            }
            hint = resolved
        }
        // The `mp4` demuxer treats a source FFmpeg thinks is seekable as a file: it skips every `mdat`
        // to read the next `moof` and so reads a live stream to its end before the first packet.
        let declaresForwardOnly = hint == "mp4" && source is FragmentedSegmentBoundarySource
        let bridge = CustomIOReaderBridge(reader: reader, preservesSourcePosition: isLive,
                                          declaresForwardOnly: declaresForwardOnly)
        let inputFormat: UnsafePointer<AVInputFormat>? = hint.flatMap { av_find_input_format($0) }
        // A close during that wait had no provider to cancel; it ends the open here, as it would have
        // ended a read.
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        try openWithProvider(bridge, inputFormat: inputFormat, isLive: isLive)
        // The live index trim resets the demuxer's byte axis at a reported segment end, which is only
        // sound when the reader refused the open probe and can never be repositioned. A conforming
        // reader that seeks (a DVR spool, or one class used for VOD and live) keeps its real byte
        // axis, so the trim stays off for it.
        if let fragmented = source as? FragmentedSegmentBoundarySource, !bridge.isSeekable,
           isFragmentedMP4Container {
            fragmentedSegmentSource = fragmented
        }
    }

    /// A remote disc image (ISO 9660 / UDF / BDMV) by URL extension, or an extensionless URL this
    /// process already recognized as one from its `Content-Type` or volume signature (AE#860). Gates the HTTP disc-adapter
    /// path so a normal media URL keeps the optimized streaming AVIOReader open with no probe cost.
    static func isDiscImageURL(_ url: URL) -> Bool {
        ["iso", "img", "udf"].contains(url.pathExtension.lowercased())
            || DiscImageMediaType.isKnownDiscImage(url)
    }

    private func openHTTP(url: URL, extraHeaders: [String: String], isLive: Bool = false, selectTitleID: Int? = nil,
                          selectPlaylist: String? = nil) throws {
        // A remote disc image goes through the same disc adapter as a local ISO (a raw .iso handed
        // straight to libavformat fails to probe; it is a filesystem, not a media container, #64).
        // Gated on the disc-image extension so normal media URLs skip the range-probe entirely; if
        // the source is not a recognizable disc, fall through to the streaming reader.
        if !isLive, Self.isDASHManifestURL(url) {
            try openDASH(manifestURL: url, extraHeaders: extraHeaders)
            return
        }
        let triedDisc = !isLive && Self.isDiscImageURL(url)
        if triedDisc {
            if try openHTTPDiscImage(url: url, extraHeaders: extraHeaders, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist) { return }
            DiscImageMediaType.forgetDiscImage(url)
        }
        do {
            try openHTTPStream(url: url, extraHeaders: extraHeaders, isLive: isLive,
                               routesDiscMediaType: !isLive && !triedDisc)
        } catch AVIOReaderError.discImageMediaType {
            // AE#860: an extensionless URL whose opening response declared a disc image, or served
            // `application/octet-stream` over a volume signature at sector 16. Either is only a hint;
            // the disc readers confirm it, and a body that is no disc streams as before.
            EngineLog.emit("[Demuxer] AE#860: the source declared a disc image type or carries a volume signature; trying the disc adapter", category: .demux)
            // A hint is no promise of a filesystem: a structure that does not parse falls back the
            // same way as none at all, where an `.iso` URL reports it.
            let openedDisc: Bool
            do {
                openedDisc = try openHTTPDiscImage(url: url, extraHeaders: extraHeaders, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist)
            } catch let error as DiscError {
                EngineLog.emit("[Demuxer] AE#860: \(error) behind the hint", category: .demux)
                openedDisc = false
            }
            if openedDisc {
                DiscImageMediaType.noteDiscImage(url)
                return
            }
            EngineLog.emit("[Demuxer] AE#860: no disc structure behind the hint; opening it as ordinary media", category: .demux)
            try openHTTPStream(url: url, extraHeaders: extraHeaders, isLive: isLive, routesDiscMediaType: false)
        }
    }

    /// Opens `url` through the disc adapter. False when the source is unreachable or is not a
    /// recognizable disc, in which case any warm is back in the store for the streaming reader.
    private func openHTTPDiscImage(url: URL, extraHeaders: [String: String], selectTitleID: Int?,
                                   selectPlaylist: String?) throws -> Bool {
        let warm = HTTPDiscIOReader.takePrewarm(for: url, extraHeaders: extraHeaders)
        // Registered before the probe, and the close flag read after it: markClosed() sets the flag and
        // then cancels, so whichever side runs second still stops the open (audit DMX-201).
        let openHandle = HTTPDiscIOReader.OpenHandle()
        providerLock.lock()
        pendingDiscOpen = openHandle
        providerLock.unlock()
        defer {
            providerLock.lock()
            pendingDiscOpen = nil
            providerLock.unlock()
        }
        if isCloseRequested {
            if let warm { SourcePrewarmStore.shared.store(warm, for: url) }
            throw DemuxerError.openFailed(code: -1)
        }
        let opened: HTTPDiscIOReader?
        do {
            opened = try HTTPDiscIOReader.open(url: url, extraHeaders: extraHeaders, prewarmed: warm,
                                               handle: openHandle)
        } catch {
            if isCloseRequested, let warm { SourcePrewarmStore.shared.store(warm, for: url) }
            throw error
        }
        if opened == nil, isCloseRequested {
            if let warm { SourcePrewarmStore.shared.store(warm, for: url) }
            throw DemuxerError.openFailed(code: -1)
        }
        if let discReader = opened {
            adoptOwnedSourceReader(discReader)
            if isCloseRequested {
                releaseOwnedSourceReader()
                throw DemuxerError.openFailed(code: -1)
            }
            let discInfo: DiscInfo?
            do {
                discInfo = try DiscReader.wrap(discReader, selectTitleID: selectTitleID, selectPlaylist: selectPlaylist,
                                               cacheKey: url.absoluteString)
            } catch {
                releaseOwnedSourceReader()
                if let warm { SourcePrewarmStore.shared.store(warm, for: url) }
                throw error
            }
            if let discInfo {
                adoptDiscInfo(discInfo)
                auditSource = nil
                let bridge = CustomIOReaderBridge(reader: discInfo.reader)
                let inputFormat = av_find_input_format(discInfo.formatHint)
                do {
                    try openWithProvider(bridge, inputFormat: inputFormat, isLive: false)
                } catch {
                    releaseOwnedSourceReader()
                    throw error
                }
                return true
            }
            releaseOwnedSourceReader()
        }
        // Not a disc: hand the warm back so the streaming reader adopts it (#647).
        if let warm { SourcePrewarmStore.shared.store(warm, for: url) }
        return false
    }

    private func openHTTPStream(url: URL, extraHeaders: [String: String], isLive: Bool, routesDiscMediaType: Bool) throws {
        let reader = AVIOReader(
            url: url,
            extraHeaders: extraHeaders,
            label: openProfile.readerLabel,
            chunkSize: openProfile.avioChunkSize,
            prefetchEnabled: openProfile.avioPrefetch,
            isLive: isLive,
            chunkRequestTimeout: openProfile.avioRequestTimeout,
            chunkMaxRetries: openProfile.avioMaxRetries,
            boundedInitialFetch: openProfile.boundedInitialFetch,
            startPosition: openProfile.startPosition,
            sequentialOnly: openProfile.avioSequentialOnly,
            detourBlockCap: openProfile.avioDetourBlockCap,
            tailPrefetchBytes: openProfile.avioTailPrefetchBytes,
            heldConnection: openProfile.avioHeldConnection,
            sourceOpenPolicy: openProfile.sourceOpenPolicy,
            requestHeaderStore: openProfile.requestHeaders,
            diagnosticContext: openProfile.diagnosticContext,
            routesDiscMediaType: routesDiscMediaType,
            liveReopenURL: isLive ? openProfile.liveReopenURL : nil,
            sourceByteStore: openProfile.sourceByteStore,
            storePriority: openProfile.sourceStorePriority
        )
        reader.onNetworkPhaseChanged = onNetworkPhaseChanged
        reader.playIntentProvider = playIntentProvider
        do {
            try openWithProvider(reader, isLive: isLive)
        } catch AVIOReaderError.dashManifest {
            try openDASH(manifestURL: url, extraHeaders: extraHeaders)
        }
    }

    /// AE#859: an MPEG-DASH manifest by URL extension, opened as DASH without a first look at the body.
    /// Remote, or a local file the host wrote (AE#1181).
    static func isDASHManifestURL(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "mpd"
    }

    /// AE#1181: an MPD the host wrote to a local file. Its media is remote, so it is no local media
    /// file: it never goes to `FileIOReader` and counts as a remote source for stills.
    static func isLocalDASHManifest(_ url: URL) -> Bool {
        url.isFileURL && isDASHManifestURL(url)
    }

    /// AE#859: opens an on-demand DASH manifest as the fragmented MP4 `DASHSourceOpener` lays it out.
    /// The reader is engine-owned the way the remote disc reader is: the bridge does not own it, so it
    /// is adopted here and closed with the demuxer.
    private func openDASH(manifestURL url: URL, extraHeaders: [String: String]) throws {
        let opener = DASHSourceOpener(manifestURL: url, headers: extraHeaders,
                                      requestTimeout: max(openProfile.avioRequestTimeout, 10),
                                      fetchesAhead: openProfile.avioPrefetch)
        providerLock.lock()
        pendingDASHOpener = opener
        providerLock.unlock()
        defer {
            providerLock.lock()
            pendingDASHOpener = nil
            providerLock.unlock()
        }
        if isCloseRequested { throw DemuxerError.openFailed(code: -1) }
        let reader = try opener.open()
        adoptOwnedSourceReader(reader)
        if isCloseRequested {
            releaseOwnedSourceReader()
            throw DemuxerError.openFailed(code: -1)
        }
        // The Dolby Vision record audit re-reads the source URL as a media file, which an MPD is not.
        auditSource = nil
        let bridge = CustomIOReaderBridge(reader: reader)
        do {
            try openWithProvider(bridge, inputFormat: av_find_input_format("mp4"), isLive: false)
        } catch {
            releaseOwnedSourceReader()
            throw error
        }
    }

    /// A provider that connected (or tried to) for an open that is not going to finish.
    private func abandonProvider(_ provider: AVIOProvider) {
        provider.markClosed()
        provider.close()
        avioProvider = nil
    }

    /// Common AVIO open path. `inputFormat` forces a demuxer (custom sources with
    /// a format hint). `isLive` suppresses duration-estimate SEEK_END that latches
    /// EOF on unknown-length live sources.
    private func openWithProvider(
        _ provider: AVIOProvider,
        inputFormat: UnsafePointer<AVInputFormat>? = nil,
        isLive: Bool = false
    ) throws {
        // Audit DMX-102: the provider is published BEFORE it connects, under the same lock that
        // decides "already closed", so a `markClosed()` that lands during the connect (up to 15 s on
        // a live source, longer for a remote disc probe) reaches the provider instead of finding
        // nothing and leaving the open holding its origin slot.
        closeRequestLock.lock()
        let closedBeforeConnect = closeRequested
        if !closedBeforeConnect { avioProvider = provider }
        closeRequestLock.unlock()
        if closedBeforeConnect { throw DemuxerError.openFailed(code: -1) }
        do {
            try provider.open()
        } catch {
            openTransportFailureCode = (provider as? AVIOReader)?.lastTransportFailureCode
            abandonProvider(provider)
            throw error
        }
        if isCloseRequested {
            abandonProvider(provider)
            throw DemuxerError.openFailed(code: -1)
        }
        openedAtSeconds = timeSeekableReader?.prepareForOpen() ?? 0
        reportOpenStage(.sourceOpened)   // #361

        // AE#460 follow-up: a live source rebuilt on a RETAINED reader resumes where that reader
        // is, not at the host's base. A fresh AVIOContext starts its byte axis at 0 regardless, so
        // without this the rebuild reads the spool from the beginning: the playhead jumps back to
        // the join and the host is asked to re-deliver every byte it has already delivered
        // (measured on `customio --live`: playhead 41.5 s -> 1.9 s, 15 MB re-read). Aligning the
        // axis to the cursor makes the rebuild the edge rejoin the live contract already promises
        // on the URL branch. A first open has the cursor at 0 and takes no action; a reader that
        // will not report its position keeps the old behaviour and says so.
        switch LiveReopenAlignment.decision(
            isLive: isLive,
            isSeekable: provider.isSeekable,
            sourceSurvivesReopen: provider.sourceSurvivesReopen,
            currentSourceOffset: provider.currentSourceOffset
        ) {
        case .alignTo(let offset):
            let landed = avio_seek(provider.context, offset, SEEK_SET)
            // AE#460 round 3: the seek's own return says the reader ACCEPTED it, never that the
            // reader stayed put, so the reader is asked once more where it is. Aligning the axis
            // round-trips the reported cursor back through the host's `SEEK_SET`, which only leaves
            // the source untouched while its position report and its `SEEK_SET` argument are on the
            // same axis. One extra host callback, on live reopens only.
            switch LiveReopenAlignment.verify(
                requestedOffset: offset,
                avioLanded: landed,
                readerReportsAfter: provider.currentSourceOffset
            ) {
            case .aligned:
                EngineLog.emit(
                    "[Demuxer] live reopen aligned to the reader's cursor at \(offset) bytes",
                    category: .demux)
            case .seekRefused(let landed):
                EngineLog.emit(
                    "[Demuxer] live reopen could not align to \(offset) bytes (avio_seek -> \(landed))",
                    category: .demux)
            case .readerMovedUnderAlignment(let after):
                EngineLog.emit(
                    "[Demuxer] live reopen aligned the axis to \(offset) bytes, but the reader then "
                    + "reported \(after): its position report and its SEEK_SET argument are on "
                    + "different axes, so the source has been repositioned by the alignment "
                    + "(see docs/formats.md, custom byte sources)",
                    category: .demux)
            }
        case .cannotAlignReaderSilentOnPosition:
            EngineLog.emit(
                "[Demuxer] live reopen: the retained reader does not report its position, "
                + "so the source is read from its base",
                category: .demux
            )
        case .readFromCurrentPosition:
            break
        }

        guard let ctx = avformat_alloc_context() else {
            avioProvider?.close()
            avioProvider = nil
            throw DemuxerError.openFailed(code: -1)
        }
        ctx.pointee.pb = provider.context
        applyProbeBudget(ctx)
        formatContext = ctx

        // A fragmented MP4 whose mfra lists the video's random access
        // points is indexed lazily, see `FragmentedMP4RandomAccess`. The reader's fragment header
        // fetch goes on demand first, so reading the mfra cannot start the full fetch.
        fragmentRandomAccess = nil
        // The engine's HTTP reader only: a DASH or host reader would turn the tail read into media.
        if Self.lazyFragmentIndexAvailable, let reader = provider as? AVIOReader, let pb = provider.context,
           !isLive, provider.isSeekable, !openProfile.avioSequentialOnly, !Self.lazyFragmentIndexDisabled {
            reader.setFragmentHeadersOnDemand(true)
            let started = DispatchTime.now()
            let probe = FragmentedMP4RandomAccess.probe(pb)
            let ms = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000
            switch probe {
            case .usable(let access):
                fragmentRandomAccess = access
                EngineLog.emit(
                    "[Demuxer] fragmented MP4: the mfra lists \(access.times.count) video random access points "
                    + "over \(String(format: "%.1f", access.startsSeconds.last ?? 0)) s (read in \(String(format: "%.0f", ms)) ms); "
                    + "indexing lazily, the plan takes its boundaries from them",
                    category: .demux)
            case .unusable(let reason):
                reader.setFragmentHeadersOnDemand(false)
                EngineLog.emit("[Demuxer] fragmented MP4, indexed in full: \(reason)", category: .demux)
            case .notFragmented:
                reader.setFragmentHeadersOnDemand(false)
            }
        }

        // URL is nil because pb is already set.
        var ctxPtr: UnsafeMutablePointer<AVFormatContext>? = ctx
        var opts: OpaquePointer? = nil
        Self.applyDemuxerOptions(&opts, isLive: isLive,
                                 skipDurationEstimate: openProfile.avioSequentialOnly,
                                 skipAttachments: openProfile.skipsAttachments,
                                 decryption: openProfile.decryption)
        if fragmentRandomAccess != nil { av_dict_set(&opts, "lazy_frag_index", "1", 0) }
        // URL is nil because pb is already bound. When a live HTTP open verified aligned MPEG-TS
        // or M2TS sync bytes in its initial prefix, pass an explicit mpegts input format so
        // avformat_open_input skips av_probe_input_buffer2's multi-kilobyte probe read.
        let resolvedInputFormat: UnsafePointer<AVInputFormat>?
        if let inputFormat {
            resolvedInputFormat = inputFormat
        } else if isLive, (provider as? AVIOReader)?.openedLiveMPEGTSPrefix == true {
            resolvedInputFormat = av_find_input_format("mpegts")
        } else {
            resolvedInputFormat = nil
        }
        let ret = avformat_open_input(&ctxPtr, nil, resolvedInputFormat, &opts)
        av_dict_free(&opts)
        guard ret == 0 else {
            formatContext = nil
            openTransportFailureCode = (avioProvider as? AVIOReader)?.lastTransportFailureCode
            avioProvider?.close()
            avioProvider = nil
            throw DemuxerError.openFailed(code: ret)
        }
        formatContext = ctxPtr  // avformat_open_input may reallocate
        reportOpenStage(.containerOpened)   // #361
        do {
            declareDiscSubpictureStreams(ctxPtr!)
            if isLive, let reader = provider as? AVIOReader {
                try refuseWholeMP4OnLive(ctxPtr!)
                if reader.liveBodyIsMP4, isFragmentedMP4Container { fragmentedSegmentSource = reader }
            }
            try probeStreams(ctxPtr!)
            try refuseEncryptedSamplesWithoutKey(ctxPtr!)
            try refuseKeysThatDoNotDecrypt(ctxPtr!)
        } catch {
            var closingCtx = formatContext
            if closingCtx != nil {
                avformat_close_input(&closingCtx)
            }
            formatContext = nil
            openTransportFailureCode = (avioProvider as? AVIOReader)?.lastTransportFailureCode
            avioProvider?.close()
            avioProvider = nil
            releaseOwnedSourceReader()
            onResourceTeardownForTesting?(Thread.isMainThread)
            throw error
        }
        accessLock.lock()
        refreshStreamTableLocked()
        accessLock.unlock()
        reportOpenStage(.streamsProbed)     // #361
        // #281: every parse seek this open performs has happened by now, so the provider can drop
        // the cold-start state that only exists to serve them. Deliberately after probeStreams:
        // find_stream_info is where the trailing-index ping-pong lives, not avformat_open_input.
        avioProvider?.markOpenPhaseFinished()
        // AE#1504: only the reader that feeds playback has a rate to keep up with.
        if !isLive, openProfile.sourceStorePriority == .playback, let reader = provider as? AVIOReader {
            reader.noteSourceRate(bytesPerSecond: sourceBytesPerSecond)
        }
        promoteAlternativeTransferHLG()
        // After the promotion, which decides between Profile 8.1 and 8.4; before the untagged colour is filled
        // in, because unspecified is what Profile 5 looks like.
        if openProfile.auditsRecordlessDolbyVision, timeSeekableReader != nil {
            DolbyVisionRecordAudit.addRecordLostInTransportStream(demuxer: self, streamIndex: videoStreamIndex)
        }
        applyUntaggedVideoColor()
        applyStandardDefinitionColor()
        applyStandardGamutTransfer()
    }

    /// A live MP4 is a run of fragments, and its `moov` lists no samples. One that lists them describes a
    /// finite file: a feed that carries such files back to back opens, plays the first and then reads on
    /// without another packet. Refusing it at the open lets the host try its next route at once.
    private func refuseWholeMP4OnLive(_ ctx: UnsafeMutablePointer<AVFormatContext>) throws {
        guard isFragmentedMP4Container else { return }
        for index in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[index], stream.pointee.nb_frames > 0 else { continue }
            EngineLog.emit("[Demuxer] live MP4 whose moov lists \(stream.pointee.nb_frames) samples is a finite file; refused",
                           category: .demux)
            throw DemuxerError.openFailed(code: FFmpegErr.invalidData)
        }
    }

    /// AE#585: bracket the host's bounded index pass (the cue prewarm and the cursor reset that
    /// follows it), so a provider holding cold-start state does not release it to a read that is
    /// index work and is followed immediately by a read at the position it started from.
    func beginIndexPass() { avioProvider?.beginIndexPass() }

    /// AE#585: ends the bracket above. Safe to call without a matching `beginIndexPass`.
    func endIndexPass() { avioProvider?.endIndexPass() }

    /// AE#782: a producer restart just seeked here, so the reader anchors its connection at the next
    /// read it cannot serve from memory instead of detouring.
    func notePlaybackRepositioned() { avioProvider?.notePlaybackRepositioned() }

    /// Default 5 MB/5s budgets miss sparse PGS/DVB tracks on 10-20 GB Blu-ray rips.
    /// 50 MB/60 s ensures codec params are populated without noticeably slowing open.
    private func applyProbeBudget(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        ctx.pointee.probesize = openProfile.probesize
        ctx.pointee.max_analyze_duration = openProfile.maxAnalyzeDuration
        if let fpsProbeSize = openProfile.fpsProbeSize {
            ctx.pointee.fps_probe_size = fpsProbeSize
        }
        // Installed unconditionally: a local input's URLContext copies the callback at open, so the
        // input byte budget could not reach it later.
        ctx.pointee.interrupt_callback = AVIOInterruptCB(
            callback: { opaque in
                guard let opaque else { return 0 }
                return Unmanaged<DemuxInterrupt>.fromOpaque(opaque).takeUnretainedValue()
                    .shouldInterrupt() ? 1 : 0
            },
            opaque: Unmanaged.passUnretained(interrupt).toOpaque())
    }

    /// #651: the probe budget of a DVD title whose IFO declared its streams.
    ///
    /// MPEG-PS sets `AVFMTCTX_NOHEADER` and never clears it, so `find_stream_info` never takes its
    /// "all info found" exit and reads the whole budget on every open: 50 MB, most of a first frame on
    /// a remote ISO. The long window only ever existed to discover streams that start late, and on a
    /// DVD those are the subpictures, which the IFO has already declared. What is left to resolve is
    /// the continuous streams (MPEG-2 video's rate, the audio's parameters), which a few seconds give.
    static let declaredDiscTitleProbesize: Int64 = 8 * 1024 * 1024
    static let declaredDiscTitleMaxAnalyzeDuration: Int64 = 5 * 1_000_000

    /// #651: create the subpicture streams the selected DVD title's IFO declares, before anything is
    /// read. `mpegps` looks a packet's stream up by `AVStream.id` before it creates one, so these
    /// receive their packets exactly as if the demuxer had made them on the first one, and a subtitle
    /// whose first packet is minutes in is a track from the first frame. Mirrors what `mpegps` sets
    /// on a stream it creates, apart from `need_parsing`, which is internal: `dvdsubdec` reassembles
    /// a subpicture split across packets itself.
    private func declareDiscSubpictureStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        guard let ids = discSubpictureStreamIDs, !ids.isEmpty,
              let name = ctx.pointee.iformat?.pointee.name, String(cString: name) == "mpeg" else { return }
        var existing = Set<Int32>()
        for i in 0..<Int(ctx.pointee.nb_streams) {
            if let stream = ctx.pointee.streams[i] { existing.insert(stream.pointee.id) }
        }
        var declared = 0
        for id in ids where !existing.contains(Int32(id)) {
            guard let stream = avformat_new_stream(ctx, nil), let codecpar = stream.pointee.codecpar else { break }
            stream.pointee.id = Int32(id)
            subpictureAssemblers[stream.pointee.index] = DVDSubpictureAssembler()
            stream.pointee.time_base = AVRational(num: 1, den: 90000)
            stream.pointee.pts_wrap_bits = 64
            codecpar.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
            codecpar.pointee.codec_id = AV_CODEC_ID_DVD_SUBTITLE
            declared += 1
        }
        if declared > 0 {
            EngineLog.emit("[Demuxer] declared \(declared) DVD subpicture stream(s) from the IFO (#651)",
                           category: .demux)
        }
    }

    /// #651: shrink the probe to `declaredDiscTitle*` once the IFO has declared the title's streams.
    /// Never raises a budget: a tighter caller budget (#68) still wins.
    private func boundProbeForDeclaredDiscTitle(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        guard discSubpictureStreamIDs != nil,
              let name = ctx.pointee.iformat?.pointee.name, String(cString: name) == "mpeg" else { return }
        ctx.pointee.probesize = min(ctx.pointee.probesize, Self.declaredDiscTitleProbesize)
        ctx.pointee.max_analyze_duration = min(ctx.pointee.max_analyze_duration,
                                               Self.declaredDiscTitleMaxAnalyzeDuration)
    }

    /// Demuxer fflags applied to every avformat_open_input.
    /// +genpts: libavformat regenerates missing pts/dts; per AetherEngine#4 this is
    /// what Jellyfin's server-side remux uses. Cuts 4K HDR HEVC RSS growth ~50%
    /// (3.24 MB/s -> ~1.7 MB/s). Tried+reverted: +sortdts (worse RSS), +discardcorrupt
    /// (worse RSS), +igndts (AetherEngine#5: matroska still emits dts=0 on HEVC open-GOP
    /// CRA B-frames, NOPTS repair stack stayed load-bearing).
    private static func applyDemuxerOptions(_ opts: inout OpaquePointer?, isLive: Bool = false, skipDurationEstimate: Bool = false, skipAttachments: Bool = false, decryption: ClearKeyDecryption? = nil) {
        av_dict_set(&opts, "fflags", "+genpts", 0)
        if let decryption {
            // AE#1180: movdec's clear-key CENC options, both hex. `decryption_keys` is parsed as
            // `kid=key:kid=key`, and movdec looks a sample's key ID up in lowercase hex.
            // Other demuxers ignore both. Never logged: the dictionary is freed after the open.
            func hex(_ bytes: Data) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
            if let key = decryption.defaultKey {
                av_dict_set(&opts, "decryption_key", hex(key), 0)
            }
            if !decryption.keysByKeyID.isEmpty {
                let pairs = decryption.keysByKeyID.map { "\(hex($0.key))=\(hex($0.value))" }.joined(separator: ":")
                av_dict_set(&opts, "decryption_keys", pairs, 0)
            }
        }
        // movdec's lazy_frag_index (FFmpegBuild patch) is set by `openWithProvider` only, and only
        // when the file's mfra gives the plan its keyframes (`FragmentedMP4RandomAccess`): the lazy
        // index holds only the fragments read so far.
        if skipAttachments {
            // AE#956: matroskadec's skip_attachments (FFmpegBuild patch); other demuxers ignore it.
            av_dict_set(&opts, "skip_attachments", "1", 0)
        }
        if isLive || skipDurationEstimate {
            // Live sources have no Content-Length; stream-info pass seeks SEEK_END,
            // which latches pb->eof_reached and collapses av_read_frame ~10s in.
            // skip_estimate_duration_from_pts avoids that SEEK_END entirely.
            // A sequential-origin VOD skips it for the same reason from the other
            // side: its pb is non-seekable by declaration, and the caller supplies
            // the duration (`declaredDurationSeconds`) the estimate would have fed.
            av_dict_set(&opts, "skip_estimate_duration_from_pts", "1", 0)
        }
    }

    /// True for streams carrying a single cover-art still (e.g. mjpeg poster). FFmpeg flags these
    /// with `AV_DISPOSITION_ATTACHED_PIC` at open, independent of codec type. (#75)
    static func isAttachedPicture(disposition: Int32) -> Bool {
        (disposition & AV_DISPOSITION_ATTACHED_PIC) != 0
    }

    /// Reclassify cover-art streams to `AVMEDIA_TYPE_ATTACHMENT` BEFORE `avformat_find_stream_info`.
    /// An unresolvable cover (mjpeg with no decodable frame, reported size 0x0) otherwise keeps
    /// `has_codec_parameters` false, so find_stream_info reads to the full probe budget (tens of MB
    /// on a remote source) before giving up, dominating open. find_stream_info syncs codecpar into
    /// its internal avctx unconditionally at setup, and `has_codec_parameters` returns true for an
    /// ATTACHMENT stream with no width/pixfmt/decoder dependency, so the probe stops once the real
    /// streams resolve. Cover extraction reads `attached_pic` + the unchanged disposition (queued at
    /// open), so it is unaffected. Discard is deliberately left untouched: `AVDISCARD_ALL` would make
    /// `avformat_queue_attached_pictures` skip the cover. (#75)
    private func reclassifyAttachedPictures(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        var count = 0
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  Self.isAttachedPicture(disposition: stream.pointee.disposition) else { continue }
            codecpar.pointee.codec_type = AVMEDIA_TYPE_ATTACHMENT
            count += 1
        }
        attachedPictureStreamsReclassified = count
    }

    private func probeStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) throws {
        unresolvableAudioStreams = []
        unnamedAttachmentsParked = 0
        // #87: the subtitle side demuxer opts out of find_stream_info. avformat_open_input already
        // carries codec_id / codec_type for every subtitle track (container header / PMT), and
        // reclassifyAttachedPictures only exists to bound the find_stream_info cost, so both are skipped.
        // The reader runs `resolveStreamInfo()` on demand if its target stream's codec is unresolved.
        guard !openProfile.skipStreamInfo else {
            logStreams(ctx)
            return
        }
        reclassifyAttachedPictures(ctx)
        boundProbeForDeclaredDiscTitle(ctx)
        let parked = parkUnresolvableAudio(ctx)
        let parkedPGS = parkPGSSubtitles(ctx)
        let parkedData = parkUnnamedDataStreams(ctx)
        let parkedAttachments = parkUnnamedAttachments(ctx)
        let bytesBefore = ctx.pointee.pb?.pointee.bytes_read ?? 0
        let callStart = DispatchTime.now().uptimeNanoseconds
        interrupt.armHeaderWait(ctx, startedAt: callStart)
        let findRet = avformat_find_stream_info(ctx, nil)
        let headerWaitReleasedAfter = interrupt.disarmHeaderWait()
        let callReturn = DispatchTime.now().uptimeNanoseconds
        unparkUnresolvableAudio(ctx, parked)
        unparkPGSSubtitles(ctx, parkedPGS)
        keepsUnnamedDataDiscarded = Demuxer.isMPEGTS(ctx)
        if !keepsUnnamedDataDiscarded {
            unparkUnnamedDataStreams(ctx, parkedData)
        }
        unparkUnnamedAttachments(ctx, parkedAttachments)
        probeReport = makeProbeReport(ctx, parkedAudio: parked, bytesBefore: bytesBefore,
                                      callStart: callStart, callReturn: callReturn,
                                      headerWaitReleasedAfter: headerWaitReleasedAfter,
                                      attachmentsParked: parkedAttachments.count)
        guard findRet >= 0 else {
            emitOpenTimings(outcome: "find_stream_info failed (\(findRet))")
            throw DemuxerError.streamInfoFailed(code: findRet)
        }
        logStreams(ctx)
        movePlaylistOriginToZero(ctx)
        armBluRayDolbyVisionLayers(ctx)
        // A cell-folded DVD title is anchored on cell 0's base, which is where the stream starts (the
        // engine's source axis starts there too), so a resume that lands in a later cell can fold at once.
        if dvdCellFold, clipBase0Sec.isNaN, ctx.pointee.start_time != Int64.min {
            clipBase0Sec = Double(ctx.pointee.start_time) / Double(AV_TIME_BASE)
        }
        armGeneratedPTSSuppression(ctx)
        if openProfile.auditsRecordlessDolbyVision, let source = auditSource {
            let idx = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
            if idx >= 0, let codecpar = ctx.pointee.streams[Int(idx)]?.pointee.codecpar {
                DolbyVisionRecordAudit.addRecordIfProfile5(
                    codecpar: codecpar, url: source.url, extraHeaders: source.headers,
                    decryption: openProfile.decryption)
            }
        }
    }

    /// Where the timestamps of a segmented source started, in AV_TIME_BASE units, before every packet was
    /// moved back by it. nil for any other source, and when the analysis found no start.
    private(set) var removedPlaylistOrigin: Int64?

    /// A playlist's time starts at zero, its MPEG-TS timestamps do not (a Jellyfin or Emby copy starts at
    /// 10 s, broadcast hours in). Left in, `sourceTime` ran that much ahead of the film, so an external
    /// subtitle or a chapter mark timed on the film came early by the same amount.
    ///
    /// At the head the first timestamp is that start. An open further in (`openedAtSeconds`) takes the
    /// origin the host named, or the distance to the playlist's own time where that is far from it.
    private func movePlaylistOriginToZero(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        removedPlaylistOrigin = nil
        guard let reader = timeSeekableReader, ctx.pointee.start_time != Int64.min else { return }
        let first = ctx.pointee.start_time
        var origin = first
        if openedAtSeconds > 0 {
            let measured = Double(first) / Double(AV_TIME_BASE) - openedAtSeconds
            let named = reader.timestampOriginSeconds ?? measured
            let trusted = abs(measured - named) <= Self.namedOriginTolerance(
                segmentStarts: reader.segmentStartTimesSeconds, duration: reader.mediaDuration)
            origin = Self.ticks(forSeconds: trusted ? named : measured, timeBase: Self.avTimeBase) ?? first
            EngineLog.emit(
                "[Demuxer] opened at \(String(format: "%.2f", openedAtSeconds))s of the playlist, timestamps start at "
                + "\(String(format: "%.3f", trusted ? named : measured))s "
                + "(named \(String(format: "%.3f", named)), measured \(String(format: "%.3f", measured)))", category: .demux)
        }
        for index in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[index], stream.pointee.start_time != Int64.min else { continue }
            // Further in, the gap between picture and sound is that segment's, not the film's lead-in.
            stream.pointee.start_time = openedAtSeconds > 0 ? 0
                : stream.pointee.start_time &- Self.playlistOriginTicks(first, timeBase: stream.pointee.time_base)
        }
        ctx.pointee.start_time = 0
        removedPlaylistOrigin = origin
    }

    /// Elapsed media time of a segmented source's first byte of this open. 0 is the head.
    private(set) var openedAtSeconds: Double = 0

    /// A server's first segment after a restart can begin up to one segment later than its playlist says
    /// (4 s on a Jellyfin film with 6 s segments), so a difference up to the longest one proves nothing.
    static func namedOriginTolerance(segmentStarts: [Double], duration: Double) -> Double {
        let ends = segmentStarts.dropFirst() + [duration]
        return 1 + max(0, zip(segmentStarts, ends).map { $1 - $0 }.max() ?? 0)
    }

    /// Back to where this open started reading, for a scan of the first packets. That is the head for
    /// every source but a segmented one opened at its resume point, where the head would cost a media
    /// server another start of its ffmpeg.
    /// `timeout` bounds the seek of a source that goes back to its head.
    @discardableResult
    func rewindToOpening(timeout: TimeInterval? = nil) -> Bool {
        guard openedAtSeconds > 0, let reader = timeSeekableReader else {
            guard let timeout else { return seek(to: 0) }
            return seekBounded(to: 0, timeout: timeout)
        }
        reader.wakeForReposition()
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext, probeControl?.isStopped != true, !isCloseRequested else { return false }
        noteCompositionRepairSeekLocked()
        dropPeekedPacketsLocked()
        _ = reader.prepareForOpen()
        resetAfterTimeSeek(ctx)
        return true
    }

    private static func playlistOriginTicks(_ origin: Int64, timeBase: AVRational) -> Int64 {
        guard timeBase.num > 0, timeBase.den > 0 else { return 0 }
        return av_rescale_q(origin, avTimeBase, timeBase)
    }

    /// Caller holds `accessLock`.
    private func removePlaylistOriginLocked(_ packet: UnsafeMutablePointer<AVPacket>,
                                            _ ctx: UnsafeMutablePointer<AVFormatContext>) {
        let index = Int(packet.pointee.stream_index)
        guard let origin = removedPlaylistOrigin, index >= 0, index < Int(ctx.pointee.nb_streams),
              let stream = ctx.pointee.streams[index] else { return }
        let ticks = Self.playlistOriginTicks(origin, timeBase: stream.pointee.time_base)
        // libavformat takes a timestamp more than 60 s below the first one of the open for a wrapped clock
        // and adds 2^33. After an open further in, that is every seek back towards the head.
        let wrap: Int64 = openedAtSeconds > 0 ? 1 << 33 : 0
        func onFilmTime(_ timestamp: Int64) -> Int64 {
            let moved = timestamp &- ticks
            return wrap > 0 && moved > wrap / 2 ? moved &- wrap : moved
        }
        if packet.pointee.pts != Int64.min { packet.pointee.pts = onFilmTime(packet.pointee.pts) }
        if packet.pointee.dts != Int64.min { packet.pointee.dts = onFilmTime(packet.pointee.dts) }
    }

    /// What the stream analysis of the current open did, for the `open timings` line and for the still
    /// decoder, which tells a source without video from a cut analysis by it (AE#1118). Nil until the
    /// pass ran (an open that failed earlier, a side reader that skips it).
    private(set) var probeReport: ProbeReport?

    /// Reads the format context once `avformat_find_stream_info` has returned. Public fields only, so
    /// the line says how the pass ended without reaching inside it.
    private func makeProbeReport(_ ctx: UnsafeMutablePointer<AVFormatContext>, parkedAudio: [Int],
                                 bytesBefore: Int64, callStart: UInt64, callReturn: UInt64,
                                 headerWaitReleasedAfter: UInt64?, attachmentsParked: Int) -> ProbeReport {
        let isMPEGTS = Demuxer.isMPEGTS(ctx)
        var programs = 0
        var pmtMissing = 0
        for i in 0..<Int(ctx.pointee.nb_programs) {
            guard let program = ctx.pointee.programs[i] else { continue }
            programs += 1
            // Only the TS demuxer fills `pmt_version`; every other format leaves it at its -1 default.
            if isMPEGTS, program.pointee.pmt_version == -1 { pmtMissing += 1 }
        }
        var unresolved = 0
        for i in 0..<Int(ctx.pointee.nb_streams) where !parkedAudio.contains(i) {
            guard let stream = ctx.pointee.streams[i], let codecpar = stream.pointee.codecpar,
                  !Self.isAttachedPicture(disposition: stream.pointee.disposition) else { continue }
            let p = codecpar.pointee
            if ProbeReport.isUnresolved(codecType: p.codec_type, width: p.width, format: p.format,
                                        hasDecoder: avcodec_find_decoder(p.codec_id) != nil,
                                        sampleRate: p.sample_rate, channels: p.ch_layout.nb_channels) {
                unresolved += 1
            }
        }
        let pb = ctx.pointee.pb?.pointee
        let bytes = max(0, (pb?.bytes_read ?? bytesBefore) - bytesBefore)
        // A close that lands after the call returned did not end the pass.
        let closedAt = interrupt.closeRequestedAt.flatMap { $0 <= callReturn ? $0 : nil }
        let stop = ProbeReport.stop(
            closeRequested: closedAt != nil,
            interrupted: probeControl?.isStopped == true || interrupt.inputCeilingHit
                || (avioProvider?.readByteBudgetExhausted ?? false),
            readError: (pb?.error ?? 0) != 0,
            eofReached: (pb?.eof_reached ?? 0) != 0,
            noHeader: (ctx.pointee.ctx_flags & AVFMTCTX_NOHEADER) != 0,
            unresolved: unresolved,
            probeBytes: bytes,
            probesize: ctx.pointee.probesize)
        // A close that landed before the pass began is measured from the pass's start: what the
        // field reports is how long the pass took to honour it.
        let closeToReturn = closedAt.map { callReturn - max($0, callStart) }
        return ProbeReport(stop: stop, unresolved: unresolved, programs: programs, pmtMissing: pmtMissing,
                           headerWaitReleasedAfter: headerWaitReleasedAfter, probeBytes: bytes,
                           closeToReturn: closeToReturn, attachmentsParked: attachmentsParked)
    }

    /// An audio stream this build can never resolve, named so a report can say why a source came up
    /// without sound. Recorded per open by `parkUnresolvableAudio`. (#466)
    struct UnresolvableAudioStream: Equatable, Sendable {
        let index: Int
        /// Lower-case libavcodec name, e.g. "ac4".
        let codec: String
    }

    /// Audio streams parked out of the way of the most recent `find_stream_info`. (#466)
    private(set) var unresolvableAudioStreams: [UnresolvableAudioStream] = []

    /// Whether `find_stream_info` can ever resolve this audio stream in THIS build, given what the
    /// container already declared. (#466)
    ///
    /// `has_codec_parameters` fails an audio stream with no sample rate or no channel count, and both
    /// can only arrive from the container or from opening a decoder. With no decoder compiled in,
    /// `try_decode_frame` gives up on the first packet (`found_decoder` goes negative) and the outer
    /// loop keeps reading anyway, because its only exit is every stream satisfying
    /// `has_codec_parameters`. One such stream therefore costs the whole probe budget, and on a live
    /// source that budget is spent at the wire rate (#466, Sodalite#100: an ATSC 3.0 channel whose
    /// audio is AC-4, most of a minute of tuning indicator and then a silent fail-open).
    ///
    /// Three deliberate exclusions. `AV_CODEC_ID_NONE` is a stream still being identified, which is
    /// what the probe is for. A codec whose parameters the container already carries is never chased,
    /// so it is none of this decision's business. And video is out of scope: the native path decodes
    /// formats libavcodec was not built with (ProRes is the standing example), while every container
    /// that describes a video stream at all carries its size, so the case does not arise.
    static func audioCannotResolve(
        codecID: AVCodecID, codecType: AVMediaType, sampleRate: Int32, channels: Int32
    ) -> Bool {
        guard codecType == AVMEDIA_TYPE_AUDIO, codecID != AV_CODEC_ID_NONE else { return false }
        guard sampleRate == 0 || channels == 0 else { return false }
        return avcodec_find_decoder(codecID) == nil
    }

    /// Reclassify audio streams that can never resolve to ATTACHMENT for the duration of the probe,
    /// the same lever `reclassifyAttachedPictures` uses: `has_codec_parameters` asks nothing of an
    /// ATTACHMENT stream, so the pass can take its "all info found" exit as soon as the real streams
    /// are known. (#466)
    ///
    /// Parked FOR the probe, not permanently, because the stream is not an attachment and every
    /// consumer downstream is entitled to see it. `find_stream_info` writes its internal context back
    /// over `codecpar` on the way out, so the restore has to follow it rather than being skipped as
    /// redundant. What the caller ends up with is exactly the state a full-budget probe would have
    /// left (audio stream present, parameters unresolved), reached without paying for it.
    private func parkUnresolvableAudio(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [Int] {
        var parked: [Int] = []
        var found: [UnresolvableAudioStream] = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  Self.audioCannotResolve(codecID: codecpar.pointee.codec_id,
                                          codecType: codecpar.pointee.codec_type,
                                          sampleRate: codecpar.pointee.sample_rate,
                                          channels: codecpar.pointee.ch_layout.nb_channels)
            else { continue }
            found.append(UnresolvableAudioStream(
                index: i, codec: String(cString: avcodec_get_name(codecpar.pointee.codec_id))))
            codecpar.pointee.codec_type = AVMEDIA_TYPE_ATTACHMENT
            parked.append(i)
        }
        unresolvableAudioStreams = found
        if !found.isEmpty {
            let listed = found.map { "\($0.index)=\($0.codec)" }.joined(separator: " ")
            EngineLog.emit(
                "[Demuxer] no decoder for audio stream(s) \(listed); not probed, source plays without them",
                category: .demux)
        }
        return parked
    }

    private func unparkUnresolvableAudio(_ ctx: UnsafeMutablePointer<AVFormatContext>, _ parked: [Int]) {
        for i in parked where i < Int(ctx.pointee.nb_streams) {
            ctx.pointee.streams[i]?.pointee.codecpar?.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        }
    }

    /// Whether `find_stream_info` would chase this stream for a parameter playback never reads. (#858)
    ///
    /// `has_codec_parameters` fails a PGS stream until it knows a width, and only a decoded
    /// presentation composition segment carries one. PGS is sparse (the first cue of a film can sit
    /// minutes in), so a single such track holds the probe to its whole byte ceiling: 50 MiB and
    /// ~14 s on the reported remote Matroska source with four of them. Nothing downstream needs that
    /// width from the probe: `EmbeddedSubtitleDecoder` takes the canvas from the PCS it decodes and
    /// falls back to the video size, the same footing the subtitle side reader has stood on since
    /// it stopped probing at all (#87). The codec must already be known; `AV_CODEC_ID_NONE` is a
    /// stream still being identified.
    static func subtitleNeedsNoProbe(codecID: AVCodecID, codecType: AVMediaType) -> Bool {
        codecType == AVMEDIA_TYPE_SUBTITLE && codecID == AV_CODEC_ID_HDMV_PGS_SUBTITLE
    }

    /// Park PGS tracks as ATTACHMENT for the duration of the probe, the lever `parkUnresolvableAudio`
    /// uses, so the pass stops once audio and video are known. The restore follows the probe because
    /// `find_stream_info` writes its context back over `codecpar`; the caller sees the same track it
    /// would have after a full-budget probe that never met a cue, width 0. (#858)
    private func parkPGSSubtitles(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [Int] {
        var parked: [Int] = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let codecpar = ctx.pointee.streams[i]?.pointee.codecpar,
                  Self.subtitleNeedsNoProbe(codecID: codecpar.pointee.codec_id,
                                            codecType: codecpar.pointee.codec_type)
            else { continue }
            codecpar.pointee.codec_type = AVMEDIA_TYPE_ATTACHMENT
            parked.append(i)
        }
        return parked
    }

    private func unparkPGSSubtitles(_ ctx: UnsafeMutablePointer<AVFormatContext>, _ parked: [Int]) {
        for i in parked where i < Int(ctx.pointee.nb_streams) {
            ctx.pointee.streams[i]?.pointee.codecpar?.pointee.codec_type = AVMEDIA_TYPE_SUBTITLE
        }
    }

    /// Whether this stream is one the demuxer could not name, so libavformat sniffs its content
    /// instead, and playback never reads it. (#1087)
    ///
    /// `mpegts.c` gives a private stream (stream_type 0x06) that no descriptor identifies
    /// `AV_CODEC_ID_BIN_DATA` and a pending content sniff. Until that sniff ends, `ff_read_packet`
    /// queues every later packet of every stream behind the stream's first packet, and it ends only
    /// after 2500 packets of that one stream or once the queue holds the probe size in bytes. A
    /// sparse track (ATSC 3.0 STPP captions, a PES every few seconds) never reaches the first, so the
    /// video's packets wait for the second: 50 MiB at the wire rate on a live source, 13 to 17 s on
    /// the reported channel before the host gave up. Whether it bites depends on which comes first
    /// after the open, the caption PES or the first picture, which is why one open in three played.
    ///
    /// Only the unnamed fallback is matched. A data codec the PMT did name (SCTE-35, timed ID3, KLV)
    /// gets no sniff and holds nothing, and `AV_CODEC_ID_NONE` is a stream still being identified.
    static func dataNeedsNoProbe(codecID: AVCodecID, codecType: AVMediaType) -> Bool {
        codecType == AVMEDIA_TYPE_DATA && codecID == AV_CODEC_ID_BIN_DATA
    }

    /// Keep unnamed data streams out of the probe with `AVDISCARD_ALL`, which `mpegts.c` checks at
    /// every PES start, so none of their packets enters the queue the sniff would hold. Reclassifying
    /// them like the audio and PGS parks would not help: the hold is keyed on the pending sniff, not
    /// on the media type. MPEG-TS keeps these streams discarded after the probe, since the
    /// software playback host does not prune them and their first packet can stall audio and video
    /// during playback. Other containers restore the previous discard after the probe. (#1087)
    ///
    /// The cost is the sniff itself: a private stream no descriptor names is never identified from
    /// its content, so an undescribed audio track in such a mux stays `bin_data` instead of turning
    /// into, say, DTS. FFmpeg names every descriptor-carrying form (AC-3, E-AC-3, DTS, AC-4, Opus,
    /// teletext, DVB subtitles), so what is left is a broken mux.
    private func parkUnnamedDataStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>,
                                        from first: Int = 0) -> [(Int, AVDiscard)] {
        var parked: [(Int, AVDiscard)] = []
        let count = Int(ctx.pointee.nb_streams)
        for i in min(max(0, first), count)..<count {
            guard let stream = ctx.pointee.streams[i], let codecpar = stream.pointee.codecpar,
                  Self.dataNeedsNoProbe(codecID: codecpar.pointee.codec_id,
                                        codecType: codecpar.pointee.codec_type)
            else { continue }
            parked.append((i, stream.pointee.discard))
            stream.pointee.discard = AVDISCARD_ALL
        }
        return parked
    }

    private func unparkUnnamedDataStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>,
                                          _ parked: [(Int, AVDiscard)]) {
        for (i, discard) in parked where i < Int(ctx.pointee.nb_streams) {
            ctx.pointee.streams[i]?.pointee.discard = discard
        }
    }

    /// Whether this is an attached file whose type the demuxer could not name. (AE#1129)
    ///
    /// `matroskadec` names an attachment only from a short MIME list (`application/x-truetype-font`,
    /// `application/x-font`, `application/vnd.ms-opentype`, `binary`). MKVToolNix writes the RFC 8081
    /// types (`font/ttf`, `font/otf`, `font/sfnt`) by default, on Windows since v58, and since v99 it
    /// rewrites the old names to them on every remux. So the fonts of nearly every current anime release
    /// arrive as `AV_CODEC_ID_NONE`, and `has_codec_parameters` fails those with "unknown codec". An
    /// attachment never carries a packet, so nothing resolves it, and the probe reads on until
    /// `max_analyze_duration`: 60 s of content. On a test file shaped like the report (about 5 Mbit/s
    /// of video and audio) that was 36.7 MB, 4.5 s over a 68 Mbit/s link. An attachment that does
    /// carry a codec id is resolved.
    static func attachmentNeedsNoProbe(codecID: AVCodecID, codecType: AVMediaType) -> Bool {
        codecType == AVMEDIA_TYPE_ATTACHMENT && codecID == AV_CODEC_ID_NONE
    }

    /// Give unnamed attachments `AV_CODEC_ID_BIN_DATA` for the duration of the probe, which
    /// `has_codec_parameters` accepts for an attachment, so the pass stops once the real tracks are
    /// known. The restore follows the probe because `find_stream_info` writes its context back over
    /// `codecpar`; the payload in `extradata` is never touched, and `fontAttachmentInfos` goes by
    /// MIME type and file name, not by codec. (AE#1129)
    private func parkUnnamedAttachments(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> [Int] {
        var parked: [Int] = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let codecpar = ctx.pointee.streams[i]?.pointee.codecpar,
                  Self.attachmentNeedsNoProbe(codecID: codecpar.pointee.codec_id,
                                              codecType: codecpar.pointee.codec_type)
            else { continue }
            codecpar.pointee.codec_id = AV_CODEC_ID_BIN_DATA
            parked.append(i)
        }
        unnamedAttachmentsParked = parked.count
        return parked
    }

    private func unparkUnnamedAttachments(_ ctx: UnsafeMutablePointer<AVFormatContext>, _ parked: [Int]) {
        for i in parked where i < Int(ctx.pointee.nb_streams) {
            ctx.pointee.streams[i]?.pointee.codecpar?.pointee.codec_id = AV_CODEC_ID_NONE
        }
    }

    /// A split Dolby Vision source: a UHD Blu-ray clip with its enhancement layer on PID 0x1015, or a file with the
    /// enhancement layer as a second video track. The base layer is declared Profile 7 and `readPacketLocked` hands it
    /// out with each picture's RPU appended (`BluRayDolbyVisionLayers`), or, once the dual-layer route asks for it
    /// (`enableDolbyVisionEnhancementLayerJoin`), with the whole enhancement layer joined in.
    private func armBluRayDolbyVisionLayers(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        dropHeldDolbyVisionBaseLocked()
        doviJoinsEnhancement = false
        doviLayers = SeparateDolbyVisionLayers.detect(ctx)
        foldsBluRayDolbyVisionLayers = doviLayers != nil
        guard let layers = doviLayers, let base = ctx.pointee.streams[Int(layers.base)],
              let enhancement = ctx.pointee.streams[Int(layers.enhancement)] else { return }
        doviBaseFraming = SeparateDolbyVisionLayers.framing(of: base)
        doviEnhancementFraming = SeparateDolbyVisionLayers.framing(of: enhancement)
        doviEnhancementParameterSets = SeparateDolbyVisionLayers.parameterSets(of: enhancement)
        let declared = SeparateDolbyVisionLayers.declareSingleTrackProfile7(base)
        switch layers.carriage {
        case .transportPID:
            EngineLog.emit(
                "[Demuxer] Blu-ray Dolby Vision: base layer stream=\(layers.base) (PID 0x1011), enhancement layer "
                + "stream=\(layers.enhancement) (PID 0x1015); RPUs folded into the base layer, "
                + (declared ? "declared Profile 7" : "record already present"),
                category: .demux
            )
        case .track:
            EngineLog.emit(
                "[Demuxer] Dolby Vision dual track: base layer stream=\(layers.base), enhancement layer "
                + "stream=\(layers.enhancement); RPUs folded into the base layer, "
                + (declared ? "declared Profile 7" : "record kept"),
                category: .demux
            )
        }
    }

    /// Switches a split Dolby Vision source from folding the enhancement layer's RPUs into the base layer to joining
    /// the whole enhancement layer in, the single-track unit the dual-layer decoder reads. The video packets become
    /// four-byte length-prefixed units, so a transport stream's base layer also gets the hvcC its Annex-B parameter
    /// sets imply. Returns false (and stays folding) when the source is not split, or is a transport stream whose
    /// parameter sets cannot be made into a record. Call before the first packet of the session is read; the join
    /// starts at the next read. `disableDolbyVisionEnhancementLayerJoin` undoes it.
    @discardableResult
    func enableDolbyVisionEnhancementLayerJoin() -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let layers = doviLayers, let ctx = formatContext,
              let base = ctx.pointee.streams[Int(layers.base)], let par = base.pointee.codecpar else { return false }
        if doviJoinsEnhancement { return true }
        // `compose` writes four-byte lengths and the decoder reads them as such: a base layer whose record declares
        // another length size would be misread on every joined unit, so it keeps folding.
        guard SeparateDolbyVisionLayers.canJoin(baseFraming: doviBaseFraming) else {
            EngineLog.emit(
                "[Demuxer] Dolby Vision: enhancement layer not joined, the base layer frames its NAL units with "
                + "\(doviBaseFraming) (the join needs four-byte lengths or Annex-B)", category: .demux)
            return false
        }
        var original: [UInt8]?
        if doviBaseFraming == .annexB {
            // The dual-layer decoder opens from an hvcC; an Annex-B stream's parameter sets become one.
            guard let ed = par.pointee.extradata, par.pointee.extradata_size > 0 else { return false }
            let bytes = [UInt8](UnsafeBufferPointer(start: ed, count: Int(par.pointee.extradata_size)))
            let source = VideoConfigRecord.canonicalizeAnnexBHEVCConfigRecord(bytes) ?? bytes
            guard let record = VideoConfigRecord.fromAnnexB(
                    source, codecID: par.pointee.codec_id, width: par.pointee.width, height: par.pointee.height),
                  Self.replaceExtradata(of: par, with: record) else { return false }
            original = bytes
        }
        dropHeldDolbyVisionBaseLocked()
        doviJoinsEnhancement = true
        doviOriginalBaseExtradata = original
        EngineLog.emit(
            "[Demuxer] Dolby Vision: enhancement layer stream=\(layers.enhancement) joined into the base layer "
            + "(\(layers.carriage == .transportPID ? "transport PID" : "track") carriage, dual-layer route)",
            category: .demux
        )
        return true
    }

    /// Returns a joined split source to folding: the route was not taken after all. The base layer's own record comes
    /// back, so the 8.1 path sees the stream it always did.
    func disableDolbyVisionEnhancementLayerJoin() {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard doviJoinsEnhancement else { return }
        dropHeldDolbyVisionBaseLocked()
        doviJoinsEnhancement = false
        if let original = doviOriginalBaseExtradata, let layers = doviLayers, let ctx = formatContext,
           let par = ctx.pointee.streams[Int(layers.base)]?.pointee.codecpar {
            _ = Self.replaceExtradata(of: par, with: original)
        }
        doviOriginalBaseExtradata = nil
    }

    static func replaceExtradata(of par: UnsafeMutablePointer<AVCodecParameters>, with bytes: [UInt8]) -> Bool {
        let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let buf = av_malloc(bytes.count + pad) else { return false }
        let typed = buf.assumingMemoryBound(to: UInt8.self)
        bytes.withUnsafeBufferPointer { if let b = $0.baseAddress { memcpy(typed, b, bytes.count) } }
        memset(typed + bytes.count, 0, pad)
        av_freep(&par.pointee.extradata)
        par.pointee.extradata = typed
        par.pointee.extradata_size = Int32(bytes.count)
        return true
    }

    /// Frees the base-layer packets still waiting for their enhancement units (a seek, a reopen, close).
    private func dropHeldDolbyVisionBaseLocked() {
        for held in doviPairing.drain() {
            var packet: UnsafeMutablePointer<AVPacket>? = held
            trackedPacketFree(&packet)
        }
        for held in doviJoin.reset() {
            var packet: UnsafeMutablePointer<AVPacket>? = held
            trackedPacketFree(&packet)
        }
        doviJoinNeedsParameterSets = true
    }

    /// The oldest waiting base-layer packet, once its RPU is in, or once too many wait behind it or they span too long (it goes without
    /// one), or at the end of the source; nil while it may still be completed.
    private func releaseDolbyVisionBaseLocked(atEnd: Bool = false) -> UnsafeMutablePointer<AVPacket>? {
        if doviJoinsEnhancement { return releaseJoinedDolbyVisionLocked(atEnd: atEnd) }
        guard let out = doviPairing.release(atEnd: atEnd) else { return nil }
        if !out.paired { noteUnpairedBase() }
        return out.unit
    }

    /// The next joined single-track unit the join can decide, freeing the units it retires on the way.
    private func releaseJoinedDolbyVisionLocked(atEnd: Bool) -> UnsafeMutablePointer<AVPacket>? {
        while true {
            for retired in doviJoin.takeRetired() {
                var packet: UnsafeMutablePointer<AVPacket>? = retired
                trackedPacketFree(&packet)
            }
            guard let step = doviJoin.next(atEnd: atEnd) else { return nil }
            switch step {
            case .discard(let unit):
                var packet: UnsafeMutablePointer<AVPacket>? = unit
                trackedPacketFree(&packet)
            case let .pair(base, enhancement):
                if enhancement == nil { noteUnpairedBase() }
                if let joined = composeJoinedLocked(base: base, enhancement: enhancement) { return joined }
            }
        }
    }

    /// The single-track packet for a base unit and its enhancement unit (consumed either way); nil if it could not be
    /// built, in which case the base unit is lost.
    private func composeJoinedLocked(base: UnsafeMutablePointer<AVPacket>,
                                     enhancement: UnsafeMutablePointer<AVPacket>?) -> UnsafeMutablePointer<AVPacket>? {
        var baseOwned: UnsafeMutablePointer<AVPacket>? = base
        var enhancementOwned: UnsafeMutablePointer<AVPacket>? = enhancement
        defer { trackedPacketFree(&baseOwned); trackedPacketFree(&enhancementOwned) }
        let baseFraming = doviBaseFraming
        let enhancementIRAP = enhancement.map {
            DolbyVisionLayerUnits.isIRAP(UnsafeRawBufferPointer(start: $0.pointee.data, count: Int(max(0, $0.pointee.size))),
                                         framing: doviEnhancementFraming)
        } ?? false
        let bytes = DolbyVisionLayerUnits.compose(
            base: UnsafeRawBufferPointer(start: base.pointee.data, count: Int(max(0, base.pointee.size))),
            baseFraming: baseFraming,
            enhancement: enhancement.map { UnsafeRawBufferPointer(start: $0.pointee.data, count: Int(max(0, $0.pointee.size))) },
            enhancementFraming: doviEnhancementFraming,
            parameterSets: doviEnhancementParameterSets,
            injectParameterSets: doviJoinNeedsParameterSets || enhancementIRAP)
        if enhancement != nil { doviJoinNeedsParameterSets = false }
        guard let size = Int32(exactly: bytes.count), size > 0, let joined = trackedPacketAlloc() else { return nil }
        var out: UnsafeMutablePointer<AVPacket>? = joined
        guard av_new_packet(joined, size) >= 0, av_packet_copy_props(joined, base) >= 0 else {
            trackedPacketFree(&out)
            return nil
        }
        bytes.withUnsafeBufferPointer { _ = memcpy(joined.pointee.data, $0.baseAddress!, bytes.count) }
        joined.pointee.stream_index = base.pointee.stream_index
        return joined
    }

    /// One packet through the split-layer handling. Folding: a base-layer packet waits in `doviPairing` until the
    /// enhancement unit with its PTS brings the RPU (appended to it); an enhancement unit that comes first leaves its
    /// RPU there for it. Joining: both layers queue in `doviJoin`, which pairs them in decode order. Enhancement
    /// packets never leave the demuxer. Returns the packet to hand out (other streams pass straight through, a step or
    /// two ahead of the picture being completed), nil to read on.
    private func foldDolbyVisionLayersLocked(_ read: UnsafeMutablePointer<AVPacket>,
                                             _ layers: SeparateDolbyVisionLayers) -> UnsafeMutablePointer<AVPacket>? {
        if doviJoinsEnhancement { return joinDolbyVisionLayersLocked(read, layers) }
        let baseFraming = doviBaseFraming
        switch read.pointee.stream_index {
        case layers.enhancement:
            var packet: UnsafeMutablePointer<AVPacket>? = read
            defer { trackedPacketFree(&packet) }
            guard let rpu = DolbyVisionLayerUnits.rpu(in: UnsafeRawBufferPointer(
                start: read.pointee.data, count: Int(max(0, read.pointee.size))), framing: doviEnhancementFraming)
            else { return nil }
            doviPairing.addRPU(rpu, pts: layerMicros(of: read)) { DolbyVisionLayerUnits.append($1, to: $0, framing: baseFraming) }
            return nil
        case layers.base:
            doviPairing.addBase(read, pts: layerMicros(of: read)) { DolbyVisionLayerUnits.append($1, to: $0, framing: baseFraming) }
            return nil
        default:
            return read
        }
    }

    /// A split-layer packet's presentation time (its decode time when it has none) in microseconds, whichever stream
    /// time base it counts in: the two tracks of an MP4 can have different timescales, and a transport stream counts
    /// 90 kHz ticks while Matroska counts milliseconds. `Int64.min` when the packet has no time.
    private func layerMicros(of packet: UnsafeMutablePointer<AVPacket>) -> Int64 {
        let stamp = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        guard stamp != Int64.min, let ctx = formatContext, packet.pointee.stream_index >= 0,
              packet.pointee.stream_index < Int32(ctx.pointee.nb_streams),
              let stream = ctx.pointee.streams[Int(packet.pointee.stream_index)] else { return Int64.min }
        return av_rescale_q(stamp, stream.pointee.time_base, AVRational(num: 1, den: 1_000_000))
    }

    /// Queues one base or enhancement packet in the join; other streams pass straight through.
    private func joinDolbyVisionLayersLocked(_ read: UnsafeMutablePointer<AVPacket>,
                                             _ layers: SeparateDolbyVisionLayers) -> UnsafeMutablePointer<AVPacket>? {
        let isBase = read.pointee.stream_index == layers.base
        guard isBase || read.pointee.stream_index == layers.enhancement else { return read }
        guard let ctx = formatContext, ctx.pointee.streams[Int(read.pointee.stream_index)] != nil else {
            var packet: UnsafeMutablePointer<AVPacket>? = read
            trackedPacketFree(&packet)
            return nil
        }
        let micros = layerMicros(of: read)
        let framing = isBase ? doviBaseFraming : doviEnhancementFraming
        let irap = DolbyVisionLayerUnits.isIRAP(
            UnsafeRawBufferPointer(start: read.pointee.data, count: Int(max(0, read.pointee.size))), framing: framing)
        let entry = DolbyVisionLayerJoin<UnsafeMutablePointer<AVPacket>>.Entry(unit: read, pts: micros, isIRAP: irap)
        if isBase { doviJoin.addBase(entry) } else { doviJoin.addEnhancement(entry) }
        return nil
    }

    private func noteUnpairedBase() {
        doviUnpairedBase += 1
        if doviUnpairedBase == 1 || doviUnpairedBase % 500 == 0 {
            EngineLog.emit("[Demuxer] Blu-ray Dolby Vision: \(doviUnpairedBase) base-layer picture(s) without an RPU "
                           + "(no enhancement unit with their PTS)", category: .demux)
        }
    }

    /// #407: find the video streams whose PTS `+genpts` is inventing out of decode order, so
    /// `readPacketLocked` can clear it and leave the axis to the decoder's own reorder. Needs the
    /// stream parameters `avformat_find_stream_info` fills in, hence the call site right below it.
    /// See `VFWDecodeOrderPTSRepair` for why the gate is an equivalence rather than a heuristic.
    private func armGeneratedPTSSuppression(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        generatedPTSStreams.removeAll()
        streamTableLock.lock(); aviMPEG4CacheTimingStreams.removeAll(); streamTableLock.unlock()
        guard let nameC = ctx.pointee.iformat?.pointee.name else { return }
        let formatName = String(cString: nameC)
        guard VFWDecodeOrderPTSRepair.containerWithholdsPTS(formatName) else { return }
        for index in 0..<Int32(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[Int(index)],
                  let par = stream.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_VIDEO else { continue }
            let shape = VFWDecodeOrderPTSRepair.StreamShape(
                codecTag: par.pointee.codec_tag,
                videoDelay: par.pointee.video_delay,
                codecID: par.pointee.codec_id
            )
            guard VFWDecodeOrderPTSRepair.suppressesGeneratedPTS(formatName: formatName, shape: shape)
            else { continue }
            generatedPTSStreams.insert(index)
            if formatName.split(separator: ",").contains("avi"), shape.codecID == AV_CODEC_ID_MPEG4 {
                streamTableLock.lock(); aviMPEG4CacheTimingStreams.insert(index); streamTableLock.unlock()
            }
            EngineLog.emit(
                "[Demuxer] AE#407 stream=\(index) in \(formatName) is FourCC-carried "
                + "(tag=\(fourCC(par.pointee.codec_tag)) "
                + "videoDelay=\(par.pointee.video_delay)); the container carries no PTS, so the "
                + "+genpts axis is decode order. Clearing PTS, the decoder's reorder owns presentation.",
                category: .demux
            )
        }
    }

    /// A `codec_tag` printed the way the VFW header spells it, for the diagnostic above.
    private func fourCC(_ tag: UInt32) -> String {
        let bytes = [tag, tag >> 8, tag >> 16, tag >> 24].map { UInt8($0 & 0xFF) }
        let text = String(decoding: bytes, as: UTF8.self)
        return text.allSatisfy { $0.isASCII && !$0.isNewline && $0 != "\0" }
            ? text
            : String(format: "0x%08X", tag)
    }

    /// AE#839: video packets read for the alternative-transfer SEI before the declared transfer is
    /// believed. Broadcast HLG repeats it on every IRAP and the first packet is one, so a handful is
    /// generous, and at the head of a container they are packets `find_stream_info` already queued.
    static let alternativeTransferVideoPacketBudget = 8
    /// The same scan's cap on packets of any stream, so interleaved audio cannot stretch it.
    static let alternativeTransferPacketBudget = 64

    /// AE#1180: how far the open-time encryption check reads for a packet of every audio and video
    /// stream. The packets come out of the stream analysis' buffer, so this costs no extra bytes on an
    /// interleaved file. A stream that has not shown up by then is caught on its first read instead.
    static let encryptionCheckPacketBudget = 64

    /// AE#1180: the streams both open-time checks look at. nil when the checks do not apply to this
    /// open: not an MP4 (only movdec takes the keys), no stream analysis (the side readers read no
    /// picture or sound, or meet the read guard on their first read), or a `ProbeControl`, whose base
    /// pass reads no packets by contract.
    private func encryptionCheckStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Set<Int32>? {
        guard !openProfile.skipStreamInfo, probeControl == nil,
              let name = ctx.pointee.iformat?.pointee.name,
              String(cString: name).split(separator: ",").contains("mov") else { return nil }
        let streams = Set((0..<Int(ctx.pointee.nb_streams)).compactMap { index -> Int32? in
            guard let stream = ctx.pointee.streams[index], stream.pointee.discard != AVDISCARD_ALL,
                  let par = stream.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_VIDEO || par.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
                  !Self.isAttachedPicture(disposition: stream.pointee.disposition) else { return nil }
            return Int32(index)
        })
        return streams.isEmpty ? nil : streams
    }

    /// AE#1180: ends an open-time check with a refusal. The peeked packets go, since the open fails.
    private func refuseEncryptedOpen(_ error: DemuxerError, log line: String) -> DemuxerError {
        accessLock.lock()
        dropPeekedPacketsLocked()
        accessLock.unlock()
        EngineLog.emit("[Demuxer] AE#1180 " + line, category: .demux)
        return error
    }

    /// AE#1180: refuse an encrypted MP4 opened without keys while it opens, so the load fails with a
    /// typed error instead of the session failing later on its first read. The verdict comes from the
    /// read guard in `readDemuxedPacketLocked`. movdec gives no stream-level sign of encryption
    /// (`frma` rewrites `codec_tag` back to the clear format), only the per-sample encryption info.
    /// Peeks, so playback still gets every packet looked at. A file whose first samples are clear (a
    /// packager's clear lead) passes here and fails on the first encrypted read.
    private func refuseEncryptedSamplesWithoutKey(_ ctx: UnsafeMutablePointer<AVFormatContext>) throws {
        guard openProfile.decryption == nil, var waiting = encryptionCheckStreams(ctx) else { return }
        do {
            try peekPackets(maxPackets: Self.encryptionCheckPacketBudget) { packet in
                waiting.remove(packet.pointee.stream_index)
                return waiting.isEmpty
            }
        } catch DemuxerError.encryptedWithoutKey {
            throw refuseEncryptedOpen(
                .encryptedWithoutKey,
                log: "the source's samples are encrypted (CENC) and no decryption key was given "
                    + "(LoadOptions.decryption); refusing it")
        } catch {
            // Not this check's verdict: playback meets a read failure where it reads.
        }
    }

    /// AE#1180: movdec answers a sample whose key ID has no key, with no default key to fall back on,
    /// with -1 ("unable to find KID"). The readers return -1 too, on a deadline, a spent byte budget or
    /// a close, and avio records that in `pb->error`, which the KID miss leaves alone. So it counts only
    /// with a clean `pb`, on an open that has keys by key ID and no default key. A network stall stays a
    /// read failure with its revive, never a wrong key.
    static func isMissingKeyID(code: Int32, ioError: Int32, decryption: ClearKeyDecryption?) -> Bool {
        guard code == -1, ioError == 0, let decryption else { return false }
        return decryption.defaultKey == nil && !decryption.keysByKeyID.isEmpty
    }

    /// AE#1180: how far the open-time key check reads for the samples it decodes, across all streams.
    static let keyCheckPacketBudget = 256

    /// AE#1180: refuse keys that do not decrypt the source while it opens. A wrong key of the right
    /// length decrypts to noise without any error from movdec, so the samples are decoded
    /// (`DecryptionKeyCheck`) from each audio and video stream's first sync sample. Peeks, so playback
    /// still gets every packet.
    ///
    /// The load fails when a video stream does not decode, or when no stream decodes. An audio track
    /// FFmpeg cannot decode (a damaged commentary, an xHE-AAC feature it lacks) beside tracks that play
    /// does not refuse the source, so a key that is wrong for one audio KID only is not caught here.
    /// Neither is a wrong key on a file whose first samples are clear.
    ///
    /// Runs once per load: the readers that reopen the same source with the same keys
    /// (`checksDecryptionKey` off: scrub restarts, stills, the I-frame reader) would only decode the
    /// same samples again.
    private func refuseKeysThatDoNotDecrypt(_ ctx: UnsafeMutablePointer<AVFormatContext>) throws {
        guard openProfile.decryption != nil, openProfile.checksDecryptionKey,
              let streams = encryptionCheckStreams(ctx) else { return }
        var samples: [Int32: [UnsafeMutablePointer<AVPacket>]] = Dictionary(
            uniqueKeysWithValues: streams.map { ($0, []) })
        defer {
            for packets in samples.values {
                for packet in packets {
                    var owned: UnsafeMutablePointer<AVPacket>? = packet
                    av_packet_free(&owned)
                }
            }
        }
        let wanted = DecryptionKeyCheck.samplesPerStream
        do {
            try peekPackets(maxPackets: Self.keyCheckPacketBudget) { packet in
                let index = packet.pointee.stream_index
                if let taken = samples[index], taken.count < wanted,
                   !taken.isEmpty || (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
                   let copy = av_packet_clone(packet) {
                    samples[index]?.append(copy)
                }
                return samples.values.allSatisfy { $0.count >= wanted }
            }
        } catch DemuxerError.decryptionFailed {
            // A sample whose key ID has no key (`isMissingKeyID`). Measured: before this check the
            // session failed on its first read.
            throw refuseEncryptedOpen(.decryptionFailed,
                                      log: "a sample's key ID has no key in LoadOptions.decryption")
        } catch {
            // Any other read failure is not this check's verdict; whatever was sampled is still judged.
        }
        var refusals: [String] = []
        var videoRefused = false, anyDecrypts = false
        for (index, packets) in samples.sorted(by: { $0.key < $1.key }) {
            guard let par = ctx.pointee.streams[Int(index)]?.pointee.codecpar else { continue }
            switch DecryptionKeyCheck.verdict(codecpar: par, packets: packets) {
            case .decrypts: anyDecrypts = true
            case .wrongKey(let failures):
                refusals.append("stream \(index) \(failures)/\(packets.count)")
                if par.pointee.codec_type == AVMEDIA_TYPE_VIDEO { videoRefused = true }
            case .inconclusive: continue
            }
        }
        guard !refusals.isEmpty, videoRefused || !anyDecrypts else { return }
        throw refuseEncryptedOpen(
            .decryptionFailed,
            log: "the decrypted samples do not decode (failed: \(refusals.joined(separator: ", "))); "
                + "the decryption key does not fit the source")
    }

    /// AE#839: a stream that declares a backward-compatible transfer and names HLG in an
    /// `alternative_transfer_characteristics` SEI is HLG, and its `codecpar` says so from here on.
    /// Done in the demuxer rather than at a probe site so every reader of `color_trc` agrees: format
    /// detection, the display criteria, `CodecRoutePolicy`'s video range, the muxer's `colr`, the static
    /// `probe(url:)` and a live reopen. Peeks, so playback still gets every packet it looked at.
    private func promoteAlternativeTransferHLG() {
        guard !openProfile.skipStreamInfo else { return }
        let index = videoStreamIndex
        typealias Gate = (declared: AVColorTransferCharacteristic, codec: A53SEIParser.CodecKind,
                          framing: A53SEIParser.NALFraming)
        guard let gate = withStream(at: index, { stream -> Gate? in
            guard stream.pointee.discard != AVDISCARD_ALL, let par = stream.pointee.codecpar,
                  AlternativeTransferSEI.declaredTransferMayHideHLG(
                      codecID: par.pointee.codec_id, primaries: par.pointee.color_primaries,
                      transfer: par.pointee.color_trc) else { return nil }
            let codec: A53SEIParser.CodecKind = par.pointee.codec_id == AV_CODEC_ID_HEVC ? .hevc : .h264
            return (par.pointee.color_trc, codec, A53SEIParser.nalFraming(
                codec: codec, extradata: par.pointee.extradata, size: Int(par.pointee.extradata_size)))
        }) ?? nil else { return }
        let (declared, codec, framing) = gate
        var videoPackets = 0
        var preferred: UInt8?
        try? peekPackets(maxPackets: Self.alternativeTransferPacketBudget) { packet in
            guard packet.pointee.stream_index == index, let data = packet.pointee.data else { return false }
            videoPackets += 1
            preferred = AlternativeTransferSEI.preferredTransfer(
                in: data, size: Int(packet.pointee.size), codec: codec, framing: framing)
            return preferred != nil || videoPackets >= Self.alternativeTransferVideoPacketBudget
        }
        guard preferred == AlternativeTransferSEI.hlgTransfer,
              withStream(at: index, { $0.pointee.codecpar?.pointee.color_trc = AVCOL_TRC_ARIB_STD_B67 }) != nil
        else { return }
        let declaredName = av_color_transfer_name(declared).map { String(cString: $0) } ?? "\(declared.rawValue)"
        EngineLog.emit(
            "[Demuxer] AE#839 stream=\(index): alternative transfer SEI names HLG over a declared "
            + "trc=\(declaredName); the stream is HLG (videoPackets=\(videoPackets))",
            category: .demux
        )
    }

    /// AE#1103: give a stream with no colour description the one the host named. Written into
    /// `codecpar`, like the HLG promotion above and for the same reason: the route, the display
    /// criteria, the muxer's `colr`, the decoders' frame backfill and the probe all read it from there.
    /// After that promotion, so an HLG the SEI proved is a declared transfer and is left alone.
    ///
    /// A Dolby Vision Profile 5 has exactly the shape this option looks for (10 bit, nothing declared)
    /// and its picture is IPT, not YCbCr, so calling it PQ turns it green and violet. A record in
    /// `codecpar` rules it out, but the recordless audit that adds one runs only for a URL open with
    /// its audit on, so an HEVC candidate is also checked for an RPU in its first video packets, which
    /// covers custom readers, disc images and the controlled probe. Peeks, so playback still gets
    /// every packet.
    private func applyUntaggedVideoColor() {
        let assumption = openProfile.untaggedVideoColor
        guard assumption != .standard, !openProfile.skipStreamInfo else { return }
        let index = videoStreamIndex
        typealias Reading = (candidate: ColorDescription?, declared: ColorDescription, depth: Int,
                             hasRecord: Bool, hevcFraming: VideoNALFraming?)
        guard let reading = withStream(at: index, { stream -> Reading? in
            guard stream.pointee.discard != AVDISCARD_ALL, let par = stream.pointee.codecpar else { return nil }
            let declared = ColorDescription(codecpar: par)
            let depth = ColorDescription.bitDepth(
                pixelFormat: par.pointee.format, bitsPerRawSample: par.pointee.bits_per_raw_sample)
            let hasRecord = AetherEngine.dvConfig(stream: stream) != nil
            let framing = par.pointee.codec_id == AV_CODEC_ID_HEVC
                ? A53SEIParser.nalFraming(codec: .hevc, extradata: par.pointee.extradata,
                                          size: Int(par.pointee.extradata_size))
                : nil
            return (ColorDescription.assumed(assumption, for: declared, bitDepth: depth, isDolbyVision: hasRecord),
                    declared, depth, hasRecord, framing)
        }) ?? nil else { return }
        let name = assumption == .hdr10 ? "hdr10" : "hlg"

        guard let applied = reading.candidate else {
            // A tagged or 8-bit stream is the common case under a library-wide setting, so its line
            // stays out of the host's log.
            let declared = reading.declared
            let label: (UnsafePointer<CChar>?, Int32) -> String = { $0.map { String(cString: $0) } ?? "\($1)" }
            let reason: String
            if reading.hasRecord {
                reason = "the stream is Dolby Vision"
            } else if declared.primaries != AVCOL_PRI_UNSPECIFIED || declared.transfer != AVCOL_TRC_UNSPECIFIED
                        || declared.matrix != AVCOL_SPC_UNSPECIFIED {
                reason = "the stream declares primaries=\(label(av_color_primaries_name(declared.primaries), Int32(declared.primaries.rawValue))) "
                    + "trc=\(label(av_color_transfer_name(declared.transfer), Int32(declared.transfer.rawValue))) "
                    + "matrix=\(label(av_color_space_name(declared.matrix), Int32(declared.matrix.rawValue)))"
            } else {
                reason = reading.depth > 0 ? "the stream is \(reading.depth)-bit" : "the stream's bit depth is unknown"
            }
            EngineLog.emit("[Demuxer] AE#1103 stream=\(index): untaggedVideoColor=\(name) not applied, \(reason)",
                           category: .demux, level: reading.hasRecord ? .info : .verbose)
            return
        }

        if let framing = reading.hevcFraming, firstVideoPacketsCarryRPU(index: index, framing: framing) {
            EngineLog.emit(
                "[Demuxer] AE#1103 stream=\(index): untaggedVideoColor=\(name) not applied, the stream carries "
                + "a Dolby Vision RPU and no record", category: .demux)
            return
        }

        _ = withStream(at: index) { stream in
            guard let par = stream.pointee.codecpar else { return }
            par.pointee.color_primaries = applied.primaries
            par.pointee.color_trc = applied.transfer
            par.pointee.color_space = applied.matrix
            par.pointee.color_range = applied.range
        }
        EngineLog.emit(
            "[Demuxer] AE#1103 stream=\(index): untagged \(reading.depth)-bit video shown as \(name) "
            + "(untaggedVideoColor)", category: .demux)
    }

    /// An untagged standard-definition stream is BT.601 (`ColorDescription.standardDefinitionGuess`).
    /// Written into `codecpar` after `applyUntaggedVideoColor`, for the same reason: the muxer's `colr`,
    /// the VideoToolbox format description, the libavcodec frame backfill and stills all read it from
    /// there, so every route that demuxes the stream shows one untagged file the same way (AE#654).
    /// An RGB picture has no YCbCr matrix to guess, and a Dolby Vision stream is described by its
    /// record or its RPU (a Profile 5 VUI says nothing by design), so both keep what they declare.
    private func applyStandardDefinitionColor() {
        guard !openProfile.skipStreamInfo else { return }
        let index = videoStreamIndex
        typealias Candidate = (guess: ColorDescription, hevcFraming: VideoNALFraming?)
        guard let candidate = withStream(at: index, { stream -> Candidate? in
            guard stream.pointee.discard != AVDISCARD_ALL, let par = stream.pointee.codecpar,
                  !Self.isRGBPixelFormat(par.pointee.format),
                  AetherEngine.dvConfig(stream: stream) == nil,
                  let guess = ColorDescription.standardDefinitionGuess(
                      for: ColorDescription(codecpar: par), width: par.pointee.width, height: par.pointee.height)
            else { return nil }
            // Profile 5 is 10-bit HEVC; an 8-bit stream cannot be one, so only a deeper one pays for the peek.
            let depth = ColorDescription.bitDepth(
                pixelFormat: par.pointee.format, bitsPerRawSample: par.pointee.bits_per_raw_sample)
            let framing = par.pointee.codec_id == AV_CODEC_ID_HEVC && depth >= 10
                ? A53SEIParser.nalFraming(codec: .hevc, extradata: par.pointee.extradata,
                                          size: Int(par.pointee.extradata_size))
                : nil
            return (guess, framing)
        }) ?? nil else { return }
        if let framing = candidate.hevcFraming, firstVideoPacketsCarryRPU(index: index, framing: framing) {
            EngineLog.emit("[Demuxer] stream=\(index): untagged standard-definition video carries a Dolby Vision "
                           + "RPU, not read as BT.601", category: .demux)
            return
        }
        let guessed = candidate.guess
        _ = withStream(at: index) { stream in
            guard let par = stream.pointee.codecpar else { return }
            par.pointee.color_primaries = guessed.primaries
            par.pointee.color_trc = guessed.transfer
            par.pointee.color_space = guessed.matrix
        }
        let name = switch guessed.primaries {
        case AVCOL_PRI_BT470BG: "EBU"
        case AVCOL_PRI_SMPTE170M: "SMPTE-C"
        default: "BT.709"
        }
        EngineLog.emit("[Demuxer] stream=\(index): untagged standard-definition video read as BT.601 (\(name) primaries)",
                       category: .demux)
    }

    /// AE#1263: a stream that names a standard system for its primaries or matrix and leaves the
    /// transfer out gets the system's curve (`ColorDescription.standardGamutTransferGuess`). Written into
    /// `codecpar` like the guesses above, so the muxer's `colr` hands AVPlayer a transfer and every other
    /// route reads the same tags. Last, so an HLG the SEI proved and a host reading both come first.
    private func applyStandardGamutTransfer() {
        guard !openProfile.skipStreamInfo else { return }
        let index = videoStreamIndex
        guard let guess = withStream(at: index, { stream -> ColorDescription? in
            guard stream.pointee.discard != AVDISCARD_ALL, let par = stream.pointee.codecpar,
                  !Self.isRGBPixelFormat(par.pointee.format),
                  AetherEngine.dvConfig(stream: stream) == nil else { return nil }
            return ColorDescription.standardGamutTransferGuess(for: ColorDescription(codecpar: par))
        }) ?? nil else { return }
        _ = withStream(at: index) { stream in
            stream.pointee.codecpar?.pointee.color_trc = guess.transfer
        }
        let curve = guess.transfer == AVCOL_TRC_BT709 ? "BT.709" : "BT.601"
        EngineLog.emit("[Demuxer] AE#1263 stream=\(index): no transfer declared, read with the \(curve) curve "
                       + "of its declared system", category: .demux)
    }

    /// Packed or planar RGB, where a YCbCr matrix means nothing. An unknown format is not RGB.
    static func isRGBPixelFormat(_ format: Int32) -> Bool {
        guard format >= 0, let desc = av_pix_fmt_desc_get(AVPixelFormat(rawValue: format)) else { return false }
        return desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_RGB) != 0
    }

    /// Whether one of the first video packets holds an unspec62 NAL, the Dolby Vision RPU. Same budget
    /// as the HLG SEI scan: every Dolby Vision frame carries one, so the first video packet decides.
    private func firstVideoPacketsCarryRPU(index: Int32, framing: VideoNALFraming) -> Bool {
        var videoPackets = 0
        var found = false
        try? peekPackets(maxPackets: Self.alternativeTransferPacketBudget) { packet in
            guard packet.pointee.stream_index == index, let data = packet.pointee.data else { return false }
            videoPackets += 1
            found = DolbyVisionLayerUnits.rpu(
                in: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)), framing: framing) != nil
            return found || videoPackets >= Self.alternativeTransferVideoPacketBudget
        }
        return found
    }

    /// Run a bounded `avformat_find_stream_info` on an already-open context (#87). Used by the subtitle
    /// side reader as a fallback when its target stream's codec is still unresolved after a `skipStreamInfo`
    /// open (a container that does not declare the subtitle codec in its header). The probe budget applied
    /// at open already caps the pass, so this stays bounded by the side demuxer's subtitle-sized ceiling.
    func resolveStreamInfo() {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return }
        reclassifyAttachedPictures(ctx)
        let parkedAttachments = parkUnnamedAttachments(ctx)
        _ = avformat_find_stream_info(ctx, nil)
        unparkUnnamedAttachments(ctx, parkedAttachments)
        refreshStreamTableLocked(rebuildTracks: true)
    }

    /// True if the stream at `index` is missing or carries no resolved codec yet (`AV_CODEC_ID_NONE`).
    /// The side reader uses this to decide whether a `skipStreamInfo` open needs a `resolveStreamInfo()`
    /// fallback before handing the stream to `EmbeddedSubtitleDecoder` (#87).
    func streamCodecUnresolved(at index: Int32) -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext, index >= 0, index < ctx.pointee.nb_streams,
              let stream = ctx.pointee.streams[Int(index)],
              let codecpar = stream.pointee.codecpar else { return true }
        return codecpar.pointee.codec_id == AV_CODEC_ID_NONE
    }

    private func logStreams(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        #if DEBUG
        EngineLog.emit("[Demuxer] Opened: \(ctx.pointee.nb_streams) streams, duration=\(ctx.pointee.duration) us", category: .demux)
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar else { continue }
            let codecType = codecpar.pointee.codec_type
            let typeName: String
            switch codecType {
            case AVMEDIA_TYPE_VIDEO: typeName = "video"
            case AVMEDIA_TYPE_AUDIO: typeName = "audio"
            case AVMEDIA_TYPE_SUBTITLE: typeName = "subtitle"
            default: typeName = "other"
            }
            let codecName = String(cString: avcodec_get_name(codecpar.pointee.codec_id))
            EngineLog.emit("[Demuxer]   stream[\(i)] type=\(typeName) codec=\(codecName) \(codecpar.pointee.width)x\(codecpar.pointee.height)", category: .demux)
        }
        #endif
    }

    var duration: Double {
        let container = containerSpanSecondsLatched()
        // Declared (sequential-origin caller trust) > custom reader > disc MPLS/IFO (AE#105) > container.
        return Self.effectiveDurationSeconds(
            declared: openProfile.declaredDurationSeconds,
            readerDuration: (avioProvider as? CustomIOReaderBridge)?.timeSeekableReader?.mediaDuration,
            discTitle: selectedDiscTitleDurationSeconds,
            container: container)
    }

    /// The container's duration as a content span (AE#1236). Every source but a Matroska file that starts
    /// past `spanMinimumTolerance` and declares more than its start returns the declared value at once,
    /// without a lock, as this getter always did. For that shape a correction is latched per opened
    /// context. The index walk needs `accessLock`, which a read holds for the whole of `av_read_frame`,
    /// so it only tries the lock: a caller never waits behind a remote read here, and the decisive reads
    /// (the native plan after its prewarm, the hosts after `loadIndexForAmbiguousDuration`) run while no
    /// read is in flight.
    private func containerSpanSecondsLatched() -> Double {
        guard let ctx = formatContext else { return 0 }
        guard let shape = Self.ambiguousSpanShape(ctx) else { return Self.declaredDurationSeconds(ctx) }
        if let latched = spanLatchLock.withLock({ containerSpanLatch }) { return latched }
        guard accessLock.try() else { return shape.declared }
        defer { accessLock.unlock() }
        return containerSpanSecondsLocked(ctx)
    }

    /// Caller holds `accessLock`.
    private func containerSpanSecondsLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Double {
        guard let shape = Self.ambiguousSpanShape(ctx) else { return Self.declaredDurationSeconds(ctx) }
        if let latched = spanLatchLock.withLock({ containerSpanLatch }) { return latched }
        let index = Self.indexedKeyframeExtent(ctx)
        let seconds = Self.containerSpanSeconds(
            declared: shape.declared, start: shape.start, firstIndexedKeyframe: index?.first,
            lastIndexedKeyframe: index?.last, largestIndexGap: index?.largestGap ?? 0)
        // Only a correction is latched. Matroska loads its Cues on the first seek, so an early read sees
        // the probe's keyframes alone and must not freeze the declared value before the index arrives.
        guard seconds != shape.declared else { return seconds }
        EngineLog.emit(
            "[Demuxer] AE#1236 container duration \(String(format: "%.3f", shape.declared))s is the end timestamp, "
            + "not the span (start=\(String(format: "%.3f", shape.start))s, last indexed keyframe="
            + "\(String(format: "%.3f", index?.last ?? 0))s); duration=\(String(format: "%.3f", seconds))s",
            category: .demux)
        spanLatchLock.withLock { containerSpanLatch = seconds }
        return seconds
    }

    private static func declaredDurationSeconds(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Double {
        let declared = ctx.pointee.duration
        return declared > 0 ? Double(declared) / Double(AV_TIME_BASE) : 0
    }

    /// The one shape whose Duration has two readings (`containerSpanSeconds`): Matroska, a start past the
    /// smallest tolerance, and a declared value past the start. nil for every other source.
    private static func ambiguousSpanShape(
        _ ctx: UnsafeMutablePointer<AVFormatContext>
    ) -> (declared: Double, start: Double)? {
        let start = ctx.pointee.start_time
        guard start != Int64.min, start > 0, ctx.pointee.duration > start,
              let name = ctx.pointee.iformat?.pointee.name, strstr(name, "matroska") != nil else { return nil }
        let startSeconds = Double(start) / Double(AV_TIME_BASE)
        guard startSeconds > spanMinimumTolerance else { return nil }
        return (declaredDurationSeconds(ctx), startSeconds)
    }

    /// AE#1236: loads the Matroska Cues the open deferred, when the declared duration could be an end
    /// timestamp (`containerSpanSeconds`) and the index read so far does not settle it. The native
    /// route's cue prewarm does this for its plan; the software and audio hosts take `duration` straight
    /// after the open, so they call this first. The seek goes to the content start, where a fresh read
    /// starts anyway, and is bracketed as an index pass so the head the open fetched stays retained.
    /// Any other source, a live or forward-only one, or one already corrected costs nothing.
    func loadIndexForAmbiguousDuration(timeout: TimeInterval = 10) {
        accessLock.lock()
        let startSeconds: Double? = {
            guard let ctx = formatContext, timeSeekableReader == nil,
                  let shape = Self.ambiguousSpanShape(ctx),
                  containerSpanSecondsLocked(ctx) == shape.declared else { return nil }
            return shape.start
        }()
        accessLock.unlock()
        guard let startSeconds, isSourceSeekable else { return }
        beginIndexPass()
        // The tail read first: it settles one-GOP and Cue-less files too, and when it does the Cues are
        // not needed. A tail read that could not put the position back is followed by the seek anyway.
        let positionIntact = settleAmbiguousDurationFromTail(timeout: timeout)
        let settled = spanLatchLock.withLock { containerSpanLatch != nil }
        let loaded = settled && positionIntact ? true : seekBounded(to: startSeconds, timeout: timeout)
        endIndexPass()
        EngineLog.emit("[Demuxer] AE#1236 index load for an ambiguous Matroska duration: "
                       + (loaded ? "done" : "capped") + ", duration=\(String(format: "%.3f", duration))s",
                       category: .demux)
    }

    /// AE#1236: settles an ambiguous Matroska duration from the last cluster in the file. The Cues need two
    /// keyframes a span apart, and a short clip with one GOP has one keyframe, a file muxed to a pipe has
    /// no Cues at all. The last Cluster's timestamp is on the source axis, so it lands just before
    /// `declared` for the end-timestamp writer and near `start + declared` for the span one. Reads at most
    /// `tailScanLimit` bytes from the end under a read deadline, once per opened context, and puts the read
    /// position back without a flush, so packets a caller holds stay valid. Every other file costs nothing.
    /// Call it where no read is in flight (inside an index pass). Answers false only when the position
    /// could not be put back; the caller then has to reposition before the next read.
    @discardableResult
    func settleAmbiguousDurationFromTail(timeout: TimeInterval = 10) -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext, timeSeekableReader == nil, isSourceSeekable,
              let shape = Self.ambiguousSpanShape(ctx),
              spanLatchLock.withLock({ containerSpanLatch == nil && !tailSpanRead }),
              containerSpanSecondsLocked(ctx) == shape.declared else { return true }
        spanLatchLock.withLock { tailSpanRead = true }
        // A keyframe past the declared value already says span; there is nothing left to settle.
        if let index = Self.indexedKeyframeExtent(ctx), index.last > shape.declared { return true }
        guard probeControl?.isStopped != true, !isCloseRequested,
              let pb = ctx.pointee.pb, let scale = Self.matroskaTimestampScale(ctx) else { return true }
        let size = avio_size(pb)
        guard size > 0 else { return true }
        let resume = avio_tell(pb)
        avioProvider?.beginReadDeadline(secondsFromNow: timeout)
        let found = Self.scanTailForLastCluster(size: size) { offset, count in
            clearLatchedReadStateLocked(ctx)
            guard avio_seek(pb, offset, SEEK_SET) == offset else { return nil }
            var chunk = [UInt8](repeating: 0, count: count)
            let got = chunk.withUnsafeMutableBufferPointer { avio_read(pb, $0.baseAddress, Int32(count)) }
            return got == Int32(count) && avioProvider?.readDeadlineFired != true ? chunk : nil
        }
        avioProvider?.endReadDeadline()
        clearLatchedReadStateLocked(ctx)
        let restored = avio_seek(pb, resume, SEEK_SET) == resume
        if !restored {
            finishByteSpaceRepositionLocked(ctx)
            EngineLog.emit("[Demuxer] AE#1236 tail read could not restore the read position; the caller repositions",
                           category: .demux)
        }
        let last = found.ticks.map { Double($0) * scale }
        let settled = last.flatMap { Self.tailSpanSeconds(declared: shape.declared, start: shape.start, lastTimestamp: $0) }
        EngineLog.emit(
            "[Demuxer] AE#1236 tail read for an ambiguous Matroska duration (\(found.bytesRead) bytes): last cluster at "
            + (last.map { String(format: "%.3f", $0) + "s" } ?? "none found")
            + ", declared=\(String(format: "%.3f", shape.declared))s start=\(String(format: "%.3f", shape.start))s -> "
            + (settled.map { String(format: "%.3f", $0) + "s" } ?? "undecided, declared value kept"),
            category: .demux)
        if let settled { spanLatchLock.withLock { containerSpanLatch = settled } }
        return restored
    }

    /// The first tail chunk matches the suffix the reader fetches at open, so a small file costs no request.
    nonisolated static let tailScanFirstChunk: Int64 = 64 << 10
    nonisolated static let tailScanChunk: Int64 = 1 << 20
    /// ffmpeg closes a cluster at 5 MiB or 5 s, mkvmerge earlier, so the last cluster starts inside this.
    nonisolated static let tailScanLimit: Int64 = 8 << 20

    /// Fills one buffer backwards from the end of the file, chunk by chunk, and scans only what each
    /// chunk added (plus the bytes a Cluster header straddling the seam needs). `read` answers the bytes
    /// at an offset, or nil to stop.
    nonisolated static func scanTailForLastCluster(
        size: Int64, read: (_ offset: Int64, _ count: Int) -> [UInt8]?
    ) -> (ticks: Int64?, bytesRead: Int) {
        let total = Int(min(size, tailScanLimit))
        var buffer = [UInt8](repeating: 0, count: total)
        var floor = total
        while floor > 0 {
            let step = floor == total ? tailScanFirstChunk : tailScanChunk
            let count = min(Int(step), floor)
            guard let chunk = read(size - Int64(total - floor) - Int64(count), count), chunk.count == count else { break }
            buffer.replaceSubrange((floor - count)..<floor, with: chunk)
            let previousFloor = floor
            floor -= count
            let ceiling = previousFloor == total ? total : previousFloor + 8
            if let ticks = lastMatroskaClusterTicks(in: buffer, scanFrom: floor, scanCeiling: ceiling) {
                return (ticks, total - floor)
            }
        }
        return (nil, total - floor)
    }

    /// Seconds per Matroska timestamp tick. libavformat gives a Matroska track the segment's TimestampScale
    /// times its own TrackTimestampScale as its time base, and a Cluster's timestamp counts in the segment
    /// scale alone. They agree when every track shares one time base; otherwise nil, since that is a
    /// file with a track scale and the cluster unit cannot be read off the streams.
    static func matroskaTimestampScale(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Double? {
        var shared: AVRational?
        for i in 0..<Int(ctx.pointee.nb_streams) {
            // An attached file is no track and keeps libavformat's default time base.
            if let stream = ctx.pointee.streams[i],
               stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT
                || stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC != 0 { continue }
            guard let tb = ctx.pointee.streams[i]?.pointee.time_base, tb.num > 0, tb.den > 0 else { return nil }
            if let s = shared, av_cmp_q(s, tb) != 0 { return nil }
            shared = tb
        }
        return shared.map { Double($0.num) / Double($0.den) }
    }

    /// The largest distance before `declared` at which the last block still reads as the end-timestamp
    /// writer's last packet. ffmpeg's Duration is that packet's end, so it trails by a frame or a subtitle
    /// cue; a span-writer file whose own end lies this close to `declared` would have to be truncated.
    nonisolated static let tailEndTolerance: Double = 10

    /// AE#1236: decides an ambiguous duration from the source time of the last block. At most
    /// `tailEndTolerance` before `declared` and no more than half a second past it is the end-timestamp
    /// writer and answers `declared - start`; further past `declared` is the span writer and answers
    /// `declared`. Anything else (a block before the start, or far short of both ends) answers nil.
    nonisolated static func tailSpanSeconds(declared: Double, start: Double, lastTimestamp: Double) -> Double? {
        guard declared > start, start > spanMinimumTolerance, lastTimestamp >= start else { return nil }
        if lastTimestamp > declared + 0.5 { return declared }
        guard declared - lastTimestamp <= tailEndTolerance else { return nil }
        return declared - start
    }

    /// The source time, in Matroska ticks, of the last block in the last whole Cluster header found in
    /// `bytes`: the Cluster's Timestamp plus the largest relative timestamp of the blocks that follow it
    /// inside `bytes`. nil when no Cluster header with a Timestamp is found.
    nonisolated static func lastMatroskaClusterTicks(
        in bytes: [UInt8], scanFrom floor: Int = 0, scanCeiling: Int? = nil
    ) -> Int64? {
        guard bytes.count >= 8 else { return nil }
        var i = min(scanCeiling ?? bytes.count, bytes.count) - 4
        while i >= floor {
            defer { i -= 1 }
            guard bytes[i] == 0x1F, bytes[i + 1] == 0x43, bytes[i + 2] == 0xB6, bytes[i + 3] == 0x75,
                  let size = ebmlVarint(bytes, at: i + 4) else { continue }
            var p = i + 4 + size.length
            let clusterEnd = size.isUnknown ? bytes.count : min(bytes.count, p + Int(clamping: size.value))
            // ffmpeg writes a CRC-32 element first; the Timestamp follows.
            if p + 6 <= bytes.count, bytes[p] == 0xBF, bytes[p + 1] == 0x84 { p += 6 }
            guard p + 2 <= bytes.count, bytes[p] == 0xE7, let tsSize = ebmlVarint(bytes, at: p + 1),
                  !tsSize.isUnknown, (1...8).contains(tsSize.value),
                  p + 1 + tsSize.length + Int(tsSize.value) <= bytes.count else { continue }
            var ticks: UInt64 = 0
            let tsStart = p + 1 + tsSize.length
            for b in bytes[tsStart..<(tsStart + Int(tsSize.value))] { ticks = (ticks << 8) | UInt64(b) }
            // A Cluster ID inside block payload can pass the checks above; its "timestamp" is garbage.
            // 2^53 ticks is far past any real file, and keeps the sum below from overflowing.
            guard ticks < 1 << 53 else { continue }
            return Int64(ticks) + maxRelativeBlockTicks(bytes, from: tsStart + Int(tsSize.value), to: clusterEnd)
        }
        return nil
    }

    /// The largest relative timestamp of the SimpleBlocks and BlockGroups between `from` and `to`,
    /// or 0. Stops at the first element that does not read or runs past `to`.
    private nonisolated static func maxRelativeBlockTicks(_ bytes: [UInt8], from: Int, to end: Int) -> Int64 {
        var p = from
        var best: Int64 = 0
        while p < end {
            guard let id = ebmlID(bytes, at: p), let size = ebmlVarint(bytes, at: p + id.length),
                  !size.isUnknown else { break }
            let body = p + id.length + size.length
            let next = body + Int(clamping: size.value)
            switch id.value {
            case 0xA3: // SimpleBlock
                if let rel = blockRelativeTicks(bytes, at: body, end: min(next, end)) { best = max(best, rel) }
            case 0xA0: // BlockGroup: the Block inside it
                var q = body
                while q < min(next, end), let inner = ebmlID(bytes, at: q),
                      let innerSize = ebmlVarint(bytes, at: q + inner.length), !innerSize.isUnknown {
                    let innerBody = q + inner.length + innerSize.length
                    if inner.value == 0xA1,
                       let rel = blockRelativeTicks(bytes, at: innerBody, end: min(next, end)) { best = max(best, rel) }
                    q = innerBody + Int(clamping: innerSize.value)
                }
            default: break
            }
            guard next > p else { break }
            p = next
        }
        return best
    }

    private nonisolated static func blockRelativeTicks(_ bytes: [UInt8], at p: Int, end: Int) -> Int64? {
        guard let track = ebmlVarint(bytes, at: p) else { return nil }
        let q = p + track.length
        guard q + 2 <= min(end, bytes.count) else { return nil }
        return Int64(Int16(bitPattern: UInt16(bytes[q]) << 8 | UInt16(bytes[q + 1])))
    }

    /// An EBML size: its byte length, value, and whether all value bits are set (unknown size).
    nonisolated static func ebmlVarint(_ bytes: [UInt8], at p: Int) -> (length: Int, value: UInt64, isUnknown: Bool)? {
        guard p < bytes.count, bytes[p] != 0 else { return nil }
        let length = bytes[p].leadingZeroBitCount + 1
        guard p + length <= bytes.count else { return nil }
        var value = UInt64(bytes[p] & (0xFF >> length))
        for b in bytes[(p + 1)..<(p + length)] { value = (value << 8) | UInt64(b) }
        let allOnes = (UInt64(1) << (7 * length)) - 1
        return (length, value, value == allOnes)
    }

    /// An EBML element ID with its marker bits kept, up to four bytes.
    private nonisolated static func ebmlID(_ bytes: [UInt8], at p: Int) -> (length: Int, value: UInt32)? {
        guard p < bytes.count, bytes[p] != 0 else { return nil }
        let length = bytes[p].leadingZeroBitCount + 1
        guard length <= 4, p + length <= bytes.count else { return nil }
        var value: UInt32 = 0
        for b in bytes[p..<(p + length)] { value = (value << 8) | UInt32(b) }
        return (length, value)
    }

    /// Where a cue prewarm on this demuxer seeks: `HLSVideoEngine.cuePrewarmTargetSeconds` past the earliest
    /// keyframe the open already indexed, or past zero when none is. The demuxer loads its whole index on any
    /// seek, and this one stays in the head the open read without falling below index entry 0.
    var indexPrewarmTargetSeconds: Double {
        accessLock.lock()
        defer { accessLock.unlock() }
        let first = formatContext.flatMap { Self.indexedKeyframeExtent($0)?.first } ?? 0
        return (first.isFinite && first > 0 ? first : 0) + HLSVideoEngine.cuePrewarmTargetSeconds
    }

    /// First and last keyframe the container's own index names, and the largest gap between two of them, in seconds
    /// on the source axis. Taken from the best video stream, else the first stream that has an index.
    static func indexedKeyframeExtent(
        _ ctx: UnsafeMutablePointer<AVFormatContext>
    ) -> (first: Double, last: Double, largestGap: Double)? {
        let best = av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0)
        var order: [Int] = best >= 0 ? [Int(best)] : []
        order += (0..<Int(ctx.pointee.nb_streams)).filter { $0 != Int(best) }
        for i in order {
            guard let stream = ctx.pointee.streams[i] else { continue }
            let tb = stream.pointee.time_base
            let count = avformat_index_get_entries_count(stream)
            guard tb.num > 0, tb.den > 0, count > 0 else { continue }
            let scale = Double(tb.num) / Double(tb.den)
            var times: [Double] = []
            for e in 0..<count {
                guard let entry = avformat_index_get_entry(stream, e), entry.pointee.flags & 0x0001 != 0,
                      entry.pointee.timestamp != Int64.min else { continue }
                times.append(Double(entry.pointee.timestamp) * scale)
            }
            guard !times.isEmpty else { continue }
            times.sort()
            let gap = zip(times, times.dropFirst()).map { $1 - $0 }.max() ?? 0
            return (times[0], times[times.count - 1], gap)
        }
        return nil
    }

    /// AE#1236: Matroska's Duration has two readings in the wild. mkvmerge writes the content span; ffmpeg
    /// writes the end timestamp, since a Matroska segment counts from 0. On a source that starts at 0 they
    /// agree, so only a non-zero start can tell them apart, and the header cannot: a 15.8 s clip cut at
    /// 3904.5 s declares 3920.3 s, and the plan built 523 segments over a file that has three.
    ///
    /// The container's own index can. Under the span reading the last keyframe sits within one GOP of
    /// `start + declared`, so it lies past `declared` as soon as the start is longer than a GOP. A last
    /// keyframe at or before `declared`, close to it, and far short of `start + declared` is the
    /// end-timestamp writer, and the span is `declared - start`. The index has to cover at least half
    /// of that span, so a few keyframes the probe read near the start cannot pass for the Cues. "Close"
    /// is the tolerance, two of the index's largest gaps and at least 30 s, and the start has to exceed
    /// it, since the two readings differ by exactly the start. Otherwise the declared value stands.
    /// The smallest distance `containerSpanSeconds` treats as telling its two readings apart.
    nonisolated static let spanMinimumTolerance: Double = 30

    nonisolated static func containerSpanSeconds(
        declared: Double, start: Double, firstIndexedKeyframe: Double?, lastIndexedKeyframe: Double?,
        largestIndexGap: Double
    ) -> Double {
        guard declared > 0, start > 0, declared > start, largestIndexGap > 0,
              let first = firstIndexedKeyframe, let last = lastIndexedKeyframe,
              first >= start, last > first, last <= declared else { return declared }
        let span = declared - start
        // An index that covers less than half of it is a few probed keyframes, not the Cues.
        guard (last - first) / span >= 0.5 else { return declared }
        let tolerance = max(spanMinimumTolerance, 2 * largestIndexGap)
        // The two readings differ by the start, so a start inside the tolerance cannot be told apart.
        guard start > tolerance, declared - last <= tolerance else { return declared }
        return span
    }

    /// AVFormatContext.bit_rate in bps, or 0 if unknown. Used by
    /// HLSVideoEngine.masterBandwidth to populate HLS BANDWIDTH attributes.
    ///
    /// A disc title takes its rate from its own size over its playlist duration instead, whenever
    /// libavformat produced one. libavformat divides the source size by the duration it read off the
    /// timestamps, and that duration is as unreliable over a multi-clip title whose clips restart their
    /// clock as it is for `duration` (AE#105): a 6537 s title whose two clips both start at 11.6 s probed
    /// as 388 s, and its 54.6 GB declared 1.1 Gbit/s on average and 2.25 Gbit/s at peak, a variant no
    /// AVPlayer ever chose (it waited with no item to play). A title libavformat gives no rate for keeps
    /// the 0 and the caller's over-declared fallback.
    var bitRate: Int64 {
        guard let ctx = formatContext else { return 0 }
        let declared = ctx.pointee.bit_rate
        guard declared > 0, let titleSeconds = selectedDiscTitleDurationSeconds, let pb = ctx.pointee.pb else {
            return declared
        }
        let size = avio_size(pb)
        guard size > 0 else { return declared }
        return Self.discBitRate(sizeBytes: size, titleSeconds: titleSeconds, fallback: declared)
    }

    /// The average rate a connection is measured against (AE#1504), 0 when it is not known well enough. A
    /// Matroska file that may declare its end timestamp as its duration (AE#1236) understates its rate, up to
    /// 248 times in that report, and the Cues that settle it are not read yet when the open asks.
    private var sourceBytesPerSecond: Double {
        guard let ctx = formatContext, Self.ambiguousSpanShape(ctx) == nil else { return 0 }
        return Double(bitRate) / 8
    }

    /// A host-declared size over a short title can pass Int64.max, which traps the conversion (audit DMX-202).
    static func discBitRate(sizeBytes: Int64, titleSeconds: Double, fallback: Int64) -> Int64 {
        let rate = (Double(sizeBytes) * 8 / titleSeconds).rounded()
        guard rate.isFinite, rate >= 0, rate < 9.2e18 else { return fallback }
        return Int64(rate)
    }

    /// AVFormatContext.start_time in AV_TIME_BASE units. Non-zero on re-muxed
    /// MKV/TS; subtract from packet PTS for file-relative playback time.
    var formatStartTime: Int64 {
        guard let ctx = formatContext else { return 0 }
        return ctx.pointee.start_time
    }

    /// Index of the best video stream, or -1.
    /// Clamped: av_find_best_stream returns AVERROR_STREAM_NOT_FOUND (-1381258232)
    /// on failure, not -1; normalize to -1 to avoid garbage in logs.
    var videoStreamIndex: Int32 {
        answeredFromStreams(\.videoStreamIndex) { self.bestVideoStreamIndexLocked($0) }
    }

    /// True if `index` names a video stream. Live producer uses this to detect
    /// an SSAI program change that introduces a new video PID mid-stream.
    func isVideoStream(_ index: Int32) -> Bool {
        accessLock.lock(); defer { accessLock.unlock() }
        guard let ctx = formatContext, index >= 0, index < ctx.pointee.nb_streams,
              let stream = ctx.pointee.streams[Int(index)] else { return false }
        return stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO
    }

    func isAudioStream(_ index: Int32) -> Bool {
        accessLock.lock(); defer { accessLock.unlock() }
        guard let ctx = formatContext, index >= 0, index < ctx.pointee.nb_streams,
              let stream = ctx.pointee.streams[Int(index)] else { return false }
        return stream.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
    }

    /// An audio stream a host may ask for by index: audio, and not one `audioTrackInfos()` leaves out.
    /// A host that saved the index of an unidentified track before AE#1301 would otherwise still get it.
    func isSelectableAudioStream(_ index: Int32) -> Bool {
        accessLock.lock(); defer { accessLock.unlock() }
        guard let ctx = formatContext, index >= 0, index < ctx.pointee.nb_streams,
              let par = ctx.pointee.streams[Int(index)]?.pointee.codecpar else { return false }
        return par.pointee.codec_type == AVMEDIA_TYPE_AUDIO
            && !Self.isUnidentifiedAudio(codecID: par.pointee.codec_id, codecType: par.pointee.codec_type)
    }


    /// Best audio stream index, or -1 (same AVERROR_STREAM_NOT_FOUND clamp as videoStreamIndex).
    /// GOTCHA: av_find_best_stream skips streams with no channels/sample_rate (live MPEG-TS
    /// probe may leave them that way). Use `firstAudioStreamIndexByType` as fallback.
    var audioStreamIndex: Int32 {
        answeredFromStreams(\.audioStreamIndex) { Self.bestAudioStreamIndex($0) }
    }

    /// First audio stream by codec_type regardless of codecpar completeness.
    /// Fallback for live MPEG-TS where av_find_best_stream skips empty-codecpar
    /// streams; the engine's live AAC codecpar repair fills them downstream.
    var firstAudioStreamIndexByType: Int32 {
        answeredFromStreams(\.firstAudioStreamIndexByType) { Self.firstAudioStreamIndexByType($0) }
    }

    func audioTrackInfos() -> [TrackInfo] {
        answeredFromStreams(\.audioTracks) { trackInfos(in: $0, ofType: AVMEDIA_TYPE_AUDIO) }
    }

    func subtitleTrackInfos() -> [TrackInfo] {
        answeredFromStreams(\.subtitleTracks) { trackInfos(in: $0, ofType: AVMEDIA_TYPE_SUBTITLE) }
    }

    /// Runs `compute` over the live format context under `accessLock` when the lock is free, and
    /// remembers the answer; answers from the last snapshot when a read holds it (audit DMX-108).
    /// `try`, not `lock`, for the reason `stream(at:)` gives: a caller on the main actor must not
    /// wait out a network read.
    private func answeredFromStreams<T>(
        _ field: WritableKeyPath<TrackSnapshot, T>,
        _ compute: (UnsafeMutablePointer<AVFormatContext>) -> T
    ) -> T {
        if accessLock.try() {
            defer { accessLock.unlock() }
            let answer = formatContext.map(compute) ?? TrackSnapshot()[keyPath: field]
            streamTableLock.lock()
            trackSnapshot[keyPath: field] = answer
            streamTableLock.unlock()
            return answer
        }
        streamTableLock.lock()
        defer { streamTableLock.unlock() }
        return trackSnapshot[keyPath: field]
    }

    private static func bestStreamIndex(_ ctx: UnsafeMutablePointer<AVFormatContext>,
                                        _ type: AVMediaType) -> Int32 {
        max(-1, av_find_best_stream(ctx, type, -1, -1, nil, 0))
    }

    /// The best video stream; for a split Dolby Vision source always the base layer, which libavformat's own score
    /// can give to the enhancement track when both declare the same disposition. Caller holds `accessLock`.
    private func bestVideoStreamIndexLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Int32 {
        let best = Self.bestStreamIndex(ctx, AVMEDIA_TYPE_VIDEO)
        if let layers = doviLayers, best == layers.enhancement { return layers.base }
        return best
    }

    private static func firstAudioStreamIndexByType(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Int32 {
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
                  !Self.isUnidentifiedAudio(codecID: codecpar.pointee.codec_id,
                                            codecType: codecpar.pointee.codec_type) else { continue }
            return Int32(i)
        }
        return -1
    }

    /// An audio stream libavformat never put a name to: Matroska with a CodecID it does not know, a
    /// transport stream type with no codec behind it. It carries `AV_CODEC_ID_NONE` after the probe,
    /// nothing can decode it, and the track list showed it as "Track N (none)" (AE#1301). It stays in
    /// the container and out of every list, pick and fallback. The live AAC repair cannot rescue it
    /// either, since that one needs the codec id to already say AAC.
    static func isUnidentifiedAudio(codecID: AVCodecID, codecType: AVMediaType) -> Bool {
        codecType == AVMEDIA_TYPE_AUDIO && codecID == AV_CODEC_ID_NONE
    }

    /// `av_find_best_stream` ranks the default disposition first and never asks for a codec, so a
    /// container that flags its unidentified track default hands that one back (AE#1301). Then the
    /// identified streams are ranked the way libavformat ranks them (`avformat.c`): a track not marked
    /// hearing or visually impaired first, then the default flag, then bitrate. libavformat's frame
    /// count sits between the last two, but it lives in the private `FFStream`, so ties go to the
    /// earlier stream instead.
    private static func bestAudioStreamIndex(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Int32 {
        let best = bestStreamIndex(ctx, AVMEDIA_TYPE_AUDIO)
        guard best >= 0, let codecpar = ctx.pointee.streams[Int(best)]?.pointee.codecpar,
              isUnidentifiedAudio(codecID: codecpar.pointee.codec_id,
                                  codecType: codecpar.pointee.codec_type) else { return best }
        var pick: (index: Int32, rank: (Int32, Int64))?
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i], let par = stream.pointee.codecpar,
                  par.pointee.codec_type == AVMEDIA_TYPE_AUDIO,
                  par.pointee.codec_id != AV_CODEC_ID_NONE,
                  par.pointee.sample_rate > 0, par.pointee.ch_layout.nb_channels > 0 else { continue }
            let rank = (audioDispositionRank(stream.pointee.disposition), par.pointee.bit_rate)
            if pick == nil || rank > pick!.rank { pick = (Int32(i), rank) }
        }
        return pick?.index ?? -1
    }

    /// libavformat's disposition score in `av_find_best_stream`: one point for not being an
    /// accessibility track, one for the default flag.
    static func audioDispositionRank(_ disposition: Int32) -> Int32 {
        let impaired = AV_DISPOSITION_HEARING_IMPAIRED | AV_DISPOSITION_VISUAL_IMPAIRED
        return ((disposition & impaired) == 0 ? 1 : 0) + ((disposition & AV_DISPOSITION_DEFAULT) != 0 ? 1 : 0)
    }

    private func trackInfos(in ctx: UnsafeMutablePointer<AVFormatContext>,
                            ofType type: AVMediaType) -> [TrackInfo] {
        var tracks: [TrackInfo] = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  codecpar.pointee.codec_type == type,
                  !Self.isUnidentifiedAudio(codecID: codecpar.pointee.codec_id,
                                            codecType: codecpar.pointee.codec_type) else { continue }
            tracks.append(trackInfo(from: stream, index: i))
        }
        return tracks
    }

    private static func subtitleStreamIndices(in ctx: UnsafeMutablePointer<AVFormatContext>) -> Set<Int32> {
        var indices: Set<Int32> = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE else { continue }
            indices.insert(Int32(i))
        }
        return indices
    }

    private static func splitDisplaySetSubtitleStreamIndices(
        in ctx: UnsafeMutablePointer<AVFormatContext>
    ) -> Set<Int32> {
        guard let formatName = ctx.pointee.iformat?.pointee.name,
              String(cString: formatName).split(separator: ",").contains("mpegts")
        else { return [] }
        var indices: Set<Int32> = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE,
                  codecpar.pointee.codec_id == AV_CODEC_ID_HDMV_PGS_SUBTITLE else { continue }
            indices.insert(Int32(i))
        }
        return indices
    }

    /// Caller holds `accessLock`.
    private func buildTrackSnapshotLocked() -> TrackSnapshot {
        guard let ctx = formatContext else { return TrackSnapshot() }
        return TrackSnapshot(
            videoStreamIndex: bestVideoStreamIndexLocked(ctx),
            audioStreamIndex: Self.bestAudioStreamIndex(ctx),
            firstAudioStreamIndexByType: Self.firstAudioStreamIndexByType(ctx),
            audioTracks: trackInfos(in: ctx, ofType: AVMEDIA_TYPE_AUDIO),
            subtitleTracks: trackInfos(in: ctx, ofType: AVMEDIA_TYPE_SUBTITLE),
            subtitleStreamIndices: Self.subtitleStreamIndices(in: ctx),
            splitDisplaySetSubtitleStreamIndices: Self.splitDisplaySetSubtitleStreamIndices(in: ctx))
    }

    /// #112: PGS subtitle streams whose display sets arrive split across PES packets and need
    /// reassembly in the SubtitlePacketStore. Only the MPEG-TS demuxer splits them (Blu-ray
    /// authoring: PCS|WDS|PDS|ODS|END as separate PES packets, some without a PTS); Matroska
    /// carries one complete set per packet and must NOT be assembled (converters there strip
    /// the trailing END, which the decoder's synthetic-END flush rescues per packet).
    /// #151: every AVMEDIA_TYPE_SUBTITLE stream index; the forward prefetcher's route + keep set.
    func subtitleStreamIndices() -> Set<Int32> {
        answeredFromStreams(\.subtitleStreamIndices) { Self.subtitleStreamIndices(in: $0) }
    }

    /// #230: the stream whose packets pace the subtitle side reader's forward park, or -1.
    ///
    /// The park can only be evaluated on a packet the loop actually receives, and with every
    /// non-subtitle stream on `AVDISCARD_ALL` the only packets that arrive are subtitle packets.
    /// Between two cues the reader therefore has no control point at all: a single `av_read_frame`
    /// call walks however many bytes lie between them, and on a sparse or forced track that is the
    /// rest of the file. Delivering one non-subtitle stream at `AVDISCARD_NONKEY` restores a
    /// control point without restoring the payload: video yields one packet per IRAP, which is the
    /// natural granularity for a 60 s park window.
    ///
    /// Video is preferred because `AVDISCARD_NONKEY` genuinely thins it; audio (where every packet
    /// is a keyframe, so nothing is thinned) is the fallback, and its packets are small. Selection
    /// walks `codec_type` rather than `av_find_best_stream` because the side demuxer opts out of
    /// `find_stream_info` (#87), so codecpar may be incomplete and cover art is still typed as
    /// video (`reclassifyAttachedPictures` does not run either). A cover-art stream would deliver
    /// exactly one packet and pace nothing, so it is excluded by disposition.
    func prefetchPacingStreamIndex() -> Int32 {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return -1 }
        var audioFallback: Int32 = -1
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  !Self.isAttachedPicture(disposition: stream.pointee.disposition) else { continue }
            switch codecpar.pointee.codec_type {
            case AVMEDIA_TYPE_VIDEO:
                return Int32(i)
            case AVMEDIA_TYPE_AUDIO where audioFallback < 0:
                audioFallback = Int32(i)
            default:
                continue
            }
        }
        return audioFallback
    }

    static func isMPEGTS(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        ctx.pointee.iformat.map { String(cString: $0.pointee.name) == "mpegts" } ?? false
    }

    /// Name libavformat gave the container it opened ("matroska,webm", "mpegts", "mov,mp4,m4a,3gp,3g2,mj2"),
    /// nil before open. This is what the demuxer is actually reading, which on a remux or transcode session
    /// is the delivered container and not the one the library holds; the two differ exactly when a host's
    /// server-side metadata would mislead.
    var containerFormatName: String? {
        guard let ctx = formatContext, let name = ctx.pointee.iformat?.pointee.name else { return nil }
        return String(cString: name)
    }

    /// A loose MPEG-TS file as a TV recorder writes it (AE#1348). Discs and files taken off a Blu-ray are
    /// transport streams too, the latter with 192-byte packets.
    var isBroadcastRecording: Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard !isDiscSource, containerFormatName == "mpegts", let priv = formatContext?.pointee.priv_data else { return false }
        var packetSize: Int64 = 0
        return av_opt_get_int(priv, "ts_packetsize", 0, &packetSize) >= 0
            && packetSize > 0 && packetSize != Int64(AVIOReader.m2tsPacketStride)
    }

    /// The `mp4` demuxer reads this source (the libavformat name "mov,mp4,m4a,3gp,3g2,mj2").
    var isFragmentedMP4Container: Bool {
        containerFormatName?.split(separator: ",").contains("mp4") == true
    }

    func splitDisplaySetSubtitleStreamIndices() -> Set<Int32> {
        answeredFromStreams(\.splitDisplaySetSubtitleStreamIndices) {
            Self.splitDisplaySetSubtitleStreamIndices(in: $0)
        }
    }

    /// Load-time only (the probe demuxer has no reader yet), so it takes `accessLock` outright
    /// rather than answering from a snapshot: it reads the attached picture's bytes.
    func mediaMetadata() -> MediaMetadata {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else {
            return MediaMetadata(title: nil, artist: nil, album: nil, artworkData: nil)
        }
        let dict = ctx.pointee.metadata
        return MediaMetadata.from(
            title: metadataValue(dict, key: "title"),
            artist: metadataValue(dict, key: "artist"),
            album: metadataValue(dict, key: "album"),
            albumArtist: metadataValue(dict, key: "album_artist"),
            artworkData: attachedPictureData()
        )
    }

    /// One container chapter as read off `AVChapter`, decoupled from the C struct so the mapping
    /// below is a pure function.
    struct RawContainerChapter: Equatable {
        let start: Double
        let end: Double
        let title: String?
    }

    /// Map raw container chapters onto the public model: sorted by start, re-ided sequentially so ids
    /// stay stable list indices for hosts, untitled entries numbered "Chapter N" (matching the disc
    /// naming).
    ///
    /// A chapter's declared end is never trusted for its duration when a successor exists, because
    /// real-world MKV muxes routinely write `end == start`; the duration runs to the next chapter's
    /// start instead. The last entry has no successor, so it falls back to its declared end, and
    /// then to the container duration when that end is degenerate too, which is the same mux bug
    /// landing on the one chapter the next-start rule cannot cover.
    static func chapterInfos(from raw: [RawContainerChapter], containerDuration: Double?) -> [ChapterInfo] {
        let sorted = raw.sorted { $0.start < $1.start }
        return sorted.enumerated().map { i, ch in
            let end: Double
            if i + 1 < sorted.count {
                end = sorted[i + 1].start
            } else if ch.end > ch.start {
                end = ch.end
            } else if let duration = containerDuration, duration > ch.start {
                end = duration
            } else {
                end = ch.start
            }
            let trimmed = ch.title?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (trimmed?.isEmpty == false) ? trimmed! : "Chapter \(i + 1)"
            return ChapterInfo(id: i, name: name,
                               startSeconds: ch.start,
                               durationSeconds: Swift.max(0, end - ch.start))
        }
    }

    /// Container (Matroska/MP4) chapters as the container states them, on the source axis, plus what the
    /// published axis needs later: the container duration and the container start (the origin the
    /// playback clock begins at). Snapshotted at probe time because the probe is closed before the route
    /// is known, and a reopen of the same source must rebuild the list without re-probing.
    struct ContainerChapterSource: Equatable {
        let chapters: [RawContainerChapter]
        let containerDuration: Double?
        let formatStartSeconds: Double
        /// `resolvedSourceStartOrigin`: the container start, backed up by the video stream's own start when
        /// the container does not state one. The software host anchors its clock on this origin.
        let sourceStartOrigin: Double

        func withContainerDuration(_ seconds: Double) -> ContainerChapterSource {
            ContainerChapterSource(chapters: chapters, containerDuration: seconds,
                                   formatStartSeconds: formatStartSeconds, sourceStartOrigin: sourceStartOrigin)
        }
    }

    /// The container's chapters, or nil when the container declares none.
    func containerChapterSource() -> ContainerChapterSource? {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext,
              ctx.pointee.nb_chapters > 0,
              let chapterList = ctx.pointee.chapters else { return nil }

        var raw: [RawContainerChapter] = []
        raw.reserveCapacity(Int(ctx.pointee.nb_chapters))
        for i in 0..<Int(ctx.pointee.nb_chapters) {
            guard let chapter = chapterList[i]?.pointee else { continue }
            let tb = chapter.time_base
            // num == 0 would scale every timestamp to zero, collapsing the whole list onto 0 s.
            guard tb.den > 0, tb.num > 0, chapter.start != Int64.min else { continue }
            let scale = Double(tb.num) / Double(tb.den)
            let start = Swift.max(0, Double(chapter.start) * scale)
            let end = chapter.end != Int64.min ? Double(chapter.end) * scale : start
            raw.append(RawContainerChapter(
                start: start,
                end: end,
                title: metadataValue(chapter.metadata, key: "title")
            ))
        }
        guard !raw.isEmpty else { return nil }
        let span = containerSpanSecondsLocked(ctx)
        let containerDuration = span > 0 ? span : nil
        let formatStart = ctx.pointee.start_time
        let formatStartSeconds = formatStart != Int64.min && formatStart > 0
            ? Double(formatStart) / Double(AV_TIME_BASE) : 0
        return ContainerChapterSource(chapters: raw, containerDuration: containerDuration,
                                      formatStartSeconds: formatStartSeconds,
                                      sourceStartOrigin: sourceStartOriginLocked(ctx))
    }

    /// Container chapters on the published axis: every start and end moved back by `origin` (the
    /// container start the playback clock begins at), so a published start is the value `seek(to:)` and
    /// `currentTime` use for that moment. A chapter that lies wholly before the origin is left out; one
    /// that starts before it is clamped to the content start.
    ///
    /// "Wholly before" is judged on the effective end, not the declared one: a chapter runs to the next
    /// chapter's start, and only the last falls back to its declared end (when it is after its start) and
    /// then to the container duration. MKVs routinely write `end == start`, so a declared end of 0 on a
    /// chapter that really runs for minutes must not drop it.
    static func chapterInfos(_ source: ContainerChapterSource, origin: Double) -> [ChapterInfo] {
        let sorted = source.chapters.sorted { $0.start < $1.start }
        let onContent = sorted.enumerated().compactMap { i, ch -> RawContainerChapter? in
            if origin > 0 {
                let effectiveEnd: Double
                if i + 1 < sorted.count {
                    effectiveEnd = sorted[i + 1].start
                } else if ch.end > ch.start {
                    effectiveEnd = ch.end
                } else {
                    effectiveEnd = Swift.max(ch.start, source.containerDuration.map { $0 + origin } ?? ch.start)
                }
                guard effectiveEnd > origin else { return nil }
            }
            return RawContainerChapter(start: Swift.max(0, ch.start - origin),
                                       end: Swift.max(0, ch.end - origin),
                                       title: ch.title)
        }
        return chapterInfos(from: onContent, containerDuration: source.containerDuration)
    }

    private func attachedPictureData() -> Data? {
        guard let ctx = formatContext else { return nil }
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  (stream.pointee.disposition & AV_DISPOSITION_ATTACHED_PIC) != 0
            else { continue }
            let pkt = stream.pointee.attached_pic
            guard pkt.size > 0, let dataPtr = pkt.data else { return nil }
            return Data(bytes: dataPtr, count: Int(pkt.size))
        }
        return nil
    }

    /// AE#1127: the track list is rebuilt on many reads and the extradata never changes under a
    /// stream, so each header is split once.
    private let assHeaderSplitLock = NSLock()
    private var assHeaderSplits: [Int: (extradata: Data, header: String?, events: [ASSHeaderEvent])] = [:]

    private func splitASSHeader(_ extradata: Data, streamIndex: Int) -> (String?, [ASSHeaderEvent]) {
        assHeaderSplitLock.lock()
        if let cached = assHeaderSplits[streamIndex], cached.extradata == extradata {
            assHeaderSplitLock.unlock()
            return (cached.header, cached.events)
        }
        assHeaderSplitLock.unlock()
        // MKV CodecPrivate is frequently NUL-terminated; strip NULs so libass
        // (C-string-style parser) doesn't silently stop before host-appended content.
        var header: String? = nil
        var events: [ASSHeaderEvent] = []
        if let text = String(data: extradata, encoding: .utf8)?.replacingOccurrences(of: "\0", with: "") {
            (header, events) = ASSHeaderEvents.split(text)
        }
        assHeaderSplitLock.lock()
        assHeaderSplits[streamIndex] = (extradata, header, events)
        assHeaderSplitLock.unlock()
        return (header, events)
    }

    private func trackInfo(from stream: UnsafeMutablePointer<AVStream>, index: Int) -> TrackInfo {
        let codecpar = stream.pointee.codecpar!
        let codecName: String
        if let codec = avcodec_find_decoder(codecpar.pointee.codec_id) {
            codecName = String(cString: codec.pointee.name)
        } else if let namePtr = avcodec_get_name(codecpar.pointee.codec_id) {
            // No decoder built (e.g. eia_608): fall back to the codec-descriptor name so the track is
            // identifiable. #77 routes in-band CEA-608/708 on this name ("eia_608").
            codecName = String(cString: namePtr)
        } else {
            codecName = "unknown"
        }

        let language = Self.resolvedLanguage(
            declared: metadataValue(stream.pointee.metadata, key: "language"),
            streamID: stream.pointee.id,
            discLanguages: discStreamLanguages
        )
        let title = metadataValue(stream.pointee.metadata, key: "title")
        let name: String
        if let title = title, !title.isEmpty {
            name = title
        } else if let lang = language {
            name = "\(lang.uppercased()) (\(codecName))"
        } else {
            name = "Track \(index) (\(codecName))"
        }

        let disposition = stream.pointee.disposition
        let isDefault = (disposition & AV_DISPOSITION_DEFAULT) != 0
        let isForced = (disposition & AV_DISPOSITION_FORCED) != 0
        let isHearingImpaired = (disposition & AV_DISPOSITION_HEARING_IMPAIRED) != 0
        let isCommentary = (disposition & AV_DISPOSITION_COMMENT) != 0
        let isVisualImpaired = (disposition & AV_DISPOSITION_VISUAL_IMPAIRED) != 0
        let channels = Int(codecpar.pointee.ch_layout.nb_channels)
        let bitrate = declaredBitrate(stream: stream)

        // EAC3 profile 30 = JOC (Dolby Atmos on streaming). Lets UI label "Atmos".
        let isAtmos = (codecpar.pointee.codec_id == AV_CODEC_ID_EAC3)
            && codecpar.pointee.profile == 30

        // ASS/SSA codec extradata = script header ([Script Info] + [V4+ Styles] +
        // [Events] format line). Surfaced for LoadOptions.preserveASSMarkup hosts.
        var assHeader: String? = nil
        var headerEvents: [ASSHeaderEvent] = []
        let codecID = codecpar.pointee.codec_id
        let isAudio = codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO
        if codecID == AV_CODEC_ID_ASS || codecID == AV_CODEC_ID_SSA,
           let extradata = codecpar.pointee.extradata,
           codecpar.pointee.extradata_size > 0 {
            let bytes = Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
            (assHeader, headerEvents) = splitASSHeader(bytes, streamIndex: index)
        }

        var info = TrackInfo(
            id: index,
            name: name,
            codec: codecName,
            language: language,
            channels: channels,
            bitrate: bitrate,
            isDefault: isDefault,
            isForced: isForced,
            isHearingImpaired: isHearingImpaired,
            isCommentary: isCommentary,
            isVisualImpaired: isVisualImpaired,
            isAtmos: isAtmos,
            assHeader: assHeader,
            sampleRate: isAudio ? Int(codecpar.pointee.sample_rate) : 0,
            bitsPerSample: isAudio ? Int(max(codecpar.pointee.bits_per_raw_sample, 0)) : 0,
            sampleFormat: isAudio ? Self.sampleFormatName(codecpar.pointee.format) : nil,
            channelLayout: isAudio ? Self.channelLayoutDescription(&codecpar.pointee.ch_layout) : nil,
            profile: VideoStreamFormat.profileName(codecID: codecID, profile: codecpar.pointee.profile)
        )
        if let title, !title.isEmpty { info.sourceTitle = title }
        info.headerEvents = headerEvents
        return info
    }

    static func sampleFormatName(_ raw: Int32) -> String? {
        let fmt = AVSampleFormat(rawValue: raw)
        guard fmt != AV_SAMPLE_FMT_NONE else { return nil }
        return av_get_sample_fmt_name(fmt).map { String(cString: $0) }
    }

    static func channelLayoutDescription(_ layout: UnsafePointer<AVChannelLayout>) -> String? {
        guard layout.pointee.nb_channels > 0 else { return nil }
        // 512, not 64: a 16-channel custom layout names every speaker and ran past 64 (AE#1199).
        var buffer = [CChar](repeating: 0, count: 512)
        guard av_channel_layout_describe(layout, &buffer, buffer.count) > 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// The language to publish for a stream. A disc keeps its track languages in its navigation data
    /// rather than in the streams, so an m2ts / VOB demuxed on its own reports every track as
    /// undetermined and no preferred-language selection can match. `discLanguages` (empty for every
    /// non-disc source) fills those in, keyed by the stream's container id. A language the container
    /// actually declared always wins: the disc tables describe the authored title, the stream describes
    /// itself (#527).
    static func resolvedLanguage(declared: String?, streamID: Int32,
                                 discLanguages: [Int: String]) -> String? {
        guard isUndeterminedLanguage(declared) else { return declared }
        return discLanguages[Int(streamID)] ?? declared
    }

    /// True for a container language that names no language: absent, empty, or the ISO 639-2
    /// "undetermined" code. This is what every Blu-ray and DVD track reports, since neither format
    /// carries the language in the stream (#527).
    static func isUndeterminedLanguage(_ value: String?) -> Bool {
        guard let value = value?.trimmingCharacters(in: .whitespaces).lowercased(),
              !value.isEmpty else { return true }
        return value == "und" || value == "undetermined"
    }

    /// MKV font attachments. Payload in codec extradata; filename/MIME in stream metadata.
    /// Non-font attachments filtered by isFontPayload.
    func fontAttachmentInfos() -> [FontAttachment] {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return [] }
        var fonts: [FontAttachment] = []
        for i in 0..<Int(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[i],
                  let codecpar = stream.pointee.codecpar,
                  codecpar.pointee.codec_type == AVMEDIA_TYPE_ATTACHMENT,
                  let extradata = codecpar.pointee.extradata,
                  codecpar.pointee.extradata_size > 0
            else { continue }
            let filename = metadataValue(stream.pointee.metadata, key: "filename")
            let mimeType = metadataValue(stream.pointee.metadata, key: "mimetype")
            guard FontAttachment.isFontPayload(mimeType: mimeType, filename: filename) else { continue }
            let fallbackExt: String
            switch mimeType?.lowercased() {
            case "font/otf", "application/vnd.ms-opentype", "application/x-font-otf": fallbackExt = "otf"
            case "font/collection": fallbackExt = "ttc"
            default: fallbackExt = "ttf"
            }
            fonts.append(FontAttachment(
                filename: filename ?? "font-\(i).\(fallbackExt)",
                mimeType: mimeType ?? "",
                data: Data(bytes: extradata, count: Int(codecpar.pointee.extradata_size))
            ))
        }
        return fonts
    }

    private func metadataValue(_ dict: OpaquePointer?, key: String, flags: Int32 = 0) -> String? {
        guard let dict = dict else { return nil }
        guard let entry = av_dict_get(dict, key, nil, flags) else { return nil }
        return String(cString: entry.pointee.value)
    }

    /// Declared per-stream bitrate in bits/second. Prefers `codecpar.bit_rate` (populated for MP4/TS);
    /// falls back to the Matroska per-track `BPS` statistics tag that mkvmerge writes (as `BPS` or a
    /// language-suffixed `BPS-eng`), because Matroska leaves `codecpar.bit_rate` at 0. Returns 0 when the
    /// container declares neither, matching the "unavailable" contract of `TrackInfo.bitrate`.
    func declaredBitrate(stream: UnsafeMutablePointer<AVStream>) -> Int64 {
        let codecparRate = Int64(stream.pointee.codecpar.pointee.bit_rate)
        // AV_DICT_IGNORE_SUFFIX matches `BPS-eng`/`BPS-deu` when querying `BPS`.
        let bpsTag = metadataValue(stream.pointee.metadata, key: "BPS", flags: Int32(AV_DICT_IGNORE_SUFFIX))
        return Self.resolveBitrate(codecparBitrate: codecparRate, bpsTag: bpsTag)
    }

    /// Pure bitrate resolution: a positive declared `codecpar.bit_rate` wins; otherwise a positive parsed
    /// `BPS` tag; otherwise 0. Factored out so the codecpar-vs-tag precedence is unit-testable without a fixture.
    static func resolveBitrate(codecparBitrate: Int64, bpsTag: String?) -> Int64 {
        if codecparBitrate > 0 { return codecparBitrate }
        if let bpsTag, let parsed = Int64(bpsTag.trimmingCharacters(in: .whitespaces)), parsed > 0 {
            return parsed
        }
        return 0
    }

    /// A track's first timestamp and the length the file states for it, in seconds.
    struct StatedTrackLength: Equatable {
        let start: Double
        let seconds: Double
    }

    /// nil when the file states no length. Matroska leaves `AVStream.duration` unset; mkvmerge and ffmpeg write a
    /// `DURATION` tag instead. ffmpeg's is the end timestamp, so a late start comes off it. From another writer
    /// the tag of a late track could be either, and the answer is nil. An MP4's length leaves out the edit that
    /// delays a late track. Other containers answer nil, because a transport stream's value is only an estimate.
    func statedTrackLength(streamIndex: Int32) -> StatedTrackLength? {
        let matroska = containerFormatName?.contains("matroska") == true
        guard matroska || isFragmentedMP4Container else { return nil }
        let writtenByFFmpeg = metadataValue(formatContext?.pointee.metadata, key: "encoder")?.hasPrefix("Lavf") == true
        return withStream(at: streamIndex) { stream -> StatedTrackLength? in
            let timeBase = stream.pointee.time_base
            guard stream.pointee.start_time != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return nil }
            let tick = Double(timeBase.num) / Double(timeBase.den)
            let start = Double(stream.pointee.start_time) * tick
            if matroska {
                let tag = metadataValue(stream.pointee.metadata, key: "DURATION", flags: Int32(AV_DICT_IGNORE_SUFFIX))
                guard let stated = tag.flatMap(Self.durationTagSeconds) else { return nil }
                if abs(start) <= HLSVideoEngine.playedTracksStartToleranceSeconds {
                    return StatedTrackLength(start: start, seconds: stated)
                }
                // mkvmerge keeps ffmpeg's global `ENCODER` tag when it remuxes, and adds this one beside its own length.
                let mkvmergeTag = metadataValue(stream.pointee.metadata, key: "_STATISTICS_WRITING_APP",
                                                flags: Int32(AV_DICT_IGNORE_SUFFIX))
                guard writtenByFFmpeg, mkvmergeTag == nil, stated > start else { return nil }
                return StatedTrackLength(start: start, seconds: stated - start)
            }
            guard stream.pointee.duration > 0 else { return nil }
            return StatedTrackLength(start: start, seconds: Double(stream.pointee.duration) * tick)
        } ?? nil
    }

    /// Reads a Matroska `DURATION` tag, `00:49:20.500000000`.
    static func durationTagSeconds(_ tag: String) -> Double? {
        let parts = tag.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, let hours = UInt32(parts[0]), let minutes = UInt32(parts[1]), minutes < 60,
              let seconds = Double(parts[2]), (0..<60).contains(seconds) else { return nil }
        let total = Double(hours) * 3600 + Double(minutes) * 60 + seconds
        return total > 0 ? total : nil
    }

    func stream(at index: Int32) -> UnsafeMutablePointer<AVStream>? {
        guard index >= 0 else { return nil }
        // `try`, not `lock`: a read can hold `accessLock` for a whole network stall, and a caller
        // on the main actor must not wait that out. The table a busy read leaves behind is current
        // anyway, since `readPacketLocked` refreshes it whenever a read adds a stream.
        if accessLock.try() {
            refreshStreamTableLocked()
            accessLock.unlock()
        }
        streamTableLock.lock()
        defer { streamTableLock.unlock() }
        return Int(index) < streamTable.count ? streamTable[Int(index)] : nil
    }

    /// Caller holds `accessLock`. The track snapshot is rebuilt when the stream count changed, when
    /// the context is gone, and when the caller says codec parameters moved under an unchanged count
    /// (`rebuildTracks`, after a `find_stream_info`).
    private func refreshStreamTableLocked(rebuildTracks: Bool = false) {
        var table: [UnsafeMutablePointer<AVStream>] = []
        if let ctx = formatContext, let streams = ctx.pointee.streams {
            let count = Int(ctx.pointee.nb_streams)
            table.reserveCapacity(count)
            for i in 0..<count {
                guard let stream = streams[i] else { break }
                table.append(stream)
            }
        }
        let snapshot = (rebuildTracks || table.count != streamTableSize || formatContext == nil)
            ? buildTrackSnapshotLocked() : nil
        streamTableSize = table.count
        streamTableLock.lock()
        streamTable = table
        if let snapshot { trackSnapshot = snapshot }
        streamTableLock.unlock()
    }

    /// The stream at `index`, for the length of `body` only (audit DMX-108). `stream(at:)` hands out
    /// a raw `AVStream*`, and a live reopen's `close()` frees every stream the moment it runs, so a
    /// caller on another thread that holds one across that point reads freed memory. A caller in
    /// here is counted, `close()` waits for the count to drain before it frees anything, and once
    /// `close()` has started no new caller gets a stream. Never waits on `accessLock`, so it cannot
    /// wait out a network read either. `body` must be short and must not call back into the demuxer.
    func withStream<T>(at index: Int32, _ body: (UnsafeMutablePointer<AVStream>) -> T) -> T? {
        guard index >= 0 else { return nil }
        streamTableLock.lock()
        guard Int(index) < streamTable.count else {
            streamTableLock.unlock()
            return nil
        }
        let stream = streamTable[Int(index)]
        streamUsers += 1
        streamTableLock.unlock()
        defer {
            streamTableLock.lock()
            streamUsers -= 1
            if streamUsers == 0 { streamTableLock.broadcast() }
            streamTableLock.unlock()
        }
        return body(stream)
    }

    /// Sets AVDISCARD_ALL on streams outside `keep`. Without this, matroska reads
    /// cluster blocks for all streams on every video packet and queues unused PGS
    /// bitmaps and audio frames. AVDISCARD_ALL drops before AVPacket alloc, eliminating
    /// that cycle. Call after open, before readPacket. Safe to call multiple times.
    /// `pacing`, when >= 0 and not already in `keep`, is delivered at `AVDISCARD_NONKEY` instead of
    /// being dropped: keyframes only, enough to give a side reader a read-position control point
    /// between sparse target packets (#230). -1 keeps the original all-or-nothing behavior.
    func discardAllStreamsExcept(_ keep: Set<Int32>, pacing: Int32 = -1) {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return }
        for i in 0..<Int32(ctx.pointee.nb_streams) {
            guard let stream = ctx.pointee.streams[Int(i)] else { continue }
            // AVDISCARD_DEFAULT = 0 (= passthrough), AVDISCARD_NONKEY = 32, AVDISCARD_ALL = 48.
            if keep.contains(i) {
                stream.pointee.discard = AVDISCARD_DEFAULT
            } else if let layers = doviLayers, i == layers.enhancement, keep.contains(layers.base) {
                // The base layer's RPUs are in the enhancement layer; `readPacketLocked` absorbs its packets.
                stream.pointee.discard = AVDISCARD_DEFAULT
            } else if dvdCellFold, stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_DVD_NAV {
                // A cell-folded DVD title reads its navigation packs for the cell bases; `readPacketLocked`
                // absorbs them, so they never reach a caller.
                stream.pointee.discard = AVDISCARD_DEFAULT
            } else if i == pacing {
                stream.pointee.discard = AVDISCARD_NONKEY
            } else {
                stream.pointee.discard = AVDISCARD_ALL
            }
        }
    }

    /// Keyframe timestamps in stream native timebase from libavformat's index.
    /// MKV populates from Cues lazily on first seek (cue-prewarm in
    /// HLSVideoEngine.start() ensures it's ready). MP4 stss / MPEG-TS populate
    /// during avformat_find_stream_info. Empty = no usable index, fall back to
    /// uniform-stride plan. AVINDEX_KEYFRAME checked defensively.
    func indexedKeyframes(streamIndex: Int32) -> [Int64] {
        indexedKeyframeEntries(streamIndex: streamIndex).map(\.pts)
    }

    /// Lazy fragment index: the video keyframes of a lazily indexed fragmented MP4, from
    /// its mfra, in the form `indexedKeyframeEntries` gives them, so the keyframe-aligned plan is
    /// the one a full index builds. nil unless the stream is the mfra's track in its time scale and
    /// the mfra agrees with every keyframe the demuxer has indexed so far (the first fragment; the
    /// probe has checked a few more entries against their moof): a tfra time there that is not an indexed keyframe,
    /// or an indexed keyframe outside the tfra's span, means the two do not describe one axis.
    /// `pos` is the fragment's `moof` offset, close enough for the peak bit rate it feeds.
    func lazyFragmentKeyframeEntries(streamIndex: Int32) -> [(pts: Int64, pos: Int64)]? {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let access = fragmentRandomAccess, let ctx = formatContext,
              streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams),
              let stream = ctx.pointee.streams[Int(streamIndex)],
              UInt32(truncatingIfNeeded: stream.pointee.id) == access.trackID,
              stream.pointee.time_base.num == 1, Int64(stream.pointee.time_base.den) == Int64(access.timescale),
              access.times.count >= 2 else { return nil }
        var indexed: [Int64] = []
        let count = avformat_index_get_entries_count(stream)
        for i in 0..<count {
            guard let entry = avformat_index_get_entry(stream, i), entry.pointee.flags & 0x0001 != 0 else { continue }
            indexed.append(entry.pointee.timestamp)
        }
        guard let shift = FragmentedMP4RandomAccess.shiftOntoIndex(times: access.times, indexedKeyframes: indexed) else { return nil }
        let tb = stream.pointee.time_base
        let compositionOffset = compositionRepair?.decodeTimestampOffset
        var result: [(pts: Int64, pos: Int64)] = []
        result.reserveCapacity(access.times.count)
        for (raw, moof) in zip(access.times, access.moofOffsets) {
            let time = raw + shift
            guard Self.isPlausibleIndexTimestamp(time, timeBase: tb),
                  let folded = normalizedTimestamp(time, pos: moof, timeBase: tb),
                  let placed = Self.offsetIndexTimestamp(folded, by: compositionOffset) else { continue }
            result.append((pts: placed, pos: moof))
        }
        return result.count >= 2 ? result : nil
    }

    /// The decode times of the first `limit` frames of `streamIndex` as an MP4's sample table names them, or
    /// an empty list for any other container: those index keyframes only. Reads nothing from the source.
    /// Frames an edit list drops are left out, as the demuxer never returns them.
    func sampleTableTimestamps(streamIndex: Int32, limit: Int) -> [Int64] {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext, let name = ctx.pointee.iformat?.pointee.name,
              String(cString: name).split(separator: ",").contains("mov"),
              streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams),
              let stream = ctx.pointee.streams[Int(streamIndex)] else { return [] }
        var times: [Int64] = []
        for i in 0..<avformat_index_get_entries_count(stream) {
            guard times.count < limit else { break }
            // AVINDEX_DISCARD_FRAME = 0x0002.
            guard let entry = avformat_index_get_entry(stream, i), entry.pointee.flags & 0x0002 == 0,
                  entry.pointee.timestamp != Int64.min else { continue }
            times.append(entry.pointee.timestamp)
        }
        return times
    }

    /// `indexedKeyframes` with each entry's byte position in the source (AE#783), -1 where the index
    /// has none. Matroska stores the position of the Cluster that holds the keyframe.
    func indexedKeyframeEntries(streamIndex: Int32) -> [(pts: Int64, pos: Int64)] {
        accessLock.lock()
        defer { accessLock.unlock() }
        let compositionOffset = compositionRepair?.decodeTimestampOffset
        guard let ctx = formatContext,
              streamIndex >= 0,
              streamIndex < Int32(ctx.pointee.nb_streams),
              let stream = ctx.pointee.streams[Int(streamIndex)] else {
            return []
        }
        let count = avformat_index_get_entries_count(stream)
        guard count > 0 else { return [] }
        let tb = stream.pointee.time_base
        var result: [(pts: Int64, pos: Int64)] = []
        // AE#1320: past a gap the index names only the stretches a seek happened to read.
        let reach = matroskaIndexHasHoles ? matroskaIndexedThrough : nil
        for i in 0..<count {
            // AVINDEX_KEYFRAME = 0x0001. Fold each entry onto the contiguous timeline (multi-clip disc)
            // so the segment plan built from these IRAP positions matches the normalized packets
            // (AE#105), then onto the repaired decode ladder if #409 moved it.
            guard let entry = avformat_index_get_entry(stream, i),
                  entry.pointee.flags & 0x0001 != 0,
                  Self.isPlausibleIndexTimestamp(entry.pointee.timestamp, timeBase: tb),
                  reach.map({ Double(entry.pointee.timestamp) * Double(tb.num) / Double(tb.den) <= $0 + 0.001 }) ?? true,
                  let folded = normalizedTimestamp(entry.pointee.timestamp, pos: entry.pointee.pos, timeBase: tb),
                  let placed = Self.offsetIndexTimestamp(folded, by: compositionOffset)
            else { continue }
            result.append((pts: placed, pos: entry.pointee.pos))
        }
        return result
    }

    /// Byte position of each audio track's last indexed sample at or before `seconds` on the source axis.
    func audioIndexPositions(atOrBefore seconds: Double) -> [Int64] {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return [] }
        return (0..<Int(ctx.pointee.nb_streams)).compactMap { i in
            guard let stream = ctx.pointee.streams[i], stream.pointee.time_base.num > 0,
                  stream.pointee.codecpar?.pointee.codec_type == AVMEDIA_TYPE_AUDIO else { return nil }
            let ticks = seconds * Double(stream.pointee.time_base.den) / Double(stream.pointee.time_base.num)
            guard let target = Int64(exactly: ticks.rounded(.down)) else { return nil }
            let entry = av_index_search_timestamp(stream, target, AVSEEK_FLAG_BACKWARD)
            return entry >= 0 ? avformat_index_get_entry(stream, entry)?.pointee.pos : nil
        }
    }

    /// Ticks (stream time base) by which a delivered keyframe may precede its `indexedKeyframeEntries`
    /// timestamp: a #409 repair that synthesizes the decode ladder moves a late-written IDR back onto
    /// its sequence. 0 when packets sit exactly on the index.
    var indexedKeyframeAdvanceTicks: Int64 {
        accessLock.lock()
        defer { accessLock.unlock() }
        return compositionRepair?.keyframeAdvanceTicks ?? 0
    }

    /// Arm before handing the probe to the playback host. Never wait on a read or make a new one.
    /// `receive` runs on the reader outside the lock and must hand off the work immediately.
    func sampleFramePacking(at index: Int32, receive: @escaping @Sendable ([UInt8]) -> Void) {
        guard accessLock.try() else { return }
        defer { accessLock.unlock() }
        guard formatContext != nil else { return }
        packingSample = (index, receive)
    }

    func readPacket(isCurrent: @Sendable () -> Bool = { true }) throws -> UnsafeMutablePointer<AVPacket>? {
        var receive: (@Sendable ([UInt8]) -> Void)?
        let packet = try accessLock.withLock {
            let packet: UnsafeMutablePointer<AVPacket>?
            if !peekedPackets.isEmpty {
                guard isCurrent() else { throw CancellationError() }
                packet = peekedPackets.removeFirst()
            } else {
                packet = try readPipelinePacketLocked(isCurrent: isCurrent)
            }
            if let sample = packingSample, let packet, packet.pointee.stream_index == sample.index,
               packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                packingSample = nil
                if packet.pointee.flags & (AV_PKT_FLAG_CORRUPT | AV_PKT_FLAG_DISCARD) == 0 {
                    receive = sample.receive
                }
            }
            return packet
        }
        // The packet is ours until return. Copy its prefix outside the read lock; no packet or
        // demuxer pointer crosses the asynchronous boundary.
        if let receive, let packet, packet.pointee.size > 0, let data = packet.pointee.data {
            let count = min(Int(packet.pointee.size), FramePackingSEI.sampleByteLimit)
            receive(Array(UnsafeBufferPointer(start: data, count: count)))
        }
        return packet
    }

    /// Shows the packets at the read position to `inspect`, in order, WITHOUT consuming them: what it
    /// looked at is held and the next `readPacket()` calls return it first (audit HLS-103). For a source
    /// that cannot rewind, where a probe that reads packets and seeks back has nothing to seek back
    /// with. `inspect` returns true once it has seen enough. Stops at `maxPackets` held, at the end of
    /// the source, or on a read error, which is thrown with the packets read so far still held.
    func peekPackets(maxPackets: Int,
                     _ inspect: (UnsafeMutablePointer<AVPacket>) -> Bool) throws {
        accessLock.lock()
        defer { accessLock.unlock() }
        var index = 0
        while index < maxPackets {
            if index == peekedPackets.count {
                guard let packet = try readPipelinePacketLocked() else { return }
                peekedPackets.append(packet)
            }
            if inspect(peekedPackets[index]) { return }
            index += 1
        }
    }

    /// Caller holds `accessLock`.
    private func dropPeekedPacketsLocked() {
        for held in peekedPackets {
            var packet: UnsafeMutablePointer<AVPacket>? = held
            trackedPacketFree(&packet)
        }
        peekedPackets.removeAll()
    }

    /// One packet through the demuxer's own pipeline, bypassing the peek queue. Caller holds `accessLock`.
    private func readPipelinePacketLocked(isCurrent: @Sendable () -> Bool = { true }) throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            // A read-ahead decision made before a seek cannot start a NEW-position read after
            // the seek releases this lock, then throw that first new packet away as stale.
            guard isCurrent() else { throw CancellationError() }
            // #409: a packet the repair held during its sampling window is handed back before any
            // new read, so the container's own order survives the verdict. Checked every pass, not
            // once on entry: the packet that completes the sample flips the phase, and the queue
            // behind it has to drain before the read that follows it is emitted.
            // Every exit is bounded again: #409 rewrites pts/dts after the funnel in
            // `readDemuxedPacketLocked`, with wrapping arithmetic.
            if let held = compositionRepair?.dequeue() { return boundTimestampsLocked(held) }
            guard let packet = try readPacketLocked() else {
                // EOF can arrive mid-sample on a very short source; the verdict has to be reached
                // now or the held packets would never be delivered.
                compositionRepair?.endOfStream()
                if let held = compositionRepair?.dequeue() { return boundTimestampsLocked(held) }
                return nil
            }
            guard let repair = armCompositionRepairIfNeeded() else { return boundTimestampsLocked(packet) }
            if !repair.ingest(packet) { return boundTimestampsLocked(packet) }
        }
    }

    /// #409: settles the repair verdict now rather than on the first packet read. Call it while the
    /// source still stands where playback will start: the sample is taken from wherever the demuxer
    /// currently is, and every consumer that reads a timestamp axis (the segment plan above all) has
    /// to see the same ladder the packets will carry.
    func decideCompositionOffsetRepair() {
        accessLock.lock()
        defer { accessLock.unlock() }
        decideCompositionRepairLocked()
    }

    /// #409: a seek moves the read position, so the repair drops its picture-order anchor and
    /// re-anchors on the landing keyframe. A seek that comes before the first read (the software
    /// host's resume, #699) settles the verdict at the head first: sampled at the landing, the
    /// stream would start on an open-GOP keyframe whose picture order is not 0, and the classifier
    /// refuses that, so the whole session played in decode order. Caller holds `accessLock`.
    private func noteCompositionRepairSeekLocked() {
        if !compositionRepairEvaluated { decideCompositionRepairLocked() }
        compositionRepair?.noteSeek()
    }

    /// #409: reads far enough into the source for the verdict, holding every
    /// packet it consumed so nothing is lost. Called before anything reads a timestamp axis off this
    /// demuxer: the container index and the packets must describe the same ladder, and only the
    /// verdict says which ladder that is. Caller holds `accessLock`.
    private func decideCompositionRepairLocked() {
        guard let repair = armCompositionRepairIfNeeded(), !repair.isDecided else { return }
        while !repair.isDecided {
            guard let packet = try? readPacketLocked() else {
                repair.endOfStream()
                return
            }
            if !repair.ingest(packet) {
                // Not held: the session is done with the sample and this packet is already on the
                // final axis, so it goes to the front of the queue rather than out of order.
                repair.enqueueFront(packet)
                return
            }
        }
    }

    /// #409: resolved once per demuxer, at the first read or at the explicit decision above,
    /// because it needs the stream parameters `avformat_find_stream_info` fills in and costs nothing
    /// for the streams it does not apply to.
    private func armCompositionRepairIfNeeded() -> (any H264TimestampRepairSession)? {
        if compositionRepairEvaluated { return compositionRepair }
        compositionRepairEvaluated = true
        guard let ctx = formatContext else { return nil }
        // Three sources pay a sample they have no use for: a still extraction decodes one keyframe
        // per open and publishes no axis, a demuxer whose video is discarded (the subtitle side
        // reader, #104) has no pictures to sample at all, and a non-seekable source is a live feed,
        // where holding a dozen packets for a defect that lives in a VOD sample table is latency
        // spent for nothing.
        guard !DemuxerOpenProfile.labelsWithoutCompositionRepair.contains(openProfile.readerLabel),
              isSourceSeekable else { return nil }
        let index = max(-1, av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        guard index >= 0, index < Int32(ctx.pointee.nb_streams),
              let stream = ctx.pointee.streams[Int(index)] else { return nil }
        guard stream.pointee.discard != AVDISCARD_ALL else { return nil }
        // #511: the same defect on a container that never had composition offsets to lose. Its
        // policy reads the presentation slots the writer misassigned rather than rebuilding them,
        // so the two never apply to one stream and the container picks between them.
        compositionRepair = H264CompositionOffsetRepairSession(
            containerFormatName: containerFormatName,
            stream: stream,
            streamIndex: index,
            ladderStart: firstIndexedTimestamp(of: stream)
        ) ?? H264MatroskaSlotPermutationSession(
            containerFormatName: containerFormatName,
            stream: stream,
            streamIndex: index
        )
        return compositionRepair
    }

    /// First entry of the container's own sample index, which is where the decode ladder starts even
    /// when this demuxer opened mid-file. Int64.min when the container has no index yet.
    private func firstIndexedTimestamp(of stream: UnsafeMutablePointer<AVStream>) -> Int64 {
        guard avformat_index_get_entries_count(stream) > 0,
              let entry = avformat_index_get_entry(stream, 0),
              Self.isPlausibleIndexTimestamp(entry.pointee.timestamp, timeBase: stream.pointee.time_base)
        else { return Int64.min }
        return entry.pointee.timestamp
    }

    /// The read itself, with the fragments of a declared DVD subpicture stream joined (#651).
    /// Caller holds `accessLock`.
    private func readPacketLocked() throws -> UnsafeMutablePointer<AVPacket>? {
        while true {
            if let ready = releaseDolbyVisionBaseLocked() { return ready }
            guard var read = try readDemuxedPacketLocked() else {
                // The last base-layer pictures go out even if their enhancement units never came.
                return releaseDolbyVisionBaseLocked(atEnd: true)
            }
            if let awaited = dropsUntilKeyframe, read.pointee.stream_index == awaited.stream {
                guard read.pointee.flags & AV_PKT_FLAG_KEY != 0 || read.pointee.pts >= awaited.target else {
                    var owned: UnsafeMutablePointer<AVPacket>? = read
                    trackedPacketFree(&owned)
                    continue
                }
                dropsUntilKeyframe = nil
            }
            if let layers = doviLayers {
                guard let out = foldDolbyVisionLayersLocked(read, layers) else { continue }
                read = out
            }
            if dvdCellFold, adoptDVDNav(read) {
                var owned: UnsafeMutablePointer<AVPacket>? = read
                trackedPacketFree(&owned)
                continue
            }
            var packet: UnsafeMutablePointer<AVPacket>? = read
            let index = read.pointee.stream_index
            guard subpictureAssemblers[index] != nil else { return read }
            let timing = DVDSubpictureAssembler.Timing(
                pts: read.pointee.pts, dts: read.pointee.dts,
                pos: read.pointee.pos, duration: read.pointee.duration)
            // In place (audit DMX-106): a copied-out assembler shares the dictionary's buffer, so
            // every fragment's append copied the whole partial unit.
            let unit = subpictureAssemblers[index]?.ingest(
                UnsafeRawBufferPointer(start: read.pointee.data, count: Int(max(0, read.pointee.size))),
                timing: timing)
            guard let unit else {
                trackedPacketFree(&packet)
                continue
            }
            // The first fragment's props, then the joined payload in place of its own.
            guard let joined = trackedPacketAlloc() else { trackedPacketFree(&packet); return nil }
            var out: UnsafeMutablePointer<AVPacket>? = joined
            // `av_new_packet` resets every prop, so the copy comes after it.
            guard let joinedSize = Int32(exactly: unit.data.count),
                  av_new_packet(joined, joinedSize) >= 0,
                  av_packet_copy_props(joined, read) >= 0 else {
                trackedPacketFree(&out)
                trackedPacketFree(&packet)
                continue
            }
            unit.data.withUnsafeBytes { joined.pointee.data.update(from: $0.bindMemory(to: UInt8.self).baseAddress!, count: unit.data.count) }
            joined.pointee.stream_index = index
            joined.pointee.pts = unit.timing.pts
            joined.pointee.dts = unit.timing.dts
            joined.pointee.pos = unit.timing.pos
            joined.pointee.duration = unit.timing.duration
            trackedPacketFree(&packet)
            return joined
        }
    }

    /// #651: drop half-joined subpicture units along with libavformat's own parser state.
    private func resetSubpictureAssembly() {
        // Every caller is a place libavformat just dropped its read state (a seek, a flush): a base-layer picture
        // held for its enhancement unit belongs to the old position too.
        dropHeldDolbyVisionBaseLocked()
        for key in subpictureAssemblers.keys { subpictureAssemblers[key]?.reset() }
    }

    /// An out-of-range source timestamp was logged once for this demuxer. Guarded by `accessLock`.
    private var implausibleTimestampLogged = false

    /// Audit NAT-101 / DEC-101 / FEA-101 / SUB-105 / SEG-101: libavformat hands back whatever the
    /// container wrote (matroskadec stores a uint64 cluster time into an int64 pts and clamps
    /// BlockDuration to INT64_MAX, a live fMP4 tfdt is the origin's choice), and every consumer of
    /// this demuxer does tick arithmetic on it. One bound here covers them all. Caller holds
    /// `accessLock`.
    @discardableResult
    private func boundTimestampsLocked(_ packet: UnsafeMutablePointer<AVPacket>) -> UnsafeMutablePointer<AVPacket> {
        guard let ctx = formatContext else { return packet }
        let index = Int(packet.pointee.stream_index)
        let timeBase = index >= 0 && index < Int(ctx.pointee.nb_streams)
            ? ctx.pointee.streams[index]?.pointee.time_base : nil
        let pts = packet.pointee.pts, dts = packet.pointee.dts, duration = packet.pointee.duration
        guard SourceTimestampBounds.sanitize(packet, timeBase: timeBase ?? AVRational(num: 0, den: 0)),
              !implausibleTimestampLogged else { return packet }
        implausibleTimestampLogged = true
        EngineLog.emit(
            "[Demuxer] stream \(index) carries an out-of-range timestamp "
            + "(pts=\(pts) dts=\(dts) duration=\(duration)), treated as unset",
            category: .demux
        )
        return packet
    }

    /// A dropped stray IDR unit was logged once for this demuxer. Guarded by `accessLock`.
    private var strayIDRUnitLogged = false

    /// AE#1388: takes the units `NALUnitChain.leadingStrayIDRBytes` finds off the head of an H.264
    /// sample. libavcodec's software decoder skips them, VideoToolbox loses the keyframe over them, so
    /// AVPlayer and the hwaccel both stayed black until the next one. Here because every route and the
    /// picture-order repairs read through this demuxer. Only the packet's start moves, its buffer may
    /// be shared. Caller holds `accessLock`.
    private func dropStrayIDRUnitsLocked(_ packet: UnsafeMutablePointer<AVPacket>) {
        let index = Int(packet.pointee.stream_index)
        guard let ctx = formatContext, index >= 0, index < Int(ctx.pointee.nb_streams),
              let parameters = ctx.pointee.streams[index]?.pointee.codecpar,
              parameters.pointee.codec_id == AV_CODEC_ID_H264,
              let data = packet.pointee.data, packet.pointee.size > 0,
              let prefixSize = NALUnitChain.lengthPrefixSize(
                  codecID: AV_CODEC_ID_H264, extradata: parameters.pointee.extradata,
                  extradataSize: Int(parameters.pointee.extradata_size)) else { return }
        let stray = NALUnitChain.leadingStrayIDRBytes(
            UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)), lengthPrefixSize: prefixSize)
        guard stray > 0 else { return }
        packet.pointee.data = data + stray
        packet.pointee.size -= Int32(stray)
        guard !strayIDRUnitLogged else { return }
        strayIDRUnitLogged = true
        EngineLog.emit(
            "[Demuxer] #1388 stream \(index): dropped \(stray) bytes ahead of the IDR slice at "
            + "dts=\(packet.pointee.dts), a unit that claims to be an IDR slice with nal_ref_idc 0 (logged once)",
            category: .demux
        )
    }

    /// What a failed `av_read_frame` means for a demuxer in this state: the code to throw, or nil for
    /// the source's own end of file.
    ///
    /// Audit SEG-104: the abort of a parked read (`markClosed()`) reaches some demuxers as end of
    /// file, and "the source ended" is a verdict every consumer acts on (tail adopt, bridge flush).
    /// A closed demuxer has no verdict to give, so an EOF it reports is the abort, and it says so.
    static func readFailureCode(_ ret: Int32, closeRequested: Bool) -> Int32? {
        guard ret == FFmpegErr.eof else { return ret }
        return closeRequested ? FFmpegErr.exit : nil
    }

    /// One `av_read_frame`, as libavformat delivers it. Caller holds `accessLock`.
    private func readDemuxedPacketLocked() throws -> UnsafeMutablePointer<AVPacket>? {
        guard let ctx = formatContext else { return nil }
        try probeControl?.willReadPacket()
        var packet: UnsafeMutablePointer<AVPacket>? = trackedPacketAlloc()
        guard packet != nil else { return nil }
        if let source = fragmentedSegmentSource, let pb = ctx.pointee.pb,
           FragmentedLiveIndexTrim.trimIfAtSegmentBoundary(pb, source: source) {
            fragmentIndexTrimCount += 1
            if fragmentIndexTrimCount == 1 {
                EngineLog.emit("[Demuxer] fMP4 live: dropping the mp4 demuxer's index at each segment end",
                               category: .demux)
            }
        }
        packetReadState.withLock { $0 = (inFlight: true, interrupted: false) }
        let ret = av_read_frame(ctx, packet)
        packetReadState.withLock { state in
            // A seek's interrupt ends with the read it was aimed at, so the next holder of
            // `accessLock` (the seek's reposition, or a Cues load before it) reads normally.
            if state.interrupted { avioProvider?.clearReadInterrupt() }
            state = (inFlight: false, interrupted: false)
        }
        if Int(ctx.pointee.nb_streams) != streamTableSize {
            // A PMT update can add an undescribed private PID mid-playback. Discard it before its first
            // PES, or that PES starts the same content sniff the probe kept out. (#1087)
            if keepsUnnamedDataDiscarded { _ = parkUnnamedDataStreams(ctx, from: streamTableSize) }
            refreshStreamTableLocked()
        }
        do {
            try probeControl?.check()
            if ret >= 0, let packet { try probeControl?.receivedPacket(packet) }
        } catch {
            trackedPacketFree(&packet)
            throw error
        }
        if ret < 0 {
            trackedPacketFree(&packet)
            guard let code = Self.readFailureCode(ret, closeRequested: isCloseRequested) else { return nil }
            if Self.isMissingKeyID(code: code, ioError: ctx.pointee.pb?.pointee.error ?? 0,
                                   decryption: openProfile.decryption) {
                throw DemuxerError.decryptionFailed
            }
            throw DemuxerError.readFailed(code: code)
        }
        // AE#1180: movdec attaches the sample's encryption info only when it had no key to decrypt
        // with, so this payload is ciphertext. No consumer may see it: a decoder turns it into a stream
        // of errors and the native route would serve it as media.
        if let pkt = packet, av_packet_get_side_data(pkt, AV_PKT_DATA_ENCRYPTION_INFO, nil) != nil {
            trackedPacketFree(&packet)
            throw DemuxerError.encryptedWithoutKey
        }
        if let pkt = packet {
            boundTimestampsLocked(pkt)
            removePlaylistOriginLocked(pkt, ctx)
            dropStrayIDRUnitsLocked(pkt)
        }
        // #407: before anything reads a timestamp off this packet. The PTS on these streams was
        // invented by `+genpts` out of decode order and transposes every B/P pair; dropping it leaves
        // the decoder's own reorder to place the picture. See `VFWDecodeOrderPTSRepair`.
        if !generatedPTSStreams.isEmpty, let pkt = packet,
           generatedPTSStreams.contains(pkt.pointee.stream_index) {
            pkt.pointee.pts = Int64.min
        }
        if !clipTimeline.isEmpty, let pkt = packet {
            let si = Int(pkt.pointee.stream_index)
            if si >= 0, si < Int(ctx.pointee.nb_streams), let st = ctx.pointee.streams[si] {
                let pos = pkt.pointee.pos
                let idx = ClipSpan.index(forPos: pos, in: clipTimeline, fallback: lastClipIndex)
                let cleanForward = (idx == lastReadClipIdx + 1)
                lastClipIndex = idx
                let tb = st.pointee.time_base
                let tbSec = (tb.num > 0 && tb.den > 0) ? Double(tb.num) / Double(tb.den) : 0
                // Reference raw timestamp for base capture / offset resolution: prefer DTS (decode order,
                // monotonic within a clip); fall back to PTS.
                let rawRef = pkt.pointee.dts != Int64.min ? pkt.pointee.dts : pkt.pointee.pts
                let rawRefSec = (rawRef != Int64.min && tbSec > 0) ? Double(rawRef) * tbSec : Double.nan

                // Clip 0's observed raw base anchors the whole fold (playback starts at byte 0, so the first
                // clip-0 packet read is its true base).
                if idx == 0, clipBase0Sec.isNaN, rawRefSec.isFinite { clipBase0Sec = rawRefSec }

                // Fold offset actually applied. Clip 0 is untouched (the producer gate zero-bases it). For a
                // later clip, resolve once from its OBSERVED raw base minus clip 0's base minus the (small,
                // wrap-free) MPLS presentation offset. Trust the observed base only on a clean forward
                // crossing so a mid-clip seek cannot mis-anchor it; otherwise fall back to the predicted
                // offset without caching, so a subsequent clean crossing still resolves it correctly.
                var shift = 0.0
                var resolvedNow = false
                var usedObserved = false
                if idx > 0 {
                    let cached = idx < clipResolvedShiftSec.count ? clipResolvedShiftSec[idx] : 0
                    if cached.isFinite {
                        shift = cached
                    } else if cleanForward, clipBase0Sec.isFinite, rawRefSec.isFinite {
                        shift = ClipFold.offsetSeconds(observedBaseSec: rawRefSec, base0Sec: clipBase0Sec,
                                                       cumulativeBeforeSec: clipTimeline[idx].cumulativeBeforeSec)
                        if idx < clipResolvedShiftSec.count { clipResolvedShiftSec[idx] = shift }
                        resolvedNow = true
                        usedObserved = true
                    } else {
                        shift = clipTimeline[idx].predictedShiftSec
                    }
                }
                if shift != 0, tbSec > 0 {
                    let subTicks = Int64((shift / tbSec).rounded())
                    if pkt.pointee.pts != Int64.min { pkt.pointee.pts &-= subTicks }
                    if pkt.pointee.dts != Int64.min { pkt.pointee.dts &-= subTicks }
                }
                // AE#105 diag: print each clip-boundary crossing and each first-time offset resolution so the
                // observed raw base can be compared against the applied offset.
                if idx != diagLastLoggedClipIndex || resolvedNow {
                    diagLastLoggedClipIndex = idx
                    let foldedSec = (pkt.pointee.dts != Int64.min && tbSec > 0) ? Double(pkt.pointee.dts) * tbSec : Double.nan
                    EngineLog.emit("[Demuxer] AE#105 clip -> idx=\(idx) stream=\(si) clean=\(cleanForward) rawBaseSec=\(String(format: "%.3f", rawRefSec)) base0=\(String(format: "%.3f", clipBase0Sec)) cumBefore=\(String(format: "%.3f", clipTimeline[idx].cumulativeBeforeSec)) predicted=\(String(format: "%.3f", clipTimeline[idx].predictedShiftSec)) applied=\(String(format: "%.3f", shift))s obs=\(usedObserved) foldedDts=\(String(format: "%.3f", foldedSec)) prevFolded=\(String(format: "%.3f", diagPrevFoldedSec))", category: .demux)
                }
                if pkt.pointee.dts != Int64.min, tbSec > 0 {
                    diagPrevFoldedSec = Double(pkt.pointee.dts) * tbSec
                }
                lastReadClipIdx = idx
            }
        }
        return packet
    }

    /// Seek via avformat_seek_file (not av_seek_frame: assertion failures
    /// in matroskadec.c with nested elements).
    ///
    /// Returns whether the reposition took. Nearly every caller seeks somewhere it is about to read
    /// from regardless, so the result is discardable; a caller that would otherwise read the wrong
    /// region on a forward-only source (AE#366's prime hunt) has to be able to ask.
    @discardableResult
    func seek(to seconds: Double) -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext,
              let timestamp = Self.ticks(forSeconds: seconds, timeBase: Self.avTimeBase) else { return false }
        // #409: the read position moves, so the repair drops its picture-order anchor and
        // re-anchors on the next keyframe (a seek always lands on one).
        noteCompositionRepairSeekLocked()
        if let reader = timeSeekableReader {
            dropPeekedPacketsLocked()
            guard repositionTimeSeekable(reader, toSourceSeconds: seconds, streamIndex: -1) else { return false }
            resetAfterTimeSeek(ctx)
            return true
        }
        // Audit HLS-103: libavformat flushes its packet queue before it even tries a seek, so on a
        // source that cannot rewind a refused seek is pure loss. A live AVIOReader reports itself
        // seekable by design, so live callers keep their own rules.
        guard beginByteSpaceRepositionLocked(ctx) else { return false }
        if seekByDiscMapsLocked(ctx, sourceSeconds: seconds) { return true }
        if let landed = seekMatroskaByClusterLocked(ctx, to: timestamp, streamIndex: -1, landing: .keyframe, armsDeadline: true) {
            finishByteSpaceRepositionLocked(ctx, landedTimestampSeek: landed)
            return landed
        }
        let ret = avformat_seek_file(ctx, -1, Int64.min, timestamp, Int64.max, 0)
        if ret < 0 {
            #if DEBUG
            EngineLog.emit("[Demuxer] Seek to \(seconds)s failed: \(ret)", category: .demux)
            #endif
        }
        finishByteSpaceRepositionLocked(ctx, landedTimestampSeek: ret >= 0)
        return ret >= 0
    }

    /// How far below its target the transcode route aims a seek. A keyframe index stamped on the
    /// decode axis names a keyframe that is presented a few frames later than its entry says; aiming
    /// this far below keeps the keyframe the seek lands on at or before the frame the route starts at.
    static let keyframeBeforeMarginSeconds = 0.5

    /// Seek one stream to the last keyframe before `timestamp`, for a reader that decodes its way up
    /// to the target (the transcode route). False where only a forward landing exists: a segmented
    /// reader and a disc reposition by their own maps, so the caller falls back to those.
    /// `isCurrent` is asked under the access lock, so a caller whose turn has passed moves nothing.
    /// `asksSourceAnew` gives a reader that has given up its reconnect ladder back (AE#1497).
    func seek(toKeyframeBefore timestamp: Int64, streamIndex: Int32, timeBase: AVRational,
              asksSourceAnew: Bool = false, isCurrent: () -> Bool = { true }) -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard isCurrent(), let ctx = formatContext, timeSeekableReader == nil, !isDiscSource,
              streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams),
              timeBase.num > 0, timeBase.den > 0 else { return false }
        if asksSourceAnew { avioProvider?.startNewReadLineage() }
        let margin = Int64(Self.keyframeBeforeMarginSeconds * Double(timeBase.den) / Double(timeBase.num))
        let aim = timestamp &- margin
        noteCompositionRepairSeekLocked()
        guard beginByteSpaceRepositionLocked(ctx) else { return false }
        if let landed = seekMatroskaByClusterLocked(ctx, to: aim, streamIndex: streamIndex, landing: .keyframe, armsDeadline: true) {
            finishByteSpaceRepositionLocked(ctx, landedTimestampSeek: landed)
            return landed
        }
        return avformat_seek_file(ctx, streamIndex, Int64.min, aim, aim, 0) >= 0
    }

    /// Seek on one stream's native timestamp axis, never before `timestamp`. The exceptions land before it: a
    /// fragmented MP4 whose next fragment is unread (AE#859), and a Matroska file whose index does not reach
    /// `timestamp` (AE#1320, a few seconds before, further when the search is cut short).
    @discardableResult
    func seek(to timestamp: Int64, streamIndex: Int32) -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext,
              streamIndex >= 0,
              streamIndex < Int32(ctx.pointee.nb_streams) else { return false }
        // #409: the read position moves, so the repair drops its picture-order anchor and
        // re-anchors on the next keyframe (a seek always lands on one).
        noteCompositionRepairSeekLocked()
        if let reader = timeSeekableReader,
           let stream = ctx.pointee.streams[Int(streamIndex)] {
            let timeBase = stream.pointee.time_base
            guard timeBase.num > 0, timeBase.den > 0 else { return false }
            let seconds = Double(timestamp) * Double(timeBase.num)
                / Double(timeBase.den)
            dropPeekedPacketsLocked()
            guard repositionTimeSeekable(reader, toSourceSeconds: seconds, streamIndex: streamIndex) else {
                return false
            }
            resetAfterTimeSeek(ctx)
            return true
        }
        guard beginByteSpaceRepositionLocked(ctx) else { return false }
        // DMX-R206: the EP map was consulted by the other entry points only, so a Blu-ray title seeking
        // here fell back to the timestamp search its tables exist to avoid.
        if let timeBase = ctx.pointee.streams[Int(streamIndex)]?.pointee.time_base,
           timeBase.num > 0, timeBase.den > 0,
           seekByDiscMapsLocked(ctx, sourceSeconds: Double(timestamp) * Double(timeBase.num) / Double(timeBase.den)) {
            return true
        }
        if let landed = seekMatroskaByClusterLocked(ctx, to: timestamp, streamIndex: streamIndex, landing: .nearby, armsDeadline: true) {
            finishByteSpaceRepositionLocked(ctx, landedTimestampSeek: landed)
            return landed
        }
        let ret = avformat_seek_file(
            ctx,
            streamIndex,
            timestamp,
            timestamp,
            Int64.max,
            0
        )
        if ret < 0 {
            EngineLog.emit(
                "[Demuxer] Seek to stream \(streamIndex) timestamp \(timestamp) failed: \(ret)",
                category: .demux
            )
        } else if let stream = ctx.pointee.streams[Int(streamIndex)],
                  Self.forwardLandingCrossesUnreadFragment(ctx, stream: stream, timestamp: timestamp) {
            // AE#859: a fragmented MP4 indexes only the fragments it has read. The forward search
            // above loaded the fragment holding the target, but not the next one, so the first
            // sync sample "at or after" the target was whatever fragment an earlier read had left
            // in the index (measured: start at 150 s, seek to 52 s, landed at 116 s). Landing on
            // the sync sample before the target costs at most that one fragment, which the
            // producer's gate drops.
            let back = avformat_seek_file(ctx, streamIndex, Int64.min, timestamp, timestamp, 0)
            EngineLog.emit(
                "[Demuxer] AE#859: forward seek on stream \(streamIndex) to \(timestamp) crossed an "
                + "unread fragment; landed on the preceding sync sample instead (ret=\(back))",
                category: .demux
            )
        }
        finishByteSpaceRepositionLocked(ctx, landedTimestampSeek: ret >= 0)
        return ret >= 0
    }

    /// The steps every byte-space reposition starts with: refuse a source that cannot rewind (audit
    /// HLS-103: libavformat flushes its packet queue before it even tries a seek, so on such a source a
    /// refused seek is pure loss), drop the peeked packets and clear the latched AVIO state (AE#944).
    /// Caller holds `accessLock`.
    private func beginByteSpaceRepositionLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Bool {
        guard isSourceSeekable else { return false }
        dropsUntilKeyframe = nil
        dropPeekedPacketsLocked()
        clearLatchedReadStateLocked(ctx)
        return true
    }

    /// The steps every `avformat_seek_file` reposition ends with. The second `clearLatchedReadStateLocked`
    /// matters for the ones that ran under a read deadline: a read the deadline cut must not outlive it
    /// (AE#944). Caller holds `accessLock`.
    ///
    /// `landedTimestampSeek` is set after an `avformat_seek_file` to a time that landed. libavformat flushed
    /// its read state itself before that seek, and a demuxer on the generic index then set the stream's
    /// running timestamp to where it landed. Its packets carry no timestamps of their own and are numbered
    /// from that value, so a second flush restarted them at 0 at the landing. On the audio-only host a
    /// seek to 30 s then read the rest of the file as already played and ended the item at once (AE#1288).
    /// A seek that failed or that the read deadline cut short can leave a scan's packets and parser state
    /// behind without that flush, so it keeps it, as does every other reposition.
    private func finishByteSpaceRepositionLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>,
                                                 landedTimestampSeek: Bool = false) {
        let genericIndex = ctx.pointee.iformat.map { $0.pointee.flags & AVFMT_GENERIC_INDEX != 0 } ?? false
        if !Self.keepsLandingTimestamps(landedTimestampSeek: landedTimestampSeek, genericIndex: genericIndex) {
            avformat_flush(ctx)  // prevents assertion failures in matroskadec.c
        }
        clearLatchedReadStateLocked(ctx)
        resetSubpictureAssembly()  // #651: libavformat just dropped the parsers this stands in for
        lastReadClipIdx = -1  // AE#105: post-seek reads may land mid-clip; require a fresh clean crossing
    }

    /// Whether a reposition skips its trailing flush to keep the timestamp the seek left behind. Only for
    /// a time seek that landed, on a demuxer of libavformat's generic index, which numbers its packets
    /// from that timestamp. Those are raw MP3, AAC, AC-3, E-AC-3, DTS, WAV and TrueHD/MLP, and the raw
    /// video elementary streams (H.264, HEVC, VC-1, MPEG-1/2, MPEG-4 Part 2, AV1 OBU). Matroska, MP4 and
    /// MPEG-TS stamp their own packets. Raw H.264 and HEVC never land a time seek (no duration, no
    /// timestamps to search), so they keep the flush. Measured in docs/measurements.md (AE#1288).
    static func keepsLandingTimestamps(landedTimestampSeek: Bool, genericIndex: Bool) -> Bool {
        landedTimestampSeek && genericIndex
    }

    /// A disc title seeks by its tables (Blu-ray EP maps, DVD time map) whichever entry point asks.
    private func seekByDiscMapsLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>, sourceSeconds seconds: Double) -> Bool {
        seekByDiscTableLocked(ctx, sourceSeconds: seconds) || seekByDVDTimeMapLocked(ctx, sourceSeconds: seconds)
    }

    /// AE#859: whether the sync sample a forward seek to `timestamp` chose lies behind a hole in the
    /// stream's sample index, which in a fragmented MP4 is a fragment nobody has read yet. Only the
    /// mov demuxer builds its index fragment by fragment; every other container either indexes the
    /// whole file at open or seeks without an index.
    private static func forwardLandingCrossesUnreadFragment(
        _ ctx: UnsafeMutablePointer<AVFormatContext>, stream: UnsafeMutablePointer<AVStream>,
        timestamp: Int64
    ) -> Bool {
        guard let name = ctx.pointee.iformat?.pointee.name,
              String(cString: name).split(separator: ",").contains("mov") else { return false }
        let landing = av_index_search_timestamp(stream, timestamp, 0)
        guard landing >= 0 else { return false }
        let first = max(0, av_index_search_timestamp(stream, timestamp, AVSEEK_FLAG_BACKWARD | AVSEEK_FLAG_ANY))
        guard landing > first else { return false }
        var timestamps: [Int64] = []
        timestamps.reserveCapacity(Int(landing - first) + 1)
        for i in first...landing {
            guard let entry = avformat_index_get_entry(stream, i) else { return false }
            timestamps.append(entry.pointee.timestamp)
        }
        let tb = stream.pointee.time_base
        guard tb.num > 0, tb.den > 0 else { return false }
        let holeTicks = Int64(Double(tb.den) / Double(tb.num) * indexHoleSeconds)
        return indexHasHole(timestamps, holeTicks: max(1, holeTicks))
    }

    /// Consecutive samples further apart than this are not neighbours: no real stream leaves half a
    /// second between two pictures, while the shortest fragment a packager writes is about that long.
    static let indexHoleSeconds = 0.5

    static func indexHasHole(_ timestamps: [Int64], holeTicks: Int64) -> Bool {
        zip(timestamps, timestamps.dropFirst()).contains { $1 &- $0 > holeTicks }
    }

    private func resetAfterTimeSeek(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        if let pb = ctx.pointee.pb {
            avio_flush(pb)
            pb.pointee.eof_reached = 0
            pb.pointee.error = 0
        }
        avformat_flush(ctx)
        resetSubpictureAssembly()  // #651: libavformat just dropped the parsers this stands in for
        lastReadClipIdx = -1
    }

    /// AE#944: a failed read leaves `eof_reached` and `error` set on the AVIO context, and nothing in a
    /// byte-space seek clears them. `avio_seek`'s short forward path tests the stale `eof_reached`
    /// before it reads, gives up with AVERROR_EOF before resetting it, and `seek_frame_byte` drops that
    /// return, so the seek reports success while every later read replays the stored -1 (a side
    /// reader whose positioning read was cut by its deadline restarted until it gave up for the
    /// session). Cleared before every reposition, and after one that ran under a deadline. A closed or
    /// stopped source keeps its error, so a real teardown still wins. Caller holds `accessLock`.
    func clearLatchedReadStateLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) {
        // A reposition owns the read position from here, so an `interruptActiveRead()` aimed at the
        // read it replaced must not fail its own reads. Under `accessLock`, so the interrupted read
        // has already returned: clearing any earlier (for example as the seek is queued) lets that
        // read sleep on through the wake.
        avioProvider?.clearReadInterrupt()
        guard !isCloseRequested, probeControl?.isStopped != true, let pb = ctx.pointee.pb else { return }
        pb.pointee.eof_reached = 0
        pb.pointee.error = 0
    }

    /// #268: the source reader repositions itself on segmented sources whose natural axis is time.
    var timeSeekableReader: TimeSeekableIOReader? {
        (avioProvider as? CustomIOReaderBridge)?.timeSeekableReader
    }

    private weak var liveIngest: LiveIngestSourceInfo?
    /// Clock restarts a live HLS playlist announced so far; 0 for every other source.
    var announcedClockRestarts: Int { liveIngest?.announcedClockRestarts ?? 0 }

    /// AE#1075: the open went through `openDASH`, so the container is the virtual fragmented MP4.
    /// Read from the provider rather than the container name, which a plain MP4 shares.
    var isDASHSource: Bool {
        (avioProvider as? CustomIOReaderBridge)?.isDASHSource ?? false
    }

    /// AE#1075: a DASH source's declared video random-access points, seconds from the first. Empty for
    /// every other source and for a DASH one whose sidx does not promise a SAP at every subsegment.
    var dashRandomAccessStartsSeconds: [Double] {
        (avioProvider as? CustomIOReaderBridge)?.dashRandomAccessStartsSeconds ?? []
    }

    /// Fragmented MP4: set when this open indexed the file lazily, see
    /// `FragmentedMP4RandomAccess`.
    private(set) var fragmentRandomAccess: FragmentedMP4RandomAccess?

    /// The video random access points of a lazily indexed fragmented MP4, seconds from the
    /// first. Empty for every other source.
    var lazyFragmentRandomAccessStartsSeconds: [Double] { fragmentRandomAccess?.startsSeconds ?? [] }

    /// A/B switch: `AETHER_NO_LAZY_FRAGMENTS=1` indexes every fragmented MP4 in full.
    static let lazyFragmentIndexDisabled = ProcessInfo.processInfo.environment["AETHER_NO_LAZY_FRAGMENTS"] == "1"

    /// Whether the linked libavformat has movdec's `lazy_frag_index` (FFmpegBuild's
    /// mov-lazy-frag-index patch). An FFmpeg without it ignores the option and walks every
    /// fragment, which the reader would then serve one on-demand range at a time, so the lazy
    /// path is taken only where the option exists.
    static let lazyFragmentIndexAvailable: Bool = {
        guard let format = av_find_input_format("mov") else { return false }
        var priv: UnsafePointer<AVClass>? = format.pointee.priv_class
        guard priv != nil else { return false }
        return withUnsafeMutablePointer(to: &priv) {
            av_opt_find(UnsafeMutableRawPointer($0), "lazy_frag_index", nil, 0, AV_OPT_SEARCH_FAKE_OBJ) != nil
        }
    }()

    /// AE#1075: how far audio can run ahead of video in a DASH source's read order, see
    /// `DASHVirtualLayout.interleaveLeadSeconds`. 0 for every other source.
    var dashInterleaveLeadSeconds: Double {
        (avioProvider as? CustomIOReaderBridge)?.dashInterleaveLeadSeconds ?? 0
    }

    /// AE#1079: the longest video subsegment of a DASH source, see
    /// `DASHVirtualLayout.videoSubsegmentSeconds`. 0 for every other source.
    var dashVideoSubsegmentSeconds: Double {
        (avioProvider as? CustomIOReaderBridge)?.dashVideoSubsegmentSeconds ?? 0
    }

    /// Every engine seek target is a source PTS, while a `TimeSeekableIOReader` addresses elapsed media
    /// time (for HLS: the EXTINF sum in front of a segment). `movePlaylistOriginToZero` takes the
    /// container's origin out at the open, which leaves the anchoring stream's own start, a few frames.
    /// It matters most where that did not run or the origin is large: ffmpeg writes 1.4 s by default and
    /// broadcast-derived VOD routinely starts hours in. Handing the raw target to the reader sent a
    /// seek to item second 5 of a 1000 s-origin source to the LAST segment of its playlist, and the
    /// session clock left the item's own duration (measured on `hls-hevc-vod-long-offset`).
    private func repositionTimeSeekable(
        _ reader: TimeSeekableIOReader,
        toSourceSeconds seconds: Double,
        streamIndex: Int32
    ) -> Bool {
        reader.seek(to: max(0, seconds - sourcePTSOriginSeconds(streamIndex: streamIndex)))
    }

    /// PTS origin of the source axis in seconds: the anchoring stream's own `start_time` when it has
    /// one (a stream-anchored seek is measured against exactly that stream), else the container's.
    /// Unknown origins resolve to 0, which keeps the mapping identical to the pre-#268 behaviour.
    private func sourcePTSOriginSeconds(streamIndex: Int32) -> Double {
        guard let ctx = formatContext else { return 0 }
        if streamIndex >= 0, streamIndex < Int32(ctx.pointee.nb_streams),
           let stream = ctx.pointee.streams[Int(streamIndex)] {
            let start = stream.pointee.start_time
            let timeBase = stream.pointee.time_base
            if start != Int64.min, timeBase.num > 0, timeBase.den > 0 {
                return Double(start) * Double(timeBase.num) / Double(timeBase.den)
            }
        }
        let start = ctx.pointee.start_time
        guard start != Int64.min else { return 0 }
        return Double(start) / Double(AV_TIME_BASE)
    }

    /// #112 round 10: latched by the side reader once a timestamp positioning seek timed out or failed on this
    /// container (index-less MPEG-TS: read_timestamp binary search is either wedged or broken). Later re-arms on
    /// a reused demuxer skip straight to the byte estimate instead of paying the seek budget per positioning.
    /// Binary lockout, never re-armed for the demuxer's lifetime.
    private(set) var timestampSeekUnreliable = false

    func markTimestampSeekUnreliable() {
        accessLock.lock()
        defer { accessLock.unlock() }
        timestampSeekUnreliable = true
    }

    /// The stream libavformat would measure a `-1` seek against, or -1 when there is no context.
    ///
    /// Exposed because that choice is not stable across a session: `av_find_default_stream_index`
    /// scores `discard != AVDISCARD_ALL` at +200, so which stream anchors a seek changes with the
    /// discard configuration (#234).
    func defaultSeekReferenceStreamIndex() -> Int32 {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return -1 }
        return av_find_default_stream_index(ctx)
    }

    /// The stream a side reader should measure a seek to `seconds` against, chosen from the subtitle
    /// streams it reads (`candidates`). -1 hands the choice to libavformat (video in practice).
    ///
    /// AE#1142: an anchor is only usable where its own index reaches. `matroska_read_seek` clamps
    /// the target up to the anchor's FIRST entry, so a forced track whose first cue is at 900 s
    /// sent a seek to 6 s to 900 s and nothing in between was read; at or past its LAST entry it
    /// parses clusters forward until a new one appears, which for a track with no later cue is a
    /// read to EOF. `mov_seek_stream` clamps to sample 0 the same way. And a usable sparse anchor
    /// still lands on ITS last cue before the target, which can be minutes back.
    ///
    /// The rule is therefore this. Among the streams whose index brackets the target, the earliest
    /// landing inside `landingWindowSeconds` wins, which keeps a line that is still on screen
    /// (#234). Without one it is -1: a landing further back is a line that has ended, and video
    /// lands next to the target. Streams with no index entries (nothing parsed yet, or a container
    /// that builds it while reading) keep the old rule, the lowest index, but only when no
    /// candidate has an index.
    func sideReaderSeekAnchor(among candidates: some Sequence<Int32>, forSeconds seconds: Double,
                              landingWindowSeconds: Double = AetherEngine.subtitleDrainBackscanSeconds)
        -> Int32 {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return -1 }
        var unindexed: Int32?
        var anyIndexed = false
        var earliestInWindow: (index: Int32, landing: Double)?
        for index in candidates.sorted() {
            guard index >= 0, index < Int32(ctx.pointee.nb_streams),
                  let stream = ctx.pointee.streams[Int(index)] else { continue }
            let count = avformat_index_get_entries_count(stream)
            guard count > 0 else {
                if unindexed == nil { unindexed = index }
                continue
            }
            anyIndexed = true
            let tb = stream.pointee.time_base
            guard let target = Self.ticks(forSeconds: seconds, timeBase: tb) else { continue }
            let found = av_index_search_timestamp(stream, target, AVSEEK_FLAG_BACKWARD)
            guard found >= 0, found < count - 1,
                  let entry = avformat_index_get_entry(stream, found) else { continue }
            let landing = Double(entry.pointee.timestamp) * Double(tb.num) / Double(tb.den)
            if seconds - landing <= landingWindowSeconds,
               earliestInWindow.map({ landing < $0.landing }) ?? true {
                earliestInWindow = (index, landing)
            }
        }
        if let pick = earliestInWindow { return pick.index }
        return anyIndexed ? -1 : (unindexed ?? -1)
    }

    /// Seek with AVIO read deadline. Returns true if completed; false if aborted.
    /// Needed for VOD cue prewarm: missing/truncated MKV Cues causes matroska to
    /// degrade from "1-2 byte-range reads" into a linear half-file scan on a remote
    /// 70+ GB source (de-facto hang). Only AVIOReader honours the deadline.
    ///
    /// `anchorStreamIndex` names the stream the target is measured against. -1, the default, hands
    /// that choice to libavformat, which scores `discard != AVDISCARD_ALL` at +200 and therefore
    /// re-decides it whenever the discard configuration changes: a side reader that discarded
    /// everything but its subtitle stream was anchored on that stream by accident, and #230's
    /// pacing stream silently moved the anchor onto video keyframes (#234). A caller that reads one
    /// sparse stream wants its own axis, so it says so. An index outside the source falls back to
    /// the default rather than failing the seek.
    @discardableResult
    func seekBounded(to seconds: Double, anchorStreamIndex: Int32 = -1,
                     timeout: TimeInterval) -> Bool {
        seekBoundedOutcome(to: seconds, anchorStreamIndex: anchorStreamIndex, timeout: timeout) == .landed
    }

    private func seekBoundedOutcome(to seconds: Double, anchorStreamIndex: Int32, timeout: TimeInterval,
                                    isSuperseded: (@Sendable () -> Bool)? = nil) -> RepositionOutcome {
        // AE#1249: a read parked at a growing recording's edge holds `accessLock` until the next segment.
        timeSeekableReader?.wakeForReposition()
        accessLock.lock()
        defer { accessLock.unlock() }
        // AE#1285: checked again under the lock. A seek that passed the queue-side check can wait here
        // behind a parked read that a newer seek interrupts, and running it then would spend the
        // newer seek's wake on a stale target.
        if isSuperseded?() == true { return .superseded }
        guard let ctx = formatContext else { return .stalled }
        guard probeControl?.isStopped != true, !isCloseRequested else { return .stalled }
        // A stream-anchored seek carries the target in that stream's own time base; only the -1
        // form is expressed in AV_TIME_BASE units.
        var anchor: Int32 = -1
        var timeBase = Self.avTimeBase
        if anchorStreamIndex >= 0, anchorStreamIndex < Int32(ctx.pointee.nb_streams),
           let tb = ctx.pointee.streams[Int(anchorStreamIndex)]?.pointee.time_base,
           tb.num > 0, tb.den > 0 {
            anchor = anchorStreamIndex
            timeBase = tb
        }
        guard let timestamp = Self.ticks(forSeconds: seconds, timeBase: timeBase) else { return .stalled }
        // #409: the read position moves, so the repair drops its picture-order anchor and
        // re-anchors on the next keyframe (a seek always lands on one).
        noteCompositionRepairSeekLocked()
        // #268: a time-seekable source repositions itself instead of paying libavformat's byte-space
        // binary search, which on an index-less MPEG-TS is either wedged or broken (round 10 below) and
        // over HTTP would additionally be a request storm. No read deadline is armed: the reader's
        // reposition is a bookkeeping operation, the refetch happens behind the FIFO.
        if let reader = timeSeekableReader {
            dropPeekedPacketsLocked()
            guard repositionTimeSeekable(reader, toSourceSeconds: seconds, streamIndex: anchorStreamIndex) else {
                return .stalled
            }
            resetAfterTimeSeek(ctx)
            return .landed
        }
        guard beginByteSpaceRepositionLocked(ctx) else { return .stalled }
        // #112 round 9: the deadline lives on the provider protocol. Casting to AVIOReader here left a
        // disc-adapter source (CustomIOReaderBridge over HTTPDiscIOReader) unbounded: one positioning
        // seek on a remote ISO sat wedged ~230 s and every later re-arm queued behind it.
        avioProvider?.beginReadDeadline(secondsFromNow: timeout)
        defer { avioProvider?.endReadDeadline() }
        // The software path and the subtitle side reader reposition here, so a disc title seeks by its
        // EP maps or its DVD time map here too, whichever stream anchors the request.
        if seekByDiscMapsLocked(ctx, sourceSeconds: seconds) {
            let completed = !(avioProvider?.readDeadlineFired ?? false) && probeControl?.isStopped != true
            clearLatchedReadStateLocked(ctx)  // AE#944: a read the deadline cut must not outlive it
            return completed ? .landed : .stalled
        }
        let ret: Int32 = seekMatroskaByClusterLocked(ctx, to: timestamp, streamIndex: anchor, landing: .keyframe, armsDeadline: false)
            .map { $0 ? 0 : -1 } ?? avformat_seek_file(ctx, anchor, Int64.min, timestamp, Int64.max, 0)
        // matroska may return success with a partial index after abort; deadline flag
        // is authoritative, not ret.
        let capped = avioProvider?.readDeadlineFired ?? false
        let stopped = probeControl?.isStopped == true
        finishByteSpaceRepositionLocked(ctx, landedTimestampSeek: ret >= 0 && !capped && !stopped)
        // Fixed result flags only: FFmpeg refusal, read deadline, cancellation. No source identity.
        let flags = (ret < 0 ? 1 : 0) | (capped ? 2 : 0) | (stopped ? 4 : 0)
        EngineLog.emit("[DemuxReposition] flags=\(flags)", category: .swPlayback)
        return ret >= 0 && !capped && !stopped ? .landed : .stalled
    }

    /// How an off-actor reposition ended (#254). Named to mirror `SeekEvent.Outcome` so the engine's
    /// mapping onto the public seek-event stream is one line.
    enum RepositionOutcome: Sendable, Equatable {
        /// `avformat_seek_file` completed inside the budget; the read position is at the target.
        case landed
        /// The reposition did not complete: the read deadline fired, `avformat_seek_file` failed, or
        /// there was no open format context. The read position is undefined.
        case stalled
        /// A newer seek arrived before this one reached the demuxer, so it never ran.
        case superseded
    }

    /// `seekBounded` off the caller's actor (#254).
    ///
    /// `readPacket` holds `accessLock` for the whole of `av_read_frame`, so the `accessLock.lock()`
    /// inside every seek first waits out whatever read is in flight, up to `AVIOReader.connStallTimeout`
    /// (20 s), BEFORE the deadline armed inside `seekBounded` starts counting. A `@MainActor` host that
    /// calls the synchronous form therefore blocks the main thread for the length of one remote read;
    /// the field saw 4.4 s and 5.2 s "Fully Blocked" App Hangs on a WAN source that way. The deadline
    /// on its own does not fix that class, because it is armed on the far side of the lock.
    ///
    /// `queue` must be serial, so repositions stay in issue order, and must not be the queue the
    /// caller's demux loop occupies (that block never returns, so the seek would never run).
    /// `isSuperseded` is evaluated ON that queue, immediately before the FFmpeg call: a scrub burst
    /// then collapses onto its last target instead of paying one lock wait per seek. It is checked
    /// once more after `accessLock` is taken, because a newer seek can arrive during that wait.
    func seekBounded(to seconds: Double, anchorStreamIndex: Int32 = -1, timeout: TimeInterval,
                     on queue: DispatchQueue,
                     isSuperseded: (@Sendable () -> Bool)? = nil) async -> RepositionOutcome {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard isSuperseded?() != true else {
                    continuation.resume(returning: .superseded)
                    return
                }
                continuation.resume(returning: seekBoundedOutcome(
                    to: seconds, anchorStreamIndex: anchorStreamIndex, timeout: timeout,
                    isSuperseded: isSuperseded))
            }
        }
    }

    /// #112 round 8/10: byte-position seek for an index-less container. On a remote MPEG-TS with no index, a
    /// timestamp `avformat_seek_file` binary-searches via read_timestamp: dozens of remote range reads, each
    /// able to ride a starved connection's full timeout while the video pipeline competes for the origin
    /// (device: the subtitle side reader sat in one seek for minutes and every later re-arm queued behind it).
    /// Round 10: the estimate maps `target` onto the byte axis on the FILE-RELATIVE time axis. A Blu-ray
    /// title's bytes cover source times [startOrigin, startOrigin + duration] (600 s origin on the reporter's
    /// disc); mapping the absolute source PTS landed 227 s PAST the target, and the forward-only read loop
    /// parked ahead of the playhead with nothing to show. The landing is now verified by probing the first
    /// packet PTS and corrected proportionally (calibrated by the landing itself, at most
    /// `byteEstimateMaxCorrections` probes), all under one read deadline. Returns false without touching the
    /// position when size or duration is unknown.
    @discardableResult
    func seekByteEstimate(to seconds: Double, knownDuration: Double, timeout: TimeInterval = 8.0) -> Bool {
        guard !isCloseRequested else { return false }
        let origin = resolvedSourceStartOrigin
        let size: Int64? = {
            accessLock.lock()
            defer { accessLock.unlock() }
            return avioProvider?.resolvedByteSize
        }()
        guard let size,
              var byteTarget = Self.byteEstimateTarget(
                  fileSize: size, duration: knownDuration, target: seconds, startOrigin: origin)
        else { return false }
        avioProvider?.beginReadDeadline(secondsFromNow: timeout)
        defer { avioProvider?.endReadDeadline() }
        var attempt = 0
        var landedLog = "unverified"
        probing: while true {
            guard byteSeek(to: byteTarget) else { return false }
            guard avioProvider?.readDeadlineFired != true else { break }
            let landed: Double
            switch probeLandedSeconds() {
            case .landed(let probed):
                landed = probed
            case .unresolved:
                break probing  // no PTS in reach: keep the estimate as-is
            case .readFailed:
                // AE#944: a read that failed without the deadline firing means the reader cannot read
                // here at all. Reporting the estimate as applied hid that from the caller.
                guard avioProvider?.readDeadlineFired == true else { return false }
                break probing
            }
            landedLog = String(format: "%.2f", landed) + "s"
            let decision = Self.byteEstimateCorrection(
                landed: landed, target: seconds, startOrigin: origin, duration: knownDuration,
                fileSize: size, currentByte: byteTarget, attempt: attempt)
            switch decision {
            case .accept:
                // Rewind the probe reads so the caller's read loop starts at the accepted landing.
                _ = byteSeek(to: byteTarget)
                EngineLog.emit(
                    "[Demuxer] byte-estimate landed \(landedLog) for target "
                    + "\(String(format: "%.2f", seconds))s (origin \(String(format: "%.2f", origin))s, "
                    + "\(attempt) correction(s))",
                    category: .demux)
                return true
            case .probe(let next):
                byteTarget = next
                attempt += 1
            }
        }
        EngineLog.emit(
            "[Demuxer] byte-estimate accepted \(landedLog) for target \(String(format: "%.2f", seconds))s "
            + "(origin \(String(format: "%.2f", origin))s, deadline/probe exhausted after \(attempt) correction(s))",
            category: .demux)
        return byteSeek(to: byteTarget)
    }

    /// #112 round 8/10: byte offset for `seekByteEstimate`. `startOrigin` is the source PTS of the file's first
    /// byte (Blu-ray titles do not start at 0); `earlyBiasSeconds` shifts the landing a fixed number of seconds
    /// earlier so bitrate variance around the target biases toward landing BEFORE the playhead, never past it.
    /// (Round 8 used a fraction-of-file bias: 5% of a 2 h title is 375 s of remote forward read.)
    nonisolated static func byteEstimateTarget(
        fileSize: Int64, duration: Double, target: Double,
        startOrigin: Double = 0, earlyBiasSeconds: Double = 12.0
    ) -> Int64? {
        guard fileSize > 0, duration > 0, target >= 0 else { return nil }
        let fraction = min(1.0, max(0.0, (target - startOrigin - earlyBiasSeconds) / duration))
        return clampedByteOffset(Double(fileSize) * fraction, fileSize: fileSize)
    }

    /// `raw` as a byte offset in `[0, fileSize]` (audit DMX-103). The compare runs on the Double:
    /// the total is whatever the origin wrote in `Content-Range`, and a `min(fileSize, ...)` after
    /// `Int64(_:)` comes too late for a product that rounds up to 2^63 or past it.
    nonisolated static func clampedByteOffset(_ raw: Double, fileSize: Int64) -> Int64 {
        guard raw > 0 else { return 0 }
        return raw >= Double(fileSize) ? fileSize : Int64(raw)
    }

    /// Landing verdict for one byte-estimate probe (#112 round 10).
    enum ByteProbeDecision: Equatable {
        case accept
        case probe(Int64)
    }

    /// A late landing is unrecoverable for the forward-only side reader; a far-early landing wastes minutes of
    /// remote forward read. Both re-probe with the slope calibrated by the landing itself: `currentByte` covers
    /// `landed - startOrigin` seconds of media, so the corrected byte is proportional on the file-relative axis.
    nonisolated static let byteEstimateMaxCorrections = 2
    nonisolated static let byteEstimateAcceptEarlyWindowSeconds = 180.0
    nonisolated static func byteEstimateCorrection(
        landed: Double, target: Double, startOrigin: Double, duration: Double,
        fileSize: Int64, currentByte: Int64, attempt: Int, earlyBiasSeconds: Double = 12.0
    ) -> ByteProbeDecision {
        guard attempt < byteEstimateMaxCorrections, fileSize > 0, currentByte > 0 else { return .accept }
        let landedRel = landed - startOrigin
        let targetRel = target - startOrigin - earlyBiasSeconds
        guard landedRel > 1.0, targetRel > 0 else { return .accept }
        let late = landed > target
        let farEarly = landed < target - byteEstimateAcceptEarlyWindowSeconds
        guard late || farEarly else { return .accept }
        let corrected = clampedByteOffset(Double(currentByte) * (targetRel / landedRel), fileSize: fileSize)
        guard corrected != currentByte else { return .accept }
        return .probe(corrected)
    }

    /// Source PTS of the file's first byte, for the byte-estimate axis (#112 round 10). The reporter's remote
    /// ISO reports format.start_time as NOPTS while the video stream carries start_time 54000000 (600 s) in
    /// 1/90000, so the stream start backs up the format-level value.
    nonisolated static func sourceStartOrigin(
        formatStartUs: Int64, videoStreamStart: Int64, videoTimeBaseNum: Int32, videoTimeBaseDen: Int32
    ) -> Double {
        if formatStartUs != Int64.min, formatStartUs >= 0 {
            return Double(formatStartUs) / 1_000_000
        }
        if videoStreamStart != Int64.min, videoStreamStart >= 0, videoTimeBaseNum > 0, videoTimeBaseDen > 0 {
            return Double(videoStreamStart) * Double(videoTimeBaseNum) / Double(videoTimeBaseDen)
        }
        return 0
    }

    /// `sourceStartOrigin` resolved from this demuxer's own metadata.
    var resolvedSourceStartOrigin: Double {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return 0 }
        return sourceStartOriginLocked(ctx)
    }

    /// Caller holds `accessLock`.
    private func sourceStartOriginLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>) -> Double {
        var videoStart = Int64.min
        var tbNum: Int32 = 0
        var tbDen: Int32 = 0
        let vIdx = max(-1, av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        if vIdx >= 0, vIdx < Int32(ctx.pointee.nb_streams), let st = ctx.pointee.streams[Int(vIdx)] {
            videoStart = st.pointee.start_time
            tbNum = st.pointee.time_base.num
            tbDen = st.pointee.time_base.den
        }
        return Self.sourceStartOrigin(
            formatStartUs: ctx.pointee.start_time, videoStreamStart: videoStart,
            videoTimeBaseNum: tbNum, videoTimeBaseDen: tbDen)
    }

    /// Repositions a Blu-ray title to the keyframe at or before `seconds` (the folded source axis) by its
    /// clips' EP maps, in one byte seek. A timestamp search over a title whose clips each run their own
    /// clock from the same start cannot tell the clips apart: a 3000 s seek on a two-clip title whose
    /// clips both start at 11.6 s landed in the second clip, four packets before its end. Returns false,
    /// with nothing moved, when the title has no table; the caller searches by timestamp then. Caller
    /// holds `accessLock`.
    private func seekByDiscTableLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>, sourceSeconds seconds: Double) -> Bool {
        guard let table = discSeekTable,
              let hit = table.keyframe(forSourceSeconds: seconds, base0Sec: clipBase0Sec),
              avformat_seek_file(ctx, -1, hit.offset, hit.offset, hit.offset, AVSEEK_FLAG_BYTE) >= 0 else { return false }
        EngineLog.emit("[Demuxer] EP map seek: source=\(String(format: "%.3f", seconds))s -> clip \(hit.clip) keyframe "
                       + "\(String(format: "%.3f", hit.keyframeSec))s on its clock, byte \(hit.offset)", category: .demux)
        avformat_flush(ctx)
        resetSubpictureAssembly()  // #651
        lastReadClipIdx = -1  // AE#105: a landing mid-clip is not a clean crossing
        return true
    }

    /// Repositions a DVD title to the VOBU at or before `seconds` (the folded source axis: cell 0's base
    /// plus title time) by its time map, in one byte seek. Over a title whose cells restart their
    /// timestamps, a timestamp search lands nowhere near: a 2000 s seek read straight to the end of the
    /// title and the session ended. Returns false, with nothing moved, without a time map or before cell 0's
    /// base is known; the caller searches by timestamp then. Caller holds `accessLock`.
    private func seekByDVDTimeMapLocked(_ ctx: UnsafeMutablePointer<AVFormatContext>, sourceSeconds seconds: Double) -> Bool {
        guard let map = dvdTimeMap, clipBase0Sec.isFinite else { return false }
        let titleSeconds = max(0, seconds - clipBase0Sec)
        let offset = map.byteOffset(forTitleSeconds: titleSeconds)
        guard avformat_seek_file(ctx, -1, offset, offset, offset, AVSEEK_FLAG_BYTE) >= 0 else { return false }
        EngineLog.emit("[Demuxer] DVD time map seek: title=\(String(format: "%.3f", titleSeconds))s -> byte \(offset)",
                       category: .demux)
        avformat_flush(ctx)
        resetSubpictureAssembly()  // #651
        lastReadClipIdx = -1  // landing mid-cell; its offset comes from the next navigation pack
        return true
    }

    /// Absorbs a DVD navigation pack, recording the timestamp base of the cell it is in; true when the
    /// packet was one (the caller drops it). A navigation pack leads every VOBU, so a cell entered in
    /// order and a seek landing mid-cell both meet it before that cell's audio and video, and the cell's
    /// offset is in place before its first packet is folded. Caller holds `accessLock`.
    private func adoptDVDNav(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
        guard let ctx = formatContext,
              let stream = ctx.pointee.streams[Int(packet.pointee.stream_index)],
              stream.pointee.codecpar.pointee.codec_id == AV_CODEC_ID_DVD_NAV else { return false }
        guard let data = packet.pointee.data, packet.pointee.size > 0,
              let cellBase = Self.dvdCellBaseSeconds(pci: UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
        else { return true }
        let idx = ClipSpan.index(forPos: packet.pointee.pos, in: clipTimeline, fallback: lastClipIndex)
        if idx == 0 {
            if clipBase0Sec.isNaN { clipBase0Sec = cellBase }
            return true
        }
        guard clipBase0Sec.isFinite, idx < clipResolvedShiftSec.count else { return true }
        let shift = ClipFold.offsetSeconds(observedBaseSec: cellBase, base0Sec: clipBase0Sec,
                                           cumulativeBeforeSec: clipTimeline[idx].cumulativeBeforeSec)
        if !clipResolvedShiftSec[idx].isFinite || abs(clipResolvedShiftSec[idx] - shift) > 0.05 {
            clipResolvedShiftSec[idx] = shift
            EngineLog.emit("[Demuxer] DVD cell \(idx): base=\(String(format: "%.3f", cellBase))s "
                           + "cumBefore=\(String(format: "%.1f", clipTimeline[idx].cumulativeBeforeSec))s -> shift "
                           + "\(String(format: "%.3f", shift))s", category: .demux)
        }
        return true
    }

    /// The raw timestamp (seconds) at which the cell a navigation pack's PCI belongs to starts: the
    /// VOBU's start PTS (90 kHz) less the cell's elapsed time (C_ELTM, BCD with a frame count). nil for a
    /// DSI or a PCI too short to read; libavformat hands the two over as separate packets, the PCI's
    /// first byte 0x00, the DSI's 0x01.
    static func dvdCellBaseSeconds(pci data: UnsafeBufferPointer<UInt8>) -> Double? {
        guard data.count >= 0x1D, data[0] == 0x00 else { return nil }
        let startPTS = (UInt32(data[0x0D]) << 24) | (UInt32(data[0x0E]) << 16) | (UInt32(data[0x0F]) << 8) | UInt32(data[0x10])
        func bcd(_ b: UInt8) -> Double { Double(Int(b >> 4) * 10 + Int(b & 0x0F)) }
        let frameByte = data[0x1C]
        let fps: Double = (frameByte >> 6) == 1 ? 25 : ((frameByte >> 6) == 3 ? 30000.0 / 1001.0 : 0)
        let elapsed = bcd(data[0x19]) * 3600 + bcd(data[0x1A]) * 60 + bcd(data[0x1B])
            + (fps > 0 ? bcd(frameByte & 0x3F) / fps : 0)
        return Double(startPTS) / 90000 - elapsed
    }

    /// One AVSEEK_FLAG_BYTE positioning seek + flush. Shared by the estimate probe loop.
    private func byteSeek(to byteTarget: Int64) -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext else { return false }
        noteCompositionRepairSeekLocked()  // #409: re-anchor on the next keyframe
        guard beginByteSpaceRepositionLocked(ctx) else { return false }
        if Self.isMatroska(ctx) {
            latchMatroskaIndexReachLocked(ctx)
            matroskaIndexHasHoles = true
        }
        let ret = avformat_seek_file(ctx, -1, Int64.min, byteTarget, Int64.max, AVSEEK_FLAG_BYTE)
        finishByteSpaceRepositionLocked(ctx)
        return ret >= 0
    }

    /// What `probeLandedSeconds` saw after a byte-estimate landing.
    private enum LandingProbe {
        case landed(Double)
        /// No timestamp in reach: EOF, or packets that carried none it could place.
        case unresolved
        /// The read itself failed, as opposed to reaching EOF (AE#944).
        case readFailed
    }

    /// First packet PTS (seconds, folded source axis) after a byte-estimate landing. The side reader has every
    /// stream but its own subtitle discarded (#104), and subtitle packets are sparse; the video stream is
    /// temporarily re-enabled so the probe resolves within a few packets, then its discard is restored.
    private func probeLandedSeconds() -> LandingProbe {
        let videoIndex: Int32 = {
            accessLock.lock()
            defer { accessLock.unlock() }
            guard let ctx = formatContext else { return -1 }
            return max(-1, av_find_best_stream(ctx, AVMEDIA_TYPE_VIDEO, -1, -1, nil, 0))
        }()
        let restoreDiscard = setStreamDiscardForProbe(index: videoIndex)
        defer { if restoreDiscard { setStreamDiscard(index: videoIndex, discard: AVDISCARD_ALL) } }
        for _ in 0..<128 {
            let read: UnsafeMutablePointer<AVPacket>?
            do { read = try readPacket() } catch { return .readFailed }
            guard let pkt = read else { return .unresolved }  // EOF
            var packet: UnsafeMutablePointer<AVPacket>? = pkt
            defer { trackedPacketFree(&packet) }
            let ts = pkt.pointee.pts != Int64.min ? pkt.pointee.pts : pkt.pointee.dts
            guard ts != Int64.min else { continue }
            let seconds: Double? = {
                accessLock.lock()
                defer { accessLock.unlock() }
                guard let ctx = formatContext,
                      pkt.pointee.stream_index >= 0,
                      pkt.pointee.stream_index < Int32(ctx.pointee.nb_streams),
                      let st = ctx.pointee.streams[Int(pkt.pointee.stream_index)]
                else { return nil }
                let tb = st.pointee.time_base
                guard tb.num > 0, tb.den > 0 else { return nil }
                return Double(ts) * Double(tb.num) / Double(tb.den)
            }()
            if let seconds { return .landed(seconds) }
        }
        return .unresolved
    }

    /// Re-enables a discarded probe stream. Returns true if it flipped the discard (caller restores it).
    private func setStreamDiscardForProbe(index: Int32) -> Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext, index >= 0, index < Int32(ctx.pointee.nb_streams),
              let st = ctx.pointee.streams[Int(index)], st.pointee.discard == AVDISCARD_ALL
        else { return false }
        st.pointee.discard = AVDISCARD_DEFAULT
        return true
    }

    private func setStreamDiscard(index: Int32, discard: AVDiscard) {
        accessLock.lock()
        defer { accessLock.unlock() }
        guard let ctx = formatContext, index >= 0, index < Int32(ctx.pointee.nb_streams),
              let st = ctx.pointee.streams[Int(index)] else { return }
        st.pointee.discard = discard
    }

    /// Arm a wall-clock read deadline on the AVIO reader so a stalled HTTP read
    /// (seek or readPacket) aborts instead of parking. Used by FrameExtractor still
    /// extraction so a disposable scrub thumbnail bounds its decode and never freezes
    /// the serial decode queue (issue #27). No-op for file:// / custom sources.
    func beginReadDeadline(secondsFromNow seconds: TimeInterval) {
        callerArmedReadDeadline = true
        avioProvider?.beginReadDeadline(secondsFromNow: seconds)
    }

    /// Disarm the read deadline armed by `beginReadDeadline`.
    func endReadDeadline() {
        callerArmedReadDeadline = false
        avioProvider?.endReadDeadline()
    }

    /// Fast lock-free unblock: AVIO read callback returns -1, av_read_frame returns
    /// at once. No resource freeing. Call before close() when cancelling a pump.
    func markClosed() {
        #if DEBUG
        if isReadInFlightForTesting { markedClosedDuringReadLock.withLock { $0 = true } }
        #endif
        interrupt.requestClose()
        closeRequestLock.lock()
        closeRequested = true
        let provider = avioProvider
        closeRequestLock.unlock()
        provider?.markClosed()
        cancelOwnedSourceReader()
    }

    /// Wake a blocked AVIO read without permanently closing the demuxer or provider.
    /// Safe to call outside `accessLock` so a blocked `readPacket()` unwinds and releases `accessLock`.
    func interruptActiveRead() {
        avioProvider?.interruptActiveRead()
    }

    /// AE#1285: whether `av_read_frame` holds `accessLock` right now, and whether a seek cut it.
    private let packetReadState = OSAllocatedUnfairLock<(inFlight: Bool, interrupted: Bool)>(
        initialState: (inFlight: false, interrupted: false))

    /// Wake a packet read that is parked for a position a seek just replaced, and only that. A
    /// reposition or Cues load holding `accessLock` is left alone: matroska keeps a Cues parse cut
    /// short as a partial index for the rest of the session. Safe to call outside `accessLock`.
    func interruptParkedPacketRead() {
        packetReadState.withLock { state in
            guard state.inFlight else { return }
            state.interrupted = true
            avioProvider?.interruptActiveRead()
        }
    }

    /// Clear a prior `interruptActiveRead()` latch on the provider and reset any transient
    /// AVIO error/eof flags on `formatContext.pb` so subsequent reads/seeks succeed cleanly.
    func clearReadInterrupt() {
        avioProvider?.clearReadInterrupt()
        accessLock.lock()
        defer { accessLock.unlock() }
        if let pb = formatContext?.pointee.pb {
            pb.pointee.error = 0
            pb.pointee.eof_reached = 0
        }
    }

    /// Static metadata probes only. Strong ownership outlives the native interrupt callback.
    var probeControl: ProbeControl? {
        get { interrupt.probeControl }
        set { interrupt.probeControl = newValue }
    }

    /// Target of the format context's interrupt callback, owned for the demuxer's whole life so the
    /// unretained pointer libavformat holds cannot dangle.
    private let interrupt = DemuxInterrupt()

    /// Caps the source bytes libavformat may consume until `endInputByteBudget`, enforced below
    /// `av_read_frame`. A pass that sets AVDISCARD_ALL on other streams needs this: the demuxer reads
    /// and drops their blocks inside one `av_read_frame`, where no packet or packet-byte cap sees them.
    /// Overshoot is at most one read. Call from the thread that reads packets.
    func beginInputByteBudget(_ bytes: Int64) {
        accessLock.lock()
        defer { accessLock.unlock() }
        if let provider = avioProvider {
            provider.beginReadByteBudget(bytes)
        } else if let pb = formatContext?.pointee.pb {
            interrupt.armInputCeiling(pb: pb, bytes: bytes)
        }
    }

    func endInputByteBudget() {
        accessLock.lock()
        defer { accessLock.unlock() }
        avioProvider?.endReadByteBudget()
        interrupt.disarmInputCeiling()
    }

    /// True when a read was refused because the budget armed by `beginInputByteBudget` was spent.
    var inputByteBudgetExhausted: Bool {
        accessLock.lock()
        defer { accessLock.unlock() }
        return (avioProvider?.readByteBudgetExhausted ?? false) || interrupt.inputCeilingHit
    }

    func close() {
        interrupt.requestClose()
        avioProvider?.markClosed()  // unblocks av_read_frame (tvOS suspends threads in background)
        accessLock.lock()
        packingSample = nil
        interrupt.disarmInputCeiling()
        // Audit DMX-108: the table is emptied BEFORE the streams are freed, and close waits for
        // every `withStream` caller already inside, so no thread is left holding a freed `AVStream*`.
        streamTableLock.lock()
        streamTable = []
        trackSnapshot = TrackSnapshot()
        while streamUsers > 0 { streamTableLock.wait() }
        streamTableLock.unlock()
        dropPeekedPacketsLocked()
        dropHeldDolbyVisionBaseLocked()
        doviLayers = nil
        doviJoinsEnhancement = false
        doviOriginalBaseExtradata = nil
        foldsBluRayDolbyVisionLayers = false
        let hadFormatContext = formatContext != nil
        if formatContext != nil {
            avformat_close_input(&formatContext)
        }
        formatContext = nil
        compositionRepair = nil
        compositionRepairEvaluated = false
        keepsUnnamedDataDiscarded = false
        refreshStreamTableLocked()
        accessLock.unlock()

        let providerToClose = avioProvider
        avioProvider = nil
        providerToClose?.close()
        releaseOwnedSourceReader()
        if hadFormatContext || providerToClose != nil {
            onResourceTeardownForTesting?(Thread.isMainThread)
        }
    }

    deinit {
        close()
    }
}

enum DemuxerError: Error, CustomNSError, CustomStringConvertible, LocalizedError {
    case openFailed(code: Int32)
    case streamInfoFailed(code: Int32)
    case readFailed(code: Int32)
    /// AE#1180: the demuxer handed out an encrypted sample, which it does only when no key was given
    /// for it. The packet is dropped, never passed on.
    case encryptedWithoutKey
    /// AE#1180: keys were given, but the samples they decrypt do not decode: the key is wrong.
    case decryptionFailed

    static var errorDomain: String { "AetherEngine.DemuxerError" }
    static let ffmpegErrorCodeKey = "AetherFFmpegErrorCode"
    var errorUserInfo: [String: Any] {
        switch self {
        case .openFailed(let code), .streamInfoFailed(let code), .readFailed(let code):
            return [NSLocalizedDescriptionKey: description, Self.ffmpegErrorCodeKey: Int(code)]
        case .encryptedWithoutKey, .decryptionFailed:
            return [NSLocalizedDescriptionKey: description]
        }
    }
    // Preserve Swift's implicit NSError codes from before CustomNSError conformance.
    var errorCode: Int {
        switch self {
        case .openFailed: 0
        case .streamInfoFailed: 1
        case .readFailed: 2
        case .encryptedWithoutKey: 3
        case .decryptionFailed: 4
        }
    }

    static func preservedFFmpegCode(in error: Error?) -> Int? {
        var next = error as NSError?
        for _ in 0..<6 {
            guard let current = next else { break }
            if current.domain == errorDomain,
               let code = current.userInfo[ffmpegErrorCodeKey] as? Int,
               code < 0, Int32(exactly: code) != nil { return code }
            next = current.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return nil
    }

    /// AE#283: this is the most common error at the load boundary, and the AVERROR code is the whole
    /// diagnosis (INVALIDDATA vs a POSIX errno vs EOF). Rendering it keeps a refused transcode
    /// distinguishable from a corrupt file.
    var description: String {
        switch self {
        case .openFailed(let code): "Demuxer: open failed (\(FFmpegErr.text(for: code)))"
        case .streamInfoFailed(let code): "Demuxer: stream info failed (\(FFmpegErr.text(for: code)))"
        case .readFailed(let code): "Demuxer: read failed (\(FFmpegErr.text(for: code)))"
        case .encryptedWithoutKey: "Demuxer: the source is encrypted and no decryption key was given"
        case .decryptionFailed: "Demuxer: the decryption key does not decrypt the source"
        }
    }

    var errorDescription: String? { description }
}

/// Answers libavformat's interrupt callback. `probeControl` is set before open; the input ceiling is
/// armed and read only on the thread that holds the demuxer's access lock for the native call.
private final class DemuxInterrupt: @unchecked Sendable {
    var probeControl: ProbeControl?
    private var pb: UnsafeMutablePointer<AVIOContext>?
    private var ceiling: Int64 = .max
    private(set) var inputCeilingHit = false

    /// Audit DMX-109: set by `Demuxer.markClosed()` from any thread, read by libavformat's callback
    /// on the demux thread. A provider-backed input stops on its provider's own flag; a local-path
    /// input has no provider, so this is the only way a close reaches a read parked on a slow volume.
    /// Holds the uptime of the first request, so the open timings can say how long the stream
    /// analysis took to honour it.
    private let closeRequested = OSAllocatedUnfairLock<UInt64?>(initialState: nil)

    func requestClose() {
        let now = DispatchTime.now().uptimeNanoseconds
        closeRequested.withLock { if $0 == nil { $0 = now } }
    }
    var isCloseRequested: Bool { closeRequested.withLock { $0 != nil } }
    var closeRequestedAt: UInt64? { closeRequested.withLock { $0 } }

    /// The MPEG-TS header wait of the one `avformat_find_stream_info` an open makes
    /// (`TransportStreamHeaderWait`). Armed and disarmed by `probeStreams` on the thread that makes
    /// the call, which is the thread libavformat calls back on, so it needs no lock.
    private var headerWaitContext: UnsafeMutablePointer<AVFormatContext>?
    private var headerWaitIsMPEGTS = false
    private var headerWaitStart: UInt64 = 0
    /// The window runs on time in which the input delivered data (`TransportStreamHeaderWait.counted`).
    private var headerWaitCounted: UInt64 = 0
    private var headerWaitLastProgress: UInt64 = 0
    private var headerWaitBytes: Int64?
    private var headerWaitReleasedAfter: UInt64?

    func armHeaderWait(_ ctx: UnsafeMutablePointer<AVFormatContext>, startedAt: UInt64) {
        headerWaitContext = ctx
        headerWaitIsMPEGTS = Demuxer.isMPEGTS(ctx)
        headerWaitStart = startedAt
        headerWaitCounted = 0
        headerWaitLastProgress = startedAt
        headerWaitBytes = ctx.pointee.pb?.pointee.bytes_read
        headerWaitReleasedAfter = nil
    }

    /// Returns how far into the pass the wait was released, nil when it never was.
    func disarmHeaderWait() -> UInt64? {
        headerWaitContext = nil
        defer { headerWaitReleasedAfter = nil }
        return headerWaitReleasedAfter
    }

    /// Clears `AVFMTCTX_NOHEADER` once `TransportStreamHeaderWait` says the wait can only be for a
    /// PMT that is not coming. That is the transition the TS demuxer makes itself when the last PMT
    /// arrives, and it interrupts nothing: `find_stream_info` still stops only once every stream
    /// passes its own checks, and keeps reading under the same budget until then.
    private func releaseHeaderWaitIfDue() {
        guard let ctx = headerWaitContext, headerWaitReleasedAfter == nil else { return }
        let noHeader = (ctx.pointee.ctx_flags & AVFMTCTX_NOHEADER) != 0
        guard noHeader else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let bytes = ctx.pointee.pb?.pointee.bytes_read
        if bytes == nil || bytes != headerWaitBytes {
            headerWaitCounted = TransportStreamHeaderWait.counted(
                headerWaitCounted, gap: now &- min(now, headerWaitLastProgress))
            headerWaitLastProgress = now
            headerWaitBytes = bytes
        }
        let programs = (0..<Int(ctx.pointee.nb_programs)).lazy.compactMap { ctx.pointee.programs[$0] }
            .map { program in
                TransportStreamHeaderWait.Program(
                    pmtVersion: program.pointee.pmt_version,
                    audioVideoStreams: TransportStreamHeaderWait.audioVideoCount(
                        of: Self.mediaTypes(of: program, in: ctx)))
            }
        guard TransportStreamHeaderWait.shouldRelease(isMPEGTS: headerWaitIsMPEGTS, noHeader: noHeader,
                                                      elapsedNanoseconds: headerWaitCounted, programs: programs)
        else { return }
        ctx.pointee.ctx_flags &= ~AVFMTCTX_NOHEADER
        headerWaitReleasedAfter = now &- min(now, headerWaitStart)
    }

    /// The codec types of the streams a program's PMT declared.
    private static func mediaTypes(of program: UnsafeMutablePointer<AVProgram>,
                                   in ctx: UnsafeMutablePointer<AVFormatContext>) -> some Sequence<AVMediaType> {
        let indexes = program.pointee.stream_index
        let declared = indexes == nil ? 0 : Int(program.pointee.nb_stream_indexes)
        let streamCount = Int(ctx.pointee.nb_streams)
        return (0..<declared).lazy.compactMap { k -> AVMediaType? in
            guard let index = indexes.map({ Int($0[k]) }), index < streamCount,
                  let codecpar = ctx.pointee.streams[index]?.pointee.codecpar else { return nil }
            return codecpar.pointee.codec_type
        }
    }

    /// Local (URLContext) inputs only: a provider-backed input never consults this callback per read.
    func armInputCeiling(pb: UnsafeMutablePointer<AVIOContext>, bytes: Int64) {
        self.pb = pb
        let (sum, overflow) = pb.pointee.bytes_read.addingReportingOverflow(max(0, bytes))
        ceiling = overflow ? .max : sum
        inputCeilingHit = false
    }

    func disarmInputCeiling() {
        pb = nil
        ceiling = .max
    }

    func shouldInterrupt() -> Bool {
        if isCloseRequested { return true }
        if probeControl?.isStopped == true { return true }
        if let pb, pb.pointee.bytes_read >= ceiling {
            inputCeilingHit = true
            return true
        }
        releaseHeaderWaitIfDue()
        return false
    }
}

/// When the stream analysis of an MPEG-TS may stop waiting for a PMT that is not coming.
///
/// The TS demuxer sets `AVFMTCTX_NOHEADER` at open and clears it only once every program the PAT
/// lists has sent its PMT. Until then `avformat_find_stream_info` cannot take its "all info found"
/// exit, so a PAT that lists a program whose PMT never arrives (a multiplex fragment some IPTV
/// panels and restreamers pass through) holds the pass to its whole budget, 50 MiB / 60 s on the
/// playback profile, after every stream it has is resolved. Measured through `aetherctl play --live`
/// on a live-paced synthetic channel (median of 5): 58.7 s, 32 MB and three requests (the reader
/// reconnects at the end of the 30 s fixture and the pass runs to its 60 s cap) against 2.5 s, 1.6 MB
/// and one request once the wait is released.
///
/// The release is due once all of these hold:
/// - the input is MPEG-TS and still has `AVFMTCTX_NOHEADER`;
/// - the pass has received data for `releaseAfterNanoseconds` (`counted`: a stall counts as at most
///   one PMT interval, so a source that stops delivering does not run the window down);
/// - a program has no PMT (`AVProgram.pmt_version == -1`) while another has one with an audio or
///   video stream.
///
/// A TS whose programs all send their PMT, every other format and a TS with no streams at all are
/// never touched. A PMT that first arrives after the release adds its streams during playback reads,
/// as one does today after a budget-capped pass or a PMT version change.
enum TransportStreamHeaderWait {
    /// ETSI TR 101 290 expects a PMT at least every 0.5 s, so this is five missed repetitions. The
    /// PAT itself is already parsed by `avformat_open_input`.
    static let releaseAfterNanoseconds: UInt64 = 2_500_000_000

    /// The PMT interval TR 101 290 allows. A longer gap between two reads that moved data counts as
    /// this much, since no PMT could have arrived while nothing did.
    static let maxCountedGapNanoseconds: UInt64 = 500_000_000

    /// Advances the window by the time since the input last delivered data, capped at one PMT interval.
    static func counted(_ counted: UInt64, gap: UInt64) -> UInt64 {
        counted &+ min(gap, maxCountedGapNanoseconds)
    }

    struct Program: Equatable, Sendable {
        /// `AVProgram.pmt_version`: -1 until the program's PMT has been parsed.
        let pmtVersion: Int32
        /// The audio and video streams among the program's `stream_index` entries.
        let audioVideoStreams: Int
    }

    /// Only audio and video make a program ready. A data, SCTE-35 or teletext stream passes FFmpeg's
    /// `has_codec_parameters` as soon as its PMT is parsed, so a release next to a program that has
    /// only those would end the pass on the audio and video the TS demuxer guessed from bare packets
    /// (`auto_guess`, codec probed from the payload), before the TV program's PMT has declared its
    /// streams, their languages and its subtitle tracks. Measured on a live-paced channel with a
    /// teletext-only service and a TV PMT 6 s late: released at 2.5 s with guessed tracks, against
    /// no release and the PMT's tracks once only audio and video count.
    static func audioVideoCount<Types: Sequence>(of types: Types) -> Int where Types.Element == AVMediaType {
        types.reduce(0) { $0 + ($1 == AVMEDIA_TYPE_AUDIO || $1 == AVMEDIA_TYPE_VIDEO ? 1 : 0) }
    }

    static func shouldRelease<Programs: Sequence>(
        isMPEGTS: Bool, noHeader: Bool, elapsedNanoseconds: UInt64, programs: Programs
    ) -> Bool where Programs.Element == Program {
        guard isMPEGTS, noHeader, elapsedNanoseconds >= releaseAfterNanoseconds else { return false }
        var missing = false
        var ready = false
        for program in programs {
            if program.pmtVersion == -1 {
                missing = true
            } else if program.audioVideoStreams > 0 {
                ready = true
            }
            if missing && ready { return true }
        }
        return false
    }
}

/// How the open's `avformat_find_stream_info` ended, appended to the `open timings` line as
/// `; probe stop=..., unresolved=..., programs=..., pmtMissing=..., headerWait=..., probeBytes=...,
/// closeToReturn=...`. Derived after the call from public state only. Carries no URL, header,
/// codec-private data or payload.
struct ProbeReport: Equatable, Sendable {
    enum Stop: String, Sendable {
        /// No header wait left and every audio / video stream has its parameters. FFmpeg's own frame
        /// rate and first-timestamp checks are not visible from public state, so a pass that spent its
        /// duration budget on those reads `resolved` too.
        case resolved
        case probesize
        case analyzeduration
        case eof
        case readError = "read-error"
        /// A close (`markClosed()` / `close()`) ended the pass.
        case stopped
        /// A probe limit or cancellation (`ProbeControl`) or the input byte ceiling ended the pass.
        case interrupted
    }

    let stop: Stop
    /// Audio and video streams, not parked and not attached pictures, still missing their size
    /// (and pixel format, when a decoder exists) or their sample rate / channel count.
    let unresolved: Int
    let programs: Int
    /// MPEG-TS programs whose PMT never arrived during the pass. 0 for every other format.
    let pmtMissing: Int
    /// How far into the pass `TransportStreamHeaderWait` released the header wait, nil when it did not.
    let headerWaitReleasedAfter: UInt64?
    /// `pb->bytes_read` across the call.
    let probeBytes: Int64
    /// From the close request to the call's return, nil without a close.
    let closeToReturn: UInt64?
    /// Attachments without a codec id kept out of the pass (`parkUnnamedAttachments`, AE#1129).
    var attachmentsParked = 0

    var logFields: String {
        func ms(_ ns: UInt64) -> String { "\(ns / 1_000_000)ms" }
        return "probe stop=\(stop.rawValue), unresolved=\(unresolved), programs=\(programs), "
            + "pmtMissing=\(pmtMissing), headerWait=\(headerWaitReleasedAfter.map { "released@\(ms($0))" } ?? "-"), "
            + "probeBytes=\(probeBytes), closeToReturn=\(closeToReturn.map(ms) ?? "-"), "
            + "attachmentsParked=\(attachmentsParked)"
    }

    /// The first cause that applies, in the order a pass can end: a close or an interrupt ends it
    /// wherever it is, a read error or the end of the input ends it before any budget, and only a
    /// pass with every stream resolved and no header wait counts as resolved.
    static func stop(closeRequested: Bool, interrupted: Bool, readError: Bool, eofReached: Bool,
                     noHeader: Bool, unresolved: Int, probeBytes: Int64, probesize: Int64) -> Stop {
        if closeRequested { return .stopped }
        if interrupted { return .interrupted }
        if readError { return .readError }
        if eofReached { return .eof }
        if !noHeader && unresolved == 0 { return .resolved }
        if probeBytes >= probesize { return .probesize }
        return .analyzeduration
    }

    /// Mirrors the parameters `has_codec_parameters` asks of audio and video. Other stream types
    /// never count.
    static func isUnresolved(codecType: AVMediaType, width: Int32, format: Int32, hasDecoder: Bool,
                             sampleRate: Int32, channels: Int32) -> Bool {
        switch codecType {
        case AVMEDIA_TYPE_VIDEO:
            return width <= 0 || (hasDecoder && format == AV_PIX_FMT_NONE.rawValue)
        case AVMEDIA_TYPE_AUDIO:
            return sampleRate <= 0 || channels <= 0
        default:
            return false
        }
    }
}
