#if !targetEnvironment(simulator)
import CoreVideo
import Foundation
import Metal
import Testing
@testable import AetherEngine

/// The fused kernels (AE#1225) write the same bytes as the two-pass kernels they replaced, on noise, hard edges
/// and ramps, cropped pictures, odd sizes, three chroma sitings and both bit depths. Targets whose CbCr width is
/// even run the two-samples-per-thread CbCr kernel (64-row tile), the others the one-sample kernel (32 rows).
@Suite struct LanczosFusedKernelTests {
    static func frame(_ w: Int, _ h: Int, tenBit: Bool, seed: UInt64, siting: CFString?) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attrs: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                      kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()]
        CVPixelBufferCreate(kCFAllocatorDefault, w, h, tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                            : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, attrs as CFDictionary, &made)
        let pb = try #require(made)
        if let siting { CVBufferSetAttachment(pb, kCVImageBufferChromaLocationTopFieldKey, siting, .shouldPropagate) }
        var s = seed
        func next() -> UInt64 { s = s &* 6364136223846793005 &+ 1442695040888963407; return s >> 33 }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        for plane in 0..<2 {
            let pw = CVPixelBufferGetWidthOfPlane(pb, plane), ph = CVPixelBufferGetHeightOfPlane(pb, plane)
            let c = plane == 0 ? 1 : 2
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
            for y in 0..<ph {
                let row = base.advanced(by: y * stride)
                for i in 0..<(pw * c) {
                    // Noise over the full code range, hard edges, and a smooth ramp, by region.
                    let x = i / c
                    let r = Int(next() % 1024)
                    let code10 = (x + y) % 97 < 40 ? r : ((x / 7 + y / 5) % 2 == 0 ? 64 : 940) + (x * 3 + y) % 13
                    if tenBit { row.assumingMemoryBound(to: UInt16.self)[i] = UInt16(min(code10, 1023)) << 6 }
                    else { row.assumingMemoryBound(to: UInt8.self)[i] = UInt8(min(code10, 1023) >> 2) }
                }
            }
        }
        return pb
    }

    static func bytes(_ pb: CVPixelBuffer) -> [[UInt8]] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let bpp = CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? 2 : 1
        return (0..<2).map { plane in
            let w = CVPixelBufferGetWidthOfPlane(pb, plane) * (plane == 0 ? 1 : 2) * bpp
            let h = CVPixelBufferGetHeightOfPlane(pb, plane)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)
            var out: [UInt8] = []
            for y in 0..<h { out.append(contentsOf: UnsafeBufferPointer(start: base + y * stride, count: w)) }
            return out
        }
    }

    // (buffer w, h, picture x, y, w, h, target w, h)
    static let geometries: [(Int, Int, Int, Int, Int, Int, Int, Int)] = [
        (1920, 1080, 2, 22, 1916, 1036, 3840, 2076),
        (1920, 1080, 0, 0, 1919, 1079, 3840, 2158),
        (1280, 720, 0, 0, 1280, 720, 1920, 1080),
        (1282, 722, 1, 1, 1281, 721, 2562, 1442),
        (640, 360, 0, 0, 640, 360, 642, 362),
        (300, 171, 0, 0, 300, 171, 642, 362),
        (300, 171, 0, 0, 300, 171, 644, 364),
        (40, 30, 0, 0, 40, 30, 42, 1000),
    ]

    @Test(.timeLimit(.minutes(3)), arguments: [false, true])
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func fusedEqualsTwoPass(tenBit: Bool) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        let sitings: [CFString?] = [nil, kCVImageBufferChromaLocation_Center, kCVImageBufferChromaLocation_TopLeft]
        for g in Self.geometries {
            let old = try TwoPassLanczosPlaneScaler(device: device, queue: queue, sourceWidth: g.4, sourceHeight: g.5,
                                                   targetWidth: g.6, targetHeight: g.7)
            let new = try LanczosPlaneScaler(device: device, queue: queue, sourceWidth: g.4, sourceHeight: g.5,
                                             targetWidth: g.6, targetHeight: g.7)
            let input = try Self.frame(g.0, g.1, tenBit: tenBit, seed: UInt64(g.6), siting: nil)
            for siting in sitings {
                if let siting {
                    CVBufferSetAttachment(input, kCVImageBufferChromaLocationTopFieldKey, siting, .shouldPropagate)
                } else {
                    CVBufferRemoveAttachment(input, kCVImageBufferChromaLocationTopFieldKey)
                }
                let region = FrameUpscaler.PictureRegion(x: g.2, y: g.3, width: g.4, height: g.5)
                var outs: [[[UInt8]]] = []
                for encode in [{ try old.encode(input, picture: region) }, { try new.encode(input, picture: region) }] {
                    let (out, work) = try encode()
                    work.commandBuffer.commit()
                    work.commandBuffer.waitUntilCompleted()
                    _ = try work.finish()
                    outs.append(Self.bytes(out))
                }
                for plane in 0..<2 {
                    guard outs[0][plane] != outs[1][plane] else { continue }
                    let diff = zip(outs[0][plane], outs[1][plane]).filter { $0 != $1 }.count
                    Issue.record("\(g) tenBit \(tenBit) siting \(String(describing: siting)) plane \(plane): \(diff) bytes differ")
                }
            }
        }
    }

    /// Every upscale's column taps fit both tile heights. A shrink never gets taps at all.
    @Test(.timeLimit(.minutes(3)))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func tapsFitTheTile() throws {
        for (input, output) in [(1080, 2160), (1079, 2158), (540, 1080), (720, 721), (30, 1000), (100, 100)] {
            let taps = try #require(LanczosTaps(inputCount: input, outputCount: output))
            #expect(LanczosPlaneScaler.fitsTile(taps, height: 64) && LanczosPlaneScaler.fitsTile(taps, height: 32))
        }
        let shrink = LanczosTaps(inputCount: 2160, outputCount: 1080)
        #expect(shrink == nil)
    }

    /// Every kernel's tile fits the 16 KB of threadgroup memory of A8 and A10X GPUs, so one shape serves every GPU.
    @Test(.timeLimit(.minutes(3)))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func everyTileFitsSixteenKilobytes() {
        #expect(LanczosKernels.layouts.map(\.tileHeight) == [64, 64, 32])
        #expect(LanczosKernels.layouts.map(\.tileBytes) == [8_960, 8_960, 9_728])
        for layout in LanczosKernels.layouts { #expect(layout.tileBytes <= 16_384, "\(layout)") }
    }

    /// The pair kernels read seven samples for two neighbours, so each output's first tap is its left
    /// neighbour's or the next one, for every upscale ratio and chroma siting offset.
    @Test(.timeLimit(.minutes(3)))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func neighbouringTapsStepByOne() throws {
        for (input, output) in [(1920, 3840), (1919, 3840), (1280, 3840), (720, 3840), (960, 1281), (640, 642), (40, 42), (5, 1000)] {
            for offset in [0, -0.25, 0.25] {
                let taps = try #require(LanczosTaps(inputCount: input, outputCount: output, offset: offset))
                #expect(LanczosPlaneScaler.neighboursStepByOne(taps), "\(input) -> \(output), offset \(offset)")
            }
        }
    }
}
#endif
