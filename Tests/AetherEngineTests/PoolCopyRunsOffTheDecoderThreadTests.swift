import Foundation
import Testing
import CoreMedia
import CoreVideo
import AetherLibavutil
@testable import AetherEngine

/// With no GPU stage after the decoder, the copy out of FFmpeg's pool runs on a queue of its own
/// (`AsyncPoolCopy`). The display layer must still never get one of FFmpeg's buffers (#107), and a
/// deinterlaced frame must not change while its copy waits (AE#1266). Every test goes through the host's
/// own wiring, `upscaledFrameHandler` without a plan.
@Suite("The pool copy runs off the decoder's thread", .serialized, .timeLimit(.minutes(3)))
struct PoolCopyRunsOffTheDecoderThreadTests {

    private final class Delivered: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [(buffer: CVPixelBuffer, pts: Int64)] = []
        func add(_ b: CVPixelBuffer, _ pts: CMTime) { lock.lock(); items.append((b, pts.value)); lock.unlock() }
        var frames: [(buffer: CVPixelBuffer, pts: Int64)] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// Holds every copy until opened, with a time limit so that a broken wiring fails instead of hanging.
    private final class Gate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        func wait() { _ = semaphore.wait(timeout: .now() + 20); semaphore.signal() }
        func open() { semaphore.signal() }
    }

    private final class FrameHold {
        private var frame: UnsafeMutablePointer<AVFrame>?
        init(_ source: UnsafeMutablePointer<AVFrame>) { frame = av_frame_clone(source) }
        deinit { av_frame_free(&frame) }
    }

    /// FFmpeg's own VideoToolbox frame pool, the one the GPU deinterlacers draw from.
    private final class FFmpegPool {
        private var device: UnsafeMutablePointer<AVBufferRef>?
        private var frames: UnsafeMutablePointer<AVBufferRef>?
        init() throws {
            try #require(av_hwdevice_ctx_create(&device, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0)
            frames = av_hwframe_ctx_alloc(device)
            let raw = try #require(frames?.pointee.data)
            raw.withMemoryRebound(to: AVHWFramesContext.self, capacity: 1) {
                $0.pointee.format = AV_PIX_FMT_VIDEOTOOLBOX
                $0.pointee.sw_format = AV_PIX_FMT_NV12
                $0.pointee.width = 64
                $0.pointee.height = 32
            }
            try #require(av_hwframe_ctx_init(frames) >= 0)
        }
        deinit { av_buffer_unref(&frames); av_buffer_unref(&device) }
        func next() throws -> UnsafeMutablePointer<AVFrame> {
            let f = try #require(av_frame_alloc())
            try #require(av_hwframe_get_buffer(frames, f, 0) >= 0)
            return f
        }
    }

    private static func buffer(of f: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer {
        Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(f.pointee.data.3!)).takeUnretainedValue()
    }

    private static func fill(_ pb: CVPixelBuffer, _ value: UInt8) {
        CVPixelBufferLockBaseAddress(pb, []); defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        for p in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(pb, p), Int32(p == 0 ? value : 0x80),
                   CVPixelBufferGetBytesPerRowOfPlane(pb, p) * CVPixelBufferGetHeightOfPlane(pb, p))
        }
    }

    private static func frame(_ value: UInt8, marked: Bool = true) -> CVPixelBuffer {
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: NSDictionary()] as NSDictionary, &b)
        fill(b!, value)
        if marked { PoolFrameCopier.mark(b!) }
        return b!
    }

    private static func luma(_ pb: CVPixelBuffer) -> UInt8 {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        return CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self).pointee
    }

    private static func time(_ value: Int64) -> CMTime { CMTime(value: value, timescale: 60) }

    @MainActor
    @Test("the decoder's thread goes on while the copy waits, and the display gets a copy")
    func submitDoesNotWaitForTheCopy() async throws {
        let host = SoftwarePlaybackHost(), decoder = SoftwareVideoDecoder(), delivered = Delivered(), gate = Gate()
        let handler = host.upscaledFrameHandler({ b, t, _ in delivered.add(b, t) }, decoder: decoder, frameRate: 30)
        #expect(decoder.handsPoolFramesToStage)
        try #require(host.asyncPoolCopy != nil)
        host.asyncPoolCopy?.willCopy = { gate.wait() }
        let source = Self.frame(0x55)
        handler(source, Self.time(1), nil)
        #expect(delivered.frames.isEmpty, "the handler returned while the copy was still held")
        gate.open()
        try await waitFor { delivered.frames.count == 1 }
        let out = delivered.frames[0].buffer
        #expect(out !== source)
        #expect(!PoolFrameCopier.isMarked(out))
        #expect(Self.luma(out) == 0x55)
    }

    /// What the decoder does for a deinterlaced field: park a reference, hand the buffer over, let its own
    /// reference go. FFmpeg's pool then writes the next field, here before the first one was copied.
    @MainActor
    @Test("FFmpeg's pool does not reuse a field's buffer before its copy ran")
    func heldFieldIsNotOverwritten() async throws {
        let pool = try FFmpegPool()
        let host = SoftwarePlaybackHost(), delivered = Delivered(), gate = Gate()
        let handler = host.upscaledFrameHandler({ b, t, _ in delivered.add(b, t) },
                                                decoder: SoftwareVideoDecoder(), frameRate: 30)
        host.asyncPoolCopy?.willCopy = { gate.wait() }

        var first: UnsafeMutablePointer<AVFrame>? = try pool.next()
        let source = Self.buffer(of: first!)
        Self.fill(source, 0x11)
        PoolFrameCopier.mark(source)
        PoolFrameCopier.hold(FrameHold(first!), for: source)
        handler(source, Self.time(1), nil)
        _ = PoolFrameCopier.takeHold(for: source)
        av_frame_free(&first)

        var second: UnsafeMutablePointer<AVFrame>? = try pool.next()
        #expect(Self.buffer(of: second!) !== source, "the pool handed out a buffer that is still held")
        Self.fill(Self.buffer(of: second!), 0x99)
        gate.open()
        try await waitFor { delivered.frames.count == 1 }
        #expect(Self.luma(delivered.frames[0].buffer) == 0x11)
        av_frame_free(&second)

        // Once delivered, the hold is gone and the pool may use the buffer again. Two at a time: the pool
        // hands out the one returned last, which may be the second field's.
        try await waitFor {
            var a = try? pool.next(), b = try? pool.next()
            defer { av_frame_free(&a); av_frame_free(&b) }
            return [a, b].contains { $0.map { Self.buffer(of: $0) === source } ?? false }
        }
    }

    @MainActor
    @Test("settle delivers the frames still being copied, in order, a frame without the mark included")
    func settleDeliversInOrder() {
        let host = SoftwarePlaybackHost(), delivered = Delivered()
        let handler = host.upscaledFrameHandler({ b, t, _ in delivered.add(b, t) },
                                                decoder: SoftwareVideoDecoder(), frameRate: 30)
        let own = Self.frame(3, marked: false)
        for i in 1...6 { handler(i == 3 ? own : Self.frame(UInt8(i)), Self.time(Int64(i)), nil) }
        host.settleFramePipeline()
        let frames = delivered.frames
        #expect(frames.map(\.pts) == [1, 2, 3, 4, 5, 6])
        #expect(frames.map { Self.luma($0.buffer) } == [1, 2, 3, 4, 5, 6])
        #expect(frames.count == 6 && frames[2].buffer === own, "a frame from the decoder's own pool is not copied again")
    }

    @Test("a failed copy drops the frame, and three in a row send the copy back to the decoder")
    func failuresGoBackToTheDecoder() {
        final class Count: @unchecked Sendable { var gaveUp = 0 }
        let count = Count(), delivered = Delivered()
        let stage = AsyncPoolCopy(copy: { _ in nil }, giveUp: { count.gaveUp += 1 })
        let pipeline = PipelinedFrameStage(settleTimeout: 20, deliver: { b, t, _ in delivered.add(b, t) },
                                           begin: { b, _, _ in stage.begin(b) })
        for i in 0..<5 {
            #expect(count.gaveUp == (i > AsyncPoolCopy.failuresBeforeSync ? 1 : 0))
            pipeline.submit(Self.frame(1), pts: Self.time(Int64(i)), hdr10Plus: nil)
            pipeline.settle()
        }
        #expect(count.gaveUp == 1)
        #expect(delivered.frames.isEmpty, "never shown from FFmpeg's pool")
    }

    #if !targetEnvironment(simulator)
    @MainActor
    @Test("under the upscaler nothing changes: no asynchronous copy, and its own log line")
    func upscalerKeepsItsOwnPipeline() {
        guard #available(tvOS 26, iOS 26, macOS 26, visionOS 26, *) else { return }
        let host = SoftwarePlaybackHost(), decoder = SoftwareVideoDecoder()
        let noop: DecodedFrameHandler = { _, _, _ in }
        _ = host.upscaledFrameHandler(noop, decoder: decoder, frameRate: 24)
        #expect(decoder.poolHandOverLog == AsyncPoolCopy.handOverLog)
        host.upscalePlan = UpscalePlan(
            sourceWidth: 1280, sourceHeight: 720, mlScale: nil, mlOutputWidth: 1280, mlOutputHeight: 720,
            targetWidth: 1920, targetHeight: 1080, displayWidth: 1920, displayHeight: 1080)
        _ = host.upscaledFrameHandler(noop, decoder: decoder, frameRate: 24)
        guard host.frameUpscaler != nil else { return }
        #expect(host.asyncPoolCopy == nil)
        #expect(decoder.handsPoolFramesToStage)
        #expect(decoder.poolHandOverLog == SoftwareVideoDecoder.stageHandOverLog)
    }
    #endif
}
