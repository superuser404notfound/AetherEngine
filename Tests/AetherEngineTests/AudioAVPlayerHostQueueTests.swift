import Testing
import Foundation
import AVFoundation
import Combine
@testable import AetherEngine

/// AE#1288: the AVPlayer audio host queues the preloaded item on its AVQueuePlayer and crosses into it
/// without an end, against real WAV files.
@Suite("AVPlayer audio host queues the next item (AE#1288)", .serialized)
@MainActor
struct AudioAVPlayerHostQueueTests {

    private final class Counter { var value = 0 }

    private func loadedHost(seconds: Double = 1) async throws -> AudioAVPlayerHost {
        let host = AudioAVPlayerHost(ownsNowPlaying: false)
        try await host.load(url: try GaplessAudioFixture.writeWAV(seconds: seconds), startPosition: nil, httpHeaders: [:])
        try await waitFor { host.isReady }
        return host
    }

    @Test("queuedItemCrossesWithoutEnd: no end at the boundary, one crossing, the same player and session",
          .timeLimit(.minutes(3)))
    func queuedItemCrossesWithoutEnd() async throws {
        let host = try await loadedHost()
        defer { host.stop() }
        let player = host.avPlayer
        #if os(iOS) || os(tvOS) || os(visionOS)
        let session = host.nowPlayingSession
        #endif
        await host.enqueueNext(url: try GaplessAudioFixture.writeWAV(seconds: 4), httpHeaders: [:],
                               normalizationGainDB: nil, nowPlayingInfo: nil, externalMetadata: nil)
        #expect(host.avPlayer.items().count == 2)
        let crossings = Counter()
        var endBeforeCrossing = false
        // Read at the crossing itself: on a starved main actor even a 4 s item can be over before the next
        // line of this test runs.
        var endAtCrossing = false
        let sub = host.$crossedIntoNext.dropFirst().sink { _ in
            crossings.value += 1
            if host.didReachEnd { endAtCrossing = true }
        }
        defer { sub.cancel() }
        host.play()
        try await waitFor {
            if host.didReachEnd && crossings.value == 0 { endBeforeCrossing = true }
            return crossings.value > 0 || endBeforeCrossing
        }
        #expect(!endBeforeCrossing)
        #expect(crossings.value == 1)
        #expect(!endAtCrossing)
        // The second item is the last one, so its end is a real end.
        try await waitFor { host.didReachEnd }
        #expect(crossings.value == 1)
        #expect(host.avPlayer === player)
        #if os(iOS) || os(tvOS) || os(visionOS)
        #expect(host.nowPlayingSession === session)
        #endif
    }

    @Test("queuedItemCarriesItsOwnGainAndInfo: the queued item has its mix and Now Playing before it plays",
          .timeLimit(.minutes(3)))
    func queuedItemCarriesItsOwnGainAndInfo() async throws {
        let host = try await loadedHost(seconds: 3)
        defer { host.stop() }
        await host.enqueueNext(url: try GaplessAudioFixture.writeWAV(seconds: 1), httpHeaders: [:],
                               normalizationGainDB: -6, nowPlayingInfo: ["title": "B"], externalMetadata: nil)
        let queued = try #require(host.queuedItemForTesting)
        #expect(queued.audioMix != nil)
        #expect(host.queuedNowPlayingInfoForTesting?["title"] as? String == "B")
        #if os(iOS) || os(tvOS) || os(visionOS)
        #expect(queued.nowPlayingInfo?["title"] as? String == "B")
        #endif
        // The playing item keeps its own (none).
        #expect(host.normalizationReport == nil)
    }

