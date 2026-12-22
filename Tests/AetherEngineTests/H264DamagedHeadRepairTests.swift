import Foundation
import AetherLibavcodec
import Testing
@testable import AetherEngine

/// AE#1387. An MP4 as VLC 2.0.3's stream output wrote it. Three things about it meet in the #409 repair:
///
/// - It has no `ctts`, so every sample reports `PTS == DTS` while the bitstream reorders pictures.
/// - Its first sample opens with x264's version SEI minus the one-byte NAL header. The SEI's payload
///   type, 5, then reads as an IDR slice unit with `nal_ref_idc` 0, and libavcodec's parser, which
///   reads the first slice unit it meets, reports picture order -1 for a picture whose real IDR slice
///   says 0.
/// - Its time base is `1/1001`, on which a 29.97 fps picture is 33.4 ticks. The decode ladder is the
///   frame clock cut down to whole ticks, with no cycle the lattice reading accepts, and the average
///   rate rounds to 33 ticks, 1.2% away from the rate the bitstream states.
///
/// The numbers are the head of the reporting file: the decode times and picture orders of its first
/// thirteen pictures and a stated rate of 30000/1001. The average rate, 257114/8579, is that of a
/// 60-second clip cut to the same shape; the recording's own, 105252147/3511913, rounds to the same 33
/// ticks. The two MP4 fixtures are one encode in both shapes, so the healthy twin is the expected answer.
@Suite("H.264 missing composition offsets behind a damaged first sample (#1387)", .timeLimit(.minutes(3)))
struct H264DamagedHeadRepairTests {

    // MARK: - what the parser is shown

    private func skipped(_ bytes: [UInt8], lengthSize: Int = 4) -> Int {
        bytes.withUnsafeBufferPointer {
            H264PictureOrderReader.leadingNonSliceBytes(in: $0, nalLengthSize: lengthSize)
        }
    }

    @Test("a unit that claims to be an IDR slice with nal_ref_idc 0 is kept from the parser")
    func damagedUnitIsSkipped() {
        // The headerless SEI (payload type 5, then its size bytes) and the real IDR slice behind it.
        #expect(skipped([0, 0, 0, 3, 0x05, 0xFF, 0xFF, 0, 0, 0, 2, 0x65, 0x88]) == 7)
        // Two of them in a row.
        #expect(skipped([0, 0, 0, 1, 0x05, 0, 0, 0, 1, 0x05, 0, 0, 0, 2, 0x65, 0x88]) == 10)
        // A two-byte length prefix.
        #expect(skipped([0, 3, 0x05, 0xFF, 0xFF, 0, 2, 0x65, 0x88], lengthSize: 2) == 5)
        // An IDR slice with any nal_ref_idc is the picture's slice.
        #expect(skipped([0, 0, 0, 3, 0x05, 0xFF, 0xFF, 0, 0, 0, 2, 0x25, 0x88]) == 7)
    }

    @Test("it is skipped only onto the picture's IDR slice")
    func nothingIsSkippedWithoutTheSliceBehindIt() {
        // Filler, an SEI or the end of the sequence behind it: the unit may be the picture's only
        // slice with its reference bits lost, and the parser has to be shown it.
        #expect(skipped([0, 0, 0, 2, 0x05, 0x88, 0, 0, 0, 3, 0x0C, 0xFF, 0x80]) == 0)
        #expect(skipped([0, 0, 0, 2, 0x05, 0xFF, 0, 0, 0, 2, 0x06, 0x05, 0, 0, 0, 2, 0x65, 0x88]) == 0)
        #expect(skipped([0, 0, 0, 2, 0x05, 0x88, 0, 0, 0, 1, 0x0A]) == 0)
        // A non-IDR slice does not stand in for it, and neither does a unit with the forbidden bit set.
        #expect(skipped([0, 0, 0, 2, 0x05, 0x88, 0, 0, 0, 2, 0x41, 0x9A]) == 0)
        #expect(skipped([0, 0, 0, 2, 0x05, 0x88, 0, 0, 0, 2, 0x85, 0x88]) == 0)
    }

