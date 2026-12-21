import Foundation
import Testing
@testable import AetherEngine

/// A raw MPEG-TS live stream that arrives in bursts gets a holdback sized from those bursts.
///
/// Reported on Discord against 7.83.1: an IPTV panel sent 49 s at connect, then about 10 s of media
/// every 10 s. The software host treated the stream as continuous, joined 4 s behind the newest media,
/// ran dry before every burst, and the catch-up after each rebuffer moved the picture back to 4 s. Three
/// stalls in 40 s, on a channel KSPlayer played 22 to 27 s behind without one.
@Suite("A bursting raw live source sizes its own holdback", .serialized, .timeLimit(.minutes(3)))
struct LiveBurstCadenceTests {

    // MARK: - The meter

    @Test("a source that advances every second shows no unit")
    func continuousSourceHasNoUnit() {
        var meter = LiveBurstCadenceMeter()
        for i in 0..<30 { meter.observe(pts: Double(i), at: Double(i) * 0.9) }
        #expect(meter.deliveryUnitSeconds == nil)
    }

    @Test("10 s bursts report a 10 s unit")
    func burstsReportTheirGap() {
        var meter = LiveBurstCadenceMeter()
        // The connect burst: 49 s of media inside half a second.
        for i in 0..<50 { meter.observe(pts: Double(i), at: Double(i) * 0.01) }
        #expect(meter.deliveryUnitSeconds == nil)
        // Then 10 s of media every 10 s, each landing within 0.2 s.
        var pts = 50.0
        for burst in 1...3 {
            let landed = 0.49 + Double(burst) * 10
            for k in 0..<10 { meter.observe(pts: pts, at: landed + Double(k) * 0.02); pts += 1 }
        }
        // The longest gap is the first: from the connect burst's last packet (0.49 s) to 10.49 s.
        let unit = try? #require(meter.deliveryUnitSeconds)
        #expect(unit.map { abs($0 - 10) < 0.001 } == true)
    }

    @Test("a packet that does not move the newest media forward closes no gap")
    func nonAdvancingPacketsAreIgnored() {
        var meter = LiveBurstCadenceMeter()
        meter.observe(pts: 10, at: 0)
        #expect(meter.observe(pts: 9.5, at: 5) == nil)
        #expect(meter.observe(pts: 10, at: 6) == nil)
        #expect(meter.observe(pts: 10.1, at: 7) == 7)
    }

    @Test("a wait the engine put on the reader is not the source's gap")
    func interruptDropsTheOpenInterval() {
        var meter = LiveBurstCadenceMeter()
        meter.observe(pts: 0, at: 0)
        meter.interrupt()
        #expect(meter.observe(pts: 1, at: 8) == nil)
        #expect(meter.deliveryUnitSeconds == nil)
        #expect(meter.observe(pts: 2, at: 11) == 3)
    }

    @Test("the unit follows the recent gaps, so one outage ages out")
    func outageAgesOut() {
        var meter = LiveBurstCadenceMeter()
        var now = 0.0, pts = 0.0
        meter.observe(pts: pts, at: now)
        now += 30; pts += 1
        meter.observe(pts: pts, at: now)
        #expect(meter.deliveryUnitSeconds == 30)
        for _ in 0..<LiveBurstCadenceMeter.windowSize {
            now += 3; pts += 3
            meter.observe(pts: pts, at: now)
        }
        #expect(meter.deliveryUnitSeconds == 3)
    }

    // MARK: - What the unit changes

    @Test("10 s bursts hold 16 s behind, resume at 12 s and only catch up past 28 s")
    func holdbackOnTenSecondBursts() {
        let h = SoftwareLiveHoldback(deliveryUnitSeconds: 10, edgeCushionSeconds: 2.5)
        #expect(h.joinLeadSeconds == 16)
        #expect(h.resumeCushionSeconds == 12)
        #expect(h.resumeCatchUpSpanSeconds == 28)
    }

