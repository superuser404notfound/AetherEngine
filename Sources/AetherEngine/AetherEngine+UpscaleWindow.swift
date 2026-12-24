import CoreGraphics
import Foundation
import QuartzCore

/// Sodalite#118 follow-up: while the picture is zoomed on the software path, the upscaler scales only the
/// visible part, in one Lanczos pass to the screen pixels it covers, instead of the whole frame followed by
/// the compositor's bilinear zoom (`docs/measurements.md`, One pass under a zoom).
///
/// Two halves. The request: the engine hands the stage the zoom (`UpscaleWindowRequest`) and the stage
/// switches at its next frame. The presentation: each windowed frame carries its window
/// (`UpscaleWindowTag`), the renderer records where the window changes, and the loop here lays the layer
/// out to the new window when the layer's clock reaches that frame. The zoom transform itself never
/// changes, so subtitles, the held still and the host's overlays keep the geometry they had.
extension AetherEngine {

    /// The window is cut for the zoom's end, so an animated change waits this long before it reaches the
    /// stage: a windowed frame shown while the zoom still eases in would leave black at the edges the zoom
    /// has not reached yet. A little over `AetherPlayerView`'s 0.35 s animation.
    static let upscaleWindowAnimationDelay: Duration = .milliseconds(400)

    /// How far ahead of a frame's time the layer is laid out: one refresh, since a layout committed now
    /// reaches the screen with the next one.
    static let upscaleWindowLeadSeconds = 1.0 / 60

    /// How long a zoom that reveals more of the picture waits for the wider frames. They are about the
    /// renderer's lead away (0.2 s measured on a Mac); past this the zoom runs anyway.
    static let deferredFillTransformTimeout: Duration = .milliseconds(600)

    /// The part of the picture the current zoom shows, normalized.
    var visibleFillArea: CGRect {
        let size = softwareDisplaySize ?? CGSize(width: 16, height: 9)
        let bounds = boundView?.bounds.size ?? .zero
        guard bounds.width > 0, bounds.height > 0 else { return CGRect(x: 0, y: 0, width: 1, height: 1) }
        return PictureFillGeometry.visibleArea(presentationSize: size, area: presentedFillArea, bounds: bounds,
                                               scaling: fillPictureScaling)
    }

