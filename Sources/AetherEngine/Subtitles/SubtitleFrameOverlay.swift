import CoreGraphics

/// Result returned by a host's `subtitleFrameOverlayProvider` on the render thread during software PiP.
public enum SubtitleFrameOverlayResult: @unchecked Sendable {
    /// No subtitle is active at this timestamp; pass the `CVPixelBuffer` through untouched (zero copy).
    case none
    /// Reuse the compositor's cached overlay for this frame size. Only valid when `hasCachedOverlay`
    /// was `true`; if no overlay is cached for the current frame size, the frame passes through untouched.
    case unchanged
    /// Composite this premultiplied-RGBA `CGImage` over the video frame and cache it.
    /// If the image dimensions differ from `frameSize`, the compositor stretches it to `frameSize`
    /// (scaling x and y independently).
    case image(CGImage)
}

/// Render-thread callback supplying a custom subtitle overlay for software PiP frames.
///
/// - Parameters:
///   - ptsSeconds: Decoded frame PTS in source media seconds (raw source axis;
///     `softwareSubtitleDelaySeconds` is not applied).
///   - frameSize: Coded pixel dimensions of the `CVPixelBuffer`, before the pixel aspect ratio is
///     applied (on anamorphic video such as a DVD, an overlay drawn for square pixels is stretched
///     along with the picture).
///   - hasCachedOverlay: `true` when the compositor holds a cached host overlay for `frameSize` and
///     `.unchanged` will reuse it; `false` on the first frame, after `.none`, after a frame-size
///     change, after `invalidateSubtitleFrameOverlay()`, or after a session rebuild.
/// - Returns: `.none`, `.unchanged`, or `.image(CGImage)`.
///
/// Called synchronously on the video render thread. Implementations must be thread-safe and must not
/// block on `@MainActor`.
public typealias SubtitleFrameOverlayProvider = @Sendable (
    _ ptsSeconds: Double,
    _ frameSize: CGSize,
    _ hasCachedOverlay: Bool
) -> SubtitleFrameOverlayResult
