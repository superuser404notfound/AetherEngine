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
    /// DTS:X decodes unless it goes over eight channels (`LoadOptions.audioBitstreamDecodesDTSX`).
    var decodesDTSX = false
    /// `LoadOptions.audioBitstreamIgnoresDialnorm`.
    var ignoresDialnorm = false
    /// Remote IO gets its undocumented media clock property (`LoadOptions.audioBitstreamMediaClock`).
    var namesMediaClock = false
    /// Whether eight-channel transports may go at all. Without the media clock property they reach the
    /// receiver as noise, so a load leaves them out: TrueHD decodes, DTS-HD goes in stereo.
    var allowsEightChannels = true
    /// What tvOS answered on this load when asked for a transport (`BitstreamOutput.routeCarries`). A
    /// refused one decodes. A granted one is no proof the samples arrive unchanged: a Sonos Beam behind a
    /// TV got eight channels granted and showed "Multichannel PCM 5.1" for them.
    var checkedTransports: [BitstreamTransport: Bool] = [:]

    static let off = BitstreamPassthroughPolicy()

    /// The load option, or AETHER_BITSTREAM_DTSHD_HBR for receiver tests with a build that does not set it.
    static func dtsHDOverHighBitRateRequested(by options: LoadOptions) -> Bool {
        options.audioBitstreamDTSHDHighBitRate
            || ProcessInfo.processInfo.environment["AETHER_BITSTREAM_DTSHD_HBR"] != nil
    }

    /// The load option, or AETHER_BITSTREAM_REMOTEIO_MEDIA_CLOCK for receiver tests with a build that does
    /// not set it. Always false without the `BitstreamMediaClock` trait, whose code is then not compiled.
    static func mediaClockRequested(by options: LoadOptions) -> Bool {
        #if BitstreamMediaClock
        options.audioBitstreamMediaClock
            || ProcessInfo.processInfo.environment["AETHER_BITSTREAM_REMOTEIO_MEDIA_CLOCK"] != nil
        #else
        false
        #endif
    }

    static let dtsXProfiles: Set<Int32> = [AV_PROFILE_DTS_HD_MA_X, AV_PROFILE_DTS_HD_MA_X_IMAX]
    static let dtsHDProfiles: Set<Int32> = [AV_PROFILE_DTS_HD_MA, AV_PROFILE_DTS_HD_HRA, AV_PROFILE_DTS_HD_MA_X,
                                            AV_PROFILE_DTS_HD_MA_X_IMAX]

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
                if codec == .dtsHD, keepsOffStereo(profile) { return nil }
            } else if keepsOffStereo(profile) {
                return nil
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
    /// TV mixes down. A refused DTS-HD transport steps down before the track decodes: eight channels to
    /// stereo at 192 kHz, then, with `.dts` in the set, the DTS core at the source rate, which a sink that
    /// only takes 48 kHz still decodes. DTS:X skips the stereo steps under `decodesDTSX`.
    func codec(for codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int) -> SpdifMuxer.Codec? {
        guard let codec = candidate(for: codecID, profile: profile, sampleRate: sampleRate) else { return nil }
        let rungs: [SpdifMuxer.Codec] = switch codec {
        case .dtsHDHighBitRate: keepsOffStereo(profile) ? [codec] : [codec, .dtsHD, .dts]
        case .dtsHD: [.dtsHD, .dts]
        default: [codec]
        }
        return rungs.first { rung in
            (rung != .dts || codecs.contains(.dts))
                && SoftwareBitstreamPassthrough.carries(rung, sourceSampleRate: sampleRate)
                && carries(rung, sampleRate: sampleRate)
        }
    }

    private func keepsOffStereo(_ profile: Int32) -> Bool {
        decodesDTSX && Self.dtsXProfiles.contains(profile)
    }

    private func carries(_ codec: SpdifMuxer.Codec, sampleRate: Int) -> Bool {
        let transport = codec.transport(sourceSampleRate: sampleRate)
        if transport.channels > 2, !allowsEightChannels { return false }
        return checkedTransports[transport] ?? (transport.channels <= 2)
    }

    /// Whether a load could send this codec: `codec` would, or its transport is one tvOS was not asked
    /// about yet, which a load asks before it decides. A preload cannot ask while another track plays.
    func mightSend(_ codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN, sampleRate: Int) -> Bool {
        guard let codec = candidate(for: codecID, profile: profile, sampleRate: sampleRate) else { return false }
        let transport = codec.transport(sourceSampleRate: sampleRate)
        let open = checkedTransports[transport] != false && (transport.channels <= 2 || allowsEightChannels)
        return open
            || self.codec(for: codecID, profile: profile, sampleRate: sampleRate) != nil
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
