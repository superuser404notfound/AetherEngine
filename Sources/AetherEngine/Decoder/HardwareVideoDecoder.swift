import Foundation
import CoreMedia
import CoreVideo
import IOSurface
import VideoToolbox
import AetherLibavformat
import AetherLibavcodec
import AetherLibavutil

/// VTDecompressionSession-backed HEVC / VP9 decoder for the SoftwarePlaybackHost pipeline.
/// Owns the decoded-frame pool, IOSurface lifetime, and session teardown explicitly
/// (AVPlayer's opaque state grows unbounded on long 4K HDR sessions).
/// Same surface as SoftwareVideoDecoder so the host can swap without rewiring the demux loop.
final class HardwareVideoDecoder: VideoDecodingPipeline, @unchecked Sendable {

    // MARK: - Public surface (mirrors SoftwareVideoDecoder)

    /// Guarded by `skipLock` (not `lock`): close() holds `lock` across the VT drain that calls back into onFrame,
    /// so using `lock` here would deadlock. Multi-word closure swap is a data race without the guard.
    var onFrame: DecodedFrameHandler? {
        get { skipLock.lock(); defer { skipLock.unlock() }; return _onFrame }
        set { skipLock.lock(); _onFrame = newValue; skipLock.unlock() }
    }
    private var _onFrame: DecodedFrameHandler?
    /// Fires once (decode thread) on the first packet carrying a valid ST 2094-40 message, as the
    /// libavcodec decoder does; the engine then moves `videoFormat` to `.hdr10Plus`.
    var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
    /// HDR10+ per frame. VideoToolbox outputs in presentation order and the packets arrive in decode
    /// order, so each packet's payload waits here under its presentation time until its frame comes
    /// out, and leaves as that frame's `kCMSampleAttachmentKey_HDR10PlusPerFrameData`. Only a PQ
    /// stream is scanned; HDR10+ describes nothing else. Its own lock: the output callback must not
    /// take `lock` (see `decode`).
    private var scansHDR10Plus = false
    private var hdr10PlusFraming = VideoNALFraming.lengthPrefixed(size: 4)
    private var seenHDR10Plus = false
    private let hdr10PlusLock = NSLock()
    private var hdr10PlusByPTS: [HDR10PlusKey: Data] = [:]
    private struct HDR10PlusKey: Hashable {
        let value: CMTimeValue
        let timescale: CMTimeScale
        init(_ time: CMTime) { value = time.value; timescale = time.timescale }
    }
    /// Far past any reorder depth: entries for frames VideoToolbox never output do not pile up.
    private static let hdr10PlusPendingLimit = 64
    var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
    var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?
    private var streamColor = ColorDescription.unspecified
    private var streamCodecID = AV_CODEC_ID_NONE
    private var streamProfile = AV_PROFILE_UNKNOWN
    private var reportedPixelBufferType: OSType = 0

    /// AV1 Dolby Vision Profile 10.1 (`decodesAV1DolbyVision`): every frame gets the RPU of its temporal
    /// unit attached (`AV1DolbyVisionRPU`), passed from `decode` to the output callback by presentation
    /// time rather than as the frame refcon, so a frame VideoToolbox drops costs a missing attachment,
    /// never an over-release.
    private var attachesAV1DolbyVisionRPU = false
    private let rpuFrameCopier = FrameCopier()
    private let rpuTable = AV1DolbyVisionRPUTable(logPrefix: "[HardwareVideoDecoder]")

    /// Whether this decoder may open AV1: the device decodes it in hardware (Apple silicon from M3 and
    /// A17 Pro on) and the platform is not holding it back (tvOS, AE#1144).
    static var canDecodeAV1InHardware: Bool { VTCapabilityProbe.av1HardwareUsable }

    /// AV1 Dolby Vision Profile 10.1 on hardware that decodes AV1: the one AV1 stream this decoder
    /// opens, since Dolby Vision display management needs its RPU on the decoded frame, which only a
    /// host that decodes the frame itself can put there. Elsewhere, and with
    /// `AetherEngine.decodesAV1DolbyVisionInSoftware`, `SoftwareVideoDecoder` attaches it.
    static func decodesAV1DolbyVision(stream: UnsafeMutablePointer<AVStream>) -> Bool {
        canDecodeAV1InHardware && !AV1DolbyVisionRPU.softwareDecodeForced
            && AV1DolbyVisionRPU.carriesProfile10_1(stream: stream)
    }

    /// Skip pre-seek RASL frames to avoid the "fast forward" effect; decoded for reference but not delivered.
    /// Guarded by `skipLock` not `lock`: close() holds `lock` across VTDecompressionSessionWaitForAsynchronousFrames,
    /// which waits for the very callback that would need it (deadlock). CMTime is multi-word: old unsynchronized access was torn-read + ARC race.
    var skipUntilPTS: CMTime? {
        get { skipLock.lock(); defer { skipLock.unlock() }; return _skipUntilPTS }
        set { skipLock.lock(); _skipUntilPTS = newValue; skipLock.unlock() }
    }
    private var _skipUntilPTS: CMTime?
    private let skipLock = NSLock()

    var framesDecoded: UInt64 {
        skipLock.lock(); defer { skipLock.unlock() }; return _framesDecoded
    }
    private var _framesDecoded: UInt64 = 0  // guarded by skipLock

    /// Clear the skip threshold only if it is still the one we acted on.
    private func clearSkip(ifStillAt threshold: CMTime) {
        skipLock.lock()
        if let current = _skipUntilPTS, CMTimeCompare(current, threshold) == 0 {
            _skipUntilPTS = nil
        }
        skipLock.unlock()
    }

    // MARK: - Internals

    private var session: VTDecompressionSession?
    private var formatDescription: CMVideoFormatDescription?
    private var timeBase: AVRational = AVRational(num: 1, den: 90000)
    private var width: Int32 = 0
    private var height: Int32 = 0
    private var codecName = "HEVC"
    /// What `open()` built its format description from, so a VP9 key frame at a new size can get one.
    private var formatCodecType = kCMVideoCodecType_HEVC
    private var formatExtensions: NSDictionary?
    /// Format description extensions without `SampleDescriptionExtensionAtoms`, so an Annex-B H.264
    /// mid-stream SPS/PPS rebuild keeps colorimetry and pixel aspect ratio intact.
    private var baseFormatExtensions: NSDictionary?
    /// True when incoming H.264 packets use Annex-B start codes (MPEG-TS) and must be converted
    /// to 4-byte length-prefixed AVCC before submitting to VideoToolbox.
    private var convertsAnnexBToAVCC = false
    /// True when incoming H.264 packets are already AVCC length-prefixed (e.g. MP4/MKV) so
    /// inline parameter set updates can rebuild the VT session on mid-stream configuration changes.
    private var scansH264AVCCParameterSets = false
    private var avccNALLengthSize = 4
    private var awaitingInitialH264ParameterSets = false
    private var activeH264SPS: [Data] = []
    private var activeH264PPS: [Data] = []

    /// Color metadata from codecpar, re-applied to every CVPixelBuffer.
    /// VTDecompressionSession should propagate these from SPS+hvcC but has been observed not to;
    /// without them an HDR buffer renders as desaturated SDR on AVSampleBufferDisplayLayer.
    private let outputMetadataNormalizer = VideoToolboxOutputMetadataNormalizer()
    private var colorPrimaries: CFString?
    private var colorTransfer: CFString?
    private var colorMatrix: CFString?

    /// #354: the stream's pixel aspect ratio, re-applied to every CVPixelBuffer for the same reason
    /// the colorimetry is: nothing else puts it there. The renderer builds its format description
    /// from the delivered buffer, so a ratio that is not an attachment on that buffer never reaches
    /// the layer, and anamorphic content is displayed at its coded dimensions. nil for square pixels
    /// and for a ratio the policy rejects, which is the case where coded dimensions ARE correct.
    ///
    /// Resolved once at `open()`, not per frame: VT delivers pixel buffers rather than `AVFrame`s, so
    /// the per-frame source `SoftwareVideoDecoder` prefers does not exist here. That also makes the
    /// #177 latch unnecessary, since one resolution cannot oscillate.
    private var pixelAspectRatio: AVRational?

