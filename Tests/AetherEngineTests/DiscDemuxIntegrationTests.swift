import XCTest
@testable import AetherEngine

final class DiscDemuxIntegrationTests: XCTestCase {
    // Fixture ISO has a pack-start-code-only VOB: verifies disc routing reaches mpegps open without
    // DiscError. Real-stream decoding is covered by a manual real-ISO check outside CI.
    func test_discISORoutesToMpegPSOpen() throws {
        let data = ISO9660Fixture.make(files: [
            .init(name: "VTS_01_1.VOB", length: 2048),
        ])
        let demuxer = Demuxer()
        do {
            try demuxer.open(reader: DataIOReader(data: data), formatHint: nil)
            demuxer.close()
        } catch let e as DiscError {
            XCTFail("disc detection should not surface DiscError here: \(e)")
        } catch {
            // libav open error from toy payload is acceptable; disc path was taken.
        }
    }

    /// A small MP4 with a `free` box behind it. The box is zero except for the first byte of the UDF
    /// anchor's tag id, at the anchor's offset (sector 256).
    private func mediaHoldingOnlyTheAnchorID() throws -> Data {
        let anchor = 256 * 2048
        var file = try ProbeTestFixtures.hdr10Plus()
        let padding = anchor + 2048 - file.count
        file.append(contentsOf: [UInt8((padding >> 24) & 0xff), UInt8((padding >> 16) & 0xff),
                                 UInt8((padding >> 8) & 0xff), UInt8(padding & 0xff)])
        file.append(contentsOf: Array("free".utf8))
        file.append(Data(repeating: 0, count: padding - 8))
        file[anchor] = 0x02
        return file
    }

    // AE#1389: a local media file whose bytes at the UDF anchor's offset read as the anchor's tag id is
    // media, not a malformed disc. The reporting MP4 held them in its audio `stts` table.
    func test_localFileHoldingOnlyTheAnchorIDOpensAsMedia_AE1389() throws {
        let file = try mediaHoldingOnlyTheAnchorID()
        try ProbeTestFixtures.withFile(file) { url in
            let demuxer = Demuxer()
            defer { demuxer.close() }
            try demuxer.open(url: url)
            XCTAssertGreaterThanOrEqual(demuxer.videoStreamIndex, 0)
        }
    }

    // AE#1389: the same bytes through a custom reader, which is checked for a disc in the same way.
    func test_customReaderHoldingOnlyTheAnchorIDOpensAsMedia_AE1389() throws {
        let file = try mediaHoldingOnlyTheAnchorID()
        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(reader: DataIOReader(data: file), formatHint: "mp4")
        XCTAssertGreaterThanOrEqual(demuxer.videoStreamIndex, 0)
    }
}
