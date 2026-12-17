import Testing
import Foundation
import Combine
import CoreMedia
@testable import AetherEngine

/// AE#1288: the FFmpeg audio host continues into a handed-over next item on the same renderer
/// timeline, end to end against real FLAC decodes and a real renderer.
@Suite("Audio host joins the next item (AE#1288)", .serialized)
@MainActor
struct AudioPlaybackHostJoinTests {

    /// Every buffer the renderer was handed, in order, on the renderer timeline.
    private final class EnqueueLog: @unchecked Sendable {
        struct Entry { let pts: Double; let end: Double }
        private let lock = NSLock()
        private var entries: [Entry] = []
        func append(_ buffer: CMSampleBuffer) {
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer).seconds
            let end = pts + CMSampleBufferGetDuration(buffer).seconds
            lock.lock(); entries.append(Entry(pts: pts, end: end)); lock.unlock()
        }
        var all: [Entry] { lock.lock(); defer { lock.unlock() }; return entries }
    }

    private func openFLAC(seconds: Double) throws -> Demuxer {
        let demuxer = Demuxer()
        try demuxer.open(url: try GaplessAudioFixture.writeFLAC(seconds: seconds))
        return demuxer
    }

    /// A loaded host playing a FLAC (2 s by default) with a 1.5 s FLAC handed over as its next item.
    private func joiningHost(firstSeconds: Double, log: EnqueueLog?) async throws -> AudioPlaybackHost {
        let host = AudioPlaybackHost()
        try await host.load(demuxer: try openFLAC(seconds: firstSeconds), startPosition: nil, audioSourceStreamIndex: nil)
        if let log { host.setEnqueueObserverForTesting { log.append($0) } }
        let next = try openFLAC(seconds: 1.5)
        host.setNextSource(demuxer: next, audioStreamIndex: next.audioStreamIndex, normalizationGainDB: nil)
        // An open item's producer is built ahead of the join, on the main actor.
        try await waitFor { host.pendingNextIsBuiltForTesting }
        return host
    }

    private final class Counter {
        var value = 0
        /// `currentTime` and `duration` as a sink reacting to the crossing reads them.
        var timeAtCrossing: Double?
        var durationAtCrossing: Double?
        var clockAtCrossing: Double?
    }

    private func makeHost(firstSeconds: Double = 2, log: EnqueueLog? = nil)
        async throws -> (AudioPlaybackHost, Counter, Set<AnyCancellable>) {
        var cancellables = Set<AnyCancellable>()
        let host = try await joiningHost(firstSeconds: firstSeconds, log: log)
        let counter = Counter()
        host.$crossedIntoNext.dropFirst().sink { [weak host] _ in
            counter.value += 1
            if counter.timeAtCrossing == nil {
                counter.timeAtCrossing = host?.currentTime
                counter.durationAtCrossing = host?.duration
                counter.clockAtCrossing = host?.clockSecondsForTesting
            }
        }.store(in: &cancellables)
        return (host, counter, cancellables)
    }

    @Test("joinPublishesNoEnd: no end at the boundary, one crossing", .timeLimit(.minutes(3)))
    func joinPublishesNoEnd() async throws {
        let (host, crossings, cancellables) = try await makeHost()
        defer { host.stop(); _ = cancellables }
        var endSeenBeforeCrossing = false
        host.play()
        try await waitFor {
            if host.didReachEnd && crossings.value == 0 { endSeenBeforeCrossing = true }
            return crossings.value > 0 || endSeenBeforeCrossing
        }
        #expect(!endSeenBeforeCrossing)
        #expect(crossings.value == 1)
        #expect(!host.didReachEnd)
        try await waitFor { host.didReachEnd }
        #expect(crossings.value == 1)
    }

    @Test("firstSampleFollowsLast: item 2's first buffer starts where item 1's last ends", .timeLimit(.minutes(3)))
    func firstSampleFollowsLast() async throws {
        let log = EnqueueLog()
        let (host, crossings, cancellables) = try await makeHost(log: log)
        defer { host.stop(); _ = cancellables }
        host.play()
        try await waitFor { crossings.value > 0 || host.didReachEnd }
        let timeline = try #require(host.joinTimelineForTesting)
        let entries = log.all
        let oneSample = 1.0 / 44100
        let firstNext = try #require(entries.firstIndex { abs($0.pts - timeline.boundarySeconds) < oneSample })
        #expect(firstNext > 0)
        #expect(abs(entries[firstNext - 1].end - entries[firstNext].pts) <= oneSample)
        // Item 1 is 22 FLAC blocks of 4096 samples.
        #expect(abs(timeline.boundarySeconds - 22.0 * 4096 / 44100) <= oneSample)
        for i in 1..<entries.count {
            #expect(abs(entries[i - 1].end - entries[i].pts) <= oneSample, "hole or overlap before buffer \(i)")
        }
    }

    @Test("timeRestartsAtBoundary: time restarts at 0 and duration is item 2's", .timeLimit(.minutes(3)))
    func timeRestartsAtBoundary() async throws {
        let (host, crossings, cancellables) = try await makeHost()
        defer { host.stop(); _ = cancellables }
        let firstDuration = host.duration
        host.play()
        try await waitFor { crossings.value > 0 || host.didReachEnd }
        #expect(crossings.value == 1)
        // The tick runs every 250 ms on a main actor a loaded runner can starve, so the crossing is
        // seen late by an unknown amount. Either way the time published with it is the clock's distance
        // past the boundary, not the clock.
        let boundary = try #require(host.joinTimelineForTesting).boundarySeconds
        let timeAtCrossing = try #require(crossings.timeAtCrossing)
        let clockAtCrossing = try #require(crossings.clockAtCrossing)
        #expect(timeAtCrossing >= 0)
        #expect(abs(timeAtCrossing - (clockAtCrossing - boundary)) < 0.1)
        // Item 2 is 17 blocks of 4096 samples.
        #expect(abs(try #require(crossings.durationAtCrossing) - 17.0 * 4096 / 44100) < 0.05)
        #expect(abs(host.duration - firstDuration) > 0.3)
        try await waitFor { host.currentTime > 0.3 }
        // Item-relative. A timeline-axis time would sit a whole item 1 (2.04 s) above this. The slack
        // covers an end-of-media park pulling the clock back onto the last sample.
        let clock = try #require(host.clockSecondsForTesting)
        #expect(host.currentTime <= clock - boundary + 1.0)
    }

    @Test("seekBeforeBoundaryAfterDemuxJoin: item 1 plays on, the next item stays pending", .timeLimit(.minutes(3)))
    func seekBeforeBoundaryAfterDemuxJoin() async throws {
        // 7 s, under the loop's 8 s lead, so it is read in one burst and the loop switches at once. The
        // length is the margin for a runner that starves the main actor before the test looks. The
        // suites around this one hold it for seconds, Issue694's usleep among them.
        let (host, crossings, cancellables) = try await makeHost(firstSeconds: 7)
        defer { host.stop(); _ = cancellables }
        host.play()
        try await waitFor { host.joinCommitsForTesting == 1 }
        #expect(crossings.value == 0)
        let firstBoundary = try #require(host.joinTimelineForTesting).boundarySeconds
        await host.seek(to: 1.0)
        #expect(host.currentTime == 1.0)
        // Given back, not closed. The loop takes it again at item 1's end, from item 2's start.
        try await waitFor { host.joinCommitsForTesting == 2 }
        // The loop reads the remaining second of item 1 in one burst, long before the clock gets there.
        #expect(crossings.value == 0)
        let rejoined = try #require(host.joinTimelineForTesting)
        #expect(abs(rejoined.boundarySeconds - firstBoundary) < 1.0 / 44100)
        #expect(abs(rejoined.ptsOffsetSeconds - rejoined.boundarySeconds) < 1.0 / 44100)
        try await waitFor { crossings.value > 0 || host.didReachEnd }
        #expect(crossings.value == 1)
        try await waitFor { host.didReachEnd }
        #expect(crossings.value == 1)
    }

    @Test("pauseAcrossBoundary: a pause just before the boundary, then resume, crosses once", .timeLimit(.minutes(3)))
    func pauseAcrossBoundary() async throws {
        let (host, crossings, cancellables) = try await makeHost()
        defer { host.stop(); _ = cancellables }
        host.play()
        try await waitFor { host.joinTimelineForTesting != nil }
        let boundary = try #require(host.joinTimelineForTesting).boundarySeconds
        try await waitFor { (host.clockSecondsForTesting ?? 0) >= boundary - 0.05 }
        host.pause()
        let pausedAt = host.clockSecondsForTesting ?? 0
        try await Task.sleep(for: .milliseconds(400))
        if pausedAt < boundary { #expect(crossings.value == 0) }
        host.play()
        try await waitFor { crossings.value > 0 || host.didReachEnd }
        #expect(crossings.value == 1)
        try await waitFor { host.currentTime > 0.3 || host.didReachEnd }
        #expect(host.currentTime <= (host.clockSecondsForTesting ?? 0) - boundary + 1.0)
        #expect(crossings.value == 1)
    }

    @Test("secondItemEndsWithEnd: no next source after item 2, so it ends", .timeLimit(.minutes(3)))
    func secondItemEndsWithEnd() async throws {
        let (host, crossings, cancellables) = try await makeHost()
        defer { host.stop(); _ = cancellables }
        host.play()
        try await waitFor { host.didReachEnd }
        #expect(crossings.value == 1)
        // The clock parks on item 2's last sample; the published time gets there on a later tick.
        try await waitFor { abs(host.currentTime - host.duration) < 0.1 }
    }

    @Test("clearNextSource hands back an untaken source", .timeLimit(.minutes(3)))
    func clearNextSourceReturnsDemuxer() async throws {
        let (host, crossings, cancellables) = try await makeHost()
        defer { host.stop(); _ = cancellables }
        let cleared = try #require(host.clearNextSource())
        cleared.close()
        #expect(host.clearNextSource() == nil)
        host.play()
        try await waitFor { host.didReachEnd }
        #expect(crossings.value == 0)
    }

    // MARK: - Engine

    private final class StepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [PreloadPreparationStep] = []
        func append(_ step: PreloadPreparationStep) { lock.lock(); steps.append(step); lock.unlock() }
        var all: [PreloadPreparationStep] { lock.lock(); defer { lock.unlock() }; return steps }
    }

    private func engineSession(_ url: URL, autoplay: Bool, headers: [String: String] = [:]) async throws
        -> AetherEngine {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = autoplay
        options.httpHeaders = headers
        options.preferredDecodePath = .software
        _ = try await engine.load(url: url, options: options)
        #expect(engine.playbackBackend == .audio)
        return engine
    }

    @Test("the engine hands a gapless item to the host and advances at the crossing", .timeLimit(.minutes(3)),
          arguments: [[String: String](), ["Authorization": "Bearer b"]])
    func engineAdvancesAtCrossing(itemHeaders: [String: String]) async throws {
        let sessionHeaders = ["Authorization": "Bearer a"]
        let engine = try await engineSession(try GaplessAudioFixture.writeFLAC(seconds: 2), autoplay: false,
                                             headers: sessionHeaders)
        defer { engine.stop() }
        var advanced: [String] = []
        var states: [PlaybackState] = []
        var cancellables = Set<AnyCancellable>()
        engine.didAdvanceToPreloaded.sink { advanced.append($0) }.store(in: &cancellables)
        engine.$state.sink { states.append($0) }.store(in: &cancellables)
        let discarded = StepLog()
        engine.preloadPreparationObserverForTesting = { discarded.append($0) }
        let nextURL = try GaplessAudioFixture.writeFLAC(seconds: 1.5)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b", httpHeaders: itemHeaders,
                                       normalizationGainDB: -6.5, nowPlayingInfo: ["title": "B"]))
        try await waitFor { engine.preloadedNext != .preparing(token: "b") }
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        #expect(engine.preparedNext == nil)
        #expect(engine.audioHost?.hasPendingNextForTesting == true)
        engine.play()
        try await waitFor { !advanced.isEmpty || states.contains(.ended) }
        #expect(advanced == ["b"])
        #expect(engine.preloadedNext == .none)
        #expect(abs(engine.duration - 17.0 * 4096 / 44100) < 0.05)
        #expect(engine.activeAudioDecoder != nil)
        #expect(!engine.audioTracks.isEmpty)
        #expect(!states.contains(.ended))
        #expect(engine.pendingAudioNowPlayingInfo["title"] as? String == "B")
        // Reloads, the tap and the request headers now open the item that plays.
        #expect(engine.loadedURL == nextURL)
        #expect(engine.loadedOptions.normalizationGainDB == -6.5)
        // Empty item headers inherit the session's. An item's own headers become the session's.
        let expectedHeaders = itemHeaders.isEmpty ? sessionHeaders : itemHeaders
        #expect(engine.loadedOptions.httpHeaders == expectedHeaders)
        #expect(engine.sessionRequestHeaders.current == expectedHeaders)
        // The item that just started is not reported as thrown away.
        #expect(!discarded.all.contains(.discarded(token: "b")))
    }

    // MARK: - A committed join is final

    /// A 5 s first item, read in one burst, so the loop commits to the next one right after play and
    /// the test has seconds to act before the crossing.
    private func committedSession() async throws
        -> (AetherEngine, URL, () -> [String], () -> [PlaybackState], Set<AnyCancellable>) {
        let engine = try await engineSession(try GaplessAudioFixture.writeFLAC(seconds: 5), autoplay: false)
        final class Box { var advanced: [String] = []; var states: [PlaybackState] = [] }
        let box = Box()
        var cancellables = Set<AnyCancellable>()
        engine.didAdvanceToPreloaded.sink { box.advanced.append($0) }.store(in: &cancellables)
        engine.$state.sink { box.states.append($0) }.store(in: &cancellables)
        let nextURL = try GaplessAudioFixture.writeFLAC(seconds: 1.5)
        engine.preloadNext(PreloadItem(url: nextURL, token: "b"))
        try await waitFor { engine.preloadedNext != .preparing(token: "b") }
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        try await waitFor { engine.audioHost?.pendingNextIsBuiltForTesting == true }
        engine.play()
        try await waitFor { (engine.audioHost?.joinCommitsForTesting ?? 0) >= 1 }
        return (engine, nextURL, { box.advanced }, { box.states }, cancellables)
    }

    @Test("replaceAfterCommitIsRefused: a replacing preload after the commit returns false", .timeLimit(.minutes(3)))
    func replaceAfterCommitIsRefused() async throws {
        let (engine, nextURL, advanced, states, cancellables) = try await committedSession()
        defer { engine.stop(); _ = cancellables }
        #expect(engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "c")) == false)
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        try await waitFor { !advanced().isEmpty || states().contains(.ended) }
        #expect(advanced() == ["b"])
        #expect(!states().contains(.ended))
        #expect(engine.loadedURL == nextURL)
    }

    @Test("cancelAfterCommitIsRefused: a cancel after the commit returns false and the item plays", .timeLimit(.minutes(3)))
    func cancelAfterCommitIsRefused() async throws {
        let (engine, _, advanced, states, cancellables) = try await committedSession()
        defer { engine.stop(); _ = cancellables }
        #expect(engine.cancelPreloadedNext() == false)
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        #expect(engine.audioJoinHandover?.item.token == "b")
        try await waitFor { !advanced().isEmpty || states().contains(.ended) }
        #expect(advanced() == ["b"])
        #expect(!states().contains(.ended))
        // After the crossing the slot is empty, so a cancel has nothing to refuse.
        #expect(engine.cancelPreloadedNext() == true)
    }

    @Test("a cancel racing the commit is refused when the commit lands first", .timeLimit(.minutes(3)))
    func cancelRacingTheCommitIsRefused() async throws {
        let engine = try await engineSession(try GaplessAudioFixture.writeFLAC(seconds: 5), autoplay: false)
        defer { engine.stop() }
        var advanced: [String] = []
        var states: [PlaybackState] = []
        var cancellables = Set<AnyCancellable>()
        engine.didAdvanceToPreloaded.sink { advanced.append($0) }.store(in: &cancellables)
        engine.$state.sink { states.append($0) }.store(in: &cancellables)
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1.5), token: "b"))
        try await waitFor { engine.preloadedNext != .preparing(token: "b") }
        try await waitFor { engine.audioHost?.pendingNextIsBuiltForTesting == true }
        // The engine has decided to withdraw. Hold it there until the loop commits, which needs no
        // main actor once the producer is built, so the host's answer is the only thing left to decide.
        let host = try #require(engine.audioHost)
        engine.beforeHandoverWithdrawForTesting = {
            for _ in 0..<6000 where host.joinCommitsForTesting == 0 { usleep(5_000) }
        }
        engine.play()
        #expect(engine.cancelPreloadedNext() == false)
        engine.beforeHandoverWithdrawForTesting = nil
        #expect(host.joinCommitsForTesting == 1)
        #expect(engine.audioJoinHandover?.item.token == "b")
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        try await waitFor { !advanced.isEmpty || states.contains(.ended) }
        #expect(advanced == ["b"])
        #expect(!states.contains(.ended))
    }

    @Test("seekBackAfterCommitKeepsCommittedItem: a seek into the first item retakes the same next item",
          .timeLimit(.minutes(3)))
    func seekBackAfterCommitKeepsCommittedItem() async throws {
        let (engine, _, advanced, states, cancellables) = try await committedSession()
        defer { engine.stop(); _ = cancellables }
        await engine.seek(to: 1.0)
        // Pending again but still committed, so it cannot be withdrawn or replaced.
        #expect(engine.cancelPreloadedNext() == false)
        #expect(engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "c")) == false)
        try await waitFor { (engine.audioHost?.joinCommitsForTesting ?? 0) >= 2 }
        try await waitFor { !advanced().isEmpty || states().contains(.ended) }
        #expect(advanced() == ["b"])
        #expect(!states().contains(.ended))
    }

    @Test("cancelPreloadedNext reaches the host", .timeLimit(.minutes(3)))
    func cancelReachesHost() async throws {
        let engine = try await engineSession(try GaplessAudioFixture.writeFLAC(seconds: 2), autoplay: false)
        defer { engine.stop() }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1.5), token: "b"))
        try await waitFor { engine.preloadedNext != .preparing(token: "b") }
        #expect(engine.audioHost?.hasPendingNextForTesting == true)
        engine.cancelPreloadedNext()
        #expect(engine.audioHost?.hasPendingNextForTesting == false)
        #expect(engine.preloadedNext == .none)
    }
}
