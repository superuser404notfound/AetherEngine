import Foundation
import CoreMedia
import Testing
@testable import AetherEngine

/// A live join on a source that answers its connect with a backlog: the first manifest waits for the
/// backlog to land, and the mount seek waits for the first playlist the item loads, which decides
/// whether AVPlayer places the item itself.
///
/// The fixture shape is the reproduction's: the production `.fastZap` cut target with 2 s GOPs, so
/// 2 s segments and TARGETDURATION 3, a 9 s holdback, and an 18 s backlog that lands in a few tens of
/// milliseconds. The read head runs on a manual clock, so each case steps the hold and reads the
/// decision the gate made instead of timing it.
@Suite(.timeLimit(.minutes(3)), .offCooperativePool)
struct LiveJoinConnectBacklogTests {
    /// A parked waiter ends on a serve or `cancelWaiters()`, never on its own deadline.
    private static let parkedWaiterTimeout: TimeInterval = 86_400

    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var seconds: TimeInterval = 1_000
        private var reading: (thread: pthread_t, at: TimeInterval)?

        var now: TimeInterval {
            lock.lock(); defer { lock.unlock() }
            if let reading, pthread_equal(reading.thread, pthread_self()) != 0 { return reading.at }
            return seconds
        }
        func set(_ value: TimeInterval) { lock.lock(); seconds = value; lock.unlock() }

