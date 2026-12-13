import Foundation
import Testing
import CoreMedia
import CoreVideo
import Metal
@testable import AetherEngine

/// With the upscaler after it, the software decoder hands VideoToolbox frames over without copying them
/// into its own pool (`handsPoolFramesToStage`). The display layer must still never get one of those
/// buffers (#107), so a frame the stage passes through is copied on its way out (`PoolFrameCopier`), and
/// a frame the stage wrote goes out as written.
@Suite("Pool frames skip the copy under a stage", .serialized, .timeLimit(.minutes(3)),
       .enabled(if: MTLCreateSystemDefaultDevice() != nil, "needs a Metal device"))
struct PoolFramesSkipTheCopyUnderAStageTests {

    private final class Delivered: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [CVPixelBuffer] = []
        func add(_ b: CVPixelBuffer) { lock.lock(); items.append(b); lock.unlock() }
        var buffers: [CVPixelBuffer] { lock.lock(); defer { lock.unlock() }; return items }
    }

    /// An IOSurface NV12 frame whose luma is `value`, tagged BT.709 like a decoded frame.
    private static func frame(_ value: UInt8 = 0x40) -> CVPixelBuffer {
        let attrs: NSDictionary = [kCVPixelBufferIOSurfacePropertiesKey: NSDictionary()]
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, 64, 32, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs, &b)
        let pb = b!
        CVPixelBufferLockBaseAddress(pb, [])
        for p in 0..<2 {
            memset(CVPixelBufferGetBaseAddressOfPlane(pb, p), Int32(p == 0 ? value : 0x80),
                   CVPixelBufferGetBytesPerRowOfPlane(pb, p) * CVPixelBufferGetHeightOfPlane(pb, p))
        }
        CVPixelBufferUnlockBaseAddress(pb, [])
        CVBufferSetAttachment(pb, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_709_2,
                              .shouldPropagate)
        return pb
    }

    private static func luma(_ pb: CVPixelBuffer) -> UInt8 {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        return CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self).pointee
    }

    @Test("an unmarked buffer is not copied")
    func unmarkedPassesAsIs() throws {
        let pb = Self.frame()
        let out = try #require(PoolFrameCopier().copyIfMarked(pb))
        #expect(out === pb)
    }

    @Test("a marked buffer is copied: same pixels and tags, a buffer of its own, without the mark")
    func markedIsCopied() throws {
        let pb = Self.frame(0x55)
        PoolFrameCopier.mark(pb)
        let out = try #require(PoolFrameCopier().copyIfMarked(pb))
        #expect(out !== pb)
        #expect(!PoolFrameCopier.isMarked(out))
        #expect(Self.luma(out) == 0x55)
        #expect(CVPixelBufferGetPixelFormatType(out) == CVPixelBufferGetPixelFormatType(pb))
        #expect(CVPixelBufferGetIOSurface(out) != nil)
        let primaries = CVBufferCopyAttachment(out, kCVImageBufferColorPrimariesKey, nil) as? String
        #expect(primaries == kCVImageBufferColorPrimaries_ITU_R_709_2 as String)
    }

    /// The stage copies its input's propagated attachments to its output; the mark is not one of them.
    @Test("a stage's output does not inherit the mark")
    func markDoesNotPropagate() {
        let input = Self.frame(), output = Self.frame()
        PoolFrameCopier.mark(input)
        FrameChainOutputAttachments.carry(from: input, to: output, volume: .unchanged)
        #expect(!PoolFrameCopier.isMarked(output))
        #expect(CVBufferCopyAttachment(output, kCVImageBufferColorPrimariesKey, nil) != nil)
    }

    @Test("the pipeline copies a passed-through frame and delivers a stage's output as written")
    func pipelineCopiesOnlyPassThrough() throws {
        let delivered = Delivered()
        let copier = PoolFrameCopier()
        let written = Self.frame(0x20)
        let pipeline = PipelinedFrameStage(deliver: { pb, _, _ in delivered.add(pb) },
                                           passThroughCopy: { copier.copyIfMarked($0) },
                                           begin: { _, pts, _ in pts.value == 0 ? .passThrough : .ready(written) })
        let passed = Self.frame(0x60), upscaled = Self.frame(0x70)
        PoolFrameCopier.mark(passed)
        PoolFrameCopier.mark(upscaled)
        pipeline.submit(passed, pts: CMTime(value: 0, timescale: 24), hdr10Plus: nil)
        pipeline.submit(upscaled, pts: CMTime(value: 1, timescale: 24), hdr10Plus: nil)
        pipeline.settle()
        let out = delivered.buffers
        try #require(out.count == 2)
        #expect(out[0] !== passed)
        #expect(!PoolFrameCopier.isMarked(out[0]))
        #expect(Self.luma(out[0]) == 0x60)
        #expect(out[1] === written)
    }

    @Test("a pass-through frame the copy cannot produce is dropped, not shown from the decoder's pool")
    func failedCopyDrops() {
        let delivered = Delivered()
        let pipeline = PipelinedFrameStage(deliver: { pb, _, _ in delivered.add(pb) },
                                           passThroughCopy: { _ in nil },
                                           begin: { _, _, _ in .passThrough })
        pipeline.submit(Self.frame(), pts: .zero, hdr10Plus: nil)
        pipeline.settle()
        #expect(delivered.buffers.isEmpty)
    }

    /// AE#1266 review: the deinterlace graph's buffers come from FFmpeg's `AVBufferPool`, which reuses a
    /// buffer for the next field as soon as the frame is unreffed, so they must keep the copy.
    @Test("only a decoder frame in our own format is handed over, never one from the deinterlace graph")
    func handOverRule() {
        let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        #expect(SoftwareVideoDecoder.handsOverUncopied(stageFollows: true, fromGraph: false, format: nv12, ownFormat: nv12))
        #expect(!SoftwareVideoDecoder.handsOverUncopied(stageFollows: true, fromGraph: true, format: nv12, ownFormat: nv12))
        #expect(!SoftwareVideoDecoder.handsOverUncopied(stageFollows: false, fromGraph: false, format: nv12, ownFormat: nv12))
        #expect(!SoftwareVideoDecoder.handsOverUncopied(stageFollows: true, fromGraph: false, format: full, ownFormat: nv12))
    }

    @Test("the decoder hands frames over only when told a stage follows")
    func offByDefault() {
        #expect(SoftwareVideoDecoder().handsPoolFramesToStage == false)
    }
}
