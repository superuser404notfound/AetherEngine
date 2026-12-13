import Foundation
import Testing
@testable import AetherEngine

@Suite("VOD startup and seek tuning", .timeLimit(.minutes(3)))
struct VODSeekTuningTests {

    @Test("vodSegmentDuration clamps finite values to 1...6 and ignores non-finite values")
    func segmentDurationClamp() {
        #expect(AetherEngine.clampedSegmentDuration(0.25) == 1)
        #expect(AetherEngine.clampedSegmentDuration(1) == 1)
        #expect(AetherEngine.clampedSegmentDuration(2.5) == 2.5)
        #expect(AetherEngine.clampedSegmentDuration(6) == 6)
        #expect(AetherEngine.clampedSegmentDuration(12) == 6)
        #expect(AetherEngine.clampedSegmentDuration(.nan) == HLSVideoEngine.targetSegmentDuration)
        #expect(AetherEngine.clampedSegmentDuration(.infinity) == HLSVideoEngine.targetSegmentDuration)
    }

    @Test("shortSegmentFloorSeconds follows the target cut without exceeding upstream minimum")
    func shortSegmentFloorFollowsTarget() {
        #expect(HLSVideoEngine.shortSegmentFloorSeconds(target: 4.0) == HLSVideoEngine.minSegmentDurationSeconds)
        #expect(HLSVideoEngine.shortSegmentFloorSeconds(target: 2.0) == 1.0)
        #expect(HLSVideoEngine.shortSegmentFloorSeconds(target: 1.0) == 0.5)
    }

    @Test("sourceTailPrefetchBytes clamps to 64 KB...4 MB")
    func tailPrefetchClamp() {
        #expect(AetherEngine.clampedTailPrefetchBytes(0) == 64 * 1024)
        #expect(AetherEngine.clampedTailPrefetchBytes(64 * 1024) == 64 * 1024)
        #expect(AetherEngine.clampedTailPrefetchBytes(512 * 1024) == 512 * 1024)
        #expect(AetherEngine.clampedTailPrefetchBytes(8 * 1024 * 1024) == 4 * 1024 * 1024)
    }

    @Test("resumed open bounds the first fetch only for non-zero VOD starts without a held connection")
    func resumedFirstFetchPolicy() {
        let base = DemuxerOpenProfile.playback
        #expect(base.withFirstFetchBoundedForResume(at: nil, held: false, live: false).boundedInitialFetch == nil)
        #expect(base.withFirstFetchBoundedForResume(at: 0, held: false, live: false).boundedInitialFetch == nil)
        #expect(base.withFirstFetchBoundedForResume(at: 120, held: true, live: false).boundedInitialFetch == nil)
        #expect(base.withFirstFetchBoundedForResume(at: 120, held: false, live: true).boundedInitialFetch == nil)
        #expect(base.withFirstFetchBoundedForResume(at: 120, held: false, live: false).boundedInitialFetch
                == DemuxerOpenProfile.resumedFirstFetchBytes)

        var preset = base
        let customLimit: Int64 = 1024 * 1024
        preset.boundedInitialFetch = customLimit
        #expect(preset.withFirstFetchBoundedForResume(at: 120, held: false, live: false).boundedInitialFetch
                == customLimit)
    }

    @Test("PromptStartFill measures fill rate across contiguous growth and resets on discontinuity")
    func promptStartFillRate() {
        var fill = PromptStartFill()
        #expect(fill.rate == nil)

        fill.loaded([(0, 1.0)], now: 10.0)
        #expect(fill.rate == nil)

        // +1.0 s of media in 0.25 s of wall time -> 4.0x fill rate.
        fill.loaded([(0, 2.0)], now: 10.25)
        #expect(fill.rate == 4.0)

        // Disjoint landing resets the stretch and clears the prior rate.
        fill.loaded([(120.0, 121.0)], now: 11.0)
        #expect(fill.rate == nil)

        fill.loaded([(120.0, 122.5)], now: 11.5)
        #expect(fill.rate == 3.0)

        fill.spend()
        #expect(fill.isSpent)

        fill.emptied()
        #expect(!fill.isSpent)
        #expect(fill.rate == nil)
    }

    @Test("VODPromptStart starts only when enabled, unspent, holding, non-live, buffered, and filling fast")
    func promptStartDecisionGate() {
        #expect(VODPromptStart.shouldStart(
            enabled: true, isSpent: false, isWaitingToMinimizeStalls: true,
            itemIsLive: false, playbackBufferEmpty: false,
            bufferedAheadSeconds: 1.5, fillRate: 1.5))

        #expect(!VODPromptStart.shouldStart(
            enabled: false, isSpent: false, isWaitingToMinimizeStalls: true,
            itemIsLive: false, playbackBufferEmpty: false,
            bufferedAheadSeconds: 2.0, fillRate: 5.0))
        #expect(!VODPromptStart.shouldStart(
            enabled: true, isSpent: true, isWaitingToMinimizeStalls: true,
            itemIsLive: false, playbackBufferEmpty: false,
            bufferedAheadSeconds: 2.0, fillRate: 5.0))
        #expect(!VODPromptStart.shouldStart(
            enabled: true, isSpent: false, isWaitingToMinimizeStalls: false,
            itemIsLive: false, playbackBufferEmpty: false,
            bufferedAheadSeconds: 2.0, fillRate: 5.0))
        #expect(!VODPromptStart.shouldStart(
            enabled: true, isSpent: false, isWaitingToMinimizeStalls: true,
            itemIsLive: true, playbackBufferEmpty: false,
            bufferedAheadSeconds: 2.0, fillRate: 5.0))
        #expect(!VODPromptStart.shouldStart(
            enabled: true, isSpent: false, isWaitingToMinimizeStalls: true,
            itemIsLive: false, playbackBufferEmpty: true,
            bufferedAheadSeconds: 2.0, fillRate: 5.0))
        #expect(!VODPromptStart.shouldStart(
            enabled: true, isSpent: false, isWaitingToMinimizeStalls: true,
            itemIsLive: false, playbackBufferEmpty: false,
            bufferedAheadSeconds: 1.4, fillRate: 5.0))
        #expect(!VODPromptStart.shouldStart(
            enabled: true, isSpent: false, isWaitingToMinimizeStalls: true,
            itemIsLive: false, playbackBufferEmpty: false,
            bufferedAheadSeconds: 2.0, fillRate: 1.4))
        #expect(!VODPromptStart.shouldStart(
            enabled: true, isSpent: false, isWaitingToMinimizeStalls: true,
            itemIsLive: false, playbackBufferEmpty: false,
            bufferedAheadSeconds: 2.0, fillRate: nil))
    }
}
