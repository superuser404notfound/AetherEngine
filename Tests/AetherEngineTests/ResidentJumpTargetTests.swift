import Testing
import Foundation
@testable import AetherEngine

/// A seek onto a band an earlier producer left resident. The band ends in a gap, and the active
/// producer is still where the viewer was. Forward, it went on fetching the region the viewer had
/// left, and the gap was asked for only a few seconds before the band ran out. Backward, it restarted
/// at the target and fetched the whole band again. Measured with `aetherctl play` on a 1080p 15 Mbps
/// file with 10 s GOPs through a 22 Mbps link: a 30 s freeze at the end of a band 50 s after a forward
/// seek that landed in 0.2 s, and 126 MB of band fetched again after a backward one. Now the producer
/// restarts at the band's gap in both directions.
@Suite(.timeLimit(.minutes(3)))
struct ResidentJumpTargetTests {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var fired: [Int] = []
        func record(_ idx: Int) { lock.lock(); fired.append(idx); lock.unlock() }
        var all: [Int] { lock.lock(); defer { lock.unlock() }; return fired }
        var last: Int? { lock.lock(); defer { lock.unlock() }; return fired.last }
    }

    /// The engine's restart state: no producer installed while a restart runs, then the new one's base.
    private final class ProducerState: @unchecked Sendable {
        private let lock = NSLock()
        private var base: Int?
        private var restarting = false
        init(base: Int) { self.base = base }
        var currentBase: Int? { lock.lock(); defer { lock.unlock() }; return restarting ? nil : base }
        var inFlight: Bool { lock.lock(); defer { lock.unlock() }; return restarting }
        func begin() { lock.lock(); restarting = true; lock.unlock() }
        func end(at idx: Int) { lock.lock(); restarting = false; base = idx; lock.unlock() }
    }

    /// Holds the first restart that enters it until released, so a test can change the provider's
    /// state while a gap restart is queued behind it. Later restarts pass straight through.
    private final class Gate: @unchecked Sendable {
        private let condition = NSCondition()
        private var open = false
        private var held = false
        func wait() {
            condition.lock()
            defer { condition.unlock() }
            guard !held else { return }
            held = true
            while !open { condition.wait() }
        }
        func release() { condition.lock(); open = true; condition.broadcast(); condition.unlock() }
    }

    private func segments(_ n: Int) -> [HLSVideoEngine.Segment] {
        (0..<n).map { i in
            HLSVideoEngine.Segment(startPts: Int64(i) * 4000, endPts: Int64(i + 1) * 4000,
                                   startSeconds: Double(i) * 4.0, durationSeconds: 4.0)
        }
    }

    /// `mediaSegment` blocks on the cache; it runs on a thread of its own, never the test's.
    private static func onOwnThread<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread { continuation.resume(returning: body()) }
        }
    }

    private func makeProvider(cache: SegmentCache, recorder: Recorder, producerBase: Int,
                              producerFinished: Bool = false,
                              beforeRestart: (@Sendable () -> Void)? = nil) -> VideoSegmentProvider {
        let producer = ProducerState(base: producerBase)
        return VideoSegmentProvider(
            cache: cache, segments: segments(200), codecsString: "hvc1", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 24.0, hdcpLevel: nil,
            sourceBitrate: 6_000_000,
            restartHandler: { [weak cache] idx in
                producer.begin()
                beforeRestart?()
                recorder.record(idx)
                cache?.store(index: idx, data: Data(repeating: 0x41, count: 8))
                producer.end(at: idx)
            },
            restartActivity: { producer.inFlight },
            activeProducerBase: { producer.currentBase },
            producerFinished: { producerFinished },
            initialRestartIndex: producerBase,
            repositionWaitSlice: 0.05,
            repositionRideCapSeconds: 5.0,
            forwardBackpressureWaitSeconds: 0.3
        )
    }

    /// Bands earlier producers left, then the active producer's own output at `march`.
    private func cache(band: ClosedRange<Int>, march: ClosedRange<Int>,
                       otherBands: [ClosedRange<Int>] = []) -> SegmentCache {
        let cache = SegmentCache(forwardWindow: 60, backwardWindow: 60,
                                 retentionBudgetBytes: 512 * 1024 * 1024)
        for i in ([band] + otherBands).joined() { cache.store(index: i, data: Data(repeating: 0xA1, count: 8)) }
        cache.resetHighWaterForRestart()
        for i in march { cache.store(index: i, data: Data(repeating: 0xA2, count: 8)) }
        return cache
    }

    // MARK: - Forward

    @Test("a forward jump onto a band that ends in a gap moves the producer to the gap")
    func forwardJumpRestartsAtTheGap() async throws {
        // The measured shape: producer marching at 15-23 where the viewer was, band at 120-135.
        let cache = cache(band: 120...135, march: 15...23)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        try await waitFor { recorder.all == [136] }
        // It continues the player's run, so the session does not publish it as a seek.
        #expect(provider.takeReadAheadRestart(136))
        // The resident target is still covered for the seek-deadline check: its run reaches the producer.
        #expect(provider.activeMarchCovers(120))
    }

    @Test("a forward jump inside the active producer's own output keeps it")
    func forwardJumpInsideTheMarchKeepsTheProducer() async throws {
        // A short skip ahead: 105 -> 120 while the producer has written 100-130 and goes on from there.
        let cache = cache(band: 100...100, march: 100...130)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 100)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 105) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 121) != nil })
        #expect(recorder.all.isEmpty)
    }

    @Test("AE#1494: a producer re-cutting the target of the jump is left to finish it")
    func recutOfTheTargetIsKept() async throws {
        // Playing at 88 inside the band 10...110, then a seek back to 50. Nothing stored since the restart.
        func restartsAfterTheJump(producerBase: Int, expecting: [Int]) async throws {
            let cache = cache(band: 10...110, march: 10...10)
            defer { cache.close() }
            cache.resetHighWaterForRestart()
            cache.declareTarget(88)
            let recorder = Recorder()
            let provider = makeProvider(cache: cache, recorder: recorder, producerBase: producerBase)
            #expect(await Self.onOwnThread { provider.mediaSegment(at: 50) != nil })
            if expecting.isEmpty { try await Task.sleep(nanoseconds: 200_000_000) }
            try await waitFor { recorder.all == expecting }
        }
        try await restartsAfterTheJump(producerBase: 50, expecting: [])
        try await restartsAfterTheJump(producerBase: 70, expecting: [111])
    }

    @Test("a forward jump onto a band that reaches the end of the title has no gap to fill")
    func bandReachingTheEndKeepsTheProducer() async throws {
        let cache = cache(band: 180...199, march: 15...23)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 185) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 186) != nil })
        #expect(recorder.all.isEmpty)
    }

    @Test("a step of one or two is the player reading on, not a jump")
    func readingOnIsNotAJump() async throws {
        let cache = cache(band: 26...40, march: 15...24)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 22) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 24) != nil })
        #expect(recorder.all.isEmpty)
    }

    @Test("a finished producer reaches no gap, however close its front")
    func finishedProducerIsMovedToTheGap() async throws {
        // The pump stopped at 130 (end of its source read), the band 120-135 sits on its front.
        let cache = cache(band: 120...135, march: 100...130)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 100,
                                    producerFinished: true)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 105) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 125) != nil })
        try await waitFor { recorder.all == [136] }
    }

    // MARK: - Backward

    @Test("a backward jump onto a short band restarts after it, not at the target")
    func backwardJumpOntoAShortBandRestartsAtTheGap() async throws {
        // AE#408's repro: a three-segment band at 38-40, the pump at 99-113. The target used to be the
        // restart point, which cut the band a second time while it was the only thing playing.
        let cache = cache(band: 38...40, march: 99...113)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 99)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 113) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 38) != nil })
        try await waitFor { recorder.all == [41] }
        #expect(provider.takeReadAheadRestart(41))
    }

    @Test("a backward jump onto a deep band no longer leaves the producer behind")
    func backwardJumpOntoADeepBandRestartsAtTheGap() async throws {
        // Head of the file resident through 20, pump at 300: AVPlayer asks for 21 only a few seconds
        // before it needs it, so the gap is filled now instead.
        let cache = cache(band: 0...20, march: 290...300)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = VideoSegmentProvider(
            cache: cache, segments: segments(400), codecsString: "hvc1", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 24.0, hdcpLevel: nil,
            sourceBitrate: 6_000_000,
            restartHandler: { [weak cache] idx in
                recorder.record(idx)
                cache?.store(index: idx, data: Data(repeating: 0x41, count: 8))
            },
            restartActivity: { false },
            activeProducerBase: { 290 },
            initialRestartIndex: 290,
            repositionWaitSlice: 0.05,
            repositionRideCapSeconds: 5.0,
            forwardBackpressureWaitSeconds: 0.3
        )

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 300) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 0) != nil })
        try await waitFor { recorder.all == [21] }
    }

    @Test("the Continuous-Audio handover refetch keeps the producer")
    func handoverRefetchKeepsTheProducer() async throws {
        // About eight segments back into what the active pump is still writing: the run reaches its
        // front, so the march itself fills the next index. A restart would re-arm the FLAC bridge.
        let cache = cache(band: 96...96, march: 96...108)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 96)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 106) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 98) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 99) != nil })
        #expect(recorder.all.isEmpty)
    }

    @Test("a backward jump onto content that is not resident still restarts at the target")
    func backwardJumpOffTheCacheRestartsAtTheTarget() async throws {
        let cache = cache(band: 120...135, march: 99...113)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 99)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 113) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 40) != nil })
        #expect(recorder.all.first == 40)
        #expect(!provider.takeReadAheadRestart(40), "a restart at the target is the seek itself")
    }

    // MARK: - A queued restart the consumer has moved past

    @Test("a newer jump's gap restart runs after the one already restarting")
    func newerJumpGapRestartRunsNext() async throws {
        // The first gap restart (136) is held in the handler while the consumer jumps on to a second
        // band (160-170). Once released, the second jump's own gap (171) runs after it.
        let cache = cache(band: 120...135, march: 15...23, otherBands: [160...170])
        defer { cache.close() }
        let recorder = Recorder()
        let gate = Gate()
        let entered = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15,
                                    beforeRestart: { entered.record(0); gate.wait() })

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        try await waitFor { entered.all.count == 1 }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 165) != nil })
        gate.release()
        try await waitFor { recorder.all == [136, 171] }
        #expect(provider.takeReadAheadRestart(171))
    }

    @Test("a queued gap restart is dropped when a later seek has moved the producer elsewhere")
    func gapRestartForAnAbandonedBandIsDropped() async throws {
        // The first jump's gap restart (136) holds the queue in the handler. A second jump onto another
        // band queues its gap (171). Before that runs, a seek off the cache restarts the producer at 60:
        // the queued 171 is stale and must not move the producer away from the new target.
        let cache = cache(band: 120...135, march: 15...23, otherBands: [160...170])
        defer { cache.close() }
        let recorder = Recorder()
        let gate = Gate()
        let entered = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15,
                                    beforeRestart: { entered.record(0); gate.wait() })

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        try await waitFor { entered.all.count == 1 }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 165) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 60) != nil })
        gate.release()
        await Self.onOwnThread { provider.drainResidentGapRestartsForTesting() }
        #expect(recorder.all == [60, 136])
        #expect(!provider.takeReadAheadRestart(171), "the dropped restart leaves no read-ahead mark")
    }

    @Test("a queued gap restart still runs when the consumer has reached the gap")
    func queuedGapRestartRunsWhenTheConsumerReachedTheGap() async throws {
        // PR #1282 review: two skips onto resident content. The first gap restart (136) is still
        // restarting when the second jump queues 171, and band 160-170 is served from disk at once,
        // so AVPlayer asks for 171 before the queue frees up. That request is what the restart is
        // for; dropping it left the anchor on a restart that never ran and parked the request.
        let cache = cache(band: 120...135, march: 15...23, otherBands: [160...170])
        defer { cache.close() }
        let recorder = Recorder()
        let gate = Gate()
        let entered = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15,
                                    beforeRestart: { entered.record(0); gate.wait() })

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        try await waitFor { entered.all.count == 1 }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 165) != nil })
        // The serve for 171 rides the held restart for repositionRideCapSeconds (5 s here). Releasing
        // from a waitFor on the cooperative pool missed that window in the full suite on a
        // one-thread pool (119-154 s runs in CI), so the release waits on a thread of its own.
        Thread.detachNewThread {
            while cache.targetIndex != 171 { usleep(1_000) }
            gate.release()
        }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 171) != nil })
        #expect(recorder.all == [136, 171])
    }

    @Test("a dropped gap restart gives the anchor back and decides the consumer's band again")
    func droppedGapRestartRestoresTheAnchorAndReaims() async throws {
        // PR #1282 review: three quick skips. The second jump's restart (171) queues behind the first
        // (136), and the third jump onto 175-176 reads 171 as the march, which would reach its gap
        // (177), so it queues nothing. When 171 is dropped the anchor goes back to 136, and the third
        // jump is decided again: its gap is far from a march at 136, so the producer goes to 177.
        let cache = cache(band: 120...135, march: 15...23, otherBands: [160...170, 175...176])
        defer { cache.close() }
        let recorder = Recorder()
        let gate = Gate()
        let entered = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15,
                                    beforeRestart: { entered.record(0); gate.wait() })

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        try await waitFor { entered.all.count == 1 }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 165) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 175) != nil })
        gate.release()
        try await waitFor { recorder.all.count >= 2 }
        await Self.onOwnThread { provider.drainResidentGapRestartsForTesting() }
        #expect(recorder.all == [136, 177])
        #expect(provider.takeReadAheadRestart(177))
        #expect(!provider.activeMarchCovers(171))
        #expect(provider.activeMarchCovers(175))
    }

    // MARK: - Merge review (high)

    @Test("a second jump onto the same band while its gap restart runs queues no second restart")
    func secondJumpOntoTheSameBandDuringTheRestartKeepsIt() async throws {
        // While the engine restarts it has no producer installed. Reading that as "nothing reaches
        // the gap" queued a second restart at 136, which tore down the first one's fresh producer.
        let cache = cache(band: 120...135, march: 15...23)
        defer { cache.close() }
        let recorder = Recorder()
        let gate = Gate()
        let entered = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15,
                                    beforeRestart: { entered.record(0); gate.wait() })

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        try await waitFor { entered.all.count == 1 }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 128) != nil })
        gate.release()
        await Self.onOwnThread { provider.drainResidentGapRestartsForTesting() }
        #expect(recorder.all.filter { $0 == 136 }.count == 1)
    }

    @Test("a band that ends at a folded index leaves the fold to the skip past the damage")
    func foldedGapIsLeftToTheFoldPath() async throws {
        let cache = cache(band: 120...135, march: 15...23)
        defer { cache.close() }
        cache.noteFolded(136..<137)
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        await Self.onOwnThread { provider.drainResidentGapRestartsForTesting() }
        #expect(recorder.all.isEmpty)
        #expect(!provider.takeReadAheadRestart(136))
    }

    @Test("a dropped gap restart gives back the anchor of a restart that ran, not a queued one's")
    func droppedGapRestartRollsBackToTheCommittedAnchor() async throws {
        // 136 is running, and two more jumps queue 171 and 186 behind it. The consumer then leaves
        // every band. Both queued restarts are dropped, and the anchor goes back to 136, the restart
        // that ran, never to 171, which only ever was another queued restart's eager anchor.
        let cache = cache(band: 120...135, march: 15...23, otherBands: [160...170, 180...185])
        defer { cache.close() }
        let recorder = Recorder()
        let gate = Gate()
        let entered = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15,
                                    beforeRestart: { entered.record(0); gate.wait() })

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 120) != nil })
        try await waitFor { entered.all.count == 1 }
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 165) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 182) != nil })
        // Off the bands: the consumer lands below every queued jump target.
        cache.declareTarget(100)
        gate.release()
        await Self.onOwnThread { provider.drainResidentGapRestartsForTesting() }
        #expect(recorder.all == [136])
        #expect(!provider.takeReadAheadRestart(171))
        #expect(!provider.takeReadAheadRestart(186))
        // The anchor is the restart that ran: its own output is covered, the dropped gaps are not.
        #expect(provider.activeMarchCovers(136))
        #expect(!provider.activeMarchCovers(160))
    }

    @Test("march coverage below the anchor needs a producer at the anchor")
    func coverageBelowTheAnchorNeedsTheProducerThere() async throws {
        // The band reaches 136, but the engine re-anchored its producer at 15 behind the provider's
        // back: a slow landing on 120 is not covered by a producer that is not at 136.
        let cache = cache(band: 120...135, march: 15...23)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = VideoSegmentProvider(
            cache: cache, segments: segments(200), codecsString: "hvc1", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 24.0, hdcpLevel: nil,
            sourceBitrate: 6_000_000,
            restartHandler: { recorder.record($0) },
            restartActivity: { false },
            activeProducerBase: { 15 },
            producerFinished: { false },
            initialRestartIndex: 136
        )
        #expect(!provider.activeMarchCovers(120))
    }

    // MARK: - Pure rules

    @Test("the decision: a gap before the end that the march will not reach")
    func decision() {
        #expect(VideoSegmentProvider.residentTargetNeedsProducerAtGap(
            gap: 136, segmentCount: 200, producerReachesGap: false))
        #expect(!VideoSegmentProvider.residentTargetNeedsProducerAtGap(
            gap: 131, segmentCount: 200, producerReachesGap: true))
        #expect(!VideoSegmentProvider.residentTargetNeedsProducerAtGap(
            gap: 200, segmentCount: 200, producerReachesGap: false))
        #expect(!VideoSegmentProvider.residentTargetNeedsProducerAtGap(
            gap: 136, segmentCount: 200, producerReachesGap: false, gapFolded: true))
    }

    @Test("a queued gap restart runs while the consumer is on the band or reading into the gap")
    func queuedRestartRule() {
        // Band from 120, gap 136, anchor still 136.
        #expect(VideoSegmentProvider.queuedGapRestartStillAimed(gap: 136, jumpTarget: 120, anchor: 136, consumerTarget: 125))
        #expect(VideoSegmentProvider.queuedGapRestartStillAimed(gap: 136, jumpTarget: 120, anchor: 136, consumerTarget: 136))
        #expect(VideoSegmentProvider.queuedGapRestartStillAimed(gap: 136, jumpTarget: 120, anchor: 136, consumerTarget: 138))
        #expect(!VideoSegmentProvider.queuedGapRestartStillAimed(gap: 136, jumpTarget: 120, anchor: 136, consumerTarget: 139))
        // Past that, a request the serve path waits on the queued gap for, up to the forward-wait window.
        #expect(VideoSegmentProvider.queuedGapRestartStillAimed(
            gap: 136, jumpTarget: 120, anchor: 136, consumerTarget: 144, consumerTargetResident: false))
        #expect(!VideoSegmentProvider.queuedGapRestartStillAimed(
            gap: 136, jumpTarget: 120, anchor: 136, consumerTarget: 145, consumerTargetResident: false))
        #expect(!VideoSegmentProvider.queuedGapRestartStillAimed(gap: 136, jumpTarget: 120, anchor: 136, consumerTarget: 119))
        // A newer restart took the anchor.
        #expect(!VideoSegmentProvider.queuedGapRestartStillAimed(gap: 136, jumpTarget: 120, anchor: 60, consumerTarget: 125))
    }

    @Test("march coverage below the anchor needs a resident run that reaches it")
    func coverageBelowTheAnchor() async throws {
        let cache = cache(band: 120...135, march: 15...23)
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)
        // Anchor 15: a hole below it is not covered, the march's own output and window are.
        #expect(!provider.activeMarchCovers(10))
        #expect(provider.activeMarchCovers(20))
        #expect(provider.activeMarchCovers(31))
        #expect(!provider.activeMarchCovers(32))
        #expect(!provider.activeMarchCovers(120))
    }
}
