import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

@Suite("Audio-only route decision")
struct AudioOnlyRouteDecisionTests {
    private let url = URL(string: "https://example.com/a.flac")!

    @Test("a custom source with no probe goes to FFmpeg", .timeLimit(.minutes(3)))
    func customSourceNoProbe() {
        let route = AetherEngine.audioOnlyRoute(
            probe: nil, probeOpened: false, streamIndex: -1,
            isCustomSource: true, url: url, preferred: .automatic,
            bitstreamPassthrough: .off)
        #expect(route.useNativeAudio == false)
        #expect(route.audioCodecID == AV_CODEC_ID_NONE)
        #expect(route.hostKind == .ffmpeg)
    }

    @Test("a real WAV goes to AVPlayer on automatic and names the host's software ask", .timeLimit(.minutes(3)))
    func softwareAskIsNamed() throws {
        let file = try GaplessAudioFixture.writeWAV(seconds: 0.5)
        defer { try? FileManager.default.removeItem(at: file) }
        let probe = Demuxer()
        try probe.open(url: file)
        defer { probe.close() }
        let index = probe.audioStreamIndex
        #expect(index >= 0)

        let automatic = AetherEngine.audioOnlyRoute(
            probe: probe, probeOpened: true, streamIndex: index,
            isCustomSource: false, url: file, preferred: .automatic,
            bitstreamPassthrough: .off)
        #expect(automatic.audioCodecID == AV_CODEC_ID_PCM_S16LE)
        #expect(automatic.useNativeAudio)
        #expect(automatic.hostKind == .avPlayer)
        #expect(automatic.hostAskedSoftware == false)

        let software = AetherEngine.audioOnlyRoute(
            probe: probe, probeOpened: true, streamIndex: index,
            isCustomSource: false, url: file, preferred: .software,
            bitstreamPassthrough: .off)
        #expect(software.useNativeAudio == false)
        #expect(software.hostKind == .ffmpeg)
        #expect(software.hostAskedSoftware)
        #expect(software.dispatchLogNote.contains("(host asked for the software path, #461)"))
    }

    @Test("a raw FLAC file goes to FFmpeg, CoreMedia misplaces its seeks", .timeLimit(.minutes(3)))
    func rawFLACLeavesAVPlayer() throws {
        let file = try GaplessAudioFixture.writeFLAC(seconds: 0.5)
        defer { try? FileManager.default.removeItem(at: file) }
        let probe = Demuxer()
        try probe.open(url: file)
        defer { probe.close() }
        let route = AetherEngine.audioOnlyRoute(
            probe: probe, probeOpened: true, streamIndex: probe.audioStreamIndex,
            isCustomSource: false, url: file, preferred: .automatic,
            bitstreamPassthrough: .off)
        #expect(route.audioCodecID == AV_CODEC_ID_FLAC)
        #expect(route.useNativeAudio == false)
        #expect(route.dispatchLogNote.contains("CoreMedia misplaces its seeks"))
    }

    @Test("hostKind maps useNativeAudio", .timeLimit(.minutes(3)))
    func hostKindMapping() {
        var d = AudioOnlyRouteDecision(
            useNativeAudio: true, passthroughTakesFFmpeg: false, mightSendBitstream: false, hostAskedSoftware: false,
            dispatchLogNote: "", audioCodecID: AV_CODEC_ID_FLAC)
        #expect(d.hostKind == .avPlayer)
        d.useNativeAudio = false
        #expect(d.hostKind == .ffmpeg)
    }

    @Test("an E-AC-3 track the passthrough policy sends takes the FFmpeg host, and only then",
          .timeLimit(.minutes(3)))
    func passthroughTakesFFmpeg() throws {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("route-eac3-\(UUID().uuidString).mp4")
        try bytes.write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let probe = Demuxer()
        try probe.open(url: file)
        defer { probe.close() }
        let index = probe.audioStreamIndex

        let decoded = AetherEngine.audioOnlyRoute(
            probe: probe, probeOpened: true, streamIndex: index,
            isCustomSource: false, url: file, preferred: .automatic, bitstreamPassthrough: .off)
        #expect(decoded.audioCodecID == AV_CODEC_ID_EAC3)
        #expect(decoded.hostKind == .avPlayer)
        #expect(!decoded.passthroughTakesFFmpeg)
        #expect(!decoded.mightSendBitstream)

        let sent = AetherEngine.audioOnlyRoute(
            probe: probe, probeOpened: true, streamIndex: index,
            isCustomSource: false, url: file, preferred: .automatic,
            bitstreamPassthrough: BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed))
        #expect(sent.hostKind == .ffmpeg)
        #expect(sent.passthroughTakesFFmpeg)
        #expect(sent.mightSendBitstream)
        // Passthrough moved it, not the host's preference.
        #expect(!sent.hostAskedSoftware)
        #expect(sent.dispatchLogNote.hasSuffix(" (bitstream passthrough)"))
    }

    @Test("a transport tvOS was not asked about yet may still send, a refused one does not",
          .timeLimit(.minutes(3)))
    func unaskedTransportMightSend() {
        let lossless = BitstreamPassthroughPolicy(codecs: BitstreamCodec.compressed.union(BitstreamCodec.lossless))
        // TrueHD's eight-channel MAT transport counts as refused until asked.
        #expect(lossless.codec(for: AV_CODEC_ID_TRUEHD, sampleRate: 48_000) == nil)
        #expect(lossless.mightSend(AV_CODEC_ID_TRUEHD, sampleRate: 48_000))
        var refused = lossless
        refused.checkedTransports[SpdifMuxer.Codec.trueHD.transport(sourceSampleRate: 48_000)] = false
        #expect(!refused.mightSend(AV_CODEC_ID_TRUEHD, sampleRate: 48_000))
        #expect(!BitstreamPassthroughPolicy.off.mightSend(AV_CODEC_ID_AC3, sampleRate: 48_000))
        #expect(lossless.mightSend(AV_CODEC_ID_AC3, sampleRate: 48_000))
        #expect(!lossless.mightSend(AV_CODEC_ID_FLAC, sampleRate: 48_000))
    }

    @Test("an unopened probe on a plain URL leaves the codec unknown", .timeLimit(.minutes(3)))
    func unopenedProbe() {
        let route = AetherEngine.audioOnlyRoute(
            probe: Demuxer(), probeOpened: false, streamIndex: 0,
            isCustomSource: false, url: url, preferred: .software,
            bitstreamPassthrough: .off)
        #expect(route.audioCodecID == AV_CODEC_ID_NONE)
        #expect(route.useNativeAudio == false)
    }
}
