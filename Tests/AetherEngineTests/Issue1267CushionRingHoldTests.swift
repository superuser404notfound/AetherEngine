import Foundation
import Testing
@testable import AetherEngine

/// AE#1267: a software live session loaded with `liveEdgeCushionSeconds` held its clock for a rebuffer
/// and never let go. Reported on an Apple TV against a 10 s HLS channel that stalled 30 to 60 s at a time.
///
/// The cushion's ring is `cushion + 15 s` deep (21 s for a 6 s cushion), but the resume target grows with
/// the source's delivery unit, and a stall closes an arrival gap as long as the stall (43.2 s in the
/// report). The ring then evicted the held cursor before that much stood ahead, and a cushion-only ring
/// had no floor to recover onto, so the feeder asked for a recovery, got none, and asked again at once:
/// the picture stood still for 15 minutes at 110 % CPU.
@Suite("A held software live clock on a cushion ring always lets go (AE#1267)", .serialized, .timeLimit(.minutes(3)))
struct Issue1267CushionRingHoldTests {

    // MARK: - The resume target fits the ring

    @Test("a resume target deeper than the ring is capped below the ring's depth")
    func resumeTargetIsCappedByTheRing() {
        // The report: a 41.2 s arrival gap and a 6 s cushion on a 21 s ring asked for 43.2 s.
        let h = SoftwareLiveHoldback(deliveryUnitSeconds: 41.2, edgeCushionSeconds: 6)
        #expect(h.resumeCushionSeconds == 43.2)
        #expect(h.resumeCushionSeconds(retainingSeconds: 21) == 21 - SoftwareLiveHoldback.resumeSlackSeconds)
    }

    @Test("a resume target the ring holds is left alone")
    func resumeTargetInsideTheRingIsUnchanged() {
        let h = SoftwareLiveHoldback(deliveryUnitSeconds: 10.2, edgeCushionSeconds: 6)
        #expect(h.resumeCushionSeconds(retainingSeconds: 21) == h.resumeCushionSeconds)
        // No ring depth known yet (nothing retained), or no cushion at all: nothing to cap.
        #expect(h.resumeCushionSeconds(retainingSeconds: nil) == h.resumeCushionSeconds)
        #expect(SoftwareLiveHoldback.continuous.resumeCushionSeconds(retainingSeconds: 21) == nil)
    }

    @Test("a ring shallower than the slack never asks for a negative target")
    func tinyRingNeverGoesNegative() {
        let h = SoftwareLiveHoldback(deliveryUnitSeconds: 10, edgeCushionSeconds: nil)
        #expect(h.resumeCushionSeconds(retainingSeconds: 1) == 0)
    }

    @Test("an evicted cursor on a cushion ring lands the join lead behind the newest media, inside the ring")
    func evictionRecoveryLandsInsideTheRing() {
        // 10 s segments, 6 s cushion, 21 s ring: the 16 s join lead fits, 5 s clear of the pivot.
        #expect(SoftwareLiveHoldback(deliveryUnitSeconds: 10, edgeCushionSeconds: 6)
            .evictionRecoveryLeadSeconds(retainingSeconds: 21) == 16)
        // The report's 41.2 s gap asks a 45 s lead, which stops a continuous join lead short of the depth.
        #expect(SoftwareLiveHoldback(deliveryUnitSeconds: 41.2, edgeCushionSeconds: 6)
            .evictionRecoveryLeadSeconds(retainingSeconds: 21) == 21 - SoftwareLiveJoinPolicy.leadSeconds)
        #expect(SoftwareLiveHoldback.continuous.evictionRecoveryLeadSeconds(retainingSeconds: 2) == 0)
    }

    // MARK: - An evicted cursor on a cushion ring recovers

    /// Serves its bytes up to a limit the test raises, parks past it, and ends at the last byte.
    private final class ByteGatedReader: IOReader, @unchecked Sendable {
        private let data: Data
        private let condition = NSCondition()
        private var cursor = 0
        private var limit: Int
        private var closed = false

        init(data: Data, initialLimit: Int) {
            self.data = data
            self.limit = initialLimit
        }

        var discImageProbeEnabled: Bool { false }

        var servedAll: Bool { condition.withLock { cursor == data.count } }

        func release() { condition.withLock { limit = data.count; condition.broadcast() } }

        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            guard let buffer, size > 0 else { return 0 }
            condition.lock()
            defer { condition.unlock() }
            while !closed {
                let count = min(Int(size), 188 * 7, limit - cursor)
                if count > 0 {
                    data.copyBytes(to: buffer, from: cursor..<(cursor + count))
                    cursor += count
                    return Int32(count)
                }
                if cursor == data.count { return 0 }
                condition.wait(until: Date(timeIntervalSinceNow: 0.05))
            }
            return -1
        }

        func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
        func close() { condition.withLock { closed = true; condition.broadcast() } }
        func cancel() { close() }
        func makeIndependentReader() -> IOReader? { nil }
    }

    @Test("a cursor the cushion ring evicted under a pause moves onto the ring and plays on")
    @MainActor
    func evictedCursorOnCushionRingRecovers() async throws {
        // Arrange - the 32 s fixture, a third of it in hand, on a 17 s cushion ring.
        let data = try LongGOPTransportStreamFixture.data()
        let reader = ByteGatedReader(data: data, initialLimit: data.count / 3)
        let engine = try AetherEngine()
        defer { engine.stop() }
        // The 32 s fixture has to overrun the ring, so the ring stays as shallow as before burst joins.
        engine.cushionRingCoversBurstsForTesting = false
        var options = LoadOptions(isLive: true, autoplay: false, preferredDecodePath: .software)
        options.liveEdgeCushionSeconds = 2
        try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
        let host = try #require(engine.softwareHost)
        #expect(host.liveDVRBytes != nil)

        engine.play()
        try await waitFor { engine.currentTime > 1 }
        engine.pause()

        // Act - the rest of the source lands under the pause, deeper than the ring, which evicts the
        // paused cursor; then playback resumes.
        reader.release()
        try await waitFor { reader.servedAll }
        try await waitFor { (host.dvrRingFirstSeqForTesting ?? 0) > host.feedCursorForTesting }
        engine.play()

        // Assert - the feeder moves onto the retained media and plays through it. Before the fix the cursor
        // stayed behind the ring for good (the clock runs on without it, so the position proves nothing),
        // and the suite's time limit reports the wait.
        try await waitFor {
            engine.state == .ended
                || host.feedCursorForTesting >= (host.dvrRingFirstSeqForTesting ?? Int.max / 2) + 50
        }
        #expect(engine.errorInfo == nil)
    }
}
