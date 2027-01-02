import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswscale

/// Isolated, single-threaded FFmpeg decode context for still-image extraction.
/// Owns its own Demuxer, AVCodecContext, and SwsContext, separate
/// from playback. Lazy: ensureOpen() opens on first use, close() is idempotent.
/// NOT thread-safe; FrameExtractor serializes all access on its decode queue.
final class FrameDecodeContext: @unchecked Sendable {
    private let url: URL
    private let openedHTTPHeaders: [String: String]
    /// AE#792: the session's live header set for an extractor over the session's own source, so a
    /// still fetched after a credential rotation carries the current token. Nil otherwise.
    private let requestHeaderStore: RequestHeaderStore?
    private var httpHeaders: [String: String] { requestHeaderStore?.current ?? openedHTTPHeaders }
    /// When non-nil, opens from this independent reader (custom source clone) not the URL.
    /// Closed at deinit, NOT in close() (which tears down only demuxer/decoder so the
    /// idle-reopen path can rebuild over the still-alive reader).
    private let reader: IOReader?
    private let formatHint: String?
    /// Cache-backed stills run beside native AVPlayer playback, so they may use VideoToolbox.
    /// Every existing standalone/network extractor keeps the software default from issue #27.
    private let allowsHardwareDecode: Bool
    /// For a disc image (Blu-ray / DVD ISO) URL, the title to extract stills from. nil = the default
    /// (main) title. Threaded into `Demuxer.open` so a still follows the currently-selected disc title
    /// instead of always decoding the default one (AE#105).
    private let selectTitleID: Int?
    /// Wall-clock budget of one resident or bounded decode. Tests that hold the source on an I/O
    /// gate widen it, so a slow runner cannot turn a deliberate wait into a deadline miss.
    private let residentBudget: Duration
    /// `LoadOptions.decryption` of the session this extractor reads for (AE#1180). Nil for a host's
    /// own extractor, which then refuses an encrypted source rather than decode ciphertext.
    private let decryption: ClearKeyDecryption?
    /// Shared source bytes: the session's store, for an extractor over the session's own
    /// URL. Keyframes the session already fetched are store hits. Nil for every other extractor.
    private let sourceByteStore: SourceByteStore?
    /// For an extractor on a URL the host chose: asked at every request for the store of that URL.
    private let sessionByteStores: SessionByteStoreLookup?
    /// The looked-up store the open demuxer reads. A load, a background teardown or an origin found to
    /// take one request changes the answer, and `ensureOpen` then opens again.
    private var openedSessionStore: SourceByteStore?
    private var sessionStore: SourceByteStore? { sessionByteStores?.store(for: url, headers: httpHeaders) }
    /// Keeps the HDR tone-map graph between stills. A context makes its own and frees the graph in
    /// `close()`; one handed in at init is shared with other contexts and outlives this one.
    private let toneMapper: HDRToneMapper
    private let ownsToneMapper: Bool
    /// Owned only during a controlled one-shot extraction. The ordinary URL and
    /// custom-reader paths retain their existing ownership rules.
    private var boundedReader: IOReader?

    private var demuxer: Demuxer?
    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    private var hardwareDeviceContext: UnsafeMutablePointer<AVBufferRef>?
    private var hardwareDecodeDisabled = false
    private var loggedHardwareFallback = false
    private var swsContext: UnsafeMutablePointer<SwsContext>?
    private var videoStreamIndex: Int32 = -1
    private var timeBase = AVRational(num: 1, den: 90000)
    private var presentationStartSeconds: Double?
    /// Source SAR (sample aspect ratio) read from the stream at open. Anamorphic
    /// sources (NTSC/PAL DVD, anamorphic Blu-ray) store non-square pixels; without
    /// this the thumbnail draws square-pixel and looks stretched. Defaults 1:1.
    private var streamSAR = AVRational(num: 1, den: 1)
    /// See `X264BuildTag`. Read from the head at open.
    private var x264Build: Int?
    private(set) var isOpen = false
    /// Where the last frame-accurate decode left the decoder (AetherPlayer#21). A slow swipe asks for
    /// one frame after another; re-seeking to the keyframe for each step re-decoded the whole GOP every
    /// time. Nil whenever the decoder or the demuxer may have moved since.
    private var forwardPosition: ForwardPosition?
    /// Test seam: what the last frame-accurate or other decode did with the decoder's position.
    private(set) var lastForwardStep: ForwardStep = .seek
    /// Coded width times height of the open decoder, 0 while closed. A decoder's memory scales with
    /// it: one VideoToolbox context on 4K HEVC 10-bit holds 100 to 160 MB of reference frames (AE#1059).
    var openDecoderPixelArea: Int {
        guard isOpen, let codecContext else { return 0 }
        return max(0, Int(codecContext.pointee.width)) * max(0, Int(codecContext.pointee.height))
    }
    /// AE#499: the container's colour declaration, captured at open. `isHDR` below is read off
    /// exactly this, so a frame whose VUI says nothing has to inherit it or the two disagree: the gate
    /// switches tone mapping on from the container while zscale reads the frame and finds no path to
    /// linear (`code 3074`), and the still falls back to an untone-mapped conversion.
    private var containerColor = ColorDescription.unspecified
    /// The HDR10 static metadata declared before the first frame, for a capture's buffer.
    private var containerHDR10 = HDR10StaticMetadataSEI.Values.none

    private(set) var isHDR = false
    /// True for Dolby Vision Profile 5 / Profile 10.0 (no base layer): the decoded planes are
    /// IPT-PQ-C2, not standard YCbCr, so they route through DolbyVisionStillConverter (#103).
    private(set) var isDolbyVisionNoBaseLayer = false
    /// Diagnostic/test seam for the decoder selected after the first frame.
    private(set) var hardwareDecoderName: String?

    /// Cumulative bytes this context's demuxer pulled from the source (decode-queue only).
    /// Diagnostic: quantifies the extractor's share of link bandwidth per extraction.
    var bytesFetched: Int64 { demuxer?.avioBytesFetched ?? 0 }

    /// PQ (ST 2084) / HLG transfers mean the frame is HDR and needs tone-mapping to SDR.
    static func isHDRTransfer(_ trc: AVColorTransferCharacteristic) -> Bool {
        ColorAttachments.isHDRTransfer(trc)
    }

