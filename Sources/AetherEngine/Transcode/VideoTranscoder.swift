import Foundation
import CoreMedia
import CoreVideo
import VideoToolbox
import AetherLibavcodec
import AetherLibavutil

/// The codec the transcode route encodes to.
public enum VideoTranscodeCodec: String, Sendable, Equatable {
    case hevc
    case h264
}

/// What the transcode route is encoding, published while such a session plays.
public struct VideoTranscodeStatus: Sendable, Equatable {
    public let codec: VideoTranscodeCodec
    public let width: Int
    public let height: Int
    /// 10 bits per sample (HEVC Main10); false is 8 bits.
    public let isTenBit: Bool
    /// The encoder's average bit rate target, in bits per second.
    public let bitRate: Int
}

enum VideoTranscoderError: Error, CustomStringConvertible {
    case sessionCreationFailed(status: OSStatus)
    case notHardwareAccelerated
    case primingFailed(reason: String)
    case encodeFailed(status: OSStatus)
    case cancelled
    case sourceStreamMissing

    var description: String {
        switch self {
        case .sessionCreationFailed(let s): return "VideoTranscoder: VTCompressionSessionCreate failed (\(s))"
        case .notHardwareAccelerated: return "VideoTranscoder: no hardware encoder for this format"
        case .primingFailed(let r): return "VideoTranscoder: priming the encoder failed (\(r))"
        case .encodeFailed(let s): return "VideoTranscoder: encode failed (\(s))"
        case .sourceStreamMissing: return "VideoTranscoder: the source has no video stream to decode"
        case .cancelled: return "VideoTranscoder: cancelled"
        }
    }
}

/// The hardware encoder of the transcode route: one `VTCompressionSession` for a native session, kept
/// across that session's producers so every one of them emits samples for the same parameter sets.
///
/// The encoder runs without frame reordering, so its output is in presentation order with
/// `dts == pts`, and a keyframe is produced exactly where `encode` asks for one. At init it encodes one
/// black frame to learn its parameter sets, which is what lets the session write `init.mp4` before a
/// source frame has been decoded.
final class VideoTranscoder: @unchecked Sendable {

    struct Configuration: Equatable, Sendable {
        var codec: VideoTranscodeCodec
        var width: Int32
        var height: Int32
        var isTenBit: Bool
        /// Frames per second the encoder should expect; the rate after deinterlacing.
        var frameRate: Double
        var colorPrimaries: AVColorPrimaries
        var colorTransfer: AVColorTransferCharacteristic
        var colorMatrix: AVColorSpace
        var fullRange: Bool
        /// HDR10 static metadata in Core Video's byte layout, forwarded into the stream.
        var masteringDisplay: Data?
        var contentLightLevel: Data?

        var isHDR: Bool {
            colorTransfer == AVCOL_TRC_SMPTE2084 || colorTransfer == AVCOL_TRC_ARIB_STD_B67
        }

        var bitRate: Int {
            VideoTranscoder.targetBitRate(
                codec: codec, width: Int(width), height: Int(height), frameRate: frameRate, isTenBit: isTenBit)
        }
    }

    /// One encoded picture, in the source stream's time base.
    struct EncodedFrame {
        let data: [UInt8]
        let ptsTicks: Int64
        let durationTicks: Int64
        let isKeyframe: Bool
    }

    /// Frames handed to the encoder and not yet returned. Bounds the decoded pictures the route holds:
    /// `encode` waits while this many are in flight.
    static let maxFramesInFlight = 6

    /// Bits per pixel per frame the average bit rate is sized from: 8 Mb/s for 1080p30 HEVC, 12 Mb/s
    /// for H.264, the rates measured at VMAF 95 to 96.6 against the decoded picture.
    static func targetBitRate(codec: VideoTranscodeCodec, width: Int, height: Int,
                              frameRate: Double, isTenBit: Bool) -> Int {
        let bitsPerPixel = codec == .hevc ? 0.13 : 0.19
        let rate = frameRate.isFinite && frameRate > 0 ? min(frameRate, 60) : 30
        var bits = Double(max(1, width)) * Double(max(1, height)) * rate * bitsPerPixel
        if isTenBit { bits *= 1.25 }
        return Int(min(max(bits, 1_500_000), 45_000_000))
    }

    let configuration: Configuration
    /// The stream the encoder produces, as codec parameters the muxer and the codec route read:
    /// codec id, size, colour and the `hvcC` / `avcC` built from the encoder's parameter sets.
    let outputParameters: UnsafeMutablePointer<AVCodecParameters>

