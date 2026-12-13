import CoreGraphics
import Foundation
import Vision

// The canvas Vision's `.fast` reader receives when the optional `.accurate` model is unavailable
// (#552).
//
// Fast Vision's text detector truncates tightly cropped bitmap subtitles (such as Blu-ray PGS
// objects with glyphs flush against the bitmap edges): a 250x37 "HELLO 123" cue reads "ELL" / "12"
// and a 330x37 "BONJOUR 456" cue reads nothing when flattened unpadded, whereas both read in full
// with an opaque black border of at least 8 pixels. The accurate reader needs no border, so only
// the fast fallback reads this padded, bounded-upscaled copy. Source bitmaps and cue geometry are
// never altered: the boxes Vision returns are mapped back onto the original picture before lines
// are assembled.
extension SubtitleImageOCR {

    /// A flattened, padded copy of a subtitle bitmap and where the original sits in it.
    struct FastCanvas {
        let image: CGImage
        /// Border on each side, in source pixels (before the upscale).
        let border: Int
        let sourceWidth: Int
        let sourceHeight: Int

        /// A Vision box (normalized to the canvas, bottom-left origin) as a box normalized to the
        /// source picture, same origin, clamped to it.
        func sourceBox(_ box: CGRect) -> CGRect {
            let paddedWidth = Double(sourceWidth + 2 * border)
            let paddedHeight = Double(sourceHeight + 2 * border)
            let w = Double(sourceWidth), h = Double(sourceHeight), b = Double(border)
            let minX = min(max((box.minX * paddedWidth - b) / w, 0), 1)
            let maxX = min(max((box.maxX * paddedWidth - b) / w, 0), 1)
            let minY = min(max((box.minY * paddedHeight - b) / h, 0), 1)
            let maxY = min(max((box.maxY * paddedHeight - b) / h, 0), 1)
            return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
        }
    }

    /// The bitmap on opaque black with a border of 8 to 32 pixels, upscaled (at most 4x) until it
    /// is 160 pixels tall or 1024 wide, whichever comes first. A bitmap already at the 4096x2160
    /// ceiling gets no border and no upscale, so a full-frame DVB/DVD canvas is read as it is.
    nonisolated static func fastCanvas(for image: CGImage) -> FastCanvas? {
        guard image.width > 0, image.height > 0 else { return nil }
        let proposed = min(32, max(8, Int((Double(min(image.width, image.height)) * 0.4).rounded())))
        let border = image.width <= 4096 - 2 * proposed && image.height <= 2160 - 2 * proposed ? proposed : 0
        let paddedWidth = image.width + 2 * border
        let paddedHeight = image.height + 2 * border
        let scale = min(4.0, max(1.0, min(160.0 / Double(paddedHeight), 1024.0 / Double(paddedWidth))))
        let width = Int((Double(paddedWidth) * scale).rounded())
        let height = Int((Double(paddedHeight) * scale).rounded())
        guard width > 0, height > 0, width <= 4096, height <= 2160,
              let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.draw(image, in: CGRect(x: Double(border) * scale, y: Double(border) * scale,
                                   width: Double(image.width) * scale, height: Double(image.height) * scale))
        guard let padded = ctx.makeImage() else { return nil }
        return FastCanvas(image: padded, border: border, sourceWidth: image.width, sourceHeight: image.height)
    }
}