    @Test("loadReplacesQueue: a load after enqueueNext leaves one item", .timeLimit(.minutes(3)))
    func loadReplacesQueue() async throws {
        let host = try await loadedHost(seconds: 3)
        defer { host.stop() }
        await host.enqueueNext(url: try GaplessAudioFixture.writeWAV(seconds: 1), httpHeaders: [:],
                               normalizationGainDB: nil, nowPlayingInfo: nil, externalMetadata: nil)
        #expect(host.avPlayer.items().count == 2)
        try await host.load(url: try GaplessAudioFixture.writeWAV(seconds: 1), startPosition: nil, httpHeaders: [:])
        #expect(host.avPlayer.items().count == 1)
        #expect(host.queuedItemForTesting == nil)
    }

    @Test("removeQueuedNext takes a queued item back before it plays", .timeLimit(.minutes(3)))
    func removeBeforeCrossing() async throws {
        let host = try await loadedHost(seconds: 3)
        defer { host.stop() }
        await host.enqueueNext(url: try GaplessAudioFixture.writeWAV(seconds: 1), httpHeaders: [:],
                               normalizationGainDB: nil, nowPlayingInfo: nil, externalMetadata: nil)
        #expect(host.removeQueuedNext())
        #expect(host.avPlayer.items().count == 1)
        #expect(host.queuedItemForTesting == nil)
    }

    @Test("a second enqueue replaces the queued item", .timeLimit(.minutes(3)))
    func secondEnqueueReplaces() async throws {
        let host = try await loadedHost(seconds: 3)
        defer { host.stop() }
        await host.enqueueNext(url: try GaplessAudioFixture.writeWAV(seconds: 1), httpHeaders: [:],
                               normalizationGainDB: nil, nowPlayingInfo: ["title": "B"], externalMetadata: nil)
        await host.enqueueNext(url: try GaplessAudioFixture.writeWAV(seconds: 1), httpHeaders: [:],
                               normalizationGainDB: nil, nowPlayingInfo: ["title": "C"], externalMetadata: nil)
        #expect(host.avPlayer.items().count == 2)
        #expect(host.queuedNowPlayingInfoForTesting?["title"] as? String == "C")
    }

    @Test("an item queued in the gap after the end still crosses, then ends as the last item", .timeLimit(.minutes(3)))
    func enqueueAfterEndStillCrosses() async throws {
        let host = try await loadedHost()
        defer { host.stop() }
        AudioAVPlayerHost.enqueueIgnoresEndPositionForTesting = true
        defer { AudioAVPlayerHost.enqueueIgnoresEndPositionForTesting = false }
        let crossings = Counter()
        var endBeforeCrossing = false
        let sub = host.$crossedIntoNext.dropFirst().sink { _ in crossings.value += 1 }
        defer { sub.cancel() }
        let nextURL = try GaplessAudioFixture.writeWAV(seconds: 1)
        host.beforeItemEndHandledForTesting = {
            host.beforeItemEndHandledForTesting = nil
            await host.enqueueNext(url: nextURL, httpHeaders: [:], normalizationGainDB: nil,
                                   nowPlayingInfo: nil, externalMetadata: nil)
        }
        defer { host.beforeItemEndHandledForTesting = nil }
        host.play()
        try await waitFor {
            if host.didReachEnd && crossings.value == 0 { endBeforeCrossing = true }
            return crossings.value > 0 || endBeforeCrossing
        }
        #expect(!endBeforeCrossing)
        #expect(crossings.value == 1)
        // The item it moved on to plays, and its own end is the real one.
        try await waitFor { host.didReachEnd }
        #expect(crossings.value == 1)
        #expect(host.queuedItemForTesting == nil)
    }

    @Test("enqueueNext refuses once the current item played to its end", .timeLimit(.minutes(3)))
    func enqueueAtEndIsRefused() async throws {
        let host = try await loadedHost()
        defer { host.stop() }
        host.play()
        try await waitFor { host.didReachEnd }
        await host.enqueueNext(url: try GaplessAudioFixture.writeWAV(seconds: 1), httpHeaders: [:],
                               normalizationGainDB: nil, nowPlayingInfo: nil, externalMetadata: nil)
        #expect(host.queuedItemForTesting == nil)
        #expect(host.avPlayer.items().count == 1)
    }
}