    /// True when the stream is Dolby Vision Profile 5 or 20 (HEVC) or Profile 10.0 (AV1), the
    /// no-base-layer profiles whose decoded planes are IPT-PQ-C2, not standard YCbCr. Read
    /// from the dvcC/dvvC configuration record (`AVDOVIDecoderConfigurationRecord`). Profiles
    /// 7 / 8.x carry HDR10/HLG base layers FFmpeg decodes correctly, so they are excluded.
    static func isDVNoBaseLayer(codecpar: UnsafePointer<AVCodecParameters>) -> Bool {
        let count = Int(codecpar.pointee.nb_coded_side_data)
        guard count > 0, let sideData = codecpar.pointee.coded_side_data else { return false }
        for i in 0..<count {
            let item = sideData[i]
            guard item.type == AV_PKT_DATA_DOVI_CONF, let raw = item.data, item.size >= 8 else { continue }
            let record = raw.withMemoryRebound(to: AVDOVIDecoderConfigurationRecord.self, capacity: 1) { $0.pointee }
            let profile = Int(record.dv_profile)
            let compat = Int(record.dv_bl_signal_compatibility_id)
            if VideoRoutingPolicy.hevcDolbyVisionHasIPTBase(profile) { return true } // HEVC P5 / P20: IPT-PQ-c2
            if profile == 10 && compat == 0 { return true } // AV1 P10.0: no base
            return false
        }
        return false
    }

    /// Whether a source's frames can become a still in this build. A Dolby Vision Profile 5 / 10.0
    /// frame needs `DolbyVisionStillConverter`, which only the `DolbyVisionStillReshaping` trait compiles.
    static func yieldsStill(dolbyVisionNoBaseLayer: Bool) -> Bool {
        !dolbyVisionNoBaseLayer || AetherEngine.OptionalComponent.dolbyVisionStillReshaping.isBuiltIn
    }

    /// Whether this open may ask VideoToolbox. A no-base-layer Dolby Vision title stays on software
    /// (audit BIT-102): VideoToolbox hands 10-bit 4:2:0 over as P010, `DolbyVisionStillConverter` accepts
    /// only `yuv420p10le`, and the IPT-PQ-C2 planes then went through the BT.2020 tone map, which is the
    /// green / magenta cast #103 fixed.
    static func stillUsesHardware(allows: Bool, disabled: Bool, dvNoBaseLayer: Bool) -> Bool {
        allows && !disabled && !dvNoBaseLayer
    }

    /// Thread budget for the disposable still/thumbnail decoder. Capped well below the
    /// core count so it cannot grab every core at playback's QoS and starve the
    /// real-time software decode (and, with subs on, the subtitle side-demuxer) on a
    /// weak A12 box (issue #27). The thumbnail has no clock deadline, so 2 is plenty.
    static func stillExtractionThreadCount(activeProcessorCount: Int) -> Int {
        return max(1, min(2, activeProcessorCount))
    }

    /// Thread budget for a screenshot over a natively played session (AE#1554). Someone waits for it, and
    /// AVPlayer decodes the video in hardware, so there is no software decode to starve. From four cores up,
    /// two stay free for the segment producer and the audio.
    static func screenshotThreadCount(activeProcessorCount: Int) -> Int {
        return max(stillExtractionThreadCount(activeProcessorCount: activeProcessorCount),
                   min(4, activeProcessorCount - 2))
    }
    /// Set before the first open, decode-queue only after that.
    var usesScreenshotThreads = false

    /// Wall-clock ceiling for a single still/thumbnail decode's HTTP reads. A healthy
    /// chunk returns far sooner; this only bounds a genuinely stalled remote source so
    /// a frozen read cannot pin the FrameExtractor's serial decode queue (issue #27).
    static let stillReadDeadlineSeconds: TimeInterval = 8
    /// The deadline this context arms. Decode-queue only, like every other field the decode reads.
    var readDeadlineSeconds = stillReadDeadlineSeconds

    /// A still requested more than this many seconds past the demuxer's known duration is treated as
    /// out of range and clamped (see `clampSeekSeconds`). The grace absorbs rounding on a last-frame scrub.
    static let pastDurationTolerance: Double = 1.0
    /// How far inside the end a clamped past-EOF request lands, to reach a safely-decodable frame.
    static let clampBackoffSeconds: Double = 1.0

    /// The origin the container's duration is measured from: `AVFormatContext.start_time` (in
    /// AV_TIME_BASE units) when the container has one, else the video stream's own start. They differ
    /// when another stream begins earlier than the video, and the span runs from the earlier one.
    static func clampOrigin(formatStartTime: Int64, videoStartSeconds: Double?) -> Double {
        if formatStartTime != Int64.min { return Double(formatStartTime) / Double(AV_TIME_BASE) }
        return videoStartSeconds ?? 0
    }

    /// Clamp a still-extraction seek target to the demuxer's known duration. Seeking far past EOF
    /// lands on a garbage/empty frame that decodes "successfully" but is blank (AE#105: a mis-selected
    /// decoy Blu-ray title whose demuxer knew only 76s while the scrub asked for 611s). Returns the
    /// request unchanged when the duration is unknown (<= 0) or the request is within tolerance of the
    /// end; otherwise the last safely-decodable position.
    ///
    /// `duration` is the container's span, measured from the container's own start time, and
    /// `requested` is on the source axis. `start` is that container origin (see `clampOrigin`), so
    /// the end is `start + duration`.
    static func clampSeekSeconds(requested: Double, duration: Double, start: Double = 0) -> Double {
        let origin = start.isFinite ? max(0, start) : 0
        guard duration > 0, requested > origin + duration + pastDurationTolerance else { return requested }
        return max(origin, origin + duration - clampBackoffSeconds)
    }

    init(url: URL, httpHeaders: [String: String], selectTitleID: Int? = nil,
         allowsHardwareDecode: Bool = false, requestHeaderStore: RequestHeaderStore? = nil,
         decryption: ClearKeyDecryption? = nil, sourceByteStore: SourceByteStore? = nil,
         sessionByteStores: SessionByteStoreLookup? = nil) {
        self.url = url
        self.sourceByteStore = sourceByteStore
        self.sessionByteStores = sessionByteStores
        self.openedHTTPHeaders = httpHeaders
        self.requestHeaderStore = requestHeaderStore
        self.reader = nil
        self.formatHint = nil
        self.selectTitleID = selectTitleID
        self.allowsHardwareDecode = allowsHardwareDecode
        self.residentBudget = .milliseconds(750)
        self.decryption = decryption
        self.toneMapper = HDRToneMapper()
        self.ownsToneMapper = true
    }

    init(reader: IOReader, formatHint: String?, selectTitleID: Int? = nil,
         allowsHardwareDecode: Bool = false, residentBudget: Duration = .milliseconds(750),
         decryption: ClearKeyDecryption? = nil, toneMapper: HDRToneMapper? = nil) {
        // Placeholder; unused when reader != nil (openInternal opens the reader).
        self.url = URL(string: "aether-custom://frame-extractor")!
        self.openedHTTPHeaders = [:]
        self.requestHeaderStore = nil
        self.sourceByteStore = nil
        self.sessionByteStores = nil
        self.reader = reader
        self.formatHint = formatHint
        self.selectTitleID = selectTitleID
        // DataIOReader is internal and exists for the native segment-cache still path. Recognizing
        // it here keeps both VOD and live FrameExtractor call sites byte-identical and leaves every
        // public custom-reader/network caller on the issue #27 software default. The 2026-09-02
        // device trace measured 30 software context opens in 20 seconds over resident H.264 bytes.
        self.allowsHardwareDecode = allowsHardwareDecode || reader is DataIOReader
        self.residentBudget = residentBudget
        self.decryption = decryption
        self.toneMapper = toneMapper ?? HDRToneMapper()
        self.ownsToneMapper = toneMapper == nil
    }

