import Foundation
import Testing
import CoreGraphics
import CoreVideo
@testable import AetherEngine

@Suite("Subtitle frame compositor logic", .timeLimit(.minutes(3)))
struct SubtitleFrameCompositorTests {
    private func cue(_ id: Int, _ start: Double, _ end: Double) -> SubtitleCue {
        SubtitleCue(id: id, startTime: start, endTime: end, body: .text("line \(id)"))
    }

    @Test("active cue selection is a plain window check on the source axis")
    func activeCueWindow() {
        let cues = [cue(1, 0, 4), cue(2, 3, 8), cue(3, 10, 12)]
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 3.5).map(\.id) == [1, 2])
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 9.0).isEmpty)
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 10.0).map(\.id) == [3])
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 12.0).isEmpty)
    }

    @Test("software PiP delay and advance use media time for both subtitle channels")
    func adjustedCueWindow() {
        let cues = [cue(1, 10, 12), cue(2, 10, 11), cue(3, 12, 14)]
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 10.5, delaySeconds: 1.5).isEmpty)
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 11.5, delaySeconds: 1.5).map(\.id) == [1, 2])
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 13.5, delaySeconds: 1.5).map(\.id) == [3])
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 8.5, delaySeconds: -1.5).map(\.id) == [1, 2])
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: .nan).isEmpty)
        #expect(SubtitleFrameCompositor.activeCues(in: cues, at: 11, delaySeconds: .infinity).isEmpty)
    }

    @MainActor
    @Test("software subtitle preference survives PiP transitions and rejects invalid values")
    func delayPreference() throws {
        let engine = try AetherEngine()
        engine.setSoftwareSubtitleDelay(1.5)
        engine.pictureInPictureActive = true
        engine.pictureInPictureActive = false
        engine.setSoftwareSubtitleDelay(.nan)
        #expect(engine.softwareSubtitleDelaySeconds == 1.5)
        engine.setSoftwareSubtitleDelay(-0.5)
        #expect(engine.softwareSubtitleDelaySeconds == -0.5)
        engine.stop()
        #expect(engine.softwareSubtitleDelaySeconds == -0.5)
    }

    @Test("text layout scales with frame height and keeps a safe bottom margin")
    func textLayoutScales() {
        let layout = SubtitleFrameCompositor.textLayout(frameWidth: 1920, frameHeight: 1080)
        #expect(abs(layout.fontSize - 54) < 0.5)
        #expect(abs(layout.bottomMargin - 64.8) < 0.5)
        #expect(abs(layout.maxTextWidth - 1728) < 0.5)
    }

    @Test("bitmap cue maps its NORMALIZED position via the canvas, width-aligned center-anchored")
    func bitmapCanvasMapping() {
        // SubtitleImage.position is normalized against the canvas (see PlayerState). Canvas 1920x1280
        // (taller than video), video frame 1280x720: canvas pixels = position * canvas, then scale by
        // width (1280/1920 = 2/3), vertical center anchored (canvas center -> frame center).
        let rect = SubtitleFrameCompositor.imageRect(
            position: CGRect(x: 660.0 / 1920.0, y: 1100.0 / 1280.0, width: 600.0 / 1920.0, height: 100.0 / 1280.0),
            canvasSize: CGSize(width: 1920, height: 1280),
            frameWidth: 1280, frameHeight: 720
        )
        #expect(abs(rect.width - 400) < 0.5)
        #expect(abs(rect.minX - 440) < 0.5)
        // canvas y 1100 is 460 below canvas center (640); frame center 360 + 460*(2/3) = 666.67
        #expect(abs(rect.minY - 666.67) < 1.0)
    }

    @Test("bitmap cue with unknown canvas is normalized against the frame itself")
    func bitmapUnknownCanvas() {
        let rect = SubtitleFrameCompositor.imageRect(
            position: CGRect(x: 0.1, y: 0.8, width: 0.8, height: 0.15),
            canvasSize: .zero,
            frameWidth: 1920, frameHeight: 1080
        )
        #expect(abs(rect.minX - 192) < 0.5)
        #expect(abs(rect.minY - 864) < 0.5)
        #expect(abs(rect.width - 1536) < 0.5)
        #expect(abs(rect.height - 162) < 0.5)
    }

    @Test("composite draws into the cue region and passthrough returns the input instance")
    func compositeSyntheticBuffer() throws {
        let compositor = SubtitleFrameCompositor()
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, 640, 360, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &pb)
        let buffer = try #require(pb)
        // Fill luma with 0 (black) so drawn subtitle pixels are detectable.
        CVPixelBufferLockBaseAddress(buffer, [])
        if let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            memset(luma, 0, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * CVPixelBufferGetHeightOfPlane(buffer, 0))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])

        // Disabled: passthrough must be the same instance.
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("HELLO"))], enabled: false, delaySeconds: 0)
        #expect(compositor.composite(buffer, ptsSeconds: 5) === buffer)

        // Enabled with an active cue: output keeps the format and the bottom region gains bright pixels.
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("HELLO"))], enabled: true, delaySeconds: 0)
        let out = compositor.composite(buffer, ptsSeconds: 5)
        #expect(CVPixelBufferGetPixelFormatType(out) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        #expect(out !== buffer)
        CVPixelBufferLockBaseAddress(out, [.readOnly])
        var maxLuma: UInt8 = 0
        if let luma = CVPixelBufferGetBaseAddressOfPlane(out, 0) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
            // Scan the bottom third where the text box lands.
            for row in 240..<360 {
                let p = luma.advanced(by: row * bpr).assumingMemoryBound(to: UInt8.self)
                for col in 0..<640 { maxLuma = max(maxLuma, p[col]) }
            }
        }
        CVPixelBufferUnlockBaseAddress(out, [.readOnly])
        #expect(maxLuma > 100)

        // No active cue at this PTS: passthrough again.
        #expect(compositor.composite(buffer, ptsSeconds: 20) === buffer)
    }

    @Test("rendered PiP frames apply timing changes without a cue or transport update")
    func compositeAppliesDelay() throws {
        let compositor = SubtitleFrameCompositor()
        let buffer = try blackFrame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let cues = [cue(1, 10, 12)]
        compositor.update(cues: cues, enabled: true, delaySeconds: 1.5)
        #expect(compositor.composite(buffer, ptsSeconds: 10.5) === buffer)
        #expect(compositor.composite(buffer, ptsSeconds: 11.5) !== buffer)
        #expect(compositor.composite(buffer, ptsSeconds: 13.5) === buffer)
        compositor.update(cues: cues, enabled: true, delaySeconds: -1.5)
        #expect(compositor.composite(buffer, ptsSeconds: 8.5) !== buffer)
        compositor.update(cues: cues, enabled: false, delaySeconds: -1.5)
        #expect(compositor.composite(buffer, ptsSeconds: 8.5) === buffer)
    }

    /// Audit GPU-205: cue ids are unique only inside one cue list. Sidecar tracks number from 0, and the
    /// compositor gets primary and secondary cues as one list, so the overlay cached for one cue was served
    /// for another with the same id. It was also drawn at the size of the frame that built it.
    @Test("a cached overlay is redrawn for another track's cue with the same id, and for another frame size")
    func overlayCacheKeysOnTheCueAndTheFrame() throws {
        let compositor = SubtitleFrameCompositor(styleProvider: { .standard }, observesSystemStyle: false)
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let frame = try blackFrame(format)
        compositor.update(cues: [SubtitleCue(id: 0, startTime: 0, endTime: 10, body: .text("Hello"))],
                          enabled: true, delaySeconds: 0)
        _ = compositor.composite(frame, ptsSeconds: 1)
        _ = compositor.composite(frame, ptsSeconds: 2)
        #expect(compositor.overlaysRendered == 1, "the same cue on the same frame size is a cache hit")

        // Another sidecar track: its first cue is id 0 too, at the same time, in another language.
        compositor.update(cues: [SubtitleCue(id: 0, startTime: 0, endTime: 10, body: .text("Hallo"))],
                          enabled: true, delaySeconds: 0)
        _ = compositor.composite(frame, ptsSeconds: 3)
        #expect(compositor.overlaysRendered == 2)

        // A primary and a secondary cue that share an id, one after the other.
        compositor.update(cues: [SubtitleCue(id: 4, startTime: 0, endTime: 5, body: .text("primary")),
                                 SubtitleCue(id: 4, startTime: 5, endTime: 10, body: .text("secondary"))],
                          enabled: true, delaySeconds: 0)
        _ = compositor.composite(frame, ptsSeconds: 4)
        _ = compositor.composite(frame, ptsSeconds: 6)
        #expect(compositor.overlaysRendered == 4)

        // The upscaler's output size changed (a rung dropped) while the cue is up.
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, 1280, 720, format, attrs as CFDictionary, &pb)
        let larger = try #require(pb)
        let out = compositor.composite(larger, ptsSeconds: 7)
        #expect(compositor.overlaysRendered == 5)
        #expect(CVPixelBufferGetWidth(out) == 1280)
    }

    private func blackFrame(_ format: OSType) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, 720, 480, format, attrs as CFDictionary, &pb)
        return try #require(pb)
    }

    private func attachment(_ buffer: CVPixelBuffer, _ key: CFString) -> CFTypeRef? {
        CVBufferCopyAttachment(buffer, key, nil)
    }

    /// Audit DEC-3: the renderer describes the frame from the delivered buffer's attachments, so a
    /// composited frame that dropped them showed anamorphic content at coded size and HDR as SDR
    /// for exactly as long as a cue was on screen.
    @Test("a composited frame keeps the source's pixel aspect ratio and colour tags")
    func compositedFrameKeepsSourceAttachments() throws {
        let compositor = SubtitleFrameCompositor()
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("HELLO"))], enabled: true, delaySeconds: 0)

        let hdr = try blackFrame(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let aspect: NSDictionary = [
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 32,
            kCVImageBufferPixelAspectRatioVerticalSpacingKey: 27,
        ]
        CVBufferSetAttachment(hdr, kCVImageBufferPixelAspectRatioKey, aspect, .shouldPropagate)
        CVBufferSetAttachment(hdr, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(hdr, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(hdr, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)

        let out = compositor.composite(hdr, ptsSeconds: 5)
        #expect(out !== hdr)
        let par = attachment(out, kCVImageBufferPixelAspectRatioKey) as? NSDictionary
        #expect(par?[kCVImageBufferPixelAspectRatioHorizontalSpacingKey] as? Int == 32)
        #expect(par?[kCVImageBufferPixelAspectRatioVerticalSpacingKey] as? Int == 27)
        #expect(attachment(out, kCVImageBufferTransferFunctionKey) as? String
                == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        #expect(attachment(out, kCVImageBufferColorPrimariesKey) as? String
                == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        #expect(attachment(out, kCVImageBufferYCbCrMatrixKey) as? String
                == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)

        let space = SubtitleFrameCompositor.renderColorSpace(for: hdr)
        #expect(space.name == CGColorSpace.itur_2100_PQ)
    }

    @Test("a recycled output buffer does not keep an earlier source's pixel aspect ratio")
    func recycledBufferDropsStaleAspect() throws {
        let compositor = SubtitleFrameCompositor()
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("HELLO"))], enabled: true, delaySeconds: 0)
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

        let anamorphic = try blackFrame(format)
        let aspect: NSDictionary = [
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 32,
            kCVImageBufferPixelAspectRatioVerticalSpacingKey: 27,
        ]
        CVBufferSetAttachment(anamorphic, kCVImageBufferPixelAspectRatioKey, aspect, .shouldPropagate)
        // Several rounds, so the pool hands a buffer that already held the ratio back out.
        for _ in 0..<4 { _ = compositor.composite(anamorphic, ptsSeconds: 5) }

        let square = try blackFrame(format)
        for _ in 0..<4 {
            let out = compositor.composite(square, ptsSeconds: 5)
            #expect(attachment(out, kCVImageBufferPixelAspectRatioKey) == nil)
        }
    }

    #if DualLayerDolbyVision
    /// The Profile 7 FEL route hands the renderer composed P010 frames carrying the Dolby Vision RPU
    /// and compatibility ID. In PiP with a cue up, the frame the layer receives is the compositor's
    /// copy: it has to carry the source frame's attachments (the CFString "1" among them, which the
    /// render server parses with `CFStringGetIntValue`) and must not inherit a previous frame's RPU
    /// from the recycled pool buffer, which is the stale-trims failure the design doc describes.
    @Test("a composited Dolby Vision frame carries its own RPU attachments and a recycled buffer drops stale ones")
    func compositedFrameCarriesDolbyVisionAttachments() throws {
        let compositor = SubtitleFrameCompositor()
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("HELLO"))], enabled: true, delaySeconds: 0)
        let format = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange

        let rpuNAL: [UInt8] = [0x7C, 0x01, 0x19, 0x08, 0x42, 0xA5, 0x80]
        let dv = try blackFrame(format)
        DoviDisplayMetadata.attach(rpuNAL: rpuNAL, to: dv)
        let sourcePayload = try #require(attachment(dv, DoviDisplayMetadata.rpuDataKey as CFString) as? Data)

        // Several rounds, so the pool hands out a buffer that already held an RPU.
        for _ in 0..<4 {
            let out = compositor.composite(dv, ptsSeconds: 5)
            #expect(out !== dv)
            #expect(attachment(out, DoviDisplayMetadata.rpuDataKey as CFString) as? Data == sourcePayload)
            #expect(attachment(out, DoviDisplayMetadata.compatibilityIDKey as CFString) as? String == "1")
        }

        // A frame with no RPU (a bypass without display metadata) must not pick one up.
        let plain = try blackFrame(format)
        for _ in 0..<4 {
            let out = compositor.composite(plain, ptsSeconds: 5)
            #expect(attachment(out, DoviDisplayMetadata.rpuDataKey as CFString) == nil)
            #expect(attachment(out, DoviDisplayMetadata.compatibilityIDKey as CFString) == nil)
        }
    }
    #endif

    @Test("an untagged source renders through BT.709")
    func untaggedSourceFallsBackTo709() throws {
        let space = SubtitleFrameCompositor.renderColorSpace(for: try blackFrame(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange))
        #expect(space.name == CGColorSpace.itur_709)
    }

    // MARK: - Host overlay provider & CPU background context

    private func filledBlackFrame(width: Int, height: Int, format: OSType) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary]
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, format, attrs as CFDictionary, &pb)
        let buffer = try #require(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        if let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) {
            memset(luma, 0, CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * CVPixelBufferGetHeightOfPlane(buffer, 0))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }

    private func solidWhiteOverlay(width: Int, height: Int) throws -> CGImage {
        let ctx = try #require(CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    private func maxLuma8(_ buffer: CVPixelBuffer) -> UInt8 {
        CVPixelBufferLockBaseAddress(buffer, [.readOnly])
        defer { CVPixelBufferUnlockBaseAddress(buffer, [.readOnly]) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0) else { return 0 }
        let width = CVPixelBufferGetWidthOfPlane(buffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(buffer, 0)
        let bpr = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        var peak: UInt8 = 0
        for row in 0..<height {
            let p = luma.advanced(by: row * bpr).assumingMemoryBound(to: UInt8.self)
            for col in 0..<width { peak = max(peak, p[col]) }
        }
        return peak
    }

    private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var _value: T
        init(_ value: T) { _value = value }
        var value: T {
            get { lock.lock(); defer { lock.unlock() }; return _value }
            set { lock.lock(); _value = newValue; lock.unlock() }
        }
    }

    @Test("host overlay provider supports .none passthrough, .image caching, .unchanged reuse, and invalidation")
    func hostProviderPassthroughAndCaching() throws {
        let compositor = SubtitleFrameCompositor(styleProvider: { .standard }, observesSystemStyle: false)
        compositor.isAppInBackground = { false }
        let buffer = try filledBlackFrame(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let white = try solidWhiteOverlay(width: 640, height: 360)

        let mode = LockedBox<Int>(0) // 0 = .none, 1 = .image, 2 = .unchanged
        let lastHasCached = LockedBox<Bool?>(nil)
        let lastPTS = LockedBox<Double?>(nil)

        compositor.setOverlayProvider { pts, size, hasCached in
            lastPTS.value = pts
            lastHasCached.value = hasCached
            #expect(size == CGSize(width: 640, height: 360))
            switch mode.value {
            case 0: return .none
            case 1: return .image(white)
            default: return .unchanged
            }
        }
        compositor.update(cues: [], enabled: true, delaySeconds: 5.0)

        // .none passes through untouched and keeps overlaysRendered at 0.
        let noneOut = compositor.composite(buffer, ptsSeconds: 12.5)
        #expect(noneOut === buffer)
        #expect(compositor.overlaysRendered == 0)
        #expect(lastHasCached.value == false)
        #expect(lastPTS.value == 12.5) // raw source PTS, not shifted by delaySeconds

        // .image renders, caches, and increments overlaysRendered.
        mode.value = 1
        let imgOut = compositor.composite(buffer, ptsSeconds: 13.0)
        #expect(imgOut !== buffer)
        #expect(compositor.overlaysRendered == 1)
        #expect(lastHasCached.value == false)
        #expect(maxLuma8(imgOut) > 100)

        // .unchanged reuses cached overlay without incrementing overlaysRendered.
        mode.value = 2
        let cachedOut = compositor.composite(buffer, ptsSeconds: 13.5)
        #expect(cachedOut !== buffer)
        #expect(compositor.overlaysRendered == 1)
        #expect(lastHasCached.value == true)
        #expect(maxLuma8(cachedOut) > 100)

        // invalidateOverlay drops the cache so the next call sees hasCachedOverlay == false.
        compositor.invalidateOverlay()
        let invalidatedOut = compositor.composite(buffer, ptsSeconds: 14.0)
        #expect(lastHasCached.value == false)
        #expect(invalidatedOut === buffer)
    }

    @Test("invalidateOverlay or setOverlayProvider during an in-flight provider call prevents caching the stale image")
    func hostProviderConcurrentInvalidationAndSwap() throws {
        let compositor = SubtitleFrameCompositor(styleProvider: { .standard }, observesSystemStyle: false)
        compositor.isAppInBackground = { false }
        let buffer = try filledBlackFrame(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let white = try solidWhiteOverlay(width: 640, height: 360)

        // 1. invalidateOverlay() arrives while provider is drawing: result must not populate the cache.
        let calls = LockedBox(0)
        let secondCallHasCached = LockedBox<Bool?>(nil)
        compositor.setOverlayProvider { [weak compositor] _, _, hasCached in
            let n = calls.value
            calls.value = n + 1
            if n == 0 {
                compositor?.invalidateOverlay()
                return .image(white)
            }
            secondCallHasCached.value = hasCached
            return .unchanged
        }
        compositor.update(cues: [], enabled: true, delaySeconds: 0)

        let firstOut = compositor.composite(buffer, ptsSeconds: 1.0)
        #expect(firstOut !== buffer)
        let secondOut = compositor.composite(buffer, ptsSeconds: 2.0)
        #expect(secondCallHasCached.value == false)
        #expect(secondOut === buffer)

        // 2. setOverlayProvider(newProvider) arrives while old provider is drawing: newProvider must see false.
        let newProviderHasCached = LockedBox<Bool?>(nil)
        compositor.setOverlayProvider { [weak compositor] _, _, _ in
            compositor?.setOverlayProvider { _, _, hasCached in
                newProviderHasCached.value = hasCached
                return .unchanged
            }
            return .image(white)
        }

        _ = compositor.composite(buffer, ptsSeconds: 3.0)
        let afterSwapOut = compositor.composite(buffer, ptsSeconds: 4.0)
        #expect(newProviderHasCached.value == false)
        #expect(afterSwapOut === buffer)
    }

    @Test("frame size change invalidates host cache and mismatched overlay images scale to fit")
    func hostProviderFrameSizeChangeAndScaling() throws {
        let compositor = SubtitleFrameCompositor(styleProvider: { .standard }, observesSystemStyle: false)
        compositor.isAppInBackground = { false }
        let small = try filledBlackFrame(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let large = try filledBlackFrame(width: 1280, height: 720, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        let smallOverlay = try solidWhiteOverlay(width: 640, height: 360)

        let mode = LockedBox<Int>(1) // 1 = .image(smallOverlay), 2 = .unchanged
        let lastHasCached = LockedBox<Bool?>(nil)
        compositor.setOverlayProvider { _, _, hasCached in
            lastHasCached.value = hasCached
            return mode.value == 1 ? .image(smallOverlay) : .unchanged
        }
        compositor.update(cues: [], enabled: true, delaySeconds: 0)

        _ = compositor.composite(small, ptsSeconds: 1.0)
        #expect(compositor.overlaysRendered == 1)

        // Switching to 1280x720 must report hasCachedOverlay == false and not reuse the 640x360 cache.
        mode.value = 2
        let passthrough = compositor.composite(large, ptsSeconds: 2.0)
        #expect(lastHasCached.value == false)
        #expect(passthrough === large)

        // Returning a 640x360 overlay for a 1280x720 frame scales to cover the entire 1280x720 frame.
        mode.value = 1
        let scaled = compositor.composite(large, ptsSeconds: 3.0)
        #expect(scaled !== large)
        #expect(CVPixelBufferGetWidth(scaled) == 1280)
        #expect(CVPixelBufferGetHeight(scaled) == 720)
        #expect(compositor.overlaysRendered == 2)
        // Check top-right pixel too to verify scaling covered the full frame, not only the bottom-left 640x360.
        CVPixelBufferLockBaseAddress(scaled, [.readOnly])
        let topRightLuma: UInt8
        if let luma = CVPixelBufferGetBaseAddressOfPlane(scaled, 0) {
            let bpr = CVPixelBufferGetBytesPerRowOfPlane(scaled, 0)
            topRightLuma = luma.advanced(by: 10 * bpr).assumingMemoryBound(to: UInt8.self)[1270]
        } else {
            topRightLuma = 0
        }
        CVPixelBufferUnlockBaseAddress(scaled, [.readOnly])
        #expect(topRightLuma > 100)
    }

    @Test("IPT frames bypass host overlay provider without calling it")
    func hostProviderSkipsIPTFrames() throws {
        let compositor = SubtitleFrameCompositor(styleProvider: { .standard }, observesSystemStyle: false)
        let ipt = try filledBlackFrame(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        CVBufferSetAttachment(ipt, DoviDisplayMetadata.rpuDataKey as CFString, Data([0x01, 0x02]) as CFData, .shouldPropagate)
        CVBufferSetAttachment(ipt, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        #expect(AV1DolbyVisionRPU.isIPT(ipt))

        let calls = LockedBox(0)
        compositor.setOverlayProvider { _, _, _ in
            calls.value += 1
            return .none
        }
        compositor.update(cues: [], enabled: true, delaySeconds: 0)

        let out = compositor.composite(ipt, ptsSeconds: 1.0)
        #expect(out === ipt)
        #expect(calls.value == 0)
    }

    @Test("clearing host provider restores built-in compositing and loads style lazily; reset drops provider")
    func hostProviderFallbackAndReset() throws {
        let styleReads = LockedBox(0)
        let compositor = SubtitleFrameCompositor(
            styleProvider: { styleReads.value += 1; return .standard },
            observesSystemStyle: false
        )
        compositor.isAppInBackground = { false }
        let buffer = try filledBlackFrame(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)

        compositor.setOverlayProvider { _, _, _ in .none }
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("BUILT-IN"))],
                          enabled: true, delaySeconds: 0)
        // Style should not be loaded while host provider owns rendering.
        #expect(styleReads.value == 0)
        #expect(compositor.composite(buffer, ptsSeconds: 5.0) === buffer)

        // Clearing provider loads style and restores built-in rendering.
        compositor.setOverlayProvider(nil)
        #expect(styleReads.value == 1)
        let builtInOut = compositor.composite(buffer, ptsSeconds: 5.0)
        #expect(builtInOut !== buffer)
        #expect(maxLuma8(builtInOut) > 100)

        // reset() drops the provider and disables compositing.
        let callsAfterReset = LockedBox(0)
        compositor.setOverlayProvider { _, _, _ in
            callsAfterReset.value += 1
            return .none
        }
        compositor.reset()
        compositor.update(cues: [], enabled: true, delaySeconds: 0)
        _ = compositor.composite(buffer, ptsSeconds: 5.0)
        #expect(callsAfterReset.value == 0)
    }

    @Test("background CPU context composites NV12 and 10-bit P010 PQ frames while preserving attachments")
    func cpuContextCompositesNV12AndP010PQ() throws {
        let compositor = SubtitleFrameCompositor(styleProvider: { .standard }, observesSystemStyle: false)
        compositor.isAppInBackground = { true }
        let white = try solidWhiteOverlay(width: 640, height: 360)

        // 8-bit NV12 with host provider.
        let nv12 = try filledBlackFrame(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        compositor.setOverlayProvider { _, _, _ in .image(white) }
        compositor.update(cues: [], enabled: true, delaySeconds: 0)
        let nv12Out = compositor.composite(nv12, ptsSeconds: 1.0)
        #expect(nv12Out !== nv12)
        #expect(maxLuma8(nv12Out) > 100)

        // 10-bit P010 PQ with built-in renderer and HDR/PAR attachments.
        compositor.setOverlayProvider(nil)
        compositor.update(cues: [SubtitleCue(id: 1, startTime: 0, endTime: 10, body: .text("HDR"))],
                          enabled: true, delaySeconds: 0)
        let p010 = try filledBlackFrame(width: 640, height: 360, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        let aspect: NSDictionary = [
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 32,
            kCVImageBufferPixelAspectRatioVerticalSpacingKey: 27,
        ]
        CVBufferSetAttachment(p010, kCVImageBufferPixelAspectRatioKey, aspect, .shouldPropagate)
        CVBufferSetAttachment(p010, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
        CVBufferSetAttachment(p010, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
        CVBufferSetAttachment(p010, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)

        let p010Out = compositor.composite(p010, ptsSeconds: 5.0)
        #expect(p010Out !== p010)
        #expect(attachment(p010Out, kCVImageBufferTransferFunctionKey) as? String
                == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        #expect(attachment(p010Out, kCVImageBufferColorPrimariesKey) as? String
                == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        #expect(attachment(p010Out, kCVImageBufferYCbCrMatrixKey) as? String
                == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String)
        let par = attachment(p010Out, kCVImageBufferPixelAspectRatioKey) as? NSDictionary
        #expect(par?[kCVImageBufferPixelAspectRatioHorizontalSpacingKey] as? Int == 32)
    }

    @MainActor
    @Test("engine overlay provider persists across stop and invalidateSubtitleFrameOverlay is safe without a host")
    func engineOverlayProviderPersistsAcrossStop() throws {
        let engine = try AetherEngine()
        engine.subtitleFrameOverlayProvider = { _, _, _ in .none }
        engine.invalidateSubtitleFrameOverlay()
        engine.stop()
        #expect(engine.subtitleFrameOverlayProvider != nil)
        engine.subtitleFrameOverlayProvider = nil
        #expect(engine.subtitleFrameOverlayProvider == nil)
    }
}