    /// AE#957: the stream's HDR10 static metadata, re-applied to every PQ frame because VideoToolbox
    /// attaches none (`HDR10StaticMetadataSEI`). Found at `open()` from the container, the `hvcC` or the
    /// `av1C`, or in the first key frames, so `decode` writes it and the output callback reads it:
    /// its own lock, since the output callback must not take `lock`.
    private let staticHDR10Lock = NSLock()
    private var staticHDR10 = HDR10StaticMetadataSEI.Values.none
    /// Key frames the in-band scan still reads; 0 once the values are complete or it gave up.
    private var staticHDR10KeyFramesLeft = 0
    /// The HDR10 values the current format description carries. Guarded by `lock`, like the description.
    private var describedHDR10 = HDR10StaticMetadataSEI.Values.none

    /// Protects `session` across the demux thread (decode), main thread (close/flush), and VT callback (delivery).
    private let lock = NSLock()

    /// When true, wrap the packet's AVBuffer with a CMBlockBuffer that holds
    /// an `av_buffer_ref` and unrefs it on disposal (dolby-vision-fel.md §5.4).
    var useCustomBlockSource: Bool = false

    /// Set by `DualLayerVideoDecoder` for its base-layer decoder. The composer is designed to write the
    /// composed pixels into that decoded buffer, and the composed output measured bit-identical with and
    /// without the normalizer's owned copy, so the copy (a second 4K pool, about 315 MB of IOSurface in
    /// the app) only costs memory. Frames that go out as the base layer (bypass, refused compose) gain
    /// the same colour and aspect attachments on every frame. Every other path keeps the copy unless
    /// VideoToolbox grants `imageBufferModifiable`.
    var allowsInPlaceOutputMetadata: Bool = false

    func outputIsModifiable(_ infoFlags: VTDecodeInfoFlags) -> Bool {
        allowsInPlaceOutputMetadata || infoFlags.contains(.imageBufferModifiable)
    }

    #if DEBUG
    /// Called after a packet has been handed to VideoToolbox (whatever the status it returned), and
    /// not for one the epoch gate or a missing session refused.
    var onSubmittedToVideoToolboxForTesting: (() -> Void)?
    var onBlockBufferAllocatedForTesting: ((CMBlockBuffer) -> Void)?
    #endif

    /// AE#492: the epoch a fed packet must carry. Guarded by `epochLock`, a leaf lock held only for a
    /// read or a write of this integer (nothing is taken, awaited or called while it is held), so
    /// `DualLayerVideoDecoder` can move this decoder's epoch from inside its own critical section
    /// without nesting into `lock`, which `decode` may hold across a blocking VideoToolbox call whose
    /// output callbacks need the owner's lock. `decode` and `flush()` still read and bump it while
    /// holding `lock`, so a flush and a feed cannot interleave; `adoptFeedEpoch` alone moves it
    /// without `lock`, and only ever to the owner's current epoch.
    private var _feedEpoch: UInt64 = 0
    private let epochLock = NSLock()
    private var currentEpoch: UInt64 {
        epochLock.lock(); defer { epochLock.unlock() }; return _feedEpoch
    }
    var feedEpoch: UInt64 { currentEpoch }

    /// Moves this decoder onto the feed epoch its owner is already in. `DualLayerVideoDecoder` calls it
    /// (a) when it opens the enhancement decoder lazily, after a `flush()` may have moved its own
    /// epoch, and (b) from inside its `flush()` critical section, so that a post-seek packet fed with
    /// the new epoch while the owner is still draining this decoder is accepted, instead of being
    /// dropped as stale by a decoder that has not yet been flushed. Takes only `epochLock`.
    func adoptFeedEpoch(_ epoch: UInt64) {
        epochLock.lock(); _feedEpoch = epoch; epochLock.unlock()
    }

    /// AE#739: the system invalidates the session behind our back (iOS screen lock, media services
    /// reset), after which every `VTDecompressionSessionDecodeFrame` returns `kVTInvalidSessionErr`.
    /// Fired once per lost session, on the decode thread. The owner decides when to `rebuildSession()`,
    /// because only it knows whether the app is in the foreground and where the playhead is.
    var onSessionLost: (@Sendable () -> Void)? {
        get { skipLock.lock(); defer { skipLock.unlock() }; return _onSessionLost }
        set { skipLock.lock(); _onSessionLost = newValue; skipLock.unlock() }
    }
    private var _onSessionLost: (@Sendable () -> Void)?

    /// A keyframe reached `decode` while the session is lost, so the owner can retry a rebuild that was
    /// refused. That keyframe itself is dropped, not decoded: VOD recovers by seeking back, and live
    /// with no rewind ring waits one GOP for the next keyframe. Fired on the feed thread, once per
    /// such keyframe; the owner decides whether a retry is due.
    var onKeyframeWhileLost: (@Sendable () -> Void)? {
        get { skipLock.lock(); defer { skipLock.unlock() }; return _onKeyframeWhileLost }
        set { skipLock.lock(); _onKeyframeWhileLost = newValue; skipLock.unlock() }
    }
    private var _onKeyframeWhileLost: (@Sendable () -> Void)?

    /// True from the moment the system invalidates the session (or a rebuild is refused) until a
    /// rebuild succeeds.
    var isSessionLost: Bool { lock.lock(); defer { lock.unlock() }; return sessionLost }

    /// AE#739, all guarded by `lock`. `sessionLost` drops every packet instead of feeding a dead
    /// session; `awaitingKeyframe` drops packets after a rebuild until one the new session can start
    /// from.
    private var sessionLost = false
    /// DEC-204, guarded by `skipLock` (the output callback must not take `lock`). Failures the output
    /// callback reported for the current session, and which session that is, so a verdict reached late
    /// on another queue cannot condemn the session that replaced it.
    private var callbackFailures = 0
    private var callbackFailureSession: UInt64 = 0
    var callbackFailureCount: Int { skipLock.lock(); defer { skipLock.unlock() }; return callbackFailures }
    private var awaitingKeyframe = false
    private var droppedAwaitingKeyframe = 0
    private var decoderSpecification: NSDictionary?
    /// Guarded by `lock`. False for a session opened from parameter sets, which `makeSession` and a
    /// rebuild then create without `PropagatePerFrameHDRDisplayMetadata`.
    private var propagatesHDRDisplayMetadata = true
    private var pixelBufferAttributes: NSDictionary?

    /// Heap-allocated box carrying a weak self reference for the C decompression callback's refCon.
    /// Separate object so we can pass UnsafeMutablePointer<RefConBox> to VT without unsafe bit-casts.
    /// `fileprivate` so the file-level C callback can access the type.
    private var refConBox: Unmanaged<RefConBox>?

    fileprivate final class RefConBox {
        weak var decoder: HardwareVideoDecoder?
        init(_ decoder: HardwareVideoDecoder) { self.decoder = decoder }
    }

    /// Keeps `packet.buf` alive for the lifetime of a CMBlockBuffer that wraps
    /// the packet's data without copying it (dolby-vision-fel.md §5.4).
    final class CustomBlockSource {
        var avBuf: UnsafeMutablePointer<AVBufferRef>?
        let dataPtr: UnsafeMutableRawPointer
        /// Set by the block source's `FreeBlock`, which releases the retain the refCon carries. CoreMedia
        /// may call it from inside a failed `CMBlockBufferCreateWithMemoryBlock` (after `AllocateBlock`),
        /// and `makeBlockBuffer` must then not release that retain a second time.
        var freeBlockRan = false

        /// `data` is the packet's own payload pointer. It is not always `buf->data`: the Matroska
        /// demuxer hands out packets whose `data` sits inside a larger buffer (observed at +4 on P7
        /// MKV remuxes), so block memory taken from `buf->data` starts early and VideoToolbox sees
        /// a corrupt sample (-12909). Defaults to `buf->data` for callers that own the whole buffer.
        init?(buf: UnsafeMutablePointer<AVBufferRef>, data: UnsafeMutablePointer<UInt8>? = nil) {
            guard let data = data ?? buf.pointee.data, let ref = av_buffer_ref(buf) else { return nil }
            self.avBuf = ref
            self.dataPtr = UnsafeMutableRawPointer(data)
        }

        func releaseBuffer() {
            if avBuf != nil {
                av_buffer_unref(&avBuf)
            }
        }

        deinit {
            releaseBuffer()
        }
    }