    var status: VideoTranscodeStatus {
        VideoTranscodeStatus(
            codec: configuration.codec, width: Int(configuration.width), height: Int(configuration.height),
            isTenBit: configuration.isTenBit, bitRate: configuration.bitRate)
    }

    private let lock = NSCondition()
    /// The configuration record `init.mp4` was written from. A session rebuilt after the system
    /// invalidated the first has to produce the same one, or its samples belong to another stream.
    private let record: [UInt8]
    // All guarded by `lock`.
    private var session: VTCompressionSession
    private var sessionRebuilds = 0
    /// TEST-ONLY: how many of the next replacement sessions are invalidated as soon as they exist.
    private var deadReplacementsForTesting = 0
    private var run: UInt64 = 0
    private var output: [EncodedFrame] = []
    private var framesInFlight = 0
    private var failure: OSStatus?
    private var invalidated = false
    private var forceNextKeyframe = true
    /// A frame's handler reported `kVTInvalidSessionErr` after its submit had answered noErr: the next
    /// `encode` rebuilds before it submits. Measured on macOS 27.2.1 (M1): a session the system
    /// invalidated takes every frame with noErr and fails each one in the handler, so a rebuild keyed on
    /// the submit's status alone never ran and every later frame was lost without an error.
    private var sessionReportedInvalid = false
    /// The host's deinterlace choice, which every stage of the session decodes with. Set before the
    /// first producer runs.
    var deinterlace = DeinterlaceConfig()
    /// The x264 build the source's first picture names (`X264BuildTag`), for every stage of the session: a
    /// producer that starts after a seek opens its decoder past that picture. Set with `deinterlace`.
    var sourceX264Build: Int?
    private var encodedFrameCount = 0
    private var encodedByteCount = 0

    init(configuration: Configuration) throws {
        self.configuration = configuration
        let session = try Self.makeSession(configuration)
        do {
            let record = try Self.primedConfigurationRecord(session: session, configuration: configuration)
            outputParameters = try Self.makeOutputParameters(configuration: configuration, record: record)
            self.record = record
        } catch {
            VTCompressionSessionInvalidate(session)
            throw error
        }
        self.session = session
        EngineLog.emit(
            "[Transcode] hardware \(configuration.codec.rawValue) encoder ready: "
            + "\(configuration.width)x\(configuration.height) \(configuration.isTenBit ? "10" : "8")-bit "
            + "@\(String(format: "%.2f", configuration.frameRate)) fps, "
            + "\(configuration.bitRate / 1000) kb/s, record \(outputParameters.pointee.extradata_size) B",
            category: .session)
    }

    deinit {
        invalidate()
        var params: UnsafeMutablePointer<AVCodecParameters>? = outputParameters
        avcodec_parameters_free(&params)
    }

    // MARK: - Runs

    /// Starts a new run of frames: a producer's, after a seek or at the start. Frames of the run before
    /// are discarded, and the first frame of this one is a keyframe.
    func beginRun() -> UInt64 {
        // Whatever the earlier run still had in the encoder comes back first, so none of it can be
        // counted against this run's in-flight bound.
        VTCompressionSessionCompleteFrames(currentSession, untilPresentationTimeStamp: .invalid)
        lock.lock()
        defer { lock.unlock() }
        run &+= 1
        output.removeAll(keepingCapacity: true)
        forceNextKeyframe = true
        return run
    }

