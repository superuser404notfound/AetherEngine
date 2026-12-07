import Testing
import Foundation
import CommonCrypto
import AetherLibavformat
@testable import AetherEngine

/// A live HLS playlist with `EXT-X-MAP` (fMP4 / CMAF segments) through `HLSLiveIngestReader`. The ingest
/// refused every such playlist with `unsupportedSegmentFormat` before a single segment was asked for,
/// and the host fell back to another player. Now the stream is the init section followed by the
/// segments, demuxed by FFmpeg's `mp4` demuxer whatever hint the host passed.
///
/// Every test here goes through the reader's existing surface only (and the demuxer), so the same file
/// runs against the code before the change and fails there.
@Suite("Live HLS fMP4 (EXT-X-MAP) ingest", .offCooperativePool, .timeLimit(.minutes(3)))
struct HLSLiveFragmentedMP4IngestTests {

    private static let ticks = FragmentedMP4LiveFixture.videoFragmentTicks

    /// Video fragment `index` on a continuous timeline; segment `k` of these tests is two of them.
    private static func videoFragment(_ index: Int) -> Data {
        FragmentedMP4LiveFixture.fragment(.video, index: index % 6, decodeTime: Int64(index) * ticks)
    }

    private static func videoSegment(_ k: Int) -> Data { videoFragment(2 * k) + videoFragment(2 * k + 1) }

    private static func playlist(_ lines: [String], sequence: Int = 0, ended: Bool = true) -> Data {
        Data((["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:4", "#EXT-X-MEDIA-SEQUENCE:\(sequence)"]
              + lines + (ended ? ["#EXT-X-ENDLIST"] : [])).joined(separator: "\n").utf8)
    }

