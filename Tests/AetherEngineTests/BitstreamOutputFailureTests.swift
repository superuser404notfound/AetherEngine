import Foundation
import Testing
@testable import AetherEngine

@MainActor
@Suite("AE#1302 a source whose Remote IO failed twice decodes")
struct BitstreamOutputFailureTests {

    @Test("the policy turns off after two failures on this source, and only on this source",
          .timeLimit(.minutes(3)))
    func twoFailuresDecode() async throws {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rio-fail-\(UUID().uuidString).mp4")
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

        let host = try #require(engine.audioHost)
        #expect(host.bitstreamOutputFailed != nil, "the host hands failures back to the engine")

        let source = try #require(engine.trackLedgerSource)
        #expect(engine.bitstreamPolicy.enabled)
        engine.bitstreamOutputFailures = (source, 1)
        #expect(engine.bitstreamPolicy.enabled, "one failure retries Remote IO")
        engine.bitstreamOutputFailures = (source, 2)
        #expect(!engine.bitstreamPolicy.enabled, "the second one decodes")
        engine.bitstreamOutputFailures = ("aether-custom://another", 2)
        #expect(engine.bitstreamPolicy.enabled, "another source starts over")
    }
}
