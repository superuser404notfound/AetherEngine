import Testing
import Foundation
@testable import AetherEngine

/// AE#1217 device run: after a seek to 480 s and back to 60 s a retained band (seg120-135) stayed above
/// the active march. Every request inside the cache's min...max range took the interior-hole branch,
/// which waited only while `index - base <= forwardWaitWindow`. Nine segments into the march that was
/// false, so the request restarted the producer at the segment it was about to write: a `nativeScrub`
/// every ~8 s, `isSeeking` for each, and a stalled seek reported to the host.
@Suite(.timeLimit(.minutes(3)))
struct ProducerMarchCoverageTests {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var fired: [Int] = []
        func record(_ idx: Int) { lock.lock(); fired.append(idx); lock.unlock() }
        var all: [Int] { lock.lock(); defer { lock.unlock() }; return fired }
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

    private func makeProvider(cache: SegmentCache, recorder: Recorder, producerBase: Int) -> VideoSegmentProvider {
        VideoSegmentProvider(
            cache: cache, segments: segments(200), codecsString: "hvc1", supplementalCodecs: nil,
            resolution: (1920, 1080), videoRange: .sdr, frameRate: 24.0, hdcpLevel: nil,
            sourceBitrate: 6_000_000,
            restartHandler: { [weak cache] idx in
                recorder.record(idx)
                cache?.store(index: idx, data: Data(repeating: 0x41, count: 8))
            },
            restartActivity: { false },
            activeProducerBase: { producerBase },
            initialRestartIndex: producerBase,
            repositionWaitSlice: 0.05,
            repositionRideCapSeconds: 5.0,
            forwardBackpressureWaitSeconds: 0.3
        )
    }

    /// The band from the earlier seek, then a provider-fired restart at 15 that has written 15-23.
    private func deviceShapedCache() -> SegmentCache {
        let cache = SegmentCache(forwardWindow: 60, backwardWindow: 60,
                                 retentionBudgetBytes: 512 * 1024 * 1024)
        for i in 120...135 { cache.store(index: i, data: Data(repeating: 0xA1, count: 8)) }
        cache.resetHighWaterForRestart()
        for i in 15...23 { cache.store(index: i, data: Data(repeating: 0xA2, count: 8)) }
        return cache
    }

    @Test("AE#1217: the next segment of a march nine deep is waited for, not restarted")
    func nextSegmentOfALongMarchIsWaitedFor() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        // Kernel-scheduled thread, not a GCD timer: CI runners starve global-queue timers.
        Thread.detachNewThread {
            Thread.sleep(forTimeInterval: 0.03)
            cache.store(index: 24, data: Data(repeating: 0xA3, count: 8))
        }
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        #expect(await Self.onOwnThread { provider.mediaSegment(at: 24) != nil })
        #expect(recorder.all.isEmpty)
    }

    @Test("AE#1217: an index past the front's forward window inside the band's range still restarts")
    func farIndexInsideTheBandRangeRestarts() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)

        // Front 23 + window 8 = 31; 40 is a scrub the march would take minutes to reach.
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 40) != nil })
        #expect(recorder.all == [40])
    }

    @Test("AE#1217: coverage runs from the base to the write front plus the forward window")
    func coverageFollowsTheFront() {
        #expect(VideoSegmentProvider.producerMarchCovers(index: 24, base: 15, front: 23))
        #expect(VideoSegmentProvider.producerMarchCovers(index: 31, base: 15, front: 23))
        #expect(!VideoSegmentProvider.producerMarchCovers(index: 32, base: 15, front: 23))
        #expect(!VideoSegmentProvider.producerMarchCovers(index: 14, base: 15, front: 23))
        // Before its first write the front reads below the base; the base's own window still counts.
        #expect(VideoSegmentProvider.producerMarchCovers(index: 23, base: 15, front: -1))
    }

    @Test("AE#1217: a restart for the segment after the previous request is traced to read-ahead")
    func restartAfterTheBandIsReadAhead() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)
        // The player reads the band to its end, then asks for the next segment: device run, seg137.
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 135) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 136) != nil })
        #expect(recorder.all == [136])
        #expect(provider.takeReadAheadRestart(136))
        #expect(!provider.takeReadAheadRestart(136), "answers once")
    }

    @Test("AE#1494: a segment the server sends straight from disk continues the run as well")
    func restartAfterAFastPathHitIsReadAhead() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)
        #expect(provider.mediaSegmentURL(at: 135) != nil)
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 136) != nil })
        #expect(recorder.all == [136])
        #expect(provider.takeReadAheadRestart(136))
    }

    @Test("AE#1217: a restart for a jump is a scrub")
    func restartForAJumpIsAScrub() async {
        let cache = deviceShapedCache()
        defer { cache.close() }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, producerBase: 15)
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 23) != nil })
        #expect(await Self.onOwnThread { provider.mediaSegment(at: 60) != nil })
        #expect(recorder.all == [60])
        #expect(!provider.takeReadAheadRestart(60))
    }

    @Test("AE#1217: one or two past the previous request continue the run, nothing else does")
    func whatContinuesARun() {
        #expect(VideoSegmentProvider.requestContinuesRun(index: 33, previous: 32))
        #expect(VideoSegmentProvider.requestContinuesRun(index: 34, previous: 32))
        #expect(!VideoSegmentProvider.requestContinuesRun(index: 35, previous: 32))
        #expect(!VideoSegmentProvider.requestContinuesRun(index: 32, previous: 32))
        #expect(!VideoSegmentProvider.requestContinuesRun(index: 15, previous: 136))
        // A retry of the same segment stays what its first request was.
        #expect(VideoSegmentProvider.requestContinuesRun(index: 32, previous: 32, continuedBefore: true))
    }

    @Test("AE#1496: with two requests out, a retry of either one is no jump")
    func retryOfAnOlderOpenRequest() {
        var run = VideoSegmentProvider.RequestRun()
        run.request(59)
        run.served(59)
        for index in [60, 61, 60, 61, 60] { run.request(index) }
        #expect(run.continues(60) && run.continues(61))
        // The next segment still follows the newest request, not the retried one.
        run.served(60)
        run.served(61)
        run.request(63)
        #expect(run.continues(63))
    }

    @Test("AE#1496: a jump back to a segment that was served, or left behind by another jump, stays a jump")
    func jumpBackStaysAJump() {
        var run = VideoSegmentProvider.RequestRun()
        for index in [59, 60, 61] { run.request(index); run.served(index) }
        run.request(60)
        #expect(!run.continues(60))

        var left = VideoSegmentProvider.RequestRun()
        for index in [59, 60, 10, 60] { left.request(index) }
        #expect(!left.continues(60))

        // AVPlayer dropped 60 for 62 and played on. A jump back there is no retry.
        var dropped = VideoSegmentProvider.RequestRun()
        for index in [59, 60, 62, 63, 64, 65] { dropped.request(index); if index != 60 { dropped.served(index) } }
        dropped.request(60)
        #expect(!dropped.continues(60))
    }
}
