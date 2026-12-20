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
        // The Mac sends no bursts, so a report is dropped before it counts, from this host or another.
        engine.noteBitstreamOutputFailure(BurstOutputFailure(kind: .lost),
                                          from: ObjectIdentifier(host))
        #expect(engine.bitstreamOutputFailures == nil)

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

@Suite("AE#1302 which Remote IO failures count toward decoding")
struct BurstOutputFailureKindTests {
    @Test("only what the source's own session ran into counts")
    func counts() {
        #expect(BurstOutputFailure(kind: .didNotStart).counts)
        #expect(BurstOutputFailure(kind: .lost).counts)
        #expect(!BurstOutputFailure(kind: .interrupted).counts)
        #expect(!BurstOutputFailure(kind: .servicesReset).counts)
    }

    @Test("the count goes up on the same source and starts over on another")
    func countsPerSource() {
        #expect(AetherEngine.bitstreamFailureCount(after: nil, on: "a") == 1)
        #expect(AetherEngine.bitstreamFailureCount(after: ("a", 1), on: "a") == 2)
        #expect(AetherEngine.bitstreamFailureCount(after: ("a", 2), on: "b") == 1)
    }
}
