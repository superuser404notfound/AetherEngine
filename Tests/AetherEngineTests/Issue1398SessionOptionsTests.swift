import Foundation
import Testing
@testable import AetherEngine

/// AE#1398: a host can read the session's options, and tell proposed ones from those that took effect.
@Suite("Session options", .timeLimit(.minutes(3)))
@MainActor
struct Issue1398SessionOptionsTests {

    private func loaded(_ options: LoadOptions = LoadOptions(autoplay: false, preferredDecodePath: .software)) async throws -> AetherEngine {
        let engine = try AetherEngine()
        let reader = ProbeRecordingReader(data: try #require(TwoAudioTrackFixture.data))
        try await engine.load(source: .custom(reader, formatHint: "matroska"), options: options)
        return engine
    }

    @Test("nothing before a load, the applied options after it, nothing after a stop")
    func lifetime() async throws {
        #expect(try AetherEngine().sessionOptions == nil)
        let engine = try await loaded()
        let options = try #require(engine.sessionOptions)
        #expect(options.isApplied)
        #expect(options.requested == options.applied)
        #expect(options.requested.preferredDecodePath == .software)
        engine.stop()
        #expect(engine.sessionOptions == nil)
    }

    @Test("credentials stay out, and a pending header still reads as not applied")
    func credentialsStayOut() {
        var options = LoadOptions()
        options.httpHeaders = ["Authorization": "Bearer secret"]
        options.externalSubtitles = [ExternalSubtitleTrack(url: URL(string: "https://example.test/a.srt?token=secret")!)]
        options.sourceDiagnosticsContext = .init(playbackID: UUID(), attemptID: UUID())
        var rotated = options
        rotated.httpHeaders = ["Authorization": "Bearer fresh"]
        let view = SessionOptions(requested: rotated, applied: options)
        #expect(!view.isApplied)
        #expect(view.requested == view.applied)
        #expect(!String(describing: view).contains("secret"))
        #expect(!String(describing: view).contains("fresh"))
    }

    @Test("a correction is requested first and applied once the rebuild came up")
    func correctionIsAppliedAfterTheRebuild() async throws {
        let engine = try await loaded()
        defer { engine.stop() }
        var seen: [(page: Int?, applied: Bool)] = []
        let subscription = engine.$sessionOptions.dropFirst().sink {
            if let options = $0 { seen.append((options.requested.teletextPage, options.isApplied)) }
        }
        defer { subscription.cancel() }
        try await engine.reloadAtCurrentPosition { $0.teletextPage = 888 }
        #expect(seen.contains { $0.page == 888 && !$0.applied })
        #expect(engine.sessionOptions?.isApplied == true)
        #expect(engine.sessionOptions?.applied?.teletextPage == 888)
    }

    @Test("a refused correction publishes nothing")
    func refusalPublishesNothing() async throws {
        let engine = try await loaded()
        defer { engine.stop() }
        var updates = 0
        let subscription = engine.$sessionOptions.dropFirst().sink { _ in updates += 1 }
        defer { subscription.cancel() }
        await #expect(throws: AetherEngineError.self) {
            try await engine.reloadAtCurrentPosition { $0.isLive = true }
        }
        #expect(updates == 0)
        #expect(engine.sessionOptions?.isApplied == true)
    }

    @Test("proposed options that never came up stay apart from the last ones that did")
    func proposalStaysApart() async throws {
        let engine = try await loaded()
        defer { engine.stop() }
        var proposed = engine.loadedOptions
        proposed.deinterlaceMode = .software
        engine.applySessionOptionCorrection(proposed)
        let options = try #require(engine.sessionOptions)
        #expect(!options.isApplied)
        #expect(options.requested.deinterlaceMode == .software)
        #expect(options.applied?.deinterlaceMode == .auto)
    }

    @Test("a value set on the running session counts as applied at once")
    func liveValueIsApplied() async throws {
        let engine = try await loaded()
        defer { engine.stop() }
        var seen: [Bool] = []
        let subscription = engine.$sessionOptions.dropFirst().sink { seen.append($0?.isApplied == true) }
        defer { subscription.cancel() }
        engine.setNormalizationGain(-4)
        #expect(seen == [true])
        #expect(engine.sessionOptions?.applied?.normalizationGainDB == -4)
        #expect(engine.sessionOptions?.isApplied == true)
    }
}
