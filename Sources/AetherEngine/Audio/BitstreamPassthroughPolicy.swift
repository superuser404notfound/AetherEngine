import AetherLibavcodec
import Foundation

/// A codec a host lets through to the receiver undecoded (`LoadOptions.audioBitstreamPassthroughCodecs`).
public enum BitstreamCodec: String, CaseIterable, Sendable, Hashable {
    case ac3, eac3
    /// DTS as its core. A DTS-HD track goes as its core too unless `.dtsHD` is in the set.
    case dts
    /// DTS-HD MA / HRA, DTS:X included, whole.
    case dtsHD
    /// TrueHD, Atmos included, whole.
    case trueHD

    /// What `audioBitstreamPassthrough` used to send: Dolby Digital, Dolby Digital Plus and the DTS core.
    public static let compressed: Set<BitstreamCodec> = [.ac3, .eac3, .dts]
    /// What `audioBitstreamPassthroughLossless` added: TrueHD and DTS-HD whole.
    public static let lossless: Set<BitstreamCodec> = [.dtsHD, .trueHD]
}

/// The PCM a codec's bursts travel as: rate and channel count the session has to run at.
struct BitstreamTransport: Hashable, Sendable, CustomStringConvertible {
    let sampleRate: Int
    let channels: Int
    var description: String { "\(channels)ch at \(sampleRate) Hz" }
}

/// Which codecs one load sends to the receiver as IEC 61937 bursts (`LoadOptions.audioBitstreamPassthroughCodecs`).
/// Every other codec, and these where the route cannot carry their transport, decodes as without the option.
struct BitstreamPassthroughPolicy: Sendable, Equatable {
    /// TrueHD goes in MAT over eight channels at 192 kHz, DTS-HD as type IV in stereo at 192 kHz. A DTS-HD
    /// track without `.dtsHD` goes as its core if `.dts` is in, and decodes otherwise.
    var codecs: Set<BitstreamCodec> = []
    var enabled: Bool { !codecs.isEmpty }
    /// DTS-HD over eight channels at 192 kHz (HDMI high bit rate) instead of stereo, through Remote IO
    /// (`LoadOptions.audioBitstreamDTSHDHighBitRate`). Where the eight channels are refused, DTS-HD goes
    /// in stereo.
    var dtsHDOverHighBitRate = false
    /// What tvOS answered on this load when asked for a transport (`BitstreamOutput.routeCarries`). A
    /// refused one decodes. A granted one is no proof the samples arrive unchanged: a Sonos Beam behind a
    /// TV got eight channels granted and showed "Multichannel PCM 5.1" for them.
    var checkedTransports: [BitstreamTransport: Bool] = [:]
    /// Streams of this item whose DTS-HD frames outgrew the stereo transport during playback, or that
    /// decoded as DTS:X: they decode unless DTS-HD goes over eight channels (`codec(for:)`).
    var stereoDTSHDDecodes: Set<Int32> = []

    static let off = BitstreamPassthroughPolicy()

    /// The load option, or AETHER_BITSTREAM_DTSHD_HBR for receiver tests with a build that does not set it.
    static func dtsHDOverHighBitRateRequested(by options: LoadOptions) -> Bool {
        options.audioBitstreamDTSHDHighBitRate
            || ProcessInfo.processInfo.environment["AETHER_BITSTREAM_DTSHD_HBR"] != nil
    }

    static let dtsHDProfiles: Set<Int32> = [AV_PROFILE_DTS_HD_MA, AV_PROFILE_DTS_HD_HRA, AV_PROFILE_DTS_HD_MA_X,
                                            AV_PROFILE_DTS_HD_MA_X_IMAX]
    static let dtsXProfiles: Set<Int32> = [AV_PROFILE_DTS_HD_MA_X, AV_PROFILE_DTS_HD_MA_X_IMAX]

    /// The stereo transport carries at most about 8170 bytes per 512-sample frame at 48 kHz, and the muxer
    /// sends the lossy core alone for every frame above that. DTS:X tracks were over it on 16 to 57 % of
    /// their frames (two films), so the receiver kept switching between DTS-HD and the core and dropped out;
    /// DTS-HD MA without X was never over (AE#1302, JordanDelorme). Decoded, the bed stays lossless, and
    /// with object rendering on the heights play too. Over eight channels a DTS:X frame fits whole.
    private func decodesOnStereo(profile: Int32, streamIndex: Int32?) -> Bool {
        Self.dtsXProfiles.contains(profile) || streamIndex.map(stereoDTSHDDecodes.contains) == true
    }

