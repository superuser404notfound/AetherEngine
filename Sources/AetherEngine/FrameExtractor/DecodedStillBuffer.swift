import CoreGraphics
import CoreVideo
import Foundation
import AetherLibavutil
import AetherLibswscale

/// The pixel buffer a decoded capture hands out next to its sRGB image, so a screenshot keeps the
/// video's depth and colour (AetherPlayer#22). Up to then the `.decoded` route, which Dolby Vision always
/// takes, had the picture in 10 bits and gave out only the 8-bit image.
enum DecodedStillBuffer {
    static func make(width: Int, height: Int, type: OSType) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, type, attributes as CFDictionary,
                                  &buffer) == kCVReturnSuccess else { return nil }
        return buffer
    }

    /// `frame` at source size with its colour, aspect and HDR10 attachments. A frame in main memory, not
    /// a VideoToolbox one. Dolby Vision without a displayable base layer (`isDolbyVisionNoBaseLayer`) is
    /// reshaped to BT.2020 PQ, and is nil without its RPU or its trait: the planes alone are no picture.
    /// Also nil for grey and RGB pictures. `sws_scale` picks their range and matrix by itself, and the
    /// buffer would not say what is in it.
    ///
    /// `hdr10` is the static metadata in force at this frame, attached to a PQ one.
    static func buffer(from frame: UnsafeMutablePointer<AVFrame>, sar: AVRational,
                       isDolbyVisionNoBaseLayer: Bool, hdr10: HDR10StaticMetadataSEI.Values = .none) -> CVPixelBuffer? {
        let made = isDolbyVisionNoBaseLayer ? reshaped(frame) : copied(frame, hdr10: hdr10)
        guard let made else { return nil }
        if sar.num > 0, sar.den > 0, sar.num != sar.den {
            CVBufferSetAttachment(made, kCVImageBufferPixelAspectRatioKey, [
                kCVImageBufferPixelAspectRatioHorizontalSpacingKey: Int(sar.num),
                kCVImageBufferPixelAspectRatioVerticalSpacingKey: Int(sar.den),
            ] as CFDictionary, .shouldPropagate)
        }
        SoftwareVideoDecoder.attachChromaLocation(frame.pointee.chroma_location, to: made)
        return made
    }

    private static func reshaped(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        #if DolbyVisionStillReshaping
        guard let buffer = DolbyVisionStillConverter.makePQBuffer(frame: frame) else { return nil }
        attach(ColorAttachments.Tags(primaries: kCVImageBufferColorPrimaries_ITU_R_2020,
                                     transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                                     matrix: kCVImageBufferYCbCrMatrix_ITU_R_2020), to: buffer)
        return buffer
        #else
        return nil
        #endif
    }

    private static func copied(_ frame: UnsafeMutablePointer<AVFrame>, hdr10: HDR10StaticMetadataSEI.Values) -> CVPixelBuffer? {
        guard let layout = av_pix_fmt_desc_get(AVPixelFormat(rawValue: frame.pointee.format)),
              layout.pointee.nb_components >= 3,
              layout.pointee.flags & UInt64(AV_PIX_FMT_FLAG_RGB) == 0 else { return nil }
        let format = SoftwareVideoDecoder.outputFormat(
            pixelFormat: frame.pointee.format, colorRange: frame.pointee.color_range,
            streamIs10Bit: ColorAttachments.isHDRTransfer(frame.pointee.color_trc))
        let width = frame.pointee.width, height = frame.pointee.height
        guard width > 0, height > 0,
              let buffer = make(width: Int(width), height: Int(height), type: format.pixelFormatType),
              let scaler = sws_getContext(width, height, AVPixelFormat(rawValue: frame.pointee.format),
                                          width, height, format.swscaleFormat,
                                          Int32(SWS_BICUBIC.rawValue), nil, nil, nil) else { return nil }
        defer { sws_freeContext(scaler) }
        SoftwareVideoDecoder.scale(frame, into: buffer, with: scaler)
        let tags = ColorAttachments.presented(ColorDescription(frame: frame))
        attach(tags, to: buffer)
        // As on the decoders' own frames: SDR also names its colour space, PQ its static metadata.
        if !ColorAttachments.isHDRTransfer(frame.pointee.color_trc), let space = ColorAttachments.colorSpace(for: tags) {
            CVBufferSetAttachment(buffer, kCVImageBufferCGColorSpaceKey, space, .shouldPropagate)
        }
        if frame.pointee.color_trc == AVCOL_TRC_SMPTE2084 {
            SoftwareVideoDecoder.setHDR10(hdr10, on: buffer)
        }
        return buffer
    }

    private static func attach(_ tags: ColorAttachments.Tags, to buffer: CVPixelBuffer) {
        CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, tags.primaries, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, tags.transfer, .shouldPropagate)
        CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, tags.matrix, .shouldPropagate)
    }
}
