#if !targetEnvironment(simulator)
import Foundation
import Testing
import CoreGraphics
import CoreMedia
import CoreVideo
import Metal
import VideoToolbox
@testable import AetherEngine

private enum UpscalerGate {
    static var gpuAvailable: Bool {
        guard #available(macOS 26, iOS 26, tvOS 26, visionOS 26, *) else { return false }
        return MTLCreateSystemDefaultDevice() != nil
    }

    /// AE#957: an ML plan (720p, VT 1.5x, then Lanczos to 2160p) builds: a VT session and Lanczos.
    /// Enough for the tests that fake or fail every ML pass. GitHub's runner VMs report support and still
    /// refuse some sessions ("Fail to create effect configuration" for 2x at 720p), so building decides.
    static let mlStageBuilds: Bool = {
        guard #available(macOS 26, iOS 26, tvOS 26, visionOS 26, *), gpuAvailable,
              VTLowLatencySuperResolutionScalerConfiguration.isSupported,
              let plan = UpscaleRouteDecision.makePlan(
                  source: SourceGeometry(width: 1280, height: 720, sarNum: 1, sarDen: 1),
                  display: CGSize(width: 3840, height: 2160), mlScaleFactors: { _, _ in [1.5] })
        else { return false }
        return FrameUpscaler(plan: plan, frameInterval: 1.0 / 24) != nil
    }()

    /// `isSupported` is true on GitHub's macOS runner VMs, yet every real ML pass fails there, so one
    /// real pass decides.
    static let mlAvailable: Bool = {
        guard #available(macOS 26, iOS 26, tvOS 26, visionOS 26, *), gpuAvailable,
              VTLowLatencySuperResolutionScalerConfiguration.isSupported,
              let plan = UpscaleRouteDecision.makePlan(
                  source: SourceGeometry(width: 1280, height: 720, sarNum: 1, sarDen: 1),
                  display: CGSize(width: 1920, height: 1080), mlScaleFactors: { _, _ in [1.5] }),
              let up = FrameUpscaler(plan: plan, frameInterval: 1.0 / 24),
              let frame = try? TestFrames.nv12(1280, 720)
        else { return false }
        guard up.upscale(frame) != nil else {
            print("[FrameUpscalerTests] VT super resolution reports support but a real pass failed, skipping the ML tests")
            return false
        }
        return true
    }()
}

/// One frame in, one frame out: sizes, colour tags, flat-field fidelity, mid-stream size changes and
/// the disable paths. GPU and OS 26 gated; the ML tests also need VT low-latency super resolution.
@Suite("Frame upscaler", .serialized, .offCooperativePoolOneLane, .timeLimit(.minutes(10)),
       .enabled(if: UpscalerGate.gpuAvailable))
struct FrameUpscalerTests {

    private static let uhd = CGSize(width: 3840, height: 2160)

