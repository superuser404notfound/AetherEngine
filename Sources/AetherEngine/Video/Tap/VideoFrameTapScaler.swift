import CoreVideo
import Foundation
import VideoToolbox

/// Decoder buffer to a small, tightly packed sRGB picture (AE#1383). Used from one queue.
///
/// VideoToolbox shrinks to a multiple of the wanted size in 10-bit Y'CbCr, whatever the source format. Each
/// pixel of the result is the mean of its block there, converted by `VideoFrameTapColour`. VideoToolbox
/// skips lines when it shrinks a 4K frame thirty times in one go, and an ambient light would flicker with
/// every fine pattern that moves, so the last step is a real average.
final class VideoFrameTapScaler {

    struct ColourTags: Equatable {
        let transfer: CFTypeRef
        let primaries: CFTypeRef
        let matrix: CFTypeRef

        static func == (a: ColourTags, b: ColourTags) -> Bool {
            CFEqual(a.transfer, b.transfer) && CFEqual(a.primaries, b.primaries) && CFEqual(a.matrix, b.matrix)
        }
    }

    private var session: VTPixelTransferSession?
    private var intermediate: CVPixelBuffer?
    private var tags: ColourTags?
    private var colour: VideoFrameTapColour?

    deinit { if let session { VTPixelTransferSessionInvalidate(session) } }

    func scale(_ source: CVPixelBuffer, maxWidth: Int) -> (width: Int, height: Int, rgba: Data)? {
        // The part the player shows: a declared picture area (AE#1260) reaches the buffer as its aperture.
        let shown = CVImageBufferGetCleanRect(source).size
        let sourceWidth = Int(shown.width), sourceHeight = Int(shown.height)
        guard sourceWidth > 0, sourceHeight > 0, maxWidth > 0 else { return nil }
        let (width, height) = FrameDecodeContext.displayDimensions(
            srcW: sourceWidth, srcH: sourceHeight,
            sar: SoftwareStillExtractor.sampleAspect(of: source), targetWidth: maxWidth)
        let block = Self.block(width: width, sourceWidth: sourceWidth)
        guard let small = shrink(source, width: width * block, height: height * block), let colour else { return nil }
        return average(small, width: width, height: height, block: block, colour: colour).map { (width, height, $0) }
    }

    /// Samples per side averaged into one pixel. Always even, the chroma has half of them.
    static func block(width: Int, sourceWidth: Int) -> Int {
        [8, 4].first { width * $0 <= min(sourceWidth, 1024) } ?? 2
    }

    private func average(_ small: CVPixelBuffer, width: Int, height: Int, block: Int,
                         colour: VideoFrameTapColour) -> Data? {
        guard CVPixelBufferLockBaseAddress(small, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(small, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(small, 0)?.assumingMemoryBound(to: UInt16.self),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(small, 1)?.assumingMemoryBound(to: UInt16.self)
        else { return nil }
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(small, 0) / 2
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(small, 1) / 2
        let half = block / 2
        let lumaCount = Double(block * block), chromaCount = Double(half * half)
        var rgba = Data(count: width * height * 4)
        rgba.withUnsafeMutableBytes { bytes in
            let out = bytes.bindMemory(to: UInt8.self)
            var o = 0
            for y in 0..<height {
                for x in 0..<width {
                    var ySum = 0, cbSum = 0, crSum = 0
                    var line = luma + y * block * lumaStride + x * block
                    for _ in 0..<block {
                        for i in 0..<block { ySum &+= Int(line[i]) }
                        line += lumaStride
                    }
                    line = chroma + y * half * chromaStride + x * block
                    for _ in 0..<half {
                        for i in 0..<half { cbSum &+= Int(line[2 * i]); crSum &+= Int(line[2 * i + 1]) }
                        line += chromaStride
                    }
                    // The ten bits sit at the top of each sample; video range is 64...940 and 512 +- 448.
                    let (r, g, b) = colour.srgb(y: (Double(ySum) / lumaCount / 64 - 64) / 876,
                                                cb: (Double(cbSum) / chromaCount / 64 - 512) / 896,
                                                cr: (Double(crSum) / chromaCount / 64 - 512) / 896)
                    out[o] = r; out[o + 1] = g; out[o + 2] = b; out[o + 3] = 255
                    o += 4
                }
            }
        }
        return rgba
    }

    private func shrink(_ source: CVPixelBuffer, width: Int, height: Int) -> CVPixelBuffer? {
        if session == nil {
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
            if let session {
                VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode,
                                     value: kVTScalingMode_CropSourceToCleanAperture)
            }
        }
        guard let session else { return nil }
        // The buffer is tagged once per colour and size: tagging it again makes the session set itself up again.
        let sourceTags = Self.tags(of: source)
        let fits = intermediate.map { CVPixelBufferGetWidth($0) == width && CVPixelBufferGetHeight($0) == height } ?? false
        if !fits || tags != sourceTags {
            let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
            intermediate = nil
            CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                attributes as CFDictionary, &intermediate)
            guard let intermediate else { return nil }
            CVBufferSetAttachment(intermediate, kCVImageBufferTransferFunctionKey, sourceTags.transfer, .shouldPropagate)
            CVBufferSetAttachment(intermediate, kCVImageBufferColorPrimariesKey, sourceTags.primaries, .shouldPropagate)
            CVBufferSetAttachment(intermediate, kCVImageBufferYCbCrMatrixKey, sourceTags.matrix, .shouldPropagate)
            if tags != sourceTags || colour == nil { colour = VideoFrameTapColour(tags: sourceTags) }
            tags = sourceTags
        }
        guard let intermediate,
              VTPixelTransferSessionTransferImage(session, from: source, to: intermediate) == noErr else { return nil }
        return intermediate
    }

    /// The source's colour tags. A frame without a matrix (a composed Dolby Vision frame, an RGB one)
    /// gets the one its transfer function implies.
    static func tags(of buffer: CVPixelBuffer) -> ColourTags {
        func tag(_ key: CFString) -> CFTypeRef? { CVBufferCopyAttachment(buffer, key, nil) }
        let transfer = tag(kCVImageBufferTransferFunctionKey) ?? kCVImageBufferTransferFunction_ITU_R_709_2
        let isHDR = CFEqual(transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
            || CFEqual(transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG)
        return ColourTags(
            transfer: transfer,
            primaries: tag(kCVImageBufferColorPrimariesKey)
                ?? (isHDR ? kCVImageBufferColorPrimaries_ITU_R_2020 : kCVImageBufferColorPrimaries_ITU_R_709_2),
            matrix: tag(kCVImageBufferYCbCrMatrixKey)
                ?? (isHDR ? kCVImageBufferYCbCrMatrix_ITU_R_2020 : kCVImageBufferYCbCrMatrix_ITU_R_709_2))
    }
}
