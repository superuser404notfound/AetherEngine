import Foundation
import Testing
@testable import AetherEngine

/// AE#1170 follow-up: confirmed Atmos and DTS:X flags belong to one source and one disc title, and the
/// Atmos pass reads the title that plays. Stream indices are per title, and every custom source shares
/// the placeholder `aether-custom://source`.
@Suite("Confirmed track flags follow the source and the disc title", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct ConfirmedTrackLedgerTitleTests {

    private static func eac3(id: Int, name: String = "Track") -> TrackInfo {
        TrackInfo(id: id, name: name, codec: "eac3", language: "eng", channels: 6,
                  bitrate: 768_000, isDefault: id == 1, isAtmos: false, isExternal: false)
    }

    private static func dts(id: Int) -> TrackInfo {
        TrackInfo(id: id, name: "DTS-HD MA", codec: "dts", language: "eng", channels: 8,
                  bitrate: 4_000_000, isDefault: true, isAtmos: false, isExternal: false)
    }

    private static func discEngine(title: Int?) throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.loadedURL = URL(string: "https://nas.local/movie.iso")!
        engine.activeDiscTitleID = title
        engine.ledgerDiscTitleID = title
        return engine
    }

    @Test("a JOC confirmed on one title does not flag the same stream index on another")
    func atmosLedgerStaysOnItsTitle() throws {
        let engine = try Self.discEngine(title: 0)
        engine.atmosLedger.insert(1, source: try #require(engine.trackLedgerSource), title: 0)

        engine.ledgerDiscTitleID = 1
        engine.audioTracks = [Self.eac3(id: 1)]
        engine.applyConfirmedTrackFlags()
        #expect(engine.audioTracks.first?.isAtmos == false)

        // Back on the first title, its confirmation is still there.
        engine.ledgerDiscTitleID = 0
        engine.applyConfirmedTrackFlags()
        #expect(engine.audioTracks.first?.isAtmos == true)
    }

    @Test("a DTS:X verdict on one title does not flag the same stream index on another")
    func dtsxLedgerStaysOnItsTitle() throws {
        let engine = try Self.discEngine(title: 0)
        engine.audioTracks = [Self.dts(id: 1)]
        engine.recordConfirmedDTSX(streamIndex: 1)
        #expect(engine.audioTracks.first?.isDTSX == true)

        engine.ledgerDiscTitleID = 1
        engine.audioTracks = [Self.dts(id: 1)]
        engine.applyConfirmedTrackFlags()
        #expect(engine.audioTracks.first?.isDTSX == false)
    }

    @Test("a same-title reload keeps the flags while stopInternal has cleared the playing title")
    func reloadKeepsTheFlags() throws {
        let engine = try Self.discEngine(title: 2)
        engine.audioTracks = [Self.dts(id: 1)]
        engine.recordConfirmedDTSX(streamIndex: 1)
        engine.atmosLedger.insert(3, source: try #require(engine.trackLedgerSource), title: 2)

        // stopInternal clears activeDiscTitleID for the length of the reload; the native path republishes
        // the track list and reports its pick in that window.
        engine.activeDiscTitleID = nil
        engine.audioTracks = [Self.dts(id: 1), Self.eac3(id: 3)]
        engine.applyConfirmedTrackFlags()
        engine.recordConfirmedDTSX(streamIndex: 1)
        #expect(engine.audioTracks.first?.isDTSX == true)
        #expect(engine.audioTracks.last?.isAtmos == true)
    }

    @Test("a new source starts an empty ledger")
    func newSourceStartsOver() {
        var ledger = ConfirmedTrackLedger()
        ledger.insert(1, source: "a", title: nil)
        #expect(ledger.confirmed(source: "a", title: nil) == [1])
        ledger.insert(2, source: "b", title: nil)
        #expect(ledger.confirmed(source: "a", title: nil).isEmpty)
        #expect(ledger.confirmed(source: "b", title: nil) == [2])
    }

    @Test("two custom loads keep separate ledgers")
    func customLoadsDoNotShareALedger() async throws {
        let engine = try AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(source: .custom(DataIOReader(data: try ProbeTestFixtures.combined()), formatHint: "mp4"))
        let first = try #require(engine.trackLedgerSource)
        _ = try await engine.load(source: .custom(DataIOReader(data: try ProbeTestFixtures.combined()), formatHint: "mp4"))
        let second = try #require(engine.trackLedgerSource)
        #expect(first != second)
        #expect(first != "aether-custom://source")
    }

    @Test("the Atmos pass opens the selected title of a disc folder")
    nonisolated func atmosOpenReadsTheSelectedTitle() {
        let stream = TinyTransportStreamFixture.data
        let folder = BluRayFolderTests.MemoryFolder([
            ("BDMV/PLAYLIST/00001.mpls", BluRayFolderTests.mpls([(id: "00001", inT: 0, outT: 900_000)])),
            ("BDMV/PLAYLIST/00002.mpls", BluRayFolderTests.mpls([(id: "00002", inT: 0, outT: 2_700_000)])),
            ("BDMV/STREAM/00001.m2ts", stream),
            ("BDMV/STREAM/00002.m2ts", stream),
        ])
        let demuxer = Demuxer()
        defer { demuxer.close() }
        _ = AetherEngine.openAtmosConfirmationDemuxer(
            demuxer, url: URL(string: "aether-custom://source")!, reader: folder, formatHint: nil, headers: [:],
            callerProbesize: nil, callerMaxAnalyzeDuration: nil, selectTitleID: 1)
        let clips = folder.openedPaths.filter { $0.hasPrefix("BDMV/STREAM/") }
        #expect(clips.contains("BDMV/STREAM/00001.m2ts"))
        #expect(!clips.contains("BDMV/STREAM/00002.m2ts"))
    }
}
