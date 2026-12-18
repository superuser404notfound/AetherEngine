import CoreGraphics
import CoreVideo
import Foundation

/// What the upscale stage needs to window itself to the view's zoom (Sodalite#118 follow-up): the engine's
/// fill area and scaling, and the pixel size of the view the picture fills.
struct UpscaleWindowRequest: Equatable, Sendable {
    var area: CGRect
    var scaling: PictureScaling
    /// The bound view's size in pixels, nil when it is not known (then the display's).
    var viewPixels: CGSize?

    /// The box the window is cut for: the view's shape, no larger than the display, whose pixel count the
    /// stage's output is planned for.
    func outputBox(display: CGSize) -> CGSize {
        guard let view = viewPixels, view.width >= 2, view.height >= 2 else { return display }
        guard display.width > 0, display.height > 0 else { return view }
        let scale = min(1, display.width / view.width, display.height / view.height)
        return CGSize(width: (view.width * scale).rounded(.down), height: (view.height * scale).rounded(.down))
    }
}

/// The window a windowed stage's output frame shows, attached to the frame itself, so the renderer can lay
/// the layer out for exactly the frames it applies to. `logicalSize` is what the whole-frame stage would
/// have delivered: the renderer reports that as the picture's size, so the view's zoom geometry and the
/// host's overlays keep working from the whole picture while windowed frames play.
struct UpscaleWindowTag: Equatable, Sendable {
    /// The window, normalized to the picture.
    var window: CGRect
    var logicalSize: CGSize

    static var key: CFString { "AetherEngineUpscaleWindow" as CFString }

    func attach(to buffer: CVPixelBuffer) {
        let value: [String: Double] = [
            "x": window.minX, "y": window.minY, "w": window.width, "h": window.height,
            "lw": logicalSize.width, "lh": logicalSize.height,
        ]
        CVBufferSetAttachment(buffer, Self.key, value as CFDictionary, .shouldNotPropagate)
    }

    /// nil for a whole frame.
    static func read(from buffer: CVPixelBuffer) -> UpscaleWindowTag? {
        guard let dict = CVBufferCopyAttachment(buffer, key, nil) as? [String: Double],
              let x = dict["x"], let y = dict["y"], let w = dict["w"], let h = dict["h"],
              let lw = dict["lw"], let lh = dict["lh"], w > 0, h > 0, lw > 0, lh > 0 else { return nil }
        return UpscaleWindowTag(window: CGRect(x: x, y: y, width: w, height: h),
                                logicalSize: CGSize(width: lw, height: lh))
    }
}