    init() {
        if #available(macOS 26, iOS 26, tvOS 26, visionOS 26, *) {
            FrameUpscaler.resetMLCostMemoryForTesting()
            FrameUpscaler.resetMLRefusalMemoryForTesting()
        }
    }

    private func plan(_ w: Int, _ h: Int, sar: (Int, Int) = (1, 1), display: CGSize = uhd, ml: [Float]) throws -> UpscalePlan {
        try #require(UpscaleRouteDecision.makePlan(
            source: SourceGeometry(width: w, height: h, sarNum: sar.0, sarDen: sar.1),
            display: display, mlScaleFactors: { _, _ in ml }))
    }

    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    private func upscaler(_ plan: UpscalePlan, frameInterval: Double = 1.0 / 24) throws -> FrameUpscaler {
        try #require(FrameUpscaler(plan: plan, frameInterval: frameInterval))
    }

    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func sd2xThenLanczosDeliversTargetSize() throws {
        let p = try plan(720, 480, sar: (8, 9), ml: [2])
        #expect(p.mlScale == 2 && p.targetWidth == 2880 && p.targetHeight == 2160 && p.needsFinalScale)
        let up = try upscaler(p)
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        for _ in 0..<10 {
            let out = try #require(up.upscale(input))
            #expect(CVPixelBufferGetWidth(out) == 2880 && CVPixelBufferGetHeight(out) == 2160)
            #expect(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        }
        let s = up.stats
        #expect(s.framesUpscaled == 10 && s.failures == 0)
        print(String(format: "[FrameUpscalerTests] 720x480 ML 2x + Lanczos -> 2880x2160: mean %.2f ms, max %.2f ms", s.meanMs, s.maxMs))
    }

    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func outputCarriesSquarePixelsAndInputColour() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: [2]))
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        let out = try #require(up.upscale(input))
        let par = try #require(CVBufferCopyAttachment(out, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any])
        #expect(par[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String] as? Int == 1)
        #expect(par[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] as? Int == 1)
        for key in [kCVImageBufferColorPrimariesKey, kCVImageBufferTransferFunctionKey, kCVImageBufferYCbCrMatrixKey] {
            let a = CVBufferCopyAttachment(input, key, nil) as? String
            let b = CVBufferCopyAttachment(out, key, nil) as? String
            #expect(a != nil && a == b, "\(key)")
        }
    }

    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func mlLandingOnTheTargetNeedsNoLanczos() throws {
        let p = try plan(1280, 720, display: CGSize(width: 1920, height: 1080), ml: [1.5])
        #expect(p.mlScale == 1.5 && !p.needsFinalScale)
        let up = try upscaler(p)
        let out = try #require(up.upscale(try TestFrames.nv12(1280, 720)))
        #expect(CVPixelBufferGetWidth(out) == 1920 && CVPixelBufferGetHeight(out) == 1080)
        print(String(format: "[FrameUpscalerTests] 1280x720 ML 1.5x -> 1920x1080: %.2f ms", up.stats.meanMs))
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func sdWithoutMLRunsLanczosAlone() throws {
        let p = try plan(720, 480, sar: (8, 9), ml: [])
        #expect(p.mlScale == nil && p.scaler == .lanczos)
        let up = try upscaler(p)
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        for _ in 0..<5 {
            let out = try #require(up.upscale(input))
            #expect(CVPixelBufferGetWidth(out) == 2880 && CVPixelBufferGetHeight(out) == 2160)
        }
        #expect(up.plan.scaler == .lanczos)
        print(String(format: "[FrameUpscalerTests] 720x480 Lanczos -> 2880x2160: mean %.2f ms", up.stats.meanMs))
    }

    /// A stage built on a queue passes frames through until it is ready (a cold VT session start hung the
    /// main thread ~4 s on Apple TV), then upscales.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func backgroundBuildPassesFramesThroughUntilReady() throws {
        let queue = DispatchQueue(label: "test.upscale.build")
        queue.suspend()
        let up = try #require(FrameUpscaler(
            plan: try plan(720, 480, sar: (8, 9), ml: []), frameInterval: 1.0 / 24, buildQueue: queue))
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        #expect(up.upscale(input) == nil)
        #expect(!up.isDisabled && up.delivered == nil)
        queue.resume()
        queue.sync {}
        let out = try #require(up.upscale(input))
        #expect(CVPixelBufferGetWidth(out) == 2880 && CVPixelBufferGetHeight(out) == 2160)
    }

    /// A stage that cannot be built on its queue disables itself with an event instead of failing the init.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func backgroundBuildFailureDisables() throws {
        // A Lanczos plan that shrinks: LanczosTaps refuses it, so the stage cannot be built.
        let p = UpscalePlan(sourceWidth: 1280, sourceHeight: 720, mlScale: nil, mlOutputWidth: 640, mlOutputHeight: 360,
                            targetWidth: 640, targetHeight: 360, displayWidth: 1920, displayHeight: 1080,
                            scaler: .lanczos)
        #expect(FrameUpscaler(plan: p, frameInterval: 1.0 / 24) == nil)
        let queue = DispatchQueue(label: "test.upscale.build")
        queue.suspend()
        let up = try #require(FrameUpscaler(plan: p, frameInterval: 1.0 / 24, buildQueue: queue))
        let events = EventLog()
        up.onEvent = { events.add($0) }
        queue.resume()
        queue.sync {}
        #expect(up.isDisabled)
        #expect(!up.windowsUnderZoom, "a zoom out does not wait for a stage that is off")
        #expect(up.disabledReason?.contains("is not an upscale") == true, "\(String(describing: up.disabledReason))")
        if case .disabled = events.all.last {} else { Issue.record("last event \(String(describing: events.all.last))") }
        #expect(up.upscale(try TestFrames.nv12(1280, 720)) == nil)
    }

    /// Lanczos alone keeps every sample. VT's ML pass carries a +-1 texture and its edge ringing falls in a
    /// cropped margin, so the ML paths get +-4 with no border exemption.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func flatGreyStaysFlatGrey() throws {
        let grey = try TestFrames.nv12(720, 480, y: 126, c: 128)
        let lanczos = try #require(try upscaler(try plan(720, 480, sar: (8, 9), ml: [])).upscale(grey))
        let all = TestFrames.planeRange(lanczos)
        #expect(all.y.lowerBound >= 124 && all.y.upperBound <= 128, "Lanczos Y \(all.y)")
        #expect(all.c.lowerBound >= 126 && all.c.upperBound <= 130, "Lanczos C \(all.c)")

        guard UpscalerGate.mlAvailable else { return }
        let mlOnly = try upscaler(try plan(720, 480, display: CGSize(width: 1440, height: 960), ml: [2]))
        let both = try upscaler(try plan(720, 480, sar: (8, 9), ml: [2]))
        for (name, up) in [("ML", mlOnly), ("ML+Lanczos", both)] {
            let out = try #require(up.upscale(grey))
            let r = TestFrames.planeRange(out)
            #expect(r.y.lowerBound >= 122 && r.y.upperBound <= 130, "\(name) Y \(r.y)")
            #expect(abs(r.meanY - 126) < 0.5, "\(name) mean Y \(r.meanY)")
            #expect(abs(r.meanC - 128) < 0.5, "\(name) mean C \(r.meanC)")
        }
    }

    /// The picture edge keeps the source's detail: on a wave across each axis (16-sample period, amplitude 60)
    /// the outer output samples stay near a bilinear scale of the source, both where the source is padded
    /// before the ML pass (720x480 at 2x, 720p rows) and where VT's size limit leaves no room for it (720p
    /// columns). The margin is mirrored, so a wave cut mid-slope gets a kink there that the ML pass sharpens
    /// (up to 13 off in the outer 4 samples, against 4 in the middle); a repeated row misses by 47 to 81.
    @Test(.enabled(if: UpscalerGate.mlAvailable), arguments: [(720, 480, Float(2)), (1280, 720, Float(1.5))])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func mlOutputEdgeFollowsTheSource(width: Int, height: Int, scale: Float) throws {
        let ow = Int((Float(width) * scale).rounded()), oh = Int((Float(height) * scale).rounded())
        let up = try upscaler(try plan(width, height, display: CGSize(width: ow, height: oh), ml: [scale]))
        func wave(_ i: Double) -> Double { 128 + 60 * sin(i * .pi / 8) }
        for vertical in [false, true] {
            let input = try TestFrames.nv12(width, height, y: 0, c: 128)
            TestFrames.paintLuma(input) { x, y in UInt8(wave(Double(vertical ? y : x)).rounded()) }
            let out = try #require(up.upscale(input))
            #expect(CVPixelBufferGetWidth(out) == ow && CVPixelBufferGetHeight(out) == oh)
            CVPixelBufferLockBaseAddress(out, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
            let p = CVPixelBufferGetBaseAddressOfPlane(out, 0)!.assumingMemoryBound(to: UInt8.self)
            let s = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
            let n = vertical ? height : width, on = vertical ? oh : ow
            func expected(_ i: Int) -> Double {
                let src = min(max((Double(i) + 0.5) * Double(n) / Double(on) - 0.5, 0), Double(n - 1))
                let i0 = floor(src), a = src - i0
                return wave(i0) + (wave(min(i0 + 1, Double(n - 1))) - wave(i0)) * a
            }
            func worst(_ band: [Int]) -> Double {
                var worst = 0.0
                for i in band {
                    for j in stride(from: 32, to: (vertical ? ow : oh) - 32, by: 7) {
                        let v = vertical ? p[i * s + j] : p[j * s + i]
                        worst = max(worst, abs(Double(v) - expected(i)))
                    }
                }
                return worst
            }
            let edge = worst(Array(0..<24) + Array((on - 24)..<on)), inner = worst(Array((on / 2 - 48)..<(on / 2 + 48)))
            #expect(edge <= 16, "\(width)x\(height) \(vertical ? "rows" : "columns"): edge \(edge), interior \(inner)")
            print("[FrameUpscalerTests] \(width)x\(height) \(vertical ? "rows" : "columns"): edge \(edge), interior \(inner)")
        }
    }

    /// A DVD's dark half-line at the frame edge (AE#846, classicjazz): the ML pass sharpened it into a bright
    /// overshoot three rows in (156 on a 126 field), seen as a thin line around the picture. The outer band is
    /// a bilinear scale of the source now, so the line fades out as it does with upscaling off.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func darkEdgeLineGetsNoOvershoot() throws {
        let up = try upscaler(try plan(720, 480, display: CGSize(width: 1440, height: 960), ml: [2]))
        let input = try TestFrames.nv12(720, 480, y: 126, c: 128)
        TestFrames.paintLuma(input) { x, y in y < 2 || x < 2 || y >= 478 || x >= 718 ? 16 : 126 }
        let out = try #require(up.upscale(input))
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(out, .readOnly) }
        let p = CVPixelBufferGetBaseAddressOfPlane(out, 0)!.assumingMemoryBound(to: UInt8.self)
        let s = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
        for i in Array(0..<16) + Array((960 - 16)..<960) { #expect(p[i * s + 720] <= 132, "row \(i): \(p[i * s + 720])") }
        for i in Array(0..<16) + Array((1440 - 16)..<1440) { #expect(p[480 * s + i] <= 132, "column \(i): \(p[480 * s + i])") }
    }

    /// The edge band is exactly a bilinear scale of the source, in both planes and on all four sides. Noise
    /// makes every tap count. Pins the pointer form `rescaleEdges` took for Debug builds (AE#1097).
    @Test(.enabled(if: UpscalerGate.mlAvailable), arguments: [(720, 480, Float(2)), (1280, 720, Float(1.5))])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func edgeBandIsABilinearScaleOfTheSource(width: Int, height: Int, scale: Float) throws {
        let ow = Int((Float(width) * scale).rounded()), oh = Int((Float(height) * scale).rounded())
        let up = try upscaler(try plan(width, height, display: CGSize(width: ow, height: oh), ml: [scale]))
        let input = try TestFrames.nv12(width, height)
        func noise(_ i: Int) -> UInt8 { UInt8(truncatingIfNeeded: (i &* 2_654_435_761) >> 13) }
        CVPixelBufferLockBaseAddress(input, [])
        for plane in 0..<2 {
            let p = CVPixelBufferGetBaseAddressOfPlane(input, plane)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(input, plane)
            for row in 0..<CVPixelBufferGetHeightOfPlane(input, plane) {
                for x in 0..<(width) { p[row * stride + x] = noise(plane * 1_000_003 + row * width + x) }
            }
        }
        CVPixelBufferUnlockBaseAddress(input, [])
        let out = try #require(up.upscale(input))
        CVPixelBufferLockBaseAddress(input, .readOnly)
        CVPixelBufferLockBaseAddress(out, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(out, .readOnly)
            CVPixelBufferUnlockBaseAddress(input, .readOnly)
        }
        for plane in 0..<2 {
            let channels = plane == 0 ? 1 : 2, band = plane == 0 ? 8 : 4
            let s = CVPixelBufferGetBaseAddressOfPlane(input, plane)!.assumingMemoryBound(to: UInt8.self)
            let d = CVPixelBufferGetBaseAddressOfPlane(out, plane)!.assumingMemoryBound(to: UInt8.self)
            let ss = CVPixelBufferGetBytesPerRowOfPlane(input, plane), ds = CVPixelBufferGetBytesPerRowOfPlane(out, plane)
            let sw = CVPixelBufferGetWidthOfPlane(input, plane), sh = CVPixelBufferGetHeightOfPlane(input, plane)
            let w = CVPixelBufferGetWidthOfPlane(out, plane), h = CVPixelBufferGetHeightOfPlane(out, plane)
            func tap(_ i: Int, _ n: Int, _ source: Int) -> (Int, Int, Double) {
                let p = min(max((Double(i) + 0.5) * Double(source) / Double(n) - 0.5, 0), Double(source - 1))
                return (Int(p), min(Int(p) + 1, source - 1), p - floor(p))
            }
            var worst = 0.0, checked = 0
            for y in 0..<h {
                let (y0, y1, ay) = tap(y, h, sh)
                for x in 0..<w where y < band || y >= h - band || x < band || x >= w - band {
                    let (x0, x1, ax) = tap(x, w, sw)
                    for c in 0..<channels {
                        func v(_ row: Int, _ col: Int) -> Double { Double(s[row * ss + col * channels + c]) }
                        let top = v(y0, x0) + (v(y0, x1) - v(y0, x0)) * ax
                        let bottom = v(y1, x0) + (v(y1, x1) - v(y1, x0)) * ax
                        let expected = top + (bottom - top) * ay
                        worst = max(worst, abs(Double(d[y * ds + x * channels + c]) - expected))
                        checked += 1
                    }
                }
            }
            #expect(checked > 0)
            #expect(worst <= 0.51, "plane \(plane): worst \(worst) over \(checked) samples")
        }
    }

    /// The worst flat field for VT's edge ringing (near white, 1.5x) stays flat to the last sample.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func brightFlatFieldHasNoEdgeRinging() throws {
        let up = try upscaler(try plan(1280, 720, display: CGSize(width: 1920, height: 1080), ml: [1.5]))
        let out = try #require(up.upscale(try TestFrames.nv12(1280, 720, y: 235, c: 128)))
        let r = TestFrames.planeRange(out)
        #expect(r.y.lowerBound >= 231 && r.y.upperBound <= 239, "Y \(r.y)")
        #expect(r.c.lowerBound >= 126 && r.c.upperBound <= 130, "C \(r.c)")
    }

    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func reconfiguresOnInputSizeChange() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: FrameUpscaler.mlScaleFactors(720, 480)))
        let first = try #require(up.upscale(try TestFrames.nv12(720, 480, par: (8, 9))))
        #expect(CVPixelBufferGetWidth(first) == 2880 && CVPixelBufferGetHeight(first) == 2160)
        let second = try #require(up.upscale(try TestFrames.nv12(704, 576)))
        #expect(CVPixelBufferGetWidth(second) == 2640 && CVPixelBufferGetHeight(second) == 2160)
        #expect(!up.isDisabled)
    }

    /// A cropped stream: the decoder buffer has padding rows below a clean aperture. The aperture is the
    /// picture, the padding (white here) must not reach the output, and the output carries no aperture or
    /// field tags of the input's geometry.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func upscalesTheCleanApertureOnly() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: []))
        let input = try TestFrames.nv12(720, 496, par: (8, 9), y: 126, c: 128)
        TestFrames.paint(input, rows: 480..<496, y: 235)
        let aperture: [String: Any] = [kCVImageBufferCleanApertureWidthKey as String: 720,
                                       kCVImageBufferCleanApertureHeightKey as String: 480,
                                       kCVImageBufferCleanApertureHorizontalOffsetKey as String: 0,
                                       kCVImageBufferCleanApertureVerticalOffsetKey as String: -8]
        CVBufferSetAttachment(input, kCVImageBufferCleanApertureKey, aperture as CFDictionary, .shouldPropagate)
        CVBufferSetAttachment(input, kCVImageBufferFieldCountKey, 1 as CFNumber, .shouldPropagate)

        let out = try #require(up.upscale(input))
        #expect(CVPixelBufferGetWidth(out) == 2880 && CVPixelBufferGetHeight(out) == 2160)
        #expect(up.plan.sourceWidth == 720 && up.plan.sourceHeight == 480)
        #expect(CVBufferCopyAttachment(out, kCVImageBufferCleanApertureKey, nil) == nil)
        #expect(CVBufferCopyAttachment(out, kCVImageBufferFieldCountKey, nil) == nil)
        #expect(CVBufferCopyAttachment(out, kCVImageBufferYCbCrMatrixKey, nil) != nil)
        let range = TestFrames.planeRange(out)
        #expect(range.y.lowerBound >= 124 && range.y.upperBound <= 128, "Y \(range.y)")
    }

    /// A VT pass that never calls back (session invalidated by backgrounding, media-services reset) must
    /// not hold the frame thread: bounded wait, original frame delivered, and the abandoned destination
    /// never handed out later.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func hungMLPassTimesOutAndNeverReusesItsBuffer() throws {
        let up = try upscaler(try plan(1280, 720, display: CGSize(width: 1920, height: 1080), ml: [1.5]),
                              frameInterval: 1.0 / 60)
        let hung = BufferLog()
        up.mlSubmitOverride = { params, _ in if let b = params.destinationFrame?.buffer { hung.add(b) } }
        let input = try TestFrames.nv12(1280, 720)
        for _ in 0..<2 {
            let t0 = Date()
            #expect(up.upscale(input) == nil)
            // The override never answers, so coming back at all is the bounded wait. Loose for a busy machine.
            #expect(Date().timeIntervalSince(t0) < 10)
        }
        #expect(up.stats.failures == 2 && !up.isDisabled)
        up.mlSubmitOverride = nil
        for _ in 0..<6 {
            let out = try #require(up.upscale(input))
            #expect(!hung.contains(out))
        }
        #expect(hung.count == 2)
    }

    /// The ML pass takes 8-bit 4:2:0 only, so 10-bit passes an ML stage by. Lanczos takes 10-bit, and
    /// anything that is not 4:2:0 passes it by.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func unsupportedFormatPassesThrough() throws {
        let lanczos = try upscaler(try plan(720, 480, ml: []))
        let fourTwoTwo = try TestFrames.buffer(720, 480, format: kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange)
        #expect(lanczos.upscale(fourTwoTwo) == nil)
        #expect(!lanczos.isDisabled)
        let tenBit = try TestFrames.buffer(720, 480, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(lanczos.upscale(tenBit) != nil)
        #expect(lanczos.upscale(try TestFrames.nv12(720, 480)) != nil)

        guard UpscalerGate.mlAvailable else { return }
        let ml = try upscaler(try plan(720, 480, ml: [2]))
        #expect(ml.upscale(tenBit) == nil)
        #expect(!ml.isDisabled)
        #expect(ml.upscale(try TestFrames.nv12(720, 480)) != nil)
    }

    /// The ladder: an over-budget ML + Lanczos stage first drops the ML pass, the part that costs, and
    /// carries on with Lanczos alone to the same target; only that stage tripping again disables.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func ladderDropsTheMLPassBeforeDisabling() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: [2]), frameInterval: 0.0001)
        let events = EventLog()
        up.onEvent = { events.add($0) }
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        for _ in 0..<FrameUpscaler.budgetWindow {
            let out = try #require(up.upscale(input))
            #expect(CVPixelBufferGetWidth(out) == 2880 && CVPixelBufferGetHeight(out) == 2160)
        }
        #expect(!up.isDisabled && up.isDegraded)
        #expect(up.plan.scaler == .lanczos && up.plan.mlScale == nil)
        #expect(up.plan.targetWidth == 2880 && up.plan.targetHeight == 2160)
        #expect(events.degradedPlans.map(\.scaler) == [.lanczos])

        for i in 0..<(FrameUpscaler.budgetWindow - 1) {
            let out = try #require(up.upscale(input), "frame \(i)")
            #expect(CVPixelBufferGetWidth(out) == 2880 && CVPixelBufferGetHeight(out) == 2160)
            let par = try #require(CVBufferCopyAttachment(out, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any])
            #expect(par[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String] as? Int == 1)
            #expect(par[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] as? Int == 1)
            #expect(!up.isDisabled)
        }
        _ = up.upscale(input)
        #expect(up.isDisabled)
        #expect(up.upscale(input) == nil)
        if case .disabled = events.all.last {} else { Issue.record("last event \(String(describing: events.all.last))") }
    }

    /// After an ML overrun a rebuild follows the cost memory per size: an SD size whose ML pass is at least
    /// as heavy runs Lanczos alone, published as degraded.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aRebuildAfterAnMLOverrunFollowsTheCostMemory() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: [2]), frameInterval: 0.0001)
        let events = EventLog()
        up.onEvent = { events.add($0) }
        let sd = try TestFrames.nv12(720, 480, par: (8, 9))
        for _ in 0..<FrameUpscaler.budgetWindow { _ = up.upscale(sd) }
        try #require(up.isDegraded && !up.isDisabled && up.plan.scaler == .lanczos)
        let heavier = try plan(720, 576, ml: FrameUpscaler.mlScaleFactors(720, 576))
        guard heavier.mlScale != nil, heavier.mlOutputWidth * heavier.mlOutputHeight >= 1440 * 960 else { return }
        let out = try #require(up.upscale(try TestFrames.nv12(720, 576)))
        #expect(up.plan.scaler == .lanczos && up.plan.sourceWidth == 720 && up.plan.sourceHeight == 576)
        #expect(up.plan.ewa == nil)
        #expect(CVPixelBufferGetWidth(out) == up.plan.targetWidth && CVPixelBufferGetHeight(out) == up.plan.targetHeight)
        if case let .firstFrame(p, degraded) = events.all.last {
            #expect(degraded && p.sourceHeight == 576 && p.scaler == .lanczos)
        } else { Issue.record("last event \(String(describing: events.all.last))") }
    }

    /// A cost drop is per size: a lighter size whose ML pass the memory does not cover runs it again, and the
    /// stage is no longer published as degraded.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aLighterSizeAfterAnMLOverrunRunsTheMLPassAgainUndegraded() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: [2]), frameInterval: 0.0001)
        let events = EventLog()
        up.onEvent = { events.add($0) }
        for _ in 0..<FrameUpscaler.budgetWindow { _ = up.upscale(try TestFrames.nv12(720, 480, par: (8, 9))) }
        try #require(up.isDegraded && up.plan.scaler == .lanczos)
        let lighter = try plan(640, 360, ml: FrameUpscaler.mlScaleFactors(640, 360))
        guard lighter.mlScale != nil, lighter.mlOutputWidth * lighter.mlOutputHeight < 1440 * 960 else { return }
        _ = try #require(up.upscale(try TestFrames.nv12(640, 360)))
        #expect(up.plan.scaler == .automatic && up.plan.mlScale != nil)
        #expect(!up.isDegraded)
        if case let .firstFrame(p, degraded) = events.all.last {
            #expect(!degraded && p.scaler == .automatic && p.mlScale != nil)
        } else { Issue.record("last event \(String(describing: events.all.last))") }
    }

    /// Dropping the ML pass is no line-art style fallback: a later size still follows the options, so a
    /// live channel that moves from SD to 1080p with `upscalesFullHDVideo` off passes through.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aDroppedMLPassKeepsFollowingTheOptions() throws {
        let policy = UpscaleSizePolicy(lowResolution: true, requested: .automatic, fullHD: false)
        let up = try #require(FrameUpscaler(plan: try plan(720, 480, sar: (8, 9), ml: [2]), frameInterval: 0.0001,
                                            sizePolicy: policy))
        let sd = try TestFrames.nv12(720, 480, par: (8, 9))
        for _ in 0..<FrameUpscaler.budgetWindow { _ = up.upscale(sd) }
        try #require(up.isDegraded && !up.isDisabled && up.plan.scaler == .lanczos)
        #expect(up.upscale(try TestFrames.nv12(1920, 1080)) == nil)
        #expect(!up.isDisabled)
    }

    /// Every path that builds a stage asks the same helper: a failed pass drops ML at every size, an overrun
    /// only where the cost memory covers the pass, and a plan without an ML pass is left alone.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func planAfterMLCostDropsThePassOnlyWhereItShould() throws {
        let p = try plan(720, 480, sar: (8, 9), ml: [2])
        let free = FrameUpscaler.planAfterMLCost(p, mlDropped: false, frameInterval: 1.0 / 24)
        #expect(free.plan == p && free.remembered == nil)
        let failed = FrameUpscaler.planAfterMLCost(p, mlDropped: true, frameInterval: 1.0 / 24)
        #expect(failed.plan == p.withoutMLPass && failed.remembered == nil)
        MLCostMemory.record(.init(width: 1440, height: 960, frameInterval: 1.0 / 24, meanMs: 40))
        let covered = FrameUpscaler.planAfterMLCost(p, mlDropped: false, frameInterval: 1.0 / 24)
        #expect(covered.plan == p.withoutMLPass && covered.remembered != nil)
        #expect(FrameUpscaler.planAfterMLCost(p, mlDropped: false, frameInterval: 1.0 / 12).remembered == nil, "slower")
        let lanczos = try plan(720, 480, sar: (8, 9), ml: [])
        #expect(FrameUpscaler.planAfterMLCost(lanczos, mlDropped: true, frameInterval: 1.0 / 24).plan == lanczos)
    }

    /// An ML overrun is remembered for the process: a fresh stage with the same plan and interval (a host
    /// rebuild) starts with Lanczos alone instead of paying for another overrun window.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func anMLOverrunIsRememberedForTheProcess() throws {
        let p = try plan(720, 480, sar: (8, 9), ml: [2])
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        let first = try upscaler(p, frameInterval: 0.0001)
        for _ in 0..<FrameUpscaler.budgetWindow { _ = first.upscale(input) }
        try #require(first.isDegraded && !first.isDisabled)

        let up = try upscaler(p, frameInterval: 0.0001)
        let events = EventLog()
        up.onEvent = { events.add($0) }
        let out = try #require(up.upscale(input))
        #expect(CVPixelBufferGetWidth(out) == 2880 && CVPixelBufferGetHeight(out) == 2160)
        #expect(up.isDegraded && !up.isDisabled && up.plan.scaler == .lanczos)
        if case let .firstFrame(fp, degraded) = events.all.first {
            #expect(degraded && fp.scaler == .lanczos && fp.targetWidth == 2880)
        } else { Issue.record("first event \(String(describing: events.all.first))") }
    }

    /// The memory covers an ML pass at least as large at a rate no slower, and nothing without an ML pass.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func theMLCostMemoryCoversOnlyHeavierAndFasterPasses() throws {
        MLCostMemory.record(.init(width: 1440, height: 960, frameInterval: 1.0 / 60, meanMs: 20))
        let heavy = try plan(720, 480, sar: (8, 9), ml: [2])
        #expect(MLCostMemory.overrun(covering: heavy, frameInterval: 1.0 / 60) != nil)
        #expect(MLCostMemory.overrun(covering: heavy, frameInterval: 1.0 / 24) == nil, "slower")
        let lighter = try plan(720, 480, sar: (8, 9), ml: [1.5])
        #expect(MLCostMemory.overrun(covering: lighter, frameInterval: 1.0 / 60) == nil, "lighter")
        let lanczos = try plan(720, 480, sar: (8, 9), ml: [])
        #expect(MLCostMemory.overrun(covering: lanczos, frameInterval: 1.0 / 60) == nil, "no ML pass")
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func lanczosAloneDisablesDirectly() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: []), frameInterval: 0.0001)
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        for _ in 0..<FrameUpscaler.budgetWindow { _ = up.upscale(input) }
        #expect(up.isDisabled && !up.isDegraded)
    }

    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func timingBreakdownIsRecorded() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: FrameUpscaler.mlScaleFactors(720, 480)))
        let input = try TestFrames.nv12(720, 480, par: (8, 9))
        for _ in 0..<FrameUpscaler.budgetWindow { _ = try #require(up.upscale(input)) }
        let t = up.stats.stageMeanMs
        for (name, v) in [("copy", t.copy), ("ml", t.ml), ("edge", t.edge), ("metal", t.metal),
                          ("metalGPU", t.metalGPU), ("attach", t.attach)] {
            #expect(v >= 0, "\(name) \(v)")
        }
        #expect(t.total > 0 && t.metal > 0)
        // Since AE#957 `total` is the frame's hold time on the decoder's thread. The ML pass and the GPU work run
        // off it, and the hold includes the wait for the previous pass, so the stages no longer sum to it.
        print("[FrameUpscalerTests] \(t.logLine(frames: FrameUpscaler.budgetWindow, intervalMs: 1000.0 / 24))")
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func budgetGuardDisablesAfterSustainedOverrun() throws {
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 0.0001)
        let events = EventLog()
        up.onEvent = { events.add($0) }
        let input = try TestFrames.nv12(720, 480)
        for i in 0..<47 {
            #expect(up.upscale(input) != nil, "frame \(i)")
            #expect(!up.isDisabled)
        }
        _ = up.upscale(input)
        #expect(up.isDisabled)
        #expect(up.upscale(input) == nil)
        let all = events.all
        #expect(all.count == 2)
        if case .firstFrame = all.first {} else { Issue.record("first event \(String(describing: all.first))") }
        if case let .disabled(_, stats) = all.last { #expect(stats.framesUpscaled == 48) } else {
            Issue.record("last event \(String(describing: all.last))")
        }
    }

    /// A pause gives a stage that kept up a warm-up: the GPU comes back from a pause at a low clock, and the
    /// first frames after it read slow without the stage being too slow (Wohnzimmer, 2026-12-10).
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aPauseGivesAStageThatKeptUpAWarmUp() throws {
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 1)
        let clock = ManualClock()
        up.uptimeNanoseconds = { clock.now }
        let input = try TestFrames.nv12(720, 480)
        for _ in 0..<10 { clock.advance(0.04); _ = up.upscale(input) }
        #expect(up.warmupFramesLeftForTesting == 0)
        clock.advance(35)
        _ = up.upscale(input)
        #expect(up.warmupFramesLeftForTesting == FrameUpscaler.warmupFramesAfterGap - 1)
        clock.advance(1.0)
        _ = up.upscale(input)
        #expect(up.warmupFramesLeftForTesting == FrameUpscaler.warmupFramesAfterGap - 2, "1 s is no pause")
    }

    /// A stage that was over budget before the gap gets no warm-up, so stalls it causes itself cannot keep
    /// it from being judged.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aStageOverBudgetGetsNoWarmUp() throws {
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 0.0001)
        let clock = ManualClock()
        up.uptimeNanoseconds = { clock.now }
        let input = try TestFrames.nv12(720, 480)
        for _ in 0..<20 { clock.advance(0.04); _ = up.upscale(input) }
        clock.advance(35)
        for _ in 0..<(FrameUpscaler.budgetWindow - 21) { clock.advance(0.04); _ = up.upscale(input) }
        #expect(up.warmupFramesLeftForTesting == 0)
        #expect(!up.isDisabled)
        clock.advance(0.04)
        _ = up.upscale(input)
        #expect(up.isDisabled, "the window counts across the gap")
    }

    /// Deinterlaced SD runs at field rate: the configured interval says 25 fps, the frames arrive at 50.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func budgetFollowsTheDeliveredFrameRate() throws {
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 1.0 / 25)
        let input = try TestFrames.nv12(720, 480)
        #expect(abs(up.frameBudgetMs - 36) < 0.001)
        for i in 0..<8 { _ = up.upscale(input, pts: CMTime(value: Int64(i), timescale: 50)) }
        #expect(abs(up.frameBudgetMs - 36) < 0.001, "seven deltas still use the configured interval")
        _ = up.upscale(input, pts: CMTime(value: 8, timescale: 50))
        #expect(abs(up.frameBudgetMs - 18) < 0.001)
        #expect(abs(up.mlTimeout - 0.06) < 0.0001)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func liveIntervalIgnoresNonPositiveDeltas() throws {
        #expect(FrameUpscaler.liveInterval(deltas: [], configured: 0.04) == 0.04)
        #expect(FrameUpscaler.liveInterval(deltas: Array(repeating: 0.02, count: 7), configured: 0.04) == 0.04)
        #expect(FrameUpscaler.liveInterval(deltas: [0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 0.02, 5], configured: 0.04) == 0.02)
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 1.0 / 25)
        let input = try TestFrames.nv12(720, 480)
        for v in [0, 0, 1, 1, 0, 2, 3, 4, 5, 6, 7, 8, 9] as [Int64] {
            _ = up.upscale(input, pts: CMTime(value: v, timescale: 50))
        }
        #expect(abs(up.frameBudgetMs - 18) < 0.001)
    }
    /// A hardware decoder delivers in decode order (I0 P8 B4 B2 B1 B3 B6 B5 B7 ...): the frame period is
    /// still the gap in presentation order, not the gap between two arrivals.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func decodeOrderArrivalStillMeasuresTheFramePeriod() throws {
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 1.0 / 25)
        let input = try TestFrames.nv12(720, 480)
        let gop: [Int64] = [0, 8, 4, 2, 1, 3, 6, 5, 7]
        for base in stride(from: Int64(0), to: 40, by: 8) {
            for offset in gop.dropFirst() { _ = up.upscale(input, pts: CMTime(value: (base + offset) * 1001, timescale: 24000)) }
        }
        #expect(abs(up.frameBudgetMs - FrameUpscaler.budgetFraction * 1001.0 / 24) < 0.01, "budget \(up.frameBudgetMs)")
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func seekGapsDoNotStretchTheInterval() throws {
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 1.0 / 25)
        let input = try TestFrames.nv12(720, 480)
        for i in 0..<10 { _ = up.upscale(input, pts: CMTime(value: Int64(i) * 5, timescale: 1)) }
        #expect(abs(up.frameBudgetMs - 36) < 0.001)
        #expect(abs(up.mlTimeout - 0.12) < 0.0001)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func deliveredPlanFollowsTheFirstFrame() throws {
        let up = try upscaler(try plan(720, 480, ml: []), frameInterval: 1.0 / 25)
        #expect(up.deliveredPlan == nil)
        _ = up.upscale(try TestFrames.nv12(720, 480), pts: .zero)
        #expect(up.deliveredPlan?.sourceWidth == 720)
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func backgroundRefusalIsClassified() {
        let notPermitted = NSError(domain: MTLCommandBufferErrorDomain,
                                   code: Int(MTLCommandBufferError.Code.notPermitted.rawValue))
        #expect(EncodedGPUWork.isBackgroundRefusal(notPermitted))
        #expect(!EncodedGPUWork.isBackgroundRefusal(NSError(domain: MTLCommandBufferErrorDomain,
                                                           code: Int(MTLCommandBufferError.Code.timeout.rawValue))))
        #expect(!EncodedGPUWork.isBackgroundRefusal(NSError(domain: NSCocoaErrorDomain,
                                                           code: Int(MTLCommandBufferError.Code.notPermitted.rawValue))))
    }

    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func gpuFaultIsClassified() {
        for code in [MTLCommandBufferError.Code.internal, .timeout, .pageFault] {
            #expect(EncodedGPUWork.isGPUFault(NSError(domain: MTLCommandBufferErrorDomain, code: Int(code.rawValue))))
        }
        for code in [MTLCommandBufferError.Code.notPermitted, .outOfMemory] {
            #expect(!EncodedGPUWork.isGPUFault(NSError(domain: MTLCommandBufferErrorDomain, code: Int(code.rawValue))))
        }
        #expect(!EncodedGPUWork.isGPUFault(NSError(domain: NSCocoaErrorDomain, code: 1)))
    }

    /// iOS refuses GPU work in the background. That must neither count as a failure nor disable the stage
    /// for the rest of the film; any other error still does after three in a row.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func backgroundRefusalNeverDisables() throws {
        let up = try upscaler(try plan(1280, 720, display: CGSize(width: 1920, height: 1080), ml: [1.5]))
        let input = try TestFrames.nv12(1280, 720)
        let notPermitted = NSError(domain: MTLCommandBufferErrorDomain,
                                   code: Int(MTLCommandBufferError.Code.notPermitted.rawValue))
        up.mlSubmitOverride = { _, done in done(notPermitted) }
        for _ in 0..<6 { #expect(up.upscale(input) == nil) }
        #expect(!up.isDisabled && up.stats.failures == 0)
        up.mlSubmitOverride = nil
        #expect(up.upscale(input) != nil)

        // Any other ML error, three in a row, drops the ML pass (AE#957): Lanczos alone to the target.
        // The pass worked before, so the device is not marked as refusing it.
        up.mlSubmitOverride = { _, done in done(NSError(domain: NSCocoaErrorDomain, code: 1)) }
        for _ in 0..<3 { #expect(up.upscale(input) == nil) }
        #expect(!up.isDisabled && up.isDegraded && up.plan.mlScale == nil)
        #expect(!MLRefusalMemory.refused)
    }

    /// AE#957: an A12 Apple TV on tvOS 27.2 reports VT super resolution and fails every pass. Three
    /// failures switch the stage to Lanczos alone, from the source to the same target, and the process
    /// stops offering ML factors, so the next plan starts without the pass.
    @Test(.enabled(if: UpscalerGate.mlStageBuilds))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957RefusedMLPassFallsBackToLanczosAlone() throws {
        defer { FrameUpscaler.resetMLRefusalMemoryForTesting() }
        let p = try plan(1280, 720, ml: [1.5])
        #expect(p.mlScale == 1.5 && p.needsFinalScale)
        let up = try upscaler(p)
        let events = EventLog()
        up.onEvent = { events.add($0) }
        let input = try TestFrames.nv12(1280, 720)
        let refused = NSError(domain: "com.apple.VideoProcessing", code: -1)
        up.mlSubmitOverride = { _, done in done(refused) }
        for _ in 0..<FrameUpscaler.maxConsecutiveFailures { #expect(up.upscale(input) == nil) }
        #expect(!up.isDisabled && up.isDegraded)
        #expect(up.plan == p.withoutMLPass && up.plan.scaler == .lanczos)
        #expect(up.plan.mlScale == nil && up.plan.targetWidth == 3840 && up.plan.targetHeight == 2160)
        #expect(MLRefusalMemory.refused)
        #expect(FrameUpscaler.mlScaleFactors(1280, 720).isEmpty)
        #expect(events.degradedPlans == [p.withoutMLPass])
        for _ in 0..<5 {
            let out = try #require(up.upscale(input))
            #expect(CVPixelBufferGetWidth(out) == 3840 && CVPixelBufferGetHeight(out) == 2160)
        }
        #expect(up.stats.failures == FrameUpscaler.maxConsecutiveFailures && up.stats.framesUpscaled == 5)
    }

    /// A plan whose ML pass overran here before starts on Lanczos and never asks VT for a pass.
    @Test
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func aRememberedMLOverrunNeverStartsThePass() throws {
        MLCostMemory.record(.init(width: 1920, height: 1080, frameInterval: 1.0 / 24, meanMs: 40))
        let up = try upscaler(try plan(1280, 720, ml: [1.5]), frameInterval: 1.0 / 24)
        let asked = LockedFlag()
        up.mlSubmitOverride = { _, done in asked.set(); done(nil) }
        let out = try #require(up.upscale(try TestFrames.nv12(1280, 720)))
        #expect(CVPixelBufferGetWidth(out) == 3840 && CVPixelBufferGetHeight(out) == 2160)
        #expect(up.plan.scaler == .lanczos && up.isDegraded && !up.isDisabled)
        #expect(!asked.value)
    }
    /// AE#957: through the pipeline the ML pass runs off the decoder's thread. `submit` returns before the
    /// pass answers, the next frame's pass starts after it, and the frames leave upscaled and in order.
    /// The fake pass answers after 100 ms without writing pixels, so a VM whose VT refuses every pass runs it.
    @Test(.enabled(if: UpscalerGate.mlStageBuilds))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func issue957TheMLPassRunsOffTheDecodersThread() async throws {
        // 0.1 s frames: the ML timeout (three intervals) stays well above the fake pass.
        let up = try upscaler(try plan(1280, 720, ml: [1.5]), frameInterval: 0.1)
        up.mlSubmitOverride = { _, done in
            // VT's latency, played by a thread of its own (not a wait in the test).
            Thread.detachNewThread { Thread.sleep(forTimeInterval: 0.1); done(nil) }
        }
        let frames = FrameLog()
        let pipeline = PipelinedFrameStage(deliver: { buffer, pts, _ in frames.add(pts.value, width: CVPixelBufferGetWidth(buffer)) },
                                           begin: { buffer, pts, _ in up.begin(buffer, pts: pts) })
        let input = UncheckedSendable(try TestFrames.nv12(1280, 720))
        Thread {
            let t0 = Date()
            pipeline.submit(input.value, pts: CMTime(value: 1, timescale: 10), hdr10Plus: nil)
            frames.firstSubmitMs = Date().timeIntervalSince(t0) * 1000
            for n in 2...3 { pipeline.submit(input.value, pts: CMTime(value: Int64(n), timescale: 10), hdr10Plus: nil) }
        }.start()
        try await waitFor(upTo: .seconds(10)) { frames.pts.count == 3 }
        #expect((frames.firstSubmitMs ?? 1000) < 60, "submit waited \(frames.firstSubmitMs ?? -1) ms for the ML pass")
        #expect(frames.pts == [1, 2, 3])
        #expect(frames.widths == [3840, 3840, 3840])
    }

    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func lateCompletionReleasesTheAbandonedBuffers() throws {
        let up = try upscaler(try plan(1280, 720, display: CGSize(width: 1920, height: 1080), ml: [1.5]),
                              frameInterval: 1.0 / 60)
        let late = CompletionLog()
        up.mlSubmitOverride = { _, done in late.add(done) }
        #expect(up.upscale(try TestFrames.nv12(1280, 720)) == nil)
        #expect(up.abandonedMLPasses == 1)
        late.finishAll()
        #expect(up.abandonedMLPasses == 0)
        #expect(!up.isDisabled)
    }

    /// Timeouts that never complete keep their buffers out of the pools; past 8 the stage gives up.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func tooManyOutstandingTimeoutsDisable() throws {
        let up = try upscaler(try plan(1280, 720, display: CGSize(width: 1920, height: 1080), ml: [1.5]),
                              frameInterval: 1.0 / 60)
        let input = try TestFrames.nv12(1280, 720)
        for i in 1...9 {
            up.mlSubmitOverride = { _, _ in }
            #expect(up.upscale(input) == nil)
            #expect(up.isDisabled == (i == 9), "timeout \(i)")
            guard i < 9 else { break }
            #expect(up.abandonedMLPasses == i)
            up.mlSubmitOverride = nil
            #expect(up.upscale(input) != nil, "recovery after timeout \(i)")
        }
        #expect(up.disabledReason?.contains("too many ML timeouts") == true, "\(String(describing: up.disabledReason))")
    }

    /// Another size mid-stream republishes: the engine replaces `activeUpscale` with the new plan.
    @Test(.enabled(if: UpscalerGate.mlAvailable))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func firstFrameIsSentAgainAfterARebuild() throws {
        let up = try upscaler(try plan(720, 480, sar: (8, 9), ml: []))
        let events = EventLog()
        up.onEvent = { events.add($0) }
        for _ in 0..<3 { _ = try #require(up.upscale(try TestFrames.nv12(720, 480, par: (8, 9)))) }
        for _ in 0..<3 { _ = try #require(up.upscale(try TestFrames.nv12(704, 576))) }
        let plans = events.all.compactMap { e -> UpscalePlan? in if case let .firstFrame(p, _) = e { return p }; return nil }
        try #require(plans.count == 2)
        #expect(plans.map(\.sourceWidth) == [720, 704] && plans.map(\.sourceHeight) == [480, 576])
        let status = UpscaleStatus.afterFirstFrame(plans[1], current: UpscaleStatus.afterFirstFrame(plans[0], current: nil))
        #expect(status.sourceSize == CGSize(width: 704, height: 576))
        #expect(status.targetSize == CGSize(width: plans[1].targetWidth, height: plans[1].targetHeight))
    }
}

private final class CompletionLog: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [@Sendable (Error?) -> Void] = []
    func add(_ done: @escaping @Sendable (Error?) -> Void) { lock.lock(); pending.append(done); lock.unlock() }
    func finishAll() {
        lock.lock(); let all = pending; pending = []; lock.unlock()
        for done in all { done(nil) }
    }
}

@available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
private extension FrameUpscaler {
    /// No timing: the configured interval stays in force.
    func upscale(_ input: CVPixelBuffer) -> CVPixelBuffer? { upscale(input, pts: .invalid) }
}

private final class FrameLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(pts: Int64, width: Int)] = []
    private var _firstSubmitMs: Double?
    func add(_ pts: Int64, width: Int) { lock.lock(); items.append((pts, width)); lock.unlock() }
    var pts: [Int64] { lock.lock(); defer { lock.unlock() }; return items.map(\.pts) }
    var widths: [Int] { lock.lock(); defer { lock.unlock() }; return items.map(\.width) }
    var firstSubmitMs: Double? {
        get { lock.lock(); defer { lock.unlock() }; return _firstSubmitMs }
        set { lock.lock(); _firstSubmitMs = newValue; lock.unlock() }
    }
}