        /// Runs `note` with the clock at `value` for its own thread, and only then for everyone. A gate
        /// that looks in between never sees the new time without the reading that belongs to it, which
        /// would read as a slower source.
        func set(_ value: TimeInterval, noting note: () -> Void) {
            lock.lock(); reading = (pthread_self(), value); lock.unlock()
            note()
            lock.lock(); reading = nil; seconds = value; lock.unlock()
        }
    }

    private final class WaitResult: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Bool?
        var value: Bool? { lock.lock(); defer { lock.unlock() }; return stored }
        func store(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
    }

    /// A hold looked again without waiting in between.
    private struct SpinningHold: Error, CustomStringConvertible {
        let waits: Int, shortestSeconds: TimeInterval?
        var description: String {
            "the hold waited \(waits) times, the shortest \(shortestSeconds ?? -1) s, between looks"
        }
    }

    private struct Session {
        let provider: VideoSegmentProvider
        let cache: SegmentCache
        let clock = ManualClock()
        let result = WaitResult()

        /// The cutter reads `pts` at clock `at`.
        func read(_ pts: Double, at: TimeInterval) {
            clock.set(at) { provider.noteLiveReadHead(ptsSeconds: pts) }
        }

        /// Segment `index` of the 2 s cadence finalizes.
        func cut(_ index: Int) {
            provider.appendLiveSegment(index: index, startSeconds: Double(index) * 2, durationSeconds: 2)
        }

        /// The next segment finalizes with `duration`, right after the last one.
        func cut(duration: Double) {
            let next = provider.liveContinuationPoint()
            provider.appendLiveSegment(index: next.nextIndex, startSeconds: next.outputEndSeconds,
                                       durationSeconds: duration)
        }

        func park(_ into: WaitResult? = nil) async throws {
            let provider = provider, result = into ?? result
            let parked = provider.parkedWaiterCount
            Thread.detachNewThread {
                result.store(provider.waitForFirstLiveSegment(timeout: LiveJoinConnectBacklogTests.parkedWaiterTimeout))
            }
            try await waitFor { provider.parkedWaiterCount > parked || result.value != nil }
        }

        /// Until the gate has either served or decided to hold.
        func awaitDecision() async throws {
            try await waitFor { result.value != nil || provider.firstServeHeldForConnectBacklog }
        }

        /// Until the gate has served, or has judged what it was last given and still holds: two more
        /// looks, since the first may have begun before that. A gate that waits has asked for a wait
        /// between those two, so none means it spins.
        func awaitLook() async throws {
            // In this order, so that a wait after the first of the two looks is never in `waited`.
            let waited = provider.connectBacklogLookWaits.count
            let checked = provider.connectBacklogHoldCheckCount
            try await waitFor { result.value != nil || provider.connectBacklogHoldCheckCount > checked + 1 }
            guard result.value == nil, provider.connectBacklogLookWaits.count == waited else { return }
            try await failSpinningHold(waits: 0, shortestSeconds: nil)
        }

        /// Fails a test whose hold spins. A spinning gate keeps its lock, so the next cut and the cleanup
        /// would wait on it for good, and no time limit ends that. Past the bound the hold ends and the
        /// gate serves, which lets the test finish.
        func failSpinningHold(waits: Int, shortestSeconds: TimeInterval?) async throws {
            clock.set(clock.now + LiveEdgePolicy.connectBacklogMaximumHoldSeconds + 1)
            try await waitFor { result.value != nil }
            throw SpinningHold(waits: waits, shortestSeconds: shortestSeconds)
        }

        /// What the engine does next: it asks for the placement, the item attaches, and AVPlayer loads
        /// the item's first playlist. Returns where that playlist leaves AVPlayer.
        func loadFirstPlaylist() -> FirstLiveWindowPlacement? {
            provider.requestFirstLiveWindowPlacement { _ in }
            provider.armLiveItemAxisStatement()
            write(build())
            return provider.firstLiveWindowPlacement
        }

        /// A video media playlist response as the server builds it.
        func build() -> FirstLiveWindowCandidate? {
            HLSLocalServer.buildMediaPlaylistResponse(provider: provider).firstLiveWindow
        }

        /// The server wrote that response whole: it publishes what the response listed.
        func write(_ response: FirstLiveWindowCandidate?) {
            if let response { provider.publishFirstLiveWindow(response) }
        }

        func close() {
            provider.cancelWaiters()
            cache.close()
        }
    }

    private func session(fastZap: Bool = true, cushion: Double? = nil, ingest: Bool = false,
                         armed: Bool = true, dvr: Double = 1800, grace: TimeInterval? = nil,
                         cutTarget: Double = HLSVideoEngine.liveCutTargetSeconds(for: .fastZap)) -> Session {
        let cache = SegmentCache(forwardWindow: 10, backwardWindow: 10)
        let provider = VideoSegmentProvider(
            cache: cache, segments: [],
            codecsString: "avc1.640028,mp4a.40.2", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 25,
            hdcpLevel: nil, sourceBitrate: 5_000_000, isLive: true,
            liveWindowSizing: LiveWindowSizing(targetSegmentDurationSeconds: cutTarget, dvrWindowSeconds: dvr,
                                               edgeCushionSeconds: cushion),
            allowsBoundedDegradedStart: fastZap,
            startupGraceSeconds: grace,
            firstServeLatchCoversEngineCut: true,
            liveCadencePolicy: ingest
                ? LiveCadencePolicy(observe: { 0.1 }, cutTargetSeconds: 2, clock: { 0 }) : nil)
        let session = Session(provider: provider, cache: cache)
        provider.setReadHeadClockForTesting { [clock = session.clock] in clock.now }
        if armed { provider.armConnectBacklogHold() }
        return session
    }

    /// The cutter reads an 18 s backlog in 50 ms: segments 0 and 1 finalize first, which is all a
    /// bounded start needs.
    private func burstFirstTwoSegments(_ s: Session) {
        s.read(0.1, at: 1_000.00)
        s.read(4.1, at: 1_000.01)
        s.cut(0); s.cut(1)
    }

    private func landRestOfBurst(_ s: Session) {
        s.read(18.1, at: 1_000.05)
        for index in 2...8 { s.cut(index) }
    }

    /// A source read at 1x up to `pts`: half a second of readings, so the rate reads calm and nothing
    /// is held. (The read head keeps one second of readings, so they have to be recent.)
    private func readInRealTime(_ s: Session, through pts: Double) {
        s.read(pts - 0.5, at: 1_000 + pts - 0.5)
        s.read(pts, at: 1_000 + pts)
    }

    /// The read times of `land`: every 50 ms from the first read through `end`, and `extra`.
    private func every50ms(through end: TimeInterval, and extra: TimeInterval? = nil) -> [TimeInterval] {
        let steps = (0...Int((end / 0.05).rounded())).map { Double($0) * 0.05 }
        return (steps + [extra].compactMap { $0 }).sorted()
    }

    /// Feeds a parked gate a source that has read `pts(t)` seconds of media `t` seconds after its first
    /// read, at each of `times`. The segments of `durations` finalize as the reads pass their ends, and
    /// from the second one on the gate judges every step before the next. Returns the time of the step
    /// it served at, nil if it still holds after the last one.
    ///
    /// The gate can look at any moment of a step, so the order matters. The clock moves with the read, and
    /// the second segment, which admits the window, comes after both: the hold starts at that step's
    /// time. Later segments come before the read. A look in between then sees at most too much media for
    /// its time, never too little, and only the look after the step ends a hold.
    private func land(_ s: Session, segments durations: [Double], at times: [TimeInterval],
                      pts: (TimeInterval) -> Double) async throws -> TimeInterval? {
        var cut = 0, finalized = 0.0
        func passed(at time: TimeInterval) -> [Double] {
            let first = cut
            while cut < durations.count, pts(time) + 1e-9 >= finalized + durations[cut] {
                finalized += durations[cut]; cut += 1
            }
            return Array(durations[first..<cut])
        }
        for time in times {
            if cut >= 2 {
                for duration in passed(at: time) { s.cut(duration: duration) }
                s.read(pts(time), at: 1_000 + time)
                try await s.awaitLook()
            } else {
                s.read(pts(time), at: 1_000 + time)
                // On a thread of their own: the gate can see the second segment before its append has the
                // gate's lock, and one that spins from there on would keep that append waiting.
                let passed = passed(at: time), landed = WaitResult()
                Thread.detachNewThread {
                    for duration in passed { s.cut(duration: duration) }
                    landed.store(true)
                }
                if cut >= 2 {
                    try await s.awaitDecision()
                    try await s.awaitLook()
                }
                try await waitFor { landed.value != nil }
            }
            if s.result.value != nil { return time }
        }
        return nil
    }

    /// Ends a hold on the manual clock, past its bound, and waits for the serve.
    private func endHold(_ s: Session) async throws {
        s.clock.set(1_010 + LiveEdgePolicy.connectBacklogMaximumHoldSeconds)
        try await waitFor { s.result.value != nil }
    }

    // MARK: - The gate

    @Test("A first manifest waits while a connect backlog is still landing, and its playlist then holds it")
    func holdsWhileTheBacklogLands() async throws {
        let s = session()
        defer { s.close() }
        try await s.park()
        burstFirstTwoSegments(s)
        try await s.awaitDecision()
        #expect(s.result.value == nil, "two segments of an 18 s backlog are not the window to join")
        #expect(s.provider.firstServeHeldForConnectBacklog)
        // The hold looks again every 50 ms: between two looks it waits on the gate's condition, which
        // records each budget asked of it. The manual clock stands still, so every budget is exactly the
        // poll interval, however the test thread is scheduled. Spinning instead would starve the
        // cutter's appends of the lock, and the read head would go quiet for that reason, not because
        // the backlog landed. Every look after the first waits before the next, so six looks mean at
        // least four waits, and a gate that waits reaches two waits first.
        try await waitFor {
            s.provider.connectBacklogLookWaits.count >= 2 || s.provider.connectBacklogHoldCheckCount >= 6
        }
        let looks = s.provider.connectBacklogLookWaits
        if looks.count < 2 || looks.shortestSeconds != VideoSegmentProvider.graceReadHeadPollSeconds {
            try await s.failSpinningHold(waits: looks.count, shortestSeconds: looks.shortestSeconds)
        }

        landRestOfBurst(s)
        // Real time from here on: 0.3 s of reading at 1x is past the 0.25 s calm window, so the rate
        // reads calm and the gate serves (over 0.5 s it would still see the burst).
        s.read(18.4, at: 1_000.35)
        // Two more looks after the read mean the gate has judged it. Waiting for a serve alone would
        // leave a hold that never ends on the frozen clock to the time limit.
        let checked = s.provider.connectBacklogHoldCheckCount
        try await waitFor { s.result.value != nil || s.provider.connectBacklogHoldCheckCount > checked + 1 }
        #expect(s.result.value == true)
        #expect(s.provider.firstServeEndedConnectBacklogHold)
        let placement = try #require(s.loadFirstPlaylist())
        #expect(placement.entryCount == 9)
        #expect(placement.holdBackMilliseconds == 9_000)
        #expect(placement.joinsPastHead, "AVPlayer joins this playlist a holdback behind its end, past the head")
    }

    @Test("A source that sends in real time is served at its second segment, as before")
    func realtimeSourceIsNotHeld() async throws {
        let s = session()
        defer { s.close() }
        try await s.park()
        // 1x from the first read: by the second segment the read head has a reading half a second old.
        for step in 0...41 {
            s.read(Double(step) * 0.1, at: 1_000 + Double(step) * 0.1)
            if step == 21 { s.cut(0) }
        }
        s.cut(1)
        try await s.awaitDecision()
        #expect(s.result.value == true)
        #expect(!s.provider.firstServeHeldForConnectBacklog)
        let placement = try #require(s.loadFirstPlaylist())
        #expect(!placement.joinsPastHead, "two segments under a 9 s holdback: the head is the cushioned edge")
    }

    @Test("A backlog that lands too slowly to move the start is served at once, as without the hold")
    func slowBacklogIsNotHeld() async throws {
        // A link at 2.5x real time: by the bound one more segment can finalize, 4 s past the head, short
        // of the 9 s holdback, so AVPlayer would start at the same head either way, only later.
        let slow = session()
        defer { slow.close() }
        try await slow.park()
        for step in 0...16 {
            slow.read(Double(step) * 0.25, at: 1_000 + Double(step) * 0.1)
            if step == 8 { slow.cut(0) }
        }
        slow.cut(1)
        try await slow.awaitDecision()
        #expect(slow.result.value == true)
        #expect(!slow.provider.firstServeHeldForConnectBacklog)
        let placement = try #require(slow.loadFirstPlaylist())
        #expect(!placement.joinsPastHead)

        // At 20x the same window fills well within the bound, so the hold can move the start and holds.
        let fast = session()
        defer { fast.close() }
        try await fast.park()
        for step in 0...6 { fast.read(Double(step), at: 1_000 + Double(step) * 0.05) }
        fast.cut(0); fast.cut(1)
        try await fast.awaitDecision()
        #expect(fast.result.value == nil)
        #expect(fast.provider.firstServeHeldForConnectBacklog)
        // Past its bound the hold ends on the clock alone. Ending it here also frees the gate's lock for
        // the cleanup, should the hold ever look again without pausing.
        fast.clock.set(1_000.3 + LiveEdgePolicy.connectBacklogMaximumHoldSeconds + 1)
        try await waitFor { fast.result.value != nil }
        #expect(fast.result.value == true)
    }

    @Test("A backlog whose connection is still speeding up is waited for, though its first half second reads slow")
    func speedingUpBacklogIsHeld() async throws {
        // A real IPTV channel: two segments, 3.07 s, in 0.53 s (5.8x), then 24 s in by 1.7 s. Judged on
        // that first half second the bound buys 8.7 s, short of a 9 s holdback, and the session started
        // at the window's head, 14 s behind.
        let s = session()
        defer { s.close() }
        try await s.park()
        let slowEnd = 3.07 / 5.8
        let pts = { (time: TimeInterval) -> Double in
            if time <= slowEnd { return 5.8 * time }
            if time <= 1.7 { return 3.07 + (24 - 3.07) * (time - slowEnd) / (1.7 - slowEnd) }
            return 24 + (time - 1.7)
        }
        let served = try #require(try await land(s, segments: [1.07] + Array(repeating: 2, count: 11),
                                                 at: every50ms(through: 2.1, and: slowEnd), pts: pts))
        #expect(served > 1.7, "served after \(served) s: the backlog had not landed")
        let placement = try #require(s.loadFirstPlaylist())
        #expect(placement.holdBackMilliseconds == 9_000)
        #expect(placement.joinsPastHead, "AVPlayer starts a holdback behind the newest segment, past the head")
    }

    @Test("A real channel's backlog, with a short first segment and chunks 0.15 s apart, is waited for")
    func recordedBacklogIsHeld() async throws {
        // The cut times and segment lengths of an IPTV channel's log. Its first two segments read 8x,
        // and it started 5.5 s behind. The first read is taken at the moment the gate was entered.
        let durations = [0.801, 2.502, 1.535, 0.968, 2.102, 2.502, 2.903, 2.503, 2.502]
        let cutTimes = [0.25, 0.41, 0.55, 0.55, 0.56, 0.71, 0.72, 0.85, 0.86]
        let ends = durations.reduce(into: [Double]()) { $0.append(($0.last ?? 0) + $1) }
        let s = session()
        defer { s.close() }
        try await s.park()
        let served = try await land(s, segments: durations, at: [0] + Array(Set(cutTimes)).sorted()) { time in
            zip(cutTimes, ends).filter { $0.0 <= time }.last?.1 ?? 0
        }
        #expect(served == nil, "served after \(served ?? 0) s, while the backlog was landing")
        // The next chunk came 0.66 s later: the source reads calm before that, and the gate serves.
        s.clock.set(1_001.12)
        try await s.awaitLook()
        #expect(s.result.value == true)
        let placement = try #require(s.loadFirstPlaylist())
        #expect(placement.holdBackMilliseconds == 12_000)
        #expect(placement.joinsPastHead)
    }

    @Test("A steady link that is too slow is judged after a full second of reads, not before")
    func slowLinkIsJudgedAfterAFullSecond() async throws {
        // 3x on 1 s GOPs: the first two are in after 0.67 s. The bound buys two more than the second one
        // needs, 5 s past the head at most, short of the 6 s holdback.
        let s = session()
        defer { s.close() }
        try await s.park()
        let served = try await land(s, segments: Array(repeating: 1, count: 6),
                                    at: every50ms(through: 1.5, and: 2.0 / 3)) { 3 * $0 }
        #expect(served == 1.0)
        #expect(s.result.value == true)
        let placement = try #require(s.loadFirstPlaylist())
        #expect(!placement.joinsPastHead)
    }

    @Test("On uneven segments the slow-link check holds exactly for what the bound can reach")
    func slowLinkOnUnevenSegments() async throws {
        // The first two segments, 3.3 s, admit the window, and the bound is 1.5 s later. At `rate` x that
        // reads 3.3 + 1.5 x rate, of which the 0.8 s head and one open segment of up to 2.5 s do not
        // count. So 8x reaches the 12 s holdback. Counted at the 0.8 s segment, neither rate comes near.
        let segments = [0.8, 2.5, 1.5, 1.0, 2.1, 2.35, 2.5, 2.5]
        let above = session()
        defer { above.close() }
        try await above.park()
        let early = try await land(above, segments: segments, at: every50ms(through: 1.9, and: 3.3 / 8.05)) { 8.05 * $0 }
        #expect(early == nil, "served after \(early ?? 0) s")
        try await endHold(above)
        let reached = try #require(above.loadFirstPlaylist())
        #expect(reached.holdBackMilliseconds == 12_000)
        #expect(reached.joinsPastHead)

        let below = session()
        defer { below.close() }
        try await below.park()
        let served = try await land(below, segments: segments, at: every50ms(through: 1.9, and: 3.3 / 7.95)) { 7.95 * $0 }
        #expect(served == 1.0)
        // What the bound would have had: 15.2 s read, so the segment that ends at 12.75 s is the last one.
        for duration in [2.35, 2.5] { below.cut(duration: duration) }
        let short = try #require(below.loadFirstPlaylist())
        #expect(short.entryCount == 7)
        #expect(!short.joinsPastHead, "the wait would have started from the same head, later")
    }

    @Test("An origin remembered as bursting is judged on the holdback its unit will be served")
    func slowLinkOfARememberedBurst() async throws {
        // The 8.05x link above, which reaches the 12 s holdback. A 10 s unit raises that to 16 s at the
        // seal, and all the bound can read is 15.4 s: a wait would start from the same head, later.
        let segments = [0.8, 2.5, 1.5, 1.0, 2.1, 2.35, 2.5, 2.5]
        let times = every50ms(through: 1.9, and: 3.3 / 8.05)
        let ordinary = session()
        defer { ordinary.close() }
        ordinary.provider.armBurstJoin(origin: nil, probes: false)
        try await ordinary.park()
        let early = try await land(ordinary, segments: segments, at: times) { 8.05 * $0 }
        #expect(early == nil, "served after \(early ?? 0) s")
        try await endHold(ordinary)

        let origin = "http://burst-\(UUID().uuidString.lowercased()):80"
        LiveSourceCadenceMemory.shared.record(.bursts(10), for: origin)
        let remembered = session()
        defer { remembered.close() }
        remembered.provider.armBurstJoin(origin: origin, probes: true)
        #expect(remembered.provider.burstProbeArmed)
        try await remembered.park()
        let served = try await land(remembered, segments: segments, at: times) { 8.05 * $0 }
        #expect(served == 1.0)
        if served == nil { return try await endHold(remembered) }
        // What the bound would have had: 15.375 s read, so the segment that ends at 15.25 s is the last.
        for duration in [2.35, 2.5, 2.5] { remembered.cut(duration: duration) }
        let short = try #require(remembered.loadFirstPlaylist())
        #expect(short.entryCount == 8)
        #expect(short.holdBackMilliseconds == 16_000)
        #expect(!short.joinsPastHead, "the wait would have started from the same head, later")
    }

    @Test("A slow source that delivers in chunks is judged after a full second too, gaps included")
    func chunkedSlowLinkIsJudgedAfterAFullSecond() async throws {
        // 0.66 s of media every 0.22 s: 3x on 1 s GOPs, too slow for the 6 s holdback. The gate looks
        // between two chunks, where the readings of the last second span only 0.82 s.
        let s = session()
        defer { s.close() }
        try await s.park()
        let served = try await land(s, segments: [1, 1], at: [0, 0.22, 0.44, 0.66, 0.88]) { 3 * $0 }
        #expect(served == nil)
        s.clock.set(1_000.99)
        try await s.awaitLook()
        #expect(s.result.value == nil)
        s.clock.set(1_001.04)
        try await s.awaitLook()
        #expect(s.result.value == true)
        try await endHold(s)
    }

    @Test("The slow-link check counts the whole segments the bound can finalize, on top of the finalized depth")
    func slowLinkCountsWholeSegments() async throws {
        /// 2 s segments read at a steady `rate` for a full second: when the gate served, nil if it holds.
        func fullSecond(_ s: Session, _ rate: Double) async throws -> TimeInterval? {
            try await s.park()
            return try await land(s, segments: [2, 2], at: every50ms(through: 1, and: 4 / rate)) { rate * $0 }
        }
        // 5x: two segments after 0.8 s, and 1 s into the third after the full second. 6.5 s more by the
        // bound finalizes three, 8 s past the head, short of the 9 s holdback. Counting the open segment
        // would hold on for nothing.
        let five = session()
        defer { five.close() }
        #expect(try await fullSecond(five, 5) == 1.0)
        #expect(five.result.value == true)

        // 5.5x: 1.5 s into the third segment, and 6.75 s more finalizes four, 10 s past the head. Taking a
        // whole GOP off what is read would call that 8.25 s and serve a backlog the hold can still move.
        let fiveAndAHalf = session()
        defer { fiveAndAHalf.close() }
        #expect(try await fullSecond(fiveAndAHalf, 5.5) == nil)
        #expect(fiveAndAHalf.provider.firstServeHeldForConnectBacklog)
        try await endHold(fiveAndAHalf)

        // 5x again, first asked 1.75 s into the third segment, after 1.15 s: 9.25 s by the bound finalizes
        // four. Holds.
        let ahead = session()
        defer { ahead.close() }
        try await ahead.park()
        for time in every50ms(through: 1.15) {
            ahead.read(5 * time, at: 1_000 + time)
            if time == 0.4 { ahead.cut(0) }
        }
        ahead.cut(1)
        try await ahead.awaitDecision()
        try await ahead.awaitLook()
        #expect(ahead.result.value == nil)
        #expect(ahead.provider.firstServeHeldForConnectBacklog)
        try await endHold(ahead)
    }

    @Test("The slow-link check judges depth as the playlist prints it, the way AVPlayer places the item")
    func slowLinkJudgesPrintedDepth() async throws {
        // GOPs of 0.99999 s at 3.5x, two of them in after 0.57 s and three after the full second. 3.75 s
        // more by the bound finalizes four, so six entries follow the head. Raw that is 5.99994 s, short of
        // the 6 s holdback, but each prints as 1.000, which reaches it, and AVPlayer then places the item
        // past the head. So the gate holds.
        func fullSecond(_ s: Session, _ gop: Double) async throws -> TimeInterval? {
            try await s.park()
            return try await land(s, segments: [gop, gop, gop], at: every50ms(through: 1, and: 2 * gop / 3.5)) { 3.5 * $0 }
        }
        let reaches = session()
        defer { reaches.close() }
        #expect(try await fullSecond(reaches, 0.99999) == nil)
        #expect(reaches.provider.firstServeHeldForConnectBacklog)
        for _ in 0..<4 { reaches.cut(duration: 0.99999) }
        try await endHold(reaches)
        #expect(reaches.result.value == true)
        let placement = try #require(reaches.loadFirstPlaylist())
        #expect(placement.entryCount == 7)
        #expect(placement.holdBackMilliseconds == 6_000)
        #expect(placement.joinsPastHead, "the cuts the hold waited for move the start")

        // Just below: 0.9994 s GOPs print as 0.999, and six of them are 5.994 s. The hold cannot move the
        // start, so the gate serves once it has read for a full second.
        let under = session()
        defer { under.close() }
        #expect(try await fullSecond(under, 0.9994) == 1.0)
        #expect(under.result.value == true)
    }

    @Test("A backlog that slides a short DVR window is held, though it adds less than the holdback")
    func slowLinkCountsASlide() async throws {
        // A 5 s DVR window on 0.72 s GOPs lists eight segments, its minimum. At 3.5x four are in after a
        // full second, and the bound buys five more cuts: nine segments, so the window slides and its head
        // moves toward the live point. The depth after the head would be 5.76 s, short of the 6 s holdback,
        // so the slide is all the hold buys. Sized on the configured 0.5 s cut target instead of the
        // observed cadence, the window would list ten.
        let s = session(dvr: 5)
        defer { s.close() }
        try await s.park()
        let served = try await land(s, segments: Array(repeating: 0.72, count: 4),
                                    at: every50ms(through: 1, and: 1.44 / 3.5)) { 3.5 * $0 }
        #expect(served == nil)
        #expect(s.result.value == nil)
        #expect(s.provider.firstServeHeldForConnectBacklog)
        try await endHold(s)
        #expect(s.result.value == true)
    }

    @Test("A backlog that arrives in chunks is judged on its pace over the last second, not between chunks")
    func chunkedBacklogIsJudgedOnItsPace() async throws {
        // 1.4 s of media every 0.2 s, and the gate looks 0.19 s after the chunk that ends a full second.
        // Over the 0.25 s calm window that reads 3.6x, still landing, and too slow for the 9 s holdback.
        // Over the last second it reads 5.7x, which fills the window by the bound, so the hold goes on.
        let s = session()
        defer { s.close() }
        try await s.park()
        let served = try await land(s, segments: [2, 2, 2], at: [0, 0.2, 0.4, 0.6, 0.8, 1.0]) { 7 * $0 }
        #expect(served == nil)
        s.clock.set(1_001.19)
        try await s.awaitLook()
        #expect(s.result.value == nil)
        #expect(s.provider.firstServeHeldForConnectBacklog)
        try await endHold(s)
    }

    @Test("A backlog still landing when the hold reaches its bound is served as it stands")
    func holdEndsAtItsBound() async throws {
        let s = session()
        defer { s.close() }
        try await s.park()
        burstFirstTwoSegments(s)
        try await s.awaitDecision()
        #expect(s.result.value == nil)

        // Still reading at 15x when the hold, begun at 1 000.01, passes its bound.
        let past = LiveEdgePolicy.connectBacklogMaximumHoldSeconds + 0.05
        s.read(4.1 + 15 * past, at: 1_000.01 + past)
        try await waitFor { s.result.value != nil }
        #expect(s.result.value == true)
    }

    @Test("A held window stays admitted: a longer GOP landing during the hold does not send it back to a grace")
    func holdNeverOutlastsItsBound() async throws {
        // A host grace of 30 s, and five 2 s segments: 10 s, past the 9 s holdback, so the cushion
        // admits the window at once and the burst holds it.
        let s = session(grace: 30)
        defer { s.close() }
        try await s.park()
        s.read(0.1, at: 1_000.00)
        s.read(10.1, at: 1_000.01)
        for index in 0...4 { s.cut(index) }
        try await s.awaitDecision()
        #expect(s.result.value == nil)
        // A 4 s GOP lands: TARGETDURATION 6, a holdback of 18 s, and 14 s listed. The window no longer
        // meets a cushion, which sent the gate back to wait out the 30 s grace.
        s.read(14.1, at: 1_000.02)
        s.cut(duration: 4)
        let checked = s.provider.connectBacklogHoldCheckCount
        try await waitFor { s.provider.connectBacklogHoldCheckCount > checked + 1 || s.result.value != nil }
        #expect(s.result.value == nil)
        // At the bound the hold ends, and the gate serves what it holds. A gate sent back to the grace
        // would serve from that exit instead, 30 s on, so the exit that served is what tells them apart.
        s.clock.set(1_000.01 + LiveEdgePolicy.connectBacklogMaximumHoldSeconds)
        try await waitFor { s.result.value != nil }
        #expect(s.result.value == true)
        #expect(s.provider.firstServeEndedConnectBacklogHold, "the hold must end at its 1.5 s bound, not at the grace")
    }

    @Test("A source that stops during a hold serves the window it held, and the placement comes from it")
    func sourceStoppingDuringAHoldServesItsWindow() async throws {
        let s = session()
        defer { s.close() }
        try await s.park()
        burstFirstTwoSegments(s)
        landRestOfBurst(s)
        try await s.awaitDecision()
        #expect(s.result.value == nil)
        // A custom reader's EOF or read error halts production.
        s.provider.markLiveProductionHalted()
        try await waitFor { s.result.value != nil }
        #expect(s.result.value == true, "the held window is served, not dropped")
        let placement = try #require(s.loadFirstPlaylist(), "the placement is read from the playlist served")
        #expect(placement.entryCount == 9)

        // A host-authorized retry resumes the same provider: the first serve stands, and no hold restarts.
        let checks = s.provider.connectBacklogHoldCheckCount
        s.provider.resumeLiveProduction()
        let again = WaitResult()
        try await s.park(again)
        try await waitFor { again.value != nil }
        #expect(again.value == true)
        #expect(s.provider.connectBacklogHoldCheckCount == checks)

        // Before a window is admitted, a halt ends the gate unserved, as it always has.
        let early = session()
        defer { early.close() }
        try await early.park()
        early.read(0.1, at: 1_000.00)
        early.cut(0)
        early.provider.markLiveProductionHalted()
        try await waitFor { early.result.value != nil }
        #expect(early.result.value == false)
        #expect(!early.provider.firstServeHeldForConnectBacklog)
    }

    @Test("A stop during a hold ends it without serving")
    func cancellingAHoldEndsIt() async throws {
        let s = session()
        defer { s.close() }
        try await s.park()
        burstFirstTwoSegments(s)
        try await s.awaitDecision()
        #expect(s.result.value == nil)
        s.provider.cancelWaiters()
        try await waitFor { s.result.value != nil }
        #expect(s.result.value == false)
    }

    @Test("A rejoin, a start position, a .standard join, an ingest and a host cushion keep today's gate and seek")
    func outsideTheHoldNothingChanges() async throws {
        let arms = { (rejoin: Bool, start: Double?) in
            LiveReloadPolicy.holdsFirstServeForConnectBacklog(isLive: true, isRejoin: rejoin, startPosition: start)
        }
        let cases: [(String, Session)] = [
            ("rejoin", session(armed: arms(true, nil))),
            ("start position", session(armed: arms(false, 0))),
            ("ingest", session(ingest: true)),
            ("host cushion", session(cushion: 4)),
        ]
        for (name, s) in cases {
            defer { s.close() }
            try await s.park()
            burstFirstTwoSegments(s)
            try await s.awaitDecision()
            #expect(s.result.value == true, "\(name): served at two segments, as before")
            #expect(!s.provider.firstServeHeldForConnectBacklog, "\(name)")
            #expect(!s.provider.connectBacklogHoldArmed, "\(name): keeps the seek at mount")
        }

        // `.standard` has no bounded start: it serves once the holdback is built, and still at once.
        let standard = session(fastZap: false, cutTarget: 2)
        defer { standard.close() }
        try await standard.park()
        burstFirstTwoSegments(standard)
        landRestOfBurst(standard)
        try await standard.awaitDecision()
        #expect(standard.result.value == true)
        #expect(!standard.provider.firstServeHeldForConnectBacklog)
        #expect(!standard.provider.connectBacklogHoldArmed)
    }

    // MARK: - The first playlist

    @Test("The placement is read from the first playlist served, which can be deeper than the window first served")
    func placementFollowsTheFirstPlaylistServed() async throws {
        // Five segments read in real time: served at once, 8 s past the head, under the 9 s holdback.
        let shallow = session()
        defer { shallow.close() }
        try await shallow.park()
        readInRealTime(shallow, through: 10.1)
        for index in 0...4 { shallow.cut(index) }
        try await shallow.awaitDecision()
        #expect(shallow.result.value == true)
        let head = try #require(shallow.loadFirstPlaylist())
        #expect(head.entryCount == 5)
        #expect(!head.joinsPastHead, "still at the head: the seek to it is made")

        // The same first serve, then four more segments before AVPlayer asks: 16 s past the head.
        let deep = session()
        defer { deep.close() }
        try await deep.park()
        readInRealTime(deep, through: 10.1)
        for index in 0...4 { deep.cut(index) }
        try await deep.awaitDecision()
        #expect(deep.result.value == true)
        for index in 5...8 { deep.cut(index) }
        let past = try #require(deep.loadFirstPlaylist())
        #expect(past.entryCount == 9)
        #expect(past.joinsPastHead, "AVPlayer places the item past the head, so no seek to it")
    }

    /// The placements a request was answered with.
    private final class Answers: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [FirstLiveWindowPlacement] = []
        var all: [FirstLiveWindowPlacement] { lock.lock(); defer { lock.unlock() }; return stored }
        func add(_ p: FirstLiveWindowPlacement) { lock.lock(); stored.append(p); lock.unlock() }
    }

    /// A gate that served five segments read in real time: 8 s past the head, under the 9 s holdback.
    private func servedShallowWindow() async throws -> Session {
        let s = session()
        try await s.park()
        readInRealTime(s, through: 10.1)
        for index in 0...4 { s.cut(index) }
        try await s.awaitDecision()
        #expect(s.result.value == true)
        return s
    }

    @Test("A placement request is answered once, by the item that asked, and its axis comes with it")
    func placementIsAnsweredOnce() async throws {
        let s = try await servedShallowWindow()
        defer { s.close() }
        let answers = Answers()
        s.provider.requestFirstLiveWindowPlacement { answers.add($0) }
        // Nothing attached yet: a playlist built now belongs to no item that asked.
        #expect(s.build() == nil)
        s.provider.armLiveItemAxisStatement()
        // The audio rendition is served the same list, but it neither places the item nor states its axis.
        for index in 5...6 { s.cut(index) }
        #expect(HLSLocalServer.buildMediaPlaylistResponse(provider: s.provider, placesItem: false).firstLiveWindow == nil)
        #expect(s.provider.servedLiveItemAxisOutputSeconds == nil)
        let first = s.build()
        for index in 7...8 { s.cut(index) }
        let later = s.build()
        s.write(first)
        s.write(later)
        #expect(answers.all.count == 1)
        #expect(answers.all.first?.entryCount == 7, "the first video playlist written for the item, not a later one")
        #expect(s.provider.servedLiveItemAxisOutputSeconds == 0, "the axis comes from the response that placed the item")
        #expect(s.build() == nil, "answered: later builds report nothing")

        // An item swapped in before its first playlist takes no request it did not make, and a response
        // built for the item it replaced answers nothing.
        s.provider.requestFirstLiveWindowPlacement { answers.add($0) }
        s.provider.armLiveItemAxisStatement()
        let replaced = s.build()
        s.provider.armLiveItemAxisStatement()
        #expect(s.build() == nil)
        s.write(replaced)
        #expect(answers.all.count == 1)

        // Nor does it when the new item asked too: the response went out to the item before it.
        s.provider.requestFirstLiveWindowPlacement { answers.add($0) }
        s.provider.armLiveItemAxisStatement()
        let earlier = s.build()
        s.provider.requestFirstLiveWindowPlacement { answers.add($0) }
        s.provider.armLiveItemAxisStatement()
        s.write(earlier)
        #expect(answers.all.count == 1, "a response built for an earlier attach answers nothing")
        s.write(s.build())
        #expect(answers.all.count == 2, "the item that asked is answered by its own response")
    }

    @Test("The placement comes from the first response written whole: a failed write leaves it to the next")
    func placementComesFromAWrittenResponse() async throws {
        // A shallow response whose write fails, then a retry once four more segments are in: the retry is
        // what AVPlayer received, nine segments that place the item past the head. No seek to the head.
        let retried = try await servedShallowWindow()
        defer { retried.close() }
        retried.provider.requestFirstLiveWindowPlacement { _ in }
        retried.provider.armLiveItemAxisStatement()
        #expect(retried.build()?.entryMilliseconds.count == 5, "built, and never written")
        for index in 5...8 { retried.cut(index) }
        retried.write(retried.build())
        let deep = try #require(retried.provider.firstLiveWindowPlacement)
        #expect(deep.entryCount == 9)
        #expect(deep.joinsPastHead)

        // The reverse: the deep response fails and a shallow one goes out, built earlier and written
        // later. AVPlayer starts that item at the head, so the seek to it is made.
        let reverse = try await servedShallowWindow()
        defer { reverse.close() }
        reverse.provider.requestFirstLiveWindowPlacement { _ in }
        reverse.provider.armLiveItemAxisStatement()
        let shallow = reverse.build()
        for index in 5...8 { reverse.cut(index) }
        #expect(reverse.build()?.entryMilliseconds.count == 9, "built, and never written")
        reverse.write(shallow)
        let head = try #require(reverse.provider.firstLiveWindowPlacement)
        #expect(head.entryCount == 5)
        #expect(!head.joinsPastHead)

        // Two responses written whole: the first write to finish places the item, whichever was built first.
        let raced = try await servedShallowWindow()
        defer { raced.close() }
        raced.provider.requestFirstLiveWindowPlacement { _ in }
        raced.provider.armLiveItemAxisStatement()
        let early = raced.build()
        for index in 5...8 { raced.cut(index) }
        raced.write(raced.build())
        raced.write(early)
        #expect(raced.provider.firstLiveWindowPlacement?.entryCount == 9)

        // A response built for a playlist generation that has since been retired answers nothing.
        let renewed = try await servedShallowWindow()
        defer { renewed.close() }
        renewed.provider.requestFirstLiveWindowPlacement { _ in }
        renewed.provider.armLiveItemAxisStatement()
        let retiring = renewed.build()
        renewed.cut(duration: 10)
        #expect(renewed.provider.livePlaylistGeneration == 1, "a longer GOP renews the playlist")
        renewed.write(retiring)
        #expect(renewed.provider.firstLiveWindowPlacement == nil)
        renewed.write(renewed.build())
        #expect(renewed.provider.firstLiveWindowPlacement?.entryCount == 6)
    }

    @Test("A response that lists no segment places nothing, and the request waits for one that does")
    func emptyResponsePlacesNothing() async throws {
        // The source halts before its first cut: the gate gives up, and the playlist goes out empty.
        let s = session()
        defer { s.close() }
        try await s.park()
        s.provider.markLiveProductionHalted()
        try await waitFor { s.result.value != nil }
        #expect(s.result.value == false)
        s.provider.requestFirstLiveWindowPlacement { _ in }
        s.provider.armLiveItemAxisStatement()
        let attach = try #require(s.provider.firstLiveWindowAttach)
        #expect(s.build() == nil, "an empty window is no candidate")
        // Nor does a written response whose first segment does not exist answer the request.
        s.write(FirstLiveWindowCandidate(attach: attach, generation: s.provider.livePlaylistGeneration,
                                         firstVisible: 0, entryMilliseconds: [2_000], holdBackMilliseconds: 9_000))
        #expect(s.provider.firstLiveWindowPlacement == nil)

        // A host-authorized retry resumes the source. A response listing nothing still answers nothing,
        // with a first segment to name; the first one that lists media places the item, axis and all.
        s.provider.resumeLiveProduction()
        for index in 0...4 { s.cut(index) }
        s.write(FirstLiveWindowCandidate(attach: attach, generation: s.provider.livePlaylistGeneration,
                                         firstVisible: 0, entryMilliseconds: [], holdBackMilliseconds: 9_000))
        #expect(s.provider.firstLiveWindowPlacement == nil)
        #expect(s.provider.servedLiveItemAxisOutputSeconds == nil)
        #expect(s.provider.firstLiveWindowAttach == attach, "the request is still armed")
        s.write(s.build())
        #expect(s.provider.firstLiveWindowPlacement?.entryCount == 5)
        #expect(s.provider.servedLiveItemAxisOutputSeconds == 0)
        #expect(s.provider.firstLiveWindowAttach == nil)

        // A halted window that holds media is served as it stands, and places the item.
        let halted = try await servedShallowWindow()
        defer { halted.close() }
        halted.provider.markLiveProductionHalted()
        #expect(halted.loadFirstPlaylist()?.entryCount == 5)
        #expect(halted.provider.servedLiveItemAxisOutputSeconds == 0)
    }

    /// Holds the first video playlist GET just before its write, until released, and records how
    /// every media playlist write ended.
    private final class PlaylistWrites: @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var heldSocket: Int32?
        private var released = false
        private var outcomes: [String] = []

        /// The accepted socket of the held write.
        var held: Int32? { lock.lock(); defer { lock.unlock() }; return heldSocket }
        var results: [String] { lock.lock(); defer { lock.unlock() }; return outcomes }

        func release() {
            lock.lock()
            let first = !released
            released = true
            lock.unlock()
            if first { gate.signal() }
        }

        func write(fd: Int32, request: String, write: () -> Bool) -> Bool {
            lock.lock()
            let holds = heldSocket == nil && !released && request == "GET /media.m3u8"
            if holds { heldSocket = fd }
            lock.unlock()
            // A deadline past the suite's time limit: the test releases the write on every exit.
            if holds { _ = gate.wait(timeout: .now() + 600) }
            let written = write()
            lock.lock()
            outcomes.append("\(request) \(written ? "written" : "failed")")
            lock.unlock()
            return written
        }
    }

    @Test("Over the server, only a video playlist GET written whole places the item")
    func serverPlacesFromAWrittenVideoGET() async throws {
        // The window is served before any request, so no request waits at the first-serve gate.
        let s = try await servedShallowWindow()
        defer { s.close() }
        let answers = Answers()
        s.provider.requestFirstLiveWindowPlacement { answers.add($0) }
        s.provider.armLiveItemAxisStatement()
        let server = HLSLocalServer(provider: s.provider)
        let writes = PlaylistWrites()
        server.mediaPlaylistWriteForTesting = { writes.write(fd: $0, request: $1, write: $2) }
        try server.start()
        defer { server.stop() }
        defer { writes.release() }
        let route = "/\(server.pathToken)"

        // AVPlayer's first request is held just before its write, and its connection resets under it.
        // The reset has reached the server's socket before the write goes ahead, so the write fails.
        let first = await LoopbackClient.open(port: server.port, method: "GET", path: "\(route)/media.m3u8")
        defer { first.close() }
        try await waitFor { writes.held != nil }
        let accepted = try #require(writes.held)
        first.close(reset: true)
        try await waitFor { LoopbackClient.peerHasReset(accepted) }
        writes.release()
        try await waitFor { server.activeConnectionCount == 0 }
        #expect(writes.results == ["GET /media.m3u8 failed"], "the first response did not go out")
        #expect(answers.all.isEmpty, "a response that never went out places nothing")

        // The audio route and a HEAD are written whole, and place nothing either.
        for index in 5...8 { s.cut(index) }
        #expect(await LoopbackClient.status(port: server.port, method: "GET", path: "\(route)/audio.m3u8") == 200)
        #expect(await LoopbackClient.status(port: server.port, method: "HEAD", path: "\(route)/media.m3u8") == 200)
        try await waitFor { server.activeConnectionCount == 0 }
        #expect(writes.results.dropFirst() == ["GET /audio.m3u8 written", "HEAD /media.m3u8 written"])
        #expect(answers.all.isEmpty)
        #expect(s.provider.servedLiveItemAxisOutputSeconds == nil, "the audio route does not state the item's axis")

        // The retry is written whole, and places the item from the nine segments it lists.
        #expect(await LoopbackClient.status(port: server.port, method: "GET", path: "\(route)/media.m3u8") == 200)
        try await waitFor { !answers.all.isEmpty }
        #expect(writes.results.last == "GET /media.m3u8 written")
        #expect(answers.all.count == 1)
        #expect(answers.all.first?.entryCount == 9)
        #expect(answers.all.first?.joinsPastHead == true)
        #expect(s.provider.servedLiveItemAxisOutputSeconds == 0)
    }

    /// Pauses the first placing playlist after its last byte, before its publish, until released, and
    /// counts the media playlist writes that have started.
    private final class PlacingWritePause: @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private var pausedOnce = false
        private var isPaused = false
        private var released = false
        private var started = 0

        var paused: Bool { lock.lock(); defer { lock.unlock() }; return isPaused }
        var writesStarted: Int { lock.lock(); defer { lock.unlock() }; return started }

        func didStart() { lock.lock(); started += 1; lock.unlock() }

        func written() {
            lock.lock()
            let pauses = !pausedOnce && !released
            pausedOnce = true
            if pauses { isPaused = true }
            lock.unlock()
            // A deadline past the suite's time limit: the test releases the write on every exit.
            if pauses { _ = gate.wait(timeout: .now() + 600) }
        }

        func release() {
            lock.lock()
            let first = !released
            released = true
            lock.unlock()
            if first { gate.signal() }
        }
    }

    @Test("Of two playlists that could place the item, the one written first places it, whichever thread publishes first")
    func firstWrittenPlaylistPlacesTheItem() async throws {
        let s = try await servedShallowWindow()
        defer { s.close() }
        let answers = Answers()
        s.provider.requestFirstLiveWindowPlacement { answers.add($0) }
        s.provider.armLiveItemAxisStatement()
        let server = HLSLocalServer(provider: s.provider)
        let pause = PlacingWritePause()
        server.placingPlaylistWrittenForTesting = { pause.written() }
        server.mediaPlaylistWriteForTesting = { _, _, write in pause.didStart(); return write() }
        try server.start()
        defer { server.stop() }
        defer { pause.release() }
        let route = "/\(server.pathToken)"

        // The five-segment playlist goes out whole, and its thread stops before it publishes.
        let shallow = await LoopbackClient.open(port: server.port, method: "GET", path: "\(route)/media.m3u8")
        defer { shallow.close() }
        try await waitFor { pause.paused }

        // A second GET builds a nine-segment playlist meanwhile. It must not reach the client, or place
        // the item, before the first one has published.
        for index in 5...8 { s.cut(index) }
        let deep = Task { await LoopbackClient.status(port: server.port, method: "GET", path: "\(route)/media.m3u8") }
        try await waitFor { pause.writesStarted == 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(answers.all.isEmpty, "the deep playlist did not overtake the shallow one")

        pause.release()
        #expect(await deep.value == 200)
        try await waitFor { !answers.all.isEmpty }
        #expect(answers.all.count == 1)
        #expect(answers.all.first?.entryCount == 5, "AVPlayer received the shallow playlist first")
        #expect(answers.all.first?.joinsPastHead == false)
    }

    @Test("The placement counts only the segments the playlist lists, from the window it actually serves")
    func placementCountsWhatThePlaylistLists() async throws {
        // An 8 s DVR window: two 2 s GOPs, then eight 1 s GOPs. The window sized on the observed cadence
        // lists the last eight, 7 s past its head, under the 9 s holdback the 2 s GOPs sealed.
        let s = session(dvr: 8)
        defer { s.close() }
        try await s.park()
        readInRealTime(s, through: 12.1)
        s.cut(duration: 2); s.cut(duration: 2)
        try await s.awaitDecision()
        #expect(s.result.value == true)
        for _ in 0..<8 { s.cut(duration: 1) }
        let placement = try #require(s.loadFirstPlaylist())
        #expect(placement.entryCount == 8)
        #expect(placement.holdBackMilliseconds == 9_000)
        #expect(!placement.joinsPastHead, "7 s after the head of what is listed: AVPlayer starts at the head")
    }

    @Test("The placement compares the durations the playlist prints, so a sum that rounds onto the holdback reaches it")
    func placementJudgesServedPrecision() async throws {
        // A 1 s head, then six GOPs of 0.99999 s: 5.99994 s, printed as six 1.000 s entries against a
        // 6 s holdback. AVPlayer reads the printed values, which reach the holdback exactly.
        func placement(after duration: Double) async throws -> FirstLiveWindowPlacement {
            let s = session()
            defer { s.close() }
            try await s.park()
            readInRealTime(s, through: 7.1)
            s.cut(duration: 1)
            for _ in 0..<6 { s.cut(duration: duration) }
            try await s.awaitDecision()
            #expect(s.result.value == true)
            return try #require(s.loadFirstPlaylist())
        }
        let rounded = try await placement(after: 0.99999)
        #expect(rounded.holdBackMilliseconds == 6_000)
        #expect(rounded.joinsPastHead)
        let under = try await placement(after: 0.9994)
        #expect(!under.joinsPastHead, "six 0.999 s entries are 5.994 s, a holdback short")
    }

    // MARK: - The rules

    @Test("The hold reads a backlog still landing from the read rate, and ends at its bound")
    func holdPolicy() {
        #expect(LiveEdgePolicy.connectBacklogStillLanding(readRate: nil, heldSeconds: 0),
                "a rate not yet measurable is the start of the reads, when a backlog lands")
        #expect(LiveEdgePolicy.connectBacklogStillLanding(readRate: 15, heldSeconds: 0.5))
        #expect(!LiveEdgePolicy.connectBacklogStillLanding(readRate: 1.0, heldSeconds: 0))
        #expect(!LiveEdgePolicy.connectBacklogStillLanding(readRate: LiveEdgePolicy.connectBacklogRateRatio,
                                                           heldSeconds: 0))
        #expect(!LiveEdgePolicy.connectBacklogStillLanding(readRate: 15,
                                                           heldSeconds: LiveEdgePolicy.connectBacklogMaximumHoldSeconds))
        #expect(!LiveEdgePolicy.connectBacklogStillLanding(readRate: nil,
                                                           heldSeconds: LiveEdgePolicy.connectBacklogMaximumHoldSeconds))
    }

    @Test("A hold looks again every 50 ms, and never waits past its bound")
    func holdPollPacing() {
        #expect(VideoSegmentProvider.connectBacklogPollSeconds(heldSeconds: 0) == VideoSegmentProvider.graceReadHeadPollSeconds)
        let nearBound = LiveEdgePolicy.connectBacklogMaximumHoldSeconds - 0.02
        #expect(abs(VideoSegmentProvider.connectBacklogPollSeconds(heldSeconds: nearBound) - 0.02) < 1e-9)
        #expect(VideoSegmentProvider.connectBacklogPollSeconds(
            heldSeconds: LiveEdgePolicy.connectBacklogMaximumHoldSeconds) == 0)
    }

    @Test("A hold that cannot move where AVPlayer starts before its bound does not wait")
    func holdOnlyWhereItMovesTheStart() {
        func canMove(_ rate: Double, held: Double = 0, listed: Int = 2, window: Int = 900,
                     finalized: Int = 2_000, open: Double = 0, shortest: Int = 2_000, longest: Double = 2,
                     holdBack: Int = 9_000) -> Bool {
            LiveEdgePolicy.connectBacklogCanMoveTheStart(
                readRate: rate, heldSeconds: held,
                window: .init(listedSegments: listed, windowSegments: window,
                              finalizedMillisecondsPastHead: finalized, openSegmentSeconds: open,
                              shortestSegmentMilliseconds: shortest, longestSegmentSeconds: longest),
                holdBackMilliseconds: holdBack)
        }
        #expect(!canMove(2.5), "2.5x adds 3.75 s in 1.5 s, one more segment: far short of a 9 s holdback")
        #expect(canMove(20))
        #expect(!canMove(5), "three more segments: 8 s past the head")
        #expect(canMove(5.5), "four more segments: 10 s past the head")
        #expect(canMove(5, open: 1.75), "what is already read into the open segment counts toward the next cut")
        #expect(canMove(0, listed: 6, finalized: 10_000), "a window already past the holdback keeps all of it")
        #expect(!canMove(0.1, listed: 5, finalized: 8_000), "nothing more finalizes in 0.15 s, and 8 s is short")
        #expect(!canMove(6, shortest: 1_000, longest: 3),
                "uneven GOPs count the fewest cuts (three, one per 3 s) at the shortest length: 5 s past the head")
        #expect(canMove(6, finalized: 6_000, shortest: 1_000, longest: 3), "6 s finalized and three cuts of at least 1 s")
        // The same GOPs by media: 7.05 s more leaves at most 3 s open, so 4.05 s of it finalizes.
        #expect(canMove(4.7, finalized: 5_000, shortest: 800, longest: 3), "5 s finalized and 4.05 s more")
        #expect(!canMove(4.6, finalized: 5_000, shortest: 800, longest: 3), "3.9 s more is short")
        #expect(!canMove(4.7, finalized: 5_000, open: 4, shortest: 800, longest: 3, holdBack: 13_000),
                "an open segment already longer than the longest one may still be the open one at the bound")
        // 5 s of finalized media prints as little as 4.995 s, in ten 0.4995 s entries at worst.
        #expect(!canMove(4.5, finalized: 4_000, open: 0.25, shortest: 500, longest: 2), "8.995 s printed at worst")
        #expect(canMove(4.5, finalized: 4_000, open: 0.26, shortest: 500, longest: 2), "9.004 s printed at worst")
        // A window at its eight-segment minimum on 0.72 s GOPs: seven more cuts slide it, though the depth
        // they add (5.76 s after the head) stays short of a 6 s holdback. A ten-segment window would not slide.
        #expect(canMove(3.5, window: 8, finalized: 720, shortest: 720, longest: 0.72, holdBack: 6_000),
                "the window slides, so its head moves toward the live point")
        #expect(!canMove(3.5, window: 10, finalized: 720, shortest: 720, longest: 0.72, holdBack: 6_000))
        // The printed boundary: five more 0.99999 s cuts are predicted on raw time and print as 1.000 each.
        #expect(canMove(3.5, finalized: 1_000, shortest: 1_000, longest: 0.99999, holdBack: 6_000),
                "six 1.000 entries reach a 6.000 holdback")
        #expect(!canMove(3.5, finalized: 999, shortest: 999, longest: 0.9994, holdBack: 6_000),
                "six 0.999 entries are 5.994 s, under it")
        // The cutter reads raw time: 5.0015 s more is four 1.0004 s cuts, though each prints as 1.000 and
        // five printed lengths would fit. Five would reach the holdback; four do not.
        #expect(!canMove(3, finalized: 1_000, open: 0.5015, shortest: 1_000, longest: 1.0004, holdBack: 6_000),
                "cuts are predicted on raw time")
        #expect(canMove(3, finalized: 1_000, open: 0.5025, shortest: 1_000, longest: 1.0004, holdBack: 6_000),
                "5.0025 s is five raw cuts")
        #expect(!canMove(20, held: LiveEdgePolicy.connectBacklogMaximumHoldSeconds), "no time left in the hold")
    }

    @Test("The read rate covers at least the trailing window, and a source that pauses between chunks reads calm")
    func readRateSinceAnOlderSample() {
        var head = LiveReadHead()
        head.note(ptsSeconds: 0, at: 100)
        head.note(ptsSeconds: 18, at: 100.05)
        #expect(head.rateSinceSample(olderThan: 0.5, now: 100.1) == nil, "younger than the window")
        #expect((head.rateSinceSample(olderThan: 0.5, now: 100.5) ?? 0) > 30, "the backlog is in the window")
        head.note(ptsSeconds: 18.55, at: 100.55)
        #expect(abs((head.rateSinceSample(olderThan: 0.5, now: 100.6) ?? -1) - 1) < 0.01, "landed: 1x since")

        // A panel that hands over a second of media once a second: calm between chunks.
        var chunked = LiveReadHead()
        chunked.note(ptsSeconds: 10, at: 200)
        chunked.note(ptsSeconds: 11, at: 200.02)
        #expect(chunked.rateSinceSample(olderThan: 0.5, now: 200.6) == 0)
    }

    @Test("The read head knows how long it has been reading, past the second of readings it keeps")
    func secondsReadingCountFromTheFirstRead() {
        var head = LiveReadHead()
        #expect(head.secondsReading(now: 100) == 0)
        head.note(ptsSeconds: 10, at: 100)
        head.note(ptsSeconds: 14, at: 101.5)
        #expect(head.secondsReading(now: 101.75) == 1.75, "a gap longer than the readings kept")
        // A timestamp jump back drops the readings, and a rate over the new ones is as young as they are.
        head.note(ptsSeconds: 2, at: 102)
        #expect(head.secondsReading(now: 102.5) == 0.5)
    }

    @Test("AVPlayer joins past the playlist head once the entries after it hold the holdback, as printed")
    func playerPlacement() {
        let twos = { (count: Int) in Array(repeating: 2_000, count: count) }
        #expect(!LiveReloadPolicy.playerJoinsPastWindowHead(entryMilliseconds: twos(2), holdBackMilliseconds: 9_000))
        #expect(!LiveReloadPolicy.playerJoinsPastWindowHead(entryMilliseconds: twos(5), holdBackMilliseconds: 9_000),
                "8 s after the head: AVPlayer still starts at it")
        #expect(LiveReloadPolicy.playerJoinsPastWindowHead(entryMilliseconds: twos(6), holdBackMilliseconds: 9_000))
        #expect(LiveReloadPolicy.playerJoinsPastWindowHead(entryMilliseconds: twos(9), holdBackMilliseconds: 9_000),
                "measured: this window joined at its fifth segment")
        #expect(!LiveReloadPolicy.playerJoinsPastWindowHead(entryMilliseconds: [30_000], holdBackMilliseconds: 9_000))
        #expect(!LiveReloadPolicy.playerJoinsPastWindowHead(entryMilliseconds: twos(9), holdBackMilliseconds: 0))

        // The boundary itself, at the precision the playlist prints.
        let ones = [1_000] + Array(repeating: 1_000, count: 6)
        #expect(LiveReloadPolicy.playerJoinsPastWindowHead(entryMilliseconds: ones, holdBackMilliseconds: 6_000),
                "exactly the holdback")
        #expect(!LiveReloadPolicy.playerJoinsPastWindowHead(
            entryMilliseconds: [1_000] + Array(repeating: 1_000, count: 5) + [999], holdBackMilliseconds: 6_000),
                "one millisecond short")
        #expect(LiveEdgePolicy.servedMilliseconds(0.99999) == 1_000, "rounds up onto the boundary")
        #expect(LiveEdgePolicy.servedMilliseconds(1.0004) == 1_000, "rounds down onto it")
        #expect(LiveEdgePolicy.servedMilliseconds(0.9994) == 999, "rounds down below it")
        #expect(LiveEdgePolicy.servedMilliseconds(9) == 9_000)
        #expect(LiveEdgePolicy.servedMilliseconds(.nan) == 0)
    }
}