    /// Hands one picture to the encoder. Blocks while `maxFramesInFlight` are being encoded.
    /// `isCancelled` is polled while waiting, so a stopping producer is not held here.
    func encode(_ pixelBuffer: CVPixelBuffer, ptsTicks: Int64, durationTicks: Int64,
                timeBase: AVRational, forceKeyframe: Bool, run frameRun: UInt64,
                isCancelled: () -> Bool) throws {
        lock.lock()
        while framesInFlight >= Self.maxFramesInFlight, !invalidated, failure == nil {
            if isCancelled() { lock.unlock(); throw VideoTranscoderError.cancelled }
            lock.wait(until: Date().addingTimeInterval(0.05))
        }
        if let failure { lock.unlock(); throw VideoTranscoderError.encodeFailed(status: failure) }
        guard !invalidated, frameRun == run else { lock.unlock(); return }
        var keyframe = forceKeyframe || forceNextKeyframe
        forceNextKeyframe = false
        framesInFlight += 1
        var session = self.session
        let reportedInvalid = sessionReportedInvalid
        sessionReportedInvalid = false
        lock.unlock()
        // The transcoder outlives this producer: a seek during a rebuild leaves the next one to try again.
        func replacement(for dead: VTCompressionSession) throws -> VTCompressionSession? {
            do {
                return try rebuildSession(replacing: dead, isCancelled: isCancelled)
            } catch {
                lock.lock()
                framesInFlight -= 1
                sessionReportedInvalid = true
                lock.broadcast()
                lock.unlock()
                throw error
            }
        }
        if reportedInvalid {
            guard let rebuilt = try replacement(for: session) else {
                lock.lock()
                framesInFlight -= 1
                failure = kVTInvalidSessionErr
                lock.broadcast()
                lock.unlock()
                throw VideoTranscoderError.encodeFailed(status: kVTInvalidSessionErr)
            }
            session = rebuilt
            keyframe = true
        }

        let pts = CMTime(value: ptsTicks &* Int64(timeBase.num), timescale: timeBase.den)
        let duration = durationTicks > 0
            ? CMTime(value: durationTicks &* Int64(timeBase.num), timescale: timeBase.den) : CMTime.invalid
        // The handler can run inside the submit call. A dead session's refusal that arrives there is
        // this frame's, so the frame goes to the rebuilt session instead of being lost.
        let refusedInline = InlineRefusal()
        func submit(to session: VTCompressionSession, keyframe: Bool) -> OSStatus {
            refusedInline.begin()
            let status = VTCompressionSessionEncodeFrame(
                session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: duration,
                frameProperties: keyframe
                    ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil,
                infoFlagsOut: nil
            ) { [weak self] status, infoFlags, sampleBuffer in
                if infoFlags.contains(.frameDropped) {
                    // Not expected outside real time; if it happens, the next frame opens a GOP so
                    // no segment waits on a keyframe that never came.
                    self?.noteDroppedFrame(ptsTicks: ptsTicks)
                }
                if status == kVTInvalidSessionErr, refusedInline.noteIfInline() {
                    // Not counted as this frame's result; the submit below retries it.
                    return
                }
                self?.receive(status: status, sampleBuffer: sampleBuffer, ptsTicks: ptsTicks,
                              durationTicks: durationTicks, run: frameRun)
            }
            return refusedInline.end() ? kVTInvalidSessionErr : status
        }
        var status = submit(to: session, keyframe: keyframe)
        var resubmits = 0
        while status == kVTInvalidSessionErr, resubmits < Self.maxRebuildAttempts,
              let rebuilt = try replacement(for: session) {
            // The frames the dead session held are gone, so this one starts the stream again.
            session = rebuilt
            status = submit(to: rebuilt, keyframe: true)
            resubmits += 1
        }
        if status != noErr {
            // The handler does not run for a frame the encoder never took.
            lock.lock()
            framesInFlight -= 1
            failure = status
            lock.broadcast()
            lock.unlock()
            throw VideoTranscoderError.encodeFailed(status: status)
        }
    }

    /// The system invalidates a compression session under an app it suspends or whose media services
    /// it resets. The route outlives that: a new session with the same configuration, accepted only
    /// when it produces the record `init.mp4` already carries. nil when it cannot be rebuilt, when it
    /// produces another record, or after `invalidate()`.
    ///
    /// A replacement can be dead as well while the system is still resetting, so a failed one is made
    /// again after a short wait. Throws `.cancelled`, and nothing else, when the caller gives up meanwhile.
    private func rebuildSession(replacing dead: VTCompressionSession,
                                isCancelled: () -> Bool) throws -> VTCompressionSession? {
        lock.lock()
        if invalidated { lock.unlock(); return nil }
        if session !== dead {
            // Another frame's failure already rebuilt it.
            let current = session
            lock.unlock()
            return current
        }
        lock.unlock()
        var made: (session: VTCompressionSession, record: [UInt8])?
        for attempt in 1...Self.maxRebuildAttempts {
            if attempt > 1, try !waitBeforeRebuild(isCancelled: isCancelled) { return nil }
            do {
                made = try makeReplacement()
                break
            } catch {
                EngineLog.emit("[Transcode] a replacement encoder failed (attempt \(attempt) of "
                               + "\(Self.maxRebuildAttempts)): \(error)", category: .session)
            }
        }
        guard let (fresh, freshRecord) = made else { return nil }
        guard freshRecord == record else {
            VTCompressionSessionInvalidate(fresh)
            EngineLog.emit("[Transcode] the encoder was invalidated and its replacement writes another "
                           + "configuration record; the session cannot go on", category: .session)
            return nil
        }
        lock.lock()
        guard !invalidated, session === dead else {
            let current = invalidated ? nil : session
            lock.unlock()
            VTCompressionSessionInvalidate(fresh)
            return current
        }
        session = fresh
        sessionRebuilds += 1
        let rebuilds = sessionRebuilds
        lock.unlock()
        VTCompressionSessionInvalidate(dead)
        EngineLog.emit("[Transcode] the system invalidated the encoder; rebuilt it with the same record "
                       + "(rebuild \(rebuilds)), the stream goes on from a keyframe", category: .session)
        return fresh
    }

