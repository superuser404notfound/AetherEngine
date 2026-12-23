// Copyright (c) 2026 Michael Connelly
//
// EWA Lanczos for AetherEngine (`EWATaps`, `EWAPlaneScaler`).
//
// The filters, their parameters and the polar sampling are libplacebo's (src/filters.c,
// src/shaders/sampling.c, src/shaders/colorspace.c; LGPL-2.1-or-later; checked against libplacebo
// 7.387.0 and its history at 7454763c). They are written here from the published math, not copied.
// Credit for them goes to:
//
// - Niklas Haas (haasn) and the libplacebo contributors: the EWA filters, the exact radius and
//   cutoff, the polar sampler and its anti-ringing, the sigmoid stage.
// - Kacper Michajłow: the reproducible blur values of ewa_lanczossharp and ewa_lanczos4sharpest.
// - Bin Jin: the fixes to polar anti-ringing (no negative weights from the table, the safe range).
// - Nicolas Robidoux: the method behind the sharpened blur value, developed for ImageMagick.
// - ImageMagick's documentation: the sigmoidization method and its center and slope.

import Foundation

/// The weights of libplacebo's EWA Lanczos filters (`EWALanczosSettings`), for one plane of a resample.
/// Pure, so the arithmetic is testable where the Metal stage is not built (the simulator).
/// `EWAPlaneScaler` uploads or compiles them once per plan.
///
/// EWA weighs every source sample inside a circle around the output's position, by its distance alone
/// (one 2D pass, not a row pass and a column pass). The kernel is a jinc windowed by a jinc,
/// `jinc(d / blur) * jinc(d / (radius * blur) * z1)` with `jinc(x) = 2 J1(pi x) / (pi x)` and `z1` the
/// first zero of jinc. It is cut where it falls below 1e-3, as libplacebo does, and the weights of each
/// output are normalized to sum to 1. Written from the published math, not from libplacebo's code.
///
/// Sample positions are those of `LanczosTaps`: output `o` sits at source `(o + 0.5) * in / out - 0.5`,
/// moved by a chroma plane's siting.
struct EWATaps {
    /// The first zero of jinc, in units of its argument.
    static let jincZero1 = 1.2196698912665045
    /// The third and fourth zeros, the radii of the 3- and 4-lobe filters.
    static let jincZero3 = 3.2383154841662362
    static let jincZero4 = 4.2410628637960699
    /// libplacebo's polar cutoff: the kernel ends where it last crosses this.
    static let cutoff = 1e-3
    /// The largest period (outputs per repeat, per axis) the per-plan kernel is built for.
    static let maxPeriod = 4
    /// The most output samples per axis a repeating ratio may leave as a border (`snappedSize`), and how far
    /// the snapped picture's aspect may be from the target's.
    static let snapBorder = 8
    static let snapAspect = 0.003
    /// Entries in the any-ratio kernel's table over the squared distance.
    static let tableCount = 1024

    struct Filter: Equatable {
        let radius: Double
        let blur: Double
        let ownAntiringing: Double

        init(_ filter: EWALanczosSettings.Filter) {
            switch filter {
            case .ewaLanczos: (radius, blur, ownAntiringing) = (EWATaps.jincZero3, 1, 0)
            case .ewaLanczosSharp: (radius, blur, ownAntiringing) = (EWATaps.jincZero3, 0.98125058372237073562493, 0)
            case .ewaLanczos4Sharpest: (radius, blur, ownAntiringing) = (EWATaps.jincZero4, 0.88451209326050047745788, 0.8)
            }
        }

        /// Where the kernel reaches zero for good: the radius times the blur.
        var bound: Double { radius * blur }

        /// The kernel at distance `d` (not normalized).
        func value(_ d: Double) -> Double {
            let x = abs(d)
            guard x <= bound else { return 0 }
            return EWATaps.jinc(x / blur) * EWATaps.jinc(x / bound * EWATaps.jincZero1)
        }

        /// The kernel's slope at distance `d >= 0`, inside the bound.
        func slope(_ d: Double) -> Double {
            let k = EWATaps.jincZero1 / bound
            return EWATaps.jincSlope(d / blur) / blur * EWATaps.jinc(d * k)
                + EWATaps.jinc(d / blur) * EWATaps.jincSlope(d * k) * k
        }

