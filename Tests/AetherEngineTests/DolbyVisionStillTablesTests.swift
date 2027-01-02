// Only with the DolbyVisionStillReshaping trait: the still converter is not built without it.
#if DolbyVisionStillReshaping
import AetherLibavutil
import CoreGraphics
import CoreVideo
import Foundation
import Testing
@testable import AetherEngine

/// AE#1554: the conversion reads its curves from tables. Each has to land on the step the exact curve does,
/// or next to it.
@Suite("Dolby Vision still tables", .timeLimit(.minutes(3)))
struct DolbyVisionStillTablesTests {
    private typealias Converter = DolbyVisionStillConverter

    @Test("every 10-bit code survives the way to light and back")
    func codesRoundTrip() {
        for code in 0...1023 {
            let pq = Double(code) / 1023
            let light = Converter.eotfTable.at(pq)
            #expect(abs(Converter.oetfTable.atLight(light) - pq) * 1023 < 0.25, "code \(code)")
            #expect(abs(Converter.pqOETF(light) - pq) * 1023 < 0.25, "code \(code) from the exact curve")
        }
    }

    @Test("sRGB and the tone curve are off by less than half an 8-bit step", arguments: [0.5081, 0.7518, 0.9, 1.0])
    func sRGBAndTone(sourcePeak: Double) {
        let tone = Converter.ToneCurve(srcMinPQ: 0.0001, srcMaxPQ: sourcePeak)
        let table = Converter.LookupCurve(overLight: tone.map)
        defer { table.free() }
        for i in 0...20_000 {
            // Evenly in PQ, where the eye and the codes are.
            let light = Converter.pqEOTF(Double(i) / 20_000)
            let exact = Converter.srgbOETF(tone.map(light))
            let looked = Converter.srgbTable.at(max(table.atLight(light), 0).squareRoot())
            #expect(abs(exact - looked) * 255 < 0.5, "light \(light)")
        }
    }

    @Test("a position outside the table and a NaN stay inside it")
    func clamps() {
        #expect(Converter.eotfTable.at(-1) == 0)
        #expect(Converter.eotfTable.at(2) == Converter.pqEOTF(1))
        #expect(Converter.eotfTable.at(.nan) == 0)
        #expect(Converter.oetfTable.atLight(.nan) == Converter.pqOETF(0))
    }

    @Test("the flat form of a reshaping curve gives the curve's values")
    func componentMap() {
        let mixed = Converter.ReshapeCurve(
            pivots: [0.1, 0.5, 0.9], isMMR: [false, true], poly: [[0.02, 1.1, -0.2], [0, 0, 0]],
            mmrOrder: [0, 3], mmrConst: [0, 0.05],
            mmrCoef: [Array(repeating: Array(repeating: 0, count: 7), count: 3),
                      [[0.5, 0.1, -0.2, 0.3, 0.05, -0.1, 0.2], [0.1, 0, 0.2, 0, 0.1, 0, -0.3], [0.02, 0.1, 0, 0, 0, 0.4, 0]]])
        let plain = Converter.ReshapeCurve(pivots: [0, 0.4, 1], isMMR: [false, false],
                                           poly: [[0, 1.2, 0.1], [0.1, 0.9, 0]], mmrOrder: [0, 0],
                                           mmrConst: [0, 0], mmrCoef: [])
        for (curve, mixes) in [(mixed, true), (plain, false)] {
            let map = Converter.ComponentMap(curve, maxCode: 1023)
            defer { map.free() }
            #expect(map.mixesComponents == mixes)
            for code in stride(from: 0, through: 1023, by: 3) {
                let signal = (Double(code) / 1023, 0.47, 0.55)
                let terms = SIMD8(signal.0, signal.1, signal.2, signal.0 * signal.1, signal.0 * signal.2,
                                  signal.1 * signal.2, signal.0 * signal.1 * signal.2, 0)
                #expect(abs(map.map(code: code, value: signal.0, terms: terms) - curve.map(signal.0, signal)) < 1e-9)
            }
        }
        let none = Converter.ComponentMap(nil, maxCode: 1023)
        defer { none.free() }
        #expect(none.map(code: 512, value: 512.0 / 1023, terms: .zero) == 512.0 / 1023)
    }

    // MARK: - The whole conversion

