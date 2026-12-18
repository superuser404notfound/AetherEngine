import Foundation

/// A sorted set of disjoint, non-adjacent byte ranges: which bytes of a source are held. Shared
/// source bytes keep one per store; a range is "resident" when every byte of it is in the set,
/// whether or not the 4 MiB block it sits in is complete.
struct ResidentRanges: Sendable, Equatable {
    private(set) var ranges: [Range<Int64>] = []

    var isEmpty: Bool { ranges.isEmpty }
    var byteCount: Int64 { ranges.reduce(0) { $0 + ($1.upperBound - $1.lowerBound) } }

    /// Index of the first range whose upper bound is above `offset` (the one that holds `offset`, or
    /// the first after it).
    private func firstIndex(endingAfter offset: Int64) -> Int {
        var lo = 0, hi = ranges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if ranges[mid].upperBound <= offset { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    mutating func insert(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        var lower = range.lowerBound, upper = range.upperBound
        // Ranges that touch or overlap the new one merge into it (adjacent ones too: `<=`).
        var i = firstIndex(endingAfter: lower - 1)
        let start = i
        while i < ranges.count, ranges[i].lowerBound <= upper {
            lower = min(lower, ranges[i].lowerBound)
            upper = max(upper, ranges[i].upperBound)
            i += 1
        }
        ranges.replaceSubrange(start..<i, with: [lower..<upper])
    }

    mutating func remove(_ range: Range<Int64>) {
        guard !range.isEmpty else { return }
        var i = firstIndex(endingAfter: range.lowerBound)
        var replacement: [Range<Int64>] = []
        let start = i
        while i < ranges.count, ranges[i].lowerBound < range.upperBound {
            let r = ranges[i]
            if r.lowerBound < range.lowerBound { replacement.append(r.lowerBound..<range.lowerBound) }
            if r.upperBound > range.upperBound { replacement.append(range.upperBound..<r.upperBound) }
            i += 1
        }
        ranges.replaceSubrange(start..<i, with: replacement)
    }

    func contains(_ range: Range<Int64>) -> Bool {
        guard !range.isEmpty else { return true }
        let i = firstIndex(endingAfter: range.lowerBound)
        guard i < ranges.count else { return false }
        return ranges[i].lowerBound <= range.lowerBound && ranges[i].upperBound >= range.upperBound
    }

    /// Resident bytes starting exactly at `offset`, up to `limit` (exclusive). 0 when `offset` is
    /// not held.
    func run(from offset: Int64, limit: Int64 = .max) -> Int64 {
        guard offset < limit else { return 0 }
        let i = firstIndex(endingAfter: offset)
        guard i < ranges.count, ranges[i].lowerBound <= offset else { return 0 }
        return min(ranges[i].upperBound, limit) - offset
    }

    /// The first offset at or after `offset` and below `limit` that is not held; nil when every
    /// byte of `[offset, limit)` is.
    func firstHole(from offset: Int64, limit: Int64) -> Int64? {
        guard offset < limit else { return nil }
        let hole = offset + run(from: offset, limit: limit)
        return hole < limit ? hole : nil
    }

    /// The start of the first held range that begins after `offset`.
    func nextStart(after offset: Int64) -> Int64? {
        let i = firstIndex(endingAfter: offset)
        guard i < ranges.count else { return nil }
        if ranges[i].lowerBound > offset { return ranges[i].lowerBound }
        return i + 1 < ranges.count ? ranges[i + 1].lowerBound : nil
    }

    /// Held bytes inside `range`.
    func overlap(with range: Range<Int64>) -> Int64 {
        var i = firstIndex(endingAfter: range.lowerBound)
        var total: Int64 = 0
        while i < ranges.count, ranges[i].lowerBound < range.upperBound {
            total += min(ranges[i].upperBound, range.upperBound) - max(ranges[i].lowerBound, range.lowerBound)
            i += 1
        }
        return total
    }
}
