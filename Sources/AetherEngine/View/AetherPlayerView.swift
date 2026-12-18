import Foundation
import QuartzCore
import AVFoundation

#if canImport(UIKit)
import UIKit
import SwiftUI
#elseif canImport(AppKit)
import AppKit
import SwiftUI
#endif

/// A single render surface owned by AetherEngine.
///
/// The host embeds one instance (UIKit on iOS/tvOS, AppKit on macOS) and
/// hands it to `engine.bind(view:)`. The engine then attaches whichever
/// `CALayer` is active for the current source:
///
/// - `AVPlayerLayer` for the native AVPlayer path (HEVC, H.264, plus AV1
///   on devices with hardware AV1 decode).
/// - `AVSampleBufferDisplayLayer` for the software path driven by
///   `SoftwarePlaybackHost` (AV1 without hardware decode, VP9, MPEG-4
///   Part 2, MPEG-2, VC-1).
///
/// The view swaps the hosted layer internally on dispatch changes, so the
/// host never needs to know which backend is rendering. The active layer
/// can also change across sessions when consecutive sources dispatch to
/// different paths.
@MainActor
public final class AetherPlayerView: PlatformBaseView, HeldStillSurface {

    private var hostedLayer: CALayer?
    /// A layer drawn over `hostedLayer` with the same frame (the AVPlayer-output FEL route's composed picture
    /// over AVPlayer's suppressed one).
    private var overlayLayer: CALayer?
    /// AE#711 follow-up: the picture held over an in-place item swap, above `hostedLayer`.
    private let presenter = HeldStillPresenter()
    private var stillLayer: CALayer? { presenter.layer ?? presenter.playerLayer }

    /// Engine-internal. The engine this view was last bound to, so a dismantling surface can unbind
    /// from it synchronously and a second engine binding the view can take it over (AE#536).
    weak var bindingEngine: AetherEngine?

