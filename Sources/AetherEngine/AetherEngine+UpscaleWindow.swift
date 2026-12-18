import CoreGraphics
import Foundation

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
    }
    #endif

    /// Lays the layer out to each recorded window as the clock reaches its first frame, then stops. Polls
    /// every 4 ms while the clock runs, 50 ms while it stands (a paused picture only moves on a seek, whose
    /// first frame is due at once).
    func presentUpscaleWindows(of host: SoftwarePlaybackHost) {
        guard upscaleWindowPresentationTask == nil else { return }
        upscaleWindowPresentationTask = Task { @MainActor [weak self, weak host] in
            while !Task.isCancelled {
                guard let self, let host, self.softwareHost === host,
                      host.nextUpscaleWindowTransitionSeconds != nil else { break }
                let clock = host.rendererSourceClock
                let playing = (clock?.rate ?? 0) > 0
                let horizon = (clock?.seconds ?? -.infinity) + (playing ? Self.upscaleWindowLeadSeconds : 0)
                if case let .some(window) = host.takeUpscaleWindowTransition(through: horizon) {
                    self.boundView?.setPresentedWindow(window)
                    EngineLog.emit(
                        "[Upscale] layer follows the "
                        + (window.map { String(format: "window %.4f,%.4f %.4fx%.4f", $0.minX, $0.minY, $0.width, $0.height) }
                           ?? "whole frame")
                        + String(format: " at clock %.3f", clock?.seconds ?? .nan), category: .swPlayback)
                    continue
                }
                try? await Task.sleep(for: playing ? .milliseconds(4) : .milliseconds(50))
            }
            guard let self else { return }
            self.upscaleWindowPresentationTask = nil
            // A window recorded after the last check and before this line found the loop still running.
            if let host, self.softwareHost === host, host.nextUpscaleWindowTransitionSeconds != nil {
                self.presentUpscaleWindows(of: host)
            }
        }
    }
}
