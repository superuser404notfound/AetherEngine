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

    @Test("a software preference on an AVPlayer-playable codec is named", .timeLimit(.minutes(3)))
    func softwareAskIsNamed() {
        // Same checks the route runs, with the codec AVPlayer plays and the preference flipped.
        let native = AetherEngine.audioOnlyUsesAVPlayer(
            codecID: AV_CODEC_ID_AAC, isCustomSource: false, flacBlocksTooSmall: false,
            flacFramesMistimed: false, flacSeeksMisplaced: false, preferred: .software)
        #expect(native == false)
        let note = AudioOnlyRouteDecision(
            useNativeAudio: false, hostAskedSoftware: true,
            dispatchLogNote: " (host asked for the software path, #461)", audioCodecID: AV_CODEC_ID_AAC)
        #expect(note.hostAskedSoftware)
        #expect(note.hostKind == .ffmpeg)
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
