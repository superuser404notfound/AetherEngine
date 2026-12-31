import Foundation
import Testing
import AetherLibavcodec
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
        let engine = AetherEngine()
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

        // Waiting for a held MAT link only pays for a track the options send.
        #expect(engine.couldSendBitstream(AV_CODEC_ID_EAC3, profile: AV_PROFILE_UNKNOWN, sampleRate: 48_000))
        #expect(!engine.couldSendBitstream(AV_CODEC_ID_AAC, profile: AV_PROFILE_UNKNOWN, sampleRate: 48_000))
        #expect(!engine.couldSendBitstream(AV_CODEC_ID_TRUEHD, profile: AV_PROFILE_UNKNOWN, sampleRate: 48_000))

        // A rebuild onto another transport must not ask for the refused one again, or it never ends.
        let eight = SpdifMuxer.Codec.dtsHDHighBitRate.transport(sourceSampleRate: 48_000)
        engine.bitstreamRefusedForRebuild = [eight]
        _ = try await engine.load(url: file, options: options)
        #expect(engine.bitstreamCheckedTransports[eight] == false, "the rebuild's load knows the refusal")
        _ = try await engine.load(url: file, options: options)
        #expect(engine.bitstreamCheckedTransports[eight] == nil, "the next one asks again")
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
        #expect(AetherEngine.bitstreamFailureCount(after: ("a", 1), on: "a", since: .seconds(20)) == 2)
        #expect(AetherEngine.bitstreamFailureCount(after: ("a", 1), on: "a", since: .seconds(3600)) == 1,
                "a rebuild that played for an hour worked")
    }
}

@Suite("AE#1302 Remote IO notices a session changed under the bursts")
struct BitstreamSessionWatchTests {
    @Test("a rate or a mode another part of the app set is a change, the ones the engine set are not")
    func sessionChange() {
        let watch = { (rate: Double, holds: Bool, mode: String) in
            BitstreamSessionWatch.change(expectedRate: 192_000, rate: rate, expectsDefaultMode: holds, mode: mode,
                                         defaultMode: "AVAudioSessionModeDefault")
        }
        #expect(watch(192_000, true, "AVAudioSessionModeDefault") == nil)
        #expect(watch(48_000, true, "AVAudioSessionModeDefault")
                == "the session's sample rate went from 192000 to 48000 Hz")
        #expect(watch(192_000, true, "AVAudioSessionModeMoviePlayback")
                == "the session's mode went from AVAudioSessionModeDefault to AVAudioSessionModeMoviePlayback")
        #expect(watch(192_000, false, "AVAudioSessionModeMoviePlayback") == nil,
                "without the default-mode hold the mode is not the engine's")
        #expect(watch(0, true, "AVAudioSessionModeDefault") == nil, "no rate read yet")
        #expect(watch(191_999.99, true, "AVAudioSessionModeDefault") == nil, "a rate off by rounding is the same")
        #expect(BitstreamSessionWatch.change(expectedRate: 192_000, rate: 48_000, expectsDefaultMode: true,
                                             mode: "AVAudioSessionModeDefault", defaultMode: "AVAudioSessionModeDefault",
                                             routeIsHDMI: false) == nil,
                "off HDMI the route change rebuilds, and it does not count")
    }
}
