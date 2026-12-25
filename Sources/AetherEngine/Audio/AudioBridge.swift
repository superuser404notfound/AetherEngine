import Foundation
import AetherLibavcodec
import AetherLibavutil
import AetherLibswresample

/// Transcoding bridge for the HLS-fMP4 pipeline's audio sidecar. Decodes a source stream (TrueHD, DTS, DTS-HD MA,
/// Vorbis, PCM, MP2) to PCM, resamples, re-encodes in one of two modes, emits packets HLSSegmentProducer writes
/// alongside video in the same fMP4 fragments.
///
/// Motivation: AVPlayer's fMP4 path decodes AAC/AC3/EAC3 (incl. Atmos JOC)/FLAC/ALAC/MP3/Opus directly, but FFmpeg's
/// mp4 muxer can't always stream-copy EAC3 from MKV (the dec3 box needs pre-parsed extradata MKV CodecPrivate often
/// lacks -> avformat_write_header -22 EINVAL); TrueHD/DTS aren't legal in fMP4 per ISOBMFF+HLS spec. FLAC and EAC3
/// are legal and decode everywhere on Apple devices, so reroute through one.
///
/// Atmos object metadata survives neither mode (TrueHD-MAT objects interleaved in the source, FFmpeg's EAC3 encoder
/// produces no JOC, FLAC has no object channel concept). EAC3+JOC sources stay lossless via the stream-copy path
/// that bypasses this bridge; only non-stream-copyable sources enter here. TrueHD Atmos and DTS:X keep their objects
/// and heights only under `LoadOptions.objectAudioRendering`, in a build with the `TrueHDObjectAudio` /
/// `DTSXObjectAudio` traits (off by default), which routes them to `SpatialAudioBridge` instead.
///
/// Encoder choice. Public so LoadOptions / the host pass it through; default `.surroundCompat`, the one mode
/// that keeps surround on every sink.
///   - `.surroundCompat`: EAC3 128 kbps/channel (256 stereo, 768 5.1), AVPlayer -> HDMI bitstream tunnel. Lossy,
///     caps at 5.1 (a 7.1 source is downmixed, its back surrounds folded into the sides), but surround works on
///     every AVR and soundbar, including one behind legacy ARC (stereo LPCM or a Dolby bitstream only).
///   - `.lossless`: FLAC up to 7.1, AVPlayer -> LPCM HDMI route. Needs a multichannel-LPCM sink: an AVR over
///     HDMI, or an AVR or soundbar on eARC (a Sonos Arc there takes 6 channels, so lossless 5.1). A legacy-ARC
///     route downmixes to stereo. Not picked from the route: with Continuous Audio Connection on, tvOS reports
///     32 channels for every HDMI sink (AE#794).
public enum AudioBridgeMode: String, Sendable, CaseIterable {
    case surroundCompat
    case lossless
}

final class AudioBridge: @unchecked Sendable {

    // MARK: - Mode

    typealias Mode = AudioBridgeMode

    // MARK: - Encoder shape

    /// The encoder a mode opens for a given source. `.lossless` is FLAC unconditionally;
    /// `.surroundCompat` is EAC3 only where there is surround to carry.
    ///
    /// A mode is not an encoder. `.surroundCompat` exists so that multichannel survives a route that
    /// cannot take multichannel LPCM, and on a source of two channels or fewer it has nothing to carry:
    /// its EAC3 output is then lossy where the FLAC the same build already ships is lossless, and it is
    /// a Dolby bitstream on every route that can only pass one through rather than decode it. AE#395 is
    /// what that costs in the field: on an AirPlay 2 optical adapter the stream-copied AC3 5.1 of one
    /// MPEG-TS program played and the bridged EAC3 stereo from the same program was silent, so which
    /// track `av_find_best_stream` happened to pick decided whether the viewer heard anything.
    ///
    /// The input is the SOURCE's channel count, never the current output route. Route-dependent bridging
    /// was measured wrong in #34 (AVPlayer downmixes EAC3+JOC natively over A2DP) and removed; this is a
    /// static property of the source, so a route change cannot make it disagree with itself mid-session.
    ///
    /// AE#1120: where FLAC would be picked but cannot label the source's layout (`FLACChannelLabels`),
    /// the output is 24-bit PCM in the source's own layout instead, whose `chnl` box CoreMedia reads.
    /// A FLAC source is only here for that layout, so it is PCM in either mode: its stream copy already
    /// needed a sink that takes multichannel PCM, and E-AC-3 would trade lossless for a sink this track
    /// never asked for.
    ///
    /// A 7.1.4 or 9.1.6 PCM bed (`WidePCMLayout`, `.lossless`, no shaping) is PCM too: FLAC stops at 8,
    /// so it would fold away the heights the track exists to carry.
    static func bridgeEncoder(for mode: Mode, sourceChannels: Int32, flacCarriesLayout: Bool = true,
                              sourceIsFLAC: Bool = false, widePCM: Bool = false) -> AVCodecID {
        if widePCM && sourceChannels > 8 { return pcmOutputCodecID }
        let lossless = flacCarriesLayout ? AV_CODEC_ID_FLAC : pcmOutputCodecID
        if sourceIsFLAC && !flacCarriesLayout { return pcmOutputCodecID }
        switch mode {
        case .lossless:       return lossless
        case .surroundCompat: return sourceChannels > 2 ? AV_CODEC_ID_EAC3 : lossless
        }
    }

    /// AE#1120: the PCM the bridge delivers when FLAC cannot carry the layout. Packed by the bridge
    /// itself (`packPCM24`), so no libavcodec PCM encoder is needed (FFmpegBuild ships none); movenc
    /// writes it as `ipcm` with a `chnl` box naming each channel.
    static let pcmOutputCodecID = AV_CODEC_ID_PCM_S24LE

    /// HLS `CODECS` value for that PCM, the `ipcm` sample entry's four-character code.
    static let pcmHLSCodecs = "ipcm"


    /// The other encoder a build can carry, for the #165 cascade when the resolved one is absent.
    /// PCM is never missing (the bridge packs it itself), but its header can fail to write, and then
    /// FLAC is the fallback: the default layout, folded by swr, with every channel on a real speaker.
    static func alternateEncoder(to missing: AVCodecID) -> AVCodecID {
        missing == AV_CODEC_ID_EAC3 || missing == pcmOutputCodecID ? AV_CODEC_ID_FLAC : AV_CODEC_ID_EAC3
    }

    /// Channel ceiling per bridge encoder. EAC3 sits at 6 because FFmpeg's encoder caps there until the
    /// dependent-substream patch lands upstream (a 7.1 source is folded to 5.1); FLAC carries 7.1 whole,
    /// and 8 is also Apple's HDMI LPCM ceiling for a plain layout. PCM goes to `WidePCMLayout.maxChannels`
    /// (16), which only a wide PCM source reaches: tvOS carries 12 and 16 channel beds to the receiver as
    /// Dolby Atmos.
    ///
    /// Pure and named rather than inline, because docs/formats.md quotes both numbers and
    /// `DocumentedConstantsTests` pins them: a cap that moves without the sentence moving with it
    /// is a doc that lies in a paragraph that still reads perfectly.
    static func maxEncodedChannels(for encoder: AVCodecID) -> Int32 {
        encoder == AV_CODEC_ID_EAC3 ? 6 : encoder == pcmOutputCodecID ? WidePCMLayout.maxChannels : 8
    }

    /// EAC3 scales at 128 kbps per resolved channel (Dolby's transparent reference profile): 256
    /// kbps stereo, 768 kbps 5.1, and 1024 kbps if the cap above ever reaches 8. FLAC is VBR, so
    /// its rate is 0 (unlimited) rather than a number.
    static func encoderBitRate(for encoder: AVCodecID, channels: Int32) -> Int64 {
        encoder == AV_CODEC_ID_EAC3 ? Int64(channels) * 128_000 : 0
    }

    /// The sample rates an encoder in THIS build accepts, as libavcodec itself reports them. Empty means
    /// unconstrained (the codec advertises no list), which is the answer for FLAC.
    ///
    /// Asked of the codec rather than tabled here, because a table is a second source of truth that no
    /// FFmpeg bump updates: E-AC-3 is 32 / 44.1 / 48 kHz today and the encoder is where that would change.
    static func supportedSampleRates(for encoder: AVCodecID) -> [Int32] {
        guard let codec = avcodec_find_encoder(encoder) else { return [] }
        var configs: UnsafeRawPointer?
        var count: Int32 = 0
        let ret = avcodec_get_supported_config(nil, codec, AV_CODEC_CONFIG_SAMPLE_RATE, 0, &configs, &count)
        guard ret >= 0, let list = configs, count > 0 else { return [] }
        let rates = list.assumingMemoryBound(to: Int32.self)
        return (0..<Int(count)).map { rates[$0] }
    }

    /// #548: the rate the bridge encoder is OPENED at, which is not the source's. E-AC-3 exists at 32 /
    /// 44.1 / 48 kHz only, so a 96 kHz TrueHD track made `avcodec_open2` refuse the context and the whole
    /// session fell to silent video-only. The resampler sits between the decoder and the encoder on every
    /// bridged path and is configured from the encoder's rate anyway, so converting costs nothing that was
    /// not already being paid.
    ///
    /// Exact match first; above the list the HIGHEST supported rate (never invent bandwidth the source
    /// does not have, and 48 kHz carries more of a 96 kHz master than 44.1 does); below it the lowest, so
    /// an 8 kHz oddity still plays. An empty list is an unconstrained encoder (FLAC), which keeps the
    /// source rate and stays bit-perfect.
    static func encoderSampleRate(supported: [Int32], source: Int32) -> Int32 {
        // A source whose rate nobody resolved (TrueHD reports 0 pre-frame) asks for the same 48 kHz
        // default the bridge has always fallen back to, then goes through the rules like any other.
        let wanted: Int32 = source > 0 ? source : 48_000
        let usable = supported.filter { $0 > 0 }.sorted()
        guard !usable.isEmpty else { return wanted }
        if usable.contains(wanted) { return wanted }
        if let below = usable.last(where: { $0 < wanted }) { return below }
        return usable[0]
    }

    // MARK: - Errors

    enum AudioBridgeError: Error, CustomStringConvertible, LocalizedError {
        case decoderNotFound(codecID: UInt32)
        case decoderAllocFailed
        case decoderParametersFailed(code: Int32)
        case decoderOpenFailed(code: Int32)
        case encoderNotFound(codecID: AVCodecID)
        case encoderAllocFailed
        case encoderOpenFailed(code: Int32)
        case codecparAllocFailed
        case resamplerAllocFailed(code: Int32)
        case resamplerInitFailed(code: Int32)
        case sendPacketFailed(code: Int32)
        case sendFrameFailed(code: Int32)

        var description: String {
            switch self {
            case .decoderNotFound(let id):       return "AudioBridge: no FFmpeg decoder for source codec id \(id)"
            case .decoderAllocFailed:            return "AudioBridge: avcodec_alloc_context3 (decoder) failed"
            case .decoderParametersFailed(let c): return "AudioBridge: avcodec_parameters_to_context returned \(c)"
            case .decoderOpenFailed(let c):      return "AudioBridge: source decoder open failed (\(c))"
            case .encoderNotFound(let id):
                let name = avcodec_get_name(id).map { String(cString: $0) } ?? "id \(id.rawValue)"
                return "AudioBridge: bridge encoder \(name) not registered (FFmpeg build missing --enable-encoder=\(name)?)"
            case .encoderAllocFailed:            return "AudioBridge: avcodec_alloc_context3 (encoder) failed"
            case .encoderOpenFailed(let c):      return "AudioBridge: encoder open failed (\(c))"
            case .codecparAllocFailed:           return "AudioBridge: avcodec_parameters_alloc failed"
            case .resamplerAllocFailed(let c):   return "AudioBridge: swr_alloc_set_opts2 returned \(c)"
            case .resamplerInitFailed(let c):    return "AudioBridge: swr_init returned \(c)"
            case .sendPacketFailed(let c):       return "AudioBridge: avcodec_send_packet (decoder) returned \(c)"
            case .sendFrameFailed(let c):        return "AudioBridge: avcodec_send_frame (encoder) returned \(c)"
            }
        }

        var errorDescription: String? { description }
    }

    // MARK: - State

