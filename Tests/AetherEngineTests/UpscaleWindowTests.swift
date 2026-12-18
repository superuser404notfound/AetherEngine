import CoreGraphics
import Foundation
import Testing
@testable import AetherEngine

/// The one-pass Lanczos for a zoomed picture (Sodalite#118 follow-up): the window in the tap tables, the
/// plan that picks it, and the kernel reading it.
@Suite struct UpscaleWindowTests {

    // MARK: - Taps

    /// A window over the whole input is the plain table, so a plan without a window is unchanged.
    @Test(.timeLimit(.minutes(3)))
    func wholeWindowIsThePlainTable() throws {
        for (input, output, offset) in [(1920, 3840, 0.0), (1080, 2160, -0.25), (961, 2160, 0.25), (40, 42, 0)] {
            let plain = try #require(LanczosTaps(inputCount: input, outputCount: output, offset: offset))
            let whole = try #require(LanczosTaps(inputCount: input, outputCount: output, offset: offset,
                                                 start: 0, span: Double(input)))
            #expect(plain == whole)
        }
    }

    /// Output sample `o` sits at `start + (o + 0.5) * span / out - 0.5`: the first and last outputs are half an
    /// output sample inside the window's edges, and the taps still index the whole input.
    @Test(.timeLimit(.minutes(3)))
    func windowPlacesTheSamples() throws {
        let taps = try #require(LanczosTaps(inputCount: 1920, outputCount: 3840, start: 248.875, span: 1422.25))
        let ratio = 1422.25 / 3840
        for o in [0, 1, 1919, 3839] {
            let centre = 248.875 + (Double(o) + 0.5) * ratio - 0.5
            #expect(taps.taps(at: o).first == Int(centre.rounded(.down)) - 2)
        }
        // A ramp comes out as the ramp sampled at those centres, near enough: Lanczos-3 nearly keeps a line.
        let ramp = (0..<1920).map(Double.init)
        let out = taps.apply(ramp)
        for o in [0, 100, 3839] {
            #expect(abs(out[o] - (248.875 + (Double(o) + 0.5) * ratio - 0.5)) < 0.02)
        }
    }

    @Test(.timeLimit(.minutes(3)))
    func windowMustBeAnUpscaleInsideTheInput() {
        #expect(LanczosTaps(inputCount: 1920, outputCount: 1000, start: 0, span: 1422) == nil)
        #expect(LanczosTaps(inputCount: 1920, outputCount: 3840, start: 600, span: 1422) == nil)
        #expect(LanczosTaps(inputCount: 1920, outputCount: 3840, start: -1, span: 1422) == nil)
        #expect(LanczosTaps(inputCount: 1920, outputCount: 3840, start: 0, span: 0) == nil)
        #expect(LanczosTaps(inputCount: 1920, outputCount: 3840, start: 497.75, span: 1422.25) != nil)
    }

    // MARK: - Plan

    static let tv = CGSize(width: 3840, height: 2160)
    static let phone = CGSize(width: 2556, height: 1179)
    static let hd = SourceGeometry(width: 1920, height: 1080, sarNum: 1, sarDen: 1)

    static func band(height: Double) -> CGRect {
        CGRect(x: 0, y: (1 - height / 1080) / 2, width: 1, height: height / 1080)
    }

    /// The design table's rows: Fill on a TV ends at the full panel from a window of the ratio's height,
    /// centred in the picture.
    @Test(.timeLimit(.minutes(3)), arguments: [(800.0, 2.7), (960.0, 2.25), (1038.0, 2160.0 / 1038)])
    func fillOnATVWindowsTheBand(height: Double, zoom: Double) throws {
        let plan = try #require(UpscaleRouteDecision.windowPlan(
            source: Self.hd, area: Self.band(height: height), scaling: .cover, box: Self.tv, display: Self.tv))
        let w = try #require(plan.window)
        #expect(plan.targetWidth == 3840 && plan.targetHeight == 2160)
        #expect(plan.scaler == .lanczos && plan.ewa == nil && plan.mlScale == nil)
        #expect(abs(w.height - 2160 / zoom) < 1e-6)
        #expect(abs(w.width - 3840 / zoom) < 1e-6)
        #expect(abs(w.x + w.width / 2 - 960) < 1e-6 && abs(w.y + w.height / 2 - 540) < 1e-6)
    }

    /// A 4:3 picture pillarboxed into 16:9: the window is the band's width, 810 rows tall.
    @Test(.timeLimit(.minutes(3)))
    func fillPillarbox() throws {
        let area = CGRect(x: 240.0 / 1920, y: 0, width: 1440.0 / 1920, height: 1)
        let plan = try #require(UpscaleRouteDecision.windowPlan(
            source: Self.hd, area: area, scaling: .cover, box: Self.tv, display: Self.tv))
        let w = try #require(plan.window)
        #expect(abs(w.width - 1440) < 1e-6 && abs(w.height - 810) < 1e-6)
        #expect(abs(w.x - 240) < 1e-6 && abs(w.y - 135) < 1e-6)
    }

    /// Fit on a 2.17 phone keeps the whole band: the target is the phone's height and the band's width.
    @Test(.timeLimit(.minutes(3)))
    func fitOnAPhone() throws {
        let area = Self.band(height: 800)
        let plan = try #require(UpscaleRouteDecision.windowPlan(
            source: Self.hd, area: area, scaling: .fit, box: Self.phone, display: Self.phone))
        let w = try #require(plan.window)
        // The 2.4 band fits the phone's width; the phone's 2.17 shape shows some of the bars above and below.
        #expect(plan.targetWidth == 2556)
        #expect(abs(w.width - 1920) < 1e-6)
        #expect(abs(Double(plan.targetHeight) - w.height * 2556 / 1920) < 2)
        #expect(plan.targetHeight <= 1179)
    }

    /// Nothing to window where the zoom changes nothing (the menu greys the choice out), where the area is
    /// the whole frame on a screen of the same shape, or where the view is smaller than the source.
    @Test(.timeLimit(.minutes(3)))
    func noWindowWhereTheZoomChangesNothing() {
        #expect(UpscaleRouteDecision.windowPlan(source: Self.hd, area: CGRect(x: 0, y: 0, width: 1, height: 1),
                                                scaling: .cover, box: Self.tv, display: Self.tv) == nil)
        #expect(UpscaleRouteDecision.windowPlan(source: Self.hd, area: Self.band(height: 800), scaling: .fit,
                                                box: Self.tv, display: Self.tv) == nil)
        #expect(UpscaleRouteDecision.windowPlan(source: Self.hd, area: Self.band(height: 800), scaling: .cover,
                                                box: CGSize(width: 1280, height: 720), display: Self.tv) == nil)
    }

    /// The window, laid out in the unzoomed plane and zoomed by the view's transform, lands on the screen
    /// pixels the target covers: the two geometries agree, so the picture is presented 1:1.
    @Test(.timeLimit(.minutes(3)), arguments: [
        (CGRect(x: 0, y: 140.0 / 1080, width: 1, height: 800.0 / 1080), PictureScaling.cover, tv),
        (CGRect(x: 240.0 / 1920, y: 0, width: 1440.0 / 1920, height: 1), PictureScaling.cover, tv),
        (CGRect(x: 0.05, y: 140.0 / 1080, width: 0.8, height: 800.0 / 1080), PictureScaling.cover, tv),
        (CGRect(x: 0, y: 140.0 / 1080, width: 1, height: 800.0 / 1080), PictureScaling.fit, phone),
        (CGRect(x: 0, y: 140.0 / 1080, width: 1, height: 800.0 / 1080), PictureScaling.cover, phone),
    ])
    func windowAgreesWithTheViewZoom(area: CGRect, scaling: PictureScaling, box: CGSize) throws {
        let plan = try #require(UpscaleRouteDecision.windowPlan(
            source: Self.hd, area: area, scaling: scaling, box: box, display: box))
        let w = try #require(plan.window)
        let n = w.normalized(toWidth: 1920, height: 1080)
        let presentation = CGSize(width: 1920, height: 1080)
        let plane = try #require(PictureFillGeometry.fitPlane(presentationSize: presentation, bounds: box))
        let t = PictureFillGeometry.transform(plane: plane, area: area, bounds: box, scaling: scaling)
        let laid = CGRect(x: plane.minX + n.minX * plane.width, y: plane.minY + n.minY * plane.height,
                          width: n.width * plane.width, height: n.height * plane.height)
        let c = CGPoint(x: box.width / 2, y: box.height / 2)
        let onScreen = CGRect(x: c.x + t.a * (laid.minX - c.x) + t.tx, y: c.y + t.d * (laid.minY - c.y) + t.ty,
                              width: laid.width * t.a, height: laid.height * t.d)
        #expect(abs(onScreen.width - CGFloat(plan.targetWidth)) < 0.5)
        #expect(abs(onScreen.height - CGFloat(plan.targetHeight)) < 0.5)
        // Inside the screen, give or take the even rounding of the target.
        #expect(onScreen.minX > -1.5 && onScreen.maxX < box.width + 1.5)
        #expect(onScreen.minY > -1.5 && onScreen.maxY < box.height + 1.5)
    }
}