    private static let maxRebuildAttempts = 3
    private static let rebuildRetryDelay: TimeInterval = 0.25

    /// False once the transcoder was invalidated.
    private func waitBeforeRebuild(isCancelled: () -> Bool) throws -> Bool {
        let deadline = Date().addingTimeInterval(Self.rebuildRetryDelay)
        lock.lock()
        defer { lock.unlock() }
        while !invalidated, Date() < deadline {
            if isCancelled() { throw VideoTranscoderError.cancelled }
            lock.wait(until: min(deadline, Date().addingTimeInterval(0.05)))
        }
        return !invalidated
    }

    private func makeReplacement() throws -> (session: VTCompressionSession, record: [UInt8]) {
        let fresh = try Self.makeSession(configuration)
        lock.lock()
        let deadOnArrival = deadReplacementsForTesting > 0
        if deadOnArrival { deadReplacementsForTesting -= 1 }
        lock.unlock()
        if deadOnArrival { VTCompressionSessionInvalidate(fresh) }
        do {
            return (fresh, try Self.primedConfigurationRecord(session: fresh, configuration: configuration))
        } catch {
            VTCompressionSessionInvalidate(fresh)
            throw error
        }
    }

    private var currentSession: VTCompressionSession {
        lock.lock(); defer { lock.unlock() }
        return session
    }

    /// TEST-ONLY: what the system does to a session under a suspended app.
    func invalidateSessionForTesting(deadReplacements: Int = 0) {
        lock.lock()
        deadReplacementsForTesting = deadReplacements
        lock.unlock()
        VTCompressionSessionInvalidate(currentSession)
    }

    /// Waits until every frame handed in so far has been returned.
    func completeFrames() {
        VTCompressionSessionCompleteFrames(currentSession, untilPresentationTimeStamp: .invalid)
    }

    /// The frames of `frameRun` the encoder has returned since the last call, in presentation order.
    func takeOutput(run frameRun: UInt64) throws -> [EncodedFrame] {
        lock.lock()
        defer { lock.unlock() }
        if let failure { throw VideoTranscoderError.encodeFailed(status: failure) }
        guard frameRun == run, !output.isEmpty else { return [] }
        let frames = output
        output.removeAll(keepingCapacity: true)
        return frames
    }

    var hasFramesInFlight: Bool {
        lock.lock(); defer { lock.unlock() }
        return framesInFlight > 0
    }

    /// Frames and bytes encoded since init, for the session's log.
    var totals: (frames: Int, bytes: Int) {
        lock.lock(); defer { lock.unlock() }
        return (encodedFrameCount, encodedByteCount)
    }

    func invalidate() {
        lock.lock()
        let already = invalidated
        invalidated = true
        lock.broadcast()
        lock.unlock()
        guard !already else { return }
        VTCompressionSessionInvalidate(currentSession)
    }

    private func noteDroppedFrame(ptsTicks: Int64) {
        lock.lock()
        forceNextKeyframe = true
        lock.unlock()
        EngineLog.emit("[Transcode] the encoder dropped the frame at tick \(ptsTicks); the next one is a keyframe",
                       category: .session)
    }

    private func receive(status: OSStatus, sampleBuffer: CMSampleBuffer?, ptsTicks: Int64,
                         durationTicks: Int64, run frameRun: UInt64) {
        let frame = status == noErr ? sampleBuffer.flatMap {
            Self.encodedFrame(from: $0, ptsTicks: ptsTicks, durationTicks: durationTicks)
        } : nil
        lock.lock()
        framesInFlight -= 1
        if status == kVTInvalidSessionErr {
            // A frame the dead session held; the next `encode` rebuilds before it submits.
            sessionReportedInvalid = true
        } else if status != noErr {
            if failure == nil { failure = status }
        } else if let frame, frameRun == run, !invalidated {
            output.append(frame)
            encodedFrameCount += 1
            encodedByteCount += frame.data.count
        }
        lock.broadcast()
        lock.unlock()
    }

