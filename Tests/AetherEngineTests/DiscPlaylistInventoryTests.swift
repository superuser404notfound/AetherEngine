import Foundation
import Testing
@testable import AetherEngine

/// AE#1255: every `.mpls` of a Blu-ray is either a title or named in `discPlaylistInventory` with the
/// reason, and the inventory says whether the scan read the whole PLAYLIST directory.
@Suite("Blu-ray playlist inventory (AE#1255)", .serialized, .timeLimit(.minutes(3)))
struct DiscPlaylistInventoryTests {

    typealias Folder = BluRayFolderTests.MemoryFolder
    private typealias Excluded = ExcludedDiscPlaylist

    /// One 20 s feature, a 1 s menu, a repeated-clip decoy, a file that is no playlist, and an empty one.
    static func mixedFolder(preferredPlaylist: String? = nil) -> Folder {
        Folder([
            ("BDMV/index.bdmv", Data([0x49, 0x4E, 0x44, 0x58])),
            ("BDMV/PLAYLIST/00800.mpls", BluRayFolderTests.mpls([(id: "00001", inT: 63000, outT: 963_000)])),
            ("BDMV/PLAYLIST/00801.mpls", BluRayFolderTests.mpls([(id: "00005", inT: 0, outT: 45_000)])),
            ("BDMV/PLAYLIST/00802.mpls", BluRayFolderTests.mpls(Array(repeating: (id: "00003", inT: 0, outT: 225_000), count: 3))),
            ("BDMV/PLAYLIST/00803.mpls", Data("not a playlist".utf8)),
            ("BDMV/PLAYLIST/00804.mpls", Data()),
            ("BDMV/STREAM/00001.m2ts", TinyTransportStreamFixture.data),
        ], preferredPlaylist: preferredPlaylist)
    }