    /// The codec this policy would send, before the route is asked. DTS Express has no core and the muxer
    /// refuses its frames without a DTS-HD rate, so it decodes, as do source rates the muxer has no
    /// transport for.
    func candidate(for codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int) -> SpdifMuxer.Codec? {
        let codec: SpdifMuxer.Codec
        switch codecID {
        case AV_CODEC_ID_AC3 where codecs.contains(.ac3): codec = .ac3
        case AV_CODEC_ID_EAC3 where codecs.contains(.eac3): codec = .eac3
        case AV_CODEC_ID_DTS:
            guard profile != AV_PROFILE_DTS_EXPRESS else { return nil }
            if codecs.contains(.dtsHD), Self.dtsHDProfiles.contains(profile) {
                codec = dtsHDOverHighBitRate ? .dtsHDHighBitRate : .dtsHD
            } else if codecs.contains(.dts) {
                codec = .dts
            } else {
                return nil
            }
        case AV_CODEC_ID_TRUEHD where codecs.contains(.trueHD): codec = .trueHD
        default: return nil
        }
        return SoftwareBitstreamPassthrough.carries(codec, sourceSampleRate: sampleRate) ? codec : nil
    }

    /// The codec this load sends: the candidate, unless the route refused its transport. A transport not
    /// asked about counts as carried in stereo and as refused in eight channels, which a receiver behind a
    /// TV mixes down. DTS-HD over eight channels falls back to the stereo transport.
    /// DTS:X, and a stream that overflowed the stereo transport, decode instead of going in stereo.
    func codec(for codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int,
               streamIndex: Int32? = nil) -> SpdifMuxer.Codec? {
        guard let codec = candidate(for: codecID, profile: profile, sampleRate: sampleRate) else { return nil }
        let stereoDecodes = decodesOnStereo(profile: profile, streamIndex: streamIndex)
        if carries(codec, sampleRate: sampleRate) { return codec == .dtsHD && stereoDecodes ? nil : codec }
        if codec == .dtsHDHighBitRate, !stereoDecodes, carries(.dtsHD, sampleRate: sampleRate) { return .dtsHD }
        return nil
    }

    private func carries(_ codec: SpdifMuxer.Codec, sampleRate: Int) -> Bool {
        let transport = codec.transport(sourceSampleRate: sampleRate)
        return checkedTransports[transport] ?? (transport.channels <= 2)
    }

    /// Whether a load could send this codec: `codec` would, or its transport is one tvOS was not asked
    /// about yet, which a load asks before it decides. A preload cannot ask while another track plays.
    func mightSend(_ codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int,
                   streamIndex: Int32? = nil) -> Bool {
        guard let codec = candidate(for: codecID, profile: profile, sampleRate: sampleRate) else { return false }
        if codec == .dtsHD, decodesOnStereo(profile: profile, streamIndex: streamIndex) { return false }
        return checkedTransports[codec.transport(sourceSampleRate: sampleRate)] != false
            || self.codec(for: codecID, profile: profile, sampleRate: sampleRate, streamIndex: streamIndex) != nil
    }

    /// The same choices for a published track, read off its codec name and profile the way FFmpeg names
    /// the profiles the codec ID path reads ("DTS-HD MA", "DTS-HD MA + DTS:X", "DTS Express", ...). Not
    /// off `isDTSX`, which playback can set later: the factory only ever sees the codec parameters.
    func codec(for track: TrackInfo) -> SpdifMuxer.Codec? {
        Self.source(of: track).flatMap {
            codec(for: $0.id, profile: $0.profile, sampleRate: $0.rate, streamIndex: Int32(exactly: track.id))
        }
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
                : name.contains("DTS:X") ? (name.contains("IMAX") ? AV_PROFILE_DTS_HD_MA_X_IMAX : AV_PROFILE_DTS_HD_MA_X)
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

extension LoadOptions {
    /// Whether this load lets any codec through undecoded.
    var sendsAnyBitstream: Bool { !audioBitstreamPassthroughCodecs.isEmpty }
}