    /// Wraps a packet's payload in a CMBlockBuffer without copying it. The block buffer owns
    /// `blockSource` (and with it the `av_buffer_ref` of `packet.buf`) until CoreMedia frees the
    /// block; if the buffer cannot be created the reference is released here, so the caller has
    /// nothing to clean up. `dataLength` is the size of the payload when it differs from the block
    /// (only a test needs that, to make the creation fail).
    static func makeBlockBuffer(wrapping blockSource: CustomBlockSource, size: Int, dataLength: Int? = nil) -> (buffer: CMBlockBuffer?, status: OSStatus) {
        var source = CMBlockBufferCustomBlockSource(
            version: kCMBlockBufferCustomBlockSourceVersion,
            AllocateBlock: { refCon, _ in
                guard let refCon else { return nil }
                let holder = Unmanaged<CustomBlockSource>.fromOpaque(refCon).takeUnretainedValue()
                return holder.dataPtr
            },
            FreeBlock: { refCon, _memoryBlock, _size in
                guard let refCon else { return }
                let holder = Unmanaged<CustomBlockSource>.fromOpaque(refCon).takeRetainedValue()
                holder.freeBlockRan = true
                holder.releaseBuffer()
            },
            refCon: Unmanaged.passRetained(blockSource).toOpaque()
        )
        var blockBuffer: CMBlockBuffer?
        let status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: size,
            blockAllocator: kCFAllocatorNull,
            customBlockSource: &source,
            offsetToData: 0,
            dataLength: dataLength ?? size,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        // `blockSource` is still held by this frame, so reading the flag is safe even after FreeBlock
        // dropped the refCon's retain. On a failure CoreMedia calls FreeBlock synchronously or not at
        // all; release here only in the second case.
        if status != kCMBlockBufferNoErr, !blockSource.freeBlockRan, let refCon = source.refCon {
            Unmanaged<CustomBlockSource>.fromOpaque(refCon).takeRetainedValue().releaseBuffer()
        }
        return (blockBuffer, status)
    }

    // MARK: - Lifecycle

