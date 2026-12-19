import AetherLibavcodec
import Foundation

/// The PCM a codec's bursts travel as: rate and channel count the session has to run at.
struct BitstreamTransport: Hashable, Sendable, CustomStringConvertible {
    let sampleRate: Int
    let channels: Int
    var description: String { "\(channels)ch at \(sampleRate) Hz" }
}

/// Which codecs one load sends to the receiver as IEC 61937 bursts (`LoadOptions.audioBitstreamPassthrough`
/// and `.audioBitstreamPassthroughLossless`). Every other codec, and these where the route cannot carry
/// their transport, decodes as without the option.
struct BitstreamPassthroughPolicy: Sendable, Equatable {
    var enabled = false
    /// TrueHD (MAT, eight channels at 192 kHz) and DTS-HD MA / HRA (type IV, stereo at 192 kHz) whole.
    /// Without it DTS goes as its core and TrueHD decodes.
    var lossless = false
    /// DTS-HD over eight channels at 192 kHz (HDMI high bit rate) instead of stereo, through Remote IO.
    /// Fits the DTS:X peaks the stereo transport sends as core. A Samsung HW-Q990F took it, two Denons
    /// (AVR-X1700H, X1800H) took no burst in eight-channel PCM at all (AE#1302). Test-only for now:
    /// AETHER_BITSTREAM_DTSHD_HBR.
    var dtsHDOverHighBitRate = false
    /// What tvOS answered on this load when asked for a transport (`BitstreamOutput.routeCarries`). A
    /// refused one decodes. A granted one is no proof the samples arrive unchanged: a Sonos Beam behind a
    /// TV got eight channels granted and showed "Multichannel PCM 5.1" for them.
    var checkedTransports: [BitstreamTransport: Bool] = [:]

    static let off = BitstreamPassthroughPolicy()

    static var dtsHDOverHighBitRateRequested: Bool {
        ProcessInfo.processInfo.environment["AETHER_BITSTREAM_DTSHD_HBR"] != nil
    }

    static let dtsHDProfiles: Set<Int32> = [AV_PROFILE_DTS_HD_MA, AV_PROFILE_DTS_HD_HRA, AV_PROFILE_DTS_HD_MA_X,
                                            AV_PROFILE_DTS_HD_MA_X_IMAX]

    /// The codec this policy would send, before the route is asked. DTS Express has no core and the muxer
    /// refuses its frames without a DTS-HD rate, so it decodes, as do source rates the muxer has no
    /// transport for.
    func candidate(for codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int) -> SpdifMuxer.Codec? {
        guard enabled else { return nil }
        let codec: SpdifMuxer.Codec
        switch codecID {
        case AV_CODEC_ID_AC3: codec = .ac3
        case AV_CODEC_ID_EAC3: codec = .eac3
        case AV_CODEC_ID_DTS:
            guard profile != AV_PROFILE_DTS_EXPRESS else { return nil }
            codec = !lossless || !Self.dtsHDProfiles.contains(profile) ? .dts
                : dtsHDOverHighBitRate ? .dtsHDHighBitRate : .dtsHD
        case AV_CODEC_ID_TRUEHD:
            guard lossless else { return nil }
            codec = .trueHD
        default: return nil
        }
        return SoftwareBitstreamPassthrough.carries(codec, sourceSampleRate: sampleRate) ? codec : nil
    }

    /// The codec this load sends: the candidate, unless the route refused its transport. A transport not
    /// asked about counts as carried in stereo and as refused in eight channels, which a receiver behind a
    /// TV mixes down.
    func codec(for codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int) -> SpdifMuxer.Codec? {
        guard let codec = candidate(for: codecID, profile: profile, sampleRate: sampleRate) else { return nil }
        let transport = codec.transport(sourceSampleRate: sampleRate)
        return (checkedTransports[transport] ?? (transport.channels <= 2)) ? codec : nil
    }

    /// Whether a load could send this codec: `codec` would, or its transport is one tvOS was not asked
    /// about yet, which a load asks before it decides. A preload cannot ask while another track plays.
    func mightSend(_ codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int) -> Bool {
        guard let codec = candidate(for: codecID, profile: profile, sampleRate: sampleRate) else { return false }
        return checkedTransports[codec.transport(sourceSampleRate: sampleRate)] != false
    }

    /// The same choices for a published track, read off its codec name and profile the way FFmpeg names
    /// the profiles the codec ID path reads ("DTS-HD MA", "DTS-HD MA + DTS:X", "DTS Express", ...). Not
    /// off `isDTSX`, which playback can set later: the factory only ever sees the codec parameters.
    func codec(for track: TrackInfo) -> SpdifMuxer.Codec? {
        Self.source(of: track).flatMap { codec(for: $0.id, profile: $0.profile, sampleRate: $0.rate) }
    }

    func candidate(for track: TrackInfo) -> SpdifMuxer.Codec? {
        Self.source(of: track).flatMap { candidate(for: $0.id, profile: $0.profile, sampleRate: $0.rate) }
    }

    static func source(of track: TrackInfo) -> (id: AVCodecID, profile: Int32, rate: Int)? {
        let rate = track.sampleRate > 0 ? track.sampleRate : 48_000
        switch track.codec.lowercased() {
        case "ac3": return (AV_CODEC_ID_AC3, AV_PROFILE_UNKNOWN, rate)
        case "eac3": return (AV_CODEC_ID_EAC3, AV_PROFILE_UNKNOWN, rate)
        case "truehd": return (AV_CODEC_ID_TRUEHD, AV_PROFILE_UNKNOWN, rate)
        case "dts", "dca":
            let name = (track.profile ?? "").uppercased()
            let profile: Int32 = name.contains("EXPRESS") ? AV_PROFILE_DTS_EXPRESS
                : name.contains("HD") ? AV_PROFILE_DTS_HD_MA : AV_PROFILE_DTS
            return (AV_CODEC_ID_DTS, profile, rate)
        default: return nil
        }
    }
}

extension SpdifMuxer.Codec {
    func transport(sourceSampleRate: Int) -> BitstreamTransport {
        BitstreamTransport(sampleRate: outputSampleRate(sourceSampleRate: sourceSampleRate), channels: channels)
    }
}
