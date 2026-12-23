import Foundation
import Testing
@testable import AetherEngine

/// AE#597: when mediaserverd resets or is lost, every audio and video object the process holds is
/// invalid and has to be rebuilt. The engine keeps its `AVPlayer` across a load on purpose
/// (Sodalite#149: a preserved host keeps the Now Playing registration alive), which after a reset
/// means reusing the one object the platform has already invalidated, on every recovery rung.
///
/// The rule this pins is the narrow one: a reset outranks every reason to keep the host.
@Suite("A media services reset outranks host preservation (#597)")
struct Issue597MediaServicesResetTests {

    @Test("without a reset the preservation rule is unchanged")
    func preservationIsUnchangedWithoutAReset() {
        #expect(AetherEngine.shouldPreserveNativeHostAcrossLoad(
            backend: .native, nativeHostSurvives: false, mediaServicesWereReset: false))
        #expect(AetherEngine.shouldPreserveNativeHostAcrossLoad(
            backend: .software, nativeHostSurvives: true, mediaServicesWereReset: false))
        #expect(!AetherEngine.shouldPreserveNativeHostAcrossLoad(
            backend: .software, nativeHostSurvives: false, mediaServicesWereReset: false))
    }

    @Test("a reset forbids preserving the host whatever else argues for it")
    func resetForbidsPreservation() {
        #expect(!AetherEngine.shouldPreserveNativeHostAcrossLoad(
            backend: .native, nativeHostSurvives: true, mediaServicesWereReset: true))
        #expect(!AetherEngine.shouldPreserveNativeHostAcrossLoad(
            backend: .native, nativeHostSurvives: false, mediaServicesWereReset: true))
        #expect(!AetherEngine.shouldPreserveNativeHostAcrossLoad(
            backend: .software, nativeHostSurvives: true, mediaServicesWereReset: true))
    }

    /// AE#1302: the audio server crashed under eight channels, and the rebuild that should have decoded
    /// mounted its item a second before the server was back.
    @Test("a rebuild waits from the lost notification to the reset", .timeLimit(.minutes(3)))
    @MainActor
    func rebuildWaitsForTheReset() async throws {
        let engine = try AetherEngine()
        engine.noteMediaServicesReset(lost: true)
        let generation = engine.loadGeneration
        var started = false
        var returned = false
        let wait = Task { @MainActor in
            started = true
            let goes = await engine.waitForMediaServices(generation: generation, cap: .seconds(120))
            returned = true
            return goes
        }
        try await waitFor { started }
        #expect(!(try await waitFor(upTo: .milliseconds(200)) { returned }))

        engine.noteMediaServicesReset(lost: false)

        #expect(await wait.value)
        #expect(!engine.mediaServicesAreDown)
    }

    @Test("a rebuild goes ahead when the reset never comes", .timeLimit(.minutes(3)))
    @MainActor
    func rebuildGivesUpWaiting() async throws {
        let engine = try AetherEngine()
        engine.noteMediaServicesReset(lost: true)
        #expect(await engine.waitForMediaServices(generation: engine.loadGeneration, cap: .milliseconds(100)))
        #expect(!engine.mediaServicesAreDown, "the next rebuild would wait the whole cap again")
    }

    @Test("a stop during the wait drops the rebuild", .timeLimit(.minutes(3)))
    @MainActor
    func stopDuringTheWaitDropsTheRebuild() async throws {
        let engine = try AetherEngine()
        engine.noteMediaServicesReset(lost: true)
        let generation = engine.loadGeneration
        var started = false
        let wait = Task { @MainActor in
            started = true
            return await engine.waitForMediaServices(generation: generation, cap: .seconds(120))
        }
        try await waitFor { started }
        engine.stop()
        #expect(!(await wait.value))
    }

    /// The Mac sends no bursts, so the rebuild here is the one that brings them back at speed 1. It takes
    /// the same way as the one that decodes.
    @MainActor
    private func bitstreamSession() async throws -> (AetherEngine, URL) {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("ms-down-\(UUID().uuidString).mp4")
        try bytes.write(to: file)
        let engine = try AetherEngine()
        engine.bitstreamRouteIsHDMIForTesting = true
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        options.audioBitstreamPassthroughCodecs = BitstreamCodec.compressed
        _ = try await engine.load(url: file, options: options)
        engine.bitstreamYieldedToSpeed = true
        engine.mediaServicesReturnCap = .seconds(600)
        return (engine, file)
    }

    @Test("the passthrough rebuild reloads only after the reset", .timeLimit(.minutes(3)))
    @MainActor
    func passthroughRebuildWaits() async throws {
        let (engine, file) = try await bitstreamSession()
        defer { engine.stop(); try? FileManager.default.removeItem(at: file) }
        let generation = engine.loadGeneration
        engine.noteMediaServicesReset(lost: true)

        engine.reconcileBitstreamRoute(reason: "test")
        #expect(engine.bitstreamReanchorInFlight)
        #expect(!(try await waitFor(upTo: .milliseconds(300)) { engine.loadGeneration != generation }))

        engine.noteMediaServicesReset(lost: false)
        try await waitFor { !engine.bitstreamReanchorInFlight }
        #expect(engine.loadGeneration != generation)
    }

    @Test("a title that ends during the wait is not loaded again", .timeLimit(.minutes(3)))
    @MainActor
    func endedDuringTheWaitStaysEnded() async throws {
        let (engine, file) = try await bitstreamSession()
        defer { engine.stop(); try? FileManager.default.removeItem(at: file) }
        let generation = engine.loadGeneration
        engine.noteMediaServicesReset(lost: true)
        engine.reconcileBitstreamRoute(reason: "test")
        #expect(engine.bitstreamReanchorInFlight)

        engine.state = .ended
        engine.noteMediaServicesReset(lost: false)
        try await waitFor { !engine.bitstreamReanchorInFlight }
        #expect(engine.loadGeneration == generation)
    }

    private static let missingSource = URL(fileURLWithPath: "/nonexistent/aether-597-reset.m4a")

    /// Audit CORE-4: the audio-only host is kept across every teardown so its Now Playing session
    /// persists between tracks, and the reset only ever dropped the video host. Music after a reset
    /// went to the dead AVPlayer, and the first load of any kind cleared the flag.
    @Test("the load that consumes a reset drops the audio-only player too")
    @MainActor
    func resetDropsTheAudioOnlyPlayer() async throws {
        let engine = try AetherEngine()
        engine.audioAVPlayerHost = AudioAVPlayerHost()
        engine.noteMediaServicesReset(lost: false)

        _ = try? await engine.load(url: Self.missingSource)

        #expect(engine.audioAVPlayerHost == nil)
        #expect(!engine.consumeMediaServicesReset())
    }

    /// PR #740: the Atmos output activator holds an `AVQueuePlayer` of its own, which a reset invalidates
    /// like the engine's, so the reset drops it and the next native player builds a fresh one.
    @Test("a reset drops the Atmos output activator with its invalidated player")
    @MainActor
    func resetDropsTheAtmosOutputActivator() throws {
        let engine = try AetherEngine()
        engine.atmosOutputActivator = AtmosOutputActivator()

        engine.noteMediaServicesReset(lost: false)

        #expect(engine.atmosOutputActivator == nil)
    }

    /// Audit LIF-104: `reloadWithAudioOverride` (the audio pick, the disc-title pick, the custom-source
    /// reload) keeps the native host on the native route, and it never read the flag, so the first
    /// rebuild after a reset mounted the item on the invalidated AVPlayer while the flag stayed up.
    @Test("a custom-source rebuild after a reset builds a fresh native player and consumes the reset",
          .timeLimit(.minutes(3)))
    @MainActor
    func customRebuildConsumesTheReset() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(
            source: .custom(DataIOReader(data: try ProbeTestFixtures.hdr10Plus()), formatHint: "mp4"))
        let invalidated = try #require(engine.nativeHost)
        engine.audioAVPlayerHost = AudioAVPlayerHost()
        engine.noteMediaServicesReset(lost: false)

        try await engine.reloadAtCurrentPosition()

        #expect(engine.nativeHost != nil)
        #expect(engine.nativeHost !== invalidated)
        #expect(engine.audioAVPlayerHost == nil)
        #expect(!engine.consumeMediaServicesReset())
    }

    @Test("without a reset a custom-source rebuild keeps its native player (issue #15)",
          .timeLimit(.minutes(3)))
    @MainActor
    func customRebuildKeepsTheHostWithoutAReset() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(
            source: .custom(DataIOReader(data: try ProbeTestFixtures.hdr10Plus()), formatHint: "mp4"))
        let host = try #require(engine.nativeHost)

        try await engine.reloadAtCurrentPosition()

        #expect(engine.nativeHost === host)
    }

    @Test("without a reset the audio-only player survives a load, as its Now Playing session must")
    @MainActor
    func audioOnlyPlayerSurvivesWithoutAReset() async throws {
        let engine = try AetherEngine()
        let host = AudioAVPlayerHost()
        engine.audioAVPlayerHost = host

        _ = try? await engine.load(url: Self.missingSource)

        #expect(engine.audioAVPlayerHost === host)
    }
}
