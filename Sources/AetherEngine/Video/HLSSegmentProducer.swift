import CoreMedia
import Foundation
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Drives one playback session's read-to-mux pipeline via a per-segment
/// `MP4SegmentMuxer` writing into `SegmentCache`. Forward-only; backward
/// scrubs restart with a new instance at a non-zero `baseIndex`.
final class HLSSegmentProducer: @unchecked Sendable {

    /// Per-stream codec config carried from `HLSVideoEngine` into the muxer setup.
    struct StreamConfig {
        let codecpar: UnsafePointer<AVCodecParameters>
        let timeBase: AVRational
        /// Override the codec_tag emitted by the mp4 sub-muxer. Used to
        /// force `dvh1` / `hvc1` / `avc1` instead of FFmpeg's defaults
        /// of `hev1` / `h264`, which AVPlayer rejects.
        let codecTagOverride: String?
        /// What the muxer does with the source dvcC record. See `MP4SegmentMuxer.DoviConfigPolicy`.
        let doviConfig: MP4SegmentMuxer.DoviConfigPolicy
        /// Per-packet RPU conversion P7 -> 8.1 (HEVC P7 on DV panel). The container dvcC is a separate
        /// decision (`doviConfig`); this one rewrites the bitstream.
        let convertP7ToProfile81: Bool
        /// HDR10+ -> Dolby Vision Profile 8.1 (`LoadOptions.convertsHDR10PlusToDolbyVision`): one RPU per
        /// picture from its HDR10+, appended by `HDR10PlusDolbyVisionInjector`. nil when not converting.
        let hdr10PlusDolbyVision: HDR10PlusDolbyVisionMapping.Conversion?
        /// Optional color-signaling override forwarded to `MP4SegmentMuxer.ColorOverride`.
        let colorOverride: MP4SegmentMuxer.ColorOverride?
        /// Optional replacement for `codecpar.extradata` before write_header.
        let extradataOverride: [UInt8]?
        /// Framing measured on real packets (#365). Nil falls back to deriving it from the extradata,
        /// which is only correct while the two agree; on a source where they do not, every walker
        /// downstream (A53 captions, the DV P7 RPU rewrite) reads the packet at the wrong offsets.
        let nalFramingOverride: VideoNALFraming?
        /// Forwarded to `MP4SegmentMuxer.VideoConfig.convertsAnnexBSamples`. The packets stay Annex B
        /// up to the muxer, so `nalFramingOverride` keeps describing them.
        let convertsAnnexBSamples: Bool
        /// The session's BIT-1 framing verdict, handed to every muxer this producer builds for the
        /// program's own track (audit BIT-104).
        let nalFramingLatch: NALFramingLatch?
        /// Forwarded to `MP4SegmentMuxer.VideoConfig.stereo`.
        let stereo: StereoVideoSignal?
        /// Forwarded to `MP4SegmentMuxer.VideoConfig.declaredPictureArea` (AE#1260).
        let declaredPictureArea: CGRect?
        /// AE#886: the exact frame grid of a constant-rate track on a coarse time base. Non-nil gives
        /// the muxer the grid's time base and puts every on-grid frame onto its slot.
        let frameGrid: CFRFrameGrid?
        /// Sodalite#236: the session's "this is 2:3 film" verdict, shared by every producer so one that
        /// starts after a seek retimes from its first frame. Only read when `frameGrid` is 24p.
        let pulldownLatch: PulldownCadenceLatch?
        /// The transcode route (`LoadOptions.transcodesVideoForAirPlayReceiver`): the session's encoder.
        /// Non-nil makes `codecpar` the encoder's output and puts a `VideoTranscodeStage` between the
        /// demuxer and the pump, so the source's own video packets never reach the muxer.
        let transcoder: VideoTranscoder?

        init(
            codecpar: UnsafePointer<AVCodecParameters>,
            timeBase: AVRational,
            codecTagOverride: String?,
            doviConfig: MP4SegmentMuxer.DoviConfigPolicy = .keep,
            convertP7ToProfile81: Bool = false,
            hdr10PlusDolbyVision: HDR10PlusDolbyVisionMapping.Conversion? = nil,
            colorOverride: MP4SegmentMuxer.ColorOverride? = nil,
            extradataOverride: [UInt8]? = nil,
            nalFramingOverride: VideoNALFraming? = nil,
            convertsAnnexBSamples: Bool = false,
            nalFramingLatch: NALFramingLatch? = nil,
            stereo: StereoVideoSignal? = nil,
            declaredPictureArea: CGRect? = nil,
            frameGrid: CFRFrameGrid? = nil,
            pulldownLatch: PulldownCadenceLatch? = nil,
            transcoder: VideoTranscoder? = nil
        ) {
            self.transcoder = transcoder
            self.stereo = stereo
            self.declaredPictureArea = declaredPictureArea
            self.frameGrid = frameGrid
            self.pulldownLatch = pulldownLatch
            self.codecpar = codecpar
            self.timeBase = timeBase
            self.codecTagOverride = codecTagOverride
            self.doviConfig = doviConfig
            self.convertP7ToProfile81 = convertP7ToProfile81
            self.hdr10PlusDolbyVision = hdr10PlusDolbyVision
            self.colorOverride = colorOverride
            self.extradataOverride = extradataOverride
            self.nalFramingOverride = nalFramingOverride
            self.convertsAnnexBSamples = convertsAnnexBSamples
            self.nalFramingLatch = nalFramingLatch
        }
    }

    /// Audio wiring for stream-copy (e.g. EAC3-JOC Atmos) or FLAC bridge (TrueHD/DTS/PCM).
    struct AudioConfig {
        let codecpar: UnsafePointer<AVCodecParameters>
        let timeBase: AVRational
        /// `var` for AE#996: a live SSAI source can move its audio to another PID at an ad seam,
        /// and the producer follows it (`followsAudio(...)`). The format must not change with it.
        var sourceStreamIndex: Int32
        /// TB of packets passed to av_write_frame: source TB for stream-copy, encoder TB 1/48000 for FLAC bridge.
        let inputTimeBase: AVRational
        /// TB of demuxer packets BEFORE bridge re-stamps them. Gate target is rescaled into this TB; using
        /// inputTimeBase instead landed the target 48x too far into the source for bridged DTS.
        let sourceTimeBase: AVRational
        /// Non-nil routes each packet through bridge.feed and muxes the returned FLAC packets.
        let bridge: (any AudioTranscodingBridge)?
        /// Strip 7/9-byte ADTS header per frame for MPEG-TS AAC stream-copy into fMP4; engine synthesises the ASC.
        let stripAacAdts: Bool
        /// AE#458: the source track's language as ISO 639-2/T, carried into every muxer this config builds
        /// (a producer restart rebuilds one, so it has to live on the config, not on the first muxer).
        let language: String?
        /// Sodalite#267: a copied AAC track whose source states its priming (`AACPrimingEditList`).
        let statesAACPriming: Bool

        init(codecpar: UnsafePointer<AVCodecParameters>,
             timeBase: AVRational,
             sourceStreamIndex: Int32,
             inputTimeBase: AVRational,
             sourceTimeBase: AVRational,
             bridge: (any AudioTranscodingBridge)?,
             stripAacAdts: Bool = false,
             language: String? = nil,
             statesAACPriming: Bool = false) {
            self.codecpar = codecpar
            self.timeBase = timeBase
            self.sourceStreamIndex = sourceStreamIndex
            self.inputTimeBase = inputTimeBase
            self.sourceTimeBase = sourceTimeBase
            self.bridge = bridge
            self.stripAacAdts = stripAacAdts
            self.language = language
            self.statesAACPriming = statesAACPriming
        }
    }

    // MARK: - State

    let demuxer: Demuxer

    /// Non-nil for demuxed-audio HLS ingest (ARD-style: video-only variant + separate audio rendition).
    /// Pump pull-merges by DTS; audio classified by origin not stream index (numbering is independent,
    /// side index can alias main video index). Owned by HLSVideoEngine.
    let sideAudioDemuxer: Demuxer?

    /// AE#560: the live recording sink, read on the pump thread for every source packet. It gets
    /// its own lock rather than sharing `restartLock`: the tap is on the hot path and must never
    /// contend with a restart.
    /// AE#560 / AE#1257: the running recording and the lookback ring.
    let recordingTap = LiveRecordingTap()

    /// One-packet lookahead per source for the dual-demuxer pull-merge (yields lower-DTS first).
    private var mergeMainLookahead: UnsafeMutablePointer<AVPacket>?
    private var mergeSideLookahead: UnsafeMutablePointer<AVPacket>?

    /// Synthesized program-clock timestamps for packed-audio HLS (raw ADTS AAC, AC-3 or E-AC-3 rendition).
    /// FFmpeg's raw demuxers ignore Apple's ID3 PRIV anchor; synthesizing from the PRIV
    /// value puts side-audio on the same 90 kHz clock as the video.
    struct PackedAudioSynthClock {
        let startPts: Int64
        /// Fallback advance (one codec frame in stream TB) when demuxer duration is zero.
        let fallbackDurationPts: Int64
        /// One tick of `elapsed`. Counting samples keeps 44.1 kHz AC-3 in step: its frame is 3134.69
        /// ticks of 1/90000, FFmpeg states 3134, and summing that loses 0.8 s an hour.
        private let unit: AVRational
        private let timeBase: AVRational
        private var elapsed: Int64 = 0

        var nextPts: Int64 { startPts + av_rescale_q(elapsed, unit, timeBase) }

        /// Without a sample rate the durations are summed as stated.
        init(startPts: Int64, fallbackDurationPts: Int64,
             timeBase: AVRational = AVRational(num: 1, den: 90000), sampleRate: Int32 = 0) {
            self.startPts = startPts
            self.fallbackDurationPts = max(1, fallbackDurationPts)
            self.timeBase = timeBase
            self.unit = sampleRate > 0 ? AVRational(num: 1, den: sampleRate) : timeBase
        }

        mutating func stamp(packetDuration: Int64) -> Int64 {
            let pts = nextPts
            let duration = packetDuration > 0 ? packetDuration : fallbackDurationPts
            elapsed += max(1, av_rescale_q(duration, timeBase, unit))
            return pts
        }
    }

    private var packedSideAudioClock: PackedAudioSynthClock?
    /// First EOF on either merge source ends the stream; draining the survivor produces silent/frozen tail.
    private var mergeMainEOF = false
    /// Which clock run each merged source is in, so a restart at an ad seam does not interleave the
    /// ad with the end of the programme. See `DualSourceSeamEpochs`.
    private var mergeEpochs = DualSourceSeamEpochs()
    private var mergeSideEOF = false
    // var (not let): SSAI ad creative arrives on a new video PID mid-pump; re-pointed at the new stream.
    var videoStreamIndex: Int32
    private let cache: SegmentCache
    /// Segment index offset; 0 for initial-start, non-zero for restart sessions.
    private let baseIndex: Int
    /// The segment index this producer is anchored at (#93 residual: the provider skips firing
    /// restarts at indices the active producer demonstrably covers).
    var anchoredBaseIndex: Int { baseIndex }

    /// Source video TB, carried to rescale timestamps (avformat_write_header rewrites the muxer's TB).
    private let sourceVideoTimeBase: AVRational
    /// The source video stream's parameters, for `VideoPacketTap.begin`. The demuxer owns them and outlives the producer.
    private let videoCodecparForTap: UnsafePointer<AVCodecParameters>
    private var startedVideoPacketTap = false
    /// AE#886: `videoConfig.frameGrid` on VOD, nil on live. Pump-thread counters for the finish line.
    private let frameGrid: CFRFrameGrid?
    /// Sodalite#236: puts 2:3 film onto `frameGrid`; nil unless the grid is 24p. Pump thread only.
    private let pulldownRetimer: PulldownCadenceRetimer?
    private var griddedVideoPackets = 0
    private var retimedVideoPackets = 0
    private var offGridVideoPackets = 0
    /// AE#1273: where the last written video sample ends (decode time plus duration, muxer time base) and
    /// the segment it went into. Pump thread only.
    private var lastVideoSampleEnd: (segment: Int, end: Int64)?
    private let videoConfig: StreamConfig
    var audioConfig: AudioConfig?

    /// Start PTS (source video TB) for each segment at baseIndex+i; used to detect segment crossings.
    private let segmentBoundaries: [Int64]

    /// Source PTS of plan time 0 (the plan's `firstKeyframePts`). The item axis every consumer sees is
    /// `sourcePts - planAnchorVideoPts`, so this is what maps an item-axis timestamp back onto a plan
    /// boundary. Deliberately NOT `videoShiftPts`: the shift additionally carries whatever this
    /// producer's gate overshot its restart target by (AE#268).
    private let planAnchorVideoPts: Int64

    /// Live mode: cuts at keyframes past targetSegmentDurationSeconds; ignores segmentBoundaries.
    let isLive: Bool

    /// #368: a sequential-origin VOD session folds timeline discontinuities the way live does.
    /// IPTV timeshift archives are chunked recordings; each chunk restarts near PTS 0, and
    /// libavformat's 33-bit wrap correction turns the backward seam into +2^33 (device: dts delta
    /// 8226410192 ticks, 363524400 + 8226410192 = 2^33 exactly). Without a rebase that leap reaches
    /// the cutter as item-axis time and walks its index to the plan tail, after which the session is
    /// structurally dead (frozen playlist, permanent park, refused re-anchor). The SW host already
    /// folds these seams for forward-only VOD (SoftwarePlaybackHost.shouldFoldTimeline); this is the
    /// producer-path equivalent. `isSourceReplay` stays in the shared path untouched: it requires a
    /// recent unplanned reconnect, which a sequential origin (single connection, no reconnect)
    /// can never have.
    private let foldsSequentialTimeline: Bool

    /// The timeline-rebase gate for both stream rebases: live program boundaries and sequential
    /// chunk seams share one definition of "discontinuity" (the thresholds below).
    private var rebasesTimelineOnDiscontinuity: Bool { isLive || foldsSequentialTimeline }

    private var liveCurrentSegmentIndex: Int
    private var liveSegmentStartPtsSeconds: Double = 0
    private var liveFirstSegmentOpened = false

    /// Start-PTS (seconds) per live segment index; removed once reported to keep map bounded.
    private var liveSegmentStartByIndex: [Int: Double] = [:]

    /// Fires synchronously on the pump thread per finalized live segment (index, duration, startSeconds, discontinuous).
    var onLiveSegmentFinalized: (@Sendable (Int, Double, Double, Bool) -> Void)?
    /// `liveSourceStarvationTimeoutSeconds` for this producer. Only a test changes it, through
    /// `HLSVideoEngine.liveStallClocksLiftedForTesting`; set before the pump starts.
    var sourceStarvationTimeoutSeconds = HLSSegmentProducer.liveSourceStarvationTimeoutSeconds
    /// AE#684: the sound a finalized live segment carries (index, first and last audio packet on the
    /// output axis, seconds). Fired just before `onLiveSegmentFinalized` for the same index.
    var onLiveSegmentSound: (@Sendable (Int, Double, Double) -> Void)?
    /// AE#936: the presentation time of every live video packet read, on the `onLiveSegmentFinalized`
    /// start axis, so the first-serve gate can tell a drained burst from one still arriving.
    var onLiveReadHead: (@Sendable (Double) -> Void)?
    /// Keyed by segment index; a nil value is a segment cut with no audio packet in it.
    private var liveSegmentSoundByIndex: [Int: (first: Double, last: Double)?] = [:]
    /// AE#684: set for the length of one merged read, so a second reader thread trips the assertion there.
    private var mergedReadInFlight = false

    /// AE#443: the resident segment count the live runaway park may use, from the session that owns the
    /// window (`VideoSegmentProvider.liveResidentParkCap`). Unset leaves the static floor, which is the
    /// pre-#443 behaviour.
    var liveResidentCapProvider: (@Sendable () -> Int)?

    /// Sequential-VOD twin of `onLiveSegmentFinalized` (index, real duration in seconds): feeds
    /// the append playlist whose EXTINF must match the media actually muxed. Set only for
    /// sequential-origin sessions; nil keeps the historical VOD behavior byte-identical.
    var onSequentialSegmentFinalized: (@Sendable (Int, Double) -> Void)?
    /// Item-axis start (seconds) per VOD segment, recorded at the #65 ledger site as each
    /// segment opens. Pump-thread only.
    private var vodSegmentStartByIndex: [Int: Double] = [:]
    /// Capture and duration arrive in either order: the muxer rotation can fire off an AUDIO
    /// packet crossing the boundary before the first video packet of the new segment has
    /// recorded its start (the duration source). The report fires once BOTH are in. Pump-thread only.
    private var seqCapturedAwaitingDuration: Set<Int> = []
    private var seqDurationAwaitingCapture: [Int: Double] = [:]
    /// The most recent segment index the ledger recorded a start for: a long GOP can SKIP plan
    /// indices entirely (a 5.76 s cut spans two 4 s boundaries), so duration pairing runs against
    /// the last RECORDED index, and the skipped holes report duration 0 (the playlist renderer
    /// omits zero-duration entries). Pump-thread only.
    private var lastSeqLedgerSeg = Int.min
    /// The provider's append API is strictly contiguous; captures, holes and the EOF tail can
    /// resolve out of order, so reports funnel through this small reorder buffer. Pump-thread only.
    private var seqNextReportIndex: Int? = nil
    private var seqReadyReports: [Int: Double] = [:]

    /// #369: highest sequential index the append playlist can currently advertise (only entries
    /// with a real duration get a URI). Pump-thread only; read by the advance park to detect a
    /// release target beyond the advertisable frontier.
    private var seqHighestAdvertisedIndex = Int.min

    /// #369: one-shot latches for the containment logs. Pump-thread only.
    private var loggedVideoWriteFailure = false
    private var loggedSequentialParkSkip = false
    private var loggedSequentialParkTrickle = false
    /// AE#958: the cadence of the sequential park trickle, the last real cut duration. Pump-thread only.
    private var lastSequentialSegmentDuration: Double?

    /// Order-preserving funnel for sequential finalize reports.
    private func emitSequentialReport(index: Int, duration: Double) {
        // Anchored on the pump's first segment, not on the first report: a hole a long first GOP
        // skipped is known before that segment's capture lands, and anchoring on the hole would
        // leave every later report waiting for an index below it.
        let base = seqNextReportIndex ?? min(index, baseIndex)
        seqNextReportIndex = base
        seqReadyReports[index] = duration
        var next = base
        while let d = seqReadyReports.removeValue(forKey: next) {
            onSequentialSegmentFinalized?(next, d)
            if d > 0 { seqHighestAdvertisedIndex = next }   // #369: zero-duration holes get no URI
            next += 1
        }
        seqNextReportIndex = next
    }

    /// #369: the advance park releases on a consumer fetch of `target`, but a sequential append
    /// playlist can only advertise up to the frontier this pump's OWN finalize reports have fed
    /// it, so parking on an index beyond that is waiting for oneself (field case: a fold-to-tail
    /// parked at target=364 while the playlist ended at seg61). A negative target releases
    /// instantly, so it is no deadlock. Pure for the unit test.
    static func sequentialParkWouldSelfDeadlock(target: Int, highestAdvertised: Int) -> Bool {
        target >= 0 && target > highestAdvertised
    }

    /// AE#958: a sequential append playlist is an EVENT playlist, and AVPlayer stops fetching from
    /// one that has not grown for about 45 s even with listed segments still ahead of it (measured
    /// after a jump back into the cache: it fetched 59...70 of 87 listed, then stalled). The advance
    /// park froze it for exactly that long, because the consumer reached its release target only by
    /// replaying what it had jumped over, and a sequential origin has no restart to recover with.
    /// So while the consumer is playing, a park releases one segment per segment duration: the
    /// playlist grows at least in real time and the lead over the consumer stays where it was.
    /// A paused or frozen consumer gets no trickle, which leaves the wedge detector its case.
    static func sequentialParkTrickleDue(parkedSeconds: Int, cadenceSeconds: Double,
                                         consumerRendering: Bool) -> Bool {
        consumerRendering && Double(parkedSeconds) >= max(1, cadenceSeconds)
    }

    /// Forward discontinuity threshold. Distinct from NOPTS-dts repair (+1 tick scale); only fires on genuine multi-second leaps.
    static let discontinuityThresholdSeconds: Double = 10.0

    /// Tighter backward threshold (1.5 s) because any backward leap past the 0.5 s monotonic-glitch ceiling is a program boundary.
    /// 10 s symmetric threshold left a dead zone for short SSAI bumpers (~5 s reset); audio stutter resulted.
    static let discontinuityBackwardThresholdSeconds = LiveTimelineFold.shortBackwardSeconds

    /// #368: rebase math of the video-stream timeline rebase; pure so the 2^33 chunk-seam wrap can be
    /// pinned in a unit test against the device trace. Output dts continues one fallback frame past
    /// the last output, whatever the source leaped to.
    static func rebasedVideoShift(
        srcDts: Int64,
        lastSrcDts: Int64,
        oldShift: Int64,
        fallbackDurationPts: Int64
    ) -> (newShift: Int64, continuationDts: Int64) {
        let lastOutputDts = SourceTimestampBounds.difference(lastSrcDts, oldShift)
        let continuationDts = SourceTimestampBounds.sum(lastOutputDts, max(fallbackDurationPts, 1))
        return (SourceTimestampBounds.difference(srcDts, continuationDts), continuationDts)
    }

    /// Derive audio shift so boundary packet lands exactly on the video seam regardless of source base.
    /// Fixes amux ad creatives (Pluto: video clock starts at 0, audio near 2^33); copying video shift directly hangs audio.
    static func seamDerivedAudioShift(
        audioBoundarySrcDts: Int64,
        seamOutAudioTb: Int64
    ) -> Int64 {
        SourceTimestampBounds.difference(audioBoundarySrcDts, seamOutAudioTb)
    }

    /// The video shift in the audio time base, when it puts an audio packet next to the picture.
    ///
    /// One transport stream stamps picture and sound from one clock, so across a seam the sound moves
    /// by what the picture moved by. Snapping the first audio packet after the seam onto the seam
    /// (`seamDerivedAudioShift`) assumes that packet belongs there. On a channel made of files it
    /// may not: a track that is silent for the first seconds of the new file, or one the producer
    /// follows a few seconds in, was pulled ahead of the picture by exactly that wait, for the rest
    /// of the session. nil when the packet would land `toleranceSeconds` or more from the last
    /// picture: the video has not crossed this seam yet, or the stream has a clock of its own.
    static func sharedClockAudioShift(
        audioDts: Int64, videoShift: Int64, lastVideoSourceDts: Int64,
        videoTimeBase: AVRational, audioTimeBase: AVRational, toleranceSeconds: Double, acrossWrap: Bool = true
    ) -> Int64? {
        guard videoShift != Int64.min, lastVideoSourceDts != Int64.min, audioDts != Int64.min,
              audioTimeBase.num > 0, audioTimeBase.den > 0 else { return nil }
        let shift = av_rescale_q(videoShift, videoTimeBase, audioTimeBase)
        let picture = av_rescale_q(SourceTimestampBounds.difference(lastVideoSourceDts, videoShift),
                                   videoTimeBase, audioTimeBase)
        let tolerance = Int64(toleranceSeconds * Double(audioTimeBase.den) / Double(audioTimeBase.num))
        // libavformat corrects the 33-bit wrap per stream. A stream that first appears behind a clock restart
        // is not lifted by 2^33 the way the streams read before it are, so the same clock can read one wrap
        // apart in the two streams.
        let wrap = av_rescale_q(mpegTSWrapTicks, AVRational(num: 1, den: 90_000), audioTimeBase)
        // One wrap apart they still read next to each other. `tolerance` can be a minute: with the picture still
        // before the step, a program on a higher clock came within that and landed as far off.
        let acrossTolerance = min(tolerance, Int64(discontinuityThresholdSeconds * Double(audioTimeBase.den) / Double(audioTimeBase.num)))
        for candidate in [shift, SourceTimestampBounds.difference(shift, wrap), SourceTimestampBounds.sum(shift, wrap)] {
            let sound = SourceTimestampBounds.difference(audioDts, candidate)
            if abs(SourceTimestampBounds.difference(sound, picture)) < (candidate == shift ? tolerance : acrossTolerance) { return candidate }
            if !acrossWrap { break }
        }
        return nil
    }

    /// How close to the picture an audio packet has to land for the picture to be across the same step.
    /// Half the step: a picture that is still before the step lies the whole step away, one that is
    /// across it lies next to the sound, however late the sound starts behind the step. A step can be hours,
    /// so it is capped: sound that far from its picture has a clock of its own.
    static func sharedClockToleranceSeconds(audioStepSeconds: Double) -> Double {
        min(abs(audioStepSeconds) / 2, maximumSharedClockSeconds)
    }

    static let maximumSharedClockSeconds = 60.0

    /// How close to the picture the sound of a source that announces its discontinuities has to land to count as
    /// being on its clock. An ad creative there can stamp its sound from a clock of its own, and that one is
    /// snapped onto the seam.
    static let announcedSharedClockSeconds = 2.0

    static func sharedClockToleranceSeconds(audioStepSeconds: Double?, sourceAnnouncesDiscontinuities: Bool) -> Double {
        let tolerance = audioStepSeconds.map(sharedClockToleranceSeconds) ?? discontinuityThresholdSeconds
        return sourceAnnouncesDiscontinuities ? min(tolerance, announcedSharedClockSeconds) : tolerance
    }

    /// `sharedClockAudioShift` for this session: a live source with picture and sound read by one demuxer.
    /// `audioStepSeconds` is the step the audio packet made, nil for a packet behind a step the picture is
    /// known to have made.
    private func sharedClockAudioShift(audioDts: Int64, audio: AudioConfig, audioStepSeconds: Double? = nil) -> Int64? {
        guard isLive, sideAudioDemuxer == nil else { return nil }
        return Self.sharedClockAudioShift(
            audioDts: audioDts, videoShift: videoShiftPts, lastVideoSourceDts: lastVideoSourceDts,
            videoTimeBase: sourceVideoTimeBase, audioTimeBase: audio.sourceTimeBase,
            toleranceSeconds: Self.sharedClockToleranceSeconds(
                audioStepSeconds: audioStepSeconds, sourceAnnouncesDiscontinuities: sourceAnnouncesDiscontinuities),
            // A creative with its picture near zero and its sound near 2^33 has two clocks.
            acrossWrap: !sourceAnnouncesDiscontinuities)
    }

    /// How far a bridge's timeline has to jump at a seam for its output to land where `wantedShift` puts the
    /// packet. `leadTicks` is what it has jumped before: leaving that out applied every jump again at the
    /// next seam, and the sound fell further behind each time. Negative when it is ahead already, which the
    /// bridge cannot take back.
    static func bridgeJumpTicks(fedShift: Int64, wantedShift: Int64, leadTicks: Int64) -> Int64 {
        SourceTimestampBounds.difference(SourceTimestampBounds.difference(fedShift, wantedShift), leadTicks)
    }

    /// The shift a stream-copy audio rebase applies once a candidate (seam- or video-derived) is known.
    /// The candidate stands unless it would put the boundary packet more than 0.5 s before the last
    /// output, which reads as an implausible reset: then audio re-anchors one tick past that output
    /// (audit SEG-R202). Sub-frame overlap is left to `OutputTimestampSanitizer`.
    static func reanchoredAudioShift(
        lastOutputDts: Int64, boundarySrcDts: Int64, packetDts: Int64, candidateShift: Int64, timeBase: AVRational
    ) -> (shift: Int64, overlapTicks: Int64, maxOverlapTicks: Int64, reanchored: Bool) {
        let firstOutputDts = SourceTimestampBounds.difference(boundarySrcDts, candidateShift)
        let overlapTicks = SourceTimestampBounds.difference(lastOutputDts, firstOutputDts)
        let maxOverlapTicks = timeBase.num > 0
            ? Int64(0.5 * Double(timeBase.den) / Double(timeBase.num))
            : Int64.max
        guard overlapTicks > maxOverlapTicks else { return (candidateShift, overlapTicks, maxOverlapTicks, false) }
        let shift = SourceTimestampBounds.difference(SourceTimestampBounds.difference(packetDts, lastOutputDts), 1)
        return (shift, overlapTicks, maxOverlapTicks, true)
    }

    /// Raw source PTS of the previous video packet (before shift); used for live discontinuity detection.
    private var lastRawVideoPts: Int64 = Int64.min

    /// Pending #EXT-X-DISCONTINUITY for the next segment; latched on detection, cleared on segment open.
    private var pendingDiscontinuityFlag: Bool = false

    /// Forces a cut at the next keyframe regardless of the 4 s minimum; prevents #EXT-X-DISCONTINUITY arriving one segment late.
    private var pendingForceCutFlag: Bool = false

    /// Set when SSAI program switch moves videoStreamIndex to a new video PID; triggers a fresh muxer (versioned-init EXT-X-MAP).
    private var pendingVideoProgramSwitch: Bool = false

    /// #133 follow-up: whether the pending versioned-init rotation is an SSAI ad creative (new PID, carries its
    /// own DV/color signaling so the program's overrides are dropped) or a same-PID in-band parameter-set change
    /// (encoder restart / regional splice on the same program, whose overrides must be kept). Read by rotateMuxer.
    private var pendingReinitIsAdCreative: Bool = false
    /// AE#1269: the pending rotation changes the video codec (a live feed that switched from HEVC to
    /// H.264 or back on the same PID). Only the log label reads it; the overrides follow isAdCreative.
    private var pendingReinitIsCodecChange: Bool = false
    /// AE#1269: the codec the current muxer's video track was written for. Starts as the probed codec
    /// and moves with every reconstructed rotation, so a feed that switched codec is watched in its new one.
    private var muxerVideoCodec: AVCodecID
    private var liveCodecSwitchCount = 0
    /// AE#1269: the join gate opened on a keyframe of another codec than the session probed.
    private var pendingJoinIsCodecChange = false

    /// Ad creative's video config from in-band SPS/PPS (mid-stream demuxer codecpar has width/height == 0).
    private var pendingAdVideoConfig: ReconstructedVideoConfig?

    /// #133 follow-up: Annex-B SPS+PPS backing the CURRENT muxer's avcC box. The fMP4 avcC is frozen at
    /// avformat_write_header, so an in-band parameter-set change on the SAME video PID (encoder restart / regional
    /// opt-out splice, common on UK DVB via Xtream) leaves the panel decoding new slices against a stale avcC ->
    /// green frames + libav "non-existing PPS/SPS" bursts, recurring mid-stream long after the join. Comparing each
    /// keyframe's in-band sets against this triggers a versioned-init muxer rotation (the same EXT-X-MAP path SSAI
    /// uses), independent of whether the demuxer emits AV_PKT_DATA_NEW_EXTRADATA. Set at gate-open and each rotation.
    private var activeMuxerVideoExtradata: [UInt8]?
    private var vodH264Configuration: H264ConfigurationTracker?

    /// #133 follow-up diag: count of same-PID in-band parameter-set changes rotated in place, surfaced in the log.
    private var samePIDReinitCount = 0

    /// The AC-3 / E-AC-3 layout the current muxer's `dac3` / `dec3` describes: its prime frame, else the
    /// first frame it accepted. Nil until known, and for every other codec.
    private var muxerAudioLayout: AC3FrameLayout?
    private var audioLayoutGate = AudioLayoutChangeGate()
    /// A live source changed its stream-copied AC-3 / E-AC-3 layout on the same PID (2.0 ads, 5.1
    /// programme). movenc builds `dac3` / `dec3` once per init, so the next cut rotates to a versioned init
    /// primed with a frame in the new layout; without it the session keeps the layout it started on.
    private var pendingAudioLayoutReinit = false
    private var audioLayoutReinitCount = 0
    /// What the current muxer's video track was built from, so a rotation for audio alone rebuilds the
    /// same video track.
    private var currentMuxerVideoSource: (reconstructed: ReconstructedVideoConfig?,
                                          isAdCreative: Bool) = (nil, false)

    /// #133: initial live-join video config reconstructed from the gating IDR's in-band SPS/PPS. Set when a
    /// mid-stream MPEG-TS join left the probed codecpar at 0x0 (probe joined before any SPS); consumed by the
    /// FIRST allocateMuxer so avformat_write_header gets real dimensions instead of failing -22 (dead channel).
    private var pendingJoinVideoConfig: ReconstructedVideoConfig?

    /// Cross-stream rebase pairing. Video rebase is master; audio derives its shift from its OWN boundary
    /// srcDts and the shared seam OUTPUT position (not the video shift) so differing audio source bases
    /// (amux ads: video dts 0, audio near 2^33) are absorbed. Delta-based handoff accumulated per-pod A/V
    /// drift; absolute re-anchoring zeroes that. `pendingAudioInheritSeamOut` waits for audio's boundary
    /// packet (video usually crosses first). `lastIndependentAudioRebase` handles audio-first interleave.
    /// All pairing state expires after `rebasePairingWindowSeconds`.
    private var pendingAudioInheritSeamOut: (seamOutAudioTb: Int64, at: Date)? = nil
    private var lastIndependentAudioRebase: (boundarySrcDts: Int64, at: Date)? = nil
    private var pendingAudioShiftOverride: (seamOutAudioTb: Int64, boundarySrcDts: Int64, at: Date)? = nil
    private static let rebasePairingWindowSeconds: TimeInterval = 5.0

    /// Deduplicates AV_PKT_DATA_NEW_EXTRADATA detection (some demuxers re-emit identical side data periodically).
    private var lastSeenVideoExtradata: Data? = nil
    private var codecParamChangeCount = 0

    /// Discontinuity flag per live segment index; mirrors liveSegmentStartByIndex lifetime.
    private var liveSegmentDiscontinuousByIndex: [Int: Bool] = [:]
    private var loggedFirstDiscontinuity: Bool = false

    private let targetSegmentDurationSeconds: Double
    /// Real audio frame handed to every muxer this producer builds, so moov (with its packet-derived
    /// dec3/dac3/dmlp) is written at init instead of at the first cut. Two origins, one field:
    /// - AE#222 seeds it from the host, and only on a session that already proved its first segment
    ///   carries no audio (nil on a normal session).
    /// - Every audio frame a muxer accepts then replaces it, so a LATER allocation (same-PID
    ///   parameter-set rotation, SSAI program switch) starts primed too. Video leads audio across a seam,
    ///   so a rotated muxer's first cut can arrive before any post-seam audio packet exists; unprimed,
    ///   that cut defers for a sample entry the bridge's encoder latency will never deliver in time and
    ///   the pump dies with `muxerFailed`.
    ///
    /// Pump-thread confined: written only from the two audio write sites, read only from `allocateMuxer`,
    /// and every muxer allocation goes through `ensureMuxer` on the pump thread.
    private var audioMoovPrimeFrame: [UInt8]?
    /// Set on an E-AC-3 JOC stream-copy session: every muxed frame goes to it until it has decided
    /// whether the system decodes the objects to silence.
    var jocObjectsProbe: EAC3JOCObjectsProbe?
    /// True when the session's audio codec derives its mp4 sample entry from a parsed packet
    /// (AC-3/E-AC-3/TrueHD); only then is a per-frame prime copy worth the memcpy. AAC never copies.
    private let capturesAudioPrimeFrames: Bool
    /// Latched when a cut deferred for want of an audio sample entry; the pump then scans forward for one
    /// real audio frame and exits with `.needsAudioSampleEntryPrime` so the host can rebuild primed.
    private var cutDeferredAwaitingAudioSampleEntry: Bool = false
    private var _capturedAudioMoovPrimeFrame: [UInt8]?
    /// Frame captured by the pump's prime scan; read by the host after the pump exits.
    var capturedAudioMoovPrimeFrame: [UInt8]? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _capturedAudioMoovPrimeFrame
    }
    var _audioMoovPrimeUnobtainable = false
    /// AE#366: the search finished everywhere it can look and this track yielded nothing, as opposed
    /// to a read that failed on the way. Structural, so the session records it and later producers
    /// skip the search instead of paying it again per revive attempt (~256 MiB of reads each).
    var audioMoovPrimeUnobtainable: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _audioMoovPrimeUnobtainable
    }
    /// Set by the host from a previous producer's verdict; skips the search entirely.
    let audioMoovPrimeKnownUnobtainable: Bool

    /// AE#396: the bridge's own account of what it did with the source, for the pump-finished handler.
    /// Nil for a stream-copy session, which has no bridge and whose analogous verdict is
    /// `audioMoovPrimeUnobtainable`.
    var audioBridgeFeedStats: AudioBridge.FeedStats? { audioConfig?.bridge?.feedStats }
    private var currentMuxer: MP4SegmentMuxer?
    /// AE#443: totals folded off muxers this producer has ROTATED away. A rotation (program switch, ad
    /// pod, a rebuilt muxer after a failure) hands the session a fresh `ByteCounter`, so a read of the
    /// current muxer alone drops everything the previous ones emitted, and the "lifetime" it is read as
    /// silently means "since the last rotation". Guarded by `stateLock` with `currentMuxer` itself.
    private var retiredMuxerBytes: Int = 0
    private var retiredMuxerFragmentCuts: Int = 0
    private var currentMuxerSegmentIndex: Int = .min

    /// Latched once first muxer emits ftyp+moov bytes; subsequent muxers' init bytes are discarded.
    private var initCaptured: Bool = false

    /// Last valid dts per stream (source TB); used to repair NOPTS dts via lastValidDts+1.
    private var lastVideoSourceDts: Int64 = Int64.min
    private var lastAudioSourceDts: Int64 = Int64.min

    /// Pump-thread-only packet history for exact overlap after a live source reconnect.
    var liveReplayGuard = LivePacketReplayGuard()
    var interruptedReplayHistory: LivePacketReplayGuard?
    /// A bridged session looks for a replay only behind a new connection, or while one is being checked. A short
    /// file that airs over and over repeats itself exactly too, and with nothing new in between the guard
    /// would hold it back for good. Stream copy keeps looking at all times, as it always has.
    private var checksForReplay: Bool {
        audioConfig?.bridge == nil || !bridgedReplayNeedsReconnect || programReplay.isSearching || !replayPending.isEmpty
            || liveReplayGuard.isAtWork
    }
    /// Off in tests that feed a replay without a connection.
    var bridgedReplayNeedsReconnect = true

    /// What the source sends again from before a clock restart. In front of the guard, which starts over there.
    private(set) lazy var programReplay = LiveProgramReplayFilter<(packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin)>(
        isTransportClock: isLive && !sourceAnnouncesDiscontinuities && sideAudioDemuxer == nil
            && sourceVideoTimeBase.num == 1 && sourceVideoTimeBase.den == 90_000,
        mainStream: videoStreamIndex, packet: { $0.packet })

    /// Called only after the predecessor pump finished and before this pump starts.
    /// Cache continuation owns the admitted frontier, including media not rendered yet;
    /// that media remains in the retained cache, so it must not be appended a second time.
    func continueLiveReplayHistory(from predecessor: HLSSegmentProducer) {
        guard isLive, predecessor.isLive,
              sourceVideoTimeBase.num == predecessor.sourceVideoTimeBase.num,
              sourceVideoTimeBase.den == predecessor.sourceVideoTimeBase.den,
              videoStreamIndex == predecessor.videoStreamIndex,
              configuredAudioSourceStreamIndex == predecessor.configuredAudioSourceStreamIndex,
              audioConfig?.sourceTimeBase.num == predecessor.audioConfig?.sourceTimeBase.num,
              audioConfig?.sourceTimeBase.den == predecessor.audioConfig?.sourceTimeBase.den else { return }
        liveReplayGuard = (predecessor.interruptedReplayHistory ?? predecessor.liveReplayGuard).sourceContinuation()
        var accepted = [videoStreamIndex: predecessor.lastVideoSourceDts]
        if let audio = predecessor.audioConfig { accepted[audio.sourceStreamIndex] = predecessor.lastAudioSourceDts }
        programReplay.continueHistory(from: predecessor.programReplay, accepted: accepted)
        lastVideoSourceDts = predecessor.lastVideoSourceDts
        lastAudioSourceDts = predecessor.lastAudioSourceDts
        EngineLog.emit("[HLSSegmentProducer] live source replay history continued: entries=\(liveReplayGuard.historyEntryCount)",
                       category: .session)
    }
    var replayPending: [ReplayBufferedPacket] = []
    var replayReady: [ReplayBufferedPacket] = []
    var replayReadyIndex = 0
    var replayPendingBytes = 0
    var replayDeferredError: Error?
    /// Every damaged live packet this producer held, forwarded or discarded, counted before the log
    /// throttle. Pump state.
    private var damagedPacketCounts: [DamagedPacketKey: Int] = [:]
    private static let maximumReplayPendingBytes = LivePacketReplayGuard.maximumPendingBytes
    private static let maximumReplayPendingPackets = LivePacketReplayGuard.maximumPendingPackets

    /// AE#432: last GENUINE source dts per stream and the frame stride learned from it. A repaired
    /// timestamp says nothing about the source's cadence, so it is deliberately not fed back here.
    private var lastGenuineVideoSourceDts: Int64 = Int64.min
    private var lastGenuineAudioSourceDts: Int64 = Int64.min
    private var videoSourceStrideTicks: Int64 = 0
    private var audioSourceStrideTicks: Int64 = 0
    /// AE#996: packets of the stream since its last genuine dts, so a multi-frame PES divides its
    /// delta across every frame it carried.
    private var videoPacketsSinceGenuineDts = 0
    private var audioPacketsSinceGenuineDts = 0
    private var loggedFirstSynthesizedTimestamp = false

    /// First dts ever seen per stream; replay detection: backward rebase landing near this + recent reconnect = server replay.
    private var firstSeenVideoSourceDts: Int64 = Int64.min
    private var firstSeenAudioSourceDts: Int64 = Int64.min
    /// The keyframes played lately, so a clock restart can be told from a source that repeats itself.
    private var clockRestartCheck = LiveClockRestartCheck()

    private static let sourceReplayReconnectWindowSeconds: TimeInterval = 30
    private static let sourceReplayStartWindowSeconds: Double = 10

    /// 2^33, the MPEG-TS 33-bit PTS/DTS clock. FFmpeg's wrap correction adds exactly this when the
    /// raw timestamp jumps backward across the wrap, so a source that renumbers its clock from zero
    /// reaches us as a dts of `2^33 + (small raw value)` rather than as a backward jump (#405).
    static let mpegTSWrapTicks: Int64 = LiveTimelineFold.mpegTSWrapTicks

    /// Fallback duration (source video TB) for the last fragment packet when matroska omits BlockDuration.
    /// mp4 muxer uses pkt->duration only for the last trun sample; duration=0 writes trun.last.sample_duration=0.
    private let videoFallbackDurationPts: Int64

    /// Same for stream-copy audio (AC3/EAC3: frame_size/sample_rate; AAC: 1024/sample_rate).
    private let audioFallbackDurationPts: Int64

    /// One-packet look-behind; next packet's dts fills pending.duration when per-block duration is missing.
    private var pendingVideoPkt: UnsafeMutablePointer<AVPacket>?
    /// What `pendingVideoPkt` carried as read, before the pump's Profile 7 conversion and RPU gap fill. Set
    /// with every packet that becomes pending; nil while no metadata observer is installed.
    private var pendingVideoMetadata: VideoPacketMetadata?
    private var pendingAudioPkt: UnsafeMutablePointer<AVPacket>?
    /// AE#1319: VOD audio that is ahead of the picture in file order, waiting for the keyframe of its
    /// segment (`heldAudioWaits`). In read order, owned until muxed or freed at the pump's exit.
    private var heldAudio: [UnsafeMutablePointer<AVPacket>] = []
    /// The furthest video read, on the axis of `vodCutter.boundaries`, Int64.min before the first.
    private var videoPlanHead: Int64 = Int64.min
    /// The furthest audio in `heldAudio`, same axis.
    private var heldAudioHead: Int64 = Int64.min

    /// Live segment index captured when pending packet was examined; the live cutter advances at keyframes.
    private var pendingVideoSegIndex: Int = 0
    /// AE#412: item-axis timestamp of the FIRST random-access point routed into each segment this
    /// epoch has open, consumed at adopt. Keyed by the muxer's index, not the cutter's: audio can
    /// have advanced the muxer past a boundary the keyframe-gated cutter folded, and a fetch asks
    /// for the segment the bytes ended up in. Pump thread only, like every other routing field.
    private var firstSyncItemPtsBySegment: [Int: Int64] = [:]
    private var pendingAudioSegIndex: Int = 0

    /// A sequential origin's playlist advertises a segment from the VIDEO cut ledger (its EXTINF is
    /// the distance between two keyframe-gated opens, and a plan index no keyframe opened is a hole
    /// with no URI). Audio routed by time against the plan would open that hole on its own wherever
    /// the source's GOP is longer than the stride, and the video after it would land in a file the
    /// playlist never lists: a remote MKV with an 11 s first GOP lost 4 to 11 s that way and stalled
    /// AVPlayer at the end of seg0. So there, as on live, audio follows the video cutter.
    private var audioFollowsVideoCut: Bool { !isLive && onSequentialSegmentFinalized != nil }

    /// VOD keyframe-gated cutter: opens each segment at the IRAP that reaches its plan boundary (#92).
    private var vodCutter: VODSegmentCutter

    private var loggedFirstVideoPktInfo = false
    /// #133 follow-up diag: one-shot confirmation that the demuxer surfaces avcC changes as AV_PKT_DATA_NEW_EXTRADATA.
    private var loggedFirstVideoNewExtradata = false
    private var loggedP7ConversionFailure = false
    private var loggedEnhancementLayerType = false
    /// Latched false at SSAI program switch (ad creatives are H.264; mirrors muxer's isReinit ? false : videoConfig.convertP7ToProfile81).
    private var convertP7Active: Bool = false
    /// Carries the last RPU onto Dolby Vision frames that have none, which Apple's decoder drops along
    /// with everything referencing them. Set for an HEVC source with a Dolby Vision record the output
    /// keeps; nil otherwise, and from an SSAI program switch on.
    private var rpuGapFiller: DoviRpuGapFiller?
    private var loggedRPUGapFill = false
    /// `LoadOptions.foldsDolbyVisionFEL`; only `felLookaheadForRead()` reads it.
    private let foldsDolbyVisionFEL: Bool
    #if DolbyVisionFelCurves
    /// Holds back one GOP at a time to fold a FEL source's enhancement layer into the RPU's curves
    /// (`FelCurveLookahead`). Created on the first read of a VOD P7 conversion without a side demuxer.
    private var felLookahead: FelCurveLookahead?
    private var felLookaheadDecided = false
    #endif
    /// Present while this producer converts HDR10+ to Dolby Vision; dropped at an SSAI program switch (an
    /// ad creative is not the source) and re-armed when the program's own video comes back.
    private var hdr10PlusDolbyVisionInjector: HDR10PlusDolbyVisionInjector?
    private var loggedHDR10PlusDolbyVision = false
    /// The program's own video stream, so a return from an SSAI creative can be told from a switch to one.
    private let programVideoStreamIndex: Int32
    private var loggedFirstDtsBump = false
    /// AE#1070: joins the two fields of a PAFF frame into one packet. Created on the first read of an
    /// H.264 stream whose SPS allows field pictures.
    var fieldJoiner: H264FieldPairJoiner?
    private var fieldJoinerDecided = false
    /// The transcode route's stage, created on the first read when `videoConfig.transcoder` is set.
    private var transcodeStage: VideoTranscodeStage?
    private var loggedFirstDtsDrop = false
    private var loggedFirstAudioDtsBump = false

    /// Gate uses AV_PKT_FLAG_KEY (not libavformat's keyframe index) because MKV SimpleBlock keyframe bit can be off.
    /// Audio gate waits for video: without this, a non-IDR-keyframe miss puts video 10+ s past audio ("asynchron").
    private let restartTargetVideoPts: Int64

    /// AE#408: whether the plan promised that `restartTargetVideoPts` is a random-access point.
    /// True only for the keyframe-aligned plan, whose boundaries ARE container index entries. The
    /// uniform grid never claimed it and is never re-anchored. A playlist plan has its own rule below.
    private let boundaryClaimsRandomAccess: Bool
    /// The plan follows a playlist's segment durations. Plex and Emby list even lengths whatever the
    /// keyframes do, so a boundary can lie up to a whole GOP before the next keyframe.
    private let boundaryFollowsPlaylist: Bool

    /// AE#561: the axis `segmentBoundaries` are stamped on, so the cutter gate compares like with
    /// like. Decode for a mov/mp4 index, presentation for Matroska Cues; see `PlanBoundaryAxis`.
    private let planBoundaryAxis: PlanBoundaryAxis
    /// `VODSegmentCutter.reachTicks` of the restart boundary, which the gate honours too: the
    /// keyframe that boundary names can arrive that far before it, and a gate that skipped it opened
    /// a GOP late (or re-aimed). Only for the boundary itself, never for a re-aim.
    private var restartGateReachTicks: Int64 {
        effectiveGateTargetPts == restartTargetVideoPts ? vodCutter.reach(at: 0) : 0
    }

    /// AE#408: the gate target actually in force. Starts at `restartTargetVideoPts` and moves BACK when
    /// the boundary turns out not to be openable, so the segment covers its own advertised start
    /// instead of carrying content from the far side of a keyframe drought.
    private var effectiveGateTargetPts: Int64
    private var gateBackoffAttempts = 0

    /// AE#408: the lowest timestamp already proven to carry no sync sample up to the boundary. Starts
    /// at the boundary itself and descends with each re-aim, so a deeper attempt escalates as soon as
    /// it reaches known-empty ground instead of re-reading it to the boundary every time.
    private var gateProvenEmptyFromPts: Int64
    private var restartTargetAudioDts: Int64
    private var audioWaitForVideo: Bool
    private var firstActualVideoDts: Int64 = Int64.min
    private var firstActualAudioDts: Int64 = Int64.min

    /// #240: link arbitration. The pump claims the link while it is pulling from the source and
    /// releases it while parked, so the subtitle side readers (a second full copy of the stream on
    /// Matroska) can tell "the video path needs the bytes" from "the buffer is full". Set once
    /// before `start()`; nil for hosts that drive the engine without one (`aetherctl`, tests).
    var sideReaderLinkGate: SideReaderLinkGate?

    /// AE#514: the session's ledger of played-stream packet bytes, which the bitrate fields read at the
    /// playhead. Set once before `start()`, like the gate above; nil for hosts that drive the engine
    /// without a session (`aetherctl` probes, tests).
    var playedMediaLedger: PlayedMediaLedger?

    /// AE#996: the source is a segmented live stream (HLS ingest) whose clock may legitimately
    /// restart at an announced discontinuity. Set by the session before `start()`.
    var sourceAnnouncesDiscontinuities = false
    /// When this session may give itself back over lost sound. Set by the engine before the start.
    var audioLossSpacing = LiveAudioLossSpacing()

    /// AE#996 audio follow, pump thread only. Video source ticks since the bound audio stream last
    /// delivered a packet, whether a video seam (rebase or program switch) has passed since then,
    /// the compatible audio stream currently delivering in its place, and the streams bound before.
    private var audioFollowVideoTicksSinceBound: Int64 = 0
    private var audioFollowSeamSinceBound = false
    private var audioFollowCandidate: (index: Int32, packets: Int)?
    private var audioFollowPreviouslyBound: Set<Int32> = []
    private var audioFollowRefusalLogged: Set<Int32> = []
    /// Packets of each other audio stream that arrived while the bound one was still playing, and since
    /// the bound one's last packet.
    private var audioPacketsBesideBound: [Int32: Int] = [:]
    private var audioFollowPacketsSinceBound: [Int32: Int] = [:]
    /// Whether the bound audio stream has delivered at all, and the packets other audio streams
    /// delivered since its last one.
    private var audioBoundDelivered = false
    /// The picture has crossed a clock step and the bound audio stream has not been read next to it since:
    /// the stream is behind the step, or absent from what follows it.
    private var audioBoundBehindClockStep = false
    /// How far that step went. A packet of the old program reads this far from the picture.
    private var audioClockStepSeconds = Double.infinity
    /// The track moved off a stream that had not followed the step, so its shift is still the one from before it.
    private var audioOwesClockStep = false
    private var audioPacketsSinceBoundLast = 0
    /// What the follow decision needs to know of a stream, read once. The language is empty when untagged.
    private var audioFollowTraits: [Int32: (language: String, isDescription: Bool)] = [:]
    /// The audio streams the source had when this producer started. They stay readable beside the bound one.
    private var audioStreamsAtStart: Set<Int32> = []
    private var streamsKeptAtOpen: Set<Int32> = []
    /// Packets of the chosen stream next to the picture while another one stands in for it, and the video ticks
    /// since its last one.
    private var audioChosenPackets = 0
    private var audioChosenVideoTicks: Int64 = 0
    /// What a producer that replaces this one has to know of the chosen audio stream. Shared by the session.
    var chosenAudio = LiveChosenAudioState()
    /// The audio track moved to `stream` without a pick, or back to `chosen`. Pump thread.
    var onLiveAudioStreamChanged: (@Sendable (_ stream: Int32, _ chosen: Int32) -> Void)?
    /// The stream index this producer was configured with. A reopen compares this, not the
    /// followed index, since the followed one numbers a stream of the demuxer that was closed.
    private var configuredAudioSourceStreamIndex: Int32?

    /// Forward-only producer restart counter; surfaced in live telemetry. Written on pump thread, read under packetCounterLock.
    var restartCount: Int {
        packetCounterLock.lock()
        defer { packetCounterLock.unlock() }
        return _restartCount
    }
    private var _restartCount: Int = 0
    func bumpRestartCount() {
        packetCounterLock.lock()
        _restartCount &+= 1
        packetCounterLock.unlock()
    }

    /// Audio-gate vs. video-gate gap in source-clock ms; read under packetCounterLock by telemetry sampler.
    var lastAVGapMs: Double {
        packetCounterLock.lock()
        defer { packetCounterLock.unlock() }
        return _lastAVGapMs
    }
    private var _lastAVGapMs: Double = 0
    private func setLastAVGapMs(_ value: Double) {
        packetCounterLock.lock()
        _lastAVGapMs = value
        packetCounterLock.unlock()
    }

    /// A producer whose audio begins well after its picture, both on the item axis in seconds.
    struct LateAudioStart: Equatable, Sendable {
        /// The shortest gap that counts. A restart's audio begins within a frame or two of its video.
        static let minimumGapSeconds = 0.75
        let videoSeconds: Double
        let audioSeconds: Double

        init?(videoSeconds: Double, audioSeconds: Double) {
            guard videoSeconds.isFinite, audioSeconds.isFinite,
                  audioSeconds - videoSeconds > Self.minimumGapSeconds else { return nil }
            self.videoSeconds = videoSeconds
            self.audioSeconds = audioSeconds
        }

        /// Whether `target` lies in the stretch where this producer has a picture and no audio yet.
        func covers(_ target: Double, tolerance: Double = minimumGapSeconds) -> Bool {
            videoSeconds <= target + tolerance && target < audioSeconds - tolerance
        }
    }

    /// Fires on the pump when the audio gate opens on a track that starts late. AVPlayer lands a seek
    /// before `audioSeconds` there, not at the target. Set once before `start()`.
    var onLateAudioStart: (@Sendable (LateAudioStart) -> Void)?

    /// PTS of first kept video packet (AV_PKT_FLAG_KEY); used to drop HEVC RASL leading B-frames (open-GOP CRA).
    private var firstActualVideoPts: Int64 = Int64.min
    private var loggedFirstLeadingDrop: Bool = false
    /// Head-of-stream audio frames preceding the video anchor, dropped because the output
    /// timeline starts at 0 and the muxer no longer absorbs negative timestamps.
    private var droppedLeadingAudioCount: Int = 0

    /// Pre-gate drop counters; surface the "lädt unendlich" failure mode when the gate never opens.
    private var pregateVideoDropCount: Int = 0
    /// AE#627: dropped packets that did carry the key flag. The wait line describes only the packet it
    /// is printed on, so without this a join gate refusing every keyframe read as a feed with none.
    private var pregateKeyDropCount: Int = 0
    private var pregateWaitStart: Date?
    private static let liveKeyframeGateTimeoutSeconds: TimeInterval = 15

    private var audioGateWaitStart: Date?
    /// 5 s is generous; a backward source-clock reset between video gate-open and first audio packet strands the target.
    private static let liveAudioGateTimeoutSeconds: TimeInterval = 5
    private var pregateAudioDropCount: Int = 0

    /// #74: head-of-stream audio that arrives before the first video packet, buffered (in read order)
    /// while the video gate is still waiting, then replayed in DTS order once it opens. Each entry owns
    /// its AVPacket. Without this the gate dropped the entire leading second of a wide-interleave source
    /// (audio muxed ahead of video), leaving a constant ~1 s A/V desync. Bounded by a byte cap; above it
    /// the original drop resumes.
    private var pregateAudioBuffer: [(UnsafeMutablePointer<AVPacket>, PacketOrigin)] = []
    private var pregateAudioBufferBytes: Int = 0
    private var pregateAudioReplaySorted = false
    /// Audit SEG-6: replay cursor into `pregateAudioBuffer`. Entries before it were handed to the pump
    /// (which owns and frees them); draining with removeFirst() was quadratic at TrueHD packet rates.
    private var pregateAudioReplayIndex = 0

    private var hasPregateAudioToReplay: Bool { pregateAudioReplayIndex < pregateAudioBuffer.count }

    private func freeUnreplayedPregateAudio() {
        for entry in pregateAudioBuffer[pregateAudioReplayIndex...] {
            var pkt: UnsafeMutablePointer<AVPacket>? = entry.0
            trackedPacketFree(&pkt)
        }
        pregateAudioBuffer.removeAll()
        pregateAudioReplayIndex = 0
        pregateAudioBufferBytes = 0
    }
    private var pregateAudioOverflowLogged = false
    private static let maxPregateAudioBufferBytes = 8 * 1024 * 1024

    /// Wall-clock of last finalized live segment; drives no-cut stall watchdog.
    private var lastLiveSegmentFinalizeAt: Date?
    /// AE#406: the no-cut window, and the timer that judges it. Live pumps only. Pump-thread-owned
    /// properties; the watchdog object itself is the only thing the timer touches.
    var noCutWatchdog: NoCutStallWatchdog?
    private var noCutWatchdogTimer: DispatchSourceTimer?

    /// AE#443: is the live pump inside the runaway headroom park right now?
    ///
    /// The park looks exactly like a dead source from every consumer-side vantage point, and two
    /// separate diagnostics said so for three rounds of #443 ("the producer is starved, not the
    /// consumer", "source stopped delivering"). A held pump is not a starved one, and the difference
    /// is only knowable here. Its own lock: written on the pump thread, read from the stall ladder.
    private let parkStateLock = NSLock()
    private var _liveHeadroomParked = false
    var isLiveHeadroomParked: Bool {
        parkStateLock.lock()
        defer { parkStateLock.unlock() }
        return _liveHeadroomParked
    }
    private func setLiveHeadroomParked(_ parked: Bool) {
        parkStateLock.lock()
        _liveHeadroomParked = parked
        parkStateLock.unlock()
    }
    private let noCutWatchdogQueue = DispatchQueue(label: "aether.nocut.watchdog", qos: .userInitiated)
    /// Tick of the lifted watchdog: fine against both windows (10 s wedge, 35 s starvation) and
    /// cheap, one lock and a subtraction unless it has something to say. A private queue rather
    /// than the global pool, for the same reason `SlowServeSignal` uses one: a starving source is
    /// exactly when the pool is busiest, and a late watchdog is the defect being fixed.
    private static let noCutWatchdogTickSeconds: TimeInterval = 1
    /// Cutter-wedge timeout: pump reads at full rate but finalizes no segment (hostile SSAI ad pod).
    private static let liveSegmentStallTimeoutSeconds: TimeInterval = 10
    /// Source-starvation timeout: feed trickles (slow/flaky CDN). Ingest retries ~31 s then terminates;
    /// escalating at the tight wedge timeout turns one slow segment into a full host retune (device repro: hung on -1001).
    static let liveSourceStarvationTimeoutSeconds: TimeInterval = 35
    /// Read rate (pkt/s) threshold classifying a no-cut stall as cutter-wedge vs. source-starvation.
    /// Healthy 1080p25: ~60 pkt/s. Rate-based to avoid misreading a trickle that accumulated a high count (Alex Berlin: 137 pkts/13 s = 10.5 pkt/s).
    static let liveWedgeProgressRateThreshold: Double = 40
    /// #177: minimum video PTS advance (seconds) within a no-cut window for the stall to be
    /// reclassified as slow-but-healthy delivery (hold + re-arm) instead of a cutter wedge (retune).
    private static let liveSlowDeliveryPtsAdvanceSeconds: Double = 2
    /// #177: consecutive holds before a slow-delivery stall escalates to the host retune anyway.
    static let liveSlowDeliveryMaxHolds = 6

    /// #177 outcome of one no-cut watchdog evaluation.
    enum NoCutStallAction: Equatable {
        case keepReading
        case holdForSlowDelivery
        case exitForRetune
    }

    /// #177 pure decision: a wedge-classified no-cut stall whose video PTS is still advancing is a
    /// source delivering just below real-time (a 6 s segment simply has not fully arrived inside the
    /// 10 s timeout), not a stuck cutter. Retuning it re-joins behind the live edge, drains the buffer,
    /// and loops. Hold and re-arm instead, bounded by `liveSlowDeliveryMaxHolds`. A genuine SSAI wedge
    /// reads at full rate with frozen video PTS and still exits immediately; the source-starvation
    /// classification is untouched (its 35 s window with barely-advancing PTS is a dead source).
    ///
    /// AE#446 round 3: `servingOutageRunway` is the one case where a dead source must not be given up
    /// on. The session has already diagnosed the outage, closed its window with ENDLIST, and is
    /// feeding the consumer segments it holds; the exit tears down the read that is the only thing
    /// able to notice the source coming back, and takes a playing session with it. Measured on the
    /// harness with a 76 s outage: the read was aborted 35 s in while 46 s of runway were still
    /// playing, so the source delivering again at +76 s was never seen and the session held its last
    /// frame for the rest of the run. Bounded by the same hold budget, so a consumer that stops
    /// fetching with runway still listed cannot keep a dead source open for the whole session.
    /// AE#446 round 8: `hasEverProduced` is false while the producer has not cut anything at all,
    /// which is the window a JOIN is judged on rather than an outage. It decides one thing: a join
    /// is never classified as a wedge. The wedge reading is "the cutter is being fed and cannot
    /// cut", and before the first cut there is no evidence for it, because a cutter that has not
    /// reached its first keyframe reads exactly like one that cannot cut what it is given. Its
    /// deadline is 10 s, measured on a mid-session SSAI pod, and applying it to a join would retune
    /// a healthy channel with a long GOP. So a join waits out the 35 s starvation deadline, at any
    /// read rate, and neither hold applies to it: the #177 hold defers to video PTS that is still
    /// advancing, and the round-3 hold to a closed window still feeding its consumer, and a join
    /// that has cut nothing is delivering to nobody either way.
    static func noCutStallAction(
        stalledFor: TimeInterval,
        readRate: Double,
        videoPtsAdvanceSeconds: Double,
        consecutiveHolds: Int,
        servingOutageRunway: Bool = false,
        hasEverProduced: Bool = true,
        starvationTimeoutSeconds: TimeInterval = liveSourceStarvationTimeoutSeconds
    ) -> NoCutStallAction {
        let isWedge = hasEverProduced && readRate >= liveWedgeProgressRateThreshold
        guard hasEverProduced else {
            return stalledFor > starvationTimeoutSeconds ? .exitForRetune : .keepReading
        }
        let timeout = isWedge ? liveSegmentStallTimeoutSeconds : starvationTimeoutSeconds
        guard stalledFor > timeout else { return .keepReading }
        if isWedge,
           videoPtsAdvanceSeconds >= liveSlowDeliveryPtsAdvanceSeconds,
           consecutiveHolds < liveSlowDeliveryMaxHolds {
            return .holdForSlowDelivery
        }
        // A wedge is a cutter that cannot cut what it is being given, which waiting does not fix; the
        // runway deferral is for a source that is not giving it anything.
        if !isWedge, servingOutageRunway, consecutiveHolds < liveSlowDeliveryMaxHolds {
            return .holdForSlowDelivery
        }
        return .exitForRetune
    }

    // MARK: - AE#432: a source that stops carrying timestamps

    /// Widest inter-packet delta still read as a frame interval. Anything past a second is a
    /// program boundary or a renumbered clock, not a cadence.
    static let maxSynthesizedStrideSeconds: Double = 1.0

    /// How far a repaired timestamp advances when the source carried neither dts nor pts.
    ///
    /// It used to advance one tick, which satisfies the muxer's monotonic invariant and nothing
    /// else: on the 90 kHz MPEG-TS axis that is 11 microseconds for a whole 20 ms frame. The live
    /// cutter's clock IS this timestamp (`liveShouldCut` below reads the pts a keyframe carries),
    /// so a run of timestamp-less packets froze the clock and the cutter could not cut again for as
    /// long as the run lasted: 1792 packets and 30 keyframes went into one 85 MB segment advertised
    /// as 0.5 s (AE#432).
    ///
    /// Cascade, most specific first: the demuxer's own claim for this packet, then the last genuine
    /// delta this stream showed, then the frame duration the producer already carries for the last
    /// trun sample, then the historical single tick for a stream that has never carried a usable
    /// timestamp at all. Each arm is capped at `maxStrideTicks` (audit SEG-101: a crafted
    /// BlockDuration near the source bound walked nine packets to Int64.max), the same second
    /// `updatedStrideTicks` already applies to a learned stride.
    static func repairStrideTicks(packetDuration: Int64, observedStride: Int64,
                                  fallbackDuration: Int64, maxStrideTicks: Int64 = .max) -> Int64 {
        let cap = Swift.max(maxStrideTicks, 1)
        if packetDuration > 0 { return Swift.min(packetDuration, cap) }
        if observedStride > 0 { return Swift.min(observedStride, cap) }
        if fallbackDuration > 0 { return Swift.min(fallbackDuration, cap) }
        return 1
    }

    /// Audit SEG-101: the dts a packet with neither timestamp gets, or nil when the walk would leave
    /// the plausible source range. The packet is then dropped, and the next genuine timestamp
    /// re-anchors the stream.
    static func synthesizedDts(anchor: Int64, stride: Int64) -> Int64? {
        let (dts, overflow) = anchor.addingReportingOverflow(stride)
        guard !overflow, SourceTimestampBounds.plausible(dts) == dts else { return nil }
        return dts
    }

    /// Adopts `(dts - previousDts) / packetsSincePrevious` as the stream's stride when the delta is
    /// forward and inside `maxStrideTicks`. A backward, standing or multi-second delta is a boundary
    /// or a replay, so the stride learned before it survives. AE#996: a PES carrying several AAC
    /// frames stamps only the first, so the genuine delta spans every packet in between; read as
    /// one packet's stride it walked the synthesized run 15 PES intervals ahead of the next stamp.
    static func updatedStrideTicks(current: Int64, previousDts: Int64, dts: Int64,
                                   maxStrideTicks: Int64, packetsSincePrevious: Int = 1) -> Int64 {
        guard previousDts != Int64.min, dts != Int64.min, maxStrideTicks > 0 else { return current }
        let delta = dts &- previousDts
        guard delta > 0, delta <= maxStrideTicks else { return current }
        return Swift.max(delta / Int64(Swift.max(packetsSincePrevious, 1)), 1)
    }

    /// The time a live packet cuts on: its PTS, else its DTS (the VOD cutter's rule), else nil.
    static func liveCutTimestamp(pts: Int64, dts: Int64) -> Int64? {
        if pts != Int64.min { return pts }
        return dts != Int64.min ? dts : nil
    }

    /// The live cut rule, pure: a keyframe opens a new segment once its presentation time has moved
    /// `targetSeconds` past the open segment's start, or immediately when a program boundary forced
    /// a cut. Extracted so AE#432's wedge is testable against the rule the pump actually runs.
    static func liveShouldCut(ptsSeconds: Double, segmentStartSeconds: Double,
                              targetSeconds: Double, isKeyframe: Bool, forceCut: Bool) -> Bool {
        guard isKeyframe else { return false }
        return forceCut || ptsSeconds - segmentStartSeconds >= targetSeconds
    }

    // MARK: -

    private var lastPregateVideoLog: Int = 0
    private var lastPregateAudioLog: Int = 0
    private static let pregateLogInterval = 200
    /// AE#222 prime-scan bounds. 128 MiB is ~17 s of 60 Mbit/s UHD video, well past any real interleave gap
    /// (the reported source's audio starts ~4 s in), and the timeout covers a slow source rather than a
    /// far-away audio track.
    static let moovPrimeScanByteCap = 128 * 1024 * 1024
    static let moovPrimeScanTimeoutSeconds: TimeInterval = 30
    /// AE#366 seek-based hunt, used only after the forward scan came back empty. Per-probe budget is
    /// smaller than the forward scan's because a probe that lands inside the track's range finds a
    /// packet within one cluster; it is the POSITION that decides, not the depth.
    static let moovPrimeHuntProbeByteCap = 32 * 1024 * 1024
    static let moovPrimeHuntTimeoutSeconds: TimeInterval = 20
    static let moovPrimeHuntFractions: [Double] = [0.5, 0.9, 0.25, 0.75]

    /// Desired tfdt for each stream: 0 for baseIndex==0; plan[baseIndex].startSeconds for restarts.
    private let desiredFirstVideoTfdtPts: Int64
    private var desiredFirstAudioTfdtPts: Int64

    /// Dynamic PTS shift = firstActualDts - desiredFirstTfdt; Int64.min = not yet computed.
    private var videoShiftPts: Int64 = Int64.min
    private var audioShiftPts: Int64 = Int64.min
    /// How far the bridge's output runs ahead of the times it is fed, in the audio time base. `audioShiftPts` keeps
    /// what it is fed continuous, and the jumps of `AudioBridge.noteTimelineJump` come on top.
    private var bridgeLeadTicks: Int64 = 0
    /// How long the last audio packet plays, in the audio time base. 0 until one said so.
    private var lastAudioDurationTicks: Int64 = 0
    /// The track moved to another stream of the same clock: what that one repeats of the sound a bridge was already
    /// fed is left out. A bridge plays everything it gets, so a repeated piece would push all later sound back.
    private var skipsBridgedOverlap = false
    /// AE#1109: set once this producer adopted a segment; the first one opened its epoch.
    private var adoptedFirstSegment = false

    /// Max segments ahead of AVPlayer's highest fetched segment. Historically a constant (cut from 20 to
    /// 10; 4K HEVC ~10 MB/seg = 200 MB old buffer); now per session from `LoadOptions.forwardBufferSegments`
    /// via `HLSVideoEngine.forwardWindowSegments`. MUST equal the SegmentCache's forwardWindow so the muxer
    /// never writes past the cache's forward edge (a drift is exactly what stalls AVPlayer).
    private let bufferAheadSegments: Int

    /// #207: byte bound for an opt-in whole-source window. The segment ceiling is only a sanity bound,
    /// so the race-ahead parks once it has filled the session retention budget (`PrefetchDiskBudget`).
    /// 0 disables the park (live, and any host that never opted in stays far below its budget anyway).
    private let prefetchDiskBudgetBytes: Int

    /// AE#464: the host's audio offset this producer's muxers write. Fixed for the producer's life;
    /// a new value arrives as a new producer (see `MP4SegmentMuxer.audioDelaySeconds`).
    private let audioDelaySeconds: Double
    /// `LoadOptions.progressiveSegmentDelivery`: register each VOD segment with the cache as it is
    /// opened, and flush fragments every `progressiveFragmentSeconds` so the loopback server has
    /// something to send while the segment is still being cut.
    private let servesSegmentsProgressively: Bool
    /// The fragment cadence inside a progressively delivered segment. Measured with `aetherctl play`
    /// on a Mac over a 6 Mbit/s origin (1080p HEVC at 2.7 Mbit/s, 3-9 s GOPs): playing after 1.9 s at
    /// 1 s fragments and 1.7 s at 0.5 s, against 2.3 s without progressive delivery. Each fragment
    /// costs a moof of a few hundred bytes.
    static let progressiveFragmentSeconds: Double = 0.5

    /// #65 stall diag: only log a park once it exceeds ~2 segment durations of zero playback progress, so normal
    /// backpressure (releases within one segment) stays silent and a real wedge surfaces its frozen tuple.
    private static let backpressureWedgeLogThresholdSeconds = 12

    /// #65 watchdog: break a VOD backpressure park once the consumer fetch target has been frozen this long.
    /// Set above the log threshold so the diag tuple surfaces first. The host then re-anchors the producer on
    /// AVPlayer's real position; a slow-but-advancing consumer never trips the detector, and seconds in which
    /// the rendered clock advanced do not count toward it (AE#649; see BackpressureWedgeDetector).
    private static let backpressureWedgeBreakThresholdSeconds = 24

    /// #207: a disk park is normal steady state for an opt-in prefetch, so it stays quiet until it has
    /// held long enough to be worth a line, then repeats every 30 s.
    private static let prefetchDiskParkLogThresholdSeconds = 10

    /// #93 retest fast path: break the park once the consumer fetch target AND the rendered clock have
    /// both been frozen this long while the consumer wants to play (rrgomes: the clock is provably flat
    /// within ~3 s of the park; the 24 s counter alone put recovery latency at 30-70 s). Only effective
    /// when `playbackPositionProvider` is wired; the dual-freeze guard is what keeps the short window
    /// safe (see BackpressureWedgeDetector.fastBreakThresholdSeconds).
    private static let backpressureWedgeFastBreakThresholdSeconds = 5

    /// Live disk runaway FLOOR for awaitLiveWindowHeadroom, for a session that cannot state its own
    /// window (`liveResidentCapProvider` unset). The live cap is `max(this, provider())`, and the
    /// provider's value is the sliding window plus slack, so the park always sits ABOVE the window.
    ///
    /// AE#443: this used to be the cap itself, and the claim above it was that a session could only
    /// approach it with a dead consumer. That was false for any window deeper than 180 segments: the
    /// playlist does not start sliding until `windowSegmentCount` segments exist, so the cache fills to
    /// the cap first and the pump parks there for the rest of the session. Measured on the loopback
    /// fixture at an 1800 s window and a 1 s cadence, an edge session with no seek at all: park at
    /// resident=180 after 179 s, never released, the edge frozen from that second on. The reporter of
    /// #443 measured the same shape against Jellyfin at a 3.9 s cadence, and 180 x 3.9 s is where his
    /// session froze, three campaigns running.
    private static let liveResidentSegmentCap = 180

    /// AE#286: how much produced-but-unfetched content has to sit ahead of the consumer before the
    /// pump's work stops being latency-critical. `HLSLocalServer` answers segment requests from a
    /// `.userInitiated` work queue, and a cache miss parks that thread in `cache.fetch` until this pump
    /// produces the segment, so a permanently demoted pump is a priority inversion dispatch cannot see.
    /// Held well below the `forwardWindow` the pump parks at, so the two states cannot flap.
    private static let pumpRelaxedLeadSeconds = 16.0

    /// `pumpRelaxedLeadSeconds` in this session's segments, floor 2.
    private var pumpRelaxedLeadSegments: Int {
        Self.relaxedLeadSegments(targetSegmentDurationSeconds: targetSegmentDurationSeconds)
    }

    static func relaxedLeadSegments(targetSegmentDurationSeconds: Double) -> Int {
        max(2, Int((pumpRelaxedLeadSeconds / max(1.0, targetSegmentDurationSeconds)).rounded(.up)))
    }

    /// Whether the pump may run at the relaxed (efficiency) QoS. Pure so the guards are testable
    /// without a session: `targetIndex < 0` is a consumer that has not fetched at all,
    /// `hasStartedRendering == false` is one still filling its startup buffer, and a short lead is a
    /// consumer sitting on the production head, which is a rebuffer in progress.
    ///
    /// `epochHighestStored` is what THIS pump has written since it started, not `cache.highestStoredIndex`.
    /// The cache's high-water is monotonic across producer epochs, so a pump restarted for a seek reads
    /// the previous epoch's head, computes a comfortable lead over content it has not produced, and
    /// demotes itself in the one window where the consumer is provably blocked on it. Measured: a
    /// restart at idx=127 with the old epoch at 135 demoted 5 ms into the seek landing.
    static func pumpMayRelax(hasStartedRendering: Bool, targetIndex: Int,
                             epochHighestStored: Int, relaxedLeadSegments: Int) -> Bool {
        guard hasStartedRendering, targetIndex >= 0, epochHighestStored >= 0 else { return false }
        return epochHighestStored - targetIndex >= relaxedLeadSegments
    }

    /// Pump-thread-only: the QoS class the pump last requested for itself, the segment index the last
    /// decision was taken at, the highest segment index THIS pump has written to the cache, and
    /// whether the pump has left its read loop. No lock; only `runPumpLoop` and its callees touch these.
    private var pumpQoSCurrent: qos_class_t = QOS_CLASS_USER_INITIATED
    private var pumpQoSLastSeg = Int.min
    private var pumpEpochHighestStored = Int.min
    /// #941: `pumpEpochHighestStored` for readers off the pump thread. The host reads it at a restart
    /// to tell a run that is continued seamlessly from one that is abandoned short of the new anchor.
    private let epochHeadLock = NSLock()
    private var _epochHighestCaptured = Int.min
    var epochHighestCaptured: Int {
        epochHeadLock.lock()
        defer { epochHeadLock.unlock() }
        return _epochHighestCaptured
    }
    private var pumpUnwinding = false
    /// AE#850: a segment boundary is not often enough to decide on. At 0.1x a single segment took
    /// 19 s of wall time on `.utility`, longer than the whole relaxed lead, so the promotion landed
    /// at lead -1 with AVPlayer already waiting. The pump also decides once a second in between.
    private var pumpQoSNextCheckNanos: UInt64 = 0
    private var pumpRelaxationRate = PumpRelaxationRateProbe()
    /// AE#850: set once the relaxed class has measured below real time. It outlives pump restarts:
    /// a seek does not make the decode, the bridge or the device any cheaper.
    private var pumpRelaxationRefused = false

    let stateLock = NSLock()
    private var pumpStarted = false
    private var shouldStop = false
    /// #65: set when awaitBackpressureRelease breaks a frozen VOD park. runPumpLoop maps the resulting
    /// muxer-nil exit to .backpressureWedge so the host re-anchors rather than treating it as a failure.
    private var _backpressureWedgeBroken = false

    /// Video packet write counter; excludes bridge packets (different path). Read under packetCounterLock.
    private let packetCounterLock = NSLock()
    private var _packetsWrittenCount: Int = 0
    var packetsWrittenCount: Int {
        packetCounterLock.lock()
        defer { packetCounterLock.unlock() }
        return _packetsWrittenCount
    }
    /// The session's, set before the pump starts.
    var videoPictureTimes: VideoPictureTimes?
    private func bumpPacketsWritten() {
        packetCounterLock.lock()
        _packetsWrittenCount &+= 1
        packetCounterLock.unlock()
    }

    /// AE#169 round 3: pregate observability for the engine's starved-EOF re-anchor arm. A pump
    /// whose scan-forward gate never opened wrote nothing; the last keyframe it dropped BELOW the
    /// target is the true final random-access point the engine can re-anchor production on.
    private var _videoGateOpened = false
    private var _lastPregateDroppedKeyframePts: Int64 = Int64.min
    var videoGateOpened: Bool {
        packetCounterLock.lock()
        defer { packetCounterLock.unlock() }
        return _videoGateOpened
    }
    var lastPregateDroppedKeyframePts: Int64 {
        packetCounterLock.lock()
        defer { packetCounterLock.unlock() }
        return _lastPregateDroppedKeyframePts
    }
    /// AE#627: video packets the gate dropped before a keyframe starvation ended the pump. Non-zero
    /// means the source delivered video for the whole wait and none of it could open a segment.
    private var _starvedVideoDrops = 0
    var starvedVideoDrops: Int {
        packetCounterLock.lock()
        defer { packetCounterLock.unlock() }
        return _starvedVideoDrops
    }
    var hasRestartTarget: Bool { restartTargetVideoPts != Int64.min }
    private func markVideoGateOpened() {
        packetCounterLock.lock()
        _videoGateOpened = true
        packetCounterLock.unlock()
    }
    private func notePregateDroppedKeyframe(pts: Int64) {
        packetCounterLock.lock()
        if pts > _lastPregateDroppedKeyframePts { _lastPregateDroppedKeyframePts = pts }
        packetCounterLock.unlock()
    }

    /// AE#169 round 3 pure decision: whether a video packet opens the restart scan-forward gate.
    /// The gate target is a plan boundary (`segmentPlan[baseIndex].startPts`), and the packet is
    /// judged by presentation time. Comparing DTS dropped the exact IRAP the restart seeked for (a
    /// keyframe's DTS sits a reorder delay below its own PTS; same defect class as the #92 cutter
    /// fix): mid-file the next IRAP rescued the miss one GOP late, but at the file tail no later
    /// IRAP exists, so the unbounded VOD gate starved to EOF with zero packets written.
    ///
    /// AE#561 deliberately did NOT make this axis-matched the way the cutter gate is, and the
    /// reason is that the two answer different questions. The cutter decides which segment a packet
    /// belongs to, where being wrong by a composition offset costs a segment its IRAP, and it can
    /// afford exactness because it sees every packet. This gate decides where production STARTS
    /// after a seek, and being wrong in the strict direction costs the whole restart: the reported
    /// geometry (target 2878501, the anchor IRAP at dts 2878495 and pts 2878620) has the boundary
    /// falling BETWEEN that keyframe's two timestamps, so it matches neither axis and only the
    /// lenient comparison admits it. Since `pts >= dts` holds for any conforming stream, judging
    /// presentation time is the most permissive reading and cannot starve on a skew in either
    /// direction. What the axis buys here is knowing how much of the resulting overshoot is real,
    /// which is what `boundaryOpenToleranceTicks` spends it on.
    static func videoGateTargetSatisfied(pts: Int64, dts: Int64, targetPts: Int64,
                                         reachTicks: Int64 = 0) -> Bool {
        if targetPts == Int64.min { return true }
        let ts = pts != Int64.min ? pts : dts
        return ts != Int64.min && SourceTimestampBounds.sum(ts, max(0, reachTicks)) >= targetPts
    }

    // MARK: - AE#408: a boundary that is not a random-access point

    /// How far below the boundary each successive re-aim attempt targets, in seconds.
    ///
    /// The first step is deliberately short: the point at-or-before the boundary is what the segment
    /// needs, and aiming one segment back finds it whenever the source has any random access there at
    /// all. Wider steps exist for a real drought, and the list is the whole budget.
    ///
    /// AE#423: the steps are EVEN, not doubling. Each attempt opens on the first sync sample at or
    /// above where it aimed, so the distance between two steps is the worst case by which the gate can
    /// overshoot the last sample that would have covered the boundary, and a doubling step spends that
    /// error where it is largest. On the AE#408 fixture the 8 -> 16 jump aimed at 36.0, took 38.417,
    /// and never saw the 43.0 sitting between it and the boundary at 52.0: 4.6 s of landing accuracy
    /// given away for nothing. Even steps cost no more to walk, because `gateProvenEmptyFromPts` stops
    /// each scan at the previous aim rather than at the boundary, so an attempt reads its own window
    /// and not the whole drought. Same 32 s of reach as the doubling list.
    static let gateBackoffStepsSeconds: [Double] = [4, 8, 12, 16, 20, 24, 28, 32]

    /// Floor for the tolerance below; the reorder depth of the stream widens it (see
    /// `boundaryOpenToleranceTicks`).
    static let boundaryOpenToleranceSeconds: Double = 0.5

    /// AE#408: how far past the boundary a sync sample may present before it is worth going back for.
    ///
    /// The gate judges presentation time (AE#169 round 3), so where the plan's boundaries are DECODE
    /// timestamps even a perfectly formed index puts the keyframe's PTS a reorder delay above the
    /// boundary it was indexed at. Charging that skew a second seek would re-aim on every restart of
    /// a B-pyramid encode, so the tolerance covers the stream's own declared depth plus a frame, and
    /// never falls below the floor.
    ///
    /// AE#561: that reorder term pays for an AXIS MISMATCH, not for anything the stream does. A plan
    /// whose boundaries are PRESENTATION timestamps (Matroska Cues) has no such skew, a correctly
    /// indexed keyframe presents exactly at its boundary, and the term would only widen the window in
    /// which a genuinely late open escapes its re-aim. On that axis the tolerance is the floor, which
    /// sharpens the decision on the very container AE#408 was reported against. The floor still
    /// absorbs an index that is approximate rather than skewed, which Matroska Cues frequently are.
    static func boundaryOpenToleranceTicks(
        reorderFrames: Int32, frameDurationPts: Int64, floorTicks: Int64,
        planAxis: PlanBoundaryAxis = .decode
    ) -> Int64 {
        let frame = Swift.max(0, frameDurationPts)
        let reorder = planAxis == .decode ? Int64(Swift.max(0, reorderFrames)) &* frame : 0
        return Swift.max(floorTicks, reorder &+ frame)
    }

    /// A playlist plan backs every boundary off by up to half a second (AE#268), so its keyframe sits that
    /// much further past it on a playlist that lists the true starts.
    static func boundaryOpenToleranceSeconds(followsPlaylist: Bool) -> Double {
        boundaryOpenToleranceSeconds + (followsPlaylist ? 0.5 : 0)
    }

    /// Where the gate aims once its boundary cannot be opened on: `stepTicks` below it, or the keyframe
    /// the scan already passed. A playlist source is read from a segment early, so it has usually passed
    /// the one that covers the boundary, and every step not taken is a segment not fetched again.
    static func reanchorAim(boundaryPts: Int64, headPts: Int64, stepTicks: Int64,
                            passedKeyframePts: Int64) -> Int64 {
        max(headPts, passedKeyframePts != Int64.min ? passedKeyframePts : boundaryPts &- stepTicks)
    }

    /// How far past the target the scan reads before calling the boundary unopenable. A seek can land
    /// a reorder window early, and those frames present past the target while their own keyframe is
    /// still to come, so a single non-key packet is not evidence on its own.
    static let boundaryProbeGraceSeconds: Double = 1.0

    /// AE#408: proof that a boundary the plan called a random-access point is not one.
    ///
    /// Matroska Cues are seek points, not sync points, and libavformat enters every one of them into
    /// the index as `AVINDEX_KEYFRAME` regardless of the block's own keyframe flag
    /// (`matroska_add_index_entries`). A plan built from that index therefore advertises boundaries
    /// the producer cannot open on, and the reporting asset in AE#408 carried 11 s of them.
    ///
    /// A playlist plan sits up to half a second below the true start, so a non-key packet on its boundary
    /// is normal and a keyframe passed before it is the one to go back to. Only the grace decides there.
    ///
    /// `sawKeyframeBeforeTarget` is the veto: when the seek landed on a keyframe of its own BELOW the
    /// target, the packets presenting past it are that keyframe's reorder window and say nothing about
    /// the boundary.
    static func boundaryProvenNotRandomAccess(
        droppedPts: Int64, targetPts: Int64,
        sawKeyframeBeforeTarget: Bool, graceTicks: Int64, followsPlaylist: Bool = false
    ) -> Bool {
        guard targetPts != Int64.min, droppedPts != Int64.min else { return false }
        if followsPlaylist { return droppedPts >= targetPts &+ graceTicks }
        guard !sawKeyframeBeforeTarget else { return false }
        // The packet the plan named IS the answer when it lands exactly: no random access here.
        if droppedPts == targetPts { return true }
        return droppedPts >= targetPts &+ graceTicks
    }

    /// AE#408: whether the gate must re-aim below the boundary instead of opening on this keyframe.
    ///
    /// Opening past the boundary does not just start late, it makes the segment carry content from the
    /// far side of the gap while the playlist keeps claiming the boundary's own time. Every seek into
    /// that segment then lands that far off, which is the 3 to 14 s the reporter measured.
    static func shouldReanchorBeforeOpening(
        keyframePts: Int64, boundaryPts: Int64, toleranceTicks: Int64,
        attemptsUsed: Int, maxAttempts: Int
    ) -> Bool {
        guard boundaryPts != Int64.min, keyframePts != Int64.min else { return false }
        guard attemptsUsed < maxAttempts else { return false }
        return keyframePts > boundaryPts &+ toleranceTicks
    }

    /// AE#408: which item-axis timestamp the epoch's first frame is published at.
    ///
    /// A gate that opened LATE is pinned to the advertised start, because the alternative is a hole
    /// at that time and AVPlayer waits on holes forever; the resulting shift is what moves the whole
    /// item axis. A gate that opened EARLY (a re-aim went back for a sync sample covering the
    /// boundary) keeps its own position instead: that publishes an overlap with the previous segment,
    /// which AVPlayer absorbs, and it leaves the item axis where the plan puts it, so the seek that
    /// caused the restart lands where it was aimed.
    ///
    /// Both operands must be on the ITEM axis. `actualFirstDts` is a source timestamp, and the two
    /// differ by the plan anchor on every source whose content does not start at PTS 0 (a Blu-ray
    /// beginning at 11.6 s, the restart-witness fixture at 0.083 s). Comparing them raw published
    /// every restarted epoch a whole anchor early, which is what the fixture-backed restart-continuity
    /// tests caught.
    ///
    /// AE#509: and never below zero. `tfdt` carries `unsigned int(64)` (ISO/IEC 14496-12), so a
    /// negative item axis is not expressible at all: movenc writes the value as-is and AVPlayer reads
    /// `baseMediaDecodeTime = 2^64 - |dts|`, about six million years, against a playlist that starts
    /// at 0. The item then fetches the whole window and places none of it, with no error and no
    /// stall of its own. libavformat produces those negative timestamps by design, not by accident:
    /// an MPEG-TS whose first DTS sits within 60 s of the 33-bit PTS wrap is classified
    /// `AV_PTS_WRAP_SUB_OFFSET` and every timestamp comes out 2^33 ticks low (demux.c, "correct first
    /// time stamps to negative values"). That is an ordinary live join, not an early-opening gate,
    /// and the clamp is what keeps the two apart.
    static func pinnedFirstTfdtPts(
        actualFirstDts: Int64, desiredTfdtPts: Int64, planAnchorPts: Int64
    ) -> Int64 {
        guard actualFirstDts != Int64.min else { return desiredTfdtPts }
        let actualItemPts = actualFirstDts &- planAnchorPts
        return max(0, actualItemPts < desiredTfdtPts ? actualItemPts : desiredTfdtPts)
    }

    /// AE#418: the offset the HOST folds, which is not the offset the MUXER applies.
    ///
    /// Measured with `aetherctl play --picture-probe` against a fixture whose picture states its own
    /// source time: AVPlayer presents a segment at the position the PLAYLIST gives it, not at the
    /// tfdt the segment carries. So the axis a consumer reads is the distance between the first
    /// frame's source time and the segment's ADVERTISED start, whatever the muxer wrote. On a pinned
    /// (late) gate the pin makes the two identical, which is why publishing the mux shift held until
    /// the early-opening gate of AE#408 landed; on a re-aimed gate they differ by the whole re-aim,
    /// and the clock then ran that far ahead of the picture (captions early by the same amount).
    ///
    /// AE#418 round 4: taken on the first PTS, not the first DTS. A segment opens on a random-access
    /// point in DECODE order, and with B-frames that sample is presented `video_delay` frames later
    /// than it is decoded, so the two differ by exactly the composition offset the segment carries for
    /// it. This is an offset about what AVPlayer SHOWS, so it is measured where the picture is: the
    /// gate's own line already carried both numbers (`actual=42917 anchorPts=43000` on a 24 fps h264
    /// fixture with `has_b_frames=2`), and the axis was published from the decode one. Measured with
    /// `play --picture-probe`, that put the published axis 0.083 s under the truth on every epoch of
    /// a B-frame source and 0.000 s under it on the same fixture encoded without them.
    static func presentedShiftPts(actualFirstPts: Int64, desiredTfdtPts: Int64) -> Int64 {
        guard actualFirstPts != Int64.min, desiredTfdtPts != Int64.min else { return 0 }
        return actualFirstPts &- desiredTfdtPts
    }

    /// AE#418 round 5: how far after its own decode time the gating sample is PRESENTED, named on the
    /// gate-open line so a log says what reorder depth the gate opened at.
    ///
    /// Rounds 5 to 7 also composed with it, on the premise that a placement sits below its axis by
    /// some multiple of this. Round 8 measured a clip with no frame reordering at all, whose every
    /// gate opens with a lead of zero, sitting a frame below its axis on its third placement, which
    /// no multiple of zero describes. The composition measures that distance directly now; this stays
    /// a source fact worth printing.
    static func presentationLeadPts(actualFirstPts: Int64, actualFirstDts: Int64) -> Int64 {
        guard actualFirstPts != Int64.min, actualFirstDts != Int64.min else { return 0 }
        return Swift.max(0, actualFirstPts &- actualFirstDts)
    }

    /// AE#408: aim the gate below a boundary that cannot be opened on, so the segment covers its own
    /// advertised start. Returns false when there is nothing left to try, in which case the caller
    /// keeps the old behaviour (open at the next random-access point and carry the shift).
    ///
    /// Only for a plan whose boundaries CLAIM random access, or one built on a playlist. The uniform grid
    /// never made that claim. A playlist plan aims up to 0.5 s below its IRAP on purpose (AE#268), which
    /// the tolerance covers, so a playlist with true starts opens at once. Live is excluded because its target is a join point,
    /// not a plan boundary, and there is nothing behind it to seek to.
    private func reanchorGateBelowBoundary(reason: String) -> Bool {
        guard boundaryClaimsRandomAccess || boundaryFollowsPlaylist, !isLive,
              restartTargetVideoPts > Int64.min,
              sourceVideoTbSeconds > 0,
              gateBackoffAttempts < Self.gateBackoffStepsSeconds.count else { return false }
        // A side audio demuxer is a second source the engine positions itself; seeking only the main
        // one here would leave the merge reading from two different places.
        guard sideAudioDemuxer == nil else { return false }

        let step = Self.gateBackoffStepsSeconds[gateBackoffAttempts]
        let passed = boundaryFollowsPlaylist ? lastPregateDroppedKeyframePts : Int64.min
        let aim = Self.reanchorAim(
            boundaryPts: restartTargetVideoPts, headPts: planAnchorVideoPts,
            stepTicks: Int64(step / sourceVideoTbSeconds), passedKeyframePts: passed)
        guard aim < effectiveGateTargetPts else { return false }
        gateBackoffAttempts += 1
        // Everything from the abandoned aim up to the boundary has now been read without a sync
        // sample, so the next attempt escalates when it reaches here rather than reading it again.
        gateProvenEmptyFromPts = effectiveGateTargetPts

        // A disc plan carries folded multi-clip timestamps that are not valid stream-pts seek targets,
        // so it seeks by time like the other callers (audit cross-slice note). A passed keyframe is read
        // again from where this scan began: the playlist reader starts a segment before its target, and
        // one segment further back can make the server start its transcoder anew.
        let seekPts = passed != Int64.min ? effectiveGateTargetPts : aim
        let seeked = demuxer.isDiscSource
            ? demuxer.seek(to: Double(aim) * sourceVideoTbSeconds)
            : demuxer.seek(to: seekPts, streamIndex: videoStreamIndex)
        guard seeked else {
            EngineLog.emit(
                "[HLSSegmentProducer] boundary re-aim to \(aim) failed to seek; "
                + "opening at the next random-access point instead",
                category: .session
            )
            return false
        }
        discardPregateScanState()
        fieldJoiner?.reset()
        rpuGapFiller?.reset()
        transcodeStage?.reset()
        #if DolbyVisionFelCurves
        felLookahead?.reset()
        #endif
        effectiveGateTargetPts = aim
        EngineLog.emit(
            "[HLSSegmentProducer] boundary \(restartTargetVideoPts) is not a random-access point "
            + "(\(reason)); re-aimed the gate "
            + "\(String(format: "%.1f", Double(restartTargetVideoPts &- aim) * sourceVideoTbSeconds))s below it at \(aim) "
            + "so the segment covers its own start "
            + "(attempt \(gateBackoffAttempts)/\(Self.gateBackoffStepsSeconds.count))",
            category: .session
        )
        return true
    }

    /// Drop everything the closed gate accumulated, so a re-aimed scan starts clean. The pre-gate
    /// audio belongs to the abandoned position, and the source-dts anchors would read the backward
    /// seek as a timeline discontinuity.
    private func discardPregateScanState() {
        freeUnreplayedPregateAudio()
        audioCadence = nil
        audioCadenceChecked = false
        audioCadenceSilenceEncodable = nil
        pregateAudioReplaySorted = false
        pregateAudioOverflowLogged = false
        pregateVideoDropCount = 0
        pregateKeyDropCount = 0
        pregateAudioDropCount = 0
        lastPregateVideoLog = 0
        lastPregateAudioLog = 0
        pregateWaitStart = nil
        firstSeenVideoSourceDts = Int64.min
        firstSeenAudioSourceDts = Int64.min
        lastVideoSourceDts = Int64.min
        lastAudioSourceDts = Int64.min
        liveReplayGuard.reset()
        programReplay.reset()
        freeMergeLookaheads()
        packetCounterLock.lock()
        _lastPregateDroppedKeyframePts = Int64.min
        packetCounterLock.unlock()
    }

    var muxerLifetimeFragmentBytes: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return retiredMuxerBytes + (currentMuxer?.lifetimeFragmentBytesEmitted ?? 0)
    }

    var muxerFragmentCuts: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return retiredMuxerFragmentCuts + (currentMuxer?.fragmentCutCount ?? 0)
    }

    /// The only way `currentMuxer` changes. Folds the outgoing muxer's totals in first, so every
    /// rotation site inherits the accounting instead of having to remember it (AE#443).
    private func installMuxer(_ new: MP4SegmentMuxer?) {
        stateLock.lock()
        if let outgoing = currentMuxer {
            retiredMuxerBytes &+= outgoing.lifetimeFragmentBytesEmitted
            retiredMuxerFragmentCuts &+= outgoing.fragmentCutCount
        }
        currentMuxer = new
        stateLock.unlock()
    }

    private let finishCondition = NSCondition()
    private var didFinishFlag = false
    var didFinish: Bool {
        finishCondition.lock()
        defer { finishCondition.unlock() }
        return didFinishFlag
    }

    /// Fires once per producer when HDR10+ T.35 SEI prefix (B5 00 3C 00 01 04) first appears in a video packet.
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?

    /// #260: resolves the host's per-frame time observer at emission rather than holding it, so a host that
    /// installs one mid-session reaches the running producer without a data race on a stored closure. Set
    /// before `start()`; nil leaves the emission out entirely.
    var nativeVideoFrameTimeObserverProvider: (@Sendable () -> NativeVideoFrameTimeObserver?)?
    /// The in-process tap of `LoadOptions.dualLayerRoute == .avPlayerOutput`: sees each Profile 7 packet
    /// before the 8.1 conversion and again once it is written. Nil on every other session.
    var videoPacketTapProvider: (@Sendable () -> VideoPacketTap?)?
    /// `LoadOptions.hdr10PlusHandling == .strip`: drop HDR10+ from every video packet before it is muxed.
    var stripsHDR10Plus = false
    /// Resolves the host's per-packet metadata observer at emission, like the frame time observer. nil leaves the
    /// extraction out entirely.
    var videoPacketMetadataObserverProvider: (@Sendable () -> VideoPacketMetadataObserver?)?

    /// Monotonic producer generation, reported with every frame time so a consumer can drop entries from an
    /// epoch whose segments a restart has since rewritten (#260).
    let epoch: UInt64

    /// Fires at video gate-open with videoShiftPts (source video TB); re-fires on restart (matroska seek imprecision can shift).
    /// `firstItemTfdtPts` is this producer's planned first tfdt, i.e. the item-axis position (same TB) from which
    /// its shift applies. Everything below it on the item axis was muxed by an earlier producer under an earlier
    /// shift and may still be in AVPlayer's buffer, so a consumer needs the pair, not the shift alone (#260).
    var onVideoShiftKnown: (@Sendable (_ shiftPts: Int64, _ firstItemTfdtPts: Int64, _ normalizationShiftPts: Int64) -> Void)?
    /// A hole in a file's audio, on the item axis in seconds, found while muxing (`fillAudioHole`).
    /// `pictureBackSourceSeconds` is where the video starts again after its own gap there, in source time by
    /// this producer's own shift: the session's also carries what AVPlayer's clock is off by, up to a frame,
    /// and the source's index knows nothing of that.
    var onAudioHole: (@Sendable (_ fromItemSeconds: Double, _ toItemSeconds: Double,
                                 _ pictureBackSourceSeconds: Double) -> Void)?

    /// Fires at live program boundary with updated videoShiftPts and seamOutputSeconds (AVPlayer clock position of the seam).
    /// Distinct from onVideoShiftKnown: the new shift is at the producer edge, AVPlayer renders it buffer+holdback later.
    /// #368: also fires at a sequential chunk-seam rebase too; the source-PTS consumers (A53 caption tap,
    /// subtitle mapping) need the playlist axis moved the same way there.
    var onLiveTimelineRebase: (@Sendable (_ shiftPts: Int64, _ seamOutputSeconds: Double) -> Void)?

    enum PumpExitReason: Sendable, CustomStringConvertible {
        case eof
        case stopRequested
        case readError(code: Int32)
        case muxerFailed
        case videoConfigurationChanged(summary: String)
        /// AE#222: the first cut could not write moov because the audio sample entry is packet-derived
        /// (E-AC-3/AC-3/TrueHD) and the source's first segment carries no audio packet. The pump captured a
        /// real audio frame on its way out (`capturedAudioMoovPrimeFrame`); the host rebuilds with it as the
        /// muxer's moov prime, which keeps the stream-copy (and any Atmos) instead of falling back.
        case needsAudioSampleEntryPrime
        /// No AV_PKT_FLAG_KEY video packet within timeout; live only (VOD waits unbounded).
        case keyframeStarvation
        /// Source replay cannot safely continue in place; the host must negotiate a fresh session.
        case sourceReplay
        /// The bound audio stream ended and the source's sound is on a stream the track cannot take
        /// in place (another format). The host must negotiate a fresh session, which probes the
        /// source as it is now.
        case audioStreamLost
        /// Pump read packets but finalized no segment for stall window (hostile SSAI ad pod wedge).
        case segmentStall
        /// VOD backpressure park frozen past the break threshold (consumer fetch target stuck, AVPlayer
        /// wedged and issuing no forward request). Host re-anchors the producer on AVPlayer's real
        /// position (#65). Live keeps its own watchdogs; this only fires on VOD.
        case backpressureWedge
        /// AE#1180: a sample the keys do not cover (`encryptedWithoutKey`, `decryptionFailed`). A file
        /// whose first samples are clear passes the open-time checks and ends here. It is terminal, since
        /// a revive reads the same sample again. VOD only; a live pump keeps `readError` and its reopen.
        case decryptionRefused(kind: PlaybackErrorKind)

        var description: String {
            switch self {
            case .eof: return "eof"
            case .stopRequested: return "stopRequested"
            case .readError(let code): return "readError(\(code))"
            case .muxerFailed: return "muxerFailed"
            case .videoConfigurationChanged: return "videoConfigurationChanged"
            case .needsAudioSampleEntryPrime: return "needsAudioSampleEntryPrime"
            case .keyframeStarvation: return "keyframeStarvation"
            case .sourceReplay: return "sourceReplay"
            case .audioStreamLost: return "audioStreamLost"
            case .segmentStall: return "segmentStall"
            case .backpressureWedge: return "backpressureWedge"
            case .decryptionRefused(let kind): return "decryptionRefused(\(kind.rawValue))"
            }
        }
    }

    /// Whether the pump-exit in-flight segment may be adopted into the cache. A teardown mid-VOD
    /// (restart, wedge break, read error) leaves it PARTIAL: shorter content than the playlist's
    /// EXTINF under a full segment's index, with video and audio ending at different interleave
    /// drain points. Byte-budgeted retention keeps such a segment replayable (device: seeking back
    /// to 0 played a teardown-partial with ~2 s of A/V split), so VOD adopts only the natural EOF
    /// tail (a legitimately short final segment). Live always adopts: its playlist advertises the
    /// ACTUAL duration via reportLiveSegmentFinalized, so a short live tail is not a lie.
    static func shouldAdoptTeardownSegment(exitReason: PumpExitReason, isLive: Bool) -> Bool {
        if isLive { return true }
        if case .eof = exitReason { return true }
        return false
    }

    var onPumpFinished: (@Sendable (PumpExitReason) -> Void)?

    /// #65: reads whether AVPlayer currently wants to play (`timeControlStatus != .paused`), off the main
    /// actor. nil = assume wanting to play (preserves prior behaviour for tests + the live path). A paused
    /// consumer issues no forward fetch, so the VOD backpressure wedge detector must suspend while this is
    /// false instead of misreading the frozen fetch target as a wedge (issue #65 pause false-positive).
    var wantsToPlayProvider: (@Sendable () -> Bool)?

    /// AE#1018: true while a folded RPU cannot reach the picture; `FelCurveLookahead` reads it per GOP.
    var felFoldUnseenProvider: (@Sendable () -> Bool)?

    /// AE#1158: what the FEL curve fold does on this producer, sent on the pump thread at the fold decision
    /// and on every change after it. Only a Profile 7 conversion reports, and only with the trait.
    var onFelFoldState: (@Sendable (DolbyVisionFoldState) -> Void)?

    /// #93 retest: reads AVPlayer's rendered (playlist-axis) position off the main actor. Feeds the
    /// backpressure wedge detector's fast path (park + flat clock + frozen fetch target -> single-digit
    /// detection instead of the 24 s counter). nil (tests, live) keeps the fast path inert.
    var playbackPositionProvider: (@Sendable () -> Double?)?

    /// AE#446 round 3: reads whether the session is serving a window it closed with ENDLIST because
    /// the source stopped delivering, with segments the consumer has not reached yet. While that is
    /// true the no-cut watchdog's starvation exit would tear down a session that is still handing out
    /// pictures, and with it the only read able to notice the source coming back. nil = false, which
    /// is the historical behaviour for tests and every non-live path.
    var outageRunwayProvider: (@Sendable () -> Bool)?

    /// #35/#93 startup guard: reads whether AVPlayer has ever presented a frame this item (its
    /// `timeControlStatus` reached `.playing` at least once), off the main actor. nil = assume started
    /// (preserves prior behaviour for tests + live). While false, the VOD backpressure wedge detector
    /// suspends: a flat rendered clock during cold pre-roll is not a wedge, and re-anchoring there flushes
    /// AVPlayer's forward buffer and livelocks a slow high-bitrate DV-master start ("loads forever").
    var hasStartedRenderingProvider: (@Sendable () -> Bool)?

    /// #77: in-band CC tap. When `closedCaptionStreamIndex >= 0` that source stream is kept (not
    /// discarded) and each of its packets is handed to `closedCaptionObserver` (read-only) then dropped,
    /// never muxed (output byte-identical). Set via init so it's in the keep-set; observer attached after.
    var closedCaptionStreamIndex: Int32 = -1
    var closedCaptionObserver: (@Sendable (UnsafePointer<AVPacket>, AVRational) -> Void)?

    /// #131: A53/SEI caption extraction. When set (the session has no demuxable CC stream) and the
    /// video codec is H.264/HEVC, every muxed video packet is scanned (GA94 prefilter, see
    /// `A53SEIParser`) and extracted cc_data triplets are handed over with the packet's
    /// source-timebase pts/dts, in decode order. Same lifecycle as `closedCaptionObserver`:
    /// attached after init, re-threaded onto every restart producer.
    var a53CaptionObserver: (@Sendable ([CCDataParser.CCTriplet], Int64, Int64, AVRational) -> Void)?
    private var a53CodecKind: A53SEIParser.CodecKind?
    private let a53NALFraming: A53SEIParser.NALFraming

    /// #133: latched at init. When true, the video gate withholds until a decodable access unit
    /// (in-band SPS+PPS and an IDR or immediate intra recovery point, AE#627) arrives, rather than
    /// opening on any AV_PKT_FLAG_KEY packet.
    private let h264AnnexBJoin: Bool

    /// Sodalite#32: text-subtitle tap, generalizing the #77 CC tap. Streams in this set are kept by the
    /// pump (not discarded) and each of their packets is handed to `subtitleTapObserver` (with the
    /// stream's time_base), then dropped below as a foreign packet, never muxed. The pump already reads
    /// the source's full interleave, so harvesting subtitle packets here costs no extra bandwidth: the
    /// session's cue stores fill for exactly the region the producer has produced, across restarts.
    /// Set at init (BEFORE the discard block: a post-init assignment came too late, the demuxer had
    /// already discarded the subtitle streams and only open-time queued packets ever reached the tap;
    /// device repro: readMax frozen at 5.2s on a resumed remote MKV).
    var subtitleTapStreamIndices: Set<Int32>
    var subtitleTapObserver: (@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational) -> Void)?
    private var subtitleTapTimeBases: [Int32: AVRational] = [:]

    /// #112 rework: ALL embedded subtitle streams stay in the keep-set; their packets feed the
    /// session's SubtitlePacketStore via this sink. Same tapped-then-dropped contract as
    /// `subtitleTapObserver`, set at init BEFORE the discard block for the same reason.
    var subtitlePacketStreamIndices: Set<Int32>
    var subtitlePacketSink: (@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational) -> Void)?
    private var closedCaptionStreamTimeBase = AVRational(num: 1, den: 1)

    /// Set by engine live-reopen path so the fresh producer marks its first segment with #EXT-X-DISCONTINUITY.
    var firstSegmentDiscontinuous = false

    private var hdr10PlusDetected = false

    /// The two shapes a source restart reaches the producer in. Both mean the same thing (the
    /// origin restarted its stream and is re-sending content this session has already played) and
    /// both end the pump for a host retune; they differ only in how the timestamps arrive.
    enum SourceRestartShape: Equatable {
        /// Raw dts jumped BACKWARD to near where this session first joined: the server replayed
        /// from its beginning on a connection we had just rebuilt.
        case rewind
        /// The source renumbered its 33-bit clock from zero mid-connection. FFmpeg reads that as a
        /// wrap and adds 2^33, so it arrives as a large FORWARD jump whose wrap-corrected raw value
        /// sits at the start of the axis (#405).
        case axisReset
    }

    /// Pure classifier for both shapes, testable without a demuxer.
    ///
    /// #405: the old check opened with `jumpTicks < 0` and so could only ever see the rewind. The
    /// field trace was the other shape: `srcDts=8589934592` (2^33 exactly, i.e. a raw dts of 0),
    /// `jumpTicks=+8487014192`, eleven seconds of already-played content re-sent behind an
    /// EXT-X-DISCONTINUITY while the viewer watched them twice.
    ///
    /// The anchor differs per shape and that matters: the rewind lands near `firstSeenDts` because
    /// the server restarted the PROGRAM, but an axis reset lands near ZERO regardless of where this
    /// session joined the ring. In the field trace those are 1121 s apart (`oldShift=100915200`),
    /// so testing an axis reset against `firstSeenDts` would have missed it.
    ///
    /// The axis reset is live-only. A sequential origin's archive chunks legitimately open their
    /// own axis at zero (#368), and reading that as a replay would end a healthy pump.
    ///
    /// AE#996: it is also limited to a CONTINUOUS transport stream. A segmented live source (HLS
    /// ingest) may restart its clock at every EXT-X-DISCONTINUITY, and ad-stitched channels do,
    /// at most ad seams: `srcDts=8590114592` is 2^33 + 180000, a clock that restarted at 2 s for
    /// a new creative. On such a source the shape carries no evidence of a replay, and acting on
    /// it reopened the source onto the same seam (six reopens in 9 s on one channel). A replay on
    /// a reconnect is still caught by the exact payload match in `LivePacketReplayGuard`.
    static func sourceRestartShape(newDts: Int64,
                                   jumpTicks: Int64,
                                   firstSeenDts: Int64,
                                   tbSeconds: Double,
                                   isLive: Bool,
                                   sourceAnnouncesDiscontinuities: Bool = false) -> SourceRestartShape? {
        guard firstSeenDts != Int64.min, tbSeconds > 0 else { return nil }
        let windowTicks = Int64(Self.sourceReplayStartWindowSeconds / tbSeconds)
        if jumpTicks < 0 {
            return newDts <= SourceTimestampBounds.sum(firstSeenDts, windowTicks) ? .rewind : nil
        }
        guard isLive, !sourceAnnouncesDiscontinuities, newDts >= Self.mpegTSWrapTicks else { return nil }
        return newDts % Self.mpegTSWrapTicks <= windowTicks ? .axisReset : nil
    }

    /// Replay-from-start check. The rewind additionally requires a recent unplanned reconnect: on
    /// that shape the discriminator against an ordinary programme boundary is that we had just
    /// rebuilt the connection. The axis reset carries its own discriminator and must NOT require
    /// one, because the origin renumbers on the connection it already holds (field trace: `gen=1->1`,
    /// `reconnects=0`); a programme boundary inside one transport stream keeps its PCR axis running,
    /// and a genuine 33-bit wrap after ~26.5 h is a continuous correction, not a jump over the
    /// discontinuity threshold.
    ///
    /// The axis reset alone does not say so. A source that goes on to new media restarts its clock the
    /// same way: at a file boundary on a channel made of files, or in the middle of a program when the
    /// origin's encoder or muxer starts again. Ending the pump there reopened the source at every
    /// restart. So the timeline is rebased, and the read loop compares the video keyframes that follow
    /// with the ones played before (`LiveClockRestartCheck`).
    private func isSourceReplay(newDts: Int64,
                                jumpTicks: Int64,
                                firstSeenDts: Int64,
                                tbSeconds: Double,
                                stream: String) -> Bool {
        guard let shape = Self.sourceRestartShape(newDts: newDts,
                                                  jumpTicks: jumpTicks,
                                                  firstSeenDts: firstSeenDts,
                                                  tbSeconds: tbSeconds,
                                                  isLive: isLive,
                                                  sourceAnnouncesDiscontinuities: sourceAnnouncesDiscontinuities)
        else { return false }
        switch shape {
        case .rewind:
            guard let reconnectAt = demuxer.lastUnplannedSourceReconnectAt,
                  Date().timeIntervalSince(reconnectAt) < Self.sourceReplayReconnectWindowSeconds
            else { return false }
            EngineLog.emit(
                "[HLSSegmentProducer] live source REPLAY detected on \(stream): "
                + "srcDts=\(newDts) firstSeenDts=\(firstSeenDts) jumpTicks=\(jumpTicks) "
                + "reconnect \(String(format: "%.1f", Date().timeIntervalSince(reconnectAt)))s ago; "
                + "server restarted the stream from its beginning, exiting pump for host retune",
                category: .session
            )
        case .axisReset:
            let raw = newDts % Self.mpegTSWrapTicks
            if stream == "video" { clockRestartCheck.restartSeen() }
            EngineLog.emit(
                "[HLSSegmentProducer] live source clock restart on \(stream): srcDts=\(newDts) "
                + "(wrap-corrected raw=\(raw)) jumpTicks=+\(jumpTicks); the timeline is rebased in place, "
                + "the next video keyframes say whether the source repeats itself",
                category: .session
            )
            return false
        }
        return true
    }

    private func logAxisReset(stream: String, newDts: Int64, firstSeenDts: Int64) {
        EngineLog.emit(
            "[HLSSegmentProducer] live source AXIS RESET detected on \(stream): "
            + "srcDts=\(newDts) (wrap-corrected raw=\(newDts % Self.mpegTSWrapTicks)) "
            + "firstSeenDts=\(firstSeenDts); three keyframes in a row repeat played ones, "
            + "source renumbered its 33-bit clock from zero and is re-sending content already "
            + "played, exiting pump for host retune",
            category: .session
        )
    }

    /// The payload of a packet that is a video keyframe, for `LiveClockRestartCheck`.
    private func keyframePayload(_ packet: UnsafeMutablePointer<AVPacket>) -> UnsafeRawBufferPointer? {
        guard (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0, packet.pointee.size > 0,
              let bytes = packet.pointee.data else { return nil }
        return UnsafeRawBufferPointer(start: bytes, count: Int(packet.pointee.size))
    }

    // MARK: - Init

    init(
        demuxer: Demuxer,
        videoStreamIndex: Int32,
        video: StreamConfig,
        audio: AudioConfig? = nil,
        sideAudioDemuxer: Demuxer? = nil,
        cache: SegmentCache,
        baseIndex: Int = 0,
        targetSegmentDurationSeconds: Double = 6.0,
        videoFallbackDurationPts: Int64,
        audioFallbackDurationPts: Int64 = 0,
        restartTargetVideoPts: Int64 = Int64.min,
        boundaryClaimsRandomAccess: Bool = false,
        boundaryFollowsPlaylist: Bool = false,
        planBoundaryAxis: PlanBoundaryAxis = .decode,
        keyframeReachTicks: [Int64] = [],
        closedCaptionStreamIndex: Int32 = -1,
        subtitleTapStreamIndices: Set<Int32> = [],
        subtitlePacketStreamIndices: Set<Int32> = [],
        desiredFirstVideoTfdtPts: Int64,
        desiredFirstAudioTfdtPts: Int64 = 0,
        segmentBoundaries: [Int64],
        planAnchorVideoPts: Int64 = 0,
        isLive: Bool = false,
        foldsSequentialTimeline: Bool = false,
        packedSideAudioStartPts: Int64? = nil,
        packedSideAudioFallbackDurationPts: Int64 = 0,
        packedSideAudioSampleRate: Int32 = 0,
        bufferAheadSegments: Int = 10,
        prefetchDiskBudgetBytes: Int = 0,
        audioMoovPrimeFrame: [UInt8]? = nil,
        audioMoovPrimeKnownUnobtainable: Bool = false,
        audioDelaySeconds: Double = 0,
        servesSegmentsProgressively: Bool = true,
        foldsDolbyVisionFEL: Bool = true,
        epoch: UInt64 = 0
    ) {
        self.epoch = epoch
        self.foldsDolbyVisionFEL = foldsDolbyVisionFEL
        self.servesSegmentsProgressively = servesSegmentsProgressively
        self.audioDelaySeconds = audioDelaySeconds
        self.audioMoovPrimeFrame = audioMoovPrimeFrame
        self.audioMoovPrimeKnownUnobtainable = audioMoovPrimeKnownUnobtainable
        self.capturesAudioPrimeFrames =
            audio.map { MP4SegmentMuxer.audioNeedsParsedPacketForMoov($0.codecpar.pointee.codec_id) } ?? false
        self.bufferAheadSegments = bufferAheadSegments
        self.prefetchDiskBudgetBytes = prefetchDiskBudgetBytes
        self.demuxer = demuxer
        self.sideAudioDemuxer = sideAudioDemuxer
        // Packed side audio: synthesize timestamps from ID3 PRIV anchor; TS-side sessions use real timestamps.
        if let startPts = packedSideAudioStartPts {
            self.packedSideAudioClock = PackedAudioSynthClock(
                startPts: startPts,
                fallbackDurationPts: packedSideAudioFallbackDurationPts,
                timeBase: audio?.sourceTimeBase ?? video.timeBase,
                sampleRate: packedSideAudioSampleRate
            )
        }
        self.videoStreamIndex = videoStreamIndex
        self.closedCaptionStreamIndex = closedCaptionStreamIndex   // #77: before the discard block below
        self.subtitleTapStreamIndices = subtitleTapStreamIndices   // Sodalite#32: same reason
        self.subtitlePacketStreamIndices = subtitlePacketStreamIndices   // #112 rework: same reason
        self.videoConfig = video
        switch video.codecpar.pointee.codec_id {
        case AV_CODEC_ID_H264: a53CodecKind = .h264
        case AV_CODEC_ID_HEVC: a53CodecKind = .hevc
        default: a53CodecKind = nil
        }
        // #365: the measured framing wins when the session has one. Deriving it from the extradata is
        // a guess that only holds while both ends agree, and a source where they disagree is exactly
        // the one whose packets nobody can walk.
        a53NALFraming = video.nalFramingOverride ?? A53SEIParser.nalFraming(
            codec: a53CodecKind ?? .h264,
            extradata: video.codecpar.pointee.extradata.map { UnsafePointer($0) },
            size: Int(video.codecpar.pointee.extradata_size))
        self.h264AnnexBJoin = Self.h264JoinRequiresParameterSets(
            isLive: isLive,
            codecIsH264: a53CodecKind == .h264,
            framingIsAnnexB: a53NALFraming == .annexB,
            probedExtradataSize: video.extradataOverride?.count ?? Int(video.codecpar.pointee.extradata_size))
        if !isLive, a53CodecKind == .h264, case .lengthPrefixed = a53NALFraming {
            let extra = video.extradataOverride ?? video.codecpar.pointee.extradata.map {
                Array(UnsafeBufferPointer(start: $0, count: Int(video.codecpar.pointee.extradata_size)))
            }
            if let extra { vodH264Configuration = H264ConfigurationTracker(avcC: extra) }
        }
        self.convertP7Active = video.convertP7ToProfile81
        self.muxerVideoCodec = video.codecpar.pointee.codec_id
        if a53CodecKind == .hevc, video.doviConfig != .strip, Self.hasDolbyVisionRecord(video.codecpar) {
            rpuGapFiller = DoviRpuGapFiller(framing: a53NALFraming)
        }
        self.programVideoStreamIndex = videoStreamIndex
        self.hdr10PlusDolbyVisionInjector = Self.makeHDR10PlusDolbyVisionInjector(video)
        self.audioConfig = audio
        self.configuredAudioSourceStreamIndex = audio?.sourceStreamIndex
        self.cache = cache
        self.baseIndex = baseIndex
        self.sourceVideoTimeBase = video.timeBase
        self.videoCodecparForTap = video.codecpar
        // Each producer follows the track's drift against the grid segment by segment
        // (`CFRFrameGrid.Phase`); the retimer places through the same copy.
        let trackingGrid = isLive ? nil : video.frameGrid?.trackingCopy()
        self.frameGrid = trackingGrid
        self.pulldownRetimer = trackingGrid.flatMap {
            PulldownCadenceRetimer(grid: $0, latch: video.pulldownLatch)
        }
        self.targetSegmentDurationSeconds = targetSegmentDurationSeconds
        self.segmentBoundaries = segmentBoundaries
        self.planAnchorVideoPts = planAnchorVideoPts
        self.vodCutter = VODSegmentCutter(
            sourceBoundaries: segmentBoundaries,
            planAnchorPts: planAnchorVideoPts,
            baseIndex: baseIndex,
            reachTicks: keyframeReachTicks
        )
        self.isLive = isLive
        self.foldsSequentialTimeline = foldsSequentialTimeline
        // AE#1208: off for live, like the stream-copy fill. A sequential session's `noteTimelineJump`
        // only covers jumps past `discontinuityThresholdSeconds`, so it fills too.
        audio?.bridge?.setFillsSourceGaps(!isLive)
        self.liveCurrentSegmentIndex = baseIndex
        self.videoFallbackDurationPts = videoFallbackDurationPts
        self.audioFallbackDurationPts = audioFallbackDurationPts
        self.restartTargetVideoPts = restartTargetVideoPts
        self.boundaryClaimsRandomAccess = boundaryClaimsRandomAccess
        self.boundaryFollowsPlaylist = boundaryFollowsPlaylist
        self.planBoundaryAxis = planBoundaryAxis
        self.effectiveGateTargetPts = restartTargetVideoPts
        self.gateProvenEmptyFromPts = restartTargetVideoPts
        // Audio target set dynamically once video gate opens (rescaled to audio TB).
        self.restartTargetAudioDts = Int64.min
        // Audio always waits for video: some MKV remuxes (Bluey BD) have a non-IDR first packet;
        // anchoring audio early would desync by firstVideoKeyDts - firstAudioDts even with tfdt == 0.
        self.audioWaitForVideo = true
        self.desiredFirstVideoTfdtPts = desiredFirstVideoTfdtPts
        self.desiredFirstAudioTfdtPts = desiredFirstAudioTfdtPts

        // Discard streams we don't read (matroska queues PGS bitmaps, secondary audio -- heap churn).
        // Dual-demuxer: side audio index can alias a main-demuxer stream, so keep sets are split.
        if let side = sideAudioDemuxer {
            var keep: Set<Int32> = [videoStreamIndex]
            if closedCaptionStreamIndex >= 0 { keep.insert(closedCaptionStreamIndex) }   // #77
            keep.formUnion(subtitleTapStreamIndices)   // Sodalite#32
            keep.formUnion(subtitlePacketStreamIndices)   // #112 rework
            demuxer.discardAllStreamsExcept(keep)
            if let audio = audio {
                side.discardAllStreamsExcept([audio.sourceStreamIndex])
            }
        } else {
            var keep: Set<Int32> = [videoStreamIndex]
            if let audio = audio {
                keep.insert(audio.sourceStreamIndex)
            }
            if closedCaptionStreamIndex >= 0 { keep.insert(closedCaptionStreamIndex) }   // #77
            keep.formUnion(subtitleTapStreamIndices)   // Sodalite#32
            keep.formUnion(subtitlePacketStreamIndices)   // #112 rework
            demuxer.discardAllStreamsExcept(keep)
            streamsKeptAtOpen = keep
        }
        // #77: cache the CC stream's time_base for the observer's PTS conversion.
        if closedCaptionStreamIndex >= 0 {
            closedCaptionStreamTimeBase = demuxer.stream(at: closedCaptionStreamIndex)?.pointee.time_base
                ?? AVRational(num: 1, den: 1)
        }
        // Sodalite#32 + #112 rework: same for the tapped subtitle streams.
        for idx in subtitleTapStreamIndices.union(subtitlePacketStreamIndices) {
            subtitleTapTimeBases[idx] = demuxer.stream(at: idx)?.pointee.time_base
                ?? AVRational(num: 1, den: 1000)
        }

        let audioDesc = audio.map { a -> String in
            let mode = a.bridge != nil ? "bridge" : "stream-copy"
            let origin: String
            if packedSideAudioClock != nil {
                origin = " (side demuxer, packed synth clock start=\(packedSideAudioStartPts ?? 0))"
            } else if sideAudioDemuxer != nil {
                origin = " (side demuxer)"
            } else {
                origin = ""
            }
            return " audio=\(mode)\(origin) inTb=\(a.inputTimeBase.num)/\(a.inputTimeBase.den)"
        } ?? ""
        EngineLog.emit(
            "[HLSSegmentProducer] init OK (baseIndex=\(baseIndex), "
            + "segments=\(max(0, segmentBoundaries.count - 1)), "
            + "targetDur=\(String(format: "%.3f", targetSegmentDurationSeconds))s, "
            + "srcVideoTb=\(video.timeBase.num)/\(video.timeBase.den))"
            + audioDesc,
            category: .session
        )
    }

    /// Returns absolute segment index for a live video packet; cuts on keyframes past targetSegmentDurationSeconds.
    ///
    /// AE#446 round 6: seg-0's recorded start is a PRESENTATION time, and the shift anchors the first
    /// DECODE time at 0, so on a source with frame reordering the first segment of a live session
    /// begins one presentation lead above zero rather than at 0.000 (`lead=` on the gate-open line).
    /// That is the number the item's stated axis carries, and it is a property of the source: 0.033s
    /// on a 60 fps `-bf 3` seed here, 0.050s on the reporter's broadcast TS, 0.000s on the bundled
    /// seed, which is why a harness that only ran the bundled seed made zero look like a rule.
    private func liveVideoSegmentIndex(pts: Int64, dts: Int64, isKeyframe: Bool) -> Int {
        // A packet with a DTS but no PTS (one reorder frame, PES PTS omitted) would read as -1e14 s (audit SEG-201).
        let stamp = Self.liveCutTimestamp(pts: pts, dts: dts)
        // Without any stamp the packet joins the current segment; the first one opens on a real time.
        guard let stamp else { return liveFirstSegmentOpened ? liveCurrentSegmentIndex : baseIndex }
        let ptsSeconds = Double(stamp) * sourceVideoTbSeconds
        if !liveFirstSegmentOpened {
            liveFirstSegmentOpened = true
            liveCurrentSegmentIndex = baseIndex
            liveSegmentStartPtsSeconds = ptsSeconds
            liveSegmentStartByIndex[liveCurrentSegmentIndex] = ptsSeconds
            liveSegmentDiscontinuousByIndex[liveCurrentSegmentIndex] = firstSegmentDiscontinuous
            // A boundary before the first segment has nothing to separate.
            pendingForceCutFlag = false
            return liveCurrentSegmentIndex
        }
        // pendingForceCutFlag cuts at the next keyframe regardless of the 4 s minimum,
        // so #EXT-X-DISCONTINUITY lands on the first IRAP of the new program (not one segment late).
        if Self.liveShouldCut(ptsSeconds: ptsSeconds,
                              segmentStartSeconds: liveSegmentStartPtsSeconds,
                              targetSeconds: targetSegmentDurationSeconds,
                              isKeyframe: isKeyframe,
                              forceCut: pendingForceCutFlag) {
            liveCurrentSegmentIndex += 1
            liveSegmentStartPtsSeconds = ptsSeconds
            liveSegmentStartByIndex[liveCurrentSegmentIndex] = ptsSeconds
            pendingForceCutFlag = false
            liveSegmentDiscontinuousByIndex[liveCurrentSegmentIndex] = pendingDiscontinuityFlag
            pendingDiscontinuityFlag = false
        }
        onLiveReadHead?(ptsSeconds)
        return liveCurrentSegmentIndex
    }

    /// One stamp for both readers of "a live segment was finalized just now": the field the pump
    /// reads on its way past, and the watchdog window a timer evaluates (AE#406).
    private func stampLiveSegmentFinalize() {
        let now = Date()
        lastLiveSegmentFinalizeAt = now
        noCutWatchdog?.noteFinalize(at: now)
    }

    var sourceVideoTbSeconds: Double {
        guard sourceVideoTimeBase.num > 0, sourceVideoTimeBase.den > 0 else { return 0 }
        return Double(sourceVideoTimeBase.num) / Double(sourceVideoTimeBase.den)
    }

    /// Source audio time base in seconds; 0 when there is no audio or it is degenerate.
    var audioSourceTbSeconds: Double {
        guard let tb = audioConfig?.sourceTimeBase, tb.num > 0, tb.den > 0 else { return 0 }
        return Double(tb.num) / Double(tb.den)
    }

    /// AE#432: says once per pump that the source stopped carrying timestamps and what the engine
    /// put in their place. Silent before this, which is why the field trace could only show the
    /// consequence (a frozen cut clock) and not the cause.
    private func noteSynthesizedTimestamp(strideTicks: Int64, isVideo: Bool) {
        guard !loggedFirstSynthesizedTimestamp else { return }
        loggedFirstSynthesizedTimestamp = true
        let tb = isVideo ? sourceVideoTbSeconds : audioSourceTbSeconds
        EngineLog.emit(
            "[HLSSegmentProducer] source stopped carrying timestamps on the "
            + "\(isVideo ? "video" : "audio") stream; synthesizing at \(strideTicks) ticks/packet"
            + (tb > 0 ? " (\(String(format: "%.4f", Double(strideTicks) * tb))s)" : "")
            + ". The live cutter reads this timestamp, so its segments are paced by it from here on",
            category: .session
        )
    }

    /// Map post-shift (item-axis) pts to absolute segment index.
    ///
    /// AE#268: folds back the PLAN ANCHOR, not `videoShiftPts`. The two are equal whenever the gate
    /// opened on the boundary the restart aimed at, but a restart that landed off a random-access
    /// point carries the whole overshoot in the shift, and folding that back routed audio into a
    /// segment index the video cutter never opened (a 10 s GOP under a 4 s plan skewed them by up to
    /// two segments). The anchor is what the plan's item axis is defined against, so it is what maps
    /// an item-axis timestamp onto a plan boundary.
    private func segmentIndex(forSourcePts pts: Int64) -> Int {
        return baseIndex + Self.segmentOffset(
            forAbsolutePts: pts &+ planAnchorVideoPts,
            boundaries: segmentBoundaries
        )
    }

    /// Source-axis value of a timestamp the pump has already rebased onto the output axis
    /// (`pts -= videoShiftPts`). Anything the producer hands to a consumer that works in source
    /// PTS has to come back through here (#259). NOPTS and an unresolved shift pass through.
    static func foldingShiftBack(_ value: Int64, shift: Int64) -> Int64 {
        guard value != Int64.min, shift != Int64.min else { return value }
        return value &+ shift
    }

    /// 0-based segment offset for `absolute` within the sorted-ascending `boundaries`: segment i spans
    /// [boundaries[i], boundaries[i+1]), clamped to [0, count-2]. Binary search, exactly equivalent to the
    /// former linear "first i where absolute < boundaries[i+1]" scan but O(log n) instead of O(n) per packet
    /// (the scan walked ~one compare per elapsed segment, growing across a VOD title). Returns 0 if empty.
    static func segmentOffset(forAbsolutePts absolute: Int64, boundaries: [Int64]) -> Int {
        let count = boundaries.count
        guard count > 0 else { return 0 }
        // upperBound: first index whose boundary is > absolute (i.e. how many boundaries are <= absolute).
        var lo = 0
        var hi = count
        while lo < hi {
            let mid = lo + (hi - lo) / 2
            if boundaries[mid] <= absolute { lo = mid + 1 } else { hi = mid }
        }
        return min(max(lo - 1, 0), max(0, count - 2))
    }

    /// Returns muxer for targetIdx, advancing/allocating as needed. Forward-only: clamps late packets
    /// (HEVC RASL B-frames, FLAC bridge lag) upward to avoid premature finalize. Returns nil on stop/alloc failure.
    private func ensureMuxer(forSegmentIndex targetIdx: Int) -> MP4SegmentMuxer? {
        let effectiveIdx = max(targetIdx, currentMuxerSegmentIndex)

        if let m = currentMuxer, m.currentSegmentIndex == effectiveIdx {
            return m
        }

        if currentMuxer == nil {
            // #133: pendingJoinVideoConfig is non-nil only when a live H.264 join reconstructed dimensions
            // from in-band SPS/PPS because the probe left codecpar at 0x0. Consumed once, here.
            let joinConfig = pendingJoinVideoConfig
            pendingJoinVideoConfig = nil
            let joinedOnCodecChange = pendingJoinIsCodecChange
            pendingJoinIsCodecChange = false
            // AE#1269: a live producer rebuilt inside a running session (a reopen, an in-place rebuild)
            // must not write its init over `init.mp4`: AVPlayer already holds that one, and when the
            // channel changed codec since, or a versioned init is in effect at this segment, the old
            // init does not describe what this producer writes. It registers a version of its own, and
            // the playlist puts a new EXT-X-MAP in front of its first segment.
            if Self.firstInitIsVersioned(isLive: isLive,
                                         sessionHasInit: cache.initData(versionID: 0) != nil,
                                         versionInEffect: cache.initVersionID(forSegment: effectiveIdx),
                                         joinedOnCodecChange: joinedOnCodecChange) {
                return allocateMuxer(initialSegmentIndex: effectiveIdx,
                                     reconstructedVideoConfig: joinConfig,
                                     versionedInit: true,
                                     reason: joinedOnCodecChange ? "rebuilt producer, switched codec"
                                         : "rebuilt producer under a versioned init")
            }
            return allocateMuxer(initialSegmentIndex: effectiveIdx, reconstructedVideoConfig: joinConfig)
        }
        // SSAI program switch: new video codec params need a fresh muxer (versioned EXT-X-MAP).
        if pendingVideoProgramSwitch, effectiveIdx > currentMuxerSegmentIndex {
            return rotateMuxerForProgramSwitch(to: effectiveIdx)
        }
        if pendingAudioLayoutReinit, effectiveIdx > currentMuxerSegmentIndex {
            return rotateMuxerForAudioLayoutChange(to: effectiveIdx)
        }
        return advanceMuxer(to: effectiveIdx)
    }

    private func rotateMuxerForAudioLayoutChange(to newIdx: Int) -> MP4SegmentMuxer? {
        if checkShouldStop() { return nil }
        let finishedIdx = currentMuxerSegmentIndex
        finalizeSessionMuxerAndAdopt()
        let video = currentMuxerVideoSource
        EngineLog.emit(
            "[HLSSegmentProducer] muxer rotation (audio layout change): seg-\(finishedIdx) finalized on old init, "
            + "fresh versioned init for seg-\(newIdx)",
            category: .session
        )
        return allocateMuxer(initialSegmentIndex: newIdx,
                             reconstructedVideoConfig: video.reconstructed,
                             versionedInit: true,
                             isAdCreative: video.isAdCreative,
                             reason: "audio layout change")
    }

    /// Pump thread, after a stream-copied audio frame was muxed. Live only: a VOD restart builds its
    /// init from the frames at its own start.
    private func noteMuxedAudioLayout(_ frame: [UInt8], corrupt: Bool) {
        guard isLive, !corrupt, let layout = AC3FrameLayout(packet: frame) else { return }
        guard let current = muxerAudioLayout else {
            muxerAudioLayout = layout
            return
        }
        guard !pendingAudioLayoutReinit else { return }
        guard audioLayoutGate.confirmsChange(layout, from: current) else { return }
        audioLayoutReinitCount += 1
        EngineLog.emit(
            "[HLSSegmentProducer] audio layout change #\(audioLayoutReinitCount) on the same stream "
            + "(\(current.channelLayoutLabel) -> \(layout.channelLayoutLabel)); "
            + "forcing a discontinuity cut + versioned init so dac3/dec3 matches the frames",
            category: .session
        )
        pendingAudioLayoutReinit = true
        pendingDiscontinuityFlag = true
        pendingForceCutFlag = true
    }

    private func rotateMuxerForProgramSwitch(to newIdx: Int) -> MP4SegmentMuxer? {
        if checkShouldStop() { return nil }
        let finishedIdx = currentMuxerSegmentIndex
        finalizeSessionMuxerAndAdopt() // adopts finishedIdx, nils currentMuxer
        pendingVideoProgramSwitch = false
        let isAdCreative = pendingReinitIsAdCreative
        pendingReinitIsAdCreative = false
        let isCodecChange = pendingReinitIsCodecChange
        pendingReinitIsCodecChange = false
        guard let adConfig = pendingAdVideoConfig else {
            EngineLog.emit(
                "[HLSSegmentProducer] program switch: no parsed ad video config; "
                + "cannot re-init muxer",
                category: .session
            )
            return nil
        }
        pendingAdVideoConfig = nil
        // AE#1070: the joiner's slice context came from the old SPS; the new one decides (audit BIT-203).
        fieldJoiner?.rearm(videoStreamIndex: videoStreamIndex, extradata: adConfig.extradata)
        // #133 follow-up: same trigger and versioned-init path, two origins. SSAI = new video PID (ad creative,
        // its own signaling). Same-PID = in-band SPS/PPS change on the running program (encoder restart / splice),
        // whose DV/color overrides must be kept, so only versionedInit is set, not isAdCreative.
        let reason = isCodecChange ? "same-PID codec change"
            : isAdCreative ? "SSAI program switch" : "same-PID parameter-set change"
        EngineLog.emit(
            "[HLSSegmentProducer] muxer rotation (\(reason)): "
            + "seg-\(finishedIdx) finalized on old init, fresh versioned init for seg-\(newIdx) "
            + "(\(String(cString: avcodec_get_name(adConfig.codec))) \(adConfig.width)x\(adConfig.height))",
            category: .session
        )
        return allocateMuxer(initialSegmentIndex: newIdx,
                             reconstructedVideoConfig: adConfig,
                             versionedInit: true,
                             isAdCreative: isAdCreative,
                             reason: reason)
    }

    /// Extract H.264 ad video config from in-band Annex-B SPS/PPS. nil on mid-GOP join (no parameter sets).
    // MARK: - AE#996 audio follow

    /// How long the bound audio may stay silent, in video time, while a compatible stream delivers
    /// before the producer follows it without a seam. Long enough that a bursty interleave on a
    /// source with two live audio streams never reads as a hand-over.
    static let audioFollowSilenceSeconds = 1.0
    /// The same for a stream that has played beside the bound one, and the packets that make it one
    /// (about a second of AAC).
    static let audioFollowBesideSilenceSeconds = 3.0
    static let audioFollowBesidePackets = 48
    /// A compatible stream tagged with another language than the bound one waits this long, so a
    /// stream of the bound one's language gets to take over first.
    static let audioFollowOtherLanguageSilenceSeconds = 4.0
    /// Past this much video without the bound stream, with another audio stream delivering that the
    /// track could not follow, the pump gives the session back for a fresh open instead of cutting
    /// segments without sound for the rest of the session.
    static let audioLostSilenceSeconds = 5.0
    static let audioLostPackets = 48

    /// Whether a stream the source had beside the bound one stands in for it: the picture crossed a clock step the
    /// bound one has not followed, the bound one has been silent for `audioFollowBesideSilenceSeconds` of video, and
    /// this one delivered about a second since. Without a step the bound stream is only pausing.
    ///
    /// `isSecondChoice` is a stream in another language or an audio description. It waits
    /// `audioFollowOtherLanguageSilenceSeconds`.
    static func audioFollowBesideDecision(boundSilentSeconds: Double, packetsSinceBound: Int,
                                          isSecondChoice: Bool = false, boundBehindClockStep: Bool) -> Bool {
        boundBehindClockStep && packetsSinceBound >= audioFollowBesidePackets
            && boundSilentSeconds >= (isSecondChoice ? audioFollowOtherLanguageSilenceSeconds : audioFollowBesideSilenceSeconds)
    }

    /// Whether the track goes back to the stream the viewer or the host chose: it delivers steadily again, or it
    /// followed a clock step the stand-in did not.
    static func audioReturnDecision(chosenPackets: Int, packetsSinceBound: Int, boundBehindClockStep: Bool) -> Bool {
        chosenPackets >= audioFollowBesidePackets || (boundBehindClockStep && packetsSinceBound >= audioFollowSeamPackets)
    }

    /// Whether the pump gives the session back: the bound stream delivered once, the picture crossed a clock
    /// step it has not followed, and another audio stream has carried the sound since.
    static func audioLostDecision(boundDelivered: Bool, boundBehindClockStep: Bool, boundSilentSeconds: Double,
                                  otherAudioPackets: Int) -> Bool {
        boundDelivered && boundBehindClockStep && boundSilentSeconds >= audioLostSilenceSeconds
            && otherAudioPackets >= audioLostPackets
    }

    private func audioFollowTraits(of stream: Int32) -> (language: String, isDescription: Bool) {
        if audioFollowTraits[stream] == nil {
            for info in demuxer.audioTrackInfos() {
                let language = info.language?.lowercased() ?? ""
                audioFollowTraits[Int32(info.id)] = (language == "und" ? "" : language, info.isVisualImpaired)
            }
        }
        return audioFollowTraits[stream] ?? ("", false)
    }

    /// Whether an audio stream of the main source is only kept readable, beside the one the track is bound to.
    private func isAudioBesideTheBoundOne(_ stream: Int32) -> Bool {
        stream != audioConfig?.sourceStreamIndex && audioStreamsAtStart.contains(stream)
    }

    /// Whether an audio packet reads next to the picture on the source's clock. One of the old program that trails
    /// the picture across a clock step reads a whole step away from it.
    private func readsNextToThePicture(_ packet: UnsafeMutablePointer<AVPacket>, timeBase tb: AVRational) -> Bool {
        guard tb.den > 0, lastVideoSourceDts != Int64.min, packet.pointee.dts != Int64.min else { return false }
        let sound = Double(packet.pointee.dts) * Double(tb.num) / Double(tb.den)
        let picture = Double(lastVideoSourceDts) * sourceVideoTbSeconds
        // Either stream can read one 33-bit wrap above the other (`sharedClockAudioShift`).
        let wrap = Double(Self.mpegTSWrapTicks) / 90_000
        let apart = abs(sound - picture).truncatingRemainder(dividingBy: wrap)
        return min(apart, wrap - apart) < Self.nextToThePictureSeconds(behindStepOf: audioClockStepSeconds)
    }

    /// Behind a short step the old program's sound is close to the picture as well, so only the nearer half counts.
    static func nextToThePictureSeconds(behindStepOf step: Double) -> Double {
        min(discontinuityThresholdSeconds, step / 2)
    }

    /// Packets a never-bound stream must deliver after a video seam, with the bound one silent,
    /// before the producer follows it (8 AAC frames are 0.17 s at 48 kHz).
    static let audioFollowSeamPackets = 8

    /// Whether the producer moves its audio to `candidate`. At a seam a stream that was bound
    /// before (the programme coming back after an ad) is taken on its first packet; another one
    /// after a short run, so a second audio stream that starts at the same seam does not win on a
    /// single early packet. Without a seam only a long silence of the bound stream hands over.
    static func audioFollowDecision(candidatePackets: Int,
                                    candidateWasBoundBefore: Bool,
                                    seamSinceBoundAudio: Bool,
                                    boundSilentSeconds: Double) -> Bool {
        guard candidatePackets > 0 else { return false }
        if seamSinceBoundAudio,
           candidateWasBoundBefore || candidatePackets >= audioFollowSeamPackets {
            return true
        }
        return boundSilentSeconds >= audioFollowSilenceSeconds
    }

    /// Whether an ADTS frame carries the format the bound track's AudioSpecificConfig declares
    /// (object type, sampling index, channel configuration). The fMP4 sample entry is written once
    /// from that ASC, so a stream may only take over the track when its frames match it.
    static func adtsFrameMatchesASC(_ frame: UnsafeRawBufferPointer, asc: UnsafeRawBufferPointer) -> Bool {
        guard frame.count >= 7, asc.count >= 2,
              frame[0] == 0xFF, frame[1] & 0xF6 == 0xF0 else { return false }
        let profile = Int(frame[2] >> 6)
        let samplingIndex = Int((frame[2] >> 2) & 0x0F)
        let channels = Int(((frame[2] & 0x01) << 2) | (frame[3] >> 6))
        let objectType = Int(asc[0] >> 3)
        guard objectType != 31 else { return false }  // escaped object type, never synthesized
        let ascSamplingIndex = Int(((asc[0] & 0x07) << 1) | (asc[1] >> 7))
        let ascChannels = Int((asc[1] >> 3) & 0x0F)
        return objectType == profile + 1 && samplingIndex == ascSamplingIndex
            && samplingIndex != 15 && channels == ascChannels
    }

    /// Whether two audio streams of one source carry the same format by what the demuxer read of
    /// them. A stream-copied track also compares the bit rate, since its sample entry was written
    /// from the bound stream's frames. A bridged track is decoded, and two copies of one sound that
    /// were encoded apart differ in their measured rate.
    static func audioStreamsShareFormat(_ bound: AVCodecParameters, _ other: AVCodecParameters,
                                        comparingBitRate: Bool) -> Bool {
        bound.codec_id == other.codec_id && bound.codec_id != AV_CODEC_ID_NONE
            && bound.sample_rate == other.sample_rate && bound.sample_rate > 0
            && bound.ch_layout.nb_channels == other.ch_layout.nb_channels && bound.ch_layout.nb_channels > 0
            && bound.profile == other.profile
            && (!comparingBitRate || bound.bit_rate == other.bit_rate)
    }

    /// Whether `candidate`'s packets can go where the bound stream's went. Stream-copied ADTS AAC is
    /// checked frame by frame against the track's AudioSpecificConfig. A bridged track, and a
    /// stream-copied one in another codec, take a stream the demuxer reads the same format for.
    private func audioFollowCandidateFits(_ packet: UnsafeMutablePointer<AVPacket>, candidate: Int32,
                                          audio: AudioConfig) -> Bool {
        if audio.bridge == nil, audio.stripAacAdts {
            guard let data = packet.pointee.data, packet.pointee.size > 0,
                  let asc = audio.codecpar.pointee.extradata, audio.codecpar.pointee.extradata_size >= 2
            else { return false }
            return Self.adtsFrameMatchesASC(
                UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)),
                asc: UnsafeRawBufferPointer(start: asc, count: Int(audio.codecpar.pointee.extradata_size)))
        }
        // Both as the demuxer reads them: a bridged track's own parameters describe what the bridge
        // encodes, not the stream it decodes.
        guard isLive, !sourceAnnouncesDiscontinuities,
              let bound = demuxer.stream(at: audio.sourceStreamIndex)?.pointee.codecpar,
              let other = demuxer.stream(at: candidate)?.pointee.codecpar else { return false }
        return Self.audioStreamsShareFormat(bound.pointee, other.pointee,
                                            comparingBitRate: audio.bridge == nil)
    }

    /// Pump thread. Counts a compatible candidate and rebinds the audio track to it when
    /// `audioFollowDecision` says so; an incompatible one is reported once and left foreign.
    private func considerAudioFollow(_ packet: UnsafeMutablePointer<AVPacket>, candidate: Int32, audio: AudioConfig) {
        guard audioFollowCandidateFits(packet, candidate: candidate, audio: audio) else {
            if audioFollowRefusalLogged.insert(candidate).inserted {
                EngineLog.emit(
                    "[HLSSegmentProducer] audio on stream \(candidate) not followed: its format differs "
                    + "from the bound track's (stream \(audio.sourceStreamIndex), "
                    + "\(audio.bridge == nil ? "stream-copy" : "bridged"))",
                    category: .session)
            }
            return
        }
        let packets = (audioFollowCandidate?.index == candidate ? audioFollowCandidate?.packets ?? 0 : 0) + 1
        audioFollowCandidate = (index: candidate, packets: packets)
        let silentSeconds = Double(audioFollowVideoTicksSinceBound) * sourceVideoTbSeconds
        let returning = audioFollowPreviouslyBound.contains(candidate)
        // Two streams of one program do not cross a clock step at the same packet, so one that has played beside the
        // bound one takes over only once the bound one is really gone.
        if !audioFollowSeamSinceBound, silentSeconds < Self.audioFollowSilenceSeconds {
            audioPacketsBesideBound[candidate, default: 0] += 1
        }
        audioFollowPacketsSinceBound[candidate, default: 0] += 1
        // An ingest announces where its ad creatives begin and end, and their sound is on a stream of its own.
        if !sourceAnnouncesDiscontinuities {
            if candidate == configuredAudioSourceStreamIndex {
                if Double(audioChosenVideoTicks) * sourceVideoTbSeconds > Self.audioFollowSilenceSeconds { audioChosenPackets = 0 }
                guard let tb = demuxer.stream(at: candidate)?.pointee.time_base,
                      readsNextToThePicture(packet, timeBase: tb) else { return }
                audioChosenVideoTicks = 0
                audioChosenPackets += 1
                guard Self.audioReturnDecision(chosenPackets: audioChosenPackets,
                                               packetsSinceBound: audioFollowPacketsSinceBound[candidate, default: 0],
                                               boundBehindClockStep: audioBoundBehindClockStep) else { return }
                bindAudio(to: candidate, reason: "the chosen stream delivers again")
                return
            }
            let bound = audioFollowTraits(of: audio.sourceStreamIndex), other = audioFollowTraits(of: candidate)
            let isAnotherLanguage = bound.language != other.language
            let isSecondChoice = isAnotherLanguage || (other.isDescription && !bound.isDescription)
            if audioStreamsAtStart.contains(candidate)
                || audioPacketsBesideBound[candidate, default: 0] >= Self.audioFollowBesidePackets {
                guard Self.audioFollowBesideDecision(boundSilentSeconds: silentSeconds,
                                                     packetsSinceBound: audioFollowPacketsSinceBound[candidate, default: 0],
                                                     isSecondChoice: isSecondChoice,
                                                     boundBehindClockStep: audioBoundBehindClockStep) else { return }
            } else if isAnotherLanguage, !bound.language.isEmpty, !other.language.isEmpty,
                      silentSeconds < Self.audioFollowOtherLanguageSilenceSeconds {
                // Another language only once a stream of the bound one's language has had its turn.
                return
            }
        }
        let seam = audioFollowSeamSinceBound
        guard Self.audioFollowDecision(candidatePackets: packets,
                                       candidateWasBoundBefore: returning,
                                       seamSinceBoundAudio: seam,
                                       boundSilentSeconds: silentSeconds) else { return }
        bindAudio(to: candidate, reason: "bound stream silent for \(String(format: "%.2f", silentSeconds))s, "
            + "seam=\(seam) packets=\(packets) returning=\(returning)")
    }

    var sourceAudioTracks: [TrackInfo] { demuxer.audioTrackInfos() }

    private func bindAudio(to stream: Int32, reason: String) {
        guard let previous = audioConfig?.sourceStreamIndex else { return }
        EngineLog.emit(
            "[HLSSegmentProducer] audio follows the source to stream \(stream) (was \(previous)): \(reason)",
            category: .session)
        audioFollowPreviouslyBound.insert(previous)
        audioConfig?.sourceStreamIndex = stream
        lastGenuineAudioSourceDts = Int64.min
        audioPacketsSinceGenuineDts = 0
        audioFollowCandidate = nil
        skipsBridgedOverlap = audioConfig?.bridge != nil
        audioPacketsBesideBound.removeAll()
        audioFollowPacketsSinceBound.removeAll()
        audioOwesClockStep = audioBoundBehindClockStep
        audioBoundBehindClockStep = false
        audioChosenPackets = 0
        if stream == configuredAudioSourceStreamIndex { chosenAudio.noteStepFollowed() }
        if !sourceAnnouncesDiscontinuities, let chosen = configuredAudioSourceStreamIndex {
            onLiveAudioStreamChanged?(stream, chosen)
        }
    }

    /// A video track rebuilt from in-band parameter sets: the codec, its picture size and its
    /// Annex-B extradata.
    typealias ReconstructedVideoConfig = (codec: AVCodecID, width: Int32, height: Int32, extradata: [UInt8])

    /// AE#1269: the new track when a live access unit is a random access point of the OTHER codec than
    /// the one the muxer writes, nil otherwise. Only H.264 and HEVC switch into each other. The source is
    /// asked only for the codec it is not, so the routine parameter sets every keyframe repeats never
    /// match. An MPEG-2 or other track is never asked: its start codes (slice 0x07, 0x08, 0x05) read as
    /// an H.264 SPS, PPS and IDR.
    static func liveCodecSwitch(from active: AVCodecID,
                                accessUnit: UnsafeBufferPointer<UInt8>) -> ReconstructedVideoConfig? {
        if active == AV_CODEC_ID_HEVC {
            guard let (sps, pps) = H264SPS.extractSPSandPPS(fromAnnexB: accessUnit),
                  H264SPS.isRandomAccessEntry(fromAnnexB: accessUnit),
                  let dim = H264SPS.dimensions(fromNAL: sps),
                  let width = Int32(exactly: dim.width), let height = Int32(exactly: dim.height)
            else { return nil }
            return (AV_CODEC_ID_H264, width, height, H264SPS.annexBExtradata(sps: sps, pps: pps))
        }
        if active == AV_CODEC_ID_H264 {
            guard let config = HEVCParameterSets.randomAccessConfig(fromAnnexB: accessUnit),
                  let width = Int32(exactly: config.width), let height = Int32(exactly: config.height)
            else { return nil }
            return (AV_CODEC_ID_HEVC, width, height, config.annexBExtradata)
        }
        return nil
    }

    /// The sample entry tag of a muxer's video track. A track rebuilt in the source's codec keeps the
    /// route's tag; one rebuilt in another codec (AE#1269, or an H.264 ad creative on an HEVC programme)
    /// takes that codec's own, or movenc would label H.264 samples `hvc1`.
    static func videoCodecTag(sourceOverride: String?, reconstructedCodec: AVCodecID?,
                              dropsProgramSignaling: Bool) -> String? {
        // A route tag can name signaling the rebuilt track no longer carries (`dvh1` without its DV
        // record, after a return from H.264), so a track without the programme's signaling takes the
        // plain tag of its codec.
        guard let reconstructedCodec, dropsProgramSignaling else { return sourceOverride }
        if reconstructedCodec == AV_CODEC_ID_H264 { return "avc1" }
        if reconstructedCodec == AV_CODEC_ID_HEVC { return "hvc1" }
        return nil
    }

    /// AE#1269: whether a producer's first init goes in as a version of its own instead of `init.mp4`.
    /// Only a live producer that is not the session's first one (the session init exists) and whose
    /// segments the session init would not describe: it joined on a codec change, or a versioned init
    /// from an earlier producer is in effect at its first segment.
    static func firstInitIsVersioned(isLive: Bool, sessionHasInit: Bool, versionInEffect: Int,
                                     joinedOnCodecChange: Bool) -> Bool {
        isLive && sessionHasInit && (joinedOnCodecChange || versionInEffect != 0)
    }

    /// AE#1269: the caption parser follows the track once a muxer in another codec is in place, not
    /// at detection, because it reads packets as they are written and the last frame of the old codec
    /// is written after the switch was seen. The Dolby Vision P7 conversion and the RPU filler belong
    /// to the source's HEVC and do not come back; detection already stopped them for the codec-change
    /// path, this covers the join of a rebuilt producer.
    private func adoptMuxerVideoCodec(_ codec: AVCodecID) {
        guard codec != muxerVideoCodec else { return }
        muxerVideoCodec = codec
        convertP7Active = false
        rpuGapFiller = nil
        a53CodecKind = codec == AV_CODEC_ID_HEVC ? .hevc : codec == AV_CODEC_ID_H264 ? .h264 : nil
    }

    private func extractAdVideoConfig(_ packet: UnsafeMutablePointer<AVPacket>) -> ReconstructedVideoConfig? {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        let buf = UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))
        guard let (sps, pps) = H264SPS.extractSPSandPPS(fromAnnexB: buf),
              let dim = H264SPS.dimensions(fromNAL: sps) else { return nil }
        guard let width = Int32(exactly: dim.width), let height = Int32(exactly: dim.height) else { return nil }
        return (AV_CODEC_ID_H264, width, height,
                H264SPS.annexBExtradata(sps: sps, pps: pps))
    }

    /// #133: whether the stricter live-join gate engages (withhold the video gate until a decodable IDR
    /// access unit arrives). Only for live H.264 with Annex-B framing, i.e. MPEG-TS ingest joining
    /// mid-broadcast: fMP4 live carries valid out-of-band avcC so its keyframes are already decodable, and
    /// VOD probes the full file up front. HEVC keeps the existing AV_PKT_FLAG_KEY gate.
    ///
    /// AE#958: on demand too when the probe found no parameter sets. An IPTV archive request can land in
    /// the middle of a GOP, and an init segment without SPS/PPS makes AVPlayer refuse the item (-19601).
    static func h264JoinRequiresParameterSets(isLive: Bool, codecIsH264: Bool, framingIsAnnexB: Bool,
                                              probedExtradataSize: Int) -> Bool {
        (isLive || probedExtradataSize == 0) && codecIsH264 && framingIsAnnexB
    }

    /// #133 follow-up pure decision: a mid-stream keyframe's in-band SPS/PPS diverge from the sets backing the
    /// current muxer's avcC, so the frozen avcC no longer describes the incoming slices (stale-avcC green frames).
    /// Returns false when there is no active baseline yet (`active == nil`, first keyframe of the epoch establishes
    /// it) or the sets are byte-identical (the routine SPS/PPS repetition MPEG-TS carries before every IDR).
    static func parameterSetsDiverged(active: [UInt8]?, incoming: [UInt8]) -> Bool {
        guard let active else { return false }
        return active != incoming
    }

    /// On demand the wait has no limit, so a source that only refreshes gradually (no IDR anywhere) must
    /// not be asked for one: the parameter sets are enough there.
    static func acceptsJoinEntry(isLive: Bool, isRandomAccess: Bool) -> Bool {
        !isLive || isRandomAccess
    }

    /// #133 join gate: a decodable H.264 access unit at a mid-stream join needs in-band SPS + PPS and an
    /// entry point, an IDR or an immediate intra recovery point (AE#627, see `isRandomAccessEntry`). Returns
    /// the reconstructed (width, height, Annex-B extradata) so a zero-dimension probe codecpar can be
    /// backfilled into the first muxer. nil until such an AU arrives.
    private func extractJoinVideoConfig(_ packet: UnsafeMutablePointer<AVPacket>) -> ReconstructedVideoConfig? {
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return nil }
        let buf = UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))
        guard let (sps, pps) = H264SPS.extractSPSandPPS(fromAnnexB: buf),
              Self.acceptsJoinEntry(isLive: isLive, isRandomAccess: H264SPS.isRandomAccessEntry(fromAnnexB: buf)),
              let dim = H264SPS.dimensions(fromNAL: sps) else { return nil }
        guard let width = Int32(exactly: dim.width), let height = Int32(exactly: dim.height) else { return nil }
        return (AV_CODEC_ID_H264, width, height,
                H264SPS.annexBExtradata(sps: sps, pps: pps))
    }

    /// Pump-side backpressure wait. Returns true on release, false when stop was requested.
    /// #65 diag: an abnormally long park (no playback progress for > threshold) surfaces the producer-vs-AVPlayer
    /// index tuple once, then every 10 s, so a VOD wedge (cacheTarget frozen below target with no watchdog to break
    /// it) is distinguishable from healthy backpressure (cacheTarget climbing toward target). VOD only; live keeps
    /// its own watchdogs.
    private func awaitBackpressureRelease(target: Int, head: Int, context: String,
                                          trickleSequential: Bool = false) -> Bool {
        // AE#850: a relaxed pump that parks is keeping up.
        if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
        // Already broken on this session (e.g. a teardown-flush ensureMuxer call): stay broken, don't re-park.
        if isBackpressureWedgeBroken() { return false }
        // #240: parked means the forward buffer is full and the link is free. Released here rather
        // than at the call sites so it is balanced whatever the park returns.
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }
        var parked = 0
        var nextLogAt = Self.backpressureWedgeLogThresholdSeconds
        // AE#528: the wait below returns on ANY cache broadcast (a consumer GET that moves the fetch
        // target, a stored segment), not only at its timeout, so one iteration is a wakeup and not a
        // second. Everything under it is expressed in seconds, so the seconds come from the clock.
        var parkClock = ParkClock(nowNanos: DispatchTime.now().uptimeNanoseconds)
        // #65 Piece A: a genuine VOD wedge is the consumer fetch target frozen past the break threshold.
        // The detector resets whenever the target advances, so healthy backpressure (slow CDN, cold cache)
        // keeps the target climbing and never trips. Live keeps its own pump watchdogs.
        // #93 retest: the fast path additionally watches the rendered clock; target AND clock both frozen
        // for the short window while the consumer wants to play breaks in single-digit seconds.
        var wedgeDetector = BackpressureWedgeDetector(
            breakThresholdSeconds: Self.backpressureWedgeBreakThresholdSeconds,
            fastBreakThresholdSeconds: Self.backpressureWedgeFastBreakThresholdSeconds,
            initialTarget: cache.targetIndex,
            initialRenderedPosition: playbackPositionProvider?()
        )
        while !checkShouldStop() {
            if cache.awaitFetchHighWater(reaching: target, timeout: 1.0) {
                retunePumpQoS()
                if parked >= Self.backpressureWedgeLogThresholdSeconds {
                    EngineLog.emit(
                        "[HLSSegmentProducer] #65 backpressure released (\(context)) head=\(head) "
                        + "target=\(target) after=\(parked)s cacheTarget=\(cache.targetIndex) "
                        + "highStored=\(cache.highestStoredIndex) cached=\(cache.count)",
                        category: .session
                    )
                }
                return true
            }
            guard let parkedSeconds = parkClock.advance(nowNanos: DispatchTime.now().uptimeNanoseconds)
            else { continue }
            parked = parkedSeconds
            let cacheTarget = cache.targetIndex
            // #65 pause false-positive: a paused/backgrounded VOD consumer issues no forward fetch, so its
            // frozen fetch target is not a wedge. Gate the detector on play intent (nil provider = assume
            // playing, unchanged for live + tests); the legit starved-but-wants-to-play wedge keeps tripping.
            let wantsToPlay = wantsToPlayProvider?() ?? true
            // #35/#93 cold-startup: before the first frame lands a flat clock is pre-roll, not a wedge.
            let hasStarted = hasStartedRenderingProvider?() ?? true
            // AE#528: observed BEFORE the log line so `stuck=` names this poll and not the last one.
            let tripped = !isLive && wedgeDetector.observe(currentTarget: cacheTarget,
                                                           wantsToPlay: wantsToPlay,
                                                           renderedPosition: playbackPositionProvider?(),
                                                           hasStartedRendering: hasStarted)
            if !isLive, parked >= nextLogAt {
                nextLogAt += 10
                let suspendReason = !wantsToPlay ? "(consumer paused; wedge detection suspended)"
                    : !hasStarted ? "(pre-first-frame; wedge detection suspended)"
                    // AE#528: a park is not a stall. What decides is whether the consumer is still
                    // asking for segments, and stuck= is that number: 0 is a viewer scrubbing through
                    // resident content, a climbing one is a consumer that went quiet.
                    : wedgeDetector.secondsSinceTargetMoved == 0 ? "(consumer still fetching)"
                    // AE#649: quiet but rendering is a consumer playing out its forward buffer,
                    // and idle= (what the breaker counts) stays put while it does.
                    : wedgeDetector.lastPollRendered ? "(consumer quiet, still playing)"
                    : "(no playback progress)"
                EngineLog.emit(
                    "[HLSSegmentProducer] #65 backpressure PARK (\(context)) head=\(head) "
                    + "target=\(target) cacheTarget=\(cacheTarget) "
                    + "highStored=\(cache.highestStoredIndex) cached=\(cache.count) parked=\(parked)s "
                    + "stuck=\(wedgeDetector.secondsSinceTargetMoved)s "
                    + "idle=\(wedgeDetector.secondsWithoutProgress)s "
                    + suspendReason,
                    category: .session
                )
            }
            if tripped {
                markBackpressureWedgeBroken()
                EngineLog.emit(
                    "[HLSSegmentProducer] #65 backpressure WEDGE BROKEN (\(context)) head=\(head) "
                    + "target=\(target) cacheTarget=\(cacheTarget) parked=\(parked)s "
                    // AE#421: the line has to say which repair the wedge calls for, and that is
                    // decided by whether the consumer's own target is already on disk. Without it a
                    // report can show the wedge and the recovery but not whether re-anchoring the
                    // producer could have helped at all, which is exactly what had to be inferred
                    // from two field logs.
                    + "consumerTargetStored=\(cache.peekURL(index: cacheTarget) != nil ? "y" : "n") "
                    + "highStored=\(cache.highestStoredIndex) cached=\(cache.count)"
                    + (wedgeDetector.lastTripFast ? " (fast path: fetch target + rendered clock both frozen)" : "")
                    + "; exiting pump for host re-anchor on AVPlayer position",
                    category: .session
                )
                return false
            }
            if trickleSequential, let cadence = lastSequentialSegmentDuration,
               Self.sequentialParkTrickleDue(parkedSeconds: parked,
                                             cadenceSeconds: cadence,
                                             consumerRendering: wantsToPlay && hasStarted
                                                 && wedgeDetector.lastPollRendered) {
                if !loggedSequentialParkTrickle {
                    loggedSequentialParkTrickle = true
                    EngineLog.emit(
                        "[HLSSegmentProducer] AE#958 sequential park trickling (\(context)) head=\(head) "
                        + "target=\(target) cacheTarget=\(cacheTarget): consumer is playing behind the "
                        + "release target, releasing one segment per \(String(format: "%.2f", cadence))s "
                        + "so the EVENT playlist keeps growing",
                        category: .session
                    )
                }
                retunePumpQoS()
                return true
            }
        }
        return false
    }

    /// Live replacement for the advance-path backpressure park (#65). Live production is source-paced,
    /// so overproduction is bounded by the origin's real-time delivery; the only unbounded case is a
    /// consumer that stopped polling entirely, which this cap catches. Logs from the first cycle (the
    /// old live park was silent below 12 s, which is why consumer-facing 6-8 s freezes never showed a
    /// producer-side line). Returns true on release, false when stop was requested.
    ///
    /// What makes this safe against a held blocking reload is the HEIGHT of the cap, not the release
    /// path. A parked pump finalizes no segment, so `segments.count` stops growing, so the playlist
    /// window stops sliding and `notePlaylistBuild -> evictBelow` evicts nothing: while the park holds,
    /// the only thing that lowers `cache.count` is `pruneOutsideWindow` off a consumer segment GET
    /// (`declareTarget`), structurally the same release the #65 park waited on. The deadlock is out of
    /// reach only because reaching `liveResidentSegmentCap` takes a consumer that is already dead, and
    /// the engine's 12 s stall watchdogs reload the item (and thus issue a fresh GET) long before then.
    /// Lowering the cap toward the steady-state window would put that deadlock back within reach.
    /// AE#443: the resident count this pump refuses to pass. The session states it (window plus
    /// slack); the static floor only covers a session that cannot.
    private func liveResidentCap() -> Int {
        max(Self.liveResidentSegmentCap, liveResidentCapProvider?() ?? 0)
    }

    private func awaitLiveWindowHeadroom(head: Int) -> Bool {
        // Compute a possibly-expired cap before reconciling its retained history. This is the
        // same expiry handler as the cache timer, so delayed timer delivery cannot wedge this park.
        if cache.reconcileExpiredNativeLiveDVRRetention(headroomCap: liveResidentCap()) { return true }
        // #240: a parked pump is not using the link.
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }
        // AE#406: nor is it reading. Inline, the watchdog could not run here at all; on a timer it
        // must not count a park as starvation, or a consumer that stopped polling would be reported
        // as a source that stopped delivering. The window re-anchors when the park releases.
        noCutWatchdog?.setReading(false, at: Date())
        defer { noCutWatchdog?.setReading(true, at: Date()) }
        // AE#443: so the stall ladder can name the pump instead of the source.
        setLiveHeadroomParked(true)
        defer { setLiveHeadroomParked(false) }
        var parked = 0
        while !checkShouldStop() {
            // AE#443: re-read per second rather than latching the entry value. The window is sized
            // from the observed cadence and segment size, so it moves while a park holds, and a park
            // that outlived its own reason would keep the origin undrained for nothing.
            let cap = liveResidentCap()
            if cache.reconcileExpiredNativeLiveDVRRetention(headroomCap: cap) {
                EngineLog.emit(
                    "[HLSSegmentProducer] live headroom released head=\(head) after=\(parked)s "
                    + "resident=\(cache.count)",
                    category: .session
                )
                return true
            }
            if parked % 10 == 0 {
                EngineLog.emit(
                    "[HLSSegmentProducer] live headroom PARK head=\(head) resident=\(cache.count) "
                    + "cap=\(cap) parked=\(parked)s (playlist polls stopped?). AE#443: this pump is "
                    + "not reading while it is parked, so the origin is not being drained either; a "
                    + "single-connection live source dies behind a long park",
                    category: .session
                )
            }
            Thread.sleep(forTimeInterval: 1.0)
            parked += 1
        }
        return false
    }

    /// #207 disk park. The segment window is a sanity bound; the real bound on an opt-in whole-source
    /// prefetch is the session retention budget, which `pruneOutsideWindow` cannot enforce because it
    /// never evicts the hard window. Parks the pump while the race-ahead has filled that budget AND the
    /// consumer still has a safe lead, so the footprint tracks the budget instead of the source length.
    /// Carries no wedge breaker of its own: the park only ever holds with `PrefetchDiskBudget
    /// .minAheadSegments` of produced content ahead of the consumer, and the extras eviction that
    /// follows the advancing playhead releases it. That rests on the advance park having caught a
    /// consumer that stopped advancing first, so `detectWedge` (#369: the advance park was skipped
    /// because its release target sat beyond the sequential playlist's frontier) arms the same #65
    /// detector here. Its cadence matches: this loop polls once a second, like the advance park.
    /// Returns true on release, false when stop was requested.
    private func awaitPrefetchDiskBudgetRelease(head: Int, context: String,
                                                detectWedge: Bool = false) -> Bool {
        guard prefetchDiskBudgetBytes > 0 else { return true }
        if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
        // #240: same release as the backpressure park; a parked pump is not using the link.
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }
        var parked = 0
        var nextLogAt = Self.prefetchDiskParkLogThresholdSeconds
        // AE#528: same wakeup-is-not-a-second correction as the advance park; this loop's own doc
        // above claims a one second cadence and the headroom wait returns on every cache broadcast.
        var parkClock = ParkClock(nowNanos: DispatchTime.now().uptimeNanoseconds)
        var wedgeDetector = detectWedge && !isLive
            ? BackpressureWedgeDetector(
                breakThresholdSeconds: Self.backpressureWedgeBreakThresholdSeconds,
                fastBreakThresholdSeconds: Self.backpressureWedgeFastBreakThresholdSeconds,
                initialTarget: cache.targetIndex,
                initialRenderedPosition: playbackPositionProvider?())
            : nil
        while !checkShouldStop() {
            if cache.awaitPrefetchDiskHeadroom(head: head,
                                               budgetBytes: prefetchDiskBudgetBytes,
                                               timeout: 1.0) {
                if parked >= Self.prefetchDiskParkLogThresholdSeconds {
                    EngineLog.emit(
                        "[HLSSegmentProducer] #207 prefetch disk park released (\(context)) head=\(head) "
                        + "after=\(parked)s cacheTarget=\(cache.targetIndex) "
                        + "forward=\(cache.forwardBytes / (1 << 20)) MiB",
                        category: .session
                    )
                }
                return true
            }
            guard let parkedSeconds = parkClock.advance(nowNanos: DispatchTime.now().uptimeNanoseconds)
            else { continue }
            parked = parkedSeconds
            if parked >= nextLogAt {
                nextLogAt += 30
                EngineLog.emit(
                    "[HLSSegmentProducer] #207 prefetch disk PARK (\(context)) head=\(head) "
                    + "cacheTarget=\(cache.targetIndex) forward=\(cache.forwardBytes / (1 << 20)) MiB "
                    + "budget=\(prefetchDiskBudgetBytes / (1 << 20)) MiB parked=\(parked)s "
                    + "(opt-in prefetch full; resumes as playback advances)",
                    category: .session
                )
            }
            if wedgeDetector != nil,
               wedgeDetector!.observe(currentTarget: cache.targetIndex,
                                      wantsToPlay: wantsToPlayProvider?() ?? true,
                                      renderedPosition: playbackPositionProvider?(),
                                      hasStartedRendering: hasStartedRenderingProvider?() ?? true) {
                markBackpressureWedgeBroken()
                EngineLog.emit(
                    "[HLSSegmentProducer] #369 disk park WEDGE BROKEN (\(context)) head=\(head) "
                    + "cacheTarget=\(cache.targetIndex) parked=\(parked)s"
                    + (wedgeDetector!.lastTripFast ? " (fast path: fetch target + rendered clock both frozen)" : "")
                    + "; the advance park was skipped, so this park was the last hold. "
                    + "Exiting pump for host re-anchor on AVPlayer position",
                    category: .session
                )
                return false
            }
        }
        return false
    }

    private func markBackpressureWedgeBroken() {
        stateLock.lock()
        _backpressureWedgeBroken = true
        stateLock.unlock()
    }

    private func isBackpressureWedgeBroken() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _backpressureWedgeBroken
    }

    /// Allocate the session's mp4 muxer. `reconstructedVideoConfig` overrides the probed codecpar with
    /// dimensions+extradata parsed from in-band SPS/PPS. Two orthogonal flags (#133 follow-up split the old
    /// single `isProgramSwitchReinit`):
    /// - `versionedInit`: capture the init segment as a versioned EXT-X-MAP (a mid-session avcC change: SSAI ad
    ///   creative OR a same-PID in-band SPS/PPS change). false = the primary init (session start or a #133 live
    ///   join whose probe left codecpar at 0x0).
    /// - `isAdCreative`: drop the program's DV/color overrides because the new content carries its own signaling.
    ///   True only for an SSAI ad creative on a new PID; a same-PID parameter-set change stays in the same program
    ///   and KEEPS the overrides (an HDR-live encoder restart must not lose its color signaling).
    private func allocateMuxer(initialSegmentIndex: Int,
                               reconstructedVideoConfig: ReconstructedVideoConfig? = nil,
                               versionedInit: Bool = false,
                               isAdCreative: Bool = false,
                               reason: String = "") -> MP4SegmentMuxer? {
        // #93 residual: the FIRST alloc of a producer (its base segment) must not gate on the
        // consumer's fetch high water. An anchored initial producer (resume start) runs before ANY
        // segment fetch exists, because AVPlayer is still waiting on init.mp4, which is captured by
        // exactly this alloc; the park starved the map request into a fatal -12889. Producing the
        // base segment is never overproduction: the consumer requested it (fetch-triggered restart)
        // or is about to (anchored start). seg0 sessions are unaffected (their target is negative
        // and releases immediately).
        // Live never parks on the fetch high-water (see awaitLiveWindowHeadroom); an SSAI
        // versioned-init re-alloc mid-live must not re-enter the park either.
        if initialSegmentIndex != baseIndex, !isLive {
            let backpressureTarget = initialSegmentIndex - bufferAheadSegments
            if !awaitBackpressureRelease(target: backpressureTarget, head: initialSegmentIndex, context: "alloc") { return nil }
        }
        if checkShouldStop() { return nil }

        var adPar: UnsafeMutablePointer<AVCodecParameters>?
        defer { if adPar != nil { avcodec_parameters_free(&adPar) } }
        let videoCodecpar: UnsafePointer<AVCodecParameters>
        if let reconstructedVideoConfig {
            guard let par = avcodec_parameters_alloc() else { return nil }
            par.pointee.codec_type = AVMEDIA_TYPE_VIDEO
            par.pointee.codec_id = reconstructedVideoConfig.codec
            par.pointee.width = reconstructedVideoConfig.width
            par.pointee.height = reconstructedVideoConfig.height
            let ed = reconstructedVideoConfig.extradata
            let pad = Int(AV_INPUT_BUFFER_PADDING_SIZE)
            if let raw = av_malloc(ed.count + pad) {
                let bytes = raw.assumingMemoryBound(to: UInt8.self)
                ed.withUnsafeBytes { _ = memcpy(bytes, $0.baseAddress, ed.count) }
                memset(bytes + ed.count, 0, pad)
                par.pointee.extradata = bytes
                par.pointee.extradata_size = Int32(ed.count)
            }
            adPar = par
            videoCodecpar = UnsafePointer(par)
        } else {
            videoCodecpar = videoConfig.codecpar
        }

        // AE#1269: a track rebuilt in another codec than the source's carries none of the programme's
        // signaling either, whatever asked for the rotation (a codec change, a later SPS change in that
        // codec, a reopen that joined on it): the route's overrides describe the codec that is gone.
        let sourceCodec = videoConfig.codecpar.pointee.codec_id
        let dropsProgramSignaling = isAdCreative
            || (reconstructedVideoConfig.map { $0.codec != sourceCodec } ?? false)
        let muxerVideo = MP4SegmentMuxer.VideoConfig(
            codecpar: videoCodecpar,
            timeBase: frameGrid?.outputTimeBase ?? videoConfig.timeBase,
            codecTagOverride: Self.videoCodecTag(sourceOverride: videoConfig.codecTagOverride,
                                                 reconstructedCodec: reconstructedVideoConfig?.codec,
                                                 dropsProgramSignaling: dropsProgramSignaling),
            // Ad creative carries its own signaling; don't force the program's overrides onto it. A same-PID
            // parameter-set change is still the same program, so it keeps them (isAdCreative false).
            doviConfig: dropsProgramSignaling ? .keep : videoConfig.doviConfig,
            colorOverride: dropsProgramSignaling ? nil : videoConfig.colorOverride,
            extradataOverride: dropsProgramSignaling ? nil : videoConfig.extradataOverride,
            convertsAnnexBSamples: dropsProgramSignaling ? false : videoConfig.convertsAnnexBSamples,
            nalFramingLatch: dropsProgramSignaling ? nil : videoConfig.nalFramingLatch,
            stereo: dropsProgramSignaling ? nil : videoConfig.stereo,
            // A reconstructed init (live only: SSAI, a #133 join, a same-PID SPS change) has no colour or
            // crop to gate on, so it never declares one; the engine passes no area to a live session anyway.
            declaredPictureArea: reconstructedVideoConfig != nil ? nil : videoConfig.declaredPictureArea
        )
        let muxerAudio: MP4SegmentMuxer.AudioConfig? = audioConfig.map { a in
            MP4SegmentMuxer.AudioConfig(codecpar: a.codecpar, timeBase: a.inputTimeBase,
                                        soundSampleEntryOverride: a.bridge?.soundSampleEntryOverride, language: a.language,
                                        statesAACPriming: a.bridge == nil && a.statesAACPriming)
        }

        // Progressive delivery wakes its reader on each staging write instead of letting it poll.
        let stagingGrowthReport: (@Sendable () -> Void)?
        if servesProgressively {
            stagingGrowthReport = { [cache] in cache.noteStagingGrew() }
        } else {
            stagingGrowthReport = nil
        }
        do {
            // #15: subtitles ship as a separate WebVTT rendition (HLSLocalServer), NOT muxed into the A/V
            // fMP4. In-band timed text is non-conformant for HLS and fails the AVPlayer open (RFC 8216 §3.1,
            // empirically -11829/-12848). The muxer carries no subtitle streams; the cue stores feed the WebVTT.
            let muxer = try MP4SegmentMuxer(
                initialSegmentIndex: initialSegmentIndex,
                sessionDir: cache.sessionDir,
                video: muxerVideo,
                audio: muxerAudio,
                // Cap the muxer's in-RAM interleaver at ~2 segments so a long/degenerate segment or an
                // audio stream that decodes to nothing can't buffer the whole span and fill the disk (#64).
                // Floored at 8s (the historical 2 x 4s value): a sub-second fastZap cut target (AE#195)
                // must not shrink the cap below typical TS A/V interleave skew.
                maxBufferedFragmentSeconds: servesProgressively
                    ? Self.progressiveFragmentSeconds : max(8.0, 2 * targetSegmentDurationSeconds),
                // AE#222 + mid-session rotation: the last frame a muxer accepted, or the host's
                // construction-time prime while no muxer has accepted one yet.
                audioMoovPrimeFrame: audioMoovPrimeFrame,
                audioDelaySeconds: audioDelaySeconds,
                onStorageExhausted: { [cache] in cache.noteStorageExhausted() },
                admitStagingBytes: { [weak self, cache] path, bytes in
                    cache.stagingWriteAdmission(path: path, bytes: bytes, waitForConsumer: true,
                        shouldStop: { [weak self] in self?.checkShouldStop() ?? true })
                },
                discardStaging: { [cache] path in cache.discardStagingReservation(path: path) },
                onStagingBytesWritten: stagingGrowthReport,
                onInitCaptured: { [weak self] initBytes in
                    guard let self = self else { return }
                    if versionedInit {
                        self.cache.addInitVersion(initBytes, fromSegment: initialSegmentIndex)
                        EngineLog.emit(
                            "[HLSSegmentProducer] versioned init captured for seg-\(initialSegmentIndex) "
                            + "(\(initBytes.count) B, \(reason))",
                            category: .session
                        )
                    } else if !self.initCaptured {
                        self.initCaptured = true
                        self.cache.setInit(initBytes)
                        EngineLog.emit(
                            "[HLSSegmentProducer] init.mp4 captured (\(initBytes.count) B)",
                            category: .session
                        )
                    }
                }
            )
            // Write through installMuxer: telemetry getters read currentMuxer under stateLock, and the
            // outgoing muxer's totals have to be folded before the reference goes.
            self.installMuxer(muxer)
            self.currentMuxerSegmentIndex = initialSegmentIndex
            self.segmentFrameTimes = nil
            self.noteSegmentInProgress(initialSegmentIndex, muxer: muxer)
            // Every allocation is primed with the last accepted frame, so its sample entry already
            // carries the newest layout.
            self.currentMuxerVideoSource = (reconstructedVideoConfig, isAdCreative)
            self.adoptMuxerVideoCodec(reconstructedVideoConfig?.codec ?? sourceCodec)
            self.muxerAudioLayout = audioMoovPrimeFrame.flatMap { AC3FrameLayout(packet: $0) }
            self.audioLayoutGate.reset()
            self.pendingAudioLayoutReinit = false
            return muxer
        } catch {
            EngineLog.emit(
                "[HLSSegmentProducer] muxer alloc for seg-\(initialSegmentIndex) failed: \(error)",
                category: .session
            )
            return nil
        }
    }

    private func advanceMuxer(to newIdx: Int) -> MP4SegmentMuxer? {
        guard let muxer = currentMuxer else { return nil }
        // Audit SEG-5: an abandoned pump whose blocked read returns after stop() gets a packet from
        // the NEW producer's position. Cutting on it would adopt this pump's partial segment under
        // its full index; the teardown rule decides what happens to the in-flight segment instead.
        if checkShouldStop() { return nil }
        // AE#962: a video packet held for its successor's dts goes out with the segment it was routed
        // to. After the last video packet of a title nothing but audio follows, so the successor never
        // comes, and the EOF flush put the final picture into the last segment of an audio-only tail,
        // a minute of item time after it; a session joining that tail placed its whole item by that
        // one sample. Its duration falls back to one frame, as the EOF flush's always did. A video
        // packet that opens a later segment itself is routed past this muxer and stays held.
        if !isLive, let pending = pendingVideoPkt, pendingVideoSegIndex <= currentMuxerSegmentIndex {
            pendingVideoPkt = nil
            if (pending.pointee.flags & AV_PKT_FLAG_KEY) != 0,
               firstSyncItemPtsBySegment[currentMuxerSegmentIndex] == nil {
                firstSyncItemPtsBySegment[currentMuxerSegmentIndex] =
                    planBoundaryAxis.timestamp(dts: pending.pointee.dts, pts: pending.pointee.pts)
            }
            finalizeAndWriteVideo(pending, nextDts: nil, muxer: muxer, sourceMetadata: pendingVideoMetadata)
            bumpPacketsWritten()
        }
        switch muxer.cutFragmentForNextSegment(newIdx) {
        case .completed(let path, let bytesWritten):
            EngineLog.emit(
                "[HLSSegmentProducer] seg-\(currentMuxerSegmentIndex).m4s captured (\(bytesWritten) B)",
                category: .session, level: .verbose
            )
            cache.adopt(index: currentMuxerSegmentIndex,
                        stagingPath: path,
                        byteCount: bytesWritten,
                        videoReach: takeVideoReach(forSegmentIndex: currentMuxerSegmentIndex),
                        lineage: takeLineage(from: muxer))
            // AE#286: per-epoch head. cache.highestStoredIndex is monotonic across restarts and would
            // credit this pump with the previous epoch's production.
            pumpEpochHighestStored = max(pumpEpochHighestStored, currentMuxerSegmentIndex)
            epochHeadLock.lock()
            _epochHighestCaptured = pumpEpochHighestStored
            epochHeadLock.unlock()
            if isLive {
                let tb = muxer.muxerAudioTimeBase
                let tick = tb.den > 0 ? Double(tb.num) / Double(tb.den) : 0
                liveSegmentSoundByIndex.updateValue(
                    muxer.takeSegmentSoundSpan().map { (Double($0.first) * tick, Double($0.last) * tick) },
                    forKey: currentMuxerSegmentIndex)
                reportLiveSegmentFinalized(index: currentMuxerSegmentIndex,
                                           nextIndex: newIdx)
            } else if onSequentialSegmentFinalized != nil {
                reportSequentialSegmentFinalized(index: currentMuxerSegmentIndex, isFinal: false)
            }
            // Cut succeeded but muxer failed to open the next staging fd: silently discards every subsequent byte.
            if muxer.isWedged {
                EngineLog.emit(
                    "[HLSSegmentProducer] muxer wedged after seg-\(currentMuxerSegmentIndex) cut "
                    + "(next staging fd open failed), ending pump",
                    category: .session
                )
                return nil
            }
        case .deferredAwaitingAudioSampleEntry:
            // AE#222: not a failure. moov cannot carry dec3/dac3/dmlp until one audio packet has been muxed,
            // and this source's first segment has none (its audio blocks sit behind seconds of video in file
            // order). Nothing was written, so the pump exits to let the host rebuild with a prime frame; the
            // scan for that frame happens on the way out.
            cutDeferredAwaitingAudioSampleEntry = true
            // AE#396: the two ways to arrive here are not the same defect and must not read the same.
            // Stream-copy audio is missing a SOURCE packet, which the prime scan goes looking for. A
            // bridged session's muxed frames come from the encoder, so there is nothing in the source
            // to scan for and `scanForAudioMoovPrimeFrame` returns without looking: announcing a scan
            // there described an action that never happened, on the one path where the interesting
            // question ("why has the bridge emitted nothing?") had no line at all.
            if let bridge = audioConfig?.bridge {
                EngineLog.emit(
                    "[HLSSegmentProducer] AE#396 seg-\(currentMuxerSegmentIndex).m4s cut deferred: the "
                    + "audio sample entry is built from a BRIDGED packet and the bridge has muxed none. "
                    + "Bridge: \(bridge.feedStats.summary)",
                    category: .session
                )
            } else {
                EngineLog.emit(
                    "[HLSSegmentProducer] AE#222 seg-\(currentMuxerSegmentIndex).m4s cut deferred: audio sample "
                    + "entry needs a parsed packet and none has been muxed; scanning forward for a prime frame",
                    category: .session
                )
            }
            return nil
        case .failed:
            // Failed cut: muxer has no open staging fd, every byte is silently discarded. Fatal.
            abandonSegmentInProgress(currentMuxerSegmentIndex)
            EngineLog.emit(
                "[HLSSegmentProducer] seg-\(currentMuxerSegmentIndex).m4s cut FAILED; "
                + "muxer is wedged, ending pump",
                category: .session
            )
            return nil
        }
        // #358: the cut jumped over plan indices, so no keyframe reached their boundaries and no
        // segment will ever open there. The VOD playlist still offers them, which is what turns the
        // gap into a consumer that waits forever, so record them for the wedge handler.
        if !isLive, newIdx > currentMuxerSegmentIndex + 1 {
            let folded = (currentMuxerSegmentIndex + 1)..<newIdx
            cache.noteFolded(folded)
            if folded.count > SegmentCache.maxFoldRunLength {
                // #369: a leap this wide is not a long GOP, a timeline jump escaped the rebase.
                EngineLog.emit(
                    "[HLSSegmentProducer] #369 cut leap of \(folded.count) plan indices "
                    + "(discontinuity-scale; a timeline jump escaped the rebase)",
                    category: .session
                )
            }
            EngineLog.emit(
                "[HLSSegmentProducer] #358 plan indices \(folded.lowerBound)...\(folded.upperBound - 1) "
                + "folded into seg-\(newIdx) (no IRAP reached their boundary)",
                category: .session
            )
        }
        currentMuxerSegmentIndex = newIdx
        noteSegmentInProgress(newIdx, muxer: muxer)
        if isLive {
            // Live is source-paced: the pump only runs ahead of real time while draining the join
            // backlog, and the sliding window (notePlaylistBuild -> evictBelow) bounds resident
            // segments. Parking on the consumer's fetch high-water here deadlocked against a held
            // LL-HLS blocking reload (the hold starves the segment GET that would release the park)
            // and pushed TCP backpressure onto the single-connection origin whenever the join
            // backlog exceeded bufferAheadSegments.
            if !awaitLiveWindowHeadroom(head: newIdx) { return nil }
        } else {
            // AE#1109: a restart below a band the cache already holds stops at the band. Without
            // this the forward park never holds a whole-source prefetch (its target sits thousands
            // of segments below the head), so the pump cut the rest of the title again.
            if onSequentialSegmentFinalized == nil, !awaitResidentRunHandover(head: newIdx) { return nil }
            let backpressureTarget = newIdx - bufferAheadSegments
            let parkSkipped = onSequentialSegmentFinalized != nil
                && Self.sequentialParkWouldSelfDeadlock(target: backpressureTarget,
                                                        highestAdvertised: seqHighestAdvertisedIndex)
            if parkSkipped {
                // #369: skip the self-deadlocking park; the disk budget below stays the resource
                // bound, and normal parking resumes as soon as the frontier catches back up.
                if !loggedSequentialParkSkip {
                    loggedSequentialParkSkip = true
                    EngineLog.emit(
                        "[HLSSegmentProducer] #369 backpressure park skipped: "
                        + "target=\(backpressureTarget) is beyond the advertisable "
                        + "frontier=\(seqHighestAdvertisedIndex); the frontier only advances "
                        + "while this pump runs",
                        category: .session
                    )
                }
            } else if !awaitBackpressureRelease(target: backpressureTarget, head: newIdx, context: "advance",
                                                trickleSequential: onSequentialSegmentFinalized != nil) {
                return nil
            }
            // #369 follow-up: a skipped advance park hands the only remaining hold to the disk park,
            // whose "no wedge breaker needed" rests on the advance park having caught a frozen
            // consumer first. Carry the detector across, or the pump races to the budget and then
            // parks there forever on a consumer that will never move again.
            if !awaitPrefetchDiskBudgetRelease(head: newIdx, context: "advance",
                                               detectWedge: parkSkipped) { return nil }
        }
        if checkShouldStop() { return nil }

        return muxer
    }

    /// AE#1109: the axis this producer writes on, once its gate has opened.
    private var writtenAxis: SegmentLineage.Axis? {
        guard videoShiftPts != Int64.min else { return nil }
        return SegmentLineage.Axis(videoShiftPts: videoShiftPts, audioShiftPts: audioShiftPts,
                                   audioDelaySeconds: audioDelaySeconds)
    }

    /// AE#1109: the lineage of the segment being adopted. The first one this producer adopts opened
    /// its epoch.
    private func takeLineage(from muxer: MP4SegmentMuxer) -> SegmentLineage? {
        let opensEpoch = !adoptedFirstSegment
        adoptedFirstSegment = true
        let contested = frameGrid?.bandWasContested(segment: currentMuxerSegmentIndex) ?? false
        let frameTimes = segmentFrameTimes
        segmentFrameTimes = nil
        return writtenAxis.map {
            SegmentLineage(axis: $0, opensEpoch: opensEpoch, gridContested: contested,
                           heldStartOffsetSeconds: muxer.lastCutHeldStartOffsetSeconds,
                           openingVideoSeconds: muxer.lastCutOpeningVideoSeconds, frameTimes: frameTimes)
        }
    }

    /// AE#1109: how far a kept run has to reach past the pump's head before the pump stops in front
    /// of it. The consumer reaching its end asks for an index the provider restarts at, and AVPlayer
    /// asks a few segments ahead of what it plays, so a run this deep hands that restart a full
    /// cushion. The provider's forward-wait window, the same measure.
    static let residentRunMinimumDepth = VideoSegmentProvider.forwardWaitWindow

    /// AE#1109: whether a run of kept segments from `head` through `frontier` lets the pump stop in
    /// front of it. A run that reaches the last plan index leaves nothing to produce at any depth.
    static func residentRunHoldsPump(head: Int, frontier: Int, lastIndex: Int,
                                     minimumDepth: Int = residentRunMinimumDepth) -> Bool {
        guard frontier >= head else { return false }
        return frontier >= lastIndex || frontier - head >= minimumDepth
    }

    /// AE#1109: whether a parked pump goes back to cutting, given the first gap in the minimum depth
    /// behind its head (nil while that stretch still holds). Only for a gap the consumer has not
    /// reached: the provider waits on the active producer for an index that close to its base instead
    /// of restarting, so nobody else would fill it. A gap behind the consumer is an eviction behind
    /// the playhead, and cutting there would pull the band through the pump a second time, one
    /// segment per eviction. A gap further on is the provider's restart.
    static func residentRunParkReleases(consumerTarget: Int, firstGap: Int?) -> Bool {
        guard let firstGap else { return false }
        return firstGap > consumerTarget
    }

    /// AE#1109: parks the pump while the segments from `head` on are already resident, written on
    /// this producer's axis by an earlier producer. Returns true to go on cutting, false when the
    /// pump was asked to stop.
    ///
    /// While this producer is installed nothing else writes segments, so the run only changes by
    /// eviction: the full walk runs once, and the recheck after each wake only looks a minimum depth
    /// ahead. A segment that ends the run without qualifying is evicted, so the consumer misses there
    /// and the provider restarts a producer at it.
    private func awaitResidentRunHandover(head: Int) -> Bool {
        // AE#1273: while this producer's band sits on a slot a continuous producer may not have taken,
        // its next segment is not interchangeable with an earlier producer's either.
        guard let axis = writtenAxis, !(frameGrid?.bandWasContested(segment: head - 1) ?? false),
              let run = cache.keepableResidentRun(from: head, axis: axis)
        else { return true }
        let lastIndex = baseIndex + max(0, segmentBoundaries.count - 2)
        guard Self.residentRunHoldsPump(head: head, frontier: run.frontier, lastIndex: lastIndex)
        else { return true }
        // Refused when the consumer already asked for the breaker (it has those bytes either way) or
        // when it is gone already.
        let dropped = run.breaker.map { cache.dropForRecut(index: $0) } ?? false
        let parkedSince = DispatchTime.now().uptimeNanoseconds
        // #240: a parked pump is not using the link.
        sideReaderLinkGate?.videoFetchEnded()
        defer { sideReaderLinkGate?.videoFetchBegan() }
        if pumpQoSCurrent == QOS_CLASS_UTILITY { pumpRelaxationRate.reset() }
        EngineLog.emit(
            "[HLSSegmentProducer] AE#1109 seg-\(head)...seg-\(run.frontier) are resident, written on "
            + "this producer's axis by an earlier one; parking instead of cutting them again "
            + "(last plan index \(lastIndex), cacheTarget=\(cache.targetIndex)"
            + (run.breaker.map { ", seg-\($0) after it was written another way and "
                + (dropped ? "is evicted" : "was not evicted (already asked for, or gone)") } ?? "")
            + ")",
            category: .session
        )
        let recheckLimit = head + Self.residentRunMinimumDepth
        while !checkShouldStop() {
            cache.awaitChange(timeout: 1.0)
            let window = cache.keepableResidentRun(from: head, axis: axis, through: recheckLimit)
            let holds = window.map {
                Self.residentRunHoldsPump(head: head, frontier: $0.frontier, lastIndex: lastIndex)
            } ?? false
            let firstGap = holds ? nil : (window.map { $0.frontier + 1 } ?? head)
            let consumerTarget = cache.targetIndex
            if Self.residentRunParkReleases(consumerTarget: consumerTarget, firstGap: firstGap) {
                let seconds = Double(DispatchTime.now().uptimeNanoseconds - parkedSince) / 1e9
                EngineLog.emit(
                    "[HLSSegmentProducer] AE#1109 resident run at seg-\(head) has a gap at "
                    + "seg-\(firstGap ?? head) after \(String(format: "%.1f", seconds))s, ahead of the "
                    + "consumer (cacheTarget=\(consumerTarget)); cutting from the head",
                    category: .session
                )
                return true
            }
        }
        return false
    }

    /// Sequential-VOD duration became known (next segment's start recorded at the ledger).
    /// Reports immediately when the segment is already captured; otherwise parks until the
    /// capture side arrives.
    private func noteSequentialDurationKnown(index: Int, duration: Double) {
        if duration > 0 { lastSequentialSegmentDuration = duration }
        if seqCapturedAwaitingDuration.remove(index) != nil {
            emitSequentialReport(index: index, duration: duration)
        } else {
            seqDurationAwaitingCapture[index] = duration
        }
    }

    /// Sequential-VOD capture side of the pairing. `isFinal` (EOF finalize) reports with the cut
    /// target when no next ledger entry will ever supply the real duration - one estimated tail
    /// EXTINF beats a playlist that never completes.
    private func reportSequentialSegmentFinalized(index: Int, isFinal: Bool) {
        if let dur = seqDurationAwaitingCapture.removeValue(forKey: index) {
            emitSequentialReport(index: index, duration: dur)
        } else if isFinal {
            let dur: Double
            if let start = vodSegmentStartByIndex[index], lastMuxedItemAxisSeconds > start {
                dur = lastMuxedItemAxisSeconds - start
            } else {
                dur = targetSegmentDurationSeconds
            }
            emitSequentialReport(index: index, duration: dur)
        } else {
            seqCapturedAwaitingDuration.insert(index)
        }
    }

    /// Newest item-axis video segment start muxed (seconds); floors the final segment's EXTINF
    /// estimate at EOF. Pump-thread only.
    private var lastMuxedItemAxisSeconds: Double = 0

    private func reportLiveSegmentFinalized(index: Int, nextIndex: Int?) {
        guard let startSeconds = liveSegmentStartByIndex[index] else {
            liveSegmentSoundByIndex.removeValue(forKey: index)
            EngineLog.emit(
                "[HLSSegmentProducer] live finalize: no recorded start for seg-\(index); skipping append",
                category: .session
            )
            return
        }
        let duration: Double
        if let nextIndex = nextIndex, let nextStart = liveSegmentStartByIndex[nextIndex] {
            let d = nextStart - startSeconds
            duration = d > 0 ? d : targetSegmentDurationSeconds
        } else {
            duration = targetSegmentDurationSeconds
        }
        let discontinuous = liveSegmentDiscontinuousByIndex[index] ?? false
        let sound = liveSegmentSoundByIndex.removeValue(forKey: index)
        liveSegmentStartByIndex.removeValue(forKey: index)
        liveSegmentDiscontinuousByIndex.removeValue(forKey: index)
        stampLiveSegmentFinalize()
        EngineLog.emit(
            "[HLSSegmentProducer] live seg-\(index) finalized: start=\(String(format: "%.3f", startSeconds))s "
            + "dur=\(String(format: "%.3f", duration))s"
            + (sound.map { $0.map { String(format: " sound=%.3f..%.3fs", $0.first, $0.last) } ?? " sound=none" } ?? "")
            + (discontinuous ? " [DISCONTINUITY]" : ""),
            category: .session
        )
        if let span = sound ?? nil { onLiveSegmentSound?(index, span.first, span.last) }
        onLiveSegmentFinalized?(index, duration, startSeconds, discontinuous)
    }

    /// AE#412: what the segment finalized at `index` offers a cold arrival, as an offset from its
    /// ADVERTISED start, so the answer carries no axis with it. Consumes the recording.
    ///
    /// nil means "no claim", which is exactly today's behaviour: live (its playlist only ever offers
    /// what was finalized), an unresolved video time base, or an index outside this epoch's plan.
    /// `.none` is a claim, and a load-bearing one: audio opened a boundary the cutter folded, so the
    /// segment carries no random-access point at all and nothing in it can start a decode run.
    private func takeVideoReach(forSegmentIndex index: Int) -> SegmentCache.VideoReach? {
        let syncPts = firstSyncItemPtsBySegment.removeValue(forKey: index)
        firstSyncItemPtsBySegment = firstSyncItemPtsBySegment.filter { $0.key > index }
        guard !isLive, sourceVideoTbSeconds > 0 else { return nil }
        let localI = index - baseIndex
        guard localI >= 0, localI < segmentBoundaries.count else { return nil }
        guard let syncPts, syncPts != Int64.min else {
            EngineLog.emit(
                "[HLSSegmentProducer] #412 seg-\(index) carries no random-access point "
                + "(advertised \(String(format: "%.3f", Double(segmentBoundaries[localI]) * sourceVideoTbSeconds))s); "
                + "a cold arrival cannot start a decode run in it",
                category: .session
            )
            return SegmentCache.VideoReach.none
        }
        let shiftTicks = videoShiftPts == Int64.min ? 0 : videoShiftPts
        let syncSourcePts = syncPts &+ shiftTicks
        let offset = Double(syncSourcePts &- segmentBoundaries[localI]) * sourceVideoTbSeconds
        if offset > 0 {
            EngineLog.emit(
                "[HLSSegmentProducer] #412 seg-\(index) opens \(String(format: "%.3f", offset))s "
                + "below its first random-access point; a cold arrival below that lands late",
                category: .session, level: .verbose
            )
        }
        return .syncAt(offsetSeconds: offset)
    }

    /// Progressive delivery is VOD only: live keeps its own window and blocking-reload contracts.
    private var servesProgressively: Bool { !isLive && servesSegmentsProgressively }

    private func noteSegmentInProgress(_ index: Int, muxer: MP4SegmentMuxer) {
        guard servesProgressively else { return }
        cache.beginInProgress(index: index, stagingPath: muxer.stagingURL)
    }

    private func abandonSegmentInProgress(_ index: Int) {
        guard servesProgressively, index != .min else { return }
        cache.abandonInProgress(index: index)
    }

    private func finalizeSessionMuxerAndAdopt() {
        guard let muxer = currentMuxer else { return }
        let idx = currentMuxerSegmentIndex
        if let result = muxer.finalize() {
            EngineLog.emit(
                "[HLSSegmentProducer] seg-\(idx).m4s captured (\(result.bytesWritten) B)",
                category: .session, level: .verbose
            )
            cache.adopt(index: idx, stagingPath: result.path,
                        byteCount: result.bytesWritten,
                        videoReach: takeVideoReach(forSegmentIndex: idx),
                        lineage: takeLineage(from: muxer))
            if isLive {
                reportLiveSegmentFinalized(index: idx, nextIndex: nil)
            } else if onSequentialSegmentFinalized != nil {
                reportSequentialSegmentFinalized(index: idx, isFinal: true)
            }
        } else {
            abandonSegmentInProgress(idx)
            EngineLog.emit(
                "[HLSSegmentProducer] seg-\(idx).m4s final finalize failed; not adopted",
                category: .session
            )
        }
        installMuxer(nil)
        currentMuxerSegmentIndex = .min
    }

    /// Finalize the muxer to release its context and staging file, but throw the partial segment
    /// away instead of adopting it into the cache (see `shouldAdoptTeardownSegment`).
    private func discardSessionMuxer() {
        guard let muxer = currentMuxer else { return }
        let idx = currentMuxerSegmentIndex
        // The partial segment is not adopted; a reader draining it is told before the file goes.
        abandonSegmentInProgress(idx)
        if let result = muxer.finalize() {
            try? FileManager.default.removeItem(at: result.path)
            EngineLog.emit(
                "[HLSSegmentProducer] seg-\(idx).m4s partial at teardown (\(result.bytesWritten) B) discarded, not adopted",
                category: .session
            )
        }
        installMuxer(nil)
        currentMuxerSegmentIndex = .min
    }

    deinit {
        // Backstop for a pump that never exited normally; without an exit reason, a VOD in-flight
        // segment is partial by definition, so only live may adopt here.
        if currentMuxer != nil {
            if isLive {
                finalizeSessionMuxerAndAdopt()
            } else {
                discardSessionMuxer()
            }
        }
    }

    // MARK: - Public API

    /// AE#1095: runs on the pump thread before its first read. Set before `start()`. A session that
    /// adopted parked segments positions the demuxer here, because on a file without an index that
    /// seek is a linear scan (6.5 s on a 2 MB/s origin), and the load does not need to wait for it
    /// while its first segments are already on disk.
    var positionBeforeFirstRead: (@Sendable () -> Void)?

    /// AE#1319: keep each segment's frame times with its bytes. Set before `start()`, on a session that
    /// can park, whether or not an observer is installed: the one that reads them may only be installed
    /// for the session that adopts.
    var keepsSegmentFrameTimes = false
    /// The frame times of the segment being written, while `keepsSegmentFrameTimes`. Pump thread only.
    private var segmentFrameTimes: SegmentFrameTimes?

    /// AE#1319: set before `start()` on every producer of a session that adopted parked segments. No
    /// producer of it muxes their frames, so each reports the times kept with the resident segments
    /// before its first read. Every one and not only the first, because a restart's higher epoch retires
    /// what the one before it reported.
    var reportsResidentFrameTimes = false

    private func reportResidentFrameTimes() {
        for (index, times) in cache.residentFrameTimes() {
            if checkShouldStop() { return }
            // Resolved per segment, so a teardown that detaches the observer ends the replay.
            guard let observer = nativeVideoFrameTimeObserverProvider?() else { return }
            times.report(segmentIndex: index, epoch: epoch, to: observer)
        }
    }

    func start() {
        assert(!isLive || onLiveSegmentFinalized != nil,
               "a live producer started without its provider reports cuts segments no playlist lists (audit HLS-101)")
        stateLock.lock()
        guard !pumpStarted else { stateLock.unlock(); return }
        pumpStarted = true
        stateLock.unlock()

        if isLive, !sourceAnnouncesDiscontinuities, sideAudioDemuxer == nil, audioConfig != nil {
            // They stay readable, so the audio can move to one of them when the bound stream is absent behind a
            // clock step. An ingest announces its ads, and their sound is on a stream the demuxer adds.
            audioStreamsAtStart = Set(demuxer.audioTrackInfos().map { Int32($0.id) })
            demuxer.discardAllStreamsExcept(streamsKeptAtOpen.union(audioStreamsAtStart))
            (audioBoundDelivered, audioBoundBehindClockStep) = chosenAudio.carried
        }

        // AE#286: a thread we own rather than a dispatch queue, because the pump's urgency changes
        // within one long-running block and a queue's QoS is fixed at creation.
        let thread = Thread { [weak self] in
            self?.runPumpLoop()
        }
        thread.name = "AetherEngine.HLSSegmentProducer.pump"
        thread.stackSize = 1 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// AE#286: match the pump's QoS to whether anything is waiting on it. Called at segment
    /// boundaries and after a backpressure park, both cheap and both points where the answer can
    /// have changed. VOD only: live production is source-paced and the LL-HLS blocking reload holds
    /// an AVPlayer request open on the very next segment, so live is latency-critical throughout.
    private func retunePumpQoS() {
        guard !isLive, !pumpUnwinding else { return }
        let target = cache.targetIndex
        let lead = pumpEpochHighestStored >= 0 ? String(pumpEpochHighestStored - target) : "n/a"
        // A consumer that has fetched has still not necessarily started rendering: AVPlayer keeps
        // filling its startup buffer after the first segment, and demoting there cost 80 ms of
        // time-to-first-frame under load with the forward buffer already 9 segments deep.
        let relaxed = !pumpRelaxationRefused && Self.pumpMayRelax(
            hasStartedRendering: hasStartedRenderingProvider?() ?? true,
            targetIndex: target,
            epochHighestStored: pumpEpochHighestStored,
            relaxedLeadSegments: pumpRelaxedLeadSegments
        )
        let desired: qos_class_t = relaxed ? QOS_CLASS_UTILITY : QOS_CLASS_USER_INITIATED
        guard desired != pumpQoSCurrent else { return }
        pumpQoSCurrent = desired
        pumpRelaxationRate.suspend()
        pthread_set_qos_class_self_np(desired, 0)
        // Read the class back: a thread that was opted out of the QoS system silently keeps the old
        // one, and then the whole mechanism is a no-op that still looks configured.
        EngineLog.emit(
            "[HLSSegmentProducer] pump qos -> \(QoSClass.name(desired)) "
            + "(now=\(QoSClass.name(qos_class_self())) epochHead=\(pumpEpochHighestStored) "
            + "target=\(target) lead=\(lead))",
            category: .session
        )
    }

    /// AE#850: while relaxed, compare the content this pump demuxes against wall time, and stop
    /// relaxing for the rest of the session once `.utility` has proved slower than real time. The
    /// demux position stands for production because the bridge and the muxer run on this thread (the
    /// APAC encode queue inherits its class), so a pump that demuxes slowly produces slowly.
    private func measurePumpRelaxationRate(nowNanos: UInt64, dts: Int64) {
        guard !isLive, !pumpRelaxationRefused, pumpQoSCurrent == QOS_CLASS_UTILITY,
              dts != Int64.min, sourceVideoTbSeconds > 0 else { return }
        let wall = Double(nowNanos) / 1e9
        let content = Double(dts) * sourceVideoTbSeconds
        guard let rate = pumpRelaxationRate.observe(wallSeconds: wall, contentSeconds: content) else { return }
        pumpRelaxationRefused = true
        EngineLog.emit(
            "[HLSSegmentProducer] pump qos: utility produced at \(String(format: "%.2f", rate))x real time, "
            + "below \(String(format: "%.2f", PumpRelaxationRateProbe.requiredRate))x, "
            + "staying userInitiated for this session (AE#850)",
            category: .session
        )
    }

    /// AE#286: the unwind is latency-critical whatever the pump had relaxed to. A stop is waited on
    /// (`waitForFinish`, from a seek's restart on the local server's `.userInitiated` queue and from
    /// the session stop), and every other exit hands the host a verdict it acts on. A condition
    /// donates no priority to the thread it waits for, so a relaxed pump tore down and broadcast its
    /// finish at `.utility`, the inversion Xcode's Thread Performance Checker reports at the wait in
    /// `waitForFinish`. The checker judges the class the signalling thread requested, which a QoS
    /// override from the waiter does not change, so the pump moves itself. The teardown flush can
    /// still park on backpressure, so the retune is latched off for the rest of the pump.
    private func restorePumpQoSForUnwind() {
        pumpUnwinding = true
        guard pumpQoSCurrent != QOS_CLASS_USER_INITIATED else { return }
        pumpQoSCurrent = QOS_CLASS_USER_INITIATED
        pumpRelaxationRate.suspend()
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0)
        EngineLog.emit(
            "[HLSSegmentProducer] pump qos -> userInitiated for unwind (now=\(QoSClass.name(qos_class_self())))",
            category: .session
        )
    }

    /// Async stop; also wakes backpressure waiter so restart doesn't wait a full poll timeout.
    func stop() {
        stateLock.lock()
        shouldStop = true
        stateLock.unlock()
        cache.wakeWaiters()
    }

    func checkShouldStop() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return shouldStop
    }

    func waitForFinish(timeout: TimeInterval) -> Bool {
        finishCondition.lock()
        defer { finishCondition.unlock() }
        if didFinishFlag { return true }
        let deadline = Date().addingTimeInterval(timeout)
        while !didFinishFlag {
            if !finishCondition.wait(until: deadline) { return false }
        }
        return true
    }

    // MARK: - Dual-source pull-merge

    enum PacketOrigin { case main, side }

    /// Pump-thread-only: has the first source read of this producer been timed yet (#93 latency)?
    private var pumpFirstReadLogged = false

    struct LiveReplaySample {
        let signature: LivePacketReplayGuard.Signature
        let seconds: Double
        let timeBaseSeconds: Double
    }

    struct ReplayBufferedPacket {
        let packet: UnsafeMutablePointer<AVPacket>
        let origin: PacketOrigin
        let sample: LiveReplaySample?
        let isDuplicate: Bool
        var untimedBoundaryVideo = false
    }

    struct InterruptedSourceReplay: Error {}

    /// Packets read ahead of the pump to decide a short forward jump, handed out again in read order,
    /// and a read failure met on the way.
    private var shortJumpLookahead: [(packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin,
                                      replaySample: LiveReplaySample?)] = []
    private var shortJumpLookaheadError: Error?
    /// The length of a short jump that both streams make: set when the first stream's is confirmed,
    /// until the second stream's arrives.
    private var shortJumpAwaitedSeconds: Double?

    private func freeShortJumpLookahead() {
        for entry in shortJumpLookahead {
            var packet: UnsafeMutablePointer<AVPacket>? = entry.packet
            trackedPacketFree(&packet)
        }
        shortJumpLookahead.removeAll()
        shortJumpLookaheadError = nil
    }

    /// Audit SEG-104 for the read-ahead of `otherStreamMakesShortJump`: it can park on the network too, and a stop
    /// that landed meanwhile means the session has replaced this pump. The packet that jumped is not its to act on.
    private func stoppedDuringReadAhead(jumpSeconds: Double) -> Bool {
        LiveShortJumpCheck.isShortJump(jumpSeconds) && checkShouldStop()
    }

    /// Whether the other stream makes the forward jump of `jumpSeconds` this stream just made
    /// (`LiveShortJumpCheck`). The pump cannot take a rebase back once it has written the packet, so
    /// the answer is read ahead: the packets stay queued and reach the pump in their order.
    ///
    /// Only for a live source with one clock and no announced discontinuities, with sound. A jump of
    /// `discontinuityThresholdSeconds` or more never gets here: it is rebased as before.
    private func otherStreamMakesShortJump(_ jumpSeconds: Double, isVideo: Bool) -> Bool {
        guard isLive, !sourceAnnouncesDiscontinuities, sideAudioDemuxer == nil, let audio = audioConfig,
              LiveShortJumpCheck.isShortJump(jumpSeconds) else { return false }
        if let awaited = shortJumpAwaitedSeconds {
            shortJumpAwaitedSeconds = nil
            if abs(awaited - jumpSeconds) < LiveShortJumpCheck.sameJumpToleranceSeconds { return true }
        }
        let audioTb = audio.sourceTimeBase
        let otherTbSeconds = isVideo
            ? (audioTb.den > 0 ? Double(audioTb.num) / Double(audioTb.den) : 0) : sourceVideoTbSeconds
        guard otherTbSeconds > 0 else { return false }
        let otherStream = isVideo ? audio.sourceStreamIndex : videoStreamIndex
        let otherNewest = isVideo ? lastAudioSourceDts : lastVideoSourceDts
        var check = LiveShortJumpCheck(
            jumpSeconds: jumpSeconds,
            otherStreamSeconds: otherNewest == Int64.min ? .nan : Double(otherNewest) * otherTbSeconds,
            jumpedFromSeconds: isVideo
                ? Double(lastVideoSourceDts) * sourceVideoTbSeconds
                : Double(lastAudioSourceDts) * Double(audioTb.num) / Double(max(audioTb.den, 1)))
        var index = 0, ofThisPair = 0
        // Other audio streams stay readable beside the played one and must not use up the limit.
        while ofThisPair < LiveShortJumpCheck.maximumLookaheadPackets, index < LiveShortJumpCheck.maximumPacketsRead {
            if index == shortJumpLookahead.count {
                do {
                    guard let read = try readNextSourcePacketMergedTapped() else { return false }
                    shortJumpLookahead.append(read)
                } catch {
                    shortJumpLookaheadError = error
                    return false
                }
            }
            let packet = shortJumpLookahead[index].packet
            let origin = shortJumpLookahead[index].origin
            index += 1
            guard origin == .main, packet.pointee.dts != Int64.min else { continue }
            if packet.pointee.stream_index == videoStreamIndex || packet.pointee.stream_index == audio.sourceStreamIndex {
                ofThisPair += 1
            }
            if packet.pointee.stream_index == (isVideo ? videoStreamIndex : audio.sourceStreamIndex) {
                let tbSeconds = isVideo ? sourceVideoTbSeconds : Double(audioTb.num) / Double(max(audioTb.den, 1))
                if check.jumpedStreamPacket(atSeconds: Double(packet.pointee.dts) * tbSeconds) == .oneStream { return false }
                continue
            }
            guard packet.pointee.stream_index == otherStream else { continue }
            switch check.otherStreamPacket(atSeconds: Double(packet.pointee.dts) * otherTbSeconds) {
            case .bothStreams:
                EngineLog.emit(
                    "[HLSSegmentProducer] live source clock jumps \(String(format: "%.2f", jumpSeconds))s ahead "
                    + "in both streams (\(isVideo ? "video" : "audio") first); rebasing the timeline instead of "
                    + "leaving a hole",
                    category: .session)
                shortJumpAwaitedSeconds = jumpSeconds
                return true
            case .oneStream:
                return false
            case .undecided:
                continue
            }
        }
        return false
    }

    /// Returns next packet in global decode order. Single-demuxer fast path; dual-demuxer yields lower-DTS first.
    /// #93 restart latency: the FIRST read of a producer is timed (one line; info when it exceeded
    /// 1 s), because rrgomes' trace shows exactly that read waiting 19-46 s client-side while a
    /// fresh side reader overtakes it in 300 ms.
    private func readNextSourcePacket() throws -> (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin,
                                                   replaySample: LiveReplaySample?)? {
        if !shortJumpLookahead.isEmpty { return shortJumpLookahead.removeFirst() }
        // The second stream's jump was the last packet read ahead. Handed out and not asked about (dropped, or
        // part of a longer seam), it must not answer for a later loss of the same length.
        shortJumpAwaitedSeconds = nil
        if let error = shortJumpLookaheadError {
            shortJumpLookaheadError = nil
            throw error
        }
        guard !pumpFirstReadLogged else { return try readNextSourcePacketMergedTapped() }
        pumpFirstReadLogged = true
        let t0 = DispatchTime.now()
        defer {
            let ms = Double(DispatchTime.now().uptimeNanoseconds - t0.uptimeNanoseconds) / 1_000_000
            EngineLog.emit(
                "[HLSSegmentProducer] first source read after start took \(Int(ms))ms",
                category: .session, level: ms > 1000 ? .info : .verbose
            )
        }
        return try readNextSourcePacketMergedTapped()
    }

    /// The next packet the source has not sent before a clock restart already (`LiveProgramReplayFilter`).
    private func readPastRepeatedProgram() throws -> (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin)? {
        while true {
            if let ready = programReplay.nextReady() { return ready }
            let read: (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin)?
            do { read = try readNextSourcePacketMerged() } catch {
                // The source fails again on the next read, behind the packets that were held.
                if programReplay.flush() { continue }
                throw error
            }
            guard let read else {
                if programReplay.flush() { continue }
                return nil
            }
            let wasWorking = programReplay.isWorking
            programReplay.guardedStream = audioConfig?.sourceStreamIndex ?? -1
            let passed = programReplay.offer(read, reconnectedAt: demuxer.liveConnectionReplacedAt)
            if programReplay.isWorking != wasWorking {
                noCutWatchdog?.setReplayChecking(programReplay.isWorking || !replayPending.isEmpty, at: Date())
            }
            if programReplay.isWorking { noCutWatchdog?.noteReplayPacketRead(at: Date()) }
            if let passed { return passed }
        }
    }

    /// AE#560: the one place every source packet of this route passes through on its way to the
    /// pump, main demuxer and side-audio demuxer already merged into global decode order. The
    /// recording tap sits here rather than on `Demuxer.readPacket` for exactly that reason: a
    /// packed AAC audio rendition in live HLS rides a SIDE demuxer, and a tap on the main one
    /// alone would record those channels silently without audio.
    ///
    /// It is also upstream of `bridge.feed`, so the recording carries the source's own audio codec
    /// while playback listens to the bridged rendition.
    private func readNextSourcePacketMergedTapped() throws -> (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin,
                                                               replaySample: LiveReplaySample?)? {
        while true {
            if !replayPending.isEmpty || !replayReady.isEmpty {
                stateLock.lock()
                let stopped = shouldStop
                stateLock.unlock()
                if stopped {
                    freeReplayPackets()
                    return nil
                }
            }
            if replayReadyIndex < replayReady.count {
                let ready = replayReady[replayReadyIndex]
                replayReadyIndex += 1
                if replayReadyIndex == replayReady.count {
                    replayReady.removeAll(keepingCapacity: true)
                    replayReadyIndex = 0
                }
                logDamagedLivePacket(ready.packet, origin: ready.origin, action: .forwarded)
                logVideoPacketProgress(ready.sample)
                tapForRecording(ready.packet)
                recordPlayedMedia(ready.packet, origin: ready.origin)
                return (ready.packet, ready.origin, ready.sample)
            }
            if let replayDeferredError {
                self.replayDeferredError = nil
                throw replayDeferredError
            }
            let read: (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin)?
            do {
                read = try readPastRepeatedProgram()
            } catch {
                if !replayPending.isEmpty {
                    replayDeferredError = error
                    try rollbackReplayCandidate(reason: "source read failed before overlap was confirmed")
                    continue
                }
                throw error
            }
            guard let read else {
                if !replayPending.isEmpty {
                    try rollbackReplayCandidate(reason: "source ended before overlap was confirmed")
                    continue
                }
                return nil
            }
            let sample = liveReplaySample(packet: read.packet, origin: read.origin)
            if let sample, checksForReplay {
                let wasCheckingReplay = liveReplayGuard.isDroppingReplay
                let decision = liveReplayGuard.inspect(
                    sample.signature, sourceSeconds: sample.seconds,
                    timeBaseSeconds: sample.timeBaseSeconds,
                    videoFrontier: lastVideoSourceDts, audioFrontier: lastAudioSourceDts,
                    hasAudio: audioConfig != nil,
                    isCorrupt: damagedLivePacketStream(read.packet, origin: read.origin) != nil)
                if decision.drop, !liveReplayGuard.isDroppingReplay, decision.event == nil {
                    var duplicate: UnsafeMutablePointer<AVPacket>? = read.packet
                    trackedPacketFree(&duplicate)
                    continue
                }
                if case .some(.began) = decision.event {
                    // A complete overlap continues in place. An interrupted, confirmed prefix
                    // must not be remuxed as new media; ambiguous candidates still lose nothing.
                    noCutWatchdog?.setReplayChecking(true, at: Date())
                    EngineLog.emit(
                        "[HLSSegmentProducer] live source overlap candidate: exact packet match "
                        + "after timestamp rollback; checking both tracks before output",
                        category: .session)
                }
                if liveReplayGuard.isDroppingReplay || decision.holdDamagedBoundary || decision.event != nil {
                    // A held outgoing boundary can precede a damaged first returning PES.
                    // Arm at the replay transition even when pending is already nonempty.
                    if !wasCheckingReplay, liveReplayGuard.isDroppingReplay {
                        noCutWatchdog?.setReplayChecking(true, at: Date())
                    }
                    logDamagedLivePacket(read.packet, origin: read.origin, action: .held)
                    noCutWatchdog?.noteReplayPacketRead(at: Date())
                    replayPending.append(ReplayBufferedPacket(packet: read.packet, origin: read.origin,
                                                               sample: sample, isDuplicate: decision.drop))
                    replayPendingBytes += max(0, Int(read.packet.pointee.size))
                    switch decision.event {
                    case .some(.damagedBoundaryHeld):
                        EngineLog.emit("[HLSSegmentProducer] live damaged boundary held: sourceSeconds=\(String(format: "%.3f", sample.seconds)); waiting for replay evidence before publishing video", category: .session)
                    case .some(.damagedBoundaryForwarded):
                        forwardUnverifiedDamagedBoundary()
                    case .some(.quarantined):
                        EngineLog.emit("[HLSSegmentProducer] live overlap quarantined a changed packet; checking the bounded interval before output", category: .session)
                    case .some(.finished(let videoPackets, let audioPackets, let videoSeconds)):
                        commitReplayCandidate()
                        EngineLog.emit(
                            "[HLSSegmentProducer] live source overlap resolved: "
                            + "removed \(videoPackets) video + \(audioPackets) audio packets "
                            + "across \(String(format: "%.2f", videoSeconds))s; "
                            + "first new packet continues the existing timeline",
                            category: .session)
                    case .some(.mismatch(let videoPackets, let audioPackets)),
                         .some(.interrupted(let videoPackets, let audioPackets)):
                        try rollbackReplayCandidate(reason: "track diverged after \(videoPackets) video "
                            + "+ \(audioPackets) audio matches", divergentStream: sample.signature.stream)
                    default:
                        if replayPendingBytes > Self.maximumReplayPendingBytes
                            || replayPending.count > Self.maximumReplayPendingPackets {
                            try rollbackReplayCandidate(reason: "bounded overlap check reached its limit")
                        }
                    }
                    continue
                }
            }
            // A truncated outgoing PES can also release an unflagged, untimed fragment.
            // Do not synthesize a clock for it before the pending boundary is resolved.
            let untimedBoundaryVideo = liveReplayGuard.isHoldingDamagedBoundary && sample == nil
                && read.origin == .main && read.packet.pointee.stream_index == videoStreamIndex
            if !replayPending.isEmpty, !liveReplayGuard.isHoldingDamagedBoundary || untimedBoundaryVideo {
                noCutWatchdog?.noteReplayPacketRead(at: Date())
                if damagedLivePacketStream(read.packet, origin: read.origin) != nil {
                    liveReplayGuard.noteDamagedPacket()
                }
                logDamagedLivePacket(read.packet, origin: read.origin, action: .held)
                // Untimed fragments of this damaged boundary are provisional too;
                // only verified replay permits discarding them without a signature.
                replayPending.append(ReplayBufferedPacket(packet: read.packet, origin: read.origin,
                    sample: sample, isDuplicate: false, untimedBoundaryVideo: untimedBoundaryVideo))
                replayPendingBytes += max(0, Int(read.packet.pointee.size))
                if replayPendingBytes > Self.maximumReplayPendingBytes
                    || replayPending.count > Self.maximumReplayPendingPackets {
                    try rollbackReplayCandidate(reason: "bounded overlap check reached its limit")
                }
                continue
            }
            // The recording sees the same unique source packets as playback.
            logDamagedLivePacket(read.packet, origin: read.origin, action: .forwarded)
            logVideoPacketProgress(sample)
            tapForRecording(read.packet)
            recordPlayedMedia(read.packet, origin: read.origin)
            return (read.packet, read.origin, sample)
        }
    }

    enum DamagedPacketStream: String { case video, audio }
    enum DamagedPacketAction: String { case held, forwarded, discarded }
    struct DamagedPacketKey: Hashable {
        let stream: DamagedPacketStream
        let action: DamagedPacketAction
    }

    func damagedLivePacketStream(_ packet: UnsafePointer<AVPacket>, origin: PacketOrigin) -> DamagedPacketStream? {
        guard isLive, (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0 else { return nil }
        if origin == .main, packet.pointee.stream_index == videoStreamIndex { return .video }
        if packet.pointee.stream_index == audioConfig?.sourceStreamIndex,
           (origin == .side) == (sideAudioDemuxer != nil) { return .audio }
        return nil
    }

    func logDamagedLivePacket(_ packet: UnsafePointer<AVPacket>, origin: PacketOrigin, action: DamagedPacketAction) {
        guard let stream = damagedLivePacketStream(packet, origin: origin) else { return }
        let key = DamagedPacketKey(stream: stream, action: action)
        damagedPacketCounts[key, default: 0] += 1
        let count = damagedPacketCounts[key]!
        guard count <= 3 || count.isMultiple(of: 64) else { return }
        let dts = packet.pointee.dts == Int64.min ? "missing" : String(packet.pointee.dts)
        let pts = packet.pointee.pts == Int64.min ? "missing" : String(packet.pointee.pts)
        let keyframe = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        EngineLog.emit("[HLSSegmentProducer] live damaged packet: stream=\(stream.rawValue) action=\(action.rawValue) "
            + "count=\(count) dts=\(dts) pts=\(pts) keyframe=\(keyframe)", category: .session)
    }

    /// How many damaged packets of `stream` this producer handled with `action`. The counts are pump
    /// state, so this may only be read once the pump has finished. Tests read it instead of the log
    /// lines, which every producer in the process writes.
    func damagedPacketCount(_ stream: DamagedPacketStream, _ action: DamagedPacketAction) -> Int {
        finishCondition.lock()
        defer { finishCondition.unlock() }
        precondition(didFinishFlag, "damagedPacketCount read while the pump is running")
        return damagedPacketCounts[DamagedPacketKey(stream: stream, action: action)] ?? 0
    }

    private var admittedVideoProgress = VideoPacketProgress()

    private func logVideoPacketProgress(_ sample: LiveReplaySample?) {
        guard let sample, sample.signature.stream == .video,
              let gap = admittedVideoProgress.observe(sample.seconds) else { return }
        EngineLog.emit("[VideoPacketProgress] event=gap route=native previous=\(String(format: "%.3f", gap.previous)) dts=\(String(format: "%.3f", sample.seconds)) gap=\(String(format: "%.3f", gap.seconds)) cadence=\(String(format: "%.3f", gap.cadence))", category: .session)
    }

    /// AE#514: the video stream and the audio stream this session plays, on the source axis the engine
    /// folds AVPlayer's clock back onto (`source_pts - playlistShiftSeconds`).
    private func recordPlayedMedia(_ packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin) {
        guard let ledger = playedMediaLedger, packet.pointee.size > 0 else { return }
        let index = packet.pointee.stream_index
        let track: PlayedMediaLedger.Track
        let timeBase: AVRational
        if origin == .main, index == videoStreamIndex {
            track = .video
            timeBase = sourceVideoTimeBase
        } else if let audio = audioConfig, index == audio.sourceStreamIndex,
                  (origin == .side) == (sideAudioDemuxer != nil) {
            track = .audio
            timeBase = audio.sourceTimeBase
        } else {
            return
        }
        let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        guard ticks != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return }
        ledger.record(track, pts: Double(ticks) * Double(timeBase.num) / Double(timeBase.den),
                      bytes: Int(packet.pointee.size))
    }

    private func readNextSourcePacketMerged() throws -> (packet: UnsafeMutablePointer<AVPacket>, origin: PacketOrigin)? {
        // AE#684: `HLSLiveIngestReader.pumpJoinIsSpent` reads "parked on EITHER reader" as "nothing
        // more is cut", which holds only while one thread reads both of them in turn.
        assert(!mergedReadInFlight, "the main and side readers are read by one thread, one at a time")
        mergedReadInFlight = true
        defer { mergedReadInFlight = false }
        guard let side = sideAudioDemuxer else {
            #if DolbyVisionFelCurves
            if let lookahead = felLookaheadForRead() {
                let packet = try lookahead.next {
                    guard let packet = try demuxer.readPacket() else { return nil }
                    boundSourceTimestamps(packet)
                    // The fold converts the RPU before the pump; the metadata observer gets it as read.
                    if packet.pointee.stream_index == videoStreamIndex {
                        if videoPacketMetadataObserverProvider?() != nil {
                            VideoPacketMetadataExtract.tagSourceRPU(
                                packet, codecID: videoConfig.codecpar.pointee.codec_id, framing: a53NALFraming)
                        } else {
                            VideoPacketMetadataExtract.markFoldedUnread(packet)
                        }
                    }
                    return packet
                }
                return packet.map { ($0, .main) }
            }
            #endif
            guard let packet = try readMainSourcePacket() else { return nil }
            boundSourceTimestamps(packet)
            return (packet, .main)
        }
        #if DolbyVisionFelCurves
        // Never arms next to a side demuxer; the call only reports why.
        _ = felLookaheadForRead()
        #endif
        if mergeMainLookahead == nil, !mergeMainEOF {
            mergeMainLookahead = try readMainSourcePacket()
            if let pkt = mergeMainLookahead {
                boundSourceTimestamps(pkt)
                // Only video moves the main clock run: the variant's other streams (muxed audio the
                // session does not play, captions, teletext) keep clocks of their own.
                if demuxer.isVideoStream(pkt.pointee.stream_index) {
                    observeMergeRun(.main, micros: Self.mergeOrderingMicros(pkt, sourceVideoTimeBase))
                }
            } else {
                mergeMainEOF = true
            }
        }
        if mergeSideLookahead == nil, !mergeSideEOF {
            mergeSideLookahead = try side.readPacket()
            if let pkt = mergeSideLookahead { boundSourceTimestamps(pkt) }
            if mergeSideLookahead == nil {
                mergeSideEOF = true
            } else if packedSideAudioClock != nil, let pkt = mergeSideLookahead {
                // Stamp at lookahead fill so ordering/gates/rebase/mux all see the same TS-like values.
                stampPackedSideAudio(pkt)
            }
            // Only the bound audio stream moves the side clock run, as only video moves the main one:
            // a TS rendition can carry timed ID3 or data PIDs on clocks of their own.
            if let pkt = mergeSideLookahead, pkt.pointee.stream_index == audioConfig?.sourceStreamIndex {
                observeMergeRun(.side, micros: Self.mergeOrderingMicros(
                    pkt, audioConfig?.sourceTimeBase ?? sourceVideoTimeBase))
            }
        }
        guard !mergeMainEOF, !mergeSideEOF,
              let main = mergeMainLookahead, let sidePkt = mergeSideLookahead else {
            return nil
        }
        let sideTb = audioConfig?.sourceTimeBase ?? sourceVideoTimeBase
        let sideFirst = mergeEpochs.sideFirst(
            mainMicros: Self.mergeOrderingMicros(main, sourceVideoTimeBase),
            sideMicros: Self.mergeOrderingMicros(sidePkt, sideTb)
        ) ?? DualSourceMergeOrder.sideFirst(
            mainTicks: Self.mergeOrderingTicks(main),
            mainTimeBase: sourceVideoTimeBase,
            sideTicks: Self.mergeOrderingTicks(sidePkt),
            sideTimeBase: sideTb
        )
        if sideFirst {
            mergeSideLookahead = nil
            return (sidePkt, .side)
        }
        mergeMainLookahead = nil
        return (main, .main)
    }

    /// AE#1070: the main demuxer's packets with PAFF field pairs joined, see `H264FieldPairJoiner`.
    private func readMainSourcePacket() throws -> UnsafeMutablePointer<AVPacket>? {
        if let transcoder = videoConfig.transcoder {
            if transcodeStage == nil {
                guard let stream = demuxer.stream(at: videoStreamIndex) else {
                    throw VideoTranscoderError.sourceStreamMissing
                }
                let demuxer = self.demuxer
                transcodeStage = try VideoTranscodeStage(
                    transcoder: transcoder,
                    stream: stream,
                    videoStreamIndex: videoStreamIndex,
                    timeBase: sourceVideoTimeBase,
                    cutter: vodCutter,
                    desiredFirstTfdtPts: desiredFirstVideoTfdtPts,
                    planAnchorPts: planAnchorVideoPts,
                    restartTargetPts: restartTargetVideoPts,
                    fallbackDurationTicks: videoFallbackDurationPts,
                    timeBaseForStream: { demuxer.stream(at: $0)?.pointee.time_base },
                    isCancelled: { [weak self] in self?.checkShouldStop() ?? true })
            }
            return try transcodeStage?.next { try demuxer.readPacket() }
        }
        if !fieldJoinerDecided {
            fieldJoinerDecided = true
            if let stream = demuxer.stream(at: videoStreamIndex), let codecpar = stream.pointee.codecpar {
                fieldJoiner = H264FieldPairJoiner.make(
                    videoStreamIndex: videoStreamIndex, codecpar: codecpar, framing: a53NALFraming)
            }
            if fieldJoiner != nil {
                EngineLog.emit("[HLSSegmentProducer] AE#1070 H.264 SPS allows field pictures: joining "
                               + "field pairs into one sample each", category: .session)
            }
        }
        guard let joiner = fieldJoiner else { return try demuxer.readPacket() }
        return try joiner.next { try demuxer.readPacket() }
    }

    #if DolbyVisionFelCurves
    /// The fold applies to a VOD source converted from Profile 7 on this route alone: the enhancement-route tap
    /// needs the enhancement layer intact, and a live source has no GOP to wait for.
    private func felLookaheadForRead() -> FelCurveLookahead? {
        if felLookaheadDecided { return felLookahead }
        felLookaheadDecided = true
        guard convertP7Active else { return nil }
        let skip: (reason: DolbyVisionFoldState.OffReason, text: String)? =
            !foldsDolbyVisionFEL ? (.loadOption, "switched off for this load (LoadOptions.foldsDolbyVisionFEL)")
            : isLive ? (.liveSource, "live source")
            : videoPacketTapProvider?() != nil
                ? (.enhancementRouteTap, "the enhancement-route tap needs the layer intact")
            : sideAudioDemuxer != nil ? (.separateAudioSource, "the audio comes from a separate source")
            : nil
        if let skip {
            EngineLog.emit("[FelCurves] fold not armed: \(skip.text); a FEL source keeps the mode 2 mapping",
                           category: .session)
            onFelFoldState?(.off(skip.reason))
            return nil
        }
        guard let stream = demuxer.stream(at: videoStreamIndex) else {
            EngineLog.emit("[FelCurves] fold not armed: no video stream to read; a FEL source keeps the mode 2 "
                           + "mapping", category: .session)
            onFelFoldState?(.failed)
            return nil
        }
        let unseen = felFoldUnseenProvider
        felLookahead = FelCurveLookahead(videoStreamIndex: videoStreamIndex, stream: stream, framing: a53NALFraming,
                                         foldIsUnseen: { unseen?() ?? false }, onState: onFelFoldState)
        return felLookahead
    }

    /// True when the packets reaching the pump are already Profile 8.1 with the fold's curves.
    private var felFoldConverted: Bool { felLookahead?.isFolding == true && sideAudioDemuxer == nil }
    #endif

    /// The packets reaching the pump were converted by the FEL fold. An MEL source arms the lookahead without
    /// folding, so its untagged packets still carry the source RPU.
    private var packetsArriveFolded: Bool {
        #if DolbyVisionFelCurves
        return felFoldConverted
        #else
        return false
        #endif
    }

    /// Pump-thread-only: an out-of-range source timestamp was logged once for this producer.
    private var implausibleTimestampLogged = false

    private func boundSourceTimestamps(_ packet: UnsafeMutablePointer<AVPacket>) {
        let pts = packet.pointee.pts, dts = packet.pointee.dts
        guard SourceTimestampBounds.sanitize(packet), !implausibleTimestampLogged else { return }
        implausibleTimestampLogged = true
        EngineLog.emit(
            "[HLSSegmentProducer] source packet on stream \(packet.pointee.stream_index) carries an "
            + "out-of-range timestamp (pts=\(pts) dts=\(dts)), treated as unset",
            category: .session
        )
    }

    /// Ordering key: dts when valid, else pts; AV_NOPTS_VALUE (Int64.min) yields immediately (NOPTS repair handles it downstream).
    private static func mergeOrderingTicks(_ packet: UnsafeMutablePointer<AVPacket>) -> Int64 {
        if packet.pointee.dts != Int64.min { return packet.pointee.dts }
        return packet.pointee.pts
    }

    /// One line per clock-run change of either merged reader, so a seam the two readers disagree on
    /// can be read back from a field log.
    private func observeMergeRun(_ source: DualSourceSeamEpochs.Source, micros: Int64) {
        let before = (mergeEpochs.mainEpoch, mergeEpochs.sideEpoch, mergeEpochs.sideOffsetMicros)
        mergeEpochs.observe(source, micros: micros)
        let after = (mergeEpochs.mainEpoch, mergeEpochs.sideEpoch, mergeEpochs.sideOffsetMicros)
        guard before != after else { return }
        EngineLog.emit(
            "[HLSSegmentProducer] merge clock run: \(source == .main ? "video" : "audio") at "
            + String(format: "%.3f", Double(micros) / 1_000_000) + "s, runs video=\(after.0) "
            + "audio=\(after.1), audio offset " + String(format: "%.3f", Double(after.2) / 1_000_000) + "s",
            category: .session)
    }

    private static func mergeOrderingMicros(_ packet: UnsafeMutablePointer<AVPacket>, _ timeBase: AVRational) -> Int64 {
        let ticks = mergeOrderingTicks(packet)
        guard ticks != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return Int64.min }
        return av_rescale_q(ticks, timeBase, AVRational(num: 1, den: 1_000_000))
    }

    /// #74: whether a pre-video-gate audio packet should be buffered for in-DTS-order replay (instead of
    /// dropped). Buffered while the gate is still waiting, only audio, only under the byte cap, for:
    ///   - head-of-stream (any), and
    ///   - VOD restart/seek.
    /// The wide-interleave failure is the same at both: the matching audio is muxed ahead of the video in
    /// file order, so on a seek it is read during the keyframe scan-forward (gate still closed) and was
    /// dropped, leaving the post-gate restart-target filter to snap the next (~1 s-later) audio onto the
    /// keyframe. Buffering it lets that same filter pick the matching packet from the [target, …] window.
    /// Live restart still drops: its program-boundary re-anchor handles audio separately.
    static func shouldBufferPregateAudio(
        isAudioPkt: Bool,
        audioWaitForVideo: Bool,
        isHeadOfStream: Bool,
        isLive: Bool,
        bufferedBytes: Int,
        packetSize: Int,
        capBytes: Int,
        bufferedCount: Int = 0,
        maxEntries: Int = HLSSegmentProducer.maxPregateAudioBufferEntries
    ) -> Bool {
        guard isAudioPkt, audioWaitForVideo, isHeadOfStream || !isLive else { return false }
        return bufferedCount < maxEntries && bufferedBytes + max(packetSize, 0) <= capBytes
    }

    /// Audit SEG-102: the byte cap charges payload only, and each entry costs an `AVPacket`, a buffer
    /// ref and an array slot besides, so 1-byte laced packets pinned about 1.4 GB under the 8 MiB cap
    /// while the VOD gate waited unbounded. Above what the byte cap admits for AAC or AC-3, and still
    /// about 22 minutes of 20 ms Opus frames.
    static let maxPregateAudioBufferEntries = 65_536

    /// Overwrite packed side-audio timestamps with the synthesized program clock.
    /// KNOWN LIMITATION: free-running clock does NOT follow a live video rebase; A/V sync is lost from that boundary on.
    private func stampPackedSideAudio(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard audioConfig.map({ packet.pointee.stream_index == $0.sourceStreamIndex }) ?? false,
              var clock = packedSideAudioClock else { return }
        let pts = clock.stamp(packetDuration: packet.pointee.duration)
        packedSideAudioClock = clock
        packet.pointee.pts = pts
        packet.pointee.dts = pts
        if packet.pointee.duration <= 0 {
            packet.pointee.duration = clock.fallbackDurationPts
        }
    }

    private func freeMergeLookaheads() {
        trackedPacketFree(&mergeMainLookahead)
        trackedPacketFree(&mergeSideLookahead)
    }

    // MARK: - No-cut watchdog (AE#406)

    /// Arm the watchdog and the timer that reads it. Live only: a sequential source finalizes on
    /// its own plan and has no live edge to fall behind.
    private func startNoCutWatchdog() {
        let watchdog = NoCutStallWatchdog(videoTimeBaseSeconds: sourceVideoTbSeconds,
                                          starvationTimeoutSeconds: sourceStarvationTimeoutSeconds)
        // AE#446 round 8: the window used to begin at the first cut, which is stamped when the video
        // gate opens. A source that stops before it delivers one video packet therefore had no
        // deadline at all: nothing to time out, nothing logged, the host never told. Arm the window
        // here, so "the pump has been reading and nothing was ever cut" is judged like any other
        // starved source.
        if let already = lastLiveSegmentFinalizeAt {
            watchdog.noteFinalize(at: already)
        } else {
            watchdog.armForJoin(at: Date())
        }
        noCutWatchdog = watchdog
        let timer = DispatchSource.makeTimerSource(queue: noCutWatchdogQueue)
        timer.schedule(deadline: .now() + Self.noCutWatchdogTickSeconds,
                       repeating: Self.noCutWatchdogTickSeconds,
                       leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.tickNoCutWatchdog(watchdog) }
        noCutWatchdogTimer = timer
        timer.resume()
    }

    private func stopNoCutWatchdog() {
        noCutWatchdogTimer?.cancel()
        noCutWatchdogTimer = nil
        // Cancelling the timer does not stop a tick already running; this waits it out.
        noCutWatchdog?.retire()
    }

    /// One tick, off the read thread. The hold logs and re-arms; the exit logs, latches, and aborts
    /// the read the pump is parked in, because a cancel flag alone cannot reach a thread inside
    /// `av_read_frame` (which is what `HLSVideoEngine`'s own teardown already pairs `stop()` with).
    /// The abort costs nothing this exit was going to keep: `.segmentStall` delegates to a host
    /// retune, which tears the demuxer down.
    private func tickNoCutWatchdog(_ watchdog: NoCutStallWatchdog) {
        guard let decision = watchdog.evaluate(
            now: Date(), servingOutageRunway: outageRunwayProvider?() ?? false) else { return }
        switch decision {
        case .holdForOutageRunway(let w):
            EngineLog.emit(
                "[HLSSegmentProducer] #446 outage hold "
                + "\(w.consecutiveHolds)/\(Self.liveSlowDeliveryMaxHolds): nothing cut for "
                + "\(Int(w.stalledFor))s (rate=\(String(format: "%.1f", w.readRate))pkt/s), and the "
                + "closed window is still feeding the consumer; keeping the source read so the source "
                + "coming back can still be seen",
                category: .session
            )
        case .holdForSlowDelivery(let w):
            EngineLog.emit(
                "[HLSSegmentProducer] slow live delivery hold "
                + "\(w.consecutiveHolds)/\(Self.liveSlowDeliveryMaxHolds): video PTS "
                + "+\(String(format: "%.1f", w.videoPtsAdvanceSeconds))s in \(Int(w.stalledFor))s "
                + "(rate=\(String(format: "%.1f", w.readRate))pkt/s); not a wedge, "
                + "re-arming watchdog instead of retuning",
                category: .session
            )
        case .exitForRetune(let w):
            watchdog.performExit {
                EngineLog.emit(
                    (w.everProduced
                     ? "[HLSSegmentProducer] no-cut stall: no segment finalized for "
                     : "[HLSSegmentProducer] #446 the join never cut anything: nothing produced in ")
                    + "\(Int(w.stalledFor))s (packetsRead=\(w.packetsRead), "
                    + "sinceFinalize=\(w.progress), "
                    + "rate=\(String(format: "%.1f", w.readRate))pkt/s, "
                    + "\(w.everProduced ? (w.isWedge ? "cutter wedge" : "source starvation") : "the video gate never opened, so nothing was ever cut to serve")); "
                    + "window video=\(w.videoPackets) key=\(w.videoKeyframes) "
                    + "audio=\(w.audioPackets) foreign=\(w.foreignPackets)"
                    + (w.synthesizedVideoPackets > 0
                        ? " synthesizedTs=\(w.synthesizedVideoPackets)" : "")
                    + (w.lastForeignStreamIndex >= 0
                        ? " lastForeignIdx=\(w.lastForeignStreamIndex)" : "")
                    + (w.videoPtsAdvanceSeconds >= 0
                        ? " videoPtsAdvance=\(String(format: "%.1f", w.videoPtsAdvanceSeconds))s" : "")
                    + (w.consecutiveHolds > 0
                        ? " holdsExhausted=\(w.consecutiveHolds)" : "")
                    + "; aborting the source read and exiting for host retune",
                    category: .session
                )
                demuxer.markClosed()
                sideAudioDemuxer?.markClosed()
            }
        }
    }

    // MARK: - Pump

    private static func hasDolbyVisionRecord(_ codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        guard let side = codecpar.pointee.coded_side_data else { return false }
        return (0..<Int(codecpar.pointee.nb_coded_side_data)).contains { side[$0].type == AV_PKT_DATA_DOVI_CONF }
    }

    private func runPumpLoop() {
        // AE#286: a (re)started pump always begins latency-critical. Nothing has been produced for
        // this epoch yet, and both of its entry reasons, cold start and a seek landing, have the
        // consumer waiting on the first segment it cuts.
        pumpQoSCurrent = QOS_CLASS_USER_INITIATED
        pumpQoSLastSeg = Int.min
        pumpQoSNextCheckNanos = 0
        pumpEpochHighestStored = Int.min
        epochHeadLock.lock()
        _epochHighestCaptured = Int.min
        epochHeadLock.unlock()
        pumpUnwinding = false
        pumpRelaxationRate.suspend()
        pthread_set_qos_class_self_np(pumpQoSCurrent, 0)
        EngineLog.emit(
            "[HLSSegmentProducer] pump thread qos=\(QoSClass.name(qos_class_self()))",
            category: .session
        )
        if restartTargetVideoPts > Int64.min {
            bumpRestartCount()
        }
        rpuGapFiller?.reset()
        if reportsResidentFrameTimes { reportResidentFrameTimes() }
        if let position = positionBeforeFirstRead {
            positionBeforeFirstRead = nil
            if !checkShouldStop() { position() }
        }
        // #240: a running pump is pulling from the source. Claimed for the whole loop and released
        // on every exit path; the two park helpers hand it back for the duration of their wait.
        sideReaderLinkGate?.videoFetchBegan()
        defer { sideReaderLinkGate?.videoFetchEnded() }
        let pumpStart = DispatchTime.now()
        var packetsRead = 0
        var lastError: Int32 = 0
        var exitReason: PumpExitReason = .eof
        // AE#406: the no-cut window used to live in this loop's locals, which is what tied the
        // decision to the read the loop is parked in. It lives in the watchdog now, and a timer
        // reads it; this loop only reports what it read and observes the verdict.
        if isLive { startNoCutWatchdog() }
        defer { stopNoCutWatchdog() }
        var vodLedgerLastRoutedSeg = Int.min  // #65 ledger: last VOD segment index logged at the routing site

        do {
            readLoop: while true {
                stateLock.lock()
                let stopRequested = shouldStop
                stateLock.unlock()
                if stopRequested {
                    exitReason = .stopRequested
                    break readLoop
                }

                if noCutWatchdog?.hasLatchedExit == true {
                    exitReason = .segmentStall
                    break readLoop
                }

                let packet: UnsafeMutablePointer<AVPacket>
                let origin: PacketOrigin
                let replaySample: LiveReplaySample?
                if !audioWaitForVideo, hasPregateAudioToReplay {
                    // #74: once the video gate opens, drain the buffered head-of-stream audio in DTS
                    // order before reading further source packets. These were already counted in
                    // packetsRead when first read, so do not re-count them here.
                    if !pregateAudioReplaySorted {
                        pregateAudioBuffer.sort { Self.mergeOrderingTicks($0.0) < Self.mergeOrderingTicks($1.0) }
                        pregateAudioReplaySorted = true
                    }
                    let entry = pregateAudioBuffer[pregateAudioReplayIndex]
                    pregateAudioReplayIndex += 1
                    if pregateAudioReplayIndex == pregateAudioBuffer.count {
                        pregateAudioBuffer.removeAll()
                        pregateAudioReplayIndex = 0
                    }
                    packet = entry.0
                    origin = entry.1
                    replaySample = nil
                    pregateAudioBufferBytes -= Int(packet.pointee.size)
                } else {
                    guard let read = try readNextSourcePacket() else {
                        // The last stretch of a playlist can hold no keyframe of its own.
                        if boundaryFollowsPlaylist, audioWaitForVideo, !checkShouldStop(),
                           lastPregateDroppedKeyframePts != Int64.min,
                           reanchorGateBelowBoundary(reason: "no keyframe follows it") {
                            continue
                        }
                        break readLoop
                    }
                    // Audit SEG-104: a stop that landed while this read was parked means the session
                    // has already replaced this pump, so what the read returned is not its to act on.
                    if checkShouldStop() {
                        var stale: UnsafeMutablePointer<AVPacket>? = read.packet
                        trackedPacketFree(&stale)
                        exitReason = .stopRequested
                        break readLoop
                    }
                    packet = read.packet
                    origin = read.origin
                    replaySample = read.replaySample
                    packetsRead += 1
                    // An audio stream that is only kept readable says nothing about how fast the source delivers
                    // what is written.
                    if !isAudioBesideTheBoundOne(packet.pointee.stream_index) { noCutWatchdog?.notePacketRead() }
                }
                var pktPtr: UnsafeMutablePointer<AVPacket>? = packet
                defer { trackedPacketFree(&pktPtr) }

                // Drop matroska BlockAddition side data (HDR10+/DV RPU ~6 KB/entry; metadata lives in bitstream for HEVC).
                // Exception: check AV_PKT_DATA_NEW_EXTRADATA first (live only: program boundary SPS/PPS change detection).
                if isLive, origin == .main, packet.pointee.stream_index == videoStreamIndex {
                    var sdSize: Int = 0
                    if let sd = av_packet_get_side_data(packet, AV_PKT_DATA_NEW_EXTRADATA, &sdSize),
                       sdSize > 0 {
                        // #133 follow-up diag: confirm ONCE whether the demuxer surfaces avcC changes as side data at
                        // all. On MPEG-TS it often does not (the sets are only in-band), which is why the actual
                        // rotation trigger is the keyframe SPS/PPS compare below, not this path.
                        if !loggedFirstVideoNewExtradata {
                            loggedFirstVideoNewExtradata = true
                            EngineLog.emit(
                                "[HLSSegmentProducer] diag: demuxer emitted AV_PKT_DATA_NEW_EXTRADATA (\(sdSize) B) "
                                + "on video PID stream=\(videoStreamIndex)",
                                category: .session
                            )
                        }
                        let newExtra = Data(bytes: sd, count: sdSize)
                        if newExtra != lastSeenVideoExtradata {
                            lastSeenVideoExtradata = newExtra
                            codecParamChangeCount += 1
                            // Force an early discontinuity cut; the versioned-init muxer rotation is driven by the
                            // keyframe SPS/PPS compare below (which also covers the common case where no side data is
                            // emitted at all). This side-data hit just brings the cut forward by up to one keyframe.
                            pendingDiscontinuityFlag = true
                            pendingForceCutFlag = true
                            EngineLog.emit(
                                "[HLSSegmentProducer] in-band video extradata change #\(codecParamChangeCount) "
                                + "(\(sdSize) B) signaled via side data; forcing a discontinuity cut "
                                + "(rotation handled by the keyframe parameter-set compare)",
                                category: .session
                            )
                        }
                    }
                }
                // AVC VOD can carry new SPS/PPS even while its file header stays unchanged.
                // Inspect on the producer queue, before the first stale-init sample is written.
                // An active IDR reference is required; unused/repeated sets do not change routing.
                if packet.pointee.stream_index == videoStreamIndex,
                   case .lengthPrefixed(let size) = a53NALFraming,
                   let data = packet.pointee.data, packet.pointee.size > 0,
                   let mismatch = vodH264Configuration?.observe(
                    UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)), lengthSize: size) {
                    EngineLog.emit("[HLSSegmentProducer] \(mismatch.summary); stopping stale-init VOD epoch=\(epoch)",
                                   category: .session)
                    exitReason = .videoConfigurationChanged(summary: mismatch.summary)
                    break readLoop
                }
                av_packet_free_side_data(packet)

                let pktStreamIdx = packet.pointee.stream_index

                // SSAI program switch: ad creative uses a different video PID; re-point videoStreamIndex.
                // With a side audio demuxer the bound audio index belongs to the other source and
                // says nothing about this one, and the switch is needed all the same: Pluto TV moves
                // its stitched ads onto a new video PID while their sound comes from the rendition.
                if isLive, origin == .main,
                   pktStreamIdx != videoStreamIndex,
                   sideAudioDemuxer != nil || pktStreamIdx != (audioConfig?.sourceStreamIndex ?? -1),
                   demuxer.isVideoStream(pktStreamIdx),
                   // Mid-stream demuxer codecpar is unparsed (width 0); only switch on a keyframe with in-band SPS/PPS.
                   let adConfig = extractAdVideoConfig(packet) {
                    EngineLog.emit(
                        "[HLSSegmentProducer] SSAI video program switch: "
                        + "videoStreamIndex \(videoStreamIndex) → \(pktStreamIdx) "
                        + "(ad/program \(adConfig.width)x\(adConfig.height) on a new video PID)",
                        category: .session
                    )
                    videoStreamIndex = pktStreamIdx
                    // Do NOT nil lastVideoSourceDts: timeline rebase (below) needs it to fire on the big backward jump.
                    lastSeenVideoExtradata = nil
                    pendingVideoProgramSwitch = true
                    pendingReinitIsAdCreative = true  // new PID carries its own DV/color signaling; drop program overrides
                    pendingReinitIsCodecChange = false
                    pendingAdVideoConfig = adConfig
                    activeMuxerVideoExtradata = adConfig.extradata  // #133 follow-up: rebaseline for same-PID PS-change detection
                    convertP7Active = false  // ad creatives are H.264
                    rpuGapFiller = nil
                    hdr10PlusDolbyVisionInjector = pktStreamIdx == programVideoStreamIndex
                        ? Self.makeHDR10PlusDolbyVisionInjector(videoConfig) : nil
                    if lastLiveSegmentFinalizeAt != nil { stampLiveSegmentFinalize() }
                    audioFollowSeamSinceBound = true
                    audioBoundBehindClockStep = true
                    audioClockStepSeconds = .infinity
                    chosenAudio.noteStep()
                    // pendingDiscontinuityFlag / pendingForceCutFlag set by the rebase below.
                }

                // AE#996: an SSAI source can carry the ad's audio on a PID of its own (MediaTailor:
                // programme 0x1e2, ad 0x101, video on 0x1e1 throughout). A stream the demuxer adds
                // mid-session is not discarded, so its packets arrive here; without this they fell
                // through as foreign packets and every segment after the seam was cut without sound.
                if isLive, origin == .main, sideAudioDemuxer == nil,
                   let audio = audioConfig,
                   pktStreamIdx != videoStreamIndex,
                   pktStreamIdx != audio.sourceStreamIndex,
                   demuxer.isAudioStream(pktStreamIdx) {
                    considerAudioFollow(packet, candidate: pktStreamIdx, audio: audio)
                    // Still not the bound stream after the follow had its say: the sound is on a
                    // stream the track cannot take in place. Do not play on silent.
                    if audioConfig?.sourceStreamIndex != pktStreamIdx {
                        audioPacketsSinceBoundLast += 1
                        let silentSeconds = Double(audioFollowVideoTicksSinceBound) * sourceVideoTbSeconds
                        if !sourceAnnouncesDiscontinuities,
                           Self.audioLostDecision(boundDelivered: audioBoundDelivered,
                                                  boundBehindClockStep: audioBoundBehindClockStep,
                                                  boundSilentSeconds: silentSeconds,
                                                  otherAudioPackets: audioPacketsSinceBoundLast),
                           audioLossSpacing.mayAsk() {
                            EngineLog.emit(
                                "[HLSSegmentProducer] bound audio stream \(audio.sourceStreamIndex) silent for "
                                + "\(String(format: "%.2f", silentSeconds))s while stream \(pktStreamIdx) delivers "
                                + "audio the track cannot follow; exiting pump for a fresh open",
                                category: .session)
                            exitReason = .audioStreamLost
                            break readLoop
                        }
                    }
                }

                // NOPTS dts repair: matroska reconstructs dts from ReferenceBlock relations; fails on some B-frames.
                // Forwarding NOPTS causes FFmpeg muxer monotonic check failure (EINVAL, -16046). Using pts as fallback
                // is WRONG for B-frames (pts < dts in decode order). Fix: lastValidDts+1.
                // Origin-aware classification: side audio index can alias main video index in dual-demuxer sessions.
                let isVideoPkt = origin == .main && (pktStreamIdx == videoStreamIndex)
                let isAudioPkt: Bool
                if sideAudioDemuxer != nil {
                    isAudioPkt = origin == .side
                        && (audioConfig.map { pktStreamIdx == $0.sourceStreamIndex } ?? false)
                } else {
                    isAudioPkt = (audioConfig.map { pktStreamIdx == $0.sourceStreamIndex }) ?? false
                }
                if isAudioPkt {
                    audioFollowVideoTicksSinceBound = 0
                    audioFollowSeamSinceBound = false
                    audioFollowCandidate = nil
                    audioBoundDelivered = true
                    if pktStreamIdx == configuredAudioSourceStreamIndex { chosenAudio.noteDelivered() }
                    audioPacketsSinceBoundLast = 0
                    audioFollowPacketsSinceBound.removeAll(keepingCapacity: true)
                    // A packet of the old program that trails the picture across the step reads a whole step
                    // away from it. One that reads next to the picture has followed it.
                    if audioBoundBehindClockStep, let tb = audioConfig?.sourceTimeBase,
                       readsNextToThePicture(packet, timeBase: tb) {
                        audioBoundBehindClockStep = false
                        if pktStreamIdx == configuredAudioSourceStreamIndex { chosenAudio.noteStepFollowed() }
                    }
                } else if isVideoPkt {
                    let ticks = packet.pointee.duration > 0 ? packet.pointee.duration : videoFallbackDurationPts
                    audioFollowVideoTicksSinceBound = SourceTimestampBounds.sum(audioFollowVideoTicksSinceBound, max(ticks, 0))
                    audioChosenVideoTicks = SourceTimestampBounds.sum(audioChosenVideoTicks, max(ticks, 0))
                }
                // #77: hand the in-band caption-track packet to the observer (read-only). It's a foreign
                // packet (the eia_608/c608 caption stream) and is dropped below, never muxed.
                if pktStreamIdx == closedCaptionStreamIndex, let observe = closedCaptionObserver {
                    observe(packet, closedCaptionStreamTimeBase)
                }
                // Sodalite#32: hand tapped subtitle packets to the session's decode tap, then drop them
                // below as foreign packets. Main demuxer only; side-demuxer indices alias a different space.
                if origin == .main, subtitleTapStreamIndices.contains(pktStreamIdx),
                   let observe = subtitleTapObserver {
                    observe(pktStreamIdx, packet,
                            subtitleTapTimeBases[pktStreamIdx] ?? AVRational(num: 1, den: 1000))
                }
                // #112 rework: hand every embedded subtitle packet to the session's packet store sink,
                // then drop it below as a foreign packet. Main demuxer only, same as the decode tap.
                if origin == .main, subtitlePacketStreamIndices.contains(pktStreamIdx),
                   let sink = subtitlePacketSink {
                    sink(pktStreamIdx, packet,
                         subtitleTapTimeBases[pktStreamIdx] ?? AVRational(num: 1, den: 1000))
                }

                // AE#432: learn each stream's frame stride from its GENUINE timestamps, so a run
                // that arrives without any can be advanced by a plausible interval instead of a
                // single tick. Recorded before the repair below, and never from a repaired value.
                if packet.pointee.dts != Int64.min, isVideoPkt || isAudioPkt {
                    let tb = isVideoPkt ? sourceVideoTbSeconds : audioSourceTbSeconds
                    let cap = tb > 0 ? Int64(Self.maxSynthesizedStrideSeconds / tb) : 0
                    if isVideoPkt {
                        videoSourceStrideTicks = Self.updatedStrideTicks(
                            current: videoSourceStrideTicks, previousDts: lastGenuineVideoSourceDts,
                            dts: packet.pointee.dts, maxStrideTicks: cap,
                            packetsSincePrevious: videoPacketsSinceGenuineDts + 1)
                        lastGenuineVideoSourceDts = packet.pointee.dts
                        videoPacketsSinceGenuineDts = 0
                    } else {
                        audioSourceStrideTicks = Self.updatedStrideTicks(
                            current: audioSourceStrideTicks, previousDts: lastGenuineAudioSourceDts,
                            dts: packet.pointee.dts, maxStrideTicks: cap,
                            packetsSincePrevious: audioPacketsSinceGenuineDts + 1)
                        lastGenuineAudioSourceDts = packet.pointee.dts
                        audioPacketsSinceGenuineDts = 0
                    }
                } else if isVideoPkt {
                    videoPacketsSinceGenuineDts += 1
                } else if isAudioPkt {
                    audioPacketsSinceGenuineDts += 1
                }

                // AE#432: true when this packet reached the loop with no timestamp of its own, so
                // everything downstream that measures time is reading a value the engine invented.
                var timestampsSynthesized = false
                if packet.pointee.dts == Int64.min {
                    let anchor: Int64 = isVideoPkt ? lastVideoSourceDts
                                      : isAudioPkt ? lastAudioSourceDts
                                      : Int64.min
                    if anchor == Int64.min {
                        // No anchor yet. Keyframes (IDR/CRA): pts == dts in decode order, safe to use.
                        // Non-keyframe NOPTS first packet: drop (corrupt seg-0 is worse than a small drop).
                        // Dropping the first IDR would shift DV5's leading SEI and break DV color init (#4).
                        let isKey = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
                        guard isKey, packet.pointee.pts != Int64.min else {
                            continue
                        }
                        packet.pointee.dts = packet.pointee.pts
                    } else if packet.pointee.pts != Int64.min {
                        // dts alone is missing (matroska reconstructs it from ReferenceBlock relations
                        // and fails on some B-frames). pts is the real presentation time and must not
                        // be crossed, so the bump stays minimal.
                        packet.pointee.dts = anchor &+ 1
                    } else {
                        // Neither timestamp survived. One tick per packet is not a presentation time,
                        // it is a frozen clock; advance by this stream's frame interval instead.
                        let strideTb = isVideoPkt ? sourceVideoTbSeconds : audioSourceTbSeconds
                        let stride = Self.repairStrideTicks(
                            packetDuration: packet.pointee.duration,
                            observedStride: isVideoPkt ? videoSourceStrideTicks : audioSourceStrideTicks,
                            fallbackDuration: isVideoPkt ? videoFallbackDurationPts : audioFallbackDurationPts,
                            maxStrideTicks: strideTb > 0 ? Int64(Self.maxSynthesizedStrideSeconds / strideTb) : .max)
                        guard let synthesized = Self.synthesizedDts(anchor: anchor, stride: stride) else {
                            continue
                        }
                        packet.pointee.dts = synthesized
                        packet.pointee.pts = packet.pointee.dts
                        timestampsSynthesized = true
                        if isAudioPkt { SynthesizedAudioTime.mark(packet) }
                        noteSynthesizedTimestamp(strideTicks: stride, isVideo: isVideoPkt)
                    }
                }

                // #74: buffer pre-video-gate audio for in-DTS-order replay once the video gate opens
                // (drained at the loop top), instead of dropping it at the audio gate. On wide-interleave
                // sources (audio muxed ahead of video in file order) the old drop discarded the matching
                // audio, leaving a constant ~1 s A/V desync. Bounded by a byte cap; over the cap the
                // original gate drop below resumes. Applies to head-of-stream (any) and VOD restart/seek:
                // on a seek the matching audio is read during the keyframe scan-forward (gate still
                // closed), and buffering it lets the post-gate restart-target filter pick it from the
                // [target, …] window. Live restart keeps the drop (program-boundary re-anchor handles it).
                if Self.shouldBufferPregateAudio(
                    isAudioPkt: isAudioPkt,
                    audioWaitForVideo: audioWaitForVideo,
                    isHeadOfStream: restartTargetVideoPts == Int64.min,
                    isLive: isLive,
                    bufferedBytes: pregateAudioBufferBytes,
                    packetSize: Int(packet.pointee.size),
                    capBytes: Self.maxPregateAudioBufferBytes,
                    bufferedCount: pregateAudioBuffer.count
                ) {
                    pregateAudioBuffer.append((packet, origin))
                    pregateAudioBufferBytes += Int(packet.pointee.size)
                    pktPtr = nil  // ownership moves to the buffer; freed on replay or teardown
                    continue
                } else if isAudioPkt, audioWaitForVideo,
                          restartTargetVideoPts == Int64.min || !isLive,
                          !pregateAudioOverflowLogged {
                    pregateAudioOverflowLogged = true
                    EngineLog.emit(
                        "[HLSSegmentProducer] pre-gate audio buffer hit the "
                        + "\(Self.maxPregateAudioBufferBytes)-byte / \(Self.maxPregateAudioBufferEntries)-entry "
                        + "cap; dropping further leading audio "
                        + "(wide interleave beyond cap)",
                        category: .session
                    )
                }
                // Timeline rebase: a live program boundary (or, #368, a sequential-origin archive
                // chunk seam) resets source dts to a distant value. Per-frame monotonic gate would
                // bump to lastValid+1, exceed reset pts, and DROP every subsequent packet.
                // Correct repair: rebase OUTPUT dts to one frame past last output; live additionally
                // adds #EXT-X-DISCONTINUITY at the seam.
                if rebasesTimelineOnDiscontinuity, isVideoPkt, lastVideoSourceDts != Int64.min,
                   videoShiftPts != Int64.min, packet.pointee.dts != Int64.min {
                    let jumpTicks = SourceTimestampBounds.difference(packet.pointee.dts, lastVideoSourceDts)
                    let thresholdSeconds = jumpTicks < 0
                        ? Self.discontinuityBackwardThresholdSeconds
                        : Self.discontinuityThresholdSeconds
                    let thresholdTicks = sourceVideoTbSeconds > 0
                        ? Int64(thresholdSeconds / sourceVideoTbSeconds)
                        : Int64.max
                    let isSeam = abs(jumpTicks) >= thresholdTicks
                        || (jumpTicks > 0 && otherStreamMakesShortJump(Double(jumpTicks) * sourceVideoTbSeconds,
                                                                       isVideo: true))
                    if stoppedDuringReadAhead(jumpSeconds: Double(jumpTicks) * sourceVideoTbSeconds) {
                        exitReason = .stopRequested
                        break readLoop
                    }
                    if isSeam {
                        if isSourceReplay(newDts: packet.pointee.dts,
                                          jumpTicks: jumpTicks,
                                          firstSeenDts: firstSeenVideoSourceDts,
                                          tbSeconds: sourceVideoTbSeconds,
                                          stream: "video") {
                            exitReason = .sourceReplay
                            break readLoop
                        }
                        // Behind a short jump ahead, what the guard holds was read past it (`otherStreamMakesShortJump`).
                        resetLiveReplayGuardAtSeam(isVideoSeam: true, holdsNewPictures: jumpTicks > 0
                            && Double(jumpTicks) * sourceVideoTbSeconds < Self.discontinuityThresholdSeconds)
                        let (newShift, continuationDts) = Self.rebasedVideoShift(
                            srcDts: packet.pointee.dts,
                            lastSrcDts: lastVideoSourceDts,
                            oldShift: videoShiftPts,
                            fallbackDurationPts: videoFallbackDurationPts
                        )
                        EngineLog.emit(
                            "[HLSSegmentProducer] video timeline rebase (\(isLive ? "live" : "sequential")): "
                            + "jumpTicks=\(jumpTicks) srcDts=\(packet.pointee.dts) "
                            + "lastSrcDts=\(lastVideoSourceDts) oldShift=\(videoShiftPts) "
                            + "newShift=\(newShift) continuationDts=\(continuationDts)",
                            category: .session
                        )
                        if packedSideAudioClock != nil {
                            // Synth clock free-runs; audio-side inherit will not apply here (timestamps never leap).
                            EngineLog.emit(
                                "[HLSSegmentProducer] WARNING: live video rebase with a "
                                + "packed-audio synth clock active; synthesized side-audio "
                                + "timestamps do NOT follow the jump, A/V sync is lost from "
                                + "this boundary on",
                                category: .session
                            )
                        }
                        videoShiftPts = newShift
                        noCutWatchdog?.noteVideoSeam()
                        audioFollowSeamSinceBound = true
                        // libavformat ending its 33-bit wrap correction is no step of the source: what plays before it plays
                        // on behind it, and a stream that pauses across it is still only pausing.
                        let stepSeconds = abs(Double(jumpTicks % Self.mpegTSWrapTicks) * sourceVideoTbSeconds)
                        let wrapSeconds = Double(Self.mpegTSWrapTicks) * sourceVideoTbSeconds
                        let sourceStepSeconds = min(stepSeconds, wrapSeconds - stepSeconds)
                        let isSourceStep = sourceStepSeconds >= 1
                        if isSourceStep {
                            audioBoundBehindClockStep = true
                            audioClockStepSeconds = sourceStepSeconds
                            chosenAudio.noteStep()
                        }
                        if isSourceStep, !sourceAnnouncesDiscontinuities {
                            // A pause of the bound stream before the step says nothing about what comes behind it.
                            audioFollowVideoTicksSinceBound = 0
                            audioPacketsSinceBoundLast = 0
                            audioChosenPackets = 0
                            audioFollowPacketsSinceBound.removeAll(keepingCapacity: true)
                        }
                        lastVideoSourceDts = packet.pointee.dts - 1  // dts-1 so monotonic gate is a no-op for this packet
                        // Re-anchor leading-B-frame gate to the new program (otherwise every reset-timeline packet drops).
                        if packet.pointee.pts != Int64.min {
                            firstActualVideoPts = packet.pointee.pts
                        }
                        lastRawVideoPts = Int64.min
                        if isLive {
                            // Live consumers get #EXT-X-DISCONTINUITY plus a forced cut. A sequential
                            // chunk seam (#368) wants neither: the archive is content-continuous, the
                            // output timeline stays continuous after the rebase, and the append
                            // playlist's EXTINF comes from real muxed durations. (Both flags feed
                            // only the live segment bookkeeping.)
                            pendingDiscontinuityFlag = true
                            pendingForceCutFlag = true
                        }
                        // Hand seam OUTPUT dts (not video shift) to audio: audio derives its own shift from its OWN srcDts,
                        // so differing audio source bases (Pluto amux: audio near 2^33) are absorbed.
                        if let audio = audioConfig {
                            let seamOutAudioTb = av_rescale_q(
                                continuationDts,
                                sourceVideoTimeBase,
                                audio.sourceTimeBase
                            )
                            if let prior = lastIndependentAudioRebase,
                               Date().timeIntervalSince(prior.at) < Self.rebasePairingWindowSeconds {
                                // Audio crossed first; re-derive shift from recorded boundary srcDts at next audio packet.
                                pendingAudioShiftOverride = (seamOutAudioTb, prior.boundarySrcDts, Date())
                                lastIndependentAudioRebase = nil
                            } else {
                                pendingAudioInheritSeamOut = (seamOutAudioTb, Date())
                            }
                        }
                        // Deferred handoff: shift is at producer edge; AVPlayer renders buffer+holdback later.
                        let seamOutputSeconds = Double(continuationDts) * sourceVideoTbSeconds
                        onLiveTimelineRebase?(newShift, seamOutputSeconds)
                    }
                }
                if rebasesTimelineOnDiscontinuity, isAudioPkt, lastAudioSourceDts != Int64.min,
                   audioShiftPts != Int64.min, packet.pointee.dts != Int64.min,
                   let audio = audioConfig {
                    let jumpTicks = SourceTimestampBounds.difference(packet.pointee.dts, lastAudioSourceDts)
                    let tb = audio.sourceTimeBase
                    let thresholdSeconds = jumpTicks < 0
                        ? Self.discontinuityBackwardThresholdSeconds
                        : Self.discontinuityThresholdSeconds
                    let thresholdTicks = tb.num > 0
                        ? Int64(thresholdSeconds * Double(tb.den) / Double(tb.num))
                        : Int64.max
                    // The stream that stands in behind a short step can start close to where the old one ended.
                    let owesStep = audioOwesClockStep && abs(jumpTicks) < thresholdTicks
                        && sharedClockAudioShift(audioDts: packet.pointee.dts, audio: audio) != nil
                    audioOwesClockStep = false
                    let isSeam = owesStep || abs(jumpTicks) >= thresholdTicks
                        || (jumpTicks > 0 && tb.den > 0
                            && otherStreamMakesShortJump(Double(jumpTicks) * Double(tb.num) / Double(tb.den),
                                                         isVideo: false))
                    if tb.den > 0, stoppedDuringReadAhead(jumpSeconds: Double(jumpTicks) * Double(tb.num) / Double(tb.den)) {
                        exitReason = .stopRequested
                        break readLoop
                    }
                    if isSeam {
                        if !owesStep,
                           isSourceReplay(newDts: packet.pointee.dts,
                                          jumpTicks: jumpTicks,
                                          firstSeenDts: firstSeenAudioSourceDts,
                                          tbSeconds: tb.den > 0
                                              ? Double(tb.num) / Double(tb.den) : 0,
                                          stream: "audio") {
                            exitReason = .sourceReplay
                            break readLoop
                        }
                        resetLiveReplayGuardAtSeam(isVideoSeam: false)
                        if pendingAudioShiftOverride != nil {
                            EngineLog.emit(
                                "[HLSSegmentProducer] audio rebase: discarding stale shift override (new boundary)",
                                category: .session
                            )
                            pendingAudioShiftOverride = nil
                        }
                        let lastOutputDts = SourceTimestampBounds.difference(lastAudioSourceDts, audioShiftPts)
                        // Independent measurement (audio-first boundary): used directly only when no video-derived shift available.
                        let measuredShift = SourceTimestampBounds.difference(
                            packet.pointee.dts, SourceTimestampBounds.sum(
                                lastOutputDts, max(lastAudioDurationTicks, audioFallbackDurationPts, 1)))
                        var newShift = measuredShift
                        var inherited = false
                        var videoDerivedShift: Int64?
                        let stepSeconds = tb.den > 0 ? Double(jumpTicks) * Double(tb.num) / Double(tb.den) : 0
                        if let shared = sharedClockAudioShift(audioDts: packet.pointee.dts, audio: audio,
                                                              audioStepSeconds: owesStep ? nil : stepSeconds) {
                            videoDerivedShift = shared
                        } else if let p = pendingAudioInheritSeamOut,
                                  Date().timeIntervalSince(p.at) < Self.rebasePairingWindowSeconds {
                            // Snap audio onto video timeline via seam-derived shift to absorb differing source bases (amux ads).
                            videoDerivedShift = Self.seamDerivedAudioShift(
                                audioBoundarySrcDts: packet.pointee.dts,
                                seamOutAudioTb: p.seamOutAudioTb
                            )
                        }
                        if let candidate = videoDerivedShift {
                            if let bridge = audio.bridge {
                                // Bridge: free-running encoder restamps continuously; jump its timeline by the residual gap.
                                let driftTicks = Self.bridgeJumpTicks(
                                    fedShift: measuredShift, wantedShift: candidate, leadTicks: bridgeLeadTicks)
                                bridgeLeadTicks += max(0, driftTicks)
                                let tbSec = tb.den > 0
                                    ? Double(tb.num) / Double(tb.den) : 0
                                bridge.noteTimelineJump(
                                    deltaSeconds: Double(driftTicks) * tbSec
                                )
                                inherited = true
                            } else {
                                // Stream-copy: apply candidate verbatim (absolute, not clamped to lastOutputDts).
                                // Delta handoff accumulated A/V drift across SSAI pod creatives (device symptom: seconds late by content return).
                                // Sub-frame overlap at the seam left to OutputTimestampSanitizer; > 0.5 s re-anchors.
                                let rebased = Self.reanchoredAudioShift(
                                    lastOutputDts: lastOutputDts, boundarySrcDts: packet.pointee.dts,
                                    packetDts: packet.pointee.dts, candidateShift: candidate,
                                    timeBase: audio.sourceTimeBase)
                                let overlapTicks = rebased.overlapTicks
                                let maxOverlapTicks = rebased.maxOverlapTicks
                                if rebased.reanchored {
                                    newShift = rebased.shift
                                    EngineLog.emit(
                                        "[HLSSegmentProducer] audio rebase inherit re-anchored: "
                                        + "candidate=\(candidate) overlap=\(overlapTicks) ticks "
                                        + "exceeds \(maxOverlapTicks) (implausible reset)",
                                        category: .session
                                    )
                                } else {
                                    newShift = candidate
                                }
                                inherited = true
                            }
                        } else {
                            // Audio-first boundary: record srcDts for video rebase to re-derive shift from.
                            lastIndependentAudioRebase = (packet.pointee.dts, Date())
                        }
                        pendingAudioInheritSeamOut = nil
                        EngineLog.emit(
                            "[HLSSegmentProducer] audio timeline rebase (\(isLive ? "live" : "sequential")): "
                            + "jumpTicks=\(jumpTicks) srcDts=\(packet.pointee.dts) "
                            + "lastSrcDts=\(lastAudioSourceDts) oldShift=\(audioShiftPts) "
                            + "newShift=\(newShift) "
                            + "(\(inherited ? "video-derived" : "independent"))",
                            category: .session
                        )
                        audioShiftPts = newShift
                        lastAudioSourceDts = packet.pointee.dts - 1
                        // Behind a step nothing is repeated.
                        skipsBridgedOverlap = false
                    } else if let override_ = pendingAudioShiftOverride {
                        // Video rebase arrived after audio rebased independently; correct toward video-derived value.
                        pendingAudioShiftOverride = nil
                        let derivedShift = sharedClockAudioShift(audioDts: packet.pointee.dts, audio: audio)
                            ?? Self.seamDerivedAudioShift(
                                audioBoundarySrcDts: override_.boundarySrcDts,
                                seamOutAudioTb: override_.seamOutAudioTb
                            )
                        if Date().timeIntervalSince(override_.at) < Self.rebasePairingWindowSeconds {
                            if let bridge = audio.bridge {
                                // Bridge: residual between applied and video-derived shift becomes an encoder-timeline jump.
                                let driftTicks = Self.bridgeJumpTicks(
                                    fedShift: audioShiftPts, wantedShift: derivedShift, leadTicks: bridgeLeadTicks)
                                bridgeLeadTicks += max(0, driftTicks)
                                let tbSec = tb.den > 0
                                    ? Double(tb.num) / Double(tb.den) : 0
                                bridge.noteTimelineJump(
                                    deltaSeconds: Double(driftTicks) * tbSec
                                )
                                EngineLog.emit(
                                    "[HLSSegmentProducer] audio rebase corrected via bridge jump (drift=\(driftTicks) ticks)",
                                    category: .session
                                )
                            } else {
                                // Stream-copy: apply seam-derived shift; sub-frame overlap left to OutputTimestampSanitizer;
                                // only > 0.5 s overlap re-anchors.
                                let lastOutputDts = SourceTimestampBounds.difference(lastAudioSourceDts, audioShiftPts)
                                let rebased = Self.reanchoredAudioShift(
                                    lastOutputDts: lastOutputDts, boundarySrcDts: override_.boundarySrcDts,
                                    packetDts: packet.pointee.dts, candidateShift: derivedShift, timeBase: tb)
                                let overlapTicks = rebased.overlapTicks
                                let applied = rebased.shift
                                EngineLog.emit(
                                    "[HLSSegmentProducer] audio rebase corrected to video-derived shift: "
                                    + "old=\(audioShiftPts) new=\(applied)"
                                    + (applied != derivedShift ? " (re-anchored, overlap \(overlapTicks) ticks)" : ""),
                                    category: .session
                                )
                                audioShiftPts = applied
                                lastAudioSourceDts = packet.pointee.dts - 1
                            }
                        } else {
                            EngineLog.emit(
                                "[HLSSegmentProducer] audio rebase: shift override expired unapplied",
                                category: .session
                            )
                        }
                    }
                }
                // Monotonic-dts enforcement (small glitches only, <= 0.5 s): MKV B-frame dts reconstruction can
                // go backward after NOPTS repair. Bump to lastValid+1 if bump does not exceed pts (muxer invariant);
                // otherwise drop the packet (at most one leading B-frame per CRA). Large backward jumps are program
                // boundaries and are left to the timeline rebase; bumping them caused cutter-wedge reloads + A/V drift.
                let monoGlitchVideoTicks = sourceVideoTbSeconds > 0
                    ? Int64(0.5 / sourceVideoTbSeconds) : Int64.max
                if isVideoPkt, lastVideoSourceDts != Int64.min,
                   packet.pointee.dts != Int64.min,
                   packet.pointee.dts <= lastVideoSourceDts,
                   SourceTimestampBounds.difference(lastVideoSourceDts, packet.pointee.dts) <= monoGlitchVideoTicks {
                    let original = packet.pointee.dts
                    let bumped = SourceTimestampBounds.sum(lastVideoSourceDts, 1)
                    let ptsValid = packet.pointee.pts != Int64.min
                    if !ptsValid || bumped <= packet.pointee.pts {
                        packet.pointee.dts = bumped
                        if !loggedFirstDtsBump {
                            loggedFirstDtsBump = true
                            EngineLog.emit(
                                "[HLSSegmentProducer] video dts non-monotonic at source: "
                                + "orig=\(original) lastValid=\(lastVideoSourceDts) "
                                + "pts=\(packet.pointee.pts) → bumped to \(bumped)",
                                category: .session
                            )
                        }
                    } else {
                        // Bump would violate dts<=pts. Drop the packet
                        // rather than feed the muxer a bad combo.
                        if !loggedFirstDtsDrop {
                            loggedFirstDtsDrop = true
                            EngineLog.emit(
                                "[HLSSegmentProducer] video dts unrecoverable, dropping: "
                                + "orig=\(original) lastValid=\(lastVideoSourceDts) "
                                + "pts=\(packet.pointee.pts)",
                                category: .session
                            )
                        }
                        continue
                    }
                }
                let monoGlitchAudioTicks: Int64 = {
                    let tb = audioConfig?.sourceTimeBase
                    guard let tb, tb.num > 0, tb.den > 0 else { return monoGlitchVideoTicks }
                    return Int64(0.5 * Double(tb.den) / Double(tb.num))
                }()
                if isAudioPkt, skipsBridgedOverlap, packet.pointee.dts != Int64.min {
                    let end = SourceTimestampBounds.sum(lastAudioSourceDts, lastAudioDurationTicks)
                    let early = SourceTimestampBounds.difference(end, packet.pointee.dts)
                    if lastAudioSourceDts != Int64.min, let tb = audioConfig?.sourceTimeBase, tb.num > 0, tb.den > 0 {
                        let seconds = Double(early) * Double(tb.num) / Double(tb.den)
                        // Further back is a seam, which the rebase above has answered.
                        if early > lastAudioDurationTicks / 2, seconds < Self.discontinuityBackwardThresholdSeconds { continue }
                        // The other way round the new stream's first packets were passed over before the move. The
                        // bridge would close that hole and play all later sound early.
                        if early < -(lastAudioDurationTicks / 2) {
                            audioConfig?.bridge?.noteTimelineJump(deltaSeconds: -seconds)
                        }
                    }
                    skipsBridgedOverlap = false
                }
                if isAudioPkt, lastAudioSourceDts != Int64.min,
                   packet.pointee.dts != Int64.min,
                   packet.pointee.dts <= lastAudioSourceDts,
                   SourceTimestampBounds.difference(lastAudioSourceDts, packet.pointee.dts) <= monoGlitchAudioTicks {
                    // Same logic for audio. Audio doesn't have B-frame
                    // pts/dts skew so dts <= pts isn't a useful gate;
                    // just bump.
                    let original = packet.pointee.dts
                    packet.pointee.dts = SourceTimestampBounds.sum(lastAudioSourceDts, 1)
                    if !loggedFirstAudioDtsBump {
                        loggedFirstAudioDtsBump = true
                        EngineLog.emit(
                            "[HLSSegmentProducer] audio dts non-monotonic at source: "
                            + "orig=\(original) lastValid=\(lastAudioSourceDts) → bumped to \(packet.pointee.dts)",
                            category: .session
                        )
                    }
                }

                if isVideoPkt {
                    noCutWatchdog?.noteVideoPacket(
                        pts: packet.pointee.pts,
                        isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
                        synthesizedTimestamp: timestampsSynthesized
                    )
                    if firstSeenVideoSourceDts == Int64.min {
                        firstSeenVideoSourceDts = packet.pointee.dts
                    }
                    lastVideoSourceDts = packet.pointee.dts
                    if isLive, let keyframe = keyframePayload(packet) {
                        // Behind a clock restart: does the source repeat itself?
                        if clockRestartCheck.repeatsPlayedMedia(keyframe: keyframe) {
                            logAxisReset(stream: "video", newDts: packet.pointee.dts,
                                         firstSeenDts: firstSeenVideoSourceDts)
                            exitReason = .sourceReplay
                            break readLoop
                        }
                        clockRestartCheck.remember(keyframe: keyframe)
                    }
                } else if isAudioPkt {
                    noCutWatchdog?.noteAudioPacket()
                    if firstSeenAudioSourceDts == Int64.min {
                        firstSeenAudioSourceDts = packet.pointee.dts
                    }
                    if packet.pointee.duration > 0 { lastAudioDurationTicks = packet.pointee.duration }
                    lastAudioSourceDts = packet.pointee.dts
                }

                if !isVideoPkt && !isAudioPkt {
                    noCutWatchdog?.noteForeignPacket(streamIndex: pktStreamIdx)
                    continue
                }

                // Scan-forward gate: wait for AV_PKT_FLAG_KEY (matroska seek can land 100+ ms early and
                // SimpleBlock keyframe bit can be off for an IDR in the Cues index). Initial-start also
                // waits: first packet is not always a sync sample (Bluey MKV: dts=0 pts=33, no key flag,
                // seg-0 rejected by AVPlayer with -12860 indefinite stall). The target is a plan-boundary
                // PTS, so the packet is judged by presentation time (AE#169 round 3): comparing DTS
                // dropped the anchor IRAP itself under B-frame reorder, and at the file tail no later
                // IRAP exists to rescue the miss, starving the unbounded VOD gate to EOF.
                if isVideoPkt {
                    if firstActualVideoDts == Int64.min {
                        let isKey = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
                        let targetSatisfied = Self.videoGateTargetSatisfied(
                            pts: packet.pointee.pts, dts: packet.pointee.dts,
                            targetPts: effectiveGateTargetPts, reachTicks: isKey && !isLive ? restartGateReachTicks : 0)
                        // #133: on a live H.264 Annex-B mid-stream join, opening on a bare keyframe flag is not
                        // enough. A join packet must carry a decodable access unit (in-band SPS+PPS and an
                        // IDR or immediate intra recovery point, AE#627); otherwise the decoder renders references
                        // it never received (green frames) or, when the probe joined before any SPS and left codecpar at 0x0, the first muxer alloc gets 0x0
                        // dimensions and avformat_write_header fails -22, dead-ending the channel. The bounded
                        // live timeout below covers the miss (keyframeStarvation -> reopen), unlike muxerFailed.
                        // AE#1269: a producer rebuilt after a reopen starts from the codec the session
                        // probed, while the channel may have switched since. A keyframe of the other
                        // codec opens the gate and builds the first init in that codec.
                        let joinSwitch: ReconstructedVideoConfig? = (isLive && isKey && targetSatisfied
                            && a53NALFraming == .annexB)
                            ? packet.pointee.data.flatMap { data in
                                Self.liveCodecSwitch(
                                    from: videoConfig.codecpar.pointee.codec_id,
                                    accessUnit: UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
                            } : nil
                        let joinConfig = joinSwitch ?? ((h264AnnexBJoin && isKey && targetSatisfied)
                            ? extractJoinVideoConfig(packet) : nil)
                        let joinGateSatisfied = !h264AnnexBJoin || joinConfig != nil
                        guard isKey, targetSatisfied, joinGateSatisfied else {
                            if isKey {
                                let ts = packet.pointee.pts != Int64.min
                                    ? packet.pointee.pts : packet.pointee.dts
                                if ts != Int64.min { notePregateDroppedKeyframe(pts: ts) }
                                pregateKeyDropCount += 1
                            }
                            // AE#408: the scan has reached ground already known to carry no sync
                            // sample (the boundary itself on the first pass, the abandoned aim after
                            // that) on a packet that cannot open a segment, so nothing between the
                            // current aim and the boundary can cover it. Re-aim now rather than read
                            // the whole drought to find that out. The comparison is never against the
                            // current aim: an aim is a probe position and claims nothing, so a non-key
                            // packet sitting on one is not evidence.
                            if !isKey, sourceVideoTbSeconds > 0,
                               Self.boundaryProvenNotRandomAccess(
                                   droppedPts: packet.pointee.pts != Int64.min
                                       ? packet.pointee.pts : packet.pointee.dts,
                                   targetPts: gateProvenEmptyFromPts,
                                   sawKeyframeBeforeTarget: lastPregateDroppedKeyframePts != Int64.min,
                                   graceTicks: Int64(Self.boundaryProbeGraceSeconds / sourceVideoTbSeconds),
                                   followsPlaylist: boundaryFollowsPlaylist),
                               reanchorGateBelowBoundary(reason: "no sync sample covers it") {
                                continue
                            }
                            pregateVideoDropCount += 1
                            if pregateVideoDropCount == 1 {
                                pregateWaitStart = Date()
                            }
                            if pregateVideoDropCount - lastPregateVideoLog >= Self.pregateLogInterval {
                                lastPregateVideoLog = pregateVideoDropCount
                                let awaiting = (isKey && targetSatisfied && h264AnnexBJoin)
                                    ? "SPS/PPS + entry-point access unit" : "video keyframe"
                                EngineLog.emit(
                                    "[HLSSegmentProducer] still waiting for \(awaiting): "
                                    + "dropped=\(pregateVideoDropCount) (keyframes=\(pregateKeyDropCount)) "
                                    + "lastDts=\(packet.pointee.dts) lastPts=\(packet.pointee.pts) "
                                    + "isKey=\(isKey) "
                                    + "target=\(effectiveGateTargetPts)"
                                    + (effectiveGateTargetPts != restartTargetVideoPts
                                        ? " (re-aimed from boundary \(restartTargetVideoPts))" : "")
                                    + " baseIndex=\(baseIndex)",
                                    category: .session
                                )
                            }
                            // Live bounded wait: mis-flagged TS would starve forever. VOD keeps unbounded wait.
                            if isLive, let started = pregateWaitStart,
                               Date().timeIntervalSince(started) > Self.liveKeyframeGateTimeoutSeconds {
                                EngineLog.emit(
                                    "[HLSSegmentProducer] live keyframe gate timed out after "
                                    + "\(Int(Self.liveKeyframeGateTimeoutSeconds))s "
                                    + "(dropped=\(pregateVideoDropCount), keyframes=\(pregateKeyDropCount)); "
                                    + "exiting pump for reopen",
                                    category: .session
                                )
                                packetCounterLock.lock()
                                _starvedVideoDrops = pregateVideoDropCount
                                packetCounterLock.unlock()
                                exitReason = .keyframeStarvation
                                break readLoop
                            }
                            continue
                        }
                        // AE#408: this keyframe opens a segment whose playlist entry starts at the
                        // boundary. Opening it well past that makes the segment carry content from the
                        // far side of the gap under the boundary's own name, and every seek into it
                        // lands that far off. Go back for a sync sample that covers the start instead.
                        if sourceVideoTbSeconds > 0,
                           Self.shouldReanchorBeforeOpening(
                               keyframePts: packet.pointee.pts != Int64.min
                                   ? packet.pointee.pts : packet.pointee.dts,
                               boundaryPts: restartTargetVideoPts,
                               toleranceTicks: Self.boundaryOpenToleranceTicks(
                                   reorderFrames: videoConfig.codecpar.pointee.video_delay,
                                   frameDurationPts: videoFallbackDurationPts,
                                   floorTicks: Int64(Self.boundaryOpenToleranceSeconds(
                                       followsPlaylist: boundaryFollowsPlaylist) / sourceVideoTbSeconds),
                                   planAxis: planBoundaryAxis),
                               attemptsUsed: gateBackoffAttempts,
                               maxAttempts: Self.gateBackoffStepsSeconds.count),
                           reanchorGateBelowBoundary(reason: "its first sync sample presents "
                               + "\(String(format: "%.2f", Double((packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts) &- restartTargetVideoPts) * sourceVideoTbSeconds))s later") {
                            continue
                        }
                        // #133: probe joined before any SPS (codecpar 0x0). Backfill the first muxer's video
                        // config from the gating IDR's in-band SPS/PPS so avformat_write_header gets real
                        // dimensions instead of failing -22.
                        if let joinConfig,
                           joinSwitch != nil
                            || videoConfig.codecpar.pointee.width == 0 || videoConfig.codecpar.pointee.height == 0 {
                            if let joinSwitch {
                                EngineLog.emit(
                                    "[HLSSegmentProducer] AE#1269 joined on a codec change: the source now sends "
                                    + "\(String(cString: avcodec_get_name(joinSwitch.codec))) "
                                    + "\(joinSwitch.width)x\(joinSwitch.height), first init built in it",
                                    category: .session)
                            }
                            pendingJoinVideoConfig = joinConfig
                            pendingJoinIsCodecChange = joinSwitch != nil
                            if joinSwitch == nil { EngineLog.emit(
                                "[HLSSegmentProducer] live join: reconstructed video config "
                                + "\(joinConfig.width)x\(joinConfig.height) from in-band SPS/PPS "
                                + "(probe codecpar was 0x0)",
                                category: .session
                            ) }
                        }
                        firstActualVideoDts = packet.pointee.dts
                        markVideoGateOpened()
                        firstActualVideoPts = packet.pointee.pts != Int64.min
                            ? packet.pointee.pts
                            : packet.pointee.dts
                        if isLive, lastLiveSegmentFinalizeAt == nil {
                            stampLiveSegmentFinalize()
                        }
                        // AE#408: a re-aimed gate opens BELOW the segment's advertised start. Pinning
                        // that frame to the advertised start would relabel the whole item axis by the
                        // backoff, trading a late landing for an early one; keeping its own timestamp
                        // costs an overlap with the previous segment instead, which is the direction
                        // AVPlayer absorbs (a HOLE at the advertised start is what stalls it, and that
                        // is what the pin exists for when the gate opens late).
                        let pinnedTfdtPts = Self.pinnedFirstTfdtPts(
                            actualFirstDts: firstActualVideoDts,
                            desiredTfdtPts: desiredFirstVideoTfdtPts,
                            planAnchorPts: planAnchorVideoPts)
                        videoShiftPts = SourceTimestampBounds.difference(firstActualVideoDts, pinnedTfdtPts)
                        if audioWaitForVideo, let audio = audioConfig {
                            // Rescale into SOURCE audio TB (not encoder TB): FLAC bridge exposes this mismatch;
                            // using inputTimeBase landed the target 48x too far for bridged DTS sources.
                            restartTargetAudioDts = av_rescale_q(
                                firstActualVideoDts,
                                sourceVideoTimeBase,
                                audio.sourceTimeBase
                            )
                            audioWaitForVideo = false
                        }
                        EngineLog.emit(
                            "[HLSSegmentProducer] video gate open: "
                            + "actual=\(firstActualVideoDts) "
                            + "anchorPts=\(firstActualVideoPts) "
                            + "target=\(restartTargetVideoPts) "
                            + (effectiveGateTargetPts != restartTargetVideoPts
                                ? "reaimedTo=\(effectiveGateTargetPts) " : "")
                            + "desired=\(desiredFirstVideoTfdtPts) "
                            + (pinnedTfdtPts != desiredFirstVideoTfdtPts
                                ? "pinnedTo=\(pinnedTfdtPts) " : "")
                            + "shift=\(videoShiftPts) "
                            + (Self.presentedShiftPts(actualFirstPts: firstActualVideoPts,
                                                      desiredTfdtPts: desiredFirstVideoTfdtPts) != videoShiftPts
                                ? "presentedShift=\(Self.presentedShiftPts(actualFirstPts: firstActualVideoPts, desiredTfdtPts: desiredFirstVideoTfdtPts)) " : "")
                            // AE#418 round 5: the composition needs this, so the line that publishes
                            // the shift names it too. Zero on a source without frame reordering.
                            + (Self.presentationLeadPts(actualFirstPts: firstActualVideoPts,
                                                        actualFirstDts: firstActualVideoDts) != 0
                                ? "lead=\(Self.presentationLeadPts(actualFirstPts: firstActualVideoPts, actualFirstDts: firstActualVideoDts)) " : "")
                            // #133 follow-up diag: PID + reconstruct state per epoch, so retest logs separate a
                            // same-PID mid-stream parameter-set change from a reopen storm (each reopen is a fresh
                            // gate-open here; a same-PID change is NOT, it stays in one epoch and rotates in place).
                            + "videoPID=\(videoStreamIndex) reconstructed=\(pendingJoinVideoConfig != nil)",
                            category: .session
                        )
                        // AE#418: what the HOST folds is not the muxer's shift. Measured with
                        // `play --picture-probe` against a picture that states its own source time:
                        // AVPlayer presents a segment at the position the PLAYLIST gives it, not at
                        // the tfdt the segment carries, so a gate that opened below its boundary has
                        // its content presented that far late whatever it wrote. The muxer's shift
                        // stays what it is (it is the source-to-item offset for the bytes), and the
                        // axis the clock folds with is measured against the ADVERTISED start, which
                        // is where AVPlayer will put the frame. The two coincide on a pinned (late)
                        // gate, which is why publishing the mux shift held until the early-opening
                        // gate landed in 6.40.0. Same reason the seam activates at the advertised
                        // start: the stretch below it still belongs to the previous epoch on screen.
                        onVideoShiftKnown?(
                            Self.presentedShiftPts(
                                actualFirstPts: firstActualVideoPts,
                                desiredTfdtPts: desiredFirstVideoTfdtPts),
                            desiredFirstVideoTfdtPts,
                            videoShiftPts)
                        // #133 follow-up: the gating IDR's in-band SPS/PPS back this epoch's muxer avcC. Establish
                        // the baseline so a later same-PID parameter-set change (encoder restart / regional splice)
                        // is detected against it. joinConfig is non-nil only in the h264AnnexBJoin scope.
                        if let joinConfig {
                            activeMuxerVideoExtradata = joinConfig.extradata
                        }
                    } else {
                        // Drop HEVC RASL leading B-frames: open-GOP CRA emits B-frames with pts before CRA.pts
                        // that reference pre-CRA frames not in our stream (AVPlayer stalls in waitingToPlay forever).
                        if firstActualVideoPts != Int64.min,
                           packet.pointee.pts != Int64.min,
                           packet.pointee.pts < firstActualVideoPts {
                            if !loggedFirstLeadingDrop {
                                loggedFirstLeadingDrop = true
                                EngineLog.emit(
                                    "[HLSSegmentProducer] drop pre-keyframe "
                                    + "leading B-frame: pts=\(packet.pointee.pts) "
                                    + "dts=\(packet.pointee.dts) "
                                    + "anchor=\(firstActualVideoPts) "
                                    + "(open-GOP RASL)",
                                    category: .session
                                )
                            }
                            continue
                        }
                        // #133 follow-up: gate is open; watch mid-stream keyframes for an in-band SPS/PPS change on
                        // the SAME video PID. The fMP4 avcC froze at write_header, so without a versioned re-init the
                        // new slices decode against a stale avcC (recurring green frames + "non-existing PPS" bursts,
                        // exactly the UK-DVB-via-Xtream report). Route it through the same EXT-X-MAP rotation SSAI uses,
                        // parsing the sets ourselves so it fires whether or not the demuxer emits NEW_EXTRADATA.
                        if isLive, muxerVideoCodec == AV_CODEC_ID_H264, a53NALFraming == .annexB,
                           (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
                           !pendingVideoProgramSwitch,
                           let incoming = extractAdVideoConfig(packet),
                           Self.parameterSetsDiverged(active: activeMuxerVideoExtradata, incoming: incoming.extradata) {
                            samePIDReinitCount += 1
                            EngineLog.emit(
                                "[HLSSegmentProducer] same-PID in-band parameter-set change #\(samePIDReinitCount) "
                                + "on video PID stream=\(videoStreamIndex) "
                                + "(\(incoming.width)x\(incoming.height), "
                                + "\(activeMuxerVideoExtradata?.count ?? 0)->\(incoming.extradata.count) B SPS/PPS); "
                                + "forcing a discontinuity cut + versioned init so the new avcC matches the slices",
                                category: .session
                            )
                            pendingDiscontinuityFlag = true
                            pendingForceCutFlag = true
                            pendingVideoProgramSwitch = true
                            pendingReinitIsAdCreative = false
                            pendingAdVideoConfig = incoming
                            activeMuxerVideoExtradata = incoming.extradata
                        }
                        // AE#1269: an IPTV feed that switches source behind one connection can change the
                        // video codec on the same PID (HEVC 1080p50 to H.264 720p25). The muxer's sample
                        // entry still describes the old codec, so AVPlayer decodes nothing from the seam on
                        // while audio plays. Rotate to a versioned init built from the new parameter sets,
                        // the same EXT-X-MAP path an SSAI ad creative takes.
                        if isLive, a53NALFraming == .annexB,
                           (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
                           !pendingVideoProgramSwitch,
                           let data = packet.pointee.data, packet.pointee.size > 0,
                           let incoming = Self.liveCodecSwitch(
                            from: muxerVideoCodec,
                            accessUnit: UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))) {
                            liveCodecSwitchCount += 1
                            EngineLog.emit(
                                "[HLSSegmentProducer] same-PID codec change #\(liveCodecSwitchCount) on video PID "
                                + "stream=\(videoStreamIndex): \(String(cString: avcodec_get_name(muxerVideoCodec))) -> "
                                + "\(String(cString: avcodec_get_name(incoming.codec))) "
                                + "\(incoming.width)x\(incoming.height); forcing a discontinuity cut + versioned init",
                                category: .session
                            )
                            pendingDiscontinuityFlag = true
                            pendingForceCutFlag = true
                            pendingVideoProgramSwitch = true
                            // A new codec carries its own signaling: the old one's DV record, colour and
                            // extradata overrides describe a stream that is gone.
                            pendingReinitIsAdCreative = true
                            pendingReinitIsCodecChange = true
                            pendingAdVideoConfig = incoming
                            activeMuxerVideoExtradata = incoming.extradata
                            // The P7 conversion and the RPU filler act on packets as they are read, so
                            // they stop here, on the first packet of the new codec. The caption parser
                            // acts at write time and follows the muxer (adoptMuxerVideoCodec).
                            convertP7Active = false
                            rpuGapFiller = nil
                        }
                    }
                }
                if isAudioPkt {
                    if audioWaitForVideo {
                        pregateAudioDropCount += 1
                        if pregateAudioDropCount - lastPregateAudioLog >= Self.pregateLogInterval {
                            lastPregateAudioLog = pregateAudioDropCount
                            EngineLog.emit(
                                "[HLSSegmentProducer] audio waiting for video gate: "
                                + "dropped=\(pregateAudioDropCount) "
                                + "lastDts=\(packet.pointee.dts) baseIndex=\(baseIndex)",
                                category: .session
                            )
                        }
                        continue
                    }
                    if restartTargetAudioDts != Int64.min && firstActualAudioDts == Int64.min {
                        let meetsTarget = packet.pointee.dts != Int64.min
                            && packet.pointee.dts >= restartTargetAudioDts
                        // Live escape: backward PCR wrap between video gate-open and first audio packet strands the target
                        // in the old clock domain (permanently silent). Timeout + accept; VOD keeps unbounded wait.
                        var escape = false
                        if isLive, !meetsTarget {
                            if audioGateWaitStart == nil { audioGateWaitStart = Date() }
                            if let started = audioGateWaitStart,
                               Date().timeIntervalSince(started) > Self.liveAudioGateTimeoutSeconds {
                                EngineLog.emit(
                                    "[HLSSegmentProducer] live audio gate timed out after "
                                    + "\(Int(Self.liveAudioGateTimeoutSeconds))s "
                                    + "(dropped=\(pregateAudioDropCount) dts=\(packet.pointee.dts) "
                                    + "target=\(restartTargetAudioDts)); accepting current packet",
                                    category: .session
                                )
                                escape = packet.pointee.dts != Int64.min
                            }
                        }
                        guard meetsTarget || escape else {
                            pregateAudioDropCount += 1
                            if pregateAudioDropCount - lastPregateAudioLog >= Self.pregateLogInterval {
                                lastPregateAudioLog = pregateAudioDropCount
                                EngineLog.emit(
                                    "[HLSSegmentProducer] audio waiting for target dts: "
                                    + "dropped=\(pregateAudioDropCount) "
                                    + "lastDts=\(packet.pointee.dts) "
                                    + "target=\(restartTargetAudioDts) baseIndex=\(baseIndex)",
                                    category: .session
                                )
                            }
                            continue
                        }
                    }
                    if firstActualAudioDts == Int64.min {
                        firstActualAudioDts = packet.pointee.dts
                        let audioTb = audioConfig?.sourceTimeBase ?? AVRational(num: 1, den: 1000)
                        if restartTargetVideoPts == Int64.min {
                            // Head-of-stream: inherit video's shift so the audio-minus-video offset survives (Cars: EAC3 +256 ms).
                            // Snapping to desired=0 would pull the entire audio track ahead of picture.
                            audioShiftPts = av_rescale_q(
                                videoShiftPts,
                                sourceVideoTimeBase,
                                audioTb
                            )
                            pendingAudioInheritSeamOut = nil
                        } else {
                            // Restart: inherit the session mapping exactly like head-of-stream. The old snap onto
                            // the video seam (firstActualAudioDts - desiredFirstAudioTfdtPts) compensated for the
                            // fresh muxer zero-basing each restart epoch; with tfdt continuity (frag_discont) the
                            // snap itself became the divergence: it moved audio off the source frame grid by up to
                            // one frame per epoch and skewed the shift fold-back in segmentIndex(forSourcePts:) by
                            // the same amount, so a restarted segment carried a different audio timeline (and a
                            // different boundary frame) than continuous production.
                            audioShiftPts = av_rescale_q(
                                videoShiftPts,
                                sourceVideoTimeBase,
                                audioTb
                            )
                        }
                        let gapInAudioTb: Int64
                        if restartTargetVideoPts == Int64.min {
                            gapInAudioTb = 0
                        } else {
                            gapInAudioTb = restartTargetAudioDts == Int64.min
                                ? 0
                                : SourceTimestampBounds.difference(firstActualAudioDts, restartTargetAudioDts)
                        }
                        let gapMs = audioTb.den > 0
                            ? Double(gapInAudioTb) * Double(audioTb.num) * 1000.0 / Double(audioTb.den)
                            : 0
                        self.setLastAVGapMs(gapMs)
                        if audioTb.den > 0, sourceVideoTimeBase.den > 0, firstActualVideoDts != Int64.min {
                            let audioTicks = SourceTimestampBounds.difference(firstActualAudioDts, audioShiftPts)
                            let videoTicks = SourceTimestampBounds.difference(firstActualVideoDts, videoShiftPts)
                            if let late = LateAudioStart(
                                videoSeconds: Double(videoTicks) * Double(sourceVideoTimeBase.num)
                                    / Double(sourceVideoTimeBase.den),
                                audioSeconds: Double(audioTicks) * Double(audioTb.num) / Double(audioTb.den)) {
                                self.onLateAudioStart?(late)
                            }
                        }
                        EngineLog.emit(
                            "[HLSSegmentProducer] audio gate open: "
                            + "actual=\(firstActualAudioDts) "
                            + "target=\(restartTargetAudioDts) "
                            + "desired=\(desiredFirstAudioTfdtPts) "
                            + "shift=\(audioShiftPts) "
                            + "gapMs=\(String(format: "%.1f", gapMs))",
                            category: .session
                        )
                        if abs(gapMs) > 50 {
                            EngineLog.emit(
                                "[HLSSegmentProducer] WARNING: audio gate "
                                + "opened \(String(format: "%.1f", gapMs)) ms "
                                + "after video gate (baseIndex=\(baseIndex)). "
                                + "Audio content for seg-\(baseIndex)'s first "
                                + "video frame is offset from the video by "
                                + "this much, expect A/V drift to be audible.",
                                category: .session
                            )
                        }
                    }
                }

                // Live PTS discontinuity detection on raw (pre-shift) pts. Above NOPTS-repair (+1 tick) and frame-interval scales.
                if isVideoPkt, isLive, firstActualVideoDts != Int64.min,
                   packet.pointee.pts != Int64.min {
                    let rawPts = packet.pointee.pts
                    if lastRawVideoPts != Int64.min {
                        let deltaTicks = SourceTimestampBounds.difference(rawPts, lastRawVideoPts)
                        let deltaSeconds = Double(deltaTicks) * sourceVideoTbSeconds
                        if abs(deltaSeconds) >= Self.discontinuityThresholdSeconds {
                            pendingDiscontinuityFlag = true
                            pendingForceCutFlag = true
                            if !loggedFirstDiscontinuity {
                                loggedFirstDiscontinuity = true
                                EngineLog.emit(
                                    "[HLSSegmentProducer] live PTS discontinuity detected: "
                                    + "prevRawPts=\(lastRawVideoPts) rawPts=\(rawPts) "
                                    + "delta=\(String(format: "%.2f", deltaSeconds))s "
                                    + "(threshold=\(String(format: "%.1f", Self.discontinuityThresholdSeconds))s); "
                                    + "next segment will carry #EXT-X-DISCONTINUITY",
                                    category: .session
                                )
                            }
                        }
                    }
                    lastRawVideoPts = rawPts
                }

                let activeShift: Int64 = isVideoPkt ? videoShiftPts : audioShiftPts
                if activeShift != Int64.min && activeShift != 0 {
                    if packet.pointee.dts != Int64.min {
                        packet.pointee.dts = SourceTimestampBounds.difference(packet.pointee.dts, activeShift)
                    }
                    if packet.pointee.pts != Int64.min {
                        packet.pointee.pts = SourceTimestampBounds.difference(packet.pointee.pts, activeShift)
                    }
                }

                // Defense in depth: the audio gate anchors head-of-stream audio at the video anchor,
                // so audio reaching here is non-negative in practice; rescale rounding between the
                // gate target and the inherited shift (or an exotic source) can still yield a
                // marginally negative out-dts. The muxer no longer absorbs negatives
                // (avoid_negative_ts=disabled so restarts can continue the timeline; tfdt is
                // unsigned), so drop such frames outright.
                if !isVideoPkt, packet.pointee.dts != Int64.min, packet.pointee.dts < 0 {
                    droppedLeadingAudioCount += 1
                    if droppedLeadingAudioCount == 1 {
                        EngineLog.emit(
                            "[HLSSegmentProducer] dropping leading audio before the video anchor "
                            + "(out dts=\(packet.pointee.dts)); the output timeline starts at 0",
                            category: .session
                        )
                    }
                    continue
                }

                // Only packets that passed the live gates and output timestamp checks enter the
                // history. Their original source signature was captured before timestamp repair.
                if let sample = replaySample {
                    liveReplayGuard.record(sample.signature, sourceSeconds: sample.seconds)
                }

                if isVideoPkt {
                    // The metadata observer sees the packet as read, before the conversion and gap fill below.
                    let sourceMetadata = captureSourceMetadata(packet)
                    if !loggedFirstVideoPktInfo {
                        loggedFirstVideoPktInfo = true
                        EngineLog.emit(
                            "[HLSSegmentProducer] first video pkt: "
                            + "dts=\(packet.pointee.dts) pts=\(packet.pointee.pts) "
                            + "duration=\(packet.pointee.duration) size=\(packet.pointee.size) "
                            + "(fallback=\(videoFallbackDurationPts) in srcVideoTb)",
                            category: .session
                        )
                    }
                    if convertP7Active {
                        // The enhancement-route tap copies the packet while it still carries its
                        // enhancement layer; the write below says when the stream shows it.
                        if let tap = videoPacketTapProvider?() {
                            if !startedVideoPacketTap {
                                startedVideoPacketTap = true
                                tap.begin(codecpar: videoCodecparForTap, timeBase: sourceVideoTimeBase, epoch: epoch)
                            }
                            tap.stash(sourceKey: packet.pointee.pts, packet: packet)
                        }
                        // Probe the enhancement-layer type once (latching on the first RPU seen, before
                        // conversion strips it); a FEL source loses refinement in the P8.1 conversion.
                        #if DolbyVisionFelCurves
                        let alreadyConverted = felFoldConverted
                        #else
                        let alreadyConverted = false
                        #endif
                        if !loggedEnhancementLayerType, !alreadyConverted,
                           let elType = DoviRpuConverter.enhancementLayerType(
                               packet, framing: a53NALFraming) {
                            loggedEnhancementLayerType = true
                            if elType == "FEL" {
                                EngineLog.emit(
                                    "[HLSSegmentProducer] DV P7 source carries a Full Enhancement Layer (FEL); "
                                    + "it is discarded in the P8.1 conversion, so some highlight/detail refinement "
                                    + "is lost versus a native P7 player",
                                    category: .session
                                )
                            }
                        }
                        if !alreadyConverted, !DoviRpuConverter.convertPacketToProfile81(
                            packet, framing: a53NALFraming) {
                            if !loggedP7ConversionFailure {
                                loggedP7ConversionFailure = true
                                EngineLog.emit(
                                    "[HLSSegmentProducer] DV P7->8.1 conversion failed for a packet; dropped the RPU. "
                                    + "Inside a Dolby Vision run the frame carries the previous RPU, "
                                    + "else it degrades to the HDR10 base",
                                    category: .session
                                )
                            }
                        }
                    }
                    if let injector = hdr10PlusDolbyVisionInjector {
                        // Ahead of the cutter and the muxer, so the RPU is in the sample the segment carries.
                        let outcome = injector.process(packet, framing: a53NALFraming)
                        if !loggedHDR10PlusDolbyVision {
                            loggedHDR10PlusDolbyVision = true
                            let what: String
                            switch outcome {
                            case .injected:
                                what = "Profile 8.1 RPU appended per picture, derived from its HDR10+"
                            case .alreadyDolbyVision:
                                what = "the source already carries RPUs; left as they are"
                            case .noRPU:
                                what = "no RPU for the first picture (libdovi refused the configuration or the "
                                    + "packet holds no picture); see the generator's error if it repeats"
                            case .unsupportedFraming:
                                what = "none: the video packets use a length prefix other than 4 bytes"
                            }
                            EngineLog.emit("[HLSSegmentProducer] HDR10+ -> Dolby Vision: \(what)", category: .session)
                        }
                    }
                    if rpuGapFiller?.process(packet, isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0) == .filled,
                       !loggedRPUGapFill {
                        loggedRPUGapFill = true
                        EngineLog.emit(
                            "[HLSSegmentProducer] Dolby Vision frame without an RPU (pts=\(packet.pointee.pts)); "
                            + "carrying the previous RPU onto it and every later gap, or AVPlayer drops the frame "
                            + "and all that reference it",
                            category: .session
                        )
                    }
                    // Live: keyframe cutter uses shifted pts. VOD: unused; routing uses prev.dts at look-behind site.
                    let isVideoKeyframe = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
                    // #731: a bridge that encodes on its own queue hands packets back a feed or more
                    // late, and they are routed by the cutter (sequential origins) and the open muxer
                    // (the `max` in `ensureMuxer`). Settle it before this packet advances the cutter
                    // or the look-behind write below cuts, so every packet is routed where a
                    // synchronous encode routed it. A cut the audio starts itself writes in order.
                    if !isLive, let audio = audioConfig, let bridge = audio.bridge {
                        let advancesCutter = audioFollowsVideoCut && isVideoKeyframe
                            && vodCutter.peekIndex(
                                pts: planBoundaryAxis.timestamp(dts: packet.pointee.dts, pts: packet.pointee.pts),
                                isKeyframe: true) != vodCutter.current
                        let lookBehindCuts = pendingVideoPkt != nil && currentMuxer != nil
                            && pendingVideoSegIndex > currentMuxerSegmentIndex
                        if advancesCutter || lookBehindCuts, !writeBridgedAudio(bridge.settle(), audio: audio) {
                            exitReason = .muxerFailed
                            break readLoop
                        }
                    }
                    // VOD now cuts keyframe-gated like live (and like FFmpeg's hls muxer): a segment opens
                    // at the IRAP that reaches its plan boundary, so the IRAP is the segment's first sample
                    // and its open-GOP RASL leading pictures stay with it (#92). Routing by DTS against PTS
                    // boundaries used to drop the IRAP (dts < pts) into the previous segment.
                    // #358 / AE#561: the VOD plan's boundaries ARE the container's index entries, and
                    // what an entry's timestamp means depends on the container: decode times from a
                    // mov/mp4 sample table, presentation times from a Matroska Cue. The gate compares
                    // on the plan's own axis (`PlanBoundaryAxis`), because either mismatch costs a
                    // segment its IRAP: a presentation packet against decode boundaries let a keyframe
                    // reach boundaries beyond its own (#358), a decode packet against presentation
                    // boundaries let no keyframe reach its own at all (AE#561). Keyframe gating itself
                    // is unchanged, so #92 holds: the IRAP is the segment's first sample and its
                    // open-GOP RASL pictures still follow it in decode order.
                    let thisVideoSeg = isLive
                        ? liveVideoSegmentIndex(pts: packet.pointee.pts, dts: packet.pointee.dts, isKeyframe: isVideoKeyframe)
                        : vodCutter.index(pts: planBoundaryAxis.timestamp(dts: packet.pointee.dts,
                                                                          pts: packet.pointee.pts),
                                          isKeyframe: isVideoKeyframe)
                    if !isLive {
                        videoPlanHead = max(videoPlanHead, planBoundaryAxis.timestamp(
                            dts: packet.pointee.dts, pts: packet.pointee.pts))
                    }
                    let nowNanos = DispatchTime.now().uptimeNanoseconds
                    if thisVideoSeg != pumpQoSLastSeg || nowNanos >= pumpQoSNextCheckNanos {
                        pumpQoSLastSeg = thisVideoSeg
                        pumpQoSNextCheckNanos = nowNanos + 1_000_000_000
                        measurePumpRelaxationRate(nowNanos: nowNanos, dts: packet.pointee.dts)
                        retunePumpQoS()
                    }
                    if let prev = pendingVideoPkt {
                        let prevSeg = pendingVideoSegIndex
                        // Newest muxed frame time, recorded per PACKET. Recording it at the ledger
                        // site below (which only fires when a segment opens) left it equal to the
                        // last segment's start, so the EOF tail EXTINF's "real span" branch could
                        // never be true and every archive's final segment was advertised at the
                        // full cut target no matter how little media it held.
                        if onSequentialSegmentFinalized != nil, prev.pointee.dts != Int64.min,
                           sourceVideoTbSeconds > 0 {
                            lastMuxedItemAxisSeconds = Double(prev.pointee.dts) * sourceVideoTbSeconds
                        }
                        // #65 ledger: at each VOD segment open, map the segment's item-axis start (what AVPlayer and
                        // currentTime see) to the TRUE source content muxed there. drift = actual source - planned
                        // source for this index; non-zero means the presented frame leads the clock (Root B positively
                        // confirmed, with the exact idx/epoch). Zero across the whole burst means there is no
                        // content-vs-clock offset and the reported 6 s is the stall/frozen-clock artifact instead.
                        if !isLive, prevSeg != vodLedgerLastRoutedSeg, prev.pointee.dts != Int64.min,
                           sourceVideoTbSeconds > 0 {
                            vodLedgerLastRoutedSeg = prevSeg
                            let shiftTicks = videoShiftPts == Int64.min ? 0 : videoShiftPts
                            let outDts = prev.pointee.dts
                            if onSequentialSegmentFinalized != nil {
                                let startSec = Double(outDts) * sourceVideoTbSeconds
                                vodSegmentStartByIndex[prevSeg] = startSec
                                // The previous segment's REAL duration is final the moment this
                                // one's start is known; the report pairs with its capture. Plan
                                // indices a long GOP skipped report as zero-duration holes.
                                if lastSeqLedgerSeg != Int.min, lastSeqLedgerSeg < prevSeg,
                                   let priorStart = vodSegmentStartByIndex[lastSeqLedgerSeg],
                                   startSec > priorStart {
                                    vodSegmentStartByIndex.removeValue(forKey: lastSeqLedgerSeg)
                                    noteSequentialDurationKnown(index: lastSeqLedgerSeg,
                                                                duration: startSec - priorStart)
                                    for hole in (lastSeqLedgerSeg + 1)..<prevSeg {
                                        emitSequentialReport(index: hole, duration: 0)
                                    }
                                }
                                lastSeqLedgerSeg = prevSeg
                            }
                            let srcDts = outDts &+ shiftTicks
                            let localI = prevSeg - baseIndex
                            let planSrc: Int64? = (localI >= 0 && localI < segmentBoundaries.count)
                                ? segmentBoundaries[localI] : nil
                            let tb = sourceVideoTbSeconds
                            EngineLog.emit(
                                "[HLSSegmentProducer] #65 ledger seg-\(prevSeg) base=\(baseIndex) "
                                + "itemAxis=\(String(format: "%.3f", Double(outDts) * tb))s "
                                + "sourceStart=\(String(format: "%.3f", Double(srcDts) * tb))s "
                                + (planSrc != nil
                                    ? "planSource=\(String(format: "%.3f", Double(planSrc!) * tb))s "
                                      + "drift=\(String(format: "%.3f", Double(srcDts &- planSrc!) * tb))s "
                                    : "planSource=n/a drift=n/a ")
                                + "shift=\(String(format: "%.3f", Double(shiftTicks) * tb))s",
                                category: .session
                            )
                        }
                        if let muxer = ensureMuxer(forSegmentIndex: prevSeg) {
                            // AE#412: a cold arrival can only start a decode run on a random-access
                            // point, so what a segment is worth to one is where its first sync sample
                            // sits. Recorded here, against the muxer's own index, because that is the
                            // segment these bytes are actually in.
                            if !isLive, (prev.pointee.flags & AV_PKT_FLAG_KEY) != 0 {
                                let openIdx = muxer.currentSegmentIndex
                                if firstSyncItemPtsBySegment[openIdx] == nil {
                                    // AE#561: measured against a plan boundary, so stamped on the
                                    // plan's axis. On the wrong one the reach is off by the frame's
                                    // composition offset, which is the distance this very number
                                    // exists to report.
                                    firstSyncItemPtsBySegment[openIdx] =
                                        planBoundaryAxis.timestamp(dts: prev.pointee.dts,
                                                                   pts: prev.pointee.pts)
                                }
                            }
                            finalizeAndWriteVideo(prev, nextDts: packet.pointee.dts, muxer: muxer,
                                                  sourceMetadata: pendingVideoMetadata)
                            bumpPacketsWritten()
                        } else {
                            var pkt: UnsafeMutablePointer<AVPacket>? = prev
                            trackedPacketFree(&pkt)
                            pendingVideoPkt = nil
                            exitReason = .muxerFailed
                            break readLoop
                        }
                    }
                    pendingVideoPkt = packet
                    pendingVideoMetadata = sourceMetadata
                    pendingVideoSegIndex = thisVideoSeg   // live: liveVideoSegmentIndex; VOD: keyframe-gated cutter
                    pktPtr = nil  // ownership transferred to pendingVideoPkt
                    // After the look-behind write above, so the previous segment has all its pictures.
                    if let audio = audioConfig, !releaseHeldAudio(audio: audio) {
                        exitReason = .muxerFailed
                        break readLoop
                    }
                    continue
                }

                if let audio = audioConfig, isAudioPkt {
                    pktPtr = nil  // ownership transferred to heldAudio or the muxer
                    if !isLive, !audioFollowsVideoCut {
                        heldAudio.append(packet)
                        heldAudioHead = max(heldAudioHead, audioPlanTicks(packet, audio: audio))
                        if releaseHeldAudio(audio: audio) { continue }
                    } else if muxAudio(packet, audio: audio) {
                        continue
                    }
                    exitReason = .muxerFailed
                    break readLoop
                }
            }
        } catch is InterruptedSourceReplay {
            exitReason = checkShouldStop() ? .stopRequested : .sourceReplay
        } catch {
            if case DemuxerError.readFailed(let code) = error {
                lastError = code
                exitReason = .readError(code: code)
            } else if !isLive, let kind = PlaybackErrorKind.decryptionKind(of: error) {
                lastError = -1
                exitReason = .decryptionRefused(kind: kind)
            } else {
                lastError = -1
                exitReason = .readError(code: -1)
            }
            // Audit HLS-1: a stop aborts a parked read through markClosed, which surfaces here.
            stateLock.lock()
            let stopped = shouldStop
            stateLock.unlock()
            if stopped { exitReason = .stopRequested }
            EngineLog.emit(
                "[HLSSegmentProducer] demuxer.readPacket threw: \(error)",
                category: .session
            )
        }

        restorePumpQoSForUnwind()

        // R-P3-2: close the exit gate before the exit reason is decided. An abort that ran first is
        // latched by now and maps to `.segmentStall` below; one that comes later runs nothing. Retiring
        // after the decision let a tick close the demuxer while the pump reported `.muxerFailed` or
        // `.videoConfigurationChanged`, and the live in-place rebuild then reused the closed demuxer.
        stopNoCutWatchdog()

        // AE#406: the watchdog decides off this thread, so its verdict lands while the loop is
        // parked in a read that has no upper bound of its own. The abort that lets the loop observe
        // the verdict surfaces here as a read error, and `.readError` sends a reopenable source into
        // a URL reopen of the very origin that starved. The verdict is what the exit means.
        if noCutWatchdog?.hasLatchedExit == true {
            if case .stopRequested = exitReason {} else { exitReason = .segmentStall }
        }

        // Audit SEG-104: the abort of a parked read surfaces as end of file, which is not the source's.
        if case .eof = exitReason, checkShouldStop() {
            exitReason = .stopRequested
        }

        // muxerFailed from a backpressure break is a wedge (host re-anchors) or a stop (teardown), not a real failure.
        if case .muxerFailed = exitReason {
            stateLock.lock()
            let stopped = shouldStop
            let wedged = _backpressureWedgeBroken
            stateLock.unlock()
            if stopped { exitReason = .stopRequested }
            else if wedged { exitReason = .backpressureWedge }
        }

        // AE#222: a cut that deferred for want of a packet-derived audio sample entry is recoverable, but only
        // with one real audio frame in hand. Scan for it here, on the way out: the bytes this reads are the
        // same ones the rebuilt producer will re-read for its own first segments, and every alternative
        // (bridging to FLAC, stretching the first segment past its plan boundary) either downgrades the audio
        // or breaks the playlist. If no frame turns up, the reason stays .muxerFailed and the host's existing
        // fallbacks own the session.
        if case .muxerFailed = exitReason, cutDeferredAwaitingAudioSampleEntry {
            if let prime = scanForAudioMoovPrimeFrame() {
                stateLock.lock()
                _capturedAudioMoovPrimeFrame = prime
                stateLock.unlock()
                exitReason = .needsAudioSampleEntryPrime
            }
        }

        freeReplayPackets()
        freeShortJumpLookahead()
        programReplay.freePackets()
        freeMergeLookaheads()
        transcodeStage?.close()
        transcodeStage = nil
        if let joiner = fieldJoiner {
            if joiner.pairsJoined > 0 || joiner.unpairedFields > 0 {
                EngineLog.emit("[HLSSegmentProducer] AE#1070 field pairs joined=\(joiner.pairsJoined) "
                               + "unpaired=\(joiner.unpairedFields)", category: .session)
            }
            joiner.reset()
        }
        #if DolbyVisionFelCurves
        felLookahead?.reset()
        #endif

        // #74: free any head-of-stream audio still buffered (e.g. the video gate never opened on a
        // corrupt or aborted source); replayed entries were already drained at the loop top.
        freeUnreplayedPregateAudio()

        // Flush look-behind; fallback duration produces tail-correct trun for the final fragment.
        // #731: the last keyframe can open a final segment; what the bridge still encodes belongs
        // before that cut. Only an EOF adopts the open segment, so only an EOF needs it.
        if case .eof = exitReason, let audio = audioConfig, let bridge = audio.bridge {
            _ = writeBridgedAudio(bridge.settle(), audio: audio)
        }
        if let prev = pendingVideoPkt {
            let prevSeg = pendingVideoSegIndex   // unified: live + VOD both carry the routed index
            if let muxer = ensureMuxer(forSegmentIndex: prevSeg) {
                finalizeAndWriteVideo(prev, nextDts: nil, muxer: muxer, sourceMetadata: pendingVideoMetadata)
                bumpPacketsWritten()
            } else {
                var pkt: UnsafeMutablePointer<AVPacket>? = prev
                trackedPacketFree(&pkt)
            }
            pendingVideoPkt = nil
        }
        // The keyframe this audio waited for never came, so it goes out by its own time.
        if case .eof = exitReason, let audio = audioConfig {
            if !releaseHeldAudio(audio: audio, all: true) {
                // A stop or a wedge ended the park inside this release, so the open segment is not whole.
                stateLock.lock()
                exitReason = shouldStop ? .stopRequested
                    : _backpressureWedgeBroken ? .backpressureWedge : .muxerFailed
                stateLock.unlock()
            }
        }
        freeHeldAudio()
        if let prev = pendingAudioPkt, let audio = audioConfig {
            let prevSeg = streamCopyAudioSegmentIndex(prev, audio: audio)
            if let muxer = ensureMuxer(forSegmentIndex: prevSeg) {
                finalizeAndWriteAudio(prev, nextDts: nil, audio: audio, muxer: muxer)
            } else {
                var pkt: UnsafeMutablePointer<AVPacket>? = prev
                trackedPacketFree(&pkt)
            }
            pendingAudioPkt = nil
        }

        // EOF tail flush for bridge audio: drains ~100-200 ms remainder (per-feed only emits full frames).
        if case .eof = exitReason, let audio = audioConfig, let bridge = audio.bridge {
            for fp in bridge.flush() {
                let fpSeg = bridgedAudioSegmentIndex(fp, audio: audio)
                if let muxer = ensureMuxer(forSegmentIndex: fpSeg) {
                    fp.pointee.stream_index = muxer.audioOutputStreamIndex
                    av_packet_rescale_ts(fp, audio.inputTimeBase, muxer.muxerAudioTimeBase)
                    _ = muxer.writePacket(fp)
                }
                var fpVar: UnsafeMutablePointer<AVPacket>? = fp
                trackedPacketFree(&fpVar)
            }
        }

        // AE#847: after the bridge tail, so the fill starts where the delivered audio really ends.
        if case .eof = exitReason, !isLive, let audio = audioConfig {
            padAudioTailToVideoEnd(audio: audio)
        }

        if Self.shouldAdoptTeardownSegment(exitReason: exitReason, isLive: isLive) {
            finalizeSessionMuxerAndAdopt()
        } else {
            discardSessionMuxer()
        }
        let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - pumpStart.uptimeNanoseconds) / 1_000_000
        EngineLog.emit(
            "[HLSSegmentProducer] pump finished: reason=\(exitReason) "
            + "packetsRead=\(packetsRead) "
            + "packetsWritten=\(packetsWrittenCount) lastError=\(lastError) "
            + "elapsed=\(String(format: "%.0f", elapsedMs))ms cacheCount=\(cache.count)"
            + ((rpuGapFiller?.filledCount ?? 0) > 0 ? " rpuGapFills=\(rpuGapFiller!.filledCount)" : "")
            + (frameGrid.map { " frameGrid=1/\($0.outputTimeBase.den)x\($0.frameTicks) "
                + "onGrid=\(griddedVideoPackets) offGrid=\(offGridVideoPackets)"
                + (pulldownRetimer == nil ? "" : " pulldownRetimed=\(retimedVideoPackets)") } ?? ""),
            category: .session
        )

        finishCondition.lock()
        didFinishFlag = true
        finishCondition.broadcast()
        finishCondition.unlock()

        // Before the report: a live in-place rebuild starts from it on this producer's demuxer, and
        // the defer that also stops the watchdog runs only after this returns.
        stopNoCutWatchdog()
        onPumpFinished?(exitReason)
    }

    /// How far audio may run ahead of the picture and still wait for it. Past this the file has no
    /// picture left (an audio-only tail) or is interleaved deeper than is worth holding in memory.
    static let heldAudioMaxLeadSeconds = 4.0

    /// AE#1319: whether audio of `segment` has to wait for the video. It is routed by its own time, so a
    /// file whose audio runs ahead opened the segment on it, before the video cutter got there. The last
    /// pictures of the previous GOP then became the new segment's first samples, and AVPlayer, which puts
    /// a segment's first video sample on the advertised start, showed a run opening there up to half a
    /// second late against the clock. Waiting ends when the cutter opens the segment, when the video
    /// passes the boundary without a keyframe (`videoHead`, plan axis), or past the lead limit.
    static func heldAudioWaits(
        segment: Int, cutterSegment: Int, boundary: Int64?, videoHead: Int64, leadSeconds: Double
    ) -> Bool {
        guard segment > cutterSegment, let boundary, videoHead != Int64.min else { return false }
        return videoHead < boundary && leadSeconds <= heldAudioMaxLeadSeconds
    }

    /// A source audio packet's presentation time on the axis of `vodCutter.boundaries`.
    /// For a bridge it is the packet's last tick: one source packet can come back as several, each routed by
    /// its own time, so a packet across a boundary would open the next segment as well.
    private func audioPlanTicks(_ packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig) -> Int64 {
        guard packet.pointee.pts != Int64.min else { return Int64.min }
        return av_rescale_q(
            Self.heldAudioDecisionPts(pts: packet.pointee.pts, duration: packet.pointee.duration,
                                      isBridged: audio.bridge != nil),
            audio.sourceTimeBase, sourceVideoTimeBase)
    }

    static func heldAudioDecisionPts(pts: Int64, duration: Int64, isBridged: Bool) -> Int64 {
        isBridged && duration > 1 ? SourceTimestampBounds.sum(pts, duration - 1) : pts
    }

    /// Mux held audio in read order up to the first packet that still waits. False when the muxer is gone.
    private func releaseHeldAudio(audio: AudioConfig, all: Bool = false) -> Bool {
        guard !heldAudio.isEmpty else { return true }
        let lead = heldAudioHead == Int64.min || videoPlanHead == Int64.min
            ? 0 : Double(SourceTimestampBounds.difference(heldAudioHead, videoPlanHead)) * sourceVideoTbSeconds
        var written = 0
        defer { heldAudio.removeFirst(written) }
        for packet in heldAudio {
            let ticks = audioPlanTicks(packet, audio: audio)
            if !all, ticks != Int64.min {
                let segment = segmentIndex(forSourcePts: ticks)
                let local = segment - baseIndex
                let boundary = vodCutter.boundaries.indices.contains(local) ? vodCutter.boundaries[local] : nil
                if Self.heldAudioWaits(segment: segment, cutterSegment: vodCutter.current, boundary: boundary,
                                       videoHead: videoPlanHead, leadSeconds: lead) { return true }
            }
            written += 1
            if !muxAudio(packet, audio: audio) { return false }
        }
        heldAudioHead = Int64.min
        return true
    }

    private func freeHeldAudio() {
        for packet in heldAudio {
            var pkt: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&pkt)
        }
        heldAudio.removeAll()
        heldAudioHead = Int64.min
    }

    /// Bridge or stream-copy one source audio packet, which this takes over. False when the muxer is gone.
    private func muxAudio(_ packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig) -> Bool {
        if let bridge = audio.bridge {
            var pkt: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&pkt) }
            let flacPackets: [UnsafeMutablePointer<AVPacket>]
            do {
                flacPackets = try bridge.feed(packet: packet)
            } catch {
                EngineLog.emit(
                    "[HLSSegmentProducer] audio bridge.feed failed at dts=\(packet.pointee.dts): \(error)",
                    category: .session
                )
                return true
            }
            guard writeBridgedAudio(flacPackets, audio: audio) else { return false }
            if !isLive { noteBridgeFilledGaps(bridge) }
            return true
        }
        if audio.stripAacAdts { Self.stripADTSHeader(packet) }
        let thisAudioSeg: Int = isLive
            ? liveCurrentSegmentIndex
            : (audioFollowsVideoCut ? vodCutter.current : 0)
        if let prev = pendingAudioPkt {
            let prevSeg = streamCopyAudioSegmentIndex(prev, audio: audio)
            guard let muxer = ensureMuxer(forSegmentIndex: prevSeg) else {
                var pkt: UnsafeMutablePointer<AVPacket>? = prev
                trackedPacketFree(&pkt)
                pendingAudioPkt = nil
                pkt = packet
                trackedPacketFree(&pkt)
                return false
            }
            finalizeAndWriteAudio(prev, nextDts: packet.pointee.dts, audio: audio, muxer: muxer)
        }
        pendingAudioPkt = packet
        if isLive || audioFollowsVideoCut { pendingAudioSegIndex = thisAudioSeg }
        return true
    }

    /// Route and mux packets a bridge returned. False when the muxer is gone; every packet is freed
    /// either way.
    private func writeBridgedAudio(_ packets: [UnsafeMutablePointer<AVPacket>], audio: AudioConfig) -> Bool {
        var muxerGone = false
        for fp in packets {
            var fpVar: UnsafeMutablePointer<AVPacket>? = fp
            defer { trackedPacketFree(&fpVar) }
            if muxerGone { continue }
            guard let muxer = ensureMuxer(forSegmentIndex: bridgedAudioSegmentIndex(fp, audio: audio)) else {
                muxerGone = true
                continue
            }
            fp.pointee.stream_index = muxer.audioOutputStreamIndex
            av_packet_rescale_ts(fp, audio.inputTimeBase, muxer.muxerAudioTimeBase)
            let prime = copyAudioPrimeCandidate(fp)
            if muxer.writePacket(fp).rc >= 0, let prime {
                audioMoovPrimeFrame = prime
            }
        }
        return !muxerGone
    }

    /// The segment a bridged audio packet belongs to. Live and sequential audio follow the video
    /// cutter; everything else is routed by the packet's own time against the plan. One helper for the
    /// per-feed and the end-of-file flush, because the flush missing the sequential rule opened a plan
    /// index the cutter never reached and cost the archive its final segment (audit SEG-103).
    /// AE#847: give the final segment silence from where its audio stops to where its picture
    /// does, because AVPlayer ends the item at the end of the audio (see `AudioTailPadding`).
    private func padAudioTailToVideoEnd(audio: AudioConfig) {
        guard let muxer = currentMuxer,
              muxer.writtenVideoEndPts != Int64.min,
              muxer.segmentVideoStartPts != Int64.min else { return }
        let videoTb = muxer.muxerVideoTimeBase
        let audioTb = muxer.muxerAudioTimeBase
        guard videoTb.den > 0, audioTb.den > 0 else { return }
        let videoEnd = Double(muxer.writtenVideoEndPts) * av_q2d(videoTb)
        let segmentStart = Double(muxer.segmentVideoStartPts) * av_q2d(videoTb)
        let audioEnd = muxer.writtenAudioEndPts == Int64.min
            ? nil : Double(muxer.writtenAudioEndPts) * av_q2d(audioTb)
        guard let span = AudioTailPadding.span(videoEnd: videoEnd, audioEnd: audioEnd,
                                               segmentStart: segmentStart) else { return }
        let describe = "audio ends at \(audioEnd.map { String(format: "%.3f", $0) } ?? "-")s, "
            + "video at \(String(format: "%.3f", videoEnd))s, segment from \(String(format: "%.3f", segmentStart))s"
        // A stand-in sample entry (the APAC bed behind ALAC) describes a codec the fill cannot match.
        if audio.bridge?.soundSampleEntryOverride != nil {
            EngineLog.emit("[HLSSegmentProducer] AE#847 audio tail not padded (\(describe)): "
                           + "the track is a stand-in for its real codec", category: .session)
            return
        }
        let startTicks = Int64((span.start / av_q2d(audioTb)).rounded(.up))
        let endTicks = Int64((span.end / av_q2d(audioTb)).rounded(.down))
        var written = 0
        switch AudioTailPadding.streamSilence(codecpar: audio.codecpar, startTicks: startTicks,
                                              endTicks: endTicks, timeBase: audioTb, write: { packet in
            packet.pointee.stream_index = muxer.audioOutputStreamIndex
            if muxer.writePacket(packet).rc >= 0 { written += 1 }
            var pkt: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&pkt)
        }) {
        case .unavailable(let reason):
            EngineLog.emit("[HLSSegmentProducer] AE#847 audio tail not padded (\(describe)): \(reason)",
                           category: .session)
        case .streamed(let encoder, _):
            EngineLog.emit("[HLSSegmentProducer] AE#847 audio tail padded with \(written) silent \(encoder) frame(s) "
                           + "from \(String(format: "%.3f", span.start))s (\(describe))"
                           + (span.capped ? ", capped at \(Int(AudioTailPadding.maxFillSeconds))s" : ""),
                           category: .session)
        }
    }

    /// A hole in a file's audio (damaged bytes the demuxer skipped, Matroska clusters that read as zeros)
    /// is filled with silence in the track's own codec before the first packet after it.
    ///
    /// Left alone, the fMP4 muxer takes each sample's duration from the next one's decode time, so the
    /// last frame before the hole was written as lasting the whole hole: one AAC frame of 6.4 s on a
    /// fixture whose clusters were zeroed for that long. It still decodes to 21 ms of sound, so AVPlayer
    /// played everything after it that much early, and the sound stayed ahead of the picture and the
    /// subtitles for the rest of the session (heard on an Apple TV 4K, 2nd generation, at every damaged
    /// stretch of a Matroska file). Silence that decodes to exactly the span it covers keeps the track
    /// on its timestamps: a brief cut in the sound, then the picture, sound and subtitles together.
    @discardableResult
    private func fillAudioHole(before packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig,
                               muxer: MP4SegmentMuxer) -> Int {
        let audioTb = muxer.muxerAudioTimeBase
        guard audioTb.den > 0, muxer.writtenAudioEndPts != Int64.min, packet.pointee.dts != Int64.min,
              let span = Self.audioHoleSpan(writtenEnd: muxer.writtenAudioEndPts, nextDts: packet.pointee.dts,
                                            timeBase: audioTb) else { return 0 }
        let from = Double(span.start) * av_q2d(audioTb)
        let to = Double(span.end) * av_q2d(audioTb)
        // Filled whether or not the video lost the stretch too: a gap in the audio alone (Opus DTX,
        // joined files) left open put the sound ahead of the picture by its length for the rest of the
        // segment. Whether to skip it is `settleAudioHoles`' call, once the video has passed it.
        var written = 0
        let outcome = AudioTailPadding.streamSilence(codecpar: audio.codecpar, startTicks: span.start,
                                                     endTicks: span.end, timeBase: audioTb, write: { silent in
            silent.pointee.stream_index = muxer.audioOutputStreamIndex
            if muxer.writePacket(silent).rc >= 0 { written += 1 }
            var pkt: UnsafeMutablePointer<AVPacket>? = silent
            trackedPacketFree(&pkt)
        })
        unconfirmedAudioHoles.append((from, to))
        switch outcome {
        case .unavailable(let reason):
            // Once per producer: an Opus DTX track has a hole at every pause, and the reason never changes.
            guard !loggedUnfillableAudioHole else { break }
            loggedUnfillableAudioHole = true
            EngineLog.emit("[HLSSegmentProducer] audio hole \(String(format: "%.3f", from))-\(String(format: "%.3f", to))s "
                           + "not filled: \(reason) (later holes of this run not logged)", category: .session)
        case .streamed(let encoder, _):
            EngineLog.emit("[HLSSegmentProducer] audio hole \(String(format: "%.3f", from))-\(String(format: "%.3f", to))s "
                           + "filled with \(written) silent \(encoder) frame(s)", category: .session)
        }
        return written
    }

    /// AE#1262: silence for timestamps that ran a frame or more ahead of the decoded sound, in steps
    /// too small for `fillAudioHole` (or hidden from it, since an MP4 frame's duration already spans
    /// the step). See `AudioCadenceLedger`.
    private func fillAudioCadence(before packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig,
                                  muxer: MP4SegmentMuxer) {
        if !audioCadenceChecked {
            audioCadenceChecked = true
            audioCadence = Self.makeAudioCadenceLedger(audio, timeBase: muxer.muxerAudioTimeBase)
        }
        guard packet.pointee.dts != Int64.min, audioCadence != nil else { return }
        guard let fill = audioCadence?.fill(before: packet.pointee.dts) else {
            if audioCadence?.gaveUp == true {
                audioCadence = nil
                EngineLog.emit("[HLSSegmentProducer] AE#1262 audio timestamps run ahead of the sound faster than "
                               + "\(String(format: "%.1f", AudioCadenceLedger.maxSmallStepShare * 100)) % at "
                               + "\(String(format: "%.3f", Double(packet.pointee.dts) * av_q2d(muxer.muxerAudioTimeBase)))s; "
                               + "no more silence goes in (\(audioCadenceFrames) frame(s) so far)", category: .session)
            }
            return
        }
        let stamps = fill.timestamps
        var written = 0
        let outcome = AudioTailPadding.streamSilence(
            codecpar: audio.codecpar, startTicks: stamps[0], endTicks: packet.pointee.dts,
            timeBase: muxer.muxerAudioTimeBase, frames: stamps.count, write: { silent in
                if written < stamps.count {
                    let next = written + 1 < stamps.count ? stamps[written + 1] : packet.pointee.dts
                    silent.pointee.pts = stamps[written]
                    silent.pointee.dts = stamps[written]
                    silent.pointee.duration = next - stamps[written]
                    silent.pointee.stream_index = muxer.audioOutputStreamIndex
                    if muxer.writePacket(silent).rc >= 0 { written += 1 }
                }
                var pkt: UnsafeMutablePointer<AVPacket>? = silent
                trackedPacketFree(&pkt)
            })
        audioCadence?.noteSilence(frames: written)
        let tb = av_q2d(muxer.muxerAudioTimeBase)
        let at = Double(packet.pointee.dts) * tb
        switch outcome {
        case .unavailable(let reason):
            audioCadence = nil
            if fill.isHole { unconfirmedAudioHoles.append((Double(stamps[0]) * tb, at)) }
            EngineLog.emit("[HLSSegmentProducer] AE#1262 audio drift at \(String(format: "%.3f", at))s not filled: "
                           + "\(reason); the sound runs ahead of its timestamps from here", category: .session)
        case .streamed(let encoder, _):
            audioCadenceFrames += written
            if fill.isHole {
                unconfirmedAudioHoles.append((Double(stamps[0]) * tb, at))
            }
            if fill.isHole || audioCadenceFills < 3 || audioCadenceFills % 100 == 0 {
                EngineLog.emit("[HLSSegmentProducer] AE#1262 \(written) silent \(encoder) frame(s) before "
                               + "\(String(format: "%.3f", at))s keep the sound on its timestamps"
                               + (fill.isHole ? " (hole)" : "")
                               + " (fill \(audioCadenceFills + 1), \(audioCadenceFrames) frame(s) so far)",
                               category: .session)
            }
            audioCadenceFills += 1
        }
    }

    /// A ledger for codecs whose every frame decodes to the same number of samples and whose silence
    /// the hole fill can encode: AAC-LC and AC-3. Others play as before.
    static func makeAudioCadenceLedger(_ audio: AudioConfig, timeBase: AVRational) -> AudioCadenceLedger? {
        guard audio.bridge == nil else { return nil }
        let par = audio.codecpar.pointee
        let samples: Int64
        switch par.codec_id {
        case AV_CODEC_ID_AAC:
            let extradata = par.extradata.map { Array(UnsafeBufferPointer(start: $0, count: Int(par.extradata_size))) } ?? []
            guard AudioTailPadding.aacIsLowComplexity(profile: par.profile, extradata: extradata) else { return nil }
            samples = par.frame_size > 0 ? Int64(par.frame_size) : 1024
        case AV_CODEC_ID_AC3:
            samples = par.frame_size > 0 ? Int64(par.frame_size) : 1536
        default:
            return nil
        }
        return AudioCadenceLedger(frameSamples: samples, sampleRate: par.sample_rate, timeBase: timeBase)
    }

    /// Pump thread. Built on the first stream-copy audio packet; dropped with the rest of the scan
    /// state when the gate re-aims, and with the producer on a restart.
    private var audioCadence: AudioCadenceLedger?
    private var audioCadenceChecked = false
    private var audioCadenceSilenceEncodable: Bool?

    /// Whether this track's silence encodes at all, asked once with zero frames. A shortened frame
    /// whose fill then fails would start the next fragment early by the step.
    private func audioCadenceSilenceEncodes(_ audio: AudioConfig) -> Bool {
        if let known = audioCadenceSilenceEncodable { return known }
        let outcome = AudioTailPadding.streamSilence(codecpar: audio.codecpar, startTicks: 0, endTicks: 0,
                                                     timeBase: AVRational(num: 1, den: 1), frames: 0,
                                                     write: { silent in
            var pkt: UnsafeMutablePointer<AVPacket>? = silent
            trackedPacketFree(&pkt)
        })
        if case .streamed = outcome { audioCadenceSilenceEncodable = true } else { audioCadenceSilenceEncodable = false }
        return audioCadenceSilenceEncodable!
    }
    private var audioCadenceFills = 0
    private var audioCadenceFrames = 0

    /// AE#1208: the bridged counterpart of `fillAudioHole`. The bridge already filled each gap in its
    /// own codec; here each gap waits, like a stream-copy hole, for the video to say whether it lost
    /// the stretch too, which arms the same skip.
    private func noteBridgeFilledGaps(_ bridge: any AudioTranscodingBridge) {
        // Gaps stay with the bridge until a muxer can judge them.
        guard let muxer = currentMuxer else { return }
        for gap in bridge.takeFilledGaps() { unconfirmedAudioHoles.append((gap.from, gap.to)) }
        settleAudioHoles(muxer: muxer)
    }

    /// One "not filled" line per producer (pump thread).
    private var loggedUnfillableAudioHole = false

    /// Audio holes waiting for the video to say whether it lost the same stretch (pump thread).
    private var unconfirmedAudioHoles: [(from: Double, to: Double)] = []

    /// Reports each waiting hole the video lost too as a damaged stretch, and forgets the ones the video
    /// played through. Only a confirmed stretch arms the skip, which cuts picture.
    private func settleAudioHoles(muxer: MP4SegmentMuxer) {
        guard !unconfirmedAudioHoles.isEmpty else { return }
        let video = Self.videoEvidence(muxer)
        unconfirmedAudioHoles.removeAll { hole in
            switch Self.audioHoleVerdict(from: hole.from, to: hole.to, videoGaps: video.gaps,
                                         videoReached: video.reached, settled: true) {
            case .damage:
                let shift = videoShiftPts == Int64.min ? 0 : Double(videoShiftPts) * sourceVideoTbSeconds
                onAudioHole?(hole.from, hole.to, shift
                             + Self.pictureBack(from: hole.from, to: hole.to, videoGaps: video.gaps,
                                              keyframes: video.keyframes))
                return true
            case .intact:
                EngineLog.emit("[HLSSegmentProducer] audio hole \(String(format: "%.3f", hole.from))-"
                               + "\(String(format: "%.3f", hole.to))s: the video played through it, no skip",
                               category: .session)
                return true
            case .undecided:
                return false
            }
        }
    }

    /// The video's gaps and the latest time a written video sample starts at. Not where the written
    /// video ends: the frame before a gap is written as lasting the whole gap, so the end reaches past
    /// a hole the video lost too, and the hole read as one the video played through.
    private static func videoEvidence(_ muxer: MP4SegmentMuxer)
        -> (gaps: [(Double, Double)], keyframes: [Double], reached: Double?) {
        let tb = av_q2d(muxer.muxerVideoTimeBase)
        guard tb > 0 else { return ([], [], nil) }
        let gaps = muxer.recentVideoGaps.map { (Double($0.start) * tb, Double($0.end) * tb) }
        let latest = muxer.writtenVideoLatestStartPts
        return (gaps, muxer.recentVideoKeyframePts.map { Double($0) * tb },
                latest == Int64.min ? nil : Double(latest) * tb)
    }

    enum AudioHoleVerdict: Equatable { case damage, intact, undecided }

    /// Whether the video lost the stretch an audio hole covers. `damage` when a gap in the written video
    /// overlaps at least half of it. Without one, `intact` once a video sample starts past the hole's
    /// start (`settled: false`, at the hole) or a second past its end (`settled: true`, later), since
    /// the demuxer interleaves the tracks by time and the video can lag the audio a little.
    static func audioHoleVerdict(from: Double, to: Double, videoGaps: [(Double, Double)],
                                 videoReached: Double?, settled: Bool) -> AudioHoleVerdict {
        let length = to - from
        let overlapped = videoGaps.contains { gap in
            min(gap.1, to) - max(gap.0, from) >= length * 0.5
        }
        if overlapped { return .damage }
        guard let reached = videoReached else { return .undecided }
        let past = settled ? to + videoSettleSeconds : from + audioHoleThresholdSeconds
        return reached > past ? .intact : .undecided
    }

    /// Where the video starts again after the gap it has over an audio hole: the keyframe written across
    /// it, else the gap's end, which can sit a frame or more behind that keyframe. Damage can leave a few
    /// frames in between, so the last gap that reaches into the hole counts. The hole's own end when no gap does.
    static func pictureBack(from: Double, to: Double, videoGaps: [(Double, Double)], keyframes: [Double]) -> Double {
        guard let gap = videoGaps.filter({ min($0.1, to) > max($0.0, from) })
            .max(by: { $0.1 < $1.1 }) else { return to }
        return keyframes.filter { $0 > max(gap.0, from) && $0 <= gap.1 }.max() ?? gap.1
    }

    static let videoSettleSeconds = 1.0

    /// The stretch between the end of the written audio and the next packet, in `timeBase`, when it is
    /// long enough to be a hole rather than the jitter of millisecond container timestamps. Capped like
    /// the tail fill, so a corrupt timestamp cannot ask for hours of silence.
    static func audioHoleSpan(writtenEnd: Int64, nextDts: Int64, timeBase: AVRational) -> (start: Int64, end: Int64)? {
        guard timeBase.den > 0, timeBase.num > 0, nextDts > writtenEnd else { return nil }
        let seconds = Double(nextDts - writtenEnd) * av_q2d(timeBase)
        guard seconds >= audioHoleThresholdSeconds, seconds <= AudioTailPadding.maxFillSeconds else { return nil }
        return (writtenEnd, nextDts)
    }

    /// One frame of `audio` in its input time base, from the codec's frame size. nil when the codec does
    /// not state one.
    private static func codecFrameDuration(_ audio: AudioConfig) -> Int64? {
        let rate = audio.codecpar.pointee.sample_rate
        let size = audio.codecpar.pointee.frame_size
        guard rate > 0, size > 0, audio.inputTimeBase.num > 0, audio.inputTimeBase.den > 0 else { return nil }
        let ticks = av_rescale_q(Int64(size), AVRational(num: 1, den: rate), audio.inputTimeBase)
        return ticks > 0 ? ticks : nil
    }

    /// Far above the 1 ms rounding of Matroska timestamps and the odd dropped frame, well below a hole.
    static let audioHoleThresholdSeconds = 0.25

    /// The segment a held stream-copy audio packet belongs to: the index recorded when it was read on a
    /// live or video-cut-following session, else its own presentation time against the plan. The loop
    /// and the end-of-stream flush share it, so they cannot route the last packet differently (audit SEG-R203).
    private func streamCopyAudioSegmentIndex(_ packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig) -> Int {
        if isLive || audioFollowsVideoCut { return pendingAudioSegIndex }
        return segmentIndex(forSourcePts: av_rescale_q(packet.pointee.pts, audio.inputTimeBase, sourceVideoTimeBase))
    }

    private func bridgedAudioSegmentIndex(_ packet: UnsafeMutablePointer<AVPacket>, audio: AudioConfig) -> Int {
        if isLive { return liveCurrentSegmentIndex }
        if audioFollowsVideoCut { return vodCutter.current }
        return segmentIndex(forSourcePts: av_rescale_q(packet.pointee.pts, audio.inputTimeBase, sourceVideoTimeBase))
    }

    // MARK: - Look-behind finalize helpers

    /// Sample duration (source video TB) written for a look-behind video packet. Always telescope to
    /// the true decode-order DTS delta when a forward `nextDts` is available, so movenc's per-track
    /// `track_duration` equals the elapsed DTS and its fragment-boundary reference (`start_dts +
    /// track_duration`) can never overshoot the next real DTS. matroska hands a CONSTANT DefaultDuration
    /// for every block while the ms-quantized block timecodes make the real DTS deltas jitter; trusting
    /// the constant drifts track_duration ~one frame ahead per segment and trips `check_pkt`
    /// (`Packet duration: -N ... out of range` -> DTS clamp + `pts has no value` -> wrong trun timing,
    /// the #92 transient blocky glitch). Falls back to the source packet's own positive duration, then
    /// `fallback`, only when no usable forward delta exists (EOF tail, NOPTS, or a non-increasing next).
    /// #369: `capTicks` bounds the inferred delta (a sample longer than a discontinuity is
    /// definitionally invalid). Across a 33-bit PTS wrap the look-behind delta IS the wrap
    /// (device: 8226410192 ticks, ~91404 s; movenc rejects it as "Application provided duration
    /// ... is invalid" and the packet is lost), so an over-cap delta falls back like a
    /// non-forward one. The cap holds for the source's DECLARED duration too: movenc rejects the
    /// sample whatever produced its number, and a container that carries a wrap-scale duration
    /// (a corrupt DefaultDuration, a duration derived from the same wrapped clock) reaches the
    /// muxer through exactly this branch whenever there is no usable forward delta, which is the
    /// EOF tail of the very stream the cap exists for.
    /// AE#1273: the decode time for the first video sample of a new fragment, where the previous sample
    /// ended, so movenc has no reason to move the sample. Left alone when that end would pass the
    /// sample's presentation time, or when the decode time is unknown.
    static func fragmentStartDts(dts: Int64, pts: Int64, previousEnd: Int64) -> Int64 {
        guard dts != Int64.min, previousEnd != Int64.min, pts == Int64.min || previousEnd <= pts else { return dts }
        return previousEnd
    }

    static func resolveVideoSampleDuration(
        existingDuration: Int64,
        dts: Int64,
        nextDts: Int64?,
        fallback: Int64,
        capTicks: Int64
    ) -> Int64 {
        if let next = nextDts, dts != Int64.min, next != Int64.min {
            let inferred = SourceTimestampBounds.difference(next, dts)
            if inferred > 0, inferred <= capTicks { return inferred }
        }
        return existingDuration > 0 && existingDuration <= capTicks ? existingDuration : fallback
    }

    /// Whether a video sample's own container duration covers the step to the next one, within a
    /// video gap's threshold: a frame held on purpose (a still in a variable frame rate file), which
    /// the damage check must not read as lost video. MP4 always states it; Matroska with a
    /// BlockDuration or DefaultDuration of one frame does not cover a lost stretch.
    static func declaresHold(existingDuration: Int64, dts: Int64, nextDts: Int64?, timeBase: AVRational) -> Bool {
        guard existingDuration > 0, let next = nextDts, dts != Int64.min, next != Int64.min,
              timeBase.num > 0, timeBase.den > 0 else { return false }
        let uncovered = SourceTimestampBounds.difference(next, dts) &- existingDuration
        return Double(uncovered) * av_q2d(timeBase) <= MP4SegmentMuxer.videoGapSeconds
    }

    /// #369: the sample-duration cap in source-video ticks (`discontinuityThresholdSeconds`, so
    /// live rebases and the duration cap share one definition of "discontinuity").
    private var videoSampleDurationCapTicks: Int64 {
        sourceVideoTbSeconds > 0
            ? Int64(Self.discontinuityThresholdSeconds / sourceVideoTbSeconds)
            : Int64.max
    }

    /// The metadata observer's view of a video packet as read, or nil when no observer is installed. Called in
    /// the pump before the Profile 7 conversion and the RPU gap fill, so a converted RPU is not reported and a
    /// frame the file gives no RPU reads `doviRPU == nil`. Under the FEL fold, which converts earlier, the RPU
    /// comes from the tag the read put on the packet. The pts is shifted by then; the fold gives it back. A packet
    /// the fold read before the observer was installed is skipped, since its RPU may already be converted.
    private func captureSourceMetadata(_ packet: UnsafeMutablePointer<AVPacket>) -> VideoPacketMetadata? {
        let sourceRPU = VideoPacketMetadataExtract.takeSourceRPU(packet)   // the FEL fold's, taken either way
        guard videoPacketMetadataObserverProvider?() != nil, packet.pointee.pts != Int64.min else { return nil }
        let codecID = videoConfig.codecpar.pointee.codec_id
        let doviRPU: Data?
        switch sourceRPU {
        case .foldedUnread where packetsArriveFolded: return nil
        case .kept(let kept): doviRPU = kept
        case .untouched, .foldedUnread:
            doviRPU = VideoPacketMetadataExtract.doviRPU(packet, codecID: codecID, framing: a53NALFraming)
        }
        return VideoPacketMetadata(
            sourceSeconds: Double(Self.foldingShiftBack(packet.pointee.pts, shift: videoShiftPts)) * sourceVideoTbSeconds,
            isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
            doviRPU: doviRPU,
            hdr10Plus: HDR10PlusMetadataScan.coreMediaPayload(packet, codecID: codecID, framing: a53NALFraming),
            epoch: epoch)
    }

    /// The HDR10+ -> Dolby Vision rewrite this producer's video config asks for, nil when it asks for none.
    private static func makeHDR10PlusDolbyVisionInjector(_ video: StreamConfig) -> HDR10PlusDolbyVisionInjector? {
        guard let conversion = video.hdr10PlusDolbyVision else { return nil }
        return HDR10PlusDolbyVisionInjector(generator: DolbyVisionRPUGenerator(
            level6: conversion.level6, primaryIndex: conversion.primaryIndex))
    }

    private func finalizeAndWriteVideo(
        _ packet: UnsafeMutablePointer<AVPacket>,
        nextDts: Int64?,
        muxer: MP4SegmentMuxer,
        sourceMetadata: VideoPacketMetadata?
    ) {
        muxer.nextVideoSampleDeclaresHold = Self.declaresHold(
            existingDuration: packet.pointee.duration, dts: packet.pointee.dts, nextDts: nextDts,
            timeBase: sourceVideoTimeBase)
        packet.pointee.duration = Self.resolveVideoSampleDuration(
            existingDuration: packet.pointee.duration,
            dts: packet.pointee.dts,
            nextDts: nextDts,
            fallback: videoFallbackDurationPts,
            capTicks: videoSampleDurationCapTicks
        )

        packet.pointee.stream_index = muxer.videoOutputStreamIndex

        // Before the detection below, so a stripped stream never flips `videoFormat` to `.hdr10Plus`.
        // After a strip of H.264 / HEVC the scan can never match, and it would otherwise run on every
        // packet for the whole session, since nothing latches `hdr10PlusDetected`. AV1 is not stripped
        // and keeps its scan.
        let videoCodec = videoConfig.codecpar.pointee.codec_id
        let strippedThisCodec = stripsHDR10Plus && (videoCodec == AV_CODEC_ID_HEVC || videoCodec == AV_CODEC_ID_H264)
        if strippedThisCodec {
            HDR10PlusMetadataScan.stripHDR10Plus(packet, codecID: videoCodec, framing: a53NALFraming)
        }

        if !hdr10PlusDetected, !strippedThisCodec, HDR10PlusMetadataScan.packetCarriesHDR10Plus(
            packet, codecParameters: videoConfig.codecpar, framing: a53NALFraming
        ) {
            hdr10PlusDetected = true
            onFirstHDR10PlusDetected?()
        }

        // #131: A53 caption extraction rides the same per-packet spot as the HDR10+ scan: decode
        // order, repaired DTS, timestamps still in the source time base (the rescale below).
        // #259: the source time BASE, but no longer the source AXIS. The pump rebased this packet
        // onto the output axis long before it got here, so the shift is folded back: the tap's cues
        // are rendered against the source-PTS clock (as the c608 tap's and the SW path's are), and
        // the shift is recomputed per producer session, so leaving it in would displace every
        // caption by a different amount after each seek.
        if let kind = a53CodecKind, let observe = a53CaptionObserver,
           let data = packet.pointee.data, packet.pointee.pts != Int64.min {
            let size = Int(packet.pointee.size)
            // Pictures without caption data are reported too: they are the CEA-708 decoder's clock.
            observe(A53SEIParser.triplets(in: data, size: size, codec: kind, framing: a53NALFraming),
                    Self.foldingShiftBack(packet.pointee.pts, shift: videoShiftPts),
                    Self.foldingShiftBack(packet.pointee.dts, shift: videoShiftPts),
                    sourceVideoTimeBase)
        }

        // #260: capture the source axis BEFORE the rescale (after it the packet carries muxer TB) and the
        // keyframe flag while the packet is still ours. The item axis comes back out of writePacket: the write
        // blanks the packet, so it cannot be read off it afterwards, and the sanitizer can move it.
        let frameObserver = nativeVideoFrameTimeObserverProvider?()
        let frameSourcePts = frameObserver == nil && !keepsSegmentFrameTimes
            ? Int64.min
            : Self.foldingShiftBack(packet.pointee.pts, shift: videoShiftPts)
        let frameIsKeyframe = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
        let frameSegmentIndex = currentMuxerSegmentIndex
        let tapSourceKey = packet.pointee.pts
        let tapForWrite = convertP7Active ? videoPacketTapProvider?() : nil

        // AE#886: decided on the source time base, before the rescale rounds it away.
        // Sodalite#236: the retimer owns every packet of a 24p grid, so its window sees them all.
        let onGridMuxer = muxer.muxerVideoTimeBase.den == frameGrid?.outputTimeBase.den
        // The drift band starts afresh with every segment and keeps only the previous segment's side of a
        // slot, so a restarted producer writes a segment as the continuous one did (AE#1273 and AE#1376 have the exceptions).
        frameGrid?.beginSegment(muxer.currentSegmentIndex)
        let gridded: (pts: Int64, dts: Int64, duration: Int64)?
        if !onGridMuxer {
            gridded = nil
        } else if let pulldownRetimer {
            gridded = pulldownRetimer.place(pts: packet.pointee.pts, dts: packet.pointee.dts,
                                            duration: packet.pointee.duration, shift: videoShiftPts)
        } else {
            gridded = frameGrid?.place(pts: packet.pointee.pts, dts: packet.pointee.dts,
                                       duration: packet.pointee.duration, shift: videoShiftPts)
        }
        av_packet_rescale_ts(packet, sourceVideoTimeBase, muxer.muxerVideoTimeBase)
        if let gridded {
            packet.pointee.pts = gridded.pts
            packet.pointee.dts = gridded.dts
            packet.pointee.duration = gridded.duration
            if onGridMuxer, pulldownRetimer?.lastOutcome == .retimed {
                retimedVideoPackets += 1
            } else {
                griddedVideoPackets += 1
            }
        } else if frameGrid != nil {
            offGridVideoPackets += 1
        }
        // AE#1273: movenc starts a fragment at the decode time where the previous one ended and moves the
        // first sample's presentation time by the same step. On the grid that end is one frame after the last
        // decode time, so a band that moved on one slot at the cut had its first frame pulled a slot back,
        // onto a neighbour (measured). Handing movenc that decode time itself leaves the presentation time
        // where the grid put it.
        if gridded != nil, let last = lastVideoSampleEnd, last.segment != muxer.currentSegmentIndex {
            packet.pointee.dts = Self.fragmentStartDts(dts: packet.pointee.dts, pts: packet.pointee.pts,
                                                       previousEnd: last.end)
        }
        // Read before the write, which hands the packet to libavformat.
        let sampleEnd = packet.pointee.dts != Int64.min && packet.pointee.duration > 0
            ? (muxer.currentSegmentIndex, packet.pointee.dts &+ packet.pointee.duration) : nil
        let write = muxer.writePacket(packet)
        if write.rc >= 0 { lastVideoSampleEnd = sampleEnd }
        if write.rc < 0, !loggedVideoWriteFailure {
            // #369: this rc used to be dropped on the floor; the field failure (movenc rejecting a
            // wrap-scale sample duration) was only findable through libav's own stderr line.
            loggedVideoWriteFailure = true
            EngineLog.emit(
                "[HLSSegmentProducer] #369 video packet write failed rc=\(write.rc) "
                + "dts=\(packet.pointee.dts) duration=\(packet.pointee.duration) (muxer TB; "
                + "first occurrence only)",
                category: .session
            )
        }
        let written = write.written
        // A restart may write the same picture at another item time, so a file goes by its own times. A live
        // source starts over at a program boundary, its output does not.
        if write.rc >= 0, let videoPictureTimes,
           let time = isLive
            ? Self.cmTime(ticks: written.pts, timeBase: muxer.muxerVideoTimeBase)
            : Self.cmTime(ticks: Self.foldingShiftBack(tapSourceKey, shift: videoShiftPts), timeBase: sourceVideoTimeBase) {
            videoPictureTimes.insert(time.seconds)
        }

        // Reported once the packet is muxed, with what it carried when the pump read it (`captureSourceMetadata`).
        if write.rc >= 0, let sourceMetadata, let observeMetadata = videoPacketMetadataObserverProvider?() {
            observeMetadata(sourceMetadata)
        }

        if let tapForWrite, write.rc >= 0,
           let item = Self.cmTime(ticks: written.pts, timeBase: muxer.muxerVideoTimeBase) {
            let decode = Self.cmTime(ticks: written.dts, timeBase: muxer.muxerVideoTimeBase) ?? item
            tapForWrite.commit(sourceKey: tapSourceKey, item: item, decode: decode, epoch: epoch, isKeyframe: frameIsKeyframe)
        }

        if frameObserver != nil || keepsSegmentFrameTimes,
           let source = Self.cmTime(ticks: frameSourcePts, timeBase: sourceVideoTimeBase),
           let item = Self.cmTime(ticks: written.pts, timeBase: muxer.muxerVideoTimeBase) {
            frameObserver?(
                NativeVideoFrameTime(
                    source: source,
                    item: item,
                    segmentIndex: frameSegmentIndex,
                    isKeyframe: frameIsKeyframe,
                    epoch: epoch
                )
            )
            if keepsSegmentFrameTimes {
                if segmentFrameTimes == nil {
                    segmentFrameTimes = SegmentFrameTimes(
                        sourceScale: source.timescale, itemScale: item.timescale)
                }
                segmentFrameTimes?.append(source: source, item: item, isKeyframe: frameIsKeyframe)
            }
        }

        var pkt: UnsafeMutablePointer<AVPacket>? = packet
        trackedPacketFree(&pkt)
    }

    /// Ticks in `timeBase` as a `CMTime`. nil for NOPTS or a degenerate time base, so a consumer never
    /// receives a timestamp the engine could not actually resolve (#260).
    static func cmTime(ticks: Int64, timeBase: AVRational) -> CMTime? {
        guard ticks != Int64.min, timeBase.num > 0, timeBase.den > 0 else { return nil }
        return CMTime(value: CMTimeValue(ticks &* Int64(timeBase.num)), timescale: CMTimeScale(timeBase.den))
    }

    /// Strip 7/9-byte ADTS header in-place (advances data pointer, shrinks size; buf untouched for unref safety).
    private static func stripADTSHeader(_ packet: UnsafeMutablePointer<AVPacket>) {
        guard let data = packet.pointee.data, packet.pointee.size >= 7 else { return }
        guard data[0] == 0xFF, (data[1] & 0xF0) == 0xF0 else { return }  // ADTS sync word
        let headerLen: Int32 = (data[1] & 0x01) != 0 ? 7 : 9
        guard packet.pointee.size > headerLen else { return }
        packet.pointee.data = data.advanced(by: Int(headerLen))
        packet.pointee.size -= headerLen
    }

    /// Copies the payload of an audio packet about to be muxed, BEFORE the write: movenc consumes the
    /// packet's data reference, so afterwards there is nothing left to copy. The caller commits the copy
    /// into `audioMoovPrimeFrame` only when the write succeeded.
    private func copyAudioPrimeCandidate(_ packet: UnsafeMutablePointer<AVPacket>) -> [UInt8]? {
        guard capturesAudioPrimeFrames, let data = packet.pointee.data, packet.pointee.size > 0 else {
            return nil
        }
        return [UInt8](UnsafeBufferPointer(start: data, count: Int(packet.pointee.size)))
    }

    /// Stream-copy audio only; bridge audio bypasses this (FLAC encoder sets durations correctly).
    private func finalizeAndWriteAudio(
        _ packet: UnsafeMutablePointer<AVPacket>,
        nextDts: Int64?,
        audio: AudioConfig,
        muxer: MP4SegmentMuxer
    ) {
        if packet.pointee.duration <= 0 {
            if let next = nextDts {
                let inferred = SourceTimestampBounds.difference(next, packet.pointee.dts)
                // A frame before a hole would take the whole hole as its duration and hide it from
                // fillAudioHole (Matroska AAC without BlockDuration). It plays one codec frame.
                let frame = isLive ? nil : (Self.codecFrameDuration(audio)
                                            ?? (audioFallbackDurationPts > 0 ? audioFallbackDurationPts : nil))
                if let frame, Double(inferred) * av_q2d(audio.inputTimeBase) >= Self.audioHoleThresholdSeconds {
                    packet.pointee.duration = frame
                } else {
                    packet.pointee.duration = inferred > 0 ? inferred : audioFallbackDurationPts
                }
            } else {
                packet.pointee.duration = audioFallbackDurationPts
            }
        }

        packet.pointee.stream_index = muxer.audioOutputStreamIndex
        av_packet_rescale_ts(packet, audio.inputTimeBase, muxer.muxerAudioTimeBase)
        let dts = packet.pointee.dts
        if !isLive {
            let holeFrames = fillAudioHole(before: packet, audio: audio, muxer: muxer)
            audioCadence?.noteSilence(frames: holeFrames)
            // The hole fill already wrote silence up to this packet; a remainder waits for the next one.
            if holeFrames == 0 { fillAudioCadence(before: packet, audio: audio, muxer: muxer) }
            settleAudioHoles(muxer: muxer)
            if let nextDts, nextDts != Int64.min, dts != Int64.min,
               let start = audioCadence?.fillStart(
                   afterWriting: dts, before: av_rescale_q(nextDts, audio.inputTimeBase, muxer.muxerAudioTimeBase)),
               start > dts, packet.pointee.duration > start - dts, audioCadenceSilenceEncodes(audio) {
                packet.pointee.duration = start - dts
            }
        }
        let prime = copyAudioPrimeCandidate(packet)
        let corrupt = (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0
        let wroteAudio = muxer.writePacket(packet).rc >= 0
        if wroteAudio, dts != Int64.min { audioCadence?.noteWritten(dts: dts) }
        if wroteAudio, let prime {
            audioMoovPrimeFrame = prime
            noteMuxedAudioLayout(prime, corrupt: corrupt)
            if !corrupt { jocObjectsProbe?.feed(prime) }
        }

        var pkt: UnsafeMutablePointer<AVPacket>? = packet
        trackedPacketFree(&pkt)
    }

}

/// Clock runs of the two merged sources (main video, side audio rendition).
///
/// A stitched ad restarts the clock on BOTH sources, and each source reaches the seam on its own
/// schedule. Ordering by timestamp alone then hands out the ad (clock near zero) before the end of
/// the programme still waiting on the other source, which scrambled the seam on Pluto TV: the
/// programme's last audio and the whole ad's audio were cut out. So each source counts its clock
/// restarts, and while the counts differ the source still in the older run goes first.
///
/// Inside one run the two clocks can still sit far apart: FFmpeg's wrap correction lifts the
/// rendition's restart to 2^33 + x while the video's stays at x (measured on Pluto, 8590024592
/// against 90000). Ordered by raw time that audio would wait behind the whole ad. A distance larger
/// than any interleave between the first packets of a run is therefore taken as an offset between the
/// two clocks and subtracted before comparing.
///
/// A source can see a restart the other never does (a discontinuity one playlist lacks). Waiting for
/// it would starve the leader for good, so once the lagging source has moved `maxLagMicros` past the
/// point where the lead began, it is moved into the leader's run.
struct DualSourceSeamEpochs {
    enum Source { case main, side }

    /// A step back larger than any interleave or reorder window is a clock restart.
    static let backwardJumpMicros: Int64 = 1_000_000
    /// A step forward this large is a restart too (back from an ad onto a programme clock far ahead),
    /// and two clocks this far apart in one run are offset from each other.
    static let forwardJumpMicros: Int64 = 60_000_000
    static let maxLagMicros: Int64 = 10_000_000

    private(set) var mainEpoch = 0
    private(set) var sideEpoch = 0
    private var mainLast: Int64?
    private var sideLast: Int64?
    /// The lagging source's clock when the other one moved ahead.
    private var lagStart: Int64?
    /// First clock reading of each source in its current run.
    private var mainRunStart: Int64?
    private var sideRunStart: Int64?

    mutating func observe(_ source: Source, micros: Int64) {
        guard micros != Int64.min else { return }
        let last = source == .main ? mainLast : sideLast
        var epoch = source == .main ? mainEpoch : sideEpoch
        let other = source == .main ? sideEpoch : mainEpoch
        var newRun = last == nil
        if let last, micros < last - Self.backwardJumpMicros || micros > last + Self.forwardJumpMicros {
            epoch += 1
            newRun = true
            if epoch > other { lagStart = source == .main ? sideLast : mainLast }
        } else if epoch < other {
            if let start = lagStart, micros - start > Self.maxLagMicros {
                epoch = other
                newRun = true
            }
        }
        if epoch == other { lagStart = nil }
        if source == .main {
            mainEpoch = epoch; mainLast = micros
            if newRun { mainRunStart = micros }
        } else {
            sideEpoch = epoch; sideLast = micros
            if newRun { sideRunStart = micros }
        }
    }

    /// How far the side clock sits above the main clock in the shared run, or 0 when the two are
    /// close enough that the timestamps can be compared as they are.
    var sideOffsetMicros: Int64 {
        guard mainEpoch == sideEpoch, let main = mainRunStart, let side = sideRunStart else { return 0 }
        let distance = side - main
        return abs(distance) > Self.forwardJumpMicros ? distance : 0
    }

    /// nil when the timestamps decide (same run, no offset).
    func sideFirst(mainMicros: Int64, sideMicros: Int64) -> Bool? {
        if mainEpoch != sideEpoch { return sideEpoch < mainEpoch }
        let offset = sideOffsetMicros
        guard offset != 0, mainMicros != Int64.min, sideMicros != Int64.min else { return nil }
        return sideMicros - offset < mainMicros
    }
}

/// Unit-testable DTS ordering for the dual-source pull-merge.
enum DualSourceMergeOrder {

    /// Compares in a 1/1000000 common clock. Ties yield MAIN first (segment cut keys off video keyframes).
    static func sideFirst(
        mainTicks: Int64,
        mainTimeBase: AVRational,
        sideTicks: Int64,
        sideTimeBase: AVRational
    ) -> Bool {
        if sideTicks == Int64.min { return true }   // AV_NOPTS_VALUE: yield immediately
        if mainTicks == Int64.min { return false }
        let micro = AVRational(num: 1, den: 1_000_000)
        let mainUs = av_rescale_q(mainTicks, mainTimeBase, micro)
        let sideUs = av_rescale_q(sideTicks, sideTimeBase, micro)
        return sideUs < mainUs
    }
}

// MARK: - Live recording (AE#560)

extension HLSSegmentProducer: LiveRecordingHost {

    func recordingStreamDescriptors() -> [RecordingStreamDescriptor] {
        makeRecordingDescriptors()
    }

    /// The body of `recordingStreamDescriptors`, callable off the main actor. The demuxers are
    /// `let`s, so the lookback can be set up wherever the producer is built.
    nonisolated func makeRecordingDescriptors() -> [RecordingStreamDescriptor] {
        var out: [RecordingStreamDescriptor] = []

        let videoIndex = demuxer.videoStreamIndex
        if videoIndex >= 0, let stream = demuxer.stream(at: videoIndex) {
            out.append(RecordingStreamDescriptor(
                sourceStreamIndex: videoIndex,
                timeBaseNum: stream.pointee.time_base.num,
                timeBaseDen: stream.pointee.time_base.den,
                codecParameters: stream.pointee.codecpar,
                isVideo: true))
        }

        // The audio source is the SIDE demuxer when one is open (a packed audio rendition), and the
        // main demuxer otherwise. Reading the wrong one is how this feature would ship silent.
        let audioSource = sideAudioDemuxer ?? demuxer
        let audioIndex = audioSource.audioStreamIndex
        if audioIndex >= 0, let stream = audioSource.stream(at: audioIndex) {
            // A side demuxer numbers its streams independently, so it can hand back the same index
            // the main demuxer already used for video. The writer maps packets by source index, so
            // a collision would route audio into the video stream. Refuse instead.
            if audioIndex == videoIndex, sideAudioDemuxer != nil {
                EngineLog.emit(
                    "[HLSSegmentProducer] recording refused: the side audio demuxer reuses source "
                    + "stream index \(audioIndex), which the video stream already holds",
                    category: .session
                )
                return []
            }
            out.append(RecordingStreamDescriptor(
                sourceStreamIndex: audioIndex,
                timeBaseNum: stream.pointee.time_base.num,
                timeBaseDen: stream.pointee.time_base.den,
                codecParameters: stream.pointee.codecpar,
                isVideo: false))
        }
        return out
    }

    func setRecordingSink(_ sink: LiveRecordingSink?) {
        recordingTap.setSink(sink)
    }

    /// Pump thread. Non-blocking by the sink's contract.
    nonisolated func tapForRecording(_ packet: UnsafeMutablePointer<AVPacket>) {
        recordingTap.tap(packet)
    }
}