    func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {
        self.onFrame = onFrame

        guard let codecpar = stream.pointee.codecpar else {
            throw VideoDecoderError.noCodecParameters
        }

        timeBase = stream.pointee.time_base
        width = codecpar.pointee.width
        height = codecpar.pointee.height

        // #354: both declared sources, because only one of them is the container's. The bitstream
        // ratio reaches codecpar, while a container-declared one reaches AVStream alone (Matroska's
        // DisplayWidth quotient, MP4's `pasp`), which is where every DVD remuxed to MKV carries it.
        pixelAspectRatio = Self.resolvePixelAspectRatio(
            bitstream: codecpar.pointee.sample_aspect_ratio,
            container: stream.pointee.sample_aspect_ratio,
            width: width,
            height: height
        )
        if let sar = pixelAspectRatio {
            EngineLog.emit(
                "[HWDecoder] SAR \(sar.num):\(sar.den) on \(width)x\(height) "
                + "(bitstream=\(codecpar.pointee.sample_aspect_ratio.num):"
                + "\(codecpar.pointee.sample_aspect_ratio.den) "
                + "container=\(stream.pointee.sample_aspect_ratio.num):"
                + "\(stream.pointee.sample_aspect_ratio.den))",
                category: .swPlayback
            )
        }

        if codecpar.pointee.codec_id == AV_CODEC_ID_AV1, !Self.canDecodeAV1InHardware {
            throw VideoDecoderError.unsupportedCodec(id: codecpar.pointee.codec_id.rawValue)
        }
        let configuration = try VideoToolboxVideoFormat.make(stream: stream)
        codecName = configuration.codecName
        formatCodecType = configuration.codecType
        resolveStaticHDR10(codecpar: codecpar)
        describedHDR10 = currentStaticHDR10()
        let extensions = Self.extensions(configuration.extensions, carrying: describedHDR10)
        formatExtensions = extensions
        convertsAnnexBToAVCC = configuration.isAnnexB
        scansH264AVCCParameterSets = !configuration.isAnnexB && codecpar.pointee.codec_id == AV_CODEC_ID_H264
        avccNALLengthSize = configuration.avccNALLengthSize
        activeH264SPS = configuration.h264SPS
        activeH264PPS = configuration.h264PPS
        awaitingInitialH264ParameterSets = !configuration.hasFormatRecord
        if codecpar.pointee.codec_id == AV_CODEC_ID_H264 {
            let stripped = NSMutableDictionary(dictionary: extensions ?? [:])
            stripped.removeObject(forKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms)
            baseFormatExtensions = stripped
        } else {
            baseFormatExtensions = nil
        }
        if codecpar.pointee.codec_id == AV_CODEC_ID_H264 {
            guard VTIsHardwareDecodeSupported(kCMVideoCodecType_H264) else {
                throw VideoDecoderError.hardwareDecoderUnavailable(codec: "H264")
            }
        }
        if codecpar.pointee.codec_id == AV_CODEC_ID_VP9 {
            // Swift 6.2.3 is a proxy for the mobile declaration in stock Xcode 26.2 SDKs.
            // Custom compiler/SDK pairings are not covered; capability queries stay outside.
            #if os(macOS) || compiler(>=6.2.3)
            if #available(macOS 11.0, iOS 26.2, tvOS 26.2, visionOS 26.2, *) {
                VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9)
            }
            #endif
            guard VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9) else {
                throw VideoDecoderError.hardwareDecoderUnavailable(codec: "VP9")
            }
        }

        // 1. The codec's configuration record (avcC, hvcC, av1C, or a vpcC synthesized for WebM VP9) via
        //    kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms; see VideoToolboxVideoFormat.
        var initialFormatDesc: CMVideoFormatDescription?
        if configuration.hasFormatRecord {
            var fd: CMVideoFormatDescription?
            let fdStatus = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: configuration.codecType,
                width: width,
                height: height,
                extensions: extensions,
                formatDescriptionOut: &fd
            )
            guard fdStatus == noErr, let formatDesc = fd else {
                throw VideoDecoderError.formatDescriptionFailed(status: fdStatus)
            }
            initialFormatDesc = formatDesc
            formatDescription = formatDesc
        } else {
            formatDescription = nil
        }

        // 2. Require hardware so VT fails outright rather than silently falling back to SW
        //    (which would show only as pathological CPU + frame drops at 4K).
        let decoderSpec: NSDictionary = [
            kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
        ]

        // 3. Pixel buffer attributes: 10-bit biplanar for HDR, 8-bit for SDR; IOSurface-backed for Metal rendering.
        let use10Bit = configuration.bitDepth > 8

        streamColor = ColorDescription(codecpar: codecpar)
        streamCodecID = codecpar.pointee.codec_id
        streamProfile = codecpar.pointee.profile
        scansHDR10Plus = codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084
        hdr10PlusFraming = .lengthPrefixed(size: NALUnitChain.lengthPrefixSize(
            codecID: streamCodecID, extradata: codecpar.pointee.extradata,
            extradataSize: Int(codecpar.pointee.extradata_size)) ?? 4)
        self.colorPrimaries = ColorAttachments.primaries(codecpar.pointee.color_primaries)
        self.colorTransfer = ColorAttachments.transfer(codecpar.pointee.color_trc)
        self.colorMatrix = ColorAttachments.matrix(codecpar.pointee.color_space)
        let pixelFormat: OSType = use10Bit
            ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let pixelBufferAttrs: NSDictionary = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        decoderSpecification = decoderSpec
        pixelBufferAttributes = pixelBufferAttrs

        // 4. Output callback: C function dispatches into handleDecodedFrame via refCon.
        let box = RefConBox(self)
        let unmanaged = Unmanaged.passRetained(box)
        refConBox = unmanaged

        if let formatDesc = initialFormatDesc {
            let created = makeSession(formatDescription: formatDesc, refCon: unmanaged)
            guard let createdSession = created.session else {
                unmanaged.release()
                refConBox = nil
                throw VideoDecoderError.sessionCreationFailed(status: created.status)
            }
            session = createdSession
            beginSessionLocked()
        } else {
            session = nil
        }

        attachesAV1DolbyVisionRPU = Self.decodesAV1DolbyVision(stream: stream)
        EngineLog.emit(
            "[HardwareVideoDecoder] opened \(codecName) \(width)x\(height) "
            + (convertsAnnexBToAVCC ? "(Annex-B->AVCC\(awaitingInitialH264ParameterSets ? ", awaiting SPS/PPS" : "")) " : "")
            + (attachesAV1DolbyVisionRPU ? "Dolby Vision 10.1 (RPU attached per frame) " : "")
            + "\(use10Bit ? "10-bit" : "8-bit") "
            + "transfer=\(codecpar.pointee.color_trc.rawValue)",
            category: .swPlayback
        )
    }

    /// The one place a session is created, so `open()` and `rebuildSession()` cannot drift apart.
    private func makeSession(
        formatDescription: CMVideoFormatDescription, refCon: Unmanaged<RefConBox>
    ) -> (session: VTDecompressionSession?, status: OSStatus) {
        var callback = VTDecompressionOutputCallbackRecord(
            decompressionOutputCallback: hwDecoderOutputCallback,
            decompressionOutputRefCon: refCon.toOpaque()
        )
        var sessionOut: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpecification,
            imageBufferAttributes: pixelBufferAttributes,
            outputCallback: &callback,
            decompressionSessionOut: &sessionOut
        )
        guard status == noErr, let created = sessionOut else { return (nil, status) }
        // Pass through per-frame HDR metadata for correct tone mapping; unknown-key set returns -12911 on older OSes (swallowed).
        // Not on a session opened from parameter sets: see `open(parameterSets:timeBase:onFrame:)`.
        if propagatesHDRDisplayMetadata {
            VTSessionSetProperty(
                created,
                key: kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,
                value: kCFBooleanTrue
            )
        }
        return (created, noErr)
    }

    /// AE#739: replace the session with a fresh one built from the same format description and
    /// attributes, keeping the refCon box so every callback and setting carries over. Bumps the feed
    /// epoch and drops packets until the next keyframe, which is the first one a new session can
    /// decode. Returns false when VT refuses (the app is still in the background, typically); the
    /// decoder then stays lost and drops every packet until a later call succeeds.
    @discardableResult
    func rebuildSession() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let formatDescription, let refConBox else { return false }
        if let old = session {
            VTDecompressionSessionInvalidate(old)
            session = nil
        }
        epochLock.lock(); _feedEpoch &+= 1; epochLock.unlock()
        let created = makeSession(formatDescription: formatDescription, refCon: refConBox)
        guard let fresh = created.session else {
            sessionLost = true
            EngineLog.emit(
                "[HardwareVideoDecoder] AE#739 session rebuild refused (status \(created.status))",
                category: .swPlayback
            )
            return false
        }
        session = fresh
        beginSessionLocked()
        sessionLost = false
        awaitingKeyframe = true
        droppedAwaitingKeyframe = 0
        EngineLog.emit("[HardwareVideoDecoder] AE#739 session rebuilt", category: .swPlayback)
        return true
    }

    /// Per-session state that must not outlive its session. Called, under `lock`, wherever `session` is
    /// replaced (rebuild, VP9 resize, HDR10 re-description), so a counter added here lands everywhere.
    private func beginSessionLocked() {
        skipLock.lock()
        callbackFailureSession &+= 1
        callbackFailures = 0
        skipLock.unlock()
    }

    /// DEC-R201: the format-description-and-session swap `adoptVP9FrameSize` and `describeStaticHDR10`
    /// both do. The old session delivers what it still holds before it is invalidated, and a refusal at
    /// either step leaves it in place. The caller holds `lock`, checked the epoch and loss state, and
    /// logs through the two closures. Returns false when nothing was replaced.
    private func replaceSessionLocked(
        old: VTDecompressionSession, refCon: Unmanaged<RefConBox>,
        width newWidth: Int32, height newHeight: Int32, extensions: NSDictionary?,
        descriptionFailed: (OSStatus) -> Void, sessionRefused: (OSStatus) -> Void
    ) -> Bool {
        var fd: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: formatCodecType,
            width: newWidth,
            height: newHeight,
            extensions: extensions,
            formatDescriptionOut: &fd
        )
        guard fdStatus == noErr, let formatDesc = fd else {
            descriptionFailed(fdStatus)
            return false
        }
        VTDecompressionSessionWaitForAsynchronousFrames(old)
        let created = makeSession(formatDescription: formatDesc, refCon: refCon)
        guard let fresh = created.session else {
            sessionRefused(created.status)
            return false
        }
        VTDecompressionSessionInvalidate(old)
        session = fresh
        formatDescription = formatDesc
        width = newWidth
        height = newHeight
        formatExtensions = extensions
        beginSessionLocked()
        return true
    }

    /// VP9 may change its coded size at any key frame, and a session built for the old size answers
    /// every frame after it with kVTVideoDecoderBadDataErr, which libavcodec never did. So the key frame
    /// gets a format description and session of its own size, after the old session has delivered
    /// what it still holds. Not an epoch change: the packets that follow belong to the same feed.
    private func adoptVP9FrameSize(_ size: (width: Int32, height: Int32), epoch: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        // A parked keyframe can outlive the seek that retired its feed. Refuse it before even
        // replacing the session: rejecting its eventual decode cannot restore the references lost
        // by that replacement. The same lock orders this check and replacement against flush().
        if let epoch, epoch != currentEpoch { return }
        guard size.width != width || size.height != height,
              let old = session, !sessionLost, let refConBox else { return }
        let oldWidth = width, oldHeight = height
        let replaced = replaceSessionLocked(
            old: old, refCon: refConBox, width: size.width, height: size.height, extensions: formatExtensions,
            descriptionFailed: { status in
                EngineLog.emit("[HardwareVideoDecoder] VP9 resize to \(size.width)x\(size.height): "
                               + "format description failed (\(status))", category: .swPlayback)
            },
            sessionRefused: { status in
                EngineLog.emit("[HardwareVideoDecoder] VP9 resize to \(size.width)x\(size.height): "
                               + "session refused (\(status)), keeping \(oldWidth)x\(oldHeight)",
                               category: .swPlayback)
            })
        if replaced {
            EngineLog.emit("[HardwareVideoDecoder] VP9 key frame resizes \(oldWidth)x\(oldHeight) -> "
                           + "\(size.width)x\(size.height), session rebuilt", category: .swPlayback)
        }
    }

    /// Installs initial or updated in-band H.264 SPS/PPS parameter sets (Annex-B MPEG-TS join or
    /// mid-stream ad-splice / resolution switch in Annex-B or AVCC streams).
    private func adoptH264ParameterSets(
        sps: [Data],
        pps: [Data],
        nalLengthSize: Int = 4,
        epoch: UInt64?
    ) {
        lock.lock()
        defer { lock.unlock() }
        if let epoch, epoch != currentEpoch { return }
        guard !sessionLost, let refConBox else { return }
        let resolvedSPS = sps.isEmpty ? activeH264SPS : sps
        let resolvedPPS = pps.isEmpty ? activeH264PPS : pps
        guard !resolvedSPS.isEmpty, !resolvedPPS.isEmpty else { return }
        guard awaitingInitialH264ParameterSets || resolvedSPS != activeH264SPS || resolvedPPS != activeH264PPS else {
            return
        }
        guard let avcc = VideoToolboxVideoFormat.buildAVCCRecord(
            sps: resolvedSPS, pps: resolvedPPS, nalLengthSize: nalLengthSize) else { return }

        // Parse exact coded dimensions from the new SPS via CoreMedia so resolution switches
        // (e.g. 720p -> 1080p IPTV ad splice) update the format description cleanly.
        var newWidth = width
        var newHeight = height
        if let firstSPS = resolvedSPS.first, let firstPPS = resolvedPPS.first {
            firstSPS.withUnsafeBytes { spsRaw in
                firstPPS.withUnsafeBytes { ppsRaw in
                    guard let spsPtr = spsRaw.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsRaw.bindMemory(to: UInt8.self).baseAddress else { return }
                    let ptrs: [UnsafePointer<UInt8>] = [spsPtr, ppsPtr]
                    let sizes: [Int] = [firstSPS.count, firstPPS.count]
                    var parsedFD: CMVideoFormatDescription?
                    if CMVideoFormatDescriptionCreateFromH264ParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 2,
                        parameterSetPointers: ptrs,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: Int32(nalLengthSize),
                        formatDescriptionOut: &parsedFD
                    ) == noErr, let parsedFD {
                        let dims = CMVideoFormatDescriptionGetDimensions(parsedFD)
                        if dims.width > 0, dims.height > 0 {
                            newWidth = dims.width
                            newHeight = dims.height
                        }
                    }
                }
            }
        }

        let merged = NSMutableDictionary(dictionary: baseFormatExtensions ?? [:])
        merged[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = ["avcC": avcc] as NSDictionary

        if let old = session {
            let oldWidth = width, oldHeight = height
            let replaced = replaceSessionLocked(
                old: old, refCon: refConBox, width: newWidth, height: newHeight, extensions: merged,
                descriptionFailed: { status in
                    EngineLog.emit("[HardwareVideoDecoder] H.264 SPS/PPS update: format description failed (\(status))",
                                   category: .swPlayback)
                },
                sessionRefused: { status in
                    EngineLog.emit("[HardwareVideoDecoder] H.264 SPS/PPS update: session refused (\(status)), keeping \(oldWidth)x\(oldHeight)",
                                   category: .swPlayback)
                })
            if replaced {
                activeH264SPS = resolvedSPS
                activeH264PPS = resolvedPPS
                awaitingInitialH264ParameterSets = false
                EngineLog.emit("[HardwareVideoDecoder] H.264 SPS/PPS changed (\(oldWidth)x\(oldHeight) -> \(newWidth)x\(newHeight)), session rebuilt",
                               category: .swPlayback)
            }
        } else {
            var fd: CMVideoFormatDescription?
            let fdStatus = CMVideoFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                codecType: formatCodecType,
                width: newWidth,
                height: newHeight,
                extensions: merged,
                formatDescriptionOut: &fd
            )
            guard fdStatus == noErr, let formatDesc = fd else { return }
            let created = makeSession(formatDescription: formatDesc, refCon: refConBox)
            guard let fresh = created.session else { return }
            session = fresh
            formatDescription = formatDesc
            width = newWidth
            height = newHeight
            formatExtensions = merged
            activeH264SPS = resolvedSPS
            activeH264PPS = resolvedPPS
            awaitingInitialH264ParameterSets = false
            beginSessionLocked()
            EngineLog.emit("[HardwareVideoDecoder] H.264 initialized from in-band SPS/PPS \(newWidth)x\(newHeight)",
                           category: .swPlayback)
        }
    }

    #if DEBUG
    /// A decoder with no VideoToolbox session counts as having one for the callback-failure verdict.
    var pretendsToHaveSessionForTesting = false
    /// Current session id, for a test that replays a failure against a stale one.
    var callbackFailureSessionForTesting: UInt64 { skipLock.lock(); defer { skipLock.unlock() }; return callbackFailureSession }
    /// Marks the session lost without touching VideoToolbox, so a test can feed keyframes to a decoder that
    /// has no session and see them reported.
    func markSessionLostForTesting() {
        lock.lock(); sessionLost = true; lock.unlock()
    }

    /// Invalidate the live session without forgetting it, which is what the system does on an iOS
    /// screen lock: the next decode returns `kVTInvalidSessionErr`. For the aetherctl harness.
    func invalidateSessionForTesting() {
        lock.lock()
        if let session { VTDecompressionSessionInvalidate(session) }
        lock.unlock()
    }
    #endif

    /// Opens a decoder session from raw HEVC parameter sets (VPS, SPS, PPS), used for the Enhancement Layer (EL)
    /// in Dolby Vision Profile 7 dual-layer decoding.
    func open(
        parameterSets: [[UInt8]],
        timeBase: AVRational,
        onFrame: @escaping DecodedFrameHandler
    ) throws {
        self.onFrame = onFrame
        self.timeBase = timeBase
        // No stream here to read HDR10 static metadata from: nothing is added, and nothing from an
        // earlier `open(stream:)` of this instance carries over.
        setStaticHDR10(.none, keyFramesToScan: 0)

        guard parameterSets.count >= 3 else {
            throw VideoDecoderError.noExtradata
        }

        var ptrs: [UnsafePointer<UInt8>] = []
        var sizes: [Int] = []
        var allocations: [UnsafeMutablePointer<UInt8>] = []
        defer {
            for a in allocations { a.deallocate() }
        }
        for ps in parameterSets {
            let p = UnsafeMutablePointer<UInt8>.allocate(capacity: ps.count)
            ps.withUnsafeBufferPointer { src in
                if let base = src.baseAddress {
                    p.initialize(from: base, count: ps.count)
                }
            }
            allocations.append(p)
            ptrs.append(UnsafePointer(p))
            sizes.append(ps.count)
        }

        var fd: CMVideoFormatDescription?
        let fdStatus = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
            allocator: kCFAllocatorDefault,
            parameterSetCount: parameterSets.count,
            parameterSetPointers: ptrs,
            parameterSetSizes: sizes,
            nalUnitHeaderLength: 4,
            extensions: nil,
            formatDescriptionOut: &fd
        )
        guard fdStatus == noErr, let formatDesc = fd else {
            throw VideoDecoderError.formatDescriptionFailed(status: fdStatus)
        }

        let dims = CMVideoFormatDescriptionGetDimensions(formatDesc)
        self.width = dims.width
        self.height = dims.height

        var decoderSpec: NSDictionary?
        if #available(tvOS 17.0, iOS 17.0, *) {
            decoderSpec = [
                kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true,
            ]
        }

        self.colorPrimaries = kCVImageBufferColorPrimaries_ITU_R_2020
        self.colorTransfer = kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ
        self.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_2020

        let pixelBufferAttrs: NSDictionary = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey: NSDictionary(),
            kCVPixelBufferMetalCompatibilityKey: true,
        ]

        let box = RefConBox(self)
        let unmanaged = Unmanaged.passRetained(box)

        // `session` is read by `decode`/`flush`/`close` on other threads: install it under `lock`.
        lock.lock()
        propagatesHDRDisplayMetadata = false
        decoderSpecification = decoderSpec
        pixelBufferAttributes = pixelBufferAttrs
        let created = makeSession(formatDescription: formatDesc, refCon: unmanaged)
        guard let createdSession = created.session else {
            lock.unlock()
            unmanaged.release()
            throw VideoDecoderError.sessionCreationFailed(status: created.status)
        }
        formatDescription = formatDesc
        session = createdSession
        beginSessionLocked()
        refConBox = unmanaged
        lock.unlock()

        // Deliberately no `kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata` here,
        // unlike `open(stream:)`. This path builds the base layer's session when its parameter sets
        // arrive in band, and the enhancement layer's session always. The dual-layer decoder
        // attaches its own Dolby Vision RPU to every frame it delivers (composed or bypassed) from
        // the RPU it extracted; letting VideoToolbox propagate HDR display metadata as well would put a
        // second, possibly different, attachment on the base-layer buffer a bypassed frame goes out as.

        EngineLog.emit(
            "[HardwareVideoDecoder] opened secondary HEVC \(width)x\(height) 10-bit from parameter sets",
            category: .swPlayback
        )
    }

    // MARK: - Decode

    func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64? = nil) {
        if streamCodecID == AV_CODEC_ID_VP9, (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
           let data = packet.pointee.data, packet.pointee.size > 0,
           let size = VideoToolboxVideoFormat.vp9KeyFrameSize(
            UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))) {
            adoptVP9FrameSize(size, epoch: epoch)
        }
        // Before this key frame is wrapped: values it completes go into a new format description first.
        if (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0, let data = packet.pointee.data, packet.pointee.size > 0,
           let found = scanStaticHDR10(UnsafePointer(data), size: Int(packet.pointee.size)) {
            describeStaticHDR10(found, epoch: epoch)
        }
        // Annex-B H.264 (e.g. live MPEG-TS): extract in-band SPS/PPS (rebuilding VT session if
        // parameter sets initialized or changed) and reframe NALUs with 4-byte AVCC lengths.
        var convertedAVCC: Data?
        if convertsAnnexBToAVCC, let rawData = packet.pointee.data, packet.pointee.size > 0 {
            let converted = VideoToolboxVideoFormat.convertH264AnnexBToAVCC(
                data: rawData, count: Int(packet.pointee.size))
            if !converted.sps.isEmpty || !converted.pps.isEmpty {
                adoptH264ParameterSets(sps: converted.sps, pps: converted.pps, epoch: epoch)
            }
            guard !converted.avccData.isEmpty else { return }
            convertedAVCC = converted.avccData
        } else if scansH264AVCCParameterSets, let rawData = packet.pointee.data, packet.pointee.size > 0 {
            let inlineSets = VideoToolboxVideoFormat.extractH264AVCCPacketParameterSets(
                data: rawData, count: Int(packet.pointee.size), nalLengthSize: avccNALLengthSize)
            if !inlineSets.sps.isEmpty || !inlineSets.pps.isEmpty {
                adoptH264ParameterSets(
                    sps: inlineSets.sps,
                    pps: inlineSets.pps,
                    nalLengthSize: avccNALLengthSize,
                    epoch: epoch
                )
            }
        }

        lock.lock()
        // AE#492: see `SoftwareVideoDecoder.decode`. Same rule, same lock as `flush()`.
        if let epoch, epoch != currentEpoch { lock.unlock(); return }
        guard session != nil, !sessionLost, let formatDesc = formatDescription else {
            let lost = sessionLost
            lock.unlock()
            if lost, (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0 { onKeyframeWhileLost?() }
            return
        }
        lock.unlock()

        // Wrap the packet in a CMBlockBuffer+CMSampleBuffer. Copy once (or copy the AVCC-converted
        // Annex-B payload): VT may retain the buffer past the call (async decode), and AVPacket
        // storage is reused for the next packet.
        guard let data = packet.pointee.data, packet.pointee.size > 0 else { return }
        let size = convertedAVCC?.count ?? Int(packet.pointee.size)

        var blockBuffer: CMBlockBuffer?
        var blockStatus: OSStatus = noErr
        var copied: UnsafeMutableRawPointer?

        if let avcc = convertedAVCC {
            copied = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1)
            avcc.withUnsafeBytes { rawBuf in
                if let src = rawBuf.baseAddress {
                    copied?.copyMemory(from: src, byteCount: size)
                }
            }
            blockStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: copied,
                blockLength: size,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: size,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
        } else if useCustomBlockSource,
           let buf = packet.pointee.buf,
           let blockSource = CustomBlockSource(buf: buf, data: data) {
            // Design §5.4: no copy. The CMBlockBuffer holds an `av_buffer_ref` of
            // `packet.buf` and unrefs it in FreeBlock, so VT can retain the data past
            // the call without a copy.
            (blockBuffer, blockStatus) = Self.makeBlockBuffer(wrapping: blockSource, size: size)
            #if DEBUG
            if let bb = blockBuffer {
                onBlockBufferAllocatedForTesting?(bb)
            }
            #endif
        } else {
            // Fallback: copy into newly allocated memory when custom block source is disabled,
            // packet has no AVBufferRef (e.g. synthetic test packet), or av_buffer_ref failed.
            copied = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 1)
            copied?.copyMemory(from: data, byteCount: size)
            blockStatus = CMBlockBufferCreateWithMemoryBlock(
                allocator: kCFAllocatorDefault,
                memoryBlock: copied,
                blockLength: size,
                blockAllocator: kCFAllocatorDefault,
                customBlockSource: nil,
                offsetToData: 0,
                dataLength: size,
                flags: 0,
                blockBufferOut: &blockBuffer
            )
        }
        guard blockStatus == kCMBlockBufferNoErr, let bb = blockBuffer else {
            // CMBlockBuffer takes ownership only on success; we own the allocation on failure.
            copied?.deallocate()
            return
        }
        let pts = SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: timeBase)
        let dts = SourceTimestampBounds.cmTime(ticks: packet.pointee.dts, timeBase: timeBase)
        let dur = packet.pointee.duration > 0
            ? SourceTimestampBounds.cmTime(ticks: packet.pointee.duration, timeBase: timeBase)
            : CMTime.invalid

        var timing = CMSampleTimingInfo(duration: dur, presentationTimeStamp: pts, decodeTimeStamp: dts)
        var sampleSize = size

        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: bb,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDesc,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSize,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sb = sampleBuffer else { return }

        let hdr10PlusPayload = scansHDR10Plus
            ? HDR10PlusMetadataScan.coreMediaPayload(packet, codecID: streamCodecID, framing: hdr10PlusFraming)
            : nil
        if hdr10PlusPayload != nil, !seenHDR10Plus {
            seenHDR10Plus = true
            onFirstHDR10PlusDetected?()
        }

        // Before the send: the output callback can fire before VTDecompressionSessionDecodeFrame returns.
        if attachesAV1DolbyVisionRPU {
            rpuTable.store(temporalUnit: UnsafePointer(data), size: size, pts: pts)
        }

        // Tag non-keyframes as DependsOnOthers so VT can drop pre-seek RASL frames after a flush.
        if (packet.pointee.flags & AV_PKT_FLAG_KEY) == 0 {
            if let attachArray = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true),
               CFArrayGetCount(attachArray) > 0 {
                let dict = unsafeBitCast(
                    CFArrayGetValueAtIndex(attachArray, 0),
                    to: CFMutableDictionary.self
                )
                CFDictionarySetValue(
                    dict,
                    Unmanaged.passUnretained(kCMSampleAttachmentKey_DependsOnOthers).toOpaque(),
                    Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
                )
            }
        }

        // Audit DEC-4: the epoch check and the send sit under one hold of `lock`, or a flush landing
        // while the sample buffer is built lets a pre-seek packet into VT after it. Safe to hold:
        // the output callback never takes `lock`, and `close()` already holds it across the VT wait.
        lock.lock()
        if let epoch, epoch != currentEpoch { lock.unlock(); return }
        guard let session = self.session, !sessionLost else { lock.unlock(); return }
        var recoveredAfterDropping: Int?
        if awaitingKeyframe {
            guard (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0 else {
                droppedAwaitingKeyframe += 1
                lock.unlock()
                return
            }
            awaitingKeyframe = false
            recoveredAfterDropping = droppedAwaitingKeyframe
        }
        // Stored only for a packet that reaches VT (the drops above never output a frame), and before
        // the call, since VT may output synchronously.
        if let hdr10PlusPayload {
            hdr10PlusLock.lock()
            if hdr10PlusByPTS.count >= Self.hdr10PlusPendingLimit { hdr10PlusByPTS.removeAll() }
            hdr10PlusByPTS[HDR10PlusKey(pts)] = hdr10PlusPayload
            hdr10PlusLock.unlock()
        }
        // Async decode with temporal queueing; callback fires on VT's internal queue.
        var infoFlags = VTDecodeInfoFlags()
        let decodeStatus = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sb,
            flags: [._EnableAsynchronousDecompression, ._EnableTemporalProcessing],
            frameRefcon: nil,
            infoFlagsOut: &infoFlags
        )
        // AE#739: permanent for this session. Still under the hold that fed it, so a rebuild cannot
        // land between the call and the verdict and have the new session condemned for the old one.
        if decodeStatus != noErr, hdr10PlusPayload != nil {
            hdr10PlusLock.lock(); hdr10PlusByPTS.removeValue(forKey: HDR10PlusKey(pts)); hdr10PlusLock.unlock()
        }
        if decodeStatus != noErr, attachesAV1DolbyVisionRPU { rpuTable.discard(for: pts) }
        let lostNow = decodeStatus == kVTInvalidSessionErr && !sessionLost
        if lostNow { sessionLost = true }
        lock.unlock()
        #if DEBUG
        onSubmittedToVideoToolboxForTesting?()
        #endif
        if let recoveredAfterDropping {
            EngineLog.emit(
                "[HardwareVideoDecoder] AE#739 recovered at keyframe pts=\(packet.pointee.pts) "
                + "after dropping \(recoveredAfterDropping) packet(s)",
                category: .swPlayback
            )
        }
        if lostNow {
            EngineLog.emit(
                "[HardwareVideoDecoder] AE#739 session invalidated by the system (\(decodeStatus)) "
                + "at pts=\(packet.pointee.pts); dropping video until it is rebuilt",
                category: .swPlayback
            )
            onSessionLost?()
        } else if decodeStatus != noErr {
            EngineLog.emit(
                "[HardwareVideoDecoder] decode error \(decodeStatus) at pts=\(packet.pointee.pts)",
                category: .swPlayback
            )
        }
    }

    func flush() { flush(bumpingEpoch: true) }

    /// The flush a `DualLayerVideoDecoder` makes: its owner has already moved this decoder's epoch with
    /// `adoptFeedEpoch` (inside its own critical section), so bumping it again here would retire the
    /// post-seek packets the owner has been feeding since.
    func flushKeepingEpoch() { flush(bumpingEpoch: false) }

    private func flush(bumpingEpoch: Bool) {
        lock.lock()
        if bumpingEpoch {   // AE#492
            epochLock.lock(); _feedEpoch &+= 1; epochLock.unlock()
        }
        let session = self.session
        lock.unlock()
        guard let session else { return }
        // Drain in-flight frames then signal a discontinuity so VT drops its reference picture state.
        VTDecompressionSessionWaitForAsynchronousFrames(session)
        VTDecompressionSessionFinishDelayedFrames(session)
        hdr10PlusLock.lock(); hdr10PlusByPTS.removeAll(); hdr10PlusLock.unlock()
        rpuTable.removeAll()
    }

    func close() {
        lock.lock()
        if let session = session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
            self.session = nil
        }
        formatDescription = nil
        describedHDR10 = .none
        convertsAnnexBToAVCC = false
        scansH264AVCCParameterSets = false
        avccNALLengthSize = 4
        awaitingInitialH264ParameterSets = false
        activeH264SPS = []
        activeH264PPS = []
        baseFormatExtensions = nil
        lock.unlock()

        if let box = refConBox {
            box.release()
            refConBox = nil
        }
        let outcomes = outputMetadataNormalizer.takeOutcomes()
        if outcomes.total > 0 {
            EngineLog.emit("[HardwareVideoDecoder] output metadata over \(outcomes.total) frames: "
                           + "\(outcomes.asDecoded) as decoded, \(outcomes.inPlace) in place, "
                           + "\(outcomes.copied) copied, \(outcomes.copyFailed) copy failed",
                           category: .swPlayback)
        }
        outputMetadataNormalizer.reset()
        setStaticHDR10(.none, keyFramesToScan: 0)
        onFrame = nil
    }

    deinit {
        close()
    }

    // MARK: - HDR10 static metadata (AE#957)

    private func resolveStaticHDR10(codecpar: UnsafeMutablePointer<AVCodecParameters>) {
        var values = HDR10StaticMetadataSEI.Values.none
        var keyFrames = 0
        var source = "none"
        if codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084 {
            (values, source) = HDR10StaticMetadataSEI.declared(by: codecpar)
            // HEVC (SEI) and AV1 (metadata OBUs). This decoder opens no H.264 (VideoToolboxVideoFormat),
            // and VP9 has no in-band HDR10 metadata.
            let scansInBand = codecpar.pointee.codec_id == AV_CODEC_ID_HEVC
                || codecpar.pointee.codec_id == AV_CODEC_ID_AV1
            keyFrames = values.isComplete || !scansInBand ? 0 : HDR10StaticMetadataSEI.keyFramesToScan
            EngineLog.emit("[HardwareVideoDecoder] HDR10 static metadata: \(source) "
                           + Self.describe(values)
                           + (keyFrames > 0 ? ", scanning the first \(keyFrames) key frames" : ""),
                           category: .swPlayback)
        }
        setStaticHDR10(values, keyFramesToScan: keyFrames)
    }

    private func setStaticHDR10(_ values: HDR10StaticMetadataSEI.Values, keyFramesToScan: Int) {
        staticHDR10Lock.lock()
        staticHDR10 = values
        staticHDR10KeyFramesLeft = keyFramesToScan
        staticHDR10Lock.unlock()
    }

    /// The values known at open, in the format description VideoToolbox decodes with: it then attaches
    /// them to its own output, so the frames match and skip the owned copy (a full 4K frame transfer,
    /// about 7 ms on an A12 Apple TV). Values found later, in a key frame, go into a new description
    /// (`describeStaticHDR10`); the copy is left only for when VideoToolbox refuses that session.
    static func extensions(_ base: NSDictionary?, carrying values: HDR10StaticMetadataSEI.Values) -> NSDictionary? {
        guard !values.isEmpty else { return base }
        let extensions = NSMutableDictionary(dictionary: base ?? [:])
        if let masteringDisplay = values.masteringDisplay {
            extensions[kCMFormatDescriptionExtension_MasteringDisplayColorVolume] = masteringDisplay as NSData
        }
        if let contentLightLevel = values.contentLightLevel {
            extensions[kCMFormatDescriptionExtension_ContentLightLevelInfo] = contentLightLevel as NSData
        }
        return extensions
    }

    /// A key frame's SEI (HEVC) or metadata OBUs (AV1), while the values are incomplete and key frames are
    /// left to read.
    /// Returns the values when this key frame ended the scan, nil while it goes on or once it is over.
    @discardableResult
    private func scanStaticHDR10(_ data: UnsafePointer<UInt8>, size: Int) -> HDR10StaticMetadataSEI.Values? {
        staticHDR10Lock.lock()
        let scanning = staticHDR10KeyFramesLeft > 0
        staticHDR10Lock.unlock()
        guard scanning else { return nil }
        let found = streamCodecID == AV_CODEC_ID_AV1
            ? HDR10StaticMetadataSEI.scanAV1(data, size: size)
            : HDR10StaticMetadataSEI.scan(data, size: size, codec: .hevc, framing: hdr10PlusFraming)
        staticHDR10Lock.lock()
        staticHDR10 = staticHDR10.filling(from: found)
        staticHDR10KeyFramesLeft = staticHDR10.isComplete ? 0 : max(staticHDR10KeyFramesLeft - 1, 0)
        let values = staticHDR10
        let done = staticHDR10KeyFramesLeft == 0
        staticHDR10Lock.unlock()
        guard done else { return nil }
        EngineLog.emit("[HardwareVideoDecoder] HDR10 static metadata from the stream's key frames: "
                       + Self.describe(values), category: .swPlayback)
        return values
    }

    /// Whether values the scan found must go into a new format description: they differ from what the
    /// current one carries. Pure, for the tests.
    static func needsNewDescription(found: HDR10StaticMetadataSEI.Values,
                                    described: HDR10StaticMetadataSEI.Values) -> Bool {
        !found.isEmpty && found != described
    }

    /// Values found in a key frame go into the format description too, before that key frame decodes: a
    /// new description and session from it, the way `adoptVP9FrameSize` does. VideoToolbox then attaches
    /// them itself, so the frames skip the owned copy (about 7 ms per 4K frame on an A12) for the rest of
    /// the session, as with values known at open. Usually this is the stream's first key frame, with
    /// nothing decoded before it. On a later one (the values were in its SEI only), that key frame's
    /// leading pictures can be lost once, as after a seek. If VideoToolbox refuses, the old session stays
    /// and the frames keep the copy.
    private func describeStaticHDR10(_ values: HDR10StaticMetadataSEI.Values, epoch: UInt64?) {
        lock.lock()
        defer { lock.unlock() }
        if let epoch, epoch != currentEpoch { return }
        guard Self.needsNewDescription(found: values, described: describedHDR10),
              let old = session, !sessionLost, let refConBox else { return }
        let extensions = Self.extensions(formatExtensions, carrying: values)
        let replaced = replaceSessionLocked(
            old: old, refCon: refConBox, width: width, height: height, extensions: extensions,
            descriptionFailed: { status in
                EngineLog.emit("[HardwareVideoDecoder] HDR10 values found in a key frame: format description "
                               + "failed (\(status)), frames keep the copy", category: .swPlayback)
            },
            sessionRefused: { status in
                EngineLog.emit("[HardwareVideoDecoder] HDR10 values found in a key frame: session refused "
                               + "(\(status)), frames keep the copy", category: .swPlayback)
            })
        guard replaced else { return }
        describedHDR10 = values
        EngineLog.emit("[HardwareVideoDecoder] HDR10 values found in a key frame go into the format "
                       + "description, session rebuilt", category: .swPlayback)
    }

    private func currentStaticHDR10() -> HDR10StaticMetadataSEI.Values {
        staticHDR10Lock.lock()
        defer { staticHDR10Lock.unlock() }
        return staticHDR10
    }

    static func describe(_ values: HDR10StaticMetadataSEI.Values) -> String {
        "mastering " + (HDR10StaticMetadata.describe(masteringDisplayColorVolume: values.masteringDisplay) ?? "-")
            + ", MaxCLL/MaxFALL " + (HDR10StaticMetadata.describe(contentLightLevel: values.contentLightLevel) ?? "-")
    }

    // MARK: - Pixel aspect ratio (#354)

    /// The ratio to attach, or nil when there is nothing to correct. Bitstream first, container
    /// second (`declaredStreamSAR`), then the same two gates the libavcodec path runs: the #177
    /// component bound and the #290 display aspect the ratio produces on this frame. Square pixels
    /// return nil rather than 1:1, because attaching a correction of one is a correction a consumer
    /// cannot tell from a real one.
    static func resolvePixelAspectRatio(
        bitstream: AVRational, container: AVRational, width: Int32, height: Int32
    ) -> AVRational? {
        PixelAspectPolicy.declaredPixelAspect(
            bitstream: bitstream, container: container, width: width, height: height)
    }

    // MARK: - Callback handling (called from VT's queue)

    /// Invoked by `hwDecoderOutputCallback`; delivers CVPixelBuffer+PTS, honouring `skipUntilPTS` for seek-pre-roll.
    fileprivate func handleDecodedFrame(
        imageBuffer: CVImageBuffer,
        pts: CMTime,
        infoFlags: VTDecodeInfoFlags
    ) {
        skipLock.lock()
        _framesDecoded &+= 1
        skipLock.unlock()
        var hdr10PlusData: Data?
        if scansHDR10Plus {
            hdr10PlusLock.lock()
            hdr10PlusData = hdr10PlusByPTS.removeValue(forKey: HDR10PlusKey(pts))
            hdr10PlusLock.unlock()
        }
        // Taken before the pre-roll skip, so a skipped frame does not leave its RPU in the table.
        let rpu = attachesAV1DolbyVisionRPU ? rpuTable.take(for: pts) : nil
        if let threshold = skipUntilPTS {
            if CMTimeCompare(pts, threshold) < 0 {
                return
            }
            // Compare-and-clear: a concurrent seek can install a new threshold; blindly nil-ing would discard it.
            clearSkip(ifStillAt: threshold)
        }

        // A VT output may remain a reference frame after delivery. Only change its metadata
        // in place when the decoder explicitly grants permission; otherwise use an owned copy.
        var outputBuffer = outputMetadataNormalizer.applyingOutputMetadata(
            to: imageBuffer,
            isModifiable: outputIsModifiable(infoFlags),
            colorPrimaries: colorPrimaries,
            transferFunction: colorTransfer,
            yCbCrMatrix: colorMatrix,
            pixelAspectRatio: pixelAspectRatio,
            hdr10: currentStaticHDR10())
        if attachesAV1DolbyVisionRPU {
            // On VideoToolbox's own output buffer the attachment is set but never reaches the panel: viewed
            // on the built-in XDR display, switching the RPU off and on changed nothing, and neither did the
            // layer's dynamic range, while the same RPU on a copy in a pool of our own was visibly applied
            // and responded to both (DVLab ab-test2, rounds 1 and 2). So the frame goes out as that copy,
            // unless the normalizer already handed back one of its own.
            outputBuffer = AV1DolbyVisionRPUTable.attachingToOwnedOutput(
                AV1DolbyVisionRPU.attachEnabled ? rpu : nil,
                normalized: outputBuffer, original: imageBuffer, copyOriginal: rpuFrameCopier.copy)
        }

        reportDecodedFormat(outputBuffer)
        onFrame?(outputBuffer, pts, hdr10PlusData)
    }

    /// DEC-204: a frame VideoToolbox failed to deliver. With asynchronous decompression a bad-data or
    /// malfunction error arrives here and not from `VTDecompressionSessionDecodeFrame`, so it used to
    /// vanish without a count or a log. Runs on VT's queue and so must not take `lock`.
    func handleCallbackFailure(status: OSStatus, pts: CMTime, infoFlags: VTDecodeInfoFlags) {
        skipLock.lock()
        callbackFailures += 1
        let count = callbackFailures
        let session = callbackFailureSession
        skipLock.unlock()
        if count == 1 || count % Self.callbackFailureLogInterval == 0 {
            EngineLog.emit(
                "[HardwareVideoDecoder] decode callback error \(status) at pts=\(pts.isValid ? String(format: "%.3f", pts.seconds) : "invalid") "
                + "(dropped=\(infoFlags.contains(.frameDropped)), \(count) this session)",
                category: .swPlayback
            )
        }
        // The frame will never come out, so its side metadata must not wait for the table caps.
        if pts.isValid {
            hdr10PlusLock.lock(); hdr10PlusByPTS.removeValue(forKey: HDR10PlusKey(pts)); hdr10PlusLock.unlock()
            if attachesAV1DolbyVisionRPU { rpuTable.discard(for: pts) }
        }
        guard Self.isSessionFatal(status) else { return }
        // `lock` is held across VT waits that run this callback, so the verdict goes to another queue.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.markSessionLostFromCallback(session: session, status: status)
        }
    }

    static let callbackFailureLogInterval = 100

    /// Statuses after which the session decodes nothing more, so the AE#739 recovery has to run.
    static func isSessionFatal(_ status: OSStatus) -> Bool {
        status == kVTInvalidSessionErr || status == kVTVideoDecoderMalfunctionErr
    }

    /// Takes the loss the synchronous path takes in `decode`, unless the session that failed has been
    /// replaced since.
    func markSessionLostFromCallback(session failedSession: UInt64, status: OSStatus) {
        lock.lock()
        skipLock.lock()
        let current = callbackFailureSession == failedSession
        skipLock.unlock()
        var hasSession = session != nil
        #if DEBUG
        if pretendsToHaveSessionForTesting { hasSession = true }
        #endif
        let lostNow = current && hasSession && !sessionLost
        if lostNow { sessionLost = true }
        lock.unlock()
        guard lostNow else { return }
        EngineLog.emit(
            "[HardwareVideoDecoder] AE#739 session failed in the decode callback (\(status)); "
            + "dropping video until it is rebuilt",
            category: .swPlayback
        )
        onSessionLost?()
    }

    /// VideoToolbox decodes straight into the display buffer, so the buffer IS the decoded picture; its
    /// colour is what this decoder attached, which is the stream's declaration.
    private func reportDecodedFormat(_ buffer: CVImageBuffer) {
        guard let onDecodedFormat else { return }
        let type = CVPixelBufferGetPixelFormatType(buffer)
        guard type != reportedPixelBufferType else { return }
        reportedPixelBufferType = type
        onDecodedFormat(DecodedVideoFormat(
            frame: VideoStreamFormat(
                pixelFormat: DecodedVideoFormat.libavPixelFormat(forPixelBufferType: type),
                declaredBitDepth: 0,
                color: streamColor,
                codecID: streamCodecID,
                profile: streamProfile),
            pixelBufferFormat: DecodedVideoFormat.fourCC(type)))
    }
}