    @Test("each playlist is a title or excluded with its reason, and the scan reports complete")
    func everyPlaylistIsAccountedFor() throws {
        let info = try #require(try DiscReader.wrap(Self.mixedFolder()))
        #expect(info.titles.map(\.bdPlaylist) == ["00800.mpls"])
        let inventory = try #require(info.playlistInventory)
        #expect(inventory.excluded == [
            Excluded(playlist: "00801.mpls", reason: .tooShort),
            Excluded(playlist: "00802.mpls", reason: .repeatedClipDecoy),
            Excluded(playlist: "00803.mpls", reason: .unparsable),
            Excluded(playlist: "00804.mpls", reason: .unreadable),
        ])
        #expect(inventory.isComplete)
    }

    @Test("when the rules would leave no title, every playlist is a title and nothing is excluded")
    func fallbackExcludesNothing() throws {
        let info = try #require(try DiscReader.wrap(DiscPlaylistSelectionTests.twoTitleFolder()))
        #expect(info.titles.count == 2)
        #expect(info.playlistInventory == DiscPlaylistInventory(excluded: [], scanStop: nil))
    }

    @Test("a folder read for its preferred playlist names the others as not scanned and is not complete")
    func preferredPlaylistIsPartial() throws {
        let info = try #require(try DiscReader.wrap(Self.mixedFolder(preferredPlaylist: "00800.mpls")))
        let inventory = try #require(info.playlistInventory)
        #expect(inventory.scanStop == .preferredPlaylistOnly)
        #expect(!inventory.isComplete)
        #expect(inventory.excluded.map(\.playlist) == ["00801.mpls", "00802.mpls", "00803.mpls", "00804.mpls"])
        #expect(inventory.excluded.allSatisfy { $0.reason == .notScanned })
    }

    @Test("a run of unreadable playlists stops the scan, and the rest are named as not scanned")
    func unreadableRunStopsTheScan() {
        let entries = (0..<20).map { UDFEntry(name: String(format: "%05d.mpls", $0), isDir: false, icbBlock: 7, icbPartRef: 1) }
        let scan = DiscReader.scanPlaylistDirectory(entries, name: \.name,
                                                    extents: { _ in [(offset: 0, length: 100)] },
                                                    read: { _, _ in [] })
        #expect(scan.stop == .unreadableRun)
        #expect(scan.parsed.isEmpty)
        #expect(scan.excluded.count == 20)
        #expect(scan.excluded.prefix(16).allSatisfy { $0.reason == .unreadable })
        #expect(scan.excluded.suffix(4).allSatisfy { $0.reason == .notScanned })
    }

    @Test("a playlist that declares more than 8 MB is excluded as too large without a read")
    func oversizedIsNotRead() {
        var reads = 0
        let entries = [UDFEntry(name: "00000.mpls", isDir: false, icbBlock: 7, icbPartRef: 1)]
        let scan = DiscReader.scanPlaylistDirectory(entries, name: \.name,
                                                    extents: { _ in [(offset: 0, length: 64 * 1024 * 1024)] },
                                                    read: { _, _ in reads += 1; return [] })
        #expect(scan.excluded == [Excluded(playlist: "00000.mpls", reason: .tooLarge)])
        #expect(scan.stop == nil)
        #expect(reads == 0)
    }

    @Test("the file limit stops the scan and names what is left")
    func fileLimitStopsTheScan() {
        let count = DiscReader.maxPlaylistFiles + 3
        let entries = (0..<count).map { UDFEntry(name: String(format: "%05d.mpls", $0), isDir: false, icbBlock: 7, icbPartRef: 1) }
        let bytes = [UInt8](BluRayFolderTests.mpls([(id: "00001", inT: 0, outT: 900_000)]))
        let length = Int64(bytes.count)
        let scan = DiscReader.scanPlaylistDirectory(entries, name: \.name,
                                                    extents: { _ in [(offset: Int64(0), length: length)] },
                                                    read: { _, _ in bytes })
        #expect(scan.stop == .fileLimit)
        #expect(scan.parsed.count == DiscReader.maxPlaylistFiles)
        let reasons: [ExcludedDiscPlaylist.Reason] = scan.excluded.map(\.reason)
        #expect(reasons == [.notScanned, .notScanned, .notScanned])
    }

    @Test("the public probe carries the inventory")
    func probeCarriesIt() throws {
        let probe = try AetherEngine.probe(source: .custom(Self.mixedFolder()))
        #expect(probe.discTitles.map(\.playlist) == ["00800.mpls"])
        #expect(probe.discPlaylistInventory?.excluded.count == 4)
        #expect(probe.discPlaylistInventory?.isComplete == true)
    }

    @Test("an image's cache hit reports the same inventory as the read")
    func cacheHitKeepsIt() throws {
        try DiscRecognitionCache.$scoped.withValue(DiscRecognitionCache.Store()) {
            let first = try #require(try DiscReader.wrap(DataIOReader(data: UDFFixture.blurayImage()), cacheKey: "ae1255://image"))
            let read = try #require(first.playlistInventory)
            // Zeros are no disc: only a cache hit can answer this one.
            let blank = DataIOReader(data: Data(repeating: 0, count: 600 * 1024))
            let hit = try #require(try DiscReader.wrap(blank, cacheKey: "ae1255://image"))
            #expect(hit.playlistInventory == read)
        }
    }

    @Test("a PLAYLIST directory read only in part is never reported complete")
    func partlyReadDirectoryIsIncomplete() throws {
        // A descriptor that is no file identifier, where the next playlist's identifier would be.
        let broken = try #require(try DiscReader.wrap(DataIOReader(data: UDFFixture.blurayImage(
            playlistDirTrailer: [0x07, 0x00] + [UInt8](repeating: 0xAB, count: 46)))))
        #expect(broken.titles.map(\.bdPlaylist) == ["00000.mpls"])
        #expect(broken.playlistInventory?.scanStop == .directoryIncomplete)
        // Zeros after the last identifier are padding, not a lost entry.
        let padded = try #require(try DiscReader.wrap(DataIOReader(data: UDFFixture.blurayImage(
            playlistDirTrailer: [UInt8](repeating: 0, count: 48)))))
        #expect(padded.playlistInventory?.isComplete == true)
    }

    @Test("after a scan stop the notScanned list ends at the file bound")
    func notScannedIsBounded() {
        var scan = DiscReader.PlaylistScan()
        scan.notScanned((0..<(DiscReader.maxPlaylistFiles * 3)).lazy.map { String(format: "%06d.mpls", $0) })
        #expect(scan.excluded.count == DiscReader.maxPlaylistFiles)
    }

    @Test("a DVD has no playlists, so it has no inventory")
    func dvdHasNone() throws {
        let info = try #require(try DiscReader.wrap(DVDFolderTests.folder()))
        #expect(info.playlistInventory == nil)
    }
}
