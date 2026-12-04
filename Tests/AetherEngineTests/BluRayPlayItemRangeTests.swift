import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A Blu-ray play item plays only its clip's IN..OUT part, cut at the EP map's keyframes (AE#1169). Before,
/// every title played its clips whole, so a TV disc with several episodes in one `.m2ts` started each
/// episode at the first one.
@Suite("Blu-ray play item ranges", .offCooperativePool, .timeLimit(.minutes(3)))
struct BluRayPlayItemRangeTests {
    typealias EP = BluRayEPMapSeekTests

    /// 45 kHz ticks of a keyframe in the tiny fixture, at the map's 256-tick precision.
    static func ticks(_ seconds: Double) -> UInt64 { UInt64(seconds * 45000) / 256 * 256 }

    // MARK: - The cut

    @Test("a part starts at the keyframe before in_time and ends where the keyframe at out_time starts")
    func cutsAtKeyframes() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_500, outTime: 288_000,
                                                  clipLength: Int64(EP.tinyM2TS.count)))
        #expect(cut.byteStart == Int64(14 * 192))      // the 3.4 s keyframe
        #expect(cut.byteEnd == Int64(26 * 192))        // the 6.4 s keyframe
        #expect(cut.startTicks == Self.ticks(3.4))
        #expect(cut.endTicks == Self.ticks(6.4))
    }

    @Test("a keyframe the map reads up to 256 ticks early still ends the part at out_time")
    func endKeyframeWithinMapPrecision() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_500,
                                                  outTime: Self.ticks(6.4) + 256, clipLength: Int64(EP.tinyM2TS.count)))
        #expect(cut.byteEnd == Int64(26 * 192))
    }

    @Test("a part that covers the whole clip, or a clip without a map, is not cut")
    func wholeClipIsNotCut() {
        let length = Int64(EP.tinyM2TS.count)
        #expect(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 63_000, outTime: 63_000 + 8 * 45_000,
                                   clipLength: length) == nil)
        #expect(PlayItemRanges.cut(entries: [], inTime: 153_500, outTime: 288_000, clipLength: length) == nil)
        #expect(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 288_000, outTime: 153_500, clipLength: length) == nil)
    }

    @Test("an in_time before the second keyframe keeps the clip's first bytes, an out_time past the last its end")
    func openEdges() throws {
        let length = Int64(EP.tinyM2TS.count)
        let head = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 63_000, outTime: 200_000, clipLength: length))
        #expect(head.byteStart == 0)
        #expect(head.startTicks == 63_000)
        #expect(head.byteEnd == Int64(22 * 192))       // the 5.4 s keyframe, first at or after 200_000
        let tail = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 250_000, outTime: 9 * 45_000, clipLength: length))
        #expect(tail.byteStart == Int64(22 * 192))     // the 5.4 s keyframe
        #expect(tail.byteEnd == nil)
        #expect(tail.endTicks == 9 * 45_000)
    }

    @Test("an EP map that points past the clip's end cuts nothing there")
    func mapPastTheClip() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_500, outTime: 288_000,
                                                  clipLength: 20 * 192))
        #expect(cut.byteStart == Int64(14 * 192))
        #expect(cut.byteEnd == nil)
        #expect(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_500, outTime: 288_000, clipLength: 10 * 192) == nil)
    }

    // MARK: - The plan

    static func title(_ items: [(clip: String, inT: UInt64, outT: UInt64)]) -> DiscTitle {
        let playlist = MPLSParser.parse(EP.mpls(items.map { (id: $0.clip, inT: Int($0.inT), outT: Int($0.outT)) }))!
        return BDTitleSelector.enumerateTitles([playlist])[0]
    }

    @Test("a title nothing is cut from keeps the playlist's own timeline")
    func uncutTitleKeepsTheTimeline() {
        let title = Self.title([("00001", 63_000, 423_000), ("00002", 63_000, 423_000)])
        let plan = PlayItemRanges.plan(title, entriesOf: { _ in EP.tinyEntries },
                                       clipLength: { _ in Int64(EP.tinyM2TS.count) })
        #expect(plan.cutCount == 0)
        #expect(plan.cumulativeBeforeTicks == title.bdClipCumulativeBeforeTicks)
        #expect(plan.subtractTicks == title.bdClipSubtractTicks)
        #expect(plan.startTicks == title.bdClipInTimes)
    }

    @Test("parts follow each other on the timeline as they are played, keyframe to keyframe")
    func cutTimelineIsContiguous() {
        let title = Self.title([("00001", 153_500, 288_000), ("00002", 153_500, 288_000)])
        let plan = PlayItemRanges.plan(title, entriesOf: { _ in EP.tinyEntries },
                                       clipLength: { _ in Int64(EP.tinyM2TS.count) })
        #expect(plan.cutCount == 2)
        let played = Self.ticks(6.4) - Self.ticks(3.4)
        #expect(plan.cumulativeBeforeTicks == [0, played])
        #expect(plan.startTicks == [Self.ticks(3.4), Self.ticks(3.4)])
        #expect(plan.subtractTicks == [0, -Int64(played)])
    }

    @Test("one clip split over consecutive play items is cut once, so no GOP plays twice")
    func splitClipSharesTheBoundary() throws {
        let title = Self.title([("00001", 63_000, 200_000), ("00001", 200_000, 423_000)])
        let plan = PlayItemRanges.plan(title, entriesOf: { _ in EP.tinyEntries },
                                       clipLength: { _ in Int64(EP.tinyM2TS.count) })
        let first = try #require(plan.cuts[0])
        let second = try #require(plan.cuts[1])
        #expect(second.byteStart == Int64(18 * 192))   // the 4.4 s keyframe, last before 200_000
        #expect(first.byteEnd == second.byteStart)
        #expect(first.endTicks == second.startTicks)
    }

    @Test("a playlist without out_times, or a clip without a map, plays whole clips")
    func noCutWithoutTheInputs() {
        var title = Self.title([("00001", 153_500, 288_000)])
        #expect(PlayItemRanges.plan(title, entriesOf: { _ in [] }, clipLength: { _ in 1 << 20 }).cutCount == 0)
        title = DiscTitle(id: 0, durationTicks: 1, bdClipIDs: ["00001"], bdClipInTimes: [153_500])
        #expect(PlayItemRanges.plan(title, entriesOf: { _ in EP.tinyEntries }, clipLength: { _ in 1 << 20 }).cutCount == 0)
    }

    // MARK: - Pieces

    @Test("a cut takes the bytes it names out of a clip's extents")
    func sliceExtents() {
        let extents: [(offset: Int64, length: Int64)] = [(10_000, 100), (50_000, 100), (90_000, 100)]
        let cut = PlayItemCut(byteStart: 150, byteEnd: 250, startTicks: 0, endTicks: 1)
        let sliced = PlayItemRanges.slice(extents, to: cut, length: \.length) { (offset: $0.offset + $1, length: $2) }
        #expect(sliced.map(\.offset) == [50_050, 90_000])
        #expect(sliced.map(\.length) == [50, 50])
    }

    // MARK: - Through the demuxer

    /// Two titles over the one clip, as on a TV disc: 3.4 to 6.4 s, and the whole clip.
    static func image(inT: Int, outT: Int) -> Data {
        UDFFixture.make(mplsBytes: EP.mpls([(id: "00001", inT: inT, outT: outT)]),
                        m2tsBytes: EP.tinyM2TS,
                        clpiBytes: EP.clpi([(pid: 0x1011, entries: EP.tinyEntries)]))
    }

    static func folder(inT: Int, outT: Int) -> BluRayFolderTests.MemoryFolder {
        BluRayFolderTests.MemoryFolder([
            ("BDMV/index.bdmv", Data([0x49, 0x4E, 0x44, 0x58])),
            ("BDMV/PLAYLIST/00800.mpls", Data(EP.mpls([(id: "00001", inT: inT, outT: outT)]))),
            ("BDMV/STREAM/00001.m2ts", Data(EP.tinyM2TS)),
            ("BDMV/CLIPINF/00001.clpi", Data(EP.clpi([(pid: 0x1011, entries: EP.tinyEntries)]))),
        ])
    }

    /// Every video PTS the demuxer reads, in seconds, after an optional seek.
    static func videoPTS(_ reader: IOReader, seekTo target: Double? = nil) throws -> [Double] {
        let demuxer = Demuxer()
        try demuxer.open(reader: reader)
        defer { demuxer.close() }
        let video = demuxer.videoStreamIndex
        if let target { #expect(demuxer.seekBounded(to: target, timeout: 5)) }
        var out: [Double] = []
        while let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            guard packet.pointee.stream_index == video, packet.pointee.pts != Int64.min else { continue }
            out.append(Double(packet.pointee.pts) / 90000)
        }
        return out
    }

    @Test("an image title plays only its part of the clip")
    func imagePlaysThePart() throws {
        let pts = try Self.videoPTS(DataIOReader(data: Self.image(inT: 153_500, outT: 288_000)))
        #expect(abs(try #require(pts.min()) - 3.4) < 0.01)
        #expect(try #require(pts.max()) < 6.4 - 0.001)
        let whole = try Self.videoPTS(DataIOReader(data: Self.image(inT: 63_000, outT: 423_000)))
        #expect(abs(try #require(whole.min()) - 1.4) < 0.01)
        #expect(try #require(whole.max()) > 8)
    }

    @Test("a folder title plays only its part of the clip")
    func folderPlaysThePart() throws {
        let info = try #require(DiscReader.wrapBluRayFolder(Self.folder(inT: 153_500, outT: 288_000), selectTitleID: nil))
        #expect(info.reader.seek(offset: 0, whence: 65536) == Int64((26 - 14) * 192))
        let pts = try Self.videoPTS(Self.folder(inT: 153_500, outT: 288_000))
        #expect(abs(try #require(pts.min()) - 3.4) < 0.01)
        #expect(try #require(pts.max()) < 6.4 - 0.001)
    }

    @Test("a seek inside a cut part lands on its keyframe, and one past it on the part's last", arguments: [
        (target: 5.0, keyframe: 4.4), (target: 7.9, keyframe: 5.4),
    ])
    func seekInsideTheCut(target: Double, keyframe: Double) throws {
        let pts = try Self.videoPTS(DataIOReader(data: Self.image(inT: 153_500, outT: 288_000)), seekTo: target)
        #expect(abs(try #require(pts.first) - keyframe) < 0.01)
        #expect(try #require(pts.max()) < 6.4 - 0.001)
    }
}
