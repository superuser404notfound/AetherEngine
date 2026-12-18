import Foundation

/// The synthetic source bytes the byte-store suites write and compare: byte `i` is
/// `i * multiplier + (i >> shift)`, truncated, then XORed with `seed`.
///
/// Filled through a raw pointer, not with `range.map { ... }`. `swift test` builds without
/// optimisation, and there a per-byte closure costs about 65 ns: a 32 MB fixture took 2.2 s, and
/// these suites build dozens of 4 to 32 MB fixtures. On the 3-core CI runner that CPU starved
/// the rest of the run until unrelated tests passed their three-minute limits. The loop makes
/// the same bytes about 27 times faster.
enum PatternBytes {
    static func bytes(_ range: Range<Int64>, multiplier: Int64, shift: Int64, seed: UInt8 = 0) -> [UInt8] {
        let count = Int(range.count)
        return [UInt8](unsafeUninitializedCapacity: count) { buffer, initialized in
            guard let base = buffer.baseAddress else { initialized = 0; return }
            var i = range.lowerBound
            var at = 0
            while at < count {
                base[at] = UInt8(truncatingIfNeeded: i &* multiplier &+ i >> shift) ^ seed
                i &+= 1
                at &+= 1
            }
            initialized = count
        }
    }

    static func data(count: Int, multiplier: Int64, shift: Int64, seed: UInt8 = 0) -> Data {
        Data(bytes(0..<Int64(count), multiplier: multiplier, shift: shift, seed: seed))
    }
}
