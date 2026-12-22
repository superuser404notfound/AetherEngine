import Foundation
import AetherLibavcodec
import AetherLibavformat

/// HEVC Dolby Vision on a decoder that hands out its own frames (the software host).
///
/// VideoToolbox puts the RPU on every frame it decodes, on the buffer and its IOSurface, but only when the
/// format description carries the stream's Dolby Vision record next to the `hvcC`. Measured on macOS 27 with
/// the 8.1 pulse clip: 0 of 400 frames without the record, 400 of 400 with it.
struct HEVCDolbyVision: Equatable {
    /// `dvvC` payload for the format description's sample-description atoms.
    let record: Data
    /// A Profile 7 stream: each packet goes to VideoToolbox as single-layer 8.1.
    let convertsProfile7: Bool

    static let atomName = "dvvC"

    /// Nil for anything but Profile 7 and 8.1. Profile 5 has no base layer to fall back on (#176), and the
    /// HLG base of 8.4 is unmeasured.
    init?(profile: Int, compatibilityID: Int, level: Int) {
        guard profile == 7 || (profile == 8 && compatibilityID == 1) else { return nil }
        convertsProfile7 = profile == 7
        record = Self.profile81Record(level: level)
    }

    init?(stream: UnsafeMutablePointer<AVStream>) {
        guard let codecpar = stream.pointee.codecpar, codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              codecpar.pointee.color_trc == AVCOL_TRC_SMPTE2084,
              let dv = AetherEngine.dvConfig(stream: stream) else { return nil }
        self.init(profile: dv.profile, compatibilityID: dv.blCompatID, level: AetherEngine.dvLevel(stream: stream) ?? 6)
    }

    /// DOVIDecoderConfigurationRecord: version 1.0, profile 8, RPU and base layer present, compatibility 1.
    static func profile81Record(level: Int) -> Data {
        let level = UInt8(clamping: min(max(level, 1), 13))
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes[0] = 1
        bytes[2] = 8 << 1 | level >> 5
        bytes[3] = level << 3 | 0b101
        bytes[4] = 1 << 4
        return Data(bytes)
    }
}
