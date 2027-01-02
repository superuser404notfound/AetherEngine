import AVFoundation
import Foundation
import os
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// HLS-fMP4 loopback session: libavformat `hls` muxer fed by `Demuxer`, fragments
/// redirected into `SegmentCache` via custom `io_open`/`io_close2`, served to
/// AVPlayer by a local HTTP server that blocks on a condvar until the requested
/// segment is muxed.
public final class HLSVideoEngine: @unchecked Sendable {

    // MARK: - Errors

    public enum HLSVideoEngineError: Error, CustomStringConvertible, LocalizedError {
        case openFailed(reason: String)
        case noVideoStream
        case unsupportedCodec(rawCodecID: UInt32)
        case zeroDuration
        case unsupportedDVProfile(profile: Int, compatID: Int)
        case muxerInit(underlying: Error)
        case alreadyStarted
        case notStarted

        public var description: String {
            switch self {
            case .openFailed(let r):     return "HLSVideoEngine: open failed (\(r))"
            case .noVideoStream:         return "HLSVideoEngine: source has no video stream"
            case .unsupportedCodec(let id): return "HLSVideoEngine: unsupported codec id \(id) (only HEVC and H.264 supported)"
            case .zeroDuration:          return "HLSVideoEngine: source has zero duration (cannot build segment plan)"
            case .unsupportedDVProfile(let p, let c): return "HLSVideoEngine: unsupported Dolby Vision profile \(p).\(c)"
            case .muxerInit(let e):      return "HLSVideoEngine: muxer init failed (\(e))"
            case .alreadyStarted:        return "HLSVideoEngine: session already started"
            case .notStarted:            return "HLSVideoEngine: session not started"
            }
        }

        public var errorDescription: String? { description }
    }

    // MARK: - State

    let sourceURL: URL
    /// AE#792: the session's live header set. Seeded from `sourceHTTPHeaders` at init; `AetherEngine`
    /// installs its session store here before `start()`, so the opens below and the playback demuxer it
    /// hands over read the same value, and `updateRequestHeaders(_:)` reaches both.
    var requestHeaders: RequestHeaderStore
    var sourceHTTPHeaders: [String: String] { requestHeaders.current }
    private let dvModeAvailable: Bool
    /// The transcode route (`LoadOptions.transcodesVideoForAirPlayReceiver`): the codec this session
    /// encodes the source's video to, nil for a session that hands the source's own video on.
    private let videoTranscodeCodec: VideoTranscodeCodec?
    /// The session's encoder, shared by every producer so they all emit samples for one `init.mp4`.
    private var videoTranscoder: VideoTranscoder?
    /// The host's deinterlace choice for the transcode route, set by the engine before `prepare()`.
    var transcodeDeinterlace = DeinterlaceConfig()
    /// What the transcode route encodes to, nil when the session is not on it.
    var videoTranscodeStatus: VideoTranscodeStatus? {
        restartLock.lock(); defer { restartLock.unlock() }
        return videoTranscoder?.status
    }

    /// From `LoadOptions.keepDvh1TagWithoutDV`; default OFF, set only for misreporting DV panels.
    private let keepDvh1TagWithoutDV: Bool

    /// From `LoadOptions.forceDolbyVisionOnNonDVDisplay` (AE#455); default OFF. Read only by the P8.1
    /// route, and only while `effectiveDvMode` is false.
    let forceDolbyVisionOnNonDVDisplay: Bool

    /// Sodalite#245: the load found HDR10+ in a source the forced route would take, and the host prefers
    /// it (`LoadOptions.preferHDR10PlusOverForcedDolbyVision`). The forced route then stands down and the
    /// source keeps the native Profile 8.1 route, whose base layer carries that HDR10+ to the panel.
    let forcedDolbyVisionYieldsToHDR10Plus: Bool

    /// From `LoadOptions.dolbyVisionHandling`; default `.automatic`. `.baseLayerOnly` sends a Dolby
    /// Vision source with a presentable base layer down the plain hvc1 / av01 route on every display
    /// (`VideoRoutingPolicy.presentsDolbyVisionBaseLayer`), ahead of every DV branch including AE#455.
    /// Resolved against the source by the load, or by `prepare()` when it opened the source itself.
    private(set) var dolbyVisionHandling: DolbyVisionHandling

    /// From `LoadOptions.stereoPresentation`: how a 3D source is presented (`StereoVideoSignal.resolve`).
    let stereoPresentation: StereoPresentation

    /// From `LoadOptions.declaredPictureArea` (AE#1260): what the host asked the inits to declare.
    let declaredPictureArea: CGRect?

    /// The aperture this session's inits declare, normalized to the frame, or nil when they declare
    /// none (nothing asked, live, or `MP4SegmentMuxer.declaredApertureCrop` refused it). Written with
    /// the video configuration, read by the engine on the main actor.
    var declaredCleanAperture: CGRect? { declaredCleanApertureBox.withLock { $0 } }
    private let declaredCleanApertureBox = OSAllocatedUnfairLock<CGRect?>(initialState: nil)

    /// Diagnostic lever for `aetherctl serve --stereo`: resolve the stereo signal as visionOS does on a
    /// system that presents 2D, so a Mac can serve a visionOS simulator or device what it would get.
    let stereoOnAnySystem: Bool

    /// What this session tells AVPlayer about a stereo source; nil for 2D. Set with the video config.
    private(set) var stereoSignal: StereoVideoSignal?

    /// Sodalite#268: whether init.mp4 carries a Dolby Vision record AVFoundation composes (HEVC Profile 5,
    /// 8.1, 8.4, 20, and 7 served as 8.1). False for a source served as its base layer, Profile 8.2 and
    /// AV1. Set with the video config; read by the macOS label upgrade (`dolbyVisionLabelUpgrade`).
    private(set) var servesComposableDolbyVisionRecord = false

    /// From `LoadOptions.convertsHDR10PlusToDolbyVision`, already resolved by the caller (the display presents
    /// Dolby Vision, the source carries HDR10+); default false. Acted on in `prepare` for an HEVC PQ source
    /// with no Dolby Vision record of its own (`hdr10PlusDolbyVisionParameters`).
    let convertsHDR10PlusToDolbyVision: Bool

    /// AE#532: the profile this source's own RPU reports, when the container record was worth doubting
    /// (`DolbyVisionRecordAudit`). nil when nothing was read, which is every source but a Profile 5
    /// record over a BT.2020 YCbCr HDR VUI. The route believes it over the record.
    let dolbyVisionRPUProfile: Int?
    /// Sodalite#236: the rate the load measured on packets because the declared one was not a
    /// standard rate (`SourceFrameRateMeasurement`); nil keeps the stream's declared rate.
    let measuredFrameRate: AVRational?
    /// Sodalite#236: one 2:3 film verdict for every producer of the session.
    let pulldownLatch = PulldownCadenceLatch()

    /// Match Content master toggle at load time; one input to the master-vs-media-playlist routing decision.
    private let matchContentEnabled: Bool

    /// Whether the connected display can present any HDR (HDR10, HLG, HDR10+, or DV).
    private let displaySupportsHDR: Bool

    /// Whether the panel was already in HDR at load time (`currentEDRHeadroom > 1`). When true,
    /// master-playlist routing is safe regardless of `matchContentEnabled` (AetherEngine#4).
    private let panelIsInHDRMode: Bool

    /// `dvModeAvailable || keepDvh1TagWithoutDV`; DV routing branches key off this.
    var effectiveDvMode: Bool { dvModeAvailable || keepDvh1TagWithoutDV }

    /// Caller-chosen audio stream index; nil falls back to `av_find_best_stream`. Enables
    /// host-driven track switching via `AetherEngine.selectAudioTrack(index:)` reload.
    private let audioSourceStreamIndexOverride: Int32?
    /// AE#641: the source audio streams this session already found undecodable (their bridge decoded
    /// nothing). When the pick lands on one again, the cascade goes straight to its video-only tail.
    let undecodableAudioStreamIndices: Set<Int32>

    /// Whether the cascade has to skip the stream it is about to build a pipeline for.
    nonisolated static func isKnownUndecodable(_ indices: Set<Int32>, sourceAudioStreamIndex: Int32) -> Bool {
        sourceAudioStreamIndex >= 0 && indices.contains(sourceAudioStreamIndex)
    }

    /// AE#443: whoever REPLACES one of these two mid-session owes the session the totals the outgoing
    /// instance held (`retireDemuxer` / `retireProducer` below). They carry the session's byte and
    /// restart counters, and a fresh instance starts them at zero.
    var demuxer: Demuxer?
    var cache: SegmentCache?   // internal for the teardown-partial witness test
    var producer: HLSSegmentProducer? {
        didSet {
            // Audit SEG-104: a gate open is checked against this under `anchorShiftLock`, atomically
            // with what it records, so a producer that was replaced cannot record after.
            anchorShiftLock.lock()
            installedProducerEpoch = producer?.epoch
            anchorShiftLock.unlock()
        }
    }
    private var server: HLSLocalServer?
    var provider: VideoSegmentProvider?
    /// AE#1217: restart targets the provider traced to the player's read-ahead. Guarded by restartLock.
    private var readAheadRestartTargets = Set<Int>()
    /// Restarts the engine asked for itself, until they run. Guarded by `restartLock`.
    private var engineRestartTargets = Set<Int>()
    let nativeLiveDVRPolicy = LiveDVRRetentionPolicy() // shared native retention contract; internal for integration witnesses
    private let liveRetentionQueue = DispatchQueue(label: "com.aetherengine.live-retention", qos: .utility)
    private var liveRetentionScheduled = false // restartLock; at most one pending I/O job
    private var liveRetentionRevision: UInt64 = 0 // restartLock; do not lose an update during I/O

    var nativeLiveDVRWindow: LiveDVRRetentionPolicy.Snapshot? { nativeLiveDVRPolicy.snapshot }
    var nativeLiveDVRMandatoryBytes: Int { subsystemSnapshot().cache?.nativeLiveMandatoryBytes ?? 0 }

    func setNativeLiveDVRLimits(_ limits: LiveDVRLimits, availableCapacityBytes: Int64?) -> Bool {
        restartLock.lock()
        let currentCache = cache
        let currentProvider = provider
        restartLock.unlock()
        guard isLiveSession, let currentCache, currentProvider != nil else { return false }
        nativeLiveDVRPolicy.update(limits, availableBytes: availableCapacityBytes, residentBytes: currentCache.totalBytes)
        currentCache.startNativeLiveDVRExpiryChecks()
        restartLock.lock()
        liveRetentionRevision &+= 1
        let schedule = !liveRetentionScheduled
        liveRetentionScheduled = true
        restartLock.unlock()
        if schedule {
            liveRetentionQueue.async { [weak self] in
                self?.drainNativeLiveRetentionUpdates()
            }
        }
        return true
    }

    private func drainNativeLiveRetentionUpdates() {
        while true {
            restartLock.lock()
            let revision = liveRetentionRevision
            let currentProvider = provider
            restartLock.unlock()
            currentProvider?.applyNativeLiveDVRRetention()
            restartLock.lock()
            let settled = liveRetentionRevision == revision
            if settled { liveRetentionScheduled = false }
            restartLock.unlock()
            if settled { return }
        }
    }

    /// The 2026-09-02 field session retained 64 segments spanning more than four minutes. Cache
    /// mutations can arrive much faster than a host timeline needs to redraw, so fold them into at
    /// most four snapshots a second while preserving every final resident shape.
    ///
    /// The fold is timed on a private-queue `DispatchSourceTimer`, not on `Task.sleep` in a detached
    /// task. The cooperative pool is capped at the core count and never overcommits, and this engine's
    /// own reader work blocks threads in it (AE#422), so a delayed job there arrives when a thread
    /// frees up rather than when it was due: `SlowServeSignal` records a `userInitiated` `asyncAfter`
    /// that did not fire within 15 s on a loaded CI runner. A band is wanted exactly while the engine
    /// is busiest, which is precisely when that queue is worst.
    private let residentRangesPublishLock = NSLock()
    private let residentRangesPublishQueue = DispatchQueue(
        label: "aether.residentranges.publish", qos: .utility)
    private var residentRangesPublishTimer: DispatchSourceTimer?
    private var residentRangesPublishPending = false
    private var residentRangesObserver: (@Sendable ([ClosedRange<Double>]) -> Void)?

    func setResidentRangesObserver(
        _ observer: (@Sendable ([ClosedRange<Double>]) -> Void)?
    ) {
        residentRangesPublishLock.lock()
        residentRangesObserver = observer
        residentRangesPublishLock.unlock()
    }

    func noteResidentSetChanged() {
        residentRangesPublishLock.lock()
        residentRangesPublishPending = true
        guard residentRangesPublishTimer == nil else {
            residentRangesPublishLock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: residentRangesPublishQueue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .never,
                       leeway: .milliseconds(10))
        timer.setEventHandler { [weak self] in self?.publishResidentRanges() }
        residentRangesPublishTimer = timer
        residentRangesPublishLock.unlock()
        timer.resume()
    }

    /// Drops a fold that has not fired yet. The engine clears its published band on teardown, so a
    /// snapshot that lands after this would describe a cache that is already gone.
    private func cancelResidentRangesPublish() {
        residentRangesPublishLock.lock()
        let timer = residentRangesPublishTimer
        residentRangesPublishTimer = nil
        residentRangesPublishPending = false
        residentRangesPublishLock.unlock()
        timer?.cancel()
    }

    private func publishResidentRanges() {
        residentRangesPublishLock.lock()
        residentRangesPublishPending = false
        let observer = residentRangesObserver
        residentRangesPublishLock.unlock()

        observer?(residentPlaylistRanges())

        residentRangesPublishLock.lock()
        let fired = residentRangesPublishTimer
        residentRangesPublishTimer = nil
        let publishAgain = residentRangesPublishPending
        residentRangesPublishLock.unlock()
        fired?.cancel()
        if publishAgain { noteResidentSetChanged() }
    }

    /// Side demuxer for live HLS ingest with a separate audio rendition playlist; nil for muxed-audio
    /// sessions. Torn down by `stop()` identically to the main demuxer (markClosed + detached close).
    var sideAudioDemuxer: Demuxer?

    /// Packed-audio companion (Apple HLS packed audio: raw ADTS AAC, AC-3 or E-AC-3 + ID3 PRIV program-clock anchor).
    /// `startPts` is the PRIV timestamp rescaled into the side stream's time base; the fallback duration is
    /// one codec frame. Both threaded onto the producer for synthesized side-audio timestamps. nil for TS / muxed.
    private var packedSideAudioStartPts: Int64?
    private var packedSideAudioFallbackDurationPts: Int64 = 0
    private var packedSideAudioSampleRate: Int32 = 0

    /// Stream index actually muxed (post override-validation and stream-copy/bridge cascade), or -1
    /// for video-only. For demuxed-audio sessions indexes the SIDE demuxer. Set once in `start()`;
    /// host reads this to avoid triggering a pointless reload of the track already on air.
    public private(set) var activeAudioSourceStreamIndex: Int32 = -1

    /// Audio tracks from the side demuxer, snapshotted at `start()`. Empty for muxed-audio sessions.
    public private(set) var companionAudioTracks: [TrackInfo] = []

    var videoStreamIndex: Int32 = -1
    var savedVideoConfig: HLSSegmentProducer.StreamConfig?
    var savedAudioConfig: HLSSegmentProducer.AudioConfig?

    /// When true, the session exposes the native subtitle WebVTT rendition (separate from the A/V
    /// variant, served by HLSLocalServer) and arms its cue readers on track selection (#15 / Sodalite#32).
    /// Set before `start()`.
    var enableNativeSubtitleTrackForSession: Bool = false

    /// AE#682: the host asked for an I-frame rendition. Whether the session can serve one is decided
    /// in `start()` and read back as `iFrameRenditionVerdict`.
    var iFramePlaylistRequested = false
    /// AE#682: an independent reader for a custom-IO source, which this session cannot reopen by URL.
    /// Set before `start()`. The session owns it from then on and closes it: through the side reader
    /// that took it, at once when the rendition stays absent, or in `stop()`.
    var customIFrameReader: (reader: IOReader, formatHint: String?)?
    private(set) var iFrameRenditionVerdict: IFrameRenditionEligibility.Verdict = .absent(.notRequested)
    /// False for a Dolby Vision Profile 5 / 10.0 source in a build without the
    /// `DolbyVisionStillReshaping` trait: none of its frames can become a correct still.
    private(set) var yieldsStills = true
    /// Dolby Vision without a displayable base layer (Profile 5, AV1 Profile 10.0) in a build without
    /// the `DolbyVisionStillReshaping` trait: only the system compositor shows it in colour, so scrub
    /// previews go through `compositorPreviewFile`. With the trait those sources take the still path.
    private(set) var previewNeedsCompositor = false
    private let compositorPreviewLock = NSLock()
    private var compositorPreviewFiles: [(identity: String, file: CompositorPreviewFile)] = []
    private var compositorPreviewSerial = 0
    private var compositorHoldURL: URL?
    /// Bumped by every `compositorPreviewFile` call, so a source read queued behind newer requests
    /// is skipped instead of making the latest one wait for it.
    private var compositorPreviewRequest = 0
    /// Keyframes for previews outside the resident window: the served I-frame rendition when there
    /// is one, else a side reader of this session's own, built on the first request that needs it.
    /// Guarded by `restartLock`.
    private var previewKeyframes: IFrameRendition?
    private var previewKeyframeBuilder: PreviewKeyframeBuilder?
    /// Whether this session may read preview keyframes off the source: the I-frame rendition's own
    /// rule (keyframe-aligned plan, a reopenable URL, no serial or held origin, no disc), decided at
    /// start. A Profile 5 / 10.0 session never serves that rendition, so this is asked separately.
    private var previewReadsSource = false
    /// Configured before start; only controls the elective sparse still ladder.
    var generatesBackgroundScrubPreviews = true

    /// Sparse stills for what nothing resident covers (`KeyframeStillLadder`). Eligibility is the
    /// I-frame rule minus the serial-origin exclusion, because the ladder reads only while the origin
    /// has nothing in flight. Guarded by `restartLock`, like the reader and builder below.
    private var stillLadderEligible = false
    private var stillLadderSource: (keyframes: IFrameRendition, builder: PreviewKeyframeBuilder)?
    /// The ladder also fills a served I-frame rendition ahead of AVKit, through the rendition's own
    /// reader and cache, so a scrub does not wait on a read (and a tone map) per thumbnail. Guarded
    /// by `restartLock`.
    private var iFramePrefetchActive = false
    /// Rung bookkeeping, guarded by `stillLadderLock`. `stillLadderComplete` only gates the log line.
    private let stillLadderLock = NSLock()
    private var stillLadderCached: Set<Int> = []
    private var stillLadderFailures: [Int: Int] = [:]
    private var stillLadderReadInFlight = false
    private var stillLadderStartedAt: DispatchTime?
    private var stillLadderLastRungAt: DispatchTime?
    private var stillLadderComplete = false
    /// The playhead of the latest engine tick, for the reads a finished window rung chains on.
    private var stillLadderPlayhead: Double?
    private let stillLadderQueue = DispatchQueue(label: "aether.still-ladder", qos: .utility)
    nonisolated static let compositorPreviewFileLimit = 12
    /// AE#682: the server withheld the JPEG I-frame playlist because AVPlayer never asked for a media
    /// segment, which is how a refused HDR variant looks next to an SDR I-frame rendition.
    var iFrameRenditionWithheld: Bool { server?.iFrameRenditionWithheld ?? false }
    private var iFrameRendition: IFrameRendition?

    /// Native subtitle rendition marked DEFAULT=YES in the master (Sodalite#32). Set before `start()`; the
    /// provider advertises this ordinal as the group default so a host-selected legible track renders.
    var nativeSubtitleDefaultOrdinal: Int = 0

    /// Serve the SUBTITLES rendition as one whole-program .vtt (Sodalite#32). Set before `start()`.
    var nativeSubtitleWholeProgram: Bool = false

    /// Source position (seconds) the playback stream started at (resume/seek). Device-confirmed AVKit anchors a
    /// whole-program VOD .vtt's time 0 to the stream start, so whole-program cues shift by this so cue-for-source-S
    /// lands at currentTime S (from-start = 0 = no shift). Set before `start()`. Sodalite#32.
    var subtitleStreamStartSeconds: Double = 0

    /// Source position (seconds, playlist axis) the session will start at (resume/seek). Set
    /// before `start()`; anchors the FIRST producer at the matching segment instead of seg0
    /// (#93 residual: the seg0 cold start was torn down unwatched on every resume, and the
    /// fetch/restart race could 404 the item into a host reload). nil/0 keeps baseIndex 0.
    // Public so aetherctl's serve --start-position can repro the anchored resume path (#99).
    public var initialStartSeconds: Double?
    /// Resolved in start() from `initialStartSeconds` once the segment plan exists.
    private(set) var initialProducerBaseIndex: Int = 0
    /// `LoadOptions.resumeSnapBackSeconds` for this session. Set before `start()`.
    var resumeSnapBackSeconds: Double?
    /// The keyframe start a resume snapped back to, set by start(); nil when the start stayed exact.
    private(set) var resolvedInitialStartSeconds: Double?
    /// #941: the segment the running pump opened at, so a restart can tell whether it continues that
    /// run. restartLock.
    private var pumpRunStartIndex: Int?
    /// Set once the main demuxer sits at the initial producer's start (step 8's seek ran early).
    var demuxerAtInitialProducerStart = false

    /// One cue store per declared text track (#55, all-tracks), ordinal-aligned with
    /// `nativeSubtitleLanguagesForSession`. Re-threaded onto every producer restart so
    /// per-segment cue drain survives seek/audio-switch. Empty = no native subtitles active.
    var nativeSubtitleCueStoresForSession: [NativeSubtitleCueStore] = []

    /// ISO 639-2 / BCP-47 language tags parallel to `nativeSubtitleCueStoresForSession`.
    /// nil entry = no language box for that track.
    var nativeSubtitleLanguagesForSession: [String?] = []

    /// Per-rendition master metadata parallel to the stores (unique NAMEs + FORCED dispositions);
    /// empty falls back to per-ordinal locale names, which collapse in AVFoundation when a
    /// language repeats. Built by `AetherEngine.nativeSubtitleRenditionInfos(for:)` at load.
    var nativeSubtitleRenditionInfosForSession: [NativeSubtitleRenditionInfo] = []

    /// AE#1049: every source audio track for the master's audio group, already uniquely named. The
    /// provider makes the served one the group's primary entry. Empty = opt-out.
    var audioTrackChoicesForSession: [AudioRenditionChoice] = []

    /// #77 / #131: the caption tap's stream (-1 when captions sit in the video bitstream or there is no
    /// tap), and what a producer feeds it. Set before start(). Asked for every producer with the source
    /// position it reads from (AE#1380), so the tap survives seek/reload/wedge and knows each new run.
    var closedCaptionStreamIndexForSession: Int32 = -1
    var closedCaptionFeedForSession: (@Sendable (Double?) -> ClosedCaptionTap.Feed)?
    /// AE#1095: the captions decoded for the segments this session parks, and where a session that
    /// adopts parked segments hands theirs over.
    var closedCaptionHarvestForParking: (@Sendable () -> ClosedCaptionHarvest?)?
    var onParkedClosedCaptions: (@Sendable (ClosedCaptionHarvest) -> Void)?

    /// #260: per-frame presentation times on both axes. Lock-guarded because the pump reads it once per muxed
    /// frame while the host can install or clear it from any thread at any time (a subtitle track switched
    /// mid-title must not have to wait for the next producer).
    private let frameTimeObserverLock = NSLock()
    private var _nativeVideoFrameTimeObserver: NativeVideoFrameTimeObserver?

    func setNativeVideoFrameTimeObserver(_ observer: NativeVideoFrameTimeObserver?) {
        frameTimeObserverLock.lock()
        _nativeVideoFrameTimeObserver = observer
        frameTimeObserverLock.unlock()
    }

    /// The enhancement-route tap (`LoadOptions.dualLayerRoute == .avPlayerOutput`). Wired onto every
    /// producer the session builds, so a restart or a seek keeps feeding it under a new epoch.
    private let videoPacketTapLock = NSLock()
    private var _videoPacketTap: VideoPacketTap?

    func setVideoPacketTap(_ tap: VideoPacketTap?) {
        videoPacketTapLock.lock()
        _videoPacketTap = tap
        videoPacketTapLock.unlock()
    }

    private func videoPacketTapSnapshot() -> VideoPacketTap? {
        videoPacketTapLock.lock(); defer { videoPacketTapLock.unlock() }
        return _videoPacketTap
    }

    /// `LoadOptions.hdr10PlusHandling == .strip`, handed to every producer the session builds.
    var stripsHDR10Plus = false

    /// Per-packet Dolby Vision RPU / HDR10+ observer. Lock-guarded like the frame time observer.
    private let packetMetadataObserverLock = NSLock()
    private var _videoPacketMetadataObserver: VideoPacketMetadataObserver?

    func setVideoPacketMetadataObserver(_ observer: VideoPacketMetadataObserver?) {
        packetMetadataObserverLock.lock()
        _videoPacketMetadataObserver = observer
        packetMetadataObserverLock.unlock()
    }

    private func videoPacketMetadataObserverSnapshot() -> VideoPacketMetadataObserver? {
        packetMetadataObserverLock.lock(); defer { packetMetadataObserverLock.unlock() }
        return _videoPacketMetadataObserver
    }

    private func nativeVideoFrameTimeObserverSnapshot() -> NativeVideoFrameTimeObserver? {
        frameTimeObserverLock.lock(); defer { frameTimeObserverLock.unlock() }
        return _nativeVideoFrameTimeObserver
    }

    /// Monotonic producer generation handed to each producer (#260). Process-wide rather than per
    /// session (#314): a `load()` builds a new HLSVideoEngine, and a per-instance counter would restart
    /// under a host that is still holding the outgoing session's reports. Its own allocator, with its
    /// own lock, because `makeProducer` runs both under `restartLock` (live reopen) and outside it
    /// (initial bring-up), and because two sessions overlap while the outgoing one unwinds.
    private static let producerEpochs = FrameTimeSequence()

    private func nextProducerEpoch() -> UInt64 {
        HLSVideoEngine.producerEpochs.next()
    }

    /// Sodalite#32: ordinal-aligned source stream indices for the native subtitle cue stores (nil entry =
    /// no demuxable stream, e.g. a sidecar). Drives the producer's subtitle tap: the pump keeps these
    /// streams and hands their packets to the session tap, which decodes into the ordinal's store. Set
    /// before start() by the host, or by the auto-attach/attach APIs.
    var nativeSubtitleSourceStreamIndicesForSession: [Int32?] = []

    /// Session-lifetime tap decode routes keyed by source stream index. Decoders persist across producer
    /// restarts so their internal dedup absorbs the re-read overlap; the store dedups again on append.
    /// Guarded by subtitleTapLock: an abandoned wedged producer's final packets can race the replacement
    /// producer's tap.
    private var subtitleTapRoutes: [Int32: (decoder: EmbeddedSubtitleDecoder, store: NativeSubtitleCueStore)] = [:]
    private let subtitleTapLock = NSLock()

    /// #112 rework: session-lifetime retention of every embedded subtitle stream's packets,
    /// harvested by the producer pump (no second connection, no side demuxer). The MainActor
    /// overlay drainer decodes from it near the playhead. Survives producer restarts.
    let subtitlePacketStore = SubtitlePacketStore()

    /// #112 rework: every embedded subtitle stream in the session demuxer, text AND bitmap.
    /// These all stay in the producer keep-set so late track enables need no restart.
    var allEmbeddedSubtitleStreamIndices: Set<Int32> {
        Set((demuxer?.subtitleTrackInfos() ?? []).map { Int32($0.id) })
    }

    /// #112 rework: build an overlay decoder for any embedded subtitle stream (text or
    /// bitmap), seeded exactly like the tap routes. The drainer owns the returned decoder.
    func makeOverlayDecoder(streamIndex: Int32) -> EmbeddedSubtitleDecoder? {
        guard let dem = demuxer else {
            SubtitleDecoderOpenLog.note(stream: streamIndex, codec: nil, reason: "noSessionDemuxer")
            return nil
        }
        let w = savedVideoConfig.map { Int32($0.codecpar.pointee.width) } ?? 1920
        let h = savedVideoConfig.map { Int32($0.codecpar.pointee.height) } ?? 1080
        let pq = savedVideoConfig?.codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084
        // Audit DMX-108: the decoder copies what it needs out of the stream inside the call, so a
        // live reopen's close() cannot free the stream underneath it.
        let made = dem.withStream(at: streamIndex) { stream in
            EmbeddedSubtitleDecoder(stream: stream,
                                    sourceVideoWidth: w > 0 ? w : 1920,
                                    sourceVideoHeight: h > 0 ? h : 1080,
                                    sourceIsPQ: pq,
                                    preserveASSMarkup: preserveASSMarkupForSubtitleTap,
                                    teletextPage: teletextPageForSubtitleTap)
        }
        if made == nil {
            SubtitleDecoderOpenLog.note(stream: streamIndex, codec: nil, reason: "noStreamAtIndex")
        }
        return made ?? nil
    }

    /// Sodalite#32 Phase 2: tap decoders honor the host's markup preference so the overlay can render
    /// styled ASS from tap-fed cues; the WebVTT rendition strips the markup at serve time instead.
    /// Set before start() (AetherEngine+Loading).
    var preserveASSMarkupForSubtitleTap = false
    var teletextPageForSubtitleTap: Int? = nil

    var subtitleTapActive: Bool {
        subtitleTapLock.lock(); defer { subtitleTapLock.unlock() }
        return !subtitleTapRoutes.isEmpty
    }

    func subtitleTapCoversStream(_ idx: Int32) -> Bool {
        subtitleTapLock.lock(); defer { subtitleTapLock.unlock() }
        return subtitleTapRoutes[idx] != nil
    }

    /// Enable the native WebVTT subtitle renditions for the session (#55). Call before `start()`
    /// so the master playlist declares the SUBTITLES group. `aetherctl serve --native-subs` uses
    /// this; a full session wires it via `LoadOptions.prepareNativeSubtitles`.
    public func requestNativeSubtitleTrack() {
        enableNativeSubtitleTrackForSession = true
    }

    /// Ask for an I-frame rendition in the master (AE#682), the `LoadOptions.serveIFramePlaylist`
    /// path a full session uses. Must precede `start()`.
    public func requestIFramePlaylist() {
        iFramePlaylistRequested = true
    }

    /// Attach `count` fresh cue stores (one per declared text track) to the current producer (#55).
    /// Call after `start()`. `languages` and `sourceStreamIndices` are ordinal-aligned, nil-padded.
    public func attachNativeSubtitleStores(count: Int, languages: [String?] = [],
                                           sourceStreamIndices: [Int32?] = []) {
        guard count > 0 else { return }
        let stores = (0..<count).map { _ in NativeSubtitleCueStore() }
        let langs = (0..<count).map { i in i < languages.count ? languages[i] : nil }
        let indices = (0..<count).map { i in i < sourceStreamIndices.count ? sourceStreamIndices[i] : nil }
        // Guard the session arrays under restartLock: a runtime attach (this call, host thread) otherwise
        // races the pump thread iterating them in handleVideoShiftKnown and makeProducer's read (#55).
        restartLock.lock()
        nativeSubtitleCueStoresForSession = stores
        nativeSubtitleLanguagesForSession = langs
        nativeSubtitleSourceStreamIndicesForSession = indices
        let prod = producer
        restartLock.unlock()
        rebuildSubtitleTapRoutes()
        armSubtitleTap(on: prod)
    }

    /// AE#1127: the pump never sees the events a muxer left in a track's header, so the rendition
    /// gets them here, once per store. Own decoders and no tap lock: the pump keeps tapping while
    /// a long script decodes.
    private func fillNativeStoresWithHeaderEvents() {
        guard let dem = demuxer else { return }
        let tracks = dem.subtitleTrackInfos().filter { !$0.headerEvents.isEmpty }
        guard !tracks.isEmpty else { return }
        // Read under the tap lock like the route rebuild, never restartLock: a producer build calls
        // this and may hold it.
        subtitleTapLock.lock()
        let stores = nativeSubtitleCueStoresForSession
        let sourceStreamIndices = nativeSubtitleSourceStreamIndicesForSession
        subtitleTapLock.unlock()
        for (store, sidx) in zip(stores, sourceStreamIndices) {
            guard let sidx, let track = tracks.first(where: { Int32($0.id) == sidx }),
                  store.claimHeaderEventFill(),
                  let made = dem.withStream(at: sidx, { stream in
                      // Same shape as the tap route's decoder, so both write the same cue to the store.
                      EmbeddedSubtitleDecoder(stream: stream, sourceVideoWidth: 1920, sourceVideoHeight: 1080,
                                              preserveASSMarkup: preserveASSMarkupForSubtitleTap)
                  }), let decoder = made else { continue }
            var cues: [SubtitleCue] = []
            for event in track.headerEvents {
                let packet = StoredSubtitlePacket(ptsSeconds: event.startSeconds,
                                                  durationSeconds: event.durationSeconds,
                                                  flags: 0, payload: event.payload)
                if let decoded = AetherEngine.decodeStoredSubtitlePacket(packet, with: decoder) {
                    cues.append(contentsOf: decoded.cues)
                }
            }
            store.appendCues(cues)
        }
    }

    /// Attach one store per non-bitmap subtitle track from the engine's demuxer (#55, all-tracks).
    /// Call after `start()`. Returns per-track languages for logging.
    @discardableResult
    public func attachAllNativeSubtitleStores() -> [String?] {
        // Decoder-name classifier: an exact-match Set of descriptor names here never matched TrackInfo.codec
        // (the libavcodec decoder name), so bitmap tracks leaked into the native subtitle store set.
        let text = (demuxer?.subtitleTrackInfos() ?? []).filter { !AetherEngine.isBitmapSubtitleCodec($0.codec) }
        let languages = text.map { $0.language }
        attachNativeSubtitleStores(count: text.count, languages: languages,
                                   sourceStreamIndices: text.map { Int32($0.id) })
        return languages
    }

    // MARK: - Subtitle pump tap (Sodalite#32)

    /// (Re)build the session tap routes from the current stores + stream indices. One
    /// EmbeddedSubtitleDecoder per demuxable text track, plain text (the native rendition carries no
    /// markup). Decoders live for the session, not the producer, so a restart's re-read dedups.
    private func rebuildSubtitleTapRoutes() {
        rebuildSubtitleTapRoutesLocked()
        fillNativeStoresWithHeaderEvents()
    }

    private func rebuildSubtitleTapRoutesLocked() {
        subtitleTapLock.lock()
        defer { subtitleTapLock.unlock() }
        subtitleTapRoutes.removeAll()
        guard let dem = demuxer else { return }
        let w = savedVideoConfig.map { Int32($0.codecpar.pointee.width) } ?? 1920
        let h = savedVideoConfig.map { Int32($0.codecpar.pointee.height) } ?? 1080
        let pq = savedVideoConfig?.codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084
        for (ordinal, sidx) in nativeSubtitleSourceStreamIndicesForSession.enumerated() {
            guard let sidx, ordinal < nativeSubtitleCueStoresForSession.count else { continue }
            // Audit DMX-108: see `makeOverlayDecoder`.
            let made = dem.withStream(at: sidx) { stream in
                EmbeddedSubtitleDecoder(stream: stream,
                                        sourceVideoWidth: w > 0 ? w : 1920,
                                        sourceVideoHeight: h > 0 ? h : 1080,
                                        sourceIsPQ: pq,
                                        preserveASSMarkup: preserveASSMarkupForSubtitleTap,
                                        teletextPage: teletextPageForSubtitleTap)
            }
            guard let decoder = made ?? nil else { continue }
            subtitleTapRoutes[sidx] = (decoder, nativeSubtitleCueStoresForSession[ordinal])
        }
        if !subtitleTapRoutes.isEmpty {
            EngineLog.emit(
                "[HLSVideoEngine] subtitle pump tap armed for streams \(subtitleTapRoutes.keys.sorted())",
                category: .session
            )
        }
    }

    /// #364: re-seed the tap decoders after a session decode option changed under them (the teletext
    /// page). Same rebuild `attachNativeSubtitleStores` performs, minus the store swap, so the routes
    /// keep their cue stores and only the decoders are new. Cues already harvested keep the page they
    /// were decoded with: they are in the rendition the host is serving and are not ours to rewrite.
    func refreshSubtitleTapDecoders() {
        restartLock.lock()
        let hasRoutes = !nativeSubtitleSourceStreamIndicesForSession.isEmpty
        let prod = producer
        restartLock.unlock()
        guard hasRoutes else { return }
        rebuildSubtitleTapRoutes()
        armSubtitleTap(on: prod)
    }

    /// Wire the tap onto a producer (initial + every restart).
    private func armSubtitleTap(on prod: HLSSegmentProducer?) {
        guard let prod else { return }
        subtitleTapLock.lock()
        let indices = Set(subtitleTapRoutes.keys)
        subtitleTapLock.unlock()
        prod.subtitleTapStreamIndices = indices
        if indices.isEmpty {
            prod.subtitleTapObserver = nil
        } else {
            prod.subtitleTapObserver = { [weak self] idx, pkt, tb in
                self?.handleSubtitleTapPacket(streamIndex: idx, packet: pkt, timeBase: tb)
            }
        }
        // #112 rework: harvest every embedded subtitle stream's packets into the session
        // store. Runs on the pump thread; the store is lock-guarded. Split-PES PGS streams
        // (MPEG-TS) go through the store's display-set reassembly.
        let assemblyIndices = demuxer?.splitDisplaySetSubtitleStreamIndices() ?? []
        prod.subtitlePacketSink = { [subtitlePacketStore] idx, pkt, tb in
            subtitlePacketStore.harvest(streamIndex: idx, packet: pkt, timeBase: tb,
                                        assembleSplitDisplaySets: assemblyIndices.contains(idx))
        }
    }

    /// Pump-thread callback: decode the tapped packet into its ordinal's cue store. Text subtitle decode
    /// is a parse (microseconds), so it runs inline; the lock serializes an abandoned producer's tail
    /// against the replacement producer.
    private func handleSubtitleTapPacket(streamIndex: Int32, packet: UnsafeMutablePointer<AVPacket>,
                                         timeBase: AVRational) {
        subtitleTapLock.lock()
        defer { subtitleTapLock.unlock() }
        guard let route = subtitleTapRoutes[streamIndex] else { return }
        if let event = route.decoder.decode(packet: packet, streamTimeBase: timeBase),
           !event.cues.isEmpty {
            route.store.appendCues(event.cues)
        }
    }

    /// Per-frame fallback durations in source time_base for backfilling `pkt->duration`
    /// when the matroska demuxer drops per-block durations. Computed once in `start()`.
    private var videoFallbackDurationPts: Int64 = 40
    private var audioFallbackDurationPts: Int64 = 0

    /// First video keyframe PTS in source video TB. Non-zero on MKV remuxes where the IDR lives
    /// past PTS=0. Producer subtracts this from every packet so seg-0's tfdt aligns with the
    /// playlist's cumulative-EXTINF origin of 0 (AVPlayer stalls at `waitingToPlay` otherwise).
    private var firstKeyframePts: Int64 = 0

    /// `firstKeyframePts` in seconds; diagnostic. The authoritative clock translation is
    /// `playlistShiftSeconds` (updated dynamically per gate open).
    public private(set) var firstKeyframeSeconds: Double = 0

    /// AE#270: source PTS the container's timeline starts at, clamped at 0. The published playhead folds
    /// it out so it stays on the same 0-based axis as `duration`.
    public private(set) var sourceStartSeconds: Double = 0
    /// Written during start(), consumed after that operation has joined. Does not poll the
    /// mutable demuxer from the main actor while playback is reading or tearing down.
    private(set) var openedSourceIsSeekable = false

    /// What the display criteria need to know about the picture (AE#1460).
    struct ReopenedVideo: Sendable, Equatable {
        let format: VideoFormat
        let frameRate: Double?
        let baseTransfer: AVColorTransferCharacteristic
        let dvProfile: Int?
        let dvBLCompatID: Int?
        let dvBaseLayerPresentable: Bool

        init(stream: UnsafeMutablePointer<AVStream>) {
            let codecpar = stream.pointee.codecpar.pointee
            let dvConfig = AetherEngine.dvConfig(stream: stream)
            format = AetherEngine.detectVideoFormat(stream: stream)
            frameRate = AetherEngine.detectFrameRate(stream: stream)
            baseTransfer = codecpar.color_trc
            dvProfile = dvConfig?.profile
            dvBLCompatID = dvConfig?.blCompatID
            dvBaseLayerPresentable = VideoRoutingPolicy.dolbyVisionBaseLayerIsPresentable(
                codecID: codecpar.codec_id, dvProfile: dvConfig?.profile, dvBlCompatID: dvConfig?.blCompatID,
                colorTransfer: codecpar.color_trc, colorMatrix: codecpar.color_space)
        }
    }

    /// Set by `prepare()` when the session opened the source itself because the load's probe had failed.
    private(set) var reopenedVideo: ReopenedVideo?

    /// Result of the stream-copy / FLAC-bridge / video-only cascade. Possible values:
    /// `"Stream-copy (EAC3+JOC Atmos)"`, `"Stream-copy (<CODEC>)"`, `"<CODEC> → FLAC bridge"`.
    /// nil when no audio pipeline is live.
    public internal(set) var audioPipelineDescription: String?
    /// The E-AC-3 JOC stream-copy session's object check (see `EAC3JOCObjectsProbe`); nil on every
    /// other audio route. Set by the audio cascade, handed to every producer and to the provider.
    var jocObjectsProbe: EAC3JOCObjectsProbe?

    /// `audioPipelineDescription` as AVPlayer actually decodes it: a JOC track whose init went out
    /// without the JOC extension plays its core, not Atmos.
    var servedAudioPipelineDescription: String? {
        if jocObjectsProbe?.servesCoreOnly == true { return Self.jocCoreOnlyPipelineDescription }
        return audioPipelineDescription
    }
    static let jocCoreOnlyPipelineDescription = "Stream-copy (EAC3 5.1 core; Atmos objects decode silent)"
    /// The label changed after load: the JOC probe sent the init without its extension, which happens
    /// when AVPlayer first asks for it, after `activeAudioDecoder` was published.
    var onAudioPipelineDescriptionChanged: (@Sendable (String) -> Void)?

    /// AE#462: the same cascade result as a typed fact, so a host can act on it. The label above is
    /// for a human and cannot separate the two ways of ending up with no pipeline: a source that has
    /// no audio track and a source whose audio could not be delivered both leave it nil, and only the
    /// second is a reason for a fallback ladder to demote. Set at each of the cascade's three exits.
    public internal(set) var audioDelivery: AudioDelivery = .none

    /// AE#923: whether the audio pipeline this session built carries `audioShaping`. Set at the
    /// cascade's exits: true only for a bridge opened with active shaping.
    public internal(set) var audioShapingApplied = false

    /// AE#520: the stream-copied audio bitstream carries JOC, so this session's `ec-3` track is
    /// Atmos and reaches the receiver as a 2-channel MAT carrier. A host that reads a channel count
    /// off the HDMI route has to know that, or it reads the carrier as a downmix.
    public internal(set) var audioIsAtmosStreamCopy = false

    /// The audio is TrueHD Atmos or DTS:X rendered into a speaker bed (`objectAudioRendering`), as APAC or
    /// PCM, which on tvOS some sinks only show as Atmos with `AtmosOutputActivator` beside the player.
    var audioIsRenderedBed = false

    /// The audio is a linear PCM source wider than 7.1 delivered at its full width (`WidePCMLayout`): a
    /// bed with heights like a rendered one, so on tvOS it takes `AtmosOutputActivator` the same way.
    var audioIsWidePCM = false

    /// The DTS:X decoder confirmed the playing track as DTS:X (#744), whatever FFmpeg's profile label said. The
    /// engine folds it into the published track's `isDTSX`.
    var audioIsConfirmedDTSX = false

    /// Producer's `videoShiftPts` in seconds, updated on every gate open. AVPlayer clock =
    /// `source_pts - playlistShiftSeconds`. Lock-guarded: written on pump thread, read on others.
    public var playlistShiftSeconds: Double {
        shiftLock.lock(); defer { shiftLock.unlock() }; return _playlistShiftSeconds
    }
    private func setPlaylistShiftSeconds(_ value: Double) {
        shiftLock.lock(); _playlistShiftSeconds = value; shiftLock.unlock()
    }

    /// AE#418 round 2 + PR #533: what each epoch left at the index it opened on, both what its first
    /// segment adds to the axis and what all of its bytes carry. See `EpochAxisTable`.
    private let anchorShiftLock = NSLock()
    private(set) var epochAxisByIndex = EpochAxisTable()   // internal read for the superseded-producer tests
    /// PR #533 round 2: how far AVPlayer's OWN timeline is displaced from the playlist, which is the
    /// quantity every AE#418 rule is about.
    ///
    /// The published axis is this plus the normalization the bytes carry, and on a source whose
    /// timestamps start at zero those are one number, which is why eleven rounds could compose the
    /// whole axis and be right. Measured on the 600 s twin: a second placement worth 596.833 s
    /// composed onto a standing 599.625 s published **1196.458 s** and put the seam at item
    /// -531.625 s, i.e. it added the source origin a second time. Zero at load, because a fresh
    /// item's timeline is undisplaced on any source.
    private var placementOffsetSeconds: Double = 0
    /// AE#418 round 8: how far below the axis it composed on the last measured placement actually
    /// landed, in seconds. Zero until a placement has been read back, which is also what makes an
    /// item's FIRST placement compose onto the axis itself.
    ///
    /// Rounds 5 to 7 carried this as a multiple of the epoch's presentation lead, on the premise that
    /// the distance is a geometry of the source. It is not: `tc-cues-lie.mkv` has no frame reordering
    /// at all, so every gate opens with a lead of exactly zero, and its third placement still sits a
    /// frame below its axis (2 runs of 2). No coefficient can express that, and on `tc-bf1-cues-lie`
    /// one source places twice and reads 0.000 then 0.083. So the distance is measured in the units
    /// it corrects, and every reading teaches it, including the ones that confirm.
    private var lastPlacementDisplacement: Double = 0
    /// AE#418 round 7: what the local server did with the request each placement was counted from,
    /// stamped with the serial of the answer. `true` once its bytes went out, `false` when the
    /// response failed. A placement is a request that was ANSWERED, and until it is answered there is
    /// nothing to conclude from an empty buffer. The serial is what keeps an OLD answer for the same
    /// index (a segment served once, seeked back to, and requested again) from answering for a
    /// request still in flight.
    private var segmentDeliveryByIndex: [Int: (
        serial: Int, delivered: Bool, heldStartOffset: Double?, openingVideoSeconds: Double?)] = [:]
    private var segmentDeliverySerial = 0
    /// AE#418 round 3: the placement this session last published an axis for, so the prediction can be
    /// checked against where AVPlayer actually put those bytes.
    private var lastPublishedPlacement: PublishedPlacement?
    /// AE#481: the first segment the local server answered after the most recent seek, which is the one
    /// whose content opens the run that landing sits in. Identifying it is what makes the landing
    /// reading a question about ONE segment: asked of the whole plan, "does this run open on a playlist
    /// position" is a coincidence 31 boundaries wide.
    private var firstDeliveredIndexSinceSeek: Int?
    /// The landing that made AVPlayer open a new timeline (AE#534). A later seek inside that timeline keeps
    /// it, because the reading may not have come round yet. A placement or a published reading ends it.
    private var rebuiltLandingSeconds: Double?
    /// The last index a fetch declared. A cold fetch reaches the provider BEFORE the producer has
    /// opened its gate, so the placement can precede the offset it is worth; this is what lets the
    /// gate publish for a placement that already happened.
    private var lastPlacedIndex: Int = .min
    /// AE#412: the index the most recent gate open belongs to and what it opened with. Separate from
    /// `epochAxisByIndex` because a re-cut BLOCKS on it: a waiter needs something to be signalled on,
    /// which a dictionary is not. Signalled through `gateOpenCondition`.
    private var lastGateOpen: (index: Int, axis: EpochAxis)?
    private let gateOpenCondition = NSCondition()
    /// AE#412: indices whose epoch an AE#412 re-cut started. Such a segment goes into a timeline
    /// AVPlayer is already building, and it puts it at its own tfdt there (measured 3 of 3 with
    /// `play --picture-probe`: `axisErr` 0.000 at offsets of 1, 5 and 9 s), so its distance to its
    /// advertised start is not an axis offset and must not compose into one. Guarded by
    /// `anchorShiftLock`, alongside the table it keeps entries out of.
    private var recutMark: RecutMark?
    /// Epoch of `producer`, mirrored under `anchorShiftLock` (audit SEG-104).
    private var installedProducerEpoch: UInt64?
    private let shiftLock = NSLock()
    private var _playlistShiftSeconds: Double = 0

    private var sourceVideoTbSeconds: Double = 1.0 / 1000.0

    /// Source bitrate in bps for HLS BANDWIDTH/AVERAGE-BANDWIDTH. 0 when libavformat can't
    /// compute it; callers fall back to an over-declared estimate to avoid CoreMediaErrorDomain -12318.
    private var sourceBitrate: Int64 = 0
    /// AE#783: the highest per-segment source bitrate the keyframe index measures, nil when it cannot.
    private var sourcePeakBitrate: Int64?

    /// Fires on each gate open (initial + restart) so AetherEngine keeps its shift in step
    /// for subtitle cue lookup.
    /// `(shiftSeconds, seamItemSeconds)`: the new shift, and the item-axis position from which it applies
    /// (this producer's planned first tfdt). Content below that position was muxed under the previous shift
    /// and can still be in AVPlayer's buffer, so the host records a seam rather than replacing the scalar (#260).
    var onPlaylistShiftChanged: (@Sendable (Double, Double) -> Void)?

    /// #240: link arbitration shared with the engine's subtitle side readers. Set by `AetherEngine`
    /// before `start()`; nil when the session is driven without one (`aetherctl`, tests), which
    /// leaves the readers ungated exactly as before.
    var sideReaderLinkGate: SideReaderLinkGate?

    /// Fires when AVKit scrub drives a producer restart (AetherEngine#38). `(true, playlistTime)`
    /// at restart-run start; `(false, nil)` when settled. `playlistTime` folds with
    /// `playlistShiftSeconds` onto the source-PTS `seekTarget`, and is a LOWER BOUND on where the
    /// picture will land (the restart aims at the segment containing the requested time).
    ///
    /// The falling edge is "the producer is now producing at the new index", NOT "AVPlayer rendered it".
    /// The engine no longer treats it as a landing; see `AetherEngine.setNativeScrubSeek`.
    var onSeekStateChanged: (@Sendable (Bool, Double?) -> Void)?

    /// Source stall/reconnect transitions from the main demuxer's `AVIOReader` (#85). Forwarded to
    /// `demuxer` at every install site (start + live/restart reopen); the side-audio demuxer stays unwired.
    var onNetworkPhaseChanged: (@Sendable (ReaderNetworkPhase) -> Void)?

    /// AVPlayer's rendered (playlist-axis) position, readable off the main actor. Wired by AetherEngine
    /// to a thread-safe mirror of the host clock. Used to re-anchor the producer on AVPlayer's REAL
    /// position when a VOD backpressure wedge breaks (#65).
    var currentPlaybackPositionProvider: (@Sendable () -> Double?)?

    /// Whether AVPlayer wants to play (`timeControlStatus != .paused`), readable off the main actor. Wired
    /// by AetherEngine to a thread-safe mirror and threaded onto every producer so the VOD backpressure
    /// wedge detector suspends while the consumer is paused (a paused player issues no forward fetch, so its
    /// frozen fetch target is not a wedge, issue #65 pause false-positive).
    var playIntentProvider: (@Sendable () -> Bool)?

    /// AE#520 round 2: how long the consumer can keep playing out of what it already holds, readable
    /// off the main actor. Wired by AetherEngine to a thread-safe mirror the telemetry sampler writes,
    /// and handed to the segment provider, whose outage close spends a depth: the segments it has not
    /// fetched yet are only half of one. nil on the software path and between item swaps.
    var consumerBufferedSecondsProvider: (@Sendable () -> Double?)?

    /// Whether AVPlayer has ever presented a frame this item (its `timeControlStatus` reached `.playing`
    /// at least once), readable off the main actor. Wired by AetherEngine to a thread-safe mirror and
    /// threaded onto every producer so the VOD backpressure wedge detector stays suspended through cold
    /// pre-roll (#35/#93 startup: a flat clock before the first frame is not a wedge).
    var hasStartedRenderingProvider: (@Sendable () -> Bool)?

    /// The requested-but-unlanded user seek target (AVPlayer/item clock axis), readable off the main
    /// actor; nil = none pending. Wired by AetherEngine to a thread-safe mirror of its recovery seek
    /// intent (#93 retest). A wedge re-anchor must aim the producer here, not at the frozen clock:
    /// after a hard zero-tolerance seek AVPlayer only requests media at the TARGET, so re-producing
    /// the frozen position serves segments nobody will ever fetch (and its window refill can evict
    /// the target's segments from retention).
    var recoverySeekTargetProvider: (@Sendable () -> Double?)?

    /// The Profile 8.1 description of an HDR10+ source this session converts to Dolby Vision: a copy of its
    /// parameters with a Dolby Vision configuration record (profile 8, compatibility 1, the level its size
    /// and rate call for, RPU and base layer present), and the static half of every RPU (Level 6 from its
    /// mastering display and MaxCLL / MaxFALL, Level 9 from its mastering primaries). nil when the session
    /// does not convert: the option off, a display without Dolby Vision, or a source that is not HEVC PQ or
    /// already carries a Dolby Vision record.
    func hdr10PlusDolbyVisionParameters(
        _ source: UnsafeMutablePointer<AVCodecParameters>, stream: UnsafeMutablePointer<AVStream>, demuxer: Demuxer
    ) -> (parameters: OwnedCodecParameters, conversion: HDR10PlusDolbyVisionMapping.Conversion)? {
        guard convertsHDR10PlusToDolbyVision, dvModeAvailable,
              source.pointee.codec_id == AV_CODEC_ID_HEVC,
              source.pointee.color_trc == AVCOL_TRC_SMPTE2084,
              av_packet_side_data_get(source.pointee.coded_side_data, source.pointee.nb_coded_side_data,
                                      AV_PKT_DATA_DOVI_CONF) == nil,
              let copy = OwnedCodecParameters(copying: source) else { return nil }
        let level = HDR10PlusDolbyVisionMapping.dolbyVisionLevel(
            width: Int(source.pointee.width), height: Int(source.pointee.height),
            framesPerSecond: AetherEngine.detectFrameRate(stream: stream))
        let size = MemoryLayout<AVDOVIDecoderConfigurationRecord>.size
        guard let item = av_packet_side_data_new(
            &copy.ptr.pointee.coded_side_data, &copy.ptr.pointee.nb_coded_side_data,
            AV_PKT_DATA_DOVI_CONF, size, 0) else { return nil }
        memset(item.pointee.data, 0, size)
        item.pointee.data.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { record in
            record.pointee.dv_version_major = 1
            record.pointee.dv_version_minor = 0
            record.pointee.dv_profile = 8
            record.pointee.dv_level = UInt8(level)
            record.pointee.rpu_present_flag = 1
            record.pointee.el_present_flag = 0
            record.pointee.bl_present_flag = 1
            record.pointee.dv_bl_signal_compatibility_id = 1
        }

        let conversion = HDR10PlusDolbyVisionPolicy.staticMetadata(
            demuxer: demuxer, videoStreamIndex: stream.pointee.index, codecpar: source)
        let level6 = conversion.level6
        EngineLog.emit(
            "[HLSVideoEngine] HDR10+ -> Dolby Vision Profile 8.1 level \(level): RPU per picture from its HDR10+ "
            + "(dovi_tool's mapping, libdovi's generator); L6 mastering \(level6.maxMasteringLuminance) nits, "
            + "MaxCLL \(level6.maxCLL), MaxFALL \(level6.maxFALL); L9 primaries "
            + (conversion.primaryIndex.map { "index \($0)" } ?? "generator default"),
            category: .session)
        return (copy, conversion)
    }

    /// Deep copy of AVCodecParameters decoupled from the demuxer's lifetime. Raw pointers into
    /// AVStreams become use-after-free on live reopen (avformat_close_input frees them while the
    /// continuation producer still reads via saved configs). Freed after pump unwinds.
    final class OwnedCodecParameters: @unchecked Sendable {
        let ptr: UnsafeMutablePointer<AVCodecParameters>

        init?(copying src: UnsafePointer<AVCodecParameters>) {
            guard let copy = avcodec_parameters_alloc() else { return nil }
            guard avcodec_parameters_copy(copy, src) >= 0 else {
                var c: UnsafeMutablePointer<AVCodecParameters>? = copy
                avcodec_parameters_free(&c)
                return nil
            }
            self.ptr = copy
        }

        deinit {
            var p: UnsafeMutablePointer<AVCodecParameters>? = ptr
            avcodec_parameters_free(&p)
        }
    }

    private var ownedCodecParams: [OwnedCodecParameters] = []

    /// In-flight live reopen demuxer, registered before its blocking open so `stop()` can abort it
    /// (prevents orphan reconnect loops across channel zaps).
    var reopenDemuxer: Demuxer?
    /// The #79 / #169 restart's replacement demuxer, from before its open until the restart installs
    /// or drops it, so `stop()` can abort that open and the seek after it (audit SEG-3 follow-up).
    private var restartReopenDemuxer: Demuxer?
    /// Fires on live program-boundary rebase: `(newShiftSeconds, seamOutputSeconds)`. AetherEngine
    /// defers applying the shift until playback crosses `seamOutputSeconds` so the clock doesn't jump.
    var onPlaylistShiftRebased: (@Sendable (Double, Double) -> Void)?
    /// Fires when a longer finalized segment requires a new live playlist URL.
    var onLivePlaylistRenewal: (@Sendable () -> Void)?
    func renewedLivePlaylistURL(replacing url: URL) -> URL? {
        server?.renewedLivePlaylistURL(replacing: url)
    }
    /// Fires when no in-engine source reopen can continue the session.
    var onLiveSourceReset: (@Sendable () -> Void)?
    /// Shared by the sessions of one engine. Set by the engine before `start()`.
    var audioLossSpacing = LiveAudioLossSpacing()
    /// The live audio track moved to `stream` without a pick, or back to `chosen`. `tracks` are the source's audio
    /// tracks as they are now. Set by the engine before the start.
    var onLiveAudioStreamChanged: (@Sendable (_ stream: Int32, _ chosen: Int32, _ tracks: [TrackInfo]) -> Void)?
    private let liveAudioStandInLock = NSLock()
    private var liveAudioStandIn: Int32?
    private let chosenAudio = LiveChosenAudioState()
    var onLiveSourceReplayExhausted: (@Sendable () -> Void)?
    /// A fresh source may change format; the owner ends the old recording before that seam.
    var onLiveSourceReopening: (@Sendable () -> Void)?
    /// AE#627: the first join read video for the whole keyframe wait and found no point the native
    /// route can open a segment on. Reopening joins the same bitstream, so the engine decides between
    /// the software path and telling the host (`escalateLiveReopenExhaustion`) instead. Unset, the
    /// session falls back to the ordinary reopen budget.
    var onLiveJoinWithoutEntryPoint: (@Sendable () -> Void)?
    /// AE#641: the live audio bridge decoded not one frame of the selected stream (index, bridge
    /// summary). Nothing inside the session can recover it: a producer rebuild hands the same decoder
    /// the same bytes, and the served media keeps an audio track that will never be filled.
    var onLiveAudioDecodesNothing: (@Sendable (Int32, String) -> Void)?
    /// #126: fires when a VOD pump dies on a read error having produced nothing (zero packets
    /// written, empty cache). The playlist exists but no segment will ever land, so AVPlayer
    /// would sit in waitingToPlay forever; the engine surfaces a fatal error instead.
    ///
    /// Never call this directly; go through `surfaceVODSourceFailure` so the sequential startup
    /// gate is released with it (#370 follow-up).
    /// #377: the third parameter classifies the failure. A source that is being metered is not a
    /// source that is gone, and the reader's `-1` cannot say which, so the kind is decided here
    /// and published rather than inferred from the code downstream.
    var onVODSourceFailed: (@Sendable (Int32, String, PlaybackErrorKind) -> Void)?
    var onVODVideoConfigurationChanged: (@Sendable (UInt64, String) -> Void)?
    private var vodVideoConfigurationMismatch: (epoch: UInt64, summary: String)?

    /// Retained because the first pump can finish before loadNative installs this session.
    var pendingVODVideoConfigurationMismatch: (epoch: UInt64, summary: String)? {
        restartLock.lock(); defer { restartLock.unlock() }
        guard let event = vodVideoConfigurationMismatch, producer?.epoch == event.epoch else { return nil }
        return event
    }

    func recordVODVideoConfigurationMismatch(_ prod: HLSSegmentProducer, summary: String) {
        restartLock.lock()
        guard !isLiveSession, producer === prod else { restartLock.unlock(); return }
        vodVideoConfigurationMismatch = (prod.epoch, summary)
        restartLock.unlock()
        onVODVideoConfigurationChanged?(prod.epoch, summary)
    }

    /// The one way a VOD session surfaces a terminal source failure (#370 follow-up).
    ///
    /// #370 released a held startup-playlist GET at the two surfaces its own trace ran through, but
    /// a sequential origin reaches three more: `.muxerFailed` revives into `requestRestart`, which a
    /// sequential origin refuses, and the AE#366 moov-prime exhaustion and AE#169 read-error
    /// exhaustion end on their own surfaces. Each of those can fire before the first duration is
    /// published (an E-AC-3 archive whose first segment carries no audio packet is the field shape),
    /// and the server thread then sat out the remaining ~30 s of a session that had already failed.
    /// Pairing the release with the surface makes that structural instead of a call site to remember.
    func surfaceVODSourceFailure(_ code: Int32, _ reason: String,
                                 kind: PlaybackErrorKind = .vodSourceFailed) {
        // AE#641: a silent bridge is reported the moment it is structural and again by the muxer arms
        // that follow it on the E-AC-3 route; the session learns it once.
        if kind == .audioBridgeProducedNoOutput {
            silentBridgeSurfaceLock.lock()
            let first = !silentBridgeFailureSurfaced
            silentBridgeFailureSurfaced = true
            silentBridgeSurfaceLock.unlock()
            guard first else { return }
        }
        provider?.abortSequentialStartupWait()
        restartLock.lock()
        if vodSourceFailure == nil { vodSourceFailure = VODSourceFailure(code: code, reason: reason, kind: kind) }
        restartLock.unlock()
        onVODSourceFailed?(code, reason, kind)
    }

    /// A terminal source failure, as `surfaceVODSourceFailure` reported it.
    struct VODSourceFailure: Error, LocalizedError {
        let code: Int32
        let reason: String
        let kind: PlaybackErrorKind
        var errorDescription: String? { "\(reason) (code \(code))" }
        /// What the host sees, whether the failure arrives through `onVODSourceFailed` or a thrown load.
        var errorInfo: PlaybackErrorInfo {
            PlaybackErrorInfo(kind: kind, message: "\(reason) (code \(code))", underlyingCode: Int(code))
        }
    }
    private var vodSourceFailure: VODSourceFailure?

    /// The first terminal failure this session surfaced. Retained because the first pumps can die
    /// during `start()`, before loadNative installs this session, and `onVODSourceFailed` then has
    /// nobody to tell: the load mounted a session that never wrote a segment and sat at 0:00.
    var pendingVODSourceFailure: VODSourceFailure? {
        restartLock.lock(); defer { restartLock.unlock() }
        return vodSourceFailure
    }
    private let silentBridgeSurfaceLock = NSLock()
    private var silentBridgeFailureSurfaced = false
    /// Session-long FLAC bridge for codecs illegal in fMP4. Engine-owned (not producer-owned) so
    /// its configuration survives producer restarts; `startSegment()` reopens the encoder and rebases
    /// PTS on each restart (AE#1265).
    var audioBridge: (any AudioTranscodingBridge)?
    var segmentPlan: [Segment] = []

    /// AE#408: true only while `segmentPlan` is the keyframe-aligned plan, whose boundaries are
    /// container index entries and therefore CLAIM to be random-access points. The producer re-aims
    /// below a boundary that breaks that claim, never for the uniform grid, which made none. A plan
    /// built on a playlist has a rule of its own, `planBoundariesFollowPlaylist`.
    var planBoundariesClaimRandomAccess = false
    /// The plan follows the segment lengths of a playlist the engine reads itself.
    var planBoundariesFollowPlaylist = false

    /// AE#561: the axis `segmentPlan`'s boundaries are stamped on, handed to every producer this
    /// session builds so its cutter gate compares a packet on the plan's own axis. Set together with
    /// `planBoundariesClaimRandomAccess`, because it is the same plan that makes it meaningful: only
    /// the keyframe-aligned plan's boundaries ARE index entries. `.decode` for every other plan,
    /// which is what the cutter compared before the axis existed.
    var planBoundaryAxis: PlanBoundaryAxis = .decode

    /// How far before its boundary the keyframe each `segmentPlan` entry names may arrive
    /// (`VODSegmentCutter.reachTicks`). Empty unless a #409 repair moves keyframes off the index.
    /// Set with the final plan by `finalizedPlan`, never off the plan before it is collapsed.
    var planKeyframeReachTicks: [Int64] = []
    /// `Demuxer.indexedKeyframeAdvanceTicks` of a keyframe-aligned plan, held until the plan is final.
    var planKeyframeAdvanceTicks: Int64 = 0

    /// Guards subsystem refs + `sessionEpoch`. Never held across waits or network I/O so
    /// `stop()` on the main thread is never blocked behind a restart's 5 s waitForFinish.
    let restartLock = NSLock()

    /// AE#464: the host's audio presentation offset, in seconds, that `makeProducer` hands to every
    /// muxer it builds. A muxer's offset is fixed for its life, so setting this alone changes nothing
    /// that has already been cut; `AetherEngine.setAudioDelay` writes it as part of a reload, which is
    /// what actually replaces the segments and the item holding them.
    public var audioDelaySeconds: Double = 0

    /// AE#923: the host's audio shaping, read by the audio cascade. Active shaping takes the session
    /// off stream copy and object rendering and onto the PCM bridge. Like the delay above it is fixed
    /// for a producer's life, so a change arrives as a reload. Set before `start()`.
    public var audioShaping = AudioShaping()

    /// `LoadOptions.progressiveSegmentDelivery`, handed to the provider and to every producer this
    /// session builds. Set before `start()`.
    var servesSegmentsProgressively = true

    /// AE#1095: the host's load options when it asked for `retainsSessionCacheAfterStop`, already
    /// stripped of what only labels a load. nil leaves parking out of this session entirely. Set
    /// before `start()`.
    var parkingOptions: LoadOptions?
    /// AE#1095: whether the next `stop(reason:)` parks the segments instead of deleting them. Set by
    /// the host-facing stop only, so an internal reload, a reroute or a failed session never parks.
    var parksSegmentsAtStop = false
    /// A parked session this one matched on its key, until the segment plan decides.
    var parkedCandidate: ParkedSegmentSession?
    /// AE#1095: this session's file when its cue prewarm left no usable index (or was skipped on a
    /// parked session's word) and the plan fell back to the uniform stride. Travels with a park.
    private(set) var unindexedSource: ParkedSegmentSession.UnindexedSource?
    /// AE#1095: this session's first segments came from a parked session, so its first producer
    /// may position the demuxer on its own thread instead of inside `prepare()`.
    private var adoptedParkedSegments = false
    /// AE#1319: how far the keyframe of the adopted start segment presents past its advertised start. AVPlayer
    /// puts the keyframe at that start on a timeline that opens there, which is what the item's first
    /// placement does, so that placement alone is worth it. Not in `epochAxisByIndex`: played into from the
    /// segment before, in this session or in one that adopts it again, the same segment adds nothing.
    /// Under `anchorShiftLock`.
    private var adoptedStartLead: (index: Int, seconds: Double)?
    /// The slot this session parks into and adopts from. Tests give each session a store of its
    /// own, so a parallel suite's session start cannot discard what they parked.
    var parkingStore: ParkedSegmentSessionStore = .shared

    /// AE#1095: what this session derived on top of the host's options that changes the bytes it
    /// cuts. Two sessions agreeing on this, on the options and on the segment plan produce the same
    /// segments; anything missing here can only cost a reuse, because a listed field that differs
    /// discards the parked session.
    struct ParkingOutputConfiguration: Equatable, Sendable {
        let dvModeAvailable: Bool
        let displaySupportsHDR: Bool
        let keepDvh1TagWithoutDV: Bool
        let forceDolbyVisionOnNonDVDisplay: Bool
        let forcedDolbyVisionYieldsToHDR10Plus: Bool
        let dolbyVisionHandling: DolbyVisionHandling
        let convertsHDR10PlusToDolbyVision: Bool
        let dolbyVisionRPUProfile: Int?
        let measuredFrameRate: [Int32]?
        let matchContentEnabled: Bool
        let panelIsInHDRMode: Bool
        let panelPresentsHDR: Bool
        let audioSourceStreamIndexOverride: Int32?
        let audioBridgeMode: AudioBridgeMode
        let objectAudioRendering: ObjectAudioRendering
        let rendersDTSXObjectAudio: Bool
        let foldsDolbyVisionFEL: Bool
        let stereoPresentation: StereoPresentation
        let stereoOnAnySystem: Bool
        let audioDelaySeconds: Double
        let audioShaping: AudioShaping
        let servesSegmentsProgressively: Bool
    }

    /// nil when this session cannot park or adopt at all: the option is off, or the source is live,
    /// custom IO, a sequential origin or carries a companion audio rendition.
    var parkingKey: ParkedSegmentSession.Key? {
        guard let options = parkingOptions, !isLiveSession, sourceReopenableByURL, !sequentialOrigin,
              companionAudioReader == nil else { return nil }
        return ParkedSegmentSession.Key(
            url: sourceURL,
            options: options,
            output: ParkingOutputConfiguration(
                dvModeAvailable: dvModeAvailable,
                displaySupportsHDR: displaySupportsHDR,
                keepDvh1TagWithoutDV: keepDvh1TagWithoutDV,
                forceDolbyVisionOnNonDVDisplay: forceDolbyVisionOnNonDVDisplay,
                forcedDolbyVisionYieldsToHDR10Plus: forcedDolbyVisionYieldsToHDR10Plus,
                dolbyVisionHandling: dolbyVisionHandling,
                convertsHDR10PlusToDolbyVision: convertsHDR10PlusToDolbyVision,
                dolbyVisionRPUProfile: dolbyVisionRPUProfile,
                measuredFrameRate: measuredFrameRate.map { [$0.num, $0.den] },
                matchContentEnabled: matchContentEnabled,
                panelIsInHDRMode: panelIsInHDRMode,
                panelPresentsHDR: panelPresentsHDRFlag.withLock { $0 },
                audioSourceStreamIndexOverride: audioSourceStreamIndexOverride,
                audioBridgeMode: audioBridgeMode,
                objectAudioRendering: objectAudioRendering,
                rendersDTSXObjectAudio: rendersDTSXObjectAudio,
                foldsDolbyVisionFEL: foldsDolbyVisionFEL,
                stereoPresentation: stereoPresentation,
                stereoOnAnySystem: stereoOnAnySystem,
                audioDelaySeconds: audioDelaySeconds,
                audioShaping: audioShaping,
                servesSegmentsProgressively: servesSegmentsProgressively))
    }

    /// Serializes restart requests among themselves. Held across waits (unlike `restartLock`);
    /// only other restarts contend on it.
    private let restartGate = NSLock()

    /// Coalesces burst seek restart requests (#35). Mutated only under `restartLock`.
    private var restartCoalescer = RestartCoalescer()

    /// #65 wedge re-anchor storm guard (under `restartLock`). If AVPlayer never resumes requesting even
    /// after we re-anchor the producer on its real position, the producer re-wedges at the same spot;
    /// cap consecutive re-anchors to the same position so we stop spinning restarts (the clock is already
    /// reconciled by the engine-seek deadline path, so the engine no longer lies even if we give up here).
    var consecutiveWedgeReanchors = 0
    var lastWedgeReanchorPosition = -Double.greatestFiniteMagnitude
    static let maxConsecutiveWedgeReanchors = 5
    /// How many pumps must have folded the index the consumer waits on before the wedge handler
    /// treats the gap as unrecoverable rather than re-anchoring into it again (#358). One fold can
    /// still be filled by a rebase; two is the recovery reproducing its own trigger.
    static let foldsProvingUnrecoverableGap = 2

    /// #99: bounded revive for a VOD pump that died with muxerFailed (under `restartLock`).
    /// performRestart rebuilds muxer AND re-arms the audio bridge, so transient causes heal;
    /// a persistent cause exhausts the cap instead of restart-storming.
    var muxerFailureReviveGate = ReviveBudget(maxAttempts: 2)

    /// AE#169 round 2: bounded revive for a VOD pump that died on a MID-SESSION read error (under
    /// `restartLock`). #126 only surfaced the nothing-ever-produced case as fatal and assumed the
    /// scrub/wedge arms covered the rest; a tail request within the forward-wait window of the dead
    /// producer's front reached neither (rrgomes: seg719 miss x11 into -12889), so the exit gets
    /// its own event-driven arm. Same gate shape as #99.
    ///
    /// AE#1085: the progress reset alone let a source that is cut every few seconds, and delivers a
    /// segment in between, be reopened for the length of a film without the host ever deciding.
    /// The ceiling allows five revives in any ten minutes: a film over a flaky link that heals each
    /// outage stays far below it, and a session cut more often than every two minutes is handed to
    /// the host, which may know the origin allows one connection and has its own reconnect policy.
    var readErrorReviveGate = ReviveBudget(maxAttempts: 2, reset: .onProgress,
                                           ceiling: readErrorReviveCeiling)
    static let readErrorReviveCeiling = ReviveBudget.Ceiling(maxRevives: 5, windowSeconds: 600)
    /// AE#1496 (under `restartLock`): revives while the source delivers nothing at all.
    var barrenReviveGate = BarrenReviveBudget()
    /// #377: a separate, larger budget for read errors caused by an origin REFUSING us rather than
    /// failing. Separate because the two must not spend each other: two attempts is right for a
    /// source that may be gone, and wrong for one that is merely refusing for a while, where each
    /// attempt is spaced by a growing backoff and is expected to succeed eventually.
    ///
    /// Round 6 made it a wall clock per refusal window rather than an attempt count per session.
    /// See `RefusingSourceReviveBudget` for why: the old figure was the emergent product of two
    /// constants that did not know about each other, and it was never reset.
    var rateLimitReviveGate = RefusingSourceReviveBudget()
    /// AE#792 part 2: revives spent on a credential refusal the host has since renewed. Each one
    /// answers a renewal, so the bound only stops a host whose fresh credentials keep being refused.
    var credentialReviveGate = ReviveBudget(maxAttempts: 3, reset: .onProgress)

    /// AE#169 round 2 (under `restartLock`): the demuxer's last read threw, so the next
    /// performRestart replaces it via the #79 fresh-demuxer path instead of seeking a connection
    /// that just failed (a sticky pb error would burn the revive gate without one fresh attempt).
    var mainDemuxerSuspectDead = false

    /// AE#222 (under `restartLock`): one real audio frame from this source, kept for the whole session so
    /// every muxer built from here on writes moov (with the packet-derived dec3/dac3/dmlp built from THIS
    /// frame) at init. Set only after a pump proved the source cuts its first segment before any audio packet
    /// arrives, which no probe can predict: movenc rejects an immediate moov for E-AC-3 regardless of
    /// extradata, so a pre-flight cannot tell a video-first interleave apart from a healthy source.
    var sessionAudioMoovPrimeFrame: [UInt8]?
    /// AE#366: a producer searched the whole source for a frame that can build the audio sample
    /// entry and found none. Structural (never set from a read failure), so the session stops paying
    /// for the search on every later revive attempt.
    var sessionAudioMoovPrimeUnobtainable = false

    /// AE#222 (under `restartLock`): bounded rebuild for a pump that deferred its first cut. One attempt is
    /// enough by construction (the prime is captured before the restart and reused for the session's whole
    /// life); the gate exists so a source that somehow defers again cannot restart-storm.
    var audioSampleEntryPrimeGate = ReviveBudget(maxAttempts: 1)

    /// AE#169 round 3 (under `restartLock`): bounded re-anchor for a VOD pump whose restart
    /// scan-forward gate starved to EOF (no runtime keyframe at/after the targeted plan boundary,
    /// the unproducible tail segment). Same gate shape as #99.
    var gateStarvationReviveGate = ReviveBudget(maxAttempts: 2)

    /// #93 residual: a stalled AVPlayer sometimes never resumes REQUESTING after a wedge re-anchor
    /// (device: plain playback, one -15628 errorLog, then zero segment GETs while parked in
    /// waitingToMinimizeStalls forever, item never fails). The served playlist alone cannot reach
    /// it, so after this grace window with no fetch and intact play intent the engine asks the
    /// host to re-engage the consumer (zero-tolerance nudge seek, the same effect a manual
    /// back-out had). Fired at most once per re-anchor attempt; the re-anchor cap bounds the storm.
    var onConsumerReengageNeeded: (@Sendable (Double) -> Void)?

    /// A damaged stretch of the source ahead of the playhead, in source seconds: where it starts, and
    /// where playback resumes: the first indexed keyframe from where the picture is back, else the next plan
    /// segment's start. The host seeks there when its playhead reaches the stretch
    /// (`AetherEngine.damagedStretches`).
    var onDamagedStretch: (@Sendable (_ fromSourceSeconds: Double, _ resumeSourceSeconds: Double) -> Void)?

    /// The source index's keyframes in video ticks, set with the plan before the first producer. Empty for
    /// a plan not cut on an index.
    private var indexedKeyframePts: [Int64] = []

    /// Asks the host to seek to this source time at once, past a folded index AVPlayer's loader
    /// reached (`VideoSegmentProvider.foldReanchorContinuesRun`). nil keeps the #358 re-anchor.
    var onSkipPastDamage: (@Sendable (_ sourceSeconds: Double) -> Void)?

    /// The first plan segment start at or after `sourceSeconds`, nil past the plan's end.
    static func resumeSourceSeconds(after sourceSeconds: Double, segmentStarts: [Double]) -> Double? {
        segmentStarts.first { $0 >= sourceSeconds }
    }

    /// Where playback resumes after a stretch both tracks lost: the first indexed keyframe from where the
    /// picture is back. The plan merges keyframes closer than its segment length, so the next plan start
    /// can lie a whole segment further on, past film that is there. Without an index, or past its last
    /// keyframe, the next plan start.
    static func resumeSourceSeconds(pictureBack: Double, holeEnd: Double, keyframes: [Double],
                                    segmentStarts: [Double]) -> Double? {
        let planned = resumeSourceSeconds(after: holeEnd, segmentStarts: segmentStarts)
        let keyframe = keyframes.filter { $0 >= pictureBack - keyframeMatchSeconds }.min()
        guard let keyframe else { return planned }
        return planned.map { min($0, keyframe) } ?? keyframe
    }

    /// Slack between a written sample's time and its index entry: container timestamps are often rounded
    /// to a millisecond. Shorter than a frame at 120 fps.
    static let keyframeMatchSeconds = 0.005

    /// Plan boundaries in source seconds.
    private func planBoundarySeconds() -> [Double] {
        restartLock.lock()
        defer { restartLock.unlock() }
        let tb = sourceVideoTbSeconds
        guard tb > 0 else { return [] }
        return segmentPlan.map { Double($0.startPts) * tb }
    }

    /// An audio hole the video lost too, reported by the installed producer on its item axis, which
    /// its shift folds onto source time.
    func noteDamagedStretch(fromItemSeconds from: Double, toItemSeconds to: Double,
                            pictureBackSourceSeconds pictureBack: Double) {
        let shift = playlistShiftSeconds
        let tb = sourceVideoTbSeconds
        guard let resume = Self.resumeSourceSeconds(
            pictureBack: pictureBack, holeEnd: to + shift,
            keyframes: tb > 0 ? indexedKeyframePts.map { Double($0) * tb } : [],
            segmentStarts: planBoundarySeconds()), resume > from + shift
        else { return }
        EngineLog.emit(
            "[HLSVideoEngine] damaged stretch at source " + String(format: "%.3f-%.3f", from + shift, to + shift)
            + "s, picture back at " + String(format: "%.3f", pictureBack)
            + "s; playback will skip to " + String(format: "%.3f", resume) + "s when it gets there",
            category: .session
        )
        onDamagedStretch?(from + shift, resume)
    }

    /// Where playback resumes past a folded index: the segment after the one the fold landed in. The
    /// cutter opened that one on the first keyframe behind the hole, somewhere inside its plan span, so
    /// it starts late and with no media at its advertised start; the next one starts on its own plan
    /// boundary, a random-access point the plan was built on. nil when the plan has nothing past it.
    static func skipTargetIndex(folded index: Int, segmentCount: Int, isFolded: (Int) -> Bool) -> Int? {
        var landed = index + 1
        while landed < segmentCount, isFolded(landed) { landed += 1 }
        let target = landed + 1
        return target < segmentCount ? target : nil
    }

    /// A folded index AVPlayer's loader reached by fetching on. The skip is taken at once: the loader
    /// waits on the folded request meanwhile, and a wait as long as its buffer runs into the retries and
    /// re-anchors this path exists to avoid. Without a host to seek (`aetherctl serve`) it re-anchors.
    func skipPastFold(at idx: Int) {
        let boundaries = planBoundarySeconds()
        let cache = self.cache
        guard let skip = onSkipPastDamage, idx < boundaries.count,
              let target = Self.skipTargetIndex(folded: idx, segmentCount: boundaries.count,
                                                isFolded: { (cache?.foldCount($0) ?? 0) > 0 }) else {
            EngineLog.emit("[HLSVideoEngine] #358 seg\(idx): no skip past the damage; re-anchoring there",
                           category: .session)
            requestRestart(at: idx)
            cache?.resetHighWaterForRestart()
            return
        }
        EngineLog.emit(
            "[HLSVideoEngine] #358 seg\(idx): skipping the damage to seg\(target) at "
            + String(format: "%.3f", boundaries[target]) + "s",
            category: .session
        )
        skip(boundaries[target])
    }
    static let consumerReengageGraceSeconds: TimeInterval = 6.0

    /// Locked snapshot/compare of the session epoch so detached watchdogs can verify the session
    /// they were armed for is still the live one (stop() bumps the epoch).
    func sessionEpochSnapshot() -> UInt64 {
        restartLock.lock()
        defer { restartLock.unlock() }
        return sessionEpoch
    }
    func isSessionEpochCurrent(_ epoch: UInt64) -> Bool {
        restartLock.lock()
        defer { restartLock.unlock() }
        return sessionEpoch == epoch
    }

    /// Bumped by `stop()` under `restartLock`. Restarts re-validate before installing the new
    /// producer; a mid-restart stop() wins and the restart unwinds.
    private var sessionEpoch: UInt64 = 0

    /// Fires once per session on first HDR10+ T.35 detection so AetherEngine can upgrade
    /// `videoFormat` from `.hdr10` to `.hdr10Plus`. Debounced across producer restarts.
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    /// AE#1158: the FEL curve fold's state from every producer this session builds, on the pump thread.
    var onDolbyVisionFoldState: (@Sendable (DolbyVisionFoldState) -> Void)?
    private var hasReportedHDR10Plus = false
    private let hdr10PlusLock = NSLock()

    /// Target segment duration (4 s). Apple spec recommends 6 s; 4 s cuts ~370 ms first-segment
    /// latency on a 24 fps 1440p LAN source and stays within the spec's 2-6 s range.
    static let targetSegmentDuration: Double = 4.0

    /// Live cut target under `LiveJoinProfile.fastZap` (AE#195): cut at every keyframe past 0.5 s, so
    /// segments quantize to the source GOP and the served TARGETDURATION (whose 3 x holdback gates the
    /// first live manifest, AE#189) is driven by `ceil(max EXTINF)` instead of the
    /// `ceil(1.5 x cut target)` floor (which collapses to 1 at this value).
    static let fastZapLiveCutTargetSeconds: Double = 0.5

    /// Resolve a host `LiveJoinProfile` to the live segment cut target.
    static func liveCutTargetSeconds(for profile: LiveJoinProfile) -> Double {
        switch profile {
        case .standard: return targetSegmentDuration
        case .fastZap: return fastZapLiveCutTargetSeconds
        }
    }

    /// Cue-prewarm seek deadline. MKV Cues resolve in under 1 s; a missing/out-of-bounds index
    /// degrades into a multi-GB linear scan. Beyond this, abort and build a uniform-stride plan.
    static let cuePrewarmTimeout: TimeInterval = 10.0

    /// Where the cue prewarm seeks past the first indexed keyframe (or past zero when none is
    /// indexed yet). Any seek makes the demuxer load the index; landing just past the first keyframe
    /// stays in the head the open already read without falling below entry 0 on delayed-start titles.
    static let cuePrewarmTargetSeconds: Double = 0.001

    /// Target timestamp for the cue prewarm seek. Adds `cuePrewarmTargetSeconds` to the earliest
    /// keyframe already indexed at open when non-negative, so a file whose video starts past 1 ms
    /// (for example 42 or 80 ms, or a broadcast cut with a nonzero start time) still hits entry 0
    /// on a backward index search instead of scanning clusters forward.
    static func cuePrewarmTarget(openKeyframes: [Int64], videoTimeBase: AVRational) -> Double {
        guard let firstPTS = openKeyframes.min(), videoTimeBase.num > 0, videoTimeBase.den > 0 else {
            return cuePrewarmTargetSeconds
        }
        let firstSeconds = Double(firstPTS) * Double(videoTimeBase.num) / Double(videoTimeBase.den)
        guard firstSeconds.isFinite, firstSeconds >= 0 else { return cuePrewarmTargetSeconds }
        return firstSeconds + cuePrewarmTargetSeconds
    }

    struct SessionCacheBudgetResolution: Sendable, Equatable {
        let requestedBytes: Int?
        let volumeSafetyLimitBytes: Int
        let baseEffectiveBytes: Int

        /// What the cache and the producer park enforce. 0 reads as "no byte bound" in
        /// `SegmentCache`, `PrefetchDiskBudget` and the window sizing, so an explicit request never
        /// hands them 0: the playback window stays resident, nothing past it does.
        var enforcedBytes: Int { requestedBytes == nil ? baseEffectiveBytes : max(1, baseEffectiveBytes) }
    }

    /// Resolve a caller-exact session budget without weakening the existing tmp-volume guard.
    /// nil keeps the historical automatic policy. Unknown capacity stays conservatively bounded
    /// at 2 GiB even for an explicit aggressive-prefetch request.
    static func resolveSessionCacheBudget(
        requestedBytes: Int?,
        volumeAvailableBytes: Int64?,
        capRelaxed: Bool = false
    ) -> SessionCacheBudgetResolution {
        let conservativeCap = 2 << 30
        let quarterOfFree = volumeAvailableBytes.map { available -> Int in
            let quarter = max(Int64(0), available / 4)
            return Int(min(quarter, Int64(Int.max)))
        }
        let safetyLimit = quarterOfFree ?? conservativeCap

        if let requestedBytes {
            let normalized = max(0, requestedBytes)
            return SessionCacheBudgetResolution(
                requestedBytes: normalized,
                volumeSafetyLimitBytes: safetyLimit,
                baseEffectiveBytes: min(normalized, safetyLimit)
            )
        }

        let effective = capRelaxed
            ? safetyLimit
            : min(conservativeCap, safetyLimit)
        return SessionCacheBudgetResolution(
            requestedBytes: nil,
            volumeSafetyLimitBytes: safetyLimit,
            baseEffectiveBytes: effective
        )
    }

    /// SegmentCache retention budget (#93 / Sodalite#32): capped at 2 GiB and clamped to a quarter
    /// of the tmp volume's available capacity, so a nearly-full device never trades playback
    /// headroom for seek history.
    ///
    /// Live used to pass 0 on the reasoning that the sliding playlist had already dropped
    /// everything behind the window, so retention would serve nothing. That had it backwards. The
    /// playlist is the LOOSER bound (`windowSegmentCount`, e.g. 300 segments for a 600 s DVR window
    /// at a 2 s cadence); `pruneOutsideWindow` is the tighter one, and with a 0 budget it takes the
    /// hard-window branch and cuts at `currentTargetIndex - backwardWindow`, i.e. 20 segments. A
    /// live session therefore retained ~42 s no matter what `dvrWindowSeconds` promised, while the
    /// playlist and `liveSeekableRange` advertised the full window: a rewind past ~42 s asked for a
    /// segment the cache had deleted, and live has no `restartHandler` to re-produce it. The budget
    /// is exactly the mechanism that keeps that history resident, so live gets it too.
    ///
    /// `capRelaxed` (#207) drops the 2 GiB default for a host that explicitly asked to pre-buffer more
    /// than the historical window could hold; the quarter-of-free-space clamp, which is what actually
    /// protects the volume, always applies. Unknown capacity keeps the conservative cap either way.
    static func sessionRetentionBudgetBytes(volumeAvailableBytes: Int64?, capRelaxed: Bool = false) -> Int {
        resolveSessionCacheBudget(
            requestedBytes: nil,
            volumeAvailableBytes: volumeAvailableBytes,
            capRelaxed: capRelaxed
        ).baseEffectiveBytes
    }

    /// Largest forward window the default 2 GiB retention budget covers by construction
    /// (150 segments x ~10 MB for 4K HEVC ~ 1.5 GB), i.e. the old `clampedForwardWindow` ceiling.
    static let defaultRetentionCapWindowCeiling = 150

    /// #207: a window past `defaultRetentionCapWindowCeiling` is an explicit host opt-in into a
    /// whole-source prefetch, so the budget follows it up (see `sessionRetentionBudgetBytes`).
    static func retentionCapRelaxed(forwardWindowSegments: Int) -> Bool {
        forwardWindowSegments > defaultRetentionCapWindowCeiling
    }

    // MARK: - Measurement spike: sliding-window prototype (superseded)
    //
    // Sliding MEDIA-SEQUENCE is now unconditional for live (see `LiveWindowSizing`).
    // The 2026-06-07 macOS spike (_liveSlidingPrototype flag, h264-ts-sample.ts, 300 s):
    //   - Baseline (append-only EVENT): phys flat after 90 s (~7088 MB); resident flat ~40 MB.
    //   - Sliding prototype: phys flat (~8311 MB); resident declining (-0.83 MB/min, eviction working)
    //     but AVPlayer STALLED at 81 s (lost playlist window when segments fell off the back).
    // Root cause of stall: EVENT-vs-removal contradiction + uncoordinated MEDIA-SEQUENCE slide.
    // Fix: `.live` playlist type + `minSafeSegments` floor (keeps AVPlayer's live-edge buffer
    // inside the window). macOS phys_footprint is not representative of tvOS jetsam pressure
    // (~500-800 MB budget vs 7-8 GB on macOS); device-level tvOS measurement still open.

    public init(
        url: URL,
        sourceHTTPHeaders: [String: String] = [:],
        dvModeAvailable: Bool = true,
        displaySupportsHDR: Bool = true,
        keepDvh1TagWithoutDV: Bool = false,
        forceDolbyVisionOnNonDVDisplay: Bool = false,
        forcedDolbyVisionYieldsToHDR10Plus: Bool = false,
        dolbyVisionHandling: DolbyVisionHandling = .automatic,
        convertsHDR10PlusToDolbyVision: Bool = false,
        dolbyVisionRPUProfile: Int? = nil,
        measuredFrameRate: AVRational? = nil,
        matchContentEnabled: Bool = true,
        panelIsInHDRMode: Bool = false,
        audioSourceStreamIndexOverride: Int32? = nil,
        undecodableAudioStreamIndices: Set<Int32> = [],
        audioBridgeMode: AudioBridgeMode = .surroundCompat,
        objectAudioRendering: ObjectAudioRendering = .off,
        rendersDTSXObjectAudio: Bool = true,
        foldsDolbyVisionFEL: Bool = true,
        panelPresentsHDR: Bool = false,
        stereoPresentation: StereoPresentation = .automatic,
        declaredPictureArea: CGRect? = nil,
        stereoOnAnySystem: Bool = false,
        isLiveSession: Bool = false,
        dvrWindowSeconds: Double? = nil,
        liveJoinProfile: LiveJoinProfile = .standard,
        sourceOpenPolicy: SourceOpenPolicy = .init(),
        detourBlockBudgetSeconds: TimeInterval? = nil,
        sourceTailPrefetchBytes: Int? = nil,
        untaggedVideoColor: UntaggedVideoColor = .standard,
        decryption: ClearKeyDecryption? = nil,
        diagnosticContext: SourceNetworkDiagnostics.Context? = nil,
        liveStartupGraceSeconds: TimeInterval? = nil,
        liveStartupSingleSegmentMinimumSeconds: TimeInterval? = nil,
        liveEdgeCushionSeconds: Double? = nil,
        recordingLookbackSeconds: Double = 0,
        liveCutTargetSeconds: Double? = nil,
        blockingReloadOverride: Bool? = nil,
        liveCadenceObservation: (@Sendable () -> Double?)? = nil,
        liveClosedCadenceObservation: (@Sendable () -> Double?)? = nil,
        liveUpstreamSegmentDurationObservation: (@Sendable () -> Double?)? = nil,
        liveJoinBacklogObservation: (@Sendable () -> Double?)? = nil,
        liveJoinSpentObservation: (@Sendable () -> Bool?)? = nil,
        upstreamSelfReportedTargetDuration: Double? = nil,
        preopenedDemuxer: Demuxer? = nil,
        sourceReopenableByURL: Bool = true,
        customSourceReopenFactory: CustomSourceReopenFactory? = nil,
        liveReopenURL: (@Sendable (URL) -> URL?)? = nil,
        refusalBooksURL: URL? = nil,
        companionAudioReader: IOReader? = nil,
        liveSourceAnnouncesDiscontinuities: Bool = false,
        probesize: Int64? = nil,
        maxAnalyzeDuration: Int64? = nil,
        sequentialOrigin: Bool = false,
        heldSourceConnection: Bool = false,
        declaredDurationSeconds: Double? = nil,
        forwardBufferSegments: Int? = nil,
        vodSegmentDuration: Double? = nil,
        sessionCacheByteBudget: Int? = nil,
        sessionCacheHardLimitBytes: Int? = nil,
        sessionCacheFreeReserveBytes: Int = 0,
        videoTranscode: VideoTranscodeCodec? = nil
    ) {
        self.videoTranscodeCodec = videoTranscode
        self.sourceURL = url
        self.refusalBooksURL = refusalBooksURL ?? url
        self.requestHeaders = RequestHeaderStore(sourceHTTPHeaders)
        self.sequentialOrigin = sequentialOrigin
        self.heldSourceConnection = heldSourceConnection
        self.declaredDurationSeconds = declaredDurationSeconds
        // Caller-bounded find_stream_info budget (#68); nil keeps the live or playback default.
        // Applied to the fallback open, companion audio open, and live reopen; the happy path
        // reuses the already-budgeted preopenedDemuxer.
        // #377: the held transport is carried too. It is chosen at open time, so a reopen that leaves
        // it out puts the session silently back on ranged requests against the one kind of origin the
        // host turned it on for, and the flag reads as having stopped working half way through.
        let baseOpenProfile: DemuxerOpenProfile = isLiveSession ? .livePlayback : .playback
        self.openProfile = baseOpenProfile.withProbeBudget(
            probesize: probesize, maxAnalyzeDuration: maxAnalyzeDuration)
            .withSequentialOrigin(sequentialOrigin, declaredDuration: declaredDurationSeconds)
            .withHeldSourceConnection(heldSourceConnection)
            .skippingAttachments()
            .withSourceOpenPolicy(sourceOpenPolicy)
            .withDetourBlockCap(detourBlockBudgetSeconds)
            .withTailPrefetchBytes(sourceTailPrefetchBytes)
            .withUntaggedVideoColor(untaggedVideoColor)
            .withDecryption(decryption)
            .withDiagnosticContext(diagnosticContext)
        let companionBaseProfile: DemuxerOpenProfile = companionAudioReader is HLSLiveIngestReader
            ? .liveHLSAudioIngest
            : baseOpenProfile
        self.companionOpenProfile = companionBaseProfile.withProbeBudget(
            probesize: probesize, maxAnalyzeDuration: maxAnalyzeDuration)
            .withSequentialOrigin(sequentialOrigin, declaredDuration: declaredDurationSeconds)
            .withHeldSourceConnection(heldSourceConnection)
            .skippingAttachments()
            .withSourceOpenPolicy(sourceOpenPolicy)
            .withDetourBlockCap(detourBlockBudgetSeconds)
            .withTailPrefetchBytes(sourceTailPrefetchBytes)
            .withUntaggedVideoColor(untaggedVideoColor)
            .withDecryption(decryption)
            .withDiagnosticContext(diagnosticContext)
        self.dvModeAvailable = dvModeAvailable
        self.displaySupportsHDR = displaySupportsHDR
        self.keepDvh1TagWithoutDV = keepDvh1TagWithoutDV
        self.forceDolbyVisionOnNonDVDisplay = forceDolbyVisionOnNonDVDisplay
        self.forcedDolbyVisionYieldsToHDR10Plus = forcedDolbyVisionYieldsToHDR10Plus
        self.dolbyVisionHandling = dolbyVisionHandling
        self.convertsHDR10PlusToDolbyVision = convertsHDR10PlusToDolbyVision
        self.dolbyVisionRPUProfile = dolbyVisionRPUProfile
        self.measuredFrameRate = measuredFrameRate
        self.matchContentEnabled = matchContentEnabled
        self.panelIsInHDRMode = panelIsInHDRMode
        self.audioSourceStreamIndexOverride = audioSourceStreamIndexOverride
        self.undecodableAudioStreamIndices = undecodableAudioStreamIndices
        self.audioBridgeMode = audioBridgeMode
        self.objectAudioRendering = objectAudioRendering
        self.rendersDTSXObjectAudio = rendersDTSXObjectAudio
        self.foldsDolbyVisionFEL = foldsDolbyVisionFEL
        self.panelPresentsHDRFlag = OSAllocatedUnfairLock(initialState: panelPresentsHDR)
        self.stereoPresentation = stereoPresentation
        self.declaredPictureArea = declaredPictureArea
        self.stereoOnAnySystem = stereoOnAnySystem
        self.isLiveSession = isLiveSession
        self.dvrWindowSeconds = dvrWindowSeconds
        self.liveJoinProfile = liveJoinProfile
        self.liveStartupGraceSeconds = liveStartupGraceSeconds
        self.liveStartupSingleSegmentMinimumSeconds = liveStartupSingleSegmentMinimumSeconds
        self.liveEdgeCushionSeconds = LiveEdgePolicy.edgeCushion(liveEdgeCushionSeconds)
        self.recordingLookbackSeconds = recordingLookbackSeconds
        // An explicit cut target keeps precedence for direct callers. Otherwise resolve the profile.
        let resolvedLiveCutTarget = liveCutTargetSeconds
            ?? Self.liveCutTargetSeconds(for: liveJoinProfile)
        self.liveCutTargetSeconds = resolvedLiveCutTarget
        self.blockingReloadOverride = blockingReloadOverride
        // Trust OBSERVED arrival cadence, not the upstream's self-reported TARGETDURATION, for blocking-reload
        // eligibility and the TARGETDURATION floor (-15410, AetherEngine#167). Built only for live ingest
        // sources that expose a cadence observation; URL live and VOD leave it nil and fall back to the
        // signal-less default (blocking-reload on, server's own 1.5x-cut-target floor). AE#447: the advert
        // is passed for the seal log, it no longer seeds the floor.
        self.liveCadencePolicy = liveCadenceObservation.map { observe in
            LiveCadencePolicy(
                observe: observe,
                cutTargetSeconds: resolvedLiveCutTarget,
                observeSealEvidence: {
                    LiveCadenceEvidence(
                        closedCadenceSeconds: liveClosedCadenceObservation?(),
                        servedSegmentDurationSeconds: liveUpstreamSegmentDurationObservation?(),
                        joinBacklogSeconds: liveJoinBacklogObservation?(),
                        joinIsSpent: liveJoinSpentObservation?()
                    )
                },
                selfReportedTargetDurationSeconds: upstreamSelfReportedTargetDuration
            )
        }
        self.preopenedDemuxer = preopenedDemuxer
        self.sourceReopenableByURL = sourceReopenableByURL
        self.customSourceReopenFactory = customSourceReopenFactory
        self.liveReopenURL = liveReopenURL
        self.companionAudioReader = companionAudioReader
        self.liveSourceAnnouncesDiscontinuities = liveSourceAnnouncesDiscontinuities
        self.requestedForwardBufferSegments = forwardBufferSegments
        self.requestedVODCut = isLiveSession ? .standard : VODSegmentCut(requestedSeconds: vodSegmentDuration)
        self.forwardWindowSegments = Self.clampedForwardWindow(forwardBufferSegments)
        self.requestedSessionCacheBudgetBytes = sessionCacheByteBudget.map { max(0, $0) }
        self.sessionCacheHardLimitBytes = sessionCacheHardLimitBytes
        self.sessionCacheFreeReserveBytes = max(0, sessionCacheFreeReserveBytes)
    }

    /// Session forward-buffer window in segments. Drives BOTH the producer's race-ahead
    /// (`HLSSegmentProducer.bufferAheadSegments`) and the cache's forward window
    /// (`SegmentCache.forwardWindow`); the two MUST stay identical (a drift is exactly what stalls
    /// AVPlayer, see `SegmentCache`). From `LoadOptions.forwardBufferSegments`; nil -> historical 10.
    ///
    /// Sized again in `start()` once the plan is cut, before the cache and the first producer exist:
    /// a plan finer than the engine's own needs more segments for the same seconds. Guarded by
    /// `restartLock` (the status getter reads it from the host's thread).
    private(set) var forwardWindowSegments: Int
    /// How far behind the playhead the cache keeps segments whatever the budget says. Sized with
    /// `forwardWindowSegments`, for the same reason.
    private(set) var backwardWindowSegments = SegmentCache.defaultBackwardWindow
    /// `KeyframeStillLadder.iFrameWindowSegments`, sized with the windows above: two minutes either way
    /// whatever the cut. Guarded by `restartLock`.
    private var iFrameWindowSegments = KeyframeStillLadder.iFrameWindowSegments
    private let requestedForwardBufferSegments: Int?

    /// `LoadOptions.vodSegmentDuration` for this session, resolved once. Live never follows it.
    let requestedVODCut: VODSegmentCut
    /// The cut `segmentPlan` was really made with: `requestedVODCut` for a keyframe-aligned plan, the
    /// engine's own for every other. Written in `start()` before the first producer is built.
    private(set) var plannedVODCut: VODSegmentCut = .standard

    /// Session retention budget resolved in `start()`; also bounds the producer's race-ahead on disk
    /// (#207, see `PrefetchDiskBudget`). Live resolves the same budget, so the DVR history the
    /// playlist advertises stays resident; the producer-side prefetch park it also feeds is
    /// VOD-only (`advanceMuxer`), so live cannot park on it.
    private var retentionBudgetBytes: Int = 0
    private let requestedSessionCacheBudgetBytes: Int?
    private let sessionCacheHardLimitBytes: Int?
    private let sessionCacheFreeReserveBytes: Int
    private var sessionCacheVolumeSafetyLimitBytes: Int?
    /// The clamped request the status reports; `retentionBudgetBytes` is what is enforced.
    private var sessionCacheBaseEffectiveBytes: Int = 0

    /// Lifecycle snapshots, including async close completion, are delivered here. The host may
    /// sample `sessionCacheStatus()` for current bytes; this callback is primarily for cleanup.
    public var onSessionCacheStatusChanged: (@Sendable (SessionCacheStatus) -> Void)?
    /// #687: this session's entry in the process-wide ledger, released on `stop()`.
    private var retentionClaim: RetentionClaims.Claim?
    /// Shared source bytes: links the session's byte store disk tier to `cache`'s folder
    /// and budget; detached in `stop()` before `cache.close()` deletes the directory.
    private var storeDiskLink: SourceByteStoreDiskLink?

    /// Clamp for `forwardWindowSegments`: below 4 the window would undercut AVPlayer's own ~5-7-segment
    /// prefetch and starve it (see `LiveWindowSizing.minSafeSegments`). The 2700 ceiling (~3 h at 4 s
    /// segments) is a sanity bound against accidental values, not a cost bound: it covers a whole
    /// feature film, so a host's "buffer without limit" option can pass `Int.max` (#207). The disk cost
    /// is bounded in bytes rather than segments, by the session retention budget the producer parks on
    /// (`PrefetchDiskBudget`, `sessionRetentionBudgetBytes`). nil keeps the historical default of 10.
    ///
    /// `scale` is `VODSegmentCut.windowScale`: the default and the ceiling are lengths of time written in
    /// 4 s segments, so a finer plan multiplies both. A count the host gave is taken as it is.
    static func clampedForwardWindow(_ requested: Int?, scale: Double = 1) -> Int {
        let ceiling = scaledSegments(2700, by: scale)
        return min(max(requested ?? scaledSegments(10, by: scale), 4), ceiling)
    }

    /// A segment count sized for the engine's own cut, as a count of segments `scale` times finer.
    static func scaledSegments(_ count: Int, by scale: Double) -> Int {
        guard scale.isFinite, scale > 1 else { return count }
        return Int((Double(count) * scale).rounded(.up))
    }

    /// When true, `start()` skips the VOD duration guard / cue prewarm / precomputed plan and
    /// uses the forward-only live cut mode (producer cuts at each IDR past the duration target).
    let isLiveSession: Bool

    /// Controls whether the first live manifest may take the bounded shallow-window path.
    private let liveJoinProfile: LiveJoinProfile
    private let liveStartupGraceSeconds: TimeInterval?
    private let liveStartupSingleSegmentMinimumSeconds: TimeInterval?
    /// `LoadOptions.liveEdgeCushionSeconds`, validated.
    private let liveEdgeCushionSeconds: Double?
    /// AE#1304: test-only. A test that drives a stall at the edge step by step lifts the two clocks
    /// that turn a quiet source into an outage: the window close (4.5 s of silence at 3 s segments)
    /// and the producer's give-up (35 s without a cut). A loaded runner can leave the test task
    /// unscheduled past either, and the stall under test then became a swap or a dead session.
    @TaskLocal static var liveStallClocksLiftedForTesting = false
    /// Read at init because `prepare()` runs detached, where a task-local no longer reaches.
    private let liveStallClocksLifted = HLSVideoEngine.liveStallClocksLiftedForTesting
    /// `LoadOptions.recordingLookbackSeconds` (AE#1257). Every live producer keeps its own ring.
    private let recordingLookbackSeconds: Double

    /// Live segment cut target for this session, resolved from the host's `LiveJoinProfile` (AE#195).
    /// Drives the producer's keyframe cut, `LiveWindowSizing`, and (via the served TARGETDURATION floor)
    /// the AE#189 startup-cushion depth. VOD ignores it (cuts come from the precomputed plan).
    let liveCutTargetSeconds: Double

    /// False for IOReader-backed sources (`aether-custom://source` placeholder); `handlePumpFinished`
    /// surfaces loss via `onLiveSourceReset` immediately instead of burning 6 reopen attempts.
    let sourceReopenableByURL: Bool

    /// #199: vends a fresh reader (plus FFmpeg format hint) for an engine-created ingest source, so a
    /// live pump exit reopens in-session instead of delegating to host retune. Called once per reopen
    /// attempt; each vended reader is owned by this session (closed on replacement and on stop). nil for
    /// URL sources and host-provided custom readers.
    public typealias CustomSourceReopenFactory = @Sendable () -> (reader: IOReader, formatHint: String?)?
    let customSourceReopenFactory: CustomSourceReopenFactory?

    /// AE#1100: the host's `AetherEngine.liveReopenURL`, asked before each live reopen by URL. Nil
    /// reopens `sourceURL`.
    let liveReopenURL: (@Sendable (URL) -> URL?)?

    /// AE#1084: the URL whose `OriginRequestBudget` books say whether this source is metering us.
    /// `sourceURL` for a URL source; for the VOD TS ingest it is the playlist, because the session's
    /// own URL is `aether-custom://source` and no refusal is ever kept under that key.
    let refusalBooksURL: URL

    /// AE#996: the live source is segmented ingest (EXT-X-DISCONTINUITY may restart its clock), so a
    /// clock restart to near zero is a seam and not, on its own, a sign of a replayed source.
    let liveSourceAnnouncesDiscontinuities: Bool

    /// #199: the reader vended by `customSourceReopenFactory` that the CURRENT demuxer reads from.
    /// Guarded by `restartLock`. The original load's reader stays engine-owned (AetherEngine closes it
    /// in stopInternal); only factory-vended replacements are owned here.
    var reopenCustomReader: IOReader?

    /// Demuxed audio rendition reader for live HLS ingest. When the main demuxer finds no audio and
    /// this is non-nil, `start()` opens `sideAudioDemuxer` over it. Engine owns the side demuxer, not
    /// this reader (owned by the host's main reader). nil for muxed-audio sessions.
    private let companionAudioReader: IOReader?

    /// AE#1221: the reroute reads this reason as a property of the stream, not of the moment.
    static let companionWithoutAudioReason = "demuxed-audio companion has no audio stream"

    /// Open the side demuxer over a demuxed-audio rendition and make it the session's audio source.
    private func openCompanionAudio(_ companion: IOReader) throws -> Demuxer {
        let formatHint: String
        if let info = companion as? LiveIngestSourceInfo {
            guard let resolved = info.resolveSegmentFormatHint() else {
                // Terminal ingest (or no first segment inside the resolve bound): the companion
                // can't deliver audio.
                throw HLSVideoEngineError.openFailed(
                    reason: "demuxed-audio companion produced no classifiable first segment")
            }
            formatHint = resolved
        } else {
            // Non-ingest custom companions keep the previous TS contract.
            formatHint = "mpegts"
        }
        let side = Demuxer()
        do {
            try side.open(reader: companion, formatHint: formatHint, profile: companionOpenProfile, isLive: true)
        } catch {
            throw HLSVideoEngineError.openFailed(reason: "demuxed-audio companion open failed (\(error))")
        }
        guard side.audioStreamIndex >= 0,
              let sideAudioStream = side.stream(at: side.audioStreamIndex) else {
            side.close()
            throw HLSVideoEngineError.openFailed(reason: Self.companionWithoutAudioReason)
        }
        // Packed audio: anchor synthesized side-audio clock on the ID3 PRIV program-clock timestamp
        // rescaled into the side stream's own time base (raw "aac" demuxer: 1/28224000, the AC-3 ones 1/90000).
        if PackedAudioCodec(rawValue: formatHint) != nil {
            guard let offset90k = (companion as? LiveIngestSourceInfo)?.packedAudioTimestampOffset90k else {
                side.close()
                throw HLSVideoEngineError.openFailed(
                    reason: "packed-audio companion carries no program-clock timestamp")
            }
            let tb = sideAudioStream.pointee.time_base
            packedSideAudioStartPts = av_rescale_q(offset90k, AVRational(num: 1, den: 90000), tb)
        }
        restartLock.lock()
        sideAudioDemuxer = side
        restartLock.unlock()
        companionAudioTracks = side.audioTrackInfos()
        EngineLog.emit(
            "[HLSVideoEngine] demuxed-audio companion opened: format=\(formatHint) "
            + "side demuxer audioStreamIndex=\(side.audioStreamIndex)"
            + (packedSideAudioStartPts.map { " packedStartPts=\($0) (side TB)" } ?? ""),
            category: .session
        )
        return side
    }

    /// Host override for LL-HLS blocking-reload (`LoadOptions.liveBlockingReload`); nil = auto (#167).
    private let blockingReloadOverride: Bool?

    /// Observed-cadence policy driving blocking-reload eligibility and the TARGETDURATION floor for live
    /// ingest sources; nil for URL live and VOD (#167).
    private let liveCadencePolicy: LiveCadencePolicy?

    /// DVR window in seconds; nil = live-only (window still bounded to `liveOnlyFloorSeconds`).
    private let dvrWindowSeconds: Double?

    /// Bridge encoder for codecs illegal in fMP4 (TrueHD, DTS, DTS-HD MA, MP3, Opus,
    /// EAC3 from MKV without dec3 extradata).
    let audioBridgeMode: AudioBridgeMode

    /// TrueHD Atmos and DTS:X delivery (#731, see `ObjectAudioRendering`); consulted before `audioBridgeMode`.
    let objectAudioRendering: ObjectAudioRendering

    /// From `LoadOptions.rendersDTSXObjectAudio`: false keeps DTS on the channel bridge (AE#1060).
    let rendersDTSXObjectAudio: Bool

    /// From `LoadOptions.foldsDolbyVisionFEL`; handed to every producer this session builds.
    let foldsDolbyVisionFEL: Bool

    /// AE#1018: whether the panel presents HDR, for the FEL fold gate. Seeded at init with the load's
    /// prediction (`AetherEngine.felGatePanelPresentsHDR`), set by an accepted HDR master or a settled
    /// readout, cleared by a refused master (`notePanelPresentsHDR(_:)`).
    private let panelPresentsHDRFlag: OSAllocatedUnfairLock<Bool>

    func notePanelPresentsHDR(_ presents: Bool) {
        let changed = panelPresentsHDRFlag.withLock { flag -> Bool in
            defer { flag = presents }
            return flag != presents
        }
        if changed, savedVideoConfig?.convertP7ToProfile81 == true {
            EngineLog.emit("[FelCurves] panel presents HDR: \(presents)", category: .session)
        }
    }

    /// AE#1018, measured on an Apple TV 4K (tvOS 27.2) with an RPU edited to darken every other block: a
    /// panel presenting HDR10 shows the base layer bit for bit, the RPU is not applied; a panel in SDR (media
    /// or master playlist) and the AE#455 Profile 5 route both apply it. A Mac applies it too, so the
    /// verdict is tvOS-only. The panel answer is `AetherEngine.felGatePanelPresentsHDR` at load, corrected
    /// by readyToPlay of the HDR master and cleared by its refusal.
    nonisolated static func felFoldIsUnseen(isTVOS: Bool, effectiveDvMode: Bool, servesAsProfile5: Bool,
                                           panelPresentsHDR: Bool) -> Bool {
        isTVOS && !effectiveDvMode && !servesAsProfile5 && panelPresentsHDR
    }

    /// AE#1260: the aperture the muxer will declare for `config`, normalized to the frame. Runs the
    /// muxer's own rule on the same configuration, so the engine never reports a box the init lacks.
    nonisolated static func declaredCleanAperture(for config: HLSSegmentProducer.StreamConfig) -> CGRect? {
        guard config.declaredPictureArea != nil else { return nil }
        let muxerConfig = MP4SegmentMuxer.VideoConfig(
            codecpar: config.codecpar, timeBase: config.timeBase,
            codecTagOverride: config.codecTagOverride, doviConfig: config.doviConfig,
            colorOverride: config.colorOverride, extradataOverride: config.extradataOverride,
            // The producer builds its muxer config with the default too (HLSSegmentProducer.allocateMuxer).
            clearsUHDPaddingCrop: MP4SegmentMuxer.VideoConfig.clearsUHDPaddingCropByDefault,
            declaredPictureArea: config.declaredPictureArea)
        let width = Int(config.codecpar.pointee.width), height = Int(config.codecpar.pointee.height)
        guard let crop = MP4SegmentMuxer.declaredApertureCrop(for: muxerConfig) else {
            EngineLog.emit("[HLSVideoEngine] AE#1260 picture area not declared: HDR, Dolby Vision, a source "
                           + "crop, the padding route or bars under 1% (\(width)x\(height))", category: .session)
            return nil
        }
        EngineLog.emit("[HLSVideoEngine] AE#1260 clap declares \(width - crop.left - crop.right)x"
                       + "\(height - crop.top - crop.bottom) of \(width)x\(height) "
                       + "(bars \(crop.top)+\(crop.bottom) lines, \(crop.left)+\(crop.right) columns)",
                       category: .session)
        return crop.normalizedRect(width: width, height: height)
    }

    /// Sodalite#268: the HEVC grades whose record reaches the sample entry and whose RPU AVFoundation
    /// applies on a Mac (AE#493, measured on a 16" XDR against Dolby's reference content for 5 and 8.1;
    /// 7 is served as 8.1). AV1 is left out: its record is read only on a display that takes it.
    nonisolated static func servesComposableDolbyVisionRecord(
        doviConfig: MP4SegmentMuxer.DoviConfigPolicy, dvVariant: DVVariant
    ) -> Bool {
        guard doviConfig != .strip else { return false }
        switch dvVariant {
        case .profile5, .profile20, .profile81, .profile84, .profile7: return true
        default: return false
        }
    }

    /// Pre-opened demuxer reused by `start()` to skip `avformat_find_stream_info` (~1-3 s on slow CDN).
    /// Consumed in `start()`; unconsumed instances are closed by `stop()`.
    private var preopenedDemuxer: Demuxer?

    /// Open profile carrying the probe budget (#68) for the fallback open and live reopen:
    /// `.livePlayback` for live sessions and `.playback` for VOD, unless the caller set
    /// `LoadOptions.probesize` / `maxAnalyzeDuration`. Read in the `+LiveReopen` extension, so it
    /// cannot be file-private.
    private(set) var openProfile: DemuxerOpenProfile

    /// Installed before start, like requestHeaders. Companion audio has its own byte offsets.
    func installSourceByteStore(_ store: SourceByteStore?) {
        openProfile.sourceByteStore = store
    }

    /// Open profile for `openCompanionAudio`: `.liveHLSAudioIngest` when backed by `HLSLiveIngestReader`
    /// (with caller overrides preserved), matching `openProfile` otherwise.
    let companionOpenProfile: DemuxerOpenProfile
    /// #377: opt-in held source transport, carried onto every open this session makes itself.
    let heldSourceConnection: Bool

    /// The profile the VOD scrub restart opens its replacement demuxer with. Bounded
    /// find_stream_info budget, and the same SOURCE declarations as the first open: a ranged reopen
    /// would splice fabricated-position bytes into a sequential pump, and one that dropped the held
    /// transport would put a session the host asked to hold a connection back on ranged requests
    /// against the origin that punishes them, half way through and with nothing saying so.
    var restartReopenProfile: DemuxerOpenProfile {
        DemuxerOpenProfile.restartReopen
            .withSourceOpenPolicy(openProfile.sourceOpenPolicy)
            .withDetourBlockCap(openProfile.avioDetourBlockCap)
            .withTailPrefetchBytes(openProfile.avioTailPrefetchBytes)
            .withUntaggedVideoColor(openProfile.untaggedVideoColor)
            .withDecryption(openProfile.decryption)
            // A restart at a keyframe inside delivered bytes reads them from the session's store.
            .withSourceByteStore(openProfile.sourceByteStore)
            .withDiagnosticContext(openProfile.diagnosticContext)
            .withSequentialOrigin(sequentialOrigin, declaredDuration: declaredDurationSeconds)
            .withHeldSourceConnection(heldSourceConnection)
            .withRequestHeaders(requestHeaders)
    }

    /// `LoadOptions.sequentialOrigin` for this session. Gates the VOD readError revive
    /// (`+LiveReopen`): a revive's fresh demuxer can only reopen from byte 0 and then fails its
    /// anchor seek on the non-seekable pb, burning a connection slot on origins that are typically
    /// connection-capped, so the session surfaces `onVODSourceFailed` directly instead.
    let sequentialOrigin: Bool

    /// `LoadOptions.declaredDurationSeconds`, threaded into every fresh-demuxer profile this
    /// session builds (wedge restart) so a reopened demuxer reports the same trusted duration.
    let declaredDurationSeconds: Double?

    /// Every site that would set the producer down somewhere other than byte 0 asks this first:
    /// the readError revive (`+LiveReopen`), the restart coalescer (`requestRestart`), and the
    /// resume anchor for the first producer. A sequential origin answers only from byte 0, and
    /// the demuxer seek that would move the cursor fails silently on a non-seekable pb, so a
    /// reposition does not fail loudly, it mislabels content. Live sessions are untouched: their
    /// reopen path re-requests the feed by URL and never seeks.
    var sequentialOriginPinsProducerToZero: Bool { sequentialOrigin && !isLiveSession }


    // MARK: - Public API

    /// AE#246: map a failed fallback open onto the error the caller sees.
    ///
    /// The fallback open runs when the load-time probe did not hand over a demuxer, which includes
    /// the case where that probe failed for a transient reason. It is then the FIRST open to read
    /// the source body, so it is the one that produces the reader's HLS classification. Interpolating
    /// that typed error into `openFailed(reason:)` erased its domain and made a reroutable remote-HLS
    /// source terminal; the classification is rethrown verbatim so `load()` can still reach the AE#154
    /// reroute (`hlsPlaylistOnVODPath`) or the live-path classification (`hlsPlaylistOnRawLivePath`,
    /// which AE#363 routes onto the live ingest for a URL source and rejects for a custom reader).
    /// A refused source (`httpStatus`) keeps its status the same way, so `load()` can publish it as
    /// `PlaybackErrorKind.sourceRefused` instead of a wrapped "invalid data", and a refused handshake
    /// (`transportSecurityFailed`, AE#495) keeps its `NSURLError` code so it can publish as
    /// `sourceCertificateRejected` rather than as a source that is merely unreadable. Every other
    /// failure keeps the historical wrapped shape.
    static func openFailure(from error: Error) -> Error {
        if let readerError = error as? AVIOReaderError {
            switch readerError {
            case .hlsPlaylistOnVODPath, .hlsPlaylistOnRawLivePath, .httpStatus,
                 .transportSecurityFailed:
                return readerError
            default:
                break
            }
        }
        return HLSVideoEngineError.openFailed(reason: "\(error)")
    }

    public func start() throws -> URL {
        try prepare()
        return try serve(panelIsInHDRMode: panelIsInHDRMode)
    }

    /// What `prepare()` built and `serve(panelIsInHDRMode:)` needs (AE#348).
    private struct PreparedServe {
        let codecpar: UnsafeMutablePointer<AVCodecParameters>
        let demuxer: Demuxer
        let plan: [Segment]
        let segmentCache: SegmentCache
        let server: HLSLocalServer
        let provider: VideoSegmentProvider
        let frameRate: Double?
        let servedAudioLanguage: String?
        let servedAudioIsAtmosStreamCopy: Bool
        let videoRange: HLSVideoRange
        let dvVariant: DVVariant
        let convertP7ToProfile81: Bool
        let convertsHDR10Plus: Bool
    }
    private var preparedServe: PreparedServe?

    /// The panel-independent half of `start()`; `serve(panelIsInHDRMode:)` finishes it.
    public func prepare() throws {
        guard demuxer == nil else { throw HLSVideoEngineError.alreadyStarted }

        // 1. Open the source; reuse the pre-opened demuxer when available (saves ~1-3 s on slow CDN).
        let dem: Demuxer
        let opensItself = preopenedDemuxer == nil
        if let preopened = preopenedDemuxer {
            dem = preopened
            preopenedDemuxer = nil
        } else {
            dem = Demuxer()
            do {
                try dem.open(url: sourceURL, extraHeaders: sourceHTTPHeaders,
                             profile: openProfile.withRequestHeaders(requestHeaders)
                                .withLiveReopenURL(isLiveSession ? liveReopenURL : nil), isLive: isLiveSession)
            } catch {
                throw Self.openFailure(from: error)
            }
        }
        demuxer = dem
        openedSourceIsSeekable = dem.isSourceSeekable
        dem.onNetworkPhaseChanged = onNetworkPhaseChanged   // surface source stall/reconnect to playbackPhase (#85)
        dem.playIntentProvider = playIntentProvider   // a held connection ends on a pause, not on a parked producer

        let videoIndex = dem.videoStreamIndex
        guard videoIndex >= 0, let videoStream = dem.stream(at: videoIndex) else {
            throw HLSVideoEngineError.noVideoStream
        }
        if opensItself {
            let video = ReopenedVideo(stream: videoStream)
            reopenedVideo = video
            dolbyVisionHandling = dolbyVisionHandling.resolved(forDolbyVisionProfile: video.dvProfile)
        }
        let sourceCodecpar = videoStream.pointee.codecpar!
        // The transcode route: from here on `codecpar` is the stream the encoder produces, which is
        // what the codec route, the playlists and the muxer describe. The source's own parameters
        // stay in `sourceCodecpar` for the few things that are about the picture, not the bitstream.
        let transcoder: VideoTranscoder?
        if let videoTranscodeCodec {
            let configuration = VideoTranscoder.Configuration(
                codec: videoTranscodeCodec, source: sourceCodecpar,
                frameRate: measuredFrameRate.map { Double($0.num) / Double($0.den) }
                    ?? AetherEngine.detectFrameRate(stream: videoStream),
                deinterlace: transcodeDeinterlace)
            do {
                transcoder = try VideoTranscoder(configuration: configuration)
                transcoder?.deinterlace = transcodeDeinterlace
                if !isLiveSession { transcoder?.sourceX264Build = dem.x264BuildOfFirstPicture(streamIndex: videoIndex) }
            } catch {
                throw HLSVideoEngineError.openFailed(reason: "transcode route: \(error)")
            }
            restartLock.lock()
            videoTranscoder = transcoder
            restartLock.unlock()
            EngineLog.emit(
                "[HLSVideoEngine] transcode route: source codec=\(sourceCodecpar.pointee.codec_id.rawValue) "
                + "\(sourceCodecpar.pointee.width)x\(sourceCodecpar.pointee.height) "
                + "fieldOrder=\(sourceCodecpar.pointee.field_order.rawValue) → \(videoTranscodeCodec.rawValue) "
                + "\(configuration.isTenBit ? "10-bit" : "8-bit")\(configuration.isHDR ? " HDR" : "") "
                + "\(String(format: "%.2f", configuration.frameRate)) fps "
                + "\(configuration.bitRate / 1000) kb/s on the hardware encoder",
                category: .session)
        } else {
            transcoder = nil
        }
        // HDR10+ -> Dolby Vision: from here on the stream is described as the Profile 8.1 it is served as, so
        // the codec route, the muxer's `dvvC` and the manifest all read one record.
        let hdr10PlusDolbyVision = transcoder == nil
            ? hdr10PlusDolbyVisionParameters(sourceCodecpar, stream: videoStream, demuxer: dem) : nil
        if let hdr10PlusDolbyVision { ownedCodecParams.append(hdr10PlusDolbyVision.parameters) }
        let codecpar = transcoder?.outputParameters ?? hdr10PlusDolbyVision?.parameters.ptr ?? sourceCodecpar
        let isHEVC = codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
        let isH264 = codecpar.pointee.codec_id == AV_CODEC_ID_H264
        servedVideoIsH264 = isH264
        let isAV1 = codecpar.pointee.codec_id == AV_CODEC_ID_AV1

        // Log codecpar for AVPlayer -11821 triage: interlaced field_order and malformed Annex-B
        // extradata are the two candidates when channels mux cleanly but VT chokes post readyToPlay.
        let extraSize = Int(codecpar.pointee.extradata_size)
        var extraHead = "none"
        if extraSize > 0, let extra = codecpar.pointee.extradata {
            let n = min(extraSize, 8)
            extraHead = (0..<n).map { String(format: "%02x", extra[$0]) }.joined()
        }
        EngineLog.emit(
            "[HLSVideoEngine] video codecpar: codec=\(codecpar.pointee.codec_id.rawValue) "
            + "\(codecpar.pointee.width)x\(codecpar.pointee.height) "
            + "profile=\(codecpar.pointee.profile) level=\(codecpar.pointee.level) "
            + "fieldOrder=\(codecpar.pointee.field_order.rawValue) "
            + "extradata=\(extraSize)B head=\(extraHead)",
            category: .session
        )

        // AV1: gated on VTCapabilityProbe.av1HardwareUsable (false on every Apple TV, AE#1144;
        // load() routes AV1 to SoftwarePlaybackHost instead). VP9: excluded despite VT HW
        // decode capability because AVPlayer's HLS manifest parser rejects the `vp09` CODECS
        // attribute; load() routes VP9 to SoftwarePlaybackHost.
        let av1OK = isAV1 && VTCapabilityProbe.av1HardwareUsable
        guard isHEVC || isH264 || av1OK else {
            throw HLSVideoEngineError.unsupportedCodec(rawCodecID: codecpar.pointee.codec_id.rawValue)
        }

        let videoTimeBase = videoStream.pointee.time_base
        if videoTimeBase.num > 0, videoTimeBase.den > 0 {
            sourceVideoTbSeconds = Double(videoTimeBase.num) / Double(videoTimeBase.den)
        }
        // AE#270: the source PTS the container's own timeline starts at. `duration` is measured from here,
        // so this is the PTS that maps to display-0 for the host (0 for an MP4, 1.4 s for anything ffmpeg
        // wrote as MPEG-TS, hours for VOD carved out of a broadcast stream). A negative start time is an
        // encoder-side reorder artifact rather than an origin, so it clamps to 0.
        let formatStart = dem.formatStartTime
        sourceStartSeconds = formatStart == Int64.min ? 0 : max(0, Double(formatStart) / Double(AV_TIME_BASE))
        var durationSeconds = dem.duration
        var plan: [Segment]
        var keyframeBytePositions: [Int64: Int64] = [:]
        planKeyframeAdvanceTicks = 0
        unindexedSource = nil
        adoptedParkedSegments = false
        // AE#1095: taken before the prewarm, whose cap a parked session may already have paid, and
        // before the free space is read. A parked session this one does not match is deleted here,
        // so its bytes do not shrink the budget; one it does match is counted back in, because its
        // bytes move into this session's own ledger.
        if let key = parkingKey {
            parkedCandidate = parkingStore.take(matching: key)
        } else {
            parkingStore.discard(
                reason: isLiveSession ? "a live session started" : "a session without the option started")
        }
        if isLiveSession {
            sourceBitrate = dem.bitRate
            self.firstKeyframePts = 0
            self.firstKeyframeSeconds = 0
            plan = []
            EngineLog.emit(
                "[HLSVideoEngine] LIVE session: skipping duration guard / prewarm / plan "
                + "(dem.duration=\(String(format: "%.1f", durationSeconds))s, producer cuts segments forward)",
                category: .session
            )
        } else {
            guard durationSeconds > 0 else {
                throw HLSVideoEngineError.zeroDuration
            }
            sourceBitrate = dem.bitRate

            // #409: settle the composition-offset repair while the demuxer still stands at the head.
            // It reads a short sample and holds those packets, so nothing is consumed; doing it later
            // would sample wherever the prewarm left the source, and hand the producer a head that is
            // six seconds into the file. The segment plan below needs the verdict either way, because
            // a repaired stream and the container's own index have to describe one ladder.
            dem.decideCompositionOffsetRepair()

            // AE#585: everything from here to the cursor reset in step 6 is index work, and it ends
            // where it began. Without this bracket the prewarm's read of the index reads as
            // playback moving away, the retained head is released, and playback's first read at
            // offset zero re-fetches the bytes the open (or the warm) already paid for.
            dem.beginIndexPass()

            // AE#1236: a Matroska file that keeps a longer source's timestamps can declare its end
            // timestamp as its Duration. The last cluster settles which, before the parked-plan check and
            // the index verdict below compare against the duration. The cursor is reset in step 6 anyway.
            dem.settleAmbiguousDurationFromTail()
            durationSeconds = dem.duration

            // 2. Prewarm Matroska Cues (or the ASF index) so libavformat's keyframe index is populated.
            //    Bounded: an out-of-bounds Cues index can still degrade into a long scan; abort past the
            //    deadline and fall back to the uniform-stride plan.
            //    #268: a segmented time-seekable source (HLS VOD ingest) has no index libavformat could
            //    load, and each reposition refetches a segment, so prewarming would buy the same
            //    uniform-stride plan for the price of two segment downloads at every session start.
            // A lazily indexed fragmented MP4 is the DASH case here too. The seek would index one
            // fragment and nothing more, and the plan comes from the mfra instead.
            let lazyFragments = !dem.lazyFragmentRandomAccessStartsSeconds.isEmpty
            // Whether the plan below may record this file as one without a usable index.
            var prewarmFoundNoIndex = false
            if let parked = parkedCandidate?.unindexedSource,
               parked.describes(byteSize: dem.resolvedSourceByteSize, durationSeconds: durationSeconds) {
                // The parked plan is still compared below, so a file that changed without changing
                // its size and duration is caught there and costs only this reuse.
                prewarmFoundNoIndex = true
                EngineLog.emit(
                    "[HLSVideoEngine] cue prewarm: skipped, the parked session of this file found no usable index "
                    + "and fell back to the uniform stride (\(parked.byteSize) bytes, AE#1095)")
            } else if !Self.cuePrewarmMayRun(hasSegmentedReader: dem.timeSeekableReader != nil,
                                      isSourceSeekable: dem.isSourceSeekable,
                                      isDASHSource: dem.isDASHSource || lazyFragments) {
                EngineLog.emit(
                    dem.timeSeekableReader != nil
                        ? "[HLSVideoEngine] cue prewarm: skipped for a segmented source (no index to load, every reposition refetches a segment)"
                        : lazyFragments
                        ? "[HLSVideoEngine] cue prewarm: skipped for a lazily indexed fragmented MP4 (the plan comes from its mfra)"
                        : dem.isDASHSource
                        ? "[HLSVideoEngine] cue prewarm: skipped for a DASH source (fragmented, no stss to load, AE#1075)"
                        : "[HLSVideoEngine] cue prewarm: skipped for a forward-only source (the seek would be a linear read, "
                          + "and the prefix it consumes is the producer's only pass)"
                )
            } else if !Self.cuePrewarmCanLoadIndex(containerFormatName: dem.containerFormatName,
                                                   isDiscSource: dem.isDiscSource) {
                EngineLog.emit(
                    "[HLSVideoEngine] cue prewarm: skipped, a seek loads no index in "
                    + (dem.isDiscSource ? "a disc title" : "\(dem.containerFormatName ?? "this container")")
                    + " (it reads its index at open, or has none)")
            } else {
                let openKeyframes = dem.indexedKeyframeEntries(streamIndex: videoIndex).map(\.pts)
                if Self.keyframeIndexIsCompleteAtOpen(
                    keyframes: openKeyframes,
                    videoTimeBase: videoTimeBase, sourceDurationSeconds: durationSeconds) {
                    EngineLog.emit(
                        "[HLSVideoEngine] cue prewarm: skipped, the index read at open already covers the title")
                } else {
                    let prewarmStart = DispatchTime.now()
                    // Near the start, not the middle: the demuxer loads its whole index on the first seek
                    // wherever it lands, and a target in the middle cost a read there, or with no Cues a
                    // linear scan up to the cap. Offset past the first indexed keyframe so a delayed-start
                    // title still hits entry 0 on a backward index lookup. The cursor goes back to zero in step 6 either way.
                    let targetSeconds = Self.cuePrewarmTarget(openKeyframes: openKeyframes, videoTimeBase: videoTimeBase)
                    let prewarmOK = dem.seekBounded(to: targetSeconds, timeout: Self.cuePrewarmTimeout)
                    let prewarmMs = Double(DispatchTime.now().uptimeNanoseconds - prewarmStart.uptimeNanoseconds) / 1_000_000
                    // AE#1095: what the seek left behind decides the memo, not whether it ran out of time.
                    // Without the midpoint scan a file with no Cues no longer hits the cap, so the cap
                    // alone would never record it.
                    // Against the duration the loaded Cues settle: an ffmpeg-written Matroska that declares
                    // its end timestamp (AE#1236) would otherwise read as having no index.
                    let loadedIndex = prewarmOK && Self.keyframeIndexIsTrustworthy(
                        keyframes: dem.indexedKeyframeEntries(streamIndex: videoIndex).map(\.pts),
                        videoTimeBase: videoTimeBase, sourceDurationSeconds: dem.duration)
                    prewarmFoundNoIndex = !loadedIndex
                    if prewarmOK {
                        EngineLog.emit("[HLSVideoEngine] cue prewarm: seek took \(String(format: "%.1f", prewarmMs))ms, "
                                       + (loadedIndex ? "index loaded" : "no usable index (no Cues, or they point past EOF)"))
                    } else {
                        EngineLog.emit("[HLSVideoEngine] cue prewarm: capped at \(String(format: "%.1f", prewarmMs))ms (no usable Cues index, index points past EOF or is absent); building plan from whatever keyframes were scanned")
                    }
                }
            }

            // AE#1236: where the tail left it open, the loaded Cues can still tell an ffmpeg-written
            // Matroska Duration (the end timestamp) from a span. Read it again before the plan uses it.
            let indexedDuration = dem.duration
            if indexedDuration != durationSeconds {
                EngineLog.emit("[HLSVideoEngine] duration after the index load: "
                    + "\(String(format: "%.3f", durationSeconds))s -> \(String(format: "%.3f", indexedDuration))s (AE#1236)")
                durationSeconds = indexedDuration
            }

            // 3. Build the segment plan. Uses the same cut algorithm as libavformat's hls muxer
            //    (first IDR at-or-after `(segIdx+1) * hls_time`); falls back to uniform stride
            //    if the index has < 2 entries (restart machinery handles any plan/muxer drift).
            // Lazy fragment index: the mfra's keyframes stand in for the full index when
            // they agree with the fragments the demuxer has read, so the plan is the keyframe-aligned
            // one a full index builds (and claims random access, which the I-frame rendition needs).
            let lazyKeyframeEntries = lazyFragments ? dem.lazyFragmentKeyframeEntries(streamIndex: videoIndex) : nil
            if lazyFragments {
                EngineLog.emit(lazyKeyframeEntries.map {
                    "[HLSVideoEngine] lazy fragment index: the mfra's \($0.count) keyframes agree with the indexed fragments, "
                    + "keyframe-aligned plan from them"
                } ?? "[HLSVideoEngine] lazy fragment index: the mfra and the indexed fragments disagree, "
                    + "plan from its random access points as declared boundaries", category: .session)
            }
            let keyframeEntries = lazyKeyframeEntries ?? dem.indexedKeyframeEntries(streamIndex: videoIndex)
            let keyframes = keyframeEntries.map(\.pts)
            // Skipped where the index grows as the file is read: the stated track lengths can be just as partial.
            if !lazyFragments, !dem.isDASHSource, dem.timeSeekableReader == nil,
               dem.isSourceSeekable, !sequentialOrigin {
                let override = audioSourceStreamIndexOverride.flatMap {
                    Self.isAudioStream(demuxer: dem, index: $0) ? $0 : nil
                }
                let playedAudio = override ?? dem.audioStreamIndex
                if let played = Self.playedTracksDuration(
                    video: dem.statedTrackLength(streamIndex: videoIndex),
                    audio: dem.statedTrackLength(streamIndex: playedAudio),
                    playsAudio: playedAudio >= 0, containerSeconds: durationSeconds,
                    keyframes: keyframes, videoTimeBase: videoTimeBase) {
                    EngineLog.emit(
                        "[HLSVideoEngine] an unplayed track runs to \(String(format: "%.3f", durationSeconds))s; "
                        + "the played ones end at \(String(format: "%.3f", played))s, and so does the plan",
                        category: .session)
                    durationSeconds = played
                }
            }
            let indexTrustworthy = Self.keyframeIndexIsTrustworthy(
                keyframes: keyframes,
                videoTimeBase: videoTimeBase,
                sourceDurationSeconds: durationSeconds
            )
            // AE#268: a segmented source declares its own random-access points. Prefer them over both
            // builders below: the index is sparse on MPEG-TS, and the uniform grid advertises
            // boundaries no keyframe sits on (a 4 s grid over a 10 s GOP is producible on one boundary
            // in five; a restart at any other one opens its gate a GOP late and skews every index
            // mapping until AVPlayer starves).
            //
            // AE#1075: a DASH source declares them too, in its video sidx, while its fragmented virtual
            // MP4 leaves the keyframe index empty (only the fragments read so far are indexed). The sidx
            // times are presentation times and the anchor below is the first indexed keyframe on the
            // decode axis; a constant composition offset cancels in the differences, and the boundary
            // backoff absorbs what does not.
            let dashStarts = dem.timeSeekableReader == nil
                ? Self.coalescedRandomAccessStarts(
                    dem.dashRandomAccessStartsSeconds,
                    minimumSeconds: Self.dashMinimumSegmentSeconds(interleaveLeadSeconds: dem.dashInterleaveLeadSeconds))
                : []
            // A lazily indexed fragmented MP4 declares its random access points in its mfra. Like a
            // DASH sidx's they are presentation times, used as differences from the first, so a
            // constant composition offset cancels (see `FragmentedMP4RandomAccess`).
            let fragmentStarts = dem.timeSeekableReader == nil && dashStarts.isEmpty && lazyFragments
                && lazyKeyframeEntries == nil
                ? Self.coalescedRandomAccessStarts(
                    dem.lazyFragmentRandomAccessStartsSeconds,
                    minimumSeconds: Self.dashMinimumSegmentSeconds(interleaveLeadSeconds: 0))
                : []
            let declaredSegmentStarts = dem.timeSeekableReader?.segmentStartTimesSeconds
                ?? (dashStarts.isEmpty ? fragmentStarts : dashStarts)
            let segmentedAnchorPts: Int64 = keyframes.sorted().first
                ?? (videoStream.pointee.start_time != Int64.min
                    ? max(0, videoStream.pointee.start_time) : 0)
            let segmentedPlan = Self.buildSegmentedSourcePlan(
                segmentStartsSeconds: declaredSegmentStarts,
                videoTimeBase: videoTimeBase,
                sourceDurationSeconds: durationSeconds,
                startPts0: segmentedAnchorPts
            )
            if !segmentedPlan.isEmpty, transcoder == nil {
                plan = segmentedPlan
                planBoundariesFollowPlaylist = dem.timeSeekableReader != nil
                self.firstKeyframePts = segmentedAnchorPts
                self.firstKeyframeSeconds = Double(segmentedAnchorPts)
                    * Double(videoTimeBase.num) / Double(videoTimeBase.den)
                EngineLog.emit(
                    "[HLSVideoEngine] segment plan: source-declared boundaries"
                    + (!dashStarts.isEmpty ? " (DASH sidx SAPs, AE#1075), "
                       : !fragmentStarts.isEmpty ? " (mfra random access points, lazy fragment index), " : ", ")
                    + "\(plan.count) segments [anchorPts=\(segmentedAnchorPts) "
                    + "shortestSegment=\(String(format: "%.3f", plan.map { $0.durationSeconds }.min() ?? 0))s]",
                    category: .session
                )
            } else if keyframes.count >= 2, indexTrustworthy, transcoder == nil {
                plan = Self.buildKeyframeSegmentPlan(
                    keyframes: keyframes,
                    videoTimeBase: videoTimeBase,
                    sourceDurationSeconds: durationSeconds,
                    targetSeconds: requestedVODCut.targetSeconds
                )
                plannedVODCut = requestedVODCut
                planBoundariesClaimRandomAccess = true
                keyframeBytePositions = Dictionary(keyframeEntries.map { ($0.pts, $0.pos) },
                                                   uniquingKeysWith: { first, _ in first })
                // AE#561: these boundaries ARE this container's index entries, so they carry its
                // stamping. Read from the demuxer that produced them, never from the URL or the
                // host's metadata: on a remux session the delivered container is the one indexed.
                planBoundaryAxis = PlanBoundaryAxis.forContainer(formatName: dem.containerFormatName)
                planKeyframeAdvanceTicks = dem.indexedKeyframeAdvanceTicks
                let firstKeyframePts = keyframes.sorted().first ?? 0
                self.firstKeyframePts = firstKeyframePts
                let firstKeyframeSeconds = Double(firstKeyframePts) * Double(videoTimeBase.num) / Double(videoTimeBase.den)
                self.firstKeyframeSeconds = firstKeyframeSeconds
                let videoStreamStart = videoStream.pointee.start_time
                let formatStart = dem.formatStartTime
                EngineLog.emit(
                    "[HLSVideoEngine] segment plan: keyframe-aligned, \(keyframes.count) IRAPs → \(plan.count) segments " +
                    "[firstKeyframePts=\(firstKeyframePts) (\(String(format: "%.3f", firstKeyframeSeconds))s) " +
                    "videoStream.start_time=\(videoStreamStart) format.start_time=\(formatStart)us " +
                    "plan[0].startSeconds=\(String(format: "%.3f", plan.first?.startSeconds ?? -1))]",
                    category: .session
                )
            } else {
                // Anchor the uniform plan at the content start so seg 0 is the first real keyframe, not an
                // empty source-0 segment the producer never emits (which strands AVPlayer's seg0 fetch; #64
                // follow-up). Prefer the first indexed keyframe; fall back to the video stream start_time.
                let sorted = keyframes.sorted()
                let streamStart = videoStream.pointee.start_time
                let anchorPts = sorted.first ?? (streamStart != Int64.min ? max(0, streamStart) : 0)
                // #358: a grid finer than the GOP advertises boundaries no keyframe sits on, and the
                // keyframe-gated cutter leaves every one of them without a segment while the playlist
                // still offers it. Measure the spacing instead of assuming the target fits it.
                let anchorSeconds = Double(anchorPts) * Double(videoTimeBase.num) / Double(videoTimeBase.den)
                let spacing: KeyframeSpacing
                let stride: Double
                if transcoder != nil {
                    // The transcode route places its own keyframes, one on every boundary of the
                    // target grid, so the source's spacing says nothing about the plan.
                    spacing = .unknown
                    stride = Self.targetSegmentDuration
                } else if sequentialOriginPinsProducerToZero {
                    // #370: the spacing scan starts with a seek (a silent no-op on the non-seekable
                    // sequential pb) and then consumes up to 30 s of the single byte-0-only
                    // connection; those packets never reach the pump, so the session starts late and
                    // silently drops the archive's first GOP(s). The #358 holes the scan exists to
                    // soften don't bite this path: the append playlist gives zero-duration holes no
                    // URI and its EXTINF is real by construction.
                    spacing = .unknown
                    stride = Self.targetSegmentDuration
                } else {
                    spacing = measureKeyframeSpacing(
                        demuxer: dem,
                        videoStreamIndex: videoIndex,
                        videoTimeBase: videoTimeBase,
                        fromSeconds: anchorSeconds
                    )
                    stride = Self.uniformStrideSeconds(spacing: spacing)
                }
                plan = Self.buildUniformSegmentPlan(
                    videoTimeBase: videoTimeBase,
                    sourceDurationSeconds: durationSeconds,
                    startPts0: anchorPts,
                    strideSeconds: stride
                )
                self.firstKeyframePts = anchorPts
                self.firstKeyframeSeconds = Double(anchorPts) * Double(videoTimeBase.num) / Double(videoTimeBase.den)
                if prewarmFoundNoIndex, let byteSize = dem.resolvedSourceByteSize {
                    unindexedSource = .init(byteSize: byteSize, durationSeconds: durationSeconds)
                }
                // A sparse/clustered index (MPEG-TS / M2TS: no Cues, only what find_stream_info
                // scanned) would otherwise build a multi-thousand-second first segment that
                // the frag_custom muxer buffers whole in RAM (#64). A bunched index (remote MKV whose Cues
                // tail read failed: only open-time keyframes, all within the first few seconds) would build
                // a single whole-file segment AVPlayer loads zero tracks from (#91). Report both witnesses.
                let tb = (videoTimeBase.num > 0 && videoTimeBase.den > 0)
                    ? Double(videoTimeBase.num) / Double(videoTimeBase.den) : 0
                var largestGapSeconds = 0.0
                if tb > 0, sorted.count >= 2 {
                    for i in 1..<sorted.count {
                        let g = Double(sorted[i] - sorted[i - 1]) * tb
                        if g > largestGapSeconds { largestGapSeconds = g }
                    }
                }
                let coverageSeconds = (tb > 0 && sorted.count >= 2)
                    ? Double(sorted[sorted.count - 1] - sorted[0]) * tb : 0
                let reason = transcoder != nil ? "transcode route" : keyframes.count < 2
                    ? "\(keyframes.count) IRAPs in index, need >=2"
                    : "index unusable (\(keyframes.count) IRAPs, coverage=\(String(format: "%.1f", coverageSeconds))s, largestGap=\(String(format: "%.1f", largestGapSeconds))s)"
                let spacingText: String
                if transcoder != nil {
                    spacingText = "transcode route: the encoder puts a keyframe on every boundary"
                } else if sequentialOriginPinsProducerToZero {
                    spacingText = "spacing scan skipped (sequential origin: the scan would consume the non-replayable prefix)"
                } else {
                    switch spacing {
                    case .measured(let s): spacingText = "measured IRAP spacing \(String(format: "%.3f", s))s"
                    case .exceedsBudget(let s): spacingText = "IRAP spacing exceeds the \(String(format: "%.0f", s))s scan budget"
                    case .singleKeyframeInSource: spacingText = "source holds one IRAP, no second to space against"
                    case .unknown: spacingText = "IRAP spacing unknown (no keyframe scanned)"
                    }
                }
                EngineLog.emit(
                    "[HLSVideoEngine] segment plan: uniform stride fallback (\(reason), anchorPts=\(anchorPts), "
                    + "\(spacingText) → stride=\(String(format: "%.3f", stride))s, \(plan.count) segments)",
                    category: .session
                )
            }
        }

        if let transcoder {
            // What the playlists advertise is what the encoder is asked for, plus room for the audio.
            sourceBitrate = Int64(transcoder.configuration.bitRate) + 640_000
        }
        // Resolved before the route (a Dolby Vision Profile 20 source is packaged by it) and before the
        // config record is rebuilt: an MV-HEVC session keeps one SEI the AE#187 canonicalization would
        // drop (`canonicalizeHEVCConfigRecord`).
        let stereo = StereoVideoSignal.resolve(
            presentation: stereoPresentation,
            codecID: codecpar.pointee.codec_id,
            multilayer: (videoStream.pointee.disposition & AV_DISPOSITION_MULTILAYER) != 0,
            containerStereo: StereoVideoSignal.containerStereo(codecpar),
            systemPresentsStereo: stereoOnAnySystem || StereoVideoSignal.systemPresentsStereo
        )

        // 4. Classify DV variant; per-profile policy in `resolveCodecRoute`.
        let route = try resolveCodecRoute(codecpar: codecpar, stereoMultiview: stereo.signal == .multiview)
        let codecTagOverride = route.codecTagOverride
        let videoRange = route.videoRange
        let primaryCodecs = route.primaryCodecs
        let supplementalCodecs = route.supplementalCodecs
        let doviConfig = route.doviConfig
        let convertP7ToProfile81 = route.convertP7ToProfile81
        let dvVariant = route.dvVariant

        let resolution = (Int(codecpar.pointee.width), Int(codecpar.pointee.height))

        // #130: same avg -> r_frame_rate chain the host probe uses. A live MPEG-TS probe often
        // leaves avg_frame_rate unset while the parser still fills r_frame_rate; the master's
        // FRAME-RATE attribute is load-bearing for PQ/HLG variants (AVPlayer filters a
        // VIDEO-RANGE=PQ/HLG EXT-X-STREAM-INF without FRAME-RATE and fails -1002).
        let frameRate: Double? = transcoder.map { $0.configuration.frameRate }
            ?? measuredFrameRate.map { Double($0.num) / Double($0.den) }
            ?? AetherEngine.detectFrameRate(stream: videoStream)
        // HDCP-LEVEL omitted: local loopback has no DRM scope, and emitting TYPE-1 caused
        // AVFoundationErrorDomain -11868 / tracks count=0 when the HDMI link's HDCP 2.2
        // negotiation state didn't match (Vincent test 2026-05-26, HDR10 panel).
        let hdcpLevel: String? = nil

        // 5. Normalize the HEVC / H.264 config record shipped in init.mp4 (H.264 only takes a), #938):
        //    a) numOfArrays=0 (DV P5 MP4 encoders shipping VPS/SPS/PPS per-IRAP, #19 Wandering Earth 2):
        //       rebuild the hvcC from in-band parameter sets, else the dvh1 sample entry fails CME -4.
        //    b) numOfArrays>0 but carrying non-parameter-set arrays (libx265's user-data SEI_PREFIX, AE#187):
        //       strip everything but VPS/SPS/PPS. Apple TV hardware rejects an hvcC with an SEI array
        //       (tracks count=0 / -12848); macOS + the tvOS Simulator tolerate it, so it is device-only.
        //    c) Annex-B extradata (#365): a Matroska remux whose CodecPrivate is Annex B, or one with
        //       none at all where libavformat synthesised it from in-band parameter sets. The mp4
        //       muxer reads that as "the bitstream is Annex B too" and rewrites every sample; when the
        //       packets are in fact length-prefixed it empties them. Measured on packets, then the
        //       record is converted so the muxer's own test comes out right.
        // The transcode route's record and samples come from the encoder: a length-prefixed record
        // and 4-byte length-prefixed samples, nothing to measure on the source's packets or repair.
        let framingNormalization = transcoder != nil
            ? VideoFramingNormalization(extradataOverride: nil, measuredFraming: .lengthPrefixed(size: 4))
            : normalizeVideoFraming(
                demuxer: dem,
                videoStreamIndex: videoIndex,
                codecpar: codecpar,
                isLive: isLiveSession
            )
        let measuredVideoNALFraming = framingNormalization.measuredFraming

        let videoExtradataOverride: [UInt8]?
        if let normalized = framingNormalization.extradataOverride {
            videoExtradataOverride = normalized
        } else if transcoder != nil {
            videoExtradataOverride = nil
        } else if let rebuilt = rebuildHEVCExtradataWithInBandParameterSets(
            demuxer: dem,
            videoStreamIndex: videoIndex,
            codecpar: codecpar,
            rewindBeforeScan: !isLiveSession
        ) {
            videoExtradataOverride = rebuilt
            EngineLog.emit(
                "[HLSVideoEngine] rebuilt hvcC with in-band parameter sets: "
                + "\(codecpar.pointee.extradata_size) B → \(rebuilt.count) B",
                category: .session
            )
        } else if let rebuilt = rebuildH264ExtradataWithInBandParameterSets(
            demuxer: dem,
            videoStreamIndex: videoIndex,
            codecpar: codecpar,
            rewindBeforeScan: !isLiveSession
        ) {
            videoExtradataOverride = rebuilt
            EngineLog.emit(
                "[HLSVideoEngine] rebuilt avcC with in-band parameter sets: "
                + "\(codecpar.pointee.extradata_size) B → \(rebuilt.count) B (#938)",
                category: .session
            )
        } else if codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
                  let ed = codecpar.pointee.extradata,
                  case let source = Array(UnsafeBufferPointer(start: ed, count: Int(codecpar.pointee.extradata_size))),
                  let canonical = Self.canonicalizeHEVCConfigRecord(
                      source, keepingSEIPayloadTypes: stereo.signal == .multiview
                          ? [Self.stereoReferenceDisplaysSEIPayloadType] : []) {
            videoExtradataOverride = canonical
            EngineLog.emit(
                "[HLSVideoEngine] canonicalized hvcC (stripped non-parameter-set NAL arrays): "
                + "\(source.count) B → \(canonical.count) B (AE#187)",
                category: .session
            )
        } else {
            videoExtradataOverride = nil
        }

        // Fold degenerate sub-frame segments and resolve the initial producer anchor BEFORE step 6
        // so a resume start (`initialProducerBaseIndex > 0`) can skip the redundant seek back to 0.
        // The windows are sized on the plan as cut: a folded tail is a keyframe-cluster leftover, and
        // on a short source it would shrink the scale (`VODSegmentDurationTests`).
        let windowScale = plannedVODCut.windowScale(plan: plan)
        (plan, planKeyframeReachTicks) = Self.finalizedPlan(
            plan, minDurationSeconds: plannedVODCut.shortSegmentFloorSeconds,
            keyframeAdvance: planKeyframeAdvanceTicks, keyframes: Array(keyframeBytePositions.keys))
        self.segmentPlan = plan
        indexedKeyframePts = Array(keyframeBytePositions.keys)
        if !keyframeBytePositions.isEmpty {
            sourcePeakBitrate = Self.peakSegmentBitrate(plan: plan, keyframeBytePositions: keyframeBytePositions)
            EngineLog.emit(
                "[HLSVideoEngine] peak segment bitrate: "
                + (sourcePeakBitrate.map { "\($0) bps (source average \(sourceBitrate) bps)" }
                   ?? "not measurable from the index byte positions"),
                category: .session
            )
        }

        // #93 residual: anchor the FIRST producer at the session's start position instead of seg0.
        // A resume start otherwise produces seg0 (torn down and discarded seconds later when
        // AVPlayer's initial seek fetches the resume segment), restarts, and the fetch/restart race
        // can 404 the item into a host reload (device: double spinner). The baseIndex > 0 anchor is
        // the battle-tested restart path (gate at plan[base].startPts, tfdt continuity per 4.9.1).
        if !isLiveSession, let startSeconds = initialStartSeconds, startSeconds > 0 {
            // A sequential origin cannot honour a resume anchor: the first producer would read
            // from byte 0 (the only addressable offset) while labelling those bytes segment
            // idx > 0, and the append playlist (which requires reports contiguous from 0)
            // would drop every one of them and serve an empty asset. Produce from 0 and say so;
            // seeking into an archive means re-requesting it with a shifted start timestamp.
            if sequentialOriginPinsProducerToZero {
                EngineLog.emit(
                    "[HLSVideoEngine] sequential origin ignores startPosition="
                    + "\(String(format: "%.2f", startSeconds))s: only byte 0 is addressable, "
                    + "producing from the beginning",
                    category: .session
                )
            } else {
                let served = Self.servedPlaylistSegment(in: segmentPlan, forPlaylistTime: startSeconds)
                initialProducerBaseIndex = served.index
                if segmentPlan.indices.contains(initialProducerBaseIndex) {
                    let snapped = Self.resumeSnapStart(
                        startSeconds, segmentStart: served.startSeconds,
                        maxBackSeconds: resumeSnapBackSeconds,
                        boundariesAreKeyframes: planBoundariesClaimRandomAccess)
                    if snapped != startSeconds {
                        resolvedInitialStartSeconds = snapped
                        subtitleStreamStartSeconds = min(subtitleStreamStartSeconds, snapped)
                        EngineLog.emit(
                            "[HLSVideoEngine] resume snapped to the segment keyframe at "
                            + "\(String(format: "%.3f", snapped))s from \(String(format: "%.3f", startSeconds))s",
                            category: .session)
                    }
                }
                EngineLog.emit(
                    "[HLSVideoEngine] initial producer anchored at idx=\(initialProducerBaseIndex) "
                    + "(startPosition=\(String(format: "%.2f", startSeconds))s)",
                    category: .session
                )
            }
        }

        // 6. Reset demuxer cursor to 0 (the cue prewarm moved it to the index). Skipped for live
        //    (no prewarm, forward-only feed), for a forward-only VOD source, and for a resume start
        //    (`initialProducerBaseIndex > 0`) where step 8 (or the audio verdict) seeks directly to
        //    the resume anchor and no head-packet scan below needs byte 0.
        if !isLiveSession {
            if dem.isSourceSeekable, initialProducerBaseIndex == 0 { dem.seek(to: 0) }
            dem.endIndexPass()      // AE#585: the next read that lands outside a span is playback's
            // The prewarm left the streaming connection at the index, so playback's first miss past the
            // retained head was a 4 MB detour block, which on a one-request origin waited its full
            // 4 s budget for the slot that connection held (first frame 11 s on a 1080p MKV). Playback
            // starts here: the first miss anchors the connection, as a restart's does (AE#782).
            if dem.isSourceSeekable { dem.notePlaybackRepositioned() }
        }
        demuxerAtInitialProducerStart = false

        // volumeAvailableCapacityForImportantUsage is unavailable on tvOS; the plain capacity key
        // exists on every platform and is close enough for the quarter-of-free-space clamp.
        #if os(tvOS)
        let measuredAvailableBytes = (try? URL(fileURLWithPath: NSTemporaryDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity.map(Int64.init)
        #else
        let measuredAvailableBytes = (try? URL(fileURLWithPath: NSTemporaryDirectory())
            .resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage
        #endif
        let availableBytes = measuredAvailableBytes.map { $0 + Int64(parkedCandidate?.totalBytes ?? 0) }
        // `windowScale` came from the cut plan above. Read by the cache below and by every producer,
        // which have to agree (see `forwardWindowSegments`).
        restartLock.lock()
        forwardWindowSegments = Self.clampedForwardWindow(requestedForwardBufferSegments, scale: windowScale)
        backwardWindowSegments = Self.scaledSegments(SegmentCache.defaultBackwardWindow, by: windowScale)
        iFrameWindowSegments = Self.scaledSegments(KeyframeStillLadder.iFrameWindowSegments, by: windowScale)
        restartLock.unlock()
        let minAheadSegments = Self.scaledSegments(PrefetchDiskBudget.minAheadSegments, by: windowScale)
        if plannedVODCut != .standard {
            EngineLog.emit(
                "[HLSVideoEngine] VOD cut target \(String(format: "%.2f", plannedVODCut.targetSeconds))s: "
                + "\(plan.count) segments, window -\(backwardWindowSegments)/+\(forwardWindowSegments)",
                category: .session
            )
        }
        let capRelaxed = Self.retentionCapRelaxed(
            forwardWindowSegments: Int((Double(forwardWindowSegments) / windowScale).rounded(.up)))
        // Size the custom byte ceiling against capacity left by other running sessions.
        var resolvedBudget: SessionCacheBudgetResolution?
        let claim = RetentionClaims.shared.claim(volumeAvailableBytes: availableBytes) { remaining in
            let budget = Self.resolveSessionCacheBudget(
                requestedBytes: isLiveSession ? nil : requestedSessionCacheBudgetBytes,
                volumeAvailableBytes: remaining,
                capRelaxed: capRelaxed)
            resolvedBudget = budget
            return budget.enforcedBytes
        }
        let budget = resolvedBudget ?? Self.resolveSessionCacheBudget(
            requestedBytes: nil, volumeAvailableBytes: availableBytes, capRelaxed: capRelaxed)
        let retentionBudget = claim.bytes
        let storeDiskLink = SourceByteStoreDiskLink.Slot()
        let segmentCache = SegmentCache(
            forwardWindow: forwardWindowSegments,
            backwardWindow: backwardWindowSegments,
            minAheadSegments: minAheadSegments,
            retentionBudgetBytes: retentionBudget,
            hardDiskLimitBytes: isLiveSession ? nil : sessionCacheHardLimitBytes,
            freeDiskReserveBytes: sessionCacheFreeReserveBytes,
            nativeLiveDVRPolicy: isLiveSession ? nativeLiveDVRPolicy : nil,
            onResidentSetChanged: { [weak self] in
                storeDiskLink.value?.refresh()
                self?.noteResidentSetChanged()
            }
        )
        // Shared source bytes: the store's disk tier lives in this cache's folder, on what
        // the segments leave of the retention budget. Not for live: its window moves.
        // Only the segment writer participates in hard admission and free-space checks.
        // Keep source bytes in memory when either protection is requested.
        if !isLiveSession, sessionCacheHardLimitBytes == nil, sessionCacheFreeReserveBytes == 0,
           let byteStore = openProfile.sourceByteStore, byteStore.isEnabled {
            storeDiskLink.value = SourceByteStoreDiskLink(store: byteStore, cache: segmentCache,
                                                          budgetBytes: retentionBudget)
        }
        claim.track { [weak segmentCache] in (segmentCache?.totalBytes ?? 0) + (storeDiskLink.value?.diskBytes ?? 0) }
        restartLock.lock()
        self.retentionBudgetBytes = retentionBudget
        self.sessionCacheVolumeSafetyLimitBytes = budget.volumeSafetyLimitBytes
        self.sessionCacheBaseEffectiveBytes = min(retentionBudget, budget.baseEffectiveBytes)
        self.retentionClaim = claim
        self.storeDiskLink = storeDiskLink.value
        self.cache = segmentCache
        restartLock.unlock()
        onSessionCacheStatusChanged?(sessionCacheStatus())
        let requestedBudgetDescription = budget.requestedBytes
            .map { "\($0 / (1 << 20)) MiB" } ?? "automatic"
        EngineLog.emit(
            "[HLSVideoEngine] segment retention budget: requested=\(requestedBudgetDescription) "
            + "effective=\(retentionBudget / (1 << 20)) MiB "
            + "(volumeAvailable=\(availableBytes.map { "\($0 / (1 << 20)) MiB" } ?? "unknown"), "
            + "forwardWindow=\(forwardWindowSegments) seg"
            + (capRelaxed ? ", opt-in prefetch: default cap relaxed" : "")
            + (claim.heldBackBytes > 0
                ? ", \(claim.heldBackBytes / (1 << 20)) MiB held back for other sessions" : "") + ")",
            category: .session
        )

        // DV P5 MP4 encoders can omit the HEVC SPS VUI and `colr` atom (#19 Wandering Earth 2 WEB-DL):
        // color_trc/primaries/space all unspecified, so AVPlayer's DV decoder won't engage on the dvh1
        // sample entry (MKV reads Colour element directly into codecpar; MP4 demuxer has no fallback).
        // Forcing the canonical IPT-PQ-c2 tuple writes `colr nclx` so AVPlayer sees the PQ signal.
        // Primaries/transfer/matrix are spec-fixed for P5, so this is a repair. Range is preserved if
        // already signaled (full-range P5 is legal, #20); unspecified defaults to limited.
        // The AE#455 P8.1-as-P5 route needs the same guarantee for the same reason, and lands on the
        // same tuple: an HDR10 base layer is BT.2020 / PQ / BT.2020-NCL by definition.
        // Keyed on the sample entry the route chose, not on the variant: a Profile 5 record served as
        // its base layer (`dolbyVisionHandling = .baseLayerOnly`) is plain hvc1 whose VUI the muxer
        // stream-copies as it stands.
        // A record the engine synthesized from the RPU (AE#recordless) needs the repair most of all:
        // its gate IS an unspecified VUI, which is the signal shape #19 was reported on, and a source
        // is the same bytes whether the container recorded its profile or not. Measured on one
        // bitstream in two containers, Dolby's P5 asset with and without its `dvcC`: with the record
        // `init.mp4` is 883 B carrying `colr nclx` 9 / 16 / 9 full range, without it and without this
        // override 864 B and no `colr` at all, which would be two deliveries of one picture.
        let colorOverride: MP4SegmentMuxer.ColorOverride?
        if codecTagOverride == "dvh1" {
            let sourceRange = codecpar.pointee.color_range
            colorOverride = MP4SegmentMuxer.ColorOverride(
                primaries: AVCOL_PRI_BT2020,
                trc: AVCOL_TRC_SMPTE2084,
                space: AVCOL_SPC_BT2020_NCL,
                range: sourceRange == AVCOL_RANGE_UNSPECIFIED
                    ? AVCOL_RANGE_MPEG
                    : sourceRange
            )
        } else if let transfer = route.recordTransfer {
            // The playlist says what the record says, so `colr` has to say it too: on the media playlist,
            // which carries no VIDEO-RANGE, it is all AVPlayer has to go by. 1 and 4 are BT.2020 by definition.
            colorOverride = MP4SegmentMuxer.ColorOverride(
                primaries: AVCOL_PRI_BT2020, trc: transfer, space: AVCOL_SPC_BT2020_NCL,
                range: codecpar.pointee.color_range)
        } else {
            colorOverride = nil
        }
        // Deep-copy codecpar so configs outlive the demuxer (live reopen closes it; see OwnedCodecParameters).
        guard let ownedVideoParams = OwnedCodecParameters(copying: codecpar) else {
            throw HLSVideoEngineError.openFailed(reason: "codecpar copy failed")
        }
        ownedCodecParams.append(ownedVideoParams)
        // movenc writes `pasp` from the output codecpar alone, and a container-declared ratio never
        // reaches codecpar: Matroska's DisplayWidth quotient and MP4's own `pasp` land on AVStream
        // (matroskadec.c / mov.c), which is where a DVD remuxed to MKV carries its anamorphic ratio.
        // Without this the loopback item presented such a source at its coded shape, 720x576 for a
        // 1024x576 picture, and every consumer downstream of AVPlayer inherited the wrong rectangle.
        // Resolved through the same policy the two decoders run, so a ratio the software path
        // disbelieves (#290) is not one the native path stretches to.
        let declaredSAR = PixelAspectPolicy.declaredPixelAspect(
            bitstream: sourceCodecpar.pointee.sample_aspect_ratio,
            container: videoStream.pointee.sample_aspect_ratio,
            width: codecpar.pointee.width,
            height: codecpar.pointee.height
        )
        ownedVideoParams.ptr.pointee.sample_aspect_ratio = declaredSAR ?? AVRational(num: 0, den: 1)
        if let declaredSAR {
            EngineLog.emit(
                "[HLSVideoEngine] SAR \(declaredSAR.num):\(declaredSAR.den) on "
                + "\(codecpar.pointee.width)x\(codecpar.pointee.height) into the fMP4 sample entry "
                + "(bitstream=\(codecpar.pointee.sample_aspect_ratio.num):"
                + "\(codecpar.pointee.sample_aspect_ratio.den) "
                + "container=\(videoStream.pointee.sample_aspect_ratio.num):"
                + "\(videoStream.pointee.sample_aspect_ratio.den))",
                category: .session
            )
        }
        // Audit BIT-104: one framing verdict for the session, seeded only by a measurement (#365).
        // The extradata-derived framing is a claim, not a measurement.
        var framingMeasuredLengthPrefixed = false
        if case .lengthPrefixed? = measuredVideoNALFraming { framingMeasuredLengthPrefixed = true }
        stereoSignal = stereo.signal
        servesComposableDolbyVisionRecord = Self.servesComposableDolbyVisionRecord(
            doviConfig: doviConfig, dvVariant: dvVariant)
        if stereo.signal != nil || stereoPresentation != .automatic
            || StereoVideoSignal.containerStereo(codecpar) != nil
            || (videoStream.pointee.disposition & AV_DISPOSITION_MULTILAYER) != 0 {
            EngineLog.emit("[HLSVideoEngine] stereo: \(stereo.reason)", category: .session)
        }
        // AE#886: built from stream fields only, so every producer of the session (and every init it
        // writes) agrees on the time base. A Matroska track with DefaultDuration probes its rate exactly.
        let frameGrid: CFRFrameGrid? = isLiveSession ? nil : CFRFrameGrid.make(
            sourceTimeBase: videoTimeBase,
            // Deinterlaced fields come out at twice the stream's rate, on timestamps the stream's
            // rate has no grid for; a 90 kHz transport stream, where interlace lives, needs none.
            // Whenever the deinterlacer can double the rate, not only where the stream declares
            // interlace: frames flagged interlaced in a stream that says progressive double too.
            frameRate: transcoder != nil && VideoTranscoder.Configuration.deinterlaceMayDoubleRate(transcodeDeinterlace)
                ? AVRational(num: 0, den: 1)
                : measuredFrameRate ?? (videoStream.pointee.avg_frame_rate.num > 0
                ? videoStream.pointee.avg_frame_rate : videoStream.pointee.r_frame_rate),
            startPts: videoStream.pointee.start_time
        )
        if let frameGrid {
            EngineLog.emit(
                "[HLSVideoEngine] AE#886 frame grid: source TB \(videoTimeBase.num)/\(videoTimeBase.den) "
                + "is coarser than the frame, muxing on 1/\(frameGrid.outputTimeBase.den) "
                + "(\(frameGrid.frameTicks) ticks a frame, origin \(frameGrid.originPts))",
                category: .session
            )
        }
        let videoConfig = HLSSegmentProducer.StreamConfig(
            codecpar: UnsafePointer(ownedVideoParams.ptr),
            timeBase: videoTimeBase,
            codecTagOverride: codecTagOverride,
            doviConfig: doviConfig,
            convertP7ToProfile81: convertP7ToProfile81,
            hdr10PlusDolbyVision: hdr10PlusDolbyVision?.conversion,
            colorOverride: colorOverride,
            extradataOverride: videoExtradataOverride,
            nalFramingOverride: measuredVideoNALFraming,
            convertsAnnexBSamples: framingNormalization.convertsAnnexBSamples,
            nalFramingLatch: NALFramingLatch(confirmed: framingMeasuredLengthPrefixed),
            stereo: stereo.signal,
            // VOD only: a live init can be rebuilt mid-session from bare parameter sets (#133, a
            // same-PID SPS change) that carry no colour or crop, so the HDR gate could not hold there.
            declaredPictureArea: isLiveSession ? nil : declaredPictureArea,
            frameGrid: frameGrid,
            pulldownLatch: transcoder != nil ? nil : pulldownLatch,
            transcoder: transcoder
        )
        self.videoStreamIndex = videoIndex
        self.savedVideoConfig = videoConfig
        let aperture = Self.declaredCleanAperture(for: videoConfig)
        declaredCleanApertureBox.withLock { $0 = aperture }
        adoptParkedSegmentsIfPlanMatches(plan: plan, cache: segmentCache)
        // AE#1127: after the adoption, which replaces the store's contents wholesale.
        subtitlePacketStore.seedHeaderEvents(from: dem.subtitleTrackInfos())

        // Fallback duration from avg_frame_rate for MKVs that drop TrackEntry DefaultDuration
        // (HandBrake/web-rip pipelines). Without it, trun.last.duration=0 and AVPlayer parks on
        // WaitingToMinimizeStallsReason. 25 fps / 1 ms TB = 40 ticks; 23.976 fps = 41 ticks.
        let videoFallbackDuration: Int64 = {
            let avgFR = videoStream.pointee.avg_frame_rate
            guard avgFR.num > 0 && avgFR.den > 0,
                  videoTimeBase.num > 0, videoTimeBase.den > 0 else {
                return 40 // 25 fps / 1 ms TB defensive default
            }
            let num = Int64(avgFR.den) * Int64(videoTimeBase.den)
            let den = Int64(avgFR.num) * Int64(videoTimeBase.num)
            return max(1, num / den)
        }()
        self.videoFallbackDurationPts = videoFallbackDuration

        // 6a-pre. Open a side demuxer for demuxed-audio live HLS ingest (separate rendition
        //     playlist). Companion classifies its first segment to select the
        //     format hint ("mpegts", "mp4", or the packed codec).
        //
        //     The rendition wins over audio muxed into the variant: a STREAM-INF that names an AUDIO
        //     group with a URI plays that rendition (RFC 8216 4.3.4.1.1), and AVPlayer does the same.
        //     Pluto TV is why it matters: its programme segments carry their own audio, its stitched
        //     ad segments are video only, and the ad's sound exists in the rendition alone. Bound to
        //     the muxed track, every segment of an ad break was cut silent.
        //
        //     Without muxed audio a companion failure fails the load so the host falls back to
        //     server-muxed. With it the session keeps the muxed track, which is what it played before.
        let audioDem: Demuxer
        if isLiveSession, let companion = companionAudioReader {
            let muxedFallback = (dem.audioStreamIndex >= 0 || dem.firstAudioStreamIndexByType >= 0) ? dem : nil
            do {
                audioDem = try openCompanionAudio(companion)
            } catch let error as HLSVideoEngineError {
                companion.close()
                guard let muxedFallback else { throw error }
                let fallbackStream = muxedFallback.audioStreamIndex >= 0
                    ? muxedFallback.audioStreamIndex
                    : muxedFallback.firstAudioStreamIndexByType
                EngineLog.emit(
                    "[HLSVideoEngine] demuxed-audio companion unusable (\(error)); keeping the audio "
                    + "muxed into the variant (stream \(fallbackStream))",
                    category: .session)
                audioDem = muxedFallback
            }
        } else {
            audioDem = dem
        }

        // 6a. Audio routing: stream-copy (common case: ec-3/Atmos JOC) → FLAC bridge (EINVAL on
        //     EAC3-from-MKV without dec3) → video-only. Override validated; stale index logs + falls back.
        var autoAudioStreamIndex = audioDem.audioStreamIndex
        // av_find_best_stream skips streams with empty codecpar (live TS probe bails early, -1381258232).
        // Fall back to first audio-type stream so the AAC repair below is reachable.
        if autoAudioStreamIndex < 0, isLiveSession {
            let byType = audioDem.firstAudioStreamIndexByType
            if byType >= 0 {
                EngineLog.emit(
                    "[HLSVideoEngine] audio: av_find_best_stream found no usable audio "
                    + "(live probe left empty codecpar?); falling back to first "
                    + "audio-type stream \(byType)",
                    category: .session
                )
                autoAudioStreamIndex = byType
            }
        }
        let audioStreamIndex: Int32
        if let override = audioSourceStreamIndexOverride {
            if Self.isAudioStream(demuxer: audioDem, index: override) {
                audioStreamIndex = override
                EngineLog.emit(
                    "[HLSVideoEngine] audio: override accepted, sourceStreamIndex=\(override) (auto would have picked \(autoAudioStreamIndex))",
                    category: .session
                )
            } else {
                EngineLog.emit(
                    "[HLSVideoEngine] audio: override sourceStreamIndex=\(override) invalid (not an audio stream), falling back to auto=\(autoAudioStreamIndex)",
                    category: .session
                )
                audioStreamIndex = autoAudioStreamIndex
            }
        } else {
            audioStreamIndex = autoAudioStreamIndex
        }
        var streamCopyAudio: HLSSegmentProducer.AudioConfig?
        var bridgePreferred = false
        var audioHLSCodecs: String?
        // AE#458: resolved once here so the stream-copy config and the bridge cascade below label the
        // track identically; both end up in the same fMP4 mdhd.
        let audioLanguage = AudioLanguageMap.iso639_2T(
            forSourceLanguage: audioStreamIndex >= 0
                ? audioDem.audioTrackInfos().first(where: { $0.id == Int(audioStreamIndex) })?.language
                : nil
        )

        if audioStreamIndex >= 0, let audioStream = audioDem.stream(at: audioStreamIndex) {
            let codecID = audioStream.pointee.codecpar.pointee.codec_id
            applyLiveEmptyAACDefaultIfNeeded(audioDem, streamIndex: audioStreamIndex)
            resolveUnlabelledTrueHDAtmos(
                audioStream: audioStream, audioDemuxer: audioDem, streamIndex: audioStreamIndex)
            let compat = AudioCodecCompat.from(codecID)
            // HE-AAC needs bridging only when there is no ASC (live ADTS/MPEG-TS): synthesized ASC
            // would declare LC at the SBR output rate, decoded as garbage by AudioToolbox (-11821).
            // Movie containers already carry a correct ASC so stream-copy works (AetherEngine#33).
            let acpForHE = audioStream.pointee.codecpar.pointee
            let hasASC = acpForHE.extradata != nil && acpForHE.extradata_size > 0
            let isHEAAC = acpForHE.codec_id == AV_CODEC_ID_AAC
                && Self.aacRequiresBridge(
                    profile: acpForHE.profile,
                    frameSize: acpForHE.frame_size,
                    hasASC: hasASC
                )
            // AE#764: CoreMedia refuses a FLAC min_blocksize under 192 and hangs on frames smaller than the
            // field claims, so a stream with small blocks cannot be copied, only decoded.
            let flacBlocksTooSmall = compat == .flac
                && FLACStreamInfo.coreMediaRejectsStreamCopy(UnsafePointer(audioStream.pointee.codecpar))
            // AE#1465. Peeked where the demuxer stands, before a resume seeks: the whole track is built one
            // way, and the probe has usually read these packets already.
            let eac3Blocks = codecID == AV_CODEC_ID_EAC3
                ? EAC3ShortFrames.firstFrameBlocks(
                    demuxer: audioDem, streamIndex: audioStreamIndex, isLive: isLiveSession) : nil
            if codecID == AV_CODEC_ID_EAC3, eac3Blocks == nil {
                EngineLog.emit(
                    "[HLSVideoEngine] audio: no E-AC-3 syncframe near the start, block count unknown (AE#1465)",
                    category: .session
                )
            }
            if let eac3Blocks, eac3Blocks < 6 {
                bridgePreferred = true
                EngineLog.emit(
                    "[HLSVideoEngine] audio: E-AC-3 with \(eac3Blocks) blocks per syncframe, which CoreMedia "
                    + "refuses in fMP4, bridging instead of stream-copy (AE#1465)",
                    category: .session
                )
            } else if flacBlocksTooSmall {
                bridgePreferred = true
                let sizes = FLACStreamInfo.blockSizes(UnsafePointer(audioStream.pointee.codecpar))
                EngineLog.emit(
                    "[HLSVideoEngine] audio: FLAC STREAMINFO min_blocksize=\(sizes?.min ?? 0) "
                    + "max_blocksize=\(sizes?.max ?? 0) is below CoreMedia's floor of "
                    + "\(FLACStreamInfo.coreMediaMinimumBlockSize), bridging instead of stream-copy",
                    category: .session
                )
            } else if Self.flacNeedsRelabel(audioStream.pointee.codecpar) {
                // AE#1120: CoreMedia reads no layout from a FLAC sample entry and assumes the default.
                bridgePreferred = true
                EngineLog.emit(
                    "[HLSVideoEngine] audio: FLAC layout "
                    + "\(Demuxer.channelLayoutDescription(&audioStream.pointee.codecpar.pointee.ch_layout) ?? "?") "
                    + "is not the default for \(acpForHE.ch_layout.nb_channels) channels and an fMP4 FLAC track "
                    + "cannot label it; serving it as PCM instead of stream-copy",
                    category: .session
                )
            } else if AACAudioSpecificConfig.coreMediaRejects(UnsafePointer(audioStream.pointee.codecpar)) {
                // AE#1047: CoreMedia refuses an esds whose layout lives in a PCE.
                bridgePreferred = true
                EngineLog.emit(
                    "[HLSVideoEngine] audio: AAC config declares channelConfiguration=0 (layout in a PCE), "
                    + "which CoreMedia refuses; bridging \(acpForHE.ch_layout.nb_channels) ch instead of stream-copy",
                    category: .session
                )
            } else if compat.requiresBridge || isHEAAC {
                bridgePreferred = true
                EngineLog.emit(
                    isHEAAC
                        ? "[HLSVideoEngine] audio: HE-AAC (profile=\(acpForHE.profile) frameSize=\(acpForHE.frame_size)), ADTS stream-copy would mis-signal SBR, bridging instead"
                        : "[HLSVideoEngine] audio: codec=\(compat) (bridge required), decoding + "
                          + (Self.spatialRenderingLayout(
                                rendering: objectAudioRendering(for: acpForHE.codec_id), codecID: acpForHE.codec_id,
                                profile: acpForHE.profile, sampleRate: acpForHE.sample_rate)
                             .map { layout in
                                 Self.objectAudioSource(codecID: acpForHE.codec_id, profile: acpForHE.profile) == .trueHDAtmos
                                     ? "Atmos object render into \(layout.rawValue), APAC"
                                     : "DTS:X render into \(layout.rawValue) if its first frame decodes as DTS:X, APAC"
                             }
                             ?? Self.encoderLabel(AudioBridge.bridgeEncoder(
                                for: audioBridgeMode,
                                sourceChannels: acpForHE.ch_layout.nb_channels,
                                flacCarriesLayout: FLACChannelLabels.carries(
                                    &audioStream.pointee.codecpar.pointee.ch_layout))).uppercased())
                          + " re-encode",
                    category: .session
                )
            } else if compat != .unsupported {
                // ADTS-AAC from MPEG-TS has no ASC in extradata, so mp4a/esds can't be built
                // (EINVAL/"Could not find tag for codec aac"). Synthesize ASC + clear TS codec_tag;
                // pump strips per-frame ADTS headers.
                let stripAdts = Self.prepareAACForFMP4(audioStream.pointee.codecpar)
                if stripAdts {
                    EngineLog.emit(
                        "[HLSVideoEngine] audio: AAC/ADTS from TS, synthesised ASC + stripping ADTS for fMP4 stream-copy (no FLAC bridge)",
                        category: .session
                    )
                }
                // Deep-copy AFTER prepareAACForFMP4 so the synthesized ASC is included.
                guard let ownedAudioParams = OwnedCodecParameters(copying: audioStream.pointee.codecpar) else {
                    throw HLSVideoEngineError.openFailed(reason: "audio codecpar copy failed")
                }
                ownedCodecParams.append(ownedAudioParams)
                streamCopyAudio = HLSSegmentProducer.AudioConfig(
                    codecpar: UnsafePointer(ownedAudioParams.ptr),
                    timeBase: audioStream.pointee.time_base,
                    sourceStreamIndex: audioStreamIndex,
                    inputTimeBase: audioStream.pointee.time_base,
                    sourceTimeBase: audioStream.pointee.time_base,
                    bridge: nil,
                    stripAacAdts: stripAdts,
                    language: audioLanguage,
                    statesAACPriming: AACPrimingEditList.sourceStatesPriming(
                        audioStream, containerFormatName: audioDem.containerFormatName)
                )
                // Audio fallback duration from codec-fixed frame sizes (AC3/EAC3=1536, AAC=1024).
                let acp = audioStream.pointee.codecpar.pointee
                let sampleRate = Int64(acp.sample_rate)
                let frameSamples: Int64 = {
                    if acp.frame_size > 0 { return Int64(acp.frame_size) }
                    if let declared = FLACStreamInfo.fixedBlockSize(UnsafePointer(audioStream.pointee.codecpar)) {
                        return declared
                    }
                    switch acp.codec_id {
                    case AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3: return 1536
                    case AV_CODEC_ID_AAC: return 1024
                    case AV_CODEC_ID_MP3: return 1152
                    case AV_CODEC_ID_FLAC, AV_CODEC_ID_ALAC: return 4096
                    default: return 1024
                    }
                }()
                let audioTb = audioStream.pointee.time_base
                self.audioFallbackDurationPts = {
                    guard sampleRate > 0, audioTb.num > 0, audioTb.den > 0 else { return 1 }
                    let num = frameSamples * Int64(audioTb.den)
                    let den = sampleRate * Int64(audioTb.num)
                    return max(1, num / den)
                }()
                // Always `ec-3` per RFC 6381 (never `ec+3`: tvOS 26.5 enforces strict RFC 6381,
                // same as iOS; `ec+3` produced -11848/-15517, Vincent test 2026-05-26). JOC/Atmos
                // signaling lives in the per-segment `dec3` box, not the CODECS string (#34).
                // The only EAC3 case that can't stream-copy is EAC3-from-MKV without dec3 extradata;
                // `probeWriteHeader` in buildProducerWithAudioCascade catches and bridges that.
                let isJOC = compat == .eac3 && acp.profile == 30
                audioIsAtmosStreamCopy = isJOC
                audioHLSCodecs = compat.hlsCodecsString
                EngineLog.emit(
                    "[HLSVideoEngine] audio: codec=\(compat) → stream-copy as `\(audioHLSCodecs ?? "?")` "
                    + "\(isJOC ? "[JOC=Atmos] " : "")"
                    + "(fallback duration=\(audioFallbackDurationPts) in audioTb \(audioTb.num)/\(audioTb.den))",
                    category: .session
                )
            } else {
                // Not video-only, and the line used to say so. The bridge cascade below asks for a
                // decoder by id, not for a routing-table entry, so a codec the table does not name
                // still gets sound as long as the FFmpeg build carries its decoder (measured
                // 2026-09-10 on Nellymoser-in-FLV before its table entry existed: this line, then a
                // NELLYMOSER -> FLAC bridge and a session with audio). What the missing entry costs
                // is the stream-copy decision, which is why the next thing that happens is a bridge.
                // The genuinely silent case is one line further down: no decoder in the build at
                // all, which the cascade reports as `falling back to SILENT video-only`.
                EngineLog.emit(
                    "[HLSVideoEngine] audio: codec id=\(codecID.rawValue) is not in the routing table, "
                    + "no stream-copy decision to make; the bridge cascade decides whether it plays",
                    category: .session
                )
            }
        }

        // 6a-post. Packed side audio: one codec frame in the side stream's TB. Computed after the
        //     codec repair above so frame_size/sample_rate are fully filled in.
        if packedSideAudioStartPts != nil, audioStreamIndex >= 0,
           let sideStream = audioDem.stream(at: audioStreamIndex) {
            let acp = sideStream.pointee.codecpar.pointee
            let packedCodec: PackedAudioCodec = switch acp.codec_id {
            case AV_CODEC_ID_AC3: .ac3
            case AV_CODEC_ID_EAC3: .eac3
            default: .aac
            }
            let samples = acp.frame_size > 0 ? Int64(acp.frame_size) : packedCodec.samplesPerFrame
            packedSideAudioSampleRate = acp.sample_rate
            let rate = acp.sample_rate > 0 ? Int64(acp.sample_rate) : 48000
            let tb = sideStream.pointee.time_base
            packedSideAudioFallbackDurationPts = (tb.num > 0 && tb.den > 0)
                ? max(1, samples * Int64(tb.den) / (rate * Int64(tb.num)))
                : 1
        }

        // #15: native subtitles requested but no host pre-populated the cue stores (the `aetherctl serve
        // --native-subs` path). Auto-attach one store per non-bitmap text track BEFORE the producer is
        // built: the producer's init applies the demuxer discard set, and the subtitle tap streams must
        // be in it (Sodalite#32; a post-init arm only ever saw open-time queued packets). The host's
        // full-session path sets these before start() (AetherEngine+Loading), so the isEmpty guard makes
        // this a no-op there. makeProducer threads the stores + tap onto the producer.
        if enableNativeSubtitleTrackForSession && nativeSubtitleCueStoresForSession.isEmpty {
            let textTracks = dem.subtitleTrackInfos().filter { !AetherEngine.isBitmapSubtitleCodec($0.codec) }
            if !textTracks.isEmpty {
                nativeSubtitleCueStoresForSession = textTracks.map { _ in NativeSubtitleCueStore() }
                nativeSubtitleLanguagesForSession = textTracks.map { $0.language }
                nativeSubtitleSourceStreamIndicesForSession = textTracks.map { Int32($0.id) }
                EngineLog.emit(
                    "[HLSVideoEngine] #15 auto-attached \(nativeSubtitleCueStoresForSession.count) native "
                    + "subtitle store(s) for the WebVTT rendition "
                    + "(langs=\(nativeSubtitleLanguagesForSession.map { $0 ?? "und" }))",
                    category: .session
                )
            }
        }

        // 6b. Run the stream-copy / FLAC-bridge / video-only cascade.
        let prod: HLSSegmentProducer
        prod = try buildProducerWithAudioCascade(
            preferBridge: bridgePreferred,
            streamCopyAudio: streamCopyAudio,
            sourceAudioStreamIndex: audioStreamIndex,
            sourceAudioStream: audioStreamIndex >= 0 ? audioDem.stream(at: audioStreamIndex) : nil,
            audioDemuxer: audioDem,
            sourceCarriesAudio: audioDem.firstAudioStreamIndexByType >= 0,
            audioHLSCodecs: &audioHLSCodecs,
            audioLanguage: audioLanguage
        )
        self.producer = prod
        self.activeAudioSourceStreamIndex = savedAudioConfig != nil ? audioStreamIndex : -1
        // AE#458: only when the audio actually reached the variant. A cascade that fell through to
        // video-only must not advertise an audio rendition that is not in the segments, and must not
        // force the master for one either.
        let servedAudioLanguage = savedAudioConfig != nil ? audioLanguage : nil
        // Same gate, for the rendition's CHANNELS: read the count off the config the MUXER got, so a
        // bridged track reports the encoder's layout rather than the source's. `audioIsAtmosStreamCopy`
        // is latched from the source probe (profile 30 = JOC) before the cascade runs, so it is still
        // true on a source whose stream-copy was rejected and bridged to FLAC; objects do not survive
        // that, hence the `.streamCopy` conjunct. Without it a downgraded session would advertise
        // `CHANNELS="16/JOC"` over a FLAC bed, which is worse than saying nothing.
        // #731: the APAC bed is muxed behind a 2-channel ALAC stand-in, so its bridge states the count
        // (the PCM bed's codecpar carries its own, the bridge states it all the same).
        let servedAudioChannels: Int? = savedAudioConfig.map {
            $0.bridge?.servedChannelCount ?? Int($0.codecpar.pointee.ch_layout.nb_channels)
        }
        let servedAudioIsAtmosStreamCopy =
            audioIsAtmosStreamCopy && audioDelivery == .streamCopy && savedAudioConfig != nil

        // 7. Wire provider, server, and URL.
        let manifestCodecs = audioHLSCodecs.map { "\(primaryCodecs),\($0)" } ?? primaryCodecs
        // AE#418: a segment AVPlayer places is what moves the axis it reads.
        var segmentPlacedHandler: (@Sendable (Int) -> Void)?
        var segmentServedHandler: (@Sendable (Int, Bool, Double?, Double?) -> Void)?
        if !isLiveSession {
            segmentPlacedHandler = { [weak self] idx in
                guard let self else { return }
                self.handleSegmentPlaced(at: idx)
            }
            // AE#418 round 7: a placement is a request that was ANSWERED, and an empty buffer says
            // nothing while the answer is outstanding.
            segmentServedHandler = { [weak self] idx, delivered, heldStartOffset, openingVideoSeconds in
                self?.recordSegmentDelivery(index: idx, delivered: delivered, heldStartOffset: heldStartOffset,
                                            openingVideoSeconds: openingVideoSeconds)
            }
        }
        let prov = VideoSegmentProvider(
            cache: segmentCache,
            segments: plan,
            codecsString: manifestCodecs,
            supplementalCodecs: supplementalCodecs,
            resolution: resolution,
            videoRange: videoRange,
            frameRate: frameRate,
            hdcpLevel: hdcpLevel,
            sourceBitrate: sourceBitrate,
            sourcePeakBitrate: sourcePeakBitrate,
            bridgedAudioPeakBitrate: savedAudioConfig?.bridge?.peakOutputBitRate ?? 0,
            audioLanguage: servedAudioLanguage,
            audioChannelCount: servedAudioChannels,
            audioIsAtmosStreamCopy: servedAudioIsAtmosStreamCopy,
            jocObjectsProbe: servedAudioIsAtmosStreamCopy ? jocObjectsProbe : nil,
            audioMenuChoices: savedAudioConfig == nil ? [] : audioTrackChoicesForSession,
            servedAudioTrackID: Int(audioStreamIndex),
            videoLayout: stereoSignal != nil ? StereoVideoSignal.videoLayout : nil,
            isLive: isLiveSession,
            servesSegmentsProgressively: servesSegmentsProgressively,
            // Sequential archives: playlist grows with the producer's REAL cut durations. The
            // static plan's uniform EXTINF lies whenever the archive's GOP cadence does not
            // divide the cut target (1.92 s GOPs vs a 4.0 s plan put every segment's media up
            // to 1.9 s outside its advertised window; AVPlayer visibly jumped at each resync).
            sequentialAppendPlaylist: sequentialOrigin && !isLiveSession,
            liveWindowSizing: LiveWindowSizing(
                targetSegmentDurationSeconds: liveCutTargetSeconds,
                dvrWindowSeconds: dvrWindowSeconds,
                // AE#443: the window is a promise in seconds and the disk is a fact in bytes. Handing
                // the sizing the budget is what lets the two meet, instead of the producer meeting a
                // resident cap it can never pass.
                retentionBudgetBytes: retentionBudgetBytes,
                edgeCushionSeconds: isLiveSession ? liveEdgeCushionSeconds : nil
            ),
            nativeLiveDVRPolicy: isLiveSession ? nativeLiveDVRPolicy : nil,
            allowsBoundedDegradedStart: liveJoinProfile == .fastZap,
            startupGraceSeconds: liveStartupGraceSeconds,
            singleSegmentStartupMinimumSeconds: liveStartupSingleSegmentMinimumSeconds,
            boundedStartFloorsAtHoldback: LiveEdgePolicy.boundedStartFloorArmed,
            firstServeLatchCoversEngineCut: LiveEdgePolicy.firstServeLatchAllArmed,
            blockingReloadOverride: blockingReloadOverride,
            liveCadencePolicy: liveCadencePolicy,
            restartHandler: isLiveSession ? nil : { [weak self] idx in
                self?.requestRestart(at: idx)
            },
            continuousFoldHandler: isLiveSession ? nil : { [weak self] idx in
                self?.skipPastFold(at: idx)
            },
            // #358: a plan index no keyframe can open, asked for twice. Nothing downstream recovers
            // from it, so the session ends with an error the host can act on instead of a picture
            // that never moves again while the engine still reports playing.
            unrecoverableGapHandler: isLiveSession ? nil : { [weak self] _ in
                self?.surfaceVODSourceFailure(FFmpegErr.eio, "Source segment could not be produced")
            },
            restartActivity: isLiveSession ? nil : { [weak self] in
                self?.restartInFlight ?? false
            },
            activeProducerBase: isLiveSession ? nil : { [weak self] in
                self?.currentProducerBaseIndex
            },
            // AE#169 round 2: a finished pump can never march; the forward-window wait must
            // escalate to restart instead of parking on its frozen front.
            producerFinished: isLiveSession ? nil : { [weak self] in
                self?.currentProducerFinished ?? false
            },
            // Throughput fallback of the forward-wait march-rate estimate.
            sourceBytesFetched: isLiveSession ? nil : { [weak self] in
                self?.demuxerBytesFetched ?? 0
            },
            sourceBytesPerSecond: isLiveSession ? nil : { [weak self] in
                self?.demuxerMeasuredBytesPerSecond ?? 0
            },
            sourceResidentBytesAhead: isLiveSession ? nil : { [weak self] in
                self?.demuxerResidentBytesAhead ?? 0
            },
            keyframeBytePositions: keyframeBytePositions,
            // #93 residual: the first producer may be anchored at the resume segment; without this
            // the cold-start rule (an empty-cache index below lastRestartIndex, or more than 2 past it)
            // restarts it immediately.
            // AE#1128: only a keyframe-aligned plan lets the media playlist call its segments independent.
            segmentsStartOnRandomAccess: planBoundariesClaimRandomAccess,
            initialRestartIndex: initialProducerBaseIndex,
            nativeSubtitleStores: nativeSubtitleCueStoresForSession,
            nativeSubtitleLanguages: nativeSubtitleLanguagesForSession,
            nativeSubtitleRenditionInfos: nativeSubtitleRenditionInfosForSession,
            stripASSMarkupInVTT: preserveASSMarkupForSubtitleTap,
            nativeSubtitleDefaultOrdinal: nativeSubtitleDefaultOrdinal,
            nativeSubtitleWholeProgram: nativeSubtitleWholeProgram,
            currentShiftSeconds: { [weak self] in (self?.playlistShiftSeconds ?? 0) + (self?.subtitleStreamStartSeconds ?? 0) },
            segmentPlacedHandler: segmentPlacedHandler,
            segmentServedHandler: segmentServedHandler,
            outageCloseSuppressed: liveStallClocksLifted
        )
        self.provider = prov
        // AE#520 round 2: the close reads it on the playlist-build thread, so it is a closure over a
        // mirror rather than a read of the item.
        prov.consumerBufferedSecondsProvider = consumerBufferedSecondsProvider
        wireProviderCallbacks(prod, to: prov)

        EngineLog.emit(
            "[HLSVideoEngine] prepared: codec=\(manifestCodecs)"
            + (supplementalCodecs.map { " supplemental=\($0)" } ?? "")
            + " resolution=\(resolution.0)x\(resolution.1) "
            + "fps=\(frameRate.map { String(format: "%.3f", $0) } ?? "nil") "
            + "range=\(videoRange.rawValue) DV=\(dvVariant) segments=\(plan.count) "
            + "duration=\(String(format: "%.1f", durationSeconds))s"
        )

        let srv = HLSLocalServer(provider: prov)
        try srv.start()
        self.server = srv

        // 8. Kick the pump. Seek on the video stream's exact plan timestamp and forbid an earlier
        // landing. A global time seek can choose the previous sync point in a multi-stream MP4,
        // leaving the producer to scan a whole GOP over the origin before writing anything (#191).
        // The DTS:X verdict may already have put the cursor there and peeked from it (#744); a
        // second seek would drop those packets and read the same bytes again.
        if !demuxerAtInitialProducerStart, let seek = initialProducerSeek() {
            if adoptedParkedSegments {
                prod.positionBeforeFirstRead = { seek(dem) }
            } else {
                seek(dem)
            }
        }
        // #416: the pump harvests every subtitle packet it demuxes, so where it OPENS is where its
        // coverage of the source begins. The subtitle drain reads "nothing between this set and the
        // playhead" out of the same store, and below this position that answer means nothing.
        if !plan.isEmpty {
            let openIndex = max(0, min(initialProducerBaseIndex, plan.count - 1))
            let tb = savedVideoConfig?.timeBase ?? AVRational(num: 1, den: 1000)
            subtitlePacketStore.noteHarvestAnchor(
                .pump, at: Double(plan[openIndex].startPts) * Double(tb.num) / Double(tb.den))
            restartLock.lock()
            pumpRunStartIndex = openIndex
            restartLock.unlock()
        }
        prod.start()
        preparedServe = PreparedServe(
            codecpar: codecpar, demuxer: dem, plan: plan, segmentCache: segmentCache, server: srv,
            provider: prov, frameRate: frameRate, servedAudioLanguage: servedAudioLanguage,
            servedAudioIsAtmosStreamCopy: servedAudioIsAtmosStreamCopy, videoRange: videoRange,
            dvVariant: dvVariant, convertP7ToProfile81: convertP7ToProfile81,
            convertsHDR10Plus: hdr10PlusDolbyVision != nil)
    }

    /// Choose the playlist AVPlayer is handed, once the panel can answer for itself.
    ///
    /// AE#348: `prepare()` does everything that does not depend on the panel (open, segment plan, local
    /// server, the producer cutting the first segments) and this does the one thing that does. Split so
    /// a load can run `prepare()` while the panel is still switching and only this has to wait for it.
    /// Reading `panelIsInHDRMode` mid-switch would route an HDR title as SDR for the whole session.
    public func serve(panelIsInHDRMode: Bool) throws -> URL {
        guard let prepared = preparedServe else {
            throw HLSVideoEngineError.openFailed(reason: "serve() without a prepared session")
        }
        preparedServe = nil
        let codecpar = prepared.codecpar
        let dem = prepared.demuxer
        let plan = prepared.plan
        let segmentCache = prepared.segmentCache
        let srv = prepared.server
        let prov = prepared.provider
        let frameRate = prepared.frameRate
        let servedAudioLanguage = prepared.servedAudioLanguage
        let servedAudioIsAtmosStreamCopy = prepared.servedAudioIsAtmosStreamCopy
        let videoRange = prepared.videoRange
        let dvVariant = prepared.dvVariant
        let convertP7ToProfile81 = prepared.convertP7ToProfile81

        // URL routing: master playlist (VIDEO-RANGE=PQ + SUPPLEMENTAL-CODECS=dvh1) only when
        // the panel is already in HDR at load time (`panelIsInHDRMode`). A master claiming HDR
        // while the panel sits in SDR fails with AVFoundationErrorDomain -11848. `panelIsInHDRMode`
        // is read after waitForSwitch settles so a transitioning panel already reads as HDR.
        //
        // `(displaySupportsHDR && matchContentEnabled)` was previously used as a proxy, but
        // tvOS exposes only one combined `isDisplayCriteriaMatchingEnabled` flag; rate-match ON +
        // range-match OFF caused -11848/-11868 (DrHurt #4 2026-05-27).
        //
        // DV P5 on non-DV panels: ALWAYS media. Single-variant P5 master has no backward-compat
        // brand (/db1p//db4h are P8.1/P8.4 only), so AVPlayer rejects with -11868
        // (AVErrorNoCompatibleAlternatesForExternalDisplay, Vincent test 2026-05-26, #4 #63).
        // DV8.1/8.4 on non-DV panels already downgrade to hvc1.* + strip DV side data above, so
        // the standard sourceIsHDR && panelReadyForHDR check routes them correctly.
        // #15: a SUBTITLES rendition lives only in a master; the pure decision below forces the
        // master for routing-safe subtitled sources so PiP can show subtitles.
        let stillsAvailable = FrameDecodeContext.yieldsStill(
            dolbyVisionNoBaseLayer: FrameDecodeContext.isDVNoBaseLayer(codecpar: codecpar))
        yieldsStills = stillsAvailable
        previewNeedsCompositor = !stillsAvailable
        if !stillsAvailable {
            EngineLog.emit("[HLSVideoEngine] Dolby Vision Profile 5 / 10.0 stills are not built in "
                           + "(DolbyVisionStillReshaping trait off): no scrub thumbnails or I-frame stills; "
                           + "scrub previews and the held picture go through the system compositor", category: .session)
        }
        // AE#682: decided before the routing below, because an I-frame rendition is one of the
        // reasons to serve a master at all.
        let originIsSerial = sourceReopenableByURL
            && OriginRequestBudget.shared.requiresSerialRequests(sourceURL)
        let iFrameCandidate = IFrameRenditionEligibility.candidate(.init(
            requested: iFramePlaylistRequested,
            isLive: isLiveSession,
            planBoundariesClaimRandomAccess: planBoundariesClaimRandomAccess,
            sequentialOrigin: sequentialOrigin,
            heldSourceConnection: openProfile.avioHeldConnection,
            originIsSerial: originIsSerial,
            isDiscSource: dem.isDiscSource,
            secondReaderAvailable: sourceReopenableByURL || customIFrameReader != nil,
            stillsUnavailable: !stillsAvailable))
        // The compositor preview reads by URL only: a custom reader's clone belongs to the rendition.
        previewReadsSource = previewNeedsCompositor && IFrameRenditionEligibility.candidate(.init(
            requested: true,
            isLive: isLiveSession,
            planBoundariesClaimRandomAccess: planBoundariesClaimRandomAccess,
            sequentialOrigin: sequentialOrigin,
            heldSourceConnection: openProfile.avioHeldConnection,
            originIsSerial: originIsSerial,
            isDiscSource: dem.isDiscSource,
            secondReaderAvailable: sourceReopenableByURL)) == .served
        // AE#937: an idle gap on a one-request origin is still a second reader's open and its ranges,
        // and a rung read overcommits once the pump queues behind it.
        stillLadderEligible = generatesBackgroundScrubPreviews && !previewNeedsCompositor && stillsAvailable
            && IFrameRenditionEligibility.candidate(.init(
                requested: true,
                isLive: isLiveSession,
                planBoundariesClaimRandomAccess: planBoundariesClaimRandomAccess,
                sequentialOrigin: sequentialOrigin,
                heldSourceConnection: openProfile.avioHeldConnection,
                originIsSerial: originIsSerial,
                isDiscSource: dem.isDiscSource,
                secondReaderAvailable: sourceReopenableByURL)) == .served
        stillLadderLock.lock()
        stillLadderStartedAt = .now()
        stillLadderLastRungAt = nil
        stillLadderPlayhead = nil
        stillLadderCached.removeAll()
        stillLadderFailures.removeAll()
        stillLadderComplete = false
        stillLadderLock.unlock()
        let hasNativeSubs = enableNativeSubtitleTrackForSession && !nativeSubtitleCueStoresForSession.isEmpty
        // AE#187: tvOS HW HEVC needs the codec advertised in a master's CODECS attribute; a bare media
        // playlist (H.264 is fine media-direct) fails the item with tracks count=0 / -12848. Scope to
        // tvOS: iOS/macOS build the HEVC track from the init hvcC media-direct and are left unperturbed.
        #if os(tvOS)
        let videoCodecNeedsMasterSignaling = codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
        #else
        let videoCodecNeedsMasterSignaling = false
        #endif
        let useMasterPlaylist = !keepsMediaPlaylistRoute && (AetherEngine.forceMasterPlaylistForTesting
            || Self.resolveUseMasterPlaylist(
            videoRange: videoRange, effectiveDvMode: effectiveDvMode,
            panelIsInHDRMode: panelIsInHDRMode, displaySupportsHDR: displaySupportsHDR,
            hasNativeSubs: hasNativeSubs,
            builtInPanelEngagesOnDemand: Self.builtInPanelEngagesOnDemand,
            frameRateKnown: frameRate != nil,
            videoCodecNeedsMasterSignaling: videoCodecNeedsMasterSignaling,
            hasAudioRendition: servedAudioLanguage != nil || servedAudioIsAtmosStreamCopy,
            hasIFrameRendition: iFrameCandidate == .served))
        let resolvedURL: URL? = useMasterPlaylist
            ? srv.playlistURL
            : srv.mediaPlaylistURL
        guard let url = resolvedURL else {
            stop(reason: .loadFailed)
            throw HLSVideoEngineError.openFailed(reason: "server URL not ready")
        }
        self.servingMasterPlaylist = useMasterPlaylist
        iFrameRenditionVerdict = IFrameRenditionEligibility.resolve(
            candidate: iFrameCandidate, servingMaster: useMasterPlaylist)
        if iFrameRenditionVerdict == .served,
           let rendition = makeIFrameRendition(plan: plan, cache: segmentCache,
                                               sourceIsHDR: videoRange != .sdr || dvVariant != .none) {
            restartLock.lock()
            iFrameRendition = rendition
            iFramePrefetchActive = generatesBackgroundScrubPreviews
            restartLock.unlock()
            prov.setIFrameSource(rendition)
            EngineLog.emit("[HLSVideoEngine] i-frame rendition: served segments=\(plan.count) "
                           + "format=\(rendition.format.logName)", category: .session)
        } else if iFramePlaylistRequested {
            closeUnusedCustomIFrameReader()
            if iFrameRenditionVerdict == .served { iFrameRenditionVerdict = .absent(.noSecondReader) }
            if case .absent(let reason) = iFrameRenditionVerdict {
                EngineLog.emit("[HLSVideoEngine] i-frame rendition: absent reason=\(reason.rawValue)",
                               category: .session)
            }
        }
        self.servedSourceIsHDR = videoRange != .sdr
        self.servedVideoRange = videoRange
        self.servedDolbyVisionNeedsMasterBrand = prov.masterSupplementalCodecs != nil
        self.servedDolbyVisionConversion = convertP7ToProfile81
            ? .profile7ToProfile81
            : (prepared.convertsHDR10Plus ? .hdr10PlusToProfile81 : nil)
        EngineLog.emit("[HLSVideoEngine] serving on \(url.absoluteString) (dvModeAvailable=\(dvModeAvailable) effectiveDvMode=\(effectiveDvMode) panelIsHDR=\(panelIsInHDRMode) displaySupportsHDR=\(displaySupportsHDR) matchContent=\(matchContentEnabled) sourceIsHDR=\(videoRange != .sdr || effectiveDvMode) useMaster=\(useMasterPlaylist) videoRange=\(videoRange) dvVariant=\(dvVariant) audioLang=\(servedAudioLanguage ?? "none"))")
        return url
    }

    /// Built-in panels that engage EDR on demand once HDR content renders; the tvOS SDR-parked-
    /// panel failure mode (-11848) exists only behind the HDMI mode switch, so HDR-eligibility is
    /// the readiness signal on these platforms (Sodalite AE#88 retest: every HDR/DV film on iPhone
    /// routed media-direct and PiP subtitles silently never worked for them). macOS composites EDR
    /// per-window with no display mode switch, same physics as the iOS built-in panel; an SDR-only
    /// Mac reads ineligible and stays media-direct (#98).
    static let builtInPanelEngagesOnDemand: Bool = {
        #if os(iOS) || os(macOS)
        return true
        #else
        return false
        #endif
    }()

    /// Pure master-vs-media playlist routing decision (#4, #15, #63, #98). A master claiming HDR
    /// while the panel sits in SDR fails with -11848, so HDR/DV sources need a ready panel. SDR
    /// content is routable on any panel, so native subtitles force the master there.
    /// `builtInPanelEngagesOnDemand` (iOS/macOS) treats HDR-eligibility
    /// (`AVPlayer.eligibleForHDRPlayback`, passed as `displaySupportsHDR`) as panel readiness: the
    /// built-in panel engages EDR when HDR content renders, and an SDR-only device or route still
    /// reads ineligible and stays media-direct.
    ///
    /// P5 has no routing special-case. The single-variant `dvh1.05` master (no backward-compat
    /// brand) is accepted on a non-DV HDR10 panel and tonemapped by the system DV decoder (tvOS 26.5
    /// device test 2026-07-05, iOS 26.5 DrHurt #98). The removed always-media-direct P5 guard was
    /// compensating for an earlier engine deficiency that emitted a P5 master AVPlayer rejected with
    /// -11868 (2026-05-26); the engine now emits a well-formed one, so P5 follows the standard HDR
    /// gate: master on a ready HDR panel, media-direct on an SDR route (also the graceful path for
    /// DrHurt's external SDR monitor, #98). Do not reinstate an OS-version gate: the fault was the
    /// engine's own master, not a stricter platform codec filter.
    ///
    /// AE#458: `hasAudioRendition` is the same shape of reason as `hasNativeSubs`. An
    /// `EXT-X-MEDIA:TYPE=AUDIO` tag lives only in a master, and it is the only place AVFoundation reads
    /// an audio language from on an HLS asset, so a media-direct SDR source reports
    /// `languageCode == nil` and AVKit's audio menu reads "Not Specified" no matter what the segment's
    /// mdhd says. 6.60.0 wrote the rendition but did not route to it, so the label landed only where
    /// HDR or AE#187 had already forced the master; SDR H.264 (and SDR HEVC off tvOS) kept the old
    /// symptom (htrung14, tvOS transport bar, Apple TV 4K 3rd gen). Routing-safety still decides: an
    /// unready HDR panel is a -11848 rejection, and a language is not worth one.
    ///
    /// AE#682: `hasIFrameRendition` is a third reason of the same shape. `EXT-X-I-FRAME-STREAM-INF`
    /// lives only in a master, and it is likewise not worth a display rejection.
    ///
    /// #130: `frameRateKnown` gates PQ/HLG masters. AVPlayer filters a VIDEO-RANGE=PQ/HLG
    /// EXT-X-STREAM-INF that has no FRAME-RATE attribute out of the master at parse time and fails
    /// the item with NSURLErrorDomain -1002 without ever fetching media.m3u8 (byte-exact local
    /// repro; SDR variants are accepted without FRAME-RATE). Live MPEG-TS probes can leave the
    /// frame rate unknown even after the r_frame_rate fallback, so a frame-rate-less HDR source
    /// routes media-direct instead of serving a master AVPlayer provably rejects.
    static func resolveUseMasterPlaylist(
        videoRange: HLSVideoRange,
        effectiveDvMode: Bool,
        panelIsInHDRMode: Bool,
        displaySupportsHDR: Bool,
        hasNativeSubs: Bool,
        builtInPanelEngagesOnDemand: Bool,
        frameRateKnown: Bool,
        videoCodecNeedsMasterSignaling: Bool = false,
        hasAudioRendition: Bool = false,
        hasIFrameRendition: Bool = false
    ) -> Bool {
        let sourceIsHDR = videoRange != .sdr || effectiveDvMode
        let panelReadyForHDR = panelIsInHDRMode
            || (builtInPanelEngagesOnDemand && displaySupportsHDR)
        // #130: a PQ/HLG master without FRAME-RATE is unloadable regardless of panel state.
        let masterManifestViable = (videoRange == .sdr) || frameRateKnown
        guard masterManifestViable else { return false }
        // Gate on the ACTUAL videoRange, not sourceIsHDR: sourceIsHDR is inflated by
        // effectiveDvMode (a device DV capability) even for SDR content, which wrongly sent SDR
        // sources on DV-capable devices to media-direct, so the WebVTT rendition never appeared (#15).
        let routingSafeForMaster = (videoRange == .sdr) || panelReadyForHDR
        // AE#187: Apple TV HW builds an H.264 track from a bare media playlist + init, but HEVC needs
        // the codec advertised in a master's EXT-X-STREAM-INF CODECS. SDR HEVC otherwise routed
        // media-direct (below), leaving the device with no HEVC signaling -> tracks count=0 / -12848
        // before any media fetch (macOS / the Simulator build the track from the init hvcC and never
        // reproduce it). Forcing the master where it is routing-safe (SDR on any panel, HDR on a ready
        // one) closes that gap; the caller scopes the flag to tvOS + HEVC.
        if (hasNativeSubs || videoCodecNeedsMasterSignaling || hasAudioRendition || hasIFrameRendition)
            && routingSafeForMaster { return true }
        return sourceIsHDR && panelReadyForHDR
    }

    /// `true` when `start()` chose the master playlist (HDR/DV signaling). Read after `start()`.
    public private(set) var servingMasterPlaylist: Bool = false

    /// AE#849: serve the media playlist whatever the routing would choose. Set by the engine before
    /// `start()` / `serve(panelIsInHDRMode:)` on an audio switch whose session the display already
    /// refused the HDR master for (`MasterFallbackDecision.audioSwitchKeepsMediaRoute`).
    var keepsMediaPlaylistRoute = false

    /// `true` when the served variant advertises HDR (`VIDEO-RANGE` other than SDR), i.e. the master an
    /// external receiver rejects (#227). Read after `start()`.
    ///
    /// Deliberately NOT `sourceIsHDR` (`videoRange != .sdr || effectiveDvMode`): `effectiveDvMode` is a
    /// DEVICE capability, so that expression reads true for SDR content on any DV-capable iPhone or iPad and
    /// sent every such source down the HDR branch (device log 2026-07-27: `sourceIsHDR=true videoRange=sdr
    /// dvVariant=none`), which made the 5.23.8 AirPlay fix a no-op on exactly the devices it was written for.
    /// `resolveUseMasterPlaylist` carries the same warning for the same reason (#15).
    /// Internal on purpose: it feeds the engine's own AirPlay routing, and hosts read the consequence
    /// (`AetherEngine.nativeSubtitleRenditionsServed`) rather than the input.
    private(set) var servedSourceIsHDR: Bool = false

    /// The served video stream is H.264, read off this session's own codecpar after `start()`.
    private(set) var servedVideoIsH264: Bool = false

    /// The range the mounted route serves (`CodecRoute.videoRange`), which is what reaches the display:
    /// SDR for a Dolby Vision Profile 8.2 whose record the route strips, whatever the source's record
    /// claims. Read after `start()`; feeds `AetherEngine.dynamicRangeState`.
    private(set) var servedVideoRange: HLSVideoRange = .sdr

    /// The served Dolby Vision reaches the display only through the primary master's SUPPLEMENTAL-CODECS
    /// brand (`db1p` / `db4h`): a cross-compatible Profile 8.1, 8.4, a converted 7, or AV1 10.1 / 10.4,
    /// whose sample entry is the base layer's own. The reduced master and the media playlist drop that
    /// brand, and without it AVPlayer presents the HDR10 or HLG base (see `CodecRoutePolicy`). False for a
    /// route that carries Dolby Vision in its sample entry (`dvh1` / `dav1`) and for one with none.
    /// Read after `start()`; feeds `AetherEngine.dynamicRangeState`.
    private(set) var servedDolbyVisionNeedsMasterBrand = false

    /// The Dolby Vision rewrite the producer applies to every served video packet, nil when it serves the
    /// source's own profile. Read after `start()`; published as `AetherEngine.dolbyVisionConversion`.
    private(set) var servedDolbyVisionConversion: DolbyVisionConversion?

    /// The loopback server's media (single-variant) playlist URL, for the reactive master->media
    /// fallback (#98). Nil before the server starts.
    public var mediaPlaylistURL: URL? { server?.mediaPlaylistURL }

    /// The loopback server's master playlist URL, for the #35 cold-DV-master readiness gate that
    /// reloads the same master with a fresh asset while the DV/HDCP link warms. Nil before start.
    public var masterPlaylistURL: URL? { server?.playlistURL }

    /// AE#1217: see `HLSLocalServer.ensureListening()`. True for a session without a server of its own
    /// (the remote-HLS bypass), which has no port to lose.
    func ensureServerListening() -> Bool {
        restartLock.lock()
        let server = self.server
        restartLock.unlock()
        guard let server else { return true }
        return server.ensureListening()
    }

    /// A media request on the loopback is waiting on the producer and its client still reads. False
    /// without a server of our own. See `HLSLocalServer.hasWaitingMediaServe`.
    var hasWaitingMediaServe: Bool {
        restartLock.lock()
        let server = self.server
        restartLock.unlock()
        return server?.hasWaitingMediaServe ?? false
    }

    /// HDR-preserving reduced master URL (#98), subtitle-preserving fallback for the #35 cold-DV gate.
    public var reducedHDRMasterPlaylistURL: URL? { server?.reducedHDRMasterPlaylistURL }
    var masterCarriesSupplementalCodecs: Bool { server?.masterCarriesSupplementalCodecs ?? false }

    /// True once the loopback server has handed out an init or media segment this session (#227). The
    /// AirPlay watchdog reads it: a receiver that refuses the manifest asks for playlists and never for a
    /// segment, which separates a refusal from a clock that is merely paused.
    public var hasServedMediaSegment: Bool { server?.hasServedMediaSegment ?? false }

    /// AE#1150: init and media segment requests an AirPlay receiver made, not this device's own player.
    /// The watchdog compares it against its value at arming.
    var receiverMediaRequestCount: Int { server?.receiverMediaRequestCount ?? 0 }

    /// Flip the serving flag after the engine has reloaded the media playlist on a display rejection.
    func markServingMediaAfterFallback() {
        servingMasterPlaylist = false
        // AE#682: the rendition lives only in the master this session just stopped serving.
        tearDownIFrameRendition()
    }

    // MARK: - Diagnostics

    /// Point-in-time pipeline counters for the memory probe. Fields are uncoordinated snapshots
    /// (acceptable for a 30 s probe interval).
    public struct DiagnosticStats {
        public let segmentCacheCount: Int
        public let segmentCacheBytes: Int
        public let producerPacketsWritten: Int
        public let avioBytesFetched: Int64
        public let audioFifoSamples: Int
        /// Bytes in AudioBridge FIFO + swr delay; zero for stream-copy/video-only. Linear growth = bridge leak.
        public let audioBridgeFifoBytes: Int
        public let audioBridgeSwrBytes: Int
        public var audioBridgeTotalBytes: Int { audioBridgeFifoBytes + audioBridgeSwrBytes }
        /// Cumulative bytes emitted by the MP4SegmentMuxer; muxer-leak attribution baseline. Spans muxer
        /// rotations and producer replacements (AE#443), or a session with a recovery in it would read
        /// as a drop to near zero exactly where the leak question is interesting.
        public let muxerLifetimeFragmentBytes: Int
        public let muxerFragmentCuts: Int
        /// Active server connections; steady 1-3 = normal AVPlayer keep-alive; rising = CFNetwork leak.
        public let serverConnectionCount: Int
        /// Lifetime bytes sent (Data writeAll + sendfile). Should track `muxerLifetimeFragmentBytes`
        /// modulo init.mp4 + playlist; divergence = drop or duplicate.
        public let serverLifetimeBytesSent: Int
        /// Of `serverLifetimeBytesSent`, bytes via sendfile(2) fast path. Used to verify fast path is taken.
        public let serverSendfileBytesSent: Int
        /// av_packet_alloc minus av_packet_free (PacketBalanceTracker). Steady low = balanced; growth = leak.
        public let packetsAlive: Int
        public let packetsTotalAllocs: Int
        /// Producer restarts in the session (0 for non-restart sessions), across every producer the
        /// session has had. Live sessions read 0 by construction: they replace the producer instead.
        public let producerRestartCount: Int
        /// Most recent audio-gate vs video-gate gap in source-clock ms; 0 until first audio gate.
        public let lastAVGapMs: Double
        /// Lifetime HTTP requests served (playlist + init + segment fetches).
        public let serverRequestCount: Int
    }

    // MARK: - Session-lifetime counters

    /// Totals folded off the subsystems a recovery REPLACES.
    ///
    /// AE#443: every counter below used to be read straight off the live instance, so a live reopen
    /// (fresh demuxer, fresh producer) restarted all of them from zero at exactly the moment a session
    /// became worth measuring, and a telemetry line carried no sign that it had. The scope of a
    /// session-lifetime number is the SESSION, which is this object; it cannot live on the parts the
    /// session rebuilds under itself.
    ///
    /// Folded once a swap is FINAL (the live reopen puts its old demuxer back when the producer build
    /// fails, and folding at the swap would then count one reader twice) and always after the successor
    /// is installed, so the ordering can undercount for the microseconds in between but never double
    /// count. The producer fold also stays off `restartLock`: its byte total is read through the
    /// producer's own `stateLock`, while the demuxer's counter is a leaf.
    private let retiredCounterLock = NSLock()
    private var retiredDemuxerBytes: Int64 = 0
    private var retiredMuxedBytes: Int = 0
    private var retiredProducerRestarts: Int = 0

    /// Fold a replaced producer's totals into the session's. Call once per outgoing instance, before
    /// stopping it (`stop()` releases the muxer its byte total is read from).
    func retireProducer(_ old: HLSSegmentProducer?) {
        guard let old else { return }
        let bytes = old.muxerLifetimeFragmentBytes
        let restarts = old.restartCount
        retiredCounterLock.lock()
        retiredMuxedBytes &+= bytes
        retiredProducerRestarts &+= restarts
        retiredCounterLock.unlock()
    }

    /// Fold a replaced demuxer's fetched bytes into the session's. Call before closing it.
    func retireDemuxer(_ old: Demuxer?) {
        guard let old else { return }
        let bytes = old.avioBytesFetched
        retiredCounterLock.lock()
        retiredDemuxerBytes &+= bytes
        retiredCounterLock.unlock()
    }

    private func retiredTotals() -> (demuxerBytes: Int64, muxedBytes: Int, producerRestarts: Int) {
        retiredCounterLock.lock()
        defer { retiredCounterLock.unlock() }
        return (retiredDemuxerBytes, retiredMuxedBytes, retiredProducerRestarts)
    }

    // MARK: - Live telemetry forwarders

    // All forwarders snapshot the subsystem ref under `restartLock` first (stop()/restart
    // nil these under that lock; lock-free reads were an ARC data race). Counter reads
    // happen after unlock so telemetry never blocks a restart.

    /// Snapshot subsystem refs under `restartLock`.
    private func subsystemSnapshot() -> (
        producer: HLSSegmentProducer?, cache: SegmentCache?,
        server: HLSLocalServer?, demuxer: Demuxer?, audioBridge: (any AudioTranscodingBridge)?
    ) {
        restartLock.lock()
        defer { restartLock.unlock() }
        return (producer, cache, server, demuxer, audioBridge)
    }

    /// AE#514: bytes of the played streams by presentation time, fed by every producer of the session
    /// (initial, seek restart, live reopen, revive), read by the telemetry sampler at the playhead.
    let playedMediaLedger = PlayedMediaLedger()

    /// Bytes this session pulled from the SOURCE, across every demuxer it has had (see
    /// `retiredDemuxerBytes`). Not the same link as `LiveTelemetry.networkTransferredBytes`, which on
    /// the native path counts what AVPlayer pulled from the loopback server.
    var demuxerBytesFetched: Int64 {
        (subsystemSnapshot().demuxer?.avioBytesFetched ?? 0) + retiredTotals().demuxerBytes
    }
    var demuxerMeasuredBytesPerSecond: Double {
        subsystemSnapshot().demuxer?.measuredBytesPerSecond ?? 0
    }
    var demuxerResidentBytesAhead: Int64 {
        subsystemSnapshot().demuxer?.residentBytesAhead ?? 0
    }
    var segmentCacheTotalBytes: Int { subsystemSnapshot().cache?.totalBytes ?? 0 }
    /// On-disk segment bytes (freshly stat-ed). Used by `aetherctl live --report-cache-bytes`.
    var segmentCacheDiskBytes: Int64 { subsystemSnapshot().cache?.diskBytes() ?? 0 }

    /// Spans currently backed by the VOD segment cache, on the **playlist axis** the plan is cut on,
    /// which is the axis `segmentIndexForPlaylistTime` reads and NOT the 0-based display axis the
    /// engine publishes. `AetherEngine` folds them onto that axis the same way it folds a scrub
    /// target (#38); naming the axis here is what keeps the fold from being forgotten. Live returns
    /// no claim: its DVR history is a different contract, expressed by `seekableLiveRange` at the
    /// engine layer.
    ///
    /// The cache read stays OUTSIDE `restartLock` like every other forwarder above: the plan is a
    /// COW array, so snapshotting it is a retain, and nesting the cache's condition under the
    /// restart lock would add a lock order this file does not otherwise have.
    func residentPlaylistRanges() -> [ClosedRange<Double>] {
        restartLock.lock()
        let live = isLiveSession
        let cacheRef = cache
        let plan = segmentPlan
        let sequentialProvider = sequentialOriginPinsProducerToZero ? provider : nil
        restartLock.unlock()
        guard !live, let cacheRef, !plan.isEmpty else { return [] }
        // AE#958: a sequential session's items carry the muxed durations, not the plan's.
        if let ranges = sequentialProvider?.sequentialResidentItemRanges(
            residentIndexes: cacheRef.residentIndexRanges()) {
            return ranges
        }
        return cacheRef.residentIndexRanges().compactMap { indexes in
            guard indexes.lowerBound >= 0, indexes.upperBound < plan.count else { return nil }
            let lower = plan[indexes.lowerBound].startSeconds
            let upperIndex = indexes.upperBound + 1
            let upper = upperIndex < plan.count
                ? plan[upperIndex].startSeconds
                : plan[indexes.upperBound].startSeconds + plan[indexes.upperBound].durationSeconds
            return lower...upper
        }
    }

    /// Seconds of contiguous *safe* content ahead of the playhead on the media-playlist axis: what the
    /// consumer already holds, plus what sits contiguously above it in the disk SegmentCache (which is
    /// what the Network Buffer setting controls). Returns 0 when nothing is cached ahead or the plan is
    /// empty.
    ///
    /// The frontier walk is anchored at `max(playhead, consumer fetch target)`, see
    /// `SegmentCache.contiguousForwardFrontier(fromPlayhead:)`: the cache retains from
    /// `fetchTarget - backwardWindow` upward, so under an opt-in whole-source prefetch the playhead's own
    /// segment is evicted and a playhead-anchored walk collapsed to 0 while the whole band was resident
    /// (#207 follow-up). A frontier below the playhead still reports 0, which keeps the #54 contract that
    /// the frontier never trails the rendered frame.
    ///
    /// The target anchor holds only inside the consumer's current fetch sequence; a seek ends it, since
    /// `declareTarget` lands at the destination while `currentTime()` still reports the position the seek
    /// left, and the target would otherwise measure the band at the destination against that stale
    /// playhead. What remains is bounded rather than seek-sized: a scrub shorter than the backward window
    /// stays inside the sequence, so a tick or two around it can still anchor on the old target, and the
    /// error is at most that window.
    ///
    /// segmentIndexForPlaylistTime and the plan read each take restartLock briefly and sequentially
    /// (no nesting); a plan rebuilt between them at worst yields one transiently wrong tick, acceptable
    /// for a visual bar.
    func contiguousForwardReadAheadSeconds(playlistSeconds: Double) -> Double {
        guard let cache = subsystemSnapshot().cache else { return 0 }
        let playheadIdx = segmentIndexForPlaylistTime(playlistSeconds)
        let frontier = cache.contiguousForwardFrontier(fromPlayhead: playheadIdx)
        guard frontier >= playheadIdx else { return 0 }
        restartLock.lock()
        defer { restartLock.unlock() }
        guard frontier >= 0, frontier < segmentPlan.count else { return 0 }
        let seg = segmentPlan[frontier]
        return max(0, (seg.startSeconds + seg.durationSeconds) - playlistSeconds)
    }

    /// The pictures in every segment of this session (AE#1346), by source time, for live by output time.
    let videoPictureTimes = VideoPictureTimes()

    /// Producer restarts in this SESSION, across every producer it has had. A single producer restarts
    /// at most once (it is built for one aim and replaced for the next), so before AE#443 this read as
    /// a 0/1 flag on the current instance, and on live it read 0 always: the live paths replace the
    /// producer rather than restarting one, and `performRestart` bails on the empty live segment plan.
    var producerRestartCount: Int {
        (subsystemSnapshot().producer?.restartCount ?? 0) + retiredTotals().producerRestarts
    }
    /// Muxed fragment bytes for the SESSION: across muxer rotations (folded inside the producer) and
    /// across producer replacements (folded here). A leak baseline has to outlive both, or it reads as
    /// a drop to zero on the one session that had a recovery in it.
    var muxedBytesLifetime: Int {
        (subsystemSnapshot().producer?.muxerLifetimeFragmentBytes ?? 0) + retiredTotals().muxedBytes
    }
    var serverLifetimeBytesSent: Int { subsystemSnapshot().server?.lifetimeBytesSent ?? 0 }
    var serverRequestCount: Int { subsystemSnapshot().server?.requestCount ?? 0 }

    /// Live segment count. >= 2 = startup cushion released, AVPlayer has real content.
    var liveSegmentCount: Int {
        guard isLiveSession else { return 0 }
        restartLock.lock()
        let prov = provider
        restartLock.unlock()
        return prov?.segmentCount ?? 0
    }

    var audioBridgeLiveBytes: Int { subsystemSnapshot().audioBridge?.liveBytes.totalBytes ?? 0 }
    var audioBridgeOutputBytesLifetime: Int64 { subsystemSnapshot().audioBridge?.outputBytesLifetime ?? 0 }
    var objectAudioActivity: ObjectAudioActivity? { subsystemSnapshot().audioBridge?.objectAudioActivity }
    var lastAVGapMs: Double { subsystemSnapshot().producer?.lastAVGapMs ?? 0 }

    /// The late audio starts this session's producers measured. They outlive the producer: a restart further
    /// on replaces the one that opened at the head while its segments stay in the cache, and a seek back into
    /// them still lands where the audio begins. An audio track change builds a new session, so none carries over.
    /// A parked session hands them on with its segments (AE#1095). Its key includes the audio track.
    private var lateAudioStarts: [HLSSegmentProducer.LateAudioStart] = []  // guarded by anchorShiftLock

    func lateAudioStart(before target: Double) -> HLSSegmentProducer.LateAudioStart? {
        anchorShiftLock.lock()
        defer { anchorShiftLock.unlock() }
        return lateAudioStarts.first { $0.covers(target) }
    }

    private func noteLateAudioStart(_ start: HLSSegmentProducer.LateAudioStart, producerEpoch: UInt64) {
        anchorShiftLock.lock()
        defer { anchorShiftLock.unlock() }
        guard installedProducerEpoch == producerEpoch else { return }
        // Two producers can open before the same audio frame. The one whose picture began earlier answers
        // for more targets.
        if let known = lateAudioStarts.firstIndex(where: {
            abs($0.audioSeconds - start.audioSeconds) <= HLSSegmentProducer.LateAudioStart.minimumGapSeconds
        }) {
            if start.videoSeconds < lateAudioStarts[known].videoSeconds { lateAudioStarts[known] = start }
        } else {
            lateAudioStarts.append(start)
        }
    }

    /// Current route-aware cache contract. Byte fields come from the cache ledger, not segment-count
    /// estimates. The close-completion snapshot is also delivered through
    /// `onSessionCacheStatusChanged` because the cache object is intentionally detached at stop.
    public func sessionCacheStatus() -> SessionCacheStatus {
        restartLock.lock()
        let cache = self.cache
        let budget = sessionCacheBaseEffectiveBytes
        let safetyLimit = sessionCacheVolumeSafetyLimitBytes
        let forwardWindow = forwardWindowSegments
        let backwardWindow = backwardWindowSegments
        restartLock.unlock()
        if let cache {
            return cache.status(
                route: .loopbackFMP4,
                requestedBudgetBytes: requestedSessionCacheBudgetBytes.map { max(0, $0) },
                baseEffectiveBudgetBytes: budget,
                volumeSafetyLimitBytes: safetyLimit,
                capability: isLiveSession ? .unsupported : .active
            )
        }
        return SessionCacheStatus(
            route: .loopbackFMP4, capability: .inactive,
            requestedBudgetBytes: requestedSessionCacheBudgetBytes.map { max(0, $0) },
            volumeSafetyLimitBytes: safetyLimit,
            baseEffectiveBudgetBytes: budget, playbackSafeFloorBytes: 0,
            effectiveBudgetBytes: budget, currentResidentBytes: 0,
            currentForwardBytes: 0, forwardWindowSegments: forwardWindow,
            backwardWindowSegments: backwardWindow,
            producerParked: false, evictionCount: 0,
            hardWindowFloorExceeded: false, cleanupReason: nil, cleanupResult: .notRun,
            lastFailure: nil
        )
    }

    public func diagnosticStats() -> DiagnosticStats {
        let subs = subsystemSnapshot()
        let abLive = subs.audioBridge?.liveBytes
        return DiagnosticStats(
            segmentCacheCount: subs.cache?.count ?? 0,
            segmentCacheBytes: subs.cache?.totalBytes ?? 0,
            producerPacketsWritten: subs.producer?.packetsWrittenCount ?? 0,
            avioBytesFetched: subs.demuxer?.avioBytesFetched ?? 0,
            audioFifoSamples: subs.audioBridge?.fifoSampleCount ?? 0,
            audioBridgeFifoBytes: abLive?.fifoBytes ?? 0,
            audioBridgeSwrBytes: abLive?.swrDelayBytes ?? 0,
            muxerLifetimeFragmentBytes: subs.producer?.muxerLifetimeFragmentBytes ?? 0,
            muxerFragmentCuts: subs.producer?.muxerFragmentCuts ?? 0,
            serverConnectionCount: subs.server?.activeConnectionCount ?? 0,
            serverLifetimeBytesSent: subs.server?.lifetimeBytesSent ?? 0,
            serverSendfileBytesSent: subs.server?.lifetimeSendfileBytes ?? 0,
            packetsAlive: PacketBalanceTracker.alive,
            packetsTotalAllocs: PacketBalanceTracker.totalAllocs,
            producerRestartCount: subs.producer?.restartCount ?? 0,
            lastAVGapMs: subs.producer?.lastAVGapMs ?? 0,
            serverRequestCount: subs.server?.requestCount ?? 0
        )
    }

    /// init.mp4 + segment bytes for a scrub thumbnail (synchronous local I/O; call off-main).
    /// Live and VOD: reads already-produced SegmentCache bytes over the single playback
    /// connection, never opening a second one (#106). Returns nil if there is no provider
    /// or the file was evicted between lookup and read. `segmentIndex` enables extractor reuse.
    /// AE#441: the oldest resident, contiguously-playable position in output seconds, or nil when the
    /// session has no provider yet. The engine intersects this with the DVR window so the advertised
    /// rewind range is what the cache actually holds.
    func residentFloorOutputSeconds() -> Double? {
        restartLock.lock()
        let prov = provider
        restartLock.unlock()
        return prov?.residentFloorOutputSeconds()
    }

    /// AE#446 round 4: the newest resident position in output seconds, the other end of the floor above.
    func residentCeilingOutputSeconds() -> Double? {
        restartLock.lock()
        let prov = provider
        restartLock.unlock()
        return prov?.residentCeilingOutputSeconds()
    }

    /// AE#442: the sealed live TARGETDURATION, or nil before the first playlist build.
    func sealedLiveTargetDurationSeconds() -> Int? {
        restartLock.lock()
        let prov = provider
        restartLock.unlock()
        return prov?.sealedLiveTargetDurationSeconds
    }

    /// The cushion the served HOLD-BACK is built from: the host's, or the deeper one of a source that
    /// delivers in bursts. Nil when neither raises it.
    func servedLiveEdgeCushionSeconds() -> Double? {
        restartLock.lock()
        let prov = provider
        restartLock.unlock()
        return prov?.liveEdgeCushionSeconds
    }

    /// A resident segment a scrub still can decode from. Resolving it reads nothing, so an extractor
    /// LRU hit costs no I/O; `makeReader()` maps the segment file rather than reading it into the heap
    /// (audit SEG-2). SegmentCache only ever replaces or unlinks a segment file, never rewrites it in
    /// place, so a mapping stays valid for as long as the reader holds it.
    struct ScrubThumbnailSource: Sendable {
        let segmentIndex: Int
        let startSeconds: Double
        let durationSeconds: Double
        let carriedOffset: Double?
        let identity: String
        let initData: Data
        let segmentURL: URL

        func makeReader() -> DataIOReader? {
            guard let segment = try? Data(contentsOf: segmentURL, options: .alwaysMapped) else { return nil }
            return DataIOReader(parts: [initData, segment])
        }
    }

    func scrubThumbnailSource(atSeconds seconds: Double) -> ScrubThumbnailSource? {
        restartLock.lock()
        let prov = provider
        restartLock.unlock()
        guard let prov else { return nil }
        guard let seg = prov.thumbnailSegment(atSeconds: seconds),
              let initSegment = prov.peekInitSegmentWithGeneration() else { return nil }
        let initData = initSegment.data
        anchorShiftLock.lock()
        let carried = isLiveSession ? 0 : epochAxisByIndex.carried(at: seg.index)
        anchorShiftLock.unlock()
        // The cache replaces/unlinks immutable files. An index alone cannot
        // identify bytes after a same-session re-cut/restart rewrites that index.
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: seg.fileURL.path),
              let volume = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              let size = attributes[.size] as? NSNumber,
              let modified = attributes[.modificationDate] as? Date else { return nil }
        // The init is named by its generation: base64 of the whole init, twice per scrub still, was
        // the old way to tell two inits apart.
        let identity = "\(volume.uint64Value):\(inode.uint64Value):\(size.uint64Value):\(modified.timeIntervalSince1970):init\(initSegment.generation)"
        return ScrubThumbnailSource(segmentIndex: seg.index, startSeconds: seg.startSeconds, durationSeconds: seg.durationSeconds,
                                    carriedOffset: carried, identity: identity,
                                    initData: initData, segmentURL: seg.fileURL)
    }

    struct CompositorPreviewFile: Sendable {
        let url: URL
        /// Output-axis seconds of the keyframe the file shows.
        let startSeconds: Double
        let durationSeconds: Double
    }

    /// A single-keyframe fMP4 for the resident segment holding `seconds` (playlist/output axis), built
    /// once per segment identity and kept for the last `compositorPreviewFileLimit` segments. Nil
    /// for sources a still covers and live sessions. A segment that is not resident falls through to
    /// `sourceKeyframePreviewFile`.
    func compositorPreviewFile(atSeconds seconds: Double) -> CompositorPreviewFile? {
        guard previewNeedsCompositor, !isLiveSession else { return nil }
        compositorPreviewLock.lock()
        compositorPreviewRequest &+= 1
        let request = compositorPreviewRequest
        compositorPreviewLock.unlock()
        guard let source = scrubThumbnailSource(atSeconds: seconds) else {
            return sourceKeyframePreviewFile(atSeconds: seconds, request: request)
        }
        compositorPreviewLock.lock()
        if let hit = compositorPreviewFiles.firstIndex(where: { $0.identity == source.identity }) {
            let entry = compositorPreviewFiles.remove(at: hit)
            compositorPreviewFiles.append(entry)
            compositorPreviewLock.unlock()
            return entry.file
        }
        compositorPreviewSerial += 1
        let serial = compositorPreviewSerial
        compositorPreviewLock.unlock()

        restartLock.lock()
        let directory = cache?.sessionDir.appendingPathComponent("preview", isDirectory: true)
        let tag = savedVideoConfig?.codecTagOverride
        let color = savedVideoConfig?.colorOverride
        restartLock.unlock()
        guard let directory else { return nil }
        let staging = directory.appendingPathComponent("staging", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)) != nil,
              let built = CompositorPreviewBuilder.build(
                initData: source.initData, segmentURL: source.segmentURL,
                durationSeconds: source.durationSeconds, codecTagOverride: tag, colorOverride: color,
                stagingDir: staging) else { return nil }
        let url = directory.appendingPathComponent("seg\(source.segmentIndex)-\(serial).mp4")
        guard (try? built.file.write(to: url)) != nil else { return nil }
        let file = CompositorPreviewFile(url: url, startSeconds: source.startSeconds,
                                         durationSeconds: source.durationSeconds)
        compositorPreviewLock.lock()
        compositorPreviewFiles.append((source.identity, file))
        var evicted: [URL] = []
        while compositorPreviewFiles.count > Self.compositorPreviewFileLimit {
            evicted.append(compositorPreviewFiles.removeFirst().file.url)
        }
        compositorPreviewLock.unlock()
        for old in evicted { try? FileManager.default.removeItem(at: old) }
        return file
    }

    /// The plan entry holding `seconds`: the last one starting at or before it. Seconds before the
    /// first entry belong to it, a gap past the last one's end to nothing.
    nonisolated static func planIndex(containing seconds: Double, in plan: [Segment]) -> Int? {
        guard seconds.isFinite, let first = plan.first else { return nil }
        if seconds < first.startSeconds { return 0 }
        var low = 0, high = plan.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if plan[mid].startSeconds <= seconds { low = mid } else { high = mid - 1 }
        }
        let entry = plan[low]
        return seconds < entry.startSeconds + max(entry.durationSeconds, 0) || low < plan.count - 1 ? low : nil
    }

    /// The preview for a position outside the resident window: the keyframe that opens its plan
    /// segment, read off the source by a side demuxer as the I-frame rendition reads it, wrapped
    /// with the session's own sample entry, `dvcC` and `colr`. Nothing is decoded; the compositor
    /// colours it like the resident preview. Skipped when a newer request arrived meanwhile.
    private func sourceKeyframePreviewFile(atSeconds seconds: Double, request: Int) -> CompositorPreviewFile? {
        restartLock.lock()
        let plan = segmentPlan
        let directory = cache?.sessionDir.appendingPathComponent("preview", isDirectory: true)
        let allowed = previewReadsSource
        restartLock.unlock()
        guard allowed, let directory, let index = Self.planIndex(containing: seconds, in: plan) else { return nil }
        let identity = "plan:\(index)"
        compositorPreviewLock.lock()
        if let hit = compositorPreviewFiles.firstIndex(where: { $0.identity == identity }) {
            let entry = compositorPreviewFiles.remove(at: hit)
            compositorPreviewFiles.append(entry)
            compositorPreviewLock.unlock()
            return entry.file
        }
        compositorPreviewLock.unlock()

        guard let (keyframes, builder) = previewKeyframeSource(plan: plan, directory: directory) else { return nil }
        let isStale: () -> Bool = { [weak self] in
            guard let self else { return true }
            self.compositorPreviewLock.lock()
            defer { self.compositorPreviewLock.unlock() }
            return self.compositorPreviewRequest != request
        }
        guard let payload = keyframes.keyframePayload(at: index, isStale: isStale) else { return nil }
        let segment = plan[index]
        guard let built = builder.build(payload: payload, durationSeconds: segment.durationSeconds) else {
            return nil
        }

        compositorPreviewLock.lock()
        compositorPreviewSerial += 1
        let serial = compositorPreviewSerial
        compositorPreviewLock.unlock()
        let url = directory.appendingPathComponent("plan\(index)-\(serial).mp4")
        guard (try? (built.initSegment + built.fragment).write(to: url)) != nil else { return nil }
        let file = CompositorPreviewFile(url: url, startSeconds: segment.startSeconds,
                                         durationSeconds: segment.durationSeconds)
        compositorPreviewLock.lock()
        compositorPreviewFiles.append((identity, file))
        var evicted: [URL] = []
        while compositorPreviewFiles.count > Self.compositorPreviewFileLimit {
            evicted.append(compositorPreviewFiles.removeFirst().file.url)
        }
        compositorPreviewLock.unlock()
        for old in evicted { try? FileManager.default.removeItem(at: old) }
        return file
    }

    /// The side reader and builder behind `sourceKeyframePreviewFile`, made on the first request
    /// that needs them and torn down by `stop()`, which drains a read in flight before it frees the
    /// codec parameters the builder reads.
    private func previewKeyframeSource(plan: [Segment], directory: URL)
        -> (IFrameRendition, PreviewKeyframeBuilder)? {
        restartLock.lock()
        defer { restartLock.unlock() }
        if let previewKeyframes, let previewKeyframeBuilder { return (previewKeyframes, previewKeyframeBuilder) }
        guard previewReadsSource, let cfg = savedVideoConfig, !plan.isEmpty else { return nil }
        let staging = directory.appendingPathComponent("source-staging", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)) != nil
        else { return nil }
        let builder = PreviewKeyframeBuilder(IFrameFragmentBuilder(
            video: MP4SegmentMuxer.VideoConfig(
                codecpar: cfg.codecpar, timeBase: cfg.timeBase,
                codecTagOverride: cfg.codecTagOverride, doviConfig: cfg.doviConfig,
                colorOverride: cfg.colorOverride, extradataOverride: cfg.extradataOverride,
                convertsAnnexBSamples: cfg.convertsAnnexBSamples,
                nalFramingLatch: cfg.nalFramingLatch),
            stagingDir: staging))
        let entries = plan.map {
            IFrameRendition.Entry(startPts: $0.startPts, startSeconds: $0.startSeconds,
                                  durationSeconds: $0.durationSeconds)
        }
        let keyframes = makeKeyframeRendition(
            config: cfg, entries: entries,
            cache: IFramePayloadCache(directory: directory.appendingPathComponent("payloads", isDirectory: true)),
            format: .keyframes, buildFragment: { _, _, _ in nil }, custom: nil)
        previewKeyframes = keyframes
        previewKeyframeBuilder = builder
        EngineLog.emit("[HLSVideoEngine] compositor preview: source keyframe reader ready "
                       + "(segments=\(plan.count))", category: .session)
        return (keyframes, builder)
    }

    // MARK: - Keyframe still ladder

    /// A rung ready to decode: one keyframe at file time 0, with the plan span it opens.
    struct StillLadderFrame: Sendable {
        let segmentIndex: Int
        let startSeconds: Double
        let durationSeconds: Double
        let initData: Data
        let fragment: Data

        func makeReader() -> DataIOReader { DataIOReader(parts: [initData, fragment]) }
    }

    /// One 1 Hz tick from the engine: reads the next rung when the link is idle. Never blocks; the
    /// read runs on the ladder's own queue, one at a time.
    func stillLadderTick(playheadPlaylistSeconds playhead: Double, forwardBufferSeconds: Double) {
        guard playhead.isFinite else { return }
        stillLadderLock.lock()
        stillLadderPlayhead = playhead
        stillLadderLock.unlock()
        stillLadderStep(playhead: playhead, forwardBufferSeconds: forwardBufferSeconds)
    }

    /// A window rung that landed asks for the next one at once instead of waiting for the tick, on
    /// the newest playhead and a fresh buffer reading. The link check still runs before each read.
    private func chainStillLadderRung() {
        stillLadderLock.lock()
        let playhead = stillLadderPlayhead
        stillLadderLock.unlock()
        guard let playhead else { return }
        stillLadderStep(playhead: playhead,
                        forwardBufferSeconds: contiguousForwardReadAheadSeconds(playlistSeconds: playhead))
    }

    private func stillLadderStep(playhead: Double, forwardBufferSeconds: Double) {
        guard !isLiveSession, playhead.isFinite else { return }
        let now = DispatchTime.now()
        stillLadderLock.lock()
        let started = stillLadderStartedAt
        let busy = stillLadderReadInFlight
        let sinceLast = stillLadderLastRungAt.map { Self.seconds(from: $0, to: now) }
        let skipped = stillLadderCached.union(stillLadderFailures.filter { $0.value >= 2 }.keys)
        stillLadderLock.unlock()
        guard !busy, let started else { return }

        restartLock.lock()
        let prefetching = iFramePrefetchActive
        let eligible = stillLadderEligible || prefetching
        let buildsJPEG: Bool
        if prefetching, case .jpeg = iFrameRendition?.format { buildsJPEG = true } else { buildsJPEG = false }
        let plan = segmentPlan
        let segmentCache = cache
        let iFrameWindow = iFrameWindowSegments
        restartLock.unlock()
        guard eligible, let last = plan.last else { return }

        // The rendition reads every I-frame off the source, resident or not, so nothing is skipped
        // for it.
        let resident = prefetching ? [] : segmentCache?.residentIndexRanges() ?? []
        let starts = plan.map(\.startSeconds)
        let window = prefetching ? iFrameWindow : 0
        guard let index = KeyframeStillLadder.nextRung(
            segmentStarts: starts, totalSeconds: last.startSeconds + last.durationSeconds,
            playheadSeconds: playhead, fineWindowSegments: window, isCached: { skipped.contains($0) },
            isResident: { idx in resident.contains { $0.contains(idx) } }) else {
            // Rungs inside the resident window were skipped, so a window that moves on can open
            // the ladder again: this only keeps the line to one per completion.
            stillLadderLock.lock()
            let firstTime = !stillLadderComplete
            stillLadderComplete = true
            let count = stillLadderCached.count
            stillLadderLock.unlock()
            if firstTime {
                EngineLog.emit("[StillLadder] complete: \(count) rungs cached", category: .session)
            }
            return
        }
        let center = KeyframeStillLadder.planIndex(atOrBefore: playhead, in: starts) ?? 0
        let inWindow = window > 0 && abs(index - center) <= window

        let origin = OriginRequestBudget.shared.snapshot(for: sourceURL)
        let link = KeyframeStillLadder.LinkState(
            restartInFlight: restartInFlight,
            seeking: sideReaderLinkGate?.state.seeking ?? false,
            forwardBufferSeconds: forwardBufferSeconds,
            originInflight: origin?.inflight ?? 0,
            originWaiting: origin?.waiting ?? 0,
            originPaced: origin?.paced ?? false,
            originSerial: OriginRequestBudget.shared.requiresSerialRequests(sourceURL),
            secondsSinceOriginRefusal: origin?.secondsSinceLastRefusal,
            secondsSinceSessionStart: Self.seconds(from: started, to: now),
            secondsSinceLastRung: sinceLast,
            minimumSpacingSeconds: inWindow ? KeyframeStillLadder.fineWindowSpacingSeconds
                : KeyframeStillLadder.rungSpacingSeconds)
        guard KeyframeStillLadder.linkIsIdle(link) else { return }

        guard let source = makeStillLadderSource(plan: plan) else { return }
        // The JPEG fragment cache holds 128, so only the window around the playhead is built ahead.
        let buildsFragment = buildsJPEG && inWindow

        stillLadderLock.lock()
        // A chained step and the engine tick can both get here; only one of them reads.
        guard !stillLadderReadInFlight else { stillLadderLock.unlock(); return }
        stillLadderReadInFlight = true
        stillLadderComplete = false
        stillLadderLastRungAt = now
        stillLadderLock.unlock()
        stillLadderQueue.async { [weak self] in
            let started = DispatchTime.now()
            let payload = source.keyframes.prefetch(at: index, buildsFragment: buildsFragment)
            guard let self else { return }
            let ms = Self.seconds(from: started, to: .now()) * 1000
            self.stillLadderLock.lock()
            self.stillLadderReadInFlight = false
            if payload != nil {
                self.stillLadderCached.insert(index)
            } else {
                self.stillLadderFailures[index, default: 0] += 1
            }
            let count = self.stillLadderCached.count
            self.stillLadderLock.unlock()
            EngineLog.emit("[StillLadder] rung idx=\(index) at \(String(format: "%.0f", starts[index]))s "
                           + (payload.map { "read \($0.count) B" } ?? "not read")
                           + " in \(String(format: "%.0f", ms))ms (\(count) cached)",
                           category: .session,
                           level: payload == nil || count == 1 || count % 25 == 0 ? .info : .verbose)
            // A miss waits for the tick, so a failing origin is not asked again in a tight loop.
            if payload != nil, inWindow { self.chainStillLadderRung() }
        }
    }

    /// The cached rung that answers a scrub at `seconds` (playlist/output axis), built into a
    /// standalone fMP4. Cache only: a miss never touches the source.
    func stillLadderFrame(atSeconds seconds: Double) -> StillLadderFrame? {
        guard !isLiveSession, seconds.isFinite else { return nil }
        stillLadderLock.lock()
        let cached = Array(stillLadderCached)
        stillLadderLock.unlock()
        guard !cached.isEmpty else { return nil }
        restartLock.lock()
        let plan = segmentPlan
        // A rendition-only ladder has no preview builder that is right for this session.
        let source = stillLadderEligible ? stillLadderSource : nil
        restartLock.unlock()
        guard let source,
              let index = KeyframeStillLadder.answeringRung(
                for: seconds, segmentStarts: plan.map(\.startSeconds), cached: cached) else { return nil }
        guard let payload = source.keyframes.cachedKeyframePayload(at: index) else {
            stillLadderLock.lock()
            stillLadderCached.remove(index)
            stillLadderLock.unlock()
            return nil
        }
        let segment = plan[index]
        guard let built = source.builder.build(payload: payload, durationSeconds: segment.durationSeconds)
        else { return nil }
        return StillLadderFrame(segmentIndex: index, startSeconds: segment.startSeconds,
                                durationSeconds: segment.durationSeconds,
                                initData: built.initSegment, fragment: built.fragment)
    }

    /// The ladder's own side reader and builder, made on the first rung. Its reads are gated on the
    /// origin having nothing in flight, checked again right before each one.
    func makeStillLadderSource(plan: [Segment])
        -> (keyframes: IFrameRendition, builder: PreviewKeyframeBuilder)? {
        restartLock.lock()
        defer { restartLock.unlock() }
        if let stillLadderSource { return stillLadderSource }
        guard stillLadderEligible || iFramePrefetchActive, let cfg = savedVideoConfig, !plan.isEmpty,
              let directory = cache?.sessionDir.appendingPathComponent("still-ladder", isDirectory: true)
        else { return nil }
        let staging = directory.appendingPathComponent("staging", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)) != nil
        else { return nil }
        let builder = PreviewKeyframeBuilder(IFrameFragmentBuilder(
            video: MP4SegmentMuxer.VideoConfig(
                codecpar: cfg.codecpar, timeBase: cfg.timeBase,
                codecTagOverride: cfg.codecTagOverride, doviConfig: cfg.doviConfig,
                colorOverride: cfg.colorOverride, extradataOverride: cfg.extradataOverride,
                convertsAnnexBSamples: cfg.convertsAnnexBSamples,
                nalFramingLatch: cfg.nalFramingLatch),
            stagingDir: staging))
        let entries = plan.map {
            IFrameRendition.Entry(startPts: $0.startPts, startSeconds: $0.startSeconds,
                                  durationSeconds: $0.durationSeconds)
        }
        let url = sourceURL
        if iFramePrefetchActive, let rendition = iFrameRendition {
            let made = (rendition, builder)
            stillLadderSource = made
            EngineLog.emit("[StillLadder] reading through the I-frame rendition (segments=\(plan.count), "
                           + "window=\(iFrameWindowSegments), format=\(rendition.format.logName))",
                           category: .session)
            return made
        }
        guard stillLadderEligible else { return nil }
        let keyframes = makeKeyframeRendition(
            config: cfg, entries: entries,
            cache: IFramePayloadCache(directory: directory.appendingPathComponent("payloads", isDirectory: true),
                                      byteLimit: KeyframeStillLadder.payloadByteLimit),
            format: .keyframes, buildFragment: { _, _, _ in nil }, custom: nil,
            sourceReadsAllowed: {
                let origin = OriginRequestBudget.shared.snapshot(for: url)
                return (origin?.inflight ?? 0) == 0 && (origin?.waiting ?? 0) == 0
                    && !(origin?.paced ?? false)
                    && !OriginRequestBudget.shared.requiresSerialRequests(url)
            })
        let made = (keyframes, builder)
        stillLadderSource = made
        EngineLog.emit("[StillLadder] side reader ready (segments=\(plan.count), serial origin="
                       + "\(OriginRequestBudget.shared.requiresSerialRequests(url)))", category: .session)
        return made
    }

    /// AE#937: whether a restart replacing a wedged demuxer aborts the stuck read before the fresh
    /// open instead of after it. Only a one-request origin pays for the overlap; elsewhere opening first
    /// keeps the old demuxer usable when the reopen fails.
    nonisolated static func abortsWedgedReadBeforeReopen(oldPumpExited: Bool, originSerial: Bool) -> Bool {
        !oldPumpExited && originSerial
    }

    private nonisolated static func seconds(from earlier: DispatchTime, to later: DispatchTime) -> Double {
        Double(later.uptimeNanoseconds &- earlier.uptimeNanoseconds) / 1_000_000_000
    }

    /// The whole resident segment holding `seconds` as a video-only fMP4, and how far past the
    /// segment's first frame `seconds` lies: what the held picture of an audio switch shows for a
    /// source only the compositor colours. One file at a time; building the next removes the previous.
    func compositorHoldFile(atSeconds seconds: Double) -> (url: URL, offsetSeconds: Double)? {
        guard previewNeedsCompositor, !isLiveSession, seconds.isFinite,
              let source = scrubThumbnailSource(atSeconds: seconds) else { return nil }
        restartLock.lock()
        let directory = cache?.sessionDir.appendingPathComponent("preview", isDirectory: true)
        let tag = savedVideoConfig?.codecTagOverride
        let color = savedVideoConfig?.colorOverride
        restartLock.unlock()
        guard let directory else { return nil }
        let staging = directory.appendingPathComponent("hold-staging", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)) != nil,
              let built = CompositorPreviewBuilder.build(
                initData: source.initData, segmentURL: source.segmentURL,
                durationSeconds: source.durationSeconds, codecTagOverride: tag, colorOverride: color,
                stagingDir: staging, content: .wholeSegment) else { return nil }
        compositorPreviewLock.lock()
        compositorPreviewSerial += 1
        let serial = compositorPreviewSerial
        let previous = compositorHoldURL
        compositorPreviewLock.unlock()
        let url = directory.appendingPathComponent("hold\(source.segmentIndex)-\(serial).mp4")
        guard (try? built.file.write(to: url)) != nil else { return nil }
        compositorPreviewLock.lock()
        compositorHoldURL = url
        compositorPreviewLock.unlock()
        if let previous { try? FileManager.default.removeItem(at: previous) }
        let offset = min(max(0, seconds - source.startSeconds + built.compositionDelaySeconds), source.durationSeconds)
        return (url, offset)
    }

    /// Preserve the original zero-argument function type for hosts storing a stop callback.
    public func stop() { stop(reason: .sessionStopped) }

    public func stop(reason: SessionCacheCleanupReason) {
        preparedServe = nil
        cancelResidentRangesPublish()
        // Sodalite#32: drop the tap routes first so a pump still draining its last packets no-ops
        // instead of decoding into stores being torn down.
        subtitleTapLock.lock()
        subtitleTapRoutes.removeAll()
        subtitleTapLock.unlock()
        // AE#1095: read before the plan and the axis are cleared below. A candidate that a failed
        // prepare never adopted is let go here too.
        parkedCandidate?.discard(reason: "the session that matched it stopped before adopting")
        parkedCandidate = nil
        let parking = reason == .sessionStopped && parksSegmentsAtStop ? parkingSnapshot() : nil
        parksSegmentsAtStop = false
        // Snapshot resources under the lock, then clear instance state and hand them to a
        // detached cleanup task (#10: SwiftUI releases @State on main; detach avoids a 3 s freeze
        // while the pump exits a parked HTTP byte-range read).
        restartLock.lock()
        sessionEpoch &+= 1
        retentionClaim?.release()
        retentionClaim = nil
        let diskLink = storeDiskLink
        storeDiskLink = nil
        let p = producer
        producer = nil
        liveRecoveryProducer = nil
        anchorShiftLock.lock()
        lateAudioStarts = []
        anchorShiftLock.unlock()
        let s = server
        server = nil
        let c = cache
        cache = nil
        let cacheStatusCallback = onSessionCacheStatusChanged
        let cacheRequestedBudget = requestedSessionCacheBudgetBytes.map { max(0, $0) }
        let cacheEffectiveBudget = sessionCacheBaseEffectiveBytes
        let cacheVolumeSafetyLimit = sessionCacheVolumeSafetyLimitBytes
        let cacheCapability: SessionCacheCapability = isLiveSession ? .unsupported : .active
        compositorPreviewLock.lock()
        compositorPreviewFiles.removeAll()
        compositorHoldURL = nil
        compositorPreviewLock.unlock()
        let ab = audioBridge
        audioBridge = nil
        let d = demuxer
        demuxer = nil
        let sd = sideAudioDemuxer
        sideAudioDemuxer = nil
        // Preopened demuxer: nil if start() consumed it; close is idempotent.
        let preopened = preopenedDemuxer
        preopenedDemuxer = nil
        let prov = provider
        provider = nil
        let iFrames = iFrameRendition
        iFrameRendition = nil
        let previewFrames = previewKeyframes
        previewKeyframes = nil
        let previewBuilder = previewKeyframeBuilder
        previewKeyframeBuilder = nil
        let ladder = stillLadderSource
        stillLadderSource = nil
        stillLadderEligible = false
        iFramePrefetchActive = false
        closeUnusedCustomIFrameReader()
        savedVideoConfig = nil
        savedAudioConfig = nil
        let transcoder = videoTranscoder
        videoTranscoder = nil
        let ownedParams = ownedCodecParams
        ownedCodecParams = []
        let reopening = reopenDemuxer
        reopenDemuxer = nil
        let restartReopening = restartReopenDemuxer
        restartReopenDemuxer = nil
        // #199: factory-vended ingest reader feeding the current demuxer; session-owned, closed here.
        let reopenReader = reopenCustomReader
        reopenCustomReader = nil
        segmentPlan = []
        restartLock.unlock()
        reopening?.markClosed()
        // The restart that opened it closes it once it sees the epoch moved.
        restartReopening?.markClosed()
        // Close before waitForFinish: cancels the reader's FIFO so a pump parked in a blocking
        // custom-IO read unblocks (mirrors markClosed for URL demuxers). Permanent session stop
        // also invalidates any reopen ingest reader's tune-scoped URLSession.
        if let ingestReopen = reopenReader as? HLSLiveIngestReader {
            ingestReopen.invalidateTransport()
        } else {
            reopenReader?.close()
        }

        p?.stop()

        // Wake LL-HLS blocking-reload waiters; without this they sleep out their full 18-30 s timeout.
        prov?.cancelWaiters()
        prov?.setIFrameSource(nil)

        // markClosed unblocks a live pump parked in the AVIO reconnect loop (exits on closed flag,
        // not the producer cancel flag). Without this, waitForFinish blocks ~3 s while reconnects
        // storm against a superseded transcode, polluting the next session.
        d?.markClosed()
        sd?.markClosed()
        preopened?.markClosed()
        // Shared source bytes: detach the disk tier before detached cleanup closes the
        // segment cache and deletes its session folder, so its resident-set callback cannot clobber
        // a replacement session's allowance and no disk reads or spills touch the deleted directory.
        diskLink?.detach()

        // Detached cleanup: producer waitForFinish must precede demuxer/cache/server close
        // (pump accesses them during unwind). ownedParams released last (pump read them).
        BlockingWork.detached {
            iFrames?.shutdown()
            previewFrames?.shutdown()
            previewBuilder?.close()
            ladder?.keyframes.shutdown()
            ladder?.builder.close()
            let producerFinished = p?.waitForFinish(timeout: 3.0) ?? true
            s?.stop()
            if let c {
                // A pump still unwinding could store into the cache while it is being emptied, so
                // only a finished one parks.
                if let parking, producerFinished { Self.park(cache: c, snapshot: parking) }
                _ = c.close(reason: reason)
                cacheStatusCallback?(c.status(
                    route: .loopbackFMP4,
                    requestedBudgetBytes: cacheRequestedBudget,
                    baseEffectiveBudgetBytes: cacheEffectiveBudget,
                    volumeSafetyLimitBytes: cacheVolumeSafetyLimit,
                    capability: cacheCapability
                ))
            }
            ab?.close()
            d?.close()
            sd?.close()
            preopened?.close()
            transcoder?.invalidate()
            _ = ownedParams
        }
    }

    deinit {
        stop(reason: .sessionStopped)
    }

    // MARK: - I-frame rendition (AE#682)

    /// `sourceIsHDR` picks the format: AVKit shows no scrub thumbnail from a PQ or Dolby Vision
    /// keyframe, so those sessions serve tone-mapped JPEG stills instead of the keyframes themselves.
    private func makeIFrameRendition(plan: [Segment], cache segmentCache: SegmentCache,
                                     sourceIsHDR: Bool) -> IFrameRendition? {
        guard let cfg = savedVideoConfig, !plan.isEmpty else { return nil }
        let directory = segmentCache.sessionDir.appendingPathComponent("iframes", isDirectory: true)
        let staging = directory.appendingPathComponent("staging", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            EngineLog.emit("[HLSVideoEngine] i-frame rendition: staging dir failed: \(error)",
                           category: .session)
            return nil
        }
        let keyframeBuilder = IFrameFragmentBuilder(
            video: MP4SegmentMuxer.VideoConfig(
                codecpar: cfg.codecpar, timeBase: cfg.timeBase,
                codecTagOverride: cfg.codecTagOverride, doviConfig: cfg.doviConfig,
                colorOverride: cfg.colorOverride, extradataOverride: cfg.extradataOverride,
                convertsAnnexBSamples: cfg.convertsAnnexBSamples,
                nalFramingLatch: cfg.nalFramingLatch, stereo: cfg.stereo,
                // The I-frame rendition presents at the main rendition's size, or trick play jumps.
                declaredPictureArea: cfg.declaredPictureArea),
            stagingDir: staging)
        let format: IFrameRenditionFormat
        let buildFragment: (Data, Int, IFrameRendition.Entry) -> IFrameFragmentBuilder.Output?
        let par = cfg.codecpar.pointee
        if sourceIsHDR, let size = IFrameJPEGBuilder.size(
            codedWidth: Int(par.width), codedHeight: Int(par.height),
            sarNum: par.sample_aspect_ratio.num, sarDen: par.sample_aspect_ratio.den) {
            let jpeg = IFrameJPEGBuilder(keyframe: keyframeBuilder, width: size.width, height: size.height)
            let shortest = plan.map(\.durationSeconds).filter { $0 > 0 }.min() ?? 1
            format = .jpeg(width: size.width, height: size.height,
                           bandwidth: IFrameJPEGBuilder.bandwidth(shortestSegmentSeconds: shortest))
            buildFragment = { payload, index, entry in
                jpeg.build(payload: payload, index: index,
                           startSeconds: entry.startSeconds, durationSeconds: entry.durationSeconds)
            }
        } else {
            format = .keyframes
            buildFragment = { payload, index, entry in
                keyframeBuilder.build(payload: payload, index: index,
                                      startSeconds: entry.startSeconds, durationSeconds: entry.durationSeconds)
            }
        }
        // The side reader owns the clone from here; `stop()` must not close it a second time.
        let custom = customIFrameReader
        customIFrameReader = nil
        let entries = plan.map {
            IFrameRendition.Entry(startPts: $0.startPts, startSeconds: $0.startSeconds,
                                  durationSeconds: $0.durationSeconds)
        }
        return makeKeyframeRendition(
            config: cfg, entries: entries,
            // With the ladder prefetching into it, this cache holds the rungs too, and the ladder then
            // keeps no cache of its own.
            cache: IFramePayloadCache(directory: directory.appendingPathComponent("payloads", isDirectory: true),
                                      byteLimit: generatesBackgroundScrubPreviews
                                          ? KeyframeStillLadder.payloadByteLimit : 64 * 1024 * 1024),
            format: format, buildFragment: buildFragment, custom: custom)
    }

    /// The side-read half every keyframe consumer shares: a demuxer of its own on the source, the
    /// P7 conversion the playing samples get, and the gates that keep it off a busy or serial origin.
    private func makeKeyframeRendition(
        config cfg: HLSSegmentProducer.StreamConfig,
        entries: [IFrameRendition.Entry],
        cache: IFramePayloadCache,
        format: IFrameRenditionFormat,
        buildFragment: @escaping (Data, Int, IFrameRendition.Entry) -> IFrameFragmentBuilder.Output?,
        custom: (reader: IOReader, formatHint: String?)?,
        sourceReadsAllowed readsAllowedOverride: (() -> Bool)? = nil
    ) -> IFrameRendition {
        let framing = cfg.nalFramingOverride ?? A53SEIParser.nalFraming(
            codec: cfg.codecpar.pointee.codec_id == AV_CODEC_ID_HEVC ? .hevc : .h264,
            extradata: cfg.codecpar.pointee.extradata.map { UnsafePointer($0) },
            size: Int(cfg.codecpar.pointee.extradata_size))
        let url = sourceURL, headers = sourceHTTPHeaders, headerStore = requestHeaders
        let decryption = openProfile.decryption
        let byteStore = openProfile.sourceByteStore
        let reader = IFrameSideReader(
            open: { dem in
                if let custom {
                    try dem.open(reader: custom.reader, formatHint: custom.formatHint,
                                 profile: DemuxerOpenProfile.iFrameSideDemuxer.withDecryption(decryption))
                } else {
                    try dem.open(url: url, extraHeaders: headers,
                                 profile: DemuxerOpenProfile.iFrameSideDemuxer.withRequestHeaders(headerStore)
                                    .withDecryption(decryption)
                                    // Shared source bytes: keyframes the session holds are
                                    // store hits, and fetched ones are there for the pump.
                                    .withSourceByteStore(byteStore),
                                 isLive: false)
                }
            },
            cleanup: { custom?.reader.close() },
            convertP7ToProfile81: cfg.convertP7ToProfile81,
            hdr10PlusDolbyVision: cfg.hdr10PlusDolbyVision,
            nalFraming: framing,
            stripHDR10PlusCodec: stripsHDR10Plus ? cfg.codecpar.pointee.codec_id : nil)
        return IFrameRendition(
            entries: entries,
            cache: cache,
            format: format,
            readPayload: { reader.payload(startPts: $0.startPts) },
            buildFragment: buildFragment,
            waitForLink: { [weak self] shouldStop in
                // A seek or a producer restart owns the link for a moment; a thumbnail can wait that
                // out, but not ordinary fetching, or it would stall whenever the pump is busy.
                let deadline = Date().addingTimeInterval(2)
                while Date() < deadline, !shouldStop(), let self,
                      self.restartInFlight || (self.sideReaderLinkGate?.state.seeking ?? false) {
                    Thread.sleep(forTimeInterval: 0.05)
                }
            },
            // The budget learns its limits mid-session (a 429 halves them and arms a pacer), so the
            // check `start()` made is repeated before every read. A custom reader has no origin.
            sourceReadsAllowed: readsAllowedOverride ?? {
                custom != nil || !(OriginRequestBudget.shared.requiresSerialRequests(url)
                                   || OriginRequestBudget.shared.isPaced(url))
            },
            interruptReads: { reader.interrupt() },
            closeReader: { reader.close() })
    }

    /// Stop answering I-frame requests. The shutdown waits for a read in flight, so it runs off the
    /// caller's thread; the provider is cleared first, so no new request reaches the rendition. The
    /// reference stays, because `stop()` has to drain the same shutdown before it frees the codec
    /// parameters the builder reads.
    private func tearDownIFrameRendition() {
        provider?.setIFrameSource(nil)
        guard let rendition = iFrameRendition else { return }
        // The ladder read into this rendition's cache, which the shutdown deletes; it starts over on
        // a reader of its own.
        restartLock.lock()
        iFramePrefetchActive = false
        let ladderShared = stillLadderSource?.keyframes === rendition
        if ladderShared { stillLadderSource = nil }
        restartLock.unlock()
        if ladderShared {
            stillLadderLock.lock()
            stillLadderCached.removeAll()
            stillLadderFailures.removeAll()
            stillLadderLock.unlock()
        }
        DispatchQueue.global(qos: .utility).async { rendition.shutdown() }
    }

    private func closeUnusedCustomIFrameReader() {
        customIFrameReader?.reader.close()
        customIFrameReader = nil
    }

    // MARK: - Producer construction + restart

    /// Allocate a new `HLSSegmentProducer` at the given segment index (initial bring-up and scrub restarts).
    func makeProducer(
        baseIndex: Int,
        liveReopenOutputEndSeconds: Double? = nil
    ) throws -> HLSSegmentProducer {
        guard let dem = demuxer, let cache = cache, let cfg = savedVideoConfig else {
            throw HLSVideoEngineError.notStarted
        }

        // Scan-forward + dynamic-shift: producer scans for the first AV_PKT_FLAG_KEY packet whose
        // presentation time reaches videoTarget (a plan-boundary PTS; judging by DTS dropped the
        // anchor IRAP under B-frame reorder, AE#169 round 3), then computes
        // shift = actualFirstDts - desiredFirstTfdt and applies it to all subsequent packets.
        // Audio target set dynamically after video lands.
        let videoTarget: Int64
        let desiredVideoTfdt: Int64
        let desiredAudioTfdt: Int64
        if let endSeconds = liveReopenOutputEndSeconds {
            // Live reopen: no scan target (join head), but tfdt must continue where the
            // failed producer's last segment ended (seam carries #EXT-X-DISCONTINUITY).
            videoTarget = Int64.min
            desiredVideoTfdt = sourceVideoTbSeconds > 0
                ? Int64(endSeconds / sourceVideoTbSeconds)
                : 0
            desiredAudioTfdt = savedAudioConfig.map {
                av_rescale_q(desiredVideoTfdt, cfg.timeBase, $0.sourceTimeBase)
            } ?? 0
        } else if baseIndex > 0, baseIndex < segmentPlan.count {
            videoTarget = segmentPlan[baseIndex].startPts
            // The produced timeline continues at the segment's ADVERTISED item-axis start, never at
            // its (possibly backed-off) source boundary: `startPts` is a gate/seek target chosen to sit
            // at-or-below the segment's IRAP (AE#268), while `startSeconds` is what the playlist told
            // AVPlayer this segment starts at. Identical for the keyframe and uniform plans, where the
            // boundary is the item-axis start plus the anchor.
            desiredVideoTfdt = sourceVideoTbSeconds > 0
                ? Int64((segmentPlan[baseIndex].startSeconds / sourceVideoTbSeconds).rounded())
                : segmentPlan[baseIndex].startPts - firstKeyframePts
            // Rescale into source audio TB (not bridge.inputTimeBase=1/48000). The pre-fix bug
            // was FLAC-bridge-only: shift=-152485195 (off by 48x); stream-copy unaffected.
            desiredAudioTfdt = savedAudioConfig.map {
                av_rescale_q(desiredVideoTfdt, cfg.timeBase, $0.sourceTimeBase)
            } ?? 0
        } else {
            videoTarget = Int64.min
            desiredVideoTfdt = 0
            desiredAudioTfdt = 0
        }

        // Segment boundary slice: startPts per segment + endPts of final (producer upper bound).
        // Lower bound clamped: live reopen passes baseIndex > segmentPlan.count (empty plan).
        let plannedSegs = segmentPlan[min(baseIndex, segmentPlan.count)..<segmentPlan.count]
        var segmentBoundaries: [Int64] = plannedSegs.map { $0.startPts }
        if let last = plannedSegs.last {
            segmentBoundaries.append(last.endPts)
        }

        let producerEpoch = nextProducerEpoch()
        let prod = HLSSegmentProducer(
            demuxer: dem,
            videoStreamIndex: videoStreamIndex,
            video: cfg,
            audio: savedAudioConfig,
            sideAudioDemuxer: sideAudioDemuxer,
            cache: cache,
            baseIndex: baseIndex,
            // VOD takes its cuts from the plan; this only turns the pump's relaxed lead into segments,
            // so a finer plan has to say how fine it is.
            targetSegmentDurationSeconds: min(liveCutTargetSeconds, plannedVODCut.targetSeconds),
            videoFallbackDurationPts: videoFallbackDurationPts,
            audioFallbackDurationPts: audioFallbackDurationPts,
            restartTargetVideoPts: videoTarget,
            boundaryClaimsRandomAccess: planBoundariesClaimRandomAccess,
            boundaryFollowsPlaylist: planBoundariesFollowPlaylist,
            planBoundaryAxis: planBoundaryAxis,
            keyframeReachTicks: Array(planKeyframeReachTicks.dropFirst(min(baseIndex, planKeyframeReachTicks.count))),
            closedCaptionStreamIndex: closedCaptionStreamIndexForSession,
            subtitleTapStreamIndices: Set(nativeSubtitleSourceStreamIndicesForSession.compactMap { $0 }),
            subtitlePacketStreamIndices: allEmbeddedSubtitleStreamIndices,   // #112 rework
            desiredFirstVideoTfdtPts: desiredVideoTfdt,
            desiredFirstAudioTfdtPts: desiredAudioTfdt,
            segmentBoundaries: segmentBoundaries,
            planAnchorVideoPts: firstKeyframePts,
            isLive: isLiveSession,
            // #368: a forward-only chunked archive folds its chunk-seam PTS resets (incl. the
            // libavformat 33-bit wrap correction) the way live folds program boundaries; without
            // it the leap walks the cutter to the plan tail and the session deadlocks.
            foldsSequentialTimeline: sequentialOriginPinsProducerToZero,
            packedSideAudioStartPts: packedSideAudioStartPts,
            packedSideAudioFallbackDurationPts: packedSideAudioFallbackDurationPts,
            packedSideAudioSampleRate: packedSideAudioSampleRate,
            bufferAheadSegments: forwardWindowSegments,
            prefetchDiskBudgetBytes: retentionBudgetBytes,
            // AE#222: nil until a pump proved this source cuts its first segment before any audio packet
            // arrives; from then on every producer of the session muxes moov from this frame.
            audioMoovPrimeFrame: sessionAudioMoovPrimeFrame,
            // AE#366: once one producer has searched the whole source for an audio frame and come
            // back empty, later ones must not repeat the search per revive attempt.
            audioMoovPrimeKnownUnobtainable: sessionAudioMoovPrimeUnobtainable,
            // AE#464: read here rather than pushed, so every producer this session builds (seek
            // restart, live reopen, #99 revive) cuts with the offset currently in force.
            audioDelaySeconds: audioDelaySeconds,
            servesSegmentsProgressively: servesSegmentsProgressively,
            foldsDolbyVisionFEL: foldsDolbyVisionFEL,
            epoch: producerEpoch
        )
        // #240: threaded onto every producer (initial + restart), like the wedge-detector providers
        // below. The side readers read one gate for the whole session, so a restart must not leave
        // a gap where nobody claims the link.
        prod.sideReaderLinkGate = sideReaderLinkGate
        prod.videoPictureTimes = videoPictureTimes
        // AE#1257: a restarted or reopened producer starts an empty ring; the source may resume
        // elsewhere, and a carried ring would put a hole into a recording from the past.
        if isLiveSession, recordingLookbackSeconds > 0 {
            prod.recordingTap.enableLookback(seconds: recordingLookbackSeconds,
                                             descriptors: prod.makeRecordingDescriptors())
        }
        prod.playedMediaLedger = playedMediaLedger
        prod.jocObjectsProbe = jocObjectsProbe
        prod.sourceAnnouncesDiscontinuities = liveSourceAnnouncesDiscontinuities
        prod.audioLossSpacing = audioLossSpacing
        prod.chosenAudio = chosenAudio
        // A new producer starts on the chosen stream again.
        if liveAudioStandInLock.withLock({ defer { liveAudioStandIn = nil }; return liveAudioStandIn != nil }) {
            onLiveAudioStreamChanged?(activeAudioSourceStreamIndex, activeAudioSourceStreamIndex, [])
        }
        prod.onLiveAudioStreamChanged = { [weak self, weak prod] stream, chosen in
            guard let self, let prod, self.isInstalledProducer(producerEpoch) else { return }
            self.liveAudioStandInLock.withLock { self.liveAudioStandIn = stream == chosen ? nil : stream }
            self.onLiveAudioStreamChanged?(stream, chosen, prod.sourceAudioTracks)
        }
        if liveStallClocksLifted { prod.sourceStarvationTimeoutSeconds = 600 }
        prod.onFirstHDR10PlusDetected = { [weak self] in
            self?.notifyHDR10PlusOnce()
        }
        // A replaced producer's late toggle must not overwrite the installed one's state.
        prod.onFelFoldState = { [weak self] state in
            guard let self, self.isInstalledProducer(producerEpoch) else { return }
            self.onDolbyVisionFoldState?(state)
        }
        prod.onAudioHole = { [weak self] from, to, pictureBack in
            // A replaced producer's holes sit on its own shift.
            guard let self, self.isInstalledProducer(producerEpoch) else { return }
            self.noteDamagedStretch(fromItemSeconds: from, toItemSeconds: to, pictureBackSourceSeconds: pictureBack)
        }
        prod.onLateAudioStart = { [weak self] start in
            self?.noteLateAudioStart(start, producerEpoch: producerEpoch)
        }
        prod.onVideoShiftKnown = { [weak self] shiftPts, firstItemTfdtPts, normalizationShiftPts in
            self?.handleVideoShiftKnown(
                shiftPts, firstItemTfdtPts: firstItemTfdtPts,
                normalizationShiftPts: normalizationShiftPts, producerEpoch: producerEpoch)
        }
        prod.onLiveTimelineRebase = { [weak self] shiftPts, seamOutputSeconds in
            self?.handleLiveTimelineRebase(shiftPts, seamOutputSeconds: seamOutputSeconds,
                                           producerEpoch: producerEpoch)
        }
        prod.onPumpFinished = { [weak self, weak prod] reason in
            guard let self, let prod else { return }
            self.handlePumpFinished(prod, reason: reason)
        }
        // #65: let the pump suspend its backpressure wedge detector while AVPlayer is paused (a paused
        // consumer issues no forward fetch; its frozen fetch target is not a wedge). Threaded onto every
        // producer (initial + restart) so the guard survives scrub/audio-switch rebuilds.
        prod.wantsToPlayProvider = playIntentProvider
        #if os(tvOS)
        let isTVOS = true
        #else
        let isTVOS = false
        #endif
        let dvMode = effectiveDvMode
        let servesAsProfile5 = cfg.doviConfig == .rewriteToProfile5
        prod.felFoldUnseenProvider = { [panelPresentsHDRFlag] in
            Self.felFoldIsUnseen(isTVOS: isTVOS, effectiveDvMode: dvMode, servesAsProfile5: servesAsProfile5,
                                 panelPresentsHDR: panelPresentsHDRFlag.withLock { $0 })
        }
        // #93 retest: the rendered clock feeds the wedge detector's fast path (park + both signals
        // frozen -> single-digit detection). Threaded onto every producer like the play-intent guard.
        prod.playbackPositionProvider = currentPlaybackPositionProvider
        // #35/#93 cold-startup: suspend the wedge detector until the first frame lands (pre-roll of a
        // slow high-bitrate DV master must not be misread as a wedge). Threaded onto every producer.
        prod.hasStartedRenderingProvider = hasStartedRenderingProvider
        // AE#446 round 3: the no-cut watchdog's starvation exit tears down the read a closed window
        // is waiting on. Threaded onto every producer like the guards above, so a reopen does not
        // leave the exit unguarded while the consumer is still walking the runway.
        prod.outageRunwayProvider = { [weak self] in
            self?.provider?.outageRunwayAheadOfConsumer ?? false
        }
        // #77 / #131: a live reopen joins the broadcast wherever it is, so it names no position.
        let feedStart = liveReopenOutputEndSeconds == nil && segmentPlan.indices.contains(baseIndex)
            ? Double(segmentPlan[baseIndex].startPts) * Double(cfg.timeBase.num) / Double(cfg.timeBase.den)
            : nil
        let captionFeed = closedCaptionFeedForSession?(feedStart)
        prod.closedCaptionObserver = captionFeed?.packet
        prod.a53CaptionObserver = captionFeed?.a53
        // #260: resolved per frame, so installing an observer mid-session reaches this producer too.
        prod.nativeVideoFrameTimeObserverProvider = { [weak self] in
            self?.nativeVideoFrameTimeObserverSnapshot()
        }
        prod.keepsSegmentFrameTimes = parkingKey != nil   // AE#1319
        prod.reportsResidentFrameTimes = adoptedParkedSegments
        prod.videoPacketTapProvider = { [weak self] in
            self?.videoPacketTapSnapshot()
        }
        prod.stripsHDR10Plus = stripsHDR10Plus
        prod.videoPacketMetadataObserverProvider = { [weak self] in
            self?.videoPacketMetadataObserverSnapshot()
        }
        // Sodalite#32: build the tap routes lazily on the first producer that has stores + stream
        // indices (the host sets both before start()), then wire the tap onto every producer.
        subtitleTapLock.lock()
        let routesEmpty = subtitleTapRoutes.isEmpty
        subtitleTapLock.unlock()
        if routesEmpty, !nativeSubtitleSourceStreamIndicesForSession.isEmpty,
           !nativeSubtitleCueStoresForSession.isEmpty {
            rebuildSubtitleTapRoutes()
        }
        armSubtitleTap(on: prod)
        // Audit HLS-101: the first producer is built before the provider exists and `start()` wires
        // it; every later one (live reopen, in-place rebuild, AE#222 rebuild) is wired here.
        if let prov = provider {
            wireProviderCallbacks(prod, to: prov)
        }
        return prod
    }

    /// The producer-to-provider reports the playlist is built from. A live producer without them
    /// cuts segments the playlist never lists (audit HLS-101).
    func wireProviderCallbacks(_ prod: HLSSegmentProducer, to prov: VideoSegmentProvider) {
        if isLiveSession {
            prov.onLivePlaylistRenewal = { [weak self] in self?.onLivePlaylistRenewal?() }
            prod.onLiveSegmentFinalized = { [weak prov] index, durationSeconds, startPtsSeconds, discontinuous in
                prov?.appendLiveSegment(index: index,
                                        startSeconds: startPtsSeconds,
                                        durationSeconds: durationSeconds,
                                        discontinuous: discontinuous)
            }
            prod.onLiveSegmentSound = { [weak prov] index, first, last in
                prov?.noteLiveSegmentSound(index: index, firstSeconds: first, lastSeconds: last)
            }
            prod.onLiveReadHead = { [weak prov] ptsSeconds in
                prov?.noteLiveReadHead(ptsSeconds: ptsSeconds)
            }
            // AE#443: the runaway park has to sit above the window this session actually serves, or it
            // bounds the window instead of backstopping it, and its enforcement (a sleeping read
            // thread) stops the origin from being drained.
            prod.liveResidentCapProvider = { [weak prov] in prov?.liveResidentParkCap() ?? 0 }
        } else if sequentialOrigin {
            prod.onSequentialSegmentFinalized = { [weak prov] index, durationSeconds in
                prov?.appendSequentialSegmentDuration(index: index, durationSeconds: durationSeconds)
            }
        }
    }

    // MARK: - Live source-loss recovery

    /// Max reopen attempts per lost-source event (AVIO absorbs transient drops internally;
    /// pump exits only on exhausted sources: dead transcode, dropped tuner, blown budget).
    static let liveReopenMaxAttempts = 6

    /// Barren-cycle backstop: an open-then-starve source would cycle forever without this.
    /// After `maxBarrenReopenCycles` consecutive cycles producing no new segment, stop reviving.
    var barrenReopenCycles = 0
    var liveRecoveryHasVerifiedReplay = false
    var liveSourceRequiresNegotiation = false
    var liveRecoveryProducer: HLSSegmentProducer?
    var lastReopenSegmentCount = -1
    static let maxBarrenReopenCycles = 3
    /// Live muxerFailed in-place rebuilds, bounded by progress like the reopen cycles above: new segments
    /// since the last death reset the budget (an hours-long channel legitimately crosses several encoder
    /// restarts, so a session-lifetime gate like the VOD #99 one would be wrong here); consecutive barren
    /// deaths exhaust it and the session halts + delegates to host retune.
    var liveMuxerRebuildCycles = 0
    var lastMuxerRebuildSegmentCount = -1
    static let maxLiveMuxerRebuildCycles = 3

    private func handleVideoShiftKnown(_ shiftPts: Int64, firstItemTfdtPts: Int64,
                                      normalizationShiftPts: Int64, producerEpoch: UInt64) {
        let seconds = shiftPts == Int64.min ? 0 : Double(shiftPts) * sourceVideoTbSeconds
        let seamItemSeconds = Double(firstItemTfdtPts) * sourceVideoTbSeconds
        // Live rebases the whole timeline at a program boundary and nothing older comes back on
        // screen, so its axis is the epoch's own and it publishes here as it always has.
        guard !isLiveSession else {
            guard isInstalledProducer(producerEpoch) else { return }
            // Live has no placement model: the epoch's shift IS the axis, so the displacement this
            // session tracks for VOD stays where it is (nothing below reads it on a live session).
            publishPlaylistShift(seconds, seamItemSeconds: seamItemSeconds)
            return
        }
        // AE#418 round 2: on VOD the axis moves when AVPlayer PLACES this segment, not when the
        // producer writes it. Record what the segment is worth and let the placement publish it; an
        // epoch AVPlayer never fetches from must not move the clock at all.
        let index = segmentIndexForPlaylistTime(seamItemSeconds)
        anchorShiftLock.lock()
        // Audit SEG-104: a restart that was replaced while its first read was in flight can still
        // open its gate. Its epoch describes bytes nobody will store, and recording it would drop
        // the entries at and above its index.
        guard installedProducerEpoch == producerEpoch else {
            anchorShiftLock.unlock()
            EngineLog.emit(
                "[HLSVideoEngine] gate open at seg\(index) from a superseded producer, ignored",
                category: .session)
            return
        }
        // AE#412: a re-cut opens below its boundary on purpose, and AVPlayer places what it produces
        // at its own tfdt, so the epoch is worth nothing to the axis. Recording zero still drops the
        // entries at and above it, which is what the rewrite calls for.
        let isRecut = recutMark?.isOpened(byProducerEpoch: producerEpoch, at: index) == true
        if isRecut { recutMark = nil }
        // PR #533: the run keeps the source-to-item normalization its bytes were written with, even
        // where its opening segment has no placement offset left to carry. Those are the same number
        // only on a source whose timestamps start at zero.
        let axis = EpochAxis(
            presented: seconds,
            carried: normalizationShiftPts == Int64.min
                ? 0 : Double(normalizationShiftPts) * sourceVideoTbSeconds,
            isRecut: isRecut)
        epochAxisByIndex.record(axis, at: index)
        let placementAlreadyHappened = lastPlacedIndex == index
        anchorShiftLock.unlock()
        gateOpenCondition.lock()
        lastGateOpen = (index: index, axis: axis)
        gateOpenCondition.broadcast()
        gateOpenCondition.unlock()
        if placementAlreadyHappened {
            handleSegmentPlaced(at: index)
        }
    }

    /// AE#1211: where a run opening on the segment last served at `index` reads as held from, against
    /// that segment's keyframe (`SegmentLineage.heldStartOffsetSeconds`), 0 when none was served. Kept for every segment, not only an epoch's first: a run AVPlayer
    /// rebuilds at a segment cut inside a running epoch opens on audio routed by its own timestamp,
    /// up to one packet past the boundary. Taken when the bytes were served, so it describes what
    /// AVPlayer holds even if the cache re-adopts or evicts that index before the reading.
    private func heldStartOffset(atSegment index: Int) -> Double {
        anchorShiftLock.lock()
        let offset = segmentDeliveryByIndex[index]?.heldStartOffset
        anchorShiftLock.unlock()
        guard let offset, offset.isFinite else { return 0 }
        return offset
    }

    /// AE#1319: how far a segment's first video sample, normally its keyframe, presents past its advertised
    /// start. A Matroska plan is cut on presentation times, so a keyframe there is off by the frame grid's
    /// rounding only, which counts as nothing. Negative when audio far ahead opened the segment early.
    static func keyframeLead(openingVideoSeconds: Double?, advertisedStart: Double) -> Double {
        guard let openingVideoSeconds else { return 0 }
        let lead = openingVideoSeconds - advertisedStart
        return lead.isFinite && abs(lead) > axisRepublishEpsilonSeconds ? lead : 0
    }

    /// AE#418 round 2: AVPlayer put the segment at `index` into its timeline, so whatever that
    /// segment carries below its advertised start moves the axis by that much.
    ///
    /// Measured with `play --picture-probe` on a fixture whose picture states its own source time,
    /// at re-aims of 1, 3, 5, 7, 9 and 11 s: the offset **composes**. A run keeps the offset it has
    /// across every boundary it plays through (round 1 measured that), and re-placing an overlong
    /// segment adds its offset again on top: a resume that opened 9 s below its boundary reads
    /// `axisErr=-9.000`, and a seek that makes AVPlayer fetch that same segment a second time reads
    /// `-18.000`, not `-9.000` and not the `0.000` round 1 published there.
    ///
    /// Round 1 keyed this to "the run began here" and answered it from the fetch sequence, which is
    /// what the reporter's seek burst falsified: a fetch that does not follow its predecessor happens
    /// while AVPlayer stays inside the run it is already playing, and the axis was then dropped to
    /// zero under a picture that had not moved. Reproduced on the fixture (`start 53`, seek to 80:
    /// `capErr=-8.983`), and gone once the axis only ever moves by what a placed segment is worth.
    func handleSegmentPlaced(at index: Int) {
        guard !isLiveSession else { return }
        anchorShiftLock.lock()
        lastPlacedIndex = index
        // AE#448: the table answers "is this an epoch's FIRST segment", not "is it worth anything".
        // Every other index is cut on its own boundary inside a run that already carries an axis, and
        // has nothing to say about where that run begins.
        var epoch = epochAxisByIndex.opening(at: index)
        if let lead = adoptedStartLead {
            adoptedStartLead = nil
            if lead.index == index, let opened = epoch {
                epoch = EpochAxis(presented: opened.presented + lead.seconds, carried: opened.carried,
                                  isRecut: opened.isRecut)
            }
        }
        // AE#418 round 8: how far below its axis the last measured placement landed. Zero until one
        // has been read back, which is what makes an item's first placement compose onto the axis.
        let displacement = lastPlacementDisplacement
        let offset = placementOffsetSeconds
        // The landing's own segment is placed before it is delivered. When that is an adopted start, its entry
        // holds no lead, and the landing reading still has to add it.
        if let epoch, epoch.gateBackoffSeconds != 0
            || (firstDeliveredIndexSinceSeek.map { $0 != index } ?? false) {
            rebuiltLandingSeconds = nil
        }
        anchorShiftLock.unlock()
        guard let epoch else { return }
        restartLock.lock()
        let plannedStart = index >= 0 && index < segmentPlan.count
            ? segmentPlan[index].startSeconds : nil
        restartLock.unlock()
        guard let plannedStart else { return }
        let current = playlistShiftSeconds
        // The base this placement lands on is the displacement in force LESS however far below it the
        // last placement was measured to sit, which is where AVPlayer puts a segment it composes into
        // a timeline it already has.
        //
        // PR #533 round 2: in DISPLACEMENT, not in axis. What composes is what AVPlayer's timeline is
        // displaced by; the normalization the bytes carry is added once, at the end, by the epoch
        // that wrote them. Composing the axis added the source origin again per placement.
        let base = Self.placementBase(offset: offset, displacement: displacement)
        let composedOffset = Self.placementOffset(
            after: offset, placing: epoch.placedOffset, displacement: displacement)
        let composed = epoch.carried + composedOffset
        let seam = Self.seamItemSeconds(advertisedStart: plannedStart, currentShift: base)
        // AE#418 round 3: keep what this composition assumed, so the placement can be checked against
        // AVPlayer's own account of where it put the bytes.
        anchorShiftLock.lock()
        let superseded = lastPublishedPlacement
        lastPublishedPlacement = PublishedPlacement(
            index: index, advertisedStart: plannedStart, epoch: epoch, assumedBase: base,
            offsetInForce: offset, deliverySerialAtCompose: segmentDeliverySerial)
        placementOffsetSeconds = composedOffset
        anchorShiftLock.unlock()
        if let superseded {
            // AE#418 round 4: named rather than left silent. A placement whose successor arrives before
            // its window closes never gets a verdict, and the reporter read that silence as a check
            // that had not run. It needs none: this placement measures the base AVPlayer composed onto,
            // which is the whole composition below it, including the one being dropped here.
            EngineLog.emit(
                "[HLSVideoEngine] #418 seg\(superseded.index) superseded before it was measured; "
                + "seg\(index) measures the axis it left behind",
                category: .session
            )
        }
        EngineLog.emit(
            "[HLSVideoEngine] #418 seg\(index) placed (advertised \(String(format: "%.3f", plannedStart))s, "
            + "worth \(String(format: "%.3f", epoch.openingSourceAxis))s, sitting "
            + "\(String(format: "%.3f", displacement))s below its axis): axis shift "
            + "\(String(format: "%.3f", current))s -> \(String(format: "%.3f", composed))s "
            + "from item \(String(format: "%.3f", seam))s",
            category: .session
        )
        publishPlaylistShift(composed, seamItemSeconds: seam, offset: composedOffset)
    }

    /// AE#418 round 2: how far AVPlayer's timeline is displaced after it places a segment whose gate
    /// opened `epochOffset` below its boundary. It composes, because AVPlayer puts the placed
    /// segment's advertised start where its CURRENT mapping says that position is, not where the
    /// playlist says it is.
    ///
    /// PR #533 round 2: in DISPLACEMENT. Rounds 2 to 9 measured this on sources whose timestamps
    /// start at zero, where the displacement and the published axis are one number, and composing the
    /// axis then added the source origin once per placement (measured: 599.625 + 596.833 = 1196.458).
    /// The normalization is not composed, it is added once by the epoch that wrote the bytes.
    ///
    /// AE#418 round 5: and it composes onto a BASE, which can sit below the axis. Rounds 5 to 7 read
    /// that distance as a multiple of the epoch's presentation lead: round 5 shipped the multiple as
    /// arithmetic, round 6 measured it per source, round 7 took the median of its readings. Round 8
    /// measured the distance itself with `play --picture-probe` over a throttled origin, on three
    /// clips identical but for their reorder depth and the same burst arm, 2 runs each, every run
    /// identical:
    ///
    /// | fixture | reorder | lead | placement 2 | placement 3 |
    /// | --- | --- | --- | --- | --- |
    /// | `tc-cues-lie.mkv` | none | 0.000 | 0.000 | **0.042** |
    /// | `tc-bf1-cues-lie.mkv` | one frame | 0.042 | 0.000 | 0.083 |
    /// | `tc-bf-cues-lie.mkv` | two frames | 0.083 | 0.083 | 0.125 |
    ///
    /// The bold cell is what retires the model: that clip has `has_b_frames=0` and every gate opens
    /// with `lead=0`, yet its third placement sits a frame below its axis. A quantity that is nonzero
    /// where the lead is exactly zero is not a multiple of the lead. The middle row retires the
    /// source-law premise separately: one source, two placements, 0.000 then 0.083.
    ///
    /// So the distance is carried in the units it corrects, and the reading that already measures the
    /// base measures it. See [[reference_an_offset_about_presentation_is_measured_at_the_pts]].
    static func placementOffset(
        after currentOffset: Double, placing epochOffset: Double, displacement: Double
    ) -> Double {
        return placementBase(offset: currentOffset, displacement: displacement) + epochOffset
    }

    /// The base a placement lands on: the displacement in force, less how far below it the last
    /// placement was measured to sit. This is the value the reading takes back out of AVPlayer's
    /// buffer (`advertisedStart - observedItemStart` is a statement about its timeline and nothing
    /// else), so the prediction is checkable against it on every placement that opens its own run.
    static func placementBase(offset: Double, displacement: Double) -> Double {
        return offset - displacement
    }

    /// AE#418 round 8: how far below the displacement it composed on a placement actually landed.
    ///
    /// Every reading produces one, a confirmation included, which is what the lead coefficient could
    /// not do: it needed a placement carrying a lead, and on a source with no frame reordering, or a
    /// session whose placements are AE#412 re-cuts (worth 0 and lead 0 by construction), there is
    /// never one. Measured on `tc-wide-cues-lie.mkv`, 13 of 13 placements across two runs carried
    /// `lead 0.000s`; the reporter's three arms produced a single sample between them.
    ///
    /// AE#418 round 9: the distance is a MEASUREMENT of a session, and a session's readings can
    /// disagree by a frame. Reproduced on a ten-placement chain (`--seek-count 24` over a throttled
    /// origin, 3 of 3 runs byte-identical): nine placements read 0.000 and `seg5` reads 0.042, so the
    /// composition after it is one frame out and the reading after THAT puts it back. That is the
    /// reporter's arm 1 exactly (`-0.036`, then `+0.004`, then a placement a frame out). What the two
    /// disagree on is which reading is the outlier: on the fixture the standing value is 0.000 and one
    /// reading deviates, on his 23.976 fps asset it is -0.041 and holds to 2 ms across two arms and
    /// two placements. So neither a median (round 7's rule, which lags a genuine step by one reading
    /// and would have cost him 0.041 s at `seg589`) nor a hold-until-confirmed rule is right on both,
    /// and last-wins is kept: the deviation is one frame, it is undone by the next measurable
    /// placement, and no instrument here resolves better than the frame it would be chasing. The
    /// picture probe quantises at one frame too.
    static func placementDisplacement(offset: Double, measuredBase: Double) -> Double {
        let raw = offset - measuredBase
        guard raw.isFinite else { return 0 }
        // Below the epsilon a re-publish moves nothing anyone can see, so the placement is ON its
        // axis rather than a signed hair off it. This is also what keeps a chain of confirmations
        // from printing `-0.000s` at a reader.
        guard abs(raw) > axisRepublishEpsilonSeconds else { return 0 }
        return min(max(raw, -maxPlacementDisplacementSeconds), maxPlacementDisplacementSeconds)
    }

    /// A reading can be wrong once (round 4 accepts that on purpose), so what it carries into the NEXT
    /// composition is bounded. The widest placement measured is three frames at 24 fps; this is well
    /// past that and well inside `placementSeamToleranceSeconds`, so a stray can never move a
    /// composition by anything a reader would call a seam.
    static let maxPlacementDisplacementSeconds = 0.25

    /// The item position the placed segment's content begins at: its advertised start, read through
    /// the axis that was in effect before it landed. Everything below that is still the old epoch's.
    static func seamItemSeconds(advertisedStart: Double, currentShift: Double) -> Double {
        return advertisedStart - currentShift
    }

    /// AVPlayer discards a sub-second axis offset at a seek and snaps back to the playlist; a larger
    /// one it keeps. Measured on the fixture: `-0.500` and `-0.875` read `axisErr=0.000` after a seek,
    /// `-1.000`, `-1.083`, `-1.292`, `-1.500`, `-3.000`, `-4.000`, `-7.000`, `-9.000` and `-11.000`
    /// all survive one unchanged. Anything below this is worth less than the frame it would move.
    static let axisSnapsBelowSeconds = 1.0

    /// AE#534: the size of the axis was never the thing that decided this, it only correlated with it.
    /// What AVPlayer actually throws an offset away at is a seek that makes it REBUILD its timeline,
    /// and a seek whose landing it already holds rebuilds nothing, so it keeps the displacement and
    /// this rule has to keep it too. Measured on `tc-cues-lie.mkv` over `slowrange.py` at 600 kbps /
    /// 300 ms, same standing axis of -0.375 in both arms, 2 of 2 runs each:
    ///
    /// | seek | landing | placed ranges | AVPlayer | `capErr` on `main` |
    /// | --- | --- | --- | --- | --- |
    /// | 73 -> 78 | 78.375 | 72.000-84.337, holds it | KEEPS -0.375 | **-0.400**, wrong for the run |
    /// | 73 -> 80 | 80.375 | 72.000-80.343, does not | discards it | -0.025, right |
    ///
    /// The round 2 arms that measured the size boundary all LEFT the buffer, which is why the proxy
    /// held for them and why they stay exactly as they were here.
    ///
    /// Read the placement off `AVPlayerItem.loadedTimeRanges` and nothing else. The producer's own
    /// buffered frontier is a different number in both directions on these very arms (95.62 against a
    /// placed 84.337, and 75.62 against a placed 80.343): a fetch is not a placement (AE#418), and
    /// only the placement says whether there is a timeline to rebuild.
    static func axisShiftAfterSeek(_ shift: Double, landingIsPlaced: Bool) -> Double {
        if landingIsPlaced { return shift }
        return abs(shift) < axisSnapsBelowSeconds ? 0 : shift
    }

    /// AE#418 round 2: the host seeked and the axis was small enough for AVPlayer to throw away.
    /// Publishing zero from the landing forward is what keeps the clock over the picture; the seam
    /// leaves everything below the landing on the axis its bytes were placed with.
    /// `landingRange` is the run that holds the landing when it is placed.
    func snapAxisAfterSeek(landingItemSeconds: Double, landingIsPlaced: Bool,
                           landingRange: (Double, Double)? = nil) {
        guard !isLiveSession else { return }
        // AE#481: the landing reading asks about the segment that opens the run it lands in, so the
        // record starts empty at every seek. A stale one would describe the run before this seek.
        anchorShiftLock.lock()
        let staysInRebuiltRun = landingIsPlaced && rebuiltLandingSeconds.map { landing in
            landingRange.map { landing >= $0.0 && landing <= $0.1 } ?? false
        } ?? false
        if !staysInRebuiltRun {
            firstDeliveredIndexSinceSeek = nil
            rebuiltLandingSeconds = landingIsPlaced ? nil : landingItemSeconds
        }
        anchorShiftLock.unlock()
        let current = playlistShiftSeconds
        let snapped = Self.axisShiftAfterSeek(current, landingIsPlaced: landingIsPlaced)
        guard snapped != current else {
            // AE#534: say so when the gate is what kept it. Without this the two cases that matter,
            // "the axis was too large to discard" and "the landing was already held", leave the same
            // silence behind, and a report about a clock sitting off the picture cannot be read.
            if landingIsPlaced, current != 0, abs(current) < Self.axisSnapsBelowSeconds {
                EngineLog.emit(String(
                    format: "[HLSVideoEngine] #534 axis %.3fs kept at the seek landing %.3fs "
                    + "(AVPlayer already holds it, so nothing rebuilds)",
                    current, landingItemSeconds), category: .session)
            }
            return
        }
        EngineLog.emit(
            "[HLSVideoEngine] #418 axis \(String(format: "%.3f", current))s discarded at the seek "
            + "landing \(String(format: "%.3f", landingItemSeconds))s (AVPlayer snaps a sub-second axis)",
            category: .session
        )
        // Round 3: AVPlayer threw this placement's offset away, so there is no longer a placement for
        // the check to measure. Left standing, the record would be read against a run now sitting on
        // the raw playlist, the base would measure 0, and the correction would put back exactly the
        // axis this snap just removed.
        anchorShiftLock.lock()
        lastPublishedPlacement = nil
        anchorShiftLock.unlock()
        // Still asked of the AXIS rather than of the displacement, which is the second half of AE#534
        // and deliberately not this change: on a source whose timestamps begin at 600 s the rule
        // cannot fire at all, and the one arm that separates the two geometries says inert is the
        // right answer there. With the placement gate above that arm is now inert for the right
        // reason rather than by accident, which is what the displacement half needs before it moves.
        publishPlaylistShift(
            snapped, seamItemSeconds: landingItemSeconds, offset: snapped - sourceStartSeconds)
    }

    /// AE#481: what the run holding a seek landing carries, read off the playlist instead of inherited
    /// from a composition measured somewhere else.
    ///
    /// The #418 axis is published once, at the advertised start of the segment whose gate re-aimed, and
    /// it stands for everything after that seam. Measured with `play --picture-probe` on the #418 chain
    /// with the re-anchoring seek LAST (`--seek-count 5 --seek-pattern 65,60,70,58,75`, `slowrange.py`
    /// at 600 kbps / 300 ms), the picture says the axis is narrower than that:
    ///
    /// | item | 53.000 | 67.833 | 79.000 | 84.917 | ... | 119.958 |
    /// | --- | --- | --- | --- | --- | --- | --- |
    /// | `pic - picItem` | **-9.000** | 0.000 | 0.000 | 0.000 | | 0.000 |
    ///
    /// The offset belongs to the run `seg13` opened. A seek that opens a NEW run at a segment the
    /// producer wrote at its planned position lands on a source-true stretch, and nothing tells this
    /// side: `capErr` reads `+9.017` from the landing to the end of the session (2 of 2 runs at
    /// 600 kbps / 300 ms, 1 of 1 at 1200 kbps / 200 ms, and not at 3200 kbps / 100 ms, where the
    /// landing stays inside the run already playing). Ten rounds of #418 never saw it standing because
    /// a seek burst heals it inside a second: the next seek composes a placement, and its reading comes
    /// off the changed timeline.
    ///
    /// **The discriminator is where the run OPENS, asked of ONE segment.** A segment advertised at A
    /// goes into a timeline carrying an axis at the seam that axis predicts, and into a timeline
    /// carrying nothing at A itself, which is round 7's pair of admissible answers. The segment to ask
    /// is the first one the local server answered after the seek, because that is the one whose content
    /// opens the run the landing sits in. Asked of the PLAN instead ("does this run open on some
    /// playlist position"), the same rule publishes on a coincidence: 31 boundaries over 120 s against a
    /// half-second tolerance, and measured on the #418 chain it wrote a 0.000 axis into a timeline
    /// carrying -27.875 s, taking `capErr` from +0.092 to -27.883 in one tick. A wrong candidate now
    /// costs silence rather than an axis: neither answer matches and nothing is published.
    static func landingAxisReading(
        landingItemSeconds: Double,
        ranges: [(Double, Double)],
        openingSegmentStart: Double,
        worth: Double,
        assumedBase: Double,
        standingAxis: Double,
        openingHeldStartOffset: Double = 0,
        rebuiltWithLead: Bool = false
    ) -> (axis: Double, runStart: Double)? {
        guard let held = ranges.first(where: {
            $0.0.isFinite && $0.1.isFinite && $0.0 <= landingItemSeconds && landingItemSeconds <= $0.1
        }) else { return nil }
        // AE#1247 again, on a landing that rebuilt the timeline. Close behind a segment's start
        // AVPlayer never fills the run in below the target, so the exact position cannot be read. It is not
        // needed: the segment that holds the target opened the timeline, keyframe on its own position, and
        // a base below `axisSnapsBelowSeconds` did not survive the rebuild.
        let intoSegment = landingItemSeconds - openingSegmentStart
        if rebuiltWithLead, abs(assumedBase) < axisSnapsBelowSeconds,
           intoSegment >= min(0, openingHeldStartOffset), intoSegment <= placementSeamToleranceSeconds,
           runOpensAtSeekLanding(held.0, seekLanding: landingItemSeconds, exemptSeam: nil) {
            return abs(worth - standingAxis) > axisRepublishEpsilonSeconds ? (worth, openingSegmentStart) : nil
        }
        // AE#1247: a run that opens at the landing is the seek itself, not the segment's position.
        // The sampler reads again once AVPlayer has filled it in below.
        guard !runOpensAtSeekLanding(
            held.0, seekLanding: landingItemSeconds, exemptSeam: nil) else { return nil }
        // AE#1211: where the keyframe of the run's opening segment sits, which is the held start less
        // that segment's offset between the two.
        let holding = (held.0 - openingHeldStartOffset, held.1)
        let predicted = seamItemSeconds(advertisedStart: openingSegmentStart, currentShift: assumedBase)
        // Round 7's two admissible answers, asked at a landing instead of at a placement: a run opens
        // where the timeline this session knows would put this segment, or at the segment's own
        // playlist position, which is what a timeline carrying nothing there does.
        //
        // Both halves are load-bearing. Asking only "does the run open on SOME playlist position"
        // publishes on a coincidence: the plan has 31 boundaries over 120 s and the tolerance is half a
        // second, and measured on the #418 chain that read a 0.000 axis into a timeline carrying
        // -27.875 s (`capErr` +0.092 to -27.883 in one tick). One segment can be asked; the plan cannot.
        //
        // A keyframe's lead is a fraction of a second, so on a timeline that carried no displacement the
        // two answers are one position and the first half refuses. A landing that left the buffer needs no
        // telling apart: AVPlayer rebuilt, and the run opens with the keyframe on the segment's position.
        if rebuiltWithLead, abs(holding.0 - openingSegmentStart) <= rebuiltOpeningToleranceSeconds {
            return abs(worth - standingAxis) > axisRepublishEpsilonSeconds ? (worth, holding.0) : nil
        }
        guard abs(holding.0 - predicted) > placementSeamToleranceSeconds,
              abs(holding.0 - openingSegmentStart) <= placementSeamToleranceSeconds else { return nil }
        let base = measuredPlacementBase(
            advertisedStart: openingSegmentStart, observedItemStart: holding.0)
        let axis = base + worth
        guard abs(axis - standingAxis) > axisRepublishEpsilonSeconds else { return nil }
        return (axis, holding.0)
    }

    /// Under half a frame at 24 fps. The held start less the segment's own offset lands on the advertised
    /// start to a time base tick (measured: 57.999 against 58.166 with an offset of 0.167).
    static let rebuiltOpeningToleranceSeconds = 0.02

    /// AE#481: read the axis where a seek landed and publish it when the timeline disagrees with the
    /// composition it inherited. Returns whether anything was published.
    func applyLandingAxisReading(landingItemSeconds: Double, ranges: [(Double, Double)]) -> Bool {
        guard !isLiveSession else { return false }
        anchorShiftLock.lock()
        let pending = lastPublishedPlacement
        let epochs = epochAxisByIndex
        let displacement = lastPlacementDisplacement
        let standingOffset = placementOffsetSeconds
        let opening = firstDeliveredIndexSinceSeek
        let rebuiltLanding = rebuiltLandingSeconds
        let openingVideo = opening.flatMap { segmentDeliveryByIndex[$0]?.openingVideoSeconds }
        anchorShiftLock.unlock()
        // A placement awaiting measurement has the more specific reading (round 7) and measures the
        // same ranges; two writers on one axis would race, and the placement knows what it composed.
        //
        // PR #533: a run AVPlayer rebuilt at the segment's own playlist position has no placement
        // offset left, and is NOT therefore source-true. Its bytes still map item time back onto the
        // source with the normalization the producer folded into them, and reading a zero there cost
        // a 600 s source origin its whole axis.
        guard pending == nil, let opening,
              let openingSourceShift = epochs.sourceAxis(at: opening) else { return false }
        restartLock.lock()
        let advertisedStart = opening >= 0 && opening < segmentPlan.count
            ? segmentPlan[opening].startSeconds : nil
        restartLock.unlock()
        guard let advertisedStart else { return false }
        // AE#1319: an epoch's opening has its keyframe's lead in its worth. A segment cut inside one does not,
        // and neither does the adopted start, which the table holds with no backoff.
        let lead = epochs.opening(at: opening)?.gateBackoffSeconds ?? 0 == 0
            ? Self.keyframeLead(openingVideoSeconds: openingVideo, advertisedStart: advertisedStart) : 0
        let standing = playlistShiftSeconds
        let landing = rebuiltLanding ?? landingItemSeconds
        guard let reading = Self.landingAxisReading(
            landingItemSeconds: landing, ranges: ranges,
            openingSegmentStart: advertisedStart, worth: openingSourceShift + lead,
            assumedBase: Self.placementBase(offset: standingOffset, displacement: displacement),
            standingAxis: standing,
            openingHeldStartOffset: heldStartOffset(atSegment: opening),
            rebuiltWithLead: rebuiltLanding != nil && lead != 0)
        else { return false }
        let reportedStart = ranges.first { $0.0 <= landing && landing <= $0.1 }?.0 ?? reading.runStart
        EngineLog.emit(
            "[HLSVideoEngine] #481 the run holding the landing at item "
            + "\(String(format: "%.3f", landingItemSeconds))s (AVPlayer holds it from "
            + "\(String(format: "%.3f", reportedStart))s) opens with seg\(opening) at its own playlist "
            + "position \(String(format: "%.3f", advertisedStart))s, so it carries "
            + "\(String(format: "%.3f", reading.axis))s and not the "
            + "\(String(format: "%.3f", standing))s this session was mapping with",
            category: .session
        )
        let carried: Double = epochs.carried(at: opening) ?? 0
        // The lead is where the keyframe sits in its own segment. AVPlayer's timeline is not displaced by it,
        // so the next placement must not compose onto it.
        anchorShiftLock.lock()
        rebuiltLandingSeconds = nil
        anchorShiftLock.unlock()
        publishPlaylistShift(
            reading.axis, seamItemSeconds: reading.runStart, offset: reading.axis - carried - lead)
        return true
    }

    /// AE#418 round 3: one placement, kept so the composition that was published for it can be checked
    /// against AVPlayer's own account of where those bytes landed.
    struct PublishedPlacement: Sendable {
        let index: Int
        /// The segment's start in the playlist, which is the position AVPlayer reads through its axis.
        let advertisedStart: Double
        /// PR #533: the epoch that wrote these bytes, both what its first segment shows against its
        /// advertised start and the normalization every packet of the run carries. Kept here rather
        /// than looked up at measurement time: a backward restart between the composition and its
        /// reading drops this epoch's entry, which is the pruning rule working, and the late lookup
        /// would then answer with an older run's numbers.
        let epoch: EpochAxis
        /// What the segment carries below its advertised start, in AXIS terms, which is what a
        /// reading adds the measured base to. Negative for a gate that opened early on a source whose
        /// timestamps start at zero.
        var worth: Double { epoch.openingSourceAxis }
        /// The displacement the composition assumed AVPlayer's timeline was carrying when it placed
        /// this.
        let assumedBase: Double
        /// The displacement in force when it was composed. This is what turns a reading into the
        /// distance the next composition uses, and what a rollback returns to.
        let offsetInForce: Double
        /// AE#418 round 7: how many segment responses this session had completed when the placement
        /// was composed, so a later answer can be told from the one before it.
        let deliverySerialAtCompose: Int
    }

    /// Below this a re-publish moves nothing anyone can see, and publishing anyway would have the
    /// measurement re-trigger its own verification for the rest of the session.
    static let axisRepublishEpsilonSeconds = 0.001

    /// The axis AVPlayer's timeline was carrying when it placed a segment advertised at
    /// `advertisedStart` with its content beginning at `observedItemStart`.
    ///
    /// AVPlayer puts a placed segment's first sample at its advertised start read through the axis the
    /// timeline already carries, so that one subtraction inverts the placement: the reading is the base
    /// it composed onto, whatever this side assumed.
    ///
    /// AE#1211: `observedItemStart` is where AVPlayer holds BOTH tracks from, and an epoch whose first
    /// audio packet presents after its first video frame has its run reported that much late while
    /// the picture sits exactly on the seam. Read as a displacement, 57 ms of FLAC lead-in put the
    /// clock 57 ms behind the picture for the rest of the stretch and taught the next composition the
    /// same distance. AE#1319: an open GOP's leading pictures are the same defect with the other sign.
    /// A segment cut inside an epoch holds them, they present before the keyframe the playlist
    /// advertises, and AVPlayer reports the run from there. Measured on a 24 fps HEVC clip with four
    /// B-frames: held from 4.000 against an advertised 4.167, published as an axis of +0.167 the
    /// picture did not have. `heldStartOffset` carries both and comes off before the subtraction.
    static func measuredPlacementBase(
        advertisedStart: Double, observedItemStart: Double, heldStartOffset: Double = 0
    ) -> Double {
        return advertisedStart - (observedItemStart - heldStartOffset)
    }

    /// AE#418 round 7: the run AVPlayer opened for THIS placement, identified by where it begins.
    ///
    /// A placed segment's first sample goes to its advertised start read through the base its timeline
    /// carries, so the run it opens begins at the seam the composition predicts, give or take the
    /// presentation lead the reading exists to measure. That is an identity, not a yardstick: the run
    /// is picked by where it opens, and the base is then read off it, residual and all.
    ///
    /// A timeline AVPlayer threw away carries no base at all, so the same segment then opens at its
    /// advertised start itself. Measured on `tc-wide-cues-lie.mkv` (a 60 s keyframe drought), seeking
    /// 35 s back out of the buffer: the composition predicted item 62.333 on an axis of -10.333 and
    /// AVPlayer opened `[52.000-75.969]` for an advertised 52.000, base 0.000. That reading is 10.3 s
    /// from the prediction and it is right, the picture reads -12.000 for the rest of the run. So the
    /// placement has two admissible answers, both of them "the run begins where the segment begins".
    ///
    /// Round 4 asked instead which run was NEW against a baseline of what the item held, and during a
    /// seek burst that is a different question with a different answer. Measured on the fixture over a
    /// throttled origin (`--seek-every 1 --seek-count 4 --seek-pattern 70,53,71,54`), with the picture
    /// as witness: a placement predicting its seam at item 53.000 had its own run in hand for four
    /// samples (`[53.083-70.035]`, one lead above the seam) and every one was refused for opening
    /// below an overlapping baseline; the fifth sample found a later seek's run at `[74.208-86.099]`,
    /// which is new by every baseline test, and adopting it published a 21 s error against a picture
    /// that read -10.125. The same burst on the wide fixture adopted a run 41.667 s away by the
    /// disjoint-from-the-baseline test, for a segment whose bytes were nowhere near it.
    static func placementRunStart(
        ranges: [(Double, Double)], predictedSeam: Double, rawSeam: Double? = nil,
        seekLanding: Double? = nil
    ) -> (start: Double, source: ReadingSource)? {
        if let own = runOpening(
            at: predictedSeam, in: ranges, seekLanding: seekLanding, landingOnSeamReads: true) {
            return (own, .ownRun)
        }
        if let raw = rawSeam, let rebuilt = runOpening(
            at: raw, in: ranges, seekLanding: seekLanding, landingOnSeamReads: false) {
            return (rebuilt, .rebuiltTimeline)
        }
        return nil
    }

    private static func runOpening(
        at seam: Double, in ranges: [(Double, Double)], seekLanding: Double?, landingOnSeamReads: Bool
    ) -> Double? {
        return ranges
            .filter {
                $0.0.isFinite && abs($0.0 - seam) <= placementSeamToleranceSeconds
                    && !runOpensAtSeekLanding(
                        $0.0, seekLanding: seekLanding, exemptSeam: landingOnSeamReads ? seam : nil)
            }
            .min(by: { abs($0.0 - seam) < abs($1.0 - seam) })?.0
    }

    /// AE#1247: after an exact seek AVPlayer first reports a run that opens at the seek target and
    /// only later, on some landings never, fills it in down to where the segment starts. That first
    /// run says where AVPlayer was asked to go, not where it put the bytes, so a reading has to wait
    /// for the backfill. Measured on `tc-bframes.mkv` (seg24 at 99.500): a seek to 99.7 read a base of
    /// -0.179 s and a seek to 100.0 one of -0.479 s, and `sourceTime` stayed that far behind the
    /// picture for the whole stretch. A landing further than `placementSeamToleranceSeconds` into the
    /// segment was never affected, because its first run was out of reach anyway.
    ///
    /// `exemptSeam` is the one seam where a landing still reads: the position this session's axis
    /// predicts, where the target and the segment's start are the same number. On the playlist
    /// position of a timeline that carries an axis they are not, so the raw pass and the #481 landing
    /// reading never exempt anything.
    static func runOpensAtSeekLanding(_ runStart: Double, seekLanding: Double?, exemptSeam: Double?) -> Bool {
        guard let seekLanding, abs(runStart - seekLanding) <= seekLandingMatchSeconds else { return false }
        guard let exemptSeam else { return true }
        return abs(seekLanding - exemptSeam) > seekLandingMatchSeconds
    }

    /// The seek goes out as a CMTime at timescale 600, so a target can move by up to 1/1200 s on the
    /// way. Two milliseconds covers that and stays below half a frame at 240 fps.
    static let seekLandingMatchSeconds = 0.002

    /// How far from its predicted seam a run can open and still be this placement's.
    ///
    /// The distance is a presentation lead or two: 0.083 s on the two-frame-reorder fixture, 0.042 s
    /// on the reporter's 23.976 fps asset. Half a second is past every geometry measured and still far
    /// inside one segment, so nothing that belongs to another placement can be inside it.
    static let placementSeamToleranceSeconds = 0.5

    /// Whether AVPlayer holds anything where this placement said its bytes would land.
    ///
    /// AE#418 round 7: the composition is a statement about bytes in AVPlayer's timeline, so bytes
    /// nobody holds never moved the axis. The reporter's run 1 kept a composition of -28.028 s for a
    /// placement whose producer was torn down with its segment discarded: unmeasurable, kept, and
    /// 4.5 s later the next measurable placement found the axis 33 ms from where it stood before it.
    static func placementIsHeld(
        ranges: [(Double, Double)], seam: Double, seekLanding: Double? = nil
    ) -> Bool {
        return ranges.contains {
            guard $0.0.isFinite, $0.1.isFinite else { return false }
            if $0.0 <= seam && seam <= $0.1 { return true }
            // AE#1247: a run AVPlayer opened at the seek target inside this segment holds its bytes
            // from there on, and on some landings it never fills in below (seg24 at 99.500, seeks to
            // 99.7 and 100.0). That is a placement nobody could measure, not one that never landed.
            let above = $0.0 - seam
            return above > seekLandingMatchSeconds && above <= placementSeamToleranceSeconds
                && runOpensAtSeekLanding($0.0, seekLanding: seekLanding, exemptSeam: nil)
        }
    }

    /// What a placement measured out of AVPlayer's own buffer says the axis is.
    struct PlacementReading: Equatable {
        /// The base AVPlayer composed onto, read out of where it holds the bytes.
        let base: Double
        /// The axis that base and this segment's worth make together.
        let axis: Double
        /// The item position the segment's content begins at, read through the measured base.
        let seam: Double
        /// What the composition had wrong. Zero on a session whose predictions are all landing.
        let residual: Double
    }

    /// AE#418 round 4: the reading IS the axis. Round 3 measured the same number and then collapsed it
    /// onto the nearest value this side had already published, which made the prediction the yardstick
    /// for the measurement that was supposed to check it: a placement whose real base matched no
    /// prediction was thrown away (the reporter's session kept composing to -26.152 s while two
    /// readings 400 s of media apart both said -10.93 s), and a placement whose real base was a frame
    /// or two off the prediction was called a confirmation, so that difference stayed in the axis and
    /// the next placement composed on top of it. Six such confirmations walked the error from 0.000 to
    /// 0.290 s, at which point the same check refused every reading for the rest of the session.
    static func placementReading(
        advertisedStart: Double, worth: Double, assumedBase: Double, observedItemStart: Double,
        heldStartOffset: Double = 0
    ) -> PlacementReading? {
        let base = measuredPlacementBase(
            advertisedStart: advertisedStart, observedItemStart: observedItemStart,
            heldStartOffset: heldStartOffset)
        guard base.isFinite else { return nil }
        return PlacementReading(
            base: base, axis: base + worth, seam: advertisedStart - base, residual: base - assumedBase)
    }

    /// AE#418 round 3: check the axis just published against where AVPlayer says it put the bytes, and
    /// correct it when the two disagree.
    ///
    /// The composition itself is right and measured: AVPlayer places a segment at its advertised start
    /// read through the axis its timeline already carries, so an epoch that opens below its boundary
    /// moves the axis by that much on top of what was there. What this side cannot see is whether a
    /// placement it counted ever reached that timeline. A fetch is not a placement: during a seek burst
    /// AVPlayer asks for a segment and then seeks away before the bytes are used, so the axis was
    /// composed onto a base its timeline never carried, permanently, for every placement after it.
    ///
    /// The reporting case (a six-seek burst): a resume worth `-3.045` and then two restarts worth
    /// `-2.043` and `-5.589` published `-10.677`, while the item's own loaded range began at `791.2`
    /// against an advertised `788.204`, which is a base of `-3.045`. The middle fetch moved nothing,
    /// the honest axis was `-8.634`, and the captions ran the difference behind the picture.
    ///
    /// Round 4 ADOPTS what it reads. What is left open is a seek that opens a fresh run at some other
    /// segment inside the window, without restarting the producer and so without recording a placement
    /// of its own: this would then measure one segment's advertised start against another segment's
    /// run. That is a wrong adoption, and it is undone by the next placement, which measures again from
    /// nothing. The refusal it replaces was permanent, and cost a reporter 42.6 s of axis for the rest
    /// of a session, so the asymmetry decides it: a measurement that can be wrong once beats a
    /// prediction that cannot be corrected.
    func reconcileAxisWithObservedPlacement(
        observedItemStart: Double, itemClock: Double, source: ReadingSource = .ownRun
    ) {
        guard !isLiveSession else { return }
        anchorShiftLock.lock()
        let placement = lastPublishedPlacement
        // One placement is measured once. Publishing below re-enters this through the shift hook, and
        // the run this reading came from is by then part of the next baseline anyway.
        lastPublishedPlacement = nil
        anchorShiftLock.unlock()
        guard let placement else { return }
        let heldStartOffset = heldStartOffset(atSegment: placement.index)
        // PR #533 round 2: one worth, whichever timeline this was read off. A placement's bytes map
        // item time onto the source with the normalization they carry plus what their gate backed
        // off, and that is true of the run AVPlayer opened for them and of one it rebuilt; what the
        // two disagree about is the BASE, which is measured. Round 1 branched here because the
        // composition still worked in axis terms, where an AE#412 re-cut is worth nothing.
        guard let reading = Self.placementReading(
                advertisedStart: placement.advertisedStart, worth: placement.worth,
                assumedBase: placement.assumedBase, observedItemStart: observedItemStart,
                heldStartOffset: heldStartOffset)
        else { return }
        // Round 7: only the run this placement opened says anything about where a placement sits. A
        // timeline AVPlayer rebuilt puts the segment on a base that is a statement about the rebuild,
        // and round 6 let exactly those readings set the parameter (the reporter's 2.00x, and a 21 s
        // residual on the fixture teaching the same value).
        let teaching: DisplacementTeaching
        if source == .ownRun {
            teaching = learnPlacementDisplacement(from: placement, measuredBase: reading.base)
        } else {
            anchorShiftLock.lock()
            let standing = lastPlacementDisplacement
            anchorShiftLock.unlock()
            teaching = .notTaught(standing: standing)
        }
        // PR #533: against the axis this placement COMPOSED, not against the residual. They are the
        // same test only while the reading is worth what the composition was: a rebuilt reading
        // measures the same base and arrives at a different axis, and asking the residual would call
        // that a confirmation and publish nothing.
        let composedAxis = placement.assumedBase + placement.worth
        let heldStartClause = heldStartOffset == 0 ? ""
            : " (\(String(format: "%.3f", abs(heldStartOffset)))s "
                + "\(heldStartOffset > 0 ? "after" : "before") its keyframe)"
        guard abs(reading.axis - composedAxis) > Self.axisRepublishEpsilonSeconds else {
            // Said out loud, because a check that only speaks when it disagrees cannot be told from one
            // that never ran. This is the line that says the axis is measured on this session.
            EngineLog.emit(
                "[HLSVideoEngine] #418 seg\(placement.index) placement confirmed: AVPlayer holds it "
                + "from item \(String(format: "%.3f", observedItemStart))s\(heldStartClause), base "
                + "\(String(format: "%.3f", reading.base))s as published; \(teaching.clause)",
                category: .session
            )
            return
        }
        EngineLog.emit(
            "[HLSVideoEngine] #418 seg\(placement.index) placed on base \(String(format: "%.3f", reading.base))s, "
            + "not \(String(format: "%.3f", placement.assumedBase))s (AVPlayer holds it from item "
            + "\(String(format: "%.3f", observedItemStart))s\(heldStartClause), clock \(String(format: "%.3f", itemClock))s, "
            + "residual \(String(format: "%+.3f", reading.residual))s): axis "
            + "\(String(format: "%.3f", composedAxis))s -> "
            + "\(String(format: "%.3f", reading.axis))s; \(teaching.clause)",
            category: .session
        )
        publishPlaylistShift(
            reading.axis, seamItemSeconds: reading.seam,
            offset: reading.base + placement.epoch.placedOffset)
    }

    /// AE#418 round 8: a placement that opened a run of its own says how far below the axis it
    /// composed on AVPlayer actually put it, and the next composition starts there.
    ///
    /// Learned from every reading, the confirmations included: a confirmation is the standing value
    /// being right, and recording it is what keeps it from drifting unchallenged. Round 6 and 7
    /// learned instead from the subset of placements carrying a presentation lead, which on a source
    /// without frame reordering, and on any session whose placements are AE#412 re-cuts, is none of
    /// them.
    @discardableResult
    private func learnPlacementDisplacement(
        from placement: PublishedPlacement, measuredBase: Double
    ) -> DisplacementTeaching {
        let sample = Self.placementDisplacement(
            offset: placement.offsetInForce, measuredBase: measuredBase)
        anchorShiftLock.lock()
        let previous = lastPlacementDisplacement
        lastPlacementDisplacement = sample
        anchorShiftLock.unlock()
        guard abs(sample - previous) > Self.axisRepublishEpsilonSeconds else {
            return .taught(sample: sample, moved: false)
        }
        EngineLog.emit(
            "[HLSVideoEngine] #418 seg\(placement.index) sat "
            + "\(String(format: "%.3f", sample))s below the axis it composed on, not "
            + "\(String(format: "%.3f", previous))s; the next composition starts there "
            + "(displacement \(String(format: "%.3f", placement.offsetInForce))s, base measured "
            + "\(String(format: "%.3f", measuredBase))s)",
            category: .session
        )
        return .taught(sample: sample, moved: true)
    }

    /// AE#418 round 9: what a reading did to the standing distance, said on the reading's own line.
    ///
    /// Round 8 taught from every own-run reading and printed only the moves, so a reading that taught
    /// the value it already had and a reading that was not allowed to teach at all printed the same
    /// verdict. The reporter's round-8 retest ends on exactly that: three `placement confirmed` lines
    /// with no `sat` line under them, and no way from the log to tell which of the two had happened.
    /// A standing value that every later `placed` line quotes needs its provenance on the line that
    /// sets it, not in the reader's head.
    enum DisplacementTeaching: Equatable {
        /// An own-run reading. `moved` is false when it taught the value already standing, which is a
        /// confirmation of the distance rather than silence about it.
        case taught(sample: Double, moved: Bool)
        /// A reading off a timeline AVPlayer rebuilt, which is a statement about the rebuild and not
        /// about where a placement sits below its axis (round 7). It corrects the axis and teaches
        /// nothing.
        case notTaught(standing: Double)

        var clause: String {
            switch self {
            case .taught(let sample, let moved):
                return moved
                    ? "taught the distance \(String(format: "%.3f", sample))s"
                    : "taught the standing distance \(String(format: "%.3f", sample))s again"
            case .notTaught(let standing):
                return "taught nothing, read off a rebuilt timeline; the distance stays "
                    + "\(String(format: "%.3f", standing))s"
            }
        }
    }

    /// AE#418 round 7: the window closed with no run this placement could be read from, so the
    /// question left is whether AVPlayer holds those bytes at all.
    ///
    /// Round 4 named this case and kept the composition, which is right when the placement happened
    /// and its run merged into one already there, and wrong when the placement never reached the
    /// timeline. Both printed the same line. The reporter's run 1: a placement worth -28.028 s was
    /// composed, could not be measured, was kept, and the producer that opened for it was torn down
    /// with its segment discarded (`seg-738.m4s partial at teardown ... not adopted`); 4.5 s later the
    /// next measurable placement found the axis 33 ms from where it had stood before. A composition is
    /// a statement about bytes in AVPlayer's timeline, so bytes nobody holds never moved the axis.
    func resolveUnreadablePlacement(heldInBuffer: Bool, answered: Bool) {
        anchorShiftLock.lock()
        let placement = lastPublishedPlacement
        lastPublishedPlacement = nil
        anchorShiftLock.unlock()
        guard let placement else { return }
        let composed = placement.assumedBase + placement.worth
        // A request still being answered says nothing: a deep re-aim can leave the producer scanning
        // for seconds, and rolling back there would drop a placement that is about to land. Only a
        // request that WAS answered turns an empty buffer into a verdict.
        guard answered else {
            EngineLog.emit(
                "[HLSVideoEngine] #418 seg\(placement.index) is still being served; nothing to read "
                + "yet, keeping the composed axis \(String(format: "%.3f", composed))s",
                category: .session
            )
            return
        }
        guard !heldInBuffer else {
            EngineLog.emit(
                "[HLSVideoEngine] #418 seg\(placement.index) opened no run of its own to measure, but "
                + "AVPlayer holds those bytes; keeping the composed axis "
                + "\(String(format: "%.3f", composed))s",
                category: .session
            )
            return
        }
        EngineLog.emit(
            "[HLSVideoEngine] #418 seg\(placement.index) never reached AVPlayer's timeline (nothing "
            + "held at item \(String(format: "%.3f", placement.advertisedStart - placement.assumedBase))s); "
            + "rolling the composed axis \(String(format: "%.3f", composed))s back to "
            + "\(String(format: "%.3f", placement.epoch.carried + placement.offsetInForce))s",
            category: .session
        )
        publishPlaylistShift(
            placement.epoch.carried + placement.offsetInForce,
            seamItemSeconds: Self.seamItemSeconds(
                advertisedStart: placement.advertisedStart, currentShift: placement.assumedBase),
            offset: placement.offsetInForce)
    }

    /// AE#418 round 7: what the local server made of the request this placement was counted from. A
    /// placement is a request that was ANSWERED, and a buffer that holds nothing says nothing while
    /// the answer is still outstanding.
    func recordSegmentDelivery(index: Int, delivered: Bool, heldStartOffset: Double? = nil,
                               openingVideoSeconds: Double? = nil) {
        guard !isLiveSession else { return }
        anchorShiftLock.lock()
        segmentDeliverySerial += 1
        if segmentDeliveryByIndex.count > 128 {
            // Only the neighbourhood of what is being served can still be waited on; a placement is
            // checked within seconds of its own request.
            segmentDeliveryByIndex = segmentDeliveryByIndex.filter { abs($0.key - index) <= 64 }
        }
        segmentDeliveryByIndex[index] = (segmentDeliverySerial, delivered, heldStartOffset, openingVideoSeconds)
        if delivered, firstDeliveredIndexSinceSeek == nil { firstDeliveredIndexSinceSeek = index }
        anchorShiftLock.unlock()
    }

    /// Where a reading came from, which decides what it is allowed to teach.
    enum ReadingSource: Sendable { case ownRun, rebuiltTimeline }

    /// nil while the request behind the pending placement is still outstanding. An answer recorded
    /// BEFORE that placement was composed belongs to an earlier request for the same index.
    var pendingPlacementDelivery: Bool? {
        anchorShiftLock.lock()
        defer { anchorShiftLock.unlock() }
        guard let placement = lastPublishedPlacement,
              let answer = segmentDeliveryByIndex[placement.index],
              answer.serial > placement.deliverySerialAtCompose
        else { return nil }
        return answer.delivered
    }

    /// Where the placement being checked says its bytes begin: through the base the composition
    /// assumed, and through no base at all for a timeline AVPlayer rebuilt.
    var pendingPlacement: (seam: Double, rawSeam: Double)? {
        anchorShiftLock.lock()
        let placement = lastPublishedPlacement
        anchorShiftLock.unlock()
        guard let placement else { return nil }
        // AE#1211: the run opens where both tracks have samples, which is this far from the seam.
        let offset = heldStartOffset(atSegment: placement.index)
        return (placement.advertisedStart - placement.assumedBase + offset,
                placement.advertisedStart + offset)
    }

    /// Whether a placement is waiting to be measured. Nothing to verify means nothing to sample for.
    var hasPlacementAwaitingMeasurement: Bool {
        anchorShiftLock.lock()
        defer { anchorShiftLock.unlock() }
        return lastPublishedPlacement != nil
    }

    /// AE#412: how long to give a re-cut its gate open before the seek goes out without it. A restart
    /// is a demuxer seek plus a scan to the covering random-access point; past this the seek is worth
    /// more than the correction, and the landing degrades to what it does today.
    static let recutGateWaitSeconds: TimeInterval = 2.0

    /// AE#412: how far below a cold seek target AVPlayer is assumed to reach for a random-access
    /// point. It reaches back a fixed span and does NOT search for one: measured with
    /// `play --picture-probe` on a 4 s grid, the first fetch of a cold seek was the segment holding
    /// `target - 8 s` in one run shape and `target - 6 s` in another, on the case fixture and on a
    /// control whose every segment is independent alike. 4 s is deliberately below both, so a landing
    /// AVPlayer would have managed on its own is never re-cut; the cost of the margin is a re-cut
    /// that was not strictly needed, not a landing that is wrong.
    static let coldSeekLookbackSeconds: Double = 4.0

    /// AE#412: the item position to seek AVPlayer to, having first made sure the segment it lands in
    /// can start a decode run there.
    ///
    /// Audio routes packets by plan boundary while video routes them keyframe-gated, so inside a
    /// keyframe drought audio opens boundaries the cutter folded and those segments carry no
    /// random-access point at all. Because AVPlayer's reach back is fixed rather than a search, a
    /// drought wider than that reach leaves the picture starting at the next sync sample ABOVE the
    /// target, and the seek silently skips content. Measured on a 12 s drought, seeking back from
    /// 88 s: a seek to 50.0 s landed at 55.0 s and one to 54.0 s at 54.96 s, while the same source cut
    /// on its real sync samples landed exactly on every target tested.
    ///
    /// The repair is the producer's own gate: a restart anchored at that index opens on the covering
    /// random-access point, so the segment begins at or below its advertised start and covers the
    /// target. The seek target is NOT moved to compensate: measured 3 of 3, AVPlayer puts the re-cut
    /// segment at its own tfdt inside the timeline it is already building (`axisErr` 0.000), so item
    /// time is source time and a correction would land exactly that far past the target instead.
    ///
    /// Runs off the main actor (it parks on the pump). Returns `itemSeconds` unchanged whenever there
    /// is nothing to act on: live, no recorded reach for the landing segment, a random-access point
    /// already within reach below the target, or a re-cut whose gate did not open in time.
    func preparedSeekLanding(itemSeconds: Double) -> Double {
        guard Self.seekLandingMayRecut(isLiveSession: isLiveSession,
                                       sequentialOrigin: sequentialOriginPinsProducerToZero),
              let provider else { return itemSeconds }
        dropUnstartedRecut()
        let index = segmentIndexForPlaylistTime(itemSeconds)
        guard let reach = provider.videoReach(at: index) else { return itemSeconds }
        guard let advertised = advertisedStartSeconds(index) else { return itemSeconds }
        let covering = coveringSyncItemSeconds(atOrBelow: itemSeconds, from: index, provider: provider)
        guard Self.needsRecut(landingReach: reach,
                              offsetIntoSegment: itemSeconds - advertised,
                              coveringSyncDistance: covering.map { itemSeconds - $0 }) else {
            return itemSeconds
        }
        EngineLog.emit(
            "[HLSVideoEngine] #412 seek to item \(String(format: "%.3f", itemSeconds))s lands in seg\(index) "
            + "(advertised \(String(format: "%.3f", advertised))s), which cannot start a decode run there "
            + "and no random-access point is within reach below it; re-cutting from the covering one",
            category: .session
        )
        markRecut(at: index)
        // Audit HLS-4: off this task, so the gate wait below bounds the whole re-cut. Inline, an idle
        // coalescer ran the restart here (a 5 s stop wait, a #79 reopen, the demuxer seek) before the
        // wait began, all outside the seek's 8 s landing bound.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.requestRestart(at: index, authoritative: true)
        }
        // Audit HLS-105: a timeout leaves the mark with the restart, whose gate may open later.
        guard let opened = awaitGateOpen(forIndex: index, timeout: Self.recutGateWaitSeconds) else {
            EngineLog.emit(
                "[HLSVideoEngine] #412 seg\(index) re-cut did not open a gate within "
                + "\(String(format: "%.1f", Self.recutGateWaitSeconds))s; seeking on the uncorrected position",
                category: .session
            )
            return itemSeconds
        }
        EngineLog.emit(
            // PR #533: the BACKOFF, not the gate's shift. The shift also carries the source origin,
            // so on a source whose timestamps start at 600 s this line read "opened 591.000s below
            // its boundary" for a re-cut that opened 9 s below it.
            "[HLSVideoEngine] #412 seg\(index) re-cut opened "
            + "\(String(format: "%.3f", opened.gateBackoffSeconds))s below its "
            + "boundary and now covers item \(String(format: "%.3f", itemSeconds))s",
            category: .session
        )
        return itemSeconds
    }

    /// Audit HLS-105: an AE#412 re-cut, owned by the restart that performs it rather than by the seek
    /// waiting on it. The restart binds its producer's epoch at install, and only that producer's gate
    /// open is the re-cut; the seek's wait timing out leaves it alone.
    struct RecutMark: Equatable {
        let index: Int
        private(set) var producerEpoch: UInt64?

        init(index: Int) { self.index = index }

        /// The mark that survives a restart installing `producerEpoch` at `restartIndex`: bound when
        /// it is the marked index, kept while the marked restart has yet to run, dropped once the
        /// restart it was bound to has been replaced by one elsewhere.
        func installing(producerEpoch epoch: UInt64, at restartIndex: Int) -> RecutMark? {
            guard restartIndex == index else { return producerEpoch == nil ? self : nil }
            var bound = self
            bound.producerEpoch = epoch
            return bound
        }

        func isOpened(byProducerEpoch epoch: UInt64, at gateIndex: Int) -> Bool {
            producerEpoch == epoch && gateIndex == index
        }
    }

    func markRecut(at index: Int) {
        gateOpenCondition.lock()
        lastGateOpen = nil
        gateOpenCondition.unlock()
        anchorShiftLock.lock()
        recutMark = RecutMark(index: index)
        anchorShiftLock.unlock()
    }

    /// A newer seek supersedes a re-cut whose restart never installed a producer (dropped with the
    /// coalescer's superseded slot, or failed), so a later unrelated restart at that index does not
    /// inherit the mark.
    private func dropUnstartedRecut() {
        anchorShiftLock.lock()
        if recutMark?.producerEpoch == nil { recutMark = nil }
        anchorShiftLock.unlock()
    }

    private func isInstalledProducer(_ epoch: UInt64) -> Bool {
        anchorShiftLock.lock()
        defer { anchorShiftLock.unlock() }
        return installedProducerEpoch == epoch
    }

    /// AE#412 pure decision: whether the segment a cold seek lands in has to be re-cut before the
    /// seek goes out.
    ///
    /// Three ways it does not. The segment carries a random-access point at or below the target, so
    /// it opens a run there itself. Or one sits close enough below the target that AVPlayer's fixed
    /// reach back picks it up out of an earlier segment, which is the case that lands exactly today.
    /// Anything else leaves the picture starting above the target, which is the defect.
    ///
    /// `coveringSyncDistance` is how far BELOW the target the nearest known random-access point sits;
    /// nil when none is known down there.
    static func needsRecut(
        landingReach: SegmentCache.VideoReach,
        offsetIntoSegment: Double,
        coveringSyncDistance: Double?
    ) -> Bool {
        if landingReach.serves(offsetSeconds: offsetIntoSegment) { return false }
        guard let coveringSyncDistance else { return true }
        return coveringSyncDistance > coldSeekLookbackSeconds
    }

    /// AE#1117: a re-cut is a restart. Live has its own landing rules, and a sequential origin answers
    /// every restart by failing the session with code -5, so a landing a little late beats a dead player.
    static func seekLandingMayRecut(isLiveSession: Bool, sequentialOrigin: Bool) -> Bool {
        !isLiveSession && !sequentialOrigin
    }

    /// `segmentPlan[index].startSeconds` on the AVPlayer/playlist axis, taking `restartLock` itself.
    private func advertisedStartSeconds(_ index: Int) -> Double? {
        restartLock.lock()
        defer { restartLock.unlock() }
        guard index >= 0, index < segmentPlan.count else { return nil }
        return segmentPlan[index].startSeconds
    }

    /// AE#412: the highest recorded random-access point at or below `itemSeconds`, walking down from
    /// `index` until one segment starts below AVPlayer's reach. nil when nothing down there carries
    /// one, and also when a walked segment made no claim: an unrecorded segment might well carry a
    /// sync sample, and re-cutting on a guess would cost a restart on a landing that works today.
    private func coveringSyncItemSeconds(
        atOrBelow itemSeconds: Double, from index: Int, provider: VideoSegmentProvider
    ) -> Double? {
        var best: Double?
        var j = index
        while j >= 0 {
            guard let advertised = advertisedStartSeconds(j) else { return best }
            guard let reach = provider.videoReach(at: j) else { return itemSeconds }
            if case .syncAt(let offset) = reach {
                let sync = advertised + offset
                if sync <= itemSeconds { best = max(best ?? sync, sync) }
            }
            if advertised <= itemSeconds - Self.coldSeekLookbackSeconds { return best }
            j -= 1
        }
        return best
    }

    /// Blocks until the epoch anchored at `index` has opened its video gate, and answers what it
    /// opened with. nil on timeout. Polls against the condition rather than nesting locks: the pump
    /// records under `anchorShiftLock` and signals under `gateOpenCondition`, and taking them in the
    /// other order here would be the classic inversion.
    private func awaitGateOpen(forIndex index: Int, timeout: TimeInterval) -> EpochAxis? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            gateOpenCondition.lock()
            if let open = lastGateOpen, open.index == index {
                gateOpenCondition.unlock()
                return open.axis
            }
            let signalled = gateOpenCondition.wait(until: deadline)
            gateOpenCondition.unlock()
            if !signalled, Date() >= deadline { return nil }
        }
    }

    /// Publishes an axis together with the displacement it is made of, so the two cannot drift apart:
    /// every axis this session states is `the run's normalization + displacement`, and the next
    /// composition works on the second term alone (PR #533 round 2).
    private func publishPlaylistShift(
        _ seconds: Double, seamItemSeconds: Double, offset: Double
    ) {
        anchorShiftLock.lock()
        placementOffsetSeconds = offset
        anchorShiftLock.unlock()
        publishPlaylistShift(seconds, seamItemSeconds: seamItemSeconds)
    }

    private func publishPlaylistShift(_ seconds: Double, seamItemSeconds: Double) {
        setPlaylistShiftSeconds(seconds)
        // Refresh every native subtitle store's shift so cuesInWindow stays on the correct AVPlayer
        // axis after a restart (matroska seek can land past the planned keyframe, #55). Snapshot under
        // restartLock: this runs on the pump thread and the array is reassigned by attach* on another
        // thread, so iterating the live array would race a CoW reassignment.
        restartLock.lock()
        let stores = nativeSubtitleCueStoresForSession
        restartLock.unlock()
        stores.forEach { $0.setShiftSeconds(seconds) }
        onPlaylistShiftChanged?(seconds, seamItemSeconds)
    }

    /// Live program-boundary rebase. Unlike `handleVideoShiftKnown`, does NOT fire `onPlaylistShiftChanged`:
    /// AVPlayer renders at ~buffer+holdback behind the producer edge, so the host must keep the OLD shift
    /// until playback crosses `seamOutputSeconds`. Internal `playlistShiftSeconds` tracks the edge immediately.
    /// #368: sequential chunk-seam rebases arrive here too, deliberately; same deferred-shift contract.
    func handleLiveTimelineRebase(_ shiftPts: Int64, seamOutputSeconds: Double, producerEpoch: UInt64) {
        guard isInstalledProducer(producerEpoch) else { return }
        let seconds = shiftPts == Int64.min ? 0 : Double(shiftPts) * sourceVideoTbSeconds
        setPlaylistShiftSeconds(seconds)
        onPlaylistShiftRebased?(seconds, seamOutputSeconds)
    }

    /// Session-level debounce: prevents re-firing after a scrub restart builds a fresh producer.
    private func notifyHDR10PlusOnce() {
        hdr10PlusLock.lock()
        let alreadyFired = hasReportedHDR10Plus
        hasReportedHDR10Plus = true
        hdr10PlusLock.unlock()
        if !alreadyFired {
            onFirstHDR10PlusDetected?()
        }
    }

    /// Entry point from `VideoSegmentProvider` when AVPlayer requests a segment outside the LRU window.
    /// Coalesces burst seeks so only the in-flight restart + one final settled-target restart run (#35).
    /// init.mp4 is byte-deterministic for a fixed `StreamConfig` so AVPlayer's cached copy stays valid.
    /// True while a coalesced restart run is executing (#93 residual: the provider's waiting
    /// segment fetches ride this instead of burning fixed retry budgets, and skip re-firing
    /// restarts at stale indices against the coalescer's newer target).
    var restartInFlight: Bool {
        restartLock.lock()
        defer { restartLock.unlock() }
        return restartCoalescer.isInFlight
    }

    /// Base index of the currently-installed producer, nil when none (#93 residual: a fetch for
    /// an index the active producer covers must WAIT for its march, not tear it down; device saw
    /// a 75%-complete capture killed by a backstop re-fire and a fresh forward march restarted).
    var currentProducerBaseIndex: Int? {
        restartLock.lock()
        defer { restartLock.unlock() }
        return producer?.anchoredBaseIndex
    }

    /// AE#169 round 2: whether the installed producer's pump has exited. nil producer (mid-restart)
    /// reads as false; the coalescer's restartActivity covers that window.
    var currentProducerFinished: Bool {
        restartLock.lock()
        defer { restartLock.unlock() }
        return producer?.didFinish ?? false
    }

    /// Total media-segment requests seen this session (#93 residual): the stall-triggered
    /// re-engage watchdog compares snapshots to detect a consumer that stopped requesting.
    var mediaFetchCountSnapshot: UInt64 {
        restartLock.lock()
        defer { restartLock.unlock() }
        return provider?.mediaFetchCount ?? 0
    }

    /// #405: segments the producer has finalized this session, the counterpart to
    /// `mediaFetchCountSnapshot`. One counts the consumer asking, this one counts the producer
    /// delivering, and the stall ladder needs both to tell a dead consumer from a starved origin.
    /// nil when there is no local producer at all (a remote HLS session AVPlayer fetches directly),
    /// which is a different situation from a producer that stopped: callers must not read the
    /// absence as zero progress. Monotonic: the live window slides by moving `firstVisible` and
    /// evicting cache, never by dropping entries from the segment list.
    var liveSegmentCountSnapshot: Int? {
        restartLock.lock()
        defer { restartLock.unlock() }
        return provider.map { $0.liveContinuationPoint().nextIndex }
    }

    /// AE#443: is the live pump held in its runaway headroom park?
    ///
    /// nil when there is no local producer, for the same reason as the count above: absence is not a
    /// "no". A parked pump finalizes nothing and drains no origin, so a ladder that reads only the
    /// finalized count sees a starved source and says so, which is what sent the reporter of #443 to
    /// his server logs three times.
    var liveProducerParkedSnapshot: Bool? {
        subsystemSnapshot().producer?.isLiveHeadroomParked
    }

    /// AE#446 round 2: this session's window is being served as a finished asset because its source
    /// stopped delivering while a viewer still had resident segments ahead. See
    /// `VideoSegmentProvider.liveOutageEndlist`.
    var liveOutageEndlistActive: Bool { provider?.liveOutageEndlistLatched ?? false }

    /// AE#446 round 2: the source has cut again since that happened.
    var liveOutageProductionResumed: Bool { provider?.liveOutageProductionResumed ?? false }

    /// AE#446 round 2: re-open the window as live for the next item. Call it immediately before the
    /// item swap that will fetch the playlist again, never while the current item could still poll.
    func clearLiveOutageEndlist() { provider?.clearLiveOutageEndlist() }

    /// AE#454: tell the item the next swap loads where to start, in its own playlist. Call immediately
    /// before the swap, so the first manifest that item fetches already carries the placement.
    /// See `VideoSegmentProvider.armLiveRejoinStart`.
    @discardableResult
    func armLiveRejoinStart(atOutputSeconds seconds: Double) -> (segmentIndex: Int, secondsIntoSegment: Double)? {
        provider?.armLiveRejoinStart(atOutputSeconds: seconds)
    }

    /// AE#454: the placement is spent once the item that asked for it is running.
    func clearLiveRejoinStart() { provider?.clearLiveRejoinStart() }

    /// See `VideoSegmentProvider.liveSegmentHeads(atOutputSeconds:)`.
    func liveSegmentHeads(atOutputSeconds seconds: Double)
        -> (index: Int, secondsIntoSegment: Double, pictureStart: Double, sound: (first: Double, last: Double)?)? {
        provider?.liveSegmentHeads(atOutputSeconds: seconds)
    }

    /// See `VideoSegmentProvider.servedLiveRejoinPlacement`.
    var servedLiveRejoinPlacement: (timeOffset: Double, playlistStartOutputSeconds: Double)? {
        provider?.servedLiveRejoinPlacement
    }

    /// AE#446 round 5: a fresh item is attaching, so the axis the last one came up on is spent.
    /// See `VideoSegmentProvider.armLiveItemAxisStatement`.
    func armLiveItemAxisStatement() { provider?.armLiveItemAxisStatement() }

    /// See `VideoSegmentProvider.servedLiveItemAxisOutputSeconds`.
    var servedLiveItemAxisOutputSeconds: Double? { provider?.servedLiveItemAxisOutputSeconds }

    /// #178: called by the engine when a NEW user seek is dispatched. A recovery re-anchor still
    /// holding the coalescer's authoritative slot belongs to the superseded seek; left in place it
    /// would drop the new seek's segment-driven restart and land the producer on the stale
    /// recovery position. Runs before the host seek so AVPlayer's new segment GETs never race a
    /// locked slot.
    func releaseSupersededAuthoritativeRestart() {
        restartLock.lock()
        restartCoalescer.clearSupersededAuthoritativePending()
        restartLock.unlock()
    }

    /// `publishesSeek` false for a restart nobody asked for by seeking: a host would see `isSeeking`
    /// for as long as it takes, while the picture plays on from what AVPlayer holds (AE#1494).
    func requestRestart(at idx: Int, authoritative: Bool = false, publishesSeek: Bool = true) {
        // A sequential origin has no restart. performRestart's demuxer seek has nowhere to land
        // on a non-seekable pb, and it ignores that failure: the new producer would keep reading
        // wherever the stream stands (or from byte 0 after a fresh reopen) and label those bytes
        // segment `idx`. That is the same fabricated-position content the declaration exists to
        // keep out, only silent instead of audible. Surface the loss; the host's re-request with
        // a shifted start timestamp is the recovery path.
        if sequentialOriginPinsProducerToZero {
            EngineLog.emit(
                "[HLSVideoEngine] restart at idx=\(idx) refused: a sequential origin can only be "
                + "read from byte 0, so the reposition would mislabel content; surfacing source failure",
                category: .session
            )
            surfaceVODSourceFailure(FFmpegErr.eio, "Source cannot be repositioned")
            return
        }
        // AE#1217: a restart the player's own read-ahead caused is not published as a seek.
        let readAhead = (provider?.takeReadAheadRestart(idx) ?? false) || !publishesSeek
        restartLock.lock()
        if readAhead { readAheadRestartTargets.insert(idx) }
        if authoritative, !isLiveSession { engineRestartTargets.insert(idx) }
        let shouldRun = restartCoalescer.begin(idx, authoritative: authoritative)
        let seekTime = segmentStartSecondsLocked(idx) // under lock; segmentPlan guarded by restartLock (#38)
        restartLock.unlock()
        guard shouldRun else {
            EngineLog.emit(
                "[HLSVideoEngine] restart at idx=\(idx) coalesced behind in-flight restart",
                category: .session
            )
            return
        }
        var published = false
        func publish(_ target: Int, _ time: Double?) {
            restartLock.lock()
            let isReadAhead = readAheadRestartTargets.remove(target) != nil
            restartLock.unlock()
            if isReadAhead, !published {
                EngineLog.emit("[HLSVideoEngine] restart at idx=\(target) continues what the player is reading; "
                               + "not published as a seek", category: .session)
                return
            }
            published = true
            onSeekStateChanged?(true, time) // publish seek in-flight until coalesced run drains (#38)
        }
        publish(idx, seekTime)
        var target = idx
        while true {
            // AE#1494: only once it runs. A queued one can still be dropped by a newer seek, and the
            // provider would go on counting from a place no producer ever opened at.
            restartLock.lock()
            let engineFired = engineRestartTargets.remove(target) != nil
            restartLock.unlock()
            if engineFired { provider?.noteEngineRestart(at: target) }
            performRestart(at: target)
            restartLock.lock()
            let nextTarget = restartCoalescer.next(justRan: target)
            let nextSeekTime = nextTarget.flatMap { segmentStartSecondsLocked($0) }
            restartLock.unlock()
            guard let nextTarget else { break }
            EngineLog.emit(
                "[HLSVideoEngine] coalesced restart advancing to settled target idx=\(nextTarget)",
                category: .session
            )
            publish(nextTarget, nextSeekTime)
            target = nextTarget
        }
        // A read-ahead target the coalescer folded into another one never ran; forget it, or a later
        // scrub to that segment would go unpublished.
        restartLock.lock()
        readAheadRestartTargets.removeAll()
        engineRestartTargets.removeAll()
        restartLock.unlock()
        if published {
            onSeekStateChanged?(false, nil) // run settled; hand the falling edge to the landing watch (#38)
        }
    }

    /// `segmentPlan[idx].startSeconds` on the AVPlayer/playlist axis, or nil
    /// if out of range. Caller must hold `restartLock` (segmentPlan is
    /// guarded by it).
    private func segmentStartSecondsLocked(_ idx: Int) -> Double? {
        guard idx >= 0, idx < segmentPlan.count else { return nil }
        return segmentPlan[idx].startSeconds
    }

    /// Segment index whose plan span covers `seconds` on the AVPlayer/playlist axis (the same axis
    /// `segmentStartSecondsLocked` uses). Last segment whose `startSeconds <= seconds`, clamped. Used to
    /// re-anchor the producer on AVPlayer's real position after a backpressure wedge (#65). Thread-safe.
    func segmentIndexForPlaylistTime(_ seconds: Double) -> Int {
        restartLock.lock()
        let sequentialProvider = sequentialOriginPinsProducerToZero ? provider : nil
        restartLock.unlock()
        // AE#958: a sequential session's playlist axis is the muxed durations, which drift from the
        // plan by seconds, so the plan names the wrong segment for a time inside what was cut.
        if let index = sequentialProvider?.sequentialSegmentIndex(forPlaylistTime: seconds) {
            return index
        }
        restartLock.lock()
        defer { restartLock.unlock() }
        return Self.segmentIndex(in: segmentPlan, forPlaylistTime: seconds)
    }

    /// The plan segment covering playlist time `seconds`: the last one starting at or before it.
    nonisolated static func segmentIndex(in plan: [Segment], forPlaylistTime seconds: Double) -> Int {
        guard !plan.isEmpty else { return 0 }
        var lo = 0
        var hi = plan.count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if plan[mid].startSeconds <= seconds { lo = mid + 1 } else { hi = mid }
        }
        return min(max(lo - 1, 0), plan.count - 1)
    }

    /// Segment index whose served `#EXTINF` span covers `seconds` on the playlist axis AVPlayer
    /// sees (matching `start()`'s initial anchor and keyframe snap). Thread-safe.
    func servedSegmentIndexForPlaylistTime(_ seconds: Double) -> Int {
        restartLock.lock()
        defer { restartLock.unlock() }
        return Self.servedPlaylistSegment(in: segmentPlan, forPlaylistTime: seconds).index
    }

    /// The segment covering playlist time `seconds`, and the cumulative time at which the served
    /// playlist starts it. `#EXTINF` rounds each segment duration to milliseconds (`%.3f`), so the
    /// served playlist axis drifts from raw `Segment.startSeconds` over long 23.976 / 29.97 fps films.
    nonisolated static func servedPlaylistSegment(
        in plan: [Segment], forPlaylistTime seconds: Double
    ) -> (index: Int, startSeconds: Double) {
        guard !plan.isEmpty, seconds > 0 else { return (0, 0) }
        var start = 0.0
        for index in 0..<(plan.count - 1) {
            let next = start + LiveEdgePolicy.servedSeconds(plan[index].durationSeconds)
            if seconds < next { return (index, start) }
            start = next
        }
        return (plan.count - 1, start)
    }

    /// Where a resume starts: its segment's keyframe when that lies within `maxBackSeconds` before it.
    nonisolated static func resumeSnapStart(
        _ start: Double, segmentStart: Double, maxBackSeconds: Double?, boundariesAreKeyframes: Bool
    ) -> Double {
        guard boundariesAreKeyframes, start.isFinite, let maxBackSeconds, maxBackSeconds.isFinite,
              maxBackSeconds > 0, segmentStart.isFinite, segmentStart < start,
              start - segmentStart <= maxBackSeconds else { return start }
        // The mount seek is cut to 1/600 s. Rounded down it would land in the segment before, below the
        // producer's anchor, and cost the restart this start avoids.
        let ticks = (segmentStart * 600 - 1e-6).rounded(.up)
        guard ticks > 0 else { return 0 }
        return min(start, ticks / 600 + 1e-6)
    }

    /// AE#141: whether the active producer's march can plausibly deliver the segment covering
    /// playlist time `seconds` without a re-anchor. The seek-deadline path asks this before
    /// preserving a "progressing" producer: progress toward a region the pending target is not
    /// in is not worth preserving (640 s target, march at ~316 s: 3x30 s serve timeouts ride to
    /// item death long before the march arrives). `true` with no provider (nothing to judge).
    func producerCoversPlaylistTime(_ seconds: Double) -> Bool {
        guard let prov = provider else { return true }
        return prov.activeMarchCovers(segmentIndexForPlaylistTime(seconds))
    }

    /// AE#1457: whether the running producer opened at the segment covering playlist time `seconds` and is
    /// still writing it. A restart there would ask the source for the same bytes again.
    func producerIsWritingSegment(atPlaylistTime seconds: Double) -> Bool {
        let index = segmentIndexForPlaylistTime(seconds)
        return currentProducerBaseIndex == index && !currentProducerFinished
            && subsystemSnapshot().cache?.peekURL(index: index) == nil
    }

    /// #941: whether the pump being replaced had already read up to `restartIndex`: it opened at or
    /// before it and has cut every segment in front of it. A pump writes its segments in order from
    /// where it opened, so those two facts make the stretch contiguous.
    nonisolated static func restartContinuesHarvestRun(runStartIndex: Int?, runHighestCaptured: Int,
                                                       restartIndex: Int) -> Bool {
        guard let runStartIndex, runHighestCaptured >= runStartIndex else { return false }
        return runStartIndex <= restartIndex && runHighestCaptured >= restartIndex - 1
    }

    /// #93 restart latency: phase split for the "restart took" line, so a slow restart names the
    /// phase that ate the time (old-pump stop wait, wedged-reopen, demuxer seek, producer build).
    nonisolated static func restartPhaseSummary(
        stopWaitMs: Double, reopenMs: Double?, seekMs: Double, buildMs: Double
    ) -> String {
        var parts = ["stopWait=\(Int(stopWaitMs))ms"]
        if let reopenMs { parts.append("reopen=\(Int(reopenMs))ms") }
        parts.append("seek=\(Int(seekMs))ms")
        parts.append("build=\(Int(buildMs))ms")
        return parts.joined(separator: " ")
    }

    /// A new demuxer for the #79 / #169 reopen, registered for `stop()` before its blocking open, or
    /// nil when a stop already superseded the restart at `epoch`.
    func registerRestartReopenDemuxer(epoch: UInt64) -> Demuxer? {
        restartLock.lock()
        defer { restartLock.unlock() }
        guard sessionEpoch == epoch else { return nil }
        let fresh = Demuxer()
        restartReopenDemuxer = fresh
        return fresh
    }

    private func unregisterRestartReopenDemuxer(_ dem: Demuxer) {
        restartLock.lock()
        if restartReopenDemuxer === dem { restartReopenDemuxer = nil }
        restartLock.unlock()
    }

    // Driven exclusively through requestRestart(at:) so bursts coalesce (#35).
    private func performRestart(at idx: Int) {
        restartGate.lock()
        defer { restartGate.unlock() }

        restartLock.lock()
        guard idx >= 0, idx < segmentPlan.count, let dem = demuxer else {
            restartLock.unlock()
            return
        }
        let epoch = sessionEpoch
        let old = producer
        producer = nil
        let ab = audioBridge
        let targetStartPts = segmentPlan[idx].startPts
        let videoTb = savedVideoConfig?.timeBase ?? AVRational(num: 1, den: 1000)
        // AE#169 round 2: consume the suspect-dead mark (the demuxer's last read threw); this
        // restart replaces it via the #79 fresh-demuxer path instead of seeking the failed
        // connection.
        let demuxerSuspectDead = mainDemuxerSuspectDead
        mainDemuxerSuspectDead = false
        let outgoingRunStart = pumpRunStartIndex
        restartLock.unlock()

        // AE#443: off `restartLock`, and before `old.stop()` releases the muxer its byte total is read
        // from.
        retireProducer(old)

        let restartStart = DispatchTime.now()
        func msSince(_ t: DispatchTime) -> Double {
            Double(DispatchTime.now().uptimeNanoseconds - t.uptimeNanoseconds) / 1_000_000
        }
        var stopWaitMs: Double = 0
        var reopenMs: Double? = nil
        var seekMs: Double = 0

        // The new producer reuses this demuxer unless we have to replace a wedged (#79) or
        // suspect-dead (#169) one, below.
        var activeDem = dem
        var freshDemuxer: Demuxer?
        var oldPumpExited = true
        if let old {
            old.stop()
            dem.interruptActiveRead()
            oldPumpExited = old.waitForFinish(timeout: 5.0)
            if oldPumpExited { dem.clearReadInterrupt() }
            stopWaitMs = msSince(restartStart)
        }
        var demAborted = false
        if !oldPumpExited || demuxerSuspectDead {
            // #79: the old pump is wedged in a blocking network read on the SHARED demuxer; stop() can't
            // unblock a socket read, so waitForFinish timed out. Reusing this demuxer makes the new
            // producer's first post-seek read queue behind that stuck read for the full ~20s
            // connStallTimeout (the reporter's ~25s restart), after which the abandoned reader also steals
            // the first packet. markClosed() aborts the stuck read immediately (the existing thread-safe
            // unblock) but dooms the demuxer, so open a FRESH one and hand it to the new producer. Open
            // FIRST, abort only on success, so a reopen failure falls back to the prior abandon behaviour
            // (no regression) rather than poisoning the only demuxer. Scoped to the VOD single-demuxer
            // scrub case; the side-source / live-reopen paths keep their existing behaviour.
            // AE#169 round 2 takes the same path when the pump exited BECAUSE the demuxer's read
            // threw: the connection is known-bad, so the revive gets one fresh connection instead
            // of seeking the demuxer that just failed.
            if !isLiveSession, sideAudioDemuxer == nil, let fresh = registerRestartReopenDemuxer(epoch: epoch) {
                let reopenStart = DispatchTime.now()
                // AE#937: on a one-request origin the wedged read holds the only slot, so the fresh
                // open would wait it out and then overcommit. Abort it first; a failed reopen then
                // leaves a closed demuxer, whose first read fails into the next #169 revive.
                let abortedFirst = Self.abortsWedgedReadBeforeReopen(
                    oldPumpExited: oldPumpExited,
                    originSerial: OriginRequestBudget.shared.requiresSerialRequests(sourceURL))
                if abortedFirst {
                    dem.markClosed()
                    demAborted = true
                }
                do {
                    // .restartReopen: bounded find_stream_info budget; the FULL playback budget was
                    // the bulk of a 44 s wedge-reopen over WAN (#93 residual). The pass itself must
                    // run so video_delay resolves, else B-frame dts arrive broken (#93 judder).
                    // A sequential origin keeps its declaration on the fresh open too: a ranged
                    // reopen would splice fabricated-position bytes into the new pump.
                    try fresh.open(
                        url: sourceURL, extraHeaders: sourceHTTPHeaders,
                        profile: restartReopenProfile,
                        isLive: false)
                    dem.markClosed() // abort any wedged read now that the replacement is ready
                    freshDemuxer = fresh
                    activeDem = fresh
                    EngineLog.emit(
                        "[HLSVideoEngine] restart at idx=\(idx): "
                        + (oldPumpExited
                            ? "#169 demuxer suspect-dead after read error; "
                            : "old producer wedged in a read past 5s; aborted it and ")
                        + "reopened a fresh demuxer",
                        category: .session
                    )
                } catch {
                    unregisterRestartReopenDemuxer(fresh)
                    fresh.close()
                    EngineLog.emit(
                        "[HLSVideoEngine] restart at idx=\(idx): "
                        + (oldPumpExited ? "#169 suspect-dead demuxer" : "old producer wedged")
                        + "; reopen failed (\(error)), "
                        + (abortedFirst ? "the aborted demuxer stays (one-request origin)" : "reusing the demuxer"),
                        category: .session
                    )
                }
                reopenMs = msSince(reopenStart)
            } else if !oldPumpExited {
                EngineLog.emit(
                    "[HLSVideoEngine] restart at idx=\(idx): old producer didn't exit within 5s, abandoning it "
                    + "(its in-flight read shares the demuxer and may consume the first post-seek packet; "
                    + "if the new session starts a GOP late, this is why)",
                    category: .session
                )
            }
        }
        if !oldPumpExited, activeDem === dem, !demAborted {
            dem.clearReadInterrupt()
        }

        // Seek to the exact video-stream plan timestamp with the target as the lower bound. A
        // global time seek can choose a much earlier sync point in a multi-stream MP4 (#191).
        // Seek outside restartLock (network-bound). Concurrent stop() calls markClosed() so the
        // seek fails fast instead of racing teardown.
        let seekStart = DispatchTime.now()
        // Disc plans use folded multi-clip timestamps that are not valid raw seek targets.
        if savedVideoConfig?.transcoder != nil,
           activeDem.seek(toKeyframeBefore: targetStartPts, streamIndex: videoStreamIndex, timeBase: videoTb) {
            // The transcode route decodes up to the target, so it starts on the keyframe before it.
        } else if activeDem.isDiscSource || !activeDem.seek(to: targetStartPts, streamIndex: videoStreamIndex) {
            let absoluteTargetSeconds = Double(targetStartPts) * Double(videoTb.num) / Double(videoTb.den)
            activeDem.seek(to: absoluteTargetSeconds)
        }
        // AE#782: after the seek, so a container whose seek reads (a TS bisection) spends none of it.
        activeDem.notePlaybackRepositioned()
        // Re-arm bridge PTS rebase so the encoder timeline starts from the new demuxer cursor.
        ab?.startSegment()
        seekMs = msSince(seekStart)

        // AE#1494: the provider resets this only for the restarts it fires. After a revive the front of
        // the dead producer stayed, and a hole below it read as something the new one would still write.
        if !isLiveSession { cache?.resetHighWaterForRestart() }

        // Re-validate: a stop() landing during waits bumped sessionEpoch; don't resurrect into a torn-down session.
        restartLock.lock()
        if let freshDemuxer, restartReopenDemuxer === freshDemuxer { restartReopenDemuxer = nil }
        guard sessionEpoch == epoch else {
            restartLock.unlock()
            // #79: a reopened demuxer (replacing a wedged one) must not leak when stop() superseded us.
            freshDemuxer?.close()
            EngineLog.emit(
                "[HLSVideoEngine] restart at idx=\(idx): superseded by stop(), unwinding",
                category: .session
            )
            return
        }
        // #79: install the reopened demuxer only inside the validated section so makeProducer reads it and a
        // concurrent teardown can't race a resurrected demuxer into a torn-down session.
        if let freshDemuxer {
            demuxer = freshDemuxer
            retireDemuxer(dem)   // AE#443: nothing puts this one back, so the swap is already final
            // #433: the network axis belongs to the reader that is SERVING. The aborted one owned the
            // `.reconnecting` the host is still reading, and its pump can outlive this swap, so it is
            // unwired here rather than left able to speak for a session it no longer feeds. The incoming
            // reader takes the sink, and (new-listener rule in `NetworkPhaseGate`) announces its own first
            // delivery even though it already served this session's `find_stream_info` into a nil sink.
            dem.onNetworkPhaseChanged = nil
            freshDemuxer.onNetworkPhaseChanged = onNetworkPhaseChanged   // re-wire stall signal onto the reopened demuxer (#85)
            freshDemuxer.playIntentProvider = playIntentProvider   // and the pause bound its held connection is judged on (#377)
        }
        do {
            let newProd = try makeProducer(baseIndex: idx)
            producer = newProd
            anchorShiftLock.lock()
            recutMark = recutMark?.installing(producerEpoch: newProd.epoch, at: idx)
            anchorShiftLock.unlock()
            restartLock.unlock()
            newProd.start()
        } catch {
            restartLock.unlock()
            EngineLog.emit(
                "[HLSVideoEngine] restart at idx=\(idx) failed: \(error)",
                category: .session
            )
            return
        }

        let elapsedMs = msSince(restartStart)
        let absoluteTargetSeconds = Double(targetStartPts) * Double(videoTb.num) / Double(videoTb.den)
        // #416: the outgoing pump's run ends where it got to and the new one begins here. Whatever
        // lies between the two was skipped, and a subtitle set stranded on the near side of that
        // gap can no longer be read as the line still on screen at the landing.
        // #941: unless this restart only continues the outgoing run (the pump cut every segment up
        // to the one it now opens at, the out-of-range fetch of the next segment). That run read
        // through this anchor, not just to its last harvested subtitle packet, and without the claim
        // the stretch between the two reads as a hole nobody will ever fill: the drain holds at it
        // until its budget runs out and then decodes across before the new run has harvested the set
        // that sits there.
        let continuesRun = Self.restartContinuesHarvestRun(
            runStartIndex: outgoingRunStart, runHighestCaptured: old?.epochHighestCaptured ?? Int.min,
            restartIndex: idx)
        if continuesRun {
            subtitlePacketStore.noteHarvestReach(.pump, through: absoluteTargetSeconds)
        }
        subtitlePacketStore.noteHarvestAnchor(.pump, at: absoluteTargetSeconds)
        restartLock.lock()
        pumpRunStartIndex = idx
        restartLock.unlock()
        // build = everything after the seek (re-validation, muxer/producer construction, start).
        let buildMs = max(0, elapsedMs - stopWaitMs - (reopenMs ?? 0) - seekMs)
        EngineLog.emit(
            "[HLSVideoEngine] producer restarted at idx=\(idx) (seek=\(String(format: "%.2f", absoluteTargetSeconds))s [absolute source-PTS], restart took \(String(format: "%.0f", elapsedMs))ms; "
            + Self.restartPhaseSummary(stopWaitMs: stopWaitMs, reopenMs: reopenMs, seekMs: seekMs, buildMs: buildMs)
            + (continuesRun ? "; continues run" : "") + ")",
            category: .session
        )
    }

}

extension HLSVideoEngine {
    /// Puts the demuxer where the first producer starts: no-op at segment 0. Seeks on the video
    /// stream's exact plan timestamp and forbids an earlier landing where the index allows it. A global time seek can choose
    /// the previous sync point in a multi-stream MP4, leaving the producer to scan a whole GOP over
    /// the origin before writing anything (#191).
    func seekToInitialProducerStart(_ dem: Demuxer) {
        initialProducerSeek()?(dem)
    }

    /// The seek `seekToInitialProducerStart` runs, nil at segment 0. Built from the session's state
    /// now, so it can run later on the pump thread (AE#1095).
    func initialProducerSeek() -> (@Sendable (Demuxer) -> Void)? {
        let plan = segmentPlan
        guard initialProducerBaseIndex > 0, initialProducerBaseIndex < plan.count else { return nil }
        let targetPts = plan[initialProducerBaseIndex].startPts
        let streamIndex = videoStreamIndex
        let tb = savedVideoConfig?.timeBase ?? AVRational(num: 1, den: 1000)
        let transcodes = savedVideoConfig?.transcoder != nil
        return { dem in
            if transcodes, dem.seek(toKeyframeBefore: targetPts, streamIndex: streamIndex, timeBase: tb) {
                dem.notePlaybackRepositioned()
                return
            }
            // Disc plans use folded multi-clip timestamps that are not valid raw seek targets.
            if dem.isDiscSource || !dem.seek(to: targetPts, streamIndex: streamIndex) {
                dem.seek(to: Double(targetPts) * Double(tb.num) / Double(tb.den))
            }
            dem.notePlaybackRepositioned()
        }
    }
}

/// The fragment builder of the source-keyframe preview, behind a lock: its muxer stages each build
/// under a name taken from the index and every preview builds index 0, and it reads the session's
/// codec parameters, which `stop()` frees once `close()` has returned.
final class PreviewKeyframeBuilder: @unchecked Sendable {
    private let builder: IFrameFragmentBuilder
    private let lock = NSLock()
    private var closed = false

    init(_ builder: IFrameFragmentBuilder) {
        self.builder = builder
    }

    /// One keyframe at file time 0, as a standalone fMP4's init and fragment.
    func build(payload: Data, durationSeconds: Double) -> IFrameFragmentBuilder.Output? {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return nil }
        return builder.build(payload: payload, index: 0, startSeconds: 0,
                             durationSeconds: max(durationSeconds, 0.04))
    }

    /// Waits for a build in flight; every later call answers nil.
    func close() {
        lock.lock()
        closed = true
        lock.unlock()
    }
}

// MARK: - AE#1095 parking

extension HLSVideoEngine {
    /// What a stop has to read off the session before it clears it, for `park(cache:snapshot:)`.
    struct ParkingSnapshot: Sendable {
        let key: ParkedSegmentSession.Key
        let plan: [Segment]
        let epochAxis: EpochAxisTable
        let playlistShiftSeconds: Double
        let lateAudioStarts: [HLSSegmentProducer.LateAudioStart]
        let subtitles: SubtitlePacketStore
        let videoPictureTimes: VideoPictureTimes
        /// Asked at the parking itself, after the pump read its last packet.
        let closedCaptions: (@Sendable () -> ClosedCaptionHarvest?)?
        let unindexedSource: ParkedSegmentSession.UnindexedSource?
        let store: ParkedSegmentSessionStore
        let storeLook: UInt64
    }

    func parkingSnapshot() -> ParkingSnapshot? {
        guard let key = parkingKey else { return nil }
        restartLock.lock()
        let plan = segmentPlan
        restartLock.unlock()
        guard !plan.isEmpty else { return nil }
        anchorShiftLock.lock()
        let axis = epochAxisByIndex
        let lateStarts = lateAudioStarts
        anchorShiftLock.unlock()
        return ParkingSnapshot(key: key, plan: plan, epochAxis: axis,
                               playlistShiftSeconds: playlistShiftSeconds,
                               lateAudioStarts: lateStarts,
                               subtitles: subtitlePacketStore,
                               videoPictureTimes: videoPictureTimes,
                               closedCaptions: closedCaptionHarvestForParking,
                               unindexedSource: unindexedSource,
                               store: parkingStore,
                               storeLook: parkingStore.lookCount)
    }

    /// Moves the stopped session's segments into a parked directory and hands them to the store.
    /// Called from the stop's detached cleanup, after the producer finished and the server stopped.
    static func park(cache: SegmentCache, snapshot: ParkingSnapshot) {
        // A volume that ran out of space wants these bytes back now, not at the next load.
        guard !cache.storageExhausted,
              let directory = ParkedSegmentSession.makeDirectory(besides: cache.sessionDir) else { return }
        guard let segments = cache.detachForParking(into: directory.url) else {
            if directory.markerFD >= 0 { Darwin.close(directory.markerFD) }
            try? FileManager.default.removeItem(at: directory.url)
            return
        }
        snapshot.store.park(ParkedSegmentSession(
            key: snapshot.key, plan: snapshot.plan, segments: segments,
            epochAxis: snapshot.epochAxis, playlistShiftSeconds: snapshot.playlistShiftSeconds,
            lateAudioStarts: snapshot.lateAudioStarts,
            subtitles: snapshot.subtitles, videoPictureTimes: snapshot.videoPictureTimes,
            closedCaptions: snapshot.closedCaptions?(),
            unindexedSource: snapshot.unindexedSource,
            markerFD: directory.markerFD),
            ifNoLookSince: snapshot.storeLook)
    }

    /// AE#1095: adopts the parked session the key check handed this one when it was cut on the same
    /// segment plan, and discards it otherwise. The first producer then starts at the first segment
    /// the parked session lacks, which is the state a session is in after its producer restarted
    /// ahead of a playhead that still plays from the cache.
    func adoptParkedSegmentsIfPlanMatches(plan: [Segment], cache segmentCache: SegmentCache) {
        guard let parked = parkedCandidate else { return }
        parkedCandidate = nil
        guard parked.plan == plan else {
            parked.discard(reason: "the segment plan differs (\(parked.plan.count) parked against "
                           + "\(plan.count) segments)")
            return
        }
        let start = initialProducerBaseIndex
        let frontier = SegmentCache.parkedAdoptionFrontier(
            start: start,
            stored: Set(parked.segments.files.keys),
            folded: Set(parked.segments.foldCounts.keys),
            planCount: plan.count)
        let adopted = segmentCache.adoptParked(parked.segments, below: frontier)
        guard adopted.segments > 0 else {
            parked.discard(reason: "none of its segments lie below idx=\(frontier)")
            return
        }
        // The epochs that cut the adopted segments say where AVPlayer places them (AE#418); the
        // producer at the frontier records its own epoch there and drops nothing below it.
        var axis = parked.epochAxis.keeping(below: frontier)
        var startLead = 0.0
        if frontier > start {
            // An opening a producer recorded has the lead in its worth already. The mark an earlier
            // adoption left here has not, and shows as one with no backoff.
            if axis.opening(at: start)?.gateBackoffSeconds ?? 0 == 0 {
                startLead = Self.keyframeLead(openingVideoSeconds: segmentCache.openingVideoSeconds(start),
                                              advertisedStart: plan[start].startSeconds)
            }
            axis.markAdoptedStart(at: start)
        }
        anchorShiftLock.lock()
        adoptedStartLead = (start, startLead)
        epochAxisByIndex = axis
        // Nothing measures an adopted stretch again. One that runs on past the frontier counts too: the
        // producer there finds the same first audio frame. One that begins at or past it is measured anew.
        lateAudioStarts = parked.lateAudioStarts.filter { $0.videoSeconds < plan[frontier].startSeconds }
        anchorShiftLock.unlock()
        setPlaylistShiftSeconds(parked.playlistShiftSeconds)
        subtitlePacketStore.adoptContents(of: parked.subtitles)
        videoPictureTimes.adoptContents(of: parked.videoPictureTimes)
        if let captions = parked.closedCaptions { onParkedClosedCaptions?(captions) }
        initialProducerBaseIndex = frontier
        adoptedParkedSegments = true
        parked.finishAdoption(segments: adopted.segments, bytes: adopted.bytes, frontier: frontier)
    }
}
