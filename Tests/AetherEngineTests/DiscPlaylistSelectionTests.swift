import Foundation
import Testing
@testable import AetherEngine

/// AE#1171: a Blu-ray title opened and switched by its playlist name, on an image and on a folder.
@Suite("Disc titles by playlist name", .serialized, .timeLimit(.minutes(3)))
struct DiscPlaylistSelectionTests {

    typealias Folder = BluRayFolderTests.MemoryFolder

    /// Two playable titles: 00800 plays both halves of the tiny stream (8 s, id 0), 00801 only the first
    /// half (4 s, id 1). Both sit under the selector's 10 s floor, so both stay titles, longest first.
    static func twoTitleFolder(preferredPlaylist: String? = nil) -> Folder {
        let stream = TinyTransportStreamFixture.data
        let split = (stream.count / 188 / 2) * 188
        return Folder([
            ("BDMV/index.bdmv", Data([0x49, 0x4E, 0x44, 0x58])),
            ("BDMV/PLAYLIST/00800.mpls", BluRayFolderTests.mpls([(id: "00001", inT: 63000, outT: 243000),
                                                                 (id: "00002", inT: 243000, outT: 423000)])),
            ("BDMV/PLAYLIST/00801.mpls", BluRayFolderTests.mpls([(id: "00001", inT: 63000, outT: 243000)])),
            ("BDMV/STREAM/00001.m2ts", Data(stream.prefix(split))),
            ("BDMV/STREAM/00002.m2ts", Data(stream.suffix(from: split))),
        ], preferredPlaylist: preferredPlaylist)
    }

    static func playlistsRead(_ folder: Folder) -> Set<String> {
        Set(folder.openedPaths.filter { $0.contains("/PLAYLIST/") })
    }

    // MARK: - Recognition

    @Test("a playlist name picks its title, whatever case or suffix the host writes")
    func nameMatching() throws {
        for name in ["00801.mpls", "00801.MPLS", "00801"] {
            let info = try #require(try DiscReader.wrap(Self.twoTitleFolder(), selectPlaylist: name))
            #expect(info.selectedTitleIndex == 1, "\(name)")
            #expect(info.selectedTitle?.bdPlaylist == "00801.mpls", "\(name)")
        }
    }

    @Test("a playlist name wins over a title id, and a name the disc lacks opens the main title")
    func precedenceAndFallback() throws {
        let named = try #require(try DiscReader.wrap(Self.twoTitleFolder(), selectTitleID: 0, selectPlaylist: "00801"))
        #expect(named.selectedTitleIndex == 1)
        let missing = try #require(try DiscReader.wrap(Self.twoTitleFolder(), selectTitleID: 1, selectPlaylist: "00999"))
        #expect(missing.selectedTitleIndex == 0)
    }

    @Test("on a folder with a preferred playlist, a pick by name reads every playlist and lists the whole disc")
    func pickByNameIgnoresThePreference() throws {
        let folder = Self.twoTitleFolder(preferredPlaylist: "00800.mpls")
        let info = try #require(try DiscReader.wrap(folder, selectPlaylist: "00801"))
        #expect(info.titles.map(\.bdPlaylist) == ["00800.mpls", "00801.mpls"])
        #expect(info.selectedTitleIndex == 1)
        #expect(Self.playlistsRead(folder) == ["BDMV/PLAYLIST/00800.mpls", "BDMV/PLAYLIST/00801.mpls"])
    }

    @Test("the engine's folder override reads what it prefers, and its independent copies do too")
    func overrideKeepsItsPreference() throws {
        let host = Self.twoTitleFolder(preferredPlaylist: "00800.mpls")
        let whole = DiscFolderPlaylistOverride(base: host, preferredPlaylist: nil)
        #expect(try DiscReader.wrap(whole, selectTitleID: 1)?.selectedTitle?.bdPlaylist == "00801.mpls")

        let moved = DiscFolderPlaylistOverride(base: whole, preferredPlaylist: "00801.mpls")
        #expect(moved.base === host)  // never a chain of overrides
        let info = try #require(try DiscReader.wrap(moved))
        #expect(info.titles.map(\.bdPlaylist) == ["00801.mpls"])
        // MemoryFolder has no independent reader, so neither has the override: the engine then skips
        // the side features rather than reading the folder's own preference.
        #expect(moved.makeIndependentReader() == nil)
    }

    @Test("a folder names a playlist as it lists it, or not at all")
    func listedName() {
        let folder = Self.twoTitleFolder()
        #expect(DiscPlaylistName.listed("00801", in: folder) == "00801.mpls")
        #expect(DiscPlaylistName.listed("00801.MPLS", in: folder) == "00801.mpls")
        #expect(DiscPlaylistName.listed("00002", in: folder) == nil)  // a clip, not a playlist
    }

