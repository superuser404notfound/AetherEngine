import Foundation
import Testing
@testable import AetherEngine

@Suite("A refused remote master falls back to its media playlist (#98 on the bypass)")
struct RemoteHLSMediaFallbackTests {

    private let base = URL(string: "http://127.0.0.1:5000/hls/one/master.m3u8")!

    @Test("only a display's refusal of the origin's own master falls back, and once")
    func whenItApplies() {
        let applies = RemoteHLSMediaFallback.applies
        #expect(applies(-11868, false, nil))
        #expect(applies(-11848, false, nil))
        #expect(applies(-11868, false, .resume), "a resume's stand-in serves the variant itself")
        #expect(!applies(-11868, true, nil))
        #expect(!applies(-11868, true, .resume))
        #expect(!applies(-11868, false, .sidecars))
        #expect(!applies(-11868, false, .relay))
        #expect(!applies(-11868, false, [.sidecars, .relay]))
        #expect(!applies(-1002, false, nil), "a bad address is not a refusal")
    }

    @Test("the refused master's subtitles leave the list, a track the host declared stays")
    @MainActor
    func masterSubtitlesLeave() throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        let master = RemoteHLSMediaSelection.subtitleTrackInfos(from: [.init(
            displayName: "English", extendedLanguageTag: "en", isDefault: true, isForced: false,
            isSDH: false, playlistName: "English")])
        let declared = TrackInfo(
            id: AetherEngine.externalSubtitleTrackIDBase, name: "Declared", codec: "subrip", language: "en",
            channels: 0, isDefault: false, isExternal: true)
        engine.subtitleTracks = master + [declared]
        engine.activeSubtitleTrackIndex = master[0].id
        engine.isSubtitleActive = true
        engine.dropMasterSubtitleTracks()
        #expect(engine.subtitleTracks.map(\.id) == [declared.id])
        #expect(engine.activeSubtitleTrackIndex == nil)
        #expect(!engine.isSubtitleActive)
    }

    @Test("the variant is resolved against the master")
    func variantResolves() {
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Subtitles",DEFAULT=YES,URI="subs.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,VIDEO-RANGE=PQ,SUBTITLES="subs",CLOSED-CAPTIONS=NONE
        stream.m3u8
        """
        #expect(RemoteHLSMediaFallback.mediaPlaylistURL(inMaster: master, at: base)?.absoluteString
                == "http://127.0.0.1:5000/hls/one/stream.m3u8")
    }

    @Test("a variant whose sound is a rendition of its own is no answer, it would play silent")
    func demuxedAudioIsRefused() {
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="One",DEFAULT=YES,URI="sound.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=4000000,VIDEO-RANGE=PQ,AUDIO="sound"
        stream.m3u8
        """
        #expect(RemoteHLSMediaFallback.mediaPlaylistURL(inMaster: master, at: base) == nil)
    }

    @Test("the best variant that carries its sound is taken over a better one that does not")
    func bestWithSound() {
        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="sound",NAME="One",DEFAULT=YES,URI="sound.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=9000000,AUDIO="sound"
        silent.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=2000000
        low.m3u8
        #EXT-X-STREAM-INF:BANDWIDTH=5000000
        high.m3u8
        """
        #expect(RemoteHLSMediaFallback.mediaPlaylistURL(inMaster: master, at: base)?.lastPathComponent
                == "high.m3u8")
    }

    @Test("a media playlist or anything else has nothing behind it")
    func nothingBehind() {
        #expect(RemoteHLSMediaFallback.mediaPlaylistURL(inMaster: "#EXTM3U\n#EXTINF:6,\na.m4s\n", at: base) == nil)
        #expect(RemoteHLSMediaFallback.mediaPlaylistURL(inMaster: "<html>", at: base) == nil)
    }
}
