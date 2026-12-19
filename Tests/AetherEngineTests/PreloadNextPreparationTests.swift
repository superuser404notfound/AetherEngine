import Testing
import Foundation
@testable import AetherEngine

@Suite("Preload next preparation (AE#1288)", .serialized)
@MainActor
struct PreloadNextPreparationTests {

    /// Collects the preparation steps from whatever thread reports them.
    private final class StepLog: @unchecked Sendable {
        private let lock = NSLock()
        private var steps: [PreloadPreparationStep] = []
        func append(_ step: PreloadPreparationStep) { lock.lock(); steps.append(step); lock.unlock() }
        var all: [PreloadPreparationStep] { lock.lock(); defer { lock.unlock() }; return steps }
    }

    private func audioSession(_ url: URL, software: Bool = true, autoplay: Bool = false) async throws -> AetherEngine {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = autoplay
        if software { options.preferredDecodePath = .software }
        _ = try await engine.load(url: url, options: options)
        #expect(engine.playbackBackend == .audio)
        return engine
    }

    /// Waits until the slot has left `.preparing` and returns what it settled on.
    private func settledSlot(_ engine: AetherEngine) async throws -> PreloadState {
        while case .preparing = engine.preloadedNext {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        return engine.preloadedNext
    }

    private func waitFor(_ log: StepLog, _ step: PreloadPreparationStep) async throws {
        while !log.all.contains(step) { try await Task.sleep(nanoseconds: 10_000_000) }
    }

    // MARK: - preloadJoin

    @Test("preloadJoin: same host joins gaplessly", .timeLimit(.minutes(3)))
    func sameHostIsGapless() {
        for host in [AudioOnlyHostKind.avPlayer, .ffmpeg] {
            #expect(AetherEngine.preloadJoin(currentHost: host, nextHost: host, currentIsCustomOrLive: false,
                                             formatChange: false, rendererAcceptsFormatChange: false) == .gapless)
        }
    }

    @Test("preloadJoin: a different host falls back", .timeLimit(.minutes(3)))
    func differentHostFallsBack() {
        #expect(AetherEngine.preloadJoin(currentHost: .avPlayer, nextHost: .ffmpeg, currentIsCustomOrLive: false,
                                         formatChange: false, rendererAcceptsFormatChange: true) == .fallback)
        #expect(AetherEngine.preloadJoin(currentHost: .ffmpeg, nextHost: .avPlayer, currentIsCustomOrLive: false,
                                         formatChange: false, rendererAcceptsFormatChange: true) == .fallback)
    }

    @Test("preloadJoin: a bitstream route on either side falls back", .timeLimit(.minutes(3)))
    func bitstreamFallsBack() {
        for (current, next) in [(true, false), (false, true), (true, true)] {
            #expect(AetherEngine.preloadJoin(currentHost: .ffmpeg, nextHost: .ffmpeg, currentIsCustomOrLive: false,
                                             formatChange: false, rendererAcceptsFormatChange: false,
                                             currentSendsBitstream: current, nextMightSendBitstream: next) == .fallback)
        }
    }

    @Test("preloadJoin: a custom or live current item falls back", .timeLimit(.minutes(3)))
    func customOrLiveFallsBack() {
        for host in [AudioOnlyHostKind.avPlayer, .ffmpeg] {
            #expect(AetherEngine.preloadJoin(currentHost: host, nextHost: host, currentIsCustomOrLive: true,
                                             formatChange: false, rendererAcceptsFormatChange: true) == .fallback)
        }
    }

    @Test("preloadJoin: a format change on the FFmpeg host needs the renderer to take it", .timeLimit(.minutes(3)))
    func formatChangeOnFFmpegHost() {
        #expect(AetherEngine.preloadJoin(currentHost: .ffmpeg, nextHost: .ffmpeg, currentIsCustomOrLive: false,
                                         formatChange: true, rendererAcceptsFormatChange: false) == .fallback)
        #expect(AetherEngine.preloadJoin(currentHost: .ffmpeg, nextHost: .ffmpeg, currentIsCustomOrLive: false,
                                         formatChange: true, rendererAcceptsFormatChange: true) == .gapless)
        // AVQueuePlayer builds its own render chain per item, so a format change never matters there.
        #expect(AetherEngine.preloadJoin(currentHost: .avPlayer, nextHost: .avPlayer, currentIsCustomOrLive: false,
                                         formatChange: true, rendererAcceptsFormatChange: false) == .gapless)
    }

    // MARK: - Keep or reopen, stream pick

    @Test("only a local file keeps its demuxer open until the join", .timeLimit(.minutes(3)))
    func keepOrReopenByScheme() {
        #expect(AetherEngine.preloadKeepsOpenDemuxer(url: URL(fileURLWithPath: "/tmp/a.flac")))
        #expect(!AetherEngine.preloadKeepsOpenDemuxer(url: URL(string: "http://10.0.0.2:8096/Audio/a/stream.flac")!))
        #expect(!AetherEngine.preloadKeepsOpenDemuxer(url: URL(string: "https://music.example/a.flac")!))
    }

    @Test("the preload picks the audio stream a load would pick", .timeLimit(.minutes(3)))
    func streamPickFollowsLoadPreferences() {
        let tracks = [
            TrackInfo(id: 0, name: "a0", codec: "flac", language: "eng", channels: 2, isDefault: true),
            TrackInfo(id: 1, name: "a1", codec: "flac", language: "deu", channels: 2, isDefault: false),
        ]
        var options = LoadOptions()
        #expect(AetherEngine.preloadAudioStreamIndex(tracks: tracks, defaultIndex: 0, options: options) == 0)
        options.preferredAudioLanguages = ["de"]
        let picked = AetherEngine.preloadAudioStreamIndex(tracks: tracks, defaultIndex: 0, options: options)
        #expect(picked == 1)
        #expect(picked == AetherEngine.selectAudioIndex(
            tracks: tracks, override: nil, preferredLanguages: options.preferredAudioLanguages,
            prefersObjectAudio: AetherEngine.prefersObjectAudio(options),
            rendersDTSX: options.rendersDTSXObjectAudio, defaultIndex: 0))
    }

    // MARK: - Preparation

    @Test("a same-format FLAC on the FFmpeg host is ready gapless with its demuxer kept", .timeLimit(.minutes(3)))
    func sameFormatIsGaplessWithDemuxer() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let next = try GaplessAudioFixture.writeFLAC(seconds: 1)
        engine.preloadNext(PreloadItem(url: next, token: "b"))
        #expect(try await settledSlot(engine) == .ready(token: "b", join: .gapless))
        // The running FFmpeg host took the item for its join, with the demuxer still open (Task 4).
        #expect(engine.preparedNext == nil)
        let handover = try #require(engine.audioJoinHandover)
        #expect(handover.item.token == "b")
        #expect(handover.format.sampleRate == 44100)
        #expect(handover.format.channelLayout.channels == 2)
        #expect(engine.audioHost?.pendingNextHoldsOpenDemuxerForTesting == true)
    }

    @Test("an item the passthrough policy would send is staged as a fallback", .timeLimit(.minutes(3)),
          arguments: [false, true])
    func passthroughItemStagesFallback(passthrough: Bool) async throws {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("preload-eac3-\(UUID().uuidString).mp4")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        // The policy rules as on tvOS over HDMI. The factory asks the real route, so the playing track
        // still decodes on the Mac, and only the preload's own ruling can make the item a fallback.
        engine.bitstreamRouteIsHDMIForTesting = true
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        options.audioBitstreamPassthroughCodecs = passthrough ? BitstreamCodec.compressed : []
        _ = try await engine.load(url: file, options: options)
        defer { engine.stop() }
        #expect(engine.playbackBackend == .audio)
        #expect(!engine.sessionSendsBitstream)
        engine.preloadNext(PreloadItem(url: file, token: "b"))
        #expect(try await settledSlot(engine) == .ready(token: "b", join: passthrough ? .fallback : .gapless))
    }

    @Test("the preload rules with the running FFmpeg host's policy, not a live one that drifted",
          .timeLimit(.minutes(3)), arguments: [true, false])
    func preloadFollowsHostPolicy(hdmiAtLoad: Bool) async throws {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("preload-drift-\(UUID().uuidString).mp4")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        engine.bitstreamRouteIsHDMIForTesting = hdmiAtLoad
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        options.audioBitstreamPassthroughCodecs = BitstreamCodec.compressed
        _ = try await engine.load(url: file, options: options)
        defer { engine.stop() }
        let host = try #require(engine.audioHost)
        #expect(host.bitstreamPassthrough.enabled == hdmiAtLoad)
        // A route change that rebuilds nothing: the live policy flips, the host keeps what it builds with.
        engine.bitstreamRouteIsHDMIForTesting = !hdmiAtLoad
        #expect(engine.bitstreamPolicy.enabled == !hdmiAtLoad)
        engine.preloadNext(PreloadItem(url: file, token: "b"))
        #expect(try await settledSlot(engine) == .ready(token: "b", join: hdmiAtLoad ? .fallback : .gapless))
    }

    @Test("formatChangeDecidesJoinKind: 44.1 kHz playing, 48 kHz preloaded", .timeLimit(.minutes(3)))
    func formatChangeDecidesJoinKind() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2, sampleRate: 44100))
        defer { engine.stop() }
        let next = try GaplessAudioFixture.writeFLAC(seconds: 1, sampleRate: 48000)
        engine.preloadNext(PreloadItem(url: next, token: "b"))
        let slot = try await settledSlot(engine)
        let expected: PreloadJoin = AetherEngine.rendererAcceptsFormatChange ? .gapless : .fallback
        #expect(slot == .ready(token: "b", join: expected))
        #expect(engine.preparedNext?.sampleRate == 48000)
        // A fallback join reopens the item through load, so the probe is not kept.
        #expect((engine.preparedNext?.demuxer == nil) == (expected == .fallback))
        if case .error = engine.state { Issue.record("a renderer error was published: \(engine.state)") }
    }

    @Test("a channel-layout change is a format change too", .timeLimit(.minutes(3)))
    func monoAfterStereoIsFormatChange() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2, channels: 2))
        defer { engine.stop() }
        let next = try GaplessAudioFixture.writeFLAC(seconds: 1, channels: 1)
        engine.preloadNext(PreloadItem(url: next, token: "b"))
        let expected: PreloadJoin = AetherEngine.rendererAcceptsFormatChange ? .gapless : .fallback
        #expect(try await settledSlot(engine) == .ready(token: "b", join: expected))
        #expect(engine.preparedNext?.channelLayout.channels == 1)
    }

    @Test("a WAV after a FLAC on the FFmpeg host routes to AVPlayer and falls back", .timeLimit(.minutes(3)))
    func hostChangeFallsBack() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2), software: false)
        defer { engine.stop() }
        let next = try GaplessAudioFixture.writeWAV(seconds: 1)
        engine.preloadNext(PreloadItem(url: next, token: "b"))
        #expect(try await settledSlot(engine) == .ready(token: "b", join: .fallback))
        #expect(engine.preparedNext?.hostKind == .avPlayer)
        #expect(engine.preparedNext?.demuxer == nil)
    }

    @Test("a source that does not open fails the slot", .timeLimit(.minutes(3)))
    func unopenableSourceFails() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID().uuidString).flac")
        engine.preloadNext(PreloadItem(url: missing, token: "b"))
        #expect(try await settledSlot(engine) == .failed(token: "b"))
        #expect(engine.preparedNext == nil)
    }

    @Test("preparationUsesPrewarm: the warm runs before the probe opens", .timeLimit(.minutes(3)))
    func preparationUsesPrewarm() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "b"))
        _ = try await settledSlot(engine)
        let steps = log.all
        let warmed = try #require(steps.firstIndex(of: .prewarmFinished(token: "b")))
        let opening = try #require(steps.firstIndex { if case .probeOpening(token: "b", _) = $0 { true } else { false } })
        #expect(steps.firstIndex(of: .prewarmStarted(token: "b")).map { $0 < warmed } == true)
        #expect(warmed < opening)
    }

    @Test("preparationNeverRunsOnPlayingDemuxQueue: it completes while the demux loop is parked",
          .timeLimit(.minutes(3)))
    func preparationNeverRunsOnPlayingDemuxQueue() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 10), autoplay: true)
        defer { engine.stop() }
        // Paused, the playing host's demux loop waits on its transport flags and its queue is busy.
        engine.pause()
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "b"))
        #expect(try await settledSlot(engine) == .ready(token: "b", join: .gapless))
        let label = log.all.compactMap { step -> String? in
            if case .probeOpening(token: "b", let queue) = step { return queue } else { return nil }
        }.first
        #expect(label != nil)
        #expect(label != "engine.audio.demux")
    }

    // MARK: - Cancellation

    @Test("a replaced preparation never writes the slot and closes its demuxer", .timeLimit(.minutes(3)))
    func replacedPreparationIsDiscarded() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        var seen: [PreloadState] = []
        let sub = engine.$preloadedNext.sink { seen.append($0) }
        defer { sub.cancel() }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "a"))
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "b"))
        #expect(try await settledSlot(engine) == .ready(token: "b", join: .gapless))
        try await waitFor(log, .discarded(token: "a"))
        #expect(!seen.contains { if case .ready(token: "a", _) = $0 { true } else { false } })
        #expect(!seen.contains(.failed(token: "a")))
        #expect(engine.audioJoinHandover?.item.token == "b")
    }

    @Test("cancelPreloadedNext closes a prepared demuxer", .timeLimit(.minutes(3)))
    func cancelClosesPreparedDemuxer() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "b"))
        #expect(try await settledSlot(engine) == .ready(token: "b", join: .gapless))
        engine.cancelPreloadedNext()
        #expect(engine.preparedNext == nil)
        #expect(engine.preloadedNext == .none)
        try await waitFor(log, .discarded(token: "b"))
    }

    @Test("cancelling while preparing closes the probe and leaves the slot empty", .timeLimit(.minutes(3)))
    func cancelWhilePreparing() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2))
        defer { engine.stop() }
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "b"))
        engine.cancelPreloadedNext()
        try await waitFor(log, .discarded(token: "b"))
        #expect(engine.preloadedNext == .none)
        #expect(engine.preparedNext == nil)
    }

    @Test("load and stop drop a prepared item", .timeLimit(.minutes(3)))
    func loadAndStopDropPrepared() async throws {
        let engine = try await audioSession(try GaplessAudioFixture.writeFLAC(seconds: 2))
        let log = StepLog()
        engine.preloadPreparationObserverForTesting = { log.append($0) }
        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "a"))
        _ = try await settledSlot(engine)
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        _ = try await engine.load(url: try GaplessAudioFixture.writeFLAC(seconds: 1), options: options)
        #expect(engine.preparedNext == nil)
        try await waitFor(log, .discarded(token: "a"))

        engine.preloadNext(PreloadItem(url: try GaplessAudioFixture.writeFLAC(seconds: 1), token: "b"))
        _ = try await settledSlot(engine)
        engine.stop()
        #expect(engine.preparedNext == nil)
        try await waitFor(log, .discarded(token: "b"))
    }
}
