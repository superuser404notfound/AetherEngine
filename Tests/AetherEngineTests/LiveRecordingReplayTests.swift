import Testing
import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// A recording that starts behind the edge replays the lookback ring first, then the live tap
/// (AE#1257).
@Suite("Live recording replay", .serialized, .timeLimit(.minutes(3)))
struct LiveRecordingReplayTests {

    /// 25 fps H.264 on a 90 kHz clock, a keyframe every 2 s, Annex-B payloads the TS muxer accepts.
    final class VideoFeed {
        var frame = 0
        func packet(_ body: (UnsafeRawBufferPointer, Int64, Bool) -> Void) {
            let key = frame % 50 == 0
            var bytes: [UInt8] = [0x00, 0x00, 0x00, 0x01, key ? 0x65 : 0x41]
            bytes.append(contentsOf: [UInt8](repeating: 0x88, count: 995))
            let ts = Int64(frame) * 3600
            bytes.withUnsafeBytes { body($0, ts, key) }
            frame += 1
        }
        func append(seconds: Double, to ring: RecordingLookbackRing) {
            for _ in 0..<Int((seconds * 25).rounded()) {
                packet { ring.append(packetBytes: $0, sourceStreamIndex: 0, pts: $1, dts: $1,
                                     duration: 3600, isKeyframe: $2) }
            }
        }
        func accept(seconds: Double, into writer: LiveRecordingWriter) {
            for _ in 0..<Int((seconds * 25).rounded()) {
                packet { writer.accept(packetBytes: $0, sourceStreamIndex: 0, pts: $1, dts: $1,
                                       duration: 3600, isKeyframe: $2) }
            }
        }
    }

    static func makeRing(lookback: Double = 120) throws -> RecordingLookbackRing {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("replay-ring-\(UUID().uuidString)", isDirectory: true)
        return try RecordingLookbackRing(directory: dir, lookbackSeconds: lookback, videoStreamIndex: 0,
                                         timeBases: [0: AVRational(num: 1, den: 90_000)])
    }

    static func videoParameters() -> UnsafeMutablePointer<AVCodecParameters> {
        let p = avcodec_parameters_alloc()!
        p.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        p.pointee.codec_id = AV_CODEC_ID_H264
        p.pointee.width = 640
        p.pointee.height = 360
        return p
    }

    static func makeWriter(url: URL, params: UnsafeMutablePointer<AVCodecParameters>,
                           replay: RecordingLookbackCursor?) throws -> LiveRecordingWriter {
        try LiveRecordingWriter(
            url: url,
            streams: [RecordingStreamDescriptor(sourceStreamIndex: 0, timeBaseNum: 1, timeBaseDen: 90_000,
                                                codecParameters: params, isVideo: true)],
            ceilingBytes: 16 << 20, replay: replay.map { RecordingReplay(cursor: $0) }, onFailure: { _ in })
    }

    /// Every video dts the TS file holds, in file order.
    static func videoDTS(in url: URL) throws -> [Int64] {
        var ctx: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&ctx, url.path, nil, nil) >= 0, let context = ctx else {
            throw RecordingFailure.writeFailed("could not open the written file")
        }
        defer { var c: UnsafeMutablePointer<AVFormatContext>? = context; avformat_close_input(&c) }
        var out: [Int64] = []
        guard let pkt = av_packet_alloc() else { return out }
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        while av_read_frame(context, pkt) >= 0 {
            out.append(pkt.pointee.dts)
            av_packet_unref(pkt)
        }
        return out
    }

    @Test("replay then live: every frame from the keyframe on, once, in order")
    func replayThenLiveHasNoGapOrDuplicate() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString).ts")
        defer { try? FileManager.default.removeItem(at: url) }
        let params = Self.videoParameters()
        defer { var p: UnsafeMutablePointer<AVCodecParameters>? = params; avcodec_parameters_free(&p) }
        let ring = try Self.makeRing()
        defer { ring.close() }
        let feed = VideoFeed()
        feed.append(seconds: 10, to: ring)                     // frames 0..<250
        let cursor = try #require(ring.pin(fromSourceSeconds: 4.5))   // keyframe at 4.0 = frame 100
        let writer = try Self.makeWriter(url: url, params: params, replay: cursor)
        feed.accept(seconds: 2, into: writer)                  // frames 250..<300, live
        let deadline = Date().addingTimeInterval(10)
        while writer.replayedMediaSeconds < 5.99, Date() < deadline { usleep(1000) }
        writer.finish(reason: .stoppedByHost)

        let dts = try Self.videoDTS(in: url)
        #expect(dts.count == 200)
        #expect(zip(dts, dts.dropFirst()).allSatisfy { $1 - $0 == 3600 })
        #expect(abs(writer.replayedMediaSeconds - 6.0) < 0.05)
    }

    @Test("a stop during the replay closes the file and lets go of the cursor")
    func stopDuringReplayClosesFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("replay-\(UUID().uuidString).ts")
        defer { try? FileManager.default.removeItem(at: url) }
        let params = Self.videoParameters()
        defer { var p: UnsafeMutablePointer<AVCodecParameters>? = params; avcodec_parameters_free(&p) }
        let ring = try Self.makeRing()
        defer { ring.close() }
        let feed = VideoFeed()
        feed.append(seconds: 120, to: ring)
        ring.waitPersisted()
        let cursor = try #require(ring.pin(fromSourceSeconds: 0))
        let writer = try Self.makeWriter(url: url, params: params, replay: cursor)
        writer.beforeWriteForTesting = { usleep(1000) }
        let deadline = Date().addingTimeInterval(5)
        while writer.bytesWritten == 0, Date() < deadline { usleep(1000) }
        feed.frame = 3000                                      // live continues after the ring
        feed.accept(seconds: 1, into: writer)
        let started = Date()
        writer.finish(reason: .stoppedByHost)
        #expect(Date().timeIntervalSince(started) < 5)
        let dts = try Self.videoDTS(in: url)
        #expect(dts.count >= 1)
        #expect(dts.count < 3000)
        // A cut replay must not be followed by live packets: that would leave a hole in the file.
        #expect(zip(dts, dts.dropFirst()).allSatisfy { $1 - $0 == 3600 })
        #expect(ring.pinnedCount == 0)
    }
}
