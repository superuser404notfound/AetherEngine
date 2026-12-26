import Testing
import Foundation
import AetherLibavutil
@testable import AetherEngine

/// The lookback ring that lets a recording start behind the live edge (AE#1257).
@Suite("Recording lookback ring", .serialized, .timeLimit(.minutes(3)))
struct RecordingLookbackRingTests {

    /// 25 fps video on a 90 kHz clock (stream 0), a keyframe every 2 s, one 48 kHz audio packet
    /// per frame (stream 1). Every payload starts with the packet's sequence number.
    struct Feed {
        var frame = 0
        var seq: UInt32 = 0
        var videoOffsetTicks: Int64 = 0
        let audio: Bool
        let video: Bool

        init(video: Bool = true, audio: Bool = true) { self.video = video; self.audio = audio }

        mutating func append(seconds: Double, to ring: RecordingLookbackRing, payload: Int = 1000) {
            let frames = Int((seconds * 25).rounded())
            for _ in 0..<frames {
                let t = Double(frame) / 25
                if video {
                    let ticks = Int64(frame) * 3600 + videoOffsetTicks
                    push(ring, stream: 0, ts: ticks, duration: 3600, key: frame % 50 == 0, payload: payload)
                }
                if audio {
                    let ticks = Int64((t * 48_000).rounded())
                    push(ring, stream: 1, ts: ticks, duration: 1920, key: true, payload: 200)
                }
                frame += 1
            }
        }

        private mutating func push(_ ring: RecordingLookbackRing, stream: Int32, ts: Int64,
                                   duration: Int64, key: Bool, payload: Int) {
            var bytes = [UInt8](repeating: 0x47, count: payload)
            withUnsafeBytes(of: seq.bigEndian) { tag in for i in 0..<4 { bytes[i] = tag[i] } }
            seq += 1
            _ = bytes.withUnsafeBytes {
                ring.append(packetBytes: $0, sourceStreamIndex: stream, pts: ts, dts: ts,
                            duration: duration, isKeyframe: key)
            }
        }
    }

    final class LabelLog: @unchecked Sendable {
        private let lock = NSLock()
        private var labels: [String] = []
        func add(_ l: String) { lock.withLock { labels.append(l) } }
        var all: [String] { lock.withLock { labels } }
    }

    static func seq(of packet: LiveRecordingQueue.QueuedPacket) -> UInt32 {
        packet.bytes.prefix(4).reduce(0) { ($0 << 8) | UInt32($1) }
    }

    static func makeRing(lookback: Double = 120, video: Bool = true,
                         staging: Int = 32 << 20, directory: URL? = nil) throws -> RecordingLookbackRing {
        let dir = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("lookback-test-\(UUID().uuidString)", isDirectory: true)
        var timeBases: [Int32: AVRational] = [1: AVRational(num: 1, den: 48_000)]
        if video { timeBases[0] = AVRational(num: 1, den: 90_000) }
        return try RecordingLookbackRing(directory: dir, lookbackSeconds: lookback,
                                         videoStreamIndex: video ? 0 : nil, timeBases: timeBases,
                                         stagingCeilingBytes: staging, chunkBytes: 256 * 1024)
    }

    static func drain(_ cursor: RecordingLookbackCursor) -> [LiveRecordingQueue.QueuedPacket] {
        var out: [LiveRecordingQueue.QueuedPacket] = []
        while let packet = cursor.next() { out.append(packet) }
        return out
    }

    @Test("evicts down to the lookback seconds")
    func evictsToLookbackSeconds() throws {
        let ring = try Self.makeRing(lookback: 20)
        defer { ring.close() }
        var feed = Feed()
        feed.append(seconds: 60, to: ring)
        ring.waitPersisted()
        let earliest = try #require(ring.earliestStartSourceSeconds)
        #expect((38.0...40.0).contains(earliest))
        let newest = try #require(ring.newestSourceSeconds)
        #expect(abs(newest - 59.96) < 0.01)
    }

    @Test("a pin starts at the keyframe at or before the point and runs to the pin boundary")
    func pinStartsAtKeyframeAtOrBefore() throws {
        let ring = try Self.makeRing()
        defer { ring.close() }
        var feed = Feed()
        feed.append(seconds: 30, to: ring)
        let lastSeq = feed.seq - 1
        let cursor = try #require(ring.pin(fromSourceSeconds: 25.5))
        let packets = Self.drain(cursor)
        cursor.release()
        let first = try #require(packets.first)
        #expect(first.sourceStreamIndex == 0)
        #expect(first.isKeyframe)
        #expect(first.pts == 24 * 90_000)
        let seqs = packets.map(Self.seq(of:))
        #expect(seqs == Array(seqs[0]...lastSeq))
    }

