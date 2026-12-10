import AudioToolbox
import AetherLibavcodec
import AetherLibavutil

/// A linear PCM source that is a 7.1.4 or 9.1.6 Atmos bed, speaker for speaker. The bridge (as 24-bit PCM)
/// and the software decode (as float) carry it at its full width, instead of playing it as stereo.
///
/// Such a track is what a server writes when it renders TrueHD Atmos or DTS:X to a speaker bed itself and
/// serves the bed in place of the object track. It needs none of the object-audio traits: the engine only
/// reorders and repacks it, into exactly the format its own rendered bed leaves in (`PCMBedPacker`), which
/// reaches an HDMI receiver as Dolby Atmos with every channel on its own speaker (see `SpatialBedFormat`).
///
/// | Accepted | |
/// |---|---|
/// | codec | linear PCM: `pcm_s16le/be`, `pcm_s24le/be`, `pcm_s32le/be`, `pcm_f32le/be`, `pcm_f64le/be` |
/// | speakers | exactly those of `SpatialSpeakerLayout.l714` or `.l916` (9.1.6 with wides), in any order |
///
/// Only with `AudioBridgeMode.lossless`, the mode whose sink takes multichannel PCM. Under
/// `.surroundCompat` (a soundbar or basic AVR) such a track plays as stereo, as before, with the reason in
/// the log; on the AVPlayer route and on the software host alike.
///
/// Anything else above 8 channels plays as stereo, as before, with the reason in the log. Two refusals
/// are common. An unspecified order: Matroska stores only a channel count for PCM, so a 12-channel `A_PCM`
/// track arrives without speaker names (MP4 or MOV with a `chnl` box carries them). And FFmpeg's own
/// `9.1.6`, which names its extra front pair FLC/FRC where the Atmos bed has wides (WL/WR).
enum WidePCMLayout {

    /// The beds carried: the ones the engine already emits as PCM for its own object renderer, at the
    /// two widths measured on a device.
    static let beds: [SpatialSpeakerLayout] = [.l714, .l916]

    /// The widest layout carried: 9.1.6.
    static let maxChannels: Int32 = 16

    /// The rate a carried bed leaves at, whatever the source's: the engine's own rendered bed is 48 kHz
    /// (`ObjectAudioRendering.sampleRate`), and no other rate was measured reaching a receiver as Atmos.
    static let sampleRate = Int32(ObjectAudioRendering.sampleRate)

    /// The PCM codecs whose samples are the speakers' samples, nothing companded or framed.
    static let linearPCMCodecs: [AVCodecID] = [
        AV_CODEC_ID_PCM_S16LE, AV_CODEC_ID_PCM_S16BE, AV_CODEC_ID_PCM_S24LE, AV_CODEC_ID_PCM_S24BE,
        AV_CODEC_ID_PCM_S32LE, AV_CODEC_ID_PCM_S32BE, AV_CODEC_ID_PCM_F32LE, AV_CODEC_ID_PCM_F32BE,
        AV_CODEC_ID_PCM_F64LE, AV_CODEC_ID_PCM_F64BE,
    ]

    enum Verdict: Equatable {
        /// 8 channels or fewer: not this type's business, every existing rule applies unchanged.
        case notWide
        /// Carried at full width as this bed.
        case carried(SpatialSpeakerLayout)
        /// Above 8 channels and not carried; the reason is the log line's.
        case refused(String)
    }

    /// The one rule every path asks: the layout and codec, then the bridge mode.
    static func verdict(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>, mode: AudioBridgeMode) -> Verdict {
        let verdict = layoutVerdict(codecID: codecID, layout: layout)
        guard case .carried(let bed) = verdict, mode != .lossless else { return verdict }
        return .refused("a \(bed.rawValue) PCM bed keeps its width only with audioBridgeMode lossless (this load is \(mode.rawValue))")
    }