    private var decoderCtx: UnsafeMutablePointer<AVCodecContext>?
    private var encoderCtx: UnsafeMutablePointer<AVCodecContext>?
    private var swrCtx: OpaquePointer?
    /// The (sample_fmt, sample_rate, ch_layout) the swr context's INPUT side is currently configured for.
    /// Seeded at init from the decoder, then re-derived from each decoded frame in resampleAndPushIntoFIFO:
    /// libswresample reads raw extended_data per its configured input format, so the config MUST match the
    /// frame the decoder actually produced. The init seed is only a guess - dca/mlp leave sample_fmt
    /// unresolved at open unless avformat_find_stream_info pre-decoded a probe frame, and a bailed probe
    /// (live MPEG-TS) leaves it AV_SAMPLE_FMT_NONE -> the FLTP fallback. Reconfiguring from the frame keeps
    /// every codec/container correct (no S32P-XLL-misread-as-FLTP noise). Owns a layout copy: released in cleanup.
    private var swrInput = ResamplerInputParameters()
    private var swrReconfigureFailures = 0
    /// FIFO buffering resampled PCM until >= encoderCtx.frame_size samples. FLAC's wrapper has
    /// AV_CODEC_CAP_SMALL_LAST_FRAME but not VARIABLE_FRAME_SIZE, so non-final frames must hit frame_size exactly
    /// (~4608 @48kHz); EAC3 decodes 1536 samples/packet, so without the FIFO we'd hit -22 EINVAL on the first send.
    private var fifo: OpaquePointer?

    /// Serializes the public mutators (feed/flush/startSegment/noteTimelineJump/close) against each
    /// other. On a producer restart whose old pump did not exit within the 5s budget (slow/remote
    /// source), the abandoned pump can still be inside feed() while the restart thread calls
    /// startSegment() on this otherwise lock-free bridge; concurrent libswresample/libavcodec calls on
    /// the same contexts are a data race. Uncontended in the normal single-pump case. Mirrors
    /// AudioDecoder.stateLock. Diagnostic reads (fifoSampleCount/liveBytes) never touch a context: they read
    /// a snapshot published under `opLock` (audit DEC-104, Vpipeline-101), because feed() and startSegment()
    /// free and replace `swrCtx` / `encoderCtx` mid-session and the lifecycle only forecloses that for cleanup().
    private let opLock = NSLock()

    /// The figures `liveBytes` and `fifoSampleCount` report, written at the end of every operation that
    /// can change them while `opLock` is held. Its own lock, so a 1 Hz reader neither waits on a long
    /// feed() nor sees a torn struct.
    private let liveBytesLock = NSLock()
    private var publishedLiveBytes = LiveBytes(fifoSamples: 0, fifoBytes: 0, swrDelaySamples: 0, swrDelayBytes: 0)

    /// PCM intermediate format end-to-end (resampler -> FIFO -> encoder). S16 for lossy sources (EAC3/AC3);
    /// S32 @ bits_per_raw_sample=24 for lossless sources (TrueHD, DTS-HD MA, FLAC, ALAC, raw 24/32-bit PCM) so
    /// FLAC output stays bit-perfect (S16 would dither away the bottom 8 bits, audible in quiet passages).
    private var pcmSampleFmt: AVSampleFormat = AV_SAMPLE_FMT_FLTP

    /// AE#923. While shaping is active the resampler writes interleaved Float32 (`swrOutFmt`) into
    /// `AudioShapingGraph`, which ends in the encoder's own format: a fold or a lift resampled
    /// straight into S16/S32 would be clipped inside libswresample before the limiter ever saw it.
    private let shaping: AudioShaping
    private var shapingStage: AudioShapingStage?
    private var swrOutFmt: AVSampleFormat = AV_SAMPLE_FMT_FLTP
    /// Width of what the resampler writes: the encoder's, or the source's bed while it goes binaural.
    private var swrOutChannels: Int32 = 0
    private var pcmBytesPerSample: Int32 = 4
    private var pcmBitsPerRawSample: Int32 = 32

    /// The encoder this bridge actually opened, resolved from the mode AND the source's channel count.
    /// The route reads it for the master playlist's CODECS attribute and the pipeline label, and
    /// `rebuildEncoder(afterEOFDrain:)` reopens exactly this one: re-deriving from the mode a second time
    /// would name EAC3 for a stereo source the bridge encoded as FLAC. Assigned once during init, before
    /// the encoder context exists.
    private(set) var outputCodecID: AVCodecID = AV_CODEC_ID_NONE

    /// AVCodecParameters for the encoder output stream; caller hands to HLSSegmentProducer.AudioConfig.codecpar.
    /// Owned by the bridge, freed in close().
    private(set) var encoderCodecpar: UnsafeMutablePointer<AVCodecParameters>?

    /// Output stream time base (1 / sample_rate). Caller passes as StreamConfig.timeBase.
    private(set) var encoderTimeBase: AVRational = AVRational(num: 1, den: 1)

    private let srcTimeBase: AVRational
    private let mode: Mode
    /// Reusable single-thread scratch objects (guarded by `opLock`) to avoid per-packet/per-frame
    /// AVFrame and resample plane heap allocations on the audio bridge hot path. Freed in `cleanup()`.
    private var scratchSrcFrame: UnsafeMutablePointer<AVFrame>?
    private var scratchResamplePlanes: [UnsafeMutablePointer<UInt8>] = []
    private var scratchResampleCapacityBytes: Int = 0
    private var scratchOutPtrs: [UnsafeMutablePointer<UInt8>?] = []
    private var scratchEncFrame: UnsafeMutablePointer<AVFrame>?

    /// Encoder PTS counter in encoder time base, incremented by nb_samples/frame. FLAC demands monotonically
    /// increasing PTS in 1/sample_rate units.
    private var nextEncoderPTS: Int64 = 0

    /// Consumed on the next decoded frame: rebases nextEncoderPTS off that frame's packet source-TB pts so the
    /// audio PTS tracks the source. Without it the counter drifts vs video across fragments because the FIFO
    /// retains a partial frame at each segment boundary. Armed at INIT (not just by startSegment): the packets
    /// reaching feed() are already gate-shifted onto the output timeline, so the first session must track them
    /// too. Before #99 only producer restarts armed it; an ANCHORED initial load (resume into the file) then
    /// emitted audio from 0 while video carried the anchor's source PTS, every fragment held tracks the whole
    /// resume offset apart, and AVPlayer silently discarded everything (loadedTimeRanges never populated).
    private var rebaseFromNextSourcePTS: Bool = true

    /// AE#1208: on VOD the counter above follows the source only at a rebase, so a gap in the source
    /// audio (a damaged Matroska stretch, packets the decoder rejected) put every later frame that much
    /// ahead of the picture until the next seek. With this on, `feed` fills a gap of
    /// `HLSSegmentProducer.audioHoleThresholdSeconds` or more with silence in the bridge's own codec.
    /// A PTS jump alone would not do: the fMP4 muxer would give the frame before it the whole gap as
    /// its duration, the failure `fillAudioHole` exists for. Off for live, like the stream-copy fill.
    private var fillsSourceGaps = false

    /// Where the consumed source stands: a packet time plus the samples pushed since, counted at the
    /// rate they were decoded at. It follows the packets, never the encoder counter, so a
    /// `noteTimelineJump` offset on a sequential session does not read as a gap.
    struct SourcePosition {
        var pts: Int64
        var samples: Int64 = 0
        var rate: Int32

        func expected(in timeBase: AVRational) -> Int64 {
            guard samples > 0, rate > 0 else { return pts }
            return pts &+ av_rescale_q(samples, AVRational(num: 1, den: rate), timeBase)
        }

        mutating func advance(samples count: Int32, rate newRate: Int32, timeBase: AVRational) {
            guard count > 0, newRate > 0 else { return }
            if newRate != rate {
                // Fold what was counted at the old rate in, so a rate change keeps the position.
                pts = expected(in: timeBase)
                samples = 0
                rate = newRate
            }
            samples += Int64(count)
        }
    }

    /// Since the last rebase or fill: the consumed audio against the packets' times.
    private var consumedSource: SourcePosition?
    /// Since the last packet that decoded: tells a jump between two packets from timestamps that drift
    /// slowly against the sample count, which must not turn into a quarter second of silence every
    /// twenty minutes.
    private var lastPacketSource: SourcePosition?

    /// AE#1268: packets that went into the decoder and gave no audio, counted since the last packet
    /// whose audio reached the FIFO (rejected, skipped like TrueHD's "Stream parameters not seen", or
    /// dropped before the FIFO). Only behind such packets does a short jump count as lost audio;
    /// without them it is timestamp jitter.
    private var silentPacketsSinceDecode = 0
    /// Short decoder skips filled so far, for the log's running total.
    private var decoderSkipFills = 0
    private var decoderSkipFilledSeconds = 0.0

    /// AE#1268: the smallest decoder skip the bridge fills. Matroska stores times to the millisecond,
    /// so a TrueHD track (1/1200 s units) steps 0, 1 or 2 ms between packets; the skips reported
    /// were 11 to 103 ms.
    static let decoderSkipMinimumSeconds = 0.005

    /// The longest gap the bridge fills. The whole fill passes through the FIFO and comes back from one
    /// `feed`, so it stays far below the stream-copy cap (`AudioTailPadding.maxFillSeconds`, ten
    /// minutes): 30 s of 8-channel 24-bit PCM is 35 MB. The longest damaged stretch measured was 7.3 s.
    /// A longer one is left unfilled, as a jump past the stream-copy cap is.
    static let maxGapFillSeconds = 30.0

    /// A stretch the bridge filled with silence, in seconds of the timeline the packets carry.
    struct FilledGap: Equatable, Sendable {
        let from: Double
        let to: Double
    }

    private var filledGaps: [FilledGap] = []

    /// Latched by flush(): avcodec_send_frame(enc, nil) leaves the encoder in a terminal draining state that
    /// avcodec_flush_buffers cannot clear (ac3/flac lack AV_CODEC_CAP_ENCODER_FLUSH). startSegment() rebuilds
    /// the encoder context on every restart, so a producer restart into a finished session (seek after EOF)
    /// gets a working bridge again (#99 failure mode B: it otherwise emitted zero packets forever and the
    /// restarted muxer died on the unparsed dec3 box, "Cannot write moov atom before EAC3 packets parsed").
    private var drainedAtEOF = false

    private static let avNoPTS: Int64 = -0x7FFFFFFFFFFFFFFF - 1

    // MARK: - Lifecycle

