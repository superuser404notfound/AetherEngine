// Only with the DolbyVisionStillReshaping trait (on by default).
#if DolbyVisionStillReshaping
import Foundation
import CoreGraphics
import CoreVideo
import AetherLibavutil

/// Converts a decoded Dolby Vision Profile 5 / Profile 10.0 base-layer frame (which is
/// IPT-PQ-C2, NOT standard YCbCr) into an SDR sRGB image by applying the Dolby Vision
/// colour transform carried in the RPU. Without this the base-layer planes are read as
/// BT.2020 YCbCr and produce the characteristic green + magenta cast (AetherEngine #103).
///
/// The full DV reconstruction is applied: the per-component reshaping (mapping) curves from the
/// RPU (`AVDOVIDataMapping`) are applied to the encoded base-layer signal FIRST, then the
/// `ycc_to_rgb` / `rgb_to_lms` colour transform, then a hue-preserving BT.2390 EETF (`ToneCurve`)
/// anchored on the RPU source PQ range. Reshaping is not optional per clip: masters carry
/// non-identity luma (brightness) and chroma (~5% gain + offset) curves, and skipping them
/// over-brightens highlights and leaves a cool/blue cast on neutral content (#103 follow-up,
/// reproduced on a real Profile 5 clip whose RPU carried quadratic luma + gained chroma curves;
/// an earlier clip happened to carry identity curves, which is why skipping looked correct once).
/// The BT.2390 tone-map replaced a fixed-exposure per-channel Hable map that pushed 100-nit
/// diffuse white to mid-gray. If a frame carries no DV metadata the converter returns nil so the
/// caller falls back to the standard path.
enum DolbyVisionStillConverter {

    /// One RPU reshaping curve (per component). Reconstructs the mastered signal from the encoded
    /// base-layer value via a piece-wise polynomial or MMR fit (`AVDOVIReshapingCurve`). Pivots are
    /// normalised to [0,1] by the bit-depth max; coefficients by `2^coef_log2_denom`.
    struct ReshapeCurve {
        let pivots: [Double]        // normalised, ascending, count == num_pivots
        let isMMR: [Bool]           // per segment (count == num_pivots-1)
        let poly: [[Double]]        // [segment][3]  (x^0, x^1, x^2), zeroed above poly_order
        let mmrOrder: [Int]         // [segment]
        let mmrConst: [Double]      // [segment]
        let mmrCoef: [[[Double]]]   // [segment][order 0..2][7 cross terms]

        var isIdentity: Bool {
            pivots.count == 2 && !isMMR[0] &&
            abs(poly[0][0]) < 1e-9 && abs(poly[0][1] - 1) < 1e-9 && abs(poly[0][2]) < 1e-9
        }

        /// Reshape the encoded value `x` (this component). MMR segments use the full encoded
        /// input vector `sig` = (I, Ct, Cp); polynomial segments use only `x`.
        func map(_ x: Double, _ sig: (Double, Double, Double)) -> Double {
            let n = pivots.count
            if n < 2 { return x }
            let clamped = min(max(x, pivots[0]), pivots[n - 1])
            var seg = 0
            while seg < n - 2 && clamped >= pivots[seg + 1] { seg += 1 }
            if isMMR[seg] {
                var s = mmrConst[seg]
                // A vector, not an array: this runs twice per pixel, and two heap blocks each time made
                // up most of a 4K still.
                let base = SIMD8<Double>(sig.0, sig.1, sig.2,
                                         sig.0 * sig.1, sig.0 * sig.2, sig.1 * sig.2,
                                         sig.0 * sig.1 * sig.2, 0)
                var t = base
                let order = max(1, mmrOrder[seg])
                for o in 0..<min(order, 3) {
                    let c = mmrCoef[seg][o]
                    for k in 0..<7 { s += c[k] * t[k] }
                    if o + 1 < order { t *= base }
                }
                return s
            }
            let c = poly[seg]
            return c[0] + clamped * (c[1] + clamped * c[2])
        }
    }

