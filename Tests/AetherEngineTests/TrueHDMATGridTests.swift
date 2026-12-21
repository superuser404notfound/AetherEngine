import Testing
import Foundation
import CoreMedia
@testable import AetherEngine
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil

/// AE#1302 (found by bobsupra): FFmpeg places TrueHD access units inside a MAT frame by their input timing,
/// which runs up to 75 ms apart from the container's stamps in loud passages. The bursts have to stay
/// back to back through that, since a gap or an overlap breaks the MAT stream and the receiver drops out.
///
/// The access units are synthetic: a length, an input timing and, where wanted, a major sync that names
/// 48 kHz. That is all the muxer reads to place them.
@Suite("TrueHD MAT frames stay on their grid", .timeLimit(.minutes(3)))
struct TrueHDMATGridTests {

    private struct Unit {
        var size = 1000
        /// Samples since the previous unit went into the decoder's buffer, 40 on average.
        var spacing = 40
        var major = false
        var stamp: Double?
    }

    private struct Burst: Equatable {
        var start: Int64
        var frames: Int
        var end: Int64 { start + Int64(frames) }
    }

    private static let unitSeconds = 1.0 / 1200

    private static func steady(_ count: Int, size: Int = 1000, spacing: Int = 40) -> [Unit] {
        (0..<count).map { Unit(size: size, spacing: spacing, major: $0 % 24 == 0) }
    }

    /// Stamps every unit that has none on the container's clock.
    private static func stamped(_ units: [Unit]) -> [Unit] {
        units.enumerated().map { i, unit in
            var unit = unit
            unit.stamp = unit.stamp ?? Double(i) * unitSeconds
            return unit
        }
    }

    private static func run(_ units: [Unit]) throws -> [Burst] {
        let context = try #require(avformat_alloc_context())
        defer { avformat_free_context(context) }
        let stream = try #require(avformat_new_stream(context, nil))
        stream.pointee.codecpar.pointee.codec_type = AVMEDIA_TYPE_AUDIO
        stream.pointee.codecpar.pointee.codec_id = AV_CODEC_ID_TRUEHD
        stream.pointee.codecpar.pointee.sample_rate = 48_000
        stream.pointee.time_base = AVRational(num: 1, den: 48_000)
        let producer = try SoftwareBitstreamPassthrough(stream: stream, codec: .trueHD)
        defer { producer.close() }

        var bursts: [Burst] = []
        var timing = 0
        for unit in units {
            timing += unit.spacing
            var packet = av_packet_alloc()
            defer { av_packet_free(&packet) }
            let pkt = try #require(packet)
            try #require(av_new_packet(pkt, Int32(unit.size)) == 0)
            let data = try #require(pkt.pointee.data)
            memset(data, 0, unit.size)
            data[0] = UInt8((unit.size / 2) >> 8)
            data[1] = UInt8((unit.size / 2) & 0xFF)
            data[2] = UInt8((timing >> 8) & 0xFF)
            data[3] = UInt8(timing & 0xFF)
            if unit.major { for (i, byte) in [0xF8, 0x72, 0x6F, 0xBA].enumerated() { data[4 + i] = UInt8(byte) } }
            pkt.pointee.pts = unit.stamp.map { Int64(($0 * 48_000).rounded()) } ?? Int64.min
            pkt.pointee.dts = pkt.pointee.pts
            for buffer in producer.decode(packet: pkt) {
                bursts.append(Burst(start: CMSampleBufferGetPresentationTimeStamp(buffer).value,
                                    frames: CMSampleBufferGetNumSamples(buffer)))
            }
        }
        return bursts
    }

    private static func breaks(_ bursts: [Burst]) -> [Int64] {
        zip(bursts, bursts.dropFirst()).map { $1.start - $0.end }.filter { $0 != 0 }
    }

    @Test("a loud passage moves units inside the MAT frames, not the frames")
    func loudPassageStaysContiguous() throws {
        // The buffer fills over 200 units by 800 samples (16.7 ms) and drains again.
        let units = Self.stamped(Self.steady(240) + Self.steady(200, size: 1900, spacing: 44)
                                 + Self.steady(200, size: 500, spacing: 36) + Self.steady(240))
        let bursts = try Self.run(units)
        #expect(bursts.count > 30)
        #expect(Self.breaks(bursts) == [])
    }