    /// Opens source decoder + bridge encoder (eagerly, so encoderCodecpar is ready for muxer init). The encoder
    /// comes from `bridgeEncoder(for:sourceChannels:)`, so it is settled only after the decoder is open and the
    /// source's channel count is resolved: EAC3 128 kbps/ch, max 6 ch, FLTP for a surround source in
    /// `.surroundCompat`, FLAC max 8 ch, S16 (lossy src) or S32@24 (lossless src) otherwise. `forcedEncoder`
    /// overrides that resolution and exists for the route's #165 cascade, which retries the other encoder when
    /// the resolved one is absent from the build. Incomplete source codecpar (TrueHD sometimes reports
    /// sample_rate=0 pre-frame) falls back to 48 kHz stereo, which the resampler reconfigures on the first
    /// decoded frame if it differs.
    ///
    /// The encoder opens at `encoderSampleRate(supported:source:)`, not at the source's rate: E-AC-3 has no
    /// rate above 48 kHz, so a 96 kHz source used to fail `avcodec_open2` and take the session to silent
    /// video-only (#548). swr converts into it either way.
    init(
        srcCodecpar: UnsafeMutablePointer<AVCodecParameters>,
        srcTimeBase: AVRational,
        mode: Mode = .surroundCompat,
        forcedEncoder: AVCodecID? = nil,
        shaping: AudioShaping = AudioShaping()
    ) throws {
        self.srcTimeBase = srcTimeBase
        self.mode = mode
        // Binaural alone leaves a mono or stereo source as it is (no stage, no limiter).
        self.shaping = shaping.isActive(forSourceChannels: srcCodecpar.pointee.ch_layout.nb_channels)
            ? shaping.clamped : AudioShaping()

        // 1. Source decoder
        let srcCodecID = srcCodecpar.pointee.codec_id
        decoderPacketThreshold = Self.decoderSilencePacketThreshold(for: srcCodecID)

        // PCM intermediate format follows the ENCODER (resolved below, after the channel count): EAC3 needs
        // FLTP; FLAC takes S16 (lossy src) or S32@24 (lossless src).
        let isLosslessSource: Bool
        switch srcCodecID {
        case AV_CODEC_ID_TRUEHD,
             AV_CODEC_ID_MLP,
             AV_CODEC_ID_DTS,
             AV_CODEC_ID_FLAC,
             AV_CODEC_ID_ALAC,
             AV_CODEC_ID_PCM_S24LE,
             AV_CODEC_ID_PCM_S24BE,
             AV_CODEC_ID_PCM_S32LE,
             AV_CODEC_ID_PCM_S32BE:
            isLosslessSource = true
        default:
            isLosslessSource = false
        }
        guard let srcCodec = avcodec_find_decoder(srcCodecID) else {
            throw AudioBridgeError.decoderNotFound(codecID: srcCodecID.rawValue)
        }
        guard let dec = avcodec_alloc_context3(srcCodec) else {
            throw AudioBridgeError.decoderAllocFailed
        }
        decoderCtx = dec
        let copyRet = avcodec_parameters_to_context(dec, srcCodecpar)
        guard copyRet >= 0 else {
            cleanup()
            throw AudioBridgeError.decoderParametersFailed(code: copyRet)
        }
        // DTS-HD MA / HRA carry a lossless XLL extension on top of the mandatory DTS core. Decode the FULL
        // stream: for DTS-HD MA the dca decoder reconstructs the lossless XLL (S32P), which .lossless mode
        // re-encodes bit-perfectly to FLAC; .surroundCompat re-encodes lossy EAC3 either way. An earlier #64
        // fix routed DTS through the dca_core bitstream filter to strip every packet to its lossy core, but
        // that (a) discarded lossless XLL for streams that decode fine (#66) and (b) on a stripped standalone
        // core the decoder takes the FLOAT path (FLTP), mismatching the S32P input swr is seeded with from the
        // probe -> garbled audio. The full path is correct; the only genuine failures are XLL frames that
        // residual-code channels without a usable core ("Residual encoded channels are present without core",
        // EINVAL -22), which feed() skips per-packet instead of failing the whole feed (#64).
        let openRet = AudioDecoderOptions.open(dec, srcCodec)
        guard openRet >= 0 else {
            cleanup()
            throw AudioBridgeError.decoderOpenFailed(code: openRet)
        }

        // 2. Source shape. The encoder cannot be chosen before this: `.surroundCompat` resolves to EAC3 only
        // for a source that HAS surround to carry, and the channel count is not final until the decoder is open.
        let sourceSampleRate: Int32 = srcCodecpar.pointee.sample_rate > 0
            ? srcCodecpar.pointee.sample_rate
            : 48000

        // Channel count in order: (1) srcCodecpar.ch_layout (demuxer from container header, most sources);
        // (2) dec.ch_layout after avcodec_open2 (some codecs propagate a default at init); (3) stereo fallback
        // with a loud log. Matroska doesn't reliably populate Channels for TrueHD/MLP (layout is in the bitstream,
        // container header optional); when both come back 0 the bridge defaults stereo and downmixes the real
        // 5.1/7.1, which the WARNING logs as a repro (proper fix: peek the first packet before opening the encoder).
        let containerChannels = srcCodecpar.pointee.ch_layout.nb_channels
        let decoderChannels = dec.pointee.ch_layout.nb_channels
        // A 7.1.4 or 9.1.6 PCM bed keeps its width (`WidePCMLayout`), shaped or not. Only a channel cap or
        // binaural folds it, from 7.1 as before.
        let wideVerdict = containerChannels > 0
            ? WidePCMLayout.verdict(codecID: srcCodecID, layout: &srcCodecpar.pointee.ch_layout, mode: mode)
            : WidePCMLayout.verdict(codecID: srcCodecID, layout: &dec.pointee.ch_layout, mode: mode)
        let carriedBed: SpatialSpeakerLayout?
        if case .carried(let bed) = wideVerdict { carriedBed = bed } else { carriedBed = nil }
        let carriesWide = carriedBed.map {
            WidePCMLayout.keepsWidth(under: self.shaping, sourceChannels: Int32($0.channelCount))
        } ?? false
        let resolvedChannels: Int32
        let resolvedSource: String
        if containerChannels > 0 && containerChannels <= 8 {
            resolvedChannels = containerChannels
            resolvedSource = "container"
        } else if carriesWide {
            resolvedChannels = containerChannels > 0 ? containerChannels : decoderChannels
            resolvedSource = containerChannels > 0 ? "container, wide PCM" : "decoder, wide PCM"
        } else if carriedBed != nil {
            resolvedChannels = 8
            resolvedSource = "wide PCM folded to 7.1 for the channel cap"
        } else if decoderChannels > 0 && decoderChannels <= 8 {
            resolvedChannels = decoderChannels
            resolvedSource = "decoder"
        } else {
            resolvedChannels = 2
            resolvedSource = "fallback (stereo)"
            if case .refused(let reason) = wideVerdict {
                EngineLog.emit(
                    "[AudioBridge] \(max(containerChannels, decoderChannels))-channel source cannot keep its width: "
                    + "\(reason). It plays as stereo.",
                    category: .session
                )
            }
            EngineLog.emit(
                "[AudioBridge] WARNING: source channel layout unresolved at bridge init "
                + "(container=\(containerChannels), decoder=\(decoderChannels)); "
                + "defaulting to stereo. Surround / Atmos sources will be downmixed. "
                + "Codec: \(srcCodecID.rawValue). Need to peek first packet to fix.",
                category: .session
            )
        }
        // 3. Bridge encoder, resolved from the mode AND the source: EAC3 128 kbps/ch max 6 for surround in
        // `.surroundCompat`, FLAC VBR max 8 otherwise. bit_rate is set below once the channel count is capped
        // (EAC3 scales 128 kbps x nChannels per DrHurt on AetherEngine#4: 256 stereo, 768 5.1, and scales
        // further if the cap is bumped per Nomis101's PR 21668). FLAC = 0 (VBR).
        // AE#923: a channel cap decides the encoder like a source of that many channels would, so a
        // 5.1 source capped to stereo is FLAC, not stereo E-AC-3.
        let shapedChannels = self.shaping.isActive
            ? self.shaping.outputChannels(forSource: resolvedChannels) : resolvedChannels
        // AE#1120: the layout the source states, the container's unless it only knows a count. Shaping
        // writes a layout of its own, so FLAC labels a shaped output whatever the source was.
        var sourceLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&sourceLayout) }
        if containerChannels > 0, srcCodecpar.pointee.ch_layout.order != AV_CHANNEL_ORDER_UNSPEC {
            _ = av_channel_layout_copy(&sourceLayout, &srcCodecpar.pointee.ch_layout)
        } else {
            _ = av_channel_layout_copy(&sourceLayout, &dec.pointee.ch_layout)
        }
        let flacCarriesLayout = self.shaping.isActive || FLACChannelLabels.carries(&sourceLayout)
        let encoderCodecID = forcedEncoder
            ?? Self.bridgeEncoder(for: mode, sourceChannels: shapedChannels, flacCarriesLayout: flacCarriesLayout,
                                  sourceIsFLAC: srcCodecID == AV_CODEC_ID_FLAC, widePCM: carriesWide)
        outputCodecID = encoderCodecID
        let packsPCM = encoderCodecID == Self.pcmOutputCodecID
        if encoderCodecID == AV_CODEC_ID_EAC3 {
            pcmSampleFmt = AV_SAMPLE_FMT_FLTP
            pcmBytesPerSample = 4
            pcmBitsPerRawSample = 32
        } else if isLosslessSource || packsPCM {
            pcmSampleFmt = AV_SAMPLE_FMT_S32
            pcmBytesPerSample = 4
            pcmBitsPerRawSample = 24
        } else {
            pcmSampleFmt = AV_SAMPLE_FMT_S16
            pcmBytesPerSample = 2
            pcmBitsPerRawSample = 16
        }
        // PCM has no encoder to open: its context only holds the output's rate, format and layout, which
        // the resampler, the FIFO and the packing read from it like they read a real encoder's.
        let encCodec: UnsafePointer<AVCodec>?
        if packsPCM {
            encCodec = nil
        } else {
            guard let found = avcodec_find_encoder(encoderCodecID) else {
                cleanup()
                throw AudioBridgeError.encoderNotFound(codecID: encoderCodecID)
            }
            encCodec = found
        }
        guard let enc = avcodec_alloc_context3(encCodec) else {
            cleanup()
            throw AudioBridgeError.encoderAllocFailed
        }
        encoderCtx = enc

        // The rate the ENCODER accepts, which is not necessarily the source's (#548). swr already converts
        // into the encoder's format on every bridged packet, so a rate change is free here and refusing the
        // session was not: E-AC-3 stops at 48 kHz and a 96 kHz TrueHD track used to fall to video-only.
        // A wide bed leaves at 48 kHz, the rate of the engine's own rendered bed and the only one measured
        // reaching a receiver as Atmos. A 96 or 192 kHz render would be a 12 or 16 channel format nobody tried.
        let sampleRate = Self.encoderSampleRate(
            supported: packsPCM && carriesWide ? [WidePCMLayout.sampleRate] : Self.supportedSampleRates(for: encoderCodecID),
            source: sourceSampleRate
        )

        // Cap to encoder max (EAC3 5.1, FLAC 7.1). Above-cap downmix happens automatically inside swr_convert
        // when source layout exceeds the encoder's; the resampler picks Apple-compatible ordering.
        let nChannels: Int32 = min(shapedChannels, Self.maxEncodedChannels(for: encoderCodecID))
        let encoderName = avcodec_get_name(encoderCodecID).map { String(cString: $0) } ?? "?"
        let logBitRate: String = encoderCodecID == AV_CODEC_ID_EAC3
            ? "\(Int64(nChannels) * 128) kbps"
            : packsPCM ? "\(Int64(nChannels) * 24 * Int64(sampleRate) / 1000) kbps (PCM, "
                + (nChannels > 8 ? "wider than FLAC carries)" : "the layout FLAC cannot label)") : "VBR"
        EngineLog.emit(
            "[AudioBridge] init: mode=\(mode.rawValue) encoder=\(encoderName)"
            + (forcedEncoder != nil ? " (forced)" : "")
            + " srcCodec=\(srcCodecID.rawValue) sampleRate=\(sampleRate)"
            + (sampleRate != sourceSampleRate ? " (resampled from \(sourceSampleRate), encoder has no such rate)" : "")
            + " "
            + "sourceChannels=\(resolvedChannels) "
            + "encoderChannels=\(nChannels) bitRate=\(logBitRate) "
            + "(source=\(resolvedSource), container=\(containerChannels), decoder=\(decoderChannels))"
            + (self.shaping.isActive ? " AE#923 shaping \(self.shaping.summary)" : ""),
            category: .session
        )

        enc.pointee.sample_rate = sampleRate
        enc.pointee.sample_fmt = pcmSampleFmt
        enc.pointee.bits_per_raw_sample = pcmBitsPerRawSample
        // EAC3 per-channel bitrate 128 kbps (Dolby reference transparent profile); FLAC stays 0 = unlimited VBR.
        let resolvedBitRate = Self.encoderBitRate(for: encoderCodecID, channels: nChannels)
        enc.pointee.bit_rate = resolvedBitRate
        enc.pointee.time_base = AVRational(num: 1, den: sampleRate)
        // The encoders take the default layout for their count and swr folds the source into it. PCM
        // keeps the source's own layout, since that is why it was picked. 7.1(wide) folded into 7.1 would
        // mix its front-of-centre pair into the fronts.
        var encLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&encLayout) }
        if packsPCM, let bed = carriedBed, nChannels == Int32(bed.channelCount) {
            // The bed's own order, the format the rendered bed leaves in and was measured in.
            WidePCMLayout.outputLayout(for: bed, into: &encLayout)
        } else if packsPCM, sourceLayout.nb_channels == nChannels, sourceLayout.order != AV_CHANNEL_ORDER_UNSPEC {
            _ = av_channel_layout_copy(&encLayout, &sourceLayout)
        } else {
            av_channel_layout_default(&encLayout, nChannels)
        }
        let layoutCopyRet = av_channel_layout_copy(&enc.pointee.ch_layout, &encLayout)
        if layoutCopyRet < 0 {
            cleanup()
            throw AudioBridgeError.encoderOpenFailed(code: layoutCopyRet)
        }
        if packsPCM {
            enc.pointee.codec_type = AVMEDIA_TYPE_AUDIO
            enc.pointee.codec_id = encoderCodecID
            enc.pointee.frame_size = Int32(PCMBedPacker.framesPerPacket)
            enc.pointee.bit_rate = Int64(nChannels) * Int64(PCMBedPacker.bytesPerSample * 8) * Int64(sampleRate)
        } else {
            let encOpenRet = avcodec_open2(enc, encCodec, nil)
            guard encOpenRet >= 0 else {
                cleanup()
                throw AudioBridgeError.encoderOpenFailed(code: encOpenRet)
            }
        }
        encoderTimeBase = AVRational(num: 1, den: sampleRate)

        // 4. Codecpar describing the encoder output for the muxer.
        guard let cp = avcodec_parameters_alloc() else {
            cleanup()
            throw AudioBridgeError.codecparAllocFailed
        }
        encoderCodecpar = cp
        let fillRet = avcodec_parameters_from_context(cp, enc)
        if fillRet < 0 {
            cleanup()
            throw AudioBridgeError.encoderOpenFailed(code: fillRet)
        }
        if packsPCM {
            cp.pointee.bits_per_coded_sample = Int32(PCMBedPacker.bytesPerSample * 8)
            cp.pointee.bits_per_raw_sample = Int32(PCMBedPacker.bytesPerSample * 8)
            cp.pointee.block_align = nChannels * Int32(PCMBedPacker.bytesPerSample)
        }

        // 5. Resampler input format: seed from the decoder ctx if avformat_find_stream_info already resolved it
        //    (most VOD sources - the probe decoded a frame and wrote the real sample_fmt back into codecpar),
        //    else fall back to FLTP + codecpar rate for codecs that defer until the first frame (TrueHD) or a
        //    bailed probe. This is only a seed: resampleAndPushIntoFIFO re-derives the input config from each
        //    decoded frame, so a wrong seed self-corrects on the first frame.
        let inFmtRaw = dec.pointee.sample_fmt.rawValue
        let inFmt = inFmtRaw >= 0 ? dec.pointee.sample_fmt : AV_SAMPLE_FMT_FLTP
        let inRate = dec.pointee.sample_rate > 0 ? dec.pointee.sample_rate : sourceSampleRate
        var inLayout = AVChannelLayout()
        if dec.pointee.ch_layout.nb_channels > 0 {
            av_channel_layout_copy(&inLayout, &dec.pointee.ch_layout)
        } else {
            av_channel_layout_default(&inLayout, nChannels)
        }
        // copy() allocates a channel map for custom-order layouts; uninit the stack struct or that map leaks per session.
        defer { av_channel_layout_uninit(&inLayout) }

        // Remember the input config so resampleAndPushIntoFIFO knows when a decoded frame diverges from it.
        swrInput.adopt(layout: &inLayout, format: inFmt, rate: inRate)

        if self.shaping.isActive {
            let stage = AudioShapingStage(shaping: self.shaping, outputFormat: pcmSampleFmt)
            shapingStage = stage
            if !stage.configure(sampleRate: sampleRate, outputLayout: &enc.pointee.ch_layout,
                                sourceLayout: &inLayout, emit: nil) {
                EngineLog.emit("[AudioBridge] AE#923 filter graph unavailable; the remix applies, the dynamics do not",
                               category: .session)
            }
        }
        swrOutFmt = shapingStage?.hasGraph == true ? AV_SAMPLE_FMT_FLT : pcmSampleFmt
        var swrOutLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&swrOutLayout) }
        if let stage = shapingStage {
            stage.resamplerLayout(source: &inLayout, output: &enc.pointee.ch_layout, into: &swrOutLayout)
        } else {
            av_channel_layout_copy(&swrOutLayout, &enc.pointee.ch_layout)
        }
        swrOutChannels = swrOutLayout.nb_channels
        let swrRet = swr_alloc_set_opts2(
            &swrCtx,
            &swrOutLayout,
            swrOutFmt,
            sampleRate,
            &inLayout,
            inFmt,
            inRate,
            0,
            nil
        )
        guard swrRet >= 0, let swrAllocated = swrCtx else {
            cleanup()
            throw AudioBridgeError.resamplerAllocFailed(code: swrRet)
        }
        AudioShapingMatrix.applyFold(stage: shapingStage, to: swrAllocated, input: &inLayout, output: &swrOutLayout,
                                     outputFormat: swrOutFmt)
        let initRet = swr_init(swrCtx)
        guard initRet >= 0 else {
            cleanup()
            throw AudioBridgeError.resamplerInitFailed(code: initRet)
        }

        // 6. Audio FIFO: ~1s of PCM (FFmpeg grows on demand), chunks resampler output into encoder-sized frames.
        guard let fifoPtr = av_audio_fifo_alloc(
            pcmSampleFmt,
            nChannels,
            sampleRate
        ) else {
            cleanup()
            throw AudioBridgeError.encoderAllocFailed
        }
        fifo = fifoPtr
    }

    deinit {
        cleanup()
    }

    func close() {
        opLock.lock()
        defer { opLock.unlock() }
        cleanup()
        publishLiveBytes()
    }

    /// FIFO depth in samples/channel, for the engine memory probe. Steady-state below frame_size (~4608 @48kHz);
    /// a growing value means the encoder isn't keeping up with the resampler.
    var fifoSampleCount: Int { liveBytes.fifoSamples }

    /// Cumulative bytes of encoded audio the bridge has emitted this session (sum of every output packet's size).
    /// Monotonic across producer restarts and encoder rebuilds; the telemetry sampler diffs it into a live output
    /// bitrate (FLAC is lossless VBR, so a measured rate is the only honest reading). Written only under `opLock`
    /// on the pump thread; read lock-free for diagnostics, mirroring `liveBytes`.
    private(set) var outputBytesLifetime: Int64 = 0

    /// AE#396: what the bridge has actually done with what it was handed.
    ///
    /// Every step between a source packet and an encoded frame can fail per packet, and each of those
    /// arms ends in a `return` or in a loop that stops on a negative code: a packet the decoder
    /// rejects, a decoder that answers nothing, a resample that converts to zero samples, an encoder
    /// that keeps its output. Per packet that is the right behaviour, one bad frame must not end a
    /// session. In aggregate it is the worst failure this class has, because a bridge that emits
    /// NOTHING for a whole first segment surfaces as movenc's -22: the mp4 muxer is asked for an
    /// AC-3/E-AC-3 sample entry it can only build from a packet that was never written, the cut
    /// fails, the revive re-reads the same bytes twice more, and the session ends on "Source audio
    /// cannot be muxed". Neither that sentence nor any line before it mentions audio decoding, so the
    /// only subsystem that is definitely innocent is the one everybody reads about.
    ///
    /// These counters exist to name the arm. Written under `opLock` on the pump thread, read
    /// lock-free for diagnostics, exactly like `outputBytesLifetime`.
    struct FeedStats: Sendable, Equatable {
        var packetsFed = 0
        /// Source packets `avcodec_send_packet` rejected and `feed` skipped (`invalidData`, `einval`).
        var packetsRejected = 0
        var framesDecoded = 0
        /// `avcodec_receive_frame` answers that were neither a frame nor EAGAIN/EOF.
        var decodeErrors = 0
        var lastDecodeErrorCode: Int32 = 0
        /// Decoded frames that never reached the FIFO: no samples, a null plane, or a resample that
        /// produced nothing.
        var framesDroppedBeforeFIFO = 0
        var samplesEnqueued: Int64 = 0
        /// Source packets fed since the FIFO last accepted a sample, reset by every accepted write.
        /// The decoder arm of `silenceIsStructural` is counted on this rather than on `packetsFed`,
        /// so a decoder that answers for a while and then stops is the same shape as one that never
        /// answered at all, and neither has to be told apart from a bridge that is merely young.
        var packetsFedSinceLastEnqueue = 0
        var packetsEmitted = 0
        /// `avcodec_receive_packet` answers that were neither a packet nor EAGAIN/EOF.
        var encodeErrors = 0
        var lastEncodeErrorCode: Int32 = 0

        /// Fed real source, answered with nothing at all.
        var isSilent: Bool { packetsFed > 0 && packetsEmitted == 0 }

        /// The DECODER is the arm that failed, which no rebuild can change: a producer restart opens a
        /// fresh encoder (#99 failure mode B) but hands the same decoder the same bytes. That is the
        /// line between a muxer revive that can heal and three attempts that read identically.
        var decodedNothing: Bool { packetsFed > 0 && framesDecoded == 0 }

        var summary: String {
            var parts = ["fed=\(packetsFed)", "decoded=\(framesDecoded)",
                         "enqueued=\(samplesEnqueued)", "emitted=\(packetsEmitted)"]
            if packetsRejected > 0 { parts.append("rejected=\(packetsRejected)") }
            if framesDroppedBeforeFIFO > 0 {
                parts.append("droppedBeforeFIFO=\(framesDroppedBeforeFIFO)")
            }
            if decodeErrors > 0 {
                parts.append("decodeErrors=\(decodeErrors)")
                parts.append("lastDecodeError=\(FFmpegErr.text(for: lastDecodeErrorCode))")
            } else if packetsRejected > 0, lastDecodeErrorCode != 0 {
                parts.append("lastDecodeError=\(FFmpegErr.text(for: lastDecodeErrorCode))")
            }
            if encodeErrors > 0 {
                parts.append("encodeErrors=\(encodeErrors)")
                parts.append("lastEncodeError=\(FFmpegErr.text(for: lastEncodeErrorCode))")
            }
            return parts.joined(separator: " ")
        }
    }

    private var stats = FeedStats()

    /// Snapshot for the producer and the engine. The pump thread is the only writer, and both readers
    /// run on it (the deferred-cut log site and the pump-finished handler).
    var feedStats: FeedStats { stats }

    /// One-shot: a bridge that stays silent for an hour costs one line, not one per packet.
    private(set) var silentFeedReported = false

    /// AE#641: called once, on the pump thread, when the silence is structural AND the decoder is the
    /// arm that failed (`decodedNothing`). A live session has no muxer death to learn it from: a FLAC
    /// sample entry is built from the encoder's extradata, so segments keep being cut with an audio
    /// track that never carries a sample, and AVPlayer shows the first picture and waits on the audio
    /// forever. Set before the producer starts feeding.
    var onDecoderProducedNothing: (@Sendable (FeedStats) -> Void)?

    /// AE#474: the DECODER arm's unit, and only its unit. Source went in and the FIFO got nothing
    /// back, so there is no sample count to bound anything with and packets are all there is.
    private static let silentFeedPacketThreshold = 64

    /// AE#786: a packet is not the same length of source on every codec, and the decoder arm has to
    /// outlast the longest a healthy decoder stays quiet. TrueHD and MLP decode only from a major
    /// sync, and a TrueHD packet is one 40-frame access unit (1/1200 s), so after a start or seek
    /// mid-stream the decoder skips up to ~100 of them ("Stream parameters not seen") before its
    /// first frame. At 64 that wait was reported as a dead decoder and the session went to `.error`
    /// while it played. `SpatialAudioBridge` met the same wait first and shares this bound: a second
    /// of source.
    static let trueHDSilentFeedPacketThreshold = 1200

    static func decoderSilencePacketThreshold(for codecID: AVCodecID) -> Int {
        switch codecID {
        case AV_CODEC_ID_TRUEHD, AV_CODEC_ID_MLP:
            return trueHDSilentFeedPacketThreshold
        default:
            return silentFeedPacketThreshold
        }
    }

    private let decoderPacketThreshold: Int

    /// AE#474: the ENCODER arm's unit. `drainFIFOIntoEncoder(requireFull: true)` cannot encode below
    /// `frame_size`, so nothing can be emitted until that many samples have been enqueued, and the
    /// figure is not a constant of the bridge: 1536 on E-AC-3, 4608 on FLAC. A source packet is not
    /// a constant either, 1536 samples on E-AC-3 down to 40 on a TrueHD access unit, so the ratio
    /// between the two spans a factor of 100 across arms this bridge already builds and no packet
    /// count can express one encoder frame. The old 64-packet threshold was derived from the lossy
    /// pair alone (1536 against 512) and fired at 2560 of FLAC's 4608 samples on TrueHD, announcing
    /// a failure on sessions that then played to the end. Four frames rather than one: the first is
    /// when output becomes POSSIBLE, the second covers an encoder that holds it, and four is still
    /// inside the first half second of source audio on every arm (128 ms on E-AC-3, 384 ms on FLAC
    /// at 48 kHz), which is sooner in wall-clock than the packet threshold it replaces.
    private static let silentFeedEncoderFrameMultiple: Int64 = 4

    /// What to assume for `frame_size` before the encoder has resolved one. Shared with
    /// `drainFIFOIntoEncoder`, which chunks the FIFO by the same figure: a gate that used a
    /// different fallback than the drain it is judging would be judging a boundary nobody uses.
    private static let assumedEncoderFrameSize: Int32 = 4096

    /// Snapshot of bytes live in the bridge's growable buffers, for the engine memory probe. Both fields grow on
    /// the FFmpeg side (FIFO reallocs upward, swr delay buffer reallocates on rate/layout shift), so a
    /// monotonically rising value points here vs the segment muxer or HLS server. Costs: two C calls, no allocations.
    struct LiveBytes {
        /// Samples currently in the FIFO (per channel).
        let fifoSamples: Int
        /// FIFO bytes in interleaved PCM (samples * channels * bytesPerSample).
        let fifoBytes: Int
        /// Samples the resampler is buffering internally, in encoder sample-rate units.
        let swrDelaySamples: Int
        /// Approx swr delay-buffer bytes (swrDelaySamples * channels * bytesPerSample); fine proxy for a growth trend.
        let swrDelayBytes: Int

        var totalBytes: Int { fifoBytes + swrDelayBytes }
    }

    var liveBytes: LiveBytes {
        liveBytesLock.lock()
        defer { liveBytesLock.unlock() }
        return publishedLiveBytes
    }

    /// Reads the FFmpeg contexts and publishes the result for `liveBytes`. Callers hold `opLock`, which
    /// is what makes the reads safe against the swaps.
    private func publishLiveBytes() {
        let fifoSamples = fifo.map { Int(av_audio_fifo_size($0)) } ?? 0
        let channels = encoderCtx.map { Int($0.pointee.ch_layout.nb_channels) } ?? 0
        let bytesPerSample = Int(pcmBytesPerSample)
        var swrDelaySamples = 0
        if let swr = swrCtx, let enc = encoderCtx {
            swrDelaySamples = Int(swr_get_delay(swr, Int64(enc.pointee.sample_rate)))
        }
        let snapshot = LiveBytes(
            fifoSamples: fifoSamples,
            fifoBytes: fifoSamples * channels * bytesPerSample,
            swrDelaySamples: swrDelaySamples,
            swrDelayBytes: swrDelaySamples * channels * bytesPerSample
        )
        liveBytesLock.lock()
        publishedLiveBytes = snapshot
        liveBytesLock.unlock()
    }

    /// Mark a producer restart boundary: drain the FIFO (drops the buffered partial frame, max ~96 ms @48kHz) and
    /// rebase encoder PTS off the next decoded frame's pts. Caller is HLSVideoEngine.performRestart, before the
    /// new pump starts, so A/V timestamps stay aligned across producer generations.
    func startSegment() {
        opLock.lock()
        defer { opLock.unlock() }
        defer { publishLiveBytes() }
        // Every restart gets a fresh encoder. After an EOF drain the old one is in its terminal state
        // (#99 failure mode B). Without one, ac3/eac3 still hold the pre-restart position: their
        // AudioFrameQueue stamps the next packet with the OLD pts and 256 samples of lookahead stay
        // behind, and neither supports avcodec_flush_buffers (no AV_CODEC_CAP_ENCODER_FLUSH). After a
        // backward seek that packet routed to the old segment and parked the producer (AE#1265).
        rebuildEncoder(afterEOFDrain: drainedAtEOF)
        drainedAtEOF = false
        if let f = fifo {
            av_audio_fifo_reset(f)
        }
        // Drop decoder reference frames + resampler delay buffer too: after a backward scrub they hold pre-restart
        // samples that would bleed a few ms of old-position audio into the new position (and a stale decoder frame
        // could surface as garbage on the rebased timeline). swr_init on a configured context re-inits in place,
        // clearing fractional-delay state.
        if let dec = decoderCtx {
            avcodec_flush_buffers(dec)
        }
        if let swr = swrCtx {
            _ = swr_init(swr)
        }
        shapingStage?.reset()
        if let ef = scratchEncFrame {
            av_frame_unref(ef)
        }
        rebaseFromNextSourcePTS = true
        consumedSource = nil
        lastPacketSource = nil
        silentPacketsSinceDecode = 0
        filledGaps.removeAll()
    }

    /// AE#1208: whether `feed` fills gaps in the source with silence. The producer turns it on outside live.
    func setFillsSourceGaps(_ on: Bool) {
        opLock.lock()
        defer { opLock.unlock() }
        fillsSourceGaps = on
    }

    /// The gaps filled since the last call, oldest first.
    func takeFilledGaps() -> [FilledGap] {
        opLock.lock()
        defer { opLock.unlock() }
        let gaps = filledGaps
        filledGaps.removeAll()
        return gaps
    }

    /// AE#1208: fills the stretch between the consumed source and `packetPts` with silence when it is a
    /// hole (`HLSSegmentProducer.audioHoleSpan`, at most `maxGapFillSeconds`) and the packets themselves
    /// jumped, then anchors on the packet. A gap past the cap is left unfilled and anchored over, so the
    /// gaps after it are measured again. An overlap (packet behind the position) is left alone: the
    /// counter runs on and the source catches up with it.
    private func fillSourceGapIfNeeded(before packetPts: Int64, enc: UnsafeMutablePointer<AVCodecContext>,
                                       fifo: OpaquePointer, results: inout [UnsafeMutablePointer<AVPacket>]) {
        guard fillsSourceGaps, packetPts != Self.avNoPTS, let consumed = consumedSource,
              srcTimeBase.den > 0, srcTimeBase.num > 0 else { return }
        let expected = consumed.expected(in: srcTimeBase)
        let tb = av_q2d(srcTimeBase)
        if let last = lastPacketSource {
            let jump = Double(packetPts &- last.expected(in: srcTimeBase)) * tb
            if jump < HLSSegmentProducer.audioHoleThresholdSeconds {
                if silentPacketsSinceDecode > 0, jump >= Self.decoderSkipMinimumSeconds {
                    fillDecoderSkip(seconds: jump, at: Double(packetPts) * tb, enc: enc, fifo: fifo,
                                    results: &results)
                }
                return
            }
        }
        guard let span = HLSSegmentProducer.audioHoleSpan(writtenEnd: expected, nextDts: packetPts,
                                                          timeBase: srcTimeBase) else {
            if Double(packetPts &- expected) * tb > AudioTailPadding.maxFillSeconds {
                consumedSource = SourcePosition(pts: packetPts, rate: consumed.rate)
            }
            return
        }
        let from = Double(span.start) * tb
        let to = Double(span.end) * tb
        consumedSource = SourcePosition(pts: packetPts, rate: consumed.rate)
        guard to - from <= Self.maxGapFillSeconds else {
            EngineLog.emit(
                "[AudioBridge] AE#1208 source gap \(String(format: "%.3f", from))-\(String(format: "%.3f", to))s "
                + "not filled: longer than \(Int(Self.maxGapFillSeconds)) s",
                category: .session
            )
            return
        }
        let rate = enc.pointee.sample_rate
        guard rate > 0 else { return }
        let samples = Int(((to - from) * Double(rate)).rounded())
        pushSilence(samples: samples, enc: enc, fifo: fifo, results: &results)
        filledGaps.append(FilledGap(from: from, to: to))
        EngineLog.emit(
            "[AudioBridge] AE#1208 source gap \(String(format: "%.3f", from))-\(String(format: "%.3f", to))s "
            + "filled with \(samples) silent samples",
            category: .session
        )
    }

    /// AE#1268: a stretch the decoder skipped while its packets ran on, too short for a hole. Filled to
    /// the sample, like `SpatialAudioBridge` does on the object path, because sixteen such skips put a
    /// film's sound 1.06 s ahead of the picture. Not handed to the producer's damaged-stretch check:
    /// no packet was lost, the video has nothing to match it with. `consumedSource` moves on by the
    /// fill, so a hole after it is not measured as including it.
    private func fillDecoderSkip(seconds: Double, at time: Double, enc: UnsafeMutablePointer<AVCodecContext>,
                                 fifo: OpaquePointer, results: inout [UnsafeMutablePointer<AVPacket>]) {
        let rate = enc.pointee.sample_rate
        guard rate > 0 else { return }
        let samples = Int((seconds * Double(rate)).rounded())
        guard samples > 0 else { return }
        pushSilence(samples: samples, enc: enc, fifo: fifo, results: &results)
        if let consumedRate = consumedSource?.rate, consumedRate > 0 {
            let consumed = Int32((seconds * Double(consumedRate)).rounded())
            consumedSource?.advance(samples: consumed, rate: consumedRate, timeBase: srcTimeBase)
        }
        decoderSkipFills += 1
        decoderSkipFilledSeconds += seconds
        // A track that skips constantly would log every packet; the first ten and every hundredth.
        if decoderSkipFills <= 10 || decoderSkipFills % 100 == 0 {
            EngineLog.emit(
                "[AudioBridge] AE#1268 decoder skipped \(String(format: "%.0f", seconds * 1000)) ms before "
                + "\(String(format: "%.3f", time))s (\(silentPacketsSinceDecode) packets without audio), "
                + "filled with \(samples) silent samples; \(decoderSkipFills) skips, "
                + "\(String(format: "%.0f", decoderSkipFilledSeconds * 1000)) ms in all",
                category: .session
            )
        }
    }

    /// Silence into the FIFO in the encoder's format. Through the shaping graph when one runs, so the
    /// samples it holds back come out before the silence, not after it.
    /// Each chunk is encoded as it lands, so the FIFO never holds more than one.
    private func pushSilence(samples: Int, enc: UnsafeMutablePointer<AVCodecContext>, fifo: OpaquePointer,
                             results: inout [UnsafeMutablePointer<AVPacket>]) {
        let chunk = 4096
        var left = samples
        if let stage = shapingStage, stage.hasGraph {
            let channels = Int(swrOutChannels > 0 ? swrOutChannels : enc.pointee.ch_layout.nb_channels)
            guard channels > 0 else { return }
            let floats = UnsafeMutablePointer<Float>.allocate(capacity: chunk * channels)
            defer { floats.deallocate() }
            floats.initialize(repeating: 0, count: chunk * channels)
            while left > 0 {
                let n = min(chunk, left)
                stage.process(floats, frames: n, channels: channels, pts: nil) { planes, count, _ in
                    writeShaped(planes, count: count, fifo: fifo)
                }
                left -= n
                try? drainFIFOIntoEncoder(enc: enc, fifo: fifo, requireFull: true, results: &results)
            }
            return
        }
        let channels = Int(enc.pointee.ch_layout.nb_channels)
        guard channels > 0 else { return }
        let isPlanar = av_sample_fmt_is_planar(pcmSampleFmt) != 0
        let bufferCount = isPlanar ? channels : 1
        let bytesPerBuffer = chunk * Int(pcmBytesPerSample) * (isPlanar ? 1 : channels)
        // Every format the encoders take (S16, S32, FLT, FLTP) is silent at zero.
        var buffers: [UnsafeMutableRawPointer?] = (0..<bufferCount).map { _ in
            let b = UnsafeMutableRawPointer.allocate(byteCount: bytesPerBuffer, alignment: 16)
            b.initializeMemory(as: UInt8.self, repeating: 0, count: bytesPerBuffer)
            return b
        }
        defer { for b in buffers { b?.deallocate() } }
        while left > 0 {
            let n = min(chunk, left)
            let written = buffers.withUnsafeMutableBufferPointer { av_audio_fifo_write(fifo, $0.baseAddress, Int32(n)) }
            guard written > 0 else { return }
            stats.samplesEnqueued += Int64(written)
            left -= n
            try? drainFIFOIntoEncoder(enc: enc, fifo: fifo, requireFull: true, results: &results)
        }
    }

    /// Drain everything buffered at source EOF: remaining decoder frames, FIFO leftover (< one encoder frame),
    /// encoder internal delay. Without this the final ~100-200 ms of every VOD title were dropped (feed's FIFO
    /// drain only emits FULL frames and nothing sent the encoder its EOF frame). Returns the tail packets; caller
    /// writes them via the same muxer path. Call once at pump EOF before muxer finalize. Not meaningful for live.
    /// Latches `drainedAtEOF`: the encoder is unusable afterwards until startSegment() rebuilds it, and a second
    /// flush is a no-op.
    func flush() -> [UnsafeMutablePointer<AVPacket>] {
        opLock.lock()
        defer { opLock.unlock() }
        guard !drainedAtEOF else { return [] }
        guard let dec = decoderCtx, let enc = encoderCtx,
              let swr = swrCtx, let fifoPtr = fifo else { return [] }
        drainedAtEOF = true
        defer { publishLiveBytes() }
        var results: [UnsafeMutablePointer<AVPacket>] = []

        // 1. Drain the decoder's internal delay.
        _ = avcodec_send_packet(dec, nil)
        if let sf = borrowScratchSrcFrame() {
            defer { av_frame_unref(sf) }
            while avcodec_receive_frame(dec, sf) >= 0 {
                try? resampleAndPushIntoFIFO(srcFrame: sf, enc: enc, swr: swr, fifo: fifoPtr)
            }
        }

        // AE#923: the shaping graph holds back its latency; drain it, sample-aligned, into the FIFO.
        shapingStage?.drain { planes, count, _ in writeShaped(planes, count: count, fifo: fifoPtr) }

        // 2. Encode the FIFO remainder, including the final partial
        //    frame (requireFull: false pads/short-frames it).
        try? drainFIFOIntoEncoder(enc: enc, fifo: fifoPtr, requireFull: false, results: &results)

        // 3. Flush the encoder's internal delay. PCM has none.
        if outputCodecID != Self.pcmOutputCodecID { _ = avcodec_send_frame(enc, nil) }
        while outputCodecID != Self.pcmOutputCodecID {
            guard let outPkt = trackedPacketAlloc() else { break }
            let recvRet = avcodec_receive_packet(enc, outPkt)
            guard recvRet >= 0 else {
                var p: UnsafeMutablePointer<AVPacket>? = outPkt
                trackedPacketFree(&p)
                break
            }
            outputBytesLifetime += Int64(outPkt.pointee.size)
            results.append(outPkt)
        }
        if !results.isEmpty {
            EngineLog.emit(
                "[AudioBridge] EOF flush emitted \(results.count) tail packet(s)",
                category: .session
            )
        }
        return results
    }

    /// Live program-boundary correction. The free-running nextEncoderPTS counter collapses any audio splice gap
    /// sample-continuously while video keeps the rebase-preserved gap. Producer calls this with the residual
    /// (audio gap minus video gap, seconds): positive deltas advance the PTS (AVPlayer renders silence), negative
    /// (splice overlap) are clamped, the counter never rewinds. Called on the pump thread (same as feed). FIFO
    /// leftover (< one frame) is stamped post-jump; that error is one-shot, bounded by one frame (~32 ms).
    func noteTimelineJump(deltaSeconds: Double) {
        opLock.lock()
        defer { opLock.unlock() }
        guard deltaSeconds > 0, encoderTimeBase.den > 0 else { return }
        let samples = Int64((deltaSeconds * Double(encoderTimeBase.den)).rounded())
        nextEncoderPTS += samples
        EngineLog.emit(
            "[AudioBridge] live timeline jump: +\(String(format: "%.3f", deltaSeconds))s "
            + "(\(samples) samples) at encoder pts \(nextEncoderPTS)",
            category: .session
        )
    }

    /// Replace the encoder with a freshly opened one of identical configuration. The muxer holds
    /// the `encoderCodecpar` POINTER from session setup, so the codecpar is refreshed in place, never
    /// reallocated. On any failure the old context stays; after an EOF drain the next feed() then throws
    /// loudly instead of silently emitting nothing. Runs under opLock (callers hold it).
    private func rebuildEncoder(afterEOFDrain: Bool) {
        // PCM packing keeps no state, so there is nothing to rebuild.
        guard outputCodecID != Self.pcmOutputCodecID, let oldEnc = encoderCtx else { return }
        let encoderCodecID: AVCodecID = outputCodecID
        guard let encCodec = avcodec_find_encoder(encoderCodecID),
              let enc = avcodec_alloc_context3(encCodec) else {
            EngineLog.emit(
                "[AudioBridge] WARNING: encoder rebuild on restart failed (alloc)"
                + (afterEOFDrain ? "; subsequent feeds will fail" : "; keeping the old encoder"),
                category: .session
            )
            return
        }
        enc.pointee.sample_rate = oldEnc.pointee.sample_rate
        enc.pointee.sample_fmt = pcmSampleFmt
        enc.pointee.bits_per_raw_sample = pcmBitsPerRawSample
        enc.pointee.bit_rate = oldEnc.pointee.bit_rate
        enc.pointee.time_base = oldEnc.pointee.time_base
        let layoutRet = av_channel_layout_copy(&enc.pointee.ch_layout, &oldEnc.pointee.ch_layout)
        guard layoutRet >= 0, avcodec_open2(enc, encCodec, nil) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = enc
            avcodec_free_context(&tmp)
            EngineLog.emit(
                "[AudioBridge] WARNING: encoder rebuild on restart failed (open)"
                + (afterEOFDrain ? "; subsequent feeds will fail" : "; keeping the old encoder"),
                category: .session
            )
            return
        }
        avcodec_free_context(&encoderCtx)
        encoderCtx = enc
        if let cp = encoderCodecpar {
            _ = avcodec_parameters_from_context(cp, enc)
        }
        if afterEOFDrain {
            EngineLog.emit(
                "[AudioBridge] encoder rebuilt after EOF drain (producer restart into a finished session)",
                category: .session
            )
        }
    }

    private func cleanup() {
        if decoderCtx != nil {
            avcodec_free_context(&decoderCtx)
        }
        if encoderCtx != nil {
            avcodec_free_context(&encoderCtx)
        }
        if swrCtx != nil {
            swr_free(&swrCtx)
        }
        // Releases the channel map allocated by av_channel_layout_copy; idempotent when already empty.
        swrInput.release()
        if encoderCodecpar != nil {
            avcodec_parameters_free(&encoderCodecpar)
        }
        if scratchSrcFrame != nil {
            av_frame_free(&scratchSrcFrame)
        }
        if scratchEncFrame != nil {
            av_frame_free(&scratchEncFrame)
        }
        freeScratchResampleBuffers()
        if let f = fifo {
            av_audio_fifo_free(f)
            fifo = nil
        }
    }

    private func borrowScratchSrcFrame() -> UnsafeMutablePointer<AVFrame>? {
        if let existing = scratchSrcFrame {
            av_frame_unref(existing)
            return existing
        }
        let fresh = av_frame_alloc()
        scratchSrcFrame = fresh
        return fresh
    }

    private func ensureScratchResampleBuffers(planeCount: Int, bytesPerBuffer: Int) {
        let required = max(bytesPerBuffer, 1)
        guard scratchResamplePlanes.count != planeCount || required > scratchResampleCapacityBytes else {
            return
        }
        freeScratchResampleBuffers()
        scratchResamplePlanes.reserveCapacity(planeCount)
        scratchOutPtrs.reserveCapacity(planeCount)
        for _ in 0..<planeCount {
            let ptr = UnsafeMutablePointer<UInt8>.allocate(capacity: required)
            scratchResamplePlanes.append(ptr)
            scratchOutPtrs.append(ptr)
        }
        scratchResampleCapacityBytes = required
    }

    private func freeScratchResampleBuffers() {
        for ptr in scratchResamplePlanes {
            ptr.deallocate()
        }
        scratchResamplePlanes.removeAll(keepingCapacity: false)
        scratchOutPtrs.removeAll(keepingCapacity: false)
        scratchResampleCapacityBytes = 0
    }

    private func prepareScratchEncFrame(
        enc: UnsafeMutablePointer<AVCodecContext>,
        chunkSize: Int32
    ) -> UnsafeMutablePointer<AVFrame>? {
        let of: UnsafeMutablePointer<AVFrame>
        if let existing = scratchEncFrame {
            of = existing
        } else {
            guard let fresh = av_frame_alloc() else { return nil }
            scratchEncFrame = fresh
            of = fresh
        }
        let sameShape = of.pointee.buf.0 != nil
            && of.pointee.format == pcmSampleFmt.rawValue
            && of.pointee.nb_samples == chunkSize
            && of.pointee.sample_rate == enc.pointee.sample_rate
            && av_channel_layout_compare(&of.pointee.ch_layout, &enc.pointee.ch_layout) == 0
        if sameShape {
            if av_frame_make_writable(of) >= 0 {
                return of
            }
            av_frame_unref(of)
        } else {
            av_frame_unref(of)
        }
        of.pointee.format = pcmSampleFmt.rawValue
        of.pointee.nb_samples = chunkSize
        of.pointee.sample_rate = enc.pointee.sample_rate
        guard av_channel_layout_copy(&of.pointee.ch_layout, &enc.pointee.ch_layout) >= 0,
              av_frame_get_buffer(of, 0) >= 0 else {
            av_frame_unref(of)
            return nil
        }
        return of
    }

    // MARK: - Feed

    /// Decode one source packet, resample, buffer, encode. Returns 0+ encoded packets, ownership transferred to
    /// the caller (must av_packet_free after muxing). PTS is in encoderTimeBase units; the muxer rescales during writePacket.
    func feed(packet: UnsafePointer<AVPacket>) throws -> [UnsafeMutablePointer<AVPacket>] {
        opLock.lock()
        defer { opLock.unlock() }
        guard let dec = decoderCtx,
              let enc = encoderCtx,
              let swr = swrCtx,
              let fifoPtr = fifo else {
            return []
        }
        defer { publishLiveBytes() }

        stats.packetsFed += 1
        stats.packetsFedSinceLastEnqueue += 1

        var results: [UnsafeMutablePointer<AVPacket>] = []

        // Capture packet.pts for the encoder-PTS rebase, NOT the decoded frame's pts. Issue #7: for codecs with
        // decoder priming (Opus preskip ~312 samples @48kHz, AAC delay), libavcodec's discard-samples path trims
        // the first frame AND advances frame.pts by the same amount; rebasing off that would forward-shift FLAC
        // by preskip-count, opening the audio gate ahead of video and stalling AVPlayer in waitingToPlay.
        // packet.pts is the source position of the encoded packet (preskip + content), so it keeps FLAC aligned
        // with source-PTS=packet.pts like the video segments regardless of auto-trim.
        let packetPts = packet.pointee.pts
        // AE#1366: only a time the source gave can say that audio is missing. A made-up one still anchors a
        // rebase, since the packets before the next real time need a place.
        let sourcePts = SynthesizedAudioTime.isMarked(packet) ? Self.avNoPTS : packetPts

        guard let sf = borrowScratchSrcFrame() else { return results }
        defer { av_frame_unref(sf) }

        // AE#1208: only the first frame a packet decodes to can be compared with the packet's time.
        var firstFrameOfPacket = true
        // This packet's own frames started coming (none from an EAGAIN drain), and one reached the FIFO.
        var packetHadFrame = false
        var packetDecoded = false

        // Drain every decodable frame into the FIFO. The PTS rebase fires on the first frame after a segment
        // boundary so FLAC timestamps track the source rather than drifting on FIFO leftover (uses packetPts, not sf.pts).
        func receiveDecodedFrames() throws {
            while true {
                // AE#396: the loop used to be `while avcodec_receive_frame(...) >= 0`, which reads
                // "drain what is there" and behaves as "drop the reason there is nothing". A decoder
                // that rejects every frame of a stream is then indistinguishable from one that has
                // simply caught up, for the whole session.
                let receiveRet = avcodec_receive_frame(dec, sf)
                if receiveRet < 0 {
                    if receiveRet != FFmpegErr.eagain, receiveRet != FFmpegErr.eof {
                        stats.decodeErrors += 1
                        stats.lastDecodeErrorCode = receiveRet
                    }
                    break
                }
                stats.framesDecoded += 1
                if rebaseFromNextSourcePTS, packetPts != Self.avNoPTS {
                    // AE#561 follow-up: this counter stamps the FRAME handed to the encoder, and an
                    // encoder that declares `initial_padding` stamps its first PACKET a padding BELOW
                    // that frame (256 samples on the AC-3 family, 0 on FLAC), so that a consumer which
                    // discards the priming lands back on the source position. Nothing discards it
                    // here: the muxer writes no edit list on purpose, since the init segment has to
                    // stay restart-invariant, so the priming plays as the silence it is. Without the
                    // offset the published timeline therefore STARTS a padding below the source, and
                    // at source 0 that is a negative `baseMediaDecodeTime`, a field that is
                    // `unsigned int(64)`: -256 went out as 2^64 - 256 and AVPlayer placed the whole
                    // first audio fragment 584 thousand years out, losing its ~190 ms of audio. The
                    // offset costs the content the padding's 5.3 ms instead, which is what an
                    // unsignalled priming is worth and two orders below the lip-sync threshold. It is
                    // applied on every rebase, not only near zero, so a restart mid-file inherits the
                    // same relationship instead of stepping by a padding.
                    nextEncoderPTS = av_rescale_q(packetPts, srcTimeBase, encoderTimeBase)
                        &+ Int64(enc.pointee.initial_padding)
                    rebaseFromNextSourcePTS = false
                    consumedSource = SourcePosition(pts: packetPts, rate: sf.pointee.sample_rate)
                    lastPacketSource = nil
                } else if firstFrameOfPacket {
                    fillSourceGapIfNeeded(before: sourcePts, enc: enc, fifo: fifoPtr, results: &results)
                }
                if firstFrameOfPacket { packetHadFrame = true }
                if firstFrameOfPacket, sourcePts != Self.avNoPTS {
                    lastPacketSource = SourcePosition(pts: packetPts, rate: sf.pointee.sample_rate)
                }
                firstFrameOfPacket = false
                let droppedBefore = stats.framesDroppedBeforeFIFO
                let frameSamples = sf.pointee.nb_samples
                let frameRate = sf.pointee.sample_rate
                try resampleAndPushIntoFIFO(srcFrame: sf, enc: enc, swr: swr, fifo: fifoPtr)
                // Only what reached the FIFO counts as consumed, so a dropped frame shows up as a gap.
                if stats.framesDroppedBeforeFIFO == droppedBefore {
                    consumedSource?.advance(samples: frameSamples, rate: frameRate, timeBase: srcTimeBase)
                    lastPacketSource?.advance(samples: frameSamples, rate: frameRate, timeBase: srcTimeBase)
                    if packetHadFrame {
                        packetDecoded = true
                        // A packet without a time cannot anchor the next comparison, so the silent
                        // packets before it are still waiting for one that can.
                        if sourcePts != Self.avNoPTS { silentPacketsSinceDecode = 0 }
                    }
                }
            }
        }

        // Push one source packet into the decoder and drain its frames.
        func decodeOnePacket(_ pkt: UnsafePointer<AVPacket>) throws {
            var sendRet = avcodec_send_packet(dec, pkt)
            if sendRet == FFmpegErr.eagain {
                // EAGAIN = decoder output queue full (multi-frame packets, e.g. TrueHD bursts): drain, then retry.
                // Those frames belong to earlier packets, so none of them is compared with this one's time.
                firstFrameOfPacket = false
                try receiveDecodedFrames()
                firstFrameOfPacket = true
                sendRet = avcodec_send_packet(dec, pkt)
            }
            if sendRet == FFmpegErr.invalidData || sendRet == FFmpegErr.einval {
                silentPacketsSinceDecode += 1
                stats.packetsRejected += 1
                stats.lastDecodeErrorCode = sendRet
                // Skippable single-packet rejections, decoder stays usable for the next packet:
                //   invalidData = corrupt source packet (glitchy live MPEG-TS, broken mp2 header);
                //   einval (-22) = a DTS-HD MA XLL frame that residual-codes channels without a usable core
                //   ("Residual encoded channels are present without core"; #64). Skip rather than throw:
                //   per-packet throwing floods the caller hundreds/sec on a bad feed, and dropping the rare
                //   bad frame keeps the rest playing.
                return
            }
            // EOF is NOT exempt: a draining decoder here means feed-after-flush without startSegment
            // (#99); swallowing it produced zero output with zero diagnostics.
            if sendRet < 0 {
                throw AudioBridgeError.sendPacketFailed(code: sendRet)
            }
            try receiveDecodedFrames()
            if !packetDecoded { silentPacketsSinceDecode += 1 }
        }

        try decodeOnePacket(packet)

        // Drain the FIFO into encoder-frame-size chunks, each fed as one AVFrame.
        // The helper may append encoded packets before throwing; feed propagates the error (the
        // caller logs and continues, holding no reference), so free the partial results here or
        // they leak. flush() intentionally keeps its partial results via try?, so this cleanup
        // lives in feed(), not in the shared helper.
        do {
            try drainFIFOIntoEncoder(enc: enc, fifo: fifoPtr, requireFull: true, results: &results)
        } catch {
            for p in results {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
            throw error
        }

        noteSilentFeedIfNeeded(encoderFrameSize: enc.pointee.frame_size)
        return results
    }

    /// AE#396 / AE#474: is this silence structural, or has the bridge simply not been asked yet?
    /// The two ways a bridge stays quiet end at different subsystems and are bounded by different
    /// quantities, so each arm is counted in the unit that actually bounds it and neither is
    /// expressed in the other's (see `silentFeedPacketThreshold` and the frame multiple above).
    ///
    /// Pure and static so the boundary can be pinned against the frame sizes this bridge really
    /// opens instead of against whichever one the fixtures happen to reach.
    static func silenceIsStructural(
        stats: FeedStats,
        encoderFrameSize: Int32,
        decoderPacketThreshold: Int = silentFeedPacketThreshold
    ) -> Bool {
        guard stats.isSilent else { return false }
        let frame = Int64(encoderFrameSize > 0 ? encoderFrameSize : assumedEncoderFrameSize)
        // The encoder arm: enough PCM to build several frames went in and none came back.
        if stats.samplesEnqueued >= frame * silentFeedEncoderFrameMultiple { return true }
        // The decoder arm: the FIFO has stood still for longer than any source explains.
        return stats.packetsFedSinceLastEnqueue >= decoderPacketThreshold
    }

    /// AE#396: say it once, the moment the silence is structural. Without this the only downstream
    /// evidence is movenc's -22 on a moov it cannot build, which names the muxer and the source and
    /// never the bridge. `EngineLog` has no error level, so the `ERROR:` prefix carries it, as in
    /// the #165 cascade line.
    private func noteSilentFeedIfNeeded(encoderFrameSize: Int32) {
        guard !silentFeedReported,
              Self.silenceIsStructural(stats: stats, encoderFrameSize: encoderFrameSize,
                                       decoderPacketThreshold: decoderPacketThreshold)
        else { return }
        silentFeedReported = true
        let encoder = avcodec_get_name(outputCodecID).map { String(cString: $0) } ?? "the encoder"
        let frame = encoderFrameSize > 0 ? encoderFrameSize : Self.assumedEncoderFrameSize
        EngineLog.emit(
            "[AudioBridge] ERROR: AE#396 the bridge has produced no encoded audio at all "
            + "(mode=\(mode.rawValue), encoder=\(encoder), frame=\(frame)): \(stats.summary). "
            + "The mp4 muxer can only build a \(encoder) sample entry from a packet that was "
            + "written, so this session will fail its first segment cut unless output starts.",
            category: .session
        )
        if stats.decodedNothing { onDecoderProducedNothing?(stats) }
    }

    /// Align swr's INPUT side to the frame the decoder actually produced. libswresample reads `extended_data`
    /// planes strictly per its configured input format, so if the decoder emits a different (sample_fmt,
    /// sample_rate, ch_layout) than swr was set up for, the bytes are misread: lossless DTS-HD MA decodes to
    /// S32P, but the init seed can be FLTP (codec sample_fmt unresolved at avcodec_open2, or a bailed live
    /// probe), and reading S32 integers as FLTP floats is noise. Re-derive the input from the frame, keeping
    /// the output side pinned to the encoder, exactly as AudioDecoder configures its resampler from the frame.
    /// No-op in the common case where find_stream_info already resolved the format (frame == seed), so working
    /// paths are untouched; only a wrong seed or a genuine mid-stream format change rebuilds. A rebuild drops
    /// the sub-frame resampler delay, as startSegment already does. Runs under feed()'s opLock (never re-lock).
    ///
    /// Audit DEC-6: built on a scratch context and swapped in only once it initialised. Rebuilding the
    /// live one lost it for good on a rejected format (set-opts frees it), after which every feed
    /// returned early, the bridge stayed mute, and not even the AE#396 detector could see it. A frame
    /// the resampler cannot take is now dropped and counted, and the old context keeps serving the
    /// format it was built for. Returns false when this frame must not reach `swr_convert`.
    private func reconfigureSwrInputIfNeeded(
        forFrame sf: UnsafeMutablePointer<AVFrame>,
        enc: UnsafeMutablePointer<AVCodecContext>
    ) -> Bool {
        let frameFmtRaw = sf.pointee.format
        let frameRate = sf.pointee.sample_rate
        guard frameFmtRaw >= 0, frameRate > 0, sf.pointee.ch_layout.nb_channels > 0 else { return true }
        guard swrInput.differ(from: sf) else { return true }

        let frameFmt = AVSampleFormat(rawValue: frameFmtRaw)
        // AUD-203: the matrix below lifts a source's front centre and the graph lifts a stereo source
        // without one, so the graph follows the layout the matrix now follows. Its tail goes into
        // the FIFO first. It runs before the resampler is chosen: the binaural bed follows the source,
        // and only a stage that still has its graph and a renderer for the new bed may ask swr for it.
        if let stage = shapingStage, stage.hasGraph, let fifoPtr = fifo {
            stage.configure(sampleRate: enc.pointee.sample_rate, outputLayout: &enc.pointee.ch_layout,
                            sourceLayout: &sf.pointee.ch_layout) { planes, count, _ in
                self.writeShaped(planes, count: count, fifo: fifoPtr)
            }
        }
        var outLayout = AVChannelLayout()
        defer { av_channel_layout_uninit(&outLayout) }
        if let stage = shapingStage, stage.hasGraph, swrOutFmt == AV_SAMPLE_FMT_FLT {
            stage.resamplerLayout(source: &sf.pointee.ch_layout, output: &enc.pointee.ch_layout, into: &outLayout)
        } else {
            av_channel_layout_copy(&outLayout, &enc.pointee.ch_layout)
        }
        var scratch: OpaquePointer?
        let setRet = swr_alloc_set_opts2(
            &scratch,
            &outLayout,
            swrOutFmt,
            enc.pointee.sample_rate,
            &sf.pointee.ch_layout,
            frameFmt,
            frameRate,
            0,
            nil
        )
        if setRet >= 0, let scratchCtx = scratch {
            AudioShapingMatrix.applyFold(stage: shapingStage, to: scratchCtx, input: &sf.pointee.ch_layout, output: &outLayout,
                                         outputFormat: swrOutFmt)
        }
        let initRet = setRet >= 0 && scratch != nil ? swr_init(scratch) : setRet
        guard initRet >= 0 else {
            swr_free(&scratch)
            swrReconfigureFailures += 1
            if swrReconfigureFailures == 1 || swrReconfigureFailures % 500 == 0 {
                EngineLog.emit(
                    "[AudioBridge] ERROR: resampler rejected decoded \(frameRate)Hz/"
                    + "\(sf.pointee.ch_layout.nb_channels)ch fmt=\(frameFmtRaw) (ret=\(initRet)); "
                    + "\(swrReconfigureFailures) frame(s) dropped",
                    category: .session
                )
            }
            return false
        }
        swr_free(&swrCtx)
        swrCtx = scratch
        swrOutChannels = outLayout.nb_channels
        swrInput.adopt(layout: &sf.pointee.ch_layout, format: frameFmt, rate: frameRate)

        // .lossless pins the encoder + swr OUTPUT to the codecpar rate/layout at init (the muxer header is
        // already written from it, so it cannot change now). If the decoded frame differs, swr must resample
        // or rematrix and the FLAC is no longer bit-perfect. Surface it loudly; a deferred encoder open (open
        // the encoder from the first decoded frame) is the follow-up if this ever fires on real material.
        // AE#923: shaping changes the layout on purpose and is not lossless to begin with.
        // A wide PCM source leaves in the matching bed's order, a reorder that stays bit-perfect.
        if mode == .lossless, !shaping.isActive,
           frameRate != enc.pointee.sample_rate
            || (av_channel_layout_compare(&sf.pointee.ch_layout, &enc.pointee.ch_layout) != 0
                && !WidePCMLayout.sameSpeakers(&sf.pointee.ch_layout, &enc.pointee.ch_layout)) {
            EngineLog.emit(
                "[AudioBridge] WARNING: lossless not bit-perfect - decoded "
                + "\(frameRate)Hz/\(sf.pointee.ch_layout.nb_channels)ch differs from encoder "
                + "\(enc.pointee.sample_rate)Hz/\(enc.pointee.ch_layout.nb_channels)ch; swr will resample/downmix "
                + "(source codecpar under-described the stream, e.g. the probe reported the core rate/layout).",
                category: .session
            )
        }
        return true
    }

    /// Resample sf (decoded source frame) to encoder format and push into the FIFO (swr_convert may produce
    /// more/fewer samples; the FIFO smooths that). Buffer layout by pcmSampleFmt: interleaved (S16/S32, FLAC mode)
    /// is one contiguous buffer in out[0]; planar (FLTP, EAC3 mode) is N pointers, one per channel. Passing a
    /// single pointer for planar would have the encoder read garbage from N-1 unallocated slots (EXC_BAD_ACCESS in swr_convert).
    private func resampleAndPushIntoFIFO(
        srcFrame sf: UnsafeMutablePointer<AVFrame>,
        enc: UnsafeMutablePointer<AVCodecContext>,
        swr: OpaquePointer,
        fifo: OpaquePointer
    ) throws {
        // Corrupt source audio (glitchy live MPEG-TS, mp2 with missing frame headers) can decode to a frame with
        // nb_samples > 0 but a NULL channel pointer in extended_data; swr_convert then derefs NULL and crashes
        // EXC_BAD_ACCESS at 0x0. Skip such frames (the video path tolerates the same corruption).
        guard sf.pointee.nb_samples > 0, sf.pointee.extended_data != nil else {
            stats.framesDroppedBeforeFIFO += 1
            return
        }

        // Align swr's INPUT to the frame the decoder actually produced before converting. No-op once the seed
        // matched (the usual case); only a wrong init seed or a genuine mid-stream format change rebuilds swr.
        // A successful rebuild replaces the context, which would dangle the caller's `swr`. Re-bind to the live one.
        guard reconfigureSwrInputIfNeeded(forFrame: sf, enc: enc), let swr = swrCtx else {
            stats.framesDroppedBeforeFIFO += 1
            return
        }
        // Every plane swr will read, now that the input side matches this frame (AUD-R201).
        guard swrInput.framePlanesArePresent(sf) else {
            stats.framesDroppedBeforeFIFO += 1
            return
        }

        let outNbSamples = swr_get_out_samples(swr, sf.pointee.nb_samples)
        guard outNbSamples > 0 else {
            stats.framesDroppedBeforeFIFO += 1
            return
        }

        let nChannels = enc.pointee.ch_layout.nb_channels
        if shapingStage?.hasGraph == true {
            resampleShapedIntoFIFO(srcFrame: sf, swr: swr, outNbSamples: outNbSamples,
                                   channels: Int(swrOutChannels > 0 ? swrOutChannels : nChannels), fifo: fifo)
            return
        }
        let isPlanar = av_sample_fmt_is_planar(pcmSampleFmt) != 0
        let bufferCount = isPlanar ? Int(nChannels) : 1
        let bytesPerBuffer = isPlanar
            ? Int(outNbSamples) * Int(pcmBytesPerSample)
            : Int(outNbSamples) * Int(nChannels) * Int(pcmBytesPerSample)

        // Reuse N (planar) or 1 (interleaved) scratch buffer(s), growing only on larger frames.
        ensureScratchResampleBuffers(planeCount: bufferCount, bytesPerBuffer: bytesPerBuffer)

        // Pointer array for swr_convert + FIFO write: single element interleaved, one per channel planar.
        let producedSamples = scratchOutPtrs.withUnsafeMutableBufferPointer { outBuf in
            withUnsafeMutablePointer(to: &sf.pointee.extended_data) { srcPtr in
                let srcReadOnly = UnsafeRawPointer(srcPtr.pointee)
                    .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                return swr_convert(
                    swr,
                    outBuf.baseAddress,
                    outNbSamples,
                    srcReadOnly,
                    sf.pointee.nb_samples
                )
            }
        }
        guard producedSamples > 0 else {
            stats.framesDroppedBeforeFIFO += 1
            return
        }

        // av_audio_fifo_write takes void **data; the same array works for both layouts (FIFO knows the format).
        let written = scratchOutPtrs.withUnsafeMutableBufferPointer { fifoBuf in
            fifoBuf.baseAddress!.withMemoryRebound(
                to: UnsafeMutableRawPointer?.self, capacity: bufferCount
            ) { rebound in
                av_audio_fifo_write(fifo, rebound, producedSamples)
            }
        }
        if written > 0 {
            stats.samplesEnqueued += Int64(written)
            stats.packetsFedSinceLastEnqueue = 0
        }
    }

    /// AE#923: the shaped variant of the tail of `resampleAndPushIntoFIFO`. The resampler writes
    /// interleaved Float32 into the shaping graph, which hands back the encoder's own format.
    private func resampleShapedIntoFIFO(
        srcFrame sf: UnsafeMutablePointer<AVFrame>,
        swr: OpaquePointer,
        outNbSamples: Int32,
        channels: Int,
        fifo: OpaquePointer
    ) {
        let floats = UnsafeMutablePointer<Float>.allocate(capacity: Int(outNbSamples) * channels)
        defer { floats.deallocate() }
        var outPtrs: [UnsafeMutablePointer<UInt8>?] = [UnsafeMutableRawPointer(floats).assumingMemoryBound(to: UInt8.self)]
        let produced = outPtrs.withUnsafeMutableBufferPointer { outBuf in
            withUnsafeMutablePointer(to: &sf.pointee.extended_data) { srcPtr in
                let srcReadOnly = UnsafeRawPointer(srcPtr.pointee)
                    .assumingMemoryBound(to: UnsafePointer<UInt8>?.self)
                return swr_convert(swr, outBuf.baseAddress, outNbSamples, srcReadOnly, sf.pointee.nb_samples)
            }
        }
        guard produced > 0 else {
            stats.framesDroppedBeforeFIFO += 1
            return
        }
        // The bridge stamps from its own sample counter (`nextEncoderPTS`), so no pts rides along.
        shapingStage?.process(floats, frames: Int(produced), channels: channels, pts: nil) { planes, count, _ in
            writeShaped(planes, count: count, fifo: fifo)
        }
    }

    private func writeShaped(_ planes: [UnsafeMutableRawPointer?], count: Int, fifo: OpaquePointer) {
        var ptrs = planes
        let written = ptrs.withUnsafeMutableBufferPointer { buf in
            av_audio_fifo_write(fifo, buf.baseAddress, Int32(count))
        }
        if written > 0 {
            stats.samplesEnqueued += Int64(written)
            stats.packetsFedSinceLastEnqueue = 0
        }
    }

    /// AE#1120: one packet of packed signed 24-bit little-endian PCM from `frames` interleaved S32 frames,
    /// which carry the 24 bits in their upper three bytes (FFmpeg's S32 at `bits_per_raw_sample` 24).
    static func packPCM24(
        _ source: UnsafePointer<UInt8>?, frames: Int, channels: Int, pts: Int64
    ) -> UnsafeMutablePointer<AVPacket>? {
        let samples = frames * channels
        guard let source, samples > 0, let packet = trackedPacketAlloc() else { return nil }
        guard av_new_packet(packet, Int32(samples * 3)) >= 0, let out = packet.pointee.data else {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&p)
            return nil
        }
        for i in 0..<samples {
            out[i * 3] = source[i * 4 + 1]
            out[i * 3 + 1] = source[i * 4 + 2]
            out[i * 3 + 2] = source[i * 4 + 3]
        }
        packet.pointee.pts = pts
        packet.pointee.dts = pts
        packet.pointee.duration = Int64(frames)
        packet.pointee.flags |= AV_PKT_FLAG_KEY
        return packet
    }

    /// Pull frame_size chunks from the FIFO and encode each. requireFull true stops below frame_size (streaming);
    /// false emits a final short frame for the leftover (flush).
    private func drainFIFOIntoEncoder(
        enc: UnsafeMutablePointer<AVCodecContext>,
        fifo: OpaquePointer,
        requireFull: Bool,
        results: inout [UnsafeMutablePointer<AVPacket>]
    ) throws {
        let frameSize = enc.pointee.frame_size > 0 ? enc.pointee.frame_size : Self.assumedEncoderFrameSize
        let nChannels = enc.pointee.ch_layout.nb_channels

        while true {
            let available = av_audio_fifo_size(fifo)
            let chunkSize: Int32
            if available >= frameSize {
                chunkSize = frameSize
            } else if !requireFull && available > 0 {
                chunkSize = available
            } else {
                break
            }

            // Reuse scratchEncFrame (ensuring writable buffers via av_frame_make_writable before FIFO read).
            guard let of = prepareScratchEncFrame(enc: enc, chunkSize: chunkSize) else { break }

            // FIFO read into the frame's data planes: interleaved uses data[0], planar uses data[0..N-1]
            // (data[] suffices: EAC3 caps 6 / FLAC 8 ch, below the 8-plane extended_data threshold, and PCM is packed).
            // av_audio_fifo_read takes void **data and respects the FIFO's format to fan out or not.
            let isPlanar = av_sample_fmt_is_planar(pcmSampleFmt) != 0
            let planes = isPlanar ? Int(nChannels) : 1
            let readSamples = withUnsafeMutablePointer(to: &of.pointee.data) { dataPtr in
                dataPtr.withMemoryRebound(to: UnsafeMutableRawPointer?.self, capacity: planes) { rebound in
                    av_audio_fifo_read(fifo, rebound, chunkSize)
                }
            }
            if readSamples <= 0 { break }
            of.pointee.nb_samples = readSamples
            of.pointee.pts = nextEncoderPTS
            nextEncoderPTS += Int64(readSamples)

            if outputCodecID == Self.pcmOutputCodecID {
                guard let packet = Self.packPCM24(
                    of.pointee.data.0, frames: Int(readSamples), channels: Int(nChannels), pts: of.pointee.pts
                ) else { break }
                outputBytesLifetime += Int64(packet.pointee.size)
                stats.packetsEmitted += 1
                results.append(packet)
                continue
            }

            // EOF is NOT exempt: a draining encoder here means the EOF-drain latch was bypassed (#99);
            // swallowing it starved the muxer of audio with zero diagnostics.
            let sendFrameRet = avcodec_send_frame(enc, of)
            if sendFrameRet < 0 {
                throw AudioBridgeError.sendFrameFailed(code: sendFrameRet)
            }

            // Drain the encoder for ready packets.
            while true {
                guard let outPkt = trackedPacketAlloc() else { break }
                let recvRet = avcodec_receive_packet(enc, outPkt)
                if recvRet == FFmpegErr.eagain || recvRet == FFmpegErr.eof {
                    var p: UnsafeMutablePointer<AVPacket>? = outPkt
                    trackedPacketFree(&p)
                    break
                }
                if recvRet < 0 {
                    stats.encodeErrors += 1
                    stats.lastEncodeErrorCode = recvRet
                    var p: UnsafeMutablePointer<AVPacket>? = outPkt
                    trackedPacketFree(&p)
                    break
                }
                outputBytesLifetime += Int64(outPkt.pointee.size)
                stats.packetsEmitted += 1
                results.append(outPkt)
            }
        }
    }
}