    /// Parse the three per-component reshaping curves from `AVDOVIDataMapping`. Fixed C arrays
    /// import as tuples, so each field is read by rebinding its bytes to the primitive element type
    /// (the same technique the colour matrices use above).
    static func parseReshapeCurves(
        mapping: UnsafePointer<AVDOVIDataMapping>,
        coefDenom: Double,
        pivotScale: Double
    ) -> [ReshapeCurve] {
        var mapCopy = mapping.pointee
        var curvesOut: [ReshapeCurve] = []
        withUnsafePointer(to: &mapCopy.curves) { tuplePtr in
            tuplePtr.withMemoryRebound(to: AVDOVIReshapingCurve.self, capacity: 3) { curves in
                for i in 0..<3 {
                    var c = curves[i]
                    let np = Int(c.num_pivots)
                    let segs = max(np - 1, 0)
                    var pivots = [Double]()
                    withUnsafeBytes(of: &c.pivots) { raw in
                        let p = raw.bindMemory(to: UInt16.self)
                        for j in 0..<np { pivots.append(Double(p[j]) / pivotScale) }
                    }
                    var method = [Int32]()
                    withUnsafeBytes(of: &c.mapping_idc) { raw in
                        let p = raw.bindMemory(to: Int32.self)
                        for j in 0..<segs { method.append(p[j]) }
                    }
                    var order = [Int]()
                    withUnsafeBytes(of: &c.poly_order) { raw in
                        let p = raw.bindMemory(to: UInt8.self)
                        for j in 0..<segs { order.append(Int(p[j])) }
                    }
                    var poly = [[Double]]()
                    withUnsafeBytes(of: &c.poly_coef) { raw in
                        let p = raw.bindMemory(to: Int64.self)
                        for j in 0..<segs {
                            let ord = j < order.count ? order[j] : 2
                            var coef = [Double](repeating: 0, count: 3)
                            for k in 0...2 where k <= ord {
                                coef[k] = Double(p[j * 3 + k]) / coefDenom
                            }
                            poly.append(coef)
                        }
                    }
                    var mmrOrder = [Int]()
                    withUnsafeBytes(of: &c.mmr_order) { raw in
                        let p = raw.bindMemory(to: UInt8.self)
                        for j in 0..<segs { mmrOrder.append(Int(p[j])) }
                    }
                    var mmrConst = [Double]()
                    withUnsafeBytes(of: &c.mmr_constant) { raw in
                        let p = raw.bindMemory(to: Int64.self)
                        for j in 0..<segs { mmrConst.append(Double(p[j]) / coefDenom) }
                    }
                    var mmrCoef = [[[Double]]]()
                    withUnsafeBytes(of: &c.mmr_coef) { raw in
                        let p = raw.bindMemory(to: Int64.self)   // [8][3][7], stride 21 per segment
                        for j in 0..<segs {
                            var seg = [[Double]]()
                            for o in 0..<3 {
                                var terms = [Double]()
                                for k in 0..<7 { terms.append(Double(p[j * 21 + o * 7 + k]) / coefDenom) }
                                seg.append(terms)
                            }
                            mmrCoef.append(seg)
                        }
                    }
                    curvesOut.append(ReshapeCurve(
                        pivots: pivots,
                        isMMR: method.map { $0 == AV_DOVI_MAPPING_MMR.rawValue },
                        poly: poly, mmrOrder: mmrOrder, mmrConst: mmrConst, mmrCoef: mmrCoef))
                }
            }
        }
        return curvesOut
    }

    /// BT.2020 LMS -> RGB (Hunt-Pointer-Estevez, no crosstalk), applied after the RPU
    /// rgb_to_lms matrix. Constant from libplacebo's Dolby Vision path.
    private static let lms2rgb: [Double] = [
         3.06441879, -2.16597676,  0.10155818,
        -0.65612108,  1.78554118, -0.12943749,
         0.01736321, -0.04725154,  1.03004253,
    ]

    /// Linear BT.2020 -> BT.709 gamut conversion.
    private static let bt2020to709: [Double] = [
         1.660491, -0.587641, -0.072850,
        -0.124550,  1.132900, -0.008349,
        -0.018151, -0.100579,  1.118730,
    ]

