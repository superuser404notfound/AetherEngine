import Testing
import Foundation
@testable import AetherEngine

/// The audio-only host arms its clock on the first decoded sample, some time after `play()`. A
/// `setRate` that lands in between is the rate the host asked for, so the clock has to start at it,
/// not at the rate that stood when the demux loop started (AE#1186).
@Suite("Audio host arms its clock at the rate set before the first sample", .offCooperativePool)
struct AudioHostArmingRateTests {

    @MainActor
    @Test("AE#1186: a setRate between play() and the first decoded sample is the rate the clock starts at",
          .timeLimit(.minutes(3)))
    func rateSetBeforeArmingReachesTheClock() async throws {
        let reader = GatedReader(DataIOReader(data: makeWAV(seconds: 60)))
        let host = AudioPlaybackHost()
        let demuxer = Demuxer()
        try demuxer.open(reader: reader)
        // A start position, so the reposition drops what the open buffered and the loop's first read
        // reaches the reader and parks on the gate before any sample is decoded.
        try await host.load(demuxer: demuxer, startPosition: 5, audioSourceStreamIndex: nil)
        defer {
            reader.open()
            host.stop()
        }
        reader.hold()
        host.play()

        try await waitFor { reader.parkedReads > 0 }
        try #require(!host.isClockArmedForTesting)
        host.setRate(2)
        reader.open()

        // The synchronizer reads its rate back asynchronously and can show 0 right after a start.
        try await waitFor { host.isClockArmedForTesting && (host.clockRateForTesting ?? 0) > 0 }
        #expect(host.clockRateForTesting == 2)
        #expect(host.rate == 2)
    }

    @MainActor
    @Test("AE#1186: a pause between play() and the first decoded sample keeps the armed clock stopped",
          .timeLimit(.minutes(3)))
    func pauseBeforeArmingKeepsTheClockStopped() async throws {
        let reader = GatedReader(DataIOReader(data: makeWAV(seconds: 60)))
        let host = AudioPlaybackHost()
        let demuxer = Demuxer()
        try demuxer.open(reader: reader)
        try await host.load(demuxer: demuxer, startPosition: 5, audioSourceStreamIndex: nil)
        defer {
            reader.open()
            host.stop()
        }
        reader.hold()
        host.play()

        try await waitFor { reader.parkedReads > 0 }
        try #require(!host.isClockArmedForTesting)
        host.pause()
        reader.open()

        try await waitFor { host.isClockArmedForTesting }
        // Long enough for a clock armed at 1.0 to move, and for the arm's main-actor correction to run.
        try await Task.sleep(for: .milliseconds(400))
        #expect(host.clockRateForTesting == 0)
        #expect((host.clockSecondsForTesting ?? 0) < 5.1)
    }

    private func makeWAV(seconds: Double) -> Data {
        let sampleRate = 48_000, channels = 2
        let pcm = Data(count: Int(Double(sampleRate) * seconds) * channels * 2)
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
}

/// Wraps a reader and, while held, parks every `read` until `open()`; counts the parked ones.
private final class GatedReader: IOReader, @unchecked Sendable {
    private let inner: IOReader
    private let condition = NSCondition()
    private var held = false
    private var parked = 0

    init(_ inner: IOReader) { self.inner = inner }

    var parkedReads: Int {
        condition.lock(); defer { condition.unlock() }
        return parked
    }

    func hold() {
        condition.lock(); held = true; condition.unlock()
    }

    func open() {
        condition.lock(); held = false; condition.broadcast(); condition.unlock()
    }

    func read(_ buffer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        condition.lock()
        if held {
            parked += 1
            while held { condition.wait() }
        }
        condition.unlock()
        // Short reads: the bytes in hand never add up to a whole packet, so the loop's first packet
        // needs a read through the gate.
        return inner.read(buffer, size: min(size, 1024))
    }

    func seek(offset: Int64, whence: Int32) -> Int64 { inner.seek(offset: offset, whence: whence) }
    func close() { inner.close() }
    func cancel() { open() }
    func makeIndependentReader() -> IOReader? { nil }
    var discImageProbeEnabled: Bool { false }
}
