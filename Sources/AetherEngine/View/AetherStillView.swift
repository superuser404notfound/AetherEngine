import Foundation
import QuartzCore
import AVFoundation

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// A transparent surface the engine holds a picture on. Two uses:
///
/// - A host that renders the native path through AVKit rather than through `AetherPlayerView`
///   binds one with `AetherEngine.bindStillView(_:)`, so the engine has somewhere to hold the picture
///   across the item swap of an audio-track switch (`replaceCurrentItem` blanks the player layer
///   until the next item's first frame). Place it above the video and below the host's own chrome,
///   for instance at the top of `AVPlayerViewController.contentOverlayView`.
/// - A host hands one to `AetherEngine.holdOutgoingPicture(on:)` to keep the outgoing episode's
///   picture across its own next `load()` (AE#1113). The host may animate this view's frame and
///   alpha; the picture follows the frame inside the same animation.
///
/// It draws nothing and takes no input outside a hold.
@MainActor
public final class AetherStillView: PlatformBaseView, HeldStillSurface {

    /// How the held picture fills the view. Set it to the fill the host's own player uses, since the
    /// engine's `videoGravity` does not reach an AVKit-rendered picture.
    public var videoGravity: AVLayerVideoGravity = .resizeAspect

    private let presenter = HeldStillPresenter()

    #if canImport(UIKit)
    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .clear
        isUserInteractionEnabled = false
    }
    #elseif canImport(AppKit)
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }
    #endif

    // The still sits in an autoresizing subview of its own (`HeldStillPresenter.Mount`), so there
    // is no layout pass here: a resize inside the host's animation carries it along.
    func showStill(_ frame: CVPixelBuffer, gravity: AVLayerVideoGravity, isHDR: Bool) -> Bool {
        releaseWindowClip()
        guard let tag = UpscaleWindowTag.read(from: frame) else {
            return presenter.show(frame, gravity: videoGravity, isHDR: isHDR, mount: .subview(of: self))
        }
        // A frame the upscaler cut to a fill zoom's window holds only that part of the picture. It goes
        // where that part sits in the whole picture laid out by `videoGravity`, with the rest left empty.
        guard presenter.show(frame, gravity: .resize, isHDR: isHDR, mount: .subview(of: self)) else { return false }
        if let mounted = presenter.mountedStillView, let placed = windowFrame(tag) {
            mounted.frame = placed
            #if canImport(UIKit)
            mounted.autoresizingMask = [.flexibleWidth, .flexibleHeight, .flexibleLeftMargin, .flexibleRightMargin,
                                        .flexibleTopMargin, .flexibleBottomMargin]
            #else
            mounted.autoresizingMask = [.width, .height, .minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
            #endif
        }
        return true
    }

    /// Where `tag`'s window lands in this view, the whole picture laid out by `videoGravity`.
    private func windowFrame(_ tag: UpscaleWindowTag) -> CGRect? {
        let size = tag.logicalSize, box = bounds.size
        guard size.width > 0, size.height > 0, box.width > 0, box.height > 0 else { return nil }
        let plane: CGRect
        switch videoGravity {
        case .resize:
            plane = CGRect(origin: .zero, size: box)
        case .resizeAspectFill:
            let scale = max(box.width / size.width, box.height / size.height)
            let w = size.width * scale, h = size.height * scale
            plane = CGRect(x: (box.width - w) / 2, y: (box.height - h) / 2, width: w, height: h)
            setWindowClip()
        default:
            guard let fit = PictureFillGeometry.fitPlane(presentationSize: size, bounds: box) else { return nil }
            plane = fit
        }
        let w = tag.window
        var placed = CGRect(x: plane.minX + w.minX * plane.width, y: plane.minY + w.minY * plane.height,
                            width: w.width * plane.width, height: w.height * plane.height)
        #if canImport(AppKit) && !canImport(UIKit)
        if !isFlipped { placed.origin.y = box.height - placed.maxY }
        #endif
        placed.origin.x += bounds.minX
        placed.origin.y += bounds.minY
        return placed
    }

    /// Aspect fill lays the whole picture out past the view, so a window near its edge would draw outside.
    private var clipsForWindow = false
    private var clipBeforeWindow = false

    private func setWindowClip() {
        guard !clipsForWindow else { return }
        clipsForWindow = true
        #if canImport(UIKit)
        clipBeforeWindow = clipsToBounds
        clipsToBounds = true
        #else
        clipBeforeWindow = layer?.masksToBounds ?? false
        layer?.masksToBounds = true
        #endif
    }

    private func releaseWindowClip() {
        guard clipsForWindow else { return }
        clipsForWindow = false
        #if canImport(UIKit)
        clipsToBounds = clipBeforeWindow
        #else
        layer?.masksToBounds = clipBeforeWindow
        #endif
    }

    func showCompositorStill(file: URL, pastFirstFrameBy offset: Double, gravity: AVLayerVideoGravity,
                             budgetSeconds: Double, deletesFileOnClear: Bool) async -> Bool {
        releaseWindowClip()
        return await presenter.show(file: file, pastFirstFrameBy: offset, gravity: videoGravity,
                             mount: .subview(of: self), budgetSeconds: budgetSeconds,
                             deletesFileOnClear: deletesFileOnClear)
    }

    func clearStill() {
        presenter.clear()
        releaseWindowClip()
    }

    var isHoldingStill: Bool { presenter.isShowing }

    /// The subview the held picture is drawn in, nil while nothing is held. For tests.
    var heldStillMountView: PlatformBaseView? { presenter.mountedStillView }
}
