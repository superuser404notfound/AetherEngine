import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil
import AetherLibswscale

/// libavcodec software video decoder for codecs without VideoToolbox support (e.g. AV1/dav1d on Apple TV).
/// Uses sws_scale (SIMD/NEON-optimized) for YUV→NV12/P010 conversion; required to hit 24fps at 1080p for AV1.
final class SoftwareVideoDecoder: VideoDecodingPipeline, @unchecked Sendable {

    private var codecContext: UnsafeMutablePointer<AVCodecContext>?
    // FFmpeg 8.x exposes SwsContext as a real struct (7.x was OpaquePointer); pointer type must match or call sites miscompile.
    private var swsContext: UnsafeMutablePointer<SwsContext>?
    private var timeBase: AVRational = AVRational(num: 1, den: 90000)
    var onFrame: DecodedFrameHandler?

    /// Fires once (demux thread) on first HDR10+ side data; engine flips videoFormat to .hdr10Plus.
    private var seenHDR10Plus = false
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?

    /// AE#658: fires (decode thread) on the first displayed frame and whenever the decoded format or the
    /// display buffer's format changes. Guarded by `lock`, like everything `emit` reads.
    var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?
    private var decodedFormatKey: DecodedFormatKey?
    private var reportedFormatKey: DecodedFormatKey?

    /// The decoder's own output, taken before a deinterlace graph can rewrite the frame (the hardware
    /// graph hands `emit` a VideoToolbox surface whose pixel format says nothing about the decode).
    struct DecodedFormatKey: Equatable {
        var pixelFormat: Int32
        var color: ColorDescription
        var pixelBufferType: OSType = 0
        var deinterlace: VideoDeinterlace?
    }

    /// True when the source is >8-bit (HDR10, AV1 HDR).
    private var use10Bit = false

    /// Container-declared SAR fallback for anamorphic DVD/SD content (NTSC 720x480, PAL 720x576, widescreen DVDs).
    /// Native VideoToolbox gets this from the container automatically; the software path must attach it explicitly.
    private var streamSAR = AVRational(num: 1, den: 1)

    /// #177: first sane non-square SAR of the stream. Once latched, every frame attaches this value;
    /// interlaced sources can oscillate SAR per-field and a garbage AVCodecContext value (1088:1 seen
    /// in the field) must never flicker the display geometry. Guarded by `lock` (set inside emit).
    private var latchedSAR: AVRational?
    private var loggedSARLatch = false
    /// #290: one line per stream when a declared SAR is dropped for the aspect it produces, so a
    /// smeared picture names its own cause instead of looking like a renderer bug.
    private var loggedSARReject = false

    /// AV1 Dolby Vision (`AV1DolbyVisionRPU.Kind`): every frame gets the RPU
    /// of its temporal unit attached, the way `HardwareVideoDecoder` does it where AV1 decodes in
    /// hardware. The frames already come from a pool of our own, which is what the system's Dolby Vision
    /// display management needs to apply an attached RPU (see `HardwareVideoDecoder.handleDecodedFrame`).
    private var av1DolbyVision: AV1DolbyVisionRPU.Kind?
    /// `dolbyVisionHandling` resolved to the base layer: 10.1 and 10.4 keep their RPU to themselves. Set before
    /// `open`.
    var presentsAV1BaseLayer = false
    private var attachesAV1DolbyVisionRPU: Bool { av1DolbyVision != nil }
    private let rpuTable = AV1DolbyVisionRPUTable(logPrefix: "[SWDecoder]")
    /// The stream has a Dolby Vision record, whatever its tags say. Set in `open`, before the first frame.
    private var isDolbyVision = false
    /// The colour space last made for a frame's tags. Making an SD one takes about 50 us. Guarded by `lock`.
    private var lastColorSpace: (tags: ColorAttachments.Tags, space: CGColorSpace)?

    /// 10-bit AV1: frames reach P010 on the GPU with their film grain applied there, and dav1d is told at
    /// open to export the grain instead of applying it (see `GPUFrameConverter`). Nil for everything else,
    /// which keeps `sws_scale`. Written in `open`, used under `lock` like the sws context.
    private var gpuConverter: GPUFrameConverter?

    /// Frames the GPU converted, grained and had to copy first; nil when this decoder does not use it.
    var gpuConversionCounts: (converted: Int, grained: Int, copied: Int)? {
        lock.lock(); defer { lock.unlock() }
        return gpuConverter?.counts
    }

    /// Set before `open`, by the playback host only. 10-bit AV1 frames then leave the decoder when their GPU
    /// conversion completed, with up to `GPUFrameConverter.slotCount` on the GPU while dav1d decodes the
    /// next (`conversionPipeline`), instead of the decoder's thread waiting for each one. The probe, the
    /// still extractor and the tests read a frame as soon as `decode` returns, so they keep the default.
    var overlapsGPUConversion = false

    /// Whether this decoder's 10-bit AV1 conversion runs in `conversionPipeline` (the tests' check that
    /// the overlapped route is the one under test).
    var convertsInPipeline: Bool {
        lock.lock(); defer { lock.unlock() }
        return conversionPipeline != nil
    }

    /// The pipeline the GPU conversion runs in, when `overlapsGPUConversion` is set and the converter is in
    /// use. Every frame of this decoder goes through it then, a CPU-converted one included, so they stay in
    /// order. Written in `open` and `close`; read under `lock`.
    private var conversionPipeline: PipelinedFrameStage?
    /// The conversion `emitInner` hands the pipeline's `begin` (decode thread, under `lock`), and when
    /// `submit` was called, so the time a frame waits for a free slot counts in its held time.
    private var pendingConversion: PendingConversion?
    private var submitStarted: UInt64 = 0
    /// The frame handler and the feed epoch as the pipeline's delivery queue reads them. Guarded by
    /// `deliveryLock`, never by `lock`: the decode thread holds `lock` while it waits for a free slot in
    /// the pipeline, and only a delivery frees one.
    private let deliveryLock = NSLock()
    private var deliveryHandler: DecodedFrameHandler?
    private var deliveryEpoch: UInt64 = 0

    /// One frame's GPU conversion, waiting for the pipeline's `begin`.
    private struct PendingConversion {
        let converter: GPUFrameConverter
        let frame: UnsafeMutablePointer<AVFrame>
        let pixelBuffer: CVPixelBuffer
        /// The output format for a CPU conversion of the same frame (`OutputFormat.swscaleFormat`).
        let format: AVPixelFormat
    }

    /// A reference to a decoded frame's picture, held until the GPU read it in place; freed with the
    /// completion that holds it.
    private final class HeldFrame: @unchecked Sendable {
        let frame: UnsafeMutablePointer<AVFrame>
        init?(cloning source: UnsafeMutablePointer<AVFrame>) {
            guard let clone = av_frame_clone(source) else { return nil }
            frame = clone
        }
        deinit {
            var f: UnsafeMutablePointer<AVFrame>? = frame
            av_frame_free(&f)
        }
    }

    private var currentDeliveryEpoch: UInt64 {
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        return deliveryEpoch
    }

    private var currentDeliveryHandler: DecodedFrameHandler? {
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        return deliveryHandler
    }

    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth = 0
    private var poolHeight = 0
    private var poolFormat = OutputFormat(tenBit: false, fullRange: false)
    /// The format the last converted frame asked for, so a change is logged once (release-visible) rather
    /// than per frame. Guarded by `lock`, like the pool.
    private var loggedOutputFormat: OutputFormat?

    /// Skip pre-seek frames; decoded for reference but not converted.
    /// Guarded by `skipLock` not `lock`: emit() runs with `lock` held, so a same-lock accessor would deadlock.
    /// CMTime is multi-word: old unsynchronized access was a torn-read candidate.
    var skipUntilPTS: CMTime? {
        get { skipLock.lock(); defer { skipLock.unlock() }; return _skipUntilPTS }
        set { skipLock.lock(); _skipUntilPTS = newValue; skipLock.unlock() }
    }
    private var _skipUntilPTS: CMTime?

    var framesDecoded: UInt64 {
        skipLock.lock(); defer { skipLock.unlock() }; return _framesDecoded
    }
    private var _framesDecoded: UInt64 = 0  // guarded by skipLock

    /// AE#492: guarded by `lock`, the same one `flush()` and `decode(packet:epoch:)` take.
    private var _feedEpoch: UInt64 = 0
    var feedEpoch: UInt64 {
        lock.lock(); defer { lock.unlock() }; return _feedEpoch
    }
    private let skipLock = NSLock()

    /// Clear the skip threshold only if it is still the one we acted on.
    private func clearSkip(ifStillAt threshold: CMTime) {
        skipLock.lock()
        if let current = _skipUntilPTS, CMTimeCompare(current, threshold) == 0 {
            _skipUntilPTS = nil
        }
        skipLock.unlock()
    }

    /// Set for live sessions. A live source is joined wherever it is, and the pictures shown before its first
    /// keyframe can refer to a group of pictures that was never received (an open GOP). libavcodec leaves them
    /// out by itself, except for MPEG-2 coded as single fields: there it draws them as grey blocks and does not
    /// mark them as damaged, so they are told by their time.
    var skipsPicturesBeforeFirstKeyframe = false
    /// Guarded by `lock`. Armed by every open and every flush.
    private var awaitsFirstKeyframe = true

    /// Protects codecContext across the demux thread (decode) and main thread (close/flush).
    private let lock = NSLock()

