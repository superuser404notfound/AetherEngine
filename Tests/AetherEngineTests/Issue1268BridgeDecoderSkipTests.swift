import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// AE#1268: a TrueHD track whose packets run on without a gap, but whose decoder skips short
/// stretches ("Stream parameters not seen; skipping frame"), put the bridged audio 1.06 s ahead of
/// the picture by the end of a film. Each skip stayed under the AE#1208 hole threshold, so none was
/// filled. Here the skipped packets are PCM packets cut to one byte, which the decoder rejects:
/// the same shape, a packet that went in and produced no audio while the timestamps carry on.
@Suite("Bridged audio across short decoder skips", .timeLimit(.minutes(3)))
struct Issue1268BridgeDecoderSkipTests {

    private static func makeWAV(sampleRate: Int, channels: Int, seconds: Double) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        var pcm = Data(capacity: frames * channels * 2)
        for n in 0..<frames {
            let v = Int16(9000 * sin(2 * .pi * 440 * Double(n) / Double(sampleRate)))
            for _ in 0..<channels {
                withUnsafeBytes(of: v.littleEndian) { pcm.append(contentsOf: $0) }
            }
        }
        var d = Data()
        func str(_ s: String) { d.append(s.data(using: .ascii)!) }
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        str("RIFF"); u32(UInt32(36 + pcm.count)); str("WAVE")
        str("fmt "); u32(16); u16(1); u16(UInt16(channels)); u32(UInt32(sampleRate))
        u32(UInt32(sampleRate * channels * 2)); u16(UInt16(channels * 2)); u16(16)
        str("data"); u32(UInt32(pcm.count)); d.append(pcm)
        return d
    }

    private final class Fixture {
        let demuxer = Demuxer()
        var packets: [UnsafeMutablePointer<AVPacket>] = []
        var codecpar: UnsafeMutablePointer<AVCodecParameters>!
        var timeBase = AVRational(num: 1, den: 1)
        var skippedSeconds = 0.0

        /// Packets that start inside one of `skips` (seconds, half open) are cut to one byte. With
        /// `closeUp`, every later packet moves back by what was cut, so the times run on with no jump.
        init(seconds: Double, skips: [Range<Double>], closeUp: Bool = false) throws {
            try demuxer.open(reader: DataIOReader(data: makeWAV(sampleRate: 48_000, channels: 2, seconds: seconds)))
            let idx = demuxer.audioStreamIndex
            guard idx >= 0, let stream = demuxer.stream(at: idx) else { throw NSError(domain: "test", code: 1) }
            codecpar = stream.pointee.codecpar
            timeBase = stream.pointee.time_base
            while let packet = try demuxer.readPacket() {
                guard packet.pointee.stream_index == idx else {
                    var p: UnsafeMutablePointer<AVPacket>? = packet
                    trackedPacketFree(&p)
                    continue
                }
                let t = Double(packet.pointee.pts) * av_q2d(timeBase)
                if closeUp {
                    let ticks = Int64((skippedSeconds / av_q2d(timeBase)).rounded())
                    packet.pointee.pts -= ticks
                    packet.pointee.dts -= ticks
                }
                if skips.contains(where: { $0.contains(t) }) {
                    skippedSeconds += Double(packet.pointee.size) / Double(48_000 * 2 * 2)
                    packet.pointee.size = 1
                }
                packets.append(packet)
            }
        }

        deinit {
            for p in packets {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
            demuxer.close()
        }
    }

    private func outputEnd(_ fixture: Fixture, fillsGaps: Bool) throws -> (end: Double, filled: [AudioBridge.FilledGap]) {
        let bridge = try AudioBridge(srcCodecpar: fixture.codecpar, srcTimeBase: fixture.timeBase, mode: .surroundCompat)
        defer { bridge.close() }
        bridge.setFillsSourceGaps(fillsGaps)
        var out: [UnsafeMutablePointer<AVPacket>] = []
        defer {
            for p in out {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
        }
        var filled: [AudioBridge.FilledGap] = []
        for p in fixture.packets {
            out.append(contentsOf: try bridge.feed(packet: p))
            filled.append(contentsOf: bridge.takeFilledGaps())
        }
        out.append(contentsOf: bridge.flush())
        let last = try #require(out.last)
        let end = Double(last.pointee.pts + last.pointee.duration) * av_q2d(bridge.encoderTimeBase)
        return (end, filled)
    }

    /// Three skips of about 64 ms each, every one under the 0.25 s hole threshold.
    private static let skips: [Range<Double>] = [1.0..<1.06, 1.5..<1.56, 2.0..<2.06]

    @Test("Short decoder skips are filled to the sample, so the output ends where an unskipped run does")
    func shortSkipsAreFilled() throws {
        let clean = try outputEnd(Fixture(seconds: 3, skips: []), fillsGaps: true)
        let fixture = try Fixture(seconds: 3, skips: Self.skips)
        #expect(fixture.skippedSeconds > 0.15, "fixture skipped only \(fixture.skippedSeconds)s")
        let skipped = try outputEnd(fixture, fillsGaps: true)
        // Within one E-AC-3 frame (32 ms): the tail is padded to a whole frame either way.
        #expect(abs(skipped.end - clean.end) < 0.035,
                "skipped run ends at \(skipped.end)s, clean run at \(clean.end)s")
        // A decoder skip is no lost packet, so the producer's damaged-stretch check hears nothing.
        #expect(skipped.filled.isEmpty)
    }

    @Test("A silent packet with no jump after it is not filled")
    func silentPacketWithoutJumpIsNoGap() throws {
        let clean = try outputEnd(Fixture(seconds: 3, skips: []), fillsGaps: true)
        let fixture = try Fixture(seconds: 3, skips: Self.skips, closeUp: true)
        let skipped = try outputEnd(fixture, fillsGaps: true)
        #expect(clean.end - skipped.end > fixture.skippedSeconds - 0.035,
                "skipped run ends at \(skipped.end)s, clean run at \(clean.end)s")
    }

    @Test("Without the fill (live) the counter still runs ahead by the skips")
    func liveKeepsTheCounter() throws {
        let clean = try outputEnd(Fixture(seconds: 3, skips: []), fillsGaps: false)
        let fixture = try Fixture(seconds: 3, skips: Self.skips)
        let skipped = try outputEnd(fixture, fillsGaps: false)
        #expect(clean.end - skipped.end > fixture.skippedSeconds - 0.035)
    }
}
