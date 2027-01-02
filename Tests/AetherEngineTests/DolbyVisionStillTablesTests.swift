// Only with the DolbyVisionStillReshaping trait: the still converter is not built without it.
#if DolbyVisionStillReshaping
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
}
#endif