// MARK: - C callback

private func hwDecoderOutputCallback(
    decompressionOutputRefCon: UnsafeMutableRawPointer?,
    sourceFrameRefCon: UnsafeMutableRawPointer?,
    status: OSStatus,
    infoFlags: VTDecodeInfoFlags,
    imageBuffer: CVImageBuffer?,
    presentationTimeStamp: CMTime,
    presentationDuration: CMTime
) {
    guard let refCon = decompressionOutputRefCon else { return }
    let box = Unmanaged<HardwareVideoDecoder.RefConBox>
        .fromOpaque(refCon).takeUnretainedValue()
    guard status == noErr, let imageBuffer = imageBuffer else {
        box.decoder?.handleCallbackFailure(status: status, pts: presentationTimeStamp, infoFlags: infoFlags)
        return
    }
    box.decoder?.handleDecodedFrame(
        imageBuffer: imageBuffer,
        pts: presentationTimeStamp,
        infoFlags: infoFlags
    )
}

/// AE#739: a decoder whose VideoToolbox sessions the system can invalidate behind its back, and that
/// can build them again. The host recovers through this rather than through one decoder type.
protocol VideoSessionRebuilding: AnyObject {
    var onSessionLost: (@Sendable () -> Void)? { get set }
    @discardableResult func rebuildSession() -> Bool
}

/// A decoder that reports each keyframe fed while its session is lost, which is when a refused rebuild can
/// be retried. Separate from `VideoSessionRebuilding` so a decoder that cannot report it still rebuilds.
protocol VideoSessionKeyframeReporting: VideoSessionRebuilding {
    var onKeyframeWhileLost: (@Sendable () -> Void)? { get set }
}

extension HardwareVideoDecoder: VideoSessionKeyframeReporting {}
