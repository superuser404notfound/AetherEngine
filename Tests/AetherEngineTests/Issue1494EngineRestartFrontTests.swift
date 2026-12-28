// AE#1494: after a long outage the engine revived the producer below the band the dead one had written.
// The provider kept reading the dead producer's front, so a hole inside the band counted as something the
// new producer would still write. That one was parked in front of the band, and playback froze at the hole.
import Foundation
import Testing
@testable import AetherEngine

private let witness = URL(fileURLWithPath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .appendingPathComponent("Fixtures/restart-witness-av.mp4")
private let witnessExists = FileManager.default.fileExists(atPath: witness.path)

@Suite("AE#1494: a restart the engine fires moves the provider's front", .timeLimit(.minutes(3)))
struct Issue1494EngineRestartFrontTests {

    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var fired: [Int] = []
        func record(_ idx: Int) { lock.lock(); fired.append(idx); lock.unlock() }
        var all: [Int] { lock.lock(); defer { lock.unlock() }; return fired }
    }

    private func makeProvider(cache: SegmentCache, recorder: Recorder, firstAnchor: Int,
                              producerBase: Int) -> VideoSegmentProvider {
        let segments = (0..<200).map { i in
            HLSVideoEngine.Segment(startPts: Int64(i) * 4000, endPts: Int64(i + 1) * 4000,
                                   startSeconds: Double(i) * 4.0, durationSeconds: 4.0)
        }
        return VideoSegmentProvider(
            cache: cache, segments: segments, codecsString: "avc1", supplementalCodecs: nil,
            resolution: (1280, 720), videoRange: .sdr, frameRate: 24.0, hdcpLevel: nil,
            sourceBitrate: 4_000_000,
            restartHandler: { [weak cache] idx in
                recorder.record(idx)
                cache?.store(index: idx, data: Data(repeating: 0x41, count: 8))
            },
            restartActivity: { false },
            activeProducerBase: { producerBase },
            initialRestartIndex: firstAnchor,
            repositionWaitSlice: 0.05,
            repositionRideCapSeconds: 5.0,
            forwardBackpressureWaitSeconds: 0.3
        )
    }

    /// The dead producer opened at `firstAnchor` and left everything through seg90 but seg75. The revived
    /// one opened at seg52 and parked after seg60. Returns the restarts the request for seg75 fired.
    private func restartsAtTheHole(firstAnchor: Int) async -> [Int] {
        let cache = SegmentCache(forwardWindow: 60, backwardWindow: 60, retentionBudgetBytes: 512 * 1024 * 1024)
        defer { cache.close() }
        for index in 40...90 where index != 75 { cache.store(index: index, data: Data(repeating: 0xA1, count: 8)) }
        let recorder = Recorder()
        let provider = makeProvider(cache: cache, recorder: recorder, firstAnchor: firstAnchor, producerBase: 52)
        provider.noteEngineRestart(at: 52)
        cache.resetHighWaterForRestart()
        for index in 52...60 { cache.store(index: index, data: Data(repeating: 0xA2, count: 8)) }
        return await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                _ = provider.mediaSegment(at: 75)
                continuation.resume(returning: recorder.all)
            }
        }
    }

    @Test("the request for the hole restarts a producer there")
    func holeIsRestarted() async {
        #expect(await restartsAtTheHole(firstAnchor: 0) == [75])
    }

    @Test("an anchor left above the revived producer does not hide the hole", arguments: [75, 80])
    func olderAnchorAboveTheRevive(firstAnchor: Int) async {
        #expect(await restartsAtTheHole(firstAnchor: firstAnchor) == [75])
    }

    @Test("an engine restart forgets how far the replaced producer had written",
          .enabled(if: witnessExists, "run Scripts/fetch-fixtures.sh to generate the witness clip"))
    func engineRestartResetsTheFront() throws {
        let engine = HLSVideoEngine(url: witness, dvModeAvailable: false)
        _ = try engine.start()
        defer { engine.stop() }
        let cache = try #require(engine.cache)
        cache.store(index: 5_000, data: Data(repeating: 1, count: 8))
        #expect(cache.highestStoredIndex == 5_000)
        engine.requestRestart(at: 0, authoritative: true)
        #expect(cache.highestStoredIndex < 5_000)
    }
}