    /// Called with `lock` held, before the packet is sent. A later threshold of a seek stays.
    private func skipPicturesBefore(firstKeyframe packet: UnsafeMutablePointer<AVPacket>) {
        guard skipsPicturesBeforeFirstKeyframe, awaitsFirstKeyframe,
              codecContext?.pointee.codec_id == AV_CODEC_ID_MPEG2VIDEO,
              packet.pointee.flags & AV_PKT_FLAG_KEY != 0 else { return }
        awaitsFirstKeyframe = false
        let start = SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: timeBase)
        guard start.isValid else { return }
        skipLock.lock()
        if _skipUntilPTS.map({ CMTimeCompare($0, start) < 0 }) ?? true { _skipUntilPTS = start }
        skipLock.unlock()
    }

    /// Deinterlacer for interlaced MPEG-2/VC-1/MPEG-4 (DVD rips, SD broadcast); see DeinterlaceFilter class doc.
    /// Engaged lazily on first interlaced frame; every subsequent frame routes through it. Guarded by `lock`.
    private let deinterlacer = DeinterlaceFilter()

    /// AE#1112: the `[Deinterlace] timing` window. Guarded by `lock`, like the graph it times.
    private var deinterlaceTiming = DeinterlaceTimingWindow()

    private static func elapsedMs(since startNs: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- startNs) / 1_000_000
    }

    /// Deinterlacer selection + cadence from LoadOptions. Set by the host BEFORE `open`;
    /// applied to the filter there (mutating it mid-stream would need a graph rebuild).
    var deinterlaceConfig = DeinterlaceConfig()

    /// True when a pipeline takes every frame this decoder emits: the upscaler's, or the asynchronous copy's
    /// (`AsyncPoolCopy`). A VideoToolbox frame whose format already matches the decoder's own pool then goes
    /// out uncopied, marked for `PoolFrameCopier`: under the upscaler only the frames the stage passes
    /// through are copied, without one every frame is. Set before `open`, later only from the frame handler.
    var handsPoolFramesToStage = false
    /// Logged at the first frame handed over uncopied, so a log says which pipeline took it.
    var poolHandOverLog = SoftwareVideoDecoder.stageHandOverLog
    static let stageHandOverLog = "[SWDecoder] VideoToolbox frames go to the stage without the pool copy"
    private var loggedPoolHandOver = false

    /// #544: decode on the calling thread with no frame-level threading. Set before `open`; the
    /// still extractor is the only caller, everything on a playback path wants the parallel default.
    var decodesSingleThreaded = false

    /// H.264 and HEVC decode through libavcodec's VideoToolbox hwaccel when the host sets this before
    /// `open`; libavcodec still parses the stream, so captions, timestamps and the deinterlacer stay as
    /// they are, and a stream VideoToolbox refuses is decoded in software. See `LoadOptions.softwarePathHardwareDecode`.
    var prefersVideoToolbox = false

    /// The x264 build the stream's first picture names, for an H.264 decoder that may never see that
    /// picture. Set by the host BEFORE `open`; nil leaves libavcodec to read it from the stream.
    /// See `X264BuildTag`.
    var assumedX264Build: Int?

    /// Whether this decoder's frames come from VideoToolbox: the hwaccel opened, and VideoToolbox has
    /// neither refused the stream's format nor failed its way back to software. True from the open on,
    /// before the first frame, the way the native path names its decoder at load.
    var decodesInVideoToolbox: Bool {
        lock.lock()
        defer { lock.unlock() }
        return videoToolboxParameters != nil && !videoToolboxChoice.refused && reportedVideoToolboxDecodes != false
    }

    /// Sodalite#276: fires when `decodesInVideoToolbox` turns out different from what was last reported
    /// (the first hardware frame, a refused format, the fallback to software), so Stats for Nerds follows
    /// the decode instead of the open. Runs on the decode thread with the decoder's lock held: hop, never block.
    var onVideoToolboxDecodeChange: (@Sendable (Bool) -> Void)?

    /// H.264 4:2:2 / 4:4:4 stays on the CPU where the routing sends it to this path because the hardware
    /// decoder does not show it in time (`VideoRoutingPolicy.routesH264AheadOfProbe`): the hwaccel would
    /// hand it straight back to that decoder, and a slow session never trips the failure fallback.
    ///
    /// HEVC whose config record VideoToolbox refused a hardware session for stays on the CPU too. libavcodec
    /// only ENABLES hardware for HEVC (`videotoolbox.c`, every other codec REQUIRES it), so the hwaccel would
    /// open Apple's single-session software HEVC decoder, which produces frames and never trips the fallback,
    /// below real time where multi-threaded libavcodec keeps up (HEVC Rext on an A10X or an Intel Mac).
    nonisolated static func usesVideoToolbox(
        preferred: Bool, codecID: AVCodecID, singleThreaded: Bool, h264Profile: Int32 = AV_PROFILE_UNKNOWN,
        pixelFormat: Int32 = -1, hevcHardwareRefused: Bool = false,
        nativeRendersNon420H264: Bool = VideoRoutingPolicy.nativeRendersNon420H264,
        nativeRenders444H264: Bool = VideoRoutingPolicy.nativeRenders444H264
    ) -> Bool {
        guard preferred, !singleThreaded else { return false }
        switch codecID {
        case AV_CODEC_ID_HEVC:
            return !hevcHardwareRefused
        case AV_CODEC_ID_H264:
            return !VideoRoutingPolicy.routesH264AheadOfProbe(
                profile: h264Profile, pixelFormat: pixelFormat,
                nativeRendersNon420H264: nativeRendersNon420H264, nativeRenders444H264: nativeRenders444H264)
        default:
            return false
        }
    }

    nonisolated static let videoToolboxFailuresBeforeSoftware = 6

    nonisolated static func leavesVideoToolbox(chosen: Bool, framesFromIt: Int, failures: Int) -> Bool {
        chosen && framesFromIt == 0 && failures >= videoToolboxFailuresBeforeSoftware
    }

    final class VideoToolboxChoice: @unchecked Sendable {
        var chosen = false
        var refused = false
    }

    private let videoToolboxChoice = VideoToolboxChoice()
    private var videoToolboxDevice: UnsafeMutablePointer<AVBufferRef>?
    private var videoToolboxParameters: UnsafeMutablePointer<AVCodecParameters>?
    private var videoToolboxFrames = 0
    private var videoToolboxFailures = 0
    private var loggedVideoToolboxRefusal = false
    private var reportedVideoToolboxDecodes: Bool?
    private var hardwareTransferFrame: UnsafeMutablePointer<AVFrame>?

    private static let choosesVideoToolbox: @convention(c) (UnsafeMutablePointer<AVCodecContext>?, UnsafePointer<AVPixelFormat>?) -> AVPixelFormat = { ctx, fmts in
        guard let fmts else { return AV_PIX_FMT_NONE }
        let choice = ctx?.pointee.opaque.map { Unmanaged<VideoToolboxChoice>.fromOpaque($0).takeUnretainedValue() }
        var i = 0
        while fmts[i] != AV_PIX_FMT_NONE {
            if fmts[i] == AV_PIX_FMT_VIDEOTOOLBOX {
                choice?.chosen = true
                choice?.refused = false
                return fmts[i]
            }
            i += 1
        }
        choice?.refused = true
        return FFmpegDecoderContext.softwareOnlyGetFormat(ctx, fmts)
    }

    /// Decode threads on a playback path: one per core, at most 16.
    ///
    /// Under frame threading every thread past the first holds one frame back until more packets
    /// arrive, so the count is also output delay, and libavcodec warns above 16 ("Using a thread
    /// count greater than 16 is not recommended"), where its own automatic choice stops. Uncapped on
    /// an 18-core Mac (Mac17,6) the decoder held 17 frames: a 40-packet progressive H.264 delivered
    /// 23, and a Live source whose reads stalled kept 17 frames it had already received off the
    /// screen. Capped it holds at most 15, as a 16-core Mac already did; that remaining delay is
    /// frame threading's own. Apple TV, iPhone and iPad have far fewer cores.
    ///
    /// AE#1418: a known low frame rate caps it further, so the held frames stay within two seconds. At
    /// 1 fps 16 threads hold 15 s of picture, more than the read-ahead of the audio pacing (4 s), and
    /// the picture stayed that far behind the sound. 0 stands for an unknown rate.
    nonisolated static func playbackThreadCount(activeProcessorCount: Int, frameRate: Double) -> Int {
        let threads = max(1, min(16, activeProcessorCount))
        guard frameRate.isFinite, frameRate > 0, frameRate < 8 else { return threads }
        return max(1, min(threads, Int(frameRate * 2)))
    }

    /// The stream's average frame rate, 0 when the container names none.
    private var streamFrameRate: Double = 0

    /// The pixel buffer format this decoder hands the display layer, read off the decoded frame (audit
    /// DEC-107). The container's declaration alone missed two cases: `color_range` was never read, so a
    /// full-range AV1 / VP9 / HEVC picture was labelled video range and shown crushed, and
    /// `bits_per_raw_sample` is 0 for libdav1d and the AV1 / VP9 parsers, so a 10-bit SDR stream was
    /// dithered down to 8 bit.
    struct OutputFormat: Equatable {
        var tenBit: Bool
        var fullRange: Bool

        var pixelFormatType: OSType {
            switch (tenBit, fullRange) {
            case (false, false): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            case (false, true): return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            case (true, false): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            case (true, true): return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
            }
        }

        var swscaleFormat: AVPixelFormat { tenBit ? AV_PIX_FMT_P010LE : AV_PIX_FMT_NV12 }
    }

    /// `streamIs10Bit` is the open-time verdict (declared depth or an HDR transfer) and only ever widens
    /// the answer. The range is a LABEL: the legacy `sws_scale` reads a source's range from the pixel
    /// format alone (the yuvj family), so a full-range frame in a plain 4:2:0 format is copied across
    /// untouched and only has to be tagged as what it is. Asking swscale to convert would take 4K off its
    /// unscaled NV12 / P010 path, and a yuvj source IS converted to video range by swscale itself, so it
    /// stays video range here.
    nonisolated static func outputFormat(pixelFormat: Int32, colorRange: AVColorRange,
                                         streamIs10Bit: Bool) -> OutputFormat {
        let format = AVPixelFormat(rawValue: pixelFormat)
        let depth = av_pix_fmt_desc_get(format)?.pointee.comp.0.depth ?? 8
        let convertedBySwscale: Bool
        switch format {
        case AV_PIX_FMT_YUVJ420P, AV_PIX_FMT_YUVJ422P, AV_PIX_FMT_YUVJ444P, AV_PIX_FMT_YUVJ440P:
            convertedBySwscale = true
        default:
            convertedBySwscale = false
        }
        return OutputFormat(tenBit: streamIs10Bit || depth > 8,
                            fullRange: colorRange == AVCOL_RANGE_JPEG && !convertedBySwscale)
    }

    /// AE#499: what the container declared about colour, captured at `open` before a single frame
    /// exists. A decoded frame carries the VUI alone, and a remux whose VUI is empty would otherwise
    /// reach `attachColorSpace` as an untagged picture, so an HDR10 file decoded in software lost its
    /// PQ / BT.2020 attachments while the same file through the hardware decoder (which reads
    /// `codecpar`) kept them. Written once in `open`, before the host can feed a packet, and read on
    /// the decode thread afterwards, the same discipline `use10Bit` and the other open-time fields keep.
    private var containerColor = ColorDescription.unspecified

    /// AE#957: the container's HDR10 static metadata (`mdcv` / `clli`, Matroska's colour metadata),
    /// for a PQ stream. Written in `open` like `containerColor`.
    private var containerHDR10 = HDR10StaticMetadataSEI.Values.none
    /// The last values a decoded frame carried. libavcodec exports them only on some frames (HEVC on
    /// the pictures whose access unit had the SEI), so they stay until a frame brings new ones. Updated
    /// as each frame leaves the decoder; guarded by `lock`, like everything `emit` reads.
    private var streamHDR10 = HDR10StaticMetadataSEI.Values.none

    /// Deinterlaced frames dropped for carrying no PTS (see the drop site in decode()). Guarded by `lock`.
    private var droppedUntimestampedFields = 0

    /// #407: frames whose PTS was reconstructed from `best_effort_timestamp` (see the repair site
    /// in drainDecodedFrames()). Guarded by `lock`.
    private var repairedTimestamps = 0

    /// GPU-side copy from the hw-deinterlace filter's pool buffers into `pixelBufferPool` (see
    /// the VT branch in emit()). Created lazily on the first hw frame; guarded by `lock`.
    private var transferSession: VTPixelTransferSession?
    private var loggedTransferFailure = false

    /// #220: a send failure that survives the drain-and-retry is release-visible once per
    /// decoder, so a wedge that is a genuine decode error is distinguishable in a field log
    /// from one that is not.
    private var loggedSendFailure = false

    /// Configured before open, only for the AVI MPEG-4 software-cache route. Observation metadata
    /// never supplies frame timestamps; the established reorder/repair algorithm is unchanged.
    var onCacheTiming: (@Sendable (UInt64, Int64, Int64) -> Void)?

    func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {
        self.onFrame = onFrame
        deinterlacer.config = deinterlaceConfig
        lock.lock()
        awaitsFirstKeyframe = true
        lock.unlock()

        guard let codecpar = stream.pointee.codecpar else {
            throw VideoDecoderError.noCodecParameters
        }

        timeBase = stream.pointee.time_base
        let rate = stream.pointee.avg_frame_rate
        streamFrameRate = rate.num > 0 && rate.den > 0 ? Double(rate.num) / Double(rate.den) : 0

        // Container SAR fallback; see streamSAR. Frames usually carry their own (MPEG-2 seq header, from frame 1).
        //
        // Both fields, because they carry different sources and only one of them is the container's.
        // `codecpar` holds what the bitstream declared (mpegts/mpeg-ps fill it from the parser), while
        // a container-declared ratio reaches AVStream alone: Matroska writes its DisplayWidth quotient
        // to `st->sample_aspect_ratio` (matroskadec.c) and MP4 does the same with `pasp` (mov.c),
        // leaving codecpar at 0:1. Reading codecpar alone left this fallback dead in exactly the case
        // it exists for, an anamorphic source whose ratio lives in the container rather than in the
        // stream, which is every DVD remuxed to MKV in a codec whose bitstream cannot carry SAR.
        streamSAR = Self.declaredStreamSAR(
            bitstream: codecpar.pointee.sample_aspect_ratio,
            container: stream.pointee.sample_aspect_ratio
        )

        guard let codec = avcodec_find_decoder(codecpar.pointee.codec_id) else {
            throw VideoDecoderError.unsupportedCodec(id: codecpar.pointee.codec_id.rawValue)
        }

        // 10-bit AV1 converts on the GPU, and its grain is applied there: dav1d only exports the
        // parameters. Decided before the open, since that is when dav1d reads whether to apply it.
        gpuConverter = nil
        if GPUFrameConverter.enabled, codecpar.pointee.codec_id == AV_CODEC_ID_AV1,
           codecpar.pointee.format == AV_PIX_FMT_YUV420P10LE.rawValue,
           let converter = GPUFrameConverter() {
            gpuConverter = converter
        }

        var hardware = false
        if Self.usesVideoToolbox(preferred: prefersVideoToolbox, codecID: codecpar.pointee.codec_id,
                                 singleThreaded: decodesSingleThreaded, h264Profile: codecpar.pointee.profile,
                                 pixelFormat: codecpar.pointee.format,
                                 hevcHardwareRefused: prefersVideoToolbox && codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
                                    && VTCapabilityProbe.hardwareDecodeVerdict(codecpar: codecpar) == .unsupported),
           av_hwdevice_ctx_create(&videoToolboxDevice, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0,
           videoToolboxDevice != nil {
            videoToolboxParameters = avcodec_parameters_alloc()
            hardware = videoToolboxParameters.map { avcodec_parameters_copy($0, codecpar) >= 0 } ?? false
        }
        var hardwareContext: UnsafeMutablePointer<AVCodecContext>?
        if hardware {
            do { hardwareContext = try openCodecContext(codec: codec, codecpar: codecpar, hardware: true) }
            catch {
                EngineLog.emit("[SWDecoder] VideoToolbox hwaccel did not open (\(error)); "
                               + "libavcodec decodes in software", category: .swPlayback)
            }
        }
        let ctx: UnsafeMutablePointer<AVCodecContext>
        if let hardwareContext {
            ctx = hardwareContext
        } else {
            releaseVideoToolbox()
            ctx = try openCodecContext(codec: codec, codecpar: codecpar, hardware: false)
        }
        codecContext = ctx

        // The playback host's 10-bit AV1: the conversion overlaps the decode (see `overlapsGPUConversion`).
        // A frame is stamped with the feed epoch it was emitted under and delivered only while that epoch
        // is live, so a flush retires what is still on the GPU the way it retires undecoded packets.
        conversionPipeline = nil
        if gpuConverter != nil, overlapsGPUConversion, !decodesSingleThreaded {
            deliveryLock.lock()
            deliveryHandler = onFrame
            deliveryEpoch = _feedEpoch
            deliveryLock.unlock()
            conversionPipeline = PipelinedFrameStage(
                depth: GPUFrameConverter.slotCount,
                stamp: { [weak self] in self?.currentDeliveryEpoch ?? 0 },
                isCurrent: { [weak self] epoch in self?.currentDeliveryEpoch == epoch },
                deliver: { [weak self] buffer, pts, hdr10Plus in
                    // Read first, so the decoder is not kept alive across the host's handler.
                    let handler = self?.currentDeliveryHandler
                    handler?(buffer, pts, hdr10Plus)
                },
                begin: { [weak self] _, _, _ in self?.beginPendingConversion() ?? .passThrough })
        }

        containerColor = ColorDescription(codecpar: codecpar)
        containerHDR10 = codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084
            ? HDR10StaticMetadataSEI.fromCodedSideData(codecpar) : .none
        let bitsPerSample = codecpar.pointee.bits_per_raw_sample
        let isHDRTransfer = ColorAttachments.isHDRTransfer(codecpar.pointee.color_trc)
        av1DolbyVision = AV1DolbyVisionRPU.kind(stream: stream, baseLayerOnly: presentsAV1BaseLayer)
        use10Bit = bitsPerSample > 8 || isHDRTransfer || av1DolbyVision == .ipt
        isDolbyVision = AetherEngine.dvConfig(stream: stream) != nil

        // Release-visible log (no #if DEBUG): needed for TestFlight users and DrHurt #4 black-screen reports.
        EngineLog.emit("[SWDecoder] Opened: \(codecpar.pointee.width)x\(codecpar.pointee.height), codec=\(String(cString: codec.pointee.name)), threads=\(ctx.pointee.thread_count), \(use10Bit ? "10-bit" : "8-bit")"
                       + (videoToolboxParameters != nil ? ", VideoToolbox hwaccel" : "")
                       + (av1DolbyVision.map { ", Dolby Vision \($0.label) (RPU attached per frame)" } ?? "")
                       + (gpuConverter != nil ? ", P010 and film grain on the GPU" : "")
                       + (conversionPipeline != nil ? " (\(GPUFrameConverter.slotCount) frames in flight)" : ""),
                       category: .swPlayback)
    }

    private func openCodecContext(codec: UnsafePointer<AVCodec>, codecpar: UnsafePointer<AVCodecParameters>,
                                  hardware: Bool) throws -> UnsafeMutablePointer<AVCodecContext> {
        do {
            return try FFmpegDecoderContext.open(
                codec: codec, codecpar: codecpar, maxPixels: FFmpegDecoderContext.maxVideoPixels,
                // Belt-and-suspenders with the get_format rejection: some decoders ignore get_format.
                options: decoderOptions(codecpar: codecpar, hardware: hardware)
            ) { ctx in
                if hardware, let device = videoToolboxDevice {
                    ctx.pointee.hw_device_ctx = av_buffer_ref(device)
                    ctx.pointee.opaque = Unmanaged.passUnretained(videoToolboxChoice).toOpaque()
                    ctx.pointee.get_format = Self.choosesVideoToolbox
                } else {
                    // Reject VideoToolbox pixel format to force pure software decode (some decoders ignore this).
                    ctx.pointee.get_format = FFmpegDecoderContext.softwareOnlyGetFormat
                }

                if decodesSingleThreaded || hardware {
                    // The VideoToolbox hwaccel is not thread-safe, so frame threading serialises it and only
                    // adds a frame of delay and a hardware surface in flight per thread. One thread also keeps
                    // get_format on the calling thread, under `lock`, where the choice it writes is read.
                    // #544: a still run is one short GOP decoded once. Frame-level threading buys throughput
                    // nobody is waiting for and costs output delay plus a second worker pool.
                    ctx.pointee.thread_count = 1
                    ctx.pointee.thread_type = 0
                } else {
                    ctx.pointee.thread_count = Int32(Self.playbackThreadCount(
                        activeProcessorCount: ProcessInfo.processInfo.activeProcessorCount,
                        frameRate: streamFrameRate))
                    ctx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE
                }

                if gpuConverter != nil {
                    ctx.pointee.export_side_data |= Int32(AV_CODEC_EXPORT_DATA_FILM_GRAIN)
                }

                if onCacheTiming != nil { ctx.pointee.flags |= AV_CODEC_FLAG_COPY_OPAQUE }
            }
        } catch FFmpegDecoderContext.Failure.allocation {
            throw VideoDecoderError.sessionCreationFailed(status: -1)
        } catch FFmpegDecoderContext.Failure.parameters {
            throw VideoDecoderError.noCodecParameters
        } catch {
            throw VideoDecoderError.sessionCreationFailed(status: -2)
        }
    }

    private func decoderOptions(codecpar: UnsafePointer<AVCodecParameters>, hardware: Bool) -> [String: String] {
        var options: [String: String] = hardware ? [:] : ["hwaccel": "none"]
        options[X264BuildTag.decoderOptionName] = X264BuildTag.decoderOption(
            codecID: codecpar.pointee.codec_id, build: assumedX264Build)
        return options
    }

    private func releaseVideoToolbox() {
        if videoToolboxDevice != nil { av_buffer_unref(&videoToolboxDevice) }
        if videoToolboxParameters != nil { avcodec_parameters_free(&videoToolboxParameters) }
    }

    /// What one stream taught about VideoToolbox, so a reopened decoder starts the fallback afresh.
    private func resetVideoToolboxCounters() {
        videoToolboxFrames = 0
        videoToolboxFailures = 0
        loggedVideoToolboxRefusal = false
        reportedVideoToolboxDecodes = nil
        videoToolboxChoice.chosen = false
        videoToolboxChoice.refused = false
    }

    private func reportVideoToolboxDecodes(_ decodes: Bool) {
        guard reportedVideoToolboxDecodes != decodes else { return }
        reportedVideoToolboxDecodes = decodes
        onVideoToolboxDecodeChange?(decodes)
    }

    private func leaveVideoToolboxIfItFails() {
        lock.lock()
        defer { lock.unlock() }
        guard let parameters = videoToolboxParameters, codecContext != nil,
              Self.leavesVideoToolbox(chosen: videoToolboxChoice.chosen && !videoToolboxChoice.refused,
                                      framesFromIt: videoToolboxFrames, failures: videoToolboxFailures),
              let codec = avcodec_find_decoder(parameters.pointee.codec_id),
              let software = try? openCodecContext(codec: codec, codecpar: parameters, hardware: false) else { return }
        avcodec_free_context(&codecContext)
        codecContext = software
        releaseVideoToolbox()
        reportVideoToolboxDecodes(false)
        EngineLog.emit("[SWDecoder] VideoToolbox failed \(videoToolboxFailures) packets before its first frame; "
                       + "libavcodec decodes in software from the next keyframe", category: .swPlayback)
    }

    private func noteVideoToolboxFailure() {
        guard videoToolboxParameters != nil, videoToolboxFrames == 0, videoToolboxChoice.chosen,
              !videoToolboxChoice.refused else { return }
        videoToolboxFailures += 1
    }

    private func noteDecodedFrame(_ f: UnsafeMutablePointer<AVFrame>) {
        guard videoToolboxParameters != nil else { return }
        if f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            videoToolboxFrames += 1
            reportVideoToolboxDecodes(true)
            if videoToolboxFrames == 1 {
                EngineLog.emit("[SWDecoder] VideoToolbox decodes: first hardware frame \(f.pointee.width)x\(f.pointee.height)",
                               category: .swPlayback)
            }
        } else {
            reportVideoToolboxDecodes(false)
            if !loggedVideoToolboxRefusal {
                loggedVideoToolboxRefusal = true
                EngineLog.emit("[SWDecoder] VideoToolbox refused \(f.pointee.width)x\(f.pointee.height) "
                               + "\(av_get_pix_fmt_name(AVPixelFormat(rawValue: f.pointee.format)).map { String(cString: $0) } ?? "?"); "
                               + "libavcodec decodes in software", category: .swPlayback)
            }
        }
    }

    nonisolated static func decodedPixelFormat(_ f: UnsafePointer<AVFrame>) -> Int32 {
        guard f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue, let frames = f.pointee.hw_frames_ctx,
              let data = frames.pointee.data else { return f.pointee.format }
        return UnsafeRawPointer(data).assumingMemoryBound(to: AVHWFramesContext.self).pointee.sw_format.rawValue
    }

    private func softwareCopy(of f: UnsafeMutablePointer<AVFrame>) -> UnsafeMutablePointer<AVFrame>? {
        if hardwareTransferFrame == nil { hardwareTransferFrame = av_frame_alloc() }
        guard let copy = hardwareTransferFrame else { return nil }
        av_frame_unref(copy)
        guard av_hwframe_transfer_data(copy, f, 0) >= 0, av_frame_copy_props(copy, f) >= 0 else {
            av_frame_unref(copy)
            return nil
        }
        return copy
    }

    /// #407: the timestamp to put on a decoded frame that carries none, or nil when the frame is
    /// already timed (the common case, and the one that must stay untouched: a decoder-set PTS is
    /// always at least as good as the reconstruction, and `best_effort_timestamp` can trail it).
    ///
    /// `AV_NOPTS_VALUE` is `Int64.min`. `best_effort_timestamp` is libavcodec's own
    /// `guess_correct_pts(pts, pkt_dts)`, so a frame with neither cannot be timed by any means the
    /// decoder has and stays unschedulable; the layer below drops it rather than wedging the queue.
    static func repairedPTS(pts: Int64, bestEffort: Int64) -> Int64? {
        guard pts == Int64.min, bestEffort != Int64.min else { return nil }
        return bestEffort
    }

    /// What to do with a packet after `avcodec_send_packet` returned `ret` (#220).
    enum PacketSendDisposition: Equatable {
        /// The decoder took the packet.
        case accepted
        /// `AVERROR(EAGAIN)`: the packet was NOT consumed. The decoder's output queue is full
        /// and has to be read before it accepts more input, which is legal at any time under
        /// frame threading (a packet that yields no frame, reorder delay, thread_count packets
        /// in flight). Drain, then send the same packet again.
        case drainAndRetry
        /// A real decode error. Drop the packet; the decoder stays usable for the next one.
        case dropped
    }

    nonisolated static func disposition(forSendResult ret: Int32) -> PacketSendDisposition {
        if ret >= 0 { return .accepted }
        return ret == FFmpegErr.eagain ? .drainAndRetry : .dropped
    }

    /// Feed one packet and deliver whatever the decoder produces.
    ///
    /// #220: this used to `return` on any negative send result without draining. EAGAIN is not
    /// an error, and returning on it both dropped the packet and left the output queue full, so
    /// every subsequent send hit the same wall: video wedged permanently until a seek flushed
    /// the decoder, while audio kept playing.
    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64? = nil) {
        // Before the send, outside the lock (libdovi parses the RPU here). A packet a flush then retires
        // leaves an entry no frame will ask for, bounded by the table.
        if attachesAV1DolbyVisionRPU, let data = packet.pointee.data, packet.pointee.size > 0 {
            rpuTable.store(temporalUnit: UnsafePointer(data), size: Int(packet.pointee.size),
                           pts: SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: timeBase))
        }
        lock.lock()
        // AE#492: a packet decided on before a flush must not be sent after it. Checked here rather
        // than at the caller because only this lock orders the two: `flush()` takes it to retire the
        // epoch, so either the send happens first and the flush drops what it produced, or the flush
        // happens first and the send never runs.
        if let epoch, epoch != _feedEpoch { lock.unlock(); return }
        guard let ctx = codecContext else { lock.unlock(); return }
        skipPicturesBefore(firstKeyframe: packet)
        var sendStart = DispatchTime.now().uptimeNanoseconds
        var sendRet = avcodec_send_packet(ctx, packet)
        if deinterlacer.isActive { deinterlaceTiming.addDecode(ms: Self.elapsedMs(since: sendStart)) }
        lock.unlock()

        if Self.disposition(forSendResult: sendRet) == .drainAndRetry {
            drainDecodedFrames()
            lock.lock()
            // Audit DEC-1: the drain drops the lock between frames, so a flush can land in it.
            if let epoch, epoch != _feedEpoch { lock.unlock(); return }
            sendStart = DispatchTime.now().uptimeNanoseconds
            // The VideoToolbox fallback can replace the context, so compare identity, not presence.
            sendRet = codecContext != ctx ? FFmpegErr.einval : avcodec_send_packet(ctx, packet)
            if deinterlacer.isActive { deinterlaceTiming.addDecode(ms: Self.elapsedMs(since: sendStart)) }
            lock.unlock()
        }
        if Self.disposition(forSendResult: sendRet) == .dropped {
            lock.lock()
            noteVideoToolboxFailure()
            lock.unlock()
            if !loggedSendFailure {
                loggedSendFailure = true
                EngineLog.emit("[SWDecoder] send_packet returned \(sendRet); packet dropped (logged once)",
                               category: .swPlayback)
            }
        }
        // Drain regardless: a dropped packet does not invalidate frames the decoder already holds.
        drainDecodedFrames()
        leaveVideoToolboxIfItFails()
    }

    /// Pull every frame the decoder can currently produce, through the deinterlacer when one is
    /// active. Exits on EAGAIN (needs more input) or EOF, the same condition the receive loop
    /// has always used.
    private func drainDecodedFrames() {
        lock.lock()
        guard let ctx = codecContext else { lock.unlock(); return }
        var frame: UnsafeMutablePointer<AVFrame>? = av_frame_alloc()
        guard let f = frame else { lock.unlock(); return }
        lock.unlock()

        var filtered: UnsafeMutablePointer<AVFrame>? = nil

        while true {
            lock.lock()
            guard codecContext == ctx else { lock.unlock(); break }
            let receiveStart = DispatchTime.now().uptimeNanoseconds
            let ret = avcodec_receive_frame(ctx, f)
            let receiveMs = Self.elapsedMs(since: receiveStart)
            guard ret >= 0 else {
                if ret != FFmpegErr.eagain, ret != FFmpegErr.eof { noteVideoToolboxFailure() }
                if deinterlacer.isActive { deinterlaceTiming.addDecode(ms: receiveMs) }
                lock.unlock()
                break
            }
            noteDecodedFrame(f)

            // AE#499: fill the fields the VUI left open from the container's declaration BEFORE any
            // consumer reads the frame, for the same reason the timestamp repair below runs here.
            ColorDescription.backfill(frame: f, container: containerColor)
            decodedFormatKey = DecodedFormatKey(pixelFormat: Self.decodedPixelFormat(f), color: ColorDescription(frame: f))
            // AE#957: every decoded frame, so the values a pre-roll frame (skipped, not emitted) carried still count.
            if f.pointee.nb_side_data > 0 {
                streamHDR10 = HDR10StaticMetadataSEI.fromFrameSideData(f).filling(from: streamHDR10)
            }

            // #407: repair the frame's own timestamp BEFORE anything reads it. A frame that reaches
            // the renderer with no PTS is unschedulable and gets dropped there, so every consumer
            // below (captions, the deinterlace graph, emit) has to see the repaired value, not just
            // the one that happens to be looked at last. `best_effort_timestamp` is libavcodec's
            // guess_correct_pts(pts, pkt_dts), the same reconstruction every other FFmpeg-based
            // player consumes, and it is the only timestamp left when the container carried decode
            // timestamps alone: Matroska V_MS/VFW/FOURCC tracks (VC-1, the legacy MS codecs) put the
            // block time in DTS, and live MPEG-TS delivers untimed pictures outright. The demuxer's
            // `+genpts` normally fills those in a packet earlier; this is the layer that has to hold
            // when it cannot (an open that never got the flag, a frame the reconstruction skipped).
            if let repaired = Self.repairedPTS(
                pts: f.pointee.pts, bestEffort: f.pointee.best_effort_timestamp
            ) {
                f.pointee.pts = repaired
                repairedTimestamps += 1
                if repairedTimestamps == 1 || repairedTimestamps % 250 == 0 {
                    EngineLog.emit(
                        "[SWDecoder] repaired \(repairedTimestamps) frame timestamp(s) from best_effort_timestamp",
                        category: .swPlayback
                    )
                }
            }

            if let onCacheTiming, let (sourceEpoch, position) = SoftwarePacketCacheIdentity.identity(f) {
                onCacheTiming(sourceEpoch, position, f.pointee.pts)
            }

            // #131: A53 captions surface as decoded-frame side data on the FFmpeg path (MPEG-2
            // picture user data and friends). Presentation order by construction of decoder output.
            // Frames without any are reported too: they are the CEA-708 decoder's clock.
            if let onA53 = onA53Captions, f.pointee.pts != Int64.min, timeBase.den > 0 {
                var extracted: [CCDataParser.CCTriplet] = []
                if let sd = av_frame_get_side_data(f, AV_FRAME_DATA_A53_CC),
                   let sdData = sd.pointee.data, sd.pointee.size >= 3 {
                    extracted = CCDataParser.parseCCDataTriplets(bytes: sdData, count: Int(sd.pointee.size))
                }
                onA53(extracted, Double(f.pointee.pts) * Double(timeBase.num) / Double(timeBase.den))
            }

            let isInterlaced = (f.pointee.flags & (1 << 3)) != 0  // AV_FRAME_FLAG_INTERLACED
            if isInterlaced || deinterlacer.isActive { deinterlaceTiming.addDecode(ms: receiveMs) }
            // #853: decimate stamps its output from the graph's first frame plus one tick per frame, so a
            // source frame that never arrived would shift every later picture against the audio. Flush
            // what the graph holds and let this frame build a fresh one that anchors on it.
            if deinterlacer.isActive, deinterlacer.breaksInverseTelecineCadence(f, timeBase: timeBase) {
                if filtered == nil { filtered = av_frame_alloc() }
                if deinterlacer.sendEndOfStream() >= 0, let out = filtered { emitFilteredFramesLocked(out) }
                deinterlacer.teardown()
            }
            // The graph takes system-memory frames, so a VideoToolbox frame is copied down first.
            if isInterlaced || deinterlacer.isActive,
               let field = f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue ? softwareCopy(of: f) : f {
                let buildsBefore = deinterlacer.graphBuilds
                let ensureStart = DispatchTime.now().uptimeNanoseconds
                let graphReady = deinterlacer.ensureGraph(frame: field, timeBase: timeBase)
                let ensureMs = Self.elapsedMs(since: ensureStart)
                if deinterlacer.graphBuilds != buildsBefore {
                    deinterlaceTiming.addBuild(ms: ensureMs)
                } else {
                    deinterlaceTiming.addPush(ms: ensureMs)
                }
                if graphReady {
                    let pushStart = DispatchTime.now().uptimeNanoseconds
                    let pushRet = deinterlacer.push(field)
                    deinterlaceTiming.addPush(ms: Self.elapsedMs(since: pushStart))
                    if pushRet >= 0 {
                        let active = deinterlacer.activeDeinterlace
                        decodedFormatKey?.deinterlace = active
                        let pts = f.pointee.pts
                        av_frame_unref(f)
                        if filtered == nil { filtered = av_frame_alloc() }
                        if let out = filtered { emitFilteredFramesLocked(out) }
                        if let active {
                            let seconds = pts != Int64.min && timeBase.den > 0
                                ? Double(pts) * Double(timeBase.num) / Double(timeBase.den) : nil
                            if let report = deinterlaceTiming.finishInput(
                                label: DeinterlaceTimingWindow.label(for: active), ptsSeconds: seconds
                            ) {
                                EngineLog.emit(report.logLine, category: .swPlayback)
                            }
                        }
                        lock.unlock()
                        continue
                    }
                }
                // No deinterlacer in linked build or graph failure: fall through and render as-is (combing, but playing).
                deinterlaceTiming.discardPending()
            }
            // emit() must stay under `lock`: close() frees swsContext/pixelBufferPool under the same lock;
            // emitting unlocked raced a stop() into a use-after-free of the sws context.
            emit(f, timeBase: timeBase)
            lock.unlock()
        }

        av_frame_free(&frame)
        if filtered != nil { av_frame_free(&filtered) }
    }

    /// Pulls everything the deinterlacer can produce into `out` and emits it. Called under `lock`.
    /// A pull error other than EAGAIN or EOF drops the graph (DEC-202).
    private func emitFilteredFramesLocked(_ out: UnsafeMutablePointer<AVFrame>) {
        while true {
            let pullStart = DispatchTime.now().uptimeNanoseconds
            let ret = deinterlacer.pull(into: out)  // filter holds 1-2 frames lookahead; push can yield EAGAIN
            deinterlaceTiming.addPull(ms: Self.elapsedMs(since: pullStart))
            guard ret >= 0 else {
                deinterlacer.noteGraphError(afterPull: ret)
                break
            }
            deinterlaceTiming.addOutput()
            // Untimestamped output is unschedulable: yadif's SECOND field is
            // cur.pts + next.pts, which is NOPTS whenever either source frame
            // lacked a PTS (live TS delivers those); an invalid-PTS sample
            // can't be paced by the render synchronizer and can wedge the
            // display queue. Drop it; at field rate the neighbor field covers.
            if out.pointee.pts == Int64.min {
                droppedUntimestampedFields += 1
                if droppedUntimestampedFields == 1 || droppedUntimestampedFields % 250 == 0 {
                    EngineLog.emit(
                        "[SWDecoder] dropped \(droppedUntimestampedFields) untimestamped deinterlaced frame(s)",
                        category: .swPlayback
                    )
                }
                av_frame_unref(out)
                continue
            }
            // Filtered PTS rides the sink's time_base, NOT the stream's: yadif/bwdif
            // halve the link time_base, and send_field puts the two fields of a frame
            // on odd/even ticks of that halved base (see DeinterlaceFilter class doc).
            emit(out, timeBase: deinterlacer.outputTimeBase, fromGraph: true)
            av_frame_unref(out)
        }
    }

    /// Convert + deliver one decoded (or deinterlaced) frame: skip threshold, pixel buffer
    /// extraction, HDR10+ side data, onFrame. Shared by the direct and deinterlaced paths.
    /// `tb` is the time_base the frame's PTS rides on: the stream time_base for direct frames,
    /// `DeinterlaceFilter.outputTimeBase` for filtered ones (halved by yadif/bwdif; with
    /// send_field the fields sit on odd/even ticks, so rescaling into the stream base would
    /// collapse each pair to duplicate timestamps).
    /// `fromGraph` marks a deinterlaced frame, whose copy into a pixel buffer `[Deinterlace] timing` counts.
    private func emit(_ f: UnsafeMutablePointer<AVFrame>, timeBase tb: AVRational, fromGraph: Bool = false) {
        // Per-frame autorelease pool: the decode/feed loops are single long-running dispatch
        // blocks, so without this, ObjC transients (VTPixelTransferSession internals, CV
        // bridging) accumulate in the block's last-resort pool and only pop at session end,
        // AFTER close() tore the session down, crashing the pop with an over-release
        // (EXC_BAD_ACCESS in AutoreleasePoolPage::releaseUntil on engine.sw.feed), and
        // bloating memory for the whole channel visit meanwhile.
        autoreleasepool { emitInner(f, timeBase: tb, fromGraph: fromGraph) }
    }

    private func emitInner(_ f: UnsafeMutablePointer<AVFrame>, timeBase tb: AVRational, fromGraph: Bool) {
        let cmPTS = SourceTimestampBounds.cmTime(ticks: f.pointee.pts, timeBase: tb)
        skipLock.lock()
        _framesDecoded &+= 1
        skipLock.unlock()
        // Taken before the pre-roll skip, so a skipped frame does not leave its RPU in the table.
        let rpu = attachesAV1DolbyVisionRPU ? rpuTable.take(for: cmPTS) : nil
        if let threshold = skipUntilPTS, cmPTS.isValid {
            if CMTimeCompare(cmPTS, threshold) < 0 {
                return
            }
            // Compare-and-clear: a concurrent seek can install a new threshold; blindly nil-ing would discard it.
            clearSkip(ifStillAt: threshold)
        }

        let pixelBuffer: CVPixelBuffer
        // A graph frame handed over uncopied: its hold is parked until the stage takes it in `submit`, and
        // whatever no stage took is dropped once delivery returned.
        var parkedHold: CVPixelBuffer?
        defer { if let parkedHold { _ = PoolFrameCopier.takeHold(for: parkedHold) } }
        if f.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue {
            // Hardware deinterlace path: the frame wraps a CVPixelBuffer from FFmpeg's
            // VideoToolbox hwframes pool (data[3]). Do NOT hand that buffer to the display
            // layer: its IOSurfaces carry different properties than our pool's, and on tvOS
            // the display's direct video plane wedges on the first such frame, while GPU
            // compositing keeps rendering them (visible through translucent overlays). A
            // VTPixelTransferSession copies GPU-side into a buffer from our own pool (the
            // same attributes the sw path has always displayed); still no sws, no CPU copy.
            guard let raw = f.pointee.data.3 else { return }
            let src = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(raw)).takeUnretainedValue()
            let transferStart = fromGraph ? DispatchTime.now().uptimeNanoseconds : 0
            // A graph frame is handed over only with a reference to it that the stage keeps: FFmpeg's pool
            // reuses the buffer as soon as the last one goes, and `emitFilteredFramesLocked` unrefs `f`
            // right after this returns.
            let srcFormat = CVPixelBufferGetPixelFormatType(src)
            let ownFormat = OutputFormat(tenBit: use10Bit, fullRange: false).pixelFormatType
            let graphHold = handsPoolFramesToStage && fromGraph && srcFormat == ownFormat
                ? HeldFrame(cloning: f) : nil
            let handsOver = Self.handsOverUncopied(
                stageFollows: handsPoolFramesToStage, fromGraph: fromGraph, graphFrameHeld: graphHold != nil,
                format: srcFormat, ownFormat: ownFormat)
            if handsOver {
                if let graphHold {
                    PoolFrameCopier.hold(graphHold, for: src)
                    parkedHold = src
                }
                PoolFrameCopier.mark(src)
                if !loggedPoolHandOver {
                    loggedPoolHandOver = true
                    EngineLog.emit(poolHandOverLog, category: .swPlayback)
                }
            }
            let transferred = handsOver ? src : transferToOwnPool(src)
            if fromGraph { deinterlaceTiming.addTransfer(ms: Self.elapsedMs(since: transferStart)) }
            if let copied = transferred {
                pixelBuffer = copied
            } else {
                // Transfer unavailable: pass the pool buffer through (frozen-plane risk, but
                // better than dropping video entirely).
                if !loggedTransferFailure {
                    loggedTransferFailure = true
                    EngineLog.emit("[SWDecoder] VT pixel transfer failed; passing filter pool buffer through", category: .swPlayback)
                }
                pixelBuffer = src
            }
            attachColorSpace(from: f, to: pixelBuffer)
            attachPixelAspectRatio(from: f, to: pixelBuffer)
        } else {
            let convertStart = fromGraph ? DispatchTime.now().uptimeNanoseconds : 0
            let converted = convertFrameToPixelBuffer(f)
            if fromGraph { deinterlaceTiming.addConvert(ms: Self.elapsedMs(since: convertStart)) }
            guard let converted else { return }
            pixelBuffer = converted
        }
        if let av1DolbyVision {
            AV1DolbyVisionRPUTable.attach(AV1DolbyVisionRPU.attachEnabled ? rpu : nil, to: pixelBuffer, kind: av1DolbyVision)
        }

        reportDecodedFormat(pixelBuffer: pixelBuffer)

        // HDR10+: read dynamic metadata from post-decode AVFrame side data (T.35 SEI bytes).
        // Can't reuse the VT path's packet-side stash; this decoder owns its own packet flow.
        let hdr10PlusData = extractHDR10PlusBytes(from: f)
        if hdr10PlusData != nil, !seenHDR10Plus {
            seenHDR10Plus = true
            onFirstHDR10PlusDetected?()
        }

        if let conversionPipeline {
            // Every frame goes through the pipeline, so a converted one and the next stay in order. `submit`
            // waits here while the pipeline is full, then calls `beginPendingConversion`.
            submitStarted = DispatchTime.now().uptimeNanoseconds
            conversionPipeline.submit(pixelBuffer, pts: cmPTS, hdr10Plus: hdr10PlusData)
            pendingConversion = nil
        } else {
            onFrame?(pixelBuffer, cmPTS, hdr10PlusData)
        }
    }

    /// The pipeline's `begin` for the frame `emitInner` is submitting: on the decode thread, under `lock`,
    /// with a slot free. Encoded here rather than before `submit`, so the converter's buffers it writes
    /// belong to a frame the pipeline already delivered. The frame's picture is held until the GPU read it.
    ///
    /// The pixel buffer is only a picture once something wrote it, so a frame that neither the GPU nor
    /// `sws_scale` converted is dropped, as `convertFrameToPixelBuffer` returning nil drops it. Only a
    /// `.later` step can say so after the GPU work completed, which is why the work is committed here
    /// rather than handed back as `.gpu`.
    private func beginPendingConversion() -> PipelinedFrameStage.Begun {
        guard let pending = pendingConversion else { return .passThrough }
        pendingConversion = nil
        let pixelBuffer = pending.pixelBuffer
        guard let held = HeldFrame(cloning: pending.frame),
              let encoded = pending.converter.encode(pending.frame, into: pixelBuffer) else {
            // Nothing reached the GPU: converted on the CPU here, as a failed `convert` leaves a frame.
            return scaleLocked(pending.frame, into: pixelBuffer, format: pending.format) ? .passThrough : .drop
        }
        // Waiting for the free slot, then encoding: the time the frame held the decoder's thread.
        let heldMs = Double(DispatchTime.now().uptimeNanoseconds - submitStarted) / 1_000_000
        let converter = pending.converter, format = pending.format
        let buffer = UncheckedSendable(pixelBuffer)
        return .later { resume in
            let commandBuffer = encoded.work.commandBuffer
            commandBuffer.addCompletedHandler { _ in
                let converted = converter.finished(encoded, heldMs: heldMs)
                    || converter.convertOnCPU(held.frame, into: buffer.value, format: format)
                withExtendedLifetime(held) {}
                resume(converted ? .ready(buffer.value) : .drop)
            }
            commandBuffer.commit()
        }
    }

    /// #544: `resetFilterGraph: false` keeps the deinterlace graph across the flush. The still
    /// extractor flushes before every run, and rebuilding the graph means a fresh Metal pipeline, a
    /// fresh full-resolution hwframes pool AND an unconditional `[Deinterlace] engaged` line, about
    /// sixteen times a second while a viewer holds the scrub. That line alone overwrites a host's
    /// whole diagnostic ring in half a minute. A still run decodes a full GOP and returns the frame
    /// at its target, so the filter has context from this position by the time that frame is made.
    func flush() {
        flush(resetFilterGraph: true)
    }

    /// AE#1024: `flush()` discards what libavcodec still holds, which at the end of a file is the last
    /// frames of the stream (frame threading plus B-frame reorder). A session paused in the last half
    /// second then never got a picture at all. The empty packet puts the decoder into draining mode,
    /// the receive loop hands those frames over, and the `flush()` the host makes next takes it out of
    /// that mode again.
    func drainForEndOfStream() {
        lock.lock()
        guard let ctx = codecContext else { lock.unlock(); return }
        let ret = avcodec_send_packet(ctx, nil)
        let pipeline = conversionPipeline
        lock.unlock()
        guard ret >= 0 else { return }
        drainDecodedFrames()
        drainDeinterlacerForEndOfStream()
        // The last frames may still be on the GPU: they reach the handler before this returns, so before
        // the host drains the renderer.
        pipeline?.settle()
    }

    /// DEC-203: the deinterlacer still holds the last picture, waiting for a next one that never comes.
    private func drainDeinterlacerForEndOfStream() {
        lock.lock()
        defer { lock.unlock() }
        guard codecContext != nil, deinterlacer.isActive else { return }
        if deinterlacer.sendEndOfStream() >= 0 {
            var out = av_frame_alloc()
            if let out { emitFilteredFramesLocked(out) }
            av_frame_free(&out)
        }
        // An EOF'ed graph takes no more input, whatever the caller's flush asks for.
        deinterlacer.teardown()
        // The last frames had no input frame of their own; a seek follows.
        deinterlaceTiming.noteDiscontinuity()
    }

    func flush(resetFilterGraph: Bool) {
        lock.lock()
        // AE#492: retires every packet a caller had already decided to send. Bumped under the lock,
        // so a feed that has not reached `avcodec_send_packet` yet is refused from here on.
        _feedEpoch &+= 1
        // The frames still on the GPU are retired with them (`conversionPipeline` delivers only the live epoch).
        deliveryLock.lock()
        deliveryEpoch = _feedEpoch
        deliveryLock.unlock()
        // Deinterlacer temporal references are stale across seeks; drop the graph (lazily rebuilt on next interlaced frame).
        if resetFilterGraph { deinterlacer.teardown() }
        deinterlaceTiming.noteDiscontinuity()
        rpuTable.removeAll()
        if let ctx = codecContext { avcodec_flush_buffers(ctx) }
        awaitsFirstKeyframe = true
        let pipeline = conversionPipeline
        lock.unlock()
        // Waits for those frames to complete and be dropped, so none can reach the renderer after the host
        // flushes it next. Outside `lock`: the delivery that ends the wait never takes it.
        pipeline?.settle()
    }

    /// Serialise HDR10+ dynamic metadata from AVFrame side data to T.35 SEI bytes (kCMSampleAttachmentKey_HDR10PlusPerFrameData).
    /// Returns nil when the frame carries no AV_FRAME_DATA_DYNAMIC_HDR_PLUS side data.
    private func extractHDR10PlusBytes(
        from frame: UnsafeMutablePointer<AVFrame>
    ) -> Data? {
        let count = Int(frame.pointee.nb_side_data)
        guard count > 0, let sideData = frame.pointee.side_data else {
            return nil
        }
        for i in 0..<count {
            guard let entry = sideData[i] else { continue }
            guard entry.pointee.type == AV_FRAME_DATA_DYNAMIC_HDR_PLUS else { continue }
            guard let raw = entry.pointee.data, entry.pointee.size > 0 else { continue }
            // Core Media reads the attachment from the T.35 country code on; libavutil's serialiser
            // leaves out the six header bytes, so the payload attached before did not have that shape.
            return raw.withMemoryRebound(to: AVDynamicHDRPlus.self, capacity: 1) {
                HDR10PlusMetadataScan.coreMediaPayload($0)
            }
        }
        return nil
    }

    func close() {
        close(settling: true)
    }

    /// `settling: false` from `deinit`: the last reference can go on the pipeline's delivery queue (a
    /// delivery finishing as the host lets go), and waiting there for the delivery in progress would
    /// only time out. Frames still on the GPU then complete into no handler.
    private func close(settling: Bool) {
        lock.lock()
        // Frames still on the GPU complete into no handler; each holds its picture until then.
        let pipeline = conversionPipeline
        conversionPipeline = nil
        pendingConversion = nil
        deliveryLock.lock()
        deliveryHandler = nil
        deliveryLock.unlock()
        deinterlacer.teardown()
        if codecContext != nil {
            avcodec_free_context(&codecContext)
        }
        codecContext = nil
        if swsContext != nil {
            sws_freeContext(swsContext)
            swsContext = nil
        }
        gpuConverter = nil
        releaseVideoToolbox()
        resetVideoToolboxCounters()
        if hardwareTransferFrame != nil { av_frame_free(&hardwareTransferFrame) }
        pixelBufferPool = nil
        poolWidth = 0
        poolHeight = 0
        loggedOutputFormat = nil
        if let session = transferSession {
            VTPixelTransferSessionInvalidate(session)
            transferSession = nil
        }
        streamHDR10 = .none
        // Nil onFrame inside the lock: emit() reads it under the same lock; unsynchronized write is a data race.
        onFrame = nil
        onCacheTiming = nil
        lock.unlock()
        if settling { pipeline?.settle() }
    }

    deinit {
        close(settling: false)
    }

    // MARK: - Decoder-owned pixel buffer pool

    /// Create (or reuse) the decoder-owned CVPixelBufferPool for the given geometry. These
    /// attributes (IOSurface + Metal compatible, NV12/P010) are the ones the display path has
    /// always accepted; both the sws path and the hw-deinterlace transfer draw from here.
    private func ensurePixelBufferPool(width: Int, height: Int, format: OutputFormat) -> CVPixelBufferPool? {
        if pixelBufferPool == nil || poolWidth != width || poolHeight != height || poolFormat != format {
            pixelBufferPool = nil
            let poolAttrs: NSDictionary = [kCVPixelBufferPoolMinimumBufferCountKey: 6]
            let pbAttrs: NSDictionary = [
                kCVPixelBufferPixelFormatTypeKey: format.pixelFormatType,
                kCVPixelBufferWidthKey: width,
                kCVPixelBufferHeightKey: height,
                kCVPixelBufferMetalCompatibilityKey: true,
                kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
            ]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs, pbAttrs, &pixelBufferPool)
            poolWidth = width
            poolHeight = height
            poolFormat = format
        }
        return pixelBufferPool
    }

    /// GPU-side copy of a hw-deinterlace filter frame into a buffer from our own pool.
    /// Returns nil when the session or pool cannot be created or the transfer fails; the
    /// caller then passes the filter's buffer through as a last resort.
    /// AE#1266: whether a VideoToolbox frame goes to the stage without the copy into our pool. A stage
    /// reads the buffer and writes its own pool, so the copy is only needed for a frame it passes through,
    /// and only a frame already in our format is handed over (the copy also converts range and depth).
    /// A frame from the deinterlace graph only with `graphFrameHeld`: its buffers come from FFmpeg's
    /// hwframes pool, an `AVBufferPool` that hands the same `CVPixelBuffer` to the next field as soon as
    /// the last `AVFrame` reference goes, whatever retains the buffer itself, so without a held reference
    /// the stage would read the next field's pixels. A decoder output wraps the session's own buffer, which
    /// is only reused once nothing retains it.
    static func handsOverUncopied(stageFollows: Bool, fromGraph: Bool, graphFrameHeld: Bool,
                                  format: OSType, ownFormat: OSType) -> Bool {
        stageFollows && (!fromGraph || graphFrameHeld) && format == ownFormat
    }

    private func transferToOwnPool(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        if transferSession == nil {
            var session: VTPixelTransferSession?
            let status = VTPixelTransferSessionCreate(allocator: kCFAllocatorDefault, pixelTransferSessionOut: &session)
            guard status == noErr, let s = session else { return nil }
            transferSession = s
        }
        // The transfer converts range and depth itself, so it asks for the stream's own default.
        guard let session = transferSession,
              let pool = ensurePixelBufferPool(
                  width: CVPixelBufferGetWidth(src),
                  height: CVPixelBufferGetHeight(src),
                  format: OutputFormat(tenBit: use10Bit, fullRange: false)
              ) else { return nil }
        var dst: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &dst) == kCVReturnSuccess,
              let out = dst else { return nil }
        guard VTPixelTransferSessionTransferImage(session, from: src, to: out) == noErr else { return nil }
        return out
    }

    private func reportDecodedFormat(pixelBuffer: CVPixelBuffer) {
        guard let onDecodedFormat, var key = decodedFormatKey else { return }
        key.pixelBufferType = CVPixelBufferGetPixelFormatType(pixelBuffer)
        guard key != reportedFormatKey else { return }
        reportedFormatKey = key
        onDecodedFormat(DecodedVideoFormat(
            frame: VideoStreamFormat(
                pixelFormat: AVPixelFormat(rawValue: key.pixelFormat),
                declaredBitDepth: 0,
                color: key.color,
                codecID: codecContext?.pointee.codec_id ?? AV_CODEC_ID_NONE,
                profile: codecContext?.pointee.profile ?? AV_PROFILE_UNKNOWN),
            pixelBufferFormat: DecodedVideoFormat.fourCC(key.pixelBufferType),
            deinterlace: key.deinterlace))
    }

    // MARK: - AVFrame → CVPixelBuffer (sws_scale)

    private func convertFrameToPixelBuffer(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let width = Int(frame.pointee.width)
        let height = Int(frame.pointee.height)
        guard width > 0, height > 0 else { return nil }

        let srcFmt = AVPixelFormat(rawValue: frame.pointee.format)

        let outputFormat = Self.outputFormat(
            pixelFormat: frame.pointee.format, colorRange: frame.pointee.color_range, streamIs10Bit: use10Bit)
        let dstFmt = outputFormat.swscaleFormat
        if outputFormat != loggedOutputFormat {
            loggedOutputFormat = outputFormat
            EngineLog.emit(
                "[SWDecoder] output \(outputFormat.tenBit ? "10-bit P010" : "8-bit NV12"), "
                + "\(outputFormat.fullRange ? "full" : "video") range "
                + "(frame \(av_get_pix_fmt_name(srcFmt).map { String(cString: $0) } ?? "?"), "
                + "color_range=\(frame.pointee.color_range.rawValue))",
                category: .swPlayback
            )
        }

        var pixelBuffer: CVPixelBuffer?
        guard let pool = ensurePixelBufferPool(width: width, height: height, format: outputFormat) else { return nil }
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
        guard status == kCVReturnSuccess, let pb = pixelBuffer else { return nil }

        attachColorSpace(from: frame, to: pb)
        attachPixelAspectRatio(from: frame, to: pb)

        if let gpuConverter, outputFormat.tenBit, GPUFrameConverter.accepts(frame) {
            if conversionPipeline != nil {
                // Encoded by the pipeline's `begin` once a slot is free (`beginPendingConversion`).
                pendingConversion = PendingConversion(converter: gpuConverter, frame: frame, pixelBuffer: pb, format: dstFmt)
                return pb
            }
            if gpuConverter.convert(frame, into: pb) { return pb }
        }

        return scaleLocked(frame, into: pb, format: dstFmt) ? pb : nil
    }

    /// `frame` into `pb` with the decoder's own `sws_scale` context. Under `lock`, like the context.
    private func scaleLocked(_ frame: UnsafeMutablePointer<AVFrame>, into pb: CVPixelBuffer, format dstFmt: AVPixelFormat) -> Bool {
        let width = Int(frame.pointee.width)
        let height = Int(frame.pointee.height)
        swsContext = sws_getCachedContext(
            swsContext,
            Int32(width), Int32(height), AVPixelFormat(rawValue: frame.pointee.format),
            Int32(width), Int32(height), dstFmt,
            // FFmpeg 8 turned the SWS_* constants into a typed `SwsFlags`
            // enum; the C signature still wants a plain int, so unwrap.
            Int32(SWS_BILINEAR.rawValue), nil, nil, nil
        )
        guard let swsContext else { return false }
        Self.scale(frame, into: pb, with: swsContext)
        return true
    }

    /// One `sws_scale` of `frame` into the two planes of `pb` (NV12 or P010), with a context made for both.
    static func scale(_ frame: UnsafeMutablePointer<AVFrame>, into pb: CVPixelBuffer, with swsContext: UnsafeMutablePointer<SwsContext>) {
        let height = Int(frame.pointee.height)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }

        let yPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!
            .assumingMemoryBound(to: UInt8.self)
        let cbcrPlane = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!
            .assumingMemoryBound(to: UInt8.self)

        var dstData: (UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?,
                      UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?, UnsafeMutablePointer<UInt8>?)
        dstData.0 = yPlane
        dstData.1 = cbcrPlane
        dstData.2 = nil
        dstData.3 = nil

        var dstLinesize: (Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32) = (0, 0, 0, 0, 0, 0, 0, 0)
        dstLinesize.0 = Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 0))
        dstLinesize.1 = Int32(CVPixelBufferGetBytesPerRowOfPlane(pb, 1))

        withUnsafePointer(to: &frame.pointee.data) { srcDataPtr in
            withUnsafePointer(to: &frame.pointee.linesize) { srcLinesizePtr in
                withUnsafeMutablePointer(to: &dstData) { dstPtr in
                    withUnsafeMutablePointer(to: &dstLinesize) { dstLsPtr in
                        let srcSlice = UnsafeRawPointer(srcDataPtr)
                            .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                        let srcLs = UnsafeRawPointer(srcLinesizePtr)
                            .assumingMemoryBound(to: Int32.self)
                        let dstSlice = UnsafeMutableRawPointer(dstPtr)
                            .assumingMemoryBound(to: UnsafeMutablePointer<UInt8>?.self)
                        let dstLs = UnsafeMutableRawPointer(dstLsPtr)
                            .assumingMemoryBound(to: Int32.self)

                        sws_scale(
                            swsContext,
                            srcSlice, srcLs,
                            0, Int32(height),
                            dstSlice, dstLs
                        )
                    }
                }
            }
        }
    }

    // MARK: - Color Space Metadata

    /// Map FFmpeg color metadata to CVPixelBuffer attachments for correct HDR10 rendering (BT.2020 + PQ).
    /// Every field is written, a gap included (AE#654): VideoToolbox never hands the display layer an
    /// untagged buffer, and neither may this decoder.
    ///
    /// An SDR frame also gets the tags' colour space, as VideoToolbox's own frames have it. From the tags
    /// alone macOS draws BT.709 with a darker curve, so a film came out darker here than on the native
    /// route. It replaces whatever the GPU deinterlacer wrote: for BT.470 tags that is a gamma level (2.8
    /// PAL, 2.2 NTSC) and a space made from it, which drew PAL far too dark. The gamma level goes too. The
    /// renderer's cached format description has none when the stream started progressive, so CoreMedia
    /// refused every later frame. HDR and Dolby Vision frames go out as before.
    private func attachColorSpace(from frame: UnsafeMutablePointer<AVFrame>, to pb: CVPixelBuffer) {
        let tags = ColorAttachments.presented(ColorDescription(frame: frame))
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, tags.primaries, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, tags.transfer, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, tags.matrix, .shouldPropagate)
        let isVideoToolbox = frame.pointee.format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue
        if !isDolbyVision, !ColorAttachments.isHDRTransfer(frame.pointee.color_trc), let space = colorSpace(for: tags) {
            CVBufferSetAttachment(pb, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
            CVBufferRemoveAttachment(pb, kCVImageBufferGammaLevelKey)
        } else if !isVideoToolbox {
            // A pool buffer keeps what its last frame left on it. A VideoToolbox frame's is its own.
            CVBufferRemoveAttachment(pb, kCVImageBufferCGColorSpaceKey)
        }
        Self.attachChromaLocation(frame.pointee.chroma_location, to: pb)
        attachHDR10(from: frame, to: pb)
    }

    /// `ColorAttachments.colorSpace(for:)`, kept while the tags stay the same.
    private func colorSpace(for tags: ColorAttachments.Tags) -> CGColorSpace? {
        if let last = lastColorSpace, last.tags == tags { return last.space }
        guard let space = ColorAttachments.colorSpace(for: tags) else { return nil }
        lastColorSpace = (tags, space)
        return space
    }

    /// The stream's 4:2:0 chroma siting, which the upscale and tone-map stages read (`ChromaSiting`). An
    /// unspecified one removes the key, since a pool buffer keeps what its last frame left on it.
    static func attachChromaLocation(_ location: AVChromaLocation, to pb: CVPixelBuffer) {
        CVBufferRemoveAttachment(pb, kCVImageBufferChromaLocationTopFieldKey)
        CVBufferRemoveAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey)
        guard ChromaSiting.isFourTwoZero(pb), let tag = chromaLocationTag(location) else { return }
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, tag, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferChromaLocationBottomFieldKey, tag, .shouldPropagate)
    }

    static func chromaLocationTag(_ location: AVChromaLocation) -> CFString? {
        switch location {
        case AVCHROMA_LOC_LEFT: kCVImageBufferChromaLocation_Left
        case AVCHROMA_LOC_CENTER: kCVImageBufferChromaLocation_Center
        case AVCHROMA_LOC_TOPLEFT: kCVImageBufferChromaLocation_TopLeft
        case AVCHROMA_LOC_TOP: kCVImageBufferChromaLocation_Top
        case AVCHROMA_LOC_BOTTOMLEFT: kCVImageBufferChromaLocation_BottomLeft
        case AVCHROMA_LOC_BOTTOM: kCVImageBufferChromaLocation_Bottom
        default: nil
        }
    }

    /// AE#957: HDR10 static metadata (mastering display, content light level) for a PQ frame: the
    /// latest a decoded frame carried (`streamHDR10`), else the container's. Without it the television
    /// gets HDR10 with no static metadata, as it did from VideoToolbox's frames. Every other frame
    /// has both keys removed, since a pool buffer comes back with what its last use left on it.
    private func attachHDR10(from frame: UnsafeMutablePointer<AVFrame>, to pb: CVPixelBuffer) {
        let values = frame.pointee.color_trc == AVCOL_TRC_SMPTE2084
            ? streamHDR10.filling(from: containerHDR10) : .none
        Self.setHDR10(values, on: pb)
    }

    /// Sets the keys `values` has and removes the others.
    static func setHDR10(_ values: HDR10StaticMetadataSEI.Values, on pb: CVPixelBuffer) {
        if let masteringDisplay = values.masteringDisplay {
            CVBufferSetAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey,
                                  masteringDisplay as CFData, .shouldPropagate)
        } else {
            CVBufferRemoveAttachment(pb, kCVImageBufferMasteringDisplayColorVolumeKey)
        }
        if let contentLightLevel = values.contentLightLevel {
            CVBufferSetAttachment(pb, kCVImageBufferContentLightLevelInfoKey,
                                  contentLightLevel as CFData, .shouldPropagate)
        } else {
            CVBufferRemoveAttachment(pb, kCVImageBufferContentLightLevelInfoKey)
        }
    }

    // MARK: - Pixel Aspect Ratio (anamorphic SD)

    /// The stream's declared SAR. Neither field alone is the whole answer: codecpar carries what the
    /// bitstream said (the mpegts / mpeg-ps parsers fill it), while a container-declared ratio
    /// reaches AVStream alone (Matroska's DisplayWidth quotient, MP4's `pasp`).
    ///
    /// A container that declares a real correction wins, because it is the later authoring layer:
    /// `mkvmerge --aspect-ratio` writes DisplayWidth and leaves the bitstream alone, so the two
    /// disagree by design and the newer one is the intent. This is also what every ffmpeg-based
    /// player resolves to (`av_guess_sample_aspect_ratio` returns the stream ratio wherever it is
    /// set), and what an MP4 `pasp` means to AVFoundation. A SQUARE declaration is not a
    /// correction and therefore not a claim to prefer, on either side: reading `1:1` out of the
    /// bitstream as "declared" is what hid a container-declared ratio entirely.
    ///
    /// Sanity is not judged here; the caller runs both gates against the frame.
    static func declaredStreamSAR(bitstream: AVRational, container: AVRational) -> AVRational {
        if container.num > 0, container.den > 0, container.num != container.den { return container }
        if bitstream.num > 0, bitstream.den > 0 { return bitstream }
        return container
    }

    /// #177 resolution order: frame -> codec context -> stream, first sane wins. The frame usually
    /// carries its own (MPEG-2 seq header from frame 1); the codec context covers codecs that only
    /// populate it there; the container-declared stream SAR is the last resort.
    ///
    /// #290: sanity is judged against the coded dimensions, so a SAR whose numbers are plausible
    /// but whose display aspect is not (a live 1080p channel declaring 3:1) drops through to the
    /// next source, and to square pixels when no source survives. See `PixelAspectPolicy`.
    ///
    /// A square candidate does not end the search either. It corrects nothing, so treating it as an
    /// answer only means the axes behind it are never read: an anamorphic MKV whose H.264 VUI says
    /// square (the shape `mkvmerge --aspect-ratio` leaves behind) was drawn at its coded size while
    /// the ratio sat in the container, one axis further down. nil and 1:1 attach the same nothing.
    static func resolveSAR(
        frame: AVRational, codecCtx: AVRational, stream: AVRational, width: Int32, height: Int32
    ) -> AVRational? {
        for candidate in [frame, codecCtx, stream] {
            if let sane = PixelAspectPolicy.saneSAR(candidate, width: width, height: height),
               sane.num != sane.den {
                return sane
            }
        }
        return nil
    }

    /// #177 per-stream latch: the first sane non-square SAR wins for the rest of the stream, so
    /// per-field oscillation on interlaced content cannot flicker the display geometry. Square or
    /// unknown SAR before any latch attaches nothing (coded dimensions are correct then).
    static func sarForAttachment(
        resolved: AVRational?, latched: AVRational?
    ) -> (attach: AVRational?, latch: AVRational?) {
        if let latched { return (latched, latched) }
        guard let resolved, resolved.num != resolved.den else { return (nil, nil) }
        return (resolved, resolved)
    }

    /// Attach SAR as kCVImageBufferPixelAspectRatioKey for anamorphic content. The renderer keys
    /// its CMVideoFormatDescription cache on this attachment (#177), so it must be stable per stream.
    private func attachPixelAspectRatio(from frame: UnsafeMutablePointer<AVFrame>, to pb: CVPixelBuffer) {
        let ctxSAR = codecContext?.pointee.sample_aspect_ratio ?? AVRational(num: 0, den: 1)
        let width = frame.pointee.width
        let height = frame.pointee.height
        let resolved = Self.resolveSAR(
            frame: frame.pointee.sample_aspect_ratio,
            codecCtx: ctxSAR,
            stream: streamSAR,
            width: width,
            height: height
        )
        if resolved == nil, !loggedSARReject, latchedSAR == nil {
            logRejectedSAR(frame: frame.pointee.sample_aspect_ratio, ctx: ctxSAR, width: width, height: height)
        }
        let (attach, latch) = Self.sarForAttachment(resolved: resolved, latched: latchedSAR)
        latchedSAR = latch
        guard let sar = attach else {
            // Recycled pool buffers can carry a stale attachment from an earlier frame.
            CVBufferRemoveAttachment(pb, kCVImageBufferPixelAspectRatioKey)
            return
        }
        if !loggedSARLatch {
            loggedSARLatch = true
            let frameSAR = frame.pointee.sample_aspect_ratio
            EngineLog.emit(
                "[SWDecoder] SAR latched \(sar.num):\(sar.den) "
                + "(frame=\(frameSAR.num):\(frameSAR.den) ctx=\(ctxSAR.num):\(ctxSAR.den) "
                + "stream=\(streamSAR.num):\(streamSAR.den))",
                category: .swPlayback
            )
        }

        let aspect: NSDictionary = [
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey: Int(sar.num),
            kCVImageBufferPixelAspectRatioVerticalSpacingKey: Int(sar.den),
        ]
        CVBufferSetAttachment(pb, kCVImageBufferPixelAspectRatioKey, aspect, .shouldPropagate)
    }

    /// #290: name the dropped ratio and the aspect it would have produced, once per stream. Only a
    /// SAR that cleared the component gate and failed on the display aspect reaches this; an unset
    /// or square SAR is the ordinary case and stays silent.
    private func logRejectedSAR(frame: AVRational, ctx: AVRational, width: Int32, height: Int32) {
        guard let message = Self.rejectedSARMessage(
            frame: frame, ctx: ctx, stream: streamSAR, width: width, height: height
        ) else { return }
        loggedSARReject = true
        EngineLog.emit(message, category: .swPlayback)
    }

    /// The rejection line, including the three axes the ratio could have arrived on.
    ///
    /// #290 (axes): a rejected SAR never latches, so the latch line that names frame / ctx / stream
    /// cannot fire for it, and this line was the only one a bad ratio produced. That made the axis
    /// unreadable in exactly the case where it is asked for. The axes separate the two hypotheses a
    /// smeared live channel leaves open: on MPEG-TS, where no container ratio exists, `stream=` is
    /// the parser's reading of the SPS VUI at open time and `frame=` is the SPS in force for this
    /// frame, so agreement means the VUI genuinely declares the ratio and disagreement is the
    /// fingerprint of a declaration that changed between the join and the frame.
    ///
    /// Nil unless some axis actually lost on the display aspect: an unset or square SAR everywhere
    /// is the ordinary case and has nothing to report.
    static func rejectedSARMessage(
        frame: AVRational, ctx: AVRational, stream: AVRational, width: Int32, height: Int32
    ) -> String? {
        let candidates = [frame, ctx, stream]
        let rejectedByAspect = { (sar: AVRational) in
            PixelAspectPolicy.saneSAR(sar) != nil
                && PixelAspectPolicy.saneSAR(sar, width: width, height: height) == nil
        }
        guard let rejected = candidates.first(where: rejectedByAspect) else { return nil }
        let aspect = PixelAspectPolicy.displayAspect(sar: rejected, width: width, height: height)
        return "[SWDecoder] SAR \(rejected.num):\(rejected.den) rejected on \(width)x\(height): "
            + String(format: "display aspect %.2f outside %.2f...%.2f",
                     aspect, PixelAspectPolicy.minDisplayAspect, PixelAspectPolicy.maxDisplayAspect)
            + ", using square pixels "
            + "(frame=\(frame.num):\(frame.den) ctx=\(ctx.num):\(ctx.den) "
            + "stream=\(stream.num):\(stream.den))"
    }
}
