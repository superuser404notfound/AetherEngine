import Foundation
import Testing
@testable import AetherEngine

@MainActor
@Suite("AE#1338 an audio switch decides passthrough again")
struct AudioSwitchBitstreamTests {

    @Test("a switch on the native host to a track the policy sends moves to the software host",
          .timeLimit(.minutes(3)), arguments: [true, false])
    func switchRedecides(passthrough: Bool) async throws {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("switch-\(UUID().uuidString).mp4")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        engine.bitstreamRouteIsHDMIForTesting = true
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        options.audioBitstreamPassthroughCodecs = passthrough ? BitstreamCodec.compressed : []
        _ = try await engine.load(url: file, options: options)
        defer { engine.stop() }
        let track = try #require(engine.audioTracks.first)
        let index = Int32(track.id)

        #expect(await engine.audioSwitchTakesBitstream(to: index, onNativeVideoHost: true, transcodes: false)
                == passthrough)
        #expect(await !engine.audioSwitchTakesBitstream(to: index, onNativeVideoHost: false, transcodes: false),
                "the software host decides in its factory")
        #expect(await !engine.audioSwitchTakesBitstream(to: index, onNativeVideoHost: true, transcodes: true))
        #expect(await !engine.audioSwitchTakesBitstream(to: nil, onNativeVideoHost: true, transcodes: false))
        #expect(await !engine.audioSwitchTakesBitstream(to: 99, onNativeVideoHost: true, transcodes: false))
    }

    @Test("a switch that sends bursts rebuilds on the software host", .timeLimit(.minutes(3)))
    func bitstreamSwitchTargetsSoftware() {
        #expect(AetherEngine.audioSwitchTargetsSoftwarePath(preferenceRoutesSoftware: false, switchSendsBitstream: true,
                                                            transcodeDropped: false))
        #expect(!AetherEngine.audioSwitchTargetsSoftwarePath(preferenceRoutesSoftware: false, switchSendsBitstream: false,
                                                             transcodeDropped: false))
    }

    @Test("the load's Continuous Audio answer survives the switch probe", .timeLimit(.minutes(3)))
    func switchKeepsLoadAnswer() async throws {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("switch-\(UUID().uuidString).mp4")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = try AetherEngine()
        engine.bitstreamRouteIsHDMIForTesting = true
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        options.audioBitstreamPassthroughCodecs = BitstreamCodec.compressed
        _ = try await engine.load(url: file, options: options)
        defer { engine.stop() }
        let index = Int32(try #require(engine.audioTracks.first).id)
        engine.bitstreamContinuousAudio = true
        #expect(await !engine.audioSwitchTakesBitstream(to: index, onNativeVideoHost: true, transcodes: false))
        #expect(engine.bitstreamContinuousAudio == true)
    }
}