    @Test("packets appended after the pin are not in the cursor")
    func packetsAfterPinAreNotInCursor() throws {
        let ring = try Self.makeRing()
        defer { ring.close() }
        var feed = Feed()
        feed.append(seconds: 10, to: ring)
        let boundary = feed.seq
        let cursor = try #require(ring.pin(fromSourceSeconds: 4))
        feed.append(seconds: 0.2, to: ring)
        let seqs = Self.drain(cursor).map(Self.seq(of:))
        cursor.release()
        #expect(seqs.allSatisfy { $0 < boundary })
        #expect(seqs.last == boundary - 1)
    }

    @Test("a point before the earliest keyframe pins nothing")
    func pinBeforeEarliestIsNil() throws {
        let ring = try Self.makeRing(lookback: 10)
        defer { ring.close() }
        var feed = Feed()
        feed.append(seconds: 30, to: ring)
        ring.waitPersisted()
        #expect(ring.pin(fromSourceSeconds: 5) == nil)
    }

    @Test("pinned packets survive eviction")
    func pinnedPacketsSurviveEviction() throws {
        let ring = try Self.makeRing(lookback: 10)
        defer { ring.close() }
        var feed = Feed()
        feed.append(seconds: 20, to: ring)
        ring.waitPersisted()
        let earliest = try #require(ring.earliestStartSourceSeconds)
        let cursor = try #require(ring.pin(fromSourceSeconds: earliest))
        feed.append(seconds: 40, to: ring)
        ring.waitPersisted()
        let first = try #require(cursor.next())
        #expect(first.isKeyframe)
        #expect(Double(first.pts) / 90_000 == earliest)
        cursor.release()
        ring.waitPersisted()
        #expect(ring.pinnedCount == 0)
    }

    @Test("a timestamp that goes back clears the ring")
    func rollbackClears() throws {
        let ring = try Self.makeRing()
        defer { ring.close() }
        var feed = Feed(audio: false)
        feed.append(seconds: 20, to: ring)
        feed.videoOffsetTicks = -25 * 90_000
        feed.append(seconds: 10, to: ring)
        ring.waitPersisted()
        let earliest = try #require(ring.earliestStartSourceSeconds)
        #expect(earliest >= -5.0 && earliest <= -3.0)
    }

    @Test("a timestamp that jumps far ahead clears the ring")
    func forwardJumpClears() throws {
        let ring = try Self.makeRing()
        defer { ring.close() }
        var feed = Feed(audio: false)
        feed.append(seconds: 20, to: ring)
        feed.videoOffsetTicks = 15 * 90_000
        feed.append(seconds: 10, to: ring)
        ring.waitPersisted()
        let earliest = try #require(ring.earliestStartSourceSeconds)
        #expect(earliest >= 35.0)
    }

    @Test("a stalled disk clears the ring instead of growing memory")
    func stagingOverflowClears() throws {
        let ring = try Self.makeRing(staging: 1 << 20)
        defer { ring.close() }
        let hold = DispatchSemaphore(value: 0)
        let held = DispatchSemaphore(value: 0)
        ring.persistHoldForTesting = { held.signal(); hold.wait() }
        var feed = Feed(audio: false)
        feed.append(seconds: 0.04, to: ring)
        // The persist queue must stand in the hook before it is cleared below, or it reads a freed closure.
        held.wait()
        feed.append(seconds: 3, to: ring, payload: 40_000)
        ring.persistHoldForTesting = nil
        hold.signal()
        ring.waitPersisted()
        #expect(ring.clearCount >= 1)
        #expect(ring.stagedBytes == 0)
    }

