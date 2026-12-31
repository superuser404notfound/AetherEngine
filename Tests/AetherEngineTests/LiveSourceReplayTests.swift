import Foundation
import CryptoKit
import AVFoundation
import VideoToolbox
import Testing
import AetherLibavutil
import AetherLibavcodec
@testable import AetherEngine

@Suite("Live source replay", .serialized, .timeLimit(.minutes(3)))
struct LiveSourceReplayTests {
    private final class Reader: IOReader, @unchecked Sendable {
        private let bytes: Data
        private let failAtEnd: Bool
        private let lock = NSLock()
        private var position = 0
        init(_ bytes: Data, failAtEnd: Bool = false) {
            self.bytes = bytes
            self.failAtEnd = failAtEnd
        }
        var consumedBytes: Int { lock.withLock { position } }
        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            guard let buffer, size > 0 else { return -1 }
            return lock.withLock {
                let count = min(Int(size), bytes.count - position)
                guard count > 0 else { return failAtEnd ? -1 : 0 }
                bytes.withUnsafeBytes { _ = memcpy(buffer, $0.baseAddress! + position, count) }
                position += count
                return Int32(count)
            }
        }
        func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
        func close() {}
        var discImageProbeEnabled: Bool { false }
    }

    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var exit: HLSSegmentProducer.PumpExitReason?
        private var rebases = 0
        func finish(_ reason: HLSSegmentProducer.PumpExitReason) { lock.withLock { exit = reason } }
        func rebase() { lock.withLock { rebases += 1 } }
        var reason: HLSSegmentProducer.PumpExitReason? { lock.withLock { exit } }
        var rebaseCount: Int { lock.withLock { rebases } }
    }

    /// Split on TS packets carrying a video access-unit delimiter, retaining the original
    /// compressed frames and source timestamps. Changing an AUD leaves the picture intact.
    private func fixture(data: Data = TinyTransportStreamFixture.data,
                         divergenceFrame: Int = 5,
                         divergenceFrames: Int = 1,
                         headFrames: Int = 8,
                         replayStartFrame: Int = 0) throws -> (head: Data, tail: Data,
                                                              replay: Data, diverged: Data) {
        let aud = Data([0, 0, 0, 1, 9])
        var offsets: [Int] = []
        var position = 0
        while let range = data.range(of: aud, in: position..<data.count) {
            offsets.append(range.lowerBound)
            position = range.upperBound
        }
        #expect(offsets.count > headFrames)
        let seam = try #require(offsets.dropFirst(headFrames).first) / 188 * 188
        let head = Data(data[..<seam])
        let replayStart = replayStartFrame == 0 ? 0 : offsets[replayStartFrame] / 188 * 188
        let replay = Data(head[replayStart...])
        var diverged = replay
        for offset in offsets.dropFirst(divergenceFrame).prefix(divergenceFrames) {
            let changedAUD = offset + 5 - replayStart
            if changedAUD >= 0 && changedAUD < diverged.count { diverged[changedAUD] = 0xD0 }
        }
        return (head, Data(data[seam...]), replay, diverged)
    }

    @discardableResult
    private func run(_ bytes: Data, expected: String, expectedRebases: Int,
                     failAtEnd: Bool = false, mustLeaveUnreadBytes: Bool = false,
                     retainedCache: SegmentCache? = nil,
                     predecessor: HLSSegmentProducer? = nil,
                     bridgedAudio: Bool = false) async throws -> HLSSegmentProducer {
        let outcome = try await drive(bytes, failAtEnd: failAtEnd, mustLeaveUnreadBytes: mustLeaveUnreadBytes,
                                      retainedCache: retainedCache, predecessor: predecessor,
                                      bridgedAudio: bridgedAudio)
        #expect(outcome.reason == expected)
        #expect(outcome.rebases == expectedRebases,
                "confirmed old media must never enter the discontinuity/mux path")
        return outcome.producer
    }

    /// One producer run over `bytes` as a live source, to its end, without a verdict on the outcome.
    private func drive(_ bytes: Data, failAtEnd: Bool = false, mustLeaveUnreadBytes: Bool = false,
                       retainedCache: SegmentCache? = nil,
                       predecessor: HLSSegmentProducer? = nil,
                       bridgedAudio: Bool = false) async throws
        -> (producer: HLSSegmentProducer, reason: String?, rebases: Int) {
        let demuxer = Demuxer()
        let reader = Reader(bytes, failAtEnd: failAtEnd)
        try demuxer.open(reader: reader, formatHint: "mpegts")
        let index = demuxer.videoStreamIndex
        let stream = try #require(demuxer.stream(at: index))
        var audio: HLSSegmentProducer.AudioConfig?
        var bridge: AudioBridge?
        defer { bridge?.close() }
        if bridgedAudio {
            // The route of audio that fMP4 cannot carry as it is (MP2, HE-AAC in ADTS, ...).
            let stream = try #require(demuxer.stream(at: demuxer.audioStreamIndex))
            let made = try AudioBridge(srcCodecpar: stream.pointee.codecpar,
                                       srcTimeBase: stream.pointee.time_base, mode: .surroundCompat)
            bridge = made
            audio = .init(codecpar: UnsafePointer(try #require(made.encoderCodecpar)),
                          timeBase: made.encoderTimeBase,
                          sourceStreamIndex: demuxer.audioStreamIndex,
                          inputTimeBase: made.encoderTimeBase,
                          sourceTimeBase: stream.pointee.time_base,
                          bridge: made)
        } else if let stream = demuxer.stream(at: demuxer.audioStreamIndex) {
            audio = .init(codecpar: UnsafePointer(stream.pointee.codecpar),
                          timeBase: stream.pointee.time_base,
                          sourceStreamIndex: demuxer.audioStreamIndex,
                          inputTimeBase: stream.pointee.time_base,
                          sourceTimeBase: stream.pointee.time_base,
                          bridge: nil, stripAacAdts: true)
        }
        let cache = retainedCache ?? SegmentCache(forwardWindow: 32, backwardWindow: 32)
        let baseIndex = predecessor == nil ? 0 : cache.count
        let producer = HLSSegmentProducer(
            demuxer: demuxer, videoStreamIndex: index,
            video: .init(codecpar: UnsafePointer(stream.pointee.codecpar),
                         timeBase: stream.pointee.time_base, codecTagOverride: "avc1"),
            audio: audio, cache: cache, baseIndex: baseIndex, targetSegmentDurationSeconds: 1,
            videoFallbackDurationPts: 45_000, desiredFirstVideoTfdtPts: Int64(baseIndex) * 90_000,
            segmentBoundaries: [], isLive: true, bufferAheadSegments: 32)
        producer.bridgedReplayNeedsReconnect = false
        if let predecessor { producer.continueLiveReplayHistory(from: predecessor) }
        let result = Result()
        defer {
            producer.stop()
            // Cancellation may leave the pump unwinding; its demuxer/cache must stay alive.
            if result.reason != nil, retainedCache == nil { cache.close() }
        }
        producer.onPumpFinished = { result.finish($0) }
        producer.onLiveTimelineRebase = { _, _ in result.rebase() }
        producer.onLiveSegmentFinalized = { _, _, _, _ in }
        producer.start()
        try await waitFor { result.reason != nil }
        #expect(cache.count > 0, "the already-produced good media remains available")
        if mustLeaveUnreadBytes {
            #expect(reader.consumedBytes < bytes.count, "the packet bound fires before source EOF")
        }
        return (producer, result.reason?.description, result.rebaseCount)
    }

    /// A bridged session reads the same source packets as a stream-copy session, so whatever the
    /// returning bytes are, it must end the same way and mux the same pictures.
    private func expectBridgedAudioFollowsStreamCopy(_ bytes: Data, failAtEnd: Bool = false,
                                                     _ comment: Comment) async throws {
        let copy = try await drive(bytes, failAtEnd: failAtEnd)
        let bridged = try await drive(bytes, failAtEnd: failAtEnd, bridgedAudio: true)
        #expect(bridged.reason == copy.reason, comment)
        #expect(bridged.rebases == copy.rebases, comment)
        #expect(bridged.producer.packetsWrittenCount == copy.producer.packetsWrittenCount, comment)
    }

    private final class AdmissionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var held = false
        private var sawHold = false
        private var reads = 0
        private var ended = false
        private var stopped = false
        func noteRead() { lock.withLock { reads += 1; if reads == 1 { held = true } } }
        func mayRead() -> Bool { lock.withLock { if held { sawHold = true }; return !held } }
        func release() { lock.withLock { held = false } }
        func stop() { lock.withLock { stopped = true; held = false } }
        func finish() { lock.withLock { ended = true } }
        var blocked: Bool { lock.withLock { sawHold } }
        var done: Bool { lock.withLock { ended } }
        var shouldStop: Bool { lock.withLock { stopped } }
    }

    @Test("software acquisition cannot evict a cursor while its recovery transition is held")
    func readerHonoursDVRRecoveryHold() async throws {
        let demuxer = Demuxer()
        try demuxer.open(reader: Reader(TinyTransportStreamFixture.data), formatHint: "mpegts")
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ring = try PacketRingBuffer(windowSeconds: 2, scratch: directory)
        let condition = NSCondition()
        let gate = AdmissionGate()
        defer { gate.stop(); condition.withLock { condition.broadcast() } }
        Thread.detachNewThread {
            defer { demuxer.close(); gate.finish() }
            SoftwarePlaybackHost.runLiveReaderLoop(demuxer: demuxer,
                videoStreamIndex: video, audioStreamIndex: -1, condition: condition, ring: ring,
                videoTimeBaseSeconds: Double(tb.num) / Double(tb.den), audioTimeBaseSeconds: 0,
                noteEdge: { _ in gate.noteRead() }, readerMayAdvance: { gate.mayRead() },
                stopRequested: { gate.shouldStop }, onError: { _ in gate.stop() },
                onSourceEnded: {})
        }
        try await waitFor { gate.blocked || gate.done }
        #expect(gate.blocked)
        #expect(ring.seqBounds.first == 0)
        #expect(ring.seqBounds.end == 1)
        gate.release(); condition.withLock { condition.broadcast() }
        try await waitFor { gate.done }
        #expect(ring.seqBounds.end > 1)
        ring.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private final class HoldRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _heldCount = 0
        private var _cursor = 0
        private var _stopped = false
        private var _done = false
        var heldCount: Int { lock.withLock { _heldCount } }
        var cursor: Int { get { lock.withLock { _cursor } } set { lock.withLock { _cursor = newValue } } }
        var shouldStop: Bool { lock.withLock { _stopped } }
        var done: Bool { lock.withLock { _done } }
        func noteHeld() { lock.withLock { _heldCount += 1 } }
        func stop() { lock.withLock { _stopped = true } }
        func finish() { lock.withLock { _done = true } }
    }

    @Test("continuous reader holds before evicting the active cursor and resumes when it advances")
    func readerHoldsBeforeEvictingCursorAndResumes() async throws {
        let reader = MonotonicLoopingLiveReader(TinyTransportStreamFixture.data, stepSeconds: 8)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ring = try PacketRingBuffer(windowSeconds: 4, scratch: directory, byteBudget: 64 << 20)
        let condition = NSCondition()
        let state = HoldRecorder()
        defer {
            state.stop()
            reader.close()
            condition.withLock { condition.broadcast() }
            ring.close()
            try? FileManager.default.removeItem(at: directory)
        }
        Thread.detachNewThread {
            defer { demuxer.close(); state.finish() }
            SoftwarePlaybackHost.runLiveReaderLoop(
                demuxer: demuxer,
                videoStreamIndex: video, audioStreamIndex: -1,
                condition: condition, ring: ring,
                videoTimeBaseSeconds: Double(tb.num) / Double(tb.den), audioTimeBaseSeconds: 0,
                noteEdge: { _ in },
                noteReaderHeld: { state.noteHeld() },
                shouldHoldForBuffer: { ring.isNearEviction(cursorSeq: state.cursor) },
                stopRequested: { state.shouldStop },
                onError: { _ in state.stop() },
                onSourceEnded: { state.stop() }
            )
        }
        try await waitFor { state.heldCount > 0 }
        let heldEnd = ring.seqBounds.end
        #expect(ring.seqBounds.first <= state.cursor)
        // Ring stops growing while held.
        let advanced = try await waitFor(upTo: .milliseconds(120)) { ring.seqBounds.end > heldEnd }
        #expect(!advanced)
        #expect(ring.seqBounds.end == heldEnd)
        #expect(ring.seqBounds.first <= state.cursor)

        // Advancing the cursor opens headroom and reading resumes.
        state.cursor = max(0, heldEnd - 1)
        condition.withLock { condition.broadcast() }
        try await waitFor { ring.seqBounds.end > heldEnd }
        #expect(ring.seqBounds.first <= state.cursor)

        // Stopping ends the hold cleanly.
        state.stop()
        condition.withLock { condition.broadcast() }
        try await waitFor { state.done }
    }

    private final class AdmissionAndHeadroomGate: @unchecked Sendable {
        private let lock = NSLock()
        private var _admitted = false
        private var _holdForBuffer = false
        private var _admissionChecks = 0
        private var _holdChecks = 0
        private var _heldCount = 0
        private var _stopped = false
        private var _done = false

        var admissionChecks: Int { lock.withLock { _admissionChecks } }
        var holdChecks: Int { lock.withLock { _holdChecks } }
        var heldCount: Int { lock.withLock { _heldCount } }
        var shouldStop: Bool { lock.withLock { _stopped } }
        var done: Bool { lock.withLock { _done } }

        func mayAdvance() -> Bool {
            lock.withLock {
                _admissionChecks += 1
                // Admit the initial pre-read check so packet #1 is read and reaches the post-read
                // wait before `ring.append`, then hold admission until the test settles the seek.
                if _admissionChecks == 1 { return true }
                return _admitted
            }
        }

        func shouldHold() -> Bool {
            lock.withLock {
                if _holdForBuffer { _holdChecks += 1 }
                return _holdForBuffer
            }
        }

        /// Atomically mirrors `seekLiveDVR` settling: admission opens (`seekWindowOpen = false`)
        /// at the same time playback resumes (`isPlaying = true`), engaging buffer headroom hold.
        func openAdmissionAndEngageHeadroomHold() {
            lock.withLock {
                _admitted = true
                _holdForBuffer = true
            }
        }

        func releaseHeadroomHold() { lock.withLock { _holdForBuffer = false } }
        func noteHeld() { lock.withLock { _heldCount += 1 } }
        func stop() { lock.withLock { _stopped = true } }
        func finish() { lock.withLock { _done = true } }
    }

    @Test("reader re-checks buffer headroom when admission clears instead of appending through a seek settle")
    func readerReChecksHeadroomWhenAdmissionClearsWithoutAppending() async throws {
        let reader = MonotonicLoopingLiveReader(TinyTransportStreamFixture.data, stepSeconds: 8)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ring = try PacketRingBuffer(windowSeconds: 30, scratch: directory, byteBudget: 64 << 20)
        let condition = NSCondition()
        let gate = AdmissionAndHeadroomGate()
        defer {
            gate.stop()
            reader.close()
            condition.withLock { condition.broadcast() }
            ring.close()
            try? FileManager.default.removeItem(at: directory)
        }
        Thread.detachNewThread {
            defer { demuxer.close(); gate.finish() }
            SoftwarePlaybackHost.runLiveReaderLoop(
                demuxer: demuxer,
                videoStreamIndex: video, audioStreamIndex: -1,
                condition: condition, ring: ring,
                videoTimeBaseSeconds: Double(tb.num) / Double(tb.den), audioTimeBaseSeconds: 0,
                noteEdge: { _ in },
                noteReaderHeld: { gate.noteHeld() },
                readerMayAdvance: { gate.mayAdvance() },
                shouldHoldForBuffer: { gate.shouldHold() },
                stopRequested: { gate.shouldStop },
                onError: { _ in gate.stop() },
                onSourceEnded: { gate.stop() }
            )
        }
        // Wait until packet #1 is in hand and parked on the post-read admission gate (headroom hold off).
        try await waitFor { gate.admissionChecks >= 2 || gate.done }
        #expect(ring.seqBounds.end == 0)

        // Admission opens and buffer headroom engages together (as when seekLiveDVR finishes).
        gate.openAdmissionAndEngageHeadroomHold()
        condition.withLock { condition.broadcast() }
        try await waitFor { gate.holdChecks >= 1 || ring.seqBounds.end > 0 || gate.done }
        #expect(gate.holdChecks >= 1)
        #expect(ring.seqBounds.end == 0)

        // Once headroom clears, reading proceeds normally.
        gate.releaseHeadroomHold()
        condition.withLock { condition.broadcast() }
        try await waitFor { ring.seqBounds.end > 0 || gate.done }
        #expect(ring.seqBounds.end > 0)

        gate.stop()
        condition.withLock { condition.broadcast() }
        try await waitFor { gate.done }
    }

    /// Repeats an MPEG-TS clip with monotonically advancing PES timestamps so `LiveReplayPacketReader`
    /// treats each loop as new forward broadcast media (simulating a multi-minute recording in progress).
    private static func shiftedTransportStream(_ base: Data, offsetTicks: Int64) -> Data {
        guard offsetTicks != 0 else { return base }
        var out = base
        let mask: Int64 = (1 << 33) - 1
        func readStamp(at i: Int) -> Int64 {
            let b0 = Int64(out[i])
            let b1 = Int64(out[i + 1])
            let b2 = Int64(out[i + 2])
            let b3 = Int64(out[i + 3])
            let b4 = Int64(out[i + 4])
            return ((b0 & 0x0E) << 29) | (b1 << 22) | ((b2 & 0xFE) << 14) | (b3 << 7) | (b4 >> 1)
        }
        func writeStamp(_ value: Int64, marker: UInt8, at i: Int) {
            let v = value & mask
            out[i] = marker | UInt8((v >> 29) & 0x0E) | 0x01
            out[i + 1] = UInt8((v >> 22) & 0xFF)
            out[i + 2] = UInt8((v >> 14) & 0xFE) | 0x01
            out[i + 3] = UInt8((v >> 7) & 0xFF)
            out[i + 4] = UInt8((v << 1) & 0xFE) | 0x01
        }
        var pkt = 0
        while pkt + 188 <= out.count {
            defer { pkt += 188 }
            guard out[pkt] == 0x47, (out[pkt + 1] & 0x40) != 0 else { continue } // PUSI set
            let afc = (out[pkt + 3] >> 4) & 0x03
            guard afc == 1 || afc == 3 else { continue }
            var off = pkt + 4
            if afc == 3 {
                let len = Int(out[off])
                off += 1 + len
            }
            guard off + 14 <= pkt + 188,
                  out[off] == 0, out[off + 1] == 0, out[off + 2] == 1 else { continue }
            let streamID = out[off + 3]
            guard streamID >= 0xC0 && streamID <= 0xEF else { continue }
            let flags = out[off + 7]
            let ptsDts = (flags >> 6) & 0x03
            let hdrStart = off + 9
            if ptsDts == 2, hdrStart + 5 <= pkt + 188 {
                let pts = (readStamp(at: hdrStart) + offsetTicks) & mask
                writeStamp(pts, marker: 0x20, at: hdrStart)
            } else if ptsDts == 3, hdrStart + 10 <= pkt + 188 {
                let pts = (readStamp(at: hdrStart) + offsetTicks) & mask
                let dts = (readStamp(at: hdrStart + 5) + offsetTicks) & mask
                writeStamp(pts, marker: 0x30, at: hdrStart)
                writeStamp(dts, marker: 0x10, at: hdrStart + 5)
            }
        }
        return out
    }

    private final class MonotonicLoopingLiveReader: IOReader, @unchecked Sendable {
        private let base: Data
        private let stepTicks: Int64
        private let lock = NSLock()
        private var current: Data
        private var loopIndex: Int64 = 0
        private var position = 0
        private var closed = false
        init(_ base: Data, stepSeconds: Double) {
            self.base = base
            self.stepTicks = Int64(stepSeconds * 90_000)
            self.current = base
        }
        var discImageProbeEnabled: Bool { false }
        func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
            guard let buffer, size > 0 else { return -1 }
            return lock.withLock {
                guard !closed, !current.isEmpty else { return 0 }
                let n = min(Int(size), current.count - position)
                current.withUnsafeBytes { raw in
                    _ = memcpy(buffer, raw.baseAddress! + position, n)
                }
                position += n
                if position >= current.count {
                    position = 0
                    loopIndex += 1
                    current = LiveSourceReplayTests.shiftedTransportStream(base, offsetTicks: loopIndex * stepTicks)
                }
                return Int32(n)
            }
        }
        func seek(offset: Int64, whence: Int32) -> Int64 { -1 }
        func close() { lock.withLock { closed = true } }
        func cancel() { close() }
    }

    @Test("continuous reader does not hold a large DVR ring past sixty seconds")
    func readerDoesNotHoldLargeDVRRingPastSixtySeconds() async throws {
        // TinyTransportStreamFixture is 8 s; looping with +8 s PTS steps delivers > 75 s of genuinely
        // new forward media at link speed.
        let reader = MonotonicLoopingLiveReader(TinyTransportStreamFixture.data, stepSeconds: 8)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ring = try PacketRingBuffer(windowSeconds: 4 * 3600, scratch: directory, byteBudget: 64 << 20)
        let condition = NSCondition()
        let state = HoldRecorder()
        defer {
            state.stop()
            reader.close()
            condition.withLock { condition.broadcast() }
            ring.close()
            try? FileManager.default.removeItem(at: directory)
        }
        Thread.detachNewThread {
            defer { demuxer.close(); state.finish() }
            SoftwarePlaybackHost.runLiveReaderLoop(
                demuxer: demuxer,
                videoStreamIndex: video, audioStreamIndex: -1,
                condition: condition, ring: ring,
                videoTimeBaseSeconds: Double(tb.num) / Double(tb.den), audioTimeBaseSeconds: 0,
                noteEdge: { _ in },
                noteReaderHeld: { state.noteHeld() },
                shouldHoldForBuffer: { ring.isNearEviction(cursorSeq: state.cursor) },
                stopRequested: { state.shouldStop },
                onError: { _ in state.stop() },
                onSourceEnded: { state.stop() }
            )
        }
        // Wait until > 75 s of video has landed in the ring ahead of cursor 0.
        let hasDepth: @Sendable () -> Bool = {
            let bounds = ring.seqBounds
            guard bounds.end > bounds.first,
                  let startPts = ring.pts(atSeq: bounds.first),
                  let endPts = ring.pts(atSeq: bounds.end - 1) else { return false }
            return endPts - startPts >= 75
        }
        try await waitFor { hasDepth() || state.done }
        #expect(hasDepth())
        #expect(state.heldCount == 0)
        state.stop()
        condition.withLock { condition.broadcast() }
        try await waitFor { state.done }
    }

    @Test("continuous reader holds a byte-capped ring before evicting the active cursor")
    func readerHoldsByteCappedRingBeforeEvictingCursor() async throws {
        let clip = try LongGOPTransportStreamFixture.data()
        let reader = MonotonicLoopingLiveReader(clip, stepSeconds: 32)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Huge time window (4 h), tight byte cap (32 KiB) so byte eviction hits long before time.
        let ring = try PacketRingBuffer(windowSeconds: 4 * 3600, scratch: directory, byteBudget: 32 << 10,
                                        chunkTargetBytes: 4 << 10)
        let condition = NSCondition()
        let state = HoldRecorder()
        defer {
            state.stop()
            reader.close()
            condition.withLock { condition.broadcast() }
            ring.close()
            try? FileManager.default.removeItem(at: directory)
        }
        Thread.detachNewThread {
            defer { demuxer.close(); state.finish() }
            SoftwarePlaybackHost.runLiveReaderLoop(
                demuxer: demuxer,
                videoStreamIndex: video, audioStreamIndex: -1,
                condition: condition, ring: ring,
                videoTimeBaseSeconds: Double(tb.num) / Double(tb.den), audioTimeBaseSeconds: 0,
                noteEdge: { _ in },
                noteReaderHeld: { state.noteHeld() },
                shouldHoldForBuffer: { ring.isNearEviction(cursorSeq: state.cursor) },
                stopRequested: { state.shouldStop },
                onError: { _ in state.stop() },
                onSourceEnded: { state.stop() }
            )
        }
        try await waitFor { state.heldCount > 0 || state.done }
        #expect(state.heldCount > 0)
        #expect(ring.seqBounds.first <= state.cursor)
        state.stop()
        condition.withLock { condition.broadcast() }
        try await waitFor { state.done }
    }

    private final class BroadcastWaitProbe: @unchecked Sendable {
        private let lock = NSLock()
        private var _parked = false
        private var _woke = false
        var parked: Bool { lock.withLock { _parked } }
        var woke: Bool { lock.withLock { _woke } }
        func markParked() { lock.withLock { _parked = true } }
        func markWoke() { lock.withLock { _woke = true } }
    }

    @Test("reader does not hold during backgroundAudioOnly and advances freely past the cursor")
    @MainActor
    func readerDoesNotHoldDuringBackgroundAudioOnly() async throws {
        let reader = MonotonicLoopingLiveReader(TinyTransportStreamFixture.data, stepSeconds: 8)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ring = try PacketRingBuffer(windowSeconds: 4, scratch: directory, byteBudget: 64 << 20)
        let host = SoftwarePlaybackHost()
        host.isPlaying = true
        host.markLiveJoinCompletedForTesting()
        host.armClockForTesting()
        host.enterBackgroundAudioOnly()
        let condition = host.ringConditionForTesting
        let state = HoldRecorder()
        defer {
            state.stop()
            host.stop()
            condition.withLock { condition.broadcast() }
            reader.close()
            ring.close()
            try? FileManager.default.removeItem(at: directory)
        }
        Thread.detachNewThread {
            defer { demuxer.close(); state.finish() }
            SoftwarePlaybackHost.runLiveReaderLoop(
                demuxer: demuxer,
                videoStreamIndex: video, audioStreamIndex: -1,
                condition: condition, ring: ring,
                videoTimeBaseSeconds: Double(tb.num) / Double(tb.den), audioTimeBaseSeconds: 0,
                noteEdge: { _ in },
                noteReaderHeld: { state.noteHeld() },
                shouldHoldForBuffer: { host.isRingAtBufferHeadroom(ring) },
                stopRequested: { host.stopRequested || state.shouldStop },
                onError: { _ in state.stop() },
                onSourceEnded: { state.stop() }
            )
        }
        try await waitFor { ring.seqBounds.first > 0 || state.heldCount > 0 || state.done }
        #expect(ring.seqBounds.first > 0)
        #expect(state.heldCount == 0)
        host.stopRequested = true
        try await waitFor { state.done }
    }

    @Test("entering backgroundAudioOnly wakes an already-held reader promptly")
    @MainActor
    func enteringBackgroundAudioOnlyWakesHeldReaderPromptly() async throws {
        let reader = MonotonicLoopingLiveReader(TinyTransportStreamFixture.data, stepSeconds: 8)
        let demuxer = Demuxer()
        try demuxer.open(reader: reader, formatHint: "mpegts", isLive: true)
        let video = demuxer.videoStreamIndex
        let tb = try #require(demuxer.stream(at: video)).pointee.time_base
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let ring = try PacketRingBuffer(windowSeconds: 4, scratch: directory, byteBudget: 64 << 20)
        let host = SoftwarePlaybackHost()
        host.isPlaying = true
        host.markLiveJoinCompletedForTesting()
        host.armClockForTesting()
        let condition = host.ringConditionForTesting
        let state = HoldRecorder()
        let broadcastProbe = BroadcastWaitProbe()
        defer {
            state.stop()
            host.stop()
            condition.withLock { condition.broadcast() }
            reader.close()
            ring.close()
            try? FileManager.default.removeItem(at: directory)
        }
        Thread.detachNewThread {
            defer { demuxer.close(); state.finish() }
            SoftwarePlaybackHost.runLiveReaderLoop(
                demuxer: demuxer,
                videoStreamIndex: video, audioStreamIndex: -1,
                condition: condition, ring: ring,
                videoTimeBaseSeconds: Double(tb.num) / Double(tb.den), audioTimeBaseSeconds: 0,
                noteEdge: { _ in },
                noteReaderHeld: { state.noteHeld() },
                shouldHoldForBuffer: { host.isRingAtBufferHeadroom(ring) },
                stopRequested: { host.stopRequested || state.shouldStop },
                onError: { _ in state.stop() },
                onSourceEnded: { state.stop() }
            )
        }
        try await waitFor { state.heldCount > 0 || state.done }
        #expect(state.heldCount > 0)
        let heldEnd = ring.seqBounds.end
        #expect(ring.seqBounds.first == 0)

        // Park a detached waiter on an unbounded condition.wait() so this test proves the
        // setter's own transport.broadcast() wakes waiters (not masked by 50 ms reader polling).
        Thread.detachNewThread {
            condition.lock()
            broadcastProbe.markParked()
            while !host.backgroundAudioOnly && !state.shouldStop {
                condition.wait()
            }
            broadcastProbe.markWoke()
            condition.unlock()
        }
        try await waitFor { broadcastProbe.parked }
        // Acquiring `condition` here proves the waiter has already entered `condition.wait()`,
        // which atomically releases the lock.
        condition.withLock {}

        host.enterBackgroundAudioOnly()
        try await waitFor { broadcastProbe.woke }
        #expect(broadcastProbe.woke)
        try await waitFor { (ring.seqBounds.end > heldEnd && ring.seqBounds.first > 0) || state.done }
        #expect(ring.seqBounds.end > heldEnd)
        #expect(ring.seqBounds.first > 0)

        state.stop()
        host.stopRequested = true
        condition.withLock { condition.broadcast() }
        try await waitFor { state.done }
    }

    @Test("software admission removes real H264/AAC replay before the DVR timeline")
    func softwarePacketAdmission() throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        func signatures(_ bytes: Data) throws -> [LivePacketReplayGuard.Signature] {
            let demuxer = Demuxer()
            try demuxer.open(reader: Reader(bytes), formatHint: "mpegts", isLive: true)
            defer { demuxer.close() }
            let video = demuxer.videoStreamIndex
            let audio = demuxer.audioStreamIndex
            let vt = try #require(demuxer.stream(at: video)).pointee.time_base
            let at = try #require(demuxer.stream(at: audio)).pointee.time_base
            let filter = LiveReplayPacketReader(videoIndex: video, audioIndex: audio,
                videoTimeBase: Double(vt.num) / Double(vt.den), audioTimeBase: Double(at.num) / Double(at.den))
            var result: [LivePacketReplayGuard.Signature] = []
            while let packet = try filter.read(from: { try demuxer.readPacket() }) {
                defer { var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned) }
                guard packet.pointee.stream_index == video || packet.pointee.stream_index == audio,
                      let data = packet.pointee.data, packet.pointee.size > 0 else { continue }
                result.append(.init(stream: packet.pointee.stream_index == video ? .video : .audio,
                    dts: packet.pointee.dts, pts: packet.pointee.pts,
                    payload: UnsafeRawBufferPointer(start: data, count: Int(packet.pointee.size))))
            }
            return result
        }
        let baseline = try signatures(clip.head + clip.tail)
        let recovered = try signatures(clip.head + clip.replay + clip.tail)
        // TS/PES interleaving can change at the seam; each decoder must still receive
        // exactly its original compressed packets, in original per-track order.
        for track in [LivePacketReplayGuard.Stream.video, .audio] {
            #expect(recovered.filter { $0.stream == track } == baseline.filter { $0.stream == track })
        }
    }

    @Test("fresh producers keep cached replay history through repeated source recoveries")
    func freshProducerDoesNotAppendCachedPicturesAgain() async throws {
        let clip = try fixture()
        let cache = SegmentCache(forwardWindow: 32, backwardWindow: 32)
        defer { cache.close() }
        let first = try await run(clip.head + clip.diverged, expected: "sourceReplay", expectedRebases: 0,
                                  retainedCache: cache)
        let retainedSegments = cache.count
        let second = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0,
                                   retainedCache: cache, predecessor: first)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(first.packetsWrittenCount + second.packetsWrittenCount == control.packetsWrittenCount,
                "every picture is admitted once, including intact tail packets held before source loss")
        #expect(cache.count > retainedSegments)
        let beforeThird = cache.count
        let third = try await run(clip.head + clip.tail, expected: "sourceReplay", expectedRebases: 0,
                                  retainedCache: cache, predecessor: second)
        #expect(third.packetsWrittenCount == 0,
                "a third fresh connection repeating the entire cached broadcast produces nothing")
        #expect(cache.count == beforeThird, "previous DVR media is retained through repeated source loss")
    }

    @Test("exact overlap continues without rebasing the output")
    func exactOverlap() async throws {
        let clip = try fixture()
        try await run(clip.head + clip.head + clip.tail, expected: "eof", expectedRebases: 0)
    }

    @Test("a damaged packet inside verified overlap does not replay or restart the source")
    func divergentOverlapDoesNotReplayItsPrefix() async throws {
        let clip = try fixture()
        let result = try await run(clip.head + clip.diverged + clip.tail,
                                   expected: "eof", expectedRebases: 0)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
    }

    @Test("a source ending inside a long exact overlap never publishes that overlap")
    func truncatedOverlapDoesNotReplayItsPrefix() async throws {
        let clip = try fixture()
        try await run(clip.head + clip.head, expected: "sourceReplay", expectedRebases: 0)
    }

    @Test("a read failure inside a confirmed overlap requests a fresh source")
    func failedOverlapDoesNotReplayItsPrefix() async throws {
        let clip = try fixture()
        try await run(clip.head + clip.head, expected: "sourceReplay", expectedRebases: 0,
                      failAtEnd: true)
    }

    @Test("a repeated overlap exceeding the packet bound never forwards its old media")
    func boundedOverlapDoesNotReplayItsPrefix() async throws {
        let clip = try fixture()
        var bytes = clip.head
        for _ in 0..<2_000 { bytes.append(clip.head) }
        try await run(bytes, expected: "sourceReplay", expectedRebases: 0,
                      mustLeaveUnreadBytes: true)
    }

    @Test("a short ambiguous match preserves a genuine source clock reset")
    func ambiguousOverlapKeepsNewMedia() async throws {
        let clip = try fixture(divergenceFrame: 1, divergenceFrames: 7)
        try await run(clip.head + clip.diverged + clip.tail, expected: "eof", expectedRebases: 1)
    }

    @Test("paired H.264/AAC replay continues only after both tracks finish the overlap")
    func pairedExactOverlap() async throws {
        // Leading AAC before the initial video gate was never accepted into replay history.
        // Replay the played A/V interval, not that unplayed join preroll.
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        try await run(clip.head + clip.replay + clip.tail, expected: "eof", expectedRebases: 0)
    }

    /// A live channel whose audio goes through the bridge is read from the same single demuxer:
    /// its source packets carry the source's own timestamps and payload, whatever the bridge
    /// stamps on what it encodes. A reconnect that resumes in the past must be removed there too,
    /// not rebased like a clock restart and played a second time.
    @Test("bridged audio: a replay after a reconnect is removed, not rebased")
    func bridgedAudioExactOverlap() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        let result = try await run(clip.head + clip.replay + clip.tail, expected: "eof",
                                   expectedRebases: 0, bridgedAudio: true)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0,
                                    bridgedAudio: true)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount,
                "every source packet is muxed once")
    }

    @Test("bridged audio: a replay cut off by EOF or a read failure asks for a fresh source")
    func bridgedAudioInterruptedOverlap() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        for failAtEnd in [false, true] {
            try await run(clip.head + clip.replay, expected: "sourceReplay", expectedRebases: 0,
                          failAtEnd: failAtEnd, bridgedAudio: true)
        }
    }

    /// Either side of the backward threshold (1.5 s): the fixture has a picture every 0.5 s, so
    /// with 12 pictures played a replay from picture 10, 9, 8, 7, 5 or 2 steps back 0.5, 1.0, 1.5,
    /// 2.0, 3.0 or 4.5 s. Below the threshold neither the guard nor the rebase acts; from it on the
    /// guard removes the replay. Bridged audio must not move that line.
    @Test("bridged audio: every replay depth ends as it does on stream copy", arguments: [10, 9, 8, 7, 5, 2])
    func bridgedAudioReplayDepth(replayStartFrame: Int) async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12,
                               replayStartFrame: replayStartFrame)
        try await expectBridgedAudioFollowsStreamCopy(clip.head + clip.replay + clip.tail,
                                                      "replay from picture \(replayStartFrame)")
        let bridged = try await drive(clip.head + clip.replay + clip.tail, bridgedAudio: true)
        let control = try await drive(clip.head + clip.tail, bridgedAudio: true)
        #expect(bridged.reason == "eof")
        #expect(bridged.rebases == 0, "a replay of any depth is never a new timeline")
        if replayStartFrame <= 8 {
            #expect(bridged.producer.packetsWrittenCount == control.producer.packetsWrittenCount,
                    "from the threshold on, every source picture is muxed once")
        }
    }

    // Look-alikes: returning bytes that share timestamps with what was played but are not, or not
    // only, a replay of it. Each must end on a bridged session as it does on stream copy.

    @Test("bridged audio: different content with reused timestamps still rebases")
    func bridgedAudioDifferentContent() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), divergenceFrame: 2,
                               divergenceFrames: 10, headFrames: 12, replayStartFrame: 2)
        var changed = clip.diverged
        var position = 0
        while let adts = changed.range(of: Data([0xFF, 0xF1, 0x4C]), in: position..<changed.count) {
            changed[adts.lowerBound + 2] ^= 0x02
            position = adts.upperBound
        }
        let result = try await run(clip.head + changed + clip.tail, expected: "eof", expectedRebases: 1,
                                   bridgedAudio: true)
        #expect(result.packetsWrittenCount == 26, "12 initial + 10 changed + 4 trailing pictures")
        try await expectBridgedAudioFollowsStreamCopy(clip.head + changed + clip.tail,
                                                      "different pictures and different sound")
    }

    @Test("bridged audio: different pictures over the same sound are not taken for a replay")
    func bridgedAudioDifferentPicturesOnly() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), divergenceFrame: 2,
                               divergenceFrames: 10, headFrames: 12, replayStartFrame: 2)
        try await expectBridgedAudioFollowsStreamCopy(clip.head + clip.diverged + clip.tail,
                                                      "every returning picture changed")
        let bridged = try await drive(clip.head + clip.diverged + clip.tail, bridgedAudio: true)
        let control = try await drive(clip.head + clip.tail, bridgedAudio: true)
        #expect(bridged.producer.packetsWrittenCount > control.producer.packetsWrittenCount,
                "the changed pictures are new media and are kept")
    }

    @Test("bridged audio: one changed picture inside a replay is damage, not a new timeline")
    func bridgedAudioDamagedPictureInsideOverlap() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), divergenceFrame: 9,
                               headFrames: 12, replayStartFrame: 2)
        let result = try await run(clip.head + clip.diverged + clip.tail, expected: "eof",
                                   expectedRebases: 0, bridgedAudio: true)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0,
                                    bridgedAudio: true)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
        try await expectBridgedAudioFollowsStreamCopy(clip.head + clip.diverged + clip.tail,
                                                      "one changed picture")
    }

    @Test("bridged audio: a changed sound packet at the first match or inside a replay", arguments: [0, 150])
    func bridgedAudioChangedSoundPacket(packetIndex: Int) async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        var replay = clip.replay
        var offsets: [Int] = []
        var position = 0
        while let range = replay.range(of: Data([0xFF, 0xF1, 0x4C]), in: position..<replay.count) {
            offsets.append(range.lowerBound)
            position = range.upperBound
        }
        let offset = try #require(offsets.dropFirst(packetIndex).first)
        replay[offset + 2] ^= 0x02 // ADTS private bit: different bytes, same AAC configuration.
        let result = try await run(clip.head + replay + clip.tail, expected: "eof", expectedRebases: 0,
                                   bridgedAudio: true)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0,
                                    bridgedAudio: true)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
        try await expectBridgedAudioFollowsStreamCopy(clip.head + replay + clip.tail,
                                                      "sound packet \(packetIndex) changed")
    }

    @Test("bridged audio: a source that goes on without a step back is left alone")
    func bridgedAudioNoReplay() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        let result = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0,
                                   bridgedAudio: true)
        let copy = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(result.packetsWrittenCount == copy.packetsWrittenCount)
    }

    @Test("paired H.264/AAC divergence does not replay video or rebase either track")
    func pairedDivergentOverlap() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), divergenceFrame: 9,
                               headFrames: 12, replayStartFrame: 2)
        let result = try await run(clip.head + clip.diverged + clip.tail,
                                   expected: "eof", expectedRebases: 0)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
    }

    @Test("changed AAC at the first match or inside paired overlap continues without replay", arguments: [0, 150])
    func pairedAudioDivergence(packetIndex: Int) async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        var replay = clip.replay
        let adts = Data([0xFF, 0xF1, 0x4C])
        var offsets: [Int] = []
        var position = 0
        while let range = replay.range(of: adts, in: position..<replay.count) {
            offsets.append(range.lowerBound)
            position = range.upperBound
        }
        let offset = try #require(offsets.dropFirst(packetIndex).first)
        replay[offset + 2] ^= 0x02 // ADTS private bit: different bytes, same AAC configuration.
        let result = try await run(clip.head + replay + clip.tail, expected: "eof", expectedRebases: 0)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
    }

    @Test("a different paired programme with reused timestamps preserves every video packet")
    func differentPairedProgramme() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), divergenceFrame: 2,
                               divergenceFrames: 10, headFrames: 12, replayStartFrame: 2)
        var changed = clip.diverged
        var position = 0
        while let adts = changed.range(of: Data([0xFF, 0xF1, 0x4C]), in: position..<changed.count) {
            changed[adts.lowerBound + 2] ^= 0x02
            position = adts.upperBound
        }
        let result = try await run(clip.head + changed + clip.tail, expected: "eof", expectedRebases: 1)
        #expect(result.packetsWrittenCount == 26, "12 initial + 10 changed + 4 trailing pictures")
    }

    @Test("a clean outgoing PES before rollback cannot release the damaged video boundary")
    func corruptOutgoingVideoBeforeCleanTail() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        var head = clip.head
        let aud = Data([0, 0, 0, 1, 9, 0xF0])
        let last = try #require(head.range(of: aud, options: .backwards))
        let previous = try #require(head.range(of: aud, options: .backwards, in: 0..<last.lowerBound))
        head[previous.lowerBound / 188 * 188 + 1] |= 0x80
        let result = try await run(head + clip.replay + clip.tail, expected: "eof", expectedRebases: 0)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
        // This producer's own counts. The log capture hears every producer in the process, and a
        // parallel suite once logged both a discarded and a forwarded damaged packet at one DTS.
        #expect(result.damagedPacketCount(.video, .discarded) > 0)
        #expect(result.damagedPacketCount(.video, .forwarded) == 0)
    }

    @Test("the damaged outgoing video boundary is withheld until its intact replay arrives")
    func corruptOutgoingVideoBoundary() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        var head = clip.head
        let aud = try #require(head.range(of: Data([0, 0, 0, 1, 9, 0xF0]), options: .backwards))
        // TS transport-error indicator flags this PES without changing its compressed payload.
        head[aud.lowerBound / 188 * 188 + 1] |= 0x80
        let result = try await run(head + clip.replay + clip.tail, expected: "eof", expectedRebases: 0)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
        #expect(result.damagedPacketCount(.video, .held) > 0, "the damaged boundary was held back")
        #expect(result.damagedPacketCount(.video, .discarded) > 0)
        #expect(result.damagedPacketCount(.video, .forwarded) == 0)
    }

    @Test("a corrupt first audio PES is held and discarded only after paired replay is verified")
    func corruptFirstAudioPES() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        var replay = clip.replay
        let adts = try #require(replay.range(of: Data([0xFF, 0xF1, 0x4C])))
        let pes = try #require(replay.range(of: Data([0, 0, 1, 0xC0]), in: 0..<adts.lowerBound))
        let lengthOffset = pes.lowerBound + 4
        let length = Int(replay[lengthOffset]) * 256 + Int(replay[lengthOffset + 1]) + 1
        replay[lengthOffset] = UInt8(length >> 8)
        replay[lengthOffset + 1] = UInt8(length & 0xFF) // Truncated PES: one declared byte never arrives.
        let result = try await run(clip.head + replay + clip.tail, expected: "eof", expectedRebases: 0)
        let control = try await run(clip.head + clip.tail, expected: "eof", expectedRebases: 0)
        #expect(result.packetsWrittenCount == control.packetsWrittenCount)
        #expect(result.damagedPacketCount(.audio, .held) > 0)
        #expect(result.damagedPacketCount(.audio, .discarded) > 0)
    }

    @Test("paired replay interrupted by EOF or read failure never re-enters either timeline")
    func pairedInterruptedOverlap() async throws {
        let clip = try fixture(data: Self.audioVideoFixture(), headFrames: 12, replayStartFrame: 2)
        for failAtEnd in [false, true] {
            try await run(clip.head + clip.replay, expected: "sourceReplay", expectedRebases: 0,
                          failAtEnd: failAtEnd)
        }
    }


    /// Decode the actual admitted/remuxed media, including delayed B-frames. Packet counts
    /// alone cannot detect a lost reference picture or a broken fMP4 sample description.
    private func decodedPictures(_ bytes: Data, format: String, filterReplay: Bool) throws -> [SHA256.Digest] {
        let demuxer = Demuxer()
        try demuxer.open(reader: Reader(bytes), formatHint: format)
        defer { demuxer.close() }
        let video = demuxer.videoStreamIndex
        let stream = try #require(demuxer.stream(at: video))
        let codec = try #require(avcodec_find_decoder(stream.pointee.codecpar.pointee.codec_id))
        let context = try #require(avcodec_alloc_context3(codec))
        let frame = try #require(av_frame_alloc())
        defer {
            var c: UnsafeMutablePointer<AVCodecContext>? = context; avcodec_free_context(&c)
            var f: UnsafeMutablePointer<AVFrame>? = frame; av_frame_free(&f)
        }
        #expect(avcodec_parameters_to_context(context, stream.pointee.codecpar) >= 0)
        #expect(avcodec_open2(context, codec, nil) >= 0)
        let tb = stream.pointee.time_base
        let audio = demuxer.audioStreamIndex
        let at = try #require(demuxer.stream(at: audio)).pointee.time_base
        let admission = LiveReplayPacketReader(videoIndex: video, audioIndex: audio,
            videoTimeBase: Double(tb.num) / Double(tb.den), audioTimeBase: Double(at.num) / Double(at.den))
        var hashes: [SHA256.Digest] = []
        func drain() {
            while avcodec_receive_frame(context, frame) >= 0 {
                #expect(frame.pointee.decode_error_flags == 0)
                #expect(frame.pointee.format == AV_PIX_FMT_YUV420P.rawValue)
                var pixels = Data()
                for (plane, stride, divisor) in [(frame.pointee.data.0, frame.pointee.linesize.0, 1),
                                                  (frame.pointee.data.1, frame.pointee.linesize.1, 2),
                                                  (frame.pointee.data.2, frame.pointee.linesize.2, 2)] {
                    guard let plane else { Issue.record("missing decoded plane"); continue }
                    for row in 0..<(Int(frame.pointee.height) / divisor) {
                        pixels.append(plane + row * Int(stride), count: Int(frame.pointee.width) / divisor)
                    }
                }
                hashes.append(SHA256.hash(data: pixels))
                av_frame_unref(frame)
            }
        }
        while let packet = try (filterReplay ? admission.read(from: { try demuxer.readPacket() }) : demuxer.readPacket()) {
            defer { var p: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&p) }
            if packet.pointee.stream_index == video {
                #expect(avcodec_send_packet(context, packet) >= 0)
                drain()
            }
        }
        #expect(avcodec_send_packet(context, nil) >= 0)
        drain()
        return hashes
    }

    @Test("long GOP replay preserves every decoded picture on software and remux paths", arguments: [false, true])
    func longGOPDecodedContinuity(damaged: Bool) async throws {
        let bytes = try LongGOPTransportStreamFixture.data()
        let clip = try fixture(data: bytes, headFrames: 620, replayStartFrame: 120)
        var head = clip.head
        if damaged {
            let aud = Data([0, 0, 0, 1, 9])
            let last = try #require(head.range(of: aud, options: .backwards))
            let previous = try #require(head.range(of: aud, options: .backwards, in: 0..<last.lowerBound))
            head[previous.lowerBound / 188 * 188 + 1] |= 0x80
        }
        let expected = try decodedPictures(bytes, format: "mpegts", filterReplay: false)
        #expect(expected.count == 800)
        let replay = head + clip.replay + clip.tail
        #expect(try decodedPictures(replay, format: "mpegts", filterReplay: true) == expected)
        let cache = SegmentCache(forwardWindow: 32, backwardWindow: 32)
        defer { cache.close() }
        _ = try await run(replay, expected: "eof", expectedRebases: 0, retainedCache: cache)
        var remuxed = try #require(cache.initData(versionID: 0))
        for index in 0..<cache.count {
            remuxed.append(try #require(cache.fetch(index: index, timeout: 0)))
        }
        #expect(try decodedPictures(remuxed, format: "mov", filterReplay: false) == expected)
    }

    /// Exercise Apple's decoder as well as FFmpeg: the native consumer can reject a
    /// reference chain which FFmpeg conceals. Compare every pixel and presentation time.
    @Test("native decoding preserves long-GOP pictures through flagged and truncated replay seams", arguments: [0, 1, 2, 3, 4])
    func nativeLongGOPContinuity(seam: Int) async throws {
        let bytes = try LongGOPTransportStreamFixture.data()
        let clip = try fixture(data: bytes, headFrames: (seam == 2 || seam == 4) ? 501 : 620, replayStartFrame: 120)
        var head = clip.head
        let aud = Data([0, 0, 0, 1, 9])
        let last = try #require(head.range(of: aud, options: .backwards))
        if seam == 0 {
            let previous = try #require(head.range(of: aud, options: .backwards, in: 0..<last.lowerBound))
            head[previous.lowerBound / 188 * 188 + 1] |= 0x80
        } else {
            // Real transport loss inside the outgoing access unit, not just a flag on intact bytes.
            head = Data(head.prefix(last.lowerBound + (seam >= 3 ? 80 : 10)))
        }
        let expected = try decodedPictures(bytes, format: "mpegts", filterReplay: false)
        #expect(expected.count == 800)
        #expect(try decodedPictures(head + clip.replay + clip.tail, format: "mpegts", filterReplay: true) == expected)
        var decoded: [[NativePicture]] = []
        for input in [bytes, head + clip.replay + clip.tail] {
            let cache = SegmentCache(forwardWindow: 32, backwardWindow: 32)
            defer { cache.close() }
            _ = try await run(input, expected: "eof", expectedRebases: 0, retainedCache: cache)
            var remuxed = try #require(cache.initData(versionID: 0))
            for index in 0..<cache.count { remuxed.append(try #require(cache.fetch(index: index, timeout: 0))) }
            decoded.append(try await nativePictures(remuxed))
        }
        #expect(decoded[0].count == 800)
        #expect(decoded[1] == decoded[0])
    }

    private struct NativePicture: Equatable, Sendable {
        let ticks: Int64
        let digest: SHA256.Digest
    }

    private final class NativePictures: @unchecked Sendable {
        private let lock = NSLock()
        private var pictures: [NativePicture] = []
        private var failure: OSStatus = noErr
        func record(_ status: OSStatus, _ pixel: CVPixelBuffer?, _ pts: CMTime) {
            guard status == noErr, let pixel else { lock.withLock { failure = status }; return }
            CVPixelBufferLockBaseAddress(pixel, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(pixel) else { return }
            var hasher = SHA256()
            for row in 0..<CVPixelBufferGetHeight(pixel) {
                hasher.update(bufferPointer: UnsafeRawBufferPointer(
                    start: base + row * CVPixelBufferGetBytesPerRow(pixel), count: CVPixelBufferGetWidth(pixel) * 4))
            }
            let picture = NativePicture(ticks: CMTimeConvertScale(pts, timescale: 90_000,
                method: .roundHalfAwayFromZero).value, digest: hasher.finalize())
            lock.withLock { pictures.append(picture) }
        }
        func result() throws -> [NativePicture] {
            try lock.withLock {
                guard failure == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(failure)) }
                return pictures.sorted { $0.ticks < $1.ticks }
            }
        }
    }

    /// Decode the remuxed packet stream with Apple's VideoToolbox, not FFmpeg's decoder.
    /// AVAssetReader treats a concatenated, unindexed HLS fragment file as its first fragment;
    /// extracting compressed packets here avoids mistaking that file-container limit for lost video.
    private func nativePictures(_ data: Data) async throws -> [NativePicture] {
        let cancelled = ProbeTestBox(false)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Thread.detachNewThread {
                    continuation.resume(with: Swift.Result { try Self.decodeNative(data, cancelled: cancelled) })
                }
            }
        } onCancel: { cancelled.update { $0 = true } }
    }

    private static func decodeNative(_ data: Data, cancelled: ProbeTestBox<Bool>) throws -> [NativePicture] {
        func check(_ status: OSStatus) throws {
            guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
        }
        let demuxer = Demuxer()
        try demuxer.open(reader: ProbeRecordingReader(data: data), formatHint: "mov")
        defer { demuxer.close() }
        let stream = try #require(demuxer.stream(at: demuxer.videoStreamIndex))
        let codec = try #require(stream.pointee.codecpar).pointee
        let extra = try #require(codec.extradata)
        let extensions: NSDictionary = [kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms:
            ["avcC": Data(bytes: extra, count: Int(codec.extradata_size))]]
        var description: CMVideoFormatDescription?
        try check(CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_H264,
            width: codec.width, height: codec.height, extensions: extensions, formatDescriptionOut: &description))
        let pictures = NativePictures()
        var callback = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { context, _, status, _, pixel, pts, _ in
            guard let context else { return }
            Unmanaged<NativePictures>.fromOpaque(context).takeUnretainedValue().record(status, pixel, pts)
        }, decompressionOutputRefCon: Unmanaged.passUnretained(pictures).toOpaque())
        var decoder: VTDecompressionSession?
        try check(VTDecompressionSessionCreate(allocator: nil, formatDescription: try #require(description),
            decoderSpecification: nil, imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA] as CFDictionary,
            outputCallback: &callback, decompressionSessionOut: &decoder))
        let session = try #require(decoder)
        defer { VTDecompressionSessionInvalidate(session) }
        while let packet = try demuxer.readPacket() {
            defer { var owned: UnsafeMutablePointer<AVPacket>? = packet; av_packet_free(&owned) }
            if cancelled.value { throw CancellationError() }
            guard packet.pointee.stream_index == demuxer.videoStreamIndex else { continue }
            let size = Int(packet.pointee.size)
            var block: CMBlockBuffer?
            try check(CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size,
                blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block))
            let buffer = try #require(block)
            try check(CMBlockBufferReplaceDataBytes(with: try #require(packet.pointee.data), blockBuffer: buffer,
                offsetIntoDestination: 0, dataLength: size))
            let tb = stream.pointee.time_base
            var timing = CMSampleTimingInfo(duration: SourceTimestampBounds.cmTime(ticks: packet.pointee.duration, timeBase: tb),
                presentationTimeStamp: SourceTimestampBounds.cmTime(ticks: packet.pointee.pts, timeBase: tb),
                decodeTimeStamp: SourceTimestampBounds.cmTime(ticks: packet.pointee.dts, timeBase: tb))
            var sampleSize = size
            var sample: CMSampleBuffer?
            try check(CMSampleBufferCreateReady(allocator: nil, dataBuffer: buffer, formatDescription: description,
                sampleCount: 1, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                sampleSizeEntryCount: 1, sampleSizeArray: &sampleSize, sampleBufferOut: &sample))
            try check(VTDecompressionSessionDecodeFrame(session, sampleBuffer: try #require(sample), flags: [],
                frameRefcon: nil, infoFlagsOut: nil))
        }
        try check(VTDecompressionSessionFinishDelayedFrames(session))
        try check(VTDecompressionSessionWaitForAsynchronousFrames(session))
        return try pictures.result()
    }

    /// 8 s, 16x16 H.264 Baseline at 2 fps + AAC-LC stereo at 48 kHz, no B-frames.
    /// Regenerate with the TinyTransportStreamFixture command plus
    /// `-f lavfi -i anullsrc=r=48000:cl=stereo -t 8 -c:a aac -b:a 16k`, then raw DEFLATE.
    private static func audioVideoFixture() throws -> Data {
        let compressed = Data(base64Encoded: [
            "3VpbbBRVGD7TCxRIhW0pFSvxLLeWS3dnZi+0hSm7FLp9gKTGxCeTZXb2bHfs7s50ZkpbJc2CjeHBYEy8EIzBS/AZjInxwUhV",
            "vCAieEEwxJQYMSZeSqJvJOt/FpJ2u0nrimH392xy5pw5Z2b/+c/3/9+cLxMJuVaQXdMbiDBJSE7IEeFWdmVfg7CotzdtsoEl",
            "jzDrgK4xURo52HMuV1klEiIrCDlVn7edCNNk8+mat8pt1D8skX6wvepUc97262SatPBq+XV4Cu/ud18ut3nzlkiYiIv7CRk/",
            "P879PkVINlvrJot/Vnl3yTSvB3adWfr9kwKsTzXJV6Gbax/nA8kLwksUjotqc7l91/b88t6Nq33vvLj1Cr267vc/RuWgn7ZT",
            "zbAYlYIBavlkWaYxXyAoBlQY6PPABO++/j2Rdj8NP9oDM+NMg4EewxxLsYRDZVH0tcuiHICTSccxu7zekZERzwE9zoyUmvFE",
            "BOIyrAEv/ydP0kmnYJ5hOrqRsbuopsZUTRGpxRKKROMsljK0QUXsgh9VM2pqzGa8R9NMiesqtYdj0BKpaY/BdKijVlyRPCJM",
            "gYqm9VEWj/J78SuilpoZYIoUpFrSMtJqFC6VqGOxVEq3YUbHaEdcc6ChDaWhjjM1/oSRYYosbZUkmlBtJwq2N5j2oG7ChXdu",
            "MmRGjUTCZvxCJ2nBRTYMpgxjUE1CJzpzzk5BGM+cEGnGyv+NpqdVh5uiZxxmpVSYBOdjqWFLHYtqRtpU80aBfxxL1TNwC5ho",
            "qXxOwlLTjN9qhOkDSceE1iAbg2FFvtOIpvUMdGyNge2+MLlb5GWYNszNyZvAXWsxO8kXTFM0K0HTMfAnXxHoKAFYCTrEn0AR",
            "PUFomtyY/FEdVYKd0LAdZip+qpuwOAABWDs/LPSQIpIsIJQdmeja2EaazkTCgiiE4MwZ8udtpF9Rczf3ZqtP3LpG9qoHtKDP",
            "I3kkUSa7aN3k/R18THj/lntFzf5nHixzJyIIkn3Xfi+9/BdPAXnGfxySx+VT42V4ggXLrNS3rPfmTOoLH6cNJwEz8h3M/JSf",
            "suQ7tZJwMV8HMOM7XH6P/zvMhIgL8TuBC/E7QcDuJ4Ln+Xsbq7OCsP7NQyW8f7Ajh6vbjr1K6M4sxKq/IFaXXcYUqwG0sRoW",
            "ggV+r/8Wk9+34fU7CQKvCk+PVjqvuha5inm1owAzy7/BhJlOtJgJkQbEvNqAmFe3OcCrPzx2j2N1VhQ2stdKItaJ+16PZcmh",
            "oxCrXQWx6voaU6xuRxurYdIB+b0qGKr0/N50VirO7zsKMNP4FSbMKHgxI3QX+L3pEia/70Tr9xBpRMyrjYh5tRP2q1VH15dt",
            "v7p6/WRp+1Vh6cY2UkenZumRt2O1+SKmWJXQxmqYdHFevVFX6bzaMvHwQnrk6i8xYQavHjlXW2q5gMnveLWlEFmJmFdXIubV",
            "7cCr1cqvZePVNT9eL227WpPXgZ/KFumRa77AFKuY9cgdwKvVL1ysdF519wwtpEc+dB4TZjDrkU2I83sT4vyu8Pz+29tly+/r",
            "3hBK3Dc9wPdNrVNFeqT7c0yxiliPnKPprTuHye+INT3SDbxas+dYpfNqa9VzxbzaXfDN1YbPijFToR9gcT0S7TdXIbIKMa+u",
            "QsyrO4FXa145WDZe3RRzl7hvSvJ904lskR7Z+imm/I5ZjxR5fv9rf6Xn9y2TpxfSIzd9ggkz/x89csvHmPyOWY9sRsyrzYh5",
            "VQJerd23u2y86nWHS9yvbub7Ve9UkR7ZfhZTrGLWI2Xg1dqTbZXOq1L20kJ6pPcjTJjBq0fO1ZakDzH5HbW29Gyo3KYXljwK",
            "1uZR4PtgHhT8DQ==",
        ].joined())!
        return try (compressed as NSData).decompressed(using: .zlib) as Data
    }
}
