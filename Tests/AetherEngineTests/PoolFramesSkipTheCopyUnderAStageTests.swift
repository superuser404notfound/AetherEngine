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
    /// buffer for the next field as soon as the frame is unreffed, so they go over uncopied only with a
    /// reference to the frame that the stage keeps.
    @Test("only a frame in our own format is handed over, a deinterlace graph frame only when held")
    func handOverRule() {
        let nv12 = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        func rule(_ stage: Bool, graph: Bool, held: Bool, _ format: OSType) -> Bool {
            SoftwareVideoDecoder.handsOverUncopied(stageFollows: stage, fromGraph: graph, graphFrameHeld: held,
                                                   format: format, ownFormat: nv12)
        }
        #expect(rule(true, graph: false, held: false, nv12))
        #expect(rule(true, graph: true, held: true, nv12))
        #expect(!rule(true, graph: true, held: false, nv12))
        #expect(!rule(false, graph: true, held: true, nv12))
        #expect(!rule(false, graph: false, held: false, nv12))
        #expect(!rule(true, graph: false, held: false, full))
        #expect(!rule(true, graph: true, held: true, full))
    }

    private final class Owner {}

    private final class Resumer: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: (@Sendable (PipelinedFrameStage.Begun) -> Void)?
        func keep(_ r: @escaping @Sendable (PipelinedFrameStage.Begun) -> Void) { lock.lock(); stored = r; lock.unlock() }
        func fire(_ b: PipelinedFrameStage.Begun) { lock.lock(); let r = stored; lock.unlock(); r?(b) }
    }

    /// The hold is what stops FFmpeg's pool from reusing the buffer, so it must last until the frame was
    /// delivered (the pass-through copy included) and no longer.
    @Test("the stage keeps a parked hold until the frame is delivered, then lets it go")
    func holdLastsUntilDelivery() async throws {
        let delivered = Delivered()
        let copier = PoolFrameCopier()
        let resumer = Resumer()
        let pipeline = PipelinedFrameStage(deliver: { pb, _, _ in delivered.add(pb) },
                                           passThroughCopy: { copier.copyIfMarked($0) },
                                           takeHold: { PoolFrameCopier.takeHold(for: $0) },
                                           begin: { _, _, _ in .later { resume in resumer.keep(resume) } })
        let pb = Self.frame(0x33)
        weak var weakOwner: Owner?
        do {
            let owner = Owner()
            weakOwner = owner
            PoolFrameCopier.hold(owner, for: pb)
            PoolFrameCopier.mark(pb)
        }
        pipeline.submit(pb, pts: .zero, hdr10Plus: nil)
        #expect(PoolFrameCopier.takeHold(for: pb) == nil, "the stage took the hold off the table")
        #expect(weakOwner != nil, "held while the frame is in flight")
        resumer.fire(.passThrough)
        pipeline.settle()
        let out = delivered.buffers
        try #require(out.count == 1)
        #expect(Self.luma(out[0]) == 0x33)
        try await waitFor { weakOwner == nil }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Bool?
        func set(_ v: Bool) { lock.lock(); value = v; lock.unlock() }
        var get: Bool? { lock.lock(); defer { lock.unlock() }; return value }
    }

    private final class WeakOwner: @unchecked Sendable {
        private let lock = NSLock()
        private weak var owner: Owner?
        func set(_ o: Owner) { lock.lock(); owner = o; lock.unlock() }
        var isAlive: Bool { lock.lock(); defer { lock.unlock() }; return owner != nil }
    }

    /// The path playback takes: the upscaler's GPU work reads the original, so the hold has to outlast the
    /// command buffer's completion.
    @Test("a frame the GPU reads keeps its hold through the completion, then lets it go")
    func holdLastsThroughGPUWork() async throws {
        let queue = try #require(MTLCreateSystemDefaultDevice()?.makeCommandQueue())
        let delivered = Delivered()
        let heldAtCompletion = Flag()
        let output = UncheckedSendable(Self.frame(0x66))
        let watched = WeakOwner()
        let pipeline = PipelinedFrameStage(deliver: { pb, _, _ in delivered.add(pb) },
                                           takeHold: { PoolFrameCopier.takeHold(for: $0) },
                                           begin: { _, _, _ in
            let work = EncodedGPUWork(commandBuffer: queue.makeCommandBuffer()!, textures: nil) { _, _ in
                NSError(domain: "test", code: 1)
            }
            return .gpu(work) { _ in
                heldAtCompletion.set(watched.isAlive)
                return output.value
            }
        })
        let pb = Self.frame(0x33)
        do {
            let owner = Owner()
            watched.set(owner)
            PoolFrameCopier.hold(owner, for: pb)
            PoolFrameCopier.mark(pb)
        }
        pipeline.submit(pb, pts: .zero, hdr10Plus: nil)
        pipeline.settle()
        try #require(delivered.buffers.count == 1)
        #expect(delivered.buffers[0] === output.value)
        #expect(heldAtCompletion.get == true, "the hold lasts until the GPU work completed")
        try await waitFor { !watched.isAlive }
    }

    @Test("a frame from before a seek lets its hold go at once")
    func staleFrameDropsHold() async throws {
        let pipeline = PipelinedFrameStage(isCurrent: { _ in false },
                                           deliver: { _, _, _ in },
                                           takeHold: { PoolFrameCopier.takeHold(for: $0) },
                                           begin: { _, _, _ in .passThrough })
        let pb = Self.frame()
        weak var weakOwner: Owner?
        do {
            let owner = Owner()
            weakOwner = owner
            PoolFrameCopier.hold(owner, for: pb)
        }
        pipeline.submit(pb, pts: .zero, hdr10Plus: nil)
        // The stale frame never reaches `takeHold`; the decoder's own cleanup after delivery takes it.
        _ = PoolFrameCopier.takeHold(for: pb)
        try await waitFor { weakOwner == nil }
    }

    @Test("the decoder hands frames over only when told a stage follows")
    func offByDefault() {
        #expect(SoftwareVideoDecoder().handsPoolFramesToStage == false)
    }
}