    private static func segmentLines(_ range: Range<Int>) -> [String] {
        range.flatMap { ["#EXTINF:4.0,", "seg\($0).m4s"] }
    }

    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var data = Data()
        var done = false
        var lastRead: Int32 = 0
    }

    /// Reads until `expectedBytes` arrived or the reader ends, on a thread of its own.
    private func drain(_ reader: any IOReader, expectedBytes: Int = .max) async throws -> (data: Data, lastRead: Int32) {
        let box = Box()
        Thread.detachNewThread {
            var buf = [UInt8](repeating: 0, count: 32 * 1024)
            while true {
                let n = buf.withUnsafeMutableBufferPointer { reader.read($0.baseAddress, size: Int32($0.count)) }
                box.lock.withLock { box.lastRead = n }
                if n <= 0 { break }
                let enough = box.lock.withLock { () -> Bool in
                    box.data.append(contentsOf: buf[0..<Int(n)])
                    return box.data.count >= expectedBytes
                }
                if enough { break }
            }
            box.lock.withLock { box.done = true }
        }
        try await waitFor { box.lock.withLock { box.done } }
        return box.lock.withLock { (box.data, box.lastRead) }
    }

    private func serveVideo(_ origin: RangeFilesOrigin, segments: Range<Int>, prefix: String = "/live") {
        origin.serve("\(prefix)/init.mp4", FragmentedMP4LiveFixture.initSection(.video), contentType: "video/mp4")
        for k in segments { origin.serve("\(prefix)/seg\(k).m4s", Self.videoSegment(k), contentType: "video/iso.segment") }
    }

    // MARK: - Byte stream

    @Test("the stream is the init section once, then every segment, and the reader names the mp4 demuxer")
    func initThenSegments() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<3)
        origin.serve("/live/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<3)))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        #expect(reader.resolveSegmentFormatHint() == "mp4")
        let got = try await drain(reader)

        #expect(reader.terminalError == nil)
        #expect(got.lastRead == 0, "an ENDLIST playlist ends the stream cleanly")
        #expect(!reader.endedAtCarriageSeam, "an ENDLIST is the source's own end")
        #expect(got.data == FragmentedMP4LiveFixture.initSection(.video) + (0..<3).map(Self.videoSegment).reduce(Data(), +))
        #expect(origin.requests(to: "/live/init.mp4").count == 1)
    }

    @Test("a repeated EXT-X-MAP after a discontinuity, even under another URI, keeps the stream going")
    func sameInitAcrossDiscontinuity() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<3)
        origin.serve("/live/init-v2.mp4", FragmentedMP4LiveFixture.initSection(.video), contentType: "video/mp4")
        origin.serve("/live/media.m3u8", Self.playlist(
            ["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<1)
            + ["#EXT-X-DISCONTINUITY", "#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(1..<2)
            + ["#EXT-X-DISCONTINUITY", "#EXT-X-MAP:URI=\"init-v2.mp4\""] + Self.segmentLines(2..<3)))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(reader.terminalError == nil)
        #expect(got.data == FragmentedMP4LiveFixture.initSection(.video) + (0..<3).map(Self.videoSegment).reduce(Data(), +),
                "the init goes out once; the same bytes again would be a second moov the demuxer skips")
    }

    @Test("a refresh that leaves the carried map for one with its bytes and comes back delivers every segment",
          .patientPlaylistStall)
    func mapLeftAndRejoinedInOneBatch() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<3)
        origin.serve("/live/init-v2.mp4", FragmentedMP4LiveFixture.initSection(.video), contentType: "video/mp4")
        origin.serve("/live/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<1), ended: false))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let drained = Task { try await drain(reader) }
        // The first batch makes init.mp4 the carried map; the next one leaves it and comes back to it.
        try await waitFor { origin.requests(to: "/live/seg0.m4s").count == 1 || reader.terminalError != nil }
        origin.serve("/live/media.m3u8", Self.playlist(
            ["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<1)
            + ["#EXT-X-MAP:URI=\"init-v2.mp4\""] + Self.segmentLines(1..<2)
            + ["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(2..<3)))
        let got = try await drained.value

        #expect(reader.terminalError == nil)
        #expect(got.lastRead == 0)
        #expect(got.data == FragmentedMP4LiveFixture.initSection(.video) + (0..<3).map(Self.videoSegment).reduce(Data(), +))
    }

    @Test("a close while the demuxer open waits for the first segment ends the open at once")
    func closeDuringOpen() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.stall("/live/media.m3u8")
        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let demuxer = Demuxer()
        let box = Box()
        Thread.detachNewThread {
            _ = try? demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
            box.lock.withLock { box.done = true }
        }
        try await waitFor { !origin.requests(to: "/live/media.m3u8").isEmpty }
        demuxer.markClosed()
        // A stop() aborts a live reopen this way; the stalled playlist fetch alone would hold it 10 s.
        #expect(try await waitFor(upTo: .seconds(1)) { box.lock.withLock { box.done } })
        try await waitFor { box.lock.withLock { box.done } }
        demuxer.close()
    }

    @Test("an init section that changes ends the stream at that segment, and a fresh reader starts there")
    func changedInitEndsTheStreamAtTheSeam() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<2)
        // Any other bytes: here the audio track's init stands in for an ad's encoder.
        origin.serve("/live/ad-init.mp4", FragmentedMP4LiveFixture.initSection(.audio), contentType: "video/mp4")
        origin.serve("/live/media.m3u8", Self.playlist(
            ["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<1)
            + ["#EXT-X-DISCONTINUITY", "#EXT-X-MAP:URI=\"ad-init.mp4\""] + Self.segmentLines(1..<2), sequence: 40))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(reader.terminalError == nil, "a new init is not a failure of the source")
        #expect(got.lastRead == 0)
        #expect(got.data == FragmentedMP4LiveFixture.initSection(.video) + Self.videoSegment(0))
        #expect(reader.endedAtCarriageSeam, "the session tells this end from the source's")
        let fresh = try #require(reader.makeFreshMainReader())
        defer { fresh.close() }
        #expect(fresh.joinPoint == .sequence(41))
        // The seam join is one-off: the reader after it rejoins a live-edge session at the edge.
        let next = try #require(fresh.makeFreshMainReader())
        defer { next.close() }
        #expect(next.joinPoint == .liveEdge)
    }

    @Test("an init section after the first that fails ends the stream at its segment, not the session")
    func laterInitFailureEndsAtTheSeam() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<2)
        // A packager can list the ad's map before its init reached the CDN: ad-init.mp4 answers 404.
        origin.serve("/live/media.m3u8", Self.playlist(
            ["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<1)
            + ["#EXT-X-DISCONTINUITY", "#EXT-X-MAP:URI=\"ad-init.mp4\""] + Self.segmentLines(1..<2), sequence: 40))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(reader.terminalError == nil, "the fresh reader retries the init; the session goes on")
        #expect(got.data == FragmentedMP4LiveFixture.initSection(.video) + Self.videoSegment(0))
        #expect(reader.endedAtCarriageSeam)
        let fresh = try #require(reader.makeFreshMainReader())
        defer { fresh.close() }
        #expect(fresh.joinPoint == .sequence(41))
    }

    @Test("a seam reader that dies before its first segment hands its successor the seam, not the session's start")
    func seamReaderWithoutDeliveryKeepsTheSeam() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<2)
        origin.serve("/live/ad-init.mp4", FragmentedMP4LiveFixture.initSection(.audio), contentType: "video/mp4")
        origin.serve("/live/media.m3u8", Self.playlist(
            ["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<1)
            + ["#EXT-X-DISCONTINUITY", "#EXT-X-MAP:URI=\"ad-init.mp4\""] + Self.segmentLines(1..<2), sequence: 40))

        // A session joined at a sequence (AE#1090 resume), not at the live edge.
        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        reader.setJoinPoint(.sequence(40))
        defer { reader.close() }
        _ = try await drain(reader)
        #expect(reader.endedAtCarriageSeam)

        let fresh = try #require(reader.makeFreshMainReader())
        defer { fresh.close() }
        #expect(fresh.joinPoint == .sequence(41))
        // `fresh` never delivered: its successor still starts at the seam, never back at 40.
        let next = try #require(fresh.makeFreshMainReader())
        defer { next.close() }
        #expect(next.joinPoint == .sequence(41))
    }

    @Test("a malformed EXT-X-MAP fails the live ingest as an invalid playlist, before any byte")
    func malformedMapFailsTheIngest() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<2)
        origin.serve("/live/media.m3u8", Self.playlist(["#EXT-X-MAP:BYTERANGE=\"10@0\""] + Self.segmentLines(0..<2)))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(got.data.isEmpty)
        #expect(reader.terminalError == .playlistInvalid(reason: "EXT-X-MAP without URI"))
    }

    @Test("a single-file stream: the map and every segment are sub-ranges of one resource",
          arguments: [false, true])
    func singleFileByteRanges(originIgnoresRange: Bool) async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let initSection = FragmentedMP4LiveFixture.initSection(.video)
        let segments = (0..<3).map(Self.videoSegment)
        origin.serve("/live/stream.mp4", segments.reduce(initSection, +), contentType: "video/mp4")
        var lines = ["#EXT-X-MAP:URI=\"stream.mp4\",BYTERANGE=\"\(initSection.count)@0\""]
        var offset = initSection.count
        for segment in segments {
            lines += ["#EXTINF:4.0,", "#EXT-X-BYTERANGE:\(segment.count)@\(offset)", "stream.mp4"]
            offset += segment.count
        }
        origin.serve("/live/media.m3u8", Self.playlist(lines))
        origin.ignoresRange = originIgnoresRange

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(reader.terminalError == nil)
        #expect(got.data == segments.reduce(initSection, +))
        #expect(origin.requests(to: "/live/stream.mp4").contains { $0.range == "bytes=0-\(initSection.count - 1)" })
    }

    @Test("an AES-128 key with an IV in front of the map decrypts the init section and the segments")
    func encryptedInitAndSegments() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        let key = Data((0..<16).map { UInt8($0 * 7 + 3) })
        let iv = Data((0..<16).map { UInt8(0xA0 + $0) })
        origin.serve("/live/key.bin", key)
        origin.serve("/live/init.mp4", try #require(Self.encrypt(FragmentedMP4LiveFixture.initSection(.video), key: key, iv: iv)))
        for k in 0..<2 { origin.serve("/live/seg\(k).m4s", try #require(Self.encrypt(Self.videoSegment(k), key: key, iv: iv))) }
        origin.serve("/live/media.m3u8", Self.playlist(
            ["#EXT-X-KEY:METHOD=AES-128,URI=\"key.bin\",IV=0x\(iv.map { String(format: "%02X", $0) }.joined())",
             "#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<2)))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(reader.terminalError == nil)
        #expect(got.data == FragmentedMP4LiveFixture.initSection(.video) + Self.videoSegment(0) + Self.videoSegment(1))
    }

    // MARK: - Failures stay typed

    @Test("a missing init section fails with the origin's status, before any byte")
    func missingInitSection() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        for k in 0..<2 { origin.serve("/live/seg\(k).m4s", Self.videoSegment(k)) }
        origin.serve("/live/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<2)))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(got.data.isEmpty)
        #expect(got.lastRead < 0)
        #expect(reader.terminalError == .playlistUnreachable(status: 404))
    }

    @Test("MPEG-TS segments under an EXT-X-MAP are still refused as a segment format")
    func transportStreamUnderMap() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        var ts = [UInt8](repeating: 0xFF, count: 188 * 4)
        for packet in 0..<4 { ts[packet * 188] = 0x47 }
        origin.serve("/live/init.mp4", FragmentedMP4LiveFixture.initSection(.video))
        origin.serve("/live/seg0.m4s", Data(ts))
        origin.serve("/live/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<1)))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let got = try await drain(reader)

        #expect(got.data.isEmpty)
        #expect(reader.terminalError == .unsupportedSegmentFormat)
        #expect(reader.terminalError?.diagnosticReason == .segmentFormatUnsupported)
    }

    @Test("cancelling the reader releases a demuxer open that waits for the first segment")
    func cancelReleasesTheFormatWait() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.stall("/live/media.m3u8")
        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }
        let box = Box()
        Thread.detachNewThread {
            _ = reader.resolveSegmentFormatHint()
            box.lock.withLock { box.done = true }
        }
        try await waitFor { !origin.requests(to: "/live/media.m3u8").isEmpty }
        reader.cancel()
        // The resolve bound is 30 s; a cancel has to end the wait well inside it.
        #expect(try await waitFor(upTo: .seconds(5)) { box.lock.withLock { box.done } })
    }

    // MARK: - Demux, the way a host loads it

    /// Opens a demuxer on `reader` with the hint every host and the engine's own reroutes pass, then
    /// reads `packets` video packets, all on a thread of its own.
    private func demuxVideo(_ reader: IOReader, packets: Int) async throws -> (codec: AVCodecID, dts: [Int64]) {
        final class Result: @unchecked Sendable {
            let lock = NSLock()
            var codec = AV_CODEC_ID_NONE
            var dts: [Int64] = []
            var error: Error?
            var done = false
        }
        let result = Result()
        Thread.detachNewThread {
            let demuxer = Demuxer()
            defer { demuxer.close() }
            do {
                try demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
                let video = demuxer.videoStreamIndex
                let codec = demuxer.withStream(at: video) { $0.pointee.codecpar.pointee.codec_id } ?? AV_CODEC_ID_NONE
                result.lock.withLock { result.codec = codec }
                while result.lock.withLock({ result.dts.count }) < packets, let packet = try demuxer.readPacket() {
                    var owned: UnsafeMutablePointer<AVPacket>? = packet
                    if packet.pointee.stream_index == video {
                        result.lock.withLock { result.dts.append(packet.pointee.dts) }
                    }
                    trackedPacketFree(&owned)
                }
            } catch {
                result.lock.withLock { result.error = error }
            }
            result.lock.withLock { result.done = true }
        }
        try await waitFor { result.lock.withLock { result.done } }
        if let error = result.lock.withLock({ result.error }) { throw error }
        return result.lock.withLock { (result.codec, result.dts) }
    }

    @Test("a live playlist without ENDLIST demuxes as H.264 under an \"mpegts\" hint, and keeps going as it grows",
          .patientPlaylistStall)
    func demuxesAsTheHostLoadsIt() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<6)
        origin.serve("/live/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<3), ended: false))
        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }

        let perSegment = 2 * FragmentedMP4LiveFixture.videoSamplesPerFragment
        let demux = Task { try await demuxVideo(reader, packets: 5 * perSegment) }
        // The open must not wait for the end of a stream that has none: grow it only once the first
        // three segments have been read.
        try await waitFor { origin.requests(to: "/live/seg2.m4s").count == 1 || reader.terminalError != nil }
        origin.serve("/live/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<5), ended: false))
        let (codec, dts) = try await demux.value

        #expect(reader.terminalError == nil)
        #expect(codec == AV_CODEC_ID_H264)
        #expect(dts.count == 5 * perSegment)
        // Decode times follow the segments' tfdt across playlist refreshes: 2 s per fragment, no gap.
        let firstOfEachFragment = stride(from: 0, to: dts.count, by: FragmentedMP4LiveFixture.videoSamplesPerFragment).map { dts[$0] }
        #expect(firstOfEachFragment == (0..<10).map { Int64($0) * Self.ticks })
    }

    @Test("FFmpeg-packaged muxed CMAF (styp, sidx, B-frames, epoch tfdt) demuxes as H.264 and AAC under an \"mpegts\" hint")
    func packagedMuxedCMAF() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        origin.serve("/live/init.mp4", MuxedCMAFLiveFixture.initSection)
        for (k, segment) in MuxedCMAFLiveFixture.segments.enumerated() { origin.serve("/live/seg\(k).m4s", segment) }
        origin.serve("/live/media.m3u8", Data((["#EXTM3U", "#EXT-X-VERSION:7", "#EXT-X-TARGETDURATION:1",
                                                "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-INDEPENDENT-SEGMENTS",
                                                "#EXT-X-MAP:URI=\"init.mp4\""]
                                               + (0..<3).flatMap { ["#EXTINF:1.0,", "seg\($0).m4s"] }
                                               + ["#EXT-X-ENDLIST"]).joined(separator: "\n").utf8))
        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/live/media.m3u8")))
        defer { reader.close() }

        final class Result: @unchecked Sendable {
            let lock = NSLock()
            var video = AV_CODEC_ID_NONE
            var audio = AV_CODEC_ID_NONE
            var counts: [Int32: Int] = [:]
            var firstVideoDTS: Int64?
            var timeBase = AVRational(num: 0, den: 1)
            var done = false
        }
        let result = Result()
        Thread.detachNewThread {
            let demuxer = Demuxer()
            defer { demuxer.close() }
            if (try? demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)) != nil {
                let v = demuxer.videoStreamIndex, a = demuxer.audioStreamIndex
                let video = demuxer.withStream(at: v) { $0.pointee.codecpar.pointee.codec_id } ?? AV_CODEC_ID_NONE
                let audio = demuxer.withStream(at: a) { $0.pointee.codecpar.pointee.codec_id } ?? AV_CODEC_ID_NONE
                let timeBase = demuxer.withStream(at: v) { $0.pointee.time_base } ?? AVRational(num: 0, den: 1)
                var counts: [Int32: Int] = [:]
                var firstVideoDTS: Int64?
                while let packet = try? demuxer.readPacket() {
                    var owned: UnsafeMutablePointer<AVPacket>? = packet
                    let stream = packet.pointee.stream_index == v ? 0 : (packet.pointee.stream_index == a ? 1 : 2)
                    counts[Int32(stream), default: 0] += 1
                    if stream == 0, firstVideoDTS == nil { firstVideoDTS = packet.pointee.dts }
                    trackedPacketFree(&owned)
                }
                result.lock.withLock {
                    result.video = video; result.audio = audio; result.counts = counts
                    result.firstVideoDTS = firstVideoDTS; result.timeBase = timeBase
                }
            }
            result.lock.withLock { result.done = true }
        }
        try await waitFor { result.lock.withLock { result.done } }
        result.lock.withLock {
            #expect(result.video == AV_CODEC_ID_H264)
            #expect(result.audio == AV_CODEC_ID_AAC)
            #expect(result.counts[0] == 75, "three 1 s segments at 25 fps")
            #expect((result.counts[1] ?? 0) > 20)
            let seconds = result.firstVideoDTS.map { Double($0) * Double(result.timeBase.num) / Double(result.timeBase.den) }
            #expect(seconds.map { abs($0 - 1_765_000_000) < 1 } == true, "the epoch timeline comes through as it is")
        }
        #expect(reader.terminalError == nil)
    }

    @Test("a demuxed fMP4 audio rendition gets an fMP4 companion that demuxes as AAC")
    func demuxedAudioRendition() async throws {
        let origin = try #require(RangeFilesOrigin())
        defer { origin.stop() }
        serveVideo(origin, segments: 0..<3, prefix: "/v")
        origin.serve("/v/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<3)))
        origin.serve("/a/init.mp4", FragmentedMP4LiveFixture.initSection(.audio))
        let audio = FragmentedMP4LiveFixture.fragments(.audio)
        for k in 0..<3 { origin.serve("/a/seg\(k).m4s", audio[2 * k] + audio[2 * k + 1]) }
        origin.serve("/a/media.m3u8", Self.playlist(["#EXT-X-MAP:URI=\"init.mp4\""] + Self.segmentLines(0..<3)))
        origin.serve("/master.m3u8", Data([
            "#EXTM3U",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aac\",NAME=\"en\",DEFAULT=YES,URI=\"a/media.m3u8\"",
            "#EXT-X-STREAM-INF:BANDWIDTH=100000,CODECS=\"avc1.42c00a,mp4a.40.2\",AUDIO=\"aac\"",
            "v/media.m3u8",
        ].joined(separator: "\n").utf8))

        let reader = HLSLiveIngestReader(playlistURL: try #require(URL(string: origin.baseURL + "/master.m3u8")))
        defer { reader.close() }
        #expect(reader.resolveSegmentFormatHint() == "mp4")
        let companion = try #require(reader.companionAudioReader as? HLSLiveIngestReader)
        #expect(companion.resolveSegmentFormatHint() == "mp4")

        final class Result: @unchecked Sendable {
            let lock = NSLock()
            var codec = AV_CODEC_ID_NONE
            var packets = 0
            var done = false
        }
        let result = Result()
        Thread.detachNewThread {
            let side = Demuxer()
            defer { side.close() }
            if (try? side.open(reader: companion, formatHint: "mpegts", isLive: true)) != nil {
                let index = side.audioStreamIndex
                let codec = side.withStream(at: index) { $0.pointee.codecpar.pointee.codec_id } ?? AV_CODEC_ID_NONE
                var count = 0
                while let packet = try? side.readPacket() {
                    var owned: UnsafeMutablePointer<AVPacket>? = packet
                    if packet.pointee.stream_index == index { count += 1 }
                    trackedPacketFree(&owned)
                }
                result.lock.withLock { result.codec = codec; result.packets = count }
            }
            result.lock.withLock { result.done = true }
        }
        try await waitFor { result.lock.withLock { result.done } }
        let (codec, packets) = result.lock.withLock { (result.codec, result.packets) }
        #expect(codec == AV_CODEC_ID_AAC)
        // Six 2 s fragments of 8 kHz AAC (1024 samples a frame): every frame of the rendition.
        #expect(packets == Self.audioFrameCount(audio))
        #expect(companion.terminalError == nil)
    }

    /// Sum of the `trun` sample counts of the fragments.
    private static func audioFrameCount(_ fragments: [Data]) -> Int {
        fragments.reduce(0) { total, fragment in
            guard let range = fragment.range(of: Data("trun".utf8)) else { return total }
            let countAt = range.upperBound + 4
            let count = fragment[countAt..<countAt + 4].reduce(0) { $0 << 8 | Int($1) }
            return total + count
        }
    }

    private static func encrypt(_ plaintext: Data, key: Data, iv: Data) -> Data? {
        let capacity = plaintext.count + kCCBlockSizeAES128
        var out = Data(count: capacity)
        var written = 0
        let status = out.withUnsafeMutableBytes { outBuf in
            plaintext.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBuf.baseAddress, kCCKeySizeAES128, ivBuf.baseAddress,
                                inBuf.baseAddress, plaintext.count, outBuf.baseAddress, capacity, &written)
                    }
                }
            }
        }
        guard status == CCCryptorStatus(kCCSuccess) else { return nil }
        return out.prefix(written)
    }
}
