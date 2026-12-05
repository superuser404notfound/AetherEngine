import Foundation
import Testing
import AetherLibavcodec
@testable import AetherEngine

/// A Blu-ray play item plays only its clip's IN..OUT part, cut at the EP map's keyframes and rounded
/// inward (AE#1169). Before, every title played its clips whole, so a TV disc with several episodes in
/// one `.m2ts` started each episode at the first one.
@Suite("Blu-ray play item ranges", .offCooperativePool, .timeLimit(.minutes(3)))
struct BluRayPlayItemRangeTests {
    typealias EP = BluRayEPMapSeekTests

    /// 45 kHz ticks of a keyframe in the tiny fixture as its EP map holds it, at 256-tick precision.
    /// The fixture's keyframes are at 1.4, 2.4, ... 8.4 s, at packets 3, 10, 14, 18, 22, 26, 30, 34.
    static func ticks(_ seconds: Double) -> UInt64 { UInt64(seconds * 45000) / 256 * 256 }
    static var length: Int64 { Int64(EP.tinyM2TS.count) }
    static func byte(_ packet: Int) -> Int64 { Int64(packet * 192) }
    static var tiny: STCKeyframes { STCKeyframes(entries: EP.tinyEntries, firstPacket: 0, endPacket: nil) }

    // MARK: - The cut

