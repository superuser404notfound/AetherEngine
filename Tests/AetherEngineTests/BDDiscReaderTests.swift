import XCTest
@testable import AetherEngine

final class BDDiscReaderTests: XCTestCase {
    private func bdImage() -> Data { UDFFixture.blurayImage() }

    func test_wrapReturnsMpegtsConcatForBD() throws {
        let info = try XCTUnwrap(try DiscReader.wrap(DataIOReader(data: bdImage())))
        XCTAssertEqual(info.formatHint, "mpegts")
        XCTAssertEqual(info.titles.count, 1)  // single-playlist fixture -> one title
        XCTAssertEqual(info.selectedTitleIndex, 0)
        XCTAssertEqual(info.titles.first?.titleInfo().playlist, "00000.mpls")  // #1034: the name in the UDF directory
        XCTAssertTrue(info.clipTimeline.isEmpty)  // AE#105: single-clip title needs no normalization (no-op)
        var buf = [UInt8](repeating: 0, count: 5)
        _ = buf.withUnsafeMutableBufferPointer { info.reader.read($0.baseAddress, size: 5) }
        XCTAssertEqual(buf, [0x00,0x00,0x00,0x00,0x47])
    }

    func test_nilForNonDisc() throws {
        XCTAssertNil(try DiscReader.wrap(DataIOReader(data: Data(repeating: 0, count: 600*1024))))
    }

    /// A source of zeros that holds `bytes` at the offset of the UDF anchor (sector 256).
    private func source(holdingAtTheAnchor bytes: [UInt8]) -> Data {
        var data = Data(repeating: 0, count: 257 * 2048)
        data.replaceSubrange(256 * 2048 ..< 256 * 2048 + bytes.count, with: bytes)
        return data
    }

    // AE#1389: the anchor's tag id is two bytes, and an ordinary file can hold them at that offset. The
    // reporting MP4 did, inside its audio `stts` table (2 samples of 1152 ticks, 1 of 1153), and was
    // refused with "Disc: malformed structure (no LVD)". Neither source has the rest of an anchor's tag:
    // the first has checksum 0 against a sum of 2 and names sector 0, the second has 0x80 against 0x8c
    // and names sector 129.
    func test_anchorIDAloneIsNoDisc_AE1389() throws {
        let idOnly = source(holdingAtTheAnchor: [0x02, 0x00])
        XCTAssertFalse(DiscReader.looksLikeUDF(DataIOReader(data: idOnly)))
        XCTAssertNil(try DiscReader.wrap(DataIOReader(data: idOnly)))
        let reported: [UInt8] = [0x02, 0x00, 0x00, 0x04, 0x80, 0x00, 0x00, 0x00,
                                 0x01, 0x00, 0x00, 0x04, 0x81, 0x00, 0x00, 0x00]
        XCTAssertNil(try DiscReader.wrap(DataIOReader(data: source(holdingAtTheAnchor: reported))))
    }

    // AE#1389: the checksum and the sector number both count. A checksum that holds beside another
    // sector's number is no anchor, and neither is the right sector beside a checksum that does not hold.
    func test_anchorNeedsItsChecksumAndItsSector_AE1389() {
        func tag(location: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 16)
            UDFFixture.tag(2, location: location, into: &bytes)
            return bytes
        }
        func isAnchor(_ bytes: [UInt8]) -> Bool {
            DiscReader.looksLikeUDF(DataIOReader(data: source(holdingAtTheAnchor: bytes)))
        }
        XCTAssertTrue(isAnchor(tag(location: 256)))
        XCTAssertFalse(isAnchor(tag(location: 255)))
        var damaged = tag(location: 256)
        damaged[4] &+= 1
        XCTAssertFalse(isAnchor(damaged))
    }

    // AE#1389: the tag is read whole, or the source is no disc. An image that ends one byte short of its
    // anchor's tag has no anchor, although the byte it lacks is a zero. A reader that hands a disc over
    // five bytes at a time still has one.
    func test_anchorTagIsReadWhole_AE1389() throws {
        let cutShort = Data(bdImage().prefix(256 * 2048 + 15))
        XCTAssertNil(try DiscReader.wrap(DataIOReader(data: cutShort)))
        XCTAssertTrue(DiscReader.looksLikeUDF(ProbeRecordingReader(data: bdImage(), chunkSize: 5)))
    }

    // Regression for #62: a real UDF 2.50 Blu-ray stores directory data inside the
    // metadata partition (short_ad, metadata-virtual) while the m2ts payload lives in
    // the physical partition (long_ad, ref 0). The old extentPartRef mapped a metadata
    // FE's short_ad to the physical partition, so the root directory read garbage and
    // BDMV was never found. The inspector must now report a recognized Blu-ray.
    func test_inspectReportsBluRay() throws {
        let d = DiscInspector.inspect(DataIOReader(data: bdImage()))
        XCTAssertEqual(d.kind, .bluRay)
        XCTAssertTrue(d.bdmvPresent)
        XCTAssertEqual(d.selectedTitleClipIDs, ["00001"])
        XCTAssertGreaterThanOrEqual(d.resolvedM2TSExtentCount, 2)
        XCTAssertTrue(d.wrapRecognized)
        XCTAssertEqual(d.wrapFormatHint, "mpegts")
    }

    // #67: selectTitle threads a title id into wrap. An out-of-range id must clamp to the main
    // title (index 0), not crash or leak a stale id from a previously played disc. This is the
    // cross-disc-bleed safety net selectTitle(id:) and the bg-resume reload both rely on.
    func test_wrapSelectTitleIDOutOfRangeClampsToMain() throws {
        let info = try XCTUnwrap(try DiscReader.wrap(DataIOReader(data: bdImage()), selectTitleID: 7))
        XCTAssertEqual(info.titles.count, 1)
        XCTAssertEqual(info.selectedTitleIndex, 0)
    }

    func test_wrapSelectTitleIDInRangeSelectsIt() throws {
        let info = try XCTUnwrap(try DiscReader.wrap(DataIOReader(data: bdImage()), selectTitleID: 0))
        XCTAssertEqual(info.selectedTitleIndex, 0)
        XCTAssertEqual(info.selectedTitle?.id, 0)
    }

    func test_inspectListsTitles() throws {
        let d = DiscInspector.inspect(DataIOReader(data: bdImage()))
        XCTAssertEqual(d.titles.count, 1)                          // single-playlist fixture -> one title
        XCTAssertEqual(d.titles[0].id, 0)
        XCTAssertEqual(d.selectedTitleIndex, 0)
        XCTAssertTrue(d.titles[0].chapterStartsSeconds.isEmpty)    // the fixture playlist declares no PlayListMarks
    }
}