    deinit {
        close()
        reader?.close()
    }

    /// An open failure no retry can fix, kept for the life of the context: the source has no video
    /// stream, no codec parameters, or no decoder for its codec. Every open reads the source's header
    /// again, over HTTP a new request to the origin, so a scrub that asked again on every request
    /// re-read a remote source about 1.6 times a second for a whole session, beside playback.
    private var permanentOpenFailure: FrameDecodeError?

    /// A source failure (no video stream, a codec with no decoder) says something about the source only
    /// when the stream analysis ran to one of its own limits. `avformat_find_stream_info` returns
    /// success once any stream has its parameters, even when a read error or a stop ended it, so an
    /// FLV or MPEG-PS cut after its first audio packets looks like a source without video, and a video
    /// stream whose codec was still being probed has none. Those become `.streamAnalysisCutShort`, and
    /// the next request tries again. So does a missing report, which means the analysis did not run.
    static func sourceFailure(_ failure: FrameDecodeError, probe: ProbeReport?) -> FrameDecodeError {
        switch probe?.stop {
        case .resolved, .probesize, .analyzeduration, .eof: failure
        case .readError, .stopped, .interrupted, nil: .streamAnalysisCutShort
        }
    }

    /// The `open failed` line of a still request. A permanent failure was logged once when it was
    /// kept (`ensureOpen`), so every later request logs it at verbose only.
    static func logOpenFailure(_ error: any Error) {
        EngineLog.emit("[FrameExtractor] open failed: \(error)", category: .swPlayback,
                       level: isPermanentOpenFailure(error) ? .verbose : .info)
    }

    /// Whether an open that failed with `error` can only fail the same way again on this source.
    static func isPermanentOpenFailure(_ error: any Error) -> Bool {
        switch error as? FrameDecodeError {
        case .noVideoStream, .noCodecParameters, .unsupportedCodec: true
        case .allocationFailed, .parametersCopyFailed, .decoderOpenFailed, .streamAnalysisCutShort, nil: false
        }
    }

    /// Open demuxer + decoder if not already open. Throws on failure, leaving the
    /// context fully closed (no partial state to leak). After a permanent failure
    /// (`isPermanentOpenFailure`) it throws that error again without touching the source.
    func ensureOpen(control: ProbeControl? = nil) throws {
        if isOpen {
            guard sessionByteStores != nil, openedSessionStore !== sessionStore else { return }
            close()
        }
        if let permanentOpenFailure { throw permanentOpenFailure }
        do {
            try openInternal(control: control)
            isOpen = true
        } catch {
            close()
            if Self.isPermanentOpenFailure(error), let failure = error as? FrameDecodeError {
                permanentOpenFailure = failure
                // Logged once here; later requests rethrow it without a log line (see FrameExtractor).
                EngineLog.emit("[FrameExtractor] open failed permanently, stills off for this source: \(failure)", category: .swPlayback)
            }
            throw error
        }
    }

    func close() {
        forwardPosition = nil
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        codecContext = nil
        if hardwareDeviceContext != nil {
            av_buffer_unref(&hardwareDeviceContext)
        }
        hardwareDeviceContext = nil
        if swsContext != nil {
            sws_freeContext(swsContext)
            swsContext = nil
        }
        if ownsToneMapper { toneMapper.reset() }
        demuxer?.close()
        demuxer = nil
        boundedReader?.close()
        boundedReader = nil
        openedSessionStore = nil
        videoStreamIndex = -1
        isHDR = false
        isDolbyVisionNoBaseLayer = false
        hardwareDecoderName = nil
        isOpen = false
    }

