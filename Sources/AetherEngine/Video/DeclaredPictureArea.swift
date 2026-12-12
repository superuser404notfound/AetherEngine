import CoreGraphics
import Foundation

/// AE#1260: turns a host's `LoadOptions.declaredPictureArea` into the crop the native route's init
/// segment declares as a clean aperture (`clap`), so AVKit presents a film with painted-in bars at its
/// real size and the system zoom (double-tap, Tap-to-Zoom, `.resizeAspectFill`) has bars to remove.
///
/// The crop is centred: each axis keeps the thinner of its two bars on both sides. That way the `clap`
/// carries no offset, and tvOS, which applies a vertical offset with the opposite sign to the spec and
/// to macOS (see `MP4SegmentMuxer.setTVOSPaddingClap`), shows the same lines as everyone else.
/// Centring only ever crops less than the host asked for.
enum DeclaredPictureArea {

    /// Crop edges in coded pixels, in movenc's side data order.
    struct Crop: Equatable, Sendable {
        let top: Int
        let bottom: Int
        let left: Int
        let right: Int

        /// The aperture, normalized to the frame like `PictureArea.rect`.
        func normalizedRect(width: Int, height: Int) -> CGRect {
            CGRect(x: CGFloat(left) / CGFloat(width), y: CGFloat(top) / CGFloat(height),
                   width: CGFloat(width - left - right) / CGFloat(width),
                   height: CGFloat(height - top - bottom) / CGFloat(height))
        }
    }

    /// A bar thinner than this share of its axis, per side, is left in the picture. A 1.85:1 film in a
    /// 16:9 frame has bars of about 2%, a 2.39:1 one about 12%; anything under 1% is encoder slop or a
    /// detection wobble, and a `clap` for it would only change the presentation size for nothing.
    static let minimumBarShare: CGFloat = 0.01

    /// An area smaller than this on either axis is not a picture area but a bad measurement.
    static let minimumAreaShare: CGFloat = 0.25

    /// The centred, even crop for `area` on a `width` x `height` frame, or nil when nothing should be
    /// declared (no usable area, or bars too thin on both axes).
    static func crop(for area: CGRect, width: Int, height: Int) -> Crop? {
        guard width > 0, height > 0, area.width.isFinite, area.height.isFinite,
              area.minX.isFinite, area.minY.isFinite else { return nil }
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let clamped = area.standardized.intersection(unit)
        guard !clamped.isNull, clamped.width >= minimumAreaShare, clamped.height >= minimumAreaShare
        else { return nil }
        let vertical = centredBar(lead: clamped.minY, trail: 1 - clamped.maxY, length: height)
        let horizontal = centredBar(lead: clamped.minX, trail: 1 - clamped.maxX, length: width)
        guard vertical > 0 || horizontal > 0 else { return nil }
        return Crop(top: vertical, bottom: vertical, left: horizontal, right: horizontal)
    }

    /// The bar kept on each side of one axis: the thinner of the two, floored to an even line count
    /// (4:2:0 chroma covers two lines), or 0 when it is under `minimumBarShare`.
    private static func centredBar(lead: CGFloat, trail: CGFloat, length: Int) -> Int {
        let share = max(0, min(lead, trail))
        guard share >= minimumBarShare else { return 0 }
        // The epsilon keeps 132/1080 * 1080 from flooring to 131 (and then to 130) on float noise.
        let lines = Int((share * CGFloat(length) + 1e-6).rounded(.down)) & ~1
        // movenc refuses a crop that leaves nothing; the area floor already rules that out.
        return lines * 2 < length ? lines : 0
    }

    /// A fill area the host gives in full-frame coordinates (`AetherEngine.setFillPictureArea`), moved
    /// into the coordinates of the declared aperture, which is the picture AVPlayer now presents.
    /// The part of `area` outside the aperture is gone from the presentation, so it is clipped.
    static func remap(_ area: CGRect, into aperture: CGRect) -> CGRect {
        guard aperture.width > 0, aperture.height > 0 else { return area }
        let inside = area.intersection(aperture)
        guard !inside.isNull, inside.width > 0, inside.height > 0 else {
            return CGRect(x: 0, y: 0, width: 1, height: 1)
        }
        return CGRect(x: (inside.minX - aperture.minX) / aperture.width,
                      y: (inside.minY - aperture.minY) / aperture.height,
                      width: inside.width / aperture.width,
                      height: inside.height / aperture.height)
    }
}
