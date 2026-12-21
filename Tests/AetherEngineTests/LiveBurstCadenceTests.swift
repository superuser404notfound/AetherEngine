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

    @Test("a silence longer than any burst rhythm is an outage and closes no gap")
    func outageIsNoUnit() {
        var meter = LiveBurstCadenceMeter()
        meter.observe(pts: 0, at: 0)
        #expect(meter.observe(pts: 1, at: 1 + LiveBurstCadenceMeter.maximumGapSeconds) == nil)
        #expect(meter.deliveryUnitSeconds == nil)
        #expect(meter.steadySeconds(at: 1 + LiveBurstCadenceMeter.maximumGapSeconds) == 0,
                "the outage is no steady delivery either")
    }

    @Test("the unit follows the recent gaps, so one long hiccup ages out")
    func hiccupAgesOut() {
        var meter = LiveBurstCadenceMeter()
        var now = 0.0, pts = 0.0
        meter.observe(pts: pts, at: now)
        now += 25; pts += 1
        meter.observe(pts: pts, at: now)
        #expect(meter.deliveryUnitSeconds == 25)
        #expect(!meter.hasRepeatedGap, "one gap is not a rhythm to remember")
        for _ in 0..<LiveBurstCadenceMeter.windowSize {
            now += 3; pts += 3
            meter.observe(pts: pts, at: now)
        }
        #expect(meter.deliveryUnitSeconds == 3)
        #expect(meter.hasRepeatedGap)
    }

    @Test("a step back in source time starts the meter over instead of stopping it")
    func discontinuityRestarts() {
        var meter = LiveBurstCadenceMeter()
        meter.observe(pts: 5_000, at: 0)
        // The encoder restarts: source time drops by hours, then bursts every 10 s.
        #expect(meter.observe(pts: 0, at: 1) == nil)
        #expect(meter.observe(pts: 10, at: 11) == 10)
    }

    @Test("a connect backlog landing faster than real time is no steady delivery")
    func landingBacklogProvesNothing() {
        var meter = LiveBurstCadenceMeter()
        // 49 s of backlog over 14 s of a slow link, a packet every half second: no 2 s gap, but 3.5x.
        for i in 0...28 { meter.observe(pts: Double(i) * 1.75, at: Double(i) * 0.5) }
        #expect(meter.steadySeconds(at: 14) < LiveBurstCadenceMeter.continuousProofSeconds)
        // Then real time: the proof counts from where the backlog ended.
        for i in 1...26 { meter.observe(pts: 49 + Double(i) * 0.5, at: 14 + Double(i) * 0.5) }
        #expect(meter.steadySeconds(at: 27) >= LiveBurstCadenceMeter.continuousProofSeconds)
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

    @Test("a source that stopped flowing once its burst landed starts at the burst lead, with no wait added")
    func silentSourceStartsDeep() throws {
        let (policy, decision, at) = settledPolicy { p, newest, now in
            p.observe(firstPts: 0, newestPts: newest, at: now, burstLeadSeconds: 16)
        }
        #expect(decision == .place(targetPts: 24))
        #expect(policy.detectedBursts)
        // The same moment the join decides without a burst lead (the test below).
        #expect(at < 1)
    }

    @Test("a source that keeps flowing once its burst landed starts at the continuous lead")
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

    @Test("a key is the origin and folder, hashed, and only HTTP(S) has one")
    func originKeys() throws {
        func key(_ string: String) throws -> String? { LiveSourceCadenceMemory.originKey(for: try #require(URL(string: string))) }
        // One Xtream account: every channel shares a verdict, whatever the case of the host.
        #expect(try key("http://Panel.example:8080/live/a/b/1.ts") == key("http://panel.example:8080/live/a/b/2.ts"))
        #expect(try key("https://panel.example/x/1") == key("https://panel.example:443/x/2"))
        // Another account, another port, another Live TV stream: each on its own.
        #expect(try key("http://panel.example:8080/live/a/b/1.ts") != key("http://panel.example:8080/live/c/d/1.ts"))
        #expect(try key("http://panel.example:8080/live/a/b/1.ts") != key("http://panel.example:8081/live/a/b/1.ts"))
        #expect(try key("http://jf:8096/LiveTv/LiveStreamFiles/s1/stream.ts") != key("http://jf:8096/LiveTv/LiveStreamFiles/s2/stream.ts"))
        // No credentials in the key.
        #expect(try key("http://panel.example:8080/live/user/secret/1.ts")?.contains("secret") == false)
        #expect(LiveSourceCadenceMemory.originKey(for: URL(fileURLWithPath: "/tmp/a.ts")) == nil)
    }

    @Test("the memory survives a relaunch through its file")
    func memoryPersists() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("burst-memory-\(ProcessInfo.processInfo.globallyUniqueString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("live-source-cadence.json")
        let first = LiveSourceCadenceMemory(fileURL: file)
        first.record(.bursts(9.8), for: "http://panel:80")
        first.record(.continuous, for: "http://tuner:5004")
        first.flushForTesting()
        let relaunched = LiveSourceCadenceMemory(fileURL: file)
        #expect(relaunched.verdict(for: "http://panel:80") == .bursts(9.8))
        #expect(relaunched.verdict(for: "http://tuner:5004") == .continuous)
        // A file that does not decode is an empty memory, not a failure.
        try Data("x".utf8).write(to: file)
        #expect(LiveSourceCadenceMemory(fileURL: file).verdict(for: "http://panel:80") == nil)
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

    // MARK: - The loopback

    @Test("a bursting source on the loopback is served a HOLD-BACK that covers a burst and a reload")
    func loopbackBurstHoldBack() {
        #expect(LiveEdgePolicy.burstHoldBackSeconds(unitSeconds: 10, targetDuration: 3) == 16)
        // A long TARGETDURATION makes the reload term the larger one.
        #expect(LiveEdgePolicy.burstHoldBackSeconds(unitSeconds: 10, targetDuration: 6) == 18)
        #expect(LiveEdgePolicy.burstHoldBackSeconds(unitSeconds: 60, targetDuration: 3)
                == LiveEdgePolicy.maximumEdgeCushionSeconds)
    }

    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 1_000
        var now: TimeInterval { lock.withLock { seconds } }
        func set(_ value: TimeInterval) { lock.withLock { seconds = value } }
    }

    private final class ServeResult: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool?
        var value: Bool? { lock.withLock { stored } }
        func store(_ value: Bool) { lock.withLock { stored = value } }
    }

    /// A loopback join with a 2.5 s cushion (which leaves the connect-backlog hold unarmed) on 2 s
    /// segments, TARGETDURATION 3, and the cutter's read head on a manual clock. An 18 s backlog lands
    /// in 50 ms; `flowing` keeps reading at 1x after it, otherwise the source goes quiet. Returns the
    /// provider once the first manifest has gone out.
    @MainActor
    private func loopbackFirstServe(origin: String?, flowing: Bool) async throws -> VideoSegmentProvider {
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        let provider = VideoSegmentProvider(
            cache: cache, segments: [],
            codecsString: "avc1.640028,mp4a.40.2", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 25,
            hdcpLevel: nil, sourceBitrate: 5_000_000, isLive: true,
            liveWindowSizing: LiveWindowSizing(targetSegmentDurationSeconds: HLSVideoEngine.liveCutTargetSeconds(for: .fastZap),
                                               dvrWindowSeconds: nil, edgeCushionSeconds: 2.5),
            allowsBoundedDegradedStart: true,
            firstServeLatchCoversEngineCut: true)
        let clock = ManualClock()
        provider.setReadHeadClockForTesting { clock.now }
        #expect(!provider.armConnectBacklogHold(), "a cushion leaves the hold itself unarmed")
        provider.armBurstJoin(origin: origin, probes: true)
        let result = ServeResult()
        Thread.detachNewThread { result.store(provider.waitForFirstLiveSegment(timeout: 86_400)) }
        try await waitFor { provider.parkedWaiterCount > 0 }
        func read(_ pts: Double, at: TimeInterval) { clock.set(at); provider.noteLiveReadHead(ptsSeconds: pts) }
        read(0.1, at: 1_000.00)
        read(18.1, at: 1_000.05)
        for index in 0...8 { provider.appendLiveSegment(index: index, startSeconds: Double(index) * 2, durationSeconds: 2) }
        // Past the 0.25 s calm window: quiet, or 1x.
        if flowing {
            read(18.2, at: 1_000.15); read(18.3, at: 1_000.25); read(18.4, at: 1_000.35)
        } else {
            clock.set(1_000.35)
        }
        try await waitFor { result.value != nil }
        #expect(result.value == true)
        provider.cancelWaiters()
        cache.close()
        return provider
    }

    @Test("a loopback source that stops flowing once its backlog landed is served the burst HOLD-BACK")
    @MainActor
    func loopbackQuietSourceGetsBurstHoldBack() async throws {
        let provider = try await loopbackFirstServe(origin: nil, flowing: false)
        #expect(provider.burstHoldbackSeconds == 16)
        #expect(provider.liveEdgeCushionSeconds == 16)
    }

    @Test("a loopback source that keeps flowing keeps the holdback it had")
    @MainActor
    func loopbackFlowingSourceKeepsItsHoldBack() async throws {
        let provider = try await loopbackFirstServe(origin: nil, flowing: true)
        #expect(provider.burstHoldbackSeconds == nil)
        #expect(provider.liveEdgeCushionSeconds == 2.5)
    }

    @Test("a loopback origin remembered as bursting is served its unit's HOLD-BACK even while it flows")
    @MainActor
    func loopbackRememberedOrigin() async throws {
        let origin = "http://burst-\(UUID().uuidString.lowercased()):80"
        LiveSourceCadenceMemory.shared.record(.bursts(12), for: origin)
        let provider = try await loopbackFirstServe(origin: origin, flowing: true)
        #expect(provider.burstHoldbackSeconds == LiveEdgePolicy.burstHoldBackSeconds(unitSeconds: 12, targetDuration: 3))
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

        // Act - after a quiet stretch past the 2 s a gap needs, the rest lands at once: a gap is measured
        // and replaces the assumption.
        try await Task.sleep(for: .seconds(2.5))
        reader.release()
        try await waitFor { (host.observedBurstUnitSeconds ?? 10) != 10 }
        let unit = try #require(host.observedBurstUnitSeconds)
        #expect(unit >= LiveBurstCadenceMeter.minimumGapSeconds)
        #expect(engine.errorInfo == nil)
    }
}