    // Review finding 2: an evicted packet must let go of its chunk file at once, not at compaction.
    @Test("evicted chunk files leave the disk")
    func evictedChunksLeaveTheDisk() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lookback-evict-\(UUID().uuidString)", isDirectory: true)
        let ring = try RecordingLookbackRing(directory: dir, lookbackSeconds: 10, videoStreamIndex: 0,
                                             timeBases: [0: AVRational(num: 1, den: 90_000)],
                                             chunkBytes: 256 * 1024)
        defer { ring.close() }
        var feed = Feed(audio: false)
        feed.append(seconds: 60, to: ring)                     // ~1.5 MB, 6 chunks; the window holds ~250 KB
        ring.waitPersisted()
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(files.count <= 3)
    }

    // Review finding 3: a chunk file is deleted on the ring's own queue, never on the read loop.
    @Test("chunk files are deleted on the ring's queue")
    func chunkDeletesLeaveTheReadLoop() throws {
        // Only this ring's files: the observer is process-wide, and a ring from another test can release
        // its chunks on its own thread while this one runs (CI, 2026-12-12).
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lookback-test-\(UUID().uuidString)", isDirectory: true)
        let labels = LabelLog()
        RecordingLookbackRing.ChunkFile.deleteObserverForTesting = { url, label in
            if url.path.hasPrefix(dir.path) { labels.add(label) }
        }
        defer { RecordingLookbackRing.ChunkFile.deleteObserverForTesting = nil }
        let ring = try Self.makeRing(lookback: 10, directory: dir)
        defer { ring.close() }
        var feed = Feed(audio: false)
        feed.append(seconds: 30, to: ring)
        ring.waitPersisted()
        feed.append(seconds: 30, to: ring)                     // evicts from the appending thread
        ring.clear(reason: "test")
        ring.waitPersisted()
        #expect(!labels.all.isEmpty)
        #expect(labels.all.allSatisfy { $0 == RecordingLookbackRing.persistQueueLabel })
    }

    // CI, 2026-12-13: the caller still held the released chunks when the queue had already run the
    // drop, so the last release (and the unlink) happened on the appending thread.
    @Test("a release the queue drains before the caller returns still deletes on the queue")
    func releaseDrainedBeforeTheCallerReturns() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("lookback-drain-\(UUID().uuidString)", isDirectory: true)
        let labels = LabelLog()
        RecordingLookbackRing.ChunkFile.deleteObserverForTesting = { url, label in
            if url.path.hasPrefix(dir.path) { labels.add(label) }
        }
        defer { RecordingLookbackRing.ChunkFile.deleteObserverForTesting = nil }
        let ring = try Self.makeRing(lookback: 10, directory: dir)
        defer { ring.close() }
        // A failed chunk write clears from the persist queue itself, where a sync would deadlock.
        ring.releaseScheduledForTesting = { [unowned ring] in
            guard String(cString: __dispatch_queue_get_label(nil)) != RecordingLookbackRing.persistQueueLabel
            else { return }
            ring.waitPersisted()
        }
        var feed = Feed(audio: false)
        feed.append(seconds: 30, to: ring)
        ring.waitPersisted()
        ring.clear(reason: "test")
        ring.releaseScheduledForTesting = nil
        ring.waitPersisted()
        #expect(!labels.all.isEmpty)
        #expect(labels.all.allSatisfy { $0 == RecordingLookbackRing.persistQueueLabel })
    }

    // Code review: audio sent ahead of the video ended the scan before a keyframe at `from`.
    @Test("audio sent ahead of the picture does not hide a keyframe from the pin")
    func pinLooksPastAudioThatLeads() throws {
        let ring = try Self.makeRing()
        defer { ring.close() }
        let tb90 = Int64(90_000)
        func push(_ stream: Int32, _ ts: Int64, key: Bool) {
            _ = [UInt8](repeating: 1, count: 100).withUnsafeBytes {
                ring.append(packetBytes: $0, sourceStreamIndex: stream, pts: ts, dts: ts, duration: 0, isKeyframe: key)
            }
        }
        // Audio for 10.5 s arrives before the keyframe at 10.0 s.
        push(1, 48_000 * 10 + 24_000, key: true)
        push(0, 10 * tb90, key: true)
        push(0, 10 * tb90 + 3600, key: false)
        let cursor = try #require(ring.pin(fromSourceSeconds: 10.2))
        cursor.release()
        #expect(cursor.firstSeq == 1)
    }

    // Code review: a packet the staging ceiling refused took no sequence number, so a replay could
    // not see the gap it left.
    @Test("a packet the ring refused still uses up its sequence number")
    func refusedPacketLeavesAVisibleGap() throws {
        let ring = try Self.makeRing(staging: 4096)
        defer { ring.close() }
        let hold = DispatchSemaphore(value: 0)
        let held = DispatchSemaphore(value: 0)
        ring.persistHoldForTesting = { held.signal(); hold.wait() }
        func push(_ n: Int64) -> UInt64? {
            [UInt8](repeating: 1, count: 3000).withUnsafeBytes {
                ring.append(packetBytes: $0, sourceStreamIndex: 0, pts: n * 3600, dts: n * 3600,
                            duration: 3600, isKeyframe: true)
            }
        }
        let first = try #require(push(0))
        held.wait()
        #expect(push(1) == nil)                                 // over the staging ceiling
        ring.persistHoldForTesting = nil
        hold.signal()
        ring.waitPersisted()
        #expect(push(2) == first + 2)
    }

    @Test("a cursor knows the span it covers, audio-only too")
    func cursorSpan() throws {
        let ring = try Self.makeRing(video: false)
        defer { ring.close() }
        var feed = Feed(video: false)
        feed.append(seconds: 20, to: ring)
        let cursor = try #require(ring.pin(fromSourceSeconds: 12.0))
        cursor.release()
        #expect(abs(cursor.spanSeconds - 8.0) < 0.001)
    }

    @Test("an audio-only ring starts at any packet")
    func audioOnlyRingStartsAnywhere() throws {
        let ring = try Self.makeRing(video: false)
        defer { ring.close() }
        var feed = Feed(video: false)
        feed.append(seconds: 20, to: ring)
        let cursor = try #require(ring.pin(fromSourceSeconds: 12.01))
        let first = try #require(cursor.next())
        cursor.release()
        #expect(first.sourceStreamIndex == 1)
        #expect(first.pts == 12 * 48_000)
    }
}