    /// A curve sampled into a table and read with linear interpolation. The conversion needs about
    /// fourteen `pow` a pixel, which took most of its time (AE#1554). The tables are off by less than the
    /// 8-bit or 10-bit step they end up in.
    struct LookupCurve: @unchecked Sendable {
        private static let steps = 4096
        private let values: UnsafeMutablePointer<Double>

        init(sampling curve: (Double) -> Double) {
            values = .allocate(capacity: Self.steps + 2)
            for i in 0...Self.steps { values[i] = curve(Double(i) / Double(Self.steps)) }
            // At 1.0 the interpolation reads one entry further.
            values[Self.steps + 1] = values[Self.steps]
        }

        func free() { values.deallocate() }

        /// `position` is clamped to 0...1, and a NaN reads as 0.
        @inline(__always) func at(_ position: Double) -> Double {
            let scaled = (position > 0 ? (position < 1 ? position : 1) : 0) * Double(Self.steps)
            let index = Int(scaled)
            let low = values[index]
            return low + (values[index + 1] - low) * (scaled - Double(index))
        }

        /// For a curve over light, which is far steeper near black: the table is laid out over the eighth
        /// root, where PQ is almost a straight line.
        init(overLight curve: (Double) -> Double) {
            self.init(sampling: { root in
                let squared = root * root, fourth = squared * squared
                return curve(fourth * fourth)
            })
        }

        @inline(__always) func atLight(_ light: Double) -> Double {
            at(light > 0 ? light.squareRoot().squareRoot().squareRoot() : 0)
        }
    }

    /// Shared by every frame and never freed.
    static let eotfTable = LookupCurve(sampling: pqEOTF)
    static let oetfTable = LookupCurve(overLight: pqOETF)
    /// Over the square root, the curve is steep near black as well.
    static let srgbTable = LookupCurve(sampling: { srgbOETF($0 * $0) })

    /// One component's reshaping, prepared for the pixel loop: a table over the code values where the
    /// curve depends on this component alone, flat coefficients where it mixes all three (MMR). Reading
    /// `ReshapeCurve`'s nested arrays per pixel had every core counting references on the same objects.
    struct ComponentMap: @unchecked Sendable {
        private struct Segment {
            var upperPivot: Double
            var isMMR: Bool
            var order: Int
            var constant: Double
            var coefficients: (SIMD8<Double>, SIMD8<Double>, SIMD8<Double>)
        }

        private let table: UnsafeMutablePointer<Double>
        private let segments: UnsafeMutablePointer<Segment>?
        private let lastSegment: Int
        private let firstPivot: Double
        private let lastPivot: Double
        let mixesComponents: Bool

        /// `curve` nil passes the value through. `maxCode` is the highest code value.
        init(_ curve: ReshapeCurve?, maxCode: Int) {
            table = .allocate(capacity: maxCode + 1)
            let usable = curve.flatMap { $0.pivots.count >= 2 ? $0 : nil }
            mixesComponents = usable?.isMMR.contains(true) ?? false
            for code in 0...maxCode {
                let value = Double(code) / Double(maxCode)
                // A polynomial segment reads only `value`. An MMR one is never read from the table.
                table[code] = usable?.map(value, (0, 0, 0)) ?? value
            }
            guard mixesComponents, let usable else {
                segments = nil
                (lastSegment, firstPivot, lastPivot) = (0, 0, 1)
                return
            }
            let count = usable.pivots.count - 1
            let made = UnsafeMutablePointer<Segment>.allocate(capacity: count)
            for i in 0..<count {
                let orders = (0..<3).map { order -> SIMD8<Double> in
                    guard usable.isMMR[i] else { return .zero }
                    var terms = SIMD8<Double>.zero
                    for k in 0..<7 { terms[k] = usable.mmrCoef[i][order][k] }
                    return terms
                }
                made.advanced(by: i).initialize(to: Segment(
                    upperPivot: usable.pivots[i + 1], isMMR: usable.isMMR[i],
                    order: usable.isMMR[i] ? min(max(1, usable.mmrOrder[i]), 3) : 0,
                    constant: usable.isMMR[i] ? usable.mmrConst[i] : 0,
                    coefficients: (orders[0], orders[1], orders[2])))
            }
            segments = made
            lastSegment = count - 1
            firstPivot = usable.pivots[0]
            lastPivot = usable.pivots[count]
        }