    #if canImport(UIKit)
    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }
    #elseif canImport(AppKit)
    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }
    #endif

    private func commonInit() {
        #if canImport(UIKit)
        backgroundColor = .black
        #elseif canImport(AppKit)
        wantsLayer = true
        layer?.backgroundColor = CGColor.black
        #endif
    }

    // MARK: - Layout

    #if canImport(UIKit)
    public override func layoutSubviews() {
        super.layoutSubviews()
        applyLayerFrame()
    }
    #elseif canImport(AppKit)
    public override func layout() {
        super.layout()
        applyLayerFrame()
    }
    #endif

    /// The picture's size while picture in picture is active (nil otherwise). A system PiP window
    /// mirrors the display layer's own geometry, so a layer sized to this view carries the view's aspect
    /// into the window as offset or clipped video. While set, the software display layer is sized to
    /// the picture's rectangle for the active gravity instead (aspect-fit, or the larger aspect-fill
    /// rectangle with this view clipping it), so the window gets a layer of the picture's shape. Under
    /// `resizeAspect` and `resizeAspectFill` this view looks the same; under `resize` the picture is
    /// shown undistorted while PiP is up.
    private var pictureFit: CGSize?
    /// The size of the macOS system PiP window's picture area while it is known (nil otherwise). It takes
    /// precedence over `pictureFit`: the layer is laid out at the origin with exactly this size and its
    /// own gravity fits the picture. The system draws an opaque bar over the top of that window, covering
    /// part of the picture; its height is not public, so we fit to the whole window and leave the bar
    /// alone (FB22411168).
    private var pictureArea: CGSize?
    /// `clipsToBounds` / `masksToBounds` as the host had it, restored when the fit ends.
    private var clipsBeforeFit: Bool?
    /// Sodalite#118: the picture area the engine zooms to cover this view, and the software path's
    /// presented size (the native path reads its plane off `AVPlayerLayer.videoRect`).
    private var fillArea: CGRect?
    private var fillScaling: PictureScaling = .cover
    private var fillSoftwareSize: CGSize?
    private var videoRectObservation: NSKeyValueObservation?
    /// The part of the picture the frame on the software layer shows, normalized to the picture, while the
    /// upscaler windows it to the zoom (`UpscaleWindowTag`); nil for a whole frame. The layer is then laid
    /// out to that part of the unzoomed picture, and the zoom carries it onto the screen pixels it was
    /// scaled for.
    private var presentedWindow: CGRect?
    /// The window of the held still, taken from its own frame: the layer below may change meanwhile.
    private var stillWindow: CGRect?
    /// The software layer's gravity from before `stretchesToPlane` set `.resize`, put back when it ends.
    private var gravityBeforeStretch: AVLayerVideoGravity?

    /// Engine-internal. Shape the hosted software layer to the picture (`size` non-nil, PiP active) or
    /// back to the full view (nil). No-op for a layer that is not a sample buffer layer.
    func setPictureFit(_ size: CGSize?) {
        guard pictureFit != size else { return }
        pictureFit = size
        #if canImport(AppKit)
        hostedLayer?.autoresizingMask = layerAutoresizing
        #endif
        updateClipping()
        applyLayerFrame()
    }

    /// Engine-internal. Lay the hosted software layer out to the PiP window's picture area (`size`
    /// non-nil) or back to the `pictureFit` / full view layout (nil). Called only on macOS.
    func setPictureArea(_ size: CGSize?) {
        let size = size.flatMap { $0.width > 0 && $0.height > 0 ? $0 : nil }
        guard pictureArea != size else { return }
        pictureArea = size
        #if canImport(AppKit)
        hostedLayer?.autoresizingMask = layerAutoresizing
        #endif
        updateClipping()
        applyLayerFrame()
    }

    /// Engine-internal. The window of the frame the software layer shows from now on (nil: the whole
    /// picture). Applied at once, with no animation: the engine calls it on the frame the window starts at.
    func setPresentedWindow(_ window: CGRect?) {
        guard presentedWindow != window else { return }
        presentedWindow = window
        guard hostedLayer is AVSampleBufferDisplayLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        #if canImport(AppKit)
        hostedLayer?.autoresizingMask = layerAutoresizing
        #endif
        hostedLayer?.frame = hostedFrame
        applyHostedGravity()
        CATransaction.commit()
    }

    /// Under a software zoom the layer lies exactly on the picture it shows (the plane, or a window of it)
    /// and stretches its frame to that rectangle. The layer refits its picture to a frame of another shape
    /// as soon as that frame is enqueued, about 250 ms before it shows (measured on a Mac): with the aspect
    /// gravity the windowed frames still on screen were squeezed into the whole frame's shape, and back.
    /// It stays so after the zoom while the gravity it replaced is the aspect fit, which shows the same
    /// picture, so nothing on the layer changes under a zoom out's animation.
    private var stretchesToPlane: Bool {
        guard let sample = hostedLayer as? AVSampleBufferDisplayLayer, pictureFit == nil, pictureArea == nil,
              frame(ofWindow: CGRect(x: 0, y: 0, width: 1, height: 1)) != nil else { return false }
        if fillArea != nil || presentedWindow != nil { return true }
        let replaced = sample.videoGravity == .resize ? gravityBeforeStretch : sample.videoGravity
        return replaced == .resizeAspect && gravityBeforeStretch != nil
    }

    /// Hands the hosted layer its own gravity back before it leaves this view.
    private func releaseStretch() {
        if let gravity = gravityBeforeStretch, let sample = hostedLayer as? AVSampleBufferDisplayLayer {
            sample.videoGravity = gravity
        }
        gravityBeforeStretch = nil
    }

    private func applyHostedGravity() {
        guard let sample = hostedLayer as? AVSampleBufferDisplayLayer else { return }
        // The engine may have set its own gravity since: that is the one to restore.
        if sample.videoGravity != .resize, gravityBeforeStretch != nil || stretchesToPlane {
            gravityBeforeStretch = sample.videoGravity
        }
        if stretchesToPlane {
            if sample.videoGravity != .resize { sample.videoGravity = .resize }
        } else if let gravity = gravityBeforeStretch {
            gravityBeforeStretch = nil
            sample.videoGravity = gravity
        }
    }

    /// The frame on screen held over the layer across a window switch (`coverWindowSwitch`), and the
    /// buffer it shows, kept so its pool cannot hand the surface out again meanwhile.
    private var windowSwitchCover: (layer: CALayer, frame: CVPixelBuffer)?

    /// Engine-internal. Holds `picture`, the frame on screen, over the layer while its next frame and
    /// layout change together. Plain layer contents, not a held still: a new sample buffer layer showed
    /// its first frame a refresh or more after it went up (measured on a Mac), after the switch it was
    /// there to cover. False when nothing went up.
    func coverWindowSwitch(with picture: CVPixelBuffer?) -> Bool {
        guard windowSwitchCover == nil, let picture, let hosted = hostedLayer as? AVSampleBufferDisplayLayer,
              let host = hosted.superlayer,
              let surface = CVPixelBufferGetIOSurface(picture)?.takeUnretainedValue() else { return false }
        let window = UpscaleWindowTag.read(from: picture)?.window ?? CGRect(x: 0, y: 0, width: 1, height: 1)
        guard let rect = frame(ofWindow: window) else { return false }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let cover = CALayer()
        cover.contents = surface
        cover.contentsGravity = .resize
        cover.frame = rect
        host.insertSublayer(cover, above: hosted)
        CATransaction.commit()
        windowSwitchCover = (cover, picture)
        return true
    }

    /// Engine-internal. Removes what `coverWindowSwitch` put up.
    func uncoverWindowSwitch() {
        guard let cover = windowSwitchCover else { return }
        windowSwitchCover = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        cover.layer.removeFromSuperlayer()
        CATransaction.commit()
    }

    /// Whether the software layer shows a windowed upscale frame.
    var presentsUpscaleWindow: Bool { presentedWindow != nil && hostedLayer is AVSampleBufferDisplayLayer }

    /// This view's size in pixels, for the upscaler's window.
    var pixelSize: CGSize {
        #if canImport(UIKit)
        let scale = traitCollection.displayScale
        #elseif canImport(AppKit)
        let scale = window?.backingScaleFactor ?? 2
        #endif
        return CGSize(width: bounds.width * scale, height: bounds.height * scale)
    }

    /// Where `window` of the picture lies in this view before the zoom: that part of the aspect-fit plane.
    /// nil while the picture's size is not known.
    private func frame(ofWindow window: CGRect) -> CGRect? {
        guard let size = fillSoftwareSize,
              let plane = PictureFillGeometry.fitPlane(presentationSize: size, bounds: bounds.size) else { return nil }
        return CGRect(x: bounds.minX + plane.minX + window.minX * plane.width,
                      y: bounds.minY + plane.minY + window.minY * plane.height,
                      width: window.width * plane.width, height: window.height * plane.height)
    }

    /// Engine-internal. Zoom the hosted layers so `area` of the picture covers (or fits) this view
    /// (nil: no zoom).
    func setFill(area: CGRect?, scaling: PictureScaling, softwarePresentationSize: CGSize?, animated: Bool) {
        fillArea = area
        fillScaling = scaling
        fillSoftwareSize = softwarePresentationSize
        updateClipping()
        // Not `applyLayerFrame`: its zoom without animation would leave this one nothing to animate.
        layOutHostedLayers()
        applyFillTransform(animated: animated)
    }

    /// The zoom as a sublayer transform, so the hosted layer, the overlay and a held still move as one
    /// and their frames stay what the PiP fit lays out. No zoom while a PiP fit shapes the layer: the
    /// system window mirrors the layer's own geometry, not this view's. nil while the plane is not
    /// known: a rebuild under a held still clears the software size and a reused native item reports an
    /// empty `videoRect` for a moment, and dropping to identity there showed the bars for the length of
    /// the swap, then snapped the zoom back.
    private var fillTransform: CGAffineTransform? {
        guard let area = fillArea, pictureFit == nil, pictureArea == nil else { return .identity }
        let size = bounds.size
        let plane: CGRect?
        if let player = hostedLayer as? AVPlayerLayer {
            plane = player.videoRect.isEmpty ? nil : player.videoRect
        } else if let software = fillSoftwareSize {
            plane = PictureFillGeometry.fitPlane(presentationSize: software, bounds: size)
        } else {
            plane = nil
        }
        guard let plane else { return nil }
        return PictureFillGeometry.transform(plane: plane, area: area, bounds: size, scaling: fillScaling)
    }

    /// `resize`: the backing layer's running resize animation (AE#1167). The zoom then follows it
    /// instead of jumping to the end size's transform.
    private func applyFillTransform(animated: Bool, following resize: CABasicAnimation? = nil) {
        #if canImport(UIKit)
        let host: CALayer = layer
        let yUp = false
        #elseif canImport(AppKit)
        guard let host = layer else { return }
        // The view's own flip, not the layer's flag: AppKit sets a backing layer's `geometryFlipped`
        // relative to the superview, so inside a flipped SwiftUI host it reads true over a y-up space.
        let yUp = !isFlipped
        #endif
        guard let transform = fillTransform else { return }
        let t = PictureFillGeometry.sublayerTransform(transform, bounds: host.bounds,
                                                      anchorPoint: host.anchorPoint, yUp: yUp)
        let target = CATransform3DMakeAffineTransform(t)
        guard !CATransform3DEqualToTransform(host.sublayerTransform, target) else { return }
        CATransaction.begin()
        if animated {
            let animation = CABasicAnimation(keyPath: "sublayerTransform")
            animation.fromValue = NSValue(caTransform3D: host.presentation()?.sublayerTransform ?? host.sublayerTransform)
            animation.toValue = NSValue(caTransform3D: target)
            animation.duration = 0.35
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            // The model value showed for one refresh before the animation took over when the zoom ran from
            // a task rather than a layout pass (a window switch releasing a zoom out, measured on a Mac).
            animation.fillMode = .backwards
            host.add(animation, forKey: "aether.fill")
        } else if let resize {
            let from = host.presentation()?.sublayerTransform ?? host.sublayerTransform
            host.add(ResizeFollow.animation(keyPath: "sublayerTransform", from: NSValue(caTransform3D: from),
                                            to: NSValue(caTransform3D: target), template: resize),
                     forKey: "aether.fill")
        } else {
            // A layout or plane change mid-animation retargets: the old animation would ease to the stale zoom.
            host.removeAnimation(forKey: "aether.fill")
        }
        CATransaction.setDisableActions(true)
        host.sublayerTransform = target
        CATransaction.commit()
    }

    private func observeVideoRect(of layer: CALayer) {
        videoRectObservation = nil
        guard let player = layer as? AVPlayerLayer else { return }
        videoRectObservation = player.observe(\.videoRect, options: []) { [weak self] _, _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    // The plane settles a moment after a rotation's layout pass; ease over what is left of it.
                    #if canImport(UIKit)
                    let resize = ResizeFollow.template(on: self.layer).flatMap { ResizeFollow.remainder(of: $0, on: self.layer) }
                    #else
                    let resize: CABasicAnimation? = nil
                    #endif
                    self.applyFillTransform(animated: false, following: resize)
                }
            }
        }
    }

    /// Engine-internal. Re-applies the hosted layer's frame now, for a state it depends on that changed
    /// without a layout pass (the display layer's gravity). Not a layout pass on macOS during PiP,
    /// where the layer's autoresizing is off.
    func refreshHostedLayerFrame() {
        updateClipping()
        applyLayerFrame()
    }

    #if canImport(AppKit)
    /// Full-bounds sizing normally, so the layer follows a live window drag. During PiP the layer is
    /// the picture's rectangle rather than the bounds: it keeps its size and stays centred during a
    /// drag, and the next layout pass fits it.
    private var layerAutoresizing: CAAutoresizingMask {
        if pictureArea != nil { return [] }
        return pictureFit == nil && !stretchesToPlane
            ? [.layerWidthSizable, .layerHeightSizable]
            : [.layerMinXMargin, .layerMaxXMargin, .layerMinYMargin, .layerMaxYMargin]
    }
    #endif

    /// The aspect-fill rectangle is larger than the view, so the view clips it while the fit is on.
    private var wantsClipping: Bool {
        // A cover zoom overflows the view on at least one axis, and a fit zoom past painted bars
        // pushes those bars past it. Only a fit of the whole frame stays inside, and clipping costs
        // nothing there.
        if fillArea != nil { return true }
        guard let sample = hostedLayer as? AVSampleBufferDisplayLayer else { return false }
        // The area frame can exceed this view, so the view clips it.
        if pictureArea != nil { return true }
        return pictureFit != nil && sample.videoGravity == .resizeAspectFill
    }

    private func updateClipping() {
        #if canImport(UIKit)
        let current = clipsToBounds
        #elseif canImport(AppKit)
        let current = layer?.masksToBounds ?? false
        #endif
        var target = current
        if wantsClipping {
            if clipsBeforeFit == nil { clipsBeforeFit = current }
            target = true
        } else if let saved = clipsBeforeFit {
            clipsBeforeFit = nil
            target = saved
        }
        guard target != current else { return }
        #if canImport(UIKit)
        clipsToBounds = target
        #elseif canImport(AppKit)
        layer?.masksToBounds = target
        #endif
    }

    /// Frame for the hosted layer inside `bounds`: the rectangle `content` occupies under `gravity`
    /// (aspect-fit for `resizeAspect` and `resize`, the larger aspect-fill rectangle for
    /// `resizeAspectFill`), centred; the full bounds when `content` is nil.
    nonisolated static func hostedFrame(in bounds: CGRect, fitting content: CGSize?,
                                        gravity: AVLayerVideoGravity = .resizeAspect) -> CGRect {
        guard let content, content.width > 0, content.height > 0, bounds.width > 0, bounds.height > 0 else { return bounds }
        let ratios = (bounds.width / content.width, bounds.height / content.height)
        let scale = gravity == .resizeAspectFill ? max(ratios.0, ratios.1) : min(ratios.0, ratios.1)
        let size = CGSize(width: content.width * scale, height: content.height * scale)
        return CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                      width: size.width, height: size.height)
    }

    /// Frame for the layer while the PiP window's picture area is known: origin at zero, the area's size.
    /// The layer's own gravity fits the picture inside it.
    nonisolated static func pictureAreaFrame(_ area: CGSize) -> CGRect {
        CGRect(origin: .zero, size: area)
    }

    private var hostedFrame: CGRect {
        guard let sample = hostedLayer as? AVSampleBufferDisplayLayer else { return bounds }
        if let pictureArea { return Self.pictureAreaFrame(pictureArea) }
        // A PiP fit shapes the layer for the system window, which shows the frame as it is.
        if pictureFit == nil, let window = presentedWindow, let framed = frame(ofWindow: window) { return framed }
        if stretchesToPlane, let plane = frame(ofWindow: CGRect(x: 0, y: 0, width: 1, height: 1)) { return plane }
        return Self.hostedFrame(in: bounds, fitting: pictureFit, gravity: sample.videoGravity)
    }

    /// The held still's frame: its own window's part of the plane, or the whole view.
    private var stillFrame: CGRect {
        guard pictureFit == nil else { return bounds }
        let window = stillWindow ?? (stretchesToPlane ? CGRect(x: 0, y: 0, width: 1, height: 1) : nil)
        guard let window, let framed = frame(ofWindow: window) else { return bounds }
        return framed
    }

    private func applyLayerFrame() {
        let resize = layOutHostedLayers()
        applyFillTransform(animated: false, following: resize)
    }

    /// `applyLayerFrame` without the zoom, for a caller that sets the zoom itself. Returns the backing
    /// layer's running resize animation, if any.
    @discardableResult
    private func layOutHostedLayers() -> CABasicAnimation? {
        guard hostedLayer != nil || stillLayer != nil else { return nil }
        #if canImport(UIKit)
        // AE#1167: inside a rotation UIKit animates only this view's backing layer, so the picture's
        // layers take its animation over; otherwise they move at once, as before.
        let resize = ResizeFollow.template(on: layer)
        let followed: [CALayer] = resize == nil ? []
            : ([hostedLayer, overlayLayer, presenter.layer, presenter.playerLayer] as [CALayer?]).compactMap { $0 }
        let before = followed.map(\.frame)
        #else
        let resize: CABasicAnimation? = nil
        #endif
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        #if canImport(AppKit)
        hostedLayer?.autoresizingMask = layerAutoresizing
        #endif
        hostedLayer?.frame = hostedFrame
        applyHostedGravity()
        overlayLayer?.frame = bounds
        presenter.layout(stillFrame)
        bindingEngine?.boundViewDidLayout(self)
        #if canImport(UIKit)
        if let resize {
            for (sublayer, old) in zip(followed, before) {
                ResizeFollow.follow(sublayer, from: old, to: sublayer.frame, template: resize)
            }
        }
        #endif
        CATransaction.commit()
        return resize
    }

    // MARK: - Engine-only attachment

    /// Engine-internal. Replace whichever layer is currently hosted with
    /// `layer`. Synchronous, runs on the main actor, no implicit
    /// animations so swaps don't flash. Idempotent if the same layer is
    /// already attached. A previously hosted layer is removed only while it
    /// still sits in this view: a layer an engine has since presented on
    /// another surface is not pulled back out of it (AE#536).
    func attach(_ layer: CALayer) {
        if hostedLayer === layer { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        releaseStretch()
        if let hosted = hostedLayer, hosted.superlayer === self.layer {
            hosted.removeFromSuperlayer()
        }
        #if canImport(UIKit)
        if let still = stillLayer { self.layer.insertSublayer(layer, below: still) } else { self.layer.addSublayer(layer) }
        #elseif canImport(AppKit)
        if let still = stillLayer { self.layer?.insertSublayer(layer, below: still) } else { self.layer?.addSublayer(layer) }
        // Resize the video layer in lockstep with the view's bounds during a
        // live window drag. Without this it only catches up on the next layout()
        // pass, and because an NSView's layer is anchored bottom-left that lag
        // reads as the image sliding off-center while resizing. Starting at full
        // bounds with both axes flexible keeps it full-bounds throughout.
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        #endif
        hostedLayer = layer
        // A new layer has shown no windowed frame yet.
        presentedWindow = nil
        #if canImport(AppKit)
        layer.autoresizingMask = layerAutoresizing
        #endif
        updateClipping()
        layer.frame = hostedFrame
        applyHostedGravity()
        CATransaction.commit()
        observeVideoRect(of: layer)
        applyFillTransform(animated: false)
    }

    /// Engine-internal. Draws `layer` over the hosted layer, or removes the overlay with nil. Same frame as
    /// the hosted layer, no implicit animations.
    func attachOverlay(_ layer: CALayer?) {
        if overlayLayer === layer { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if let old = overlayLayer, old.superlayer === self.layer { old.removeFromSuperlayer() }
        overlayLayer = layer
        if let layer {
            #if canImport(UIKit)
            if let still = stillLayer { self.layer.insertSublayer(layer, below: still) } else { self.layer.addSublayer(layer) }
            #elseif canImport(AppKit)
            if let still = stillLayer { self.layer?.insertSublayer(layer, below: still) } else { self.layer?.addSublayer(layer) }
            layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            #endif
            layer.frame = bounds
        }
        CATransaction.commit()
    }

    /// Engine-internal. Remove the current hosted layer without
    /// replacement (used on unbind / teardown). Same ownership rule as
    /// `attach`: a layer that has moved to another surface stays there.
    func detach() {
        clearStill()
        attachOverlay(nil)
        // The PiP layout belongs to the engine that set it; a view bound again later starts clean.
        pictureFit = nil
        pictureArea = nil
        fillArea = nil
        fillScaling = .cover
        fillSoftwareSize = nil
        presentedWindow = nil
        uncoverWindowSwitch()
        releaseStretch()
        videoRectObservation = nil
        applyFillTransform(animated: false)
        updateClipping()
        guard let hosted = hostedLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if hosted.superlayer === self.layer {
            hosted.removeFromSuperlayer()
        }
        hostedLayer = nil
        updateClipping()
        CATransaction.commit()
    }

    // MARK: - Held picture

    /// Engine-internal. Lays `frame` over the hosted layer until `clearStill()`, see `HeldStillPresenter`.
    @discardableResult
    func showStill(_ frame: CVPixelBuffer, gravity: AVLayerVideoGravity, isHDR: Bool) -> Bool {
        let host: CALayer? = layer
        // A windowed upscale frame shows only its window, and lies where that part of the picture does.
        stillWindow = UpscaleWindowTag.read(from: frame)?.window
        return presenter.show(frame, gravity: gravity, isHDR: isHDR, mount: .sublayer(of: host, bounds: stillFrame))
    }

    func showCompositorStill(file: URL, pastFirstFrameBy offset: Double, gravity: AVLayerVideoGravity,
                             budgetSeconds: Double, deletesFileOnClear: Bool) async -> Bool {
        let host: CALayer? = layer
        stillWindow = nil
        return await presenter.show(file: file, pastFirstFrameBy: offset, gravity: gravity,
                                    mount: .sublayer(of: host, bounds: bounds), budgetSeconds: budgetSeconds,
                                    deletesFileOnClear: deletesFileOnClear)
    }

    /// Engine-internal. Removes the held picture, if any. Idempotent.
    func clearStill() { presenter.clear() }

    var isHoldingStill: Bool { presenter.isShowing }
}

// MARK: - Platform base view alias

#if canImport(UIKit)
public typealias PlatformBaseView = UIView
#elseif canImport(AppKit)
public typealias PlatformBaseView = NSView
#endif

// MARK: - SwiftUI wrapper

#if canImport(UIKit)
/// SwiftUI surface for embedding AetherEngine playback.
///
/// ```swift
/// AetherPlayerSurface(engine: engine)
///     .ignoresSafeArea()
/// ```
public struct AetherPlayerSurface: UIViewRepresentable {
    private let engine: AetherEngine

    public init(engine: AetherEngine) {
        self.engine = engine
    }

    public func makeUIView(context: Context) -> AetherPlayerView {
        let view = AetherPlayerView()
        engine.bind(view: view)
        return view
    }

    public func updateUIView(_ uiView: AetherPlayerView, context: Context) {
        // #188: when a host swaps its AetherEngine instance at the same structural
        // position, SwiftUI reuses this platform view and only calls updateUIView,
        // so the new engine's bind(view:) never runs from makeUIView. Rebinding here
        // points the new engine at the reused view and re-attaches its layer; bind is
        // idempotent for the steady-state existing === view case, so this is cheap.
        engine.bind(view: uiView)
    }

    public static func dismantleUIView(_ uiView: AetherPlayerView, coordinator: ()) {
        // AE#536: unbind now, not in a later Task. A surface remounted by identity
        // is dismantled after the incoming one was bound, and SwiftUI may have
        // rebound the outgoing view on its way out; unbinding it here hands the
        // layer back to the incoming view at once. Identity-guarded, so it never
        // detaches a successor.
        MainActor.assumeIsolated {
            uiView.bindingEngine?.unbind(view: uiView)
        }
    }
}
#elseif canImport(AppKit)
public struct AetherPlayerSurface: NSViewRepresentable {
    private let engine: AetherEngine

    public init(engine: AetherEngine) {
        self.engine = engine
    }

    public func makeNSView(context: Context) -> AetherPlayerView {
        let view = AetherPlayerView()
        engine.bind(view: view)
        return view
    }

    public func updateNSView(_ nsView: AetherPlayerView, context: Context) {
        // #188: rebind on update so an engine swap at the same structural position
        // takes over the reused view. Idempotent for the steady-state case.
        engine.bind(view: nsView)
    }

    public static func dismantleNSView(_ nsView: AetherPlayerView, coordinator: ()) {
        // AE#536: unbind synchronously so the layer moves to a surface bound
        // after this one instead of waiting for the next session.
        MainActor.assumeIsolated {
            nsView.bindingEngine?.unbind(view: nsView)
        }
    }
}
#endif
