import Testing
import Foundation
import Combine
import CoreMedia
import AVFoundation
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

    private func openFLAC(seconds: Double, silent: Bool = false) throws -> Demuxer {
        let demuxer = Demuxer()
        try demuxer.open(url: try GaplessAudioFixture.writeFLAC(seconds: seconds, silent: silent))
        return demuxer
    }

    /// A loaded host playing a FLAC (2 s by default) with a 1.5 s FLAC handed over as its next item.
    /// With `reopen`, the next item is handed over the way a network item is, as a URL the demux loop
    /// opens at the join. Here it is a local file, so the test needs no server.
    private func joiningHost(firstSeconds: Double, nextSeconds: Double = 1.5, reopen: Bool = false,
                             log: EnqueueLog?) async throws -> AudioPlaybackHost {
        let host = AudioPlaybackHost()
        try await host.load(demuxer: try openFLAC(seconds: firstSeconds), startPosition: nil, audioSourceStreamIndex: nil)
        if let log { host.setEnqueueObserverForTesting { log.append($0) } }
        if reopen {
            let url = try GaplessAudioFixture.writeFLAC(seconds: nextSeconds)
            host.setNextSource(.reopen(PreloadReopen(url: url, httpHeaders: [:], profile: .playback)),
                               audioStreamIndex: 0, normalizationGainDB: nil)
            return host
        }
        // A long item is silent, which is the cheap kind to write.
        let next = try openFLAC(seconds: nextSeconds, silent: nextSeconds > 10)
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

    private func makeHost(firstSeconds: Double = 2, nextSeconds: Double = 1.5, reopen: Bool = false,
                          log: EnqueueLog? = nil)
        async throws -> (AudioPlaybackHost, Counter, Set<AnyCancellable>) {
        var cancellables = Set<AnyCancellable>()
        let host = try await joiningHost(firstSeconds: firstSeconds, nextSeconds: nextSeconds, reopen: reopen,
                                         log: log)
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
        // A 60 s second item, so a crossing the 250 ms tick makes late still comes well before the one
        // the end path forces at item 2's end. Behind a 1.5 s item the main actor was held past it on CI
        // (crossed 1.58 s after the boundary, prep commit ebb77cd45), and behind an 8 s one a full run
        // crossed 7.04 s late. The test seeks to the end instead of playing up to it.
        let (host, crossings, cancellables) = try await makeHost(nextSeconds: 60)
        defer { host.stop(); _ = cancellables }
        var endSeenBeforeCrossing = false
        host.play()
        try await waitFor {
            if host.didReachEnd && crossings.value == 0 { endSeenBeforeCrossing = true }
            return crossings.value > 0 || endSeenBeforeCrossing
        }
        #expect(!endSeenBeforeCrossing)
        #expect(crossings.value == 1)
        // At item 1's boundary, not at item 2's end, where the end path forces a crossing of its own.
        // Read at the crossing, not here: on the one-thread CI pool the test resumed after the second
        // item had ended too (main d954705f8). The end path crosses at item 2's end, 60 s on.
        let boundary = try #require(host.joinTimelineForTesting).boundarySeconds
        let clock = try #require(crossings.clockAtCrossing)
        #expect(clock - boundary < 50, "crossed \(clock - boundary) s after the boundary")
        await host.seek(to: 59)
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

    /// No hole and no overlap anywhere in what the renderer was handed.
    private func expectContiguous(_ entries: [EnqueueLog.Entry]) {
        #expect(entries.count > 1)
        let oneSample = 1.0 / 44100
        for i in entries.indices.dropFirst() {
            #expect(abs(entries[i - 1].end - entries[i].pts) <= oneSample, "hole or overlap before buffer \(i)")
        }
    }

    @Test("reopenJoinIsGapless: a network-style item the loop opens at the join follows without a gap",
          .timeLimit(.minutes(3)))
    func reopenJoinIsGapless() async throws {
        // 7 s, read in one burst, so the open at the join has the whole item's queued tail to finish in.
        // Behind a 2 s item the open and the producer build, which waits for the main actor, outlasted
        // the tail once in a full run, and the item then starts where the clock stands.
        let log = EnqueueLog()
        let (host, crossings, cancellables) = try await makeHost(firstSeconds: 7, reopen: true, log: log)
        defer { host.stop(); _ = cancellables }
        #expect(host.hasPendingNextForTesting)
        #expect(!host.pendingNextHoldsOpenDemuxerForTesting)
        host.play()
        try await waitFor { crossings.value > 0 || host.didReachEnd }
        #expect(crossings.value == 1)
        let timeline = try #require(host.joinTimelineForTesting)
        // Item 1 is 76 FLAC blocks of 4096 samples.
        #expect(abs(timeline.boundarySeconds - 76.0 * 4096 / 44100) <= 1.0 / 44100)
        expectContiguous(log.all)
        try await waitFor { host.didReachEnd }
        #expect(crossings.value == 1)
    }

    @Test("reopenGivenBackBySeekClosesReader: a seek gives a reopened item back as a reopen, closed",
          .timeLimit(.minutes(3)))
    func reopenGivenBackBySeekClosesReader() async throws {
        // 7 s, read in one burst, so the loop opens and commits to the next item long before the crossing.
        let log = EnqueueLog()
        let (host, crossings, cancellables) = try await makeHost(firstSeconds: 7, reopen: true, log: log)
        defer { host.stop(); _ = cancellables }
        host.play()
        try await waitFor { host.joinCommitsForTesting == 1 }
        #expect(crossings.value == 0)
        let opened = try #require(host.aheadDemuxerForTesting)
        let firstBoundary = try #require(host.joinTimelineForTesting).boundarySeconds
        await host.seek(to: 1.0)
        // Pending again as a URL to open at the join. The reader the loop opened holds no connection.
        // Read from the revert itself: the loop reads the 6 s left in one burst and can retake the item
        // before this line runs, so the pending state may already be gone (seen on CI).
        #expect(host.lastSeekRevertForTesting == .reopen)
        // The demux loop closes it on its own thread, on its next pass.
        try await waitFor { opened.isCloseRequestedForTesting }
        try await waitFor { host.joinCommitsForTesting == 2 }
        #expect(host.aheadDemuxerForTesting !== opened)
        let rejoined = try #require(host.joinTimelineForTesting)
        #expect(abs(rejoined.boundarySeconds - firstBoundary) < 1.0 / 44100)
        try await waitFor { crossings.value > 0 || host.didReachEnd }
        #expect(crossings.value == 1)
        try await waitFor { host.didReachEnd }
        // Found by the jump back to 1 s, not by a count taken later. The loop can enqueue all of the 7.5 s
        // after the seek inside its 8 s lead before the test reads the log, and a count taken then left
        // one buffer to check (seen once in a run of the three suites).
        let all = log.all
        let seekStart = all.indices.dropFirst().last { all[$0].pts < all[$0 - 1].end - 0.5 } ?? 0
        expectContiguous(Array(all[seekStart...]))
    }

    @Test("seekRevertingAParkedReopenRead: a seek takes back a network item whose read is parked, playback goes on",
          .timeLimit(.minutes(3)))
    func seekRevertingAParkedReopenRead() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        // About 1.7 s of the next item, past the 128 KB the open probes, then the origin goes quiet with
        // the connection open, so the loop's read on it parks inside `av_read_frame`. The reader gives
        // up on a quiet connection after 20 s, and the seek comes long before.
        let nextFile = try GaplessAudioFixture.writeFLAC(seconds: 3)
        origin.serve("/next.flac", try Data(contentsOf: nextFile), contentType: "audio/flac")
        origin.hold("/next.flac", at: 300_000)
        var profile = DemuxerOpenProfile.playback
        // FLAC states its format in STREAMINFO, and the stream info pass would read past the held bytes.
        profile.skipStreamInfo = true
        let host = AudioPlaybackHost()
        // 4 s, so with the next item's 1.7 s the loop stays inside its 8 s lead and reads on into the
        // held bytes instead of waiting for the clock.
        try await host.load(demuxer: try openFLAC(seconds: 4), startPosition: nil, audioSourceStreamIndex: nil)
        defer { host.stop() }
        host.setNextSource(.reopen(PreloadReopen(url: URL(string: "\(origin.baseURL)/next.flac")!,
                                                 httpHeaders: [:], profile: profile)),
                           audioStreamIndex: 0, normalizationGainDB: nil)
        host.play()
        try await waitFor { host.joinCommitsForTesting == 1 }
        let opened = try #require(host.aheadDemuxerForTesting)
        // The loop read the held frames and parks inside the next read.
        try await waitFor { opened.isReadInFlightForTesting }
        #expect(host.aheadForTesting)
        await host.seek(to: 1.0)
        // From the revert, not the pending state: the loop can retake the item before this line runs.
        #expect(host.lastSeekRevertForTesting == .reopen)
        // The loop leaves the woken read and closes the reader itself.
        try await waitFor { opened.isCloseRequestedForTesting }
        // Closed after the loop left the read. A close under a running read fails it, and a failed read
        // is a playback error. FLAC's parser happens to hand the buffered frame back instead, so the
        // fixture shows the close's timing, not the error.
        #expect(!opened.markedClosedDuringReadForTesting)
        try await waitFor { host.currentTime > 1.6 || host.failure != nil || host.didReachEnd }
        #expect(host.failure == nil)
        #expect(host.currentTime > 1.6)
        #expect(host.currentTime < 4)
    }

    @Test("a next item on another audio route is not joined, the current one ends", .timeLimit(.minutes(3)))
    func otherRouteIsNotJoined() async throws {
        let (host, crossings, cancellables) = try await makeHost(reopen: true)
        defer { host.stop(); _ = cancellables }
        // Built at the join, so the route shows only there.
        host.joinRouteOverrideForTesting = (.pcm, true)
        host.play()
        try await waitFor { host.didReachEnd || crossings.value > 0 }
        #expect(crossings.value == 0)
        #expect(host.joinCommitsForTesting == 0)
        #expect(host.didReachEnd)
    }

    @Test("routesJoin: no join on the bitstream route, even into the same one", .timeLimit(.minutes(3)))
    func bitstreamRoutesNeverJoin() {
        let bursts = SoftwareAtmosRoute.bitstream(sampleRate: 48_000)
        #expect(AudioPlaybackHost.routesJoin(current: (.pcm, false), next: (.pcm, false)))
        #expect(!AudioPlaybackHost.routesJoin(current: (bursts, false), next: (bursts, false)))
        #expect(!AudioPlaybackHost.routesJoin(current: (bursts, false), next: (.pcm, false)))
        #expect(!AudioPlaybackHost.routesJoin(current: (.pcm, false), next: (bursts, false)))
        #expect(!AudioPlaybackHost.routesJoin(current: nil, next: (bursts, false)))
    }

    @Test("an item on the bitstream route ends without a join into the next one on it", .timeLimit(.minutes(3)))
    func bitstreamCurrentRefusesJoin() async throws {
        let host = AudioPlaybackHost()
        defer { host.stop() }
        // Both items read as bursts at the same rate, the one case a route comparison alone would join.
        let bursts = SoftwareAtmosRoute.bitstream(sampleRate: 44_100)
        host.loadedRouteOverrideForTesting = bursts
        host.joinRouteOverrideForTesting = (bursts, false)
        try await host.load(demuxer: try openFLAC(seconds: 2), startPosition: nil, audioSourceStreamIndex: nil)
        var refusedEarly = false
        host.nextItemJoinsAsFallback = { _ in refusedEarly = true }
        let next = try openFLAC(seconds: 1.5)
        host.setNextSource(demuxer: next, audioStreamIndex: next.audioStreamIndex, normalizationGainDB: nil)
        try await waitFor { host.pendingNextIsBuiltForTesting }
        #expect(refusedEarly)
        host.play()
        try await waitFor { host.didReachEnd || host.failure != nil }
        #expect(host.joinCommitsForTesting == 0)
        #expect(host.didReachEnd)
        #expect(host.failure == nil)
    }

    @Test("a network next item whose origin dropped to one request is not opened at the join",
          .timeLimit(.minutes(3)))
    func serialOriginIsNotReopened() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/next.flac", try Data(contentsOf: try GaplessAudioFixture.writeFLAC(seconds: 1.5)),
                     contentType: "audio/flac")
        let url = try #require(URL(string: "\(origin.baseURL)/next.flac"))
        let host = AudioPlaybackHost()
        try await host.load(demuxer: try openFLAC(seconds: 2), startPosition: nil, audioSourceStreamIndex: nil)
        defer { host.stop() }
        host.setNextSource(.reopen(PreloadReopen(url: url, httpHeaders: [:], profile: .playback)),
                           audioStreamIndex: 0, normalizationGainDB: nil)
        // As a 429 on the playing item would leave it, after the preparation chose the reopen.
        OriginRequestBudget.shared.setHostLimit(1, for: url)
        defer { OriginRequestBudget.shared.setHostLimit(nil, for: url) }
        host.play()
        try await waitFor { host.didReachEnd || host.joinCommitsForTesting > 0 }
        #expect(host.joinCommitsForTesting == 0)
        #expect(host.didReachEnd)
        #expect(origin.requests(to: "/next.flac").isEmpty)
    }

    @Test("seekAfterCrossing: a seek in the joined item lands at its own time and at boundary plus it",
          .timeLimit(.minutes(3)))
    func seekAfterCrossing() async throws {
        let log = EnqueueLog()
        let (host, crossings, cancellables) = try await makeHost(nextSeconds: 4, log: log)
        defer { host.stop(); _ = cancellables }
        host.play()
        try await waitFor { crossings.value > 0 || host.didReachEnd }
        #expect(crossings.value == 1)
        let timeline = try #require(host.joinTimelineForTesting)
        let target = 2.0
        let seekMark = log.all.count
        await host.seek(to: target)
        #expect(host.currentTime == target)
        // The clock and the first buffer after the seek sit on the renderer timeline, item 2 shifted by
        // its boundary. A FLAC seek lands on a frame start at or before the target, one block at most.
        let clock = try #require(host.clockSecondsForTesting)
        #expect(abs(clock - (timeline.boundarySeconds + target)) < 0.1)
        try await waitFor { log.all.count > seekMark }
        let first = log.all[seekMark]
        let block = 4096.0 / 44100
        #expect(first.pts <= timeline.boundarySeconds + target + 1.0 / 44100)
        #expect(first.pts >= timeline.boundarySeconds + target - block - 1.0 / 44100)
        // Published time stays item-relative after the seek.
        try await waitFor { host.currentTime > target + 0.3 || host.didReachEnd }
        #expect(host.currentTime < 4.2)
        #expect(crossings.value == 1)
    }

    /// The renderer clock runs on past the last sample until the end parks it. With the main actor held
    /// past the end, it published 4.5 s into a 1.6 s item (2.5 s for a joined one), and a CI run of
    /// `seekAfterCrossing` saw more than 4.2 s of a 4.1 s item the same way. The first item is shorter
    /// than the joined one, so no item-1 time can exceed the duration checked at the end.
    @Test("endHoldsPublishedTime: a main actor held past the end never publishes beyond the last sample",
          .timeLimit(.minutes(3)), arguments: [true, false])
    @MainActor func endHoldsPublishedTime(joined: Bool) async throws {
        let host: AudioPlaybackHost
        let crossings: Counter
        var cancellables = Set<AnyCancellable>()
        if joined {
            let made = try await makeHost(firstSeconds: 1, nextSeconds: 1.5)
            host = made.0; crossings = made.1; cancellables = made.2
        } else {
            host = AudioPlaybackHost()
            try await host.load(demuxer: try openFLAC(seconds: 1.5), startPosition: nil, audioSourceStreamIndex: nil)
            crossings = Counter()
        }
        defer { host.stop(); _ = cancellables }
        var peak = 0.0
        host.$currentTime.sink { peak = max(peak, $0) }.store(in: &cancellables)
        host.play()
        try await waitFor { (host.clockSecondsForTesting ?? 0) > 0.5 }
        // Just past every end (about 0.5 s left of item 1 plus the 1.6 s item 2, or 1.1 s of the only
        // item). Kept short: the hold starves every suite running in parallel.
        usleep(joined ? 2_600_000 : 1_600_000)
        try await waitFor { host.didReachEnd }
        try await Task.sleep(for: .milliseconds(600))
        if joined {
            #expect(crossings.value == 1)
            #expect(try #require(crossings.timeAtCrossing) <= host.duration + 1.0 / 44100)
        }
        #expect(peak <= host.duration + 1.0 / 44100, "published \(peak) s of a \(host.duration) s item")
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

    @Test("the crossing publishes the new item's tags, chapters, container and track", .timeLimit(.minutes(3)))
    func crossingPublishesItemDescription() async throws {
        let first = try GaplessAudioFixture.writeFLAC(seconds: 2, comments: [
            "TITLE=A", "CHAPTER001=00:00:00.000", "CHAPTER001NAME=A1", "CHAPTER002=00:00:01.000", "CHAPTER002NAME=A2"])
        let engine = try await engineSession(first, autoplay: false)
        defer { engine.stop() }
        #expect(engine.metadata?.title == "A")
        #expect(engine.mediaChapters.map(\.name) == ["A1", "A2"])
        // The previous item's card, which an item bringing only its dictionary must not inherit.
        engine.setExternalMetadata([Self.titleItem("A")])
        var advanced: [String] = []
        var cancellables = Set<AnyCancellable>()
        // What a sink reacting to the advance reads.
        var titleAtAdvance: String?
        var chaptersAtAdvance: [String] = []
        engine.didAdvanceToPreloaded.sink { [unowned engine] in
            advanced.append($0)
            titleAtAdvance = engine.metadata?.title
            chaptersAtAdvance = engine.mediaChapters.map(\.name)
        }.store(in: &cancellables)
        let next = try GaplessAudioFixture.writeFLAC(seconds: 1.5, comments: [
            "TITLE=B", "CHAPTER001=00:00:00.000", "CHAPTER001NAME=B1", "CHAPTER002=00:00:00.400",
            "CHAPTER002NAME=B2", "CHAPTER003=00:00:00.900", "CHAPTER003NAME=B3"])
        engine.preloadNext(PreloadItem(url: next, token: "b", nowPlayingInfo: ["title": "B"]))
        try await waitFor { engine.preloadedNext != .preparing(token: "b") }
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        engine.play()
        try await waitFor { !advanced.isEmpty || engine.state == .ended }
        #expect(advanced == ["b"])
        #expect(titleAtAdvance == "B")
        #expect(chaptersAtAdvance == ["B1", "B2", "B3"])
        let chapters = engine.mediaChapters
        #expect(chapters.count == 3)
        for (chapter, start) in zip(chapters, [0, 0.4, 0.9]) { #expect(abs(chapter.startSeconds - start) < 0.001) }
        // The last chapter runs to item 2's end, not item 1's.
        #expect(abs((chapters.last.map { $0.startSeconds + $0.durationSeconds } ?? 0) - 17.0 * 4096 / 44100) < 0.05)
        #expect(engine.sourceContainerFormat == "flac")
        #expect(engine.activeAudioTrackIndex == 0)
        #expect(engine.pendingExternalMetadata.isEmpty)
        #expect(engine.pendingAudioNowPlayingInfo["title"] as? String == "B")
    }

    private static func titleItem(_ title: String) -> AVMetadataItem {
        let item = AVMutableMetadataItem()
        item.identifier = .commonIdentifierTitle
        item.value = title as NSString
        return item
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
