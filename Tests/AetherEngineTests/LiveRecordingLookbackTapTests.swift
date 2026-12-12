import Testing
import Foundation
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
@testable import AetherEngine

/// The tap both live routes share: it feeds the lookback ring and the running recording, and it
/// pins the ring and installs a recording as one step (AE#1257).
@Suite("Live recording lookback tap", .serialized, .timeLimit(.minutes(3)))
struct LiveRecordingLookbackTapTests {

    static let timeBases: [Int32: AVRational] = [0: AVRational(num: 1, den: 90_000)]

    /// Hands frame `n` (25 fps, keyframe every 2 s, Annex-B payload) to the tap as an AVPacket.
    static func tap(frame n: Int, into tap: LiveRecordingTap) {
        guard let pkt = av_packet_alloc() else { return }
        defer { var p: UnsafeMutablePointer<AVPacket>? = pkt; av_packet_free(&p) }
        guard av_new_packet(pkt, 1000) >= 0, let data = pkt.pointee.data else { return }
        let key = n % 50 == 0
        let head: [UInt8] = [0x00, 0x00, 0x00, 0x01, key ? 0x65 : 0x41]
        for i in 0..<1000 { data[i] = i < head.count ? head[i] : 0x88 }
        pkt.pointee.stream_index = 0
        pkt.pointee.pts = Int64(n) * 3600
        pkt.pointee.dts = Int64(n) * 3600
        pkt.pointee.duration = 3600
        if key { pkt.pointee.flags |= AV_PKT_FLAG_KEY }
        tap.tap(pkt)
    }

    static func writerFactory(url: URL, params: UnsafeMutablePointer<AVCodecParameters>)
        -> (RecordingReplay?) throws -> LiveRecordingSink {
        { cursor in
            try LiveRecordingWriter(
                url: url,
                streams: [RecordingStreamDescriptor(sourceStreamIndex: 0, timeBaseNum: 1, timeBaseDen: 90_000,
                                                    codecParameters: params, isVideo: true)],
                ceilingBytes: 16 << 20, replay: cursor, onFailure: { _ in })
        }
    }

    static func withParams<T>(_ body: (UnsafeMutablePointer<AVCodecParameters>) throws -> T) rethrows -> T {
        let p = avcodec_parameters_alloc()!
        p.pointee.codec_type = AVMEDIA_TYPE_VIDEO
        p.pointee.codec_id = AV_CODEC_ID_H264
        p.pointee.width = 640
        p.pointee.height = 360
        defer { var q: UnsafeMutablePointer<AVCodecParameters>? = p; avcodec_parameters_free(&q) }
        return try body(p)
    }

    /// A stop cuts a replay short on purpose, so a test that wants the whole span waits for it.
    static func waitForReplay(_ writer: LiveRecordingWriter, seconds: Double) {
        let deadline = Date().addingTimeInterval(10)
        while writer.replayedMediaSeconds < seconds - 0.01, Date() < deadline { usleep(1000) }
    }