    private static func encodedFrame(from sampleBuffer: CMSampleBuffer, ptsTicks: Int64,
                                     durationTicks: Int64) -> EncodedFrame? {
        guard let block = CMSampleBufferGetDataBuffer(sampleBuffer) else { return nil }
        let length = CMBlockBufferGetDataLength(block)
        guard length > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: length)
        let copied = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!)
        }
        guard copied == kCMBlockBufferNoErr else { return nil }
        var isKeyframe = true
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
            as? [[CFString: Any]], let first = attachments.first,
           let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            isKeyframe = !notSync
        }
        return EncodedFrame(data: bytes, ptsTicks: ptsTicks, durationTicks: durationTicks, isKeyframe: isKeyframe)
    }

    // MARK: - Session

    private static func codecType(_ codec: VideoTranscodeCodec) -> CMVideoCodecType {
        codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264
    }

    private static func pixelFormat(isTenBit: Bool, fullRange: Bool) -> OSType {
        switch (isTenBit, fullRange) {
        case (true, true): return kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
        case (true, false): return kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        case (false, true): return kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        case (false, false): return kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        }
    }

    private static func makeSession(_ configuration: Configuration) throws -> VTCompressionSession {
        // The hardware encoder keys arrived in visionOS 1.1 and the package still allows 1.0. A 1.0 device
        // gets no transcode route rather than a session nobody can prove is a hardware one.
        guard #available(visionOS 1.1, *) else { throw VideoTranscoderError.notHardwareAccelerated }
        // The route exists to move work onto the media engine: a software encoder would cost more than
        // the decode it sits behind, so the session is only ever a hardware one.
        let specification: [CFString: Any] = [
            kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: true,
            kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true,
        ]
        let sourceAttributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: pixelFormat(isTenBit: configuration.isTenBit,
                                                           fullRange: configuration.fullRange),
            kCVPixelBufferWidthKey: Int(configuration.width),
            kCVPixelBufferHeightKey: Int(configuration.height),
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        var created: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: configuration.width, height: configuration.height,
            codecType: codecType(configuration.codec),
            encoderSpecification: specification as CFDictionary,
            imageBufferAttributes: sourceAttributes as CFDictionary,
            compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
            compressionSessionOut: &created)
        guard status == noErr, let session = created else {
            throw VideoTranscoderError.sessionCreationFailed(status: status)
        }
        func set(_ key: CFString, _ value: CFTypeRef) {
            let result = VTSessionSetProperty(session, key: key, value: value)
            if result != noErr {
                EngineLog.emit("[Transcode] encoder property \(key) not set (\(result))",
                               category: .session, level: .verbose)
            }
        }
        // Not real time (AE#1217 review): a real-time encoder may drop frames under load, and a dropped
        // frame can be the one forced as a segment's keyframe, which opens that segment on a non-sync
        // sample. The producer runs ahead of the playhead, so it needs throughput, not low latency.
        // The low-latency rate control stays off as well: it has no keyframes of its own placing and
        // one unbounded GOP, and HLS needs a keyframe at each segment start.
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_MaximizePowerEfficiency, kCFBooleanTrue)
        let profile: CFString
        switch (configuration.codec, configuration.isTenBit) {
        case (.hevc, true): profile = kVTProfileLevel_HEVC_Main10_AutoLevel
        case (.hevc, false): profile = kVTProfileLevel_HEVC_Main_AutoLevel
        case (.h264, _): profile = kVTProfileLevel_H264_High_AutoLevel
        }
        set(kVTCompressionPropertyKey_ProfileLevel, profile)
        let bitRate = configuration.bitRate
        set(kVTCompressionPropertyKey_AverageBitRate, bitRate as CFNumber)
        // One and a half times the average over any second: enough room for a forced keyframe, and
        // a ceiling the receiver's buffer can plan on.
        set(kVTCompressionPropertyKey_DataRateLimits, [bitRate * 3 / 2 / 8, 1] as CFArray)
        set(kVTCompressionPropertyKey_ExpectedFrameRate, configuration.frameRate as CFNumber)
        // Keyframes come from the segment plan. This only bounds a stretch the plan never cuts.
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, 20 as CFNumber)
        if let primaries = CVColorPrimariesGetStringForIntegerCodePoint(Int32(configuration.colorPrimaries.rawValue)) {
            set(kVTCompressionPropertyKey_ColorPrimaries, primaries.takeUnretainedValue())
        }
        if let transfer = CVTransferFunctionGetStringForIntegerCodePoint(Int32(configuration.colorTransfer.rawValue)) {
            set(kVTCompressionPropertyKey_TransferFunction, transfer.takeUnretainedValue())
        }
        if let matrix = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(configuration.colorMatrix.rawValue)) {
            set(kVTCompressionPropertyKey_YCbCrMatrix, matrix.takeUnretainedValue())
        }
        if configuration.codec == .hevc, configuration.isHDR {
            if let mastering = configuration.masteringDisplay {
                set(kVTCompressionPropertyKey_MasteringDisplayColorVolume, mastering as CFData)
            }
            if let light = configuration.contentLightLevel {
                set(kVTCompressionPropertyKey_ContentLightLevelInfo, light as CFData)
            }
        }
        var hardware: CFTypeRef?
        let read = withUnsafeMutablePointer(to: &hardware) {
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder,
                                  allocator: nil, valueOut: $0)
        }
        if read == noErr, let hardware, CFGetTypeID(hardware) == CFBooleanGetTypeID(),
           !CFBooleanGetValue((hardware as! CFBoolean)) {
            VTCompressionSessionInvalidate(session)
            throw VideoTranscoderError.notHardwareAccelerated
        }
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    /// The source's colour description on a frame, as the session's own properties state it.
    private static func tagColor(_ buffer: CVPixelBuffer, configuration: Configuration) {
        if let primaries = CVColorPrimariesGetStringForIntegerCodePoint(Int32(configuration.colorPrimaries.rawValue)) {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, primaries.takeUnretainedValue(),
                                  .shouldPropagate)
        }
        if let transfer = CVTransferFunctionGetStringForIntegerCodePoint(Int32(configuration.colorTransfer.rawValue)) {
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, transfer.takeUnretainedValue(),
                                  .shouldPropagate)
        }
        if let matrix = CVYCbCrMatrixGetStringForIntegerCodePoint(Int32(configuration.colorMatrix.rawValue)) {
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, matrix.takeUnretainedValue(),
                                  .shouldPropagate)
        }
    }

    /// Encodes one black frame and reads the parameter sets off its format description, as the
    /// `hvcC` / `avcC` record the sample entry carries.
    private static func primedConfigurationRecord(session: VTCompressionSession,
                                                  configuration: Configuration) throws -> [UInt8] {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        let made = CVPixelBufferCreate(
            nil, Int(configuration.width), Int(configuration.height),
            pixelFormat(isTenBit: configuration.isTenBit, fullRange: configuration.fullRange),
            attributes as CFDictionary, &buffer)
        guard made == kCVReturnSuccess, let buffer else {
            throw VideoTranscoderError.primingFailed(reason: "pixel buffer \(made)")
        }
        fillBlack(buffer, isTenBit: configuration.isTenBit, fullRange: configuration.fullRange)
        // The encoder refuses an untagged frame for an HLG session (-12902); it takes one for PQ and SDR.
        tagColor(buffer, configuration: configuration)

        let box = PrimingResult()
        let status = VTCompressionSessionEncodeFrame(
            session, imageBuffer: buffer, presentationTimeStamp: CMTime(value: 0, timescale: 90_000),
            duration: .invalid,
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            box.set(status: status, description: sampleBuffer.flatMap(CMSampleBufferGetFormatDescription))
        }
        guard status == noErr else { throw VideoTranscoderError.primingFailed(reason: "encode \(status)") }
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        let (encodeStatus, description) = box.value
        guard encodeStatus == noErr, let description else {
            throw VideoTranscoderError.primingFailed(reason: "output \(encodeStatus)")
        }
        guard let annexB = annexBParameterSets(description, codec: configuration.codec) else {
            throw VideoTranscoderError.primingFailed(reason: "no parameter sets in the format description")
        }
        let codecID = configuration.codec == .hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264
        guard let record = VideoConfigRecord.fromAnnexB(
            annexB, codecID: codecID, width: configuration.width, height: configuration.height) else {
            throw VideoTranscoderError.primingFailed(reason: "no configuration record from the parameter sets")
        }
        return record
    }

    private final class PrimingResult: @unchecked Sendable {
        private let lock = NSLock()
        private var status: OSStatus = -1
        private var description: CMFormatDescription?
        func set(status: OSStatus, description: CMFormatDescription?) {
            lock.lock(); self.status = status; self.description = description; lock.unlock()
        }
        var value: (OSStatus, CMFormatDescription?) {
            lock.lock(); defer { lock.unlock() }
            return (status, description)
        }
    }

    private static func fillBlack(_ buffer: CVPixelBuffer, isTenBit: Bool, fullRange: Bool) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<CVPixelBufferGetPlaneCount(buffer) {
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { continue }
            let size = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            if isTenBit {
                // 10-bit samples sit in the top bits of each 16-bit word.
                let value: UInt16 = plane == 0 ? (fullRange ? 0 : 64 << 6) : 512 << 6
                let words = base.bindMemory(to: UInt16.self, capacity: size / 2)
                for i in 0..<(size / 2) { words[i] = value }
            } else {
                memset(base, plane == 0 ? (fullRange ? 0 : 16) : 128, size)
            }
        }
    }

    /// The format description's parameter sets with start codes, in the order the record lists them.
    static func annexBParameterSets(_ description: CMFormatDescription, codec: VideoTranscodeCodec) -> [UInt8]? {
        var count = 0
        func parameterSet(at index: Int) -> (UnsafePointer<UInt8>, Int)? {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = codec == .hevc
                ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                    description, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
                : CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    description, parameterSetIndex: index, parameterSetPointerOut: &pointer,
                    parameterSetSizeOut: &size, parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            guard status == noErr, let pointer, size > 0 else { return nil }
            return (pointer, size)
        }
        guard let first = parameterSet(at: 0), count > 0 else { return nil }
        var out: [UInt8] = []
        for index in 0..<count {
            guard let (pointer, size) = index == 0 ? first : parameterSet(at: index) else { return nil }
            out += [0, 0, 0, 1]
            out += UnsafeBufferPointer(start: pointer, count: size)
        }
        return out
    }

    private static func makeOutputParameters(configuration: Configuration,
                                             record: [UInt8]) throws -> UnsafeMutablePointer<AVCodecParameters> {
        guard let params = avcodec_parameters_alloc() else {
            throw VideoTranscoderError.primingFailed(reason: "codec parameters allocation")
        }
        let padding = Int(AV_INPUT_BUFFER_PADDING_SIZE)
        guard let extradata = av_mallocz(record.count + padding)?.assumingMemoryBound(to: UInt8.self) else {
            var p: UnsafeMutablePointer<AVCodecParameters>? = params
            avcodec_parameters_free(&p)
            throw VideoTranscoderError.primingFailed(reason: "extradata allocation")
        }
        record.withUnsafeBufferPointer { extradata.update(from: $0.baseAddress!, count: record.count) }
        params.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        params.pointee.codec_id = configuration.codec == .hevc ? AV_CODEC_ID_HEVC : AV_CODEC_ID_H264
        params.pointee.width = configuration.width
        params.pointee.height = configuration.height
        params.pointee.format = (configuration.isTenBit ? AV_PIX_FMT_YUV420P10LE : AV_PIX_FMT_YUV420P).rawValue
        params.pointee.extradata = extradata
        params.pointee.extradata_size = Int32(record.count)
        params.pointee.color_primaries = configuration.colorPrimaries
        params.pointee.color_trc = configuration.colorTransfer
        params.pointee.color_space = configuration.colorMatrix
        params.pointee.color_range = configuration.fullRange ? AVCOL_RANGE_JPEG : AVCOL_RANGE_MPEG
        params.pointee.field_order = AV_FIELD_PROGRESSIVE
        params.pointee.video_delay = 0
        params.pointee.bit_rate = Int64(configuration.bitRate)
        switch configuration.codec {
        case .hevc:
            // general_profile_idc and general_level_idc, as the record states them.
            if record.count > 12 {
                params.pointee.profile = Int32(record[1] & 0x1F)
                params.pointee.level = Int32(record[12])
            }
        case .h264:
            if record.count > 3 {
                params.pointee.profile = Int32(record[1])
                params.pointee.level = Int32(record[3])
            }
        }
        return params
    }

    // MARK: - Capability

    private static let capabilityLock = NSLock()
    nonisolated(unsafe) private static var capabilityCache: [String: Bool] = [:]

    /// Whether this device opens a hardware encoder for the format. Opens one to find out, once per
    /// format in the process, because nothing short of that answers for a given size and bit depth.
    /// Whether the hardware encoder opens and primes this exact configuration, which is what
    /// `init(configuration:)` asks of it. The size-only probe below said yes to configurations the
    /// session then refused at priming (an HLG or PQ source with its metadata, a doubled field rate),
    /// and the load failed outright instead of keeping the source on its own route (AE#1217 review).
    /// Cached per configuration; the first ask of one costs a session and one primed frame.
    static func hardwareEncoderAccepts(_ configuration: Configuration) -> Bool {
        let key = String(describing: configuration)
        capabilityLock.lock()
        if let cached = capabilityCache[key] { capabilityLock.unlock(); return cached }
        capabilityLock.unlock()
        var accepted = false
        if let session = try? makeSession(configuration) {
            accepted = (try? primedConfigurationRecord(session: session, configuration: configuration)) != nil
            VTCompressionSessionInvalidate(session)
        }
        capabilityLock.lock()
        capabilityCache[key] = accepted
        capabilityLock.unlock()
        return accepted
    }

    static func hardwareEncoderAvailable(codec: VideoTranscodeCodec, width: Int32, height: Int32,
                                         isTenBit: Bool) -> Bool {
        let key = "\(codec.rawValue)-\(width)x\(height)-\(isTenBit)"
        capabilityLock.lock()
        if let cached = capabilityCache[key] { capabilityLock.unlock(); return cached }
        capabilityLock.unlock()
        let probe = Configuration(
            codec: codec, width: width, height: height, isTenBit: isTenBit, frameRate: 30,
            colorPrimaries: AVCOL_PRI_BT709, colorTransfer: AVCOL_TRC_BT709, colorMatrix: AVCOL_SPC_BT709,
            fullRange: false, masteringDisplay: nil, contentLightLevel: nil)
        var available = false
        if let session = try? makeSession(probe) {
            available = true
            VTCompressionSessionInvalidate(session)
        }
        capabilityLock.lock()
        capabilityCache[key] = available
        capabilityLock.unlock()
        return available
    }
}

