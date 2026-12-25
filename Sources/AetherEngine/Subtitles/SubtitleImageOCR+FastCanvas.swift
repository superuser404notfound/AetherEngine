import CoreGraphics
import Foundation

// What Vision's two readers are given. Both misread glyphs that touch the edge of the picture, and a
// bitmap cue is cropped right up to its visible pixels.
//
// `.accurate` gets a plain black border. Measured on macOS 27.3 with 840 rendered lines (6 fonts, 16 to
// 64 points, smooth and hard edges, with and without an outline) cropped to their visible pixels: 800
// read back exactly without a border, 834 with 2 pixels, 840 with 4, 838 with 8. Hard-edged lines
// without an outline went from 177 of 210 to 210.
//
// `.fast` stands in when the optional accurate model is unavailable (#552). Measured on macOS 27.2 with
// 576 rendered lines (6 fonts, 16 to 80 points, with and without an outline) cropped to their ink: 65
// read back exactly as they were, 292 with the black border, 326 with the border and the enlargement,
// which helps the small sizes (36 of 96 instead of 17 at 16 points).
extension SubtitleImageOCR {

    /// A flattened, padded copy of a subtitle bitmap and where the original sits in it.
    struct Canvas {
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

        func onSource(_ observations: [Observation]) -> [Observation] {
            observations.map {
                Observation(text: $0.text, confidence: $0.confidence, visionBox: sourceBox($0.visionBox))
            }
        }
    }

    /// The bitmap on opaque black with a border of 4 pixels, not enlarged. A bitmap too large to take
    /// the border within 4096x2160 gets none. nil when no canvas can be made.
    nonisolated static func accurateCanvas(for image: CGImage) -> Canvas? {
        let border = image.width <= 4096 - 2 * 4 && image.height <= 2160 - 2 * 4 ? 4 : 0
        guard let padded = flattenedOntoBlack(image, border: border) else { return nil }
        return Canvas(image: padded, border: border, sourceWidth: image.width, sourceHeight: image.height)
    }

    /// The bitmap on opaque black with a border of 8 to 32 pixels, enlarged (at most 4x) until it is
    /// 160 pixels tall or 1024 wide, whichever comes first. A bitmap too large to take the border
    /// within 4096x2160 gets neither border nor enlargement. nil when no canvas can be made.
    nonisolated static func fastCanvas(for image: CGImage) -> Canvas? {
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
        return Canvas(image: padded, border: border, sourceWidth: image.width, sourceHeight: image.height)
    }
}