private final class BufferLog: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers: [CVPixelBuffer] = []
    func add(_ b: CVPixelBuffer) { lock.lock(); buffers.append(b); lock.unlock() }
    func contains(_ b: CVPixelBuffer) -> Bool { lock.lock(); defer { lock.unlock() }; return buffers.contains { $0 === b } }
    var count: Int { lock.lock(); defer { lock.unlock() }; return buffers.count }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func set() { lock.lock(); flag = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

@available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [FrameUpscaler.Event] = []
    func add(_ e: FrameUpscaler.Event) { lock.lock(); events.append(e); lock.unlock() }
    var all: [FrameUpscaler.Event] { lock.lock(); defer { lock.unlock() }; return events }
    var degradedPlans: [UpscalePlan] {
        all.compactMap { if case let .degraded(plan, _, _) = $0 { return plan } else { return nil } }
    }
}

private enum TestFrames {
    struct Failure: Error {}

    static func buffer(_ w: Int, _ h: Int, format: OSType) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        guard CVPixelBufferCreate(kCFAllocatorDefault, w, h, format, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pb else { throw Failure() }
        return pb
    }

    /// A 420v BT.709 frame, a soft gradient unless `y`/`c` pin it flat.
    static func nv12(_ w: Int, _ h: Int, par: (Int, Int)? = nil, y fixedY: UInt8? = nil, c fixedC: UInt8? = nil,
                     vertical: Bool = false) throws -> CVPixelBuffer {
        let pb = try buffer(w, h, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        CVBufferSetAttachment(pb, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        if let par {
            let dict: [String: Any] = [kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String: par.0,
                                       kCVImageBufferPixelAspectRatioVerticalSpacingKey as String: par.1]
            CVBufferSetAttachment(pb, kCVImageBufferPixelAspectRatioKey, dict as CFDictionary, .shouldPropagate)
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let ys = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cs = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        for row in 0..<h {
            for x in 0..<w { yp[row * ys + x] = fixedY ?? UInt8(40 + ((vertical ? row : x) * 160) / max((vertical ? h : w) - 1, 1)) }
        }
        for row in 0..<(h / 2) {
            for x in 0..<(w / 2) {
                cp[row * cs + x * 2] = fixedC ?? UInt8(112 + (row * 32) / max(h / 2 - 1, 1))
                cp[row * cs + x * 2 + 1] = fixedC ?? UInt8(144 - (x * 32) / max(w / 2 - 1, 1))
            }
        }
        return pb
    }

    static func paintLuma(_ pb: CVPixelBuffer, _ value: (Int, Int) -> UInt8) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        for y in 0..<CVPixelBufferGetHeight(pb) {
            for x in 0..<CVPixelBufferGetWidth(pb) { p[y * stride + x] = value(x, y) }
        }
    }

    static func paint(_ pb: CVPixelBuffer, rows: Range<Int>, y value: UInt8) {
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        for row in rows { memset(p + row * stride, Int32(value), CVPixelBufferGetWidth(pb)) }
    }

    /// Min/max and mean of each plane.
    static func planeRange(_ pb: CVPixelBuffer)
        -> (y: ClosedRange<Int>, c: ClosedRange<Int>, meanY: Double, meanC: Double) {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        func scan(_ plane: Int, _ bytes: Int) -> (ClosedRange<Int>, Double) {
            let p = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let w = CVPixelBufferGetWidthOfPlane(pb, plane), h = CVPixelBufferGetHeightOfPlane(pb, plane)
            var lo = 255, hi = 0, sum = 0, count = 0
            for row in 0..<h {
                for x in 0..<(w * bytes) {
                    let v = Int(p[row * stride + x])
                    lo = min(lo, v); hi = max(hi, v); sum += v; count += 1
                }
            }
            return (lo...hi, Double(sum) / Double(max(count, 1)))
        }
        let y = scan(0, 1), c = scan(1, 2)
        return (y.0, c.0, y.1, c.1)
    }
}
/// A clock the upscaler's idle check reads, moved by hand.
private final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 1_000_000_000
    var now: UInt64 { lock.withLock { value } }
    func advance(_ seconds: Double) { lock.withLock { value += UInt64(seconds * 1e9) } }
}

#endif