    @Test("a cushion-only ring grows to hold the burst holdback, a continuous one keeps cushion plus margin")
    func cushionRingWindow() {
        let margin = LiveWindowSizing.edgeCushionWindowMarginSeconds
        #expect(SoftwareLiveHoldback(deliveryUnitSeconds: nil, edgeCushionSeconds: 2.5)
            .cushionRingWindowSeconds(cushion: 2.5) == 2.5 + margin)
        #expect(SoftwareLiveHoldback(deliveryUnitSeconds: 10, edgeCushionSeconds: 2.5)
            .cushionRingWindowSeconds(cushion: 2.5) == 16 + 10 + margin)
        // A 30 s cushion is the join lead itself, and the unit comes on top of it.
        #expect(SoftwareLiveHoldback(deliveryUnitSeconds: 2, edgeCushionSeconds: 30)
            .cushionRingWindowSeconds(cushion: 30) == 30 + 2 + margin)
    }

    @Test("a ring only ever deepens")
    func ringDeepensOnly() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burst-ring-\(ProcessInfo.processInfo.globallyUniqueString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ring = try PacketRingBuffer(windowSeconds: 5, scratch: dir)
        defer { ring.close() }
        try ring.append(pts: 0, isKeyframe: true, isVideo: true, bytes: Data([0]))
        ring.deepen(toWindowSeconds: 3)
        ring.deepen(toWindowSeconds: .nan)
        #expect(ring.retainedWindowSeconds == 5)
        ring.deepen(toWindowSeconds: 12)
        #expect(ring.retainedWindowSeconds == 12)
        // The deeper window keeps what the old one would have dropped.
        for i in 1...10 { try ring.append(pts: Double(i), isKeyframe: i % 2 == 0, isVideo: true, bytes: Data([UInt8(i)])) }
        #expect(ring.oldestPts == 0)
    }

    @Test("a unit taken on trust holds until a gap is measured, and 12 s of steady delivery proves continuous")
    func assumedUnitAndContinuousProof() {
        var meter = LiveBurstCadenceMeter()
        meter.assume(unitSeconds: 10)
        #expect(meter.deliveryUnitSeconds == 10)
        meter.observe(pts: 0, at: 0)
        for i in 1...12 { meter.observe(pts: Double(i), at: Double(i)) }
        #expect(!meter.hasMeasuredGap)
        #expect(meter.steadySeconds(at: 12) >= LiveBurstCadenceMeter.continuousProofSeconds)
        meter.observe(pts: 13, at: 16)
        #expect(meter.deliveryUnitSeconds == 4)
        #expect(meter.steadySeconds(at: 16) == 0)
    }

    // MARK: - The join

    /// Lands a 40 s connect burst inside 0.2 s and lets the policy settle on it.
    private func settledPolicy(_ observe: (inout SoftwareLiveJoinPolicy, Double, Double) -> SoftwareLiveJoinPolicy.Decision?)
        -> (SoftwareLiveJoinPolicy, SoftwareLiveJoinPolicy.Decision?, Double) {
        var policy = SoftwareLiveJoinPolicy()
        var now = 0.0
        var decision: SoftwareLiveJoinPolicy.Decision?
        for step in 0...4 { decision = observe(&policy, Double(step) * 10, now); now += 0.05 }
        while decision == nil, now < 10 {
            decision = observe(&policy, 40, now)
            now += 0.05
        }
        return (policy, decision, now)
    }

    @Test("a source silent for 2 s after its burst starts at the burst lead")
    func silentSourceStartsDeep() throws {
        let (policy, decision, at) = settledPolicy { p, newest, now in
            p.observe(firstPts: 0, newestPts: newest, at: now, burstLeadSeconds: 16)
        }
        #expect(decision == .place(targetPts: 24))
        #expect(policy.detectedBursts)
        #expect(at >= 0.2 + SoftwareLiveJoinPolicy.burstSilenceSeconds)
    }

    @Test("a source that keeps advancing after its burst starts at the continuous lead on the next poll")
    func flowingSourceStartsAtOnce() {
        var policy = SoftwareLiveJoinPolicy()
        var now = 0.0, newest = 0.0
        var decision: SoftwareLiveJoinPolicy.Decision?
        for _ in 0...4 { newest += 10; decision = policy.observe(firstPts: 0, newestPts: newest, at: now, burstLeadSeconds: 16); now += 0.05 }
        while decision == nil, now < 5 {
            newest += 0.05
            decision = policy.observe(firstPts: 0, newestPts: newest, at: now, burstLeadSeconds: 16)
            now += 0.05
        }
        #expect(decision.map { if case .place(let t) = $0 { return abs(t - (newest - 4)) < 0.001 } else { return false } } == true)
        #expect(!policy.detectedBursts)
        #expect(now < 1)
    }

    @Test("without a burst lead the join decides as it always did")
    func noProbeKeepsTheOldRule() {
        let (policy, decision, at) = settledPolicy { p, newest, now in
            p.observe(firstPts: 0, newestPts: newest, at: now)
        }
        #expect(decision == .place(targetPts: 36))
        #expect(!policy.detectedBursts)
        #expect(at < 1)
    }

    // MARK: - The memory

    @Test("an origin is scheme, host and port, and only HTTP(S) has one")
    func originKeys() throws {
        #expect(LiveSourceCadenceMemory.originKey(for: try #require(URL(string: "http://Panel.example:8080/live/a/b/1.ts")))
                == "http://panel.example:8080")
        #expect(LiveSourceCadenceMemory.originKey(for: try #require(URL(string: "https://panel.example/x")))
                == "https://panel.example:443")
        #expect(LiveSourceCadenceMemory.originKey(for: URL(fileURLWithPath: "/tmp/a.ts")) == nil)
    }

    @Test("the memory keeps the newest verdict per origin and drops the least recently recorded")
    func memoryIsBounded() {
        let memory = LiveSourceCadenceMemory()
        memory.record(.bursts(10), for: "http://a:80")
        memory.record(.continuous, for: "http://a:80")
        #expect(memory.verdict(for: "http://a:80") == .continuous)
        for i in 0..<LiveSourceCadenceMemory.capacity { memory.record(.bursts(Double(i + 1)), for: "http://b\(i):80") }
        #expect(memory.verdict(for: "http://a:80") == nil)
        #expect(memory.verdict(for: "http://b0:80") == .bursts(1))
        #expect(memory.verdict(for: nil) == nil)
    }

    // MARK: - On a session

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

    @Test("a raw TS source silent after its connect burst joins at the burst holdback, then measures its unit")
    @MainActor
    func silentSourceJoinsDeepThenMeasures() async throws {
        // Arrange - a third of the 32 s fixture at connect (about 10 s), on a 2 s cushion ring.
        let data = try LongGOPTransportStreamFixture.data()
        let reader = ByteGatedReader(data: data, initialLimit: data.count / 3)
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(isLive: true, autoplay: false, preferredDecodePath: .software)
        options.liveEdgeCushionSeconds = 2
        try await engine.load(source: .custom(reader, formatHint: "mpegts"), options: options)
        let host = try #require(engine.softwareHost)
        try await waitFor { host.dvrRingWindowSecondsForTesting != nil }
        // The ring starts deep enough for a burst join, before the join knows.
        #expect(host.dvrRingWindowSecondsForTesting == SoftwareLiveHoldback.initialCushionRingWindowSeconds(cushion: 2))
        #expect(host.observedBurstUnitSeconds == nil)

        // Act - the source stays silent after its connect burst.
        engine.play()
        try await waitFor { host.observedBurstUnitSeconds != nil }

        // Assert - the join took the assumed unit, with no gap measured yet.
        #expect(host.observedBurstUnitSeconds == SoftwareLiveHoldback.assumedBurstUnitSeconds)
        #expect(host.liveHoldback.joinLeadSeconds == 16)

        // Act - the rest lands at once: a gap is measured and replaces the assumption.
        reader.release()
        try await waitFor { (host.observedBurstUnitSeconds ?? 10) != 10 }
        let unit = try #require(host.observedBurstUnitSeconds)
        #expect(unit >= LiveBurstCadenceMeter.minimumGapSeconds)
        #expect(engine.errorInfo == nil)
    }
}
