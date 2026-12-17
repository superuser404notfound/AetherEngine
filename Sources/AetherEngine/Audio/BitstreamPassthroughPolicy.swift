import AetherLibavcodec

/// Which codecs one load sends to the receiver as IEC 61937 bursts (`LoadOptions.audioBitstreamPassthrough`
/// and `.audioBitstreamPassthroughLossless`). Every other codec, and these on a route that cannot carry
/// them, decodes as without the option.
struct BitstreamPassthroughPolicy: Sendable, Equatable {
    var enabled = false
    /// TrueHD (MAT, eight channels at 192 kHz) and DTS-HD MA / HRA (type IV, stereo at 192 kHz) whole.
    /// Without it DTS goes as its core and TrueHD decodes.
    var lossless = false
    /// tvOS granted the eight output channels TrueHD's transport needs (`BitstreamOutput.grantsEightChannels`).
    /// A granted count does not prove the samples arrive unchanged: a Sonos Beam behind a TV got 8 granted
    /// and showed "Multichannel PCM 5.1" for them. A refused one proves they cannot.
    var eightChannels = false

    static let off = BitstreamPassthroughPolicy()

    static let dtsHDProfiles: Set<Int32> = [AV_PROFILE_DTS_HD_MA, AV_PROFILE_DTS_HD_HRA, AV_PROFILE_DTS_HD_MA_X,
                                            AV_PROFILE_DTS_HD_MA_X_IMAX]

    func codec(for codecID: AVCodecID, profile: Int32 = AV_PROFILE_UNKNOWN) -> SpdifMuxer.Codec? {
        guard enabled else { return nil }
        switch codecID {
        case AV_CODEC_ID_AC3: return .ac3
        case AV_CODEC_ID_EAC3: return .eac3
        case AV_CODEC_ID_DTS: return lossless && Self.dtsHDProfiles.contains(profile) ? .dtsHD : .dts
        case AV_CODEC_ID_TRUEHD: return lossless && eightChannels ? .trueHD : nil
        default: return nil
        }
    }

    /// The same choice for a published track, read off its codec name and profile.
    func codec(for track: TrackInfo) -> SpdifMuxer.Codec? {
        guard enabled else { return nil }
        switch track.codec.lowercased() {
        case "ac3": return .ac3
        case "eac3": return .eac3
        case "dts", "dca":
            let hd = track.isDTSX || (track.profile ?? "").uppercased().contains("HD")
            return lossless && hd ? .dtsHD : .dts
        case "truehd", "mlp": return lossless && eightChannels ? .trueHD : nil
        default: return nil
        }
    }

    /// Whether a lossless policy would send this codec whole if eight channels were granted, so the
    /// engine knows when asking tvOS for them is worth it.
    static func wantsEightChannels(codecID: AVCodecID) -> Bool { codecID == AV_CODEC_ID_TRUEHD }
}