        func free() {
            table.deallocate()
            segments?.deallocate()
        }

        /// The reshaped value of `code`, whose normalised value is `value`. `terms` are the seven products
        /// of the three components an MMR segment weighs, read only when `mixesComponents`.
        @inline(__always) func map(code: Int, value: Double, terms: SIMD8<Double>) -> Double {
            guard let segments else { return table[code] }
            let clamped = min(max(value, firstPivot), lastPivot)
            var index = 0
            while index < lastSegment && clamped >= segments[index].upperPivot { index += 1 }
            let segment = segments + index
            guard segment.pointee.isMMR else { return table[code] }
            var sum = segment.pointee.constant + (segment.pointee.coefficients.0 * terms).sum()
            if segment.pointee.order > 1 {
                let squares = terms * terms
                sum += (segment.pointee.coefficients.1 * squares).sum()
                if segment.pointee.order > 2 { sum += (segment.pointee.coefficients.2 * (squares * terms)).sum() }
            }
            return sum
        }
    }

    /// One P5 / P10.0 frame with everything its RPU says about it. Reads the frame's planes, so it must
    /// not outlive the frame, and `free()` gives its tables back. Unchecked: the pointers are read-only
    /// while the rows are converted.
    private struct Picture: @unchecked Sendable {
        let width: Int
        let height: Int
        let sourceMinPQ: Double
        let sourceMaxPQ: Double
        private let maxCode: Int
        // Matrices by column, so a row of pixels is three multiplications and two additions.
        private let nonlinear: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)   // ycc_to_rgb (before PQ)
        private let combined: (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>)    // PQ-linearised LMS -> linear BT.2020 RGB
        private let offset: SIMD3<Double>      // input offset of the neutral value
        private let maps: (ComponentMap, ComponentMap, ComponentMap)
        private let mixesComponents: Bool
        private let eotf = DolbyVisionStillConverter.eotfTable
        private let yp: UnsafePointer<UInt16>
        private let up: UnsafePointer<UInt16>
        private let vp: UnsafePointer<UInt16>
        private let yls: Int
        private let uls: Int
        private let vls: Int