    private static let yccToRGB: [Int32] = [8192, 799, 1681, 8192, -933, 1091, 8192, 267, -5545]
    private static let rgbToLMS: [Int32] = [17081, -349, -200, -100, 17081, -349, -349, -50, 17081]
    private static let side = 4

    /// A 4 x 4 Profile 5 frame with a bent luma curve and an MMR chroma curve whose seven terms all differ.
    private func profile5Frame() throws -> UnsafeMutablePointer<AVFrame> {
        let frame = try #require(av_frame_alloc())
        frame.pointee.format = AV_PIX_FMT_YUV420P10LE.rawValue
        frame.pointee.width = Int32(Self.side)
        frame.pointee.height = Int32(Self.side)
        try #require(av_frame_get_buffer(frame, 0) >= 0)
        let planes = [(frame.pointee.data.0, frame.pointee.linesize.0, Self.side),
                      (frame.pointee.data.1, frame.pointee.linesize.1, Self.side / 2),
                      (frame.pointee.data.2, frame.pointee.linesize.2, Self.side / 2)]
        for (index, (plane, lineSize, side)) in planes.enumerated() {
            let base = UnsafeMutableRawPointer(try #require(plane))
            for y in 0..<side {
                for x in 0..<side {
                    base.storeBytes(of: Self.code(plane: index, x: x, y: y),
                                    toByteOffset: y * Int(lineSize) + x * 2, as: UInt16.self)
                }
            }
        }
        var size = 0
        let metadata = try #require(av_dovi_metadata_alloc(&size))
        defer { av_free(metadata) }
        let base = UnsafeMutableRawPointer(metadata)
        let header = base.advanced(by: Int(metadata.pointee.header_offset)).assumingMemoryBound(to: AVDOVIRpuDataHeader.self)
        header.pointee.bl_bit_depth = 10
        header.pointee.coef_log2_denom = 20
        let color = base.advanced(by: Int(metadata.pointee.color_offset)).assumingMemoryBound(to: AVDOVIColorMetadata.self)
        withUnsafeMutableBytes(of: &color.pointee.ycc_to_rgb_matrix) { raw in
            let to = raw.bindMemory(to: AVRational.self)
            for i in 0..<9 { to[i] = AVRational(num: Self.yccToRGB[i], den: 8192) }
        }
        withUnsafeMutableBytes(of: &color.pointee.rgb_to_lms_matrix) { raw in
            let to = raw.bindMemory(to: AVRational.self)
            for i in 0..<9 { to[i] = AVRational(num: Self.rgbToLMS[i], den: 16384) }
        }
        color.pointee.ycc_to_rgb_offset = (AVRational(num: 0, den: 1), AVRational(num: 1, den: 2), AVRational(num: 1, den: 2))
        color.pointee.source_min_pq = 7
        color.pointee.source_max_pq = 3079
        let mapping = base.advanced(by: Int(metadata.pointee.mapping_offset)).assumingMemoryBound(to: AVDOVIDataMapping.self)
        withUnsafeMutableBytes(of: &mapping.pointee.curves) { raw in
            let curves = raw.bindMemory(to: AVDOVIReshapingCurve.self)
            for i in 0..<3 {
                curves[i].num_pivots = 2
                curves[i].pivots.1 = 1023
                curves[i].poly_order.0 = 2
                curves[i].poly_coef.0 = (Self.fixed(0.01), Self.fixed(0.95), Self.fixed(i == 0 ? 0.03 : 0))
            }
            curves[1].mapping_idc.0 = AV_DOVI_MAPPING_MMR
            curves[1].mmr_order.0 = 2
            curves[1].mmr_constant.0 = Self.fixed(Self.mmrConstant)
            withUnsafeMutableBytes(of: &curves[1].mmr_coef) { raw in
                let to = raw.bindMemory(to: Int64.self)
                for i in 0..<14 { to[i] = Self.fixed(Self.mmrTerms[i]) }
            }
        }
        let side = try #require(av_frame_new_side_data(frame, AV_FRAME_DATA_DOVI_METADATA, size))
        memcpy(side.pointee.data, metadata, size)
        return frame
    }

    private static let mmrConstant = 0.03
    private static let mmrTerms: [Double] = [0.01, 0.9, 0.02, 0.03, -0.02, 0.04, 0.05,
                                             0.02, -0.03, 0.01, 0.06, 0.01, -0.05, 0.02]
    private static func fixed(_ value: Double) -> Int64 { Int64((value * 1_048_576).rounded()) }
    private static func code(plane: Int, x: Int, y: Int) -> UInt16 {
        plane == 0 ? UInt16(200 + 37 * x + 29 * y) : UInt16(500 + (plane == 1 ? 9 : -14) * x + (plane == 1 ? -11 : 8) * y)
    }

    /// The conversion written out with the exact functions and plain arrays.
    private func exactLight(x: Int, y: Int) -> [Double] {
        let e = [Double(Self.code(plane: 0, x: x, y: y)), Double(Self.code(plane: 1, x: x / 2, y: y / 2)),
                 Double(Self.code(plane: 2, x: x / 2, y: y / 2))].map { $0 / 1023 }
        let terms = [e[0], e[1], e[2], e[0] * e[1], e[0] * e[2], e[1] * e[2], e[0] * e[1] * e[2]]
        var ct = Self.mmrConstant
        for k in 0..<7 { ct += Self.mmrTerms[k] * terms[k] + Self.mmrTerms[7 + k] * terms[k] * terms[k] }
        let signal = [0.01 + 0.95 * e[0] + 0.03 * e[0] * e[0], ct - 0.5, 0.01 + 0.95 * e[2] - 0.5]
        func apply(_ m: [Double], _ v: [Double]) -> [Double] {
            (0..<3).map { m[$0 * 3] * v[0] + m[$0 * 3 + 1] * v[1] + m[$0 * 3 + 2] * v[2] }
        }
        let lms = apply(Self.yccToRGB.map { Double($0) / 8192 }, signal).map(Converter.pqEOTF)
        return apply(Converter.lms2rgb, apply(Self.rgbToLMS.map { Double($0) / 16384 }, lms))
    }

    @Test("the image is the exact conversion, within one step")
    func image() throws {
        var made: UnsafeMutablePointer<AVFrame>? = try profile5Frame()
        defer { av_frame_free(&made) }
        let frame = try #require(made)
        let image = try #require(Converter.makeImage(frame: frame, targetWidth: 0, sar: AVRational(num: 1, den: 1)))
        let bytes = [UInt8](try #require(image.dataProvider?.data) as Data)
        let tone = Converter.ToneCurve(srcMinPQ: 7.0 / 4095, srcMaxPQ: 3079.0 / 4095)
        for y in 0..<Self.side {
            for x in 0..<Self.side {
                var rgb = exactLight(x: x, y: y)
                let luma = 0.2627 * rgb[0] + 0.6780 * rgb[1] + 0.0593 * rgb[2]
                let shown = tone.map(luma)
                rgb = rgb.map { $0 * shown / luma }
                let peak = try #require(rgb.max())
                if peak > 1, peak > shown { rgb = rgb.map { $0 + (shown - $0) * (peak - 1) / (peak - shown) } }
                for c in 0..<3 {
                    let m = Converter.bt2020to709
                    let out = Converter.srgbOETF(m[c * 3] * rgb[0] + m[c * 3 + 1] * rgb[1] + m[c * 3 + 2] * rgb[2])
                    #expect(abs(Double(bytes[y * image.bytesPerRow + x * 4 + c]) - out * 255) <= 1, "\(x),\(y) channel \(c)")
                }
            }
        }
    }

    @Test("the PQ buffer's luma is the exact conversion, within one step")
    func pqBuffer() throws {
        var made: UnsafeMutablePointer<AVFrame>? = try profile5Frame()
        defer { av_frame_free(&made) }
        let frame = try #require(made)
        let buffer = try #require(Converter.makePQBuffer(frame: frame))
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0))
        for y in 0..<Self.side {
            for x in 0..<Self.side {
                let pq = exactLight(x: x, y: y).map(Converter.pqOETF)
                let expected = 64 + 876 * (0.2627 * pq[0] + 0.6780 * pq[1] + 0.0593 * pq[2])
                let code = luma.load(fromByteOffset: y * CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) + x * 2, as: UInt16.self) >> 6
                #expect(abs(Double(code) - expected) <= 1, "\(x),\(y)")
            }
        }
    }
}
#endif