        /// The cutoff radius and the first zero.
        ///
        /// The first zero is the inner jinc's, `z1 * blur` (the window's first zero is the bound, further out).
        /// The cutoff starts from the last distance where `|value|` falls to 1e-3: a scan in 1/256 steps
        /// brackets each fall and bisection places the last one. From there the kernel's tangent is followed
        /// to zero, so the cut lands near where the tail dies out rather than on a value of 1e-3. That is
        /// what libplacebo's stepped search approximates; the result is within 2e-3 of its radii (pinned
        /// in the tests), which moves no tap at the repeating ratios.
        func radii() -> (cut: Double, zero: Double) {
            let zero = min(EWATaps.jincZero1 * blur, bound)
            func above(_ x: Double) -> Bool { abs(value(x)) > EWATaps.cutoff }
            let steps = Int((bound * 256).rounded(.up))
            var fall: (lo: Double, hi: Double)?
            var wasAbove = above(0)
            for i in 1...steps {
                let x = bound * Double(i) / Double(steps)
                let isAbove = above(x)
                if wasAbove && !isAbove { fall = (bound * Double(i - 1) / Double(steps), x) }
                wasAbove = isAbove
            }
            guard var (lo, hi) = fall else { return (bound, zero) }
            while hi - lo > 1e-12 {
                let mid = (lo + hi) / 2
                if above(mid) { lo = mid } else { hi = mid }
            }
            let s = slope(hi)
            guard s != 0 else { return (hi, zero) }
            return (min(max(hi - value(hi) / s, hi), bound), zero)
        }
    }

    /// jinc(x) = 2 J1(pi x) / (pi x), 1 at 0.
    static func jinc(_ x: Double) -> Double {
        guard x >= 1e-8 else { return 1 }
        let px = Double.pi * x
        return 2 * j1(px) / px
    }

    /// The slope of jinc: -2 J2(pi x) / x, 0 at 0.
    static func jincSlope(_ x: Double) -> Double {
        guard x >= 1e-8 else { return 0 }
        return -2 * jn(2, Double.pi * x) / x
    }

    /// One weight of one output: the source sample at `(dx, dy)` from the output's base sample.
    struct Tap: Equatable {
        var dx: Int
        var dy: Int
        var weight: Double
        /// Inside the first zero with a positive weight: one of the anti-ringing taps. libplacebo also takes a
        /// tap that sits on the zero with a weight of about -1e-9, which can make its soft maximum divide by
        /// a negative sum; this one does not.
        var antiringing: Bool
    }

    let filter: Filter
    /// Cutoff radius and first zero, in source samples.
    let cutRadius: Double
    let zeroRadius: Double
    /// Half the square window every output's taps fit in: `2 * half` samples per side.
    let half: Int
    /// The anti-ringing strength in effect, 0 for none.
    let antiringing: Double
    let sigmoid: Bool

    init(_ settings: EWALanczosSettings) {
        filter = Filter(settings.filter)
        (cutRadius, zeroRadius) = filter.radii()
        half = Int(cutRadius.rounded(.up))
        antiringing = settings.antiringing.map { Double(min(max($0, 0), 1)) } ?? filter.ownAntiringing
        sigmoid = settings.sigmoid
    }

    /// The source position of output `o`: the sample at or left of it (`base`) and the distance past it.
    static func position(_ o: Int, inputCount: Int, outputCount: Int, offset: Double) -> (base: Int, frac: Double) {
        let ratio = Double(inputCount) / Double(outputCount)
        let center = (Double(o) + 0.5) * ratio - 0.5 + offset * (ratio - 1)
        let base = center.rounded(.down)
        return (Int(base), center - base)
    }