        /// nil when the frame lacks AV_FRAME_DATA_DOVI_METADATA, is not 10-bit 4:2:0, or has zero dimensions.
        init?(_ frame: UnsafeMutablePointer<AVFrame>) {
            // Only the 10-bit planar 4:2:0 base layer is handled; anything else falls back.
            guard AVPixelFormat(rawValue: frame.pointee.format) == AV_PIX_FMT_YUV420P10LE else { return nil }
            width = Int(frame.pointee.width)
            height = Int(frame.pointee.height)
            guard width > 0, height > 0,
                  let yPlane = frame.pointee.data.0,
                  let uPlane = frame.pointee.data.1,
                  let vPlane = frame.pointee.data.2 else { return nil }
            yls = Int(frame.pointee.linesize.0) / 2
            uls = Int(frame.pointee.linesize.1) / 2
            vls = Int(frame.pointee.linesize.2) / 2
            yp = UnsafeRawPointer(yPlane).assumingMemoryBound(to: UInt16.self)
            up = UnsafeRawPointer(uPlane).assumingMemoryBound(to: UInt16.self)
            vp = UnsafeRawPointer(vPlane).assumingMemoryBound(to: UInt16.self)

            guard let sd = av_frame_get_side_data(frame, AV_FRAME_DATA_DOVI_METADATA),
                  let metaRaw = sd.pointee.data else { return nil }
            let base = UnsafeRawPointer(metaRaw)
            let meta = base.assumingMemoryBound(to: AVDOVIMetadata.self)

            // av_dovi_get_header / _color are static-inline (not importable); resolve via offsets.
            let header = base.advanced(by: Int(meta.pointee.header_offset))
                .assumingMemoryBound(to: AVDOVIRpuDataHeader.self)
            let color = base.advanced(by: Int(meta.pointee.color_offset))
                .assumingMemoryBound(to: AVDOVIColorMetadata.self)

            let bitDepth = Int(header.pointee.bl_bit_depth)
            guard (1...16).contains(bitDepth) else { return nil }
            maxCode = (1 << bitDepth) - 1

            var colorMeta = color.pointee
            var nonlinear = [Double](repeating: 0, count: 9)
            var rgb2lms = [Double](repeating: 0, count: 9)
            var offset = SIMD3<Double>.zero
            withUnsafeBytes(of: &colorMeta.ycc_to_rgb_matrix) { raw in
                let a = raw.bindMemory(to: AVRational.self)
                for i in 0..<9 { nonlinear[i] = q2d(a[i]) }
            }
            withUnsafeBytes(of: &colorMeta.rgb_to_lms_matrix) { raw in
                let a = raw.bindMemory(to: AVRational.self)
                for i in 0..<9 { rgb2lms[i] = q2d(a[i]) }
            }
            withUnsafeBytes(of: &colorMeta.ycc_to_rgb_offset) { raw in
                let a = raw.bindMemory(to: AVRational.self)
                for i in 0..<3 { offset[i] = q2d(a[i]) }
            }
            self.nonlinear = DolbyVisionStillConverter.columns(nonlinear)
            self.offset = offset
            combined = DolbyVisionStillConverter.columns(matMul(lms2rgb, rgb2lms))
            sourceMinPQ = Double(colorMeta.source_min_pq) / 4095.0
            sourceMaxPQ = Double(colorMeta.source_max_pq) / 4095.0

            // Per-component reshaping (mapping) curves. Applied to the encoded base-layer signal before
            // the colour transform; masters carry non-identity luma + chroma curves (#103 follow-up).
            let mapping = base.advanced(by: Int(meta.pointee.mapping_offset))
                .assumingMemoryBound(to: AVDOVIDataMapping.self)
            let coefDenom = Double(UInt64(1) << UInt64(header.pointee.coef_log2_denom))
            let curves = parseReshapeCurves(mapping: mapping, coefDenom: coefDenom, pivotScale: Double(maxCode))
            let needsReshape = curves.count == 3 && !curves.allSatisfy { $0.isIdentity }
            maps = (ComponentMap(needsReshape ? curves[0] : nil, maxCode: maxCode),
                    ComponentMap(needsReshape ? curves[1] : nil, maxCode: maxCode),
                    ComponentMap(needsReshape ? curves[2] : nil, maxCode: maxCode))
            mixesComponents = maps.0.mixesComponents || maps.1.mixesComponents || maps.2.mixesComponents
        }

        func free() {
            maps.0.free()
            maps.1.free()
            maps.2.free()
        }

        /// The mastered picture at one pixel as linear BT.2020 RGB, 1.0 == 10000 nits.
        @inline(__always) func linear(x: Int, y: Int) -> SIMD3<Double> {
            let cx = x / 2, cy = y / 2
            // Base-layer signal (I, Ct, Cp), also normalised to [0,1].
            let c0 = min(Int(yp[y * yls + x]), maxCode)
            let c1 = min(Int(up[cy * uls + cx]), maxCode)
            let c2 = min(Int(vp[cy * vls + cx]), maxCode)
            let e = SIMD3(Double(c0), Double(c1), Double(c2)) / Double(maxCode)
            var terms = SIMD8<Double>.zero
            if mixesComponents {
                let ic = e.x * e.y
                terms = SIMD8(e.x, e.y, e.z, ic, e.x * e.z, e.y * e.z, ic * e.z, 0)
            }
            // Reconstruct the mastered signal via the RPU reshaping curves (MMR uses the
            // full encoded vector), then remove the neutral offset.
            let signal = SIMD3(maps.0.map(code: c0, value: e.x, terms: terms),
                               maps.1.map(code: c1, value: e.y, terms: terms),
                               maps.2.map(code: c2, value: e.z, terms: terms)) - offset
            // ycc_to_rgb in the nonlinear (PQ) domain.
            let pq = nonlinear.0 * signal.x + nonlinear.1 * signal.y + nonlinear.2 * signal.z
            // PQ EOTF -> linear (1.0 == 10000 nits).
            return combined.0 * light(pq.x) + combined.1 * light(pq.y) + combined.2 * light(pq.z)
        }