    static func tempTS() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("tap-\(UUID().uuidString).ts")
    }

    @Test("pinning and installing while packets arrive loses none and repeats none")
    func pinAndInstallAreAtomic() throws {
        try Self.withParams { params in
            let url = Self.tempTS()
            defer { try? FileManager.default.removeItem(at: url) }
            let tap = LiveRecordingTap()
            tap.enableLookback(seconds: 60, videoStreamIndex: 0, timeBases: Self.timeBases)
            defer { tap.close() }
            for n in 0..<250 { Self.tap(frame: n, into: tap) }     // 10 s of history

            let feeding = Flag(true)
            let fed = DispatchGroup()
            fed.enter()
            Thread.detachNewThread {
                var n = 250
                while feeding.value { Self.tap(frame: n, into: tap); n += 1 }
                fed.leave()
            }
            usleep(2_000)
            let writer = try tap.install(Self.writerFactory(url: url, params: params),
                                         replayFromSourceSeconds: 4.5) as! LiveRecordingWriter
            Self.waitForReplay(writer, seconds: 6)
            usleep(20_000)
            feeding.value = false
            fed.wait()
            tap.setSink(nil)
            writer.finish(reason: .stoppedByHost)

            let dts = try LiveRecordingReplayTests.videoDTS(in: url)
            #expect(dts.count > 150)
            #expect(zip(dts, dts.dropFirst()).allSatisfy { $1 - $0 == 3600 })
        }
    }

    @Test("two recordings from the same point open on the same keyframe")
    func twoRecordingsFromTheSamePoint() throws {
        try Self.withParams { params in
            let first = Self.tempTS(), second = Self.tempTS()
            defer { try? FileManager.default.removeItem(at: first); try? FileManager.default.removeItem(at: second) }
            let tap = LiveRecordingTap()
            tap.enableLookback(seconds: 60, videoStreamIndex: 0, timeBases: Self.timeBases)
            defer { tap.close() }
            for n in 0..<250 { Self.tap(frame: n, into: tap) }
            let a = try tap.install(Self.writerFactory(url: first, params: params),
                                    replayFromSourceSeconds: 4.5) as! LiveRecordingWriter
            tap.setSink(nil)
            Self.waitForReplay(a, seconds: 6)
            a.finish(reason: .stoppedByHost)
            let b = try tap.install(Self.writerFactory(url: second, params: params),
                                    replayFromSourceSeconds: 4.5) as! LiveRecordingWriter
            tap.setSink(nil)
            Self.waitForReplay(b, seconds: 6)
            b.finish(reason: .stoppedByHost)
            let one = try LiveRecordingReplayTests.videoDTS(in: first)
            let two = try LiveRecordingReplayTests.videoDTS(in: second)
            #expect(one.count == 150)
            #expect(one == two)
        }
    }

    // Review finding 1: live packets that arrive while a long replay runs must not pile up in the
    // writer's bounded queue, or a high-bitrate channel ends the recording as writeTooSlow.
    @Test("a replay slower than live arrival chases the ring instead of failing")
    func slowReplayChasesTheRing() throws {
        try Self.withParams { params in
            let url = Self.tempTS()
            defer { try? FileManager.default.removeItem(at: url) }
            let tap = LiveRecordingTap()
            tap.enableLookback(seconds: 60, videoStreamIndex: 0, timeBases: Self.timeBases)
            defer { tap.close() }
            for n in 0..<250 { Self.tap(frame: n, into: tap) }
            let failures = FailureLog()
            let sink = try tap.install({ replay in
                let writer = try LiveRecordingWriter(
                    url: url,
                    streams: [RecordingStreamDescriptor(sourceStreamIndex: 0, timeBaseNum: 1, timeBaseDen: 90_000,
                                                        codecParameters: params, isVideo: true)],
                    ceilingBytes: 64 * 1024, replay: replay, onFailure: { failures.add($0) })
                writer.beforeWriteForTesting = { usleep(300) }
                return writer
            }, replayFromSourceSeconds: 4.5)
            let writer = sink as! LiveRecordingWriter
            for n in 250..<450 { Self.tap(frame: n, into: tap) }   // 200 KB of live during the replay
            let deadline = Date().addingTimeInterval(20)
            while writer.isReplaying, Date() < deadline { usleep(1000) }
            writer.beforeWriteForTesting = nil
            for n in 450..<500 { Self.tap(frame: n, into: tap) }
            tap.setSink(nil)
            writer.finish(reason: .stoppedByHost)
            #expect(failures.all.isEmpty)
            let dts = try LiveRecordingReplayTests.videoDTS(in: url)
            #expect(dts.count == 400)
            #expect(zip(dts, dts.dropFirst()).allSatisfy { $1 - $0 == 3600 })
        }
    }

    @Test("without a lookback the tap keeps no ring and refuses a start in the past")
    func offWritesNothing() throws {
        let tap = LiveRecordingTap()
        for n in 0..<50 { Self.tap(frame: n, into: tap) }
        #expect(tap.lookbackRing == nil)
        let url = Self.tempTS()
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: LiveRecordingTap.LookbackMiss(earliestSourceSeconds: nil)) {
            try Self.withParams { params in
                _ = try tap.install(Self.writerFactory(url: url, params: params),
                                    replayFromSourceSeconds: 1)
            }
        }
    }
}

private final class FailureLog: @unchecked Sendable {
    private let lock = NSLock()
    private var failures: [RecordingFailure] = []
    func add(_ f: RecordingFailure) { lock.withLock { failures.append(f) } }
    var all: [RecordingFailure] { lock.withLock { failures } }
}

/// A lock-guarded flag the feeder thread polls.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: Bool
    init(_ value: Bool) { _value = value }
    var value: Bool {
        get { lock.withLock { _value } }
        set { lock.withLock { _value = newValue } }
    }
}
