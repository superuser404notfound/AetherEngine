import AetherLibavcodec
import Testing
import Foundation
@testable import AetherEngine

/// AetherEngine#88: registry semantics for external subtitle tracks. IDs are synthetic
/// (base + registration ordinal, monotonic per load), tracks appear in subtitleTracks, and
/// removal cleans registry + list + an active selection.
@MainActor
struct ExternalSubtitleRegistryTests {

    private func makeTrack(_ name: String = "x", lang: String? = "de") -> ExternalSubtitleTrack {
        ExternalSubtitleTrack(url: URL(string: "https://s/\(name).srt")!, name: name, language: lang)
    }

    @Test("add assigns base-offset monotonic ids and appends to subtitleTracks")
    func addAssignsIDs() throws {
        let engine = AetherEngine()
        let a = engine.addExternalSubtitleTrack(makeTrack("a"))
        let b = engine.addExternalSubtitleTrack(makeTrack("b"))
        #expect(a.id == AetherEngine.externalSubtitleTrackIDBase)
        #expect(b.id == AetherEngine.externalSubtitleTrackIDBase + 1)
        #expect(engine.subtitleTracks.map(\.id) == [a.id, b.id])
        #expect(engine.subtitleTracks.allSatisfy { $0.isExternal })
        #expect(engine.externalSubtitleRegistry.count == 2)
    }

    @Test("remove delists the track and drops the registry entry; ordinals are not reused")
    func removeDelists() throws {
        let engine = AetherEngine()
        let a = engine.addExternalSubtitleTrack(makeTrack("a"))
        _ = engine.addExternalSubtitleTrack(makeTrack("b"))
        engine.removeExternalSubtitleTrack(id: a.id)
        #expect(engine.subtitleTracks.count == 1)
        #expect(engine.externalSubtitleRegistry[a.id] == nil)
        let c = engine.addExternalSubtitleTrack(makeTrack("c"))
        #expect(c.id == AetherEngine.externalSubtitleTrackIDBase + 2)
    }

    @Test("AE#1510: a file URL finds every track registered for it, and none once they are gone")
    func idsForAURL() throws {
        let engine = AetherEngine()
        let file = URL(fileURLWithPath: "/movies/film.mks")
        let first = engine.addExternalSubtitleTrack(ExternalSubtitleTrack(url: file, sourceStreamIndex: 0))
        _ = engine.addExternalSubtitleTrack(makeTrack("a"))
        let second = engine.addExternalSubtitleTrack(ExternalSubtitleTrack(url: file, sourceStreamIndex: 1))
        #expect(engine.externalSubtitleTrackIDs(for: URL(fileURLWithPath: "/movies/extras/../film.mks")) == [first.id, second.id])
        #expect(engine.externalSubtitleTrackIDs(for: URL(string: "https://s/a.srt")!).count == 1)
        #expect(engine.externalSubtitleTrackIDs(for: URL(string: "https://s/b.srt")!).isEmpty)
        engine.removeExternalSubtitleTrack(id: first.id)
        #expect(engine.externalSubtitleTrackIDs(for: file) == [second.id])
        engine.stop()
        #expect(engine.externalSubtitleTrackIDs(for: file).isEmpty)
    }

    @Test("AE#1512: which tracks can be the second subtitle")
    func secondaryEligibility() throws {
        func track(_ id: Int, _ codec: String, native: Bool = false) -> TrackInfo {
            TrackInfo(id: id, name: "t", codec: codec, language: nil, isDefault: false, isNativelyRenderedSubtitle: native)
        }
        let engine = AetherEngine()
        defer { engine.stop() }
        engine.loadedURL = URL(string: "https://s/film.mkv")!
        engine.subtitleTracks = [
            track(2, "subrip"), track(3, "hdmv_pgs_subtitle"), track(4, "eia_608"), track(5, "ttml"),
            track(AetherEngine.a53ClosedCaptionTrackID, "eia_608"),
            track(AetherEngine.cea708ClosedCaptionTrackIDBase + 2, "eia_708"),
            track(200_000, "webvtt", native: true),
            track(AetherEngine.liveSubtitleRenditionTrackIDBase, "webvtt"),
        ]
        let sidecar = engine.addExternalSubtitleTrack(makeTrack("a"))
        // An audio-only session lists embedded subtitles and keeps no packets for them.
        #expect(engine.subtitleTracks.map(\.id).filter { engine.canSelectSecondarySubtitleTrack(index: $0) } == [sidecar.id])
        engine.softwareSubtitlePacketStore = SubtitlePacketStore()
        #expect(engine.subtitleTracks.map(\.id).filter { engine.canSelectSecondarySubtitleTrack(index: $0) }
                == [2, 3, sidecar.id])
        #expect(!engine.canSelectSecondarySubtitleTrack(index: 9))
        #expect(engine.subtitleTracks.filter(\.isClosedCaption).count == 3)
    }

    @Test("AE#1550: an embedded track counts under the name the demuxer gives it", arguments: [
        AV_CODEC_ID_SUBRIP, AV_CODEC_ID_ASS, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT,
        AV_CODEC_ID_HDMV_PGS_SUBTITLE, AV_CODEC_ID_DVB_SUBTITLE, AV_CODEC_ID_DVD_SUBTITLE,
    ])
    func secondaryEligibilityUsesDecoderNames(codecID: AVCodecID) throws {
        let decoder = try #require(avcodec_find_decoder(codecID))
        let engine = AetherEngine()
        defer { engine.stop() }
        engine.loadedURL = URL(string: "https://s/film.mkv")!
        engine.softwareSubtitlePacketStore = SubtitlePacketStore()
        engine.subtitleTracks = [
            TrackInfo(id: 2, name: "t", codec: String(cString: decoder.pointee.name), language: nil, isDefault: false),
            TrackInfo(id: 3, name: "t", codec: String(cString: avcodec_get_name(codecID)), language: nil, isDefault: false),
        ]
        #expect(engine.canSelectSecondarySubtitleTrack(index: 2))
        #expect(engine.canSelectSecondarySubtitleTrack(index: 3))
    }

    @Test("removing the ACTIVE external track clears the primary subtitle")
    func removeActiveClears() throws {
        let engine = AetherEngine()
        let a = engine.addExternalSubtitleTrack(makeTrack("a"))
        engine.isSubtitleActive = true
        engine.activeSubtitleTrackIndex = a.id
        engine.removeExternalSubtitleTrack(id: a.id)
        #expect(!engine.isSubtitleActive)
        #expect(engine.activeSubtitleTrackIndex == nil)
    }

    @Test("removing an embedded id no-ops")
    func removeEmbeddedNoop() throws {
        let engine = AetherEngine()
        _ = engine.addExternalSubtitleTrack(makeTrack("a"))
        engine.removeExternalSubtitleTrack(id: 3)
        #expect(engine.subtitleTracks.count == 1)
    }

    @Test("stop clears the registry and resets ordinals")
    func stopClears() throws {
        let engine = AetherEngine()
        _ = engine.addExternalSubtitleTrack(makeTrack("a"))
        engine.stop()
        #expect(engine.externalSubtitleRegistry.isEmpty)
        #expect(engine.subtitleTracks.isEmpty)
        let b = engine.addExternalSubtitleTrack(makeTrack("b"))
        #expect(b.id == AetherEngine.externalSubtitleTrackIDBase)
    }

    @Test("LoadOptions carries external declarations")
    func loadOptionsField() {
        let opts = LoadOptions(externalSubtitles: [makeTrack("a")])
        #expect(opts.externalSubtitles.count == 1)
    }
}