    @Test("a well-formed access unit goes to the parser whole")
    func healthyUnitsAreLeftAlone() {
        #expect(skipped([0, 0, 0, 2, 0x65, 0x88]) == 0)
        // A real SEI unit, then the IDR slice.
        #expect(skipped([0, 0, 0, 2, 0x06, 0x05, 0, 0, 0, 2, 0x65, 0x88]) == 0)
        // An IDR slice with any other nal_ref_idc is an IDR slice.
        #expect(skipped([0, 0, 0, 2, 0x25, 0x88]) == 0)
        #expect(skipped([0, 0, 0, 2, 0x45, 0x88]) == 0)
        // nal_ref_idc 0 is legal on a non-IDR slice: a B picture nothing refers to.
        #expect(skipped([0, 0, 0, 2, 0x01, 0x9A]) == 0)
        // The damaged unit only counts at the head, where the parser would stop on it.
        #expect(skipped([0, 0, 0, 2, 0x65, 0x88, 0, 0, 0, 3, 0x05, 0xFF, 0xFF]) == 0)
    }

    @Test("a length that does not fit, up to the IDR slice, leaves the packet untouched")
    func malformedPacketsAreLeftAlone() {
        // Nothing but the damaged unit: skipping it would leave the parser nothing.
        #expect(skipped([0, 0, 0, 3, 0x05, 0xFF, 0xFF]) == 0)
        // A length past the end of the packet, on the damaged unit and on the one after it.
        #expect(skipped([0, 0, 0, 9, 0x05, 0xFF]) == 0)
        #expect(skipped([0, 0, 0, 1, 0x05, 0, 0, 0, 9, 0x65]) == 0)
        // A zero length, and a prefix cut short.
        #expect(skipped([0, 0, 0, 0, 0x05, 0xFF]) == 0)
        #expect(skipped([0, 0, 0, 1, 0x05, 0, 0]) == 0)
        #expect(skipped([]) == 0)
        // No `avcC`, so no length size to walk the packet with.
        #expect(skipped([0, 0, 0, 3, 0x05, 0xFF, 0xFF, 0, 0, 0, 2, 0x65, 0x88], lengthSize: 0) == 0)
        #expect(skipped([0, 0, 0, 3, 0x05, 0xFF, 0xFF, 0, 0, 0, 2, 0x65, 0x88], lengthSize: 5) == 0)
    }

    // MARK: - the rate on a coarse time base

    private var coarse: AVRational { AVRational(num: 1, den: 1001) }
    private var stated: AVRational { AVRational(num: 30000, den: 1001) }

