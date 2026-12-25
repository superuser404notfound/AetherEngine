import CoreVideo
import Foundation

/// Y'CbCr to 8-bit sRGB for the small pictures of the video frame tap (AE#1383).
///
/// Done here and not with CoreGraphics, whose image conversion sets its colour pipeline up again for every
/// frame: about 20 ms of CPU each on an M1, for a picture of a few thousand pixels.
struct VideoFrameTapColour {

    enum Transfer { case sdr, pq, hlg }
    enum Primaries { case bt709, p3, bt2020 }

    /// Diffuse white of an HDR picture (BT.2408), which lands on SDR white before the roll-off.
    static let hdrWhiteNits = 203.0
    /// Up to this share of white the picture keeps its level, above it highlights are rolled off.
    static let knee = 0.6

    let transfer: Transfer
    let primaries: Primaries
    private let kr: Double
    private let kb: Double
    /// Code value to linear light, 1.0 = white. HLG holds scene light, its display curve needs all three.
    private let linear: [Double]

    private static let encodeSteps = 8192
    /// Linear light 0...1 to an sRGB byte.
    private static let encode: [UInt8] = (0...encodeSteps).map { step in
        let value = Double(step) / Double(encodeSteps)
        let coded = value <= 0.0031308 ? value * 12.92 : 1.055 * pow(value, 1 / 2.4) - 0.055
        return UInt8((coded * 255).rounded())
    }
    private static let decodeSteps = 1023

    init(tags: VideoFrameTapScaler.ColourTags) {
        if CFEqual(tags.transfer, kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) {
            transfer = .pq
        } else if CFEqual(tags.transfer, kCVImageBufferTransferFunction_ITU_R_2100_HLG) {
            transfer = .hlg
        } else {
            transfer = .sdr
        }
        if CFEqual(tags.primaries, kCVImageBufferColorPrimaries_ITU_R_2020) {
            primaries = .bt2020
        } else if CFEqual(tags.primaries, kCVImageBufferColorPrimaries_P3_D65) {
            primaries = .p3
        } else {
            primaries = .bt709
        }
        if CFEqual(tags.matrix, kCVImageBufferYCbCrMatrix_ITU_R_2020) {
            (kr, kb) = (0.2627, 0.0593)
        } else if CFEqual(tags.matrix, kCVImageBufferYCbCrMatrix_ITU_R_601_4) {
            (kr, kb) = (0.299, 0.114)
        } else if CFEqual(tags.matrix, kCVImageBufferYCbCrMatrix_SMPTE_240M_1995) {
            (kr, kb) = (0.212, 0.087)
        } else {
            (kr, kb) = (0.2126, 0.0722)
        }
        let transfer = transfer
        linear = (0...Self.decodeSteps).map { Self.decode(Double($0) / Double(Self.decodeSteps), transfer) }
    }

    private static func decode(_ code: Double, _ transfer: Transfer) -> Double {
        switch transfer {
        case .sdr:
            return code <= 0.04045 ? code / 12.92 : pow((code + 0.055) / 1.055, 2.4)
        case .pq:
            let p = pow(code, 32 / 2523.0)
            let nits = 10_000 * pow(max(p - 0.8359375, 0) / (18.8515625 - 18.6875 * p), 8192 / 1305.0)
            return nits / hdrWhiteNits
        case .hlg:
            return code <= 0.5 ? code * code / 3 : (exp((code - 0.55991073) / 0.17883277) + 0.28466892) / 12
        }
    }

    /// `y` in 0...1, `cb` and `cr` in -0.5...0.5, all as coded.
    func srgb(y: Double, cb: Double, cr: Double) -> (UInt8, UInt8, UInt8) {
        let codedRed = y + 2 * (1 - kr) * cr
        let codedBlue = y + 2 * (1 - kb) * cb
        let codedGreen = (y - kr * codedRed - kb * codedBlue) / (1 - kr - kb)
        // An SDR player shows BT.709 codes as they are, so they go out as they are.
        if transfer == .sdr, primaries == .bt709 {
            return (Self.byte(codedRed), Self.byte(codedGreen), Self.byte(codedBlue))
        }
        var r = light(codedRed), g = light(codedGreen), b = light(codedBlue)
        if transfer == .hlg {
            // The BT.2100 display curve for a 1000-nit screen.
            let gain = pow(max(0.2627 * r + 0.6780 * g + 0.0593 * b, 1e-6), 0.2) * 1000 / Self.hdrWhiteNits
            r *= gain; g *= gain; b *= gain
        }
        (r, g, b) = toBT709(r, g, b)
        // One factor for all three channels, so a bright colour keeps its hue.
        let peak = max(r, g, b)
        if transfer != .sdr, peak > Self.knee {
            let room = 1 - Self.knee
            let rolled = Self.knee + room * (1 - exp(-(peak - Self.knee) / room))
            r *= rolled / peak; g *= rolled / peak; b *= rolled / peak
        }
        return (Self.encoded(r), Self.encoded(g), Self.encoded(b))
    }

    private func light(_ code: Double) -> Double {
        linear[Int((min(max(code, 0), 1) * Double(Self.decodeSteps)).rounded())]
    }

    private func toBT709(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        switch primaries {
        case .bt709:
            return (r, g, b)
        case .p3:
            return (max(0, 1.2249 * r - 0.2247 * g), max(0, -0.0420 * r + 1.0419 * g),
                    max(0, -0.0197 * r - 0.0786 * g + 1.0979 * b))
        case .bt2020:
            return (max(0, 1.6605 * r - 0.5876 * g - 0.0728 * b), max(0, -0.1246 * r + 1.1329 * g - 0.0083 * b),
                    max(0, -0.0182 * r - 0.1006 * g + 1.1187 * b))
        }
    }

    private static func byte(_ value: Double) -> UInt8 { UInt8((min(max(value, 0), 1) * 255).rounded()) }

    private static func encoded(_ value: Double) -> UInt8 {
        encode[Int((min(max(value, 0), 1) * Double(encodeSteps)).rounded())]
    }
}