extension VideoTranscoder.Configuration {
    /// The encode of `source`'s picture: its size, bit depth and colour, with the tags a decoder
    /// would assume filled in where the source left them unspecified, and its HDR10 static
    /// metadata. `frameRate` is the stream's; a source that declares interlace is deinterlaced
    /// to one frame a field, twice that.
    ///
    /// `deinterlace` is the host's (`LoadOptions.deinterlaceMode` / `deinterlaceFieldRate`): only the
    /// GPU deinterlacer at field rate doubles the rate, the software one runs at frame rate.
    init(codec: VideoTranscodeCodec, source: UnsafePointer<AVCodecParameters>, frameRate: Double?,
         deinterlace: DeinterlaceConfig = DeinterlaceConfig()) {
        let par = source.pointee
        let depth = av_pix_fmt_desc_get(AVPixelFormat(rawValue: par.format)).map { Int($0.pointee.comp.0.depth) } ?? 8
        let hd = par.height >= 720 || par.width >= 1280
        let transfer = par.color_trc == AVCOL_TRC_UNSPECIFIED ? AVCOL_TRC_BT709 : par.color_trc
        let hdr = transfer == AVCOL_TRC_SMPTE2084 || transfer == AVCOL_TRC_ARIB_STD_B67
        let primaries: AVColorPrimaries = par.color_primaries != AVCOL_PRI_UNSPECIFIED ? par.color_primaries
            : hdr ? AVCOL_PRI_BT2020 : hd ? AVCOL_PRI_BT709
            : par.height == 576 ? AVCOL_PRI_BT470BG : AVCOL_PRI_SMPTE170M
        let matrix: AVColorSpace = par.color_space != AVCOL_SPC_UNSPECIFIED && par.color_space != AVCOL_SPC_RGB
            ? par.color_space
            : hdr ? AVCOL_SPC_BT2020_NCL : hd ? AVCOL_SPC_BT709
            : par.height == 576 ? AVCOL_SPC_BT470BG : AVCOL_SPC_SMPTE170M
        let hdr10 = HDR10StaticMetadataSEI.declared(by: source).values
        let rate = frameRate.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 30
        self.init(
            codec: codec, width: par.width, height: par.height,
            // H.264 is the SDR rung, and its hardware encoder is 8-bit.
            isTenBit: codec == .hevc && (depth > 8 || hdr),
            frameRate: Self.declaresInterlace(source) && Self.deinterlaceMayDoubleRate(deinterlace) ? rate * 2 : rate,
            colorPrimaries: primaries, colorTransfer: transfer, colorMatrix: matrix,
            fullRange: par.color_range == AVCOL_RANGE_JPEG,
            masteringDisplay: hdr10.masteringDisplay, contentLightLevel: hdr10.contentLightLevel)
    }

    /// Whether the deinterlacer can put out one frame a field: the GPU one at field rate. The software
    /// fallback always runs at frame rate.
    static func deinterlaceMayDoubleRate(_ deinterlace: DeinterlaceConfig) -> Bool {
        deinterlace.mode == .auto && deinterlace.fieldRate == .field
    }

    static func declaresInterlace(_ source: UnsafePointer<AVCodecParameters>) -> Bool {
        switch source.pointee.field_order {
        case AV_FIELD_TT, AV_FIELD_BB, AV_FIELD_TB, AV_FIELD_BT: return true
        default: return false
        }
    }
}

/// Whether a frame's handler reported `kVTInvalidSessionErr` while its submit call was still running.
/// The handler may also run later on an encoder thread, so the window is guarded.
private final class InlineRefusal: @unchecked Sendable {
    private let lock = NSLock()
    private var open = false
    private var refused = false

    func begin() { lock.lock(); open = true; refused = false; lock.unlock() }

    /// True when the submit is still running, so the refusal is taken by `end()`.
    func noteIfInline() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if open { refused = true }
        return open
    }

    func end() -> Bool {
        lock.lock(); defer { lock.unlock() }
        open = false
        return refused
    }
}