/// The production wiring: `load` arms the hold for an initial `.fastZap` join, and its mount seek waits
/// for the first playlist the item loads. Runs the real engine on the embedded 8 s MPEG-TS, which a
/// custom reader hands over at once: a connect backlog with nothing after it.
@Suite(.serialized, .timeLimit(.minutes(3)))
@MainActor
struct LiveJoinConnectBacklogLoadPathTests {
    @Test("An initial .fastZap join arms the hold and settles its mount seek from the first playlist")
    func loadPathArmsTheHoldAndPlacesFromTheFirstPlaylist() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(isLive: true, dvrWindowSeconds: 60, liveJoinProfile: .fastZap)
        options.suppressDisplayCriteria = true
        try await engine.load(source: .custom(TinyTransportStreamFixture.LiveReader(), formatHint: "mpegts"),
                              options: options)
        let provider = try #require(engine.nativeVideoSession?.provider)
        let host = try #require(engine.nativeHost)
        #expect(provider.connectBacklogHoldArmed, "an initial .fastZap join arms the connect-backlog hold")
        #expect(host.liveMountSeek != .atMount, "the mount seek waits for the first playlist")
        try await waitFor { host.liveMountSeek != .awaitingFirstPlaylist }
        let placement = try #require(provider.firstLiveWindowPlacement)
        if placement.joinsPastHead {
            #expect(host.liveMountSeek == .leftToPlayer)
        } else {
            // At the head: the seek to it, or none for an item already ready there when the playlist
            // settled it. The host records which, read at that decision.
            #expect(host.liveMountSeek == .afterFirstPlaylist || host.liveMountSeek == .notMadeForReadyItem)
        }
    }

    /// The AVPlayer seeks a host makes, through its test seam.
    private final class SeekLog {
        var targets: [Double] = []
        var itemReady = false
    }

    @Test("A deferred mount seek is made for a first playlist that leaves AVPlayer at its head, on an item not yet ready")
    func deferredMountSeekCalls() {
        let url = URL(string: "http://127.0.0.1:1/live/media.m3u8")!
        let contract = NativeAVPlayerHost.SessionLoadContract(
            isLive: true, liveJoinStartsImmediately: true,
            nativeVideoFrameDiagnostics: true, nativeVideoFrameRecovery: true)
        let log = SeekLog()
        let host = NativeAVPlayerHost()
        host.mountSeekForTesting = { log.targets.append($0.seconds) }
        host.itemReadyForTesting = { log.itemReady }
        func load() { host.load(url: url, startPosition: nil, defersLiveMountSeek: true, contract: contract) }

        // At the head, not ready: the seek to the window head is made, once.
        load()
        #expect(host.liveMountSeek == .awaitingFirstPlaylist)
        #expect(log.targets.isEmpty, "the load leaves the seek to the first playlist")
        #expect(host.settleDeferredLiveMountSeek(seeksToWindowHead: true) == true)
        #expect(log.targets == [0])
        #expect(host.liveMountSeek == .afterFirstPlaylist)
        #expect(host.settleDeferredLiveMountSeek(seeksToWindowHead: true) == nil, "settled once")
        #expect(log.targets == [0])

        // At the head, ready: the item has placed itself there, and a seek would only take that back.
        log.targets = []
        log.itemReady = true
        load()
        #expect(host.settleDeferredLiveMountSeek(seeksToWindowHead: true) == false)
        #expect(log.targets.isEmpty)
        #expect(host.liveMountSeek == .notMadeForReadyItem)

        // Past the head: AVPlayer places the item itself, and no seek is made.
        log.itemReady = false
        load()
        #expect(host.settleDeferredLiveMountSeek(seeksToWindowHead: false) == false)
        #expect(log.targets.isEmpty)
        #expect(host.liveMountSeek == .leftToPlayer)

        // Replaced before its first playlist: the settlement belongs to no current item.
        load()
        host.swapItem(url: url, startPosition: nil, skipInitialSeek: true)
        #expect(host.settleDeferredLiveMountSeek(seeksToWindowHead: true) == nil)
        #expect(log.targets.isEmpty)
        // And by a load that seeks at mount: that one seek, and nothing left to settle.
        load()
        host.load(url: url, startPosition: nil, contract: contract)
        #expect(log.targets == [0])
        #expect(host.liveMountSeek == .atMount)
        #expect(host.settleDeferredLiveMountSeek(seeksToWindowHead: true) == nil)
        #expect(log.targets == [0])
    }

    @Test("A host seek before the first playlist retires the deferred mount seek, for either decision")
    func hostSeekRetiresTheDeferredMountSeek() async {
        let url = URL(string: "http://127.0.0.1:1/live/media.m3u8")!
        let contract = NativeAVPlayerHost.SessionLoadContract(
            isLive: true, liveJoinStartsImmediately: true,
            nativeVideoFrameDiagnostics: true, nativeVideoFrameRecovery: true)
        let log = SeekLog()
        let host = NativeAVPlayerHost()
        host.mountSeekForTesting = { log.targets.append($0.seconds) }
        host.itemReadyForTesting = { log.itemReady }
        for seeksToWindowHead in [true, false] {
            host.load(url: url, startPosition: nil, defersLiveMountSeek: true, contract: contract)
            #expect(host.liveMountSeek == .awaitingFirstPlaylist)
            // The host seeks before the first playlist is served. Its own deadline returns the call
            // whether or not AVPlayer lands it.
            _ = await host.seek(to: 7, deadlineSeconds: 0.5)
            #expect(host.lastSeekItemSeconds == 7)
            #expect(host.settleDeferredLiveMountSeek(seeksToWindowHead: seeksToWindowHead) == nil)
            #expect(log.targets.isEmpty, "no mount seek after the host's")
            #expect(host.lastSeekItemSeconds == 7, "the host seek's landing stands")
            #expect(host.liveMountSeek == .supersededBySeek)
        }
    }
}