    /// Holds the view's zoom until the layer presents a window that covers it (`presentUpscaleWindows`), or
    /// the timeout passes. A paused live session decodes nothing until play, so there the timeout only
    /// starts once it plays: the narrow frame on screen must not show under the wider zoom.
    func deferFillTransform(animated: Bool) {
        let generation = (deferredFillTransform?.generation ?? 0) + 1
        deferredFillTransform = (animated, generation)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.deferredFillTransformTimeout)
            var waitedForPlay = false
            while let engine = self, engine.deferredFillTransform?.generation == generation,
                  engine.state == .paused, engine.loadedOptions.isLive {
                waitedForPlay = true
                try? await Task.sleep(for: .milliseconds(100))
            }
            if waitedForPlay { try? await Task.sleep(for: Self.deferredFillTransformTimeout) }
            guard let self, self.deferredFillTransform?.generation == generation else { return }
            EngineLog.emit("[Upscale] zoom ran before the wider frames arrived", category: .swPlayback)
            self.releaseDeferredFillTransform()
        }
    }

    func releaseDeferredFillTransform() {
        guard let deferred = deferredFillTransform else { return }
        deferredFillTransform = nil
        refreshFillTransform(animated: deferred.animated)
    }

    /// The zoom the stage should window itself to, nil when the picture stays whole: no zoom, picture in
    /// picture (the system window shows the layer as it is), or no view to measure.
    var upscaleWindowRequest: UpscaleWindowRequest? {
        guard let area = presentedFillArea, !pictureInPictureActive, let view = boundView else { return nil }
        return UpscaleWindowRequest(area: area, scaling: fillPictureScaling, viewPixels: view.pixelSize)
    }

    /// Hands the current request to the running stage. After an animated zoom change only once the
    /// animation is over; the end of a zoom goes at once.
    func refreshUpscaleWindowRequest(afterAnimation: Bool = false) {
        upscaleWindowRequestGeneration += 1
        let generation = upscaleWindowRequestGeneration
        let request = upscaleWindowRequest
        guard afterAnimation, request != nil else {
            sendUpscaleWindowRequest(request)
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.upscaleWindowAnimationDelay)
            guard let self, self.upscaleWindowRequestGeneration == generation else { return }
            self.sendUpscaleWindowRequest(self.upscaleWindowRequest)
        }
    }

    private func sendUpscaleWindowRequest(_ request: UpscaleWindowRequest?) {
        #if !targetEnvironment(simulator)
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *),
              let upscaler = softwareHost?.frameUpscaler as? FrameUpscaler else { return }
        upscaler.setWindowRequest(request)
        upscaleWindowRequested = request != nil
        #endif
    }

    /// Windowed frames are on screen or on their way: the view lays one out, or the stage was asked for
    /// them. A zoom that shows more must then wait for the wider frames. A stage that stays whole under a
    /// zoom (line art, ML) never sends any, so nothing waits for it.
    var upscaleWindowInFlight: Bool {
        if boundView?.presentsUpscaleWindow == true { return true }
        #if !targetEnvironment(simulator)
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *),
              let upscaler = softwareHost?.frameUpscaler as? FrameUpscaler else { return false }
        return upscaleWindowRequested && upscaler.windowsUnderZoom
        #else
        return false
        #endif
    }

    /// The bound view was laid out. A new size (a rotation, a window resize) cuts a new window.
    func boundViewDidLayout(_ view: AetherPlayerView) {
        guard view === boundView else { return }
        let pixels = view.pixelSize
        guard pixels != upscaleWindowViewPixels else { return }
        upscaleWindowViewPixels = pixels
        guard fillPictureArea != nil else { return }
        refreshUpscaleWindowRequest()
    }

    #if !targetEnvironment(simulator)
    /// Connects a new host's stage and renderer: the stage gets the current request, the renderer's window
    /// changes start the presentation loop.
    @available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
    func wireUpscaleWindow(to host: SoftwarePlaybackHost, upscaler: FrameUpscaler) {
        host.setUpscaleWindowObserver { [weak self, weak host] in
            Task { @MainActor in
                guard let self, let host, self.softwareHost === host else { return }
                self.presentUpscaleWindows(of: host)
            }
        }
        upscaler.setWindowRequest(upscaleWindowRequest)
        upscaleWindowRequested = upscaleWindowRequest != nil
    }
    #endif

    /// Lays the layer out to `window` and lets a zoom that waited for it run.
    private func presentWindow(_ window: CGRect?, clock: Double?, how: String) async {
        boundView?.setPresentedWindow(window)
        // Only a window the held zoom fits in lets it run: an older, narrower one may still come first.
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        if deferredFillTransform != nil,
           (window ?? whole).insetBy(dx: -0.002, dy: -0.002).contains(visibleFillArea) {
            // A refresh apart: started with the layout change, the zoom out's first refresh showed the
            // picture unzoomed (measured on a Mac).
            try? await Task.sleep(for: .milliseconds(20))
            releaseDeferredFillTransform()
        }
        let what: String = window.map { String(format: "window %.4f,%.4f %.4fx%.4f", $0.minX, $0.minY, $0.width, $0.height) }
            ?? "whole frame"
        EngineLog.emit("[Upscale] layer follows the \(what) at clock \(String(format: "%.3f", clock ?? .nan)) (\(how))",
                       category: .swPlayback)
    }

    /// How far ahead of a switch's first frame the frame on screen is put over the layer: three refreshes
    /// at 60 Hz. With half that the cover missed the first switch of a session now and then.
    static let upscaleWindowCoverLead = 0.05
    /// How long the cover stays after the layer reads back the new window's frame: about two refreshes,
    /// for the layout to reach the screen.
    static let upscaleWindowUncoverDelay: Duration = .milliseconds(35)
    /// The longest a cover waits for the frame it hides the switch of.
    static let upscaleWindowCoverTimeout = 0.3

    /// Lays the layer out to each recorded window as the layer shows its first frame, then stops. The
    /// layer's readback of the shown frame says when. That frame reaches the screen a refresh before a
    /// layout made then does, and a frame of another shape can flash once unzoomed as it comes in, so
    /// the frame on screen covers the layer from just before the switch until the layout is there. Measured
    /// on a Mac over about a hundred switches: without the cover, most switches showed one wrong frame;
    /// with it, none. The cover holds the picture still for about six refreshes. Where the layer cannot read
    /// back, the clock decides. Polls every 4 ms while the clock runs, 50 ms while it stands (a paused
    /// picture only moves on a seek, whose first frame is due at once).
    func presentUpscaleWindows(of host: SoftwarePlaybackHost) {
        guard upscaleWindowPresentationTask == nil else { return }
        upscaleWindowPresentationTask = Task { @MainActor [weak self, weak host] in
            var coveredAt: Double?
            while !Task.isCancelled {
                guard let self, let host, self.softwareHost === host,
                      let next = host.nextUpscaleWindowTransitionSeconds else { break }
                let clock = host.rendererSourceClock
                let playing = (clock?.rate ?? 0) > 0
                if let shownFrame = host.shownFrameWithKnownWindow {
                    if case let .some(shown) = host.takeUpscaleWindowTransition(reachingShown: shownFrame) {
                        await self.presentWindow(shown, clock: clock?.seconds, how: coveredAt == nil ? "shown" : "shown, covered")
                        if coveredAt != nil {
                            coveredAt = nil
                            try? await Task.sleep(for: Self.upscaleWindowUncoverDelay)
                            self.boundView?.uncoverWindowSwitch()
                        }
                        continue
                    }
                    if playing, let now = clock?.seconds, let view = self.boundView {
                        if coveredAt == nil, now >= next - Self.upscaleWindowCoverLead,
                           view.coverWindowSwitch(with: host.displayedFrame()) {
                            coveredAt = now
                        } else if let since = coveredAt, now - since > Self.upscaleWindowCoverTimeout {
                            view.uncoverWindowSwitch()
                            coveredAt = nil
                        }
                    }
                } else {
                    let horizon = (clock?.seconds ?? -.infinity) + (playing ? Self.upscaleWindowLeadSeconds : 0)
                    if case let .some(window) = host.takeUpscaleWindowTransition(through: horizon) {
                        await self.presentWindow(window, clock: clock?.seconds, how: "clock")
                        continue
                    }
                }
                try? await Task.sleep(for: playing ? .milliseconds(4) : .milliseconds(50))
            }
            if coveredAt != nil { self?.boundView?.uncoverWindowSwitch() }
            guard let self else { return }
            self.upscaleWindowPresentationTask = nil
            // A window recorded after the last check and before this line found the loop still running,
            // for this host or for the one that replaced it.
            if let current = self.softwareHost, current.nextUpscaleWindowTransitionSeconds != nil {
                self.presentUpscaleWindows(of: current)
            }
        }
    }
}
