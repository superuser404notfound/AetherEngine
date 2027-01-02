import Foundation
import AVFoundation
import CoreMedia
import Combine
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// Software-decode playback host (FFmpeg/dav1d pipeline): AV1 on Apple TV (no HW AV1 on tvOS), VP9.
/// AVSampleBufferRenderSynchronizer is the master clock; display layer attached for A/V sync.
/// Atmos: E-AC-3 JOC goes to the renderer compressed; TrueHD Atmos and DTS:X render to APAC when
/// `ObjectAudioRendering` asks for it (see `SoftwareAtmosRoute`). Everything else decodes to PCM.
@MainActor
final class SoftwarePlaybackHost {
    /// Codecs whose presentation reordering has an established bound get the read-ahead's
    /// successor-PTS coverage; every other codec keeps strict packet-duration coverage. HEVC's bound
    /// is FFmpeg's own: `sps_max_num_reorder_pics > HEVC_MAX_DPB_SIZE - 1` (15) is rejected
    /// (n8.1.2 hevc/ps.c:1397-1403), inside the 32-timestamp queue. VC-1's max_b_frames is at most
    /// 7 (n8.1.2 vc1.c:346,426), also within that queue including a field-picture margin. Its
    /// 33 ms packet durations over 33/34 ms timestamps otherwise create the same tiny holes.
    /// On the duration model a Matroska
    /// file muxed with 41 ms durations against 41/42 ms deltas split at every 42 ms step (#613).
    nonisolated static func presentationReorderDepth(codecID: UInt32) -> Int? {
        switch codecID {
        case AV_CODEC_ID_H264.rawValue, AV_CODEC_ID_HEVC.rawValue, AV_CODEC_ID_VC1.rawValue: return 32
        // WMV1/2 decode only I/P pictures (FFmpeg msmpeg4dec.c / wmv2dec.c): no B reorder.
        // Still hold one successor; never invent the last picture's presentation duration.
        case AV_CODEC_ID_WMV1.rawValue, AV_CODEC_ID_WMV2.rawValue: return 1
        // VP9 and AV1 packets come in presentation order: a hidden reference shares the packet of the
        // picture shown with it (a VP9 superframe, an AV1 temporal unit). Matroska rounds a 60 fps
        // picture to 16 ms over 16/17 ms timestamps, so the duration model split after two of three pictures.
        case AV_CODEC_ID_VP9.rawValue, AV_CODEC_ID_AV1.rawValue: return 1
        default: return nil
        }
    }

    /// Only codec sample geometry is admitted, never the WMA bitrate fallback in
    /// av_get_audio_frame_duration2. Parameters are copied before the read-ahead thread starts.
    /// Variable/packed or reservoir-dependent packet layouts stay strict until proven separately.
    nonisolated static func audioPacketTiming(_ parameters: UnsafeMutablePointer<AVCodecParameters>)
        -> SoftwareAudioPacketTiming? {
        let p = parameters.pointee
        guard p.sample_rate > 0, p.sample_rate <= 768_000 else { return nil }
        let samples: Int32
        switch p.codec_id {
        case AV_CODEC_ID_AC3: samples = 1536
        case AV_CODEC_ID_MP1: samples = 384
        case AV_CODEC_ID_MP2: samples = 1152
        case AV_CODEC_ID_MP3: samples = p.sample_rate <= 24000 ? 576 : 1152
        case AV_CODEC_ID_AAC, AV_CODEC_ID_EAC3:
            // Includes known AAC 960/1024/SBR geometry. A packet with a different declared
            // duration fails the sample-clock admission instead of inheriting the initial size.
            guard p.frame_size > 1 else { return nil }
            samples = p.frame_size
        case AV_CODEC_ID_FLAC:
            // AE#1246: STREAMINFO with min == max block size is a fixed-blocksize stream, every
            // frame but the last. Without it a FLAC 4096 at 48 kHz in Matroska (85.33 ms in 1 ms
            // ticks) split the coverage at each rounding gap, and the buffer position stalled.
            guard let blockSize = flacFixedBlockSize(p) else { return nil }
            samples = blockSize
        case AV_CODEC_ID_WMAV1, AV_CODEC_ID_WMAV2:
            let flagOffset = p.codec_id == AV_CODEC_ID_WMAV1 ? 2 : 4
            guard p.sample_rate <= 50_000, p.ch_layout.nb_channels > 0,
                  p.ch_layout.nb_channels <= 2, p.block_align > 0,
                  Int(p.extradata_size) >= flagOffset + 2, let data = p.extradata else { return nil }
            let flags = UInt16(data[flagOffset]) | (UInt16(data[flagOffset + 1]) << 8)
            // A reservoir superframe can depend on the previous packet and yield several
            // frames: byte length/bitrate is not proof of its sample count.
            guard flags & 2 == 0 else { return nil }
            if p.sample_rate <= 16_000 { samples = 512 }
            else if p.sample_rate <= 22_050 || (p.codec_id == AV_CODEC_ID_WMAV1 && p.sample_rate <= 32_000) {
                samples = 1024
            } else { samples = 2048 }
            return .init(sampleRate: p.sample_rate,
                         layout: .fixed(samples: samples, packetBytes: Int(p.block_align)))
        default:
            let bits = av_get_exact_bits_per_sample(p.codec_id)
            guard bits > 0, bits % 8 == 0, p.ch_layout.nb_channels > 0,
                  p.ch_layout.nb_channels <= 64 else { return nil }
            return .init(sampleRate: p.sample_rate,
                         layout: .pcm(bytesPerSampleFrame: Int(bits / 8) * Int(p.ch_layout.nb_channels)))
        }
        return .init(sampleRate: p.sample_rate, layout: .fixed(samples: samples, packetBytes: nil))
    }

    /// The block size STREAMINFO declares when its minimum and maximum agree, nil otherwise. Takes
    /// both extradata shapes FFmpeg's FLAC decoder takes: the bare 34-byte block, or `fLaC` with
    /// its metadata block header in front (Matroska's CodecPrivate).
    nonisolated static func flacFixedBlockSize(_ p: AVCodecParameters) -> Int32? {
        guard let data = p.extradata, p.extradata_size >= 34 else { return nil }
        let start: Int
        if data[0] == 0x66, data[1] == 0x4C, data[2] == 0x61, data[3] == 0x43 {
            guard p.extradata_size >= 42, data[4] & 0x7F == 0 else { return nil }
            start = 8
        } else {
            start = 0
        }
        let minimum = Int32(data[start]) << 8 | Int32(data[start + 1])
        let maximum = Int32(data[start + 2]) << 8 | Int32(data[start + 3])
        guard minimum == maximum, minimum >= 16 else { return nil }
        return minimum
    }

    /// Bounds of the memory store wherever it runs, by platform default or `.memory` (#827).
    nonisolated static let memoryPacketStoreBounds = (forwardBytes: 96 << 20, historyBytes: 128 << 20)

    /// The software VOD packet store's bounds on tvOS, which keeps it in purgeable memory
    /// (`SoftwarePacketMemoryFIFO`) instead of session files; nil elsewhere, where the disk store and
    /// the session retention budget apply. On an Apple TV 4K (A12) the disk store's appends took
    /// 100 to 600 ms while a download ran and the demux thread stalled behind them, so video it had
    /// parked was decoded late and dropped: 22 to 42 drops in a 150 s soak of a 4K title, against
    /// 0 to 3 in 8 of 9 runs with the store in memory (one run had 26, not seen again). The forward
    /// window is 96 MB (about 8 s of a 95 Mbit/s title, on top of the forward-seconds limit); played
    /// history up to 128 MB stays volatile, so the kernel may take it back and a seek into what it
    /// took refetches. Peak footprint of a 4K
    /// FEL session on the A12: ~655 MB against ~580 MB with the disk store.
    nonisolated static let memoryPacketStoreBudget: (forwardBytes: Int, historyBytes: Int)? = {
        #if os(tvOS)
        return memoryPacketStoreBounds
        #else
        return nil
        #endif
    }()


    /// Zero still needs a working spool; every choice retains the volume and shared-claim clamp.
    nonisolated static func packetCacheBudgetBytes(requestedBytes: Int?, availableBytes: Int64?,
                                                   capRelaxed: Bool) -> Int {
        let budget = HLSVideoEngine.resolveSessionCacheBudget(
            requestedBytes: requestedBytes, volumeAvailableBytes: availableBytes, capRelaxed: capRelaxed)
        return min(budget.volumeSafetyLimitBytes,
                   budget.baseEffectiveBytes > 0 ? budget.baseEffectiveBytes : 32 << 20)
    }

    /// Run off-main: disk construction queries volume capacity and opens temporary files.
    ///
    /// `.automatic` takes the memory store when the disk has no room or refuses. Without a store the decode
    /// loop reads the source itself, and a source that stops answering then stops the loop but not the clock:
    /// the film ran on without picture or sound, the defect of AE#1401. Nil only for `.disk`.
    nonisolated static func makePacketStore(
        storage: SoftwarePacketCacheStorage, forwardSegments: Int?,
        requestedBytes: Int? = nil, directory: URL = SoftwarePacketDiskFIFO.defaultParentDirectory,
        claims: RetentionClaims = .shared
    ) throws -> (any SoftwarePacketStore, Int, RetentionClaims.Claim?)? {
        switch storage {
        case .memory: return makeMemoryPacketStore(memoryPacketStoreBounds)
        case .disk: return try makeDiskPacketStore(forwardSegments: forwardSegments, requestedBytes: requestedBytes,
                                                   directory: directory, claims: claims)
        case .automatic:
            if let budget = memoryPacketStoreBudget { return makeMemoryPacketStore(budget) }
            if let store = try? makeDiskPacketStore(forwardSegments: forwardSegments, requestedBytes: requestedBytes,
                                                    directory: directory, claims: claims) { return store }
            EngineLog.emit("[SWHost] no room for the packet cache on disk", category: .swPlayback)
            return makeMemoryPacketStore(memoryPacketStoreBounds)
        }
    }

    nonisolated private static func makeMemoryPacketStore(
        _ budget: (forwardBytes: Int, historyBytes: Int)
    ) -> (any SoftwarePacketStore, Int, RetentionClaims.Claim?) {
        EngineLog.emit("[SWHost] packet cache in memory: forward \(budget.forwardBytes >> 20) MB, "
               + "history \(budget.historyBytes >> 20) MB", category: .swPlayback)
        return (SoftwarePacketMemoryFIFO(historyCapBytes: budget.historyBytes), budget.forwardBytes, nil)
    }

    nonisolated private static func makeDiskPacketStore(
        forwardSegments: Int?, requestedBytes: Int?, directory: URL, claims: RetentionClaims
    ) throws -> (any SoftwarePacketStore, Int, RetentionClaims.Claim?)? {
        let segments = HLSVideoEngine.clampedForwardWindow(forwardSegments)
        let temp = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let available = (try? temp.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
            .volumeAvailableCapacity.map(Int64.init)
        let capRelaxed = HLSVideoEngine.retentionCapRelaxed(forwardWindowSegments: segments)
        let claim = claims.claim(volumeAvailableBytes: available) {
            packetCacheBudgetBytes(requestedBytes: requestedBytes, availableBytes: $0, capRelaxed: capRelaxed)
        }
        guard claim.bytes > 0 else { return nil }
        let fifo = try SoftwarePacketDiskFIFO(
            chunkTargetBytes: min(4 << 20, max(8, claim.bytes)),
            parentDirectory: directory)
        return (fifo, claim.bytes, claim)
    }

    // MARK: - Published state (mirrors NativeAVPlayerHost surface)

    /// Frames enqueued on the display layer; read by LiveTelemetrySampler at 1 Hz for observed FPS. Lock-guarded (demux thread writes, main-actor reads).
    nonisolated var framesEnqueued: Int {
        framesEnqueuedLock.lock()
        defer { framesEnqueuedLock.unlock() }
        return _framesEnqueued
    }
    nonisolated private func bumpFramesEnqueued() -> Int {
        framesEnqueuedLock.lock()
        defer { framesEnqueuedLock.unlock() }
        let previous = _framesEnqueued
        _framesEnqueued &+= 1
        return previous
    }
    private let framesEnqueuedLock = NSLock()
    nonisolated(unsafe) private var _framesEnqueued: Int = 0

    /// #220: the pump demuxer's network sliding window, for the periodic memprobe. Paired with
    /// the subtitle side reader's own window, the two connections are separately attributable.
    var ioWindowDiagnostics: (windowBytes: Int, aheadBytes: Int, parked: Bool)? {
        demuxer?.ioWindowDiagnostics
    }

    /// #240: lifetime bytes this pump pulled from the source, so the memprobe can put it next to the
    /// subtitle side reader's own total and say which one took the link.
    var demuxerBytesFetched: Int64? {
        demuxer?.avioBytesFetched
    }

    /// AE#514: bytes of the played streams by presentation time on the source axis (the axis of
    /// `sourceClockSeconds`), fed by the read loops once the timeline fold has been applied.
    nonisolated let playedMediaLedger = PlayedMediaLedger()

    @Published private(set) var isReady: Bool = false
    @Published private(set) var currentTime: Double = 0
    /// Raw synchronizer clock in the SOURCE axis (same axis as demuxed packet PTS and
    /// subtitle cues). Equals `currentTime` for zero-based sources; diverges by the
    /// session-zero offset on live and mid-stream-joined sources (#107). The engine
    /// publishes this as `clock.sourceTime` so the subtitle overlay drainer scans the
    /// packet store on the right axis.
    @Published private(set) var sourceClockSeconds: Double = 0
    /// The pump has paused the synchronizer to refill: the live feeder at a dry ring (#107, a
    /// source that paused or delivers below real time) or the on-demand loop with its audio lead
    /// exhausted. The engine folds it into `isBuffering`, so `playbackPhase` reads `.rebuffering`
    /// from the moment the clock stops, as it does on the AVPlayer-backed hosts; before, the phase
    /// stayed `.playing` over a standing picture until the reader's own stall timeout promoted it
    /// to `.stalled`, and a host app watching the clock had nothing to tell a paused source from a
    /// dead session.
    @Published private(set) var isRebuffering: Bool = false
    /// AE#1168: how far the hold behind `isRebuffering` is from resuming. Written by the pump that holds
    /// the clock, cleared with the flag. The engine reads it only while it reports a rebuffer, so a
    /// reading that lands after the clear is never shown.
    @Published private(set) var rebufferProgress: RebufferProgress?
    /// A position on the session axis the live feeder wants the picture moved up to after an edge
    /// rebuffer resumed behind a backlog the source handed over at once (the join lead behind the
    /// newest media, decided by `SoftwareLiveJoinPolicy` as the join itself was). The engine seeks
    /// there as its own rejoin; the host does not move the cursor itself.
    let liveResumeCatchUp = PassthroughSubject<Double, Never>()
    @Published private(set) var duration: Double = 0
    @Published private(set) var rate: Float = 0
    /// #376: carries the classification with the message, so the engine can publish both.
    @Published private(set) var failure: PlaybackErrorInfo?
    @Published private(set) var didReachEnd: Bool = false

    /// Enhancement layer type for Profile 7 streams (FEL or MEL), used for decoder selection
    var elType: String? = nil

    /// Which layer of a Dolby Vision source to present (.automatic or .baseLayerOnly).
    var dolbyVisionHandling: DolbyVisionHandling = .automatic

    /// Opt-in to full dual-layer Dolby Vision (Profile 7 FEL) decoding and Metal GPU composition over single-layer fallback.
    var preferDualLayerDolbyVision: Bool = false

    /// #846: set by the load before `load(demuxer:...)`; non-nil runs the upscale stage on every decoded frame.
    var upscalePlan: UpscalePlan?
    /// Which scaler a mid-stream size change gets (`FrameUpscaler`); nil keeps the plan's.
    var upscaleSizePolicy: UpscaleSizePolicy?

    /// The stage built for the current plan (a `FrameUpscaler`), nil when none was.
    /// Typed loosely because the class does not exist in simulator builds or before OS 26.
    private(set) var frameUpscaler: AnyObject?

    /// #957: set by the load before `load(demuxer:...)`; non-nil runs the picture processing on every decoded frame.
    var videoProcessingPlan: VideoProcessingPlan?

    /// The stage built for the current processing plan (a `FrameToneMapper`), nil when none was. Typed
    /// loosely for the same reason as `frameUpscaler`.
    private(set) var frameToneMapper: AnyObject?

    /// AE#957: the queue the upscaler or the tone map runs in, two frames on the GPU at once, or the
    /// decoder's pool copy when neither does (`asyncPoolCopy`). Nil when nothing wraps the frame handler.
    /// Settled after every decoder flush or drain (`settleFramePipeline`).
    private(set) var framePipeline: PipelinedFrameStage?

    /// The copy out of FFmpeg's pool, off the decoder's thread. Nil under a GPU stage.
    private(set) var asyncPoolCopy: AsyncPoolCopy?

    /// Delivers the frames the GPU stage still holds, so they reach the renderer before it is flushed or
    /// drained, as when the stage waited for each frame. Call it right after `videoDecoder.flush()`.
    func settleFramePipeline() {
        framePipeline?.settle()
    }

    /// Forwarded Dolby Vision profile number (e.g. 7, 8) if detected from bitstream or container
    var configuredDVProfile: Int?

    /// #315: `AVSampleBufferDisplayLayer.isReadyForDisplay` for the renderer's layer, this path's
    /// answer to "there is a picture". Frames enqueued is not that answer: it counts what the
    /// decoder handed over, and #298 is the report where every one of them went into a layer no
    /// host had bound.
    ///
    /// A LEVEL that falls whenever the layer loses its picture; the engine folds it into the
    /// load-scoped `AetherEngine.hasFirstFrameReadyForDisplay`, which is what hosts consume. A
    /// session with no video stream never arms the observation and leaves this false.
    @Published private(set) var isVideoReadyForDisplay: Bool = false

    /// #315: `readyForDisplay` observation on the renderer's layer, re-armed per load and torn down
    /// with the session.
    private var readyForDisplayObserver: NSObjectProtocol?

    /// #353: the size this session's picture presents at, coded dimensions under the pixel aspect
    /// ratio the decoder attached; nil until the renderer builds its first sample buffer and on
    /// sources with no video. The engine mirrors it as `AetherEngine.softwareDisplaySize`, which is
    /// what hosts read; this host is built per load, so it starts unknown by construction.
    @Published private(set) var videoDisplaySize: CGSize?

    /// Fires (off-main) once per session the first time HDR10+ dynamic
    /// metadata appears on a decoded frame. Hooked by `AetherEngine` to
    /// upgrade the published `videoFormat` from `.hdr10` → `.hdr10Plus`.
    nonisolated(unsafe) var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    /// `LoadOptions.hdr10PlusHandling == .strip`: no HDR10+ attachment on any frame, and no `.hdr10Plus` upgrade.
    nonisolated(unsafe) var stripsHDR10Plus = false

    /// Fires (off-main) when the demux loop re-anchors the clock at a first sample past the load anchor,
    /// with the session zero it resolved. Hooked by `AetherEngine` to republish `mediaChapters` from the
    /// clock's real zero.
    nonisolated(unsafe) var onClockSessionZero: (@Sendable (Double) -> Void)?

    /// #800: every hold of the clock by the preroll and its end, forwarded from `AudioOutput`, off-main.
    nonisolated(unsafe) var onClockHoldTransition: (@Sendable (AudioOutput.PrerollTransition) -> Void)?

    /// AE#658: forwarded from the video decoder, off-main.
    nonisolated(unsafe) var onDecodedVideoFormat: (@Sendable (DecodedVideoFormat) -> Void)?

    /// #131: forwarded from the video decoder; decoded-frame A53 cc_data triplets, presentation order.
    nonisolated(unsafe) var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?

    /// AE#1380: every seek, the host's own recoveries included, once no caption of the old position can
    /// follow and before the first one of the new position.
    var onA53CaptionsRepositioned: (@Sendable () -> Void)?

    // MARK: - Output

    /// The display layer the engine attaches to the bound `AetherPlayerView`.
    /// Owned by `SampleBufferRenderer`; surfaced here so the engine can
    /// hand it to the view via the same `attach(_ layer: CALayer)` entry
    /// point it uses for `AVPlayerLayer`.
    var displayLayer: AVSampleBufferDisplayLayer { renderer.displayLayer }

    /// Whether VideoToolbox decodes the video, through its own decoders or libavcodec's hwaccel, rather than
    /// libavcodec / dav1d on the CPU. Only meaningful after load has returned successfully.
    var usesHardwareVideoDecoder: Bool {
        videoDecoder is HardwareVideoDecoder || decodesDualLayer
            || (videoDecoder as? SoftwareVideoDecoder)?.decodesInVideoToolbox == true
    }

    /// Sodalite#276: the hwaccel's frames started or stopped coming from VideoToolbox, off-main.
    nonisolated(unsafe) var onHardwareVideoDecodeChange: (@Sendable () -> Void)?

    /// AE#711 follow-up: the picture on screen now, read back from the renderer before a rebuild's
    /// `stop()` flushes it, so the engine can hold it over the new host's startup. Falls back to the
    /// newest frame enqueued, which a layer that is not on screen is all there is of.
    func displayedFrame() -> CVPixelBuffer? {
        if #available(visionOS 1.1, *),
           let shown = renderer.displayLayer.sampleBufferRenderer.displayedPixelBuffer() {
            _ = renderer.window(ofShown: shown)
            renderer.restoreDolbyVision(onShown: shown)
            return shown
        }
        return renderer.lastEnqueuedFrame
    }

    /// AE#1318: the frame on screen for a screenshot, with the format description it was enqueued
    /// with, which holds the colour attachments the readback dropped. nil while the renderer plays (its readback answers only at
    /// rate 0), while an upscale stage runs (its frames are display-sized, not the source), and for
    /// a windowed upscale frame, which shows only part of the picture. Unlike `displayedFrame()` it
    /// never answers with the newest enqueued frame itself: that one may be ahead of the screen.
    func capturableShownFrame() -> (frame: CVPixelBuffer, format: CMFormatDescription?)? {
        guard upscalePlan == nil, #available(visionOS 1.1, *),
              let shown = renderer.displayLayer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        if case .some(.some) = renderer.window(ofShown: shown) { return nil }
        return (shown, renderer.formatDescription(ofShown: shown))
    }

    /// SW-PiP Phase C: engine-fed cue mirror + PiP gate for the renderer's frame compositor.
    func updateSubtitleCompositor(cues: [SubtitleCue], enabled: Bool, delaySeconds: Double) {
        renderer.subtitleCompositor.update(cues: cues, enabled: enabled, delaySeconds: delaySeconds)
    }

    func setSubtitleOverlayProvider(_ provider: SubtitleFrameOverlayProvider?) {
        renderer.subtitleCompositor.setOverlayProvider(provider)
    }

    func invalidateSubtitleOverlay() {
        renderer.subtitleCompositor.invalidateOverlay()
    }

    // MARK: - Upscale window (Sodalite#118 follow-up)

    /// See `SampleBufferRenderer.setWindowTransitionObserver`.
    func setUpscaleWindowObserver(_ observer: (@Sendable () -> Void)?) {
        renderer.setWindowTransitionObserver(observer)
    }

    func takeUpscaleWindowTransition(through seconds: Double) -> CGRect?? {
        renderer.takeWindowTransition(through: seconds)
    }

    func takeUpscaleWindowTransition(reachingShown shown: CVPixelBuffer) -> CGRect?? {
        renderer.takeWindowTransition(reachingShown: shown)
    }

    var nextUpscaleWindowTransitionSeconds: Double? { renderer.nextWindowTransitionSeconds }

    var nextUpscaleWindowTransitionWindow: CGRect?? { renderer.nextWindowTransitionWindow }

    /// The window of the frame the layer shows right now (nil: a whole frame), or `.none` when the layer
    /// cannot say (no readback on this system, nothing shown yet).
    var displayedUpscaleWindow: CGRect?? {
        guard let shown = shownFrameWithKnownWindow else { return .none }
        return renderer.window(ofShown: shown)
    }

    /// The layer's readback of the frame it shows, when this renderer knows that frame's window.
    var shownFrameWithKnownWindow: CVPixelBuffer? {
        guard #available(visionOS 1.1, *),
              let shown = renderer.displayLayer.sampleBufferRenderer.displayedPixelBuffer(),
              case .some = renderer.window(ofShown: shown) else { return nil }
        return shown
    }

    var rendererSourceClock: (seconds: Double, rate: Double)? { renderer.sourceClock }

    // MARK: - Internals

    private let renderer: SampleBufferRenderer
    /// Sodalite#236: the rate read off the packets when the declared one is no standard rate. Set before `load`.
    var measuredFrameRate: AVRational?
    /// Swapped per codec at load(): SoftwareVideoDecoder for AV1 and unsupported hardware formats, HardwareVideoDecoder for HEVC/VP9. Protocol keeps the demux loop codec-agnostic.
    private var videoDecoder: any VideoDecodingPipeline
    private var audioDecoder: (any SoftwareAudioProducing)?
    /// What the object renderer is doing on this host; nil unless TrueHD Atmos or DTS:X is rendered.
    var objectAudioActivity: ObjectAudioActivity? { audioDecoder?.objectAudioActivity }
    /// How this session's audio reaches the renderer (`SoftwareAtmosRoute`), for the logs and the tests.
    private(set) var audioRoute: SoftwareAtmosRoute = .pcm
    /// `AudioOutput.burstOutputRuns`.
    var burstOutputRuns: Bool { audioOutput?.burstOutputRuns ?? false }
    /// The route needs `AtmosOutputActivator` (`SoftwareAtmosRoute.takesAtmosOutputActivator`).
    private(set) var audioRouteTakesAtmosActivator = false
    /// The host's object-audio setting, set before `load`. Anything but `.off` lets Atmos tracks reach
    /// the renderer as Atmos instead of as the PCM decode of their core.
    var objectAudioRendering: ObjectAudioRendering = .off
    /// `LoadOptions.audioBitstreamPassthroughCodecs`.
    var bitstreamPassthrough: BitstreamPassthroughPolicy = .off
    /// Told when the bursts lost Remote IO (`AudioOutput.onBurstOutputFailed`).
    var bitstreamOutputFailed: (@Sendable (BurstOutputFailure) -> Void)? {
        didSet { audioOutput?.onBurstOutputFailed = bitstreamOutputFailed }
    }
    /// From `LoadOptions.rendersDTSXObjectAudio`: false keeps DTS on the PCM decode (AE#1060).
    var rendersDTSXObjectAudio = true

    /// AE#923: the host's audio shaping. Active shaping keeps the track on the PCM decode, past both
    /// Atmos routes, and the decoder carries it. Set before the decoder opens.
    var audioShaping = AudioShaping()

    /// From `LoadOptions.audioBridgeMode`: the PCM decode keeps a 7.1.4 or 9.1.6 PCM bed at full width
    /// only under `.lossless` (`WidePCMLayout`). Set before the decoder opens.
    var audioBridgeMode: AudioBridgeMode = .surroundCompat

    /// AE#923: whether the producer this host built carries `audioShaping`.
    private(set) var audioShapingApplied = false
    private var audioOutput: AudioOutput?
    private var demuxer: Demuxer?
    /// AE#1249: the reader of a recording that is still being written, while it grows. The time timer
    /// republishes its duration; nil for every other source and once the recording is complete.
    private var growingReader: TimeSeekableIOReader?

    /// The dynamic range this host puts on its display layer, set with the layer's HDR output when the
    /// session opens. Read by the engine after `load` for `AetherEngine.dynamicRangeState`.
    private(set) var presentedVideoFormat: VideoFormat = .sdr

    /// Whether `decoder` puts an AV1 Profile 10 RPU on the frames it decodes from `stream`. Both AV1
    /// decoders do, under the same tests they open with: VideoToolbox where it decodes AV1
    /// (`HardwareVideoDecoder.decodesAV1DolbyVision`), libavcodec everywhere else and under
    /// `decodesAV1DolbyVisionInSoftware`. `attachEnabled` off leaves every frame without one.
    nonisolated static func decoderAttachesAV1DolbyVisionRPU(
        _ decoder: any VideoDecodingPipeline,
        stream: UnsafeMutablePointer<AVStream>
    ) -> Bool {
        guard AV1DolbyVisionRPU.attachEnabled else { return false }
        switch decoder {
        case let hardware as HardwareVideoDecoder:
            return HardwareVideoDecoder.decodesAV1DolbyVision(stream: stream)
                && AV1DolbyVisionRPU.kind(stream: stream, baseLayerOnly: hardware.presentsAV1BaseLayer) != nil
        case let software as SoftwareVideoDecoder:
            return AV1DolbyVisionRPU.kind(stream: stream, baseLayerOnly: software.presentsAV1BaseLayer) != nil
        default: return false
        }
    }

    /// Whether `decoder` puts the RPU of an HEVC stream on its frames. Asked before the
    /// decoder opens, under the test it opens with.
    nonisolated static func decoderCarriesHEVCDolbyVision(
        _ decoder: any VideoDecodingPipeline,
        stream: UnsafeMutablePointer<AVStream>
    ) -> Bool {
        (decoder as? HardwareVideoDecoder)?.wantsHEVCDolbyVision == true && HEVCDolbyVision(stream: stream) != nil
    }

    private var vodPacketReadAhead: SoftwarePacketReadAhead?
    /// Forward-only ordinary Live source; held until both source and parked-video cleanup finish.
    private var directLiveReadAhead: DirectLiveAudioReadAhead?
    /// #687: this host's entries in the process-wide retention ledger, released on `stop()`.
    private var retentionClaims: [RetentionClaims.Claim] = []
    @Published private(set) var residentRanges: [ClosedRange<Double>] = []
    private let residentRangePublication = SoftwareResidentRangePublication()

    /// The same public buffered-position axis as the live and native hosts, but backed by
    /// actual compressed A/V packet coverage. nil when no continuous cache span contains the clock.
    var cachedVODSessionTime: Double? {
        guard let frontier = vodPacketReadAhead?.snapshot.frontier else { return nil }
        return max(0, frontier - max(0, clockSessionZero))
    }

    var cachedVODBytes: Int64? { vodPacketReadAhead.map { Int64($0.snapshot.residentBytes) } }
    var vodPacketCacheSnapshot: SoftwarePacketReadAhead.Snapshot? { vodPacketReadAhead?.snapshot }

    /// #107 round 2: a session-axis position on the source axis. The one place that mapping is
    /// made, for callers inside the host and outside it alike; the identity for a zero-based
    /// source, which is why the omissions only ever showed on a mid-stream-joined one.
    ///
    /// The two session shapes anchor on different things and always have: the live feeder anchors
    /// on the first packet's PTS as it arrives, the VOD path on the anchor `SWClockAnchorPolicy`
    /// resolved at the first decoded sample, which carries the resume offset with it.
    func sourceSeconds(forSession seconds: Double) -> Double {
        guard isLive else {
            return SWClockAnchorPolicy.sourceSeconds(forSession: seconds,
                                                     sessionZeroSeconds: clockSessionZero)
        }
        liveEdgeLock.lock()
        defer { liveEdgeLock.unlock() }
        return (sessionStartPts.isFinite ? sessionStartPts : 0) + seconds
    }

    /// The session position in the timestamps the recording tap sees, which no fold has touched.
    func recordingSourceSeconds(forSession seconds: Double) -> Double {
        recordingFoldAxis.rawSeconds(forFolded: sourceSeconds(forSession: seconds))
    }

    /// The inverse of `recordingSourceSeconds(forSession:)`, nil before the first packet.
    func recordingSessionSeconds(forSource pts: Double) -> Double? {
        liveSessionSeconds(forSource: recordingFoldAxis.foldedSeconds(forRaw: pts))
    }

    /// The live feeder's inverse of `sourceSeconds(forSession:)`: a source PTS on the session axis,
    /// nil before the first packet has anchored the session.
    func liveSessionSeconds(forSource pts: Double) -> Double? {
        liveEdgeLock.lock()
        defer { liveEdgeLock.unlock() }
        guard isLive, sessionStartPts.isFinite, pts.isFinite else { return nil }
        return max(0, pts - sessionStartPts)
    }

    private let demuxQueue = DispatchQueue(label: "engine.sw.demux", qos: .userInitiated)

    /// #254: every demuxer reposition runs here, never on the main actor. See
    /// `Demuxer.seekBounded(to:anchorStreamIndex:timeout:on:isSuperseded:)` for why the main actor is
    /// the wrong thread for it. Serial and separate from `demuxQueue`, whose block never returns.
    private let seekQueue = DispatchQueue(label: "engine.sw.seek", qos: .userInitiated)
    /// Runs the flushes of a seek (`flushForSeek`). Serial, so a replaced seek's flush cannot land after
    /// a newer seek's and discard packets of its position. Apart from `seekQueue`, where a newer seek's
    /// flush would wait behind a reposition that is still running.
    private let flushQueue = DispatchQueue(label: "engine.sw.seek-flush", qos: .userInitiated)

    /// Bound foreground VOD positioning independently of speculative side-reader work.
    /// Index-less containers can require several remote keyframe probes; cloud-mounted
    /// sources may take 2-3 seconds per successful range response. The former 8-second
    /// side-reader budget aborted these progressing seeks. Keep a finite total bound;
    /// repositioning still runs off-main and failed/cancelled results remain failures.
    static let seekBudgetSeconds: TimeInterval = 30.0

    /// True while a reposition is awaiting `seekQueue`. Gates the 0.25 s time tick: the synchronizer
    /// still carries the pre-seek anchor, so an ungated tick would walk the OLD position forward for
    /// the length of the reposition and then snap to the target.
    private var seekInFlight = false

    /// Transport intent for the reposition currently in flight (#292). `seek` clears `isPlaying` to park
    /// the loops, so a seek entering while another is suspended in its off-main reposition (#254) would
    /// read that cleared flag as "was paused" and land a playing session at rate 0. Rewritten by
    /// `pause()` / `play()` so an explicit transport call inside the window still wins.
    private var inFlightSeekResumeIntent = false

    /// AE#1190: whether the seek in flight lands playing. Valid only inside a seek window, where
    /// `isPlaying` is the parked loop flag: every seek writes the stash on entry, and `play()` and
    /// `pause()` rewrite it until the landing reads it. Outside a seek it can be stale (end of media
    /// clears `isPlaying` but not the stash), so nothing reads it there.
    var seekLandsPlaying: Bool { inFlightSeekResumeIntent }

    /// Guards playing/stop/rate flags and wakes the paused demux thread.
    private nonisolated let transport = RendererTransportFlags()

    /// Sodalite#104 round 4: a pause arrived before the first frame, so the loops keep reading until one
    /// is in (`PausedFirstFrame`). Set by `pause()` and by a seek that lands paused (AE#1023), cleared by
    /// `play()`, `stop()`, a seek that lands playing, and the next frame the renderer takes.
    nonisolated private var pausedBeforeFirstFrame: Bool {
        get { transport.lock.lock(); defer { transport.lock.unlock() }; return _pausedBeforeFirstFrame }
        set { transport.lock.lock(); _pausedBeforeFirstFrame = newValue; transport.lock.unlock() }
    }
    nonisolated(unsafe) private var _pausedBeforeFirstFrame = false

    /// Clears the flag and says whether it was set, in one step, so the first frame and a `play()` cannot
    /// both act on it.
    nonisolated private func takePausedBeforeFirstFrame() -> Bool {
        transport.lock.lock(); defer { transport.lock.unlock() }
        let was = _pausedBeforeFirstFrame
        _pausedBeforeFirstFrame = false
        return was
    }

    private var videoStreamIndex: Int32 = -1
    /// The audio stream this host actually serves, or -1 when it serves none: the source had no audio
    /// track, or `AudioDecoder.open` refused it and the session went video-only (AE#462). Read by the
    /// engine for the published decoder label, which used to be built from the PROBE and therefore
    /// named a decoder that never opened. Also the host's own resolve, which is not always the
    /// engine's pick (#133 live-TS by-type fallback).
    private(set) var audioStreamIndex: Int32 = -1

    /// AE#464: the host's audio presentation offset in seconds, positive = audio later. Kept here as
    /// well as on the decoder so a decoder opened later in the session (an audio-track switch, a
    /// rebuild) starts out carrying it rather than at zero.
    private(set) var audioDelaySeconds: Double = 0

    /// AE#462: how this host delivers audio, as a typed fact for the engine's published
    /// `audioDelivery`. Set once the audio decoder has been given its chance.
    private(set) var audioDelivery: AudioDelivery = .none

    private var videoTimeBaseSeconds: Double = 0
    /// Where the source's own timeline begins, read at load (`Demuxer.resolvedSourceStartOrigin`).
    private var sourceStartSeconds: Double = 0
    private var audioTimeBaseSeconds: Double = 0

    /// dav1d decoding AV1, set per session: seeks land on the nearest indexed keyframe (`SWKeyframeSnap`),
    /// out of the index's keyframes in source seconds as `refreshSnapKeyframes` last read them.
    private var snapsSeeksToKeyframes = false
    private var snapKeyframeSeconds: [Double] = []

    // MARK: - Live / DVR

    /// #544: decodes a scrub still out of `dvrRing`. Built beside the playback decoder so it never
    /// holds a stream pointer of its own, and driven only from `stillQueue`, off the demux and feed
    /// loops, so a preview frame never costs playback a packet.
    ///
    /// AE#595: built on the first request rather than at session start. It is a second decoder and
    /// its frame buffers, roughly 12 MB on a 1080i channel, standing for the whole session on a box
    /// with under 4 GB of RAM, for a feature most viewers of a live channel never touch. The first
    /// scrub already pays a decode of a whole GOP out of the ring, so the codec open rides along
    /// inside a cost the caller is waiting on anyway. The slot is what keeps a source it cannot
    /// open from being retried sixteen times a second.
    private var stillExtractorSlot = OneShotSlot<SoftwareStillExtractor>()
    private let stillQueue = DispatchQueue(label: "engine.sw.still", qos: .userInitiated)
    private let stillRequests = StillRequestCounter()

    /// Newest-wins ticket for still requests. A held scrub asks about sixteen times a second and the
    /// queue is serial, so without a ticket the queue takes work faster than it retires it: the card
    /// falls further behind the thumb with every request, and the decoding outlives the commit.
    final class StillRequestCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value: UInt64 = 0

        func next() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            value &+= 1
            return value
        }

        var latest: UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
    }

    /// Disk-spooled DVR rewind ring; non-nil for live sessions with dvrWindowSeconds set. Demux-thread appended (internally locked).
    nonisolated(unsafe) private var dvrRing: PacketRingBuffer?

    /// AE#1100: the track the live feeder, or without a ring the live read loop, plays. Swapped by
    /// `switchLiveAudioInPlace(to:)`. Nil on every other route.
    private var liveAudioSelection: LiveAudioSelection?
    /// AE#1100: the audio tracks the live reader stores beside the one it started on, by stream index,
    /// with their time bases in seconds.
    private var liveAlternateAudioStreams: [Int32: Double] = [:]
    /// AE#1100: the track the live session started on. The ring's reader keeps folding the timeline on
    /// it after a switch, since it runs for the whole session.
    private var liveReferenceAudioStreamIndex: Int32 = -1

    /// Same construction path for the live decoder and controlled-source contract fixtures.
    @discardableResult
    func prepareLiveDVR(windowSeconds window: Double, retention: SoftwareDVRRetentionOptions? = nil,
                        requestedBytes: Int? = nil) -> PacketRingBuffer? {
        let base = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("aether-segments", isDirectory: true)
        let scratch = base.appendingPathComponent("dvr-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            // The chunk spool's disk budget and the caller's lease cap both apply.
            let available = (try? base.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?
                .volumeAvailableCapacity.map(Int64.init)
            let claim = RetentionClaims.shared.claim(volumeAvailableBytes: available) {
                PacketRingBuffer.liveByteBudget(volumeAvailableBytes: $0, requestedBytes: requestedBytes)
            }
            let budget = claim.bytes
            let ring = try PacketRingBuffer(windowSeconds: window, scratch: scratch,
                                            byteBudget: budget, retention: retention)
            claim.track { [weak ring] in ring?.diskBytes ?? 0 }
            retentionClaims.append(claim)
            dvrRing = ring
            EngineLog.emit("[SWHost] DVR ring armed window=\(String(format: "%.0f", window))s budget=\(budget >> 20)MiB scratch=\(scratch.lastPathComponent)", category: .swPlayback)
            return ring
        } catch {
            EngineLog.emit("[SWHost] DVR ring create failed (\(error)); live-only fallback", category: .swPlayback)
            dvrRing = nil
            return nil
        }
    }

    @discardableResult
    func setLiveDVRLimits(_ limits: LiveDVRLimits, availableBytes: Int64?) -> Bool {
        guard let ring = dvrRing, !dvrRingHoldsCushionOnly else { return false }
        let applied = ring.setLimits(limits, availableBytes: availableBytes)
        if applied { transport.broadcast() }
        return applied
    }
    var liveDVRBytes: Int? { dvrRing?.retainedBytes }

    // MARK: - AE#1100 live audio switch in place

    enum LiveAudioSwitchOutcome: Equatable {
        case switched
        /// A stop or a newer pick owns the host now.
        case superseded
        /// This session cannot switch without a rebuild; the reason is for the log.
        case unavailable(String)
    }

    /// Whether `switchLiveAudioInPlace(to:)` can serve `index`: a live session that stores the track,
    /// in its ring or in the read loop's backlog, and a clock that has started (before that the reseed
    /// has no playhead to keep).
    func canSwitchLiveAudioInPlace(to index: Int32) -> Bool {
        liveAudioSwitchRefusal(to: index) == nil
    }

    /// Why `switchLiveAudioInPlace(to:)` cannot serve `index` right now, nil when it can. For the log.
    func liveAudioSwitchRefusalReason(to index: Int32) -> String? {
        liveAudioSwitchRefusal(to: index, ignoringTheClock: true)
    }

    /// Whether this live session can switch to another of its audio tracks in place at all. False when
    /// it has a single audio track or cannot switch without a rebuild.
    var switchesLiveAudioInPlace: Bool {
        isLive && liveAudioSelection != nil && !liveAlternateAudioStreams.isEmpty && !stopRequested && failure == nil
    }

    /// Whether `index` could switch in place once the clock has started: a pick that arrives right after
    /// the load, before the first audio buffer, waits for the clock instead of being refused.
    func canSwitchLiveAudioInPlaceOnceTheClockStarts(to index: Int32) -> Bool {
        liveAudioSwitchRefusal(to: index, ignoringTheClock: true) == nil
    }

    /// Waits until the clock has started, the session stops, or `seconds` pass. True when it started.
    func clockStarts(within seconds: Double) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while !clockArmed {
            guard !Task.isCancelled, !stopRequested, failure == nil,
                  ProcessInfo.processInfo.systemUptime < deadline else { return false }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    private func liveAudioSwitchRefusal(to index: Int32, ignoringTheClock: Bool = false) -> String? {
        guard isLive, dvrRing != nil || directLiveReadAhead != nil, liveAudioSelection != nil, demuxer != nil else {
            return "not a live session fed from a ring or the direct read-ahead"
        }
        guard !stopRequested, failure == nil else { return "the session is stopping or failed" }
        guard ignoringTheClock || clockArmed else { return "the clock has not started yet" }
        guard index == liveReferenceAudioStreamIndex || liveAlternateAudioStreams[index] != nil else {
            return "stream \(index) is not one of the audio tracks this session keeps"
        }
        return nil
    }

    /// AE#1100: switches the live session to another audio track without touching the source. The
    /// reader has stored that track in the ring since the session began, so a new decoder is opened
    /// for it and the feeder is reseeded at the playhead, the way a DVR seek to the same spot would.
    /// The position, the rewind window and the source connection all stay. Without a ring nothing is
    /// reseeded: the read loop starts the new track from its backlog (`LiveSoundBacklog`).
    func switchLiveAudioInPlace(to index: Int32) async -> LiveAudioSwitchOutcome {
        if index == audioStreamIndex { return .switched }
        if let refusal = liveAudioSwitchRefusal(to: index) { return .unavailable(refusal) }
        guard let selection = liveAudioSelection, let dem = demuxer,
              let stream = dem.stream(at: index) else { return .unavailable("stream \(index) has no stream entry") }
        let tb = stream.pointee.time_base
        guard tb.den > 0 else { return .unavailable("stream \(index) has no time base") }
        let made: (producer: any SoftwareAudioProducing, route: SoftwareAtmosRoute)
        do {
            made = try await makeAudioProducer(demuxer: dem, streamIndex: index, isLive: true)
        } catch is CancellationError {
            return .superseded
        } catch {
            return .unavailable("the decoder for stream \(index) did not open: \(error)")
        }
        guard !stopRequested, liveAudioSelection === selection else {
            made.producer.close()
            return .superseded
        }
        let previous = audioStreamIndex
        let timeBaseSeconds = Double(tb.num) / Double(tb.den)
        // Closed right after the swap. Safe under a running feeder: decode and close share the
        // decoder's lock, a decode after close returns nothing, and what one in flight produced
        // meets the reseed's flush.
        let outgoing = audioDecoder
        audioDecoder = made.producer
        audioStreamIndex = index
        audioTimeBaseSeconds = timeBaseSeconds
        audioRoute = made.route
        audioRouteTakesAtmosActivator = made.route.takesAtmosOutputActivator(
            decodesWidePCM: WidePCMLayout.decodesWide(stream.pointee.codecpar, shaping: audioShaping, mode: audioBridgeMode))
        audioShapingApplied = audioShaping.isActive(forSourceChannels: stream.pointee.codecpar.pointee.ch_layout.nb_channels)
            && made.route.carriesShaping(audioShaping)
        selection.replace(streamIndex: index, decoder: made.producer, timeBaseSeconds: timeBaseSeconds)
        liveReplayContext.playedAudioStream = index
        outgoing?.close()
        if dvrRing == nil {
            directLiveReadAhead?.packets.wakeConsumer()
            EngineLog.emit(
                "[SWHost] live audio switched in place without a ring: stream \(previous) -> \(index); the read "
                + "loop starts it from its backlog just past the clock without reopening the source",
                category: .swPlayback)
            return .switched
        }
        let clock = audioOutput?.currentTimeSeconds ?? .nan
        let target = liveSessionSeconds(forSource: clock) ?? currentTime
        EngineLog.emit(
            "[SWHost] AE#1100 live audio switched in place: stream \(previous) -> \(index), reseeding at "
            + "\(String(format: "%.2f", target))s without reopening the source",
            category: .swPlayback)
        switch await seek(to: target) {
        case .superseded: return .superseded
        default: return .switched
        }
    }
    /// A live session without a DVR window that asked for `liveEdgeCushionSeconds`: the ring exists
    /// only so the join can wait for the cushion and play behind the reader, and the session still
    /// publishes no rewind window, so a seek stays refused as on any live-only session.
    nonisolated(unsafe) private var dvrRingHoldsCushionOnly = false

    var liveDVRWindowSeconds: Double? { dvrRingHoldsCushionOnly ? nil : dvrRing?.retainedWindowSeconds }
    var liveDVRResidentFloor: Double? {
        dvrRingHoldsCushionOnly ? nil : ringResidentFloor
    }

    /// Where an evicted feed cursor lands, on the session axis. A DVR ring keeps the viewer's rewind
    /// and lands on its oldest keyframe. A cushion ring is always full, so its oldest keyframe is the next
    /// one evicted: it lands the join lead behind the newest media instead (AE#1267).
    private func evictionRecoveryTarget(ring: PacketRingBuffer) -> Double? {
        guard let floor = ringResidentFloor else { return nil }
        guard dvrRingHoldsCushionOnly, let depth = ring.retainedWindowSeconds else { return floor }
        liveEdgeLock.lock()
        let newest = newestSourcePts, start = sessionStartPts
        liveEdgeLock.unlock()
        guard newest.isFinite, start.isFinite else { return floor }
        let lead = liveHoldback.evictionRecoveryLeadSeconds(retainingSeconds: depth)
        return max(floor, newest - lead - start)
    }

    /// The oldest retained keyframe on the session axis, for any ring. A cushion-only ring advertises
    /// no rewind window, but a cursor it evicted still has to land on it (AE#1267).
    private var ringResidentFloor: Double? {
        guard let pts = dvrRing?.oldestKeyframePts else { return nil }
        liveEdgeLock.lock(); defer { liveEdgeLock.unlock() }
        guard sessionStartPts.isFinite else { return nil }
        return max(0, pts - sessionStartPts)
    }

    /// AE#560: the live recording sink, read on the demux thread for every source packet.
    /// AE#560 / AE#1257: the running recording and the lookback ring.
    nonisolated let recordingTap = LiveRecordingTap()
    /// Where the live timeline folds, for the lookback, which holds the source's own timestamps.
    nonisolated let recordingFoldAxis = LiveFoldAxis()
    /// `LoadOptions.recordingLookbackSeconds`. Set by the engine before `load()`.
    nonisolated(unsafe) var recordingLookbackSeconds: Double = 0

    /// True for a live session. Gates ring fill, edge publishing, and the
    /// live-DVR seek branch so the non-live SW path is untouched.
    private var isLive: Bool = false

    /// First packet's PTS (seconds); SW timeline is "seconds since first frame" = newestPts - sessionStartPts. nan until first packet.
    nonisolated(unsafe) private var sessionStartPts: Double = .nan

    nonisolated(unsafe) private var newestSourcePts: Double = .nan
    /// Where a live session's picture starts once the source's connect burst has landed; read and
    /// advanced by the live feeder under `liveEdgeLock`, reset with the session.
    nonisolated(unsafe) private var liveJoinPolicy = SoftwareLiveJoinPolicy()

    /// AE#813: the unit a live source delivers in, read on demand because a live ingest learns it
    /// as segments arrive. Set by the engine before `load()`; nil for a continuous source.
    nonisolated(unsafe) var liveDeliveryUnit: (@Sendable () -> Double?)?
    /// A live ingest that ended its stream at a changed fMP4 init section (`HLSLiveIngestReader`)
    /// says so here. The source did not end, so the session does not either: it asks the host to
    /// retune through `onLiveSourceSeam` instead of finishing. Set by the engine before `load()`.
    nonisolated(unsafe) var liveSourceEndedAtSeam: (@Sendable () -> Bool)?
    /// Called on the main actor in place of the end of media when `liveSourceEndedAtSeam` is true.
    var onLiveSourceSeam: (() -> Void)?
    nonisolated let liveReplayContext = LiveReplayContext()
    /// What the read loops have seen of the source's audio streams. Stays empty when `followsAbsentAudio` is off.
    nonisolated let liveAudioPresence = LiveAudioPresence()
    /// Off for a source that announces its discontinuities (HLS ingest), whose ads end by themselves. Set by the engine
    /// before `load()`.
    nonisolated(unsafe) var followsAbsentAudio = true
    /// Another audio stream than the played one belongs where the playhead is. Asked again until it plays. Set by the
    /// engine before `load()`.
    var onLiveAudioAnswer: ((LiveAudioPresence.Answer) -> Void)?

    /// The read loops keep an audio stream the source added after the open from its first packet on, so
    /// a pick can switch to it in place like to one that was there from the start.
    private func handleLateLiveAudioStream(_ stream: Int32, timeBaseSeconds: Double) {
        guard isLive, !stopRequested, liveAudioSelection != nil else { return }
        liveAlternateAudioStreams[stream] = timeBaseSeconds
    }

    /// The source's audio tracks as the demuxer lists them now, with the ones added since the open.
    var liveAudioTrackInfos: [TrackInfo] { demuxer?.audioTrackInfos() ?? [] }

    private(set) var liveAudioCheckTask: Task<Void, Never>?
    /// Where the playhead was at the checks of the last second.
    private var liveAudioPositions: [Double] = []

    /// Compares what plays with what belongs at the playhead from the first clock step of the source on. A move that
    /// was refused or failed is asked for again, and a seek needs no handling of its own.
    func startLiveAudioCheck() {
        guard liveAudioCheckTask == nil, !stopRequested else { return }
        // `self` stays weak while it waits: the session may be closed meanwhile.
        liveAudioCheckTask = Task { @MainActor [weak self] in
            while !Task.isCancelled, self?.checkLiveAudio() == true {
                do { try await Task.sleep(nanoseconds: 200_000_000) } catch { return }
            }
        }
    }

    /// False when the session has ended.
    @discardableResult
    func checkLiveAudio() -> Bool {
        guard !stopRequested, failure == nil else { return false }
        guard let chosen = liveReplayContext.chosenAudioStream else { return true }
        let position = currentTime
        liveAudioPositions.append(position)
        if liveAudioPositions.count > 6 { liveAudioPositions.removeFirst() }
        var lead = 0.0
        if dvrRing != nil {
            // A viewer's pause is not a clock that waits for sound.
            let stands = isPlaying && liveAudioPositions.count == 6 && abs(position - liveAudioPositions[0]) < 0.5
            lead = stands ? LiveAudioPresence.standingClockSeconds : LiveAudioPresence.ringLeadSeconds
        }
        let answer = liveAudioPresence.answer(chosen: chosen, at: position, lead: lead) { seconds in
            liveSessionSeconds(forSource: seconds) ?? seconds
        }
        switch answer {
        case .unknown:
            break
        case .chosen:
            if audioStreamIndex != chosen { onLiveAudioAnswer?(answer) }
        case .standIn(let streams, _):
            if audioStreamIndex == chosen || !streams.contains(audioStreamIndex) { onLiveAudioAnswer?(answer) }
        }
        return true
    }
    /// `LoadOptions.liveEdgeCushionSeconds`. Set by the engine before `load()`.
    nonisolated(unsafe) var liveEdgeCushionSeconds: Double?
    /// The origin this live session's rhythm is remembered under (`LiveSourceCadenceMemory`), nil when
    /// it is not an HTTP(S) URL. Set by the engine before `load()`.
    nonisolated(unsafe) var liveCadenceOrigin: String?
    /// Off only in tests whose fixture goes quiet on purpose: no burst join, no deep cushion-only ring,
    /// and no measuring, so a slow test run cannot deepen the ring or the holdback under them.
    nonisolated(unsafe) var handlesBursts = true
    nonisolated(unsafe) private var liveCadenceVerdictAtLoad: LiveSourceCadenceMemory.Verdict?
    nonisolated(unsafe) private var recordedContinuous = false
    /// Whether the live source says its connect burst has landed (`LiveIngestSourceInfo.joinIsSpent`).
    /// Set by the engine before `load()`; nil for a source that cannot tell.
    nonisolated(unsafe) var liveJoinBurstLanded: (@Sendable () -> Bool)?
    /// `LoadOptions.liveStartAudioLeadSeconds`. Set by the engine before `load()`.
    nonisolated(unsafe) var liveStartAudioLeadSeconds: Double?

    /// AE#813: how far behind the newest media this live session holds. A source with no unit of its
    /// own (raw MPEG-TS) takes the one its arrivals show (`LiveBurstCadenceMeter`).
    nonisolated var liveHoldback: SoftwareLiveHoldback {
        SoftwareLiveHoldback(deliveryUnitSeconds: liveDeliveryUnit?() ?? observedBurstUnitSeconds,
                             edgeCushionSeconds: liveEdgeCushionSeconds)
    }

    /// The ring reader's arrivals, reset with the session. Its own lock: `liveHoldback` is read under
    /// `liveEdgeLock`.
    nonisolated(unsafe) private var burstCadence = LiveBurstCadenceMeter()
    private let burstCadenceLock = NSLock()

    nonisolated var observedBurstUnitSeconds: Double? {
        burstCadenceLock.withLock { burstCadence.deliveryUnitSeconds }
    }

    /// A packet the ring reader stored. Once a gap closes that raises the unit, a ring that only holds
    /// the cushion grows to what the new holdback keeps behind the newest media.
    nonisolated private func noteRingArrival(pts: Double) {
        // An HLS ingest knows its unit from its segments; its arrivals say nothing about raw TS there.
        guard handlesBursts, liveDeliveryUnit == nil else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let (gap, before, after, provenContinuous) = burstCadenceLock.withLock {
            () -> (Double?, Double?, Double?, Bool) in
            let before = burstCadence.deliveryUnitSeconds
            let gap = burstCadence.observe(pts: pts, at: now)
            var proven = false
            if !recordedContinuous, !burstCadence.hasMeasuredGap,
               burstCadence.steadySeconds(at: now) >= LiveBurstCadenceMeter.continuousProofSeconds {
                // Steady long enough to be continuous; a unit taken on trust is dropped.
                recordedContinuous = true
                burstCadence.assume(unitSeconds: nil)
                proven = true
            }
            return (gap, before, burstCadence.deliveryUnitSeconds, proven)
        }
        let repeated = burstCadenceLock.withLock { burstCadence.hasRepeatedGap }
        if provenContinuous {
            LiveSourceCadenceMemory.shared.learn(.continuous, for: liveCadenceOrigin)
            if before != nil {
                EngineLog.emit("[SWHost] live source delivered \(Int(LiveBurstCadenceMeter.continuousProofSeconds))s "
                               + "without a gap: continuous after all, the assumed burst unit is dropped",
                               category: .swPlayback)
            }
        }
        if gap != nil, repeated, let measured = after {
            LiveSourceCadenceMemory.shared.learn(.bursts(measured), for: liveCadenceOrigin)
        }
        guard let gap, let after, after != before else { return }
        let holdback = liveHoldback
        var ringNote = ""
        if dvrRingHoldsCushionOnly, let ring = dvrRing, let cushion = LiveEdgePolicy.edgeCushion(liveEdgeCushionSeconds) {
            let window = holdback.cushionRingWindowSeconds(cushion: cushion)
            ring.deepen(toWindowSeconds: window)
            ringNote = ", cushion ring \(String(format: "%.1f", window))s"
        }
        EngineLog.emit(
            "[SWHost] live source delivers in bursts: \(String(format: "%.1f", gap))s without new media, "
            + "unit \(String(format: "%.1f", after))s, join lead \(String(format: "%.1f", holdback.joinLeadSeconds))s, "
            + "rebuffer resumes at \(String(format: "%.1f", holdback.resumeCushionSeconds ?? 0))s ahead\(ringNote)",
            category: .swPlayback)
    }

    nonisolated private func noteRingReaderHeld() {
        burstCadenceLock.withLock { burstCadence.interrupt() }
    }

    /// Guards `sessionStartPts` / `newestSourcePts` against the demux
    /// thread writing while the main-actor time tick reads them.
    private let liveEdgeLock = NSLock()

    /// #303: seconds of decoded video queued ahead of the clock, nil before the first frame. This is
    /// the cushion an IO hiccup eats into, and the reason a blocked read reaches the picture here
    /// while the native path swallows the same event. Distinct from `bufferedSessionTime`, which is
    /// the DEMUXED frontier and is only fed on live sessions.
    var displayCushionSeconds: Double? {
        SoftwareBufferFrontier.cushionSeconds(newestEnqueuedPts: renderer.newestEnqueuedPtsSeconds,
                                              sourceClock: sourceClockSeconds)
    }

    /// #311: the timebase the master clock runs on, or nil before the session owns one. This is the
    /// `AVSampleBufferRenderSynchronizer`'s timebase, and it is created unconditionally, including for
    /// a source with no audio track, so on this path it exists for the whole session rather than only
    /// when something is playing.
    ///
    /// It reads the SOURCE axis, the same axis as `SoftwareVideoFrameTime.presentation` and as the
    /// subtitle cues, so an overlay paced against it needs no conversion.
    var presentationTimebase: CMTimebase? {
        audioOutput?.sourceTimebase
    }

    /// #311: forwarded to the renderer, which is where a frame is actually handed over. Set through
    /// the host rather than on the renderer directly so the engine has one place to re-arm it across
    /// a `load()`, the same shape the native path uses for its own observer.
    func setVideoFrameTimeObserver(_ observer: SoftwareVideoFrameTimeObserver?) {
        renderer.setFrameEnqueuedObserver(observer)
    }

    /// AE#1383: frames for the video tap, taken where they are handed to the display queue.
    func setVideoFrameTap(_ tap: VideoFrameTapWorker?) {
        renderer.setVideoFrameTap(tap)
        tap?.setSoftwareClock { [weak renderer] in renderer?.runningClockSeconds }
    }

    /// #303: the renderer's own view of what reached the display. Async because the AVFoundation
    /// accessor is; the memprobe already runs in an async context, so it is read there rather than
    /// cached, and the line never carries a stale snapshot.
    func loadRenderMetrics() async -> SampleBufferRenderer.RenderMetrics? {
        await renderer.loadRenderMetrics()
    }

    /// SW path's buffered frontier (AetherEngine#54): newest demuxed source PTS in session time. Published as clock.bufferedPosition.
    nonisolated var bufferedSessionTime: Double {
        liveEdgeLock.lock()
        defer { liveEdgeLock.unlock() }
        guard sessionStartPts.isFinite, newestSourcePts.isFinite else { return 0 }
        return max(0, newestSourcePts - sessionStartPts)
    }

    // MARK: - Live reader/feeder split (DVR sessions)
    //
    // DVR live sessions: reader (demuxQueue) fills ring regardless of play/pause; feeder (feedQueue) decodes from ring cursor with renderer back-pressure.
    // Pause = timeshift (reader keeps filling); DVR rewind = cursor move. Replaces synchronous whole-tail replay (multi-second UI freeze, queue overflow).
    // Live-only (no ring): combined loop; pause parks the loop.

    /// Background queue for the live feeder loop.
    private let feedQueue = DispatchQueue(label: "engine.sw.feed", qos: .userInitiated)

    /// Guards `_feedCursor` / `_sourceEnded`.
    private let feedLock = NSLock()
    nonisolated(unsafe) private var _feedCursor: Int = 0
    nonisolated(unsafe) private var _sourceEnded = false
    nonisolated(unsafe) private var _dvrRecoveryTicket: UUID?
    nonisolated(unsafe) private var _liveJoinCompleted = false

    /// Audio look-ahead pump cursor (#107 audio chopping): the feeder advances it ahead of
    /// `_feedCursor`, seek paths reset it alongside `setFeedCursor`.
    private let audioLookahead = AudioLookaheadState()

    nonisolated private func readFeedCursor() -> Int {
        feedLock.lock(); defer { feedLock.unlock() }
        return _feedCursor
    }

    /// Compare-and-advance: only advance when the cursor is still at
    /// `old`, so a concurrent DVR seek (which repositions the cursor)
    /// is never overwritten by the feeder's post-decode increment.
    nonisolated private func advanceFeedCursor(from old: Int) {
        feedLock.lock()
        if _feedCursor == old { _feedCursor = old + 1 }
        feedLock.unlock()
    }

    nonisolated private func setFeedCursor(_ value: Int) {
        feedLock.lock()
        _feedCursor = value
        _liveJoinCompleted = true
        feedLock.unlock()
        audioLookahead.reset(to: value)
        transport.broadcast()
    }

    /// The live join's placement (#797), compare-and-set on the seek generation: a seek that landed
    /// between the feeder's decision and this write already moved the cursor where the viewer asked.
    nonisolated private func placeFeedCursor(_ value: Int, ifGeneration generation: UInt64) -> Bool {
        feedLock.lock()
        guard _seekGeneration == generation else {
            feedLock.unlock()
            return false
        }
        _feedCursor = value
        _liveJoinCompleted = true
        feedLock.unlock()
        audioLookahead.reset(to: value)
        transport.broadcast()
        return true
    }

    nonisolated private func markLiveJoinCompleted() {
        feedLock.lock()
        _liveJoinCompleted = true
        feedLock.unlock()
    }

    /// Shared ring-headroom hold predicate consulted by both the live ring reader
    /// (`shouldHoldForBuffer`) and the feeder's audio look-ahead underrun handler (`ringAtHeadroom`)
    /// so they cannot disagree. Off before live join finishes (connect bursts drain freely), while
    /// paused (timeshift keeps advancing the live edge), and while `backgroundAudioOnly` is active
    /// (the display layer stops draining in the background, so the ring feeder parks at the video
    /// gate and holding the reader would starve background audio into silence).
    ///
    /// Off until the clock runs: a declared audio track that starts late has to be read before anything
    /// can start, and a held reader would never get to it. Off while a recording runs, which takes its packets
    /// from this reader: a source that drops off during a hold would leave a hole in the file.
    nonisolated func isRingAtBufferHeadroom(_ ring: PacketRingBuffer) -> Bool {
        guard isPlaying, !backgroundAudioOnly else { return false }
        feedLock.lock()
        let joined = _liveJoinCompleted
        let cursor = _feedCursor
        let armed = _clockArmed
        feedLock.unlock()
        guard joined, armed, !recordingTap.isRecording else { return false }
        return ring.isNearEviction(cursorSeq: cursor)
    }

    nonisolated private var dvrRecoveryPending: Bool {
        feedLock.lock(); defer { feedLock.unlock() }
        return _dvrRecoveryTicket != nil
    }

    /// Park the feeder before scheduling a timeline transition. A cursor-only clamp leaves
    /// future samples queued against the old clock, freezing the last frame until it catches up.
    nonisolated private func recoverEvictedFeedCursor(from old: Int, ring: PacketRingBuffer) {
        let ticket = UUID()
        feedLock.lock()
        guard _feedCursor == old, _dvrRecoveryTicket == nil,
              _seekGeneration == _settledSeekGeneration else {
            feedLock.unlock()
            return
        }
        let generation = _seekGeneration
        _dvrRecoveryTicket = ticket
        feedLock.unlock()
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.finishDVREvictionRecovery(ticket: ticket) }
            // A user seek, pause, stop or replacement wins over the queued recovery.
            guard !self.stopRequested, self.dvrRing === ring,
                  self.seekGeneration == generation, self.readFeedCursor() == old,
                  old < ring.seqBounds.first,
                  PausedFirstFrame.loopsMayRun(isPlaying: self.isPlaying,
                      pausedBeforeFirstFrame: self.pausedBeforeFirstFrame),
                  let target = self.evictionRecoveryTarget(ring: ring) else { return }
            EngineLog.emit("[SWHost] DVR eviction recovery: cursor=\(old) targetSession=\(target)",
                           category: .swPlayback)
            // Reuse the live seek's decoder/renderer/audio flush, look-ahead reset and
            // clock anchor; source reader and finite retention caps remain in place.
            await self.seek(to: target)
        }
    }

    nonisolated private func finishDVREvictionRecovery(ticket: UUID) {
        feedLock.lock()
        if _dvrRecoveryTicket == ticket { _dvrRecoveryTicket = nil }
        feedLock.unlock()
        transport.broadcast()
    }

    nonisolated private var sourceEnded: Bool {
        get { feedLock.lock(); defer { feedLock.unlock() }; return _sourceEnded }
        set { feedLock.lock(); _sourceEnded = newValue; feedLock.unlock() }
    }

    nonisolated private func resetFeederState() {
        feedLock.lock()
        _feedCursor = 0
        _sourceEnded = false
        _dvrRecoveryTicket = nil
        _liveJoinCompleted = false
        _clockArmed = false
        _clockSessionZero = 0
        feedLock.unlock()
        audioLookahead.reset(to: 0)
    }

    /// Whether the synchronizer clock has been anchored this session. Shared with seek paths so a DVR seek before feeder arming is not overwritten by a late re-arm.
    nonisolated(unsafe) private var _clockArmed = false
    nonisolated private var clockArmed: Bool {
        get { feedLock.lock(); defer { feedLock.unlock() }; return _clockArmed }
        set { feedLock.lock(); _clockArmed = newValue; feedLock.unlock() }
    }

    /// Session-zero offset for non-live sources whose first decoded sample deviated from
    /// the load anchor (mid-stream-joined TS, #107): raw clock minus this is the published
    /// position. 0 for zero-based sources and aligned resumes. Written once by the demux
    /// thread at clock arming, read by the main-actor time tick.
    nonisolated(unsafe) private var _clockSessionZero: Double = 0
    nonisolated private var clockSessionZero: Double {
        get { feedLock.lock(); defer { feedLock.unlock() }; return _clockSessionZero }
        set { feedLock.lock(); _clockSessionZero = newValue; feedLock.unlock() }
    }

    /// Bumped at every seek; demux loop re-checks around blocking readPacket to discard stale pre-seek packets that would clear the skip threshold (visible fast-forward burst).
    nonisolated(unsafe) private var _seekGeneration: UInt64 = 0
    nonisolated private var seekGeneration: UInt64 {
        feedLock.lock(); defer { feedLock.unlock() }; return _seekGeneration
    }
    nonisolated private func bumpSeekGeneration() {
        feedLock.lock(); _seekGeneration &+= 1; feedLock.unlock()
    }

    /// AE#491 round 2: the generation whose seek is FINISHED, meaning the source stands at that
    /// target and the clock has been re-anchored there. The gap to `_seekGeneration` is the seek
    /// window; see `SeekWindow` for what a packet read inside it does to the frontier and to the
    /// audio lead.
    nonisolated(unsafe) private var _settledSeekGeneration: UInt64 = 0

    nonisolated var seekWindowOpen: Bool {
        feedLock.lock(); defer { feedLock.unlock() }
        return SeekWindow.isOpen(requested: _seekGeneration, settled: _settledSeekGeneration)
    }

    /// A single seek-state snapshot is needed for packet, EOF and error admission. Reading the
    /// generation and window separately can straddle a seek that opens and settles between them.
    nonisolated private func admitsRead(generation: UInt64) -> Bool {
        feedLock.lock()
        let requested = _seekGeneration
        let settled = _settledSeekGeneration
        feedLock.unlock()
        return SoftwareReadAdmission.admits(readGeneration: generation,
            requestedGeneration: requested, settledGeneration: settled, stopRequested: stopRequested)
    }

    nonisolated private func noteSeekSettled(_ generation: UInt64) {
        feedLock.lock()
        if SeekWindow.closes(settling: generation, live: _seekGeneration) {
            _settledSeekGeneration = generation
        }
        feedLock.unlock()
        transport.broadcast()
    }

    /// AE#491: the generation the packet now in the decoder was read under. The decoder callback
    /// compares it against the live one, because a flush cannot reach a frame that is already
    /// inside the decoder: `videoDecoder.flush()` runs on `flushQueue` while the demux thread sits in
    /// `decode(packet:)`, and the hardware decoder answers on its own thread later still. A frame
    /// that comes out under a newer generation belongs to the position the seek left behind, and
    /// handing it over makes it the renderer's newest timestamp - the frame after it then reports
    /// the whole seek distance as one inter-frame interval.
    nonisolated(unsafe) private var _decodeGeneration: UInt64 = 0
    nonisolated private var decodeGeneration: UInt64 {
        get { feedLock.lock(); defer { feedLock.unlock() }; return _decodeGeneration }
        set { feedLock.lock(); _decodeGeneration = newValue; feedLock.unlock() }
    }

    /// The lowest timestamp among the video packets handed to the decoder since the last seek, or since
    /// the load. A frame that lies far ahead of a paused landing is the film's first picture only when
    /// nothing in front of the landing went to the decoder either (`PausedFirstFrame.presentationAnchor`).
    /// A packet without a timestamp counts as one in front.
    nonisolated(unsafe) private var _earliestVideoFed: (generation: UInt64, pts: Double)?

    nonisolated private func noteVideoFed(generation: UInt64, pts: Double?) {
        let pts = pts ?? -.infinity
        feedLock.lock(); defer { feedLock.unlock() }
        _decodeGeneration = generation
        if let fed = _earliestVideoFed, fed.generation == generation, fed.pts <= pts { return }
        _earliestVideoFed = (generation, pts)
    }

    nonisolated private func earliestVideoFed(generation: UInt64) -> Double? {
        feedLock.lock(); defer { feedLock.unlock() }
        guard let fed = _earliestVideoFed, fed.generation == generation else { return nil }
        return fed.pts
    }

    /// Set when pause() stopped the synchronizer; play() restores the rate (previously play() only flipped isPlaying, leaving the clock frozen).
    private var pausedByHost = false

    /// AE#374: end of media parks the clock exactly once. Both demux loops can reach `onEnd`, and the
    /// park is deferred by the queued audio tail, so the guard covers a second arrival mid-defer.
    private var didParkClockAtEnd = false

    /// AE#1024: the seek generation whose end of file arrived under a host pause, or nil. `play()` finishes
    /// it; a seek drops it, and the generation check keeps a queued end from landing on a later position.
    private var endOfMediaOwedOnPlay: UInt64?

    /// Invoked on the main-actor time-update cadence with the current
    /// session-relative live edge (seconds since first frame) while live.
    /// Wired by the engine to `publishLiveWindow(edgeSessionTime:)`.
    var onLiveEdge: (@MainActor (Double) -> Void)?

    /// Session-relative live edge in seconds, or nil before the first
    /// packet. Read on the main actor by the time tick.
    private var liveEdgeSessionTime: Double? {
        liveEdgeLock.lock()
        defer { liveEdgeLock.unlock() }
        guard sessionStartPts.isFinite, newestSourcePts.isFinite else { return nil }
        return max(0, newestSourcePts - sessionStartPts)
    }

    private var timeTimer: AnyCancellable?

    // MARK: - Surface visibility (#298)

    /// Where a software session's frames end up on screen, or why they cannot.
    enum SurfaceVisibility: Equatable {
        case onScreen
        /// The display layer is in no view hierarchy: the host never bound a render surface.
        case notInViewHierarchy
        /// Attached, but the bound view never got a layout, so nothing can be visible.
        case zeroSized(width: Int, height: Int)
    }

    /// #298: a software session renders into `renderer.displayLayer`, which only reaches the screen
    /// once the host binds a surface (`AetherEngine.bind(view:)` / `AetherPlayerSurface`). A host that
    /// presents an AVPlayerViewController instead gets audio, a completely healthy engine log, and no
    /// picture, because this path has no AVPlayerItem for AVKit to show (its own spinner then sits
    /// there forever). Neither condition left a trace before, so the report reads as a renderer stall.
    /// "Never bound" wins over the size: an unbound layer is usually zero-sized as well, and the bind
    /// is the actionable half.
    nonisolated static func assessSurface(hasSuperlayer: Bool, size: CGSize) -> SurfaceVisibility {
        guard hasSuperlayer else { return .notInViewHierarchy }
        guard size.width > 0, size.height > 0 else {
            return .zeroSized(width: Int(size.width), height: Int(size.height))
        }
        return .onScreen
    }

    /// Ticks (0.25 s each) the surface check waits after the first enqueued frame. A host binding its
    /// view during load, and the first layout pass after that, both land well inside this.
    private static let surfaceCheckTicks = 8

    private var surfaceCheckTicksSeen = 0
    private var surfaceChecked = false

    /// Runs once per session, ~2 s after frames start flowing. Reads CALayer state, so main actor only.
    private func checkSurfaceVisibilityIfDue() {
        guard !surfaceChecked, !backgroundAudioOnly, framesEnqueued > 0 else { return }
        surfaceCheckTicksSeen += 1
        guard surfaceCheckTicksSeen >= Self.surfaceCheckTicks else { return }
        surfaceChecked = true

        let layer = renderer.displayLayer
        switch Self.assessSurface(hasSuperlayer: layer.superlayer != nil, size: layer.bounds.size) {
        case .onScreen:
            return
        case .notInViewHierarchy:
            EngineLog.emit(
                "[SWHost] \(framesEnqueued) frames decoded into a display layer that is in no view "
                + "hierarchy: the host never bound a render surface (AetherEngine.bind(view:) / "
                + "AetherPlayerSurface). The software path renders into that layer, not through "
                + "AVPlayerViewController, so audio plays and no picture can appear",
                category: .swPlayback
            )
        case .zeroSized(let width, let height):
            EngineLog.emit(
                "[SWHost] display layer is bound but sized \(width)x\(height) after "
                + "\(framesEnqueued) frames: the bound view has no layout, so no frame can be visible",
                category: .swPlayback
            )
        }
    }

    /// #315: publish the renderer layer's own `readyForDisplay` as `isVideoReadyForDisplay`.
    /// AVFoundation posts a notification for it rather than supporting KVO, and it arrived in
    /// tvOS/iOS 17.4, macOS 14.4 and visionOS 1.1. Only visionOS still has a floor below that (1.0).
    /// Where it is missing the fallback is the first frame handed to the renderer
    /// (`disarmedFallbackFirstFrame`), which is one hop earlier than presentation and is documented as
    /// such on the public property.
    ///
    /// #344: visionOS has to be named. Falling through to `*` resolves it to the package's declared
    /// visionOS floor, which is 1.0, and that is a compile error rather than a runtime fallback.
    private func armReadyForDisplayObserver() {
        disarmReadyForDisplayObserver()
        guard #available(visionOS 1.1, *) else { return }
        let layer = renderer.displayLayer
        readyForDisplayObserver = NotificationCenter.default.addObserver(
            forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
            object: layer,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let ready = self.renderer.displayLayer.isReadyForDisplay
                guard ready != self.isVideoReadyForDisplay else { return }
                EngineLog.emit(
                    "[SWHost] layer.isReadyForDisplay=\(ready) after \(self.framesEnqueued) frames",
                    category: .swPlayback
                )
                self.isVideoReadyForDisplay = ready
            }
        }
    }

    private func disarmReadyForDisplayObserver() {
        if let readyForDisplayObserver {
            NotificationCenter.default.removeObserver(readyForDisplayObserver)
            self.readyForDisplayObserver = nil
        }
    }

    /// #315 fallback below visionOS 1.1, the one floor that predates `readyForDisplay` on the layer,
    /// so the first frame the decoder hands the renderer is the closest observable. Called off-main.
    /// Mirrors the observer's list exactly: a platform named there and not here would get neither the
    /// notification nor the fallback, so it would never publish readiness at all.
    nonisolated private func noteFirstFrameEnqueuedForDisplayFallback() {
        guard #unavailable(visionOS 1.1) else { return }
        Task { @MainActor [weak self] in self?.isVideoReadyForDisplay = true }
    }

    /// Caching the chosen rate so resume() restores the right speed after a pause without the
    /// host needing to know its history. Lock-guarded: the demux/feeder threads read it at clock
    /// arming so a host rate change between load and arm is not lost (#107).
    nonisolated private var lastRate: Float {
        get { transport.lastRate }
        set { transport.lastRate = newValue }
    }

    /// Start position captured so the demux loop aligns the synchronizer clock to the first sample's PTS; non-zero resume without this would cause "frozen frame, no audio".
    private var initialClockTime: CMTime = .zero

    nonisolated var isPlaying: Bool {
        get { transport.isPlaying }
        set { transport.isPlaying = newValue }
    }

    nonisolated var stopRequested: Bool {
        get { transport.stopRequested }
        set { transport.stopRequested = newValue }
    }

    /// Set by the engine on background-enter (iOS keepalive) and cleared on foreground. While true the
    /// combined demux loop drops video packets and paces on the audio renderer, so audio keeps playing in
    /// the background, and the live ring reader hold is disabled so the video gate does not stall audio.
    /// The setter broadcasts the demux condition so a parked loop or held ring reader re-evaluates immediately.
    /// AE#739: the hardware decoder lost its session while nothing could act on it, or VT refused the
    /// rebuild. Paid by `exitBackgroundAudioOnly()`. Main actor only.
    private var videoSessionRecoveryOwed = false
    /// How many keyframes have retried a refused rebuild in the foreground. Main actor only.
    private var videoSessionRetry = VideoSessionRetryPolicy()
    /// Nothing shows the picture: the app is in the background with no picture-in-picture window. That covers
    /// audio-only mode and a retained paused session, where VideoToolbox refuses a rebuild by design. The engine
    /// reports it through `noteAppInBackground(_:)`. Main actor only.
    private var appInBackground = false
    nonisolated(unsafe) private var _backgroundAudioOnly = false
    nonisolated var backgroundAudioOnly: Bool {
        get { transport.lock.lock(); defer { transport.lock.unlock() }; return _backgroundAudioOnly }
        set {
            transport.lock.lock(); _backgroundAudioOnly = newValue; transport.lock.unlock()
            transport.broadcast()
        }
    }

    // MARK: - Init

    typealias Reposition = @Sendable (Demuxer, Double, TimeInterval, DispatchQueue,
                                      @escaping @Sendable () -> Bool) async -> Demuxer.RepositionOutcome
    private let reposition: Reposition

    init(videoGravity: AVLayerVideoGravity = .resizeAspect,
         renderer: SampleBufferRenderer? = nil,
         reposition: @escaping Reposition = { dem, target, budget, queue, superseded in
             await dem.seekBounded(to: target, timeout: budget, on: queue,
                                   isSuperseded: superseded)
         }) {
        self.reposition = reposition
        self.renderer = renderer ?? SampleBufferRenderer(videoGravity: videoGravity)
        // Default to the software decoder; load() swaps it for the
        // VT-backed one when the source's video codec is HEVC.
        self.videoDecoder = SoftwareVideoDecoder()
        armDisplaySizeObserver()
        armQueueFlushObserver()
    }

    /// #353: the renderer settles the picture size on the decode thread, where it builds the format
    /// description; publish it on the main actor like every other mirror on this host. Armed in init
    /// rather than at load: the renderer is this host's own and lives exactly as long as it does.
    private func armDisplaySizeObserver() {
        renderer.setDisplaySizeObserver { [weak self] size in
            Task { @MainActor in
                guard let self, self.videoDisplaySize != size else { return }
                self.videoDisplaySize = size
                EngineLog.emit(
                    "[SWHost] picture settles at \(Int(size.width))x\(Int(size.height)) "
                    + "after \(self.framesEnqueued) frames",
                    category: .swPlayback
                )
            }
        }
    }

    // MARK: - Audio stream resolution (#133)

    /// AE#462: how this host's audio ended up, from the two facts that decide it. Silence has two
    /// causes here exactly as it does in the loopback cascade, and only one of them is a reason for
    /// a host to demote to a source that carries the audio differently.
    ///
    /// AE#641: an unresolved index is not a source without audio. On VOD nothing falls back past
    /// `av_find_best_stream`, which passes over an audio stream whose parameters the probe left empty,
    /// so the source's own streams decide which of the two silences this is.
    ///
    /// The route decides the rest, in the loopback route's terms: the PCM decode is `.decoded`, compressed
    /// E-AC-3 JOC reaches the renderer as authored (`.streamCopy`), and TrueHD Atmos / DTS:X rendered into
    /// a bed and re-encoded as APAC is `.bridged`, which is how the loopback route reports the same APAC.
    nonisolated static func audioDelivery(resolvedAudioIndex: Int32, decoderOpened: Bool,
                                          sourceCarriesAudio: Bool,
                                          route: SoftwareAtmosRoute = .pcm) -> AudioDelivery {
        guard resolvedAudioIndex >= 0 else { return sourceCarriesAudio ? .droppedNoPipeline : .noAudioInSource }
        guard decoderOpened else { return .droppedNoPipeline }
        return route.audioDelivery
    }

    /// Whether this session plays audio at all, on whichever route.
    var deliversAudio: Bool {
        audioDelivery == .decoded || audioDelivery == .bridged || audioDelivery == .streamCopy
    }

    /// Resolve the audio stream index for a SW-host session. `av_find_best_stream` (`bestStream`)
    /// returns -1 for a live-MPEG-TS AAC stream whose codecpar the probe left empty
    /// (sample_rate/channels=0 because find_stream_info bailed before decoding a frame). On live
    /// sources fall back to the first audio-type stream (`firstByType`) so the AudioDecoder, which
    /// fills rate/channels from the first decoded frame, is reachable and the session is not silent.
    /// Mirrors HLSVideoEngine's native live-audio fallback; VOD keeps av_find_best_stream semantics.
    nonisolated static func resolveAudioStreamIndex(
        explicit: Int32?, bestStream: Int32, firstByType: Int32, isLive: Bool
    ) -> Int32 {
        if let explicit, explicit >= 0 { return explicit }
        if bestStream >= 0 { return bestStream }
        if isLive, firstByType >= 0 { return firstByType }
        return -1
    }

    /// True when a live-MPEG-TS AAC stream needs codecpar repair before the decoder opens: the probe
    /// left `sample_rate=0`. Mirrors HLSVideoEngine's native repair (fill 48 kHz stereo AAC-LC). VOD
    /// probes the whole file, so its codecpar is trusted and never repaired.
    nonisolated static func shouldRepairLiveAACCodecpar(
        isLive: Bool, codecID: AVCodecID, sampleRate: Int32
    ) -> Bool {
        isLive && codecID == AV_CODEC_ID_AAC && sampleRate == 0
    }

    /// Pure decision: whether the demux loop folds PTS discontinuities into one continuous
    /// timeline. Live always folds (encoder restarts mid-session). A forward-only non-live
    /// source folds too: sequential-origin IPTV timeshift archives are chunked recordings
    /// whose every chunk restarts at PTS ~0, FFmpeg's wrap correction turns that backward
    /// jump into a ~26.5 h forward one, and a non-seekable pb offers no seek-based recovery.
    /// Seekable VOD keeps its trusted container timeline untouched.
    nonisolated static func shouldFoldTimeline(isLive: Bool, sourceSeekable: Bool) -> Bool {
        isLive || !sourceSeekable
    }

    /// Pure decision: whether the combined demux loop stops pulling packets. It stops once
    /// decoded audio holds `AudioLookaheadPolicy.targetLeadSeconds` over the clock, which is
    /// what the parked-video FIFO exists to allow; the packet cap is only a memory backstop,
    /// and letting it do the pacing would make the effective lead a function of frame rate.
    /// Before the clock is armed the lead is meaningless (the clock reads garbage), so only
    /// the backstop applies: the loop has to keep reading to produce the buffers that arm it.
    /// `targetLeadSeconds` and `parkedCap` come from `SoftwareReadGateBudget` (AE#1079).
    ///
    /// AE#1145: `videoLeadSeconds` is how far the last video read lies ahead of the clock. Under
    /// `starvedVideoLeadSeconds` the audio lead does not hold the read, up to
    /// `starvedVideoAudioCeilingSeconds`: a live source back from a stall delivered 10 s of audio
    /// ahead of its video, the gate closed on the audio, and the picture ran 3 s behind the clock
    /// until the audio lead was back at 4 s. nil (or not finite) leaves the audio rule alone.
    ///
    /// AE#1152: `pastCap` is passed by VOD only. With it, the packet cap holds only while audio has its
    /// lead (or the clock is unarmed, for #337's arming exit). Audio short of its lead reads past the
    /// cap, because the next audio packet lies further on in the file: a Matroska file read 501 video
    /// packets between two audio packets, the cap held at 256, and the clock crawled behind rebuffer
    /// pauses for good. The read past the cap stops at `starvedAudioParkedByteCeiling`, once the last
    /// video read lies `starvedAudioVideoLeadCeilingSeconds` ahead of the clock, or once the clock ran
    /// `pastCapDrainStallSeconds` without the decoder taking a parked packet (the renderer is not taking video).
    /// An unknown lead or lag stops it too, so audio that never comes costs a bounded span. nil keeps
    /// the cap absolute, as Live does under its own byte limit.
    nonisolated static func shouldHoldDemuxRead(
        parkedCount: Int,
        parkedCap: Int,
        clockArmed: Bool,
        lastAudioPts: Double,
        clockSeconds: Double,
        targetLeadSeconds: Double = AudioLookaheadPolicy.targetLeadSeconds,
        videoLeadSeconds: Double? = nil,
        pastCap: PastCapRead? = nil
    ) -> Bool {
        func audioHasItsLead() -> Bool {
            AudioLookaheadPolicy.leadReached(
                lastFedAudioPTS: lastAudioPts, clockSeconds: clockSeconds, targetLeadSeconds: targetLeadSeconds)
        }
        if parkedCount >= parkedCap {
            guard let pastCap, clockArmed, clockSeconds.isFinite, pastCapBound(pastCap) == nil else { return true }
            return audioHasItsLead()
        }
        guard clockArmed, clockSeconds.isFinite else { return false }
        let audioHolds = audioHasItsLead()
        guard audioHolds else { return false }
        guard let videoLead = videoLeadSeconds, videoLead.isFinite,
              videoLead < starvedVideoLeadSeconds else { return true }
        return lastAudioPts - clockSeconds >= max(targetLeadSeconds, starvedVideoAudioCeilingSeconds)
    }

    /// AE#1152: what a VOD read past the packet cap is bounded by.
    struct PastCapRead: Equatable, Sendable {
        /// Compressed cost of the parked video, packet headers and side data included.
        var parkedBytes: Int
        /// How far the last video packet read lies ahead of the clock.
        var videoLeadSeconds: Double
        /// Clock seconds since the decoder last took a parked packet. Past `pastCapDrainStallSeconds` the
        /// renderer is what stopped taking video, and reading on would only park more of it. A stopped
        /// clock (a rebuffer pause) does not add to it, and a slow decoder still takes packets.
        var clockSinceDrainSeconds: Double
    }

    /// AE#1152: which bound ends a VOD read past the packet cap, nil while none does. One evaluation for
    /// the gate and its log line. An unreadable value counts as past its bound.
    nonisolated static func pastCapBound(_ read: PastCapRead) -> String? {
        if read.parkedBytes >= starvedAudioParkedByteCeiling { return "bytes" }
        if !(read.videoLeadSeconds < starvedAudioVideoLeadCeilingSeconds) { return "video lead" }
        if !(read.clockSinceDrainSeconds < pastCapDrainStallSeconds) { return "renderer" }
        return nil
    }

    /// AE#1152: how much parked video a VOD read may hold while it looks for audio past the packet cap.
    /// The reporting file needed 35 s of 36 Mbit/s video, about 150 MB.
    nonisolated static let starvedAudioParkedByteCeiling = 192 << 20
    /// AE#1152: how far ahead of the clock that read may go. The reporting file ran its video up to
    /// 34.6 s ahead of its audio; this keeps a low-bitrate file whose audio never comes from parking
    /// minutes of video under the byte ceiling.
    nonisolated static let starvedAudioVideoLeadCeilingSeconds = 60.0
    /// AE#1152: this much clock time without the decoder taking a parked packet means a renderer that does
    /// not take video, not audio further on in the file. A closed renderer with the clock running on audio
    /// parked without end. Measured on the clock rather than on timestamps: a slow decoder, a seek's
    /// preroll from an earlier keyframe and packets without a PTS all lag the clock while still draining.
    nonisolated static let pastCapDrainStallSeconds = 1.0

    /// AE#1145: video read less than this far ahead of the clock keeps the read gate open.
    nonisolated static let starvedVideoLeadSeconds = 1.0
    /// AE#1145: how far audio may run ahead while the gate reads for starved video. It bounds the
    /// decoded PCM the audio renderer holds (12 s of 7.1 Float32 at 48 kHz is about 18 MB).
    nonisolated static let starvedVideoAudioCeilingSeconds = 12.0

    /// AE#1145: whether a parked-video drain stops after one packet. Live hands the decoder one packet
    /// per turn so the loop reads audio in between. A wait reads nothing in between, and there one packet
    /// per 20 ms wait fed bwdif 17 packets a second against 25.
    nonisolated static func parkedDrainYieldsAfterOnePacket(directLive: Bool, readsBetweenPackets: Bool) -> Bool {
        directLive && readsBetweenPackets
    }

    /// Waits for space before parking another packet. An indivisible oversized packet is admitted
    /// alone, then the normal read gate stops further accumulation until it drains.
    nonisolated static func shouldWaitForLivePacketCapacity(
        parkedBytes: Int,
        packetBytes: Int,
        byteLimit: Int
    ) -> Bool {
        if parkedBytes == 0 { return false }
        return packetBytes > byteLimit || parkedBytes > byteLimit - packetBytes
    }

    /// How long the parked demux loop waits before it re-checks the renderer, in seconds. The renderer
    /// drains at frame cadence and the audio lead shrinks with the clock, and nothing signals either,
    /// so this is a timed wait (audit PERF-110: the fixed 5 ms sleep was 200 wakeups a second in every
    /// software VOD session). It is bounded by the time the read gate needs to open (the lead's excess
    /// over its target at the playback rate), never below 5 ms, and never above 20 ms: a renderer queue
    /// of about ten frames cannot drain in that, so the parked video still reaches the decoder in time.
    /// AE#1025: how long a VOD read waits for the source while video is parked. A source slower
    /// than real time keeps the read waiting for whole seconds, and the loop is the only thread that
    /// moves parked video into the renderer, so an unbounded wait let a ten-frame queue run dry and
    /// fed it 7 to 10 frames a second of a 24 fps stream. 20 ms is the parked wait's own ceiling.
    nonisolated static let parkedVideoReadWaitSeconds: TimeInterval = 0.020

    nonisolated static func parkedRendererWaitSeconds(
        clockArmed: Bool, lastAudioPts: Double, clockSeconds: Double, rate: Float,
        targetLeadSeconds: Double = AudioLookaheadPolicy.targetLeadSeconds
    ) -> TimeInterval {
        let floor = 0.005, ceiling = 0.020
        guard clockArmed, lastAudioPts.isFinite, clockSeconds.isFinite, rate > 0 else { return floor }
        let untilGateOpens = (lastAudioPts - clockSeconds - targetLeadSeconds) / Double(rate)
        guard untilGateOpens.isFinite else { return floor }
        return min(max(untilGateOpens, floor), ceiling)
    }

    /// Pure decoder selection predicate for Profile 7 / HEVC streams on the software host.
    /// DualLayerVideoDecoder is selected ONLY when dvProfile == 7 && elType == "FEL" && preferDualLayerDolbyVision
    /// && dolbyVisionHandling == .automatic, in a build with the DualLayerDolbyVision trait.
    /// All other combinations (e.g. MEL, baseLayerOnly, preferDualLayerDolbyVision == false) pick HardwareVideoDecoder.
    nonisolated static func shouldUseDualLayerDecoder(
        dvProfile: Int?,
        elType: String?,
        preferDualLayerDolbyVision: Bool,
        dolbyVisionHandling: DolbyVisionHandling
    ) -> Bool {
        DualLayerRouteDecision.isBuiltIn
            && dvProfile == 7
            && elType == "FEL"
            && preferDualLayerDolbyVision
            && dolbyVisionHandling == .automatic
    }

    /// Set on the decoder before it opens for playback: 10-bit AV1 converts on the GPU with up to two frames
    /// in flight while dav1d decodes the next, instead of the decode thread waiting for each (the decoder's
    /// own flush, drain and close settle them). The probe and the still extractor open theirs without it.
    nonisolated static func prepareForPlayback(_ decoder: any VideoDecodingPipeline) {
        (decoder as? SoftwareVideoDecoder)?.overlapsGPUConversion = true
    }

    /// Whether `decoder` is a `DualLayerVideoDecoder`; always false without the trait.
    nonisolated static func isDualLayer(_ decoder: any VideoDecodingPipeline) -> Bool {
        #if DualLayerDolbyVision
        return decoder is DualLayerVideoDecoder
        #else
        return false
        #endif
    }

    var decodesDualLayer: Bool { Self.isDualLayer(videoDecoder) }

    /// Selects and instantiates the appropriate VideoDecodingPipeline based on stream and host options.
    func selectVideoDecoder(
        codecID: AVCodecID,
        canHardwareDecode: Bool,
        dvProfile: Int?
    ) -> any VideoDecodingPipeline {
        if codecID == AV_CODEC_ID_VP9 && canHardwareDecode {
            return HardwareVideoDecoder()
        }
        if codecID == AV_CODEC_ID_HEVC && canHardwareDecode {
            if Self.shouldUseDualLayerDecoder(
                dvProfile: dvProfile,
                elType: elType,
                preferDualLayerDolbyVision: preferDualLayerDolbyVision,
                dolbyVisionHandling: dolbyVisionHandling
            ) {
                #if DualLayerDolbyVision
                // No Metal device: the composer cannot be built, so decode the base layer alone (the
                // decoder the software host uses for any other Profile 7 stream) instead of opening a
                // decoder whose `open()` can only throw. A shader that fails to compile is caught later,
                // once: every frame then goes out as its base layer.
                if let composer = DoviFelComposer() {
                    return DualLayerVideoDecoder(composer: composer)
                }
                EngineLog.emit("[SWHost] DV P7 dual-layer route: no Metal device for the composer, decoding the base layer alone", category: .swPlayback)
                #endif
                return HardwareVideoDecoder()
            } else {
                return HardwareVideoDecoder()
            }
        } else {
            return SoftwareVideoDecoder()
        }
    }

    /// #846: `handler` wrapped in the upscale stage when a plan is set and a stage builds, else unchanged.
    /// Never for the dual-layer decoder (FEL sources are HDR and refused upstream).
    /// #957: the picture processing stage the same way for its own plan (HDR10 only, so never both).
    /// AE#957: without a plan, `AETHER_HDR10_PROBE` wraps it in the HDR10 pass-through probe instead.
    func upscaledFrameHandler(
        _ handler: @escaping DecodedFrameHandler,
        decoder: any VideoDecodingPipeline,
        frameRate: Double?
    ) -> DecodedFrameHandler {
        frameUpscaler = nil
        frameToneMapper = nil
        (decoder as? SoftwareVideoDecoder)?.handsPoolFramesToStage = false
        (decoder as? SoftwareVideoDecoder)?.poolHandOverLog = SoftwareVideoDecoder.stageHandOverLog
        framePipeline?.settle()
        framePipeline = nil
        asyncPoolCopy = nil
        if let plan = videoProcessingPlan, upscalePlan == nil, !Self.isDualLayer(decoder) {
            #if !targetEnvironment(simulator)
            if #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) {
                let interval = frameRate.flatMap { $0.isFinite && $0 > 0 ? 1 / $0 : nil } ?? 1.0 / 25
                let stage = FrameToneMapper(plan: plan, frameInterval: interval)
                frameToneMapper = stage
                let strips = stripsHDR10Plus
                let pipeline = makeFramePipeline(handler) { buffer, pts, hdr10Plus in
                    stage.begin(buffer, pts: pts, carriesHDR10Plus: hdr10Plus != nil && !strips)
                }
                framePipeline = pipeline
                return pipeline.frameHandler
            }
            #endif
            return handler
        }
        if upscalePlan == nil, !Self.isDualLayer(decoder), let settings = HDR10ProbeSettings.fromEnvironment() {
            let probe = HDR10ProbeStage(settings: settings)
            return UpscalingFrameHandler.wrap(handler) { probe.process($0, pts: $1) }
        }
        guard let plan = upscalePlan, !Self.isDualLayer(decoder) else {
            return asyncCopiedFrameHandler(handler, decoder: decoder)
        }
        #if !targetEnvironment(simulator)
        if #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) {
            let interval = frameRate.flatMap { $0.isFinite && $0 > 0 ? 1 / $0 : nil } ?? 1.0 / 25
            guard let stage = FrameUpscaler(plan: plan, frameInterval: interval, buildQueue: FrameUpscaler.stageBuildQueue,
                                            sizePolicy: upscaleSizePolicy)
            else { return asyncCopiedFrameHandler(handler, decoder: decoder) }
            frameUpscaler = stage
            // The upscaler reads each frame and writes its own pool, so the decoder skips its pool copy;
            // only the frames the stage passes through are copied, on their way to the renderer.
            let copier = PoolFrameCopier()
            (decoder as? SoftwareVideoDecoder)?.handsPoolFramesToStage = true
            let pipeline = makeFramePipeline(handler, passThroughCopy: { copier.copyIfMarked($0) },
                                             takeHold: { PoolFrameCopier.takeHold(for: $0) }) { buffer, pts, _ in
                stage.begin(buffer, pts: pts)
            }
            framePipeline = pipeline
            return pipeline.frameHandler
        }
        #endif
        return asyncCopiedFrameHandler(handler, decoder: decoder)
    }

    /// `handler` behind the asynchronous pool copy, for a session no GPU stage follows. Only
    /// `SoftwareVideoDecoder` hands out FFmpeg's buffers; the other decoders need no copy.
    private func asyncCopiedFrameHandler(
        _ handler: @escaping DecodedFrameHandler, decoder: any VideoDecodingPipeline
    ) -> DecodedFrameHandler {
        guard AsyncPoolCopy.isEnabled, let decoder = decoder as? SoftwareVideoDecoder else { return handler }
        let copier = PoolFrameCopier()
        let stage = AsyncPoolCopy(copy: { copier.copyIfMarked($0) },
                                  giveUp: { [weak decoder] in decoder?.handsPoolFramesToStage = false })
        decoder.handsPoolFramesToStage = true
        decoder.poolHandOverLog = AsyncPoolCopy.handOverLog
        let pipeline = makeFramePipeline(handler, takeHold: { PoolFrameCopier.takeHold(for: $0) }) { buffer, _, _ in
            stage.begin(buffer)
        }
        asyncPoolCopy = stage
        framePipeline = pipeline
        return stage.frameHandler(for: pipeline)
    }

    /// AE#957: a GPU stage's pipeline. Each frame carries the generation its packet was read under, and is
    /// delivered only while that generation is live: the AE#491 check, taken when the frame is decoded,
    /// because at delivery the demux loop may already read packets of the next position.
    private func makeFramePipeline(
        _ handler: @escaping DecodedFrameHandler,
        passThroughCopy: @escaping (CVPixelBuffer) -> CVPixelBuffer? = { $0 },
        takeHold: @escaping (CVPixelBuffer) -> AnyObject? = { _ in nil },
        begin: @escaping (CVPixelBuffer, CMTime, Data?) -> PipelinedFrameStage.Begun
    ) -> PipelinedFrameStage {
        PipelinedFrameStage(stamp: { [weak self] in self?.decodeGeneration ?? 0 },
                            isCurrent: { [weak self] generation in self?.seekGeneration == generation },
                            deliver: handler, passThroughCopy: passThroughCopy, takeHold: takeHold, begin: begin)
    }

    // MARK: - Load

    func load(
        demuxer dem: Demuxer,
        startPosition: Double?,
        audioSourceStreamIndex: Int32?,
        isLive: Bool = false,
        dvrWindowSeconds: Double? = nil,
        dvrRetention: SoftwareDVRRetentionOptions? = nil,
        liveDVRByteBudget: Int? = nil,
        forwardBufferSegments: Int? = nil,
        packetCacheStorage: SoftwarePacketCacheStorage = .automatic,
        sessionCacheByteBudget: Int? = nil
    ) async throws {
        if stopRequested {
            dem.markClosed()
            BlockingWork.detached { dem.close() }
            throw CancellationError()
        }
        self.demuxer = dem
        self.duration = dem.duration
        self.growingReader = dem.timeSeekableReader.flatMap { $0.sourceIsGrowing ? $0 : nil }
        self.isLive = isLive

        guard dem.videoStreamIndex >= 0,
              let vStream = dem.stream(at: dem.videoStreamIndex) else {
            throw HostError.noVideoStream
        }
        self.videoStreamIndex = dem.videoStreamIndex
        let vtb = vStream.pointee.time_base
        self.videoTimeBaseSeconds = vtb.den > 0 ? Double(vtb.num) / Double(vtb.den) : 0
        self.sourceStartSeconds = dem.resolvedSourceStartOrigin
        if let codecpar = vStream.pointee.codecpar {
            videoYieldsStills = FrameDecodeContext.yieldsStill(
                dolbyVisionNoBaseLayer: FrameDecodeContext.isDVNoBaseLayer(codecpar: codecpar))
        }
        // #315: armed once there is a video stream to display. A fresh host means a fresh layer, so
        // there is no carried-in picture to guard against here (the native path's problem).
        armReadyForDisplayObserver()

        dvrRingHoldsCushionOnly = false
        if isLive, let window = dvrWindowSeconds {
            _ = prepareLiveDVR(windowSeconds: window, retention: dvrRetention,
                               requestedBytes: liveDVRByteBudget)
        } else if isLive, let cushion = LiveEdgePolicy.edgeCushion(liveEdgeCushionSeconds) {
            // The plain live feeder plays packets as the demuxer reads them, so there is nothing to
            // play behind. A ring as deep as the loopback's cushion window gives the join one, deep
            // enough from the start for a join that finds the source bursting.
            let window = handlesBursts
                ? SoftwareLiveHoldback.initialCushionRingWindowSeconds(cushion: cushion)
                : cushion + LiveWindowSizing.edgeCushionWindowMarginSeconds
            dvrRingHoldsCushionOnly = prepareLiveDVR(windowSeconds: window, retention: nil) != nil
        }
        if isLive {
            // What this origin showed last time decides the join without waiting to find out.
            let verdict = LiveSourceCadenceMemory.shared.verdict(for: liveCadenceOrigin)
            liveCadenceVerdictAtLoad = verdict
            if case .bursts(let unit)? = verdict {
                burstCadenceLock.withLock { burstCadence.assume(unitSeconds: unit) }
                EngineLog.emit("[SWHost] live origin remembered as bursting every \(String(format: "%.1f", unit))s; "
                               + "the join starts at that holdback", category: .swPlayback)
            }
        }

        // Resolve the audio stream up front so the session-start log and the decoder agree. #133:
        // live-TS AAC whose codecpar the probe left empty makes av_find_best_stream return -1; the
        // by-type fallback (live-only) is what keeps SW-routed live TS from coming up silent.
        let bestAudioIdx = dem.audioStreamIndex
        let resolvedAudioIdx = Self.resolveAudioStreamIndex(
            explicit: audioSourceStreamIndex.flatMap { dem.isSelectableAudioStream($0) ? $0 : nil },
            bestStream: bestAudioIdx,
            firstByType: dem.firstAudioStreamIndexByType,
            isLive: isLive
        )
        if audioSourceStreamIndex == nil, bestAudioIdx < 0, resolvedAudioIdx >= 0 {
            EngineLog.emit(
                "[SWHost] audio: av_find_best_stream found no usable audio "
                + "(live probe left empty codecpar?); falling back to first audio-type stream \(resolvedAudioIdx)",
                category: .swPlayback
            )
        }

        // Release-visible session-start log: SW-path black-screens were indistinguishable from "never dispatched" (DrHurt #4).
        let vCodecID = vStream.pointee.codecpar?.pointee.codec_id.rawValue ?? 0
        let aCodecID: UInt32 = resolvedAudioIdx >= 0
            ? (dem.stream(at: resolvedAudioIdx)?.pointee.codecpar?.pointee.codec_id.rawValue ?? 0)
            : 0
        EngineLog.emit(
            "[SWHost] session start: videoCodecID=\(vCodecID) "
            + "audioCodecID=\(aCodecID == 0 ? "none" : String(aCodecID)) "
            + "duration=\(String(format: "%.1f", dem.duration))s",
            category: .swPlayback
        )

        // A Profile 7 FEL session on a freshly opened demuxer (the load's probe completes its own) still
        // has the empty hvcC of an in-band-parameter-set source: complete it, or the verdict below sends
        // the stream to libavcodec and the enhancement layer is never composed. No-op otherwise.
        if !isLive,
           Self.shouldUseDualLayerDecoder(
               dvProfile: configuredDVProfile ?? AetherEngine.dvProfile(stream: vStream),
               elType: elType,
               preferDualLayerDolbyVision: preferDualLayerDolbyVision,
               dolbyVisionHandling: dolbyVisionHandling) {
            // A split source's enhancement layer joins the video packets (a no-op once the load joined it).
            dem.enableDolbyVisionEnhancementLayerJoin()
            let vIdx = dem.videoStreamIndex
            await BlockingWork.detached(priority: .userInitiated) {
                _ = VideoConfigRecord.completeHEVCRecordFromInBandParameterSets(demuxer: dem, streamIndex: vIdx)
            }.value
            // A stop() can land on this suspension as on the start-position seek below.
            guard !stopRequested else { return }
        }

        // VP9 tries a hardware session with a software fallback at open. HEVC uses VideoToolbox
        // only when the probe proves that this exact format opens a hardware session;
        // everything else -> libavcodec. Replace wholesale to prevent state bleed. #2: HardwareVideoDecoder
        // requires a HW decoder and has no software fallback, so an HEVC Rext stream on hardware without a
        // HW decoder must go to libavcodec. AE#461: so must every format the probe cannot classify (in-band
        // parameter sets, Annex-B extradata), which the routing gate reads as "keep native" but which
        // HardwareVideoDecoder, building from the hvcC alone, can never open.
        if let codecpar = vStream.pointee.codecpar,
           codecpar.pointee.codec_id == AV_CODEC_ID_VP9
            || (codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
                && VTCapabilityProbe.hardwareDecodeVerdict(codecpar: codecpar).opensHardwareDecoder) {
            videoDecoder.close()
            let dvProfile = configuredDVProfile ?? AetherEngine.dvProfile(stream: vStream)
            let chosen = selectVideoDecoder(
                codecID: codecpar.pointee.codec_id,
                canHardwareDecode: true,
                dvProfile: dvProfile
            )
            videoDecoder = chosen
            // On every display. A television without Dolby Vision needs it as well: on an Apple TV into an HDR10
            // set the frames with the RPU matched AVPlayer's picture, and the bare base layer came out brighter.
            // Profile 5 has no base layer, so the option cannot take it away there.
            (chosen as? HardwareVideoDecoder)?.wantsHEVCDolbyVision = HEVCDolbyVision(stream: vStream)?.kind == .ipt
                || dolbyVisionHandling.resolved(forDolbyVisionProfile: dvProfile) == .automatic
            #if DualLayerDolbyVision
            if let dual = chosen as? DualLayerVideoDecoder {
                // An in-band primary open failure (no hvcC to open from) leaves nothing to show. Surface it
                // through the same `failure` the read loops use for a decode error. It belongs to the
                // decoder session, not to a seek: the decoder reports it once and a seek does not reopen the
                // primary decoder, so gating it by seek generation would lose it for good when a seek lands
                // between the report and the main-actor hop (black video, no error). Only a stopped host
                // drops it.
                dual.onFatalDecodeError = { [weak self] error in
                    Task { @MainActor [weak self] in
                        guard let self, SoftwareReadAdmission.admitsSessionFailure(stopRequested: self.stopRequested) else { return }
                        self.failure = PlaybackErrorInfo(
                            kind: .softwarePipelineFailed,
                            message: "Playback error: \(error.localizedDescription)")
                    }
                }
            }
            #endif
            if decodesDualLayer {
                EngineLog.emit(
                    "[SWHost] selected DualLayerVideoDecoder (Metal P7 FEL) for codec_id=\(codecpar.pointee.codec_id.rawValue)",
                    category: .swPlayback
                )
            } else {
                EngineLog.emit(
                    "[SWHost] selected HardwareVideoDecoder (VT) for codec_id=\(codecpar.pointee.codec_id.rawValue)",
                    category: .swPlayback
                )
            }
        } else if HardwareVideoDecoder.decodesAV1DolbyVision(stream: vStream) {
            // AV1 Dolby Vision 10.1 and 10.4: AVFoundation drops the RPU, so the Dolby Vision is only reachable
            // from a host that decodes the frame and attaches it (AV1DolbyVisionRPU).
            videoDecoder.close()
            videoDecoder = HardwareVideoDecoder()
            EngineLog.emit(
                "[SWHost] selected HardwareVideoDecoder (VT AV1 Dolby Vision) for codec_id="
                + "\(vStream.pointee.codecpar?.pointee.codec_id.rawValue ?? 0)",
                category: .swPlayback
            )
        } else if HEVCDolbyVision(stream: vStream)?.kind == .ipt {
            // libavcodec would drop the RPU and show the IPT as YCbCr. The routing keeps such a stream away
            // (`softwarePathCannotRepresent`); this is for one whose session VideoToolbox refused since.
            throw AetherEngineError.dolbyVisionUnplayableOnSoftwarePath(profile: "5")
        } else if !(videoDecoder is SoftwareVideoDecoder) {
            videoDecoder.close()
            videoDecoder = SoftwareVideoDecoder()
            EngineLog.emit(
                "[SWHost] selected SoftwareVideoDecoder (libavcodec) for codec_id="
                + "\(vStream.pointee.codecpar?.pointee.codec_id.rawValue ?? 0)",
                category: .swPlayback
            )
        }

        let presentsAV1BaseLayer = dolbyVisionHandling.resolved(
            forDolbyVisionProfile: configuredDVProfile ?? AetherEngine.dvProfile(stream: vStream)) == .baseLayerOnly
        (videoDecoder as? HardwareVideoDecoder)?.presentsAV1BaseLayer = presentsAV1BaseLayer
        (videoDecoder as? SoftwareVideoDecoder)?.presentsAV1BaseLayer = presentsAV1BaseLayer

        // The parser is lazy and producer-owned; this copies only stream configuration. The
        // observer must be installed before open so libavcodec propagates opaque identities.
        let cacheTiming: SoftwarePacketCacheTiming?
        if !isLive, !dem.readsSourceDirectly, dem.isSourceSeekable,
           dem.usesAVIMPEG4CacheTiming(at: videoStreamIndex),
           let software = videoDecoder as? SoftwareVideoDecoder {
            let p = vStream.pointee.codecpar?.pointee
            let extra = p.flatMap { par -> Data? in
                guard par.extradata_size > 0, let bytes = par.extradata else { return nil }
                return Data(bytes: bytes, count: Int(par.extradata_size))
            } ?? Data()
            let timing = SoftwarePacketCacheTiming(numerator: vtb.num, denominator: vtb.den, extradata: extra)
            software.onCacheTiming = { epoch, position, pts in timing.observe(epoch: epoch, position: position, pts: pts) }
            cacheTiming = timing
        } else {
            (videoDecoder as? SoftwareVideoDecoder)?.onCacheTiming = nil
            cacheTiming = nil
        }

        // Audit PERF-104: only the VideoToolbox decoders emit out of presentation order. That includes the
        // DualLayerVideoDecoder: OrderedDelivery keeps its frames in the order the base layer came out of
        // VideoToolbox, which is decode order (measured on the real fixtures, `DoviFelRealFileTests`). It gets
        // the same reorder depth as the single-layer hardware decoder, used only when arrival-order handover
        // below is off (no frame rate).
        renderer.setReorderDepth(SampleBufferRenderer.reorderDepth(
            forHardwareDecoder: videoDecoder is HardwareVideoDecoder || decodesDualLayer))
        renderer.setFELLookahead(
            enabled: decodesDualLayer,
            frameRate: AetherEngine.detectFrameRate(stream: vStream))
        // The FEL look-ahead window only holds if none of it waits in the reorder buffer; see
        // `SampleBufferRenderer.arrivalFloor`. Without a frame rate it stays on the reorder buffer.
        renderer.setArrivalOrderHandover(
            frameRate: decodesDualLayer ? AetherEngine.detectFrameRate(stream: vStream) : nil)

        // AE#1466. Not on the dual-layer route: it promises the layer the lowest timestamp still to come, and a
        // frame moved a tick earlier would break that.
        let declaredRate = vStream.pointee.avg_frame_rate.num > 0
            ? vStream.pointee.avg_frame_rate : vStream.pointee.r_frame_rate
        let cadence = isLive || decodesDualLayer
            ? nil : SoftwareFrameCadence(sourceTimeBase: vtb, frameRate: measuredFrameRate ?? declaredRate)
        renderer.setFrameCadence(cadence)
        if let cadence {
            EngineLog.emit("[SWHost] frames on the rhythm of \(cadence.frame.value)/\(cadence.frame.timescale) s are shown at even times",
                           category: .swPlayback)
        }

        // Flip display layer into HDR mode before frames arrive; without this preferredDynamicRange stays .standard and PQ/HLG renders desaturated.
        if let codecpar = vStream.pointee.codecpar {
            let trc = codecpar.pointee.color_trc
            // An RPU on the frame is what makes the system present Dolby Vision rather than the PQ base:
            // the dual-layer route attaches the composed frame's, and either AV1 decoder a 10.1's.
            presentedVideoFormat = AetherEngine.softwareRouteVideoFormat(
                transfer: trc,
                attachesDolbyVisionRPU: decodesDualLayer
                    || Self.decoderAttachesAV1DolbyVisionRPU(videoDecoder, stream: vStream)
                    || Self.decoderCarriesHEVCDolbyVision(videoDecoder, stream: vStream))
            if presentedVideoFormat != .sdr {
                renderer.setHDROutput(true)
                EngineLog.emit(
                    "[SWHost] HDR mode ON on display layer (transfer=\(trc.rawValue))",
                    category: .swPlayback
                )
            }
        }

        // #853: an inverse telecine graph declares the stream's rate (decimate needs one); taken here,
        // where the stream is, so the loader does not have to read it.
        if deinterlaceConfig.inverseTelecine {
            deinterlaceConfig.sourceFrameRate = DeinterlaceConfig.SourceFrameRate(stream: vStream)
        }
        // Applied here (not init) so it also covers a decoder replaced above.
        (videoDecoder as? SoftwareVideoDecoder)?.deinterlaceConfig = deinterlaceConfig
        (videoDecoder as? SoftwareVideoDecoder)?.prefersVideoToolbox = prefersVideoToolbox
        // Cleared first: a decoder kept from the previous load must not carry that title's build.
        (videoDecoder as? SoftwareVideoDecoder)?.assumedX264Build = nil
        if !isLive, videoDecoder is SoftwareVideoDecoder, let codecpar = vStream.pointee.codecpar,
           X264BuildTag.matters(codecID: codecpar.pointee.codec_id, profile: codecpar.pointee.profile) {
            // The look may read the source, so it runs off the main actor like the other head peeks.
            let vIdx = dem.videoStreamIndex
            let build = await BlockingWork.detached(priority: .userInitiated) {
                dem.x264BuildOfFirstPicture(streamIndex: vIdx)
            }.value
            // A stop() can land on this suspension as on the start-position seek below.
            guard !stopRequested else { return }
            if let build { (videoDecoder as? SoftwareVideoDecoder)?.assumedX264Build = build }
            EngineLog.emit("[SWHost] H.264 4:4:4: the first picture names "
                           + (build.map { "x264 build \($0); the decoder assumes it" } ?? "no x264 build"),
                           category: .swPlayback)
        }

        (videoDecoder as? SoftwareVideoDecoder)?.skipsPicturesBeforeFirstKeyframe = isLive

        let baseOnFrame: DecodedFrameHandler = { [weak self] pixelBuffer, pts, hdr10PlusData in
            guard let self else { return }
            // AE#491: a frame decoded from a pre-seek packet is not late, it is from somewhere else.
            guard self.decodeGeneration == self.seekGeneration else { return }
            // Decoder callback is off-main; SampleBufferRenderer is internally locked.
            self.renderer.enqueue(pixelBuffer: pixelBuffer, pts: pts, hdr10PlusData: self.stripsHDR10Plus ? nil : hdr10PlusData)
            // First-frame milestone: demux reached a video packet + decoder produced a pixel buffer.
            if self.bumpFramesEnqueued() == 0 {
                self.noteFirstFrameEnqueuedForDisplayFallback()
                let pfType = CVPixelBufferGetPixelFormatType(pixelBuffer)
                EngineLog.emit(
                    "[SWHost] first video frame enqueued: "
                    + "pixfmt=0x\(String(pfType, radix: 16)) "
                    + "size=\(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer)) "
                    + "pts=\(String(format: "%.3f", pts.seconds))s",
                    category: .swPlayback
                )
            }
        }

        // The hold ends at the first frame the renderer hands over, not the first one decoded: a
        // decoder that answers in coding order (VideoToolbox) delivers a later P-frame before the
        // B-frames at the target, and draining the reorder buffer on it moved the stopped clock
        // past them and lost them (AE#1023, measured `27.042s arrived after 27.125s was handed
        // over` on a landing at 27.02). The skip threshold already kept everything before the target
        // out, and the end-of-stream drains reach this hook too.
        renderer.setHandoverHook { [weak self] ptsSeconds in
            guard let self, self.takePausedBeforeFirstFrame() else { return }
            self.presentFirstFrameUnderPause(pts: ptsSeconds, generation: self.decodeGeneration)
        }

        // #853: under inverse telecine the frames come out at 4/5 of the stream's rate, and that is the
        // interval the picture stages have per frame.
        let stagedFrameRate = deinterlaceConfig.inverseTelecine
            ? deinterlaceConfig.sourceFrameRate.framesPerSecond.map { $0 * 0.8 }
            : AetherEngine.detectFrameRate(stream: vStream)
        let onFrame = upscaledFrameHandler(baseOnFrame, decoder: videoDecoder, frameRate: stagedFrameRate)
        Self.prepareForPlayback(videoDecoder)

        if vStream.pointee.codecpar?.pointee.codec_id == AV_CODEC_ID_VP9 {
            let opened = try VideoDecoderOpener.openPreferredOrFallback(
                preferred: videoDecoder,
                makeFallback: {
                    let decoder = SoftwareVideoDecoder()
                    decoder.deinterlaceConfig = self.deinterlaceConfig
                    return decoder
                },
                stream: vStream,
                onFrame: onFrame)
            videoDecoder = opened.decoder
            renderer.setReorderDepth(SampleBufferRenderer.reorderDepth(
                forHardwareDecoder: videoDecoder is HardwareVideoDecoder))
            if let reason = opened.preferredFailureDescription {
                EngineLog.emit("[SWHost] VP9 hardware open failed; using libavcodec: \(reason)",
                               category: .swPlayback)
            }
        } else {
            let carriedDolbyVision = Self.decoderCarriesHEVCDolbyVision(videoDecoder, stream: vStream)
            try videoDecoder.open(stream: vStream, onFrame: onFrame)
            // The device refused the Dolby Vision session and the decoder opened the base layer.
            if carriedDolbyVision, !Self.decoderCarriesHEVCDolbyVision(videoDecoder, stream: vStream),
               let transfer = vStream.pointee.codecpar?.pointee.color_trc {
                presentedVideoFormat = AetherEngine.softwareRouteVideoFormat(
                    transfer: transfer, attachesDolbyVisionRPU: false)
            }
        }

        videoDecoder.onFirstHDR10PlusDetected = { [weak self] in
            guard let self, !self.stripsHDR10Plus else { return }
            self.onFirstHDR10PlusDetected?()
        }
        videoDecoder.onDecodedFormat = { [weak self] format in
            self?.onDecodedVideoFormat?(format)
        }
        (videoDecoder as? SoftwareVideoDecoder)?.onVideoToolboxDecodeChange = { [weak self] _ in
            self?.onHardwareVideoDecodeChange?()
        }
        // Both VideoToolbox decoders, the dual-layer one included: its two sessions can be lost the same way.
        (videoDecoder as? any VideoSessionRebuilding)?.onSessionLost = { [weak self] in
            Task { @MainActor [weak self] in self?.handleVideoSessionLost() }
        }
        (videoDecoder as? any VideoSessionKeyframeReporting)?.onKeyframeWhileLost = { [weak self] in
            Task { @MainActor [weak self] in self?.handleKeyframeWhileSessionLost() }
        }
        videoDecoder.onA53Captions = { [weak self] triplets, pts in
            guard let self, self.decodeGeneration == self.seekGeneration else { return }
            self.onA53Captions?(triplets, pts)
        }

        if resolvedAudioIdx >= 0, let aStream = dem.stream(at: resolvedAudioIdx),
           let acp = aStream.pointee.codecpar {
            // Live AAC the probe never filled (sample_rate=0): assume 48 kHz stereo AAC-LC so channel
            // negotiation and the published track are correct. The AudioDecoder otherwise recovers
            // rate/channels from the first decoded frame, but not before the session reports zero.
            if Self.shouldRepairLiveAACCodecpar(
                isLive: isLive, codecID: acp.pointee.codec_id, sampleRate: acp.pointee.sample_rate) {
                acp.pointee.sample_rate = 48000
                if acp.pointee.ch_layout.nb_channels <= 0 {
                    av_channel_layout_default(&acp.pointee.ch_layout, 2)
                }
                if acp.pointee.profile < 0 {
                    acp.pointee.profile = 1  // FF_PROFILE_AAC_LOW
                }
                EngineLog.emit(
                    "[SWHost] audio: live AAC had no codec parameters from the probe; "
                    + "assuming 48 kHz stereo AAC-LC",
                    category: .swPlayback
                )
            }
            do {
                // AE#462 harness (TEST-ONLY): same forced drop the loopback cascade honors.
                if AetherEngine.forceAudioPipelineFailureForTesting {
                    throw NSError(domain: "AetherEngineTestHook", code: -462, userInfo: [
                        NSLocalizedDescriptionKey: "audio pipeline forced to fail (TEST-ONLY)"])
                }
                let made = try await makeAudioProducer(demuxer: dem, streamIndex: resolvedAudioIdx, isLive: isLive)
                // A stop() can land on the suspension above, as on the ones below.
                guard !stopRequested else { made.producer.close(); return }
                self.audioDecoder = made.producer
                self.audioShapingApplied = audioShaping.isActive(forSourceChannels: acp.pointee.ch_layout.nb_channels)
                    && made.route.carriesShaping(audioShaping)
                self.audioRoute = made.route
                self.audioRouteTakesAtmosActivator = made.route.takesAtmosOutputActivator(
                    decodesWidePCM: WidePCMLayout.decodesWide(acp, shaping: audioShaping, mode: audioBridgeMode))
                self.audioStreamIndex = resolvedAudioIdx
                let atb = aStream.pointee.time_base
                self.audioTimeBaseSeconds = atb.den > 0 ? Double(atb.num) / Double(atb.den) : 0
            } catch is CancellationError {
                // stop() landed while the audio route was being chosen; the demuxer is closing.
                return
            } catch {
                EngineLog.emit("[SWHost] audio open failed (\(error)); video-only", category: .swPlayback)
                self.audioStreamIndex = -1
            }
        }
        // AE#1037: `vStream` and `dem` are read again below. Every suspension inside the block above
        // already turns a stop() into the CancellationError return, but this keeps the guarantee here
        // instead of in `makeAudioProducer`'s internals.
        guard !stopRequested else { return }
        // AE#462: after the decoder has had its chance, whichever way the block above left it, so a
        // stream present but unusable (no codecpar) classifies as the drop it is rather than as a
        // source without audio.
        self.audioDelivery = Self.audioDelivery(resolvedAudioIndex: resolvedAudioIdx,
                                                decoderOpened: self.audioDecoder != nil,
                                                sourceCarriesAudio: dem.firstAudioStreamIndexByType >= 0,
                                                route: self.audioRoute)
        // #112 rework: capture embedded subtitle stream indices + time bases for the demux
        // loop's subtitle tap dispatch.
        var subIndices: Set<Int32> = []
        var subTimeBases: [Int32: AVRational] = [:]
        for info in dem.subtitleTrackInfos() {
            let idx = Int32(info.id)
            subIndices.insert(idx)
            subTimeBases[idx] = dem.stream(at: idx)?.pointee.time_base ?? AVRational(num: 1, den: 1000)
        }
        self.subtitleStreamIndices = subIndices
        self.subtitleStreamTimeBases = subTimeBases
        // #112: split-PES PGS streams (MPEG-TS) need display-set reassembly in the packet
        // store; the tap sink consults this per packet.
        self.splitDisplaySetSubtitleStreamIndices = dem.splitDisplaySetSubtitleStreamIndices()
        subtitleHeaderEventSink?(dem.subtitleTrackInfos())

        // AudioOutput owns the AVSampleBufferRenderSynchronizer (master clock). Created unconditionally: video-only previously got no clock (frozen frame, currentTime=0). Layer attached in play() after the engine hangs it in the view hierarchy (attaching free-floating fails FigVideoQueueRemote -12080 on tvOS 26+).
        let audioOutput = AudioOutput()
        audioOutput.onBurstOutputFailed = bitstreamOutputFailed
        #if os(iOS) || os(tvOS)
        audioOutput.setNamesBurstMediaClock(bitstreamPassthrough.namesMediaClock)
        #endif
        self.audioOutput = audioOutput
        if case .bitstream = audioRoute { audioOutput.keepsBurstsAcrossPause = true }
        audioOutput.timeline.setLive(isLive)
        renderer.setTimeline(audioOutput.timeline)   // AE#395
        self.audioOutput?.volume = volume
        self.audioOutput?.setPresentationOffset(seconds: audioDelaySeconds)   // AE#464
        // The clock waits until frames from its position on are queued, then starts a little ahead
        // (`AudioOutput.videoPrerollSatisfied`, #774, #800). A live stream off the FEL path starts at
        // once, and so does a session playing audio only in the background, which feeds the renderer
        // nothing.
        #if DualLayerDolbyVision
        // The dual-layer decoder releases a base frame that lost its enhancement layer by presentation
        // deadline, which needs this clock.
        if let dual = videoDecoder as? DualLayerVideoDecoder {
            // The fields are read one after another, not as one atomic snapshot, so a clock that moves
            // between them (a start, a rate change) can pair a time with a stale flag. The decoder
            // samples again at its next arrival or sweep, within one sweep delay, which corrects it.
            dual.setRenderClock({ [weak audioOutput] in
                guard let audioOutput else { return nil }
                return .init(seconds: audioOutput.currentTimeSeconds, running: audioOutput.rate > 0,
                             prerolling: audioOutput.prerollPending, rate: Double(audioOutput.rate))
            }, frameRate: AetherEngine.detectFrameRate(stream: vStream))
        }
        #endif
        let prerollRenderer = renderer
        let prerollLive = isLive
        self.audioOutput?.videoPrerollSatisfied = { [weak self] clock in
            guard self?.backgroundAudioOnly != true else { return nil }
            return prerollRenderer.prerollSatisfied(clock: clock, live: prerollLive)
        }
        // A decoder still working up to the target holds the clock past the plain timeout (#800).
        let prerollDecoder = videoDecoder
        self.audioOutput?.videoPrerollProgress = { prerollDecoder.framesDecoded }
        self.audioOutput?.onPrerollTransition = { [weak self] transition in
            self?.onClockHoldTransition?(transition)
        }
        // dav1d decoding AV1: seeks land on keyframes (`SWKeyframeSnap`).
        snapsSeeksToKeyframes = SWKeyframeSnap.enabled && videoDecoder is SoftwareVideoDecoder
            && vStream.pointee.codecpar?.pointee.codec_id == AV_CODEC_ID_AV1
        snapKeyframeSeconds = []
        // AE#395: the route this session plays into, the counterpart of the native host's line. Without
        // it a silent software session on a long-latency route and an audible one on HDMI log the same.
        // Read off the main actor (AE#1287).
        AudioRouteDescription.log(category: .swPlayback) { [isLive] in
            "[SoftwarePlaybackHost] audioRoute \($0) (session start, live=\(isLive))"
        }

        // Reset the live feeder state for the new session.
        resetFeederState()

        // The session zero a cold load predicts from the source's origin, the way a resume derives it.
        // Set for every non-live source, not only a resume: a seek or a scrub still before the first play
        // converts with it, and the demux loop only resolves the real zero when it first arms the clock
        // (a pre-play seek arms the clock itself, so the loop never would). Reported, so the engine's
        // chapter axis, harvest anchors and stills all read the same zero.
        var coldStartAnchor = 0.0
        if !isLive {
            let predictedZero: Double
            (predictedZero, coldStartAnchor) = SWClockAnchorPolicy.loadZero(
                sourceOriginSeconds: dem.resolvedSourceStartOrigin,
                isReadByPlaylistTime: dem.timeSeekableReader != nil)
            if predictedZero != clockSessionZero {
                clockSessionZero = predictedZero
                onClockSessionZero?(predictedZero)
            }
        }

        if let start = startPosition, start.isFinite, start > 0 {
            // AE#724: the anchor is a session-axis position; on an offset-origin source it is carried
            // over before it reaches the demuxer, the skip threshold and the clock, as a seek's is.
            let zero = clockSessionZero
            let sourceStart = SWClockAnchorPolicy.sourceSeconds(forSession: start, sessionZeroSeconds: zero)
            // Before the clock below publishes this position, or a drain tick already running at 0 would
            // count everything up to it as read (AE#1480).
            onInitialReposition?(sourceStart)
            // #254: same off-main, deadline-bounded reposition the transport seek uses. A resume into a
            // remote source that has to scan for its landing would otherwise block the main thread here.
            let outcome = await reposition(dem, sourceStart, Self.seekBudgetSeconds, seekQueue,
                                           { [weak self] in self?.stopRequested ?? true })
            // Like the others (the audio route choice, the cache setup, the primer wait), this
            // suspension is a place a stop() can land mid-load. Arming the clock and publishing isReady on a session already torn down would
            // hand the engine a host it has stopped.
            guard !stopRequested, !Task.isCancelled, outcome != .superseded else {
                throw CancellationError()
            }
            EngineLog.emit("[SWReposition] flags=\(outcome == .landed ? 0 : 1)", category: .swPlayback)
            guard outcome == .landed else { throw HostError.repositionFailed }
            // Mirror seek() skip-PTS + clock alignment so demux drops pre-keyframe frames and synchronizer starts at the resume offset.
            let startTime = CMTime(seconds: sourceStart, preferredTimescale: 90000)
            videoDecoder.skipUntilPTS = startTime
            renderer.setSkipThreshold(startTime)
            initialClockTime = startTime
            currentTime = start
            sourceClockSeconds = sourceStart
        } else if coldStartAnchor > 0 {
            initialClockTime = CMTime(seconds: coldStartAnchor, preferredTimescale: 90000)
            sourceClockSeconds = coldStartAnchor
        } else {
            initialClockTime = .zero
        }
        // After the reposition above, not beside it: Matroska reads its Cues there. The two raced for the
        // demuxer's access lock, and a list that got it first held one keyframe until the first landing.
        refreshSnapKeyframes()

        // A local path is left on the direct loop: the spool exists to avoid a second trip to a
        // SOURCE, and re-reading a file is a page-cache hit. Measured on a file:// session, the
        // cache wrote 14 MB of temporary chunks in 25 s (the source bitrate) for a seek that would
        // have cost nothing anyway.
        if !isLive, dem.isSourceSeekable, !dem.readsSourceDirectly {
            let video = SoftwarePacketReadAhead.Stream(index: videoStreamIndex,
                                                       numerator: vtb.num, denominator: vtb.den)
            let audio: SoftwarePacketReadAhead.Stream? = audioStreamIndex >= 0
                ? dem.stream(at: audioStreamIndex).map {
                    .init(index: audioStreamIndex, numerator: $0.pointee.time_base.num,
                          denominator: $0.pointee.time_base.den,
                          audioTiming: Self.audioPacketTiming($0.pointee.codecpar))
                } : nil
            let initialSourceClock = initialClockTime.seconds
            let videoReorderDepth = Self.presentationReorderDepth(codecID: vCodecID)
            let anchorsOnLastKeyframe = snapsSeeksToKeyframes
            // The load waits for this, so it runs at the load's priority. At `.utility` it sat on the
            // utility GCD queue, where the await's priority escalation never reaches a job that
            // BlockingWork already enqueued: on a saturated CPU this step took 11.7 s of an 11.7 s load.
            let cacheResult = await BlockingWork.detached(priority: .userInitiated) { () throws -> (SoftwarePacketReadAhead, RetentionClaims.Claim?)? in
                let segments = HLSVideoEngine.clampedForwardWindow(forwardBufferSegments)
                guard let (fifo, bytes, claim) = try Self.makePacketStore(
                    storage: packetCacheStorage, forwardSegments: segments,
                    requestedBytes: sessionCacheByteBudget) else { return nil }
                let readAhead = SoftwarePacketReadAhead(
                    video: video, audio: audio, byteBudget: bytes,
                    forwardSeconds: Double(segments) * 4,
                    initialSourceClock: initialSourceClock, fifo: fifo,
                    videoReorderDepth: videoReorderDepth, cacheTiming: cacheTiming,
                    anchorsOnLastKeyframe: anchorsOnLastKeyframe,
                    resumeSource: { aim, isCurrent in
                        // The seek aims half a second below what it is given. In front of the first picture some
                        // containers find nothing.
                        let margin = (Demuxer.keyframeBeforeMarginSeconds * Double(vtb.den) / Double(vtb.num)).rounded(.up)
                        let start = dem.stream(at: video.index)?.pointee.start_time ?? Int64.min
                        let lowest = (start == Int64.min ? 0 : start) &+ Int64(margin)
                        return dem.seek(toKeyframeBefore: max(aim, lowest), streamIndex: video.index,
                                        timeBase: vtb, asksSourceAnew: true, isCurrent: isCurrent)
                    },
                    isFinalFailure: { PlaybackErrorKind.decryptionKind(of: $0) != nil }
                ) { isCurrent in
                    guard let packet = try dem.readPacket(isCurrent: isCurrent) else { return nil }
                    defer { av_packet_unref(packet); av_packet_free_safe(packet) }
                    return try SoftwareStoredPacket(copying: packet)
                }
                claim?.track { [weak readAhead] in readAhead?.snapshot.residentBytes ?? 0 }
                return (readAhead, claim)
            }.result
            let readAhead: SoftwarePacketReadAhead?
            switch cacheResult {
            case .success(let cache):
                readAhead = cache?.0
                if !stopRequested, let claim = cache?.1 ?? nil { retentionClaims.append(claim) }
            case .failure:
                // A cache-directory failure must not stop a source that the old direct loop can
                // still play. Runtime spool corruption is explicit, never silently skipped.
                EngineLog.emit("[SWHost] packet cache unavailable; retaining direct playback", category: .swPlayback)
                readAhead = nil
            }
            guard !stopRequested else { readAhead?.close(); return }
            vodPacketReadAhead = readAhead
            readAhead?.start()
        }

        if isLive, dvrRing == nil, audioDecoder != nil {
            let videoIndex = videoStreamIndex
            let audioIndex = audioStreamIndex
            let replayContext = liveReplayContext
            let result = await BlockingWork.detached(priority: .userInitiated) {
                try DirectLiveAudioReadAhead(
                    demuxer: dem, videoIndex: videoIndex, audioIndex: audioIndex, replayContext: replayContext
                )
            }.result
            let source: DirectLiveAudioReadAhead?
            switch result {
            case .success(let readAhead):
                source = readAhead
            case .failure:
                EngineLog.emit("[SWHost] live read-ahead unavailable; retaining direct playback", category: .swPlayback)
                source = nil
            }
            guard !stopRequested, !Task.isCancelled else { source?.close(); return }
            directLiveReadAhead = source
            source?.packets.start()
        }

        // The Atmos decoder registration started when the route was chosen and has run alongside the
        // resume seek and the cache setup; only what is left of its window is waited out here, and
        // only on the compressed-JOC route (`AtmosDecoderPrimer`). The first enqueue is after load().
        await Self.awaitAtmosPrimer(for: audioRoute, wait: atmosPrimerWait)
        guard !stopRequested else { return }

        startTimeUpdates()
        isReady = true
    }

    /// How the host waits for the Atmos decoder registration. Replaced by tests.
    var atmosPrimerWait: @MainActor () async -> Void = { await AtmosDecoderPrimer.shared.ensurePrimed() }

    /// Waits for the registration on the route that needs it and never on any other.
    static func awaitAtmosPrimer(for route: SoftwareAtmosRoute, wait: @MainActor () async -> Void) async {
        guard route.needsAtmosDecoder else { return }
        await wait()
    }

    // MARK: - Transport

    func play() {
        guard !stopRequested, failure == nil else { return }
        renderer.recoverAfterSuspensionIfNeeded()
        audioOutput?.setPlaybackEnabled(true)
        // Resume after pause(): gate on clockArmed, not demuxLoopStarted. A rate change on the
        // un-anchored synchronizer (no media at its clock time yet) wedges the delayed-rate-change
        // machinery permanently frozen; the arming seekClock applies the current lastRate (#107).
        switch RendererClockResume.onPlay(
            hostPaused: pausedByHost,
            clockArmed: clockArmed,
            // A clock a preroll holds (#774) is about to start, not stalled.
            synchronizerRate: audioOutput?.prerollPending == true ? lastRate : audioOutput?.rate ?? 0,
            rebuffering: demuxDiag.snapshot.rebuffering,
            parkedAtEndOfMedia: didParkClockAtEnd
        ) {
        case .resumeHostPause:
            pausedByHost = false
            _ = takePausedBeforeFirstFrame()
            if clockArmed {
                audioOutput?.setRate(lastRate)
            }
        case .restartStalledClock:
            restartStalledClock()
        case .none:
            break
        }
        startLoopsIfNeeded()
        // Cold start: demux loop arms the clock on first decoded audio sample; don't eager-start.
        rate = lastRate
        isPlaying = true
        inFlightSeekResumeIntent = true
        if let owed = endOfMediaOwedOnPlay {
            endOfMediaOwedOnPlay = nil
            if owed == seekGeneration { finishAtEndOfMedia() }
        }
    }

    private var demuxLoopStarted: Bool = false

    /// #95 audio tap: mirrors every decoded audio CMSampleBuffer to the tap (nil = tap off).
    /// Set/cleared on the main actor by AetherEngine+AudioTap; read per packet on the demux and
    /// feeder threads (same unsynchronized-flag pattern as `_isPlaying`; worst case one buffer
    /// reaches a just-removed sink).
    nonisolated(unsafe) var audioTapSink: (@Sendable (CMSampleBuffer) -> Void)?

    /// #112 rework subtitle tap: the demux loop hands every embedded subtitle packet to this
    /// sink (nil = tap off), which copies the payload into the session's SubtitlePacketStore.
    /// Same unsynchronized-flag pattern as `audioTapSink`; the sink copies synchronously, so
    /// the packet pointer never escapes the demux thread. The trailing Bool marks packets of
    /// split-PES PGS streams (MPEG-TS) that need display-set reassembly in the store.
    nonisolated(unsafe) var subtitleTapSink: (@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational, Bool) -> Void)?
    /// AE#1127: handed the subtitle tracks once at load, before the demux loop starts, so the events a
    /// muxer left in a track's header reach the session's packet store.
    nonisolated(unsafe) var subtitleHeaderEventSink: (@Sendable ([TrackInfo]) -> Void)?
    /// AE#1480: a load positions its demuxer at this source time, stated before it does.
    var onInitialReposition: ((Double) -> Void)?

    /// #112 rework: embedded subtitle stream indices + time bases, captured at load before the
    /// demux loop starts (the SW host applies no stream discard, so these packets already flow).
    private(set) var subtitleStreamIndices: Set<Int32> = []
    private(set) var subtitleStreamTimeBases: [Int32: AVRational] = [:]
    /// #112: streams whose PGS display sets arrive split across PES packets (MPEG-TS) and need
    /// reassembly in the packet store. Captured at load, read by the tap sink per packet.
    private(set) var splitDisplaySetSubtitleStreamIndices: Set<Int32> = []

    /// Host's ASS markup preference for overlay decoders (mirrors the HLS session flag).
    var preserveASSMarkupForSubtitleTap = false
    var teletextPageForSubtitleTap: Int? = nil
    var deinterlaceConfig = DeinterlaceConfig()
    var prefersVideoToolbox = false

    /// #112 rework: build an overlay decoder for any embedded subtitle stream, seeded from the
    /// session's video dims like the HLS tap routes. The drainer owns the returned decoder.
    func makeOverlayDecoder(streamIndex: Int32) -> EmbeddedSubtitleDecoder? {
        guard let dem = demuxer, let stream = dem.stream(at: streamIndex) else {
            SubtitleDecoderOpenLog.note(stream: streamIndex, codec: nil,
                                        reason: demuxer == nil ? "noSessionDemuxer" : "noStreamAtIndex")
            return nil
        }
        let vpar = dem.stream(at: videoStreamIndex)?.pointee.codecpar
        let w = vpar?.pointee.width ?? 1920
        let h = vpar?.pointee.height ?? 1080
        return EmbeddedSubtitleDecoder(stream: stream,
                                       sourceVideoWidth: w > 0 ? w : 1920,
                                       sourceVideoHeight: h > 0 ? h : 1080,
                                       sourceIsPQ: vpar?.pointee.color_trc == AVCOL_TRC_SMPTE2084,
                                       preserveASSMarkup: preserveASSMarkupForSubtitleTap,
                                       teletextPage: teletextPageForSubtitleTap)
    }

    #if DEBUG
    /// AE#549 drill: stop the master clock the way an interrupted audio session does, leaving
    /// `pausedByHost` alone. Nothing outside the drill may do this.
    func stallClockForTesting() -> Bool {
        guard let aOut = audioOutput, clockArmed else { return false }
        aOut.pause()
        return true
    }

    var clockRateForTesting: Float? { audioOutput?.rate }

    func installClockOutputForTesting(_ output: AudioOutput, armed: Bool = false) {
        audioOutput = output
        clockArmed = armed
    }

    var endOfMediaOwedOnPlayForTesting: Bool { endOfMediaOwedOnPlay != nil }

    func finishClockOutputForTesting() {
        didReachEnd = true
        isPlaying = false
    }
    #endif

    /// The latch is synchronous for the feeder; transport reconciliation shares play/pause's actor.
    func makeClockArmCallback(audioOutput aOut: AudioOutput?) -> @Sendable () -> Void {
        { [weak self] in
            guard let self, let aOut else { return }
            let generation = self.seekGeneration
            let revision = aOut.clockCommandRevision
            self.clockArmed = true
            // A transport change before arming still needs correction, but the feeder must not
            // restart the clock between pause() stopping it and publishing isPlaying=false.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.audioOutput === aOut,
                      self.admitsRead(generation: generation) else { return }
                // EOF may drain its queued audio tail, but an explicit pre-arm pause still wins.
                guard self.pausedByHost || (!self.didParkClockAtEnd && !self.didReachEnd) else { return }
                if !self.isPlaying || self.pausedBeforeFirstFrame {
                    // A pending preroll can own a future start even while the clock reads zero.
                    aOut.setRate(0, ifRevision: revision)
                } else if let rate = PausedFirstFrame.rateCorrectionAtArm(
                    transportPlaying: true, pausedBeforeFirstFrame: false,
                    synchronizerRate: aOut.synchronizer.rate, lastRate: self.lastRate) {
                    // A later rebuffer pause, seek or rate command owns the output now. The
                    // comparison and correction are atomic with those commands inside AudioOutput.
                    aOut.setRate(rate, ifRevision: revision)
                }
            }
        }
    }

    /// AE#549: re-anchor a master clock that stopped without a pause of ours, where it stands.
    ///
    /// The one re-anchor this path can make: the demuxer is an audio lead ahead of the clock by now
    /// and the sources this happens to are the ones that cannot seek backwards, so moving the clock
    /// anywhere but onto itself would either skip content or ask for a rewind the source refuses.
    /// The rate and the flush count go in the line because they are what the next field log needs to
    /// separate a zeroed rate from a timebase that stalled under a deactivated audio session.
    private func restartStalledClock() {
        RendererClockResume.restartStalledClock(
            audioOutput: audioOutput, rate: lastRate, logPrefix: "[SWHost]"
        )
    }

    func pause() {
        // Latch even before arming: stale decoder and rebuffer work cannot restart the clock
        // after this pause while the host publishes its transport state.
        audioOutput?.setPlaybackEnabled(false)
        pausedByHost = true
        rate = 0
        let startsLoops = PausedFirstFrame.startsLoopsForFirstFrame(
            loaded: isReady && failure == nil, loopsStarted: demuxLoopStarted)
        if PausedFirstFrame.holdsForFirstFrame(loopsStarted: demuxLoopStarted, framesEnqueued: framesEnqueued)
            || startsLoops,
           !stopRequested {
            pausedBeforeFirstFrame = true
            EngineLog.emit(
                "[SWHost] #104 paused before the first frame: the loops keep reading at a stopped clock until it presents"
                + (startsLoops ? " (AE#973: started for it, nothing had played this host)" : ""),
                category: .swPlayback
            )
        }
        isPlaying = false
        inFlightSeekResumeIntent = false
        if startsLoops, !stopRequested { startLoopsIfNeeded() }
    }

    /// AE#800: whether a play gate hold runs, from `decodeAheadOfPlayGate()` to `releasePlayGateHold()`.
    private(set) var playGateHoldActive = false

    /// AE#800: starts the loops while the engine still waits for the panel's mode switch, so the decode
    /// from the keyframe up to the start position overlaps the switch instead of following it. Measured
    /// by a reporter on an Apple TV 4K with 4K AV1: the gate held 2.4 to 2.9 s and the decode then took
    /// 2.6 to 2.8 s, so the first picture came about 2 s later than before the gate existed.
    ///
    /// The reasons for the gate still hold, because nothing leaves the host before the release: frames
    /// wait in the renderer instead of the layer, audio waits in the output instead of the renderer,
    /// and the audio session is activated in between (AE#1099). The loops run as under a pause before
    /// the first frame (Sodalite#104), so the clock stands at rate 0. VOD with a picture only: a live
    /// join keeps starting at the edge after the gate. Returns false when it did not start.
    @discardableResult
    func decodeAheadOfPlayGate() -> Bool {
        guard isReady, failure == nil, !stopRequested, !demuxLoopStarted, !isLive,
              videoStreamIndex >= 0 else { return false }
        let frameRate = demuxer?.stream(at: videoStreamIndex).flatMap { AetherEngine.detectFrameRate(stream: $0) }
        renderer.holdHandover(frameRate: frameRate)
        audioOutput?.holdEnqueue()
        audioOutput?.setPlaybackEnabled(false)
        pausedByHost = true
        pausedBeforeFirstFrame = true
        playGateHoldActive = true
        EngineLog.emit("[SWHost] AE#800: decoding during the play gate; frames and audio are held until it opens",
                       category: .swPlayback)
        startLoopsIfNeeded()
        return true
    }

    /// AE#800: hands what the loops decoded during the gate to the layer and the audio renderer. The
    /// engine calls it after the audio session is active and before `play()` or `pause()`. Off the main
    /// actor, because handing a frame over runs the frame-time observer and the handover hook, which
    /// hosts expect off it as on the decode thread.
    func releasePlayGateHold() async {
        guard playGateHoldActive else { return }
        playGateHoldActive = false
        let renderer = self.renderer
        let output = audioOutput
        let (frames, buffers) = await BlockingWork.detached(priority: .userInitiated) {
            (renderer.releaseHandover(), output?.releaseHeldEnqueue() ?? 0)
        }.value
        EngineLog.emit("[SWHost] AE#800: play gate open; released \(frames) held frame(s) and "
                       + "\(buffers) audio buffer(s)", category: .swPlayback)
    }

    private func startLoopsIfNeeded() {
        guard !demuxLoopStarted else { return }
        audioOutput?.attachVideoLayer(renderer.displayLayer)
        demuxLoopStarted = true
        startDemuxLoop()
    }

    /// Sodalite#104 round 4: the first frame of a session paused before it is in. Moves the stopped clock
    /// onto it where it stands before the frame (`PausedFirstFrame.presentationAnchor`). On the main actor,
    /// so a `play()` either runs first and finds the flag gone, or runs after and restarts this clock.
    nonisolated private func presentFirstFrameUnderPause(pts: Double, generation: UInt64) {
        Task { @MainActor [weak self] in
            guard let self, !self.stopRequested, !self.isPlaying, self.pausedByHost,
                  generation == self.seekGeneration, let aOut = self.audioOutput else { return }
            let clock = aOut.currentTimeSeconds
            let beginsLater = !self.isLive && self.audioStreamIndex >= 0
                && (self.earliestVideoFed(generation: generation) ?? -.infinity) > clock
            let anchor = PausedFirstFrame.presentationAnchor(
                framePTS: pts, clockArmed: self.clockArmed, clockSeconds: clock, pictureBeginsLater: beginsLater,
                sourceStartSeconds: self.sourceStartSeconds)
            if let anchor {
                aOut.seekClock(to: CMTime(seconds: anchor, preferredTimescale: 90000), rate: 0)
            }
            EngineLog.emit(
                "[SWHost] #104 first frame in under the pause: pts=\(String(format: "%.3f", pts))s "
                + "clock=\(String(format: "%.3f", clock))s"
                + (anchor != nil ? ", stopped clock moved onto the frame"
                    : self.clockArmed && clock < pts ? ", the picture begins later, clock kept"
                    : ", presented where the clock stands"),
                category: .swPlayback
            )
        }
    }

    /// Whether a live reader's end is a seam the host retunes across (a live ingest that stopped in
    /// front of a changed fMP4 init section) rather than the end of the source. `.ended` is terminal,
    /// so a seam must never reach it.
    nonisolated static func liveEndIsSeam(isLive: Bool, sourceEndedAtSeam: Bool) -> Bool {
        isLive && sourceEndedAtSeam
    }

    private func finishAtEndOfMedia() {
        endOfMediaOwedOnPlay = nil
        parkClockAtEndOfMedia()
        // The timer publishes every 0.25 s, so a host reading the position at `.ended` would get one from
        // before the last frame.
        if clockArmed, !seekInFlight, failure == nil, let aOut = audioOutput {
            publishPosition(clockSeconds: aOut.currentTimeSeconds)
        }
        didReachEnd = true
        isPlaying = false
    }

    /// AE#374: stop the master clock on the last sample instead of letting it free-run past the end.
    ///
    /// `.ended` is terminal, so nothing will consume the clock again, but the synchronizer used to keep
    /// its rate: `currentTime` then walked past `duration` without bound (measured: 20.13 s published on
    /// a 12.0 s source, against a native session that parks on 11.97 s and stays there). Deferred by the
    /// audio still queued ahead of the playhead, because parking the synchronizer stops its renderers
    /// too and an immediate park would cut that tail. `pausedByHost` stays false: the viewer did not
    /// pause this, the source ran out.
    private func parkClockAtEndOfMedia() {
        guard !didParkClockAtEnd else { return }
        didParkClockAtEnd = true
        guard clockArmed, let aOut = audioOutput else { return }
        let tail = SoftwareEndOfMediaClock.tailPlayoutSeconds(
            clockSeconds: aOut.currentTimeSeconds,
            lastAudioPts: demuxDiag.snapshot.lastAudioPts
        )
        guard tail > 0 else { return parkClockNow() }
        // The deferral aims at the end of the queued tail; a task that runs late must not park past it.
        let target = aOut.currentTimeSeconds + tail
        let generation = seekGeneration
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(tail * 1_000_000_000))
            guard let self, self.admitsRead(generation: generation) else { return }
            self.parkClockNow(notAfter: target)
        }
    }

    private func parkClockNow(notAfter latest: Double = .infinity) {
        guard !stopRequested,
              RendererClockResume.parkClockNow(audioOutput: audioOutput, notAfter: latest, logPrefix: "[SWHost]")
        else { return }
        rate = 0
    }

    /// Background-enter (iOS keepalive): keep audio flowing, stop feeding video. The demux loop reads the flag.
    func enterBackgroundAudioOnly() {
        guard !backgroundAudioOnly else { return }
        backgroundAudioOnly = true
        EngineLog.emit("[SWHost] background audio-only: dropping video, audio keeps playing",
                       category: .swPlayback)
    }

    /// Foreground return: resume video. Flush the video decoder + renderer (NOT audio) so video resyncs at the
    /// next keyframe; the synchronizer is already at the audio time, so the keyframe presents promptly. Order
    /// matters: while backgroundAudioOnly is still true the loop drops video and never touches videoDecoder /
    /// renderer, so flushing here from the main actor cannot race the demux queue. Clear the flag last.
    ///
    /// AE#739: the hardware session is rebuilt unconditionally. A screen lock invalidates it, and in
    /// audio-only mode nothing decodes video, so nothing could have noticed. Called on every foreground
    /// return, so a recovery owed from a loss seen outside audio-only mode (a PiP session, a refused
    /// rebuild) is paid here as well.
    func exitBackgroundAudioOnly() {
        // A foreground return is a new episode: the retries spent before it do not count against this one.
        videoSessionRetry.reset()
        if backgroundAudioOnly {
            flushVideoForRecovery(removingDisplayedImage: true)
            let rebuilt = (videoDecoder as? any VideoSessionRebuilding)?.rebuildSession()
            if rebuilt == false { videoSessionRecoveryOwed = true }
            if rebuilt == true { videoSessionRetry.reset() }
            backgroundAudioOnly = false
            EngineLog.emit(
                "[SWHost] background audio-only left, video resumes at the next keyframe"
                + (rebuilt.map { ", hardware session rebuilt=\($0)" } ?? ""),
                category: .swPlayback)
        }
        let repositioned = videoSessionRecoveryOwed ? recoverVideoSession() : false
        // The video queue failed while video was not wanted. It was flushed above and resumes at the
        // next keyframe; whether that is soon enough is the same question as for a failure in the
        // foreground, so it goes through the same rule. An ignored answer (a seek already running) drops
        // the debt on purpose: that seek repositions the session anyway.
        if videoQueueFlushOwed {
            videoQueueFlushOwed = false
            if !repositioned { handleFlushTrigger(.videoQueueRequiresFlush) }
        }
    }

    #if DEBUG
    func invalidateVideoSessionForTesting() -> Bool {
        #if DualLayerDolbyVision
        if let dual = videoDecoder as? DualLayerVideoDecoder {
            dual.invalidateSessionsForTesting()
            return true
        }
        #endif
        guard let hw = videoDecoder as? HardwareVideoDecoder else { return false }
        hw.invalidateSessionForTesting()
        return true
    }
    #endif

    /// AE#739: the hardware decoder reported its session invalidated by the system. In audio-only mode
    /// video is not wanted yet, so the recovery is owed to the foreground return.
    private func handleVideoSessionLost() {
        guard !stopRequested else { return }
        if backgroundAudioOnly {
            videoSessionRecoveryOwed = true
            EngineLog.emit("[SWHost] AE#739 video session lost in the background, recovery owed to the foreground return",
                           category: .swPlayback)
            return
        }
        recoverVideoSession()
    }

    /// A keyframe was fed while the session is lost. A rebuild that VideoToolbox refused is retried here, once
    /// per keyframe: quickly for the first `VideoSessionRetryPolicy.maxAttempts`, then every
    /// `VideoSessionRetryPolicy.slowSpacing` seconds, so a session the system gives back later still recovers
    /// without a load. Nothing is spent while the picture is off screen (see `appInBackground`), nor while the
    /// first rebuild after a loss is still in flight. No failure is published for a refused rebuild: the
    /// engine's `.error` state is terminal until the next load, so a later rebuild could not clear it.
    private func handleKeyframeWhileSessionLost() {
        guard !stopRequested, !backgroundAudioOnly, !appInBackground else { return }
        switch videoSessionRetry.onKeyframe(owed: videoSessionRecoveryOwed, now: ProcessInfo.processInfo.systemUptime) {
        case .none:
            break
        case .retry(let attempt):
            EngineLog.emit(
                "[SWHost] AE#739 video session still lost at a keyframe, rebuild retry \(attempt)",
                category: .swPlayback)
            recoverVideoSession()
        }
    }

    /// The engine reports whether the picture is off screen (backgrounded with no picture-in-picture window).
    /// Coming back on screen is a new episode for the keyframe retries, as `exitBackgroundAudioOnly()` says,
    /// so the budget spent before it does not count against the next loss.
    func noteAppInBackground(_ inBackground: Bool) {
        if appInBackground && !inBackground { videoSessionRetry.reset() }
        appInBackground = inBackground
    }

    /// Rebuild the session, then reposition to the playhead: the demuxer lands on the keyframe before it
    /// and the seek's skip threshold hides the preroll, so the picture returns on the frame the audio is
    /// at instead of freezing until the next keyframe. A live source without a rewind ring cannot go
    /// back and picks up at the next keyframe. A refused rebuild stays owed to the next foreground return.
    @discardableResult
    private func recoverVideoSession() -> Bool {
        guard !stopRequested, let hw = videoDecoder as? any VideoSessionRebuilding else {
            videoSessionRecoveryOwed = false
            return false
        }
        joinSeekFlush()
        guard hw.rebuildSession() else {
            videoSessionRecoveryOwed = true
            return false
        }
        videoSessionRecoveryOwed = false
        videoSessionRetry.reset()
        if isLive && dvrRing == nil {
            EngineLog.emit("[SWHost] AE#739 video session rebuilt on a live source, resuming at the next keyframe",
                           category: .swPlayback)
            return false
        }
        // NAT-202: the published currentTime lags the clock by up to a tick, and the seek flushes the
        // audio, so seeking to it plays that stretch a second time.
        let target = recoveryPlayheadSeconds()
        EngineLog.emit(
            "[SWHost] AE#739 video session rebuilt, repositioning to the playhead at "
            + "\(String(format: "%.3f", target))s",
            category: .swPlayback)
        Task { @MainActor [weak self] in
            await self?.seek(to: target)
        }
        return true
    }

    // MARK: - Flush recovery

    /// The video queue (or the audio renderer) was flushed or failed by the system and holds none of what
    /// the demuxer already handed over. See `FlushRecoveryPolicy` for the rules: audio keeps playing and
    /// the picture resumes at the next keyframe, unless that keyframe is further away than the audio
    /// lead, in which case the recovery is a seek to the playhead.
    ///
    /// Main actor only, like every transport call here. The renderers report from arbitrary threads and
    /// hop here, so a trigger runs after any seek the user already started has set its in-flight flag.
    private var flushRecoveryPending = false
    /// AE#739 sibling: a video recovery the background could not pay. Paid by `exitBackgroundAudioOnly()`.
    private var videoQueueFlushOwed = false
    /// Recovery repositions that have finished, whatever they landed on. Diagnostics and tests.
    private(set) var flushRecoveriesCompleted = 0
    /// What the last video recovery was, and how many frames the clock had passed on a healthy queue when it ran.
    private var lastVideoRecovery: (action: FlushRecoveryPolicy.Action, presentedFrames: Int)?
    /// When the last reposition was started (`ProcessInfo.systemUptime`); the backoff rule's input.
    private var lastRepositionUptime: Double?
    /// The shortest time between two repositions; tests shorten it.
    private var repositionBackoffSeconds = FlushRecoveryPolicy.repositionBackoffSeconds
    /// The audio renderer's status as the last poll saw it, so a failure is acted on once, when it begins.
    private var audioRendererWasFailed = false
    /// When the audio flushes of the last `FlushRecoveryPolicy.audioFlushWindowSeconds` ran (`ProcessInfo.systemUptime`).
    private var audioFlushUptimes: [Double] = []
    /// The last few decisions, newest last, for the diagnostic line and the tests.
    private(set) var flushRecoveryLog: [(trigger: FlushRecoveryTrigger, action: FlushRecoveryPolicy.Action)] = []
    /// Keyframes read and not yet handed to the decoder; see `SWKeyframeLedger`.
    private let keyframeLedger = SWKeyframeLedger()

    private func armQueueFlushObserver() {
        renderer.setQueueFlushObserver { [weak self] reason in
            Task { @MainActor [weak self] in self?.handleFlushTrigger(reason.trigger) }
        }
    }

    /// The audio the synchronizer's clock has still to play: what the feed has queued, less the clock.
    private func audioLeadSeconds(clock: Double) -> Double {
        let fedUntil = Self.diagAudioMarker(
            demuxLoopPts: demuxDiag.snapshot.lastAudioPts,
            dvrPumpPts: audioLookahead.lastFedAudioPTS,
            isDVRSession: isLive && dvrRing != nil)
        guard fedUntil.isFinite, clock.isFinite else { return 0 }
        return max(0, fedUntil - clock)
    }

    private func flushRecoveryState() -> FlushRecoveryPolicy.State {
        var state = FlushRecoveryPolicy.State()
        state.stopRequested = stopRequested
        state.hasSource = demuxer != nil && isReady && failure == nil
        state.seekInFlight = seekInFlight
        state.recoveryPending = flushRecoveryPending
        state.backgroundAudioOnly = backgroundAudioOnly
        let clock = audioOutput?.currentTimeSeconds ?? .nan
        // Before the first frame, any frame handed to a healthy queue is enough: it holds nothing worth
        // recovering otherwise. After a recovery the storm rule wants more than an enqueue the queue
        // may still refuse: a frame the clock has passed while the queue stayed healthy.
        state.firstFramePresented = renderer.acceptedFrameCount > 0
        state.canReposition = !(isLive && dvrRing == nil)
        if let last = lastVideoRecovery {
            state.framesPresentedSinceLastVideoRecovery =
                renderer.presentedFrameCount(clockSeconds: clock) - last.presentedFrames
            state.lastVideoRecovery = last.action
        }
        state.repositionBackoffSeconds = repositionBackoffSeconds
        if let at = lastRepositionUptime {
            state.secondsSinceLastReposition = ProcessInfo.processInfo.systemUptime - at
        }
        let now = ProcessInfo.processInfo.systemUptime
        audioFlushUptimes.removeAll { now - $0 >= FlushRecoveryPolicy.audioFlushWindowSeconds }
        state.audioFlushesInWindow = audioFlushUptimes.count
        state.audioLeadSeconds = audioLeadSeconds(clock: clock)
        if clock.isFinite, let keyframe = keyframeLedger.nextKeyframe {
            state.videoGapSeconds = max(0, keyframe - clock)
        }
        return state
    }

    /// The position the recovery returns to, on the session axis `seek(to:)` takes. The synchronizer is
    /// read directly on VOD (the published `currentTime` lags it by up to a tick); a live DVR session
    /// keeps its own offset and uses the published value.
    private func recoveryPlayheadSeconds() -> Double {
        if !isLive, let raw = audioOutput?.currentTimeSeconds, raw.isFinite, raw >= 0 {
            let zero = clockSessionZero
            return zero > 0 ? max(0, raw - zero) : raw
        }
        return currentTime
    }

    /// Flushes the video decoder and the video queue, with the audio left alone, and puts the skip
    /// threshold at the playhead. The decoder restarts on a keyframe that can sit past the playhead,
    /// and the renderer's floor, restarted from nothing, would start at that
    /// keyframe: the B-frames that follow it in decode order but precede it in display order would
    /// then arrive below it. A floor at the playhead is below every frame still to be shown (the start
    /// a seek gives it too), and frames under it are late by definition.
    ///
    /// The demux thread keeps handing packets to the decoder while this runs, and what follows the flush
    /// is usually delta frames of a group of pictures whose keyframe the flush just discarded. The
    /// keyframe gate makes the demux thread drop video until the next keyframe; it is raised before the
    /// flush, so no delta frame is handed over between the two, and again after it, so a keyframe handed
    /// over in between and discarded by the flush does not end the wait.
    private func flushVideoForRecovery(removingDisplayedImage: Bool) {
        joinSeekFlush()
        keyframeLedger.requireKeyframe()
        // Before the first sample arms it the clock reads 0, which is ahead of a live start below zero.
        let clock = isLive && !clockArmed ? nil : audioOutput?.currentTimeSeconds
        let threshold = clock.flatMap { $0.isFinite ? CMTime(seconds: $0, preferredTimescale: 90000) : nil }
        videoDecoder.flush()
        settleFramePipeline()
        renderer.flush(removingDisplayedImage: removingDisplayedImage, skipThreshold: threshold)
        if let threshold { videoDecoder.skipUntilPTS = threshold }
        // The second raise covers a keyframe the demux thread handed over after the first raise and
        // before the flush above: the gate opened for it, the flush discarded it, and the delta frames
        // behind it must not follow. The cost is that a keyframe decoded under the new epoch in this
        // short window is gated too, one extra group of pictures with the old picture held, never garbage.
        keyframeLedger.requireKeyframe()
    }

    #if DEBUG
    /// Tests drive the recovery through the same entry the renderers use, without a session that has
    /// decoded a frame.
    var videoQueueFlushOwedForTesting: Bool { videoQueueFlushOwed }
    var audioRendererForTesting: AVSampleBufferAudioRenderer? { audioOutput?.renderer }
    var videoRendererForTesting: SampleBufferRenderer { renderer }
    /// Exposes source ownership for bounded-buffer and DVR-routing regressions.
    var directLiveReadAheadForTesting: DirectLiveAudioReadAhead? { directLiveReadAhead }
    var feedCursorForTesting: Int { readFeedCursor() }
    var dvrRingFirstSeqForTesting: Int? { dvrRing?.seqBounds.first }
    var dvrRingWindowSecondsForTesting: Double? { dvrRing?.retainedWindowSeconds }
    /// Observes successful renderer delivery; install before playback and never reenter the output.
    func observeDeliveredAudioForTesting(_ observer: @escaping @Sendable () -> Void) {
        audioOutput?.afterRendererEnqueueForTesting = observer
    }
    var keyframeLedgerForTesting: SWKeyframeLedger { keyframeLedger }
    func setLiveForTesting(_ live: Bool) { isLive = live }
    func setVideoDecoderForTesting(_ decoder: any VideoDecodingPipeline) { videoDecoder = decoder }
    func seekClockForTesting(to seconds: Double) {
        audioOutput?.seekClock(to: CMTime(seconds: seconds, preferredTimescale: 90000), rate: 0)
    }
    func setAudioFedUntilForTesting(_ pts: Double) {
        demuxDiag.update(lastAudioPts: pts, parked: 0, rebuffering: false, generation: .max)
    }
    /// A feed marker written under the current generation, as the demux loop writes it on every iteration.
    func setAudioFedUntilUnderCurrentGenerationForTesting(_ pts: Double) {
        demuxDiag.update(lastAudioPts: pts, parked: 0, rebuffering: false, generation: seekGeneration)
    }
    var audioFedUntilForTesting: Double { demuxDiag.snapshot.lastAudioPts }
    /// Reads the consumer's published queue depth without accessing its thread-owned packets.
    var parkedVideoCountForTesting: Int { demuxDiag.snapshot.parked }
    var recoveryPendingForTesting: Bool { flushRecoveryPending }
    func setRepositionBackoffForTesting(_ seconds: Double) { repositionBackoffSeconds = seconds }
    var audioAutomaticFlushCountForTesting: Int? { audioOutput?.automaticFlushCount }
    /// AE#1099: whether the loops that feed the renderers have started; nothing is enqueued before.
    var loopsStartedForTesting: Bool { demuxLoopStarted }
    /// AE#800: what waits for the play gate to open, and what the layer has taken.
    var heldFramesForTesting: Int { renderer.heldHandoverCount }
    var heldFrameCapacityForTesting: Int { renderer.heldHandoverCapacity }
    var heldAudioBuffersForTesting: Int { audioOutput?.heldBufferCount ?? 0 }
    var layerFramesForTesting: Int { renderer.acceptedFrameCount }
    var framesDecodedForTesting: Int { framesEnqueued }
    var audioOutputForTesting: AudioOutput? { audioOutput }
    /// How many keyframes `refreshSnapKeyframes` last read from the index.
    var snapKeyframeCountForTesting: Int { snapKeyframeSeconds.count }
    /// A session the system has invalidated and whose rebuild is owed, as `handleVideoSessionLost()` leaves it.
    func setVideoSessionRecoveryOwedForTesting() { videoSessionRecoveryOwed = true }
    func keyframeWhileSessionLostForTesting() { handleKeyframeWhileSessionLost() }
    /// A budget with every quick retry spent, so the next keyframe waits out the slow spacing.
    func spendVideoSessionRetriesForTesting() {
        var policy = VideoSessionRetryPolicy()
        for i in 0..<VideoSessionRetryPolicy.maxAttempts {
            _ = policy.onKeyframe(owed: true, now: Double(i) * VideoSessionRetryPolicy.minSpacing)
        }
        videoSessionRetry = policy
    }
    var videoSessionRetryAttemptsForTesting: Int { videoSessionRetry.attempts }
    var appInBackgroundForTesting: Bool { appInBackground }
    nonisolated var ringConditionForTesting: NSCondition { transport.condition }
    func armClockForTesting() { clockArmed = true }
    nonisolated func markLiveJoinCompletedForTesting() { markLiveJoinCompleted() }
    #endif

    @discardableResult
    func handleFlushTrigger(_ trigger: FlushRecoveryTrigger) -> FlushRecoveryPolicy.Action {
        let state = flushRecoveryState()
        let action = FlushRecoveryPolicy.decide(trigger, state)
        guard action != .ignore else { return action }
        flushRecoveryLog.append((trigger, action))
        if flushRecoveryLog.count > 16 { flushRecoveryLog.removeFirst(flushRecoveryLog.count - 16) }
        // A deferral did nothing yet; counting it would turn the recovery it is owed to into a repeat.
        switch action {
        case .reposition, .flushVideoOnly:
            lastVideoRecovery = (action, renderer.presentedFrameCount(clockSeconds: audioOutput?.currentTimeSeconds ?? .nan))
            if action == .reposition { lastRepositionUptime = ProcessInfo.processInfo.systemUptime }
        default:
            break
        }
        switch action {
        case .ignore:
            break
        case .deferToForeground:
            videoQueueFlushOwed = true
            EngineLog.emit("[SWHost] flush recovery (\(trigger.rawValue)): video not wanted now, paid on the foreground return",
                           category: .swPlayback)
        case .flushVideoOnly:
            flushVideoForRecovery(removingDisplayedImage: false)
            EngineLog.emit("[SWHost] flush recovery (\(trigger.rawValue)): video queue and decoder flushed, resuming at the next keyframe"
                           + (state.canReposition ? "" : " (live, no rewind)"),
                           category: .swPlayback)
        case .flushAudioOnly:
            audioFlushUptimes.append(ProcessInfo.processInfo.systemUptime)
            audioOutput?.flush()
            // The flush emptied the queue the diagnostic's audio marker describes (as a seek's does), so
            // the lead read from it would stay overstated until the feed wrote a new one; the demux
            // loop republishes its own marker every iteration, so the stale value itself is retired.
            demuxDiag.audioQueueEmptied()
            EngineLog.emit("[SWHost] flush recovery (\(trigger.rawValue)): audio queue flushed",
                           category: .swPlayback)
        case .reposition:
            let target = recoveryPlayheadSeconds()
            flushRecoveryPending = true
            EngineLog.emit(
                "[SWHost] flush recovery (\(trigger.rawValue)): repositioning to the playhead at "
                + "\(String(format: "%.3f", target))s (next keyframe "
                + "\(state.videoGapSeconds.map { String(format: "%.1fs", $0) } ?? "not read") ahead, audio lead "
                + "\(String(format: "%.1fs", state.audioLeadSeconds)))",
                category: .swPlayback)
            Task { @MainActor [weak self] in
                await self?.seek(to: target)
                self?.flushRecoveryPending = false
                self?.flushRecoveriesCompleted += 1
            }
        }
        return action
    }

    /// The audio renderer's status, read on the time-update cadence: a failed renderer posts nothing,
    /// so its status is the only witness. Acted on when the failure begins, not on every read of it.
    func pollAudioRendererStatus(_ status: AVQueuedSampleBufferRenderingStatus) {
        guard status == .failed else {
            audioRendererWasFailed = false
            return
        }
        guard !audioRendererWasFailed else { return }
        // Latched only once the failure was acted on: a trigger the rule ignored (a seek in flight, a
        // recovery pending, no source yet) is still owed, and the next poll offers it again.
        if handleFlushTrigger(.audioRendererFailed) != .ignore { audioRendererWasFailed = true }
    }

    func setRate(_ newRate: Float) {
        // #436: zero is a pause, not a speed. `lastRate` is what the clock arms at and what a
        // rebuffer resumes at, so storing a zero there brings the session back frozen while it
        // reports itself playing. Park it the way pause() does and keep the last real speed.
        if newRate == 0 {
            pause()
            return
        }
        lastRate = newRate
        rate = newRate
        // Same rule as play(): never rate-change the un-anchored synchronizer. A host setRate
        // right after load(), before the demux/feeder loop armed the clock, wedged the
        // delayed-rate-change machinery and froze live sessions on the first frame; the arming
        // seekClock picks up lastRate instead (#107).
        // AE#1190 review: not inside a seek window either, where the clock is flushed and about to be
        // re-anchored; the landing arms at `lastRate`. Same guard as the audio host.
        if clockArmed, isPlaying {
            audioOutput?.setRate(newRate)
        }
    }

    var resumeRateForTesting: Float { lastRate }

    /// AE#464: set the audio presentation offset. Positive delivers audio later relative to video.
    ///
    /// Only the stamp changes; nothing is flushed here. The samples already decoded (up to
    /// `AudioLookaheadPolicy.targetLeadSeconds` of them on the decoupled VOD arm) still carry the
    /// previous offset, so a caller that wants the change to be audible now re-anchors at the
    /// playhead afterwards. `AetherEngine.setAudioDelay` does exactly that.
    func setAudioDelay(_ seconds: Double) {
        audioDelaySeconds = seconds
        audioOutput?.setPresentationOffset(seconds: seconds)
    }

    func setResumeRate(_ rate: Float) {
        guard rate != 0 else { return }
        lastRate = rate
    }

    /// Reads the index's video keyframes for `SWKeyframeSnap` off the main actor and keeps them for the
    /// next seek. Never read at the seek itself: `indexedKeyframes` takes the demuxer's access lock,
    /// which a slow remote read holds (#254). Matroska reads its Cues only when the demuxer
    /// repositions, so the list is read after the load's own reposition and again after every landing;
    /// until then the packet cache's retained keyframes are the ones a seek can snap to
    /// (`SWKeyframeSnap.candidates`).
    private func refreshSnapKeyframes() {
        guard snapsSeeksToKeyframes, let dem = demuxer else { return }
        let streamIndex = videoStreamIndex
        let timeBase = videoTimeBaseSeconds
        Task { [weak self] in
            let keys = await BlockingWork.detached(priority: .utility) {
                dem.indexedKeyframes(streamIndex: streamIndex).map { Double($0) * timeBase }.sorted()
            }.value
            guard let self, self.demuxer === dem else { return }
            if keys.count != self.snapKeyframeSeconds.count {
                EngineLog.emit("[SWHost] keyframe-snapped seeks: \(keys.count) indexed keyframes",
                               category: .swPlayback)
            }
            self.snapKeyframeSeconds = keys
        }
    }

    /// Where a seek to `seconds` (session axis) lands for `SWKeyframeSnap`, nil to keep it exact. Asked
    /// by the engine before it notes the subtitle harvest anchor and publishes the landing, so both
    /// describe the keyframe the pump restarts from rather than the requested position.
    func keyframeLanding(forSession seconds: Double) -> Double? {
        guard snapsSeeksToKeyframes, !isLive else { return nil }
        let sourceSeconds = SWClockAnchorPolicy.sourceSeconds(forSession: seconds, sessionZeroSeconds: clockSessionZero)
        guard let snapped = SWKeyframeSnap.snappedSeconds(
            target: sourceSeconds, current: sourceClockSeconds,
            keyframes: SWKeyframeSnap.candidates(retained: vodPacketReadAhead?.retainedKeyframeSeconds ?? [],
                                                 indexed: snapKeyframeSeconds)) else { return nil }
        EngineLog.emit("[SWHost] seek snapped to keyframe target_s=\(String(format: "%.3f", sourceSeconds)) "
                       + "keyframe_s=\(String(format: "%.3f", snapped))", category: .swPlayback)
        return seconds + snapped - sourceSeconds
    }

    /// Empties the decoders, the picture stage and the audio renderer for a seek. Each step can wait: for
    /// the decode in progress, for frames on the GPU, for the system's audio queue (about 50 ms on a Mac).
    nonisolated private static func flushForSeek(
        videoDecoder: any VideoDecodingPipeline, framePipeline: PipelinedFrameStage?,
        audioDecoder: (any SoftwareAudioProducing)?, audioOutput: AudioOutput?,
        isSuperseded: () -> Bool = { false }
    ) {
        guard !isSuperseded() else { return }
        videoDecoder.flush()
        framePipeline?.settle()
        audioDecoder?.flush()
        guard !isSuperseded() else { return }
        audioOutput?.flush()
    }

    /// Waits for a seek's flush that is still running, before the decoder is flushed, rebuilt or closed here.
    private func joinSeekFlush() {
        flushQueue.sync {}
    }

    /// #254: the demuxer reposition is awaited off the main actor. It used to run inline here, and
    /// because `Demuxer.readPacket` holds the access lock across the whole `av_read_frame`, a seek
    /// issued while the demux loop sat in a slow remote read parked the main thread for the length of
    /// that read (App Hangs of 4.4 s and 5.2 s in the field on a WAN source). The flushes in front of it
    /// are awaited the same way, except on a DVR session, whose feeder does not stop for the seek window.
    @discardableResult
    func seek(to seconds: Double) async -> Demuxer.RepositionOutcome {
        let entered = DispatchTime.now().uptimeNanoseconds
        guard !stopRequested else { return .superseded }
        guard failure == nil, let dem = demuxer else { return .stalled }
        // Stop loop + bump generation to invalidate in-flight packets. Captured right after, so the
        // reposition can tell on `seekQueue` whether a newer seek has already taken over.
        bumpSeekGeneration()
        let generation = seekGeneration
        residentRangePublication.invalidate()
        didReachEnd = false
        endOfMediaOwedOnPlay = nil
        didParkClockAtEnd = false
        didEmitParkedDiag = false
        let packetSource = vodPacketReadAhead
        // #107 round 2: `seconds` is the SESSION axis. The demuxer, the packet
        // store, the decoder's skip threshold and the synchronizer clock all
        // speak the source's own timestamps, so the target is carried back over
        // before it reaches any of them, the same conversion `liveScrubStill`
        // already makes with `sessionStartPts`. For a zero-based source the two
        // axes coincide and this is the identity, which is why the omission only
        // ever showed on a mid-stream-joined one.
        let sourceSeconds = SWClockAnchorPolicy.sourceSeconds(
            forSession: seconds,
            sessionZeroSeconds: clockSessionZero
        )
        let cacheGeneration = packetSource?.beginSeek(to: sourceSeconds)
        // #292: inside another seek's window `isPlaying` is that seek's parked flag, not the transport's
        // intent. Inherit what it captured, and hand the same value on to whoever supersedes this one.
        let wasPlaying = SeekResumeIntent.resolve(isPlaying: isPlaying,
                                                  seekInFlight: seekInFlight,
                                                  inFlightIntent: inFlightSeekResumeIntent)
        inFlightSeekResumeIntent = wasPlaying
        isPlaying = false

        #if DualLayerDolbyVision
        // The dual-layer decoder's deadline rule reads this clock, and `seekClock` below moves it after
        // this flush. That is safe only because the demux loop resumes after `noteSeekSettled`, past the
        // `seekClock` call: until then no post-seek frame reaches the decoder to be judged against the
        // pre-seek clock. Keep that order if either step moves. (The clock sample is not atomic either,
        // see where `setRenderClock` is called; a skewed sample corrects itself within one sweep.)
        #endif
        let rewindRing = isLive ? dvrRing : nil
        if rewindRing != nil {
            Self.flushForSeek(videoDecoder: videoDecoder, framePipeline: framePipeline,
                              audioDecoder: audioDecoder, audioOutput: audioOutput)
        } else {
            // Publish the target and hold it across the awaits, so the scrub clock snaps the way the native
            // path's optimistic publish does instead of drifting on the stale synchronizer anchor.
            currentTime = seconds
            seekInFlight = true

            let (decoder, pipeline, audio, output) = (videoDecoder, framePipeline, audioDecoder, audioOutput)
            let suspended = DispatchTime.now().uptimeNanoseconds
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                flushQueue.async { [weak self] in
                    Self.flushForSeek(videoDecoder: decoder, framePipeline: pipeline,
                                      audioDecoder: audio, audioOutput: output) {
                        self?.seekGeneration != generation || (self?.stopRequested ?? true)
                    }
                    continuation.resume()
                }
            }
            guard seekGeneration == generation, !stopRequested else { return .superseded }
            let resumed = DispatchTime.now().uptimeNanoseconds
            EngineLog.emit(
                "[SWHost] seek: main actor held \(String(format: "%.1f", Double(suspended - entered) / 1e6)) ms, "
                + "flushes took \(String(format: "%.1f", Double(resumed - suspended) / 1e6)) ms off it",
                category: .swPlayback)
        }
        onA53CaptionsRepositioned?()
        // Hold the last frame through the seek (don't blank the display) so the viewer sees the previous
        // frame until the post-seek frame decodes, instead of a black flash (issue #90). Stop/teardown and
        // background-return still clear via the default.
        renderer.flush(removingDisplayedImage: false)
        // AE#479: the flush just emptied the queue the diag marker describes, and the pump learns of
        // this seek only at its next iteration, which a paused landing reaches only for the landed
        // frame (AE#1023) and otherwise not until play().
        demuxDiag.audioFlushed(generation: generation)
        keyframeLedger.reset()

        // Live source is forward-only; DVR rewind reseeds decoders from the ring without touching the live demuxer's read position.
        if let rewindRing {
            await seekLiveDVR(to: seconds, ring: rewindRing, wasPlaying: wasPlaying)
            noteSeekSettled(generation)
            return .landed
        }

        // AE#491: armed BEFORE the reposition, not after it. The flushes above emptied both queues,
        // but the reposition is awaited and the decode thread runs under it, so a frame from a
        // packet read before the seek used to meet a renderer with no threshold standing and was
        // taken. It then owns the newest handed-over timestamp, and the first real post-seek frame
        // reports the entire seek distance as one inter-frame interval.
        let targetTime = CMTime(seconds: sourceSeconds, preferredTimescale: 90000)
        videoDecoder.skipUntilPTS = targetTime
        renderer.setSkipThreshold(targetTime)

        var cacheHit = false
        if let packetSource, let cacheGeneration {
            let preparation = await BlockingWork.detached(priority: .userInitiated) {
                try packetSource.prepareSeek(cacheGeneration, to: sourceSeconds)
            }.result
            guard seekGeneration == generation, !stopRequested else { return .superseded }
            switch preparation {
            case .success(let hit):
                cacheHit = hit
                if !hit { residentRanges = [] }
                EngineLog.emit(
                    "[SWHost] packet cache seek generation=\(generation) "
                    + "result=\(hit ? "hit" : "miss") "
                    + "target_s=\(String(format: "%.3f", sourceSeconds)) "
                    + "resident_bytes=\(packetSource.snapshot.residentBytes)",
                    category: .swPlayback
                )
            case .failure(SoftwarePacketReadAhead.ReadError.interrupted),
                 .failure(SoftwarePacketReadAhead.ReadError.closed):
                return .superseded
            case .failure:
                // A corrupt/unreadable retained packet must not be silently skipped or treated as
                // a normal cache miss. Leave playback parked and publish an explicit failure.
                seekInFlight = false
                packetSource.close()
                residentRanges = []
                noteSeekSettled(generation)
                EngineLog.emit("[SWHost] packet cache seek generation=\(generation) result=error",
                               category: .swPlayback)
                failure = PlaybackErrorInfo(kind: .softwarePipelineFailed,
                                            message: "Playback cache could not reposition.")
                return .stalled
            }
        }
        let outcome: Demuxer.RepositionOutcome
        if cacheHit {
            // The decode cursor now points at retained preroll. The source reader remains at its
            // existing frontier; seeking it too would duplicate or skip already retained packets.
            outcome = .landed
        } else {
            // The read in flight is for a position this seek replaced, and its result is already
            // stale. Without the interrupt, a seek made while the previous one was still loading
            // waited on the demuxer's lock until that old position's first bytes arrived.
            dem.interruptParkedPacketRead()
            outcome = await reposition(dem, sourceSeconds, Self.seekBudgetSeconds, seekQueue,
                { [weak self] in
                    self?.seekGeneration != generation || (self?.stopRequested ?? true)
                })
        }
        // A newer seek owns the state from here: it published its own target and clears the hold itself.
        // stop() can also land in the await now that this suspends, and re-arming the clock or flipping
        // isPlaying on a torn-down session would resurrect a loop that has already been told to quit.
        guard seekGeneration == generation, !stopRequested, outcome != .superseded else { return .superseded }
        seekInFlight = false
        EngineLog.emit("[SWReposition] flags=\(outcome == .landed ? 2 : 3)", category: .swPlayback)
        guard outcome == .landed else {
            // No target clock, decoder run or cache producer may follow an undefined read position.
            // Keep the last observed clock; the engine must not finalize this request as a landing.
            isPlaying = false
            pausedByHost = true
            audioOutput?.setPlaybackEnabled(false)
            currentTime = clockSessionZero > 0
                ? max(0, sourceClockSeconds - clockSessionZero) : sourceClockSeconds
            packetSource?.close()
            residentRanges = []
            noteSeekSettled(generation)
            failure = PlaybackErrorInfo(kind: .softwarePipelineFailed,
                                       message: "Playback source could not reposition.")
            return .stalled
        }

        // Re-armed after the landing: a pre-seek frame PAST the target (a backward seek) clears the
        // threshold on its way through, and the generation guard on the decoder callback is what
        // stops it. Both stand, because neither alone covers both seek directions.
        videoDecoder.skipUntilPTS = targetTime
        renderer.setSkipThreshold(targetTime)

        currentTime = seconds

        // #292: the intent is read HERE, not from what this seek captured on entry. `pause()` / `play()`
        // during the reposition rewrite the stash, and a landing that ignored them either overrode the
        // pause (kept playing) or, from the other side, anchored at rate 0 under a running loop.
        if inFlightSeekResumeIntent {
            // Anchor clock at seek target: clock at .zero + PTS=seekTarget would stall rendering for seekTarget seconds (FigVideoQueueRemote -12080).
            audioOutput?.seekClock(to: targetTime, rate: lastRate)
            isPlaying = true
        } else {
            // Paused seek: anchor at target with rate 0 so play() resumes from the seek position (without this, scrubs freeze or drop all samples).
            audioOutput?.seekClock(to: targetTime, rate: 0)
            pausedByHost = true
        }
        holdForLandedFrame(paused: !inFlightSeekResumeIntent)
        // Arm now so the demux loop doesn't re-arm at stale initialClockTime (a pre-first-audio seek snapped back to session start without this).
        clockArmed = true
        // The source stands at the target and the clock is anchored on it: everything the loop
        // reads from here belongs to this position. Closing the window releases the loop.
        noteSeekSettled(generation)
        if let cacheGeneration { packetSource?.endSeek(cacheGeneration, sourceClock: sourceSeconds) }
        refreshSnapKeyframes()
        return outcome
    }

    /// AE#1023: a landing at a stopped clock runs the loops until the frame at the target is in, then
    /// they park again; a landing that plays drops a hold an earlier paused landing left standing, or
    /// the clock would arm at rate 0 under a running transport. Set before the seek window closes,
    /// whose broadcast is what wakes the parked loops.
    private func holdForLandedFrame(paused: Bool) {
        guard paused else {
            _ = takePausedBeforeFirstFrame()
            return
        }
        guard !stopRequested, PausedFirstFrame.holdsAfterPausedLanding(
            loopsStarted: demuxLoopStarted,
            hasVideo: videoStreamIndex >= 0 && !backgroundAudioOnly) else { return }
        pausedBeforeFirstFrame = true
        EngineLog.emit(
            "[SWHost] AE#1023 paused landing: the loops read at a stopped clock until the landed frame presents",
            category: .swPlayback
        )
    }

    /// AE#1153: closes the still decoder while playback goes on, for `releaseScrubPreviewDecoders()`.
    /// The next still builds it again. The close runs on the still queue, so it never frees a codec
    /// context a decode is using. Taking a ticket first makes the stills still queued in front of it
    /// stale, so they bail out instead of decoding pictures nobody will see.
    func releaseStillDecoder() async {
        guard let extractor = stillExtractorSlot.release() else { return }
        _ = stillRequests.next()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            stillQueue.async {
                extractor.close()
                continuation.resume()
            }
        }
    }

    /// AE#595: the extractor, built on the first ask and kept until teardown or until
    /// `releaseStillDecoder()` closes it (AE#1153).
    ///
    /// The stream pointer is re-read from the demuxer rather than held from session start: the
    /// demuxer is assigned once and closed once, both on this actor, so it is valid for exactly as
    /// long as a still can be asked for, and re-reading it means nothing has to outlive teardown.
    private func resolveStillExtractor() -> SoftwareStillExtractor? {
        stillExtractorSlot.resolve {
            guard let dem = demuxer, let stream = dem.stream(at: videoStreamIndex) else {
                EngineLog.emit("[SWHost] #544 still extractor unavailable (no video stream)",
                               category: .swPlayback)
                return nil
            }
            do {
                // #853: a still needs no cadence, and decimate would hold back the first picture until
                // a cycle of five had arrived, so stills keep the plain deinterlacer.
                var stillDeinterlace = deinterlaceConfig
                stillDeinterlace.inverseTelecine = false
                // AE#1230: decomb's frame vote needs a run of frames, so on one still it gives bwdif's
                // picture at twice the cost.
                stillDeinterlace.decomb = false
                let built = try SoftwareStillExtractor(
                    stream: stream,
                    videoStreamIndex: videoStreamIndex,
                    timeBaseSeconds: videoTimeBaseSeconds,
                    deinterlace: stillDeinterlace,
                    x264Build: (videoDecoder as? SoftwareVideoDecoder)?.assumedX264Build)
                // Its absence is the point: a session that never scrubs should never print it,
                // which is the whole of AE#595 stated as an observable. It prints again after a
                // release (AE#1153).
                EngineLog.emit("[SWHost] #595 still extractor built on request",
                               category: .swPlayback)
                return built
            } catch {
                // A session without scrub stills still plays; the preview just stays empty.
                EngineLog.emit("[SWHost] #544 still extractor unavailable (\(error))",
                               category: .swPlayback)
                return nil
            }
        }
    }

    /// Resident preview only; selection and decode run on the existing still queue.
    /// The frozen source/session delta maps actual PTS back through the same axis as seek.
    func scrubPreviewFrame(atSessionSeconds seconds: Double, refined: Bool, maxWidth: Int,
                           isCancelled: @escaping @Sendable () -> Bool) async -> ScrubFrame? {
        guard let extractor = resolveStillExtractor() else { return nil }
        let source = sourceSeconds(forSession: seconds)
        let ring = isLive ? dvrRing : nil
        let cache = isLive ? nil : vodPacketReadAhead
        let requests = stillRequests
        let ticket = requests.next()
        return await withCheckedContinuation { continuation in
            stillQueue.async {
                let cancelled = { isCancelled() || ticket != requests.latest }
                guard !cancelled() else { continuation.resume(returning: nil); return }
                var actual: Double?
                var didRefine = false
                var sourceRange: Range<Double>?
                let reportRange = { (range: Range<Double>) in sourceRange = range }
                let report = { (pts: Double, precise: Bool) in actual = pts; didRefine = precise }
                let image: CGImage?
                if let ring {
                    image = extractor.still(from: ring, targetPts: source, maxWidth: maxWidth,
                        precise: refined, isCancelled: cancelled, reportTime: report, reportRange: reportRange)
                } else if let cache, let run = cache.stillRun(atSeconds: source,
                    maxPackets: 900, maxSpanSeconds: 12, reorderTail: 16, isCancelled: cancelled) {
                    image = extractor.still(from: run, targetPts: source, maxWidth: maxWidth,
                        precise: refined, isCancelled: cancelled, reportTime: report, reportRange: reportRange)
                } else { image = nil }
                guard let image, let actual, actual.isFinite, !cancelled() else {
                    continuation.resume(returning: nil); return
                }
                continuation.resume(returning: ScrubFrame(image: image,
                    actualSeconds: seconds + actual - source, refined: didRefine,
                    validRange: sourceRange.map { (seconds + $0.lowerBound - source)..<(seconds + $0.upperBound - source) }))
            }
        }
    }

    /// #544: a scrub still for the live DVR window, decoded out of the packet ring.
    ///
    /// Takes the session axis, exactly as `seek` does, and converts it with the same `sessionStartPts`
    /// the rewind uses, so the still and the commit can never name two different moments. Runs on its
    /// own queue: the ring is internally locked and safe to read alongside the feeder, but decoding on
    /// the demux or feed loop would make the viewer pay for the preview in dropped packets.
    func liveScrubStill(atSessionSeconds seconds: Double, maxWidth: Int) async -> CGImage? {
        guard isLive, let ring = dvrRing, let extractor = resolveStillExtractor() else { return nil }
        let targetSource = sourceSeconds(forSession: seconds)
        let requests = stillRequests
        let ticket = requests.next()
        return await withCheckedContinuation { continuation in
            stillQueue.async {
                guard ticket == requests.latest else {
                    // Superseded while it waited: decoding it would only push the newer one later.
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(
                    returning: extractor.still(from: ring, targetPts: targetSource, maxWidth: maxWidth))
            }
        }
    }

    /// AE#605: true when this VOD session keeps a packet cache a still can be decoded from. A local
    /// file has none (it is read directly, see the spool's setup), and neither does a session whose
    /// cache could not be built.
    var servesPacketCacheStills: Bool { !isLive && vodPacketReadAhead != nil }

    /// Whether this session's video can become a still in this build. False for a Dolby Vision
    /// Profile 5 / 10.0 stream without the `DolbyVisionStillReshaping` trait, the same verdict
    /// `FrameDecodeContext` gives every still decode of it; set at `load`.
    private(set) var videoYieldsStills = true

    /// AE#605: the VOD twin of `liveScrubStill`, decoded out of the retained packet cache.
    ///
    /// Same queue, same newest-wins ticket and same extractor as the live still, and the same session
    /// axis conversion `seek` uses, so the card and the commit name one moment. The disk read runs on
    /// the still queue too, never on the demux or feed loop.
    func vodScrubStill(atSessionSeconds seconds: Double, maxWidth: Int) async -> CGImage? {
        guard !isLive, let cache = vodPacketReadAhead, let extractor = resolveStillExtractor() else {
            return nil
        }
        let targetSource = sourceSeconds(forSession: seconds)
        let limits = SoftwareStillExtractor.Limits.vod
        let requests = stillRequests
        let ticket = requests.next()
        return await withCheckedContinuation { continuation in
            stillQueue.async {
                guard ticket == requests.latest,
                      let run = cache.stillRun(atSeconds: targetSource,
                                               maxPackets: limits.maxPackets,
                                               maxSpanSeconds: limits.maxSpanSeconds,
                                               reorderTail: limits.reorderTail) else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(
                    returning: extractor.still(from: run, targetPts: targetSource, maxWidth: maxWidth))
            }
        }
    }

    /// Live DVR rewind: reseeds decoder from the ring (source PTS axis; maps via sessionStartPts) without touching the live demuxer. After return, the loop reads new packets forward and plays back to live.
    private func seekLiveDVR(to targetSession: Double, ring: PacketRingBuffer, wasPlaying: Bool) async {
        let targetSource = sourceSeconds(forSession: targetSession)

        let targetTime = CMTime(seconds: targetSource, preferredTimescale: 90000)
        videoDecoder.skipUntilPTS = targetTime
        renderer.setSkipThreshold(targetTime)

        // Anchor clock at target (paused scrubs: rate 0 so resume continues from seek position).
        if wasPlaying {
            audioOutput?.seekClock(to: targetTime, rate: lastRate)
        } else {
            audioOutput?.seekClock(to: targetTime, rate: 0)
            pausedByHost = true
        }
        holdForLandedFrame(paused: !wasPlaying)
        clockArmed = true

        // Reposition cursor to the newest keyframe at or before target. If the target precedes every
        // retained keyframe, fall to the EARLIEST keyframe, not seqBounds.first, which can be a mid-GOP
        // leading entry before the ring's first eviction and would decode as garbage until the next keyframe.
        let seq = ring.seq(forKeyframeAtOrBefore: targetSource)
            ?? ring.firstKeyframeSeq()
            ?? ring.seqBounds.first
        setFeedCursor(seq)
        EngineLog.emit(
            "[SWHost] DVR rewind: targetSession=\(String(format: "%.2f", targetSession)) "
            + "targetSource=\(String(format: "%.2f", targetSource)) -> cursor seq=\(seq)",
            category: .swPlayback
        )

        currentTime = targetSession
        if wasPlaying {
            isPlaying = true
        }
    }

    /// Reconstruct AVPacket from ring entry, convert PTS from seconds back to stream time_base, and route to decoders. Returns true when audio buffers were enqueued (used for feeder clock arming).
    @discardableResult
    nonisolated static func feedRingPacket(
        _ pkt: PacketRingBuffer.Packet,
        videoDecoder: any VideoDecodingPipeline,
        audioDecoder: (any SoftwareAudioProducing)?,
        audioOutput: AudioOutput?,
        videoStreamIndex: Int32,
        audioStreamIndex: Int32,
        videoTimeBaseSeconds: Double,
        audioTimeBaseSeconds: Double,
        audioTapSink: (@Sendable (CMSampleBuffer) -> Void)?,
        audioEpoch: UInt64,
        noteDecodeGeneration: @Sendable () -> Void
    ) -> Bool {
        let tbSec = pkt.isVideo ? videoTimeBaseSeconds : audioTimeBaseSeconds
        guard tbSec > 0, !pkt.bytes.isEmpty else { return false }

        guard let p = trackedPacketAlloc() else { return false }
        var avPkt: UnsafeMutablePointer<AVPacket>? = p
        defer { trackedPacketFree(&avPkt) }

        if av_new_packet(p, Int32(pkt.bytes.count)) < 0 { return false }
        pkt.bytes.withUnsafeBytes { raw in
            if let base = raw.baseAddress, let dst = p.pointee.data {
                memcpy(dst, base, pkt.bytes.count)
            }
        }
        p.pointee.pts = SourceTimestampBounds.roundedTicks(pkt.pts / tbSec) ?? Int64.min
        p.pointee.dts = p.pointee.pts
        p.pointee.flags = pkt.isKeyframe ? AV_PKT_FLAG_KEY : 0
        p.pointee.stream_index = pkt.isVideo ? videoStreamIndex : audioStreamIndex

        if pkt.isVideo {
            noteDecodeGeneration()
            // AE#492: no epoch. This replays from the DVR ring after a reseed, so there is no batch
            // of packets decided on before a flush for one to invalidate.
            videoDecoder.decode(packet: p, epoch: nil)
            return false
        } else if let aDec = audioDecoder, let aOut = audioOutput {
            var enqueued = false
            for buf in aDec.decode(packet: p) {
                // DEC-106 on the DVR path: `audioEpoch` was read before the ring read, so a rewind's flush
                // retires what this packet decodes to. A pre-seek buffer kept at the head of the fresh queue
                // carries a higher stamp than the new clock and mutes audio for the rewind distance.
                guard aOut.enqueue(sampleBuffer: buf, ifEpoch: audioEpoch) else { return enqueued }
                audioTapSink?(buf)   // #95: mirrored behind the accept
                enqueued = true
            }
            return enqueued
        }
        return false
    }

    func stop() {
        let held = stopDetachingDemuxer()
        held?.close()
    }

    func stopDetachingDemuxer() -> Demuxer? {
        demuxer?.markClosed()
        stopRequested = true
        pausedBeforeFirstFrame = false
        isPlaying = false
        isRebuffering = false
        rebufferProgress = nil
        seekInFlight = false
        videoQueueFlushOwed = false
        // A teardown inside a seek's window would otherwise leave it open on this instance.
        noteSeekSettled(seekGeneration)
        timeTimer?.cancel()
        timeTimer = nil
        growingReader = nil
        residentRangePublication.invalidate()
        residentRanges = []
        vodPacketReadAhead?.close()
        vodPacketReadAhead = nil
        directLiveReadAhead?.close()
        directLiveReadAhead = nil
        renderer.subtitleCompositor.reset()

        if let extractor = stillExtractorSlot.reset() {
            // Torn down ON the still queue, so a decode already in flight finishes against a codec
            // context that is still open rather than one freed out from under it.
            stillQueue.async { extractor.close() }
        }
        dvrRing?.close()
        dvrRing = nil
        liveAudioSelection = nil
        liveAlternateAudioStreams = [:]
        liveReferenceAudioStreamIndex = -1
        retentionClaims.forEach { $0.release() }
        retentionClaims.removeAll()
        liveEdgeLock.lock()
        sessionStartPts = .nan
        liveJoinPolicy = SoftwareLiveJoinPolicy()
        newestSourcePts = .nan
        liveEdgeLock.unlock()
        burstCadenceLock.withLock { burstCadence = LiveBurstCadenceMeter() }
        recordedContinuous = false

        if let aOut = audioOutput {
            aOut.stop()
            aOut.detachVideoLayer(renderer.displayLayer)
        }
        audioOutput = nil
        audioDecoder?.close()
        audioDecoder = nil
        joinSeekFlush()
        videoDecoder.close()
        settleFramePipeline()
        renderer.flush()
        let heldDemuxer = demuxer
        demuxer = nil

        isReady = false
        // #315: the session's picture goes with the session. `flush()` above already removed it.
        disarmReadyForDisplayObserver()
        isVideoReadyForDisplay = false
        return heldDemuxer
    }

    /// #660: held here, not only on the output, because the engine sets it before `load()` builds one.
    var volume: Float = 1.0 {
        didSet { audioOutput?.volume = volume }
    }

    // MARK: - Demux loop

    /// Capture dependencies as locals so the demux loop runs off-main without re-entering the actor.
    private func startDemuxLoop() {
        guard let dem = demuxer else { return }
        let vDec = videoDecoder
        let frames = framePipeline
        let vIdx = videoStreamIndex
        let aDec = audioDecoder
        let aOut = audioOutput
        let aIdx = audioStreamIndex
        let rndr = renderer
        let condition = transport.condition
        let initialClock = initialClockTime
        // Read at arm time, not captured: a host setRate between load and arming must reach
        // the anchor (the eager synchronizer call it replaced is gated on clockArmed, #107).
        let currentRate: @Sendable () -> Float = { [weak self] in
            guard let self else { return 1.0 }
            return PausedFirstFrame.armingRate(lastRate: self.lastRate,
                                               pausedBeforeFirstFrame: self.pausedBeforeFirstFrame)
        }
        let ring = dvrRing
        let vTbSec = videoTimeBaseSeconds
        let aTbSec = audioTimeBaseSeconds
        let liveSession = isLive
        // Pump-thread side of `isRebuffering`: hops to the main actor and writes only on a change.
        let noteRebuffering: @Sendable (Bool) -> Void = { [weak self] rebuffering in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // The flag first: the engine's phase leaves `.rebuffering` on it, so clearing the reading
                // after it never shows a rebuffer without one.
                if self.isRebuffering != rebuffering { self.isRebuffering = rebuffering }
                if !rebuffering { self.rebufferProgress = nil }
            }
        }
        // AE#1168: a reading, and with the hold's first and last one the flag change, in ONE hop, so the
        // flag and its reading cannot land in the wrong order. The first reading is in place before the
        // flag rises; the granting one is shown before the flag falls and cleared right after. A reading
        // without a flag change lands only during a hold, so a late one cannot outlive it.
        let noteRebufferProgress: @Sendable (RebufferProgress, Bool?) -> Void = { [weak self] progress, flag in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch flag {
                case true?:
                    self.rebufferProgress = progress
                    if !self.isRebuffering { self.isRebuffering = true }
                case false?:
                    if self.isRebuffering {
                        self.rebufferProgress = progress
                        self.isRebuffering = false
                    }
                    self.rebufferProgress = nil
                case nil:
                    guard self.isRebuffering, self.rebufferProgress != progress else { return }
                    self.rebufferProgress = progress
                }
            }
        }
        // The feeder's resume re-placement, handed to the engine on the session axis: the engine's
        // own live seek carries it through the tickets, the subtitle anchor and the clock like any
        // other. The feeder states the target on the source axis; the mapping is `sourceSeconds
        // (forSession:)` inverted, under the same lock.
        // Carries the seek generation it was decided under: a seek that lands in between is the
        // viewer's choice of position, and a catch-up decided before it must not undo it.
        let noteLiveResumeCatchUp: @Sendable (Double, UInt64) -> Void = { [weak self] targetPts, generation in
            Task { @MainActor [weak self] in
                guard let self, !self.stopRequested, self.seekGeneration == generation,
                      let target = self.liveSessionSeconds(forSource: targetPts) else { return }
                self.liveResumeCatchUp.send(target)
            }
        }
        let noteEdge: @Sendable (Double) -> Void = { [weak self] ptsSec in
            guard let self, ptsSec.isFinite else { return }
            self.liveEdgeLock.lock()
            if self.sessionStartPts.isNaN { self.sessionStartPts = ptsSec }
            if self.newestSourcePts.isNaN || ptsSec > self.newestSourcePts {
                self.newestSourcePts = ptsSec
            }
            self.liveEdgeLock.unlock()
        }
        // Sodalite#104 round 4: the LOOPS' flag, which also runs them under a pause that arrived before
        // the first frame. The transport's own flag stays `isPlaying`.
        let getIsPlaying: @Sendable () -> Bool = { [weak self] in
            guard let self else { return false }
            return PausedFirstFrame.loopsMayRun(isPlaying: self.isPlaying,
                                                pausedBeforeFirstFrame: self.pausedBeforeFirstFrame)
        }
        let getStopRequested: @Sendable () -> Bool = { [weak self] in self?.stopRequested ?? true }
        // #95: resolved per packet so a tap installed mid-session is picked up by running loops.
        let getAudioTapSink: @Sendable () -> ((@Sendable (CMSampleBuffer) -> Void)?) = { [weak self] in
            self?.audioTapSink
        }
        // #112 rework: same late-install resolution for the subtitle tap.
        let getSubtitleTapSink: @Sendable () -> ((@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational, Bool) -> Void)?) = { [weak self] in
            self?.subtitleTapSink
        }
        let playedMediaLedger = playedMediaLedger
        // AE#1257: the lookback starts with the read loops, once the demuxer knows its streams. A
        // new loop (a reopen) starts a new ring; the old one would hold another source's axis.
        let recordingFoldAxis = recordingFoldAxis
        recordingFoldAxis.reset()
        if isLive, recordingLookbackSeconds > 0 {
            self.recordingTap.enableLookback(seconds: recordingLookbackSeconds,
                                             descriptors: recordingStreamDescriptors())
        }
        // AE#560: both read loops hand every source packet to this before any branching.
        let recordingTap: @Sendable (UnsafeMutablePointer<AVPacket>) -> Void = { [weak self] pkt in
            self?.tapForRecording(pkt)
        }
        let subIndices = subtitleStreamIndices
        let subTimeBases = subtitleStreamTimeBases
        let subSplitSetIndices = splitDisplaySetSubtitleStreamIndices
        let onErrorForGeneration: @Sendable (String, UInt64, PlaybackErrorKind?) -> Void = { [weak self] msg, generation, kind in
            Task { @MainActor [weak self] in
                guard let self, self.admitsRead(generation: generation) else { return }
                // A live session keeps liveSourceUnavailable, which is what a host retunes on.
                self.failure = PlaybackErrorInfo(
                    kind: liveSession ? .liveSourceUnavailable : (kind ?? .softwarePipelineFailed), message: msg)
            }
        }
        let onEndForGeneration: @Sendable (UInt64) -> Void = { [weak self] generation in
            Task { @MainActor [weak self] in
                guard let self, self.admitsRead(generation: generation) else { return }
                // Only current EOF may mark the diagnostic source exhausted or stop playback.
                // A queued pre-seek EOF task must not end a freshly positioned generation.
                if Self.liveEndIsSeam(isLive: liveSession, sourceEndedAtSeam: self.liveSourceEndedAtSeam?() ?? false) {
                    EngineLog.emit("[SWHost] live source ended at a changed fMP4 init section: asking the host to retune, "
                                   + "not ending the session", category: .swPlayback)
                    self.onLiveSourceSeam?()
                    return
                }
                self.demuxDiag.markSourceExhausted()
                if PausedFirstFrame.endOfMediaWaitsForPlay(transportPlaying: self.isPlaying,
                                                           pausedByHost: self.pausedByHost) {
                    self.endOfMediaOwedOnPlay = generation
                    EngineLog.emit("[SWHost] AE#1024 end of file under a pause: the session ends once play() runs the clock there",
                                   category: .swPlayback)
                    return
                }
                self.finishAtEndOfMedia()
            }
        }
        let onError: @Sendable (String) -> Void = { [weak self] message in
            guard let self else { return }
            onErrorForGeneration(message, self.seekGeneration, nil)
        }
        let onEnd: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            onEndForGeneration(self.seekGeneration)
        }

        // Live + DVR ring: reader/feeder split; live-only and VOD use the combined loop below.
        let getClockArmed: @Sendable () -> Bool = { [weak self] in
            self?.clockArmed ?? true
        }
        let setClockArmed = makeClockArmCallback(audioOutput: aOut)
        let getSeekGeneration: @Sendable () -> UInt64 = { [weak self] in
            self?.seekGeneration ?? 0
        }
        let admitsRead: @Sendable (UInt64) -> Bool = { [weak self] generation in
            self?.admitsRead(generation: generation) ?? false
        }
        let getSeekWindowOpen: @Sendable () -> Bool = { [weak self] in
            self?.seekWindowOpen ?? false
        }
        let noteVideoFed: @Sendable (UInt64, Double?) -> Void = { [weak self] gen, pts in
            self?.noteVideoFed(generation: gen, pts: pts)
        }
        let noteDecodeGeneration: @Sendable () -> Void = { [weak self] in
            guard let self else { return }
            self.decodeGeneration = self.seekGeneration
        }
        let getBackgroundAudioOnly: @Sendable () -> Bool = { [weak self] in
            self?.backgroundAudioOnly ?? false
        }
        // #107: the demux loop reports the resolved session-zero offset when it re-anchors
        // the clock at a first-sample PTS far past the anchor (mid-stream-joined source).
        let zeroOfTheLoad = clockSessionZero
        let isReadByPlaylistTime = !isLive && dem.timeSeekableReader != nil
        let originIsKnown = dem.removedPlaylistOrigin != nil
        let onClockAnchored: @Sendable (Double) -> Void = { [weak self] resolved in
            let zero = SWClockAnchorPolicy.zeroAfterAnchoring(
                loadZero: zeroOfTheLoad, resolvedZero: resolved, isReadByPlaylistTime: isReadByPlaylistTime,
                originIsKnown: originIsKnown)
            self?.clockSessionZero = zero
            self?.onClockSessionZero?(zero)
        }

        let replayContext = liveReplayContext
        replayContext.chosenAudioStream = aIdx
        let audioPresence = followsAbsentAudio ? liveAudioPresence : nil
        if liveSession, let ring {
            let alternateAudio = Self.alternateAudioStreams(of: dem, reference: aIdx)
            let audioSelection = LiveAudioSelection(streamIndex: aIdx, decoder: aDec, timeBaseSeconds: aTbSec)
            liveAudioSelection = audioSelection
            liveAlternateAudioStreams = alternateAudio
            liveReferenceAudioStreamIndex = aIdx
            if !alternateAudio.isEmpty {
                EngineLog.emit(
                    "[SWHost] AE#1100 live ring also stores audio streams \(alternateAudio.keys.sorted()) "
                    + "beside stream \(aIdx), so an audio pick switches in place without reopening the source",
                    category: .swPlayback)
            }
            let getFeederPlaying: @Sendable () -> Bool = { [weak self] in
                guard let self else { return false }
                return !self.dvrRecoveryPending && !self.seekWindowOpen && getIsPlaying()
            }
            let readCursor: @Sendable () -> Int = { [weak self] in
                self?.readFeedCursor() ?? 0
            }
            let advanceCursor: @Sendable (Int) -> Void = { [weak self] old in
                self?.advanceFeedCursor(from: old)
            }
            let recoverCursor: @Sendable (Int) -> Void = { [weak self] old in
                self?.recoverEvictedFeedCursor(from: old, ring: ring)
            }
            // Where the live join starts, once the connect burst has landed (see the policy). Nil
            // while it is still landing; the feeder asks again a moment later.
            let liveJoinPlacement: @Sendable () -> SoftwareLiveJoinPolicy.Decision? = { [weak self] in
                guard let self else { return .fromStart }
                // Read before the newest media. Once true, everything the join will hand over is in the ring;
                // read after it, the reader could store its last packets and park between the two.
                let burstLanded = self.liveJoinBurstLanded?() ?? false
                self.liveEdgeLock.lock()
                defer { self.liveEdgeLock.unlock() }
                guard self.sessionStartPts.isFinite, self.newestSourcePts.isFinite else { return nil }
                let holdback = self.liveHoldback
                // A source with no unit yet (nothing remembered, no gap measured, no ingest segments)
                // starts deep when it is not flowing once its connect burst has landed.
                let burstLead: Double? = self.handlesBursts && self.liveDeliveryUnit == nil
                    && holdback.deliveryUnitSeconds == nil && self.liveCadenceVerdictAtLoad == nil
                    ? SoftwareLiveHoldback(deliveryUnitSeconds: SoftwareLiveHoldback.assumedBurstUnitSeconds,
                                           edgeCushionSeconds: self.liveEdgeCushionSeconds).joinLeadSeconds
                    : nil
                let decision = self.liveJoinPolicy.observe(firstPts: self.sessionStartPts,
                                                           newestPts: self.newestSourcePts,
                                                           at: ProcessInfo.processInfo.systemUptime,
                                                           leadSeconds: holdback.joinLeadSeconds,
                                                           minimumSpanSeconds: holdback.edgeCushionSeconds,
                                                           burstLeadSeconds: burstLead,
                                                           burstLanded: burstLanded)
                if decision != nil, self.liveJoinPolicy.detectedBursts {
                    self.burstCadenceLock.withLock {
                        self.burstCadence.assume(unitSeconds: SoftwareLiveHoldback.assumedBurstUnitSeconds)
                    }
                    EngineLog.emit("[SWHost] live source stopped flowing once its connect burst landed: "
                                   + "taken as bursting, the join starts \(String(format: "%.1f", burstLead ?? 0))s back",
                                   category: .swPlayback)
                }
                return decision
            }
            let liveHoldback: @Sendable () -> SoftwareLiveHoldback = { [weak self] in
                self?.liveHoldback ?? .continuous
            }
            let newestSourcePts: @Sendable () -> Double = { [weak self] in
                guard let self else { return .nan }
                self.liveEdgeLock.lock()
                defer { self.liveEdgeLock.unlock() }
                return self.newestSourcePts
            }
            let placeCursor: @Sendable (Int, UInt64) -> Bool = { [weak self] seq, generation in
                self?.placeFeedCursor(seq, ifGeneration: generation) ?? false
            }
            let setSourceEnded: @Sendable () -> Void = { [weak self] in
                self?.sourceEnded = true
            }
            let getSourceEnded: @Sendable () -> Bool = { [weak self] in
                self?.sourceEnded ?? true
            }
            // Shared headroom predicate for both the ring reader and the feeder's audio underrun check
            // so they cannot disagree. Off before join finishes (connect bursts drain freely), while
            // paused (timeshift keeps advancing the live edge), and while backgroundAudioOnly is active.
            let isRingAtHeadroom: @Sendable () -> Bool = { [weak self] in
                self?.isRingAtBufferHeadroom(ring) ?? false
            }
            let markLiveJoinDone: @Sendable () -> Void = { [weak self] in
                self?.markLiveJoinCompleted()
            }
            demuxQueue.async {
                Self.runLiveReaderLoop(
                    demuxer: dem,
                    videoStreamIndex: vIdx,
                    audioStreamIndex: aIdx,
                    condition: condition,
                    ring: ring,
                    videoTimeBaseSeconds: vTbSec,
                    audioTimeBaseSeconds: aTbSec,
                    alternateAudioStreams: alternateAudio,
                    audioPresence: audioPresence,
                    onAudioProgram: { [weak self] in
                        Task { @MainActor [weak self] in self?.startLiveAudioCheck() }
                    },
                    onLateAudioStream: { [weak self] stream, timeBase in
                        Task { @MainActor [weak self] in
                            self?.handleLateLiveAudioStream(stream, timeBaseSeconds: timeBase)
                        }
                    },
                    noteEdge: noteEdge,
                    noteArrival: { [weak self] pts in self?.noteRingArrival(pts: pts) },
                    noteReaderHeld: { [weak self] in self?.noteRingReaderHeld() },
                    readerMayAdvance: { [weak self] in
                        guard let self else { return false }
                        return !self.dvrRecoveryPending && !self.seekWindowOpen
                    },
                    shouldHoldForBuffer: isRingAtHeadroom,
                    stopRequested: getStopRequested,
                    onError: onError,
                    onSourceEnded: setSourceEnded,
                    subtitleStreamIndices: subIndices,
                    subtitleTimeBases: subTimeBases,
                    splitDisplaySetSubtitleStreamIndices: subSplitSetIndices,
                    subtitleTapSink: getSubtitleTapSink,
                    recordingTap: recordingTap,
                    recordingFoldAxis: recordingFoldAxis,
                    playedMedia: playedMediaLedger,
                    replayContext: replayContext
                )
            }
            let lookahead = audioLookahead
            feedQueue.async {
                Self.runLiveFeederLoop(
                    videoDecoder: vDec,
                    framePipeline: frames,
                    audioSelection: audioSelection,
                    audioOutput: aOut,
                    videoStreamIndex: vIdx,
                    renderer: rndr,
                    condition: condition,
                    ring: ring,
                    audioLookahead: lookahead,
                    videoTimeBaseSeconds: vTbSec,
                    readCursor: readCursor,
                    advanceCursor: advanceCursor,
                    recoverCursor: recoverCursor,
                    liveJoinPlacement: liveJoinPlacement,
                    liveHoldback: liveHoldback,
                    newestSourcePts: newestSourcePts,
                    placeCursor: placeCursor,
                    markLiveJoinDone: markLiveJoinDone,
                    seekGeneration: getSeekGeneration,
                    currentRate: currentRate,
                    isPlaying: getFeederPlaying,
                    stopRequested: getStopRequested,
                    sourceEnded: getSourceEnded,
                    isRingAtHeadroom: isRingAtHeadroom,
                    clockArmed: getClockArmed,
                    markClockArmed: setClockArmed,
                    onEnd: onEnd,
                    audioTapSink: getAudioTapSink,
                    noteDecodeGeneration: noteDecodeGeneration,
                    noteRebuffering: noteRebuffering,
                    noteRebufferProgress: noteRebufferProgress,
                    noteLiveResumeCatchUp: noteLiveResumeCatchUp
                )
            }
            return
        }

        let diag = demuxDiag
        let keyframeLedger = keyframeLedger
        let directLiveSource = directLiveReadAhead
        let liveStartLeadSeconds = AudioLookaheadPolicy.liveStartLead(liveStartAudioLeadSeconds)
        let readGateBudget = SoftwareReadGateBudget(
            audioReadLeadSeconds: dem.dashInterleaveLeadSeconds,
            videoSubsegmentSeconds: dem.dashVideoSubsegmentSeconds,
            frameRate: dem.stream(at: vIdx).flatMap { AetherEngine.detectFrameRate(stream: $0) })
        if readGateBudget != .ordinary {
            EngineLog.emit(
                "[SWHost] AE#1079 read gate sized to the DASH interleave: audio lead "
                + String(format: "%.1f", readGateBudget.audioLeadSeconds)
                + " s, parked video cap \(readGateBudget.parkedVideoCap)",
                category: .swPlayback)
        }
        let readAhead = directLiveSource?.packets ?? vodPacketReadAhead
        var directAudioSelection: LiveAudioSelection?
        var directAlternateAudio: [Int32: Double] = [:]
        if liveSession, directLiveSource != nil, aDec != nil {
            directAlternateAudio = Self.alternateAudioStreams(of: dem, reference: aIdx)
            // Also with a single track: the source can add another one later.
            let selection = LiveAudioSelection(streamIndex: aIdx, decoder: aDec, timeBaseSeconds: aTbSec)
            directAudioSelection = selection
            liveAudioSelection = selection
            liveAlternateAudioStreams = directAlternateAudio
            liveReferenceAudioStreamIndex = aIdx
            if !directAlternateAudio.isEmpty {
                EngineLog.emit(
                    "[SWHost] live read loop keeps the recent past of audio streams "
                    + "\(directAlternateAudio.keys.sorted()) beside stream \(aIdx), so an audio pick switches in place "
                    + "without a ring", category: .swPlayback)
            }
        }
        let audioSelectionForLoop = directAudioSelection
        let alternateAudioForLoop = directAlternateAudio
        demuxQueue.async {
            Self.runDemuxLoop(
                demuxer: dem,
                readAhead: readAhead,
                directLiveSource: directLiveSource,
                liveStartLeadSeconds: liveStartLeadSeconds,
                videoDecoder: vDec,
                framePipeline: frames,
                videoStreamIndex: vIdx,
                audioDecoder: aDec,
                audioOutput: aOut,
                audioStreamIndex: aIdx,
                renderer: rndr,
                condition: condition,
                initialClockTime: initialClock,
                currentRate: currentRate,
                diag: diag,
                ring: ring,
                videoTimeBaseSeconds: vTbSec,
                audioTimeBaseSeconds: aTbSec,
                isLive: liveSession,
                foldTimeline: Self.shouldFoldTimeline(
                    isLive: liveSession, sourceSeekable: dem.isSourceSeekable),
                noteEdge: noteEdge,
                isPlaying: getIsPlaying,
                stopRequested: getStopRequested,
                clockArmed: getClockArmed,
                markClockArmed: setClockArmed,
                onClockAnchored: onClockAnchored,
                seekGeneration: getSeekGeneration,
                admitsRead: admitsRead,
                seekWindowOpen: getSeekWindowOpen,
                noteVideoFed: noteVideoFed,
                noteDecodeGeneration: noteDecodeGeneration,
                backgroundAudioOnly: getBackgroundAudioOnly,
                onError: onErrorForGeneration,
                onEnd: onEndForGeneration,
                audioTapSink: getAudioTapSink,
                readGateBudget: readGateBudget,
                subtitleStreamIndices: subIndices,
                subtitleTimeBases: subTimeBases,
                splitDisplaySetSubtitleStreamIndices: subSplitSetIndices,
                subtitleTapSink: getSubtitleTapSink,
                recordingTap: recordingTap,
                recordingFoldAxis: recordingFoldAxis,
                playedMedia: playedMediaLedger,
                keyframeLedger: keyframeLedger,
                noteRebuffering: noteRebuffering,
                noteRebufferProgress: noteRebufferProgress,
                audioSelection: audioSelectionForLoop,
                alternateAudioStreams: alternateAudioForLoop,
                audioPresence: audioPresence,
                onAudioProgram: { [weak self] in
                    Task { @MainActor [weak self] in self?.startLiveAudioCheck() }
                },
                onLateAudioStream: { [weak self] stream, timeBase in
                    Task { @MainActor [weak self] in
                        self?.handleLateLiveAudioStream(stream, timeBaseSeconds: timeBase)
                    }
                },
                replayContext: replayContext
            )
        }
    }

    nonisolated static func alternateAudioStreams(of dem: Demuxer, reference: Int32) -> [Int32: Double] {
        LiveAudioSelection.alternateStreams(
            audioTracks: dem.audioTrackInfos().compactMap { info in
                let index = Int32(info.id)
                guard let tb = dem.stream(at: index)?.pointee.time_base, tb.den > 0 else { return nil }
                return (index, Double(tb.num) / Double(tb.den))
            },
            reference: reference)
    }

    /// The time base of an audio stream the source added after the open, in seconds. Nil for any other
    /// stream. It is on its way into `kept`, so this answers once per stream and says so in the log.
    ///
    /// `stream(at:)` and not `isAudioStream`: that one waits for the demuxer, which the read-ahead holds
    /// through every pause of the source.
    nonisolated static func lateAudioTimeBase(
        of streamIndex: Int32, played: Int32, videoStreamIndex: Int32, kept: [Int32: Double], demuxer: Demuxer
    ) -> Double? {
        guard played >= 0, streamIndex != played, streamIndex != videoStreamIndex, kept[streamIndex] == nil,
              let stream = demuxer.stream(at: streamIndex), let codecpar = stream.pointee.codecpar,
              codecpar.pointee.codec_type == AVMEDIA_TYPE_AUDIO, codecpar.pointee.codec_id != AV_CODEC_ID_NONE,
              stream.pointee.time_base.num > 0, stream.pointee.time_base.den > 0 else { return nil }
        EngineLog.emit("[SWHost] the live source added audio stream \(streamIndex) after the open; keeping it "
                       + "beside the played one", category: .swPlayback)
        return Double(stream.pointee.time_base.num) / Double(stream.pointee.time_base.den)
    }

    // MARK: - Live reader loop (DVR sessions)

    /// Source -> ring (runs regardless of play/pause). Discontinuity reconciliation before ring append so the ring carries one continuous timeline.
    nonisolated static func runLiveReaderLoop(
        demuxer: Demuxer,
        videoStreamIndex: Int32,
        audioStreamIndex: Int32,
        condition: NSCondition,
        ring: PacketRingBuffer,
        videoTimeBaseSeconds: Double,
        audioTimeBaseSeconds: Double,
        alternateAudioStreams: [Int32: Double] = [:],
        audioPresence: LiveAudioPresence? = nil,
        onAudioProgram: @Sendable () -> Void = {},
        onLateAudioStream: @Sendable (Int32, Double) -> Void = { _, _ in },
        noteEdge: @Sendable (Double) -> Void,
        noteArrival: @Sendable (Double) -> Void = { _ in },
        noteReaderHeld: @Sendable () -> Void = {},
        readerMayAdvance: @Sendable () -> Bool = { true },
        shouldHoldForBuffer: @Sendable () -> Bool = { false },
        stopRequested: @Sendable () -> Bool,
        onError: @Sendable (String) -> Void,
        onSourceEnded: @Sendable () -> Void,
        subtitleStreamIndices: Set<Int32> = [],
        subtitleTimeBases: [Int32: AVRational] = [:],
        splitDisplaySetSubtitleStreamIndices: Set<Int32> = [],
        subtitleTapSink: @Sendable () -> ((@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational, Bool) -> Void)?) = { nil },
        recordingTap: @escaping @Sendable (UnsafeMutablePointer<AVPacket>) -> Void = { _ in },
        recordingFoldAxis: LiveFoldAxis? = nil,
        playedMedia: PlayedMediaLedger? = nil,
        replayContext: LiveReplayContext = LiveReplayContext()
    ) {
        var timelineFold = LiveTimelineFold(foldsShortForwardJumps: true)
        var storedTrackOffsets: [Int32: Double] = [:]
        var alternateAudioStreams = alternateAudioStreams
        var lateTimes = LateAudioTimestamps()
        var alternateFolds = LiveAlternateFolds(streams: Array(alternateAudioStreams.keys))
        var loggedSeamCount = 0
        var lastSeenExtradata: Data? = nil
        let replayReader = LiveReplayPacketReader(videoIndex: videoStreamIndex, audioIndex: audioStreamIndex,
            videoTimeBase: videoTimeBaseSeconds, audioTimeBase: audioTimeBaseSeconds,
            reconnectedAt: { demuxer.liveConnectionReplacedAt }, context: replayContext,
            announcedClockRestarts: { demuxer.announcedClockRestarts })

        /// Holds until both reader admission (no DVR recovery or seek window) and ring headroom
        /// permit advancing, re-checking both predicates in one loop so a wake from one cannot
        /// bypass the other.
        func awaitReaderAdvanceAndHeadroom() -> Bool {
            condition.lock()
            var notified = false
            while !stopRequested(), (!readerMayAdvance() || shouldHoldForBuffer()) {
                if !notified {
                    notified = true
                    condition.unlock()
                    // Notify on entry so observers see the hold immediately and cadence measurement
                    // drops the in-progress interval for any engine-imposed wait (DVR recovery,
                    // seek window, or ring headroom) even while the reader stays parked.
                    noteReaderHeld()
                    condition.lock()
                    continue
                }
                _ = condition.wait(until: Date(timeIntervalSinceNow: LiveReadPacer.pollIntervalSeconds))
            }
            condition.unlock()
            return !stopRequested()
        }

        defer {
            condition.lock()
            condition.broadcast()
            condition.unlock()
        }

        func readerIteration() -> Bool {
            let packet: UnsafeMutablePointer<AVPacket>?
            do {
                guard awaitReaderAdvanceAndHeadroom() else { return false }
                packet = try replayReader.read(isCurrent: { !stopRequested() }) { try demuxer.readPacket() }
            } catch {
                // Audit SEG-104: a stop closes the demuxer, which aborts a parked read. That is the
                // stop arriving, not a lost source.
                if stopRequested() { return false }
                EngineLog.emit("[SWHost] live reader read failed: \(error)", category: .swPlayback)
                onError("Playback error: \(error.localizedDescription)")
                onSourceEnded()
                return false
            }
            guard let packet else {
                EngineLog.emit("[SWHost] live reader EOF (source lost)", category: .swPlayback)
                onSourceEnded()
                return false
            }

            // Keep the recovery target and active playback cursor resident until transition/headroom
            // clears, including a source read that was already in flight when the hold began.
            guard awaitReaderAdvanceAndHeadroom() else {
                var stale: UnsafeMutablePointer<AVPacket>? = packet
                trackedPacketFree(&stale)
                return false
            }

            // AE#560: record before any branch. The DVR ring append further down sits inside
            // `if let ring`, so a tap placed there would silently do nothing for a live session
            // loaded without dvrWindowSeconds.
            recordingTap(packet)

            let streamIdx = packet.pointee.stream_index

            // In-band codec parameter change detection. libavcodec SW
            // decoders pick up in-band SPS/PPS changes on their own; the
            // VT HEVC path keeps its session-start format description and
            // would wedge or corrupt on a real change. Log loudly so a
            // real-world repro is identifiable; the
            // VTDecompressionSession reinit is gated on one.
            if streamIdx == videoStreamIndex {
                var sdSize: Int = 0
                if let sd = av_packet_get_side_data(packet, AV_PKT_DATA_NEW_EXTRADATA, &sdSize),
                   sdSize > 0 {
                    let newExtra = Data(bytes: sd, count: sdSize)
                    if newExtra != lastSeenExtradata {
                        lastSeenExtradata = newExtra
                        EngineLog.emit(
                            "[SWHost] WARNING: in-band video extradata change (\(sdSize) bytes) "
                            + "on the live source. SW decoders follow in-band parameter sets; "
                            + "the VT HEVC decoder keeps its session-start format description "
                            + "and needs a reinit if artifacts follow.",
                            category: .swPlayback
                        )
                    }
                }
            }

            // AE#1100: another audio track of the source, stored so a pick can switch to it in place.
            if let timeBase = Self.lateAudioTimeBase(of: streamIdx, played: audioStreamIndex, videoStreamIndex: videoStreamIndex,
                                                     kept: alternateAudioStreams, demuxer: demuxer) {
                alternateAudioStreams[streamIdx] = timeBase
                onLateAudioStream(streamIdx, timeBase)
                lateTimes.add(streamIdx, timeBaseSeconds: timeBase)
            }
            lateTimes.fill(packet)
            let alternateAudioTb = alternateAudioStreams[streamIdx]

            // NOPTS repair: ring gates on valid PTS; MPEG-TS/H.264 field packets with NOPTS would starve the decoder. Synthesize PTS from DTS.
            if streamIdx == videoStreamIndex || streamIdx == audioStreamIndex || alternateAudioTb != nil,
               packet.pointee.pts == Int64.min, packet.pointee.dts != Int64.min {
                packet.pointee.pts = packet.pointee.dts
            }

            // Live PTS-discontinuity, per stream (AE#1053): same fold as the combined loop. Each stored
            // audio track finds its own jumps too (`LiveAlternateFolds`). On the watched track's offset a
            // stored packet that crosses a clock step first, or after it, lands a whole step away in the
            // ring: one 26.5 hours ahead becomes the ring's newest time and everything real is evicted.
            let foldStream: LiveTimelineFold.Stream =
                streamIdx == audioStreamIndex || alternateAudioTb != nil ? .audio : .video
            timelineFold.ignoresShortBackwardSteps = replayContext.isConnectionRecent()
            alternateFolds.ignoresShortBackwardSteps = timelineFold.ignoresShortBackwardSteps
            if streamIdx == videoStreamIndex || streamIdx == audioStreamIndex,
               packet.pointee.pts != Int64.min {
                let tbSec = foldStream == .video ? videoTimeBaseSeconds : audioTimeBaseSeconds
                if tbSec > 0, foldStream == .video {
                    alternateFolds.observeVideo(rawSeconds: Double(packet.pointee.pts) * tbSec)
                }
                if tbSec > 0, let seam = timelineFold.observe(foldStream, rawSeconds: Double(packet.pointee.pts) * tbSec) {
                    if seam.stream == .video, !seam.takenBack, !seam.isInitialAlignment,
                       abs(seam.deltaSeconds) >= LiveTimelineFold.thresholdSeconds {
                        audioPresence?.videoClockStepped(by: seam.deltaSeconds, atSeconds: seam.rawSeconds - seam.offsetSeconds)
                        onAudioProgram()
                    }
                    if loggedSeamCount < LiveTimelineFold.loggedSeamCap {
                        loggedSeamCount += 1
                        EngineLog.emit(LiveTimelineFold.logLine(seam, number: loggedSeamCount, route: "reader"),
                                       category: .swPlayback)
                    }
                }
            }
            if streamIdx == (videoStreamIndex >= 0 ? videoStreamIndex : audioStreamIndex), packet.pointee.pts != Int64.min {
                let tbSec = videoStreamIndex >= 0 ? videoTimeBaseSeconds : audioTimeBaseSeconds
                recordingFoldAxis?.note(offset: timelineFold.offsetSeconds(for: videoStreamIndex >= 0 ? .video : .audio),
                                        rawSeconds: Double(packet.pointee.pts) * tbSec)
            }
            // Do not anchor or store alternate audio packets before video (or the playing track in audio-only sessions)
            // has anchored the timeline.
            let awaitingAnchor = videoStreamIndex >= 0 ? !timelineFold.hasObservedVideo : !timelineFold.hasObserved
            if alternateAudioTb != nil, awaitingAnchor {
                av_packet_unref(packet)
                av_packet_free_safe(packet)
                return true
            }
            // Before the packet is folded: the aligned raw time tells which side of a clock step it is on.
            if let audioPresence, packet.pointee.pts != Int64.min {
                if streamIdx == videoStreamIndex {
                    let raw = Double(packet.pointee.pts) * videoTimeBaseSeconds
                    audioPresence.video(atSeconds: raw - timelineFold.offsetSeconds(for: .video),
                                        raw: timelineFold.alignedRawSeconds(for: .video, rawSeconds: raw))
                } else if streamIdx == audioStreamIndex {
                    let raw = Double(packet.pointee.pts) * audioTimeBaseSeconds
                    audioPresence.audio(streamIdx, raw: timelineFold.alignedRawSeconds(for: .audio, rawSeconds: raw))
                }
            }
            let discontinuityOffsetSec: Double
            if let tbSec = alternateAudioTb, tbSec > 0, packet.pointee.pts != Int64.min {
                let rawSeconds = Double(packet.pointee.pts) * tbSec
                discontinuityOffsetSec = alternateFolds.offsetSeconds(
                    for: streamIdx, rawSeconds: rawSeconds, playing: timelineFold)
                audioPresence?.audio(streamIdx, raw: alternateFolds.alignedRawSeconds(for: streamIdx, rawSeconds: rawSeconds))
                let before = storedTrackOffsets.updateValue(discontinuityOffsetSec, forKey: streamIdx) ?? 0
                if abs(discontinuityOffsetSec - before) >= LiveTimelineFold.adoptToleranceSeconds,
                   loggedSeamCount < LiveTimelineFold.loggedSeamCap {
                    loggedSeamCount += 1
                    EngineLog.emit(
                        "[SWHost] PTS discontinuity #\(loggedSeamCount) (reader, stored audio \(streamIdx)): "
                        + "rawPts=\(String(format: "%.2f", rawSeconds))s -> "
                        + "offset=\(String(format: "%.2f", discontinuityOffsetSec))s (timeline held continuous)",
                        category: .swPlayback)
                }
            } else {
                discontinuityOffsetSec = timelineFold.offsetSeconds(for: foldStream)
            }
            if discontinuityOffsetSec != 0 {
                let tbSec = (streamIdx == videoStreamIndex)
                    ? videoTimeBaseSeconds : (alternateAudioTb ?? audioTimeBaseSeconds)
                if tbSec > 0 {
                    // Audit NAT-101: the offset spans twice the input range and converts per stream
                    // base, so a packet on the far side of a seam can still leave Int64.
                    let offsetTicks = SourceTimestampBounds.roundedTicks(discontinuityOffsetSec / tbSec)
                    packet.pointee.pts = SourceTimestampBounds.shifted(packet.pointee.pts, back: offsetTicks)
                    packet.pointee.dts = SourceTimestampBounds.shifted(packet.pointee.dts, back: offsetTicks)
                }
            }

            let isVideo = streamIdx == videoStreamIndex
            let isAudio = streamIdx == audioStreamIndex
            if let tbSec = alternateAudioTb {
                // Stored only: the edge, the played-media ledger and the timeline follow the track the
                // reader started on.
                let rawPts = packet.pointee.pts
                if rawPts != Int64.min, let data = packet.pointee.data, packet.pointee.size > 0 {
                    try? ring.append(pts: Double(rawPts) * tbSec, isKeyframe: false, isVideo: false,
                                     streamIndex: streamIdx,
                                     bytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
                    condition.lock()
                    condition.broadcast()
                    condition.unlock()
                }
            } else if isVideo || isAudio {
                let tbSec = isVideo ? videoTimeBaseSeconds : audioTimeBaseSeconds
                let rawPts = packet.pointee.pts
                if rawPts != Int64.min, tbSec > 0 {
                    let ptsSec = Double(rawPts) * tbSec
                    noteEdge(ptsSec)
                    noteArrival(ptsSec)
                    playedMedia?.record(isVideo ? .video : .audio, pts: ptsSec, bytes: Int(packet.pointee.size))
                    if let data = packet.pointee.data, packet.pointee.size > 0 {
                        let isKey = isVideo && (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
                        // Best-effort: a write failure just shrinks the
                        // rewind window, it must not stall the reader.
                        try? ring.append(pts: ptsSec, isKeyframe: isKey, isVideo: isVideo, streamIndex: streamIdx,
                                         bytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
                        condition.lock()
                        condition.broadcast()
                        condition.unlock()
                    }
                }
            } else if subtitleStreamIndices.contains(streamIdx), let sink = subtitleTapSink() {
                // #107: the ring holds only A/V; subtitle packets tap into the session packet
                // store here, mirroring the combined demux loop (the playhead-paced drainer
                // decodes them on selection).
                sink(streamIdx, packet,
                     subtitleTimeBases[streamIdx] ?? AVRational(num: 1, den: 1000),
                     splitDisplaySetSubtitleStreamIndices.contains(streamIdx))
            }

            av_packet_unref(packet)
            av_packet_free_safe(packet)
            return true
        }

        while !stopRequested() {
            let keepGoing: Bool = autoreleasepool {
                readerIteration()
            }
            if !keepGoing { break }
        }
    }

    // MARK: - Live feeder loop (DVR sessions)

    /// Ring cursor -> decoders -> renderer with back-pressure. Pause = timeshift (reader keeps filling); DVR seek = cursor move.
    nonisolated private static func runLiveFeederLoop(
        videoDecoder: any VideoDecodingPipeline,
        framePipeline: PipelinedFrameStage?,
        audioSelection: LiveAudioSelection,
        audioOutput: AudioOutput?,
        videoStreamIndex: Int32,
        renderer: SampleBufferRenderer,
        condition: NSCondition,
        ring: PacketRingBuffer,
        audioLookahead: AudioLookaheadState,
        videoTimeBaseSeconds: Double,
        readCursor: @Sendable () -> Int,
        advanceCursor: @Sendable (Int) -> Void,
        recoverCursor: @Sendable (Int) -> Void,
        liveJoinPlacement: @Sendable () -> SoftwareLiveJoinPolicy.Decision? = { .fromStart },
        liveHoldback: @Sendable () -> SoftwareLiveHoldback = { .continuous },
        newestSourcePts: @Sendable () -> Double = { .nan },
        placeCursor: @Sendable (Int, UInt64) -> Bool = { _, _ in false },
        markLiveJoinDone: @Sendable () -> Void = {},
        seekGeneration: @Sendable () -> UInt64,
        currentRate: @Sendable () -> Float,
        isPlaying: @Sendable () -> Bool,
        stopRequested: @Sendable () -> Bool,
        sourceEnded: @Sendable () -> Bool,
        isRingAtHeadroom: @Sendable () -> Bool = { false },
        clockArmed: @Sendable () -> Bool,
        markClockArmed: @Sendable () -> Void,
        onEnd: @Sendable () -> Void,
        audioTapSink: @Sendable () -> ((@Sendable (CMSampleBuffer) -> Void)?),
        noteDecodeGeneration: @Sendable () -> Void,
        noteRebuffering: @Sendable (Bool) -> Void = { _ in },
        noteRebufferProgress: @Sendable (RebufferProgress, Bool?) -> Void = { _, _ in },
        noteLiveResumeCatchUp: @Sendable (Double, UInt64) -> Void = { _, _ in }
    ) {
        // The join's start is placed once, before the first packet is fed; a seek before then is
        // the viewer's own choice of position and retires it.
        var liveJoinPending = true
        // AE#844: once placed, a join that kept its cursor moves to the first keyframe past it. Set
        // while that is pending: when the join was decided.
        var liveJoinAlignSince: TimeInterval?
        var liveJoinAlignLead: Double?
        // After an edge rebuffer resumes, watches what the source hands over on its way back and
        // moves the picture up behind it once (see the `.none` arm below). Nil when nothing is
        // being watched.
        var resumePlacement: SoftwareLiveJoinPolicy? = nil
        // Audio look-ahead pump (#107 audio chopping): feed audio packets ahead of the
        // combined cursor so the audio renderer holds AudioLookaheadPolicy.targetLeadSeconds
        // of decoded audio regardless of video decode pace. Without it audio lead is capped
        // by the video renderer queue (<1 s) and any feeder stall is an audible dropout.
        var preArmPacketsFed = 0
        var hadLead = false
        var rebuffering = false
        // AE#1168: the hold's distance from its resume. A reading that carries the flag (the hold's
        // first and last) always goes out; the ones between only when they moved.
        var publishedRebufferProgress: RebufferProgress?
        func publishRebufferProgress(_ progress: RebufferProgress, flag: Bool? = nil) {
            if flag == nil, let last = publishedRebufferProgress, !last.differsNoticeably(from: progress) { return }
            publishedRebufferProgress = progress
            noteRebufferProgress(progress, flag)
        }
        var lastLowLeadLog = DispatchTime(uptimeNanoseconds: 0)
        var feederGeneration = seekGeneration()
        func pumpAudio(epoch audioEpoch: UInt64) {
            let audio = audioSelection.snapshot
            guard let aDec = audio.decoder, let aOut = audioOutput, audio.streamIndex >= 0 else { return }
            var seq = audioLookahead.align(to: readCursor())
            func pumpIteration() -> Bool {
                guard readCursor() >= ring.seqBounds.first,
                      seekGeneration() == feederGeneration else { return false }
                let armed = clockArmed()
                guard AudioLookaheadPolicy.decide(
                    clockArmed: armed,
                    preArmPacketsFed: preArmPacketsFed,
                    lastFedAudioPTS: audioLookahead.lastFedAudioPTS,
                    clockSeconds: aOut.currentTimeSeconds
                ) == .feed else { return false }
                guard seq < ring.seqBounds.end else { return false }  // live edge: nothing to pump yet
                // Audit PERF-101: the kind is in the index, so the video packets this pump skips are
                // never read off the disk (the feeder reads each of them once, for decode). AE#1100:
                // nor the audio of the tracks not playing.
                guard let kind = ring.kind(atSeq: seq), !kind.isVideo,
                      PacketRingBuffer.audioPacket(ofStream: kind.streamIndex, feeds: audio.streamIndex),
                      let pkt = ring.packet(atSeq: seq) else {
                    // Video, another track, or evicted/unreadable under the pump: skip, same as the combined loop.
                    guard audioLookahead.advance(from: seq, fedPTS: nil) else { return false }
                    seq += 1
                    return true
                }
                let producedAudio = feedRingPacket(
                    pkt,
                    videoDecoder: videoDecoder,
                    audioDecoder: aDec,
                    audioOutput: aOut,
                    videoStreamIndex: videoStreamIndex,
                    audioStreamIndex: audio.streamIndex,
                    videoTimeBaseSeconds: videoTimeBaseSeconds,
                    audioTimeBaseSeconds: audio.timeBaseSeconds,
                    audioTapSink: audioTapSink(),
                    audioEpoch: audioEpoch,
                    noteDecodeGeneration: noteDecodeGeneration
                )
                if !armed {
                    preArmPacketsFed += 1
                    if producedAudio {
                        // First decoded buffers arm the clock at their packet PTS, exactly as
                        // the combined loop did before the pump took over audio delivery.
                        let armTime = CMTime(seconds: pkt.pts, preferredTimescale: 90000)
                        aOut.seekClock(to: armTime, rate: currentRate())
                        markClockArmed()
                    }
                }
                guard audioLookahead.advance(from: seq, fedPTS: pkt.pts) else { return false }
                seq += 1
                return true
            }

            while !stopRequested() && isPlaying() {
                let keepGoing: Bool = autoreleasepool {
                    pumpIteration()
                }
                if !keepGoing { break }
            }
            // Live-edge underrun handling (#107): a source delivering below real time would
            // otherwise leave the free-running clock permanently ahead of the stream, and
            // every later sample lands in the clock's past (continuous chopping that never
            // recovers). Pause the clock, refill, resume; the native path gets the same
            // behavior from AVPlayer's stall handling.
            if clockArmed(), isPlaying(), readCursor() >= ring.seqBounds.first,
               seekGeneration() == feederGeneration {
                let lastPTS = audioLookahead.lastFedAudioPTS
                let clock = aOut.currentTimeSeconds
                let lead = lastPTS.isFinite ? lastPTS - clock : 0
                let newest = newestSourcePts()
                let ahead = newest.isFinite ? newest - clock : 0
                let effectiveWindow = ring.effectiveWindowSeconds
                let pacerCeiling = effectiveWindow.isFinite && effectiveWindow > 0
                    ? max(0, effectiveWindow - LiveReadPacer.timeHeadroomSeconds(forWindow: effectiveWindow))
                    : nil
                let rawCushion = liveHoldback().resumeCushionSeconds(retainingSeconds: effectiveWindow)
                let cushion = rawCushion.map { c in pacerCeiling.map { min(c, $0) } ?? c }
                let ringAtHeadroom = isRingAtHeadroom()
                switch AudioLookaheadPolicy.clockAction(
                    rebuffering: rebuffering,
                    lastFedAudioPTS: lastPTS,
                    clockSeconds: clock,
                    atRingEnd: audioLookahead.current >= ring.seqBounds.end,
                    sourceEnded: sourceEnded(),
                    bufferedAheadSeconds: ahead,
                    resumeCushionSeconds: cushion,
                    ringAtHeadroom: ringAtHeadroom
                ) {
                case .pauseForRebuffer:
                    rebuffering = true
                    // Clock first, flag second: `isRebuffering` reaches the main actor on its own hop,
                    // and a reader there must never see the flag over a clock that still runs.
                    aOut.pause()
                    publishRebufferProgress(AudioLookaheadPolicy.rebufferProgress(
                        lastFedAudioPTS: lastPTS, clockSeconds: clock,
                        bufferedAheadSeconds: ahead, resumeCushionSeconds: cushion), flag: true)
                    resumePlacement = nil
                    let resumesAt = cushion.map { ", resumes at \(String(format: "%.1f", $0))s ahead" } ?? ""
                    EngineLog.emit(
                        "[SWHost] live source underrun: pausing clock to rebuffer "
                        + "(lead=\(String(format: "%.2f", lead))s\(resumesAt))",
                        category: .swPlayback
                    )
                case .resume:
                    rebuffering = false
                    aOut.setRate(currentRate())
                    // The reading the resume was granted on, so a bar ends where the hold did.
                    publishRebufferProgress(AudioLookaheadPolicy.rebufferProgress(
                        lastFedAudioPTS: lastPTS, clockSeconds: clock,
                        bufferedAheadSeconds: ahead, resumeCushionSeconds: cushion), flag: false)
                    EngineLog.emit(
                        "[SWHost] rebuffered: resuming clock (lead=\(String(format: "%.2f", lead))s "
                        + "ahead=\(String(format: "%.2f", ahead))s)",
                        category: .swPlayback
                    )
                    // A source that paused comes back one of two ways: it skips what it missed and
                    // continues near real time, or it hands the whole backlog over at once. The
                    // second leaves the picture the length of the pause behind the newest media,
                    // and nothing on this path ever catches up. So the join's own rule watches the
                    // resume the way it watched the connect burst, and moves the picture up once
                    // the backlog has landed: `.fromStart` is a source that skipped (nothing worth
                    // moving for), `.place` the lead behind what it handed over.
                    resumePlacement = SoftwareLiveJoinPolicy()
                case .none:
                    if rebuffering {
                        publishRebufferProgress(AudioLookaheadPolicy.rebufferProgress(
                            lastFedAudioPTS: lastPTS, clockSeconds: clock,
                            bufferedAheadSeconds: ahead, resumeCushionSeconds: cushion))
                    }
                    if var placement = resumePlacement, newest.isFinite, clock.isFinite {
                        let holdback = liveHoldback()
                        switch placement.observe(firstPts: clock, newestPts: newest,
                                                 at: ProcessInfo.processInfo.systemUptime,
                                                 leadSeconds: holdback.joinLeadSeconds) {
                        case nil:
                            resumePlacement = placement
                        case .fromStart?:
                            resumePlacement = nil
                        case .place(let targetPts)?:
                            resumePlacement = nil
                            // A segmented source resumes up to its cushion plus one unit behind on its
                            // own, which passes the join's threshold and is still the edge.
                            guard newest - clock >= holdback.resumeCatchUpSpanSeconds else { break }
                            EngineLog.emit(
                                "[SWHost] live resume re-placed \(String(format: "%.1f", holdback.joinLeadSeconds))s "
                                + "behind the newest media: the source handed over "
                                + "\(String(format: "%.1f", newest - clock))s at once after the pause "
                                + "(target pts=\(String(format: "%.2f", targetPts)))",
                                category: .swPlayback
                            )
                            noteLiveResumeCatchUp(targetPts, feederGeneration)
                        }
                    }
                    // Decode-lag visibility for device logs: only after lead was once
                    // healthy (startup fill must not trip it), rate-limited to one per 5 s.
                    if lead >= 0.5 { hadLead = true }
                    if hadLead, lead < 0.1, !rebuffering {
                        let now = DispatchTime.now()
                        if now.uptimeNanoseconds &- lastLowLeadLog.uptimeNanoseconds > 5_000_000_000 {
                            lastLowLeadLog = now
                            EngineLog.emit(
                                "[SWHost] audio lead low: \(String(format: "%.2f", lead))s "
                                + "(ring end=\(ring.seqBounds.end) audioSeq=\(audioLookahead.current))",
                                category: .swPlayback
                            )
                        }
                    }
                }
            }
        }

        func feederIteration() -> Bool {
            // Read before anything else: a DVR seek clears `isPlaying`, then flushes the audio output, then
            // moves the cursor, so an epoch read ahead of the playing check is retired by any flush that
            // lands after the cursor this iteration reads (audit DEC-106).
            let audioEpoch = audioOutput?.epoch ?? 0
            if !isPlaying() {
                condition.lock()
                while !isPlaying() && !stopRequested() {
                    autoreleasepool {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                    }
                }
                condition.unlock()
                return true
            }

            let generation = seekGeneration()
            if generation != feederGeneration {
                feederGeneration = generation
                preArmPacketsFed = 0
                hadLead = false
                if rebuffering { noteRebuffering(false) }
                rebuffering = false
                resumePlacement = nil
                liveJoinPending = false
                liveJoinAlignSince = nil
                markLiveJoinDone()
            }
            if liveJoinPending {
                switch liveJoinPlacement() {
                case nil:
                    if sourceEnded() {
                        // Nothing more will land; play what there is from its start.
                        liveJoinPending = false
                    } else {
                        condition.lock()
                        autoreleasepool {
                            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
                        }
                        condition.unlock()
                        return true
                    }
                case .fromStart?:
                    liveJoinPending = false
                case .place(let targetPts)?:
                    liveJoinPending = false
                    let holdback = liveHoldback()
                    let unit = holdback.deliveryUnitSeconds.map { String(format: "%.1f", $0) + "s" } ?? "continuous"
                    let cursor = readCursor()
                    if let seq = ring.seq(forKeyframeAtOrBefore: targetPts), seq > cursor,
                       let keyframe = ring.packet(atSeq: seq), placeCursor(seq, generation) {
                        let skipped = keyframe.pts - (ring.packet(atSeq: cursor)?.pts ?? keyframe.pts)
                        EngineLog.emit(
                            "[SWHost] live join placed \(String(format: "%.1f", holdback.joinLeadSeconds))s "
                            + "behind the newest media (delivery unit \(unit)): skipped \(String(format: "%.1f", skipped))s of the "
                            + "connect burst (cursor seq=\(cursor) -> \(seq), keyframe pts=\(String(format: "%.2f", keyframe.pts)))",
                            category: .swPlayback
                        )
                        return true
                    }
                }
                if !liveJoinPending {
                    liveJoinAlignSince = ProcessInfo.processInfo.systemUptime
                    liveJoinAlignLead = SoftwareLiveJoinPolicy.alignmentLead(
                        cursorPts: ring.pts(atSeq: readCursor()), newestPts: newestSourcePts())
                }
            }
            if let since = liveJoinAlignSince {
                let cursor = readCursor()
                let keyframe = ring.keyframe(atOrAfterSeq: cursor)
                let cursorPts = ring.pts(atSeq: cursor)
                let newest = newestSourcePts()
                let waited = ProcessInfo.processInfo.systemUptime - since
                switch SoftwareLiveJoinPolicy.alignment(cursorSeq: cursor, keyframe: keyframe,
                                                        wantedLead: liveJoinAlignLead, newestPts: newest,
                                                        waited: waited, sourceEnded: sourceEnded()) {
                case .wait:
                    condition.lock()
                    autoreleasepool {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.05))
                    }
                    condition.unlock()
                    return true
                case .snap:
                    liveJoinAlignSince = nil
                    markLiveJoinDone()
                    if let keyframe, placeCursor(keyframe.seq, generation) {
                        EngineLog.emit(
                            "[SWHost] live join moved to the first keyframe: skipped "
                            + "\(String(format: "%.2f", keyframe.pts - (cursorPts ?? keyframe.pts)))s before it "
                            + "(cursor seq=\(cursor) -> \(keyframe.seq), keyframe pts=\(String(format: "%.2f", keyframe.pts)), "
                            + "lead \(String(format: "%.2f", newest - keyframe.pts))s, waited \(String(format: "%.0f", waited * 1000)) ms)",
                            category: .swPlayback
                        )
                        return true
                    }
                case .stay:
                    liveJoinAlignSince = nil
                    markLiveJoinDone()
                    if keyframe == nil {
                        EngineLog.emit(
                            "[SWHost] live join found no keyframe in \(String(format: "%.0f", waited * 1000)) ms; "
                            + "starting at the cursor (seq=\(cursor))",
                            category: .swPlayback
                        )
                    }
                }
            }
            let cursor = readCursor()
            let bounds = ring.seqBounds
            if cursor < bounds.first {
                // Recover BEFORE audio look-ahead can enqueue retained packets on the old clock.
                // Empty/oversized GOPs wait for a retained keyframe instead of inventing a target.
                // The recovery runs on the main actor and broadcasts when it is done, so this waits for it
                // instead of asking again at once: a recovery that cannot land spun this thread and queued
                // one main-actor task per pass (AE#1267, 110 % CPU for 15 minutes).
                // Every append broadcasts too, so the wait runs on the cursor, not on the first wakeup.
                if ring.oldestKeyframePts != nil { recoverCursor(cursor) }
                let deadline = Date(timeIntervalSinceNow: 0.25)
                condition.lock()
                while readCursor() == cursor, seekGeneration() == generation, !stopRequested(),
                      Date() < deadline {
                    _ = condition.wait(until: deadline)
                }
                condition.unlock()
                return true
            }
            // Audio is pumped only after an evicted cursor has been recovered onto the new clock.
            pumpAudio(epoch: audioEpoch)
            guard isPlaying(), seekGeneration() == generation, readCursor() == cursor,
                  cursor >= ring.seqBounds.first else { return true }
            // Audio the pump already delivered: consume the slot without reading it back, the
            // pump read it once already (audit PERF-101). AE#1100: audio of a track not playing
            // is consumed unread too. Read after the pump, so a switch is seen by both alike.
            let audio = audioSelection.snapshot
            if let kind = ring.kind(atSeq: cursor), !kind.isVideo,
               cursor < audioLookahead.current
                || !PacketRingBuffer.audioPacket(ofStream: kind.streamIndex, feeds: audio.streamIndex) {
                advanceCursor(cursor)
                return true
            }
            guard let pkt = ring.packet(atSeq: cursor) else {
                // Resident entry whose file read failed (disk hiccup,
                // pruned mid-read): skip it, or the feeder would spin on
                // the same sequence number forever in a silent freeze.
                if cursor < bounds.end {
                    EngineLog.emit(
                        "[SWHost] feeder: packet seq=\(cursor) unreadable; skipping",
                        category: .swPlayback
                    )
                    advanceCursor(cursor)
                    return true
                }
                // At the live edge (cursor == end): wait for the reader's
                // next append, or finish when the source is gone and the
                // ring is fully drained.
                if sourceEnded() {
                    videoDecoder.drainForEndOfStream()
                    videoDecoder.flush()
                    framePipeline?.settle()
                    audio.decoder?.flush()
                    renderer.drainReorderBuffer()
                    onEnd()
                    return false
                }
                condition.lock()
                autoreleasepool {
                    _ = condition.wait(until: Date(timeIntervalSinceNow: 0.25))
                }
                condition.unlock()
                return true
            }

            if pkt.isVideo {
                // Back-pressure against renderer queue; also bail on pause without consuming.
                // The wait can outlast the audio lead, so keep pumping audio while parked.
                var waitTicks = 0
                // The FEL look-ahead gate (`mayEnqueueVideoFrame`) holds a packet until its timestamp is
                // inside the clock's window; a seek, including a backward DVR seek, moves the cursor and
                // releases it here rather than waiting for its old timestamp to come round.
                while !renderer.mayEnqueueVideoFrame(
                    ptsSeconds: pkt.pts, clockSeconds: audioOutput?.currentTimeSeconds ?? .nan,
                    clockArmed: clockArmed()) && !stopRequested() && isPlaying()
                    && seekGeneration() == generation && readCursor() == cursor
                    && cursor >= ring.seqBounds.first {
                    autoreleasepool {
                        Thread.sleep(forTimeInterval: 0.005)
                        waitTicks += 1
                        if waitTicks % 20 == 0 { pumpAudio(epoch: audioEpoch) }
                        // #337: the pump is what can still arm the clock from here, so its spent
                        // pre-arm budget is what turns this park terminal (an audio track that
                        // never decodes a buffer). The renderer cannot drain at a stopped clock,
                        // so waiting past that point is a deadlock, not patience.
                        if SWClockAnchorPolicy.shouldArmFromParkedVideo(
                            clockArmed: clockArmed(),
                            isPlaying: isPlaying(),
                            rendererReadyForMoreData: renderer.isReadyForMoreMediaData,
                            audioArmingStillPossible: preArmPacketsFed < AudioLookaheadPolicy.preArmPacketBudget),
                           let aOut = audioOutput {
                            EngineLog.emit(
                                "[SWHost] clock unarmed at the video gate: the look-ahead pump spent its "
                                + "pre-arm budget (\(preArmPacketsFed) packets) without a decoded buffer; "
                                + "anchoring on video at \(String(format: "%.3f", pkt.pts))s",
                                category: .swPlayback
                            )
                            aOut.seekClock(to: CMTime(seconds: pkt.pts, preferredTimescale: 90000),
                                           rate: currentRate())
                            markClockArmed()
                        }
                    }
                }
                if stopRequested() { return false }
                if !isPlaying() || seekGeneration() != generation || readCursor() != cursor
                    || cursor < ring.seqBounds.first { return true }
            } else if cursor < audioLookahead.current {
                // Audio the pump already delivered: consume the slot without re-decoding.
                advanceCursor(cursor)
                return true
            }

            let producedAudio = feedRingPacket(
                pkt,
                videoDecoder: videoDecoder,
                audioDecoder: audio.decoder,
                audioOutput: audioOutput,
                videoStreamIndex: videoStreamIndex,
                audioStreamIndex: audio.streamIndex,
                videoTimeBaseSeconds: videoTimeBaseSeconds,
                audioTimeBaseSeconds: audio.timeBaseSeconds,
                audioTapSink: audioTapSink(),
                audioEpoch: audioEpoch,
                noteDecodeGeneration: noteDecodeGeneration
            )

            // Arm clock once on first packet PTS (anchoring at .zero caused delay). Audio: first decoded buffers; video-only: first video packet (no clock without audio = frozen frame).
            if !clockArmed(), let aOut = audioOutput {
                let shouldArm = (audio.decoder == nil) ? pkt.isVideo : producedAudio
                if shouldArm {
                    let armTime = CMTime(seconds: pkt.pts, preferredTimescale: 90000)
                    // Latest host rate, read at arm time (a setRate before arming is deferred here, #107).
                    aOut.seekClock(to: armTime, rate: currentRate())
                    markClockArmed()
                }
            }

            advanceCursor(cursor)
            return true
        }

        while !stopRequested() {
            let keepGoing: Bool = autoreleasepool {
                feederIteration()
            }
            if !keepGoing { break }
        }
    }

    /// Apply a resolved clock anchor: seek the synchronizer, report a non-zero session
    /// zero to the host, and log a re-anchor (release-visible; a mid-stream join is
    /// otherwise indistinguishable from a frozen-frame wedge, #107).
    nonisolated private static func armClock(
        _ aOut: AudioOutput,
        resolution: SWClockAnchorPolicy.Resolution,
        initialClockTime: CMTime,
        rate: Float,
        onClockAnchored: @Sendable (Double) -> Void
    ) {
        let anchorTime = resolution.anchorSeconds == initialClockTime.seconds
            ? initialClockTime
            : CMTime(seconds: resolution.anchorSeconds, preferredTimescale: 90000)
        aOut.seekClock(to: anchorTime, rate: rate)
        if resolution.anchorSeconds != initialClockTime.seconds {
            EngineLog.emit(
                "[SWHost] clock re-anchored to first sample: anchor=\(String(format: "%.3f", resolution.anchorSeconds))s "
                + "(load anchor \(String(format: "%.3f", initialClockTime.seconds))s, "
                + "sessionZero=\(String(format: "%.3f", resolution.sessionZeroSeconds))s)",
                category: .swPlayback
            )
            onClockAnchored(resolution.sessionZeroSeconds)
        }
    }

    /// Demux loop: reads packets, dispatches by stream index, back-pressures against renderer's isReadyForMoreMediaData, flushes decoders at EOF.
    nonisolated private static func runDemuxLoop(
        demuxer: Demuxer,
        readAhead: SoftwarePacketReadAhead?,
        directLiveSource: DirectLiveAudioReadAhead?,
        liveStartLeadSeconds: Double?,
        videoDecoder: any VideoDecodingPipeline,
        framePipeline: PipelinedFrameStage?,
        videoStreamIndex: Int32,
        audioDecoder: (any SoftwareAudioProducing)?,
        audioOutput: AudioOutput?,
        audioStreamIndex: Int32,
        renderer: SampleBufferRenderer,
        condition: NSCondition,
        initialClockTime: CMTime,
        currentRate: @Sendable () -> Float,
        diag: SWPlaybackDiagState? = nil,
        ring: PacketRingBuffer?,
        videoTimeBaseSeconds: Double,
        audioTimeBaseSeconds: Double,
        isLive: Bool,
        foldTimeline: Bool,
        noteEdge: @Sendable (Double) -> Void,
        isPlaying: @Sendable () -> Bool,
        stopRequested: @Sendable () -> Bool,
        clockArmed: @Sendable () -> Bool,
        markClockArmed: @Sendable () -> Void,
        onClockAnchored: @Sendable (Double) -> Void,
        seekGeneration: @Sendable () -> UInt64,
        admitsRead: @Sendable (UInt64) -> Bool,
        seekWindowOpen: @Sendable () -> Bool,
        noteVideoFed: @Sendable (UInt64, Double?) -> Void,
        noteDecodeGeneration: @Sendable () -> Void,
        backgroundAudioOnly: @Sendable () -> Bool,
        onError: @Sendable (String, UInt64, PlaybackErrorKind?) -> Void,
        onEnd: @Sendable (UInt64) -> Void,
        audioTapSink: @Sendable () -> ((@Sendable (CMSampleBuffer) -> Void)?),
        readGateBudget: SoftwareReadGateBudget = .ordinary,
        subtitleStreamIndices: Set<Int32> = [],
        subtitleTimeBases: [Int32: AVRational] = [:],
        splitDisplaySetSubtitleStreamIndices: Set<Int32> = [],
        subtitleTapSink: @Sendable () -> ((@Sendable (Int32, UnsafeMutablePointer<AVPacket>, AVRational, Bool) -> Void)?) = { nil },
        recordingTap: @escaping @Sendable (UnsafeMutablePointer<AVPacket>) -> Void = { _ in },
        recordingFoldAxis: LiveFoldAxis? = nil,
        playedMedia: PlayedMediaLedger? = nil,
        keyframeLedger: SWKeyframeLedger? = nil,
        noteRebuffering: @Sendable (Bool) -> Void = { _ in },
        noteRebufferProgress: @Sendable (RebufferProgress, Bool?) -> Void = { _, _ in },
        audioSelection: LiveAudioSelection? = nil,
        alternateAudioStreams: [Int32: Double] = [:],
        audioPresence: LiveAudioPresence? = nil,
        onAudioProgram: @Sendable () -> Void = {},
        onLateAudioStream: @Sendable (Int32, Double) -> Void = { _, _ in },
        replayContext: LiveReplayContext = LiveReplayContext()
    ) {
        var audioDecoder = audioDecoder
        var audioStreamIndex = audioStreamIndex
        var audioTimeBaseSeconds = audioTimeBaseSeconds
        var alternateAudioStreams = audioSelection == nil ? [:] : alternateAudioStreams
        let soundBacklog = LiveSoundBacklog()
        var takenAudioPick = 0
        var lateTimes = LateAudioTimestamps()
        var alternateFolds = LiveAlternateFolds(streams: Array(alternateAudioStreams.keys))
        // The video packet's time on the clock's axis and whether it is a keyframe, for `keyframeLedger`.
        func keyframeTime(of packet: UnsafeMutablePointer<AVPacket>) -> (pts: Double, isKey: Bool)? {
            let pts = packet.pointee.pts
            guard pts != Int64.min, videoTimeBaseSeconds > 0 else { return nil }
            return (Double(pts) * videoTimeBaseSeconds, (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0)
        }
        func noteVideoPacketParked(_ packet: UnsafeMutablePointer<AVPacket>) {
            if let t = keyframeTime(of: packet), t.isKey { keyframeLedger?.noteKeyframeRead(pts: t.pts) }
        }
        func noteVideoPacketDecoded(_ packet: UnsafeMutablePointer<AVPacket>) {
            if let t = keyframeTime(of: packet) { keyframeLedger?.noteHandedToDecoder(pts: t.pts, isKeyframe: t.isKey) }
        }
        func noteVideoPacketDropped(_ packet: UnsafeMutablePointer<AVPacket>) {
            if let t = keyframeTime(of: packet) { keyframeLedger?.noteDropped(pts: t.pts, isKeyframe: t.isKey) }
        }
        // A recovery flush leaves the decoder with no reference chain: until a keyframe comes the packets
        // that follow decode against nothing, so they are dropped here, at the one place both routes hand
        // video to the decoder. A dropped packet is never a keyframe, so the ledger needs no correction.
        func recoveryGate(_ packet: UnsafeMutablePointer<AVPacket>) -> SWKeyframeLedger.GateVerdict {
            keyframeLedger?.gate(isKeyframe: (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0) ?? .pass
        }
        // The decoder refuses a packet whose epoch a flush has moved on from. If that was the keyframe
        // the gate had just let through, the recovery is still waiting for one.
        func reassertGateIfRefused(_ verdict: SWKeyframeLedger.GateVerdict, epoch: UInt64) {
            if verdict == .passAndOpen, videoDecoder.feedEpoch != epoch { keyframeLedger?.requireKeyframe() }
        }
        // Clock arming: one-shot latch (seekClock is not idempotent -- re-calling snaps clock back to initialClockTime). Shared with host so a seek before first audio isn't overridden by a late re-arm.

        // PTS-discontinuity fold (SW): accrue (jumpedPts - expectedContinuation) into discontinuityOffset; subtract from all subsequent PTS so the whole pipeline sees one continuous timeline. Threshold 10s (mirrors native producer), 2s forward on a live source; flush decoders at the seam.
        // Runs for live AND for forward-only (sequential-origin) VOD: IPTV timeshift archives are
        // chunked recordings whose every chunk restarts at PTS ~0 (device trace: 89 s chunk ending
        // at raw 2717.9 s, next chunk at 0.04 s; FFmpeg's 33-bit wrap correction turned that -2718 s
        // into +92726 s, the renderer then waited 25 h for the frame's display time and died with
        // -12080). Seekable VOD keeps the fold off: its timeline is trusted, and a threshold-sized
        // jump there is a container seek artifact the native path also leaves alone.
        var timelineFold = LiveTimelineFold(foldsShortForwardJumps: isLive)
        var lastDamagedVideoSeconds = -Double.infinity
        var loggedSeamCount = 0
        let replayReader = isLive && directLiveSource == nil ? LiveReplayPacketReader(videoIndex: videoStreamIndex,
            audioIndex: audioStreamIndex, videoTimeBase: videoTimeBaseSeconds,
            audioTimeBase: audioTimeBaseSeconds, reconnectedAt: { demuxer.liveConnectionReplacedAt }, context: replayContext,
            announcedClockRestarts: { demuxer.announcedClockRestarts }) : nil
        var replayGeneration = seekGeneration()

        // Clock-arming fallback bookkeeping: a declared audio track whose
        // decoder never produces buffers (corrupt stream) must not leave
        // the session unarmed forever. See the video-branch arming below.
        // The bound is the producer's own: the APAC route's first buffer is ~100 packets in.
        var audioPacketsSeen = 0
        var audioBuffersProduced = false
        let audioFirstBufferPacketBudget = audioDecoder?.firstBufferPacketBudget ?? 0
        // AE#844: a live join reads the source from wherever it stands, mid-GOP as a rule, and
        // would arm the clock on audio the picture only catches up with at the next keyframe.
        // Audio up to that keyframe is dropped while the clock is unarmed
        // (`SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe`).
        var liveJoinAwaitsKeyframe = isLive && videoStreamIndex >= 0 && audioDecoder != nil
        var liveJoinDropStartedAt: TimeInterval?
        var liveJoinFirstDroppedPts = Double.nan
        var liveJoinDroppedPackets = 0
        // The keyframe the join starts on, for audio from in front of it that is read behind it.
        var liveJoinKeyframePts = Double.nan
        var liveJoinLateAudioLogged = false

        // VOD audio decoupling (#107 family). The combined loop paced EVERYTHING on the video
        // renderer's ~10-frame queue, so interleaved audio could never build more than ~0.3 s
        // of lead over the synchronizer clock. Any decode/deinterlace jitter beyond that
        // starved the audio renderer, the synchronizer leapt to the next sample's PTS, the
        // whole queued video was suddenly late and the layer dropped it - a visible forward
        // skip (1080i50 archive replay trace: periodic +0.25 s clock leaps, 17 % renderer
        // drops). Video packets now PARK in a bounded FIFO while audio keeps decoding up to
        // AudioLookaheadPolicy.targetLeadSeconds ahead of the clock, and a genuine underrun
        // pauses the clock for a rebuffer (AudioLookaheadPolicy.clockAction) instead of
        // letting it free-run, mirroring the DVR feeder arm. Ordinary Live (no DVR window) parks
        // video the same way and pauses its clock on a dry source too (AE#1121); its forward-only
        // producer keeps already parked video runnable while source I/O waits. DVR retains its
        // separate feeder.
        var parkedVideo: [UnsafeMutablePointer<AVPacket>] = []
        let parkedVideoCap = readGateBudget.parkedVideoCap
        let targetAudioLead = readGateBudget.audioLeadSeconds
        /// Compressed allocation cost, side data and packet headers included: the Live limit and the
        /// VOD ceiling for a read past the packet cap (AE#1152).
        var parkedVideoBytes = 0
        /// AE#1145: the timestamp of the last video packet read, on the clock's axis. Live keeps reading
        /// while it is under `starvedVideoLeadSeconds` ahead of the clock. The last one, not the newest:
        /// a single corrupt future timestamp would otherwise hold the lead high until the next seek.
        var lastReadVideoSec = Double.nan
        /// AE#1145: logged once per stretch the gate stays open for starved video.
        var readingForStarvedVideo = false
        /// AE#1152: logged once per stretch a VOD read runs past the packet cap for audio.
        var readingPastCapForAudio = false
        /// AE#1152: the bound line, once per stretch at the cap.
        var pastCapBoundLogged = false
        /// AE#1152: the clock when the decoder last took a parked packet, or when the wait for one began.
        var clockAtLastDrain = Double.nan
        /// AE#1152: the last video packet read, by PTS or else DTS, for the time bound past the cap.
        var lastReadVideoAnySec = Double.nan
        /// The newest video PTS read since the last seek or live start.
        var newestReadVideoPtsSec = Double.nan
        /// The PTS of the first picture the join can show, for the start hold. Video read in front of the
        /// join's first keyframe does not count.
        var firstPicturePtsSec = Double.nan
        /// `newestReadVideoPtsSec` when audio was last fed: what lies past it was read without audio.
        /// Audio on an unconfirmed fold does not count, since it may still belong to the far end of a hole.
        var videoPtsAtLastAudioSec = Double.nan
        /// `LoadOptions.liveStartAudioLeadSeconds` while the start may still be held, and the lead the
        /// running hold resumes at.
        var pendingStartLead = directLiveSource == nil ? nil : liveStartLeadSeconds
        var holdResumeLead = AudioLookaheadPolicy.rebufferResumeLeadSeconds
        let liveUnderrunStartLead = pendingStartLead
        var heldStartLead: Double?
        var lastUnderrunHoldEndSec = Double.nan
        var terminalGeneration = SoftwareTerminalGeneration()
        var lastEnqueuedAudioPtsSec = Double.nan
        var rebuffering = false
        // AE#1168: the hold's distance from its resume. A reading that carries the flag (the hold's
        // first and last) always goes out; the ones between only when they moved.
        var publishedRebufferProgress: RebufferProgress?
        func publishRebufferProgress(_ progress: RebufferProgress, flag: Bool? = nil) {
            if flag == nil, let last = publishedRebufferProgress, !last.differsNoticeably(from: progress) { return }
            publishedRebufferProgress = progress
            noteRebufferProgress(progress, flag)
        }
        // The pause/rebuffer arm stays off until the source has proven it can deliver a real
        // lead once, or that it cannot keep up at all (AE#1025): an exactly-realtime origin whose
        // lead never leaves the start offset must not eat a rebuffer pause at every session start.
        var pauseArmOpen = false
        var parkedSeekGeneration = seekGeneration()
        let decoupleAudio = (!isLive || directLiveSource != nil) && audioDecoder != nil && audioOutput != nil
        // AE#395: the diagnostic line's audio marker, written on every route. `lastEnqueuedAudioPtsSec`
        // is the pacing input and only exists where audio is decoupled, so a live session's line read
        // `aLead=-` throughout, on exactly the sessions where the lead decides whether a long-latency
        // route plays anything. The generation is the one the buffer was produced under (AE#479).
        var diagAudioPtsSec = Double.nan
        var diagAudioPtsGeneration = parkedSeekGeneration

        // AE#1053 follow-up: a video timestamp seam has been read, and the decoder still has to be
        // drained and flushed before the next video packet goes in. On the parked route the mark moves
        // onto that packet (`seamParkedPackets`), so everything parked ahead of it decodes first while
        // this thread keeps reading audio.
        var videoSeamPending = false
        var seamParkedPackets = Set<UnsafeMutablePointer<AVPacket>>()
        func applyVideoSeam() {
            videoDecoder.drainForEndOfStream()
            videoDecoder.flush()
            framePipeline?.settle()
            renderer.drainReorderBuffer()
        }

        func freeParkedVideo() {
            for p in parkedVideo {
                av_packet_unref(p)
                av_packet_free_safe(p)
            }
            parkedVideo.removeAll()
            parkedVideoBytes = 0
            lastReadVideoSec = .nan
            readingForStarvedVideo = false
            readingPastCapForAudio = false
            pastCapBoundLogged = false
            clockAtLastDrain = .nan
            lastReadVideoAnySec = .nan
            newestReadVideoPtsSec = .nan
            videoPtsAtLastAudioSec = .nan
            // Freed pointers can come back from the allocator; a stale mark would flush on a stranger.
            // Every caller (seek, background, recovery) flushes the decoder itself, so a pending seam
            // goes with the packets.
            seamParkedPackets.removeAll()
            videoSeamPending = false
            keyframeLedger?.discardPending()
        }

        // Decode+enqueue parked video while the renderer will take it. Never blocks.
        // Generation-checked: the blocking waits below can sit here across a seek, and the
        // lockstep gate discards a pre-seek packet for the same reason (decoding one clears
        // the decoder's skip threshold = visible fast-forward burst).
        //
        // AE#492: the check is per PACKET, and the epoch travels with it. Read once at the top, this
        // loop emptied the whole four-second FIFO into the decoder while a seek was landing, so the
        // packets kept arriving AFTER that seek's `videoDecoder.flush()` and refilled what the flush
        // had just cleared. Their own frames were still refused at the decoder callback, but the last
        // one stayed inside the deinterlacer's lookahead and came out on the FIRST post-seek decode,
        // by which time `decodeGeneration` was the new one and every gate passed it. One such frame
        // is a sample whose presentation time is the whole seek distance in the future: the layer
        // takes it, holds it, stops reporting `isReadyForMoreMediaData`, and the loop parks on that
        // signal until its FIFO caps out. Measured here as three to four seconds of `enq=+0` with the
        // audio lead decaying under it, on a session that reports playing and never rebuffers.
        func mayDecodeVideoPacket(_ packet: UnsafeMutablePointer<AVPacket>) -> Bool {
            let pts = packet.pointee.pts
            let seconds = pts != Int64.min && videoTimeBaseSeconds > 0
                ? Double(pts) * videoTimeBaseSeconds : Double.nan
            return renderer.mayEnqueueVideoFrame(
                ptsSeconds: seconds, clockSeconds: audioOutput?.currentTimeSeconds ?? .nan,
                clockArmed: clockArmed())
        }

        /// `whileWaiting` is the caller's wait condition when it drains from inside a wait: the batch
        /// stops the moment it turns false, so a gate that opens mid-batch reads audio next (AE#1145).
        func drainParkedVideoNonblocking(readsBetweenPackets: Bool = true, whileWaiting: () -> Bool = { true }) {
            if seekGeneration() != parkedSeekGeneration { return }
            while let head = parkedVideo.first, mayDecodeVideoPacket(head),
                  !stopRequested(), !backgroundAudioOnly() {
                // Before the epoch read: the seam's flush moves it, and this packet belongs after it.
                if seamParkedPackets.remove(head) != nil { applyVideoSeam() }
                // The epoch is read per packet, before the generation check below. A seek bumps the
                // generation before it flushes the decoder, so an epoch read ahead of its flush is refused
                // by the decoder and one read after it is behind a generation check that fails: either
                // way a pre-seek packet is retired (AE#492). Read once per pass, a flush from a recovery
                // in the middle of a batch made the decoder refuse the rest of packets that had already
                // left the FIFO and the ledger, which the recovery's own gate now accounts for instead.
                let epoch = videoDecoder.feedEpoch
                // Leave the rest standing: the next iteration of the loop frees the FIFO as a batch
                // once it has read the new generation.
                if seekGeneration() != parkedSeekGeneration { return }
                let p = parkedVideo.removeFirst()
                parkedVideoBytes -= DirectLiveAudioReadAhead.packetBytes(p)
                clockAtLastDrain = audioOutput?.currentTimeSeconds ?? .nan
                let verdict = recoveryGate(p)
                if verdict != .drop {
                    noteVideoFed(parkedSeekGeneration, keyframeTime(of: p)?.pts)
                    noteVideoPacketDecoded(p)
                    videoDecoder.decode(packet: p, epoch: epoch)
                    reassertGateIfRefused(verdict, epoch: epoch)
                }
                av_packet_unref(p)
                av_packet_free_safe(p)
                // One synchronous video decode/filter per turn leaves available audio a turn too.
                if Self.parkedDrainYieldsAfterOnePacket(
                    directLive: directLiveSource != nil, readsBetweenPackets: readsBetweenPackets) { return }
                if !whileWaiting() { return }
            }
        }

        func releaseRebufferHold(_ why: String) {
            guard rebuffering else { return }
            rebuffering = false
            if heldStartLead == nil, let aOut = audioOutput { lastUnderrunHoldEndSec = aOut.currentTimeSeconds }
            audioOutput?.setRate(currentRate())
            noteRebuffering(false)
            EngineLog.emit("[SWHost] releasing rebuffer hold: \(why)", category: .swPlayback)
        }

        // #337 on the decoupled path. The lockstep gate arms the clock off the packet it is
        // holding when the renderer is full and the selected audio stream will never produce
        // the buffer the clock waits for; parked, the equivalent packet is the FIFO head. The
        // gate below is the same shape of park, so it needs the same exit.
        func armFromParkedVideoIfStuck() {
            guard let head = parkedVideo.first, let aOut = audioOutput,
                  SWClockAnchorPolicy.shouldArmFromParkedVideo(
                    clockArmed: clockArmed(),
                    isPlaying: isPlaying(),
                    rendererReadyForMoreData: renderer.isReadyForMoreMediaData,
                    audioArmingStillPossible: false)
            else { return }
            EngineLog.emit(
                "[SWHost] clock unarmed with \(parkedVideo.count) video packets parked: the selected "
                + "audio stream (index \(audioStreamIndex)) has produced nothing by the renderer's "
                + "fill point (audioPacketsSeen=\(audioPacketsSeen)); anchoring on video",
                category: .swPlayback
            )
            armFromVideoPacket(head, aOut)
        }

        /// The newest timestamp among the parked packets, in source seconds; B-frames park out of
        /// presentation order, so the FIFO's last packet is not necessarily it. nil when any packet has
        /// none, since that one could be the newest.
        func newestParkedVideoSeconds() -> Double? {
            guard videoTimeBaseSeconds > 0, !parkedVideo.isEmpty else { return nil }
            var newest = Int64.min
            for p in parkedVideo {
                guard p.pointee.pts != Int64.min else { return nil }
                newest = max(newest, p.pointee.pts)
            }
            return Double(newest) * videoTimeBaseSeconds
        }

        /// What made the end-of-media drain stop on a late tail, for the log line at the end.
        var lateParkedTail: (count: Int, newest: Double, clock: Double)?

        /// Direct Live only: its AE#1121 rebuffer can leave the clock stopped at the end, and only a running
        /// timebase drains the layer. Not while paused, which waits for play as before, and not for VOD,
        /// whose slow decoder still hands its late tail over.
        func endMayFreeLateParkedTail() -> Bool {
            guard directLiveSource != nil, isPlaying(), clockArmed(),
                  let newest = newestParkedVideoSeconds(), let clock = audioOutput?.currentTimeSeconds,
                  SoftwareEndOfMediaClock.parkedTailIsBehindClock(newestParkedSeconds: newest, clockSeconds: clock)
            else { return false }
            lateParkedTail = (parkedVideo.count, newest, clock)
            return true
        }

        enum ParkWait {
            /// Hold the read until audio is back under its lead target / the FIFO under its cap.
            case readGate
            /// Retain the already-read packet until its allocation fits, without dropping it.
            case packetCapacity(Int)
            /// Feed the parked tail out at end of media, until it is empty or, on direct Live while
            /// playing, all of it is behind the clock (`endMayFreeLateParkedTail`).
            case drainAll
            /// AE#1420: let the clock reach the last frame the renderer holds.
            case lastFrames(EndOfMediaTail)
        }

        /// The read gate: the Live byte limit, then `shouldHoldDemuxRead`. Live passes its video lead,
        /// so audio far ahead of a starved picture does not stop the read (AE#1145).
        func readGateHolds() -> Bool {
            if let directLiveSource, parkedVideoBytes >= directLiveSource.parkedByteLimit { return true }
            let clock = audioOutput?.currentTimeSeconds ?? .nan
            func holds(videoLead: Double?, pastCap: PastCapRead? = nil) -> Bool {
                Self.shouldHoldDemuxRead(
                    parkedCount: parkedVideo.count, parkedCap: parkedVideoCap,
                    clockArmed: clockArmed(), lastAudioPts: lastEnqueuedAudioPtsSec,
                    clockSeconds: clock, targetLeadSeconds: targetAudioLead, videoLeadSeconds: videoLead,
                    pastCap: pastCap)
            }
            guard directLiveSource != nil else {
                // An empty FIFO, or a clock that stands or went back (a rebuffer pause, a seek), starts the
                // drain measurement afresh.
                if parkedVideo.isEmpty || !clockAtLastDrain.isFinite || clock < clockAtLastDrain {
                    clockAtLastDrain = clock
                }
                let pastCap = PastCapRead(
                    parkedBytes: parkedVideoBytes, videoLeadSeconds: lastReadVideoAnySec - clock,
                    clockSinceDrainSeconds: clock - clockAtLastDrain)
                let verdict = holds(videoLead: nil, pastCap: pastCap)
                let atCap = parkedVideo.count >= parkedVideoCap
                // One line when a stretch past the cap starts, one when the FIFO is back under it, and one
                // when a bound holds it at the cap. The lead target wobbles the verdict meanwhile.
                if !readingPastCapForAudio, !verdict, atCap {
                    readingPastCapForAudio = true
                    EngineLog.emit(
                        "[SWHost] AE#1152 read passes the \(parkedVideoCap)-packet cap to reach audio: audio lead "
                        + String(format: "%.2f", lastEnqueuedAudioPtsSec - clock) + " s",
                        category: .swPlayback)
                } else if !atCap {
                    if readingPastCapForAudio {
                        EngineLog.emit("[SWHost] AE#1152 parked video back under the packet cap", category: .swPlayback)
                    }
                    readingPastCapForAudio = false
                    pastCapBoundLogged = false
                }
                if atCap, verdict, !pastCapBoundLogged, clockArmed(),
                   !AudioLookaheadPolicy.leadReached(lastFedAudioPTS: lastEnqueuedAudioPtsSec,
                                                     clockSeconds: clock, targetLeadSeconds: targetAudioLead),
                   let bound = Self.pastCapBound(pastCap) {
                    pastCapBoundLogged = true
                    EngineLog.emit(
                        "[SWHost] AE#1152 read past the cap held by its \(bound) bound: \(parkedVideo.count) packets, "
                        + "\(parkedVideoBytes >> 20) MB parked, video lead "
                        + String(format: "%.2f", pastCap.videoLeadSeconds) + " s, "
                        + String(format: "%.2f", pastCap.clockSinceDrainSeconds) + " s since the last drain, audio lead "
                        + String(format: "%.2f", lastEnqueuedAudioPtsSec - clock) + " s",
                        category: .swPlayback)
                }
                return verdict
            }
            let videoLead = lastReadVideoSec - clock
            let verdict = holds(videoLead: videoLead)
            let starvedOpen = !verdict && holds(videoLead: nil)
            if starvedOpen != readingForStarvedVideo {
                readingForStarvedVideo = starvedOpen
                if starvedOpen {
                    EngineLog.emit(
                        "[SWHost] AE#1145 read gate stays open for starved video: video lead "
                        + String(format: "%.2f", videoLead) + " s, audio lead "
                        + String(format: "%.2f", lastEnqueuedAudioPtsSec - clock) + " s",
                        category: .swPlayback)
                }
            }
            return verdict
        }

        func audioPickIsWaiting() -> Bool {
            audioSelection.map { $0.snapshot.revision != takenAudioPick } ?? false
        }

        // The one place the loop waits on the renderer. A rebuffer hold stops the synchronizer,
        // and a stopped synchronizer never drains the renderer: this thread is the only one that
        // could lift the hold, so waiting under it waits forever (the DVR arm may wait because
        // its pump runs on a second thread). Lift first, then wait.
        func waitForRenderer(_ reason: ParkWait) {
            func stillWaiting() -> Bool {
                switch reason {
                case .readGate:
                    // A pick is taken at the top of the next pass, so it ends the wait.
                    return readGateHolds() && !audioPickIsWaiting()
                case .packetCapacity(let bytes):
                    return directLiveSource.map {
                        Self.shouldWaitForLivePacketCapacity(
                            parkedBytes: parkedVideoBytes,
                            packetBytes: bytes,
                            byteLimit: $0.parkedByteLimit
                        )
                    } ?? false
                case .drainAll:
                    return !parkedVideo.isEmpty && !endMayFreeLateParkedTail()
                case .lastFrames(let tail):
                    return clockArmed() && tail.isStillPlaying(
                        clockSeconds: audioOutput?.currentTimeSeconds ?? .nan, now: DispatchTime.now())
                }
            }
            while stillWaiting(), !stopRequested(), !backgroundAudioOnly() {
                if seekGeneration() != parkedSeekGeneration { return }
                if !isPlaying() {
                    condition.lock()
                    while !isPlaying() && !stopRequested() {
                        autoreleasepool {
                            _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                        }
                    }
                    condition.unlock()
                    if case .lastFrames(let tail) = reason { tail.resumed(now: DispatchTime.now()) }
                    continue
                }
                releaseRebufferHold("the renderer needs a running clock to take parked video")
                armFromParkedVideoIfStuck()
                // Nothing is read until the wait ends, so the renderer may take every packet it will.
                drainParkedVideoNonblocking(readsBetweenPackets: false, whileWaiting: stillWaiting)
                diag?.update(lastAudioPts: diagAudioPtsSec,
                             parked: parkedVideo.count, rebuffering: rebuffering,
                             generation: diagAudioPtsGeneration)
                if stillWaiting() {
                    // The condition is broadcast on play, stop, background, seek-settled and feed-cursor
                    // changes, so those cut the wait short where the sleep used to ride them out.
                    let wait = Self.parkedRendererWaitSeconds(
                        clockArmed: clockArmed(), lastAudioPts: lastEnqueuedAudioPtsSec,
                        clockSeconds: audioOutput?.currentTimeSeconds ?? .nan, rate: currentRate(),
                        targetLeadSeconds: targetAudioLead)
                    condition.lock()
                    autoreleasepool {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: wait))
                    }
                    condition.unlock()
                }
            }
        }

        // Pause the master clock when the audio lead is genuinely exhausted, resume once the
        // rebuffer target is met. For VOD this loop has no ring to distinguish decode lag
        // from a dry source, so a sub-threshold lead IS treated as source-starved - the
        // pauseArmOpen latch keeps that from firing on realtime-paced sources that never had
        // a lead to lose.
        func applyAudioClockAction() {
            guard decoupleAudio, clockArmed(), let aOut = audioOutput else { return }
            let lead = lastEnqueuedAudioPtsSec.isFinite
                ? lastEnqueuedAudioPtsSec - aOut.currentTimeSeconds : 0
            let action: AudioLookaheadPolicy.ClockAction
            if let directLiveSource {
                // AE#1121: this route has a queue to read dryness off, so it needs no pause arm.
                guard isPlaying() || rebuffering else { return }
                var pauseLead = AudioLookaheadPolicy.underrunPauseLeadSeconds
                if !rebuffering {
                    holdResumeLead = AudioLookaheadPolicy.underrunResumeLead(
                        startLeadSeconds: liveUnderrunStartLead,
                        secondsSinceHold: aOut.currentTimeSeconds - lastUnderrunHoldEndSec)
                    heldStartLead = nil
                    if let startLead = pendingStartLead {
                        switch AudioLookaheadPolicy.liveStartHold(
                            startLeadSeconds: startLead, lead: lead, firstPicturePTS: firstPicturePtsSec,
                            clockSeconds: aOut.currentTimeSeconds) {
                        case .wait: heldStartLead = startLead
                        case .hold:
                            heldStartLead = startLead
                            pauseLead = startLead
                        case .over: pendingStartLead = nil
                        }
                    }
                } else if let heldStartLead {
                    pauseLead = heldStartLead
                }
                action = AudioLookaheadPolicy.directLiveClockAction(
                    rebuffering: rebuffering,
                    clockRunning: aOut.isCommandedToRun,
                    lastFedAudioPTS: lastEnqueuedAudioPtsSec,
                    newestVideoPTS: newestReadVideoPtsSec,
                    videoReadSinceAudioSeconds: newestReadVideoPtsSec - videoPtsAtLastAudioSec,
                    clockSeconds: aOut.currentTimeSeconds,
                    pauseLeadSeconds: pauseLead,
                    resumeLeadSeconds: holdResumeLead,
                    sourceDry: { directLiveSource.packets.queuedPacketCount == 0 })
            } else {
                pauseArmOpen = AudioLookaheadPolicy.pauseArmOpens(wasOpen: pauseArmOpen, lead: lead)
                guard pauseArmOpen, isPlaying() || rebuffering else { return }
                action = AudioLookaheadPolicy.clockAction(
                    rebuffering: rebuffering,
                    lastFedAudioPTS: lastEnqueuedAudioPtsSec,
                    clockSeconds: aOut.currentTimeSeconds,
                    atRingEnd: true,
                    // End of media releases the hold explicitly in the read path below; there is no
                    // ring here whose end this could be read from.
                    sourceEnded: false
                )
            }
            switch action {
            case .pauseForRebuffer:
                rebuffering = true
                pendingStartLead = nil
                // Clock first, flag second, as in the DVR feeder: the flag hops to the main actor.
                aOut.pause()
                publishRebufferProgress(AudioLookaheadPolicy.rebufferProgress(
                    lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: aOut.currentTimeSeconds,
                    resumeLeadSeconds: holdResumeLead),
                    flag: true)
                if let heldStartLead {
                    EngineLog.emit(
                        "[SWHost] live start held at \(String(format: "%.2f", lead))s audio lead "
                        + "until \(String(format: "%.2f", heldStartLead))s",
                        category: .swPlayback
                    )
                } else {
                    EngineLog.emit(
                        "[SWHost] audio lead exhausted (\(String(format: "%.2f", lead))s); "
                        + "pausing clock for rebuffer",
                        category: .swPlayback
                    )
                }
            case .resume:
                rebuffering = false
                if heldStartLead == nil { lastUnderrunHoldEndSec = aOut.currentTimeSeconds }
                aOut.setRate(currentRate())
                publishRebufferProgress(AudioLookaheadPolicy.rebufferProgress(
                    lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: aOut.currentTimeSeconds,
                    resumeLeadSeconds: holdResumeLead),
                    flag: false)
                let withoutAudio = newestReadVideoPtsSec - videoPtsAtLastAudioSec
                if withoutAudio >= AudioLookaheadPolicy.missingAudioSeconds, lead < holdResumeLead {
                    let videoLead = newestReadVideoPtsSec - aOut.currentTimeSeconds
                    EngineLog.emit(
                        "[SWHost] the source has no audio here (audio lead \(String(format: "%.2f", lead))s); "
                        + "resuming clock on \(String(format: "%.2f", videoLead))s of video",
                        category: .swPlayback
                    )
                } else {
                    EngineLog.emit(
                        "[SWHost] rebuffered to \(String(format: "%.2f", lead))s audio lead; "
                        + "resuming clock",
                        category: .swPlayback
                    )
                }
            case .none:
                if rebuffering {
                    // A host `play()` or `setRate` in the hold starts the clock again. On demand the hold
                    // waits for its whole lead, so the clock goes back to standing.
                    if directLiveSource == nil, aOut.isCommandedToRun { aOut.pause() }
                    publishRebufferProgress(AudioLookaheadPolicy.rebufferProgress(
                        lastFedAudioPTS: lastEnqueuedAudioPtsSec, clockSeconds: aOut.currentTimeSeconds,
                        resumeLeadSeconds: holdResumeLead))
                }
            }
        }

        // Anchor the clock on a video packet. SWClockAnchorPolicy keeps the load anchor unless the
        // source joined mid-stream, so the frames already queued still present. Shared by the
        // undecodable-audio fallback and the #337 parked-gate exit.
        func armFromVideoPacket(_ packet: UnsafeMutablePointer<AVPacket>, _ aOut: AudioOutput) {
            // #107: a mid-stream-joined source delivers first samples far past the load
            // anchor; anchor at the packet PTS so they ever present (see SWClockAnchorPolicy).
            let pktPtsSec = (packet.pointee.pts != Int64.min && videoTimeBaseSeconds > 0)
                ? Double(packet.pointee.pts) * videoTimeBaseSeconds : Double.nan
            let resolution = SWClockAnchorPolicy.resolve(
                initialSeconds: initialClockTime.seconds, firstSampleSeconds: pktPtsSec, isLive: isLive)
            armClock(aOut, resolution: resolution, initialClockTime: initialClockTime,
                     rate: currentRate(), onClockAnchored: onClockAnchored)
            markClockArmed()
        }

        func switchAudioInPlace(to pick: LiveAudioSelection.Snapshot) {
            takenAudioPick = pick.revision
            alternateAudioStreams[audioStreamIndex] = audioTimeBaseSeconds
            alternateAudioStreams.removeValue(forKey: pick.streamIndex)
            let previous = audioStreamIndex
            alternateFolds.swap(playing: pick.streamIndex, outgoing: previous, fold: &timelineFold)
            audioDecoder = pick.decoder
            audioStreamIndex = pick.streamIndex
            audioTimeBaseSeconds = pick.timeBaseSeconds
            guard let aOut = audioOutput, let aDec = audioDecoder else { return }
            let clock = aOut.currentTimeSeconds
            aOut.flush()
            lastEnqueuedAudioPtsSec = .nan
            let start = clockArmed() && clock.isFinite ? clock + LiveSoundBacklog.switchLeadSeconds : .infinity
            let kept = soundBacklog.packets(of: pick.streamIndex, from: start)
            let epoch = aOut.epoch
            let generation = seekGeneration()
            let tapSink = audioTapSink()
            for packet in kept {
                let buffers = aDec.decode(packet: packet)
                let accepted = buffers.filter { aOut.enqueue(sampleBuffer: $0, ifEpoch: epoch) }
                // A flush refuses every buffer after it, so the tap follows the renderer here too.
                if let tapSink, accepted.count == buffers.count {
                    for buffer in aDec.tapBuffers(for: packet, produced: buffers) { tapSink(buffer) }
                }
                if let last = accepted.last {
                    let pts = CMSampleBufferGetPresentationTimeStamp(last)
                    if pts.isValid {
                        if decoupleAudio {
                            lastEnqueuedAudioPtsSec = pts.seconds
                            if !timelineFold.audioFoldIsProvisional { videoPtsAtLastAudioSec = newestReadVideoPtsSec }
                        }
                        diagAudioPtsSec = pts.seconds
                        diagAudioPtsGeneration = generation
                    }
                }
                var owned: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&owned)
            }
            EngineLog.emit(
                "[SWHost] live audio switched in place without a ring: stream \(previous) -> \(pick.streamIndex) "
                + "(clock=\(String(format: "%.2f", clock))s, \(kept.count) kept packets fed from the backlog)",
                category: .swPlayback)
        }

        func demuxIteration() -> Bool {
            // A valid EOF/error can be queued for MainActor just before a newer seek supersedes
            // it. Keep the VOD consumer parked (without duplicate callbacks), not permanently
            // exited, so that newer generation still has a loop to consume its retained packets.
            if !isLive, terminalGeneration.shouldPark(generation: seekGeneration()) {
                condition.lock()
                while terminalGeneration.shouldPark(generation: seekGeneration()), !stopRequested() {
                    autoreleasepool {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                    }
                }
                condition.unlock()
                return !stopRequested()
            }
            // AE#491 round 2: the seek window is part of this park, not a second one. Keyed on it,
            // the loop stands still from the generation bump until the source and the clock are
            // both at the target, so nothing it does can be measured against, or fed from, the
            // position the seek left behind.
            if !SeekWindow.loopMayRead(isPlaying: isPlaying(), windowOpen: seekWindowOpen()) {
                condition.lock()
                while !SeekWindow.loopMayRead(isPlaying: isPlaying(), windowOpen: seekWindowOpen()),
                      !stopRequested() {
                    autoreleasepool {
                        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                    }
                }
                condition.unlock()
                return true
            }

            if let pick = audioSelection?.snapshot, pick.revision != takenAudioPick {
                switchAudioInPlace(to: pick)
            }

            if decoupleAudio {
                // Parked packets are pre-seek stale once the generation moves; the seek path
                // has already flushed decoders and re-anchored the clock.
                let gen = seekGeneration()
                if gen != parkedSeekGeneration {
                    parkedSeekGeneration = gen
                    freeParkedVideo()
                    lastEnqueuedAudioPtsSec = .nan
                    diagAudioPtsSec = .nan
                    diagAudioPtsGeneration = gen
                    if rebuffering { noteRebuffering(false) }
                    rebuffering = false
                    // The lead is zero again after a seek, so the latch has to earn itself back:
                    // keeping it set pauses the clock for a rebuffer on the first post-seek check.
                    pauseArmOpen = false
                }
                if backgroundAudioOnly() {
                    // A full parked queue cannot drain off-screen. Retire it before any read gate,
                    // then let the audio branch below pace on its own renderer. Applying the
                    // foreground gate here would repeatedly return from a wait that background skips.
                    freeParkedVideo()
                    releaseRebufferHold("background audio-only uses audio renderer pacing")
                    // The sound has played on by now, so the first picture after the return is no start.
                    pendingStartLead = nil
                } else {
                    drainParkedVideoNonblocking()
                    applyAudioClockAction()
                    // Read gate: stop pulling once decoded audio holds its target lead. The FIFO cap
                    // is the memory backstop, not the pacing rule - what bounds the lead has to be
                    // the lead itself, or the effective ceiling becomes "however many seconds of
                    // video fit in 256 packets" and moves with frame rate.
                    if readGateHolds() {
                        waitForRenderer(.readGate)
                        return true
                    }
                }
            }

            let genBeforeRead = seekGeneration()
            // AE#492: captured before the read, so a flush that lands during it retires this packet
            // inside the decoder rather than leaving the caller to re-check a value it cannot hold
            // across the call.
            var epochBeforeRead = videoDecoder.feedEpoch
            // Audit DEC-106: the audio side of the same rule, compared under the output's lock by `enqueue`.
            let audioEpochBeforeRead = audioOutput?.epoch ?? 0
            // And the producer's own: a seek's flush that lands between the generation check below and
            // the feed would let a pre-seek packet re-anchor the APAC bridge for the whole post-seek run.
            let audioFeedEpochBeforeRead = audioDecoder?.feedEpoch ?? 0
            let packet: UnsafeMutablePointer<AVPacket>?
            do {
                if let readAhead {
                    let readyVideo = parkedVideo.first.map { mayDecodeVideoPacket($0) } ?? false
                    if directLiveSource != nil {
                        // The empty-source wait may last indefinitely; publish the final drain
                        // before sleeping so SWDiag does not retain an already-consumed packet.
                        diag?.update(lastAudioPts: diagAudioPtsSec, parked: parkedVideo.count,
                                     rebuffering: rebuffering, generation: diagAudioPtsGeneration)
                    }
                    let maximumWait: TimeInterval?
                    if parkedVideo.isEmpty {
                        // AE#1121, AE#1401: the loop wakes when its clock would reach the underrun
                        // point, so the pause at the top of the next iteration catches a stalled
                        // source. Background audio never takes that pause, so it keeps sleeping until
                        // data arrives.
                        maximumWait = AudioLookaheadPolicy.sourceWaitSeconds(
                            clockArmed: clockArmed(),
                            clockRunning: isPlaying() && !backgroundAudioOnly()
                                && (audioOutput?.rate ?? 0) != 0,
                            lastFedAudioPTS: lastEnqueuedAudioPtsSec,
                            clockSeconds: audioOutput?.currentTimeSeconds ?? .nan,
                            rate: currentRate(),
                            pauseLeadSeconds: directLiveSource != nil || pauseArmOpen
                                ? AudioLookaheadPolicy.underrunPauseLeadSeconds
                                : AudioLookaheadPolicy.starvedLeadSeconds)
                    } else if directLiveSource != nil {
                        maximumWait = readyVideo ? 0 : 0.01
                    } else {
                        maximumWait = rebuffering ? nil : Self.parkedVideoReadWaitSeconds
                    }
                    let audioPick = takenAudioPick
                    packet = try readAhead.read(
                        isCurrent: { admitsRead(genBeforeRead) },
                        maximumWait: AudioLookaheadPolicy.onDemandWait(
                            maximumWait, inRebufferHold: rebuffering && directLiveSource == nil),
                        // A pick ends a wait on an empty source too; the host wakes it.
                        keepsWaiting: { audioSelection.map { $0.snapshot.revision == audioPick } ?? true }
                    )?.makeAVPacket()
                } else {
                    if replayGeneration != genBeforeRead {
                        replayReader?.reset()
                        replayGeneration = genBeforeRead
                    }
                    if let replayReader {
                        packet = try replayReader.read(isCurrent: { admitsRead(genBeforeRead) }) {
                            try demuxer.readPacket(isCurrent: { admitsRead(genBeforeRead) })
                        }
                    } else {
                        packet = try demuxer.readPacket(isCurrent: { admitsRead(genBeforeRead) })
                    }
                }
            } catch {
                // Stop/seek cancellation is not a playback failure, including a normal .closed
                // returned by the packet source during teardown. Errors belong to the read's
                // captured host generation, just like packets and EOF.
                guard admitsRead(genBeforeRead) else { return !stopRequested() }
                if case SoftwarePacketReadAhead.ReadError.interrupted = error { return true }
                if case SoftwarePacketReadAhead.ReadError.idle = error {
                    diag?.update(lastAudioPts: diagAudioPtsSec, parked: parkedVideo.count,
                                 rebuffering: rebuffering, generation: diagAudioPtsGeneration)
                    return true
                }
                EngineLog.emit("[SWHost] demux read failed: \(error)", category: .swPlayback)
                if terminalGeneration.record(genBeforeRead) {
                    // AE#1180: a sample the keys do not cover keeps its own kind, so a host asks for keys.
                    onError("Playback error: \(error.localizedDescription)", genBeforeRead,
                            PlaybackErrorKind.decryptionKind(of: error))
                }
                return !isLive
            }

            // Admit every result BEFORE interpreting nil as EOF. Otherwise an old read can drain
            // or end the new seek generation without ever reaching the old packet-only gate.
            guard admitsRead(genBeforeRead) else {
                if let packet { av_packet_unref(packet); av_packet_free_safe(packet) }
                return !stopRequested()
            }
            guard let packet else {
                // Play the parked tail out before the flush: nothing more will arrive, the queues
                // must drain to end-of-media. The wait lifts a rebuffer hold on its own - held,
                // the clock would never take the tail and end-of-media would never be reached.
                // What the audio producer still holds (the APAC encoder's last packets) goes in
                // first, so the drain below plays it too.
                if let aDec = audioDecoder, let aOut = audioOutput {
                    for buf in aDec.endOfStream() {
                        guard aOut.enqueue(sampleBuffer: buf, ifEpoch: audioEpochBeforeRead) else { break }
                    }
                }
                releaseRebufferHold("end of media, nothing left to rebuffer from")
                lateParkedTail = nil
                waitForRenderer(.drainAll)
                guard admitsRead(genBeforeRead) else { return !stopRequested() }
                if let late = lateParkedTail {
                    EngineLog.emit(
                        "[SWHost] end of media: \(late.count) parked video packets lie behind the clock "
                        + "(newest \(String(format: "%.3f", late.newest))s, clock \(String(format: "%.3f", late.clock))s); "
                        + "freeing them instead of waiting for the renderer",
                        category: .swPlayback)
                }
                freeParkedVideo()
                // The dual-layer decoder's flush drops what its sessions and the GPU still hold,
                // which here is the last frames of the stream: hand those over first.
                videoDecoder.drainForEndOfStream()
                videoDecoder.flush()
                framePipeline?.settle()
                audioDecoder?.flush()
                renderer.drainReorderBuffer()
                // The decoder's threads held these frames until the drain, so they are not shown yet.
                if !isLive, let newest = renderer.newestEnqueuedPtsSeconds {
                    waitForRenderer(.lastFrames(EndOfMediaTail(
                        lastFrameSeconds: newest, clockSeconds: audioOutput?.currentTimeSeconds ?? .nan)))
                    guard admitsRead(genBeforeRead) else { return !stopRequested() }
                }
                if terminalGeneration.record(genBeforeRead) { onEnd(genBeforeRead) }
                return !isLive
            }

            // AE#560: record before any branch. The DVR ring append further down sits inside
            // `if let ring`, so a tap placed there would silently do nothing for a live session
            // loaded without dvrWindowSeconds.
            recordingTap(packet)

            let streamIdx = packet.pointee.stream_index

            // A stream the source adds after the open is kept too, as in the DVR reader.
            if isLive, audioStreamIndex >= 0 {
                if audioSelection != nil, let timeBase = Self.lateAudioTimeBase(
                    of: streamIdx, played: audioStreamIndex, videoStreamIndex: videoStreamIndex,
                    kept: alternateAudioStreams, demuxer: demuxer) {
                    alternateAudioStreams[streamIdx] = timeBase
                    onLateAudioStream(streamIdx, timeBase)
                    lateTimes.add(streamIdx, timeBaseSeconds: timeBase)
                }
                lateTimes.fill(packet)
            }

            if isLive {
                timelineFold.ignoresShortBackwardSteps = replayContext.isConnectionRecent()
                alternateFolds.ignoresShortBackwardSteps = timelineFold.ignoresShortBackwardSteps
            }
            if streamIdx != audioStreamIndex, let tbSec = alternateAudioStreams[streamIdx] {
                let awaitingAnchor = videoStreamIndex >= 0 ? !timelineFold.hasObservedVideo : !timelineFold.hasObserved
                if foldTimeline, awaitingAnchor {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                if ticks != Int64.min, tbSec > 0 {
                    let rawSeconds = Double(ticks) * tbSec
                    let offset = foldTimeline
                        ? alternateFolds.offsetSeconds(for: streamIdx, rawSeconds: rawSeconds,
                                                       playing: timelineFold)
                        : 0
                    soundBacklog.keep(packet, stream: streamIdx, seconds: rawSeconds - offset,
                                      offsetTicks: SourceTimestampBounds.roundedTicks(offset / tbSec))
                    if isLive {
                        let presenceRaw = foldTimeline
                            ? alternateFolds.alignedRawSeconds(for: streamIdx, rawSeconds: rawSeconds)
                            : rawSeconds
                        audioPresence?.audio(streamIdx, raw: presenceRaw)
                    }
                }
                av_packet_unref(packet)
                av_packet_free_safe(packet)
                return true
            }

            // Discontinuity runs before any timestamp read. Each stream folds its own seams (AE#1053).
            let foldStream: LiveTimelineFold.Stream = streamIdx == audioStreamIndex ? .audio : .video
            if foldTimeline, streamIdx == videoStreamIndex, packet.pointee.pts != Int64.min,
               (packet.pointee.flags & AV_PKT_FLAG_CORRUPT) != 0 {
                lastDamagedVideoSeconds = Double(packet.pointee.pts) * videoTimeBaseSeconds
            }
            if foldTimeline, streamIdx == videoStreamIndex || streamIdx == audioStreamIndex,
               packet.pointee.pts != Int64.min {
                let tbSec = foldStream == .video ? videoTimeBaseSeconds : audioTimeBaseSeconds
                if tbSec > 0, foldStream == .video {
                    alternateFolds.observeVideo(rawSeconds: Double(packet.pointee.pts) * tbSec)
                }
                if tbSec > 0, let seam = timelineFold.observe(foldStream, rawSeconds: Double(packet.pointee.pts) * tbSec) {
                    if seam.stream == .video, !seam.takenBack, !seam.isInitialAlignment, isLive,
                       abs(seam.deltaSeconds) >= LiveTimelineFold.thresholdSeconds {
                        audioPresence?.videoClockStepped(by: seam.deltaSeconds, atSeconds: seam.rawSeconds - seam.offsetSeconds)
                        onAudioProgram()
                    }
                    if seam.flushesDecoders(lastDamagedVideoSeconds: lastDamagedVideoSeconds) {
                        // The video decoder is flushed where the first post-seam packet reaches it, not
                        // here: the parked pre-seam tail has to be decoded first, and waiting for it on
                        // this thread read no audio for as long as the FIFO held (~3.5 s on a 4 s lead,
                        // measured down to 0.33 s of audio lead at every seam). See `videoSeamPending`.
                        videoSeamPending = true
                        audioDecoder?.flush()
                    }
                    if loggedSeamCount < LiveTimelineFold.loggedSeamCap {
                        loggedSeamCount += 1
                        EngineLog.emit(LiveTimelineFold.logLine(seam, number: loggedSeamCount, route: "demux"),
                                       category: .swPlayback)
                    }
                }
            }
            if foldTimeline, streamIdx == (videoStreamIndex >= 0 ? videoStreamIndex : audioStreamIndex), packet.pointee.pts != Int64.min {
                let tbSec = videoStreamIndex >= 0 ? videoTimeBaseSeconds : audioTimeBaseSeconds
                recordingFoldAxis?.note(offset: timelineFold.offsetSeconds(for: videoStreamIndex >= 0 ? .video : .audio),
                                        rawSeconds: Double(packet.pointee.pts) * tbSec)
            }
            let discontinuityOffsetSec = timelineFold.offsetSeconds(for: foldStream)

            // Before the packet is folded: the aligned raw time tells which side of a clock step it is on.
            if isLive, let audioPresence, packet.pointee.pts != Int64.min {
                if streamIdx == videoStreamIndex {
                    let raw = Double(packet.pointee.pts) * videoTimeBaseSeconds
                    audioPresence.video(atSeconds: raw - discontinuityOffsetSec,
                                        raw: timelineFold.alignedRawSeconds(for: .video, rawSeconds: raw))
                } else if streamIdx == audioStreamIndex {
                    let raw = Double(packet.pointee.pts) * audioTimeBaseSeconds
                    audioPresence.audio(streamIdx, raw: timelineFold.alignedRawSeconds(for: .audio, rawSeconds: raw))
                }
            }

            // Apply discontinuity offset to timestamps in-place; converts seconds to stream TB ticks.
            if foldTimeline, discontinuityOffsetSec != 0 {
                let tbSec = (streamIdx == videoStreamIndex)
                    ? videoTimeBaseSeconds : audioTimeBaseSeconds
                if tbSec > 0 {
                    // Audit NAT-101: the offset spans twice the input range and converts per stream
                    // base, so a packet on the far side of a seam can still leave Int64.
                    let offsetTicks = SourceTimestampBounds.roundedTicks(discontinuityOffsetSec / tbSec)
                    packet.pointee.pts = SourceTimestampBounds.shifted(packet.pointee.pts, back: offsetTicks)
                    packet.pointee.dts = SourceTimestampBounds.shifted(packet.pointee.dts, back: offsetTicks)
                }
            }

            // Folded above, so it is kept as it is.
            if audioSelection != nil, streamIdx == audioStreamIndex, audioTimeBaseSeconds > 0 {
                let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                if ticks != Int64.min {
                    soundBacklog.keep(packet, stream: streamIdx, seconds: Double(ticks) * audioTimeBaseSeconds)
                }
            }

            // AE#514: on the folded axis the clock runs on, which is what the sampler reads the playhead off.
            if let playedMedia, streamIdx == videoStreamIndex || streamIdx == audioStreamIndex {
                let tbSec = streamIdx == videoStreamIndex ? videoTimeBaseSeconds : audioTimeBaseSeconds
                let ticks = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                if ticks != Int64.min, tbSec > 0 {
                    playedMedia.record(streamIdx == videoStreamIndex ? .video : .audio,
                                       pts: Double(ticks) * tbSec, bytes: Int(packet.pointee.size))
                }
            }

            // Fill ring before decode so the ring holds every packet. Audio appended for sync; only video keyframes tagged for eviction alignment.
            if isLive {
                let isVideo = streamIdx == videoStreamIndex
                let isAudio = streamIdx == audioStreamIndex
                if isVideo || isAudio {
                    let tbSec = isVideo ? videoTimeBaseSeconds : audioTimeBaseSeconds
                    let rawPts = packet.pointee.pts
                    if rawPts != Int64.min, tbSec > 0 {
                        let ptsSec = Double(rawPts) * tbSec
                        noteEdge(ptsSec)
                        if let ring {
                            let isKey = isVideo && (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
                            if let data = packet.pointee.data, packet.pointee.size > 0 {
                                // Append is a small file write; off-main and
                                // internally locked, so it never touches the
                                // decoders' state. Best-effort: a write failure
                                // just shrinks the rewind window, it must not
                                // stall live playback.
                                try? ring.append(pts: ptsSec, isKeyframe: isKey, isVideo: isVideo,
                                                 bytes: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size)))
                            }
                        }
                    }
                }
            }

            if liveJoinAwaitsKeyframe {
                if clockArmed() || backgroundAudioOnly() {
                    liveJoinAwaitsKeyframe = false
                } else if streamIdx == videoStreamIndex, packet.pointee.flags & AV_PKT_FLAG_KEY != 0 {
                    liveJoinAwaitsKeyframe = false
                    let keyPts = packet.pointee.pts != Int64.min
                        ? Double(packet.pointee.pts) * videoTimeBaseSeconds : Double.nan
                    liveJoinKeyframePts = keyPts
                    if liveJoinDroppedPackets > 0 {
                        // Not before: during the wait the fold tells a jump of the source from a long wait.
                        timelineFold.startAudioAgain()
                        EngineLog.emit(
                            "[SWHost] live join starts on the first keyframe: dropped \(liveJoinDroppedPackets) audio "
                            + "packets (\(String(format: "%.2f", keyPts - liveJoinFirstDroppedPts))s) before it, "
                            + "keyframe pts=\(String(format: "%.2f", keyPts))",
                            category: .swPlayback
                        )
                    }
                } else if streamIdx == audioStreamIndex {
                    let now = ProcessInfo.processInfo.systemUptime
                    let pts = packet.pointee.pts != Int64.min
                        ? Double(packet.pointee.pts) * audioTimeBaseSeconds : Double.nan
                    if liveJoinDropStartedAt == nil {
                        liveJoinDropStartedAt = now
                        liveJoinFirstDroppedPts = pts
                    }
                    if SoftwareLiveJoinPolicy.dropsAudioBeforeFirstKeyframe(
                        waited: now - (liveJoinDropStartedAt ?? now),
                        droppedSpanSeconds: pts - liveJoinFirstDroppedPts) {
                        liveJoinDroppedPackets += 1
                        av_packet_unref(packet)
                        av_packet_free_safe(packet)
                        return true
                    }
                    liveJoinAwaitsKeyframe = false
                    EngineLog.emit(
                        "[SWHost] live join found no keyframe after \(liveJoinDroppedPackets) audio packets; "
                        + "starting on the audio",
                        category: .swPlayback
                    )
                }
            } else if liveJoinKeyframePts.isFinite, streamIdx == audioStreamIndex {
                if clockArmed() {
                    liveJoinKeyframePts = .nan
                } else if packet.pointee.pts != Int64.min {
                    let pts = Double(packet.pointee.pts) * audioTimeBaseSeconds
                    if SoftwareLiveJoinPolicy.dropsAudioBehindFirstKeyframe(
                        audioPts: pts, keyframePts: liveJoinKeyframePts) {
                        timelineFold.startAudioAgain()
                        if !liveJoinLateAudioLogged {
                            liveJoinLateAudioLogged = true
                            EngineLog.emit(
                                "[SWHost] live join drops late audio from pts=\(String(format: "%.2f", pts)), "
                                + "\(String(format: "%.2f", liveJoinKeyframePts - pts))s before its keyframe",
                                category: .swPlayback
                            )
                        }
                        av_packet_unref(packet)
                        av_packet_free_safe(packet)
                        return true
                    }
                }
            }

            if streamIdx == videoStreamIndex {
                // Background audio-only: drop video, don't gate on the non-draining display layer.
                if backgroundAudioOnly() {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    // What is parked is behind a hole now: the foreground return flushes the decoder and
                    // reads on from here. Keeping it would hand the decoder packets that no longer
                    // follow what it last saw, and leave the ledger describing keyframes that are gone.
                    freeParkedVideo()
                    return true
                }
                if decoupleAudio {
                    // Park; the drains at the iteration top and the bounded-park gate feed the
                    // renderer. Ownership moves to the FIFO - no free here.
                    let bytes = DirectLiveAudioReadAhead.packetBytes(packet)
                    if directLiveSource != nil {
                        waitForRenderer(.packetCapacity(bytes))
                        // A capacity wait can cross stop, foreground or generation changes.
                        guard admitsRead(genBeforeRead), !backgroundAudioOnly() else {
                            av_packet_unref(packet)
                            av_packet_free_safe(packet)
                            return !stopRequested()
                        }
                    }
                    parkedVideoBytes += bytes
                    noteVideoPacketParked(packet)
                    if let t = keyframeTime(of: packet) { lastReadVideoSec = t.pts }
                    let readTs = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
                    if readTs != Int64.min, videoTimeBaseSeconds > 0 {
                        lastReadVideoAnySec = Double(readTs) * videoTimeBaseSeconds
                        if packet.pointee.pts != Int64.min {
                            firstPicturePtsSec = AudioLookaheadPolicy.firstPicture(
                                firstPicturePtsSec, videoRead: lastReadVideoAnySec,
                                awaitsKeyframe: liveJoinAwaitsKeyframe)
                            let previousVideoPtsSec = newestReadVideoPtsSec
                            newestReadVideoPtsSec = newestReadVideoPtsSec.isNaN
                                ? lastReadVideoAnySec : max(newestReadVideoPtsSec, lastReadVideoAnySec)
                            videoPtsAtLastAudioSec = AudioLookaheadPolicy.audioMark(
                                videoPtsAtLastAudioSec, videoSteppedFrom: previousVideoPtsSec, to: newestReadVideoPtsSec)
                        }
                    }
                    if videoSeamPending {
                        videoSeamPending = false
                        seamParkedPackets.insert(packet)
                    }
                    parkedVideo.append(packet)
                    // Broken-audio clock-arming fallback still applies (decoupleAudio only
                    // requires a DECLARED audio track, not a producing one). The stream that
                    // produces NO packets at all is #337's case and exits at the read gate.
                    if !clockArmed(), let aOut = audioOutput,
                       audioPacketsSeen >= audioFirstBufferPacketBudget, !audioBuffersProduced {
                        armFromVideoPacket(packet, aOut)
                    }
                    drainParkedVideoNonblocking()
                    return true
                }
                noteVideoPacketParked(packet)
                // Back-pressure via SampleBufferRenderer.isReadyForMoreMediaData (not the deprecated layer property). Park on condition while paused to avoid 200 Hz CPU spin.
                // Queue readiness plus the FEL-only look-ahead cap. Hold the compressed packet here,
                // rather than letting an asynchronous decode allocate another composed buffer.
                while !mayDecodeVideoPacket(packet) && !stopRequested() && !backgroundAudioOnly() {
                    // A seek can move the clock backwards while this compressed FEL packet is
                    // held. Leave the wait so the generation check below discards it immediately.
                    if Self.isDualLayer(videoDecoder), seekGeneration() != genBeforeRead { break }
                    autoreleasepool {
                        if !isPlaying() {
                            condition.lock()
                            while !isPlaying() && !stopRequested() {
                                autoreleasepool {
                                    _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                                }
                            }
                            condition.unlock()
                        } else {
                            // #337: this loop is the only reader, so an unarmed clock here is a
                            // deadlock and not latency: the renderer waits for the clock, the clock
                            // waits for a selected-stream audio buffer, and that packet is behind
                            // this park. Anchor on the video the renderer is holding instead.
                            if SWClockAnchorPolicy.shouldArmFromParkedVideo(
                                clockArmed: clockArmed(),
                                isPlaying: isPlaying(),
                                rendererReadyForMoreData: renderer.isReadyForMoreMediaData,
                                audioArmingStillPossible: false),
                               let aOut = audioOutput {
                                EngineLog.emit(
                                    "[SWHost] clock unarmed at the video gate: the selected audio stream "
                                    + "(index \(audioStreamIndex)) has produced nothing by the renderer's "
                                    + "fill point (audioPacketsSeen=\(audioPacketsSeen)); anchoring on video",
                                    category: .swPlayback
                                )
                                armFromVideoPacket(packet, aOut)
                            }
                            Thread.sleep(forTimeInterval: 0.005)
                        }
                    }
                }
                // Entered background while parked on back-pressure: drop this frame.
                if backgroundAudioOnly() {
                    noteVideoPacketDropped(packet)
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                if stopRequested() {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return false
                }
                // Lockstep route: nothing is parked, so the seam is applied right before its packet.
                if videoSeamPending {
                    videoSeamPending = false
                    applyVideoSeam()
                }
                // A recovery flush can land during the wait. The packet in hand is still current, and the
                // epoch read before the read would make the decoder refuse it; if it is the keyframe the
                // gate waits for, the picture would wait another group of pictures. Read again here, before
                // the generation check: a seek bumps the generation before it flushes the decoder, so an
                // epoch read ahead of a seek's flush is refused by the decoder, and one read after it is
                // behind a generation check that fails.
                epochBeforeRead = videoDecoder.feedEpoch
                // Re-check generation after the back-pressure wait (seek can land there; pre-seek packet would clear skip thresholds).
                if seekGeneration() != genBeforeRead {
                    noteVideoPacketDropped(packet)
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                let verdict = recoveryGate(packet)
                if verdict == .drop {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                noteVideoFed(genBeforeRead, keyframeTime(of: packet)?.pts)
                noteVideoPacketDecoded(packet)
                videoDecoder.decode(packet: packet, epoch: epochBeforeRead)
                reassertGateIfRefused(verdict, epoch: epochBeforeRead)
                // Video-only / undecodable audio fallback: arm clock off first video packet (no buffer within the producer's first-buffer budget = decoder not recovering).
                if !clockArmed(), let aOut = audioOutput,
                   audioDecoder == nil || (audioPacketsSeen >= audioFirstBufferPacketBudget && !audioBuffersProduced) {
                    armFromVideoPacket(packet, aOut)
                }
            } else if streamIdx == audioStreamIndex, let aDec = audioDecoder, let aOut = audioOutput {
                // Background audio-only: the video gate is bypassed, so pace on the audio renderer to avoid
                // buffering the rest of the file. Park on condition while paused (same shape as the video gate).
                if backgroundAudioOnly() {
                    while !aOut.isReadyForMoreMediaData && !stopRequested() && backgroundAudioOnly() {
                        autoreleasepool {
                            if !isPlaying() {
                                condition.lock()
                                while !isPlaying() && !stopRequested() {
                                    autoreleasepool {
                                        _ = condition.wait(until: Date(timeIntervalSinceNow: 0.5))
                                    }
                                }
                                condition.unlock()
                            } else {
                                Thread.sleep(forTimeInterval: 0.005)
                            }
                        }
                    }
                    if stopRequested() {
                        av_packet_unref(packet)
                        av_packet_free_safe(packet)
                        return false
                    }
                }
                // AE#491: the video branch discards a pre-seek packet here and audio has to do the
                // same. `audioOutput.flush()` has already emptied the queue these buffers would
                // join, and their PTS is the marker `applyAudioClockAction` measures the lead
                // against: one pre-seek buffer past this point reads as a lead the size of the
                // seek and pauses the clock for a rebuffer that is not happening.
                if seekGeneration() != genBeforeRead {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                audioPacketsSeen += 1
                let buffers = aDec.decode(packet: packet, epoch: audioFeedEpochBeforeRead)
                if !buffers.isEmpty { audioBuffersProduced = true }
                let tapSink = audioTapSink()
                // The flush can also land inside `decode`, so the buffers are checked out again.
                if seekGeneration() != genBeforeRead {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    return true
                }
                for buf in buffers {
                    guard aOut.enqueue(sampleBuffer: buf, ifEpoch: audioEpochBeforeRead) else {
                        av_packet_unref(packet)
                        av_packet_free_safe(packet)
                        return true
                    }
                }
                // #95: mirrored behind the accept, so a refused buffer is not transcribed. The tap
                // transcribes PCM, so a producer that hands the renderer compressed audio decodes it here.
                if let tapSink {
                    for buf in aDec.tapBuffers(for: packet, produced: buffers) { tapSink(buf) }
                }
                if let last = buffers.last {
                    let pts = CMSampleBufferGetPresentationTimeStamp(last)
                    if pts.isValid {
                        if decoupleAudio {
                            lastEnqueuedAudioPtsSec = pts.seconds
                            if !timelineFold.audioFoldIsProvisional { videoPtsAtLastAudioSec = newestReadVideoPtsSec }
                        }
                        diagAudioPtsSec = pts.seconds
                        diagAudioPtsGeneration = genBeforeRead
                    }
                }
                // Arm clock on first decoded audio buffer; latch so subsequent packets don't snap clock back.
                if !clockArmed(), !buffers.isEmpty {
                    // #107: anchor at the buffer PTS when it lies far past the load anchor
                    // (mid-stream-joined source); aligned sources keep the anchor verbatim.
                    let firstPts = CMSampleBufferGetPresentationTimeStamp(buffers[0])
                    let resolution = SWClockAnchorPolicy.resolve(
                        initialSeconds: initialClockTime.seconds,
                        firstSampleSeconds: firstPts.isValid ? firstPts.seconds : Double.nan, isLive: isLive)
                    armClock(aOut, resolution: resolution, initialClockTime: initialClockTime,
                             rate: currentRate(), onClockAnchored: onClockAnchored)
                    markClockArmed()
                }
            } else if subtitleStreamIndices.contains(streamIdx), let sink = subtitleTapSink() {
                // #112 rework: hand embedded subtitle packets to the tap sink (copies the payload
                // into the session's SubtitlePacketStore). The SW host applies no stream discard,
                // so these packets were already being read and dropped here.
                sink(streamIdx, packet,
                     subtitleTimeBases[streamIdx] ?? AVRational(num: 1, den: 1000),
                     splitDisplaySetSubtitleStreamIndices.contains(streamIdx))
            }

            av_packet_unref(packet)
            av_packet_free_safe(packet)
            return true
        }

        while !stopRequested() {
            let keepGoing: Bool = autoreleasepool {
                demuxIteration()
            }
            diag?.update(lastAudioPts: diagAudioPtsSec,
                         parked: parkedVideo.count,
                         rebuffering: rebuffering,
                         generation: diagAudioPtsGeneration)
            if !keepGoing { break }
        }
        freeParkedVideo()
    }

    // MARK: - Time updates

    nonisolated static func displayResidentRanges(_ ranges: [ClosedRange<Double>],
                                                  sessionZeroSeconds: Double) -> [ClosedRange<Double>] {
        guard sessionZeroSeconds.isFinite else { return [] }
        let zero = max(0, sessionZeroSeconds)
        return ranges.compactMap { range in
            let start = max(0, range.lowerBound - zero), end = range.upperBound - zero
            return start.isFinite && end.isFinite && start < end ? start...end : nil
        }
    }

    /// Also runs while paused, independently of rendered-time events. At most one bounded
    /// metadata calculation is pending. Cached seeks keep the last valid spans; a miss clears
    /// them at the actual discard decision. Seek/stop invalidate any pre-operation result.
    private func sampleResidentRanges() {
        guard !isLive, !stopRequested, !seekInFlight,
              let source = vodPacketReadAhead else { return }
        let zero = clockSessionZero
        residentRangePublication.sample {
            Self.displayResidentRanges(source.residentRanges, sessionZeroSeconds: zero)
        } publish: { [weak self] ranges in
            guard let self, self.vodPacketReadAhead === source, !self.stopRequested,
                  self.clockSessionZero == zero else { return }
            if self.residentRanges != ranges { self.residentRanges = ranges }
        }
    }

    private func startTimeUpdates() {
        timeTimer = Timer.publish(every: 0.25, on: .main, in: .common)
            .autoconnect()
            .sink { [weak self] _ in
                guard let self else { return }
                // Independent of the clock below: a seek in flight must not defer the one check.
                self.checkSurfaceVisibilityIfDue()
                self.sampleResidentRanges()
                self.followGrowingDuration()
                guard let aOut = self.audioOutput else { return }
                self.pollAudioRendererStatus(aOut.renderer.status)
                // Counted while the queue is healthy: by the time a recovery trigger arrives the queue
                // has failed or been flushed, and the frames the clock passed would be uncounted.
                _ = self.renderer.presentedFrameCount(clockSeconds: aOut.currentTimeSeconds)
                // #254: a reposition in flight holds `currentTime` at its target; the synchronizer is
                // still on the pre-seek anchor and would drag the published position backwards.
                guard !self.seekInFlight, self.failure == nil else { return }
                let raw = aOut.currentTimeSeconds
                self.emitDiagIfDue(clock: raw)
                // AE#724: until the first sample arms it, the synchronizer still reads 0, and a paused
                // resume would publish that over the anchor load() set.
                if !self.isLive, !self.clockArmed { return }
                self.publishPosition(clockSeconds: raw)
                // Feed the live edge; publishLiveWindow in the engine reads currentTime for the playhead.
                if self.isLive, let edge = self.liveEdgeSessionTime {
                    self.onLiveEdge?(edge)
                }
            }
    }

    private func publishPosition(clockSeconds raw: Double) {
        // A live join below the 33-bit wrap runs on negative times (`SWClockAnchorPolicy.resolve`).
        guard raw.isFinite, raw >= 0 || isLive else { return }
        vodPacketReadAhead?.updatePlayhead(raw)
        directLiveReadAhead?.packets.updatePlayhead(raw)
        // Raw clock = source/subtitle axis; published alongside the mapped position (#107).
        sourceClockSeconds = raw
        // Live: subtract sessionStartPts to convert to "seconds since first frame"; VOD
        // subtracts the anchor's session zero (0 for zero-based sources, #107).
        if isLive {
            let start: Double = {
                liveEdgeLock.lock(); defer { liveEdgeLock.unlock() }
                return sessionStartPts.isFinite ? sessionStartPts : 0
            }()
            // Before the first sample arms it the clock reads 0, which is ahead of a start below zero.
            currentTime = clockArmed ? max(0, raw - start) : 0
        } else {
            let zero = clockSessionZero
            currentTime = zero > 0 ? max(0, raw - zero) : raw
        }
    }

    /// AE#1249: a running recording's duration grows with every playlist refresh, so the seek clamp and
    /// the host's scrub bar follow it. One last read once the recording is complete.
    private func followGrowingDuration() {
        guard let reader = growingReader else { return }
        // Growth first: a final refresh landing between the two reads then still publishes its length.
        let stillGrowing = reader.sourceIsGrowing
        let grown = reader.mediaDuration
        if grown > duration { duration = grown }
        if !stillGrowing {
            growingReader = nil
            EngineLog.emit(
                "[SoftwarePlaybackHost] AE#1249: recording complete, duration=\(String(format: "%.1f", duration))s",
                category: .engine)
        }
    }

    // MARK: - SW diagnostics (1 Hz)

    private let demuxDiag = SWPlaybackDiagState()
    private var diagTickCounter = 0
    private var diagPrevClock = Double.nan
    private var diagPrevDropped = 0
    private var diagPrevEnqueued = 0
    private var diagPrevDelay: TimeInterval = 0
    /// #407: the layer's side of the frame count. `framesEnqueued` is bumped in the decoder callback,
    /// so it counts frames PRODUCED; anything lost between there and the layer is invisible in it and
    /// invisible in the layer's own drop counter too, which only sees frames it received.
    private var diagPrevHandedOver = 0
    private var diagPrevLost = 0
    /// #407: smallest video cushion seen since the last emitted line. The tick runs at 4 Hz and the
    /// line at 1 Hz, so an instantaneous read would miss three quarters of the interval, and a
    /// cushion that dips is exactly what a report of a picture that hitches while the per-second
    /// frame count stays at rate would look like.
    private var diagMinVideoLead = Double.infinity
    /// AE#374: the post-end line reporting the parked clock has been emitted; the session is over and
    /// the line stops rather than repeating itself at 1 Hz for as long as the host holds the engine.
    private var didEmitParkedDiag = false

    /// AE#395: a DVR session feeds audio from the ring pump, which never writes `demuxDiag`, so its
    /// line read `aLead=-` throughout. The pump's own fed PTS is the marker it paces on, and a DVR
    /// seek clears it, so it carries no pre-seek value.
    nonisolated static func diagAudioMarker(
        demuxLoopPts: Double, dvrPumpPts: Double, isDVRSession: Bool
    ) -> Double {
        isDVRSession ? dvrPumpPts : demuxLoopPts
    }

    /// 1 Hz [SWDiag] line: clock + clock delta, decoded-audio and video lead over the clock, parked
    /// video PACKET FIFO depth, rebuffer state, frames produced vs frames handed to the layer with
    /// the spacing of the timestamps they carried, and the display layer's OWN drop counter with its
    /// per-second delta. The layer counter is the one place render-deadline misses are
    /// visible - swDropped in the memprobe only counts pre-enqueue drops, so a session can
    /// stutter visibly while every 30 s probe reads clean.
    ///
    /// #407: `enq` alone cannot describe cadence. It is a count per wall second taken on the
    /// decoder's side of the layer, so an even 24 fps timeline and one carrying a doubled interval,
    /// a duplicate timestamp or a frame that never reached the layer all read `+24`. `disp`, `lost`
    /// and `dpts` are the three that separate them, and `vLead` says whether the frames were queued
    /// ahead of their presentation time or handed over at their deadline.
    private func emitDiagIfDue(clock: Double) {
        diagTickCounter += 1
        if let frontier = renderer.newestEnqueuedPtsSeconds, clock.isFinite {
            diagMinVideoLead = min(diagMinVideoLead, frontier - clock)
        }
        guard diagTickCounter % 4 == 0 else { return }
        let prevClock = diagPrevClock
        let d = demuxDiag.snapshot
        // AE#374: past end of media the line has no news left, and a 1 Hz report of a falling aLead
        // over a frozen audio PTS is a finding that does not exist. Keep reporting while the tail is
        // still playing out, name the exhaustion, and fall silent on the tick that shows the clock
        // parked on it.
        if d.sourceExhausted {
            if didEmitParkedDiag { return }
            if prevClock.isFinite, clock == prevClock { didEmitParkedDiag = true }
        }
        diagPrevClock = clock
        let audioMarker = Self.diagAudioMarker(
            demuxLoopPts: d.lastAudioPts,
            dvrPumpPts: audioLookahead.lastFedAudioPTS,
            isDVRSession: isLive && dvrRing != nil)
        let lead = audioMarker.isFinite && clock.isFinite ? audioMarker - clock : Double.nan
        let enqueued = framesEnqueued
        let dEnq = enqueued - diagPrevEnqueued
        diagPrevEnqueued = enqueued
        let cadence = renderer.takeCadence()
        let dHanded = cadence.handedOver - diagPrevHandedOver
        diagPrevHandedOver = cadence.handedOver
        let dLost = cadence.lostBeforeLayer - diagPrevLost
        diagPrevLost = cadence.lostBeforeLayer
        // #407: how far ahead of the clock the newest admitted frame sat, at its LOWEST over the
        // interval. `parkedPkts` counts undecoded PACKETS, so it says nothing about the video
        // pipeline's depth in TIME, which is what a report of frames arriving late needs.
        let videoLead = diagMinVideoLead.isFinite ? diagMinVideoLead : nil
        diagMinVideoLead = .infinity
        let spacing: String
        if let lo = cadence.minDeltaSeconds, let hi = cadence.maxDeltaSeconds {
            spacing = String(format: "%.1f/%.1f", lo * 1000, hi * 1000)
        } else {
            spacing = "-"
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let m = await self.loadRenderMetrics()
            let dropped = m?.dropped ?? -1
            let dDrop = dropped >= 0 ? dropped - self.diagPrevDropped : 0
            if dropped >= 0 { self.diagPrevDropped = dropped }
            // Accumulated render delay is the one metric that shows frames displayed LATE:
            // a layer that stalls a few seconds and then catches up (picture leaps forward,
            // audio uninterrupted) drops nothing and enqueues on pace - only this grows.
            let delay = m?.accumulatedDelay ?? -1
            let dDelay = delay >= 0 ? delay - self.diagPrevDelay : 0
            if delay >= 0 { self.diagPrevDelay = delay }
            let dclk = clock.isFinite && prevClock.isFinite ? clock - prevClock : Double.nan
            let layer = self.renderer.displayLayer
            let surface = layer.superlayer != nil
                ? "\(Int(layer.bounds.width))x\(Int(layer.bounds.height))" : "DETACHED"
            let r4d: String
            // #344: `*` is visionOS's declared floor (1.0), not "anything newer", and
            // isReadyForDisplay arrived in 1.1. Name the platform or the visionOS build breaks.
            if #available(visionOS 1.1, *) {
                r4d = layer.isReadyForDisplay ? "y" : "n"
            } else {
                r4d = "-"
            }
            EngineLog.emit(
                "[SWDiag] clk=\(String(format: "%.2f", clock)) "
                + "dclk=\(dclk.isFinite ? String(format: "%.2f", dclk) : "-") "
                // AE#549: a stopped clock and a running one whose timebase stalled under a
                // deactivated audio session are the same "dclk=0.00" and different defects.
                + "rate=\(String(format: "%.2f", self.audioOutput?.rate ?? 0)) "
                + "aLead=\(lead.isFinite ? String(format: "%.2f", lead) : "-") "
                // AE#395: status/sufficient/error of the audio renderer, the one stage after the feed
                // that nothing on this line described.
                + "aRend=\(self.audioOutput?.diagRendererState ?? "-") "
                + "vLead=\(videoLead.map { String(format: "%.2f", $0) } ?? "-") "
                + "parkedPkts=\(d.parked) rebuf=\(d.rebuffering ? "y" : "n") "
                + (d.sourceExhausted ? "eof=y " : "")
                + "enq=+\(dEnq) disp=+\(dHanded) "
                + "lost=\(cadence.lostBeforeLayer)(\(dLost >= 0 ? "+" : "")\(dLost)) "
                + "skip=\(cadence.arrivalSkipped) "
                + "dpts=\(spacing) layerDrop=\(dropped)(\(dDrop >= 0 ? "+" : "")\(dDrop)) "
                + "delay=\(delay >= 0 ? String(format: "%.2f", delay) : "-")"
                + "(\(dDelay >= 0 ? "+" : "")\(String(format: "%.2f", dDelay))) "
                + "corrupt=\(m?.corrupted ?? -1) "
                + "status=\(self.renderer.diagStatusName) surf=\(surface) "
                + "r4d=\(r4d)",
                category: .swPlayback
            )
        }
    }

    // MARK: - Errors

    enum HostError: Error, LocalizedError {
        case noVideoStream, repositionFailed

        var errorDescription: String? {
            switch self {
            case .noVideoStream: return "Source has no video stream"
            case .repositionFailed: return "Playback source could not resume at the requested position."
            }
        }
    }
}

// MARK: - AVPacket free helper

/// av_packet_free wrapper for the double-pointer FFmpeg API.
func av_packet_free_safe(_ packet: UnsafeMutablePointer<AVPacket>) {
    var p: UnsafeMutablePointer<AVPacket>? = packet
    trackedPacketFree(&p)
}

/// 1 Hz SW-session diagnostics shared between the combined demux loop (writes once per
/// iteration) and the host's time-update timer (reads + emits the [SWDiag] line). The native
/// path has LagDiag; the SW path had only the 30 s memprobe, which is too coarse to see the
/// clock leaps and layer-drop bursts a stuttering session is made of. Lock-guarded.
final class SWPlaybackDiagState: @unchecked Sendable {
    private let lock = NSLock()
    private var _lastAudioPts = Double.nan
    private var _audioFlushGeneration: UInt64 = 0
    /// The newest PTS that described a queue a recovery has since emptied; a write that does not go
    /// beyond it is that same stale value coming round again, and is refused.
    private var _emptiedAudioPts = -Double.infinity
    private var _parked = 0
    private var _rebuffering = false
    private var _sourceExhausted = false

    /// `lastAudioPts` names the newest audio the pump has enqueued, and the pump is the only writer.
    /// AE#479: a seek flushes that audio on the main actor while the pump is still on the pre-seek
    /// generation, so its next write (one more after a playing seek, none at all while a paused
    /// landing parks it until `play()`) republished a PTS the queue no longer held, and the line read
    /// `aLead` as old PTS minus re-anchored clock (475 s in the field). The write carries the
    /// generation the pump produced it under and is refused for the marker when the flush is newer;
    /// `parked` and `rebuffering` are the pump's own state and stay unconditional.
    func update(lastAudioPts: Double, parked: Int, rebuffering: Bool, generation: UInt64) {
        lock.lock()
        if generation >= _audioFlushGeneration, !(lastAudioPts.isFinite && lastAudioPts <= _emptiedAudioPts) {
            _lastAudioPts = lastAudioPts
        }
        _parked = parked
        _rebuffering = rebuffering
        lock.unlock()
    }

    /// The seek path emptied the audio queue: nothing is enqueued, so there is no newest PTS, and
    /// writes from before `generation` describe the queue that was flushed.
    func audioFlushed(generation: UInt64) {
        lock.lock()
        if generation >= _audioFlushGeneration {
            _audioFlushGeneration = generation
            _lastAudioPts = .nan
            _emptiedAudioPts = -.infinity
            _sourceExhausted = false
        }
        lock.unlock()
    }

    /// A recovery emptied the audio queue without a new generation: the pump is on the same one and its
    /// local marker still names the flushed audio, so it is the value rather than the generation that
    /// is retired. The next audio the pump enqueues goes beyond it and is taken.
    func audioQueueEmptied() {
        lock.lock()
        if _lastAudioPts.isFinite { _emptiedAudioPts = max(_emptiedAudioPts, _lastAudioPts) }
        _lastAudioPts = .nan
        lock.unlock()
    }

    /// AE#374: the producer will yield nothing further. Set from the demux loops' end-of-media exit,
    /// read by the diagnostic line, which without it describes a finished session as a drifting one.
    func markSourceExhausted() {
        lock.lock()
        _sourceExhausted = true
        lock.unlock()
    }

    var snapshot: (lastAudioPts: Double, parked: Int, rebuffering: Bool, sourceExhausted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (_lastAudioPts, _parked, _rebuffering, _sourceExhausted)
    }
}

// MARK: - Live recording (AE#560)

extension SoftwarePlaybackHost: LiveRecordingHost {

    func recordingStreamDescriptors() -> [RecordingStreamDescriptor] {
        guard let demuxer else { return [] }
        var out: [RecordingStreamDescriptor] = []
        let videoIndex = demuxer.videoStreamIndex
        for index in [videoIndex, demuxer.audioStreamIndex] where index >= 0 {
            guard let stream = demuxer.stream(at: index) else { continue }
            out.append(RecordingStreamDescriptor(
                sourceStreamIndex: index,
                timeBaseNum: stream.pointee.time_base.num,
                timeBaseDen: stream.pointee.time_base.den,
                codecParameters: stream.pointee.codecpar,
                isVideo: index == videoIndex))
        }
        return out
    }

    func setRecordingSink(_ sink: LiveRecordingSink?) {
        recordingTap.setSink(sink)
    }

    /// Demux thread. Non-blocking by the sink's contract.
    nonisolated func tapForRecording(_ packet: UnsafeMutablePointer<AVPacket>) {
        recordingTap.tap(packet)
    }
}

/// A single background snapshot at a time. Invalidating at seek/stop prevents a delayed snapshot
/// from restoring a discarded range or from clearing a newer request. Main never waits for work.
@MainActor
final class SoftwareResidentRangePublication {
    private var task: Task<Void, Never>?
    private var revision: UInt64 = 0

    func invalidate() {
        revision &+= 1
        task?.cancel()
        task = nil
    }

    @discardableResult
    func sample(_ read: @escaping @Sendable () async -> [ClosedRange<Double>],
                publish: @escaping @MainActor ([ClosedRange<Double>]) -> Void) -> Task<Void, Never>? {
        guard task == nil else { return nil }
        let token = revision
        task = Task { [weak self] in
            let ranges = await BlockingWork.detached(priority: .utility, operation: read).value
            guard let self, !Task.isCancelled, self.revision == token else { return }
            self.task = nil
            publish(ranges)
        }
        return task
    }
}