    /// The taps of an output `frac` past its base sample on each axis, normalized, zero taps left out, in
    /// window order (rows, then columns), anti-ringing taps first.
    func taps(fracX: Double, fracY: Double) -> [Tap] {
        var all: [Tap] = []
        var sum = 0.0
        for gy in 0..<(2 * half) {
            for gx in 0..<(2 * half) {
                let dx = gx - (half - 1), dy = gy - (half - 1)
                let ex = Double(dx) - fracX, ey = Double(dy) - fracY
                let d = (ex * ex + ey * ey).squareRoot()
                guard d < cutRadius else { continue }
                let w = filter.value(d)
                guard w != 0 else { continue }
                sum += w
                all.append(Tap(dx: dx, dy: dy, weight: w, antiringing: w > 0 && d <= zeroRadius))
            }
        }
        for i in all.indices { all[i].weight /= sum }
        return all.filter(\.antiringing) + all.filter { !$0.antiringing }
    }

    /// The repeat of an axis whose positions come back every `outputs` outputs, `inputs` source samples on,
    /// when `outputs` is at most `maxPeriod`: (1, 2) at 2x, (1, 3) at 3x, (3, 4) at 4/3. nil otherwise.
    static func period(inputCount: Int, outputCount: Int) -> (inputs: Int, outputs: Int)? {
        guard inputCount > 0, outputCount >= inputCount else { return nil }
        var a = inputCount, b = outputCount
        while b != 0 { (a, b) = (b, a % b) }
        let p = inputCount / a, q = outputCount / a
        return q <= maxPeriod ? (p, q) : nil
    }

    /// The picture size to scale to when the target is a few samples off a repeating ratio: at most
    /// `snapBorder` samples smaller on each axis, both sizes even, the aspect within 0.3%. nil when the
    /// target itself repeats or no ratio is that close. 1916x1036 to 3840x2076 is 2x to 3832x2072. The
    /// repeating kernel costs a tenth of the any-ratio one, and the border it leaves is 4 and 2 samples.
    static func snappedSize(inputWidth: Int, inputHeight: Int, outputWidth: Int, outputHeight: Int)
        -> (width: Int, height: Int)? {
        func axis(_ input: Int, _ output: Int) -> Int? {
            var best: Int?
            // p < q: a snap to the source's own size would be a 1:1 pass, which blurs and adds a border.
            for q in 2...maxPeriod {
                for p in 1..<q where (input * q) % p == 0 {
                    let size = input * q / p
                    guard size % 2 == 0, size <= output, output - size <= snapBorder else { continue }
                    best = max(best ?? 0, size)
                }
            }
            return best
        }
        guard period(inputCount: inputWidth, outputCount: outputWidth) == nil
                || period(inputCount: inputHeight, outputCount: outputHeight) == nil,
              let w = axis(inputWidth, outputWidth), let h = axis(inputHeight, outputHeight),
              abs(Double(w * outputHeight) / Double(h * outputWidth) - 1) <= snapAspect
        else { return nil }
        return (w, h)
    }

    /// Whether EWA runs at this size: both planes repeat on both axes (`period`), at the target or at the
    /// size a snap reaches (`snappedSize`). Only there does EWA run its fast kernel (5 to 6 ms a frame to 4K
    /// on an A15). At any other ratio (SD to 4K, 1440x1080, odd crops) it needs the any-ratio kernel, 20 ms
    /// for 480p on an A15, past a 60 fps budget, and it scored below Lanczos-3 there. Those plans run the
    /// separable Lanczos-3 from the start.
    static func repeats(sourceWidth: Int, sourceHeight: Int, targetWidth: Int, targetHeight: Int) -> Bool {
        let picture = snappedSize(inputWidth: sourceWidth, inputHeight: sourceHeight,
                                  outputWidth: targetWidth, outputHeight: targetHeight)
            ?? (targetWidth, targetHeight)
        func both(_ w: Int, _ h: Int, _ ow: Int, _ oh: Int) -> Bool {
            period(inputCount: w, outputCount: ow) != nil && period(inputCount: h, outputCount: oh) != nil
        }
        guard picture.width > sourceWidth, picture.height > sourceHeight else { return false }
        return both(sourceWidth, sourceHeight, picture.width, picture.height)
            && both((sourceWidth + 1) / 2, (sourceHeight + 1) / 2, picture.width / 2, picture.height / 2)
    }