/// One client socket, closed exactly once. A cancelled test shuts it down, which ends a blocking call
/// on it, and leaves the close to the call's own exit.
private final class LoopbackSocket: @unchecked Sendable {
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var cancelled = false
    private var closed = false

    /// Takes the new socket, unless the test was cancelled first.
    func adopt(_ socket: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        fd = socket
        return !cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        if !closed, fd >= 0 { _ = shutdown(fd, SHUT_RDWR) }
        lock.unlock()
    }

    /// Closes the socket once; with `reset`, with a reset rather than a FIN, so the server's next
    /// write on the connection fails.
    func close(reset: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        guard fd >= 0 else { return }
        if reset {
            var linger = Darwin.linger(l_onoff: 1, l_linger: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_LINGER, &linger, socklen_t(MemoryLayout<Darwin.linger>.size))
        }
        Darwin.close(fd)
    }
}

/// A loopback HTTP client for the server cases. Every blocking call (connect, send, recv) runs on a
/// worker thread that a cancelled test unblocks.
private enum LoopbackClient {
    /// Connects and sends one request, and leaves the connection open for the caller to close.
    static func open(port: UInt16, method: String, path: String) async -> LoopbackSocket {
        let socket = LoopbackSocket()
        _ = await withTaskCancellationHandler {
            await onOwnThread { connectAndSend(socket, port: port, method: method, path: path) != nil }
        } onCancel: {
            socket.cancel()
        }
        return socket
    }