    @Test("the average rate's picture length is kept unrounded beside its step")
    func nominalTicksAreNotRounded() throws {
        let average = AVRational(num: 257114, den: 8579)
        #expect(H264CompositionOffsetRepair.nominalFrameStep(frameRate: average, timeBase: coarse) == 33)
        let ticks = try #require(H264CompositionOffsetRepair.nominalFrameTicks(frameRate: average, timeBase: coarse))
        #expect(abs(ticks - 33.39989) < 0.00001)
        // The same refusals as the rounded step.
        #expect(H264CompositionOffsetRepair.nominalFrameTicks(
            frameRate: AVRational(num: 0, den: 1), timeBase: coarse) == nil)
        #expect(H264CompositionOffsetRepair.nominalFrameTicks(
            frameRate: AVRational(num: 1001, den: 1), timeBase: coarse) == nil)
    }

    @Test("rounding the average rate does not cost the stated rate its 1%")
    func statedRateSurvivesRounding() {
        func cadence(
            _ rate: AVRational?, _ estimate: Int64, average: Double? = nil
        ) -> H264CompositionOffsetRepair.Cadence? {
            H264CompositionOffsetRepair.rateCadence(
                bitstreamRate: rate, estimate: estimate, timeBase: coarse, averageTicks: average)
        }
        // 33.40 stated against a rounded 33 is 1.2% apart, and no standard rate is within 1% of 33.
        #expect(cadence(stated, 33) == nil)
        // Against the unrounded average the two agree to 0.0004%.
        #expect(cadence(stated, 33, average: 33.39989) == pictureLength)
        #expect(pictureLength != nil)
        // A stated rate that really disagrees with the stream is still not believed.
        #expect(cadence(AVRational(num: 60, den: 1), 33, average: 33.39989) == nil)
        // The other way round: a stated rate that only the rounding brought within 1% is no longer
        // taken. 91/3 fps is 33 ticks exactly, and the average is 33.4.
        let thirtyAndAThird = AVRational(num: 91, den: 3)
        #expect(cadence(thirtyAndAThird, 33) != nil)
        #expect(cadence(thirtyAndAThird, 33, average: 33.39989) == nil)
        // An unrounded length that is not the one `estimate` rounds is not a finer reading of it.
        #expect(cadence(stated, 33, average: 30.0) == nil)
        #expect(cadence(stated, 33, average: Double.nan) == nil)
        // 29.97 fps on a 90 kHz time base, 3003 ticks, reads the same either way.
        let ninetyKilohertz = AVRational(num: 1, den: 90000)
        let fine = H264CompositionOffsetRepair.rateCadence(
            bitstreamRate: stated, estimate: 3003, timeBase: ninetyKilohertz, averageTicks: 3003.2)
        #expect(fine == H264CompositionOffsetRepair.Cadence(numerator: 3003, denominator: 1))
    }

    // MARK: - the decision

    /// The reporting file's first twelve pictures: decode order I0 P4 B2 b1 b3 P8 B6 b5 b7 P12 B10 b9.
    private func head(firstPictureOrder: Int64 = 0) -> [H264CompositionOffsetRepair.Sample] {
        let ladder: [Int64] = [0, 33, 66, 100, 133, 166, 200, 233, 267, 300, 333, 367]
        let pocs: [Int64] = [firstPictureOrder, 8, 4, 2, 6, 16, 12, 10, 14, 24, 20, 18]
        return zip(ladder, pocs).enumerated().map { index, pair in
            H264CompositionOffsetRepair.Sample(
                dts: pair.0, pts: pair.0, pictureOrderCount: pair.1, isKeyframe: index == 0)
        }
    }

    private var pictureLength: H264CompositionOffsetRepair.Cadence? {
        H264CompositionOffsetRepair.Cadence(numerator: 1_002_001, denominator: 30_000)
    }

    @Test("the picture order the damaged unit produces is what kept the head from being anchored")
    func damagedHeadIsRefused() {
        let verdict = H264CompositionOffsetRepair.classify(
            samples: head(firstPictureOrder: -1), videoDelay: 2, streamStartTime: 0, ladderStart: 0)
        #expect(verdict == .inconclusive("sample does not start on a picture-order origin"))
    }

    @Test("the ladder cut down to whole ticks has no cycle, and its anchors sit in decode order")
    func truncatedLadderNeedsTheRate() {
        let first = H264CompositionOffsetRepair.classify(
            samples: head(), videoDelay: 2, streamStartTime: 0, ladderStart: 0)
        #expect(first == .inconclusive("decode ladder is not uniform"))
        #expect(H264CompositionOffsetRepair.nominalLadderFits(samples: head(), step: 33, videoDelay: 2))
        let withoutRate = H264CompositionOffsetRepair.classify(
            samples: head(), videoDelay: 2, streamStartTime: 0, ladderStart: 0, nominalStep: 33)
        #expect(withoutRate == .inconclusive("anchors do not agree on a step"))
    }

    @Test("with the stated rate the head is rebuilt at 29.97 fps")
    func headIsRepairedAtTheStatedRate() {
        guard case .repair(let plan) = H264CompositionOffsetRepair.classify(
            samples: head(), videoDelay: 2, streamStartTime: 0, ladderStart: 0,
            nominalStep: 33, rateCadence: pictureLength)
        else {
            Issue.record("expected a repair")
            return
        }
        #expect(plan.synthesizesDecodeLadder)
        #expect(plan.step == 33)
        #expect(plan.decodeLead == 67)
        #expect(plan.shift == 0)
        #expect(plan.pocStep == 2)
        #expect(plan.pictureCadence == pictureLength)
        #expect(plan.decodeLeadPictures == 2)
        // The plan the rewrite tests below run on.
        #expect(plan == repairPlan)
        // The offsets come off the exact picture length, so 250 pictures end where 29.97 fps puts them
        // (8350 ticks) and not 100 ticks early on the rounded step.
        #expect(plan.pictureOffset(250) == 8350)
    }

    // MARK: - the rewrite

    /// What `classify` returns for the head above (`headIsRepairedAtTheStatedRate` holds it to that).
    private var repairPlan: H264CompositionOffsetRepair.Plan {
        var value = H264CompositionOffsetRepair.Plan(step: 33, decodeLead: 67, shift: 0, pocStep: 2)
        value.synthesizesDecodeLadder = true
        value.pictureCadence = pictureLength
        value.decodeLeadPictures = 2
        return value
    }

    @Test("the reporting file's first pictures land in display order, a tick at most from their slots")
    func rewritesTheReportingHead() {
        var rewriter = H264CompositionOffsetRepair.Rewriter(plan: repairPlan)
        let ladder: [Int64] = [0, 33, 66, 100, 133, 166, 200, 233, 267, 300, 333, 367, 400]
        let pocs: [Int64] = [0, 8, 4, 2, 6, 16, 12, 10, 14, 24, 20, 18, 22]
        let expected: [(Int64, Int64)] = [
            (0, -67), (134, -33), (67, 0), (33, 33), (100, 67), (267, 100), (200, 134), (167, 167),
            (234, 200), (401, 234), (334, 267), (301, 301), (367, 334),
        ]
        var presented: [Int64] = []
        for index in ladder.indices {
            let out = rewriter.rewrite(dts: ladder[index], pictureOrderCount: pocs[index], isKeyframe: index == 0)
            #expect(out?.pts == expected[index].0)
            #expect(out?.dts == expected[index].1)
            if let out { presented.append(out.pts) }
        }
        #expect(rewriter.repairedPictures == 13)
        #expect(rewriter.unrepairedPictures == 0)
        // Thirteen pictures, thirteen display slots: the container's own times, a tick off at most.
        let slots = presented.sorted()
        #expect(zip(slots, ladder).allSatisfy { abs($0 - $1) <= 1 })
        #expect(zip(slots, slots.dropFirst()).allSatisfy { $1 - $0 == 33 || $1 - $0 == 34 })
    }

    @Test("a keyframe written right behind the head opens the next sequence on its own time")
    func nextSequenceKeepsItsKeyframe() {
        var rewriter = H264CompositionOffsetRepair.Rewriter(plan: repairPlan)
        let ladder: [Int64] = [0, 33, 66, 100, 133, 166, 200, 233, 267, 300, 333, 367, 400]
        let pocs: [Int64] = [0, 8, 4, 2, 6, 16, 12, 10, 14, 24, 20, 18, 22]
        for index in ladder.indices {
            _ = rewriter.rewrite(dts: ladder[index], pictureOrderCount: pocs[index], isKeyframe: index == 0)
        }
        // Thirteen pictures at 33.4 ticks end at 434, the fourteenth sample's time in the container.
        // (The reporting file's next IDR is 250 pictures in; this one stands in for it.)
        let idr = rewriter.rewrite(dts: 434, pictureOrderCount: 0, isKeyframe: true)
        #expect(idr?.pts == 434)
        #expect(idr?.dts == 367)
        let following = rewriter.rewrite(dts: 467, pictureOrderCount: 8, isKeyframe: false)
        #expect(following?.pts == 568)
        #expect(following?.dts == 401)
    }

    @Test("a seek onto a later keyframe describes the same axis as playing up to it")
    func seekLandsOnTheSameAxis() {
        var rewriter = H264CompositionOffsetRepair.Rewriter(plan: repairPlan)
        _ = rewriter.rewrite(dts: 0, pictureOrderCount: 0, isKeyframe: true)
        rewriter.noteSeek()
        // The keyframe 250 pictures in: 8350 ticks on the container's ladder and on the rebuilt one.
        let landing = rewriter.rewrite(dts: 8350, pictureOrderCount: 0, isKeyframe: true)
        #expect(landing?.pts == 8350)
        #expect(landing?.dts == 8283)
        let following = rewriter.rewrite(dts: 8383, pictureOrderCount: 8, isKeyframe: false)
        #expect(following?.pts == 8484)
        #expect(following?.dts == 8317)
    }

    // MARK: - through the demuxer

    private struct Timestamps: Equatable, CustomStringConvertible {
        var pts: Int64
        var dts: Int64
        var description: String { "pts=\(pts) dts=\(dts)" }
    }

    private static func videoTimestamps(base64: String, seekingTo seconds: Double? = nil) throws -> [Timestamps] {
        let data = try #require(Data(base64Encoded: base64, options: .ignoreUnknownCharacters))
        let demuxer = Demuxer()
        try demuxer.open(reader: DataIOReader(data: data), formatHint: "mp4")
        defer { demuxer.close() }
        if let seconds { #expect(demuxer.seek(to: seconds)) }
        let videoIndex = demuxer.videoStreamIndex
        var result: [Timestamps] = []
        while let packet = try? demuxer.readPacket() {
            if packet.pointee.stream_index == videoIndex {
                result.append(Timestamps(pts: packet.pointee.pts, dts: packet.pointee.dts))
            }
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            trackedPacketFree(&owned)
        }
        return result
    }

    @Test("the damaged twin is repaired to the healthy twin's timestamps")
    func damagedTwinMatchesHealthyTwin() throws {
        let healthy = try Self.videoTimestamps(base64: Self.healthyFixtureBase64)
        let damaged = try Self.videoTimestamps(base64: Self.damagedHeadFixtureBase64)
        #expect(healthy.count == 30)
        // The healthy twin reorders, so a twin still in decode order cannot equal it.
        #expect(healthy.contains { $0.pts != $0.dts })
        #expect(damaged == healthy)
    }

    @Test("a seek onto the second sequence lands on the healthy axis")
    func seekLandsOnHealthyAxis() throws {
        let healthy = try Self.videoTimestamps(base64: Self.healthyFixtureBase64, seekingTo: 0.7)
        let damaged = try Self.videoTimestamps(base64: Self.damagedHeadFixtureBase64, seekingTo: 0.7)
        #expect(healthy.count == 15)
        #expect(damaged == healthy)
    }

    /// 64x64 H.264, 29.97 fps on a `1/1001` time base, 30 pictures, three B pictures per pyramid
    /// mini-GOP, two closed sequences.
    ///
    ///     ffmpeg -f lavfi -i 'testsrc=s=64x64:r=30000/1001:d=3' -frames:v 30 -c:v libx264 \
    ///       -preset ultrafast -crf 42 -pix_fmt yuv420p -bf 3 \
    ///       -x264-params 'b-pyramid=normal:b-adapt=0:keyint=15:min-keyint=15:scenecut=0' \
    ///       -video_track_timescale 1001 -movflags +faststart healthy.mp4
    private static let healthyFixtureBase64 = """
        AAAAIGZ0eXBpc29tAAACAGlzb21pc28yYXZjMW1wNDEAAAVVbW9vdgAAAGxtdmhkAAAAAAAAAAAAAAAAAAAD6AAAA+kAAQAAAQAA
        AAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAgAA
        BH90cmFrAAAAXHRraGQAAAADAAAAAAAAAAAAAAABAAAAAAAAA+kAAAAAAAAAAAAAAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAABAAAA
        AAAAAAAAAAAAAABAAAAAAEAAAABAAAAAAAAkZWR0cwAAABxlbHN0AAAAAAAAAAEAAAPpAAAAQwABAAAAAAP3bWRpYQAAACBtZGhk
        AAAAAAAAAAAAAAAAAAAD6QAAA+pVxAAAAAAALWhkbHIAAAAAAAAAAHZpZGUAAAAAAAAAAAAAAABWaWRlb0hhbmRsZXIAAAADom1p
        bmYAAAAUdm1oZAAAAAEAAAAAAAAAAAAAACRkaW5mAAAAHGRyZWYAAAAAAAAAAQAAAAx1cmwgAAAAAQAAA2JzdGJsAAAAtnN0c2QA
        AAAAAAAAAQAAAKZhdmMxAAAAAAAAAAEAAAAAAAAAAAAAAAAAAAAAAEAAQABIAAAASAAAAAAAAAABFUxhdmM2MC4zMS4xMDIgbGli
        eDI2NAAAAAAAAAAAAAAAGP//AAAALGF2Y0MBTUAK/+EAFWdNQArsohNgIgAAB9IAAdTAHiRLLAEABGjOPIAAAAAQcGFzcAAAAAEA
        AAABAAAAFGJ0cnQAAAAAAAB4sQAAeLEAAADQc3R0cwAAAAAAAAAYAAAAAQAAACIAAAACAAAAIQAAAAEAAAAiAAAAAQAAACEAAAAB
        AAAAIgAAAAIAAAAhAAAAAQAAACIAAAABAAAAIQAAAAEAAAAiAAAAAgAAACEAAAABAAAAIgAAAAEAAAAhAAAAAQAAACIAAAACAAAA
        IQAAAAEAAAAiAAAAAQAAACEAAAABAAAAIgAAAAIAAAAhAAAAAQAAACIAAAABAAAAIQAAAAEAAAAiAAAAAgAAACEAAAABAAAAIgAA
        AAEAAAAhAAAAGHN0c3MAAAAAAAAAAgAAAAEAAAAQAAABAGN0dHMAAAAAAAAAHgAAAAEAAABDAAAAAQAAAKcAAAABAAAAQwAAAAEA
        AAAAAAAAAQAAACEAAAABAAAApwAAAAEAAABCAAAAAQAAAAAAAAABAAAAIgAAAAEAAACnAAAAAQAAAEMAAAABAAAAAAAAAAEAAAAh
        AAAAAQAAAGUAAAABAAAAIQAAAAEAAABDAAAAAQAAAKcAAAABAAAAQwAAAAEAAAAAAAAAAQAAACEAAAABAAAApwAAAAEAAABCAAAA
        AQAAAAAAAAABAAAAIgAAAAEAAACnAAAAAQAAAEMAAAABAAAAAAAAAAEAAAAhAAAAAQAAAGUAAAABAAAAIQAAABxzdHNjAAAAAAAA
        AAEAAAABAAAAHgAAAAEAAACMc3RzegAAAAAAAAAAAAAAHgAABKEAAAIUAAAAKgAAABYAAAALAAAApwAAAAwAAAAKAAAACgAAAOUA
        AAAOAAAACgAAAAoAAABIAAAACgAAA80AAABSAAAACgAAAAoAAAAKAAAAhwAAAA4AAAAKAAAACgAAAJ8AAAAMAAAACwAAAAoAAABK
        AAAACgAAABRzdGNvAAAAAAAAAAEAAAWFAAAAYnVkdGEAAABabWV0YQAAAAAAAAAhaGRscgAAAAAAAAAAbWRpcmFwcGwAAAAAAAAA
        AAAAAAAtaWxzdAAAACWpdG9vAAAAHWRhdGEAAAABAAAAAExhdmY2MC4xNi4xMDAAAAAIZnJlZQAADyJtZGF0AAACqgYF//+m3EXp
        vebZSLeWLNgg2SPu73gyNjQgLSBjb3JlIDE2NCByMzEwOCAzMWUxOWY5IC0gSC4yNjQvTVBFRy00IEFWQyBjb2RlYyAtIENvcHls
        ZWZ0IDIwMDMtMjAyMyAtIGh0dHA6Ly93d3cudmlkZW9sYW4ub3JnL3gyNjQuaHRtbCAtIG9wdGlvbnM6IGNhYmFjPTAgcmVmPTEg
        ZGVibG9jaz0wOjA6MCBhbmFseXNlPTA6MCBtZT1kaWEgc3VibWU9MCBwc3k9MSBwc3lfcmQ9MS4wMDowLjAwIG1peGVkX3JlZj0w
        IG1lX3JhbmdlPTE2IGNocm9tYV9tZT0xIHRyZWxsaXM9MCA4eDhkY3Q9MCBjcW09MCBkZWFkem9uZT0yMSwxMSBmYXN0X3Bza2lw
        PTEgY2hyb21hX3FwX29mZnNldD0wIHRocmVhZHM9MiBsb29rYWhlYWRfdGhyZWFkcz0xIHNsaWNlZF90aHJlYWRzPTAgbnI9MCBk
        ZWNpbWF0ZT0xIGludGVybGFjZWQ9MCBibHVyYXlfY29tcGF0PTAgc3RpdGNoYWJsZT0xIGNvbnN0cmFpbmVkX2ludHJhPTAgYmZy
        YW1lcz0zIGJfcHlyYW1pZD0yIGJfYWRhcHQ9MCBiX2JpYXM9MCBkaXJlY3Q9MSB3ZWlnaHRiPTAgb3Blbl9nb3A9MCB3ZWlnaHRw
        PTAga2V5aW50PTE1IGtleWludF9taW49OCBzY2VuZWN1dD0wIGludHJhX3JlZnJlc2g9MCByYz1jcmYgbWJ0cmVlPTAgY3JmPTQy
        LjAgcWNvbXA9MC42MCBxcG1pbj0wIHFwbWF4PTY5IHFwc3RlcD00IGlwX3JhdGlvPTEuNDAgcGJfcmF0aW89MS4zMCBhcT0wAIAA
        AAHvZYiEADSDGADALpihwONevfwIs2Y9cAXaSG5j0BJ2zHr/iEyIAATDGN9X9ADarPIiQ0qiiIgYwB05EAgHfin8An8hQv9ESFL/
        /wKAECBAgBXCAZ8H7BCN5f6rsB+x4cMYItgEAAIAFAdMcsOmOX9f/wOABKAAIB4QKDWHkUsgkFbHwB2sgF3x8MYACL0WRGOajCUM
        Gcx/jvcBibuzt4habE5j14ZMAkEAATAHg60j/ijw86PYMZfr4HvHYAEcHbzodcGEADA9XnafuX5Hav6rwPeEgtc/6xs/w94wFrhC
        MtwoFrn5nTlTqFnAATWOfVgQn44w/+jAD+qaQ7/MxhgfLoPeexjK11nZj/X9ISQjsAEIesmyyM//A4W9zAbYF9ue/09PHOABDDXm
        Nkiu3/8Doi3IG09gzUwY66W9gAQc12uB3d3vCmWUlL8pUsQMsx6/DAEYfDAAg4KBefQ+0wuLjEsBlbLGjoDGASYYbqF9/4JbNrrB
        lSykpYQ+5t4RAAEAHFCEA4DuKwXh73Cd/YF7XINO/zPLDBIAlpQAwyZcqqq1v0quXydlk7LdsYGAAEAQPYYAI6gUbg8hWgZCWmEA
        8UGnGgRkJXGQGcAZrCQeWj4H/1fL5flU5ZVOX4MQoSBDoUXMfc2K4zjxIEl3DjLgAAACEEGaJAS8bd3fgBH//Ufrp3cBGL8ID+MA
        GN/qH3/MFBVKWHu6p3dQ+n3UE+7xsEOtqSxmfExtr7B66S1Qj18WOflVV3d8YxkM3fVP7iK8OCX/42c4c4skpZCX3MnlVVVVVF5O
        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
        hTbtimLimLsCHo7qGSDLeNUKSAAAAAYBnw1BkEY=
        """

    /// The same pictures as VLC 2.0.3's stream output wrote the reporting file: no `ctts`, the decode
    /// times cut down to whole ticks, and the first sample's SEI unit without its NAL header byte.
    ///
    ///     python3 Scripts/vlc203-mp4-fixture.py healthy.mp4 damaged.mp4
    private static let damagedHeadFixtureBase64 = """
        AAAAGGZ0eXBpc29tAAAAAG1wNDFhdmMxAAADz21vb3YAAABsbXZoZAAAAAAAAAAAAAAAAAABX5AAAV/qAAEAAAEAAAAAAAAAAAAA
        AAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAIAAANbdHJhawAA
        AFx0a2hkAAAAAQAAAAAAAAAAAAAAAQAAAAAAAV/qAAAAAAAAAAAAAAAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAQAAAAAAAAAAAAAA
        AAAAQAAAAABAAAAAQAAAAAAAJGVkdHMAAAAcZWxzdAAAAAAAAAABAAFf6gAAAAAAAQAAAAAC021kaWEAAAAgbWRoZAAAAAAAAAAA
        AAAAAAAAA+kAAAPqVcQAAAAAAC1oZGxyAAAAAAAAAAB2aWRlAAAAAAAAAAAAAAAAVmlkZW9IYW5kbGVyAAAAAn5taW5mAAAAFHZt
        aGQAAAABAAAAAAAAAAAAAAAkZGluZgAAABxkcmVmAAAAAAAAAAEAAAAMdXJsIAAAAAEAAAI+c3RibAAAAJJzdHNkAAAAAAAAAAEA
        AACCYXZjMQAAAAAAAAABAAAAAAAAAAAAAAAAAAAAAABAAEAASAAAAEgAAAAAAAAAAQAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA
        AAAAAAAAABj//wAAACxhdmNDAU1ACv/hABVnTUAK7KITYCIAAAfSAAHUwB4kSywBAARozjyAAAAA0HN0dHMAAAAAAAAAGAAAAAIA
        AAAhAAAAAQAAACIAAAACAAAAIQAAAAEAAAAiAAAAAQAAACEAAAABAAAAIgAAAAIAAAAhAAAAAQAAACIAAAABAAAAIQAAAAEAAAAi
        AAAAAQAAACEAAAABAAAAIgAAAAIAAAAhAAAAAQAAACIAAAABAAAAIQAAAAEAAAAiAAAAAgAAACEAAAABAAAAIgAAAAEAAAAhAAAA
        AQAAACIAAAACAAAAIQAAAAEAAAAiAAAAAQAAACEAAAABAAAAIgAAABhzdHNzAAAAAAAAAAIAAAABAAAAEAAAABxzdHNjAAAAAAAA
        AAEAAAABAAAAHgAAAAEAAACMc3RzegAAAAAAAAAAAAAAHgAABKAAAAIUAAAAKgAAABYAAAALAAAApwAAAAwAAAAKAAAACgAAAOUA
        AAAOAAAACgAAAAoAAABIAAAACgAAA80AAABSAAAACgAAAAoAAAAKAAAAhwAAAA4AAAAKAAAACgAAAJ8AAAAMAAAACwAAAAoAAABK
        AAAACgAAABRzdGNvAAAAAAAAAAEAAAPvAAAPIW1kYXQAAAKpBf//ptxF6b3m2Ui3lizYINkj7u94MjY0IC0gY29yZSAxNjQgcjMx
        MDggMzFlMTlmOSAtIEguMjY0L01QRUctNCBBVkMgY29kZWMgLSBDb3B5bGVmdCAyMDAzLTIwMjMgLSBodHRwOi8vd3d3LnZpZGVv
        bGFuLm9yZy94MjY0Lmh0bWwgLSBvcHRpb25zOiBjYWJhYz0wIHJlZj0xIGRlYmxvY2s9MDowOjAgYW5hbHlzZT0wOjAgbWU9ZGlh
        IHN1Ym1lPTAgcHN5PTEgcHN5X3JkPTEuMDA6MC4wMCBtaXhlZF9yZWY9MCBtZV9yYW5nZT0xNiBjaHJvbWFfbWU9MSB0cmVsbGlz
        PTAgOHg4ZGN0PTAgY3FtPTAgZGVhZHpvbmU9MjEsMTEgZmFzdF9wc2tpcD0xIGNocm9tYV9xcF9vZmZzZXQ9MCB0aHJlYWRzPTIg
        bG9va2FoZWFkX3RocmVhZHM9MSBzbGljZWRfdGhyZWFkcz0wIG5yPTAgZGVjaW1hdGU9MSBpbnRlcmxhY2VkPTAgYmx1cmF5X2Nv
        bXBhdD0wIHN0aXRjaGFibGU9MSBjb25zdHJhaW5lZF9pbnRyYT0wIGJmcmFtZXM9MyBiX3B5cmFtaWQ9MiBiX2FkYXB0PTAgYl9i
        aWFzPTAgZGlyZWN0PTEgd2VpZ2h0Yj0wIG9wZW5fZ29wPTAgd2VpZ2h0cD0wIGtleWludD0xNSBrZXlpbnRfbWluPTggc2NlbmVj
        dXQ9MCBpbnRyYV9yZWZyZXNoPTAgcmM9Y3JmIG1idHJlZT0wIGNyZj00Mi4wIHFjb21wPTAuNjAgcXBtaW49MCBxcG1heD02OSBx
        cHN0ZXA9NCBpcF9yYXRpbz0xLjQwIHBiX3JhdGlvPTEuMzAgYXE9MACAAAAB72WIhAA0gxgAwC6YocDjXr38CLNmPXAF2khuY9AS
        dsx6/4hMiAAEwxjfV/QA2qzyIkNKooiIGMAdORAIB34p/AJ/IUL/REhS//8CgBAgQIAVwgGfB+wQjeX+q7AfseHDGCLYBAACABQH
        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
        """
}