    @Test("a swing as wide as the decoder's buffer allows stays contiguous")
    func widestSwingStaysContiguous() throws {
        // 75 ms is the widest swing measured, on a Dolby test clip.
        let units = Self.stamped(Self.steady(240) + Self.steady(300, size: 2100, spacing: 52)
                                 + Self.steady(300, size: 300, spacing: 28) + Self.steady(240))
        #expect(Self.breaks(try Self.run(units)) == [])
    }

    @Test("a cut in the container still moves the bursts with it", arguments: [0.05, 0.5, 3.0])
    func cutReanchors(gap: Double) throws {
        var units = Self.stamped(Self.steady(480))
        for i in 250..<480 { units[i].stamp! += gap }
        let bursts = try Self.run(units)
        let breaks = Self.breaks(bursts)
        #expect(breaks.count == 1)
        #expect(abs(Double(breaks.first ?? 0) / 192_000 - gap) < 0.002)
    }

    @Test("a cut in a loud passage moves the bursts by the cut, not by the swing on top")
    func cutInsideASwing() throws {
        var units = Self.stamped(Self.steady(240) + Self.steady(200, size: 1900, spacing: 44) + Self.steady(400))
        for i in 600..<units.count { units[i].stamp! += 0.05 }
        #expect(Self.breaks(try Self.run(units)).map { Double($0) / 192_000 }.map { abs($0 - 0.05) < 0.002 } == [true])
    }

    @Test("one bad stamp in a loud passage is not a cut")
    func badStamp() throws {
        var units = Self.stamped(Self.steady(240) + Self.steady(200, size: 1900, spacing: 44) + Self.steady(400))
        units[600].stamp! += 0.006
        #expect(Self.breaks(try Self.run(units)) == [])
    }

    @Test("missing units the muxer fills with padding leave no hole", arguments: [250, 256, 262])
    func missingUnits(at index: Int) throws {
        // 25 ms gone: the stamps and the input timing both jump over it.
        var units = Self.stamped(Self.steady(720))
        units.removeSubrange(index..<(index + 30))
        units[index].spacing = 40 * 31
        let bursts = try Self.run(units)
        #expect(Self.breaks(bursts) == [])
        let end = try #require(bursts.last).end
        #expect(abs(Double(end) / 192_000 - 0.6) < 0.03, "the padding kept the time")
    }

    @Test("a unit the muxer refuses never sends the next burst back over the last one")
    func refusedUnit() throws {
        // The buffer drains first, so the bursts run ahead of the container's stamps.
        var units = Self.stamped(Self.steady(240) + Self.steady(200, size: 500, spacing: 36) + Self.steady(400))
        units[600].size = 8
        let bursts = try Self.run(units)
        #expect(bursts.count > 30)
        #expect(Self.breaks(bursts).allSatisfy { $0 >= 0 })
    }

    @Test("units without a stamp are not a cut")
    func missingStamps() throws {
        // An MPEG-TS packet stamps only its first unit.
        var units = Self.stamped(Self.steady(480))
        for i in units.indices where i % 12 != 0 { units[i].stamp = nil }
        let bursts = try Self.run(units)
        #expect(bursts.count > 15)
        #expect(Self.breaks(bursts) == [])
    }

    @Test("a run starts at its first major sync")
    func startsAtMajorSync() throws {
        var units = Self.stamped(Self.steady(240))
        for i in 0..<24 { units[i].major = false }
        let first = try #require(try Self.run(units).first)
        #expect(first.start == 24 * 160)
    }

    @Test("a major sync without a stamp still starts the run, on the clock of the units before it")
    func startsAtUnstampedMajorSync() throws {
        var units = Self.stamped(Self.steady(240))
        for i in units.indices {
            units[i].major = i == 30
            if i % 12 != 0 { units[i].stamp = nil }
        }
        let first = try #require(try Self.run(units).first)
        #expect(first.start == 30 * 160)
    }
}
