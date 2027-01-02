import os
import Testing
import Foundation
import CoreMedia
import CoreVideo
#if os(macOS)
import AppKit
#endif
@testable import AetherEngine

@Suite("AE#1318: a full-resolution capture of the frame on screen", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct CaptureDisplayedFrameTests {

    @Test("nothing loaded captures nothing")
    func idleEngine() async throws {
        let engine = AetherEngine()
        #expect(await engine.captureDisplayedFrame() == nil)
    }

    @Test("a paused native item hands over the frame on screen at source size",
          .enabled(if: ItemSwapStillTests.vendsPausedFrames))
    func nativePaused() async throws {
        let file = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = AetherEngine()
        defer { engine.stop() }
        // Never started: the clip has 4 s, and a busy machine could get here after its end (AE#1325).
        _ = try await engine.load(url: file, options: LoadOptions(autoplay: false))
        let host = try #require(engine.nativeHost)
        try await waitFor { host.isVideoReadyForDisplay }
        engine.pause()
        let frame = try #require(await engine.captureDisplayedFrame())
        #expect(frame.route == .displayed)
        #expect(frame.image.width == 128)
        #expect(frame.image.height == 72)
        let buffer = try #require(frame.pixelBuffer)
        #expect(CVPixelBufferGetWidth(buffer) == 128)
        #expect(engine.state == .paused)
    }

    /// Needs a window that draws; whether a CI runner's does is untested, so it runs where the
    /// paused native read does.
    @Test("a paused software session hands over an owned copy of the renderer's frame",
          .enabled(if: ItemSwapStillTests.vendsPausedFrames))
    func softwarePaused() async throws {
        let file = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = AetherEngine()
        defer { engine.stop() }
        let view = AetherPlayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        // The renderer reads back only a frame it has drawn, and it draws only on screen.
        #if os(macOS)
        let window = NSWindow(contentRect: view.frame, styleMask: [], backing: .buffered, defer: false)
        window.contentView = view
        window.orderFrontRegardless()
        defer { window.orderOut(nil) }
        #endif
        engine.bind(view: view)
        var options = LoadOptions()
        options.preferredDecodePath = .software
        _ = try await engine.load(url: file, options: options)
        #expect(engine.playbackBackend == .software)
        let host = try #require(engine.softwareHost)
        try await waitFor { host.isVideoReadyForDisplay }
        engine.pause()
        try await waitFor { host.capturableShownFrame() != nil }
        let frame = try #require(await engine.captureDisplayedFrame())
        #expect(frame.route == .displayed)
        #expect(frame.image.width == 128)
        #expect(frame.image.height == 72)
        let buffer = try #require(frame.pixelBuffer)
        let shown = try #require(host.displayedFrame())
        #expect(CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
                != CVPixelBufferGetIOSurface(shown)?.takeUnretainedValue())
        let pictureOnly = try #require(await engine.captureDisplayedFrame(output: .imageOnly))
        #expect(pictureOnly.route == .displayed)
        #expect(pictureOnly.pixelBuffer == nil)

        // An upscale stage's frames are display-sized, so the capture decodes the source frame instead.
        host.upscalePlan = UpscalePlan(sourceWidth: 128, sourceHeight: 72, mlScale: nil,
                                       mlOutputWidth: 1920, mlOutputHeight: 1080, targetWidth: 1920,
                                       targetHeight: 1080, displayWidth: 1920, displayHeight: 1080, scaler: .lanczos)
        #expect(host.capturableShownFrame() == nil)
        let decoded = try #require(await engine.captureDisplayedFrame())
        #expect(decoded.route == .decoded)
        #expect(decoded.image.width == 128)
    }

    @Test("a playing software session decodes the frame at the playhead again")
    func softwarePlaying() async throws {
        let file = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = AetherEngine()
        defer { engine.stop() }
        let view = AetherPlayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        engine.bind(view: view)
        var options = LoadOptions()
        options.preferredDecodePath = .software
        _ = try await engine.load(url: file, options: options)
        let host = try #require(engine.softwareHost)
        try await waitFor { host.isVideoReadyForDisplay }
        engine.setRate(0.25)
        #expect(engine.state == .playing)
        let frame = try #require(await engine.captureDisplayedFrame())
        #expect(frame.route == .decoded)
        let buffer = try #require(frame.pixelBuffer)
        #expect(CVPixelBufferGetWidth(buffer) == 128)
        #expect(CVPixelBufferGetHeight(buffer) == 72)
        #expect(frame.image.width == 128)
        #expect(frame.image.height == 72)
        // AE#1554: the same picture without the buffer nobody asked for.
        let pictureOnly = try #require(await engine.captureDisplayedFrame(output: .imageOnly))
        #expect(pictureOnly.route == .decoded)
        #expect(pictureOnly.pixelBuffer == nil)
        #expect(pictureOnly.image.width == 128)
    }

    @Test("Dolby Vision and external playback never read the native output")
    func nativeOutputGate() {
        #expect(AetherEngine.frameCaptureReadsNativeOutput(videoFormat: .sdr, externalPlaybackActive: false))
        #expect(AetherEngine.frameCaptureReadsNativeOutput(videoFormat: .hdr10, externalPlaybackActive: false))
        #expect(!AetherEngine.frameCaptureReadsNativeOutput(videoFormat: .dolbyVision, externalPlaybackActive: false))
        #expect(!AetherEngine.frameCaptureReadsNativeOutput(videoFormat: .sdr, externalPlaybackActive: true))
        #expect(!AetherEngine.frameCaptureReadsNativeOutput(policy: .decodedOnly, videoFormat: .sdr,
                                                            externalPlaybackActive: false))
    }

    static func p010(tagged: Bool, width: Int = 64, height: Int = 32) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                            attributes as CFDictionary, &made)
        let buffer = try #require(made)
        if tagged {
            CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ, .shouldPropagate)
            CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
        }
        return buffer
    }

    static func format(of buffer: CVPixelBuffer) throws -> CMFormatDescription {
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
        return try #require(format)
    }

    @Test("the renderer's copy gets the colour the frame was enqueued with, which the readback dropped")
    func copyCarriesColour() throws {
        let shown = try Self.p010(tagged: false)
        let copy = try #require(AetherEngine.detachedCopy(of: shown, format: try Self.format(of: try Self.p010(tagged: true))))
        #expect(CVPixelBufferGetIOSurface(copy)?.takeUnretainedValue() != CVPixelBufferGetIOSurface(shown)?.takeUnretainedValue())
        #expect(CVBufferCopyAttachment(copy, kCVImageBufferTransferFunctionKey, nil) as? String
                == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        #expect(CVBufferCopyAttachment(copy, kCVImageBufferColorPrimariesKey, nil) as? String
                == kCVImageBufferColorPrimaries_ITU_R_2020 as String)
        let frame = try #require(AetherEngine.capturedFrame(displayed: copy))
        #expect(frame.image.width == 64)
        #expect(frame.image.bitsPerComponent == 8)
    }

    @Test("a tag the readback kept wins over the format, and no format lends nothing")
    func shownTagsWin() throws {
        let shown = try Self.p010(tagged: true)
        let sdr = try Self.p010(tagged: false)
        CVBufferSetAttachment(sdr, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_709_2, .shouldPropagate)
        let kept = try #require(AetherEngine.detachedCopy(of: shown, format: try Self.format(of: sdr)))
        #expect(CVBufferCopyAttachment(kept, kCVImageBufferTransferFunctionKey, nil) as? String
                == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
        let bare = try #require(AetherEngine.detachedCopy(of: try Self.p010(tagged: false), format: nil))
        #expect(CVBufferCopyAttachment(bare, kCVImageBufferTransferFunctionKey, nil) as? String
                != kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
    }

    nonisolated static func blockedRead(until released: DispatchSemaphore) { _ = released.wait(timeout: .now() + 120) }

    @Test("a decode that overruns its budget gives up, even one that ignores cancellation")
    func decodeBudget() async throws {
        let extractor = FrameExtractor(url: URL(fileURLWithPath: "/nonexistent-ae1318.mp4"))
        let released = DispatchSemaphore(value: 0)
        let readEnded = OSAllocatedUnfairLock(initialState: false)
        let capture = await AetherEngine.boundedDecode(on: extractor, budgetSeconds: 0.05) { _ in
            // A blocked read: it neither checks nor answers cancellation.
            Self.blockedRead(until: released)
            readEnded.withLock { $0 = true }
            return nil
        }
        #expect(capture == nil)
        // Back while the read still blocks, however long a busy machine took to get here.
        #expect(!readEnded.withLock { $0 })
        released.signal()
    }

    nonisolated static let profile81URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Fixtures/user/dv-p81-real.mp4")

    /// The published `videoFormat` follows the display handshake and can still say SDR here; the
    /// route goes by the source. The first segment is resident only once it has been written whole,
    /// so the read waits for a second of playback.
    @Test("a Profile 8.1 title is decoded from the resident segment, never read from the output",
          .enabled(if: ItemSwapStillTests.vendsPausedFrames
                   && FileManager.default.fileExists(atPath: CaptureDisplayedFrameTests.profile81URL.path)))
    func profile81() async throws {
        let engine = AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(url: Self.profile81URL)
        let host = try #require(engine.nativeHost)
        try await waitFor { host.isVideoReadyForDisplay }
        try await waitFor { engine.currentTime > 1 }
        engine.pause()
        let frame = try #require(await engine.captureDisplayedFrame())
        #expect(engine.sourceVideoFormat == .dolbyVision)
        #expect(frame.route == .decoded)
        #expect(frame.image.width == 3840)
        #expect(frame.image.bitsPerComponent == 8)
        let buffer = try #require(frame.pixelBuffer)
        #expect(CVPixelBufferGetWidth(buffer) == 3840)
        #expect(CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
                == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String)
    }
}