    @Test("a part on keyframes starts at in_time's keyframe and ends where out_time's starts")
    func cutsOnKeyframes() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_000, outTime: 288_000,
                                                  clipLength: Self.length))
        #expect(cut.byteStart == Self.byte(14))     // 3.4 s
        #expect(cut.byteEnd == Self.byte(26))       // 6.4 s
        #expect(cut.startTicks == Self.ticks(3.4))
        #expect(cut.endTicks == Self.ticks(6.4))
    }

    @Test("times off a keyframe round inward, so no frame of a neighbour plays")
    func roundsInward() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_500, outTime: 300_000,
                                                  clipLength: Self.length))
        #expect(cut.byteStart == Self.byte(18))     // 4.4 s, the first keyframe after 3.41 s
        #expect(cut.byteEnd == Self.byte(26))       // 6.4 s, the last keyframe before 6.67 s
        #expect(cut.startTicks == Self.ticks(4.4))
        #expect(cut.endTicks == Self.ticks(6.4))
    }

    @Test("a part shorter than a GOP still plays, to the keyframe after it")
    func partShorterThanAGOP() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_000, outTime: 170_000,
                                                  clipLength: Self.length))
        #expect(cut.byteStart == Self.byte(14))
        #expect(cut.byteEnd == Self.byte(18))
    }

    @Test("a part that covers the whole clip, or a clip without a map, is not cut")
    func wholeClipIsNotCut() {
        #expect(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 63_000, outTime: 63_000 + 8 * 45_000,
                                   clipLength: Self.length) == nil)
        #expect(PlayItemRanges.cut(entries: [], inTime: 153_000, outTime: 288_000, clipLength: Self.length) == nil)
        #expect(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 288_000, outTime: 153_000, clipLength: Self.length) == nil)
    }

    @Test("an in_time at the first keyframe keeps the clip's first bytes, an out_time past the last its end")
    func openEdges() throws {
        let head = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 63_000, outTime: 200_000,
                                                   clipLength: Self.length))
        #expect(head.byteStart == 0)
        #expect(head.startTicks == 63_000)
        #expect(head.byteEnd == Self.byte(18))      // 4.4 s, the last keyframe before 4.44 s
        let tail = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 250_000, outTime: 9 * 45_000,
                                                   clipLength: Self.length))
        #expect(tail.byteStart == Self.byte(26))    // 6.4 s, the first keyframe after 5.56 s
        #expect(tail.byteEnd == nil)
        #expect(tail.endTicks == 9 * 45_000)
    }

    @Test("an EP map that points past the clip's end cuts nothing there")
    func mapPastTheClip() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_000, outTime: 288_000,
                                                  clipLength: Self.byte(20)))
        #expect(cut.byteStart == Self.byte(14))
        #expect(cut.byteEnd == nil)
        #expect(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 153_000, outTime: 288_000,
                                   clipLength: Self.byte(10)) == nil)
    }

    // MARK: - STC sequences

    /// The tiny CLPI with a SequenceInfo that declares STC sequences starting at `stcStarts`.
    static func clpi(entries: [CLPIEntryPoint], stcStarts: [Int]) -> [UInt8] {
        func be16(_ v: Int) -> [UInt8] { [UInt8((v >> 8) & 0xff), UInt8(v & 0xff)] }
        func be32(_ v: Int) -> [UInt8] {
            [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
        }
        var out = EP.clpi([(pid: 0x1011, entries: entries)])
        var body: [UInt8] = [0, 1] + be32(0) + [UInt8(stcStarts.count), 0]
        for spn in stcStarts { body += be16(0x1001) + be32(spn) + be32(0) + be32(0) }
        let at = out.count
        out += be32(body.count) + body
        out.replaceSubrange(8..<12, with: be32(at))
        return out
    }

    /// Two episodes muxed one after the other, the clock restarting at the second: both run 1.4 to 4.4 s.
    static let twoSequences: [CLPIEntryPoint] = [(1.4, 3), (2.4, 10), (3.4, 14), (4.4, 18),
                                                 (1.4, 22), (2.4, 26), (3.4, 30), (4.4, 34)]
        .map { CLPIEntryPoint(pts45k: ticks($0.0), spn: $0.1) }

    @Test("a clip's STC sequences are read from its SequenceInfo")
    func readsSTCSequences() {
        let data = Self.clpi(entries: Self.twoSequences, stcStarts: [0, 22])
        #expect(CLPIParser.stcSequenceStarts(data) == [0, 22])
        #expect(CLPIParser.stcSequenceStarts(EP.clpi([(pid: 0x1011, entries: EP.tinyEntries)])).isEmpty)
        #expect(CLPIParser.stcSequenceStarts(Self.clpi(entries: Self.twoSequences, stcStarts: [22, 0])).isEmpty)
    }

    @Test("a time is looked up in its play item's STC sequence, not wherever the clock repeats it")
    func cutsInTheRightSequence() throws {
        let map = CLPIMap(Self.clpi(entries: Self.twoSequences, stcStarts: [0, 22]))
        #expect(map.entries(stcID: 0).map(\.spn) == [3, 10, 14, 18])
        #expect(map.entries(stcID: 1).map(\.spn) == [22, 26, 30, 34])
        #expect(map.entries(stcID: 2).isEmpty)
        let second = try #require(PlayItemRanges.cut(entries: map.entries(stcID: 1), inTime: Self.ticks(2.4),
                                                     outTime: Self.ticks(4.4), clipLength: Self.length))
        #expect(second.byteStart == Self.byte(26))
        #expect(second.byteEnd == Self.byte(34))
    }

    @Test("a part that runs to its sequence's edge stops at the sequence, not at the clip's ends")
    func partsStayInsideTheirSequence() throws {
        let map = CLPIMap(Self.clpi(entries: Self.twoSequences, stcStarts: [0, 22]))
        let first = try #require(PlayItemRanges.cut(map.sequence(stcID: 0), inTime: 63_000, outTime: 9 * 45_000,
                                                    clipLength: Self.length))
        #expect(first.byteStart == 0)
        #expect(first.byteEnd == Self.byte(22))
        let second = try #require(PlayItemRanges.cut(map.sequence(stcID: 1), inTime: 63_000, outTime: 9 * 45_000,
                                                     clipLength: Self.length))
        #expect(second.byteStart == Self.byte(22))
        #expect(second.byteEnd == nil)
    }

    @Test("the title's play items take the STC id the playlist names")
    func planUsesTheSTCID() throws {
        let title = DiscTitle(id: 0, durationTicks: 90_000, bdClipIDs: ["00001"],
                              bdClipSubtractTicks: [0], bdClipCumulativeBeforeTicks: [0],
                              bdClipInTimes: [Self.ticks(2.4)], bdClipOutTimes: [Self.ticks(4.4)], bdClipSTCIDs: [1])
        let data = Self.clpi(entries: Self.twoSequences, stcStarts: [0, 22])
        let plan = PlayItemRanges.plan(title, entriesOf: DiscReader.clipEntryPoints { _ in data },
                                       clipLength: { _ in Self.length })
        #expect(plan.cuts[0]?.byteStart == Self.byte(26))
    }

    // MARK: - The plan

    static func title(_ items: [(clip: String, inT: UInt64, outT: UInt64)]) -> DiscTitle {
        let playlist = MPLSParser.parse(EP.mpls(items.map { (id: $0.clip, inT: Int($0.inT), outT: Int($0.outT)) }))!
        return BDTitleSelector.enumerateTitles([playlist])[0]
    }

    static func plan(_ title: DiscTitle) -> PlayItemPlan {
        PlayItemRanges.plan(title, entriesOf: { _, _ in Self.tiny }, clipLength: { _ in Self.length })
    }

    @Test("a title nothing is cut from keeps the playlist's own timeline")
    func uncutTitleKeepsTheTimeline() {
        let title = Self.title([("00001", 63_000, 423_000), ("00002", 63_000, 423_000)])
        let plan = Self.plan(title)
        #expect(plan.cutCount == 0)
        #expect(plan.cumulativeBeforeTicks == title.bdClipCumulativeBeforeTicks)
        #expect(plan.subtractTicks == title.bdClipSubtractTicks)
        #expect(plan.startTicks == title.bdClipInTimes)
        #expect(plan.retimed(title) == title)
    }

    @Test("parts follow each other on the timeline as they are played, keyframe to keyframe")
    func cutTimelineIsContiguous() {
        let title = Self.title([("00001", 153_000, 288_000), ("00002", 153_000, 288_000)])
        let plan = Self.plan(title)
        #expect(plan.cutCount == 2)
        let played = Self.ticks(6.4) - Self.ticks(3.4)
        #expect(plan.cumulativeBeforeTicks == [0, played])
        #expect(plan.startTicks == [Self.ticks(3.4), Self.ticks(3.4)])
        #expect(plan.subtractTicks == [0, -Int64(played)])
        #expect(plan.playedTicks == 2 * played)
    }

    @Test("one clip split over consecutive play items is cut once, so no GOP plays twice or not at all")
    func splitClipSharesTheBoundary() throws {
        let title = Self.title([("00001", 63_000, 200_000), ("00001", 200_000, 423_000)])
        let plan = Self.plan(title)
        let first = try #require(plan.cuts[0])
        let second = try #require(plan.cuts[1])
        #expect(second.byteStart == Self.byte(22))  // 5.4 s, the first keyframe after 4.44 s
        #expect(first.byteEnd == second.byteStart)
        #expect(first.endTicks == second.startTicks)
    }

    @Test("a split whose first half holds no keyframe plays the clip once")
    func splitBeforeTheFirstKeyframe() throws {
        let title = Self.title([("00001", 0, 50_000), ("00001", 50_000, 423_000)])
        let plan = Self.plan(title)
        let first = try #require(plan.cuts[0])
        #expect(first.byteEnd == first.byteStart)
        let assembled = DiscReader.assembleBluRayTitle(
            clipIDs: title.bdClipIDs ?? [], subtractTicks: plan.subtractTicks,
            cumulativeBeforeTicks: plan.cumulativeBeforeTicks, cuts: plan.cuts,
            extentsOfClip: { _ in [(offset: Int64(0), length: Self.length)] })
        #expect(assembled.extents.reduce(Int64(0)) { $0 + $1.length } == Self.length)
        #expect(assembled.resolved.map(\.item) == [1])
    }

    @Test("a split clip without an EP map plays whole, both parts as the playlist says")
    func splitWithoutAMapIsLeftAlone() {
        let title = Self.title([("00001", 63_000, 200_000), ("00001", 200_000, 423_000)])
        let plan = PlayItemRanges.plan(title, entriesOf: { _, _ in .none }, clipLength: { _ in Self.length })
        #expect(plan.cutCount == 0)
        #expect(plan.cumulativeBeforeTicks == title.bdClipCumulativeBeforeTicks)
    }

    @Test("an in_time inside the clip's last GOP starts at that GOP, not at the clip's start")
    func inTimeInTheLastGOP() throws {
        let cut = try #require(PlayItemRanges.cut(entries: EP.tinyEntries, inTime: 380_000, outTime: 405_000,
                                                  clipLength: Self.length))
        #expect(cut.byteStart == Self.byte(34))     // 8.4 s
        #expect(cut.byteEnd == nil)
    }

    @Test("a chapter in a GOP the cut dropped stays at the end of its own part")
    func chapterInADroppedGOP() {
        // Two parts of 3.4 to 6.67 s; the second chapter sits at 6.6 s on the first part's clip.
        let title = DiscTitle(id: 0, durationTicks: 2 * 147_000,
                              chapters: [DiscChapter(id: 0, startTicks: 0),
                                         DiscChapter(id: 1, startTicks: 297_000 - 153_000),
                                         DiscChapter(id: 2, startTicks: 147_000)],
                              bdClipIDs: ["00001", "00002"], bdClipSubtractTicks: [0, -147_000],
                              bdClipCumulativeBeforeTicks: [0, 147_000],
                              bdClipInTimes: [153_000, 153_000], bdClipOutTimes: [300_000, 300_000])
        let retimed = Self.plan(title).retimed(title)
        let part = Self.ticks(6.4) - Self.ticks(3.4)
        // The first part's mark clamps to its end, which is where the second part's own mark is.
        #expect(retimed.chapters.map(\.startTicks) == [0, part])
    }

    @Test("a playlist without out_times, or a clip without a map, plays whole clips")
    func noCutWithoutTheInputs() {
        var title = Self.title([("00001", 153_000, 288_000)])
        #expect(PlayItemRanges.plan(title, entriesOf: { _, _ in .none }, clipLength: { _ in 1 << 20 }).cutCount == 0)
        title = DiscTitle(id: 0, durationTicks: 1, bdClipIDs: ["00001"], bdClipInTimes: [153_000])
        #expect(Self.plan(title).cutCount == 0)
    }

    @Test("duration and chapters follow the parts as they play")
    func retimesDurationAndChapters() {
        let title = DiscTitle(id: 0, durationTicks: 146_500,
                              chapters: [DiscChapter(id: 0, startTicks: 0), DiscChapter(id: 1, startTicks: 50_000)],
                              bdClipIDs: ["00001"], bdClipSubtractTicks: [0], bdClipCumulativeBeforeTicks: [0],
                              bdClipInTimes: [153_500], bdClipOutTimes: [300_000])
        let retimed = Self.plan(title).retimed(title)
        let start = Self.ticks(4.4)
        #expect(retimed.durationTicks == Self.ticks(6.4) - start)
        #expect(retimed.chapters.map(\.startTicks) == [0, 153_500 + 50_000 - start])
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

    @Test("an image title plays only its part of the clip", arguments: [
        (inT: 153_000, first: 3.4), (inT: 153_500, first: 4.4),
    ])
    func imagePlaysThePart(inT: Int, first: Double) throws {
        let pts = try Self.videoPTS(DataIOReader(data: Self.image(inT: inT, outT: 288_000)))
        #expect(abs(try #require(pts.min()) - first) < 0.01)
        #expect(try #require(pts.max()) < 6.4 - 0.001)
    }

    @Test("an image title over the whole clip still plays all of it")
    func imageWholeClip() throws {
        let whole = try Self.videoPTS(DataIOReader(data: Self.image(inT: 63_000, outT: 423_000)))
        #expect(abs(try #require(whole.min()) - 1.4) < 0.01)
        #expect(try #require(whole.max()) > 8)
    }

    @Test("a folder title plays only its part of the clip")
    func folderPlaysThePart() throws {
        let info = try #require(DiscReader.wrapBluRayFolder(Self.folder(inT: 153_000, outT: 288_000), selectTitleID: nil))
        #expect(info.reader.seek(offset: 0, whence: 65536) == Self.byte(26 - 14))
        #expect(info.titles[0].durationTicks == Self.ticks(6.4) - Self.ticks(3.4))
        let pts = try Self.videoPTS(Self.folder(inT: 153_000, outT: 288_000))
        #expect(abs(try #require(pts.min()) - 3.4) < 0.01)
        #expect(try #require(pts.max()) < 6.4 - 0.001)
    }

    @Test("a seek inside a cut part lands on its keyframe, and one past it on the part's last", arguments: [
        (target: 5.0, keyframe: 4.4), (target: 7.9, keyframe: 5.4),
    ])
    func seekInsideTheCut(target: Double, keyframe: Double) throws {
        let pts = try Self.videoPTS(DataIOReader(data: Self.image(inT: 153_000, outT: 288_000)), seekTo: target)
        #expect(abs(try #require(pts.first) - keyframe) < 0.01)
        #expect(try #require(pts.max()) < 6.4 - 0.001)
    }
}
