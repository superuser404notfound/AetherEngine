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
            isCustomSource: true, url: url, preferred: .automatic)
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
            isCustomSource: false, url: file, preferred: .automatic)
        #expect(automatic.audioCodecID == AV_CODEC_ID_PCM_S16LE)
        #expect(automatic.useNativeAudio)
        #expect(automatic.hostKind == .avPlayer)
        #expect(automatic.hostAskedSoftware == false)

        let software = AetherEngine.audioOnlyRoute(
            probe: probe, probeOpened: true, streamIndex: index,
            isCustomSource: false, url: file, preferred: .software)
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
            isCustomSource: false, url: file, preferred: .automatic)
        #expect(route.audioCodecID == AV_CODEC_ID_FLAC)
        #expect(route.useNativeAudio == false)
        #expect(route.dispatchLogNote.contains("CoreMedia misplaces its seeks"))
    }

    @Test("hostKind maps useNativeAudio", .timeLimit(.minutes(3)))
    func hostKindMapping() {
        var d = AudioOnlyRouteDecision(
            useNativeAudio: true, hostAskedSoftware: false, dispatchLogNote: "", audioCodecID: AV_CODEC_ID_FLAC)
        #expect(d.hostKind == .avPlayer)
        d.useNativeAudio = false
        #expect(d.hostKind == .ffmpeg)
    }

    @Test("an unopened probe on a plain URL leaves the codec unknown", .timeLimit(.minutes(3)))
    func unopenedProbe() {
        let route = AetherEngine.audioOnlyRoute(
            probe: Demuxer(), probeOpened: false, streamIndex: 0,
            isCustomSource: false, url: url, preferred: .software)
        #expect(route.audioCodecID == AV_CODEC_ID_NONE)
        #expect(route.useNativeAudio == false)
    }
}
