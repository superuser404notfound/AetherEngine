import Foundation
import Testing
@testable import AetherEngine

/// AE#1172: a probe opens a chosen disc title, and every title carries its clip layout and STN streams.
@Suite("Per-title Blu-ray facts before playback", .serialized, .timeLimit(.minutes(3)))
struct Issue1172DiscTitleFactsTests {

    /// Two titles on a clip each. 00002 runs 60 s and is the main title (id 0), 00001 runs 20 s (id 1).
    private static func twoTitleFolder() -> BluRayFolderTests.MemoryFolder {
        let stream = TinyTransportStreamFixture.data
        return BluRayFolderTests.MemoryFolder([
            ("BDMV/PLAYLIST/00001.mpls", BluRayFolderTests.mpls([(id: "00001", inT: 0, outT: 900_000)])),
            ("BDMV/PLAYLIST/00002.mpls", BluRayFolderTests.mpls([(id: "00002", inT: 0, outT: 2_700_000)])),
            ("BDMV/STREAM/00001.m2ts", stream),
            ("BDMV/STREAM/00002.m2ts", stream),
        ])
    }

    @Test("a probe with a title id opens that title")
    func probeOpensChosenTitle() throws {
        let folder = Self.twoTitleFolder()
        let probe = try AetherEngine.probe(source: .custom(folder), discTitleID: 1)
        #expect(probe.selectedDiscTitleID == 1)
        #expect(abs(probe.durationSeconds - 20) < 0.5)
        #expect(probe.videoCodecName == "h264")
        let clips = folder.openedPaths.filter { $0.hasPrefix("BDMV/STREAM/") }
        #expect(clips.contains("BDMV/STREAM/00001.m2ts"))
        #expect(!clips.contains("BDMV/STREAM/00002.m2ts"))
    }

    @Test("without a title id, or with one the disc lacks, the probe opens the main title")
    func probeFallsBackToMainTitle() throws {
        let plain = try AetherEngine.probe(source: .custom(Self.twoTitleFolder()))
        #expect(plain.selectedDiscTitleID == 0)
        #expect(abs(plain.durationSeconds - 60) < 0.5)
        let unknown = try AetherEngine.probe(source: .custom(Self.twoTitleFolder()), discTitleID: 7)
        #expect(unknown.selectedDiscTitleID == 0)
    }

    @Test("a source that is no disc reports no title")
    func nonDiscHasNoTitle() throws {
        let probe = try AetherEngine.probe(
            source: .custom(DataIOReader(data: TinyTransportStreamFixture.data)), discTitleID: 1)
        #expect(probe.selectedDiscTitleID == nil)
        #expect(probe.discChapters.isEmpty)
        #expect(probe.discTitles.isEmpty)
    }

    @Test("every probed title lists its clips with the playlist's own times")
    func titlesCarryClipLayout() throws {
        let probe = try AetherEngine.probe(source: .custom(Self.twoTitleFolder()))
        #expect(probe.discTitles.map(\.playlist) == ["00002.mpls", "00001.mpls"])
        #expect(probe.discTitles[0].clips == [
            DiscClipInfo(clipID: "00002", inTicks: 0, outTicks: 2_700_000, stcID: 0, connectionCondition: 0)])
        #expect(probe.discTitles[1].clips.map(\.durationSeconds) == [20])
    }

    @Test("a title's clips and streams map from the playlist")
    func titleInfoMapping() {
        let title = DiscTitle(
            id: 0, durationTicks: 180_000, bdClipIDs: ["00001", "00002"],
            bdClipInTimes: [0, 45_000], bdClipOutTimes: [90_000, 135_000], bdClipSTCIDs: [0, 1],
            bdPlaylist: "00800.mpls", bdConnectionConditions: [1, 6],
            bdStreams: [MPLSStream(kind: .video, pid: 0x1011, codingType: 0x24, language: nil),
                        MPLSStream(kind: .audio, pid: 0x1100, codingType: 0x86, language: "eng"),
                        MPLSStream(kind: .presentationGraphics, pid: 0x1200, codingType: 0x90, language: "deu"),
                        MPLSStream(kind: .interactiveGraphics, pid: 0x1400, codingType: 0x91, language: nil)])
        let info = title.titleInfo()
        #expect(info.clips == [
            DiscClipInfo(clipID: "00001", inTicks: 0, outTicks: 90_000, stcID: 0, connectionCondition: 1),
            DiscClipInfo(clipID: "00002", inTicks: 45_000, outTicks: 135_000, stcID: 1, connectionCondition: 6),
        ])
        #expect(info.streams == [
            DiscStreamInfo(kind: .video, pid: 0x1011, codingType: 0x24, codec: "hevc", language: nil),
            DiscStreamInfo(kind: .audio, pid: 0x1100, codingType: 0x86, codec: "dts", language: "eng"),
            DiscStreamInfo(kind: .subtitle, pid: 0x1200, codingType: 0x90, codec: "hdmv_pgs_subtitle", language: "deu"),
            DiscStreamInfo(kind: .interactiveGraphics, pid: 0x1400, codingType: 0x91, codec: nil, language: nil),
        ])
    }

    @Test("a DVD title has no clips and no streams")
    func dvdTitleIsEmpty() {
        let info = DiscTitle(id: 0, durationTicks: 45_000, dvdVTSN: 1, dvdTitleNumber: 1).titleInfo()
        #expect(info.clips.isEmpty)
        #expect(info.streams.isEmpty)
    }
}