    /// The kernel as a function of the squared distance, `count` samples from 0 to `cutRadius^2`, for the
    /// any-ratio kernel's linear lookup. Squared, so the shader needs no square root, and the jinc-jinc is
    /// smooth in it.
    func squaredDistanceTable(count: Int) -> [Float] {
        let top = cutRadius * cutRadius
        return (0..<count).map { Float(filter.value((top * Double($0) / Double(count - 1)).squareRoot())) }
    }

    // MARK: - Sigmoid (libplacebo's center 0.75, slope 6.5)

    static let sigmoidCenter = 0.75
    static let sigmoidSlope = 6.5
    static var sigmoidOffset: Double { 1 / (1 + exp(sigmoidSlope * sigmoidCenter)) }
    static var sigmoidScale: Double { 1 / (1 + exp(sigmoidSlope * (sigmoidCenter - 1))) - sigmoidOffset }

    static func sigmoidize(_ x: Double) -> Double {
        let c = min(max(x, 0), 1)
        return sigmoidCenter - log(1 / (c * sigmoidScale + sigmoidOffset) - 1) / sigmoidSlope
    }

    static func desigmoidize(_ y: Double) -> Double {
        (1 / (1 + exp(sigmoidSlope * (sigmoidCenter - y))) - sigmoidOffset) / sigmoidScale
    }

    // MARK: - Reference

    /// The whole plane in double precision, as the shader is meant to compute it: codes in, codes out
    /// (rounded and clamped to `maxCode`). `low` and `span` map codes to the working range the sigmoid and
    /// the anti-ringing see (16 and 219 times 2^(bits-8) for a video-range luma plane under the sigmoid;
    /// else 0 and `maxCode`). Edges replicate. For the tests.
    func scale(_ codes: [Int], width: Int, height: Int, outputWidth: Int, outputHeight: Int,
               offset: (x: Double, y: Double) = (0, 0), maxCode: Int, low: Double = 0, span: Double? = nil) -> [Int] {
        let span = span ?? Double(maxCode)
        let sig = sigmoid
        let work = codes.map { c -> Double in
            let v = (Double(c) - low) / span
            return sig ? Self.sigmoidize(v) : v
        }
        let xs = (0..<outputWidth).map { Self.position($0, inputCount: width, outputCount: outputWidth, offset: offset.x) }
        let ys = (0..<outputHeight).map { Self.position($0, inputCount: height, outputCount: outputHeight, offset: offset.y) }
        var out = [Int](repeating: 0, count: outputWidth * outputHeight)
        // A repeating ratio has a handful of phases, and the taps cost far more than applying them.
        var tapsByPhase: [SIMD2<Double>: [Tap]] = [:]
        for oy in 0..<outputHeight {
            for ox in 0..<outputWidth {
                let (bx, fx) = xs[ox], (by, fy) = ys[oy]
                let phase = SIMD2(fx, fy)
                let phaseTaps = tapsByPhase[phase] ?? taps(fracX: fx, fracY: fy)
                tapsByPhase[phase] = phaseTaps
                var acc = 0.0, alo = 0.0, ahi = 0.0, slo = 0.0, shi = 0.0
                for t in phaseTaps {
                    let sx = min(max(bx + t.dx, 0), width - 1), sy = min(max(by + t.dy, 0), height - 1)
                    let c = work[sy * width + sx]
                    acc += t.weight * c
                    if antiringing > 0, t.antiringing {
                        let cl = 1 - c
                        let wl = t.weight * pow(cl + 0.1, 32), wh = t.weight * pow(c + 0.1, 32)
                        alo += wl * cl; slo += wl; ahi += wh * c; shi += wh
                    }
                }
                if antiringing > 0 {
                    let lo = 1 - alo / slo, hi = ahi / shi
                    let clamped = lo > hi ? 0.5 * (lo + hi) : min(max(acc, lo), hi)
                    acc += (clamped - acc) * antiringing
                }
                if sig { acc = Self.desigmoidize(acc) }
                out[oy * outputWidth + ox] = Int(min(max((acc * span + low).rounded(.toNearestOrEven), 0), Double(maxCode)))
            }
        }
        return out
    }
}
