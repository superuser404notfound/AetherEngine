import CoreMedia
import VideoToolbox
import Foundation
import AetherLibavcodec
import AetherLibavformat

/// HEVC Dolby Vision on a decoder that hands out its own frames (the software host).
///
/// VideoToolbox puts the RPU on every frame it decodes, on the buffer and its IOSurface, but only when the
/// format description carries the stream's Dolby Vision record next to the `hvcC`. Measured on macOS 27: no
/// frame without the record, every frame with it (8.1, 8.4, 5). Put into an `AVSampleBufferDisplayLayer`,
/// those frames came out pixel for pixel like AVPlayer's, on three scenes of Dolby's "Patterns of Nature".
struct HEVCDolbyVision: Equatable {
    enum Kind: Equatable {
        /// HDR10 base (8.1).
        case hdr10Base
        /// HLG base (8.4).
        case hlgBase
        /// Two layers, HDR10 base. Each packet goes to VideoToolbox as single-layer 8.1.
        case profile7
        /// Profile 5: IPT, no base layer. VideoToolbox attaches the RPU only under the `dvh1` codec type, and
        /// leaves primaries and matrix off the frame, which is how the compositor knows it is IPT.
        case ipt
    }

    let kind: Kind
    let level: Int

    var convertsProfile7: Bool { kind == .profile7 }
    var codecType: CMVideoCodecType {
        kind == .ipt ? kCMVideoCodecType_DolbyVisionHEVC : kCMVideoCodecType_HEVC
    }
    var atomName: String { kind == .ipt ? "dvcC" : "dvvC" }
    var label: String {
        switch kind {
        case .hdr10Base: return "8.1"
        case .hlgBase: return "8.4"
        case .profile7: return "7 as 8.1"
        case .ipt: return "5"
        }
    }

    init?(profile: Int, compatibilityID: Int, level: Int) {
        switch (profile, compatibilityID) {
        case (8, 1): kind = .hdr10Base
        case (8, 4): kind = .hlgBase
        case (7, _): kind = .profile7
        case (5, _): kind = .ipt
        default: return nil
        }
        self.level = min(max(level, 1), 13)
    }

    /// Nil as well when the picture contradicts the record: a base layer needs its transfer in the VUI, and a
    /// Profile 5 record over a declared YCbCr base is a mislabelled 7 or 8 (`dolbyVisionBaseLayerIsPresentable`).
    /// Profile 5 is full range. Where its VUI does not say so, VideoToolbox stretches the values and clips
    /// black (measured with the flag cleared, a `FullRangeVideo` extension does not help).
    init?(stream: UnsafeMutablePointer<AVStream>) {
        guard let codecpar = stream.pointee.codecpar, codecpar.pointee.codec_id == AV_CODEC_ID_HEVC,
              let dv = AetherEngine.dvConfig(stream: stream) else { return nil }
        self.init(profile: dv.profile, compatibilityID: dv.blCompatID, level: AetherEngine.dvLevel(stream: stream) ?? 6)
        let transfer = codecpar.pointee.color_trc
        switch kind {
        case .hdr10Base, .profile7: guard transfer == AVCOL_TRC_SMPTE2084 else { return nil }
        case .hlgBase: guard transfer == AVCOL_TRC_ARIB_STD_B67 else { return nil }
        case .ipt: guard codecpar.pointee.color_range == AVCOL_RANGE_JPEG,
                codecpar.pointee.color_space == AVCOL_SPC_UNSPECIFIED
                || codecpar.pointee.color_space == AVCOL_SPC_IPT_C2 else { return nil }
        }
    }

    /// Whether the software host can show this Profile 5 stream: the picture is IPT by every sign it gives, and
    /// VideoToolbox opens both the plain session the host asks for first and the Dolby Vision one. Asked before
    /// the stream leaves the native route. False on a simulator, for Annex-B extradata and for parameter sets
    /// that are only in-band.
    static func opensProfile5(stream: UnsafeMutablePointer<AVStream>) -> Bool {
        guard let codecpar = stream.pointee.codecpar, let dolbyVision = HEVCDolbyVision(stream: stream),
              dolbyVision.kind == .ipt, VTCapabilityProbe.opensHardwareDecoder(codecpar: codecpar),
              let configuration = try? VideoToolboxVideoFormat.make(stream: stream, dolbyVision: dolbyVision)
        else { return false }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault, codecType: configuration.codecType, width: codecpar.pointee.width,
            height: codecpar.pointee.height, extensions: configuration.extensions, formatDescriptionOut: &format
        ) == noErr, let format else { return false }
        let hardware: NSDictionary = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: format, decoderSpecification: hardware,
            imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session)
        if let session { VTDecompressionSessionInvalidate(session) }
        EngineLog.emit("[VTProbe] Dolby Vision 5 session -> \(session != nil) (status=\(status))", category: .engine)
        return session != nil
    }

    /// DOVIDecoderConfigurationRecord, version 1.0, RPU and base layer present.
    var record: Data {
        let profile: UInt8 = kind == .ipt ? 5 : 8
        let compatibility: UInt8 = switch kind {
        case .hdr10Base, .profile7: 1
        case .hlgBase: 4
        case .ipt: 0
        }
        var bytes = [UInt8](repeating: 0, count: 24)
        bytes[0] = 1
        bytes[2] = profile << 1 | UInt8(level) >> 5
        bytes[3] = UInt8(level) << 3 | 0b101
        bytes[4] = compatibility << 4
        return Data(bytes)
    }
}
