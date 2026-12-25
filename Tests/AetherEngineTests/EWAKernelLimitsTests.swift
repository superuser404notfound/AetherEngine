#if !targetEnvironment(simulator)
import CoreVideo
import Foundation
import Metal
import Testing
@testable import AetherEngine

/// `LoadOptions.ewaLanczos` on the GPUs with the least room: A8 and A10X have 16 KB of threadgroup memory and
/// no non-uniform threadgroups. The kernels have to fit the first and do without the second, with the same
/// output.
@Suite("EWA Lanczos kernel limits", .serialized, .offCooperativePoolOneLane, .timeLimit(.minutes(10)))
struct EWAKernelLimitsTests {

    static let filters: [EWALanczosSettings] = [
        EWALanczosSettings(),
        EWALanczosSettings(filter: .ewaLanczosSharp),
        EWALanczosSettings(filter: .ewaLanczos4Sharpest),
    ]

    /// Source and target of the repeating plans a host meets: 2x, 3x, 4/3 and 3/2.
    static let ratios: [(Int, Int, Int, Int)] = [
        (1920, 1080, 3840, 2160), (1280, 720, 3840, 2160), (1920, 1080, 2560, 1440),
        (1280, 720, 1920, 1080), (1920, 800, 3840, 1600),
    ]

    /// The any-ratio kernel's threadgroup memory fits 16 KB for both planes, so it can stand in for a
    /// repeating plan that does not fit there.
    @Test
    func anyRatioKernelFitsSixteenKilobytes() {
        #expect(EWAShaderSource.generalMemory(chroma: false) <= 16_384)
        #expect(EWAShaderSource.generalMemory(chroma: true) <= 16_384)
    }

    /// Every upscale's taps fit the any-ratio kernel's window, for every filter, and a window the taps would
    /// overrun is refused.
    @Test
    func anyRatioWindowHoldsEveryUpscale() {
        for settings in Self.filters {
            let taps = EWATaps(settings)
            for (input, output) in [(1916, 3840), (1036, 2076), (800, 1612), (1904, 3840), (100, 101), (30, 1000)] {
                let bases = (0..<output).map { EWATaps.position($0, inputCount: input, outputCount: output, offset: 0).base }
                #expect(EWAShaderSource.fitsWindow(bases, half: taps.half), "\(settings.filter) \(input) to \(output)")
            }
        }
        // 16 outputs whose bases spread over 30 samples: a downscale, which the window does not hold.
        #expect(!EWAShaderSource.fitsWindow((0..<16).map { $0 * 2 }, half: 4))
    }

    /// The repeating kernel's tile for the common ratios, against 16 KB. A plan that does not fit runs the
    /// any-ratio kernel on such a GPU (`planesMatchTheReference` runs both limits); this pins which ones.
    @Test
    func repeatingTilesAgainstSixteenKilobytes() {
        var over: [String] = []
        for settings in Self.filters {
            let taps = EWATaps(settings)
            for r in Self.ratios {
                guard let px = EWATaps.period(inputCount: r.0, outputCount: r.2),
                      let py = EWATaps.period(inputCount: r.1, outputCount: r.3) else {
                    Issue.record("\(r) does not repeat")
                    continue
                }
                for chroma in [false, true] {
                    let plan = EWAPeriodicPlan(taps: taps, period: (px, py), width: r.0, height: r.1,
                                               outputWidth: r.2, outputHeight: r.3, offset: (0, 0), chroma: chroma)
                    guard plan.memory(chroma: chroma) > 16_384 else { continue }
                    over.append("\(settings.filter.libplaceboName) \(r.0)x\(r.1)->\(r.2)x\(r.3) \(chroma ? "CbCr" : "luma") \(plan.memory(chroma: chroma))")
                }
            }
        }
        print("[EWAKernelLimitsTests] repeating tiles over 16 KB: \(over.isEmpty ? "none" : over.joined(separator: "; "))")
        #expect(over.isEmpty, "\(over)")
    }

    /// The border around a snapped picture comes out the same with whole threadgroups (A10X) as with
    /// non-uniform ones, every byte of both planes.
    @Test(.enabled(if: MTLCreateSystemDefaultDevice() != nil))
    @available(macOS 26, iOS 26, tvOS 26, visionOS 26, *)
    func wholeThreadgroupsGiveTheSameBytes() throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let queue = try #require(device.makeCommandQueue())
        for tenBit in [false, true] {
            // A few samples off 2x: 2x to 188x100, centered in 192x102 with a black border.
            let input = try EWAKernelLimitsTests.noise(94, 50, tenBit: tenBit)
            var planes: [[[UInt8]]] = []
            for nonUniform in [true, false] {
                let io = try #require(MetalFrameIO(device: device, nonUniformThreadgroups: nonUniform))
                let scaler = try EWAPlaneScaler(device: device, queue: queue, sourceWidth: 94, sourceHeight: 50,
                                                targetWidth: 192, targetHeight: 102, settings: EWALanczosSettings(),
                                                io: io)
                #expect(scaler.picture.width == 188 && scaler.picture.height == 100)
                let (out, work) = try scaler.encode(input, picture: FrameUpscaler.PictureRegion(x: 0, y: 0, width: 94, height: 50))
                work.commandBuffer.commit()
                work.commandBuffer.waitUntilCompleted()
                _ = try work.finish()
                planes.append([Self.bytes(out, 0), Self.bytes(out, 1)])
            }
            #expect(planes[0] == planes[1], "tenBit \(tenBit)")
        }
    }

    private static func noise(_ w: Int, _ h: Int, tenBit: Bool) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(nil, w, h, tenBit ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                                              : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary,
                            &made)
        let pb = try #require(made)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        var state: UInt32 = 12345
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!
            let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
            let rows = plane == 0 ? h : (h + 1) / 2, samples = plane == 0 ? w : 2 * ((w + 1) / 2)
            for y in 0..<rows {
                for x in 0..<samples {
                    state = state &* 1_664_525 &+ 1_013_904_223
                    let code = 16 + Int(state >> 8) % 220
                    if tenBit {
                        base.advanced(by: y * stride).assumingMemoryBound(to: UInt16.self)[x] = UInt16(code * 4) << 6
                    } else {
                        base.advanced(by: y * stride).assumingMemoryBound(to: UInt8.self)[x] = UInt8(code)
                    }
                }
            }
        }
        return pb
    }

    private static func bytes(_ pb: CVPixelBuffer, _ plane: Int) -> [UInt8] {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let base = CVPixelBufferGetBaseAddressOfPlane(pb, plane)!.assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(pb, plane)
        let rowBytes = CVPixelBufferGetWidthOfPlane(pb, plane) * (plane == 0 ? 1 : 2)
            * (CVPixelBufferGetPixelFormatType(pb) == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ? 2 : 1)
        return (0..<CVPixelBufferGetHeightOfPlane(pb, plane)).flatMap { y in Array(UnsafeBufferPointer(start: base + y * stride, count: rowBytes)) }
    }
}
#endif
