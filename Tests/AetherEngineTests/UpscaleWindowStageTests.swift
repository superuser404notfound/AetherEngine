import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Testing
@testable import AetherEngine

/// The renderer records where the frames' window changes (`UpscaleWindowTag`), at the first frame it
/// applies to, and reports the whole picture's size for a windowed frame.
@Suite("Upscale window transitions in the renderer", .timeLimit(.minutes(3)))
struct UpscaleWindowRendererTests {
    static let tag = UpscaleWindowTag(window: CGRect(x: 0.12, y: 0.13, width: 0.74, height: 0.74),
                                      logicalSize: CGSize(width: 64, height: 36))

    static func frame(_ w: Int, _ h: Int, tag: UpscaleWindowTag?) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attributes, &made)
        let pb = try #require(made)
        tag?.attach(to: pb)
        return pb
    }

    @Test @MainActor
    func transitionsAreRecordedAtTheirFirstFrame() throws {
        let renderer = SampleBufferRenderer()
        let whole = try Self.frame(64, 36, tag: nil)
        let windowed = try Self.frame(64, 36, tag: Self.tag)
        for (ms, pb) in [(0, whole), (42, whole), (83, windowed), (125, windowed), (167, whole)] as [(Int64, CVPixelBuffer)] {
            renderer.enqueue(pixelBuffer: pb, pts: Issue407CadenceTests.pts(ms: ms))
        }
        renderer.drainReorderBuffer()
        #expect(renderer.nextWindowTransitionSeconds == 0)
        // Nothing is due before the first frame's time; at 0.1 s the newest due is the window from 0.083.
        let early: CGRect?? = renderer.takeWindowTransition(through: -0.01)
        #expect(early == Optional<Optional<CGRect>>.none)
        #expect(renderer.takeWindowTransition(through: 0.1) == .some(Self.tag.window))
        #expect(abs((renderer.nextWindowTransitionSeconds ?? 0) - 0.167) < 1e-6)
        #expect(renderer.takeWindowTransition(through: 1) == .some(nil))
        #expect(renderer.nextWindowTransitionSeconds == nil)
    }

    @Test @MainActor
    func aFlushForgetsTheTransitionsAndTheNextFrameStartsOver() throws {
        let renderer = SampleBufferRenderer()
        let windowed = try Self.frame(64, 36, tag: Self.tag)
        for ms in [0, 42] as [Int64] {
            renderer.enqueue(pixelBuffer: windowed, pts: Issue407CadenceTests.pts(ms: ms))
        }
        renderer.drainReorderBuffer()
        renderer.flush(removingDisplayedImage: false)
        #expect(renderer.nextWindowTransitionSeconds == nil)
        renderer.enqueue(pixelBuffer: windowed, pts: Issue407CadenceTests.pts(ms: 2000))
        renderer.drainReorderBuffer()
        #expect(abs((renderer.nextWindowTransitionSeconds ?? 0) - 2) < 1e-6)
    }

    static func readBack(_ pb: CVPixelBuffer) throws -> CVPixelBuffer {
        let surface = try #require(CVPixelBufferGetIOSurface(pb)?.takeUnretainedValue())
        var made: Unmanaged<CVPixelBuffer>?
        CVPixelBufferCreateWithIOSurface(kCFAllocatorDefault, surface, nil, &made)
        return try #require(made?.takeRetainedValue())
    }

    /// The view takes the transitions due by the shown frame's own time, so a window on screen from
    /// before a quick off-and-on is not read as the later return to it.
    @Test @MainActor
    func theViewTakesTransitionsDueByTheShownFrame() throws {
        let renderer = SampleBufferRenderer()
        let first = try Self.frame(64, 36, tag: Self.tag)
        let whole = try Self.frame(64, 36, tag: nil)
        let again = try Self.frame(64, 36, tag: Self.tag)
        for (ms, pb) in [(0, first), (42, whole), (83, again)] as [(Int64, CVPixelBuffer)] {
            renderer.enqueue(pixelBuffer: pb, pts: Issue407CadenceTests.pts(ms: ms))
        }
        renderer.drainReorderBuffer()
        #expect(renderer.takeWindowTransition(reachingShown: try Self.readBack(first)) == .some(Self.tag.window))
        // Still the first windowed frame: the whole frames and the window after them are not due yet.
        let early: CGRect?? = renderer.takeWindowTransition(reachingShown: try Self.readBack(first))
        #expect(early == Optional<Optional<CGRect>>.none)
        #expect(abs((renderer.nextWindowTransitionSeconds ?? 0) - 0.042) < 1e-6)
        // A layer that skipped the whole frames lands on the last window at once.
        #expect(renderer.takeWindowTransition(reachingShown: try Self.readBack(again)) == .some(Self.tag.window))
        #expect(renderer.nextWindowTransitionSeconds == nil)
    }

    /// The layer's readback hands back the same surface without the buffer's attachments.
    @Test @MainActor
    func aReadBackFrameIsKnownByItsSurfaceAndGetsItsTagBack() throws {
        let renderer = SampleBufferRenderer()
        let windowed = try Self.frame(64, 36, tag: Self.tag)
        let whole = try Self.frame(64, 36, tag: nil)
        renderer.enqueue(pixelBuffer: windowed, pts: Issue407CadenceTests.pts(ms: 0))
        renderer.enqueue(pixelBuffer: whole, pts: Issue407CadenceTests.pts(ms: 42))
        renderer.drainReorderBuffer()
        let shown = try Self.readBack(windowed)
        #expect(UpscaleWindowTag.read(from: shown) == nil)
        #expect(renderer.window(ofShown: shown) == .some(Self.tag.window))
        #expect(UpscaleWindowTag.read(from: shown) == Self.tag)
        #expect(renderer.window(ofShown: try Self.readBack(whole)) == .some(nil))
        let stranger = try Self.readBack(try Self.frame(64, 36, tag: nil))
        #expect(renderer.window(ofShown: stranger) == Optional<Optional<CGRect>>.none)
        renderer.flush(removingDisplayedImage: false)
        #expect(renderer.window(ofShown: try Self.readBack(whole)) == Optional<Optional<CGRect>>.none)
    }

    /// A still view does not zoom, so a windowed frame goes where its window sits in the whole picture.
    @Test @MainActor
    func aStillViewPlacesAWindowedFrameAtItsWindow() throws {
        let tile = AetherStillView(frame: CGRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(tile.showStill(try Self.frame(64, 36, tag: Self.tag), gravity: .resizeAspect, isHDR: false))
        let placed = try #require(tile.heldStillMountView).frame
        #expect(abs(placed.minX - 230.4) < 0.01 && abs(placed.minY - 140.4) < 0.01)
        #expect(abs(placed.width - 1420.8) < 0.01 && abs(placed.height - 799.2) < 0.01)
        tile.clearStill()
        #expect(tile.showStill(try Self.frame(64, 36, tag: nil), gravity: .resizeAspect, isHDR: false))
        #expect(try #require(tile.heldStillMountView).frame == tile.bounds)
    }

    @Test @MainActor
    func aWindowedFrameReportsTheWholePicturesSize() throws {
        let renderer = SampleBufferRenderer()
        // A Fit window on a phone is shaped like the phone, not like the picture.
        let windowed = try Self.frame(80, 36, tag: Self.tag)
        _ = renderer.createSampleBuffer(from: windowed, pts: .zero, presentedSize: Self.tag.logicalSize)
        #expect(renderer.displaySize == CGSize(width: 64, height: 36))
    }
}

