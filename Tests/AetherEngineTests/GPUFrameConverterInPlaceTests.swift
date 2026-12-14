import Foundation
import Testing
import CoreVideo
import Metal
import AetherLibavutil
@testable import AetherEngine

/// A frame whose planes sit in one malloc'd block that starts on a page, the shape dav1d's picture pool
/// hands out at 4K. A device reads it in place. A simulator must copy it: its Metal driver traps in
/// `xpc_shmem_create` on malloc'd memory instead of returning nil (AE#1280), so this test crashed the
/// simulator run before the copy.
@Suite("GPU frame conversion of a frame on whole pages", .serialized, .timeLimit(.minutes(3)),
       .enabled(if: MTLCreateSystemDefaultDevice() != nil, "needs a Metal device"))
struct GPUFrameConverterInPlaceTests {

    typealias Reference = AV1FilmGrainGPUReferenceTests

    @Test func aFrameOnWholePagesConvertsAndIsCopiedOnlyOnASimulator() throws {
        var frame: UnsafeMutablePointer<AVFrame>? = try Self.pageAlignedFrame()
        defer { av_frame_free(&frame) }
        let f = try #require(frame)
        let pb = try Reference.makePixelBuffer()
        let converter = try #require(GPUFrameConverter())

        #expect(converter.convert(f, into: pb))

        let out = Reference.read(pb), source = Reference.input()
        #expect(out.y == source.y)
        #expect(out.u == source.u)
        #expect(out.v == source.v)
        #expect(converter.counts.copied == (GPUFrameConverter.readsInPlace ? 0 : 1))
    }

    /// The reference picture as a `yuv420p10le` frame in one `posix_memalign` block on a page boundary.
    /// The caller frees it.
    static func pageAlignedFrame() throws -> UnsafeMutablePointer<AVFrame> {
        let width = Reference.width, height = Reference.height
        let cw = (width + 1) / 2, ch = (height + 1) / 2
        let lsY = (width * 2 + 63) / 64 * 64, lsC = (cw * 2 + 63) / 64 * 64
        let page = Int(getpagesize())
        let size = (lsY * height + 2 * lsC * ch + page - 1) / page * page

        var raw: UnsafeMutableRawPointer?
        #expect(posix_memalign(&raw, page, size) == 0)
        let base = try #require(raw).assumingMemoryBound(to: UInt8.self)
        let made = av_buffer_create(base, size, { _, data in free(data) }, nil, 0)
        let ref = try #require(made)

        let f = try #require(av_frame_alloc())
        f.pointee.width = Int32(width); f.pointee.height = Int32(height)
        f.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue
        f.pointee.buf.0 = ref
        f.pointee.data.0 = base
        f.pointee.data.1 = base + lsY * height
        f.pointee.data.2 = base + lsY * height + lsC * ch
        f.pointee.linesize.0 = Int32(lsY)
        f.pointee.linesize.1 = Int32(lsC)
        f.pointee.linesize.2 = Int32(lsC)

        func fill(_ plane: UnsafeMutablePointer<UInt8>, stride: Int, w: Int, h: Int, _ sample: (Int, Int) -> UInt16) {
            for y in 0..<h {
                let row = UnsafeMutableRawPointer(plane + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<w { row[x] = sample(x, y) }
            }
        }
        fill(f.pointee.data.0!, stride: lsY, w: width, h: height, Reference.ySample)
        fill(f.pointee.data.1!, stride: lsC, w: cw, h: ch, Reference.uSample)
        fill(f.pointee.data.2!, stride: lsC, w: cw, h: ch, Reference.vSample)
        return f
    }
}
