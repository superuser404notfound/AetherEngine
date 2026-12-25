import Foundation

/// Maps between the folded timeline a live session shows and the source's own timestamps, for the recording
/// lookback, which keeps source packets as they came.
///
/// `LiveTimelineFold` only knows its newest offset. A short forward jump leaves the lookback ring as it is, so
/// packets from both sides of the jump are in it and each side needs its own offset. Every other seam clears
/// the ring (`RecordingLookbackRing.seamSeconds`, or a step back), so one offset holds again from there.
/// It follows the stream the ring measures time by. Written by the read loop, read on the main actor.
final class LiveFoldAxis: @unchecked Sendable {
    private struct Jump {
        let resumedAtRaw: Double
        let offset: Double
        var resumedAtFolded: Double { resumedAtRaw - offset }
    }

    /// More short jumps than this inside one lookback are not worth remembering.
    static let rememberedJumps = 64

    private let lock = NSLock()
    private var firstOffset = 0.0
    private var jumps: [Jump] = []

    /// A new read loop starts with nothing folded.
    func reset() {
        lock.withLock { restart(at: 0) }
    }

    /// `offset` is the measured stream's offset after the packet at `rawSeconds`.
    func note(offset: Double, rawSeconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        let change = offset - (jumps.last?.offset ?? firstOffset)
        guard change != 0 else { return }
        if change > 0, change < RecordingLookbackRing.seamSeconds {
            jumps.append(Jump(resumedAtRaw: rawSeconds, offset: offset))
            if jumps.count > Self.rememberedJumps { firstOffset = jumps.removeFirst().offset }
        } else if !jumps.isEmpty, offset == (jumps.dropLast().last?.offset ?? firstOffset) {
            // The fold was taken back, or its jump returned.
            jumps.removeLast()
        } else {
            restart(at: offset)
        }
    }

    func rawSeconds(forFolded seconds: Double) -> Double {
        lock.withLock { seconds + (jumps.last { $0.resumedAtFolded <= seconds }?.offset ?? firstOffset) }
    }

    func foldedSeconds(forRaw seconds: Double) -> Double {
        lock.withLock { seconds - (jumps.last { $0.resumedAtRaw <= seconds }?.offset ?? firstOffset) }
    }

    private func restart(at offset: Double) {
        firstOffset = offset
        jumps.removeAll()
    }
}