    private func openInternal(control: ProbeControl?) throws {
        let demuxer = Demuxer()
        let profile = DemuxerOpenProfile.stillExtraction.withDecryption(decryption)
        demuxer.probeControl = control
        if let control {
            let source: IOReader
            if let reader {
                source = reader
            } else if url.isFileURL {
                guard let file = FileIOReader(url: url) else { throw DemuxerError.openFailed(code: -1) }
                source = file
                boundedReader = file
            } else if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                let http = ProbeHTTPReader(url: url, headers: httpHeaders, control: control,
                                           boundedWindowBytes: 64 * 1024)
                source = http
                boundedReader = http
            } else {
                throw ProbeError.unsupportedURL
            }
            // Count from before demux open through seek and decode. The 64 KiB
            // HTTP window bounds bytes fetched ahead of the input-byte limit.
            // Register the cancellation handler BEFORE the HTTP open; a stalled
            // response header must be interruptible by the same deadline.
            let counted = ProbeIOReader(reader: source, control: control)
            try control.check()
            if let http = source as? ProbeHTTPReader { try http.open() }
            try control.check()
            try demuxer.open(reader: counted,
                             formatHint: formatHint, profile: profile,
                             selectTitleID: selectTitleID)
            try control.check()
        } else if let reader = reader {
            try demuxer.open(reader: reader, formatHint: formatHint, profile: profile,
                             selectTitleID: selectTitleID)
        } else {
            openedSessionStore = sessionStore
            try demuxer.open(url: url, extraHeaders: httpHeaders,
                             profile: profile.withRequestHeaders(requestHeaderStore)
                                .withSourceByteStore(sourceByteStore ?? openedSessionStore),
                             selectTitleID: selectTitleID)
        }
        self.demuxer = demuxer

        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx) else {
            throw Self.sourceFailure(.noVideoStream, probe: demuxer.probeReport)
        }
        videoStreamIndex = videoIdx
        timeBase = stream.pointee.time_base
        presentationStartSeconds = stream.pointee.start_time == Int64.min || timeBase.den <= 0
            ? nil : Double(stream.pointee.start_time) * Double(timeBase.num) / Double(timeBase.den)

        demuxer.discardAllStreamsExcept([videoIdx])

        guard let codecpar = stream.pointee.codecpar else {
            throw FrameDecodeError.noCodecParameters
        }
        // Prefer container/stream SAR; the SW decoder does not reliably attach SAR
        // to output frames (see SoftwareVideoDecoder), so per-frame is fallback-only.
        // Both fields: codecpar holds the bitstream-declared ratio, while a container-declared one
        // (Matroska DisplayWidth, MP4 pasp) reaches AVStream alone. Resolved by the shared rule, so
        // a thumbnail cannot be shaped by a different ratio than the playing picture.
        let declared = SoftwareVideoDecoder.declaredStreamSAR(
            bitstream: codecpar.pointee.sample_aspect_ratio,
            container: stream.pointee.sample_aspect_ratio
        )
        if declared.num > 0, declared.den > 0 {
            streamSAR = declared
        }
        containerColor = ColorDescription(codecpar: codecpar)
        containerHDR10 = HDR10StaticMetadataSEI.declared(by: codecpar).values
        isHDR = Self.isHDRTransfer(codecpar.pointee.color_trc)
        isDolbyVisionNoBaseLayer = Self.isDVNoBaseLayer(codecpar: codecpar)
        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else {
            throw Self.sourceFailure(.unsupportedCodec, probe: demuxer.probeReport)
        }
        // A still is decoded from the keyframe before it, so the first picture is not seen otherwise.
        x264Build = demuxer.x264BuildOfFirstPicture(streamIndex: videoIdx)
        var openedWithHardware = false
        if Self.stillUsesHardware(allows: allowsHardwareDecode, disabled: hardwareDecodeDisabled,
                                  dvNoBaseLayer: isDolbyVisionNoBaseLayer) {
            let deviceResult = av_hwdevice_ctx_create(
                &hardwareDeviceContext, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0)
            if deviceResult >= 0, hardwareDeviceContext != nil {
                do {
                    codecContext = try makeCodecContext(
                        codecpar: codecpar, codec: codec, useHardware: true)
                    openedWithHardware = true
                } catch {
                    disableHardwareDecode("decoder open failed")
                }
            } else {
                disableHardwareDecode("device creation failed ret=\(deviceResult)")
            }
        }

        if !openedWithHardware {
            if hardwareDeviceContext != nil {
                av_buffer_unref(&hardwareDeviceContext)
            }
            hardwareDeviceContext = nil
            codecContext = try makeCodecContext(
                codecpar: codecpar, codec: codec, useHardware: false)
            logOpened(codecpar: codecpar, codec: codec, hardware: "none")
        }
    }

    private func makeCodecContext(
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        codec: UnsafePointer<AVCodec>,
        useHardware: Bool
    ) throws -> UnsafeMutablePointer<AVCodecContext> {
        let hardwareDevice = useHardware ? hardwareDeviceContext : nil
        // Belt-and-suspenders with the software get_format callback.
        var options: [String: String] = useHardware ? [:] : ["hwaccel": "none"]
        options[X264BuildTag.decoderOptionName] = X264BuildTag.decoderOption(
            codecID: codecpar.pointee.codec_id, build: x264Build)
        do {
            return try FFmpegDecoderContext.open(
                codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxVideoPixels,
                options: options
            ) { ctx in
                if let hardwareDevice {
                    ctx.pointee.hw_device_ctx = av_buffer_ref(hardwareDevice)
                    ctx.pointee.get_format = { _, fmts in
                        guard let fmts else { return AV_PIX_FMT_NONE }
                        var fallback = AV_PIX_FMT_NONE
                        var i = 0
                        while fmts[i] != AV_PIX_FMT_NONE {
                            if fmts[i] == AV_PIX_FMT_VIDEOTOOLBOX { return fmts[i] }
                            if fallback == AV_PIX_FMT_NONE { fallback = fmts[i] }
                            i += 1
                        }
                        return fallback
                    }
                } else {
                    ctx.pointee.get_format = FFmpegDecoderContext.softwareOnlyGetFormat
                }
                let cores = ProcessInfo.processInfo.activeProcessorCount
                ctx.pointee.thread_count = Int32(usesScreenshotThreads
                    ? Self.screenshotThreadCount(activeProcessorCount: cores)
                    : Self.stillExtractionThreadCount(activeProcessorCount: cores))
                ctx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
            }
        } catch FFmpegDecoderContext.Failure.allocation {
            throw FrameDecodeError.allocationFailed
        } catch FFmpegDecoderContext.Failure.parameters(let code) {
            // `avcodec_parameters_to_context` only copies extradata and side data, so it fails on
            // memory, not on the source: retried, unlike `.noCodecParameters` (a stream that has none).
            throw FrameDecodeError.parametersCopyFailed(code)
        } catch {
            throw FrameDecodeError.decoderOpenFailed
        }
    }

    private func disableHardwareDecode(_ reason: String) {
        hardwareDecodeDisabled = true
        if !loggedHardwareFallback {
            loggedHardwareFallback = true
            EngineLog.emit(
                "[FrameDecode] VideoToolbox unavailable; using software (\(reason))",
                category: .swPlayback)
        }
    }

    private func logOpened(
        codecpar: UnsafeMutablePointer<AVCodecParameters>,
        codec: UnsafePointer<AVCodec>,
        hardware: String
    ) {
        hardwareDecoderName = hardware
        guard let ctx = codecContext else { return }
        EngineLog.emit(
            "[FrameDecode] Opened \(codecpar.pointee.width)x\(codecpar.pointee.height) "
            + "codec=\(String(cString: codec.pointee.name)) threads=\(ctx.pointee.thread_count) "
            + "hw=\(hardware)",
            category: .swPlayback)
    }

    private func replaceHardwareDecoderWithSoftware(reason: String) -> Bool {
        disableHardwareDecode(reason)
        forwardPosition = nil
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        codecContext = nil
        if hardwareDeviceContext != nil {
            av_buffer_unref(&hardwareDeviceContext)
        }
        hardwareDeviceContext = nil
        hardwareDecoderName = nil

        guard let stream = demuxer?.stream(at: videoStreamIndex),
              let codecpar = stream.pointee.codecpar,
              let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else {
            isOpen = false
            return false
        }
        do {
            codecContext = try makeCodecContext(
                codecpar: codecpar, codec: codec, useHardware: false)
            logOpened(codecpar: codecpar, codec: codec, hardware: "none")
            return true
        } catch {
            isOpen = false
            return false
        }
    }

    // MARK: - Decode

    /// Decode one frame at/after `seconds`.
    ///
    /// - thumbnail: first frame after the seek (keyframe), downscaled to `targetWidth`.
    /// - preview: decode forward until pts >= seconds, downscaled to `targetWidth`.
    /// - snapshot: decode forward until pts >= seconds, return at `maxSize` (aspect-preserved) or native.
    ///
    /// `isCancelled` is polled between packets and before conversion so a superseded scrub
    /// bails promptly. Returns nil on EOF / decode failure / cancellation. Frees all FFmpeg allocs.
    ///
    /// A resident decode always stops at the 750 ms / 900 packet bound; `bounded` applies the same
    /// bound to a decode of any other kind.
    ///
    /// `capture` gets the decoded frame at source size in its own depth and colour if it asks for it, made
    /// just before the image (`DecodedStillBuffer`), and how long each step took.
    func decodeFrame(
        at seconds: Double,
        mode: FrameMode,
        targetWidth: Int,
        maxSize: CGSize?,
        afterFirstFrame offsetSeconds: Double? = nil,
        isCancelled: () -> Bool,
        residentTarget: Double? = nil,
        reportResidentTime: ((Double, Bool) -> Void)? = nil,
        residentDeadline: ContinuousClock.Instant? = nil,
        reportDecodedTime: ((Double?) -> Void)? = nil,
        capture: StillCapture? = nil,
        bounded: Bool = false
    ) -> CGImage? {
        guard isOpen, let ctx = codecContext, let demuxer else { return nil }
        // Without the reshaping these planes are IPT, which the standard path would read as YCbCr
        // (the green / magenta still of #103): no still at all, and nothing read or decoded for it.
        guard Self.yieldsStill(dolbyVisionNoBaseLayer: isDolbyVisionNoBaseLayer) else { return nil }
        // Every exit below leaves the decoder somewhere new; only a frame-accurate success records where.
        let resume = forwardPosition
        forwardPosition = nil

        // Full reconstruction matters for previews and snapshots; only coarse keyframe
        // thumbnails opt into skipped loop filtering and the codec's inaccurate fast path.
        let codecFastFlag: Int32 = 1 << 0 // AV_CODEC_FLAG2_FAST does not bridge to Swift.
        ctx.pointee.skip_loop_filter = mode.isFrameAccurate ? AVDISCARD_DEFAULT : AVDISCARD_ALL
        if mode.isFrameAccurate {
            ctx.pointee.flags2 &= ~codecFastFlag
        } else {
            ctx.pointee.flags2 |= codecFastFlag
        }

        // Bound this decode's reads so a stalled source can't park the serial decode queue and
        // freeze the scrub preview (issue #27). Covers HTTP sources and custom readers
        // (`CustomIOReaderBridge`), not file:// inputs. Disarmed on every exit path.
        demuxer.beginReadDeadline(secondsFromNow: readDeadlineSeconds)
        defer { demuxer.endReadDeadline() }

        // AVDISCARD_DEFAULT for both modes. AVDISCARD_NONKEY breaks streams whose seek
        // lands mid-GOP past a sparse keyframe (every packet discarded -> EAGAIN, nil frame);
        // thumbnail gains nothing from it, and snapshot must keep all frames to reach exact PTS.
        ctx.pointee.skip_frame = AVDISCARD_DEFAULT

        // Clamp a request past the demuxer's known duration to the last decodable frame: seeking far
        // past EOF returns a blank garbage frame that still reports success (AE#105). Both the seek and
        // the forward-decode target below must use the clamped value or snapshot would chase an
        // unreachable PTS forever.
        // The target axis stays the video stream's; only the end of the span is measured from the container.
        let containerStart = Self.clampOrigin(formatStartTime: demuxer.formatStartTime,
                                              videoStartSeconds: presentationStartSeconds)
        let seekSeconds = Self.clampSeekSeconds(requested: seconds, duration: demuxer.duration, start: containerStart)
        if seekSeconds != seconds {
            EngineLog.emit(
                "[FrameExtractor] still past duration: t=\(String(format: "%.2f", seconds))s "
                + "> duration=\(String(format: "%.2f", demuxer.duration))s; clamped to "
                + "\(String(format: "%.2f", seekSeconds))s",
                category: .swPlayback)
        }

        // A resident reader contains one segment. The request already carries
        // the raw target restored from its byte epoch, independent of tfdt zero.
        if let residentTarget, mode == .snapshot {
            guard let start = presentationStartSeconds, abs(residentTarget - start) <= 12 else { return nil }
        }
        // A resident frame is compared on its source PTS axis, including any nonzero segment origin.
        // A target the stream's own time base cannot hold is no position in it (audit BIT-105).
        let targetSeconds = residentTarget ?? seekSeconds
        guard var targetPTS = Demuxer.ticks(forSeconds: targetSeconds, timeBase: timeBase) else { return nil }

        let step: ForwardStep
        if let resume, mode.isFrameAccurate, resume.mode == mode, residentTarget == nil,
           offsetSeconds == nil, seekSeconds == seconds,
           let window = Demuxer.ticks(forSeconds: Self.forwardContinuationWindowSeconds, timeBase: timeBase) {
            step = Self.forwardStep(targetPTS: targetPTS, lastPTS: resume.lastPTS,
                                    previousPTS: resume.previousPTS, windowTicks: window,
                                    sameSize: resume.targetWidth == targetWidth && resume.maxSize == maxSize)
        } else {
            step = .seek
        }
        lastForwardStep = step
        if step == .repeatLast, let resume {
            forwardPosition = resume
            reportDecodedTime?(resume.lastSeconds)
            return resume.image
        }
        var previousReceivedPTS: Int64?
        if step == .resume, let resume {
            previousReceivedPTS = resume.lastPTS
        } else {
            avcodec_flush_buffers(ctx)
            demuxer.seek(to: residentTarget == nil ? seekSeconds : 0)
        }
        // AE#711 follow-up: a target measured from the first frame decoded rather than on the stream's
        // axis, for a cache segment whose fMP4 tfdt may be absolute or zero-based (after a producer
        // restart). Fixed on the first frame that carries a PTS.
        var offsetTicks: Int64?
        if let offsetSeconds {
            guard let ticks = Demuxer.ticks(forSeconds: max(0, offsetSeconds), timeBase: timeBase) else { return nil }
            offsetTicks = ticks
        }
        let deadline = residentDeadline ?? ContinuousClock.now.advanced(by: residentBudget)
        var packetCount = 0
        // FFmpeg puts the static metadata on the frames whose access unit carried it, mostly the keyframe
        // this decode starts from, so a capture between keyframes takes the last it saw.
        var hdr10 = containerHDR10

        var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard frame != nil else { return nil }
        defer { av_frame_free(&frame) }

        var hardwareTransferFailure: Int32?
        func makeImage(_ decodedFrame: UnsafeMutablePointer<AVFrame>) -> CGImage? {
            var transferredFrame: UnsafeMutablePointer<AVFrame>?
            let f: UnsafeMutablePointer<AVFrame>
            if decodedFrame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
                transferredFrame = av_frame_alloc()
                guard let transferTarget = transferredFrame else { return nil }
                let transferResult = av_hwframe_transfer_data(transferTarget, decodedFrame, 0)
                guard transferResult >= 0 else {
                    hardwareTransferFailure = transferResult
                    av_frame_free(&transferredFrame)
                    return nil
                }
                let propertyResult = av_frame_copy_props(transferTarget, decodedFrame)
                guard propertyResult >= 0 else {
                    hardwareTransferFailure = propertyResult
                    av_frame_free(&transferredFrame)
                    return nil
                }
                f = transferTarget
                if hardwareDecoderName == nil,
                   let stream = demuxer.stream(at: videoStreamIndex),
                   let codecpar = stream.pointee.codecpar,
                   let codec = avcodec_find_decoder(codecpar.pointee.codec_id) {
                    logOpened(codecpar: codecpar, codec: codec, hardware: "videotoolbox")
                }
            } else {
                f = decodedFrame
                if hardwareDecoderName == nil,
                   let stream = demuxer.stream(at: videoStreamIndex),
                   let codecpar = stream.pointee.codecpar,
                   let codec = avcodec_find_decoder(codecpar.pointee.codec_id) {
                    logOpened(codecpar: codecpar, codec: codec, hardware: "none")
                }
            }
            defer {
                if transferredFrame != nil {
                    av_frame_free(&transferredFrame)
                }
            }
            let sar = resolvedSAR(frame: f)
            let width = mode.usesTargetWidth
                ? targetWidth
                : Self.clampedWidth(frame: f, sar: sar, maxSize: maxSize)
            capture?.finish(.decode)
            defer { capture?.finish(.image) }
            // After the transfer, so a VideoToolbox frame comes through the same path.
            if let capture, capture.wantsBuffer {
                capture.buffer = DecodedStillBuffer.buffer(
                    from: f, sar: sar, isDolbyVisionNoBaseLayer: isDolbyVisionNoBaseLayer, hdr10: hdr10)
                capture.finish(.pixelBuffer)
                // A reshaped frame took its time, and the image takes it again.
                if isCancelled() { return nil }
            }
            #if DolbyVisionStillReshaping
            if isDolbyVisionNoBaseLayer {
                if let img = DolbyVisionStillConverter.makeImage(frame: f, targetWidth: width, sar: sar) {
                    return img
                }
                // No DV metadata on this frame / unsupported layout: fall through to the standard path.
            }
            #endif
            if isHDR {
                var toned = toneMapper.toneMap(frame: f, targetWidth: width, timeBase: timeBase,
                                               sar: sar, highQuality: mode.isFrameAccurate)
                if toned != nil {
                    defer { av_frame_free(&toned) }
                    if let img = Self.cgImageFromRGBAFrame(toned!) { return img }
                }
                // tone-map failed: fall through to sws path (degraded but non-nil)
            }
            return convertToCGImage(frame: f, targetWidth: width, highQuality: mode.isFrameAccurate)
        }

        // Once the demuxer hits EOF, flush the decoder (NULL packet) and keep draining: the
        // context is frame-threaded, so the last GOP's frames only emit after the flush. Without
        // this, a snapshot/thumbnail targeting the final frames returned nil (blank preview).
        var draining = false
        // A decode returns as soon as it has its frame, so the decoder can still hold frames, and a packet
        // parked in its input slot that makes the next send answer EAGAIN (HEVC's output queue, dav1d,
        // frame threads). A resumed decode takes those frames first; a refused packet is kept and sent
        // again after a receive, never dropped.
        var receiveFirst = step == .resume
        var refusedPacket: UnsafeMutablePointer<AVPacket>?
        defer {
            if let packet = refusedPacket {
                av_packet_unref(packet)
                av_packet_free_safe(packet)
            }
        }
        while true {
            if isCancelled() { return nil }
            if residentTarget != nil || bounded, (ContinuousClock.now >= deadline || packetCount >= 900) { return nil }

            if receiveFirst {
                receiveFirst = false
            } else if !draining {
                let packet: UnsafeMutablePointer<AVPacket>
                let isRetry = refusedPacket != nil
                if let refused = refusedPacket {
                    packet = refused
                    refusedPacket = nil
                } else {
                    let packetOrNil: UnsafeMutablePointer<AVPacket>?
                    do {
                        packetOrNil = try demuxer.readPacket()
                    } catch {
                        return nil
                    }
                    guard let read = packetOrNil else {
                        avcodec_send_packet(ctx, nil)
                        draining = true
                        continue
                    }
                    packetCount += 1
                    if read.pointee.stream_index != videoStreamIndex {
                        av_packet_unref(read)
                        av_packet_free_safe(read)
                        continue
                    }
                    packet = read
                }
                let sendRet = avcodec_send_packet(ctx, packet)
                // A decoder that refuses the same packet again after a receive is not going to take it:
                // drop it as before rather than spin.
                if sendRet == FFmpegErr.eagain, !isRetry {
                    refusedPacket = packet
                } else {
                    av_packet_unref(packet)
                    av_packet_free_safe(packet)
                    guard sendRet >= 0 else { continue }
                }
            }

            while true {
                if isCancelled() { return nil }
                let recvRet = avcodec_receive_frame(ctx, frame)
                if recvRet == FFmpegErr.eagain {
                    if draining { return nil }      // flushed dry without reaching the target
                    break                           // need another packet
                }
                if recvRet == FFmpegErr.eof { return nil } // decoder drained
                guard recvRet >= 0, let f = frame else {
                    if draining { return nil }      // avoid re-flushing the same error forever
                    break                           // real error: try next packet
                }

                // AE#499: before the DV, tone-map and sws branches below read it, and before the
                // hardware transfer copies its props onto the software frame.
                ColorDescription.backfill(frame: f, container: containerColor)
                if let capture {
                    capture.decodedFrames += 1
                    hdr10 = HDR10StaticMetadataSEI.fromFrameSideData(f).filling(from: hdr10)
                }

                // Skip frames before targetPTS for frame-accuracy. No-PTS frames
                // (AV_NOPTS_VALUE == Int64.min) are accepted, so PTS-less streams
                // degrade to the first frame after the seek.
                if let ticks = offsetTicks, f.pointee.pts != Int64.min {
                    targetPTS = f.pointee.pts + ticks
                    offsetTicks = nil
                }
                if !mode.accepts(framePTS: f.pointee.pts, targetPTS: targetPTS) {
                    if f.pointee.pts != Int64.min { previousReceivedPTS = f.pointee.pts }
                    continue
                }

                if isCancelled() { return nil }
                let image = makeImage(f)
                if let hardwareTransferFailure {
                    guard replaceHardwareDecoderWithSoftware(
                        reason: "frame transfer failed ret=\(hardwareTransferFailure)") else {
                        return nil
                    }
                    return decodeFrame(
                        at: seconds,
                        mode: mode,
                        targetWidth: targetWidth,
                        maxSize: maxSize,
                        afterFirstFrame: offsetSeconds,
                        isCancelled: isCancelled,
                        residentTarget: residentTarget,
                        reportResidentTime: reportResidentTime,
                        residentDeadline: deadline,
                        reportDecodedTime: reportDecodedTime,
                        capture: capture,
                        bounded: bounded)
                }
                if let residentTarget {
                    guard f.pointee.pts != Int64.min else { return nil }
                    let raw = Double(f.pointee.pts) * Double(timeBase.num) / Double(timeBase.den)
                    guard raw.isFinite else { return nil }
                    reportResidentTime?(raw, mode == .snapshot && raw >= residentTarget &&
                        presentationStartSeconds.map { residentTarget >= $0 } == true)
                }
                let decodedPTS = f.pointee.pts == Int64.min ? nil
                    : Optional(Double(f.pointee.pts) * Double(timeBase.num) / Double(timeBase.den))
                let decodedSeconds = decodedPTS.flatMap { $0.isFinite ? $0 : nil }
                // A packet still held here was read but never reached the decoder: resuming would skip it.
                if let image, mode.isFrameAccurate, !draining, refusedPacket == nil, residentTarget == nil,
                   offsetSeconds == nil, f.pointee.pts != Int64.min {
                    forwardPosition = ForwardPosition(
                        mode: mode, lastPTS: f.pointee.pts, previousPTS: previousReceivedPTS,
                        lastSeconds: decodedSeconds, image: image, targetWidth: targetWidth, maxSize: maxSize)
                }
                reportDecodedTime?(decodedSeconds)
                return image
            }
        }
    }

    /// What a capture wants from the decode besides its image, and what it learned (AE#1554). Used on
    /// the extractor's queue only.
    final class StillCapture {
        let wantsBuffer: Bool
        var buffer: CVPixelBuffer?
        var decodedFrames = 0
        private var spent: [Step: Duration] = [:]
        private var mark = ContinuousClock.now

        enum Step {
            /// Opening the source, reading and decoding up to the frame.
            case decode
            case pixelBuffer
            case image
        }

        init(wantsBuffer: Bool) { self.wantsBuffer = wantsBuffer }

        /// Books the time since the last step to `step`.
        func finish(_ step: Step) {
            let now = ContinuousClock.now
            spent[step, default: .zero] += now - mark
            mark = now
        }

        var summary: String {
            func ms(_ step: Step) -> Int { Int((spent[step, default: .zero] / .milliseconds(1)).rounded()) }
            return "\(decodedFrames) frames decoded in \(ms(.decode)) ms, "
                + (wantsBuffer ? "pixel buffer \(ms(.pixelBuffer)) ms, " : "no pixel buffer, ")
                + "image \(ms(.image)) ms"
        }
    }

    struct ForwardPosition {
        let mode: FrameMode
        /// PTS of the frame handed out last, in stream ticks.
        let lastPTS: Int64
        /// PTS of the frame decoded just before it, when this decode saw one.
        let previousPTS: Int64?
        let lastSeconds: Double?
        let image: CGImage
        let targetWidth: Int
        let maxSize: CGSize?
    }

    enum ForwardStep: Equatable {
        /// Flush and seek to the keyframe before the target, as every still did before.
        case seek
        /// Keep decoding from where the last still stopped.
        case resume
        /// The target falls on the frame handed out last.
        case repeatLast
    }

    /// How far ahead of the last frame a still keeps decoding instead of seeking. Two seconds is about one
    /// GOP for most files; past it the keyframe seek is usually the shorter way.
    static let forwardContinuationWindowSeconds: Double = 2

    /// Whether a frame-accurate still can start from where the previous one left the decoder.
    /// Backwards always seeks: the frames before the last one are gone from the decoder.
    static func forwardStep(targetPTS: Int64, lastPTS: Int64, previousPTS: Int64?,
                            windowTicks: Int64, sameSize: Bool) -> ForwardStep {
        if targetPTS <= lastPTS {
            guard let previousPTS, targetPTS > previousPTS, sameSize else { return .seek }
            return .repeatLast
        }
        let (distance, overflow) = targetPTS.subtractingReportingOverflow(lastPTS)
        guard !overflow, distance <= windowTicks else { return .seek }
        return .resume
    }

    /// Output pixel displayDimensions for a target display width, applying source SAR
    /// so anamorphic frames draw at true shape. `targetWidth` is the display width capped
    /// to coded width; height derives from coded aspect scaled by SAR (1:1 = coded aspect).
    /// Exposed for regression testing.
    static func displayDimensions(srcW: Int, srcH: Int, sar: AVRational, targetWidth: Int) -> (Int, Int) {
        let dstW = min(targetWidth, srcW)
        let sarNum = sar.num > 0 ? Double(sar.num) : 1
        let sarDen = sar.den > 0 ? Double(sar.den) : 1
        let displayHeight = Double(dstW) * Double(srcH) * sarDen / (Double(srcW) * sarNum)
        let dstH = max(1, Int(displayHeight.rounded()))
        return (dstW, dstH)
    }

    /// Snapshot bounds apply to square-pixel output, after the source SAR corrects its shape.
    private static func clampedWidth(frame: UnsafeMutablePointer<AVFrame>, sar: AVRational,
                                     maxSize: CGSize?) -> Int {
        let nativeW = Int(frame.pointee.width)
        let nativeH = Int(frame.pointee.height)
        guard let maxSize, maxSize.width > 0, maxSize.height > 0, nativeW > 0, nativeH > 0 else {
            return nativeW
        }
        let displayHeight = CGFloat(nativeH) * CGFloat(sar.den) / CGFloat(sar.num)
        // Whole output pixels must fit both limits, including fractional CGSize bounds.
        // Keep the width bound in pixels: dividing by nativeW and multiplying back can
        // turn an exactly fitting integer into the preceding representable value.
        let heightLimitedWidth = maxSize.height.rounded(.down) * CGFloat(nativeW) / displayHeight
        let width = min(CGFloat(nativeW), maxSize.width.rounded(.down), heightLimitedWidth)
        return max(1, Int(width.rounded(.down)))
    }

    /// Copy an RGBA AVFrame (e.g. tone-mapper output) into an owned-buffer CGImage.
    /// Honors linesize (row stride may exceed width*4).
    private static func cgImageFromRGBAFrame(_ frame: UnsafeMutablePointer<AVFrame>) -> CGImage? {
        let w = Int(frame.pointee.width)
        let h = Int(frame.pointee.height)
        guard w > 0, h > 0, let src = frame.pointee.data.0 else { return nil }
        let srcStride = Int(frame.pointee.linesize.0)
        let dstStride = w * 4
        var rgba = Data(count: dstStride * h)
        rgba.withUnsafeMutableBytes { dst in
            for row in 0..<h {
                memcpy(dst.baseAddress!.advanced(by: row * dstStride),
                       src.advanced(by: row * srcStride),
                       dstStride)
            }
        }
        guard let provider = CGDataProvider(data: rgba as CFData),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: dstStride, space: colorSpace, bitmapInfo: bitmapInfo,
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Stream SAR (read at open) is authoritative, per-frame is fallback, square pixels are the
    /// floor. #290: each candidate is judged against the frame it applies to, so a declared ratio
    /// that would smear the picture into a band (a live channel claiming 3:1 on 1920x1080) drops
    /// through instead of scaling a thumbnail to it. See `PixelAspectPolicy`.
    private func resolvedSAR(frame: UnsafeMutablePointer<AVFrame>) -> AVRational {
        let width = frame.pointee.width
        let height = frame.pointee.height
        if streamSAR.num > 1 || streamSAR.den > 1,
           let sane = PixelAspectPolicy.saneSAR(streamSAR, width: width, height: height) {
            return sane
        }
        if let sane = PixelAspectPolicy.saneSAR(
            frame.pointee.sample_aspect_ratio, width: width, height: height) {
            return sane
        }
        return AVRational(num: 1, den: 1)
    }

    /// The sws coefficient table for the matrix `ColorAttachments.presented` resolves, so a gap is
    /// filled here exactly as it is on the buffer playback shows.
    static func swsColorspace(for description: ColorDescription) -> Int32 {
        switch ColorAttachments.presented(description).matrix {
        case kCVImageBufferYCbCrMatrix_ITU_R_601_4:     SWS_CS_ITU601
        case kCVImageBufferYCbCrMatrix_ITU_R_2020:      SWS_CS_BT2020
        case kCVImageBufferYCbCrMatrix_SMPTE_240M_1995: SWS_CS_SMPTE240M
        default:                                        SWS_CS_ITU709
        }
    }

    /// Full range when the frame says so, or when its pixel format is one of the JPEG variants that
    /// carry the range in the format rather than in `color_range`.
    static func isFullRange(_ frame: UnsafePointer<AVFrame>) -> Bool {
        if frame.pointee.color_range == AVCOL_RANGE_JPEG { return true }
        switch AVPixelFormat(rawValue: frame.pointee.format) {
        case AV_PIX_FMT_YUVJ420P, AV_PIX_FMT_YUVJ422P, AV_PIX_FMT_YUVJ444P, AV_PIX_FMT_YUVJ440P, AV_PIX_FMT_YUVJ411P:
            return true
        default:
            return false
        }
    }

    /// sws_scale the frame to RGBA at `targetWidth` (height from source aspect) into an
    /// owned-buffer CGImage. Mirrors the sws tuple-pointer dance in SoftwareVideoDecoder.
    private func convertToCGImage(frame: UnsafeMutablePointer<AVFrame>, targetWidth: Int, highQuality: Bool) -> CGImage? {
        let srcW = Int(frame.pointee.width)
        let srcH = Int(frame.pointee.height)
        guard srcW > 0, srcH > 0, targetWidth > 0 else { return nil }

        let sar = resolvedSAR(frame: frame)

        // Display height from coded aspect scaled by SAR so anamorphic draws true,
        // e.g. NTSC DVD 720x480 SAR 8:9 -> 4:3 not stretched 3:2.
        let (dstW, dstH) = Self.displayDimensions(
            srcW: srcW, srcH: srcH, sar: sar, targetWidth: targetWidth)
        let srcFmt = AVPixelFormat(rawValue: frame.pointee.format)

        swsContext = sws_getCachedContext(
            swsContext,
            Int32(srcW), Int32(srcH), srcFmt,
            Int32(dstW), Int32(dstH), AV_PIX_FMT_RGBA,
            Int32((highQuality ? SWS_BICUBIC : SWS_BILINEAR).rawValue), nil, nil, nil
        )
        guard swsContext != nil else { return nil }
        // Without this sws converts every picture with its BT.601 default, which put a 1080p
        // BT.709 colour bar up to 33 levels off in the still while playback showed it right.
        // The matrix comes from the rule the displayed buffer is tagged by, so both agree.
        let description = ColorDescription(frame: frame)
        let coefficients = sws_getCoefficients(Self.swsColorspace(for: description))
        sws_setColorspaceDetails(
            swsContext, coefficients, Self.isFullRange(frame) ? 1 : 0,
            coefficients, 1, 0, 1 << 16, 1 << 16)

        let bytesPerRow = dstW * 4
        // AE#1257: sws writes into the Data the image keeps. An array copied into Data afterwards
        // held the still twice, and a 4K live session under memory pressure trapped on that copy.
        var rgba = Data(count: bytesPerRow * dstH)

        let ok: Bool = rgba.withUnsafeMutableBytes { raw -> Bool in
            let dstBase = raw.bindMemory(to: UInt8.self).baseAddress
            var dstData: (UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?,
                          UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?)
                = (dstBase, nil, nil, nil, nil, nil, nil, nil)
            var dstLinesize: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32)
                = (Int32(bytesPerRow), 0, 0, 0, 0, 0, 0, 0)

            return withUnsafePointer(to: &frame.pointee.data) { srcDataPtr in
                withUnsafePointer(to: &frame.pointee.linesize) { srcLsPtr in
                    withUnsafeMutablePointer(to: &dstData) { dstPtr in
                        withUnsafeMutablePointer(to: &dstLinesize) { dstLsPtr in
                            let srcSlice = UnsafeRawPointer(srcDataPtr)
                                .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                            let srcLs = UnsafeRawPointer(srcLsPtr)
                                .assumingMemoryBound(to: Int32.self)
                            let dstSlice = UnsafeMutableRawPointer(dstPtr)
                                .assumingMemoryBound(to: UnsafeMutablePointer<UInt8>?.self)
                            let dstLs = UnsafeMutableRawPointer(dstLsPtr)
                                .assumingMemoryBound(to: Int32.self)
                            let scaled = sws_scale(
                                swsContext, srcSlice, srcLs,
                                0, Int32(srcH), dstSlice, dstLs
                            )
                            return scaled > 0
                        }
                    }
                }
            }
        }
        guard ok else { return nil }

        guard let provider = CGDataProvider(data: rgba as CFData),
              let colorSpace = ColorAttachments.colorSpace(for: ColorAttachments.presented(description))
                ?? CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        // sws_scale RGBA yields opaque pixels (alpha 0xFF), so alpha is ignorable not premultiplied.
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(
            width: dstW, height: dstH,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: colorSpace, bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent
        )
    }
}

enum FrameDecodeError: Error, CustomStringConvertible, LocalizedError {
    case noVideoStream
    case noCodecParameters
    case unsupportedCodec
    case allocationFailed
    case parametersCopyFailed(Int32)
    case decoderOpenFailed
    /// No video stream, or no decoder for it, after a read error or a stop cut the stream analysis
    /// short. Retried, unlike `.noVideoStream` and `.unsupportedCodec`.
    case streamAnalysisCutShort

    var description: String {
        switch self {
        case .noVideoStream: "FrameDecode: source has no video stream"
        case .noCodecParameters: "FrameDecode: video stream has no codec parameters"
        case .unsupportedCodec: "FrameDecode: no decoder for the video codec"
        case .allocationFailed: "FrameDecode: avcodec_alloc_context3 failed"
        case .parametersCopyFailed(let code): "FrameDecode: avcodec_parameters_to_context failed (\(code))"
        case .decoderOpenFailed: "FrameDecode: decoder open failed"
        case .streamAnalysisCutShort: "FrameDecode: no usable video stream before the stream analysis was cut short"
        }
    }

    var errorDescription: String? { description }
}