#if !targetEnvironment(simulator)
import CoreVideo
import Metal

/// The kernels read a window through the tap tables alone: the GPU output matches a double-precision run of
/// the same taps (rows, then columns, rounded once), and at the window's edges the taps read the real
/// samples past it, not a replicated edge.
@Suite struct UpscaleWindowKernelTests {
    /// One plane of `pb` as codes (8-bit), `channels` interleaved.
    static func plane(_ pb: CVPixelBuffer, _ index: Int) -> (codes: [Double], width: Int, height: Int, channels: Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(pb, index), h = CVPixelBufferGetHeightOfPlane(pb, index)
        let c = index == 0 ? 1 : 2
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, index)
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, index)!.assumingMemoryBound(to: UInt8.self)
        var out = [Double](repeating: 0, count: w * h * c)
        for y in 0..<h { for i in 0..<(w * c) { out[y * w * c + i] = Double(base[y * stride + i]) } }
        return (out, w, h, c)
    }

    /// Rows then columns through `rows`/`columns`, edges replicated at the picture's own bounds, rounded to codes.
    static func reference(_ p: (codes: [Double], width: Int, height: Int, channels: Int),
                          picture: (x: Int, y: Int, w: Int, h: Int), rows: LanczosTaps, columns: LanczosTaps) -> [Double] {
        let c = p.channels
        let ow = rows.outputCount, oh = columns.outputCount
        func src(_ x: Int, _ y: Int, _ ch: Int) -> Double {
            let xx = picture.x + min(max(x, 0), picture.w - 1), yy = picture.y + min(max(y, 0), picture.h - 1)
            return p.codes[(yy * p.width + xx) * c + ch]
        }
        var rowPass = [Double](repeating: 0, count: ow * picture.h * c)
        for y in 0..<picture.h { for o in 0..<ow {
            let (first, w) = rows.taps(at: o)
            for ch in 0..<c {
                rowPass[(y * ow + o) * c + ch] = (0..<6).reduce(0.0) { $0 + Double(w[$1]) * src(first + $1, y, ch) }
            }
        } }
        var out = [Double](repeating: 0, count: ow * oh * c)
        for oy in 0..<oh {
            let (first, w) = columns.taps(at: oy)
            for ox in 0..<ow { for ch in 0..<c {
                let acc = (0..<6).reduce(0.0) { acc, k in
                    acc + Double(w[k]) * rowPass[(min(max(first + k, 0), picture.h - 1) * ow + ox) * c + ch]
                }
                out[(oy * ow + ox) * c + ch] = min(max(acc.rounded(.toNearestOrEven), 0), 255)
            } }
        }
        return out
    }

    // (buffer w, h, picture x, y, w, h, window, target w, h)
    static let cases: [(Int, Int, Int, Int, Int, Int, UpscaleWindow, Int, Int)] = [
        (192, 108, 0, 0, 192, 108, UpscaleWindow(x: 24.875, y: 14, width: 142.25, height: 80), 384, 216),
        (192, 108, 0, 0, 192, 108, UpscaleWindow(x: 24, y: 0, width: 144, height: 81), 384, 216),
        (200, 120, 4, 6, 192, 108, UpscaleWindow(x: 3.7, y: 2.1, width: 184.5, height: 103.8), 386, 218),
        (64, 48, 0, 0, 63, 47, UpscaleWindow(x: 0, y: 0.5, width: 63, height: 30), 128, 62),
    ]

    @Test(.timeLimit(.minutes(3)))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func windowMatchesTheReference() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        for g in Self.cases {
            let input = try LanczosFusedKernelTests.frame(g.0, g.1, tenBit: false, seed: UInt64(g.7), siting: nil)
            let scaler = try LanczosPlaneScaler(device: device, queue: queue, sourceWidth: g.4, sourceHeight: g.5,
                                                targetWidth: g.7, targetHeight: g.8, window: g.6)
            let (out, work) = try scaler.encode(input, picture: FrameUpscaler.PictureRegion(x: g.2, y: g.3, width: g.4, height: g.5))
            work.commandBuffer.commit()
            work.commandBuffer.waitUntilCompleted()
            _ = try work.finish()
            let offset = ChromaSiting.of(input).chromaOffset
            let lumaRows = try #require(LanczosTaps(inputCount: g.4, outputCount: g.7, start: g.6.x, span: g.6.width))
            let lumaCols = try #require(LanczosTaps(inputCount: g.5, outputCount: g.8, start: g.6.y, span: g.6.height))
            let chromaRows = try #require(LanczosTaps(inputCount: (g.4 + 1) / 2, outputCount: g.7 / 2, offset: offset.x,
                                                      start: g.6.x / 2, span: g.6.width / 2))
            let chromaCols = try #require(LanczosTaps(inputCount: (g.5 + 1) / 2, outputCount: g.8 / 2, offset: offset.y,
                                                      start: g.6.y / 2, span: g.6.height / 2))
            for (index, rows, cols) in [(0, lumaRows, lumaCols), (1, chromaRows, chromaCols)] {
                let src = Self.plane(input, index)
                let picture = index == 0 ? (g.2, g.3, g.4, g.5)
                    : (g.2 / 2, g.3 / 2, min((g.4 + 1) / 2, src.width - g.2 / 2), min((g.5 + 1) / 2, src.height - g.3 / 2))
                let expected = Self.reference(src, picture: picture, rows: rows, columns: cols)
                let got = Self.plane(out, index).codes
                #expect(got.count == expected.count)
                let off = zip(got, expected).map { abs($0 - $1) }
                let worst = off.max() ?? 0
                let offByOne = off.filter { $0 > 0 }.count
                #expect(worst <= 1, "\(g) plane \(index): worst \(worst)")
                #expect(Double(offByOne) <= 0.001 * Double(off.count), "\(g) plane \(index): \(offByOne) off by one")
            }
        }
    }

    /// A window whose edges sit inside the picture reads the samples past them: a picture that is flat inside
    /// the window and bright outside it rings at the window's edge, where a replicated edge would stay flat.
    @Test(.timeLimit(.minutes(3)))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func windowEdgesReadTheRealNeighbours() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        var made: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            attrs as CFDictionary, &made)
        let pb = try #require(made)
        CVPixelBufferLockBaseAddress(pb, [])
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let luma = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<64 { for x in 0..<64 { luma[y * stride + x] = (16..<48).contains(x) ? 100 : 200 } }
        let cstride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<32 { for i in 0..<64 { chroma[y * cstride + i] = 128 } }
        CVPixelBufferUnlockBaseAddress(pb, [])
        let scaler = try LanczosPlaneScaler(device: device, queue: queue, sourceWidth: 64, sourceHeight: 64,
                                            targetWidth: 128, targetHeight: 128,
                                            window: UpscaleWindow(x: 16, y: 0, width: 32, height: 64))
        let (out, work) = try scaler.encode(pb, picture: FrameUpscaler.PictureRegion(x: 0, y: 0, width: 64, height: 64))
        work.commandBuffer.commit()
        work.commandBuffer.waitUntilCompleted()
        _ = try work.finish()
        let row = Self.plane(out, 0).codes.prefix(128)
        #expect(row[0] != 100, "the window's left edge saw the bright samples past it")
        #expect(row[64] == 100, "the middle stays flat")
    }

    /// The part of the picture a zoom leaves on screen, which decides whether a zoom change reveals more.
    @Test(.timeLimit(.minutes(3)))
    func visibleAreaIsWhatTheZoomLeavesOnScreen() {
        let size = CGSize(width: 1920, height: 1080)
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        #expect(PictureFillGeometry.visibleArea(presentationSize: size, area: nil, bounds: size) == whole)
        // A 2.39 picture in a 16:9 frame, filled: its height covers the view, its sides are cut.
        let scope = CGRect(x: 0, y: 0.128, width: 1, height: 0.744)
        let shown = PictureFillGeometry.visibleArea(presentationSize: size, area: scope, bounds: size)
        #expect(abs(shown.minX - 0.128) < 1e-9 && abs(shown.width - 0.744) < 1e-9)
        #expect(abs(shown.minY - 0.128) < 1e-9 && abs(shown.height - 0.744) < 1e-9)
        // Fit shows the whole area and the bars around it are cut to the picture.
        let fit = PictureFillGeometry.visibleArea(presentationSize: size, area: scope, bounds: size, scaling: .fit)
        #expect(whole.contains(fit) && fit.insetBy(dx: -1e-9, dy: -1e-9).contains(scope))
    }

}
#endif