    @Test("a pick by name on an image is cached under the id it resolved to, never under the main title's nil")
    func imageCacheKey() throws {
        try DiscRecognitionCache.$scoped.withValue(DiscRecognitionCache.Store()) {
            let image = UDFFixture.blurayImage()
            let info = try #require(try DiscReader.wrap(DataIOReader(data: image), selectPlaylist: "00000",
                                                        cacheKey: "ae1171://image"))
            #expect(info.selectedTitle?.bdPlaylist == "00000.mpls")
            #expect(DiscRecognitionCache.lookup(key: "ae1171://image", selectTitleID: 0) != nil)
            #expect(DiscRecognitionCache.lookup(key: "ae1171://image", selectTitleID: nil) == nil)
        }
    }

    @Test("the public probe opens a title by its playlist name")
    func probeByName() throws {
        let folder = Self.twoTitleFolder(preferredPlaylist: "00800.mpls")
        let probe = try AetherEngine.probe(source: .custom(folder), discPlaylist: "00801.mpls")
        #expect(probe.selectedDiscTitleID == 1)
        #expect(probe.discTitles.map(\.playlist) == ["00800.mpls", "00801.mpls"])
        #expect(abs(probe.durationSeconds - 4) < 1)
    }

    @Test("a pick of the folder's own preferred playlist keeps the one-playlist read")
    func pickOfThePreferenceReadsOne() throws {
        let folder = Self.twoTitleFolder(preferredPlaylist: "00801.mpls")
        let info = try #require(try DiscReader.wrap(folder, selectPlaylist: "00801"))
        #expect(info.titles.map(\.bdPlaylist) == ["00801.mpls"])
        #expect(Self.playlistsRead(folder) == ["BDMV/PLAYLIST/00801.mpls"])
    }

    @Test("after an earlier open of an image, a pick by name comes out of the cache and reads nothing")
    func imagePickByNameHitsTheCache() throws {
        try DiscRecognitionCache.$scoped.withValue(DiscRecognitionCache.Store()) {
            _ = try #require(try DiscReader.wrap(DataIOReader(data: UDFFixture.blurayImage()), cacheKey: "ae1171://warm"))
            // Zeros are no disc: only a cache hit can answer this one.
            let blank = DataIOReader(data: Data(repeating: 0, count: 600 * 1024))
            let info = try #require(try DiscReader.wrap(blank, selectPlaylist: "00000.mpls", cacheKey: "ae1171://warm"))
            #expect(info.selectedTitle?.bdPlaylist == "00000.mpls")
        }
    }

    // MARK: - A session

    @Test("load by playlist on a preferred-playlist folder lists the whole disc, and a switch by id keeps it")
    @MainActor
    func loadByNameThenSwitchByID() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(source: .custom(Self.twoTitleFolder(preferredPlaylist: "00800.mpls")),
                                  discPlaylist: "00801")
        #expect(engine.discTitles.map(\.playlist) == ["00800.mpls", "00801.mpls"])
        #expect(engine.activeDiscTitleID == 1)

        engine.selectTitle(id: 0)
        try await waitFor { engine.activeDiscTitleID == 0 }
        // The reload reopened the session's folder, which reads the whole disc, not the host's preference.
        #expect(engine.discTitles.map(\.playlist) == ["00800.mpls", "00801.mpls"])
        #expect(engine.selectedDiscTitle?.playlist == "00800.mpls")
    }

    @Test("a folder that reads only its preferred playlist switches to another by name")
    @MainActor
    func switchByNameOnAPreferredFolder() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(source: .custom(Self.twoTitleFolder(preferredPlaylist: "00800.mpls")))
        #expect(engine.discTitles.map(\.playlist) == ["00800.mpls"])

        let identity = engine.trackLedgerSource
        engine.selectTitle(playlist: "00801.MPLS")
        try await waitFor { engine.selectedDiscTitle?.playlist == "00801.mpls" }
        #expect(engine.discTitles.map(\.playlist) == ["00801.mpls"])
        // Both playlists are title 0 of their one-title list, so the Atmos and DTS:X evidence must not be
        // keyed by the same source for both.
        #expect(engine.trackLedgerSource != identity)
        #expect(engine.activeDiscTitleID == 0)

        engine.selectTitle(playlist: "00999")  // not on the disc: nothing moves
        #expect(engine.selectedDiscTitle?.playlist == "00801.mpls")
    }
}