#if !targetEnvironment(simulator)
import Metal

/// The stage switches to the window at the next frame and back when the zoom ends, without counting it as
/// a rung: nothing degrades, and the whole-frame plan returns as it was.
@Suite("Upscale window in the stage", .serialized, .timeLimit(.minutes(3)),
       .enabled(if: MTLCreateSystemDefaultDevice() != nil))
struct UpscaleWindowStageTests {
    static let uhd = CGSize(width: 3840, height: 2160)
    static let band = CGRect(x: 0, y: 140.0 / 1080, width: 1, height: 800.0 / 1080)

    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func lanczos1080p() throws -> FrameUpscaler {
        let plan = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: 1920, height: 1080, sarNum: 1, sarDen: 1), display: Self.uhd,
            mlScaleFactors: { _, _ in [] }, scaler: .lanczos))
        return try #require(FrameUpscaler(plan: plan, frameInterval: 1.0 / 24))
    }

    @Test @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aZoomWindowsTheNextFrameAndItsEndReturnsTheWholeFrame() throws {
        let up = try lanczos1080p()
        let events = EventLog()
        up.onEvent = { events.append($0) }
        let input = try LanczosFusedKernelTests.frame(1920, 1080, tenBit: false, seed: 1, siting: nil)

        let whole = try #require(up.upscale(input, pts: CMTime(value: 0, timescale: 24)))
        #expect(UpscaleWindowTag.read(from: whole) == nil)
        #expect(CVPixelBufferGetWidth(whole) == 3840 && CVPixelBufferGetHeight(whole) == 2160)

        up.setWindowRequest(UpscaleWindowRequest(area: Self.band, scaling: .cover, viewPixels: Self.uhd))
        let windowed = try #require(up.upscale(input, pts: CMTime(value: 1, timescale: 24)))
        let tag = try #require(UpscaleWindowTag.read(from: windowed))
        #expect(CVPixelBufferGetWidth(windowed) == 3840 && CVPixelBufferGetHeight(windowed) == 2160)
        #expect(abs(tag.window.height - 800.0 / 1080) < 1e-6 && abs(tag.window.width - 1422.2222 / 1920) < 1e-4)
        #expect(tag.logicalSize == Self.uhd)
        #expect(up.plan.window != nil && up.plan.scaler == .lanczos && up.windowsUnderZoom)
        #expect(!up.isDegraded)

        up.setWindowRequest(nil)
        let back = try #require(up.upscale(input, pts: CMTime(value: 2, timescale: 24)))
        #expect(UpscaleWindowTag.read(from: back) == nil)
        #expect(up.plan.window == nil)
        #expect(!up.isDegraded && !up.isDisabled)
        let windows = events.all.compactMap { if case let .window(plan, degraded) = $0 { (plan.window != nil, degraded) } else { nil } }
        #expect(windows.map(\.0) == [true, false] && windows.allSatisfy { !$0.1 })
    }

    /// The one-pass window is a Lanczos pass. Line art, as a zoom took it away in 7.85.0, stays on under the
    /// zoom and the compositor zooms its picture.
    @Test @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aZoomKeepsTheLineArtScaler() throws {
        let plan = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: 960, height: 540, sarNum: 1, sarDen: 1), display: Self.uhd,
            mlScaleFactors: { _, _ in [] }, scaler: .lineArt))
        let up = try #require(FrameUpscaler(plan: plan, frameInterval: 1))
        let input = try LanczosFusedKernelTests.frame(960, 540, tenBit: false, seed: 1, siting: nil)
        up.setWindowRequest(UpscaleWindowRequest(area: Self.band, scaling: .cover, viewPixels: Self.uhd))
        let out = try #require(up.upscale(input, pts: CMTime(value: 0, timescale: 24)))
        #expect(UpscaleWindowTag.read(from: out) == nil)
        #expect(up.plan.scaler == .lineArt && up.plan.window == nil)
        #expect(!up.windowsUnderZoom)
        #expect(!up.isDegraded && !up.isDisabled)
    }

    /// While a stage builds, nobody knows yet that it stays whole: a line-art fallback builds Lanczos, which
    /// windows its first frame. A zoom out waits for that one.
    @Test @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aStageStillBuildingCountsAsWindowing() throws {
        let plan = try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: 960, height: 540, sarNum: 1, sarDen: 1), display: Self.uhd,
            mlScaleFactors: { _, _ in [] }, scaler: .lineArt))
        let queue = DispatchQueue(label: "test.upscale.window.build")
        queue.suspend()
        let up = FrameUpscaler(plan: plan, frameInterval: 1, buildQueue: queue)
        let building = up?.windowsUnderZoom
        queue.resume()
        queue.sync {}
        #expect(building == true)
        #expect(up?.windowsUnderZoom == false)
    }

    /// A zoom that changes nothing on this screen leaves the stage whole.
    @Test @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aZoomThatChangesNothingStaysWhole() throws {
        let up = try lanczos1080p()
        let input = try LanczosFusedKernelTests.frame(1920, 1080, tenBit: false, seed: 1, siting: nil)
        up.setWindowRequest(UpscaleWindowRequest(area: Self.band, scaling: .fit, viewPixels: Self.uhd))
        let out = try #require(up.upscale(input, pts: CMTime(value: 0, timescale: 24)))
        #expect(UpscaleWindowTag.read(from: out) == nil)
        #expect(up.plan.window == nil)
    }
}

@available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [FrameUpscaler.Event] = []
    func append(_ e: FrameUpscaler.Event) { lock.lock(); events.append(e); lock.unlock() }
    var all: [FrameUpscaler.Event] { lock.lock(); defer { lock.unlock() }; return events }
}
#endif