        /// A matrix can push a code past 1.0, where the table ends.
        @inline(__always) private func light(_ pq: Double) -> Double {
            pq <= 1 ? eotf.at(pq) : pqEOTF(pq)
        }
    }

    private static func columns(_ rowMajor: [Double]) -> (SIMD3<Double>, SIMD3<Double>, SIMD3<Double>) {
        (SIMD3(rowMajor[0], rowMajor[3], rowMajor[6]),
         SIMD3(rowMajor[1], rowMajor[4], rowMajor[7]),
         SIMD3(rowMajor[2], rowMajor[5], rowMajor[8]))
    }

    /// Runs `row` for every row on all cores. One core took several seconds for a 4K frame.
    private static func eachRow(_ count: Int, _ row: @Sendable (Int) -> Void) {
        let slices = min(count, 64)
        DispatchQueue.concurrentPerform(iterations: slices) { slice in
            for y in (slice * count / slices)..<((slice + 1) * count / slices) { row(y) }
        }
    }

    /// Returns an SDR sRGB CGImage for a DV P5/P10.0 frame, or nil when the frame lacks
    /// AV_FRAME_DATA_DOVI_METADATA, is not 10-bit 4:2:0, or has zero dimensions.
    static func makeImage(
        frame: UnsafeMutablePointer<AVFrame>,
        targetWidth: Int,
        sar: AVRational
    ) -> CGImage? {
        guard let picture = Picture(frame) else { return nil }
        defer { picture.free() }
        let srcW = picture.width, srcH = picture.height
        let (dstW, dstH) = FrameDecodeContext.displayDimensions(
            srcW: srcW, srcH: srcH, sar: sar,
            targetWidth: targetWidth > 0 ? targetWidth : srcW)
        guard dstW > 0, dstH > 0 else { return nil }

        // Static per-clip tone curve, anchored on the RPU source PQ range (the mastering
        // envelope). Matches libplacebo's canonical BT.2390 static mapping (within <1/255).
        let tone = ToneCurve(srcMinPQ: picture.sourceMinPQ, srcMaxPQ: picture.sourceMaxPQ)
        let toneTable = LookupCurve(overLight: tone.map)
        defer { toneTable.free() }
        let srgb = srgbTable
        let toRec709 = columns(bt2020to709)

        let bytesPerRow = dstW * 4
        var rgba = Data(count: bytesPerRow * dstH)
        rgba.withUnsafeMutableBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            // Every row writes its own bytes only.
            let out = UncheckedSendable(base)
            eachRow(dstH) { oy in
                let sy = min(srcH - 1, oy * srcH / dstH)
                for ox in 0..<dstW {
                    let sx = min(srcW - 1, ox * srcW / dstW)
                    var rgb = picture.linear(x: sx, y: sy)
                    // Hue-preserving BT.2390 tone-map: tone-map scene luminance and scale RGB by the
                    // same factor, so chroma ratios (hue + saturation) survive. Per-channel tone-mapping
                    // (the old path) shifted hue and distorted saturated highlights.
                    let y = 0.2627 * rgb.x + 0.6780 * rgb.y + 0.0593 * rgb.z   // BT.2020 luma
                    let yd = y <= 1 ? toneTable.atLight(y) : tone.map(y)
                    rgb *= y > 1e-6 ? yd / y : 0
                    // Highlight desaturation: if a channel overshoots the display range, blend toward
                    // the target luminance so the peak channel lands exactly at 1.0. Trades saturation
                    // to stay in gamut instead of clipping (matches libplacebo's tone-map desaturation;
                    // without it saturated highlights blow out, e.g. ~50% clipped on bright scenes).
                    let m = max(rgb.x, max(rgb.y, rgb.z))
                    if m > 1.0 && m > yd {
                        rgb += (SIMD3(repeating: yd) - rgb) * ((m - 1.0) / (m - yd))
                    }
                    // BT.2020 -> BT.709.
                    let rec709 = toRec709.0 * rgb.x + toRec709.1 * rgb.y + toRec709.2 * rgb.z
                    let o = oy * bytesPerRow + ox * 4
                    out.value[o + 0] = u8(srgb.at(rec709.x > 0 ? rec709.x.squareRoot() : 0))
                    out.value[o + 1] = u8(srgb.at(rec709.y > 0 ? rec709.y.squareRoot() : 0))
                    out.value[o + 2] = u8(srgb.at(rec709.z > 0 ? rec709.z.squareRoot() : 0))
                    out.value[o + 3] = 0xFF
                }
            }
        }

        guard let provider = CGDataProvider(data: rgba as CFData),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        return CGImage(
            width: dstW, height: dstH,
            bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bytesPerRow,
            space: space, bitmapInfo: bitmapInfo,
            provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// The same frame as a 10-bit BT.2020 PQ picture at source size, for a capture that keeps HDR: the
    /// mastered signal, before any tone mapping. nil as in `makeImage`, or when `buffer` cannot be made.
    /// The caller attaches the colour tags.
    static func makePQBuffer(frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        guard let picture = Picture(frame) else { return nil }
        defer { picture.free() }
        guard let buffer = DecodedStillBuffer.make(width: picture.width, height: picture.height,
                                                   type: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else { return nil }
        let luma = UncheckedSendable(lumaBase)
        let chroma = UncheckedSendable(chromaBase)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        let width = picture.width, height = picture.height
        let oetf = oetfTable
        eachRow((height + 1) / 2) { cy in
            let chromaRow = chroma.value.advanced(by: cy * chromaStride).assumingMemoryBound(to: UInt16.self)
            for cx in 0..<((width + 1) / 2) {
                // The pixels sharing one source chroma sample give one output chroma sample, so the
                // siting stays the source's.
                var cb = 0.0, cr = 0.0, count = 0.0
                for y in (cy * 2)..<min(cy * 2 + 2, height) {
                    let lumaRow = luma.value.advanced(by: y * lumaStride).assumingMemoryBound(to: UInt16.self)
                    for x in (cx * 2)..<min(cx * 2 + 2, width) {
                        let rgb = picture.linear(x: x, y: y)
                        let r = oetf.atLight(rgb.x), g = oetf.atLight(rgb.y), b = oetf.atLight(rgb.z)
                        // BT.2020 non-constant luminance.
                        let l = 0.2627 * r + 0.6780 * g + 0.0593 * b
                        lumaRow[x] = code(64 + 876 * l)
                        cb += (b - l) / 1.8814
                        cr += (r - l) / 1.4746
                        count += 1
                    }
                }
                chromaRow[cx * 2] = code(512 + 896 * cb / count)
                chromaRow[cx * 2 + 1] = code(512 + 896 * cr / count)
            }
        }
        return buffer
    }

    /// A 10-bit code in the high bits, where the bi-planar formats keep it.
    private static func code(_ value: Double) -> UInt16 {
        UInt16(min(max(value, 4), 1019).rounded()) << 6
    }

    // MARK: - Math

    static func q2d(_ r: AVRational) -> Double {
        r.den != 0 ? Double(r.num) / Double(r.den) : 0
    }

    /// O = A * B for row-major 3x3 matrices.
    static func matMul(_ a: [Double], _ b: [Double]) -> [Double] {
        var o = [Double](repeating: 0, count: 9)
        for r in 0..<3 {
            for c in 0..<3 {
                o[r * 3 + c] = a[r * 3 + 0] * b[0 * 3 + c]
                    + a[r * 3 + 1] * b[1 * 3 + c]
                    + a[r * 3 + 2] * b[2 * 3 + c]
            }
        }
        return o
    }

    /// SMPTE ST 2084 (PQ) EOTF. Input is a normalised PQ code [0,1]; output is linear
    /// where 1.0 corresponds to 10000 nits.
    static func pqEOTF(_ e: Double) -> Double {
        let m1 = 0.1593017578125, m2 = 78.84375
        let c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
        let ec = max(e, 0)
        let ep = pow(ec, 1.0 / m2)
        let num = max(ep - c1, 0)
        let den = max(c2 - c3 * ep, 1e-6)
        return pow(num / den, 1.0 / m1)
    }

    /// Inverse of `pqEOTF`: scene-linear (1.0 == 10000 nits) -> normalised PQ code [0,1].
    static func pqOETF(_ l: Double) -> Double {
        let m1 = 0.1593017578125, m2 = 78.84375
        let c1 = 0.8359375, c2 = 18.8515625, c3 = 18.6875
        let lm = pow(max(l, 0), m1)
        return pow((c1 + c2 * lm) / (1 + c3 * lm), m2)
    }

    /// BT.2390 EETF tone-mapping to an SDR display, anchored on the Dolby Vision RPU source PQ
    /// range so the curve adapts to each clip's mastering envelope. `map` takes scene-linear
    /// luminance (1.0 == 10000 nits) and returns SDR-linear luminance [0,1] (1.0 == 100-nit
    /// diffuse white). Applied to luminance and used as a uniform RGB scale (hue-preserving).
    struct ToneCurve {
        private let srcMin: Double
        private let rng: Double
        private let maxLum: Double
        private let minLum: Double
        private let ks: Double

        /// Target SDR display: 100-nit diffuse white; a near-zero black keeps shadow detail.
        private static let dstWhiteLinear = 100.0 / 10000.0

        init(srcMinPQ: Double, srcMaxPQ: Double) {
            let lo = min(max(srcMinPQ, 0), 1)
            // Guard degenerate / unpopulated ranges (e.g. source_max_pq == 0): assume a 1000-nit master.
            var hi = min(max(srcMaxPQ, 0), 1)
            if hi <= lo + 1e-4 { hi = DolbyVisionStillConverter.pqOETF(1000.0 / 10000.0) }
            srcMin = lo
            rng = hi - lo
            let dstMax = DolbyVisionStillConverter.pqOETF(Self.dstWhiteLinear)
            let dstMin = DolbyVisionStillConverter.pqOETF(0.05 / 10000.0)
            maxLum = min(max((dstMax - lo) / (hi - lo), 0), 1)
            minLum = max((dstMin - lo) / (hi - lo), 0)
            // Knee point. The ITU BT.2390 spec value (1.5*maxLum - 0.5) maps mid-tones ~35/255
            // too bright vs the de-facto reference (libplacebo). This slope/offset was fit to
            // libplacebo's static BT.2390 curve and matches it within <1/255 across all realistic
            // mastering peaks (600-10000 nits).
            ks = min(max(1.982 * (maxLum - 0.5), 0), maxLum)
        }

        /// scene-linear luminance -> SDR-linear luminance [0,1].
        func map(_ sceneLuma: Double) -> Double {
            let x = DolbyVisionStillConverter.pqOETF(sceneLuma)
            var e = min(max((x - srcMin) / rng, 0), 1)
            // BT.2390 Hermite knee above KS; identity below (and when source peak <= display peak).
            if e > ks && ks < 1.0 {
                let t = (e - ks) / (1 - ks)
                let t2 = t * t, t3 = t2 * t
                e = (2 * t3 - 3 * t2 + 1) * ks
                  + (t3 - 2 * t2 + t) * (1 - ks)
                  + (-2 * t3 + 3 * t2) * maxLum
            }
            // BT.2390 black-point lift: raise the floor toward display min without milking mids.
            e += minLum * pow(1 - e, 4)
            let outPQ = e * rng + srcMin
            return DolbyVisionStillConverter.pqEOTF(outPQ) / Self.dstWhiteLinear
        }
    }

    static func srgbOETF(_ x: Double) -> Double {
        let v = min(max(x, 0), 1)
        return v <= 0.0031308 ? 12.92 * v : 1.055 * pow(v, 1.0 / 2.4) - 0.055
    }

    private static func u8(_ x: Double) -> UInt8 {
        UInt8(min(max(x, 0), 1) * 255.0 + 0.5)
    }
}
#endif