    private static func layoutVerdict(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>) -> Verdict {
        let count = layout.pointee.nb_channels
        guard count > 8 else { return .notWide }
        let name = avcodec_get_name(codecID).map { String(cString: $0) } ?? "codec \(codecID.rawValue)"
        guard linearPCMCodecs.contains(codecID) else {
            return .refused("\(name) is not linear PCM")
        }
        guard layout.pointee.order == AV_CHANNEL_ORDER_NATIVE || layout.pointee.order == AV_CHANNEL_ORDER_CUSTOM else {
            return .refused("the container names no speakers (channel order \(layout.pointee.order.rawValue); "
                            + "Matroska PCM never does, MP4 or MOV with a chnl box does)")
        }
        guard let bed = matchingBed(layout) else {
            return .refused("its \(count) speakers (\(Demuxer.channelLayoutDescription(layout) ?? "?")) "
                            + "are not a 7.1.4 or a 9.1.6 bed with wides")
        }
        return .carried(bed)
    }

    /// The bed a carried track plays as; nil for any other.
    static func bed(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>, mode: AudioBridgeMode) -> SpatialSpeakerLayout? {
        if case .carried(let bed) = verdict(codecID: codecID, layout: layout, mode: mode) { return bed }
        return nil
    }

    static func carries(codecID: AVCodecID, layout: UnsafePointer<AVChannelLayout>, mode: AudioBridgeMode) -> Bool {
        bed(codecID: codecID, layout: layout, mode: mode) != nil
    }

    /// Whether a PCM decode of this track keeps more than 8 channels: carried, and not folded by shaping.
    static func decodesWide(_ codecpar: UnsafeMutablePointer<AVCodecParameters>, shaping: AudioShaping,
                            mode: AudioBridgeMode) -> Bool {
        keepsWidth(under: shaping, sourceChannels: codecpar.pointee.ch_layout.nb_channels)
            && carries(codecID: codecpar.pointee.codec_id, layout: &codecpar.pointee.ch_layout, mode: mode)
    }

    /// Whether a carried bed of `sourceChannels` stays a bed under `shaping`. Dialogue lift, night mode and
    /// loudness run on the bed itself, heights included; only a channel cap or binaural folds it, and then
    /// to the count they ask for. Before, any active shaping folded the bed to 7.1, which also dropped the
    /// Atmos activator, so a Sonos Arc on a 2-channel PCM route played the shaped 7.1 as stereo.
    static func keepsWidth(under shaping: AudioShaping, sourceChannels: Int32) -> Bool {
        !shaping.isActive || shaping.outputChannels(forSource: sourceChannels) == sourceChannels
    }

    /// The bed whose speakers `layout` names exactly, each once, in any order. FFmpeg's own `7.1.4` is
    /// the 7.1.4 bed in another order.
    static func matchingBed(_ layout: UnsafePointer<AVChannelLayout>) -> SpatialSpeakerLayout? {
        let count = Int(layout.pointee.nb_channels)
        let channels = Set(channelsInOrder(layout).map(\.rawValue))
        guard channels.count == count else { return nil }
        return beds.first { bed in
            bed.channelCount == count && Set(bed.speakers.map(\.avChannel.rawValue)) == channels
        }
    }

    /// The bed's own layout: CoreAudio's order for its `kAudioChannelLayoutTag_Atmos_*` tag, the order
    /// `PCMBedPacker.makeCodecpar` writes. A carried track leaves in it.
    static func outputLayout(for bed: SpatialSpeakerLayout, into layout: inout AVChannelLayout) {
        av_channel_layout_uninit(&layout)
        guard av_channel_layout_custom_init(&layout, Int32(bed.channelCount)) >= 0 else { return }
        for (i, speaker) in bed.speakers.enumerated() { layout.u.map[i].id = speaker.avChannel }
    }

    /// Whether two layouts name the same speakers, in any order.
    static func sameSpeakers(_ a: UnsafePointer<AVChannelLayout>, _ b: UnsafePointer<AVChannelLayout>) -> Bool {
        guard a.pointee.nb_channels == b.pointee.nb_channels,
              a.pointee.order != AV_CHANNEL_ORDER_UNSPEC, b.pointee.order != AV_CHANNEL_ORDER_UNSPEC else { return false }
        return Set(channelsInOrder(a).map(\.rawValue)) == Set(channelsInOrder(b).map(\.rawValue))
    }

    static func channelsInOrder(_ layout: UnsafePointer<AVChannelLayout>) -> [AVChannel] {
        (0..<Int(layout.pointee.nb_channels)).map { av_channel_layout_channel_from_index(layout, UInt32($0)) }
    }
}
