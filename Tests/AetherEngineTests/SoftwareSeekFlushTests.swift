#if DEBUG
import AetherLibavcodec
import AetherLibavformat
import CoreMedia
import Foundation
import Testing
@testable import AetherEngine

/// The software host's seek empties its decoders and the audio renderer before it repositions the source.
/// Those flushes wait (for the decode in progress, for the system's audio queue), so they run off the main
/// actor, which leaves room for a pause, another seek or a stop while one is running (#254).
@Suite("Software seek flush", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct SoftwareSeekFlushTests {

    /// Parks every `flush()` until the test releases it.
    private final class ParkedFlushDecoder: VideoDecodingPipeline, @unchecked Sendable {
        private let lock = NSLock()
        private let gate = DispatchSemaphore(value: 0)
        private let closed = DispatchSemaphore(value: 0)
        private var _flushesStarted = 0
        private var _flushesFinished = 0
        private var _flushedOnMain = false
        private var _closedDuringFlush = false

        var onFrame: DecodedFrameHandler?
        var onFirstHDR10PlusDetected: (@Sendable () -> Void)?
        var onA53Captions: (@Sendable ([CCDataParser.CCTriplet], Double) -> Void)?
        var onDecodedFormat: (@Sendable (DecodedVideoFormat) -> Void)?
        var skipUntilPTS: CMTime?
        var feedEpoch: UInt64 { 0 }

        var flushesStarted: Int { lock.withLock { _flushesStarted } }
        var flushesFinished: Int { lock.withLock { _flushesFinished } }
        var flushedOnMain: Bool { lock.withLock { _flushedOnMain } }
        var closedDuringFlush: Bool { lock.withLock { _closedDuringFlush } }

        func releaseFlushes(_ count: Int = 1) { for _ in 0..<count { gate.signal() } }

        func open(stream: UnsafeMutablePointer<AVStream>, onFrame: @escaping DecodedFrameHandler) throws {}
        func decode(packet: UnsafeMutablePointer<AVPacket>, epoch: UInt64?) {}
        func flush() {
            let onMain = Thread.isMainThread
            lock.withLock {
                _flushesStarted += 1
                if onMain { _flushedOnMain = true }
            }
            gate.wait()
            lock.withLock { _flushesFinished += 1 }
        }
        func close() {
            lock.withLock { if _flushesStarted != _flushesFinished { _closedDuringFlush = true } }
            closed.signal()
        }
        func waitForClose(upTo seconds: Double) { _ = closed.wait(timeout: .now() + seconds) }
    }

    private func loadedHost(_ decoder: ParkedFlushDecoder) async throws -> SoftwarePlaybackHost {
        let host = SoftwarePlaybackHost(reposition: { _, _, _, _, superseded in
            superseded() ? .superseded : .landed
        })
        let demuxer = Demuxer()
        do {
            try demuxer.open(reader: DataIOReader(data: ProbeTestFixtures.hdr10Plus()), formatHint: "mp4")
            try await host.load(demuxer: demuxer, startPosition: nil, audioSourceStreamIndex: nil)
        } catch { host.stop(); throw error }
        host.setVideoDecoderForTesting(decoder)
        return host
    }

    @Test("a flush that waits for the decoder leaves the main actor free")
    func parkedFlushKeepsMainActorLive() async throws {
        let decoder = ParkedFlushDecoder()
        let host = try await loadedHost(decoder)
        defer { decoder.releaseFlushes(8); host.stop() }

        let seek = Task { await host.seek(to: 12) }
        // This runs on the main actor, so it is reached only while the parked flush does not hold it.
        try await waitFor { decoder.flushesStarted == 1 }
        #expect(!decoder.flushedOnMain)
        #expect(host.currentTime == 12, "the target is published before the flush is done")
        #expect(host.seekWindowOpen, "the demux loop must not read before the flush is done")

        decoder.releaseFlushes()
        #expect(await seek.value == .landed)
        #expect(!host.seekWindowOpen)
    }

    @Test("a replaced seek's flush never runs after the newer seek's")
    func replacedSeekDoesNotFlushLate() async throws {
        let decoder = ParkedFlushDecoder()
        let host = try await loadedHost(decoder)
        defer { decoder.releaseFlushes(8); host.stop() }

        let first = Task { await host.seek(to: 12) }
        try await waitFor { decoder.flushesStarted == 1 }
        let second = Task { await host.seek(to: 24) }
        try await waitFor { host.currentTime == 24 }
        let third = Task { await host.seek(to: 36) }
        try await waitFor { host.currentTime == 36 }

        decoder.releaseFlushes(8)
        #expect(await first.value == .superseded)
        #expect(await second.value == .superseded)
        #expect(await third.value == .landed)
        #expect(decoder.flushesStarted == 2, "the seek in the middle has nothing to flush for")
        #expect(host.currentTime == 36)
    }

    @Test("a pause during the flush decides how the seek lands")
    func pauseDuringFlushWins() async throws {
        let decoder = ParkedFlushDecoder()
        let host = try await loadedHost(decoder)
        defer { decoder.releaseFlushes(8); host.stop() }

        host.play()
        let seek = Task { await host.seek(to: 12) }
        try await waitFor { decoder.flushesStarted >= 1 && host.currentTime == 12 }
        host.pause()
        decoder.releaseFlushes(8)
        #expect(await seek.value == .landed)
        #expect(!host.isPlaying)
    }

    @Test("a stop during the flush closes the decoder after it")
    func stopWaitsForTheFlush() async throws {
        let decoder = ParkedFlushDecoder()
        let host = try await loadedHost(decoder)

        let seek = Task { await host.seek(to: 12) }
        try await waitFor { decoder.flushesStarted == 1 }
        // Released from a thread of its own while `stop()` holds this one: as soon as the decoder is
        // closed, which is the failure, or after a while in which `stop()` had the chance to close it.
        let stopping = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            stopping.wait()
            decoder.waitForClose(upTo: 1)
            decoder.releaseFlushes(8)
        }
        stopping.signal()
        host.stop()
        #expect(!decoder.closedDuringFlush)
        #expect(await seek.value == .superseded)
        #expect(!host.isPlaying)
    }
}
#endif
