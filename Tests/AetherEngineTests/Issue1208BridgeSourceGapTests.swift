import Testing
import Foundation
import AetherLibavcodec
import AetherLibavutil
@testable import AetherEngine

/// AE#1208: a bridged track kept its own sample counter across a gap in the source audio. After a
/// 2 s hole in a TrueHD track the E-AC-3 output ran 1.98 s ahead of the picture until the next seek,
/// because the counter only follows the source once per producer run. On VOD the bridge now fills
/// such a gap with silence of its own codec, like `fillAudioHole` does for stream-copied audio.
@Suite("Bridged audio across a source gap", .timeLimit(.minutes(3)))
struct Issue1208BridgeSourceGapTests {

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

        /// Every packet from `gapAfter` seconds on moves `gapSeconds` later, as if the stretch between
        /// had been lost.
        init(seconds: Double, gapAfter: Double, gapSeconds: Double) throws {
            try demuxer.open(reader: DataIOReader(data: makeWAV(sampleRate: 48_000, channels: 2, seconds: seconds)))
            let idx = demuxer.audioStreamIndex
            guard idx >= 0, let stream = demuxer.stream(at: idx) else { throw NSError(domain: "test", code: 1) }
            codecpar = stream.pointee.codecpar
            timeBase = stream.pointee.time_base
            let shift = Int64((gapSeconds / av_q2d(timeBase)).rounded())
            let cut = Int64((gapAfter / av_q2d(timeBase)).rounded())
            while let packet = try demuxer.readPacket() {
                guard packet.pointee.stream_index == idx else {
                    var p: UnsafeMutablePointer<AVPacket>? = packet
                    trackedPacketFree(&p)
                    continue
                }
                if packet.pointee.pts >= cut {
                    packet.pointee.pts += shift
                    packet.pointee.dts += shift
                }
                packets.append(packet)
            }
        }

        var lastSourceEnd: Double {
            guard let last = packets.last else { return 0 }
            return Double(last.pointee.pts + last.pointee.duration) * av_q2d(timeBase)
        }

        deinit {
            for p in packets {
                var pp: UnsafeMutablePointer<AVPacket>? = p
                trackedPacketFree(&pp)
            }
            demuxer.close()
        }
    }

    /// Feeds every packet plus the EOF flush and returns where the output ends, in seconds.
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

    @Test("A gap in the source is filled, so the output still ends where the source does")
    func gapIsFilled() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let result = try outputEnd(fixture, fillsGaps: true)
        // Within one E-AC-3 frame (32 ms) plus the encoder's priming.
        #expect(abs(result.end - fixture.lastSourceEnd) < 0.05,
                "output ends at \(result.end)s, source at \(fixture.lastSourceEnd)s")
        #expect(result.filled.count == 1)
        let gap = try #require(result.filled.first)
        #expect(abs(gap.from - 1) < 0.03 && abs(gap.to - 2) < 0.03, "filled \(gap.from)-\(gap.to)s")
    }

    @Test("Without the fill (live, which corrects through noteTimelineJump) the counter runs on")
    func liveKeepsTheCounter() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 1)
        let result = try outputEnd(fixture, fillsGaps: false)
        #expect(abs(result.end - (fixture.lastSourceEnd - 1)) < 0.05)
        #expect(result.filled.isEmpty)
    }

    @Test("A gap below the hole threshold is left alone")
    func jitterIsNoGap() throws {
        let fixture = try Fixture(seconds: 3, gapAfter: 1, gapSeconds: 0.1)
        let result = try outputEnd(fixture, fillsGaps: true)
        #expect(result.filled.isEmpty)
    }
}