    /// One request on a fresh connection, read to the end of its response (to the end of the header
    /// for a HEAD); the status, or 0 when none came.
    static func status(port: UInt16, method: String, path: String) async -> Int {
        let socket = LoopbackSocket()
        defer { socket.close() }
        return await withTaskCancellationHandler {
            await onOwnThread {
                guard let fd = connectAndSend(socket, port: port, method: method, path: path) else { return 0 }
                return readStatus(fd: fd, headerOnly: method == "HEAD")
            }
        } onCancel: {
            socket.cancel()
        }
    }

    /// Whether the peer of an accepted socket has reset it. Neither blocks nor consumes anything.
    static func peerHasReset(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        return recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT) < 0 && errno == ECONNRESET
    }

    private static func connectAndSend(_ socket: LoopbackSocket, port: UInt16,
                                       method: String, path: String) -> Int32? {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        guard socket.adopt(fd) else { return nil }
        var on: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return nil }
        let request = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        let sent = Array(request.utf8).withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
        return sent > 0 ? fd : nil
    }

    private static func readStatus(fd: Int32, headerOnly: Bool) -> Int {
        var received = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = recv(fd, &chunk, chunk.count, 0)
            guard n > 0 else { return 0 }
            received.append(chunk, count: n)
            guard let text = String(data: received, encoding: .utf8),
                  let headEnd = text.range(of: "\r\n\r\n") else { continue }
            let head = text[..<headEnd.lowerBound]
            let parts = (head.components(separatedBy: "\r\n").first ?? "").split(separator: " ")
            let status = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
            if headerOnly { return status }
            let length = head.components(separatedBy: "\r\n")
                .first { $0.lowercased().hasPrefix("content-length:") }
                .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
            guard received.count - text[..<headEnd.upperBound].utf8.count >= length else { continue }
            return status
        }
    }

    static func onOwnThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: body()) }
        }
    }
}
