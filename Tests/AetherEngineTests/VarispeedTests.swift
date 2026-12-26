import AudioToolbox
import CoreMedia
import Foundation
import Testing
@testable import AetherEngine

/// Varispeed: the sound plays faster or slower and its pitch follows, resampled ahead of the renderer
/// because the renderer goes silent for every change of its own rate (AE#1461).
@Suite("Varispeed", .offCooperativePool)
struct VarispeedTests {

    private static let rate = 48_000.0
    private static let tone = 150.0

    /// A tone from 0 s, cut into buffers of 1024 frames as a decoder hands them over. The right channel is
    /// the left one upside down, so a swapped or shifted channel shows.
    private func toneBuffers(seconds: Double, from start: Int = 0) throws -> [CMSampleBuffer] {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Self.rate, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8,
            mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let description = try #require(format)
        return try stride(from: start, to: start + Int(seconds * Self.rate), by: 1024).map { first in
            let samples = (0 ..< 1024).flatMap { frame -> [Float] in
                let value = Self.value(at: Double(first + frame))
                return [value, -value]
            }
            return try #require(samples.withUnsafeBytes {
                AudioSampleBuffers.make(bytes: $0, time: CMTime(value: CMTimeValue(first), timescale: 48_000),
                                        formatDescription: description, sampleCount: 1024, compressedPacket: false)
            })
        }
    }

    private static func value(at frame: Double) -> Float {
        0.02 * Float(sin(2 * .pi * tone * frame / rate))
    }

    private func samples(_ buffer: CMSampleBuffer) -> [Float] {
        let block = CMSampleBufferGetDataBuffer(buffer)!
        var result = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
        result.withUnsafeMutableBytes {
            _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
        }
        return result
    }

    private func reader(seconds: Double) throws -> VarispeedReader {
        var reader = VarispeedReader()
        for buffer in try toneBuffers(seconds: seconds) { reader.append(buffer) }
        return reader
    }

    @Test("The pitch follows the speed: at every factor each output sample is the source's at factor times the time",
          arguments: [0.25, 0.5, 0.95, 2, 4])
    func pitchFollows(factor: Double) throws {
        var reader = try reader(seconds: 5)
        reader.move(to: 0.5)
        var frame = 0
        for _ in 0 ..< 100 {
            let read = reader.read(seconds: 0.01, factor: factor, at: .zero)
            let chunk = samples(try #require(read))
            #expect(chunk.count == 960)
            for index in 0 ..< chunk.count / 2 {
                let expected = Self.value(at: 0.5 * Self.rate + Double(frame) * factor)
                #expect(abs(chunk[2 * index] - expected) < 0.00002 && chunk[2 * index + 1] == -chunk[2 * index])
                frame += 1
            }
        }
    }

    @Test("A speed that moves with every chunk leaves no step, across the source's buffer edges too")
    func movingSpeedHasNoSteps() throws {
        var reader = try reader(seconds: 5)
        reader.move(to: 0.5)
        var output: [Float] = []
        for index in 0 ..< 200 {
            let factor = 1 + 0.75 * sin(Double(index) / 30 * .pi)
            let read = reader.read(seconds: 0.01, factor: factor, at: .zero)
            let chunk = samples(try #require(read))
            output += stride(from: 0, to: chunk.count, by: 2).map { chunk[$0] }
        }
        // The tone's own steepest step at the highest speed.
        let steepest = 0.02 * Float(2 * .pi * Self.tone * 1.75 / Self.rate)
        #expect(zip(output, output.dropFirst()).allSatisfy { abs($0 - $1) <= steepest * 1.01 })
    }

    @Test("Back at normal speed the samples are the source's own, to the bit, and the last one is played")
    func normalSpeedCopies() throws {
        var reader = try reader(seconds: 1)
        reader.move(to: 0.2)
        _ = reader.read(seconds: 0.01, factor: 0.7, at: .zero)
        var output: [Float] = []
        let first = Int((try #require(reader.position) * Self.rate).rounded())
        while let chunk = reader.read(seconds: 0.01, factor: 1, at: .zero) { output += samples(chunk) }
        let source = try toneBuffers(seconds: 1).flatMap(samples)
        #expect(output == Array(source[(2 * first)...]))
        #expect(reader.position == nil)
    }

    @Test("What was read can be let go of without moving the read head")
    func droppingKeepsTheHead() throws {
        var (whole, dropped) = (try reader(seconds: 2), try reader(seconds: 2))
        for step in 0 ..< 100 {
            dropped.drop(before: Double(step) * 0.015)
            let (a, b) = (whole.read(seconds: 0.01, factor: 1.5, at: .zero), dropped.read(seconds: 0.01, factor: 1.5, at: .zero))
            #expect(a.map(samples) == b.map(samples) && a != nil)
        }
    }

    // MARK: - The clock

    private func source(_ timeline: RendererTimeline, at renderer: Double) -> Double {
        timeline.sourceTime(forRenderer: RendererTimeline.cmTime(renderer)).seconds
    }

    @Test("The published time follows the sound through every speed, and back again")
    func clockFollowsTheSound() {
        let timeline = RendererTimeline()
        timeline.bend(at: 10, unbent: 10, factor: 0.5, now: 9.9)
        timeline.bend(at: 12, unbent: 11, factor: 2, now: 11.9)
        timeline.bend(at: 13, unbent: 13, factor: 1, now: 11.95)
        timeline.bend(at: 13.01, unbent: 13.01, factor: 1, now: 11.95)
        // What came before the clock is forgotten, not what it still has to pass.
        #expect(source(timeline, at: 11.95) == 10.975)
        #expect(source(timeline, at: 12.5) == 12)
        #expect(source(timeline, at: 20) == 20)
        #expect(timeline.rendererTime(forSource: RendererTimeline.cmTime(12)).seconds == 12.5)
        timeline.straighten()
        #expect(source(timeline, at: 11) == 11)
    }

    @Test("Grabbed again before the queued sound played: the bends of the sound thrown away go with it")
    func secondGrabReplacesQueuedBends() {
        let timeline = RendererTimeline()
        timeline.bend(at: 10, unbent: 10, factor: 0.5, now: 9.9)
        timeline.bend(at: 11, unbent: 10.5, factor: 1, now: 10.9)
        timeline.bend(at: 10.93, unbent: 10.465, factor: 2, now: 10.91)
        #expect(abs(source(timeline, at: 11.93) - 12.465) < 0.0001)
    }

    // MARK: - The output

    @Test("The output's clock runs at the varispeed and back at 1 without a seek, and a flush keeps the speed",
          .timeLimit(.minutes(3)))
    func outputRunsAtTheVarispeed() async throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        output.varispeedSettle = 0
        for buffer in try toneBuffers(seconds: 60) { output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 1)
        try await waitFor { output.currentTimeSeconds > 0.2 }

        output.setVarispeed(0.5)
        try await waitFor { output.varispeedPlaying == 0.5 }
        try await waitUntil(output, runsAt: 0.5)

        output.setVarispeed(1)
        try await waitFor { output.varispeedPlaying == 1 }
        try await waitUntil(output, runsAt: 1)

        // Grabbed again once the sound is 20 s ahead of the renderers' clock: heard at once all the same. Not after
        // those 20 s, that is; a loaded machine took 3.
        output.setVarispeed(4)
        try await waitFor { output.currentTimeSeconds > output.synchronizer.currentTime().seconds + 20 }
        output.setVarispeed(1)
        try await waitFor { output.varispeedPlaying == 1 }
        let grabbed = output.synchronizer.currentTime().seconds
        output.setVarispeed(0.5)
        try await waitFor { output.varispeedPlaying == 0.5 }
        #expect(output.synchronizer.currentTime().seconds < grabbed + 15)

        output.setVarispeed(2)
        output.flush()
        output.seekClock(to: CMTime(value: 30, timescale: 1), rate: 1)
        for buffer in try toneBuffers(seconds: 60, from: 28 * 48_000) { output.enqueue(sampleBuffer: buffer) }
        try await waitFor { output.varispeedPlaying == 2 }
        #expect(output.currentTimeSeconds >= 30, "the target, not where the demuxer landed")
        try await waitUntil(output, runsAt: 2)

        // A quarter of a second of the source is half a second of the clock at half speed.
        output.setVarispeed(0.5)
        try await waitFor { output.varispeedPlaying == 0.5 }
        output.pause()
        let now = output.currentTimeSeconds
        #expect(abs(output.seconds(untilSource: now + 0.25) - 0.5) < 0.01)
        #expect(!output.varispeedTimerRuns, "a paused clock takes no sound")
        output.setRate(1)
        #expect(output.varispeedTimerRuns)
    }

    @Test("A clock started again where it stands, without a flush, skips no sound", .timeLimit(.minutes(3)))
    func restartingTheClockSkipsNothing() async throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        for buffer in try toneBuffers(seconds: 60) { output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 1)
        output.setVarispeed(0.25)
        // The renderers' clock is 3 s ahead of the sound by then, which is what would be skipped.
        try await waitFor { output.synchronizer.currentTime().seconds > output.currentTimeSeconds + 3 }
        let (renderer, source) = (output.synchronizer.currentTime().seconds, output.currentTimeSeconds)
        output.seekClock(to: output.currentTime, rate: 1)
        try await waitFor { output.synchronizer.currentTime().seconds > renderer + 1 }
        let (rendererNow, sourceNow) = (output.synchronizer.currentTime().seconds, output.currentTimeSeconds)
        #expect(sourceNow - source < (rendererNow - renderer) * 0.25 + 0.5)
    }

    @Test("Unused, it holds on to what has not played and nothing else", .timeLimit(.minutes(3)))
    func unusedItLetsGoOfWhatPlayed() async throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        let buffers = try toneBuffers(seconds: 60)
        for buffer in buffers.dropLast() { output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 0)
        // As if it had played for 50 s: a seek would put the read head there itself.
        output.synchronizer.setRate(0, time: CMTime(value: 50, timescale: 1))
        try await waitFor { output.currentTimeSeconds == 50 }
        output.enqueue(sampleBuffer: buffers[buffers.count - 1])
        #expect(output.varispeedHeldSeconds > 10 && output.varispeedHeldSeconds < 10.1)
    }

    @Test("A buffer without a time goes on where the last one ended, and does not keep the rest from being let go")
    func bufferWithoutATime() throws {
        let buffers = try toneBuffers(seconds: 10)
        func untimed(_ buffer: CMSampleBuffer) throws -> CMSampleBuffer {
            var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                            presentationTimeStamp: .invalid, decodeTimeStamp: .invalid)
            var copy: CMSampleBuffer?
            CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: buffer, sampleTimingEntryCount: 1,
                                                  sampleTimingArray: &timing, sampleBufferOut: &copy)
            return try #require(copy)
        }
        var reader = VarispeedReader()
        for (index, buffer) in buffers.enumerated() {
            reader.append(index == 0 || index == 5 ? try untimed(buffer) : buffer)
        }
        reader.move(to: 9)
        reader.drop(before: 9)
        #expect(reader.heldSeconds < 1.1)
    }

    @Test("A play right after the change does not wait for the queue that was just thrown away",
          .timeLimit(.minutes(3)))
    func playRightAfterTheChange() async throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        for buffer in try toneBuffers(seconds: 60) { output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 0)
        output.setVarispeed(0.5)
        #expect(!output.synchronizer.delaysRateChangeUntilHasSufficientMediaData)
        output.setRate(1)
        try await waitFor { output.currentTimeSeconds > 0.5 }
    }

    @Test("With no sound yet the published time stays at the target, and the first sound leaves the route its latency",
          .timeLimit(.minutes(3)))
    func timeWaitsForTheSound() async throws {
        let output = AudioOutput(outputLatency: { 1 })
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        output.setVarispeed(2)
        output.flush()
        output.seekClock(to: CMTime(value: 30, timescale: 1), rate: 1)
        try await waitFor { output.synchronizer.currentTime().seconds > 31 }
        #expect(output.currentTimeSeconds == 30)
        let empty = output.synchronizer.currentTime().seconds
        for buffer in try toneBuffers(seconds: 60, from: 28 * 48_000) { output.enqueue(sampleBuffer: buffer) }
        // Queued a second ahead, so until then the time still stands.
        let (published, renderer) = (output.currentTimeSeconds, output.synchronizer.currentTime().seconds)
        if renderer < empty + 1 { #expect(published == 30) }
        try await waitFor { output.varispeedPlaying == 2 }
        #expect(output.synchronizer.currentTime().seconds >= empty + 1)
        try await waitUntil(output, runsAt: 2)
    }

    @Test("The read head starts at the target of a seek, wherever the first buffers lie")
    func startsAtTheTarget() throws {
        var reader = VarispeedReader()
        reader.start(at: 1.005)
        for buffer in try toneBuffers(seconds: 2) { reader.append(buffer) }
        #expect(try abs(#require(reader.position) - 1.005) < 0.0001)
    }

    @Test("A speed that passes 1 on its way keeps the queue: throwing it away is the silence",
          .timeLimit(.minutes(3)))
    func passingNormalSpeedKeepsTheQueue() async throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        output.varispeedSettle = 1000
        for buffer in try toneBuffers(seconds: 60) { output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 1)
        for factor in [0.5, 1, 2, 1, 0.25] {
            output.setVarispeed(factor)
            try await waitFor { output.varispeedPlaying == factor }
        }
        #expect(output.varispeedEngagements == 1)
    }

    /// Where on the renderers' clock each buffer handed to the renderer starts and ends.
    private final class Handed: @unchecked Sendable {
        private let lock = NSLock()
        private var spans: [(start: Double, end: Double)] = []

        init(_ output: AudioOutput) {
            output.rendererObserverForTesting = { [weak self] buffer in
                let start = CMSampleBufferGetPresentationTimeStamp(buffer)
                self?.add((start.seconds, CMTimeAdd(start, CMSampleBufferGetDuration(buffer)).seconds))
            }
        }

        private func add(_ span: (Double, Double)) {
            lock.lock()
            defer { lock.unlock() }
            spans.append(span)
        }

        var all: [(start: Double, end: Double)] {
            lock.lock()
            defer { lock.unlock() }
            return spans
        }
    }

    @Test("Once a speed was set, the renderer gets each moment of the clock once: never the decoded sound beside the resampled",
          .timeLimit(.minutes(3)))
    func nothingIsQueuedTwice() async throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        output.varispeedSettle = 0.2
        // Before the timer runs, which reads the observer on its own queue.
        let handed = Handed(output)
        let buffers = try toneBuffers(seconds: 60)
        for buffer in buffers.prefix(400) { output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 1)
        output.setVarispeed(0.5)
        try await waitFor { output.varispeedPlaying == 0.5 }
        // The decoder goes on delivering while the speed is off normal, and after it has settled there again.
        let before = handed.all.count
        for buffer in buffers[400 ..< 2000] { output.enqueue(sampleBuffer: buffer) }
        try await waitFor { handed.all.count > before + 50 }
        output.setVarispeed(1)
        try await waitFor { (handed.all.last?.end ?? 0) > output.synchronizer.currentTime().seconds + 2 }
        for buffer in buffers[2000...] { output.enqueue(sampleBuffer: buffer) }
        try await waitForAllOfIt(buffers, in: handed, of: output)
        let spans = handed.all.dropFirst(before)
        #expect(zip(spans, spans.dropFirst()).allSatisfy { $1.start > $0.end - 0.0005 })
    }

    @Test("Settled at normal speed, the sound still held goes out a pass at a time: the lock is the main thread's too",
          .timeLimit(.minutes(3)))
    func settlingLetsGoOfTheLock() async throws {
        let output = AudioOutput()
        defer { output.stop() }
        output.volume = 0
        output.allowVarispeed()
        output.varispeedSettle = 0
        let handed = Handed(output)
        let buffers = try toneBuffers(seconds: 60)
        for buffer in buffers { output.enqueue(sampleBuffer: buffer) }
        output.seekClock(to: .zero, rate: 1)
        output.setVarispeed(0.5)
        try await waitFor { output.varispeedPlaying == 0.5 }
        output.setVarispeed(1)
        try await waitFor { (handed.all.last?.end ?? 0) > output.synchronizer.currentTime().seconds + 1 }
        // Paused with most of it still held, and nothing more to come from the decoder: a play takes it up again.
        output.pause()
        #expect(!output.varispeedTimerRuns)
        output.setRate(1)
        try await waitForAllOfIt(buffers, in: handed, of: output)
        #expect(output.varispeedLongestPass <= AudioOutput.varispeedPass)
        try await waitFor { !output.varispeedTimerRuns }
    }

    /// Until the renderer has the last of `buffers`, and at the place on its clock where the output says it plays.
    private func waitForAllOfIt(_ buffers: [CMSampleBuffer], in handed: Handed, of output: AudioOutput) async throws {
        let last = try #require(buffers.last)
        let end = CMTimeAdd(CMSampleBufferGetPresentationTimeStamp(last), CMSampleBufferGetDuration(last)).seconds
        try await waitFor {
            let now = output.synchronizer.currentTime().seconds
            return abs((handed.all.last?.end ?? 0) - now - output.seconds(untilSource: end)) < 0.05
        }
    }

    /// Until a second of the renderers' clock is `speed` seconds of the source, to a twentieth. Against that clock,
    /// not the wall's, and until: on a loaded machine a second with a late chunk in it is less.
    private func waitUntil(_ output: AudioOutput, runsAt speed: Double) async throws {
        var measured = 0.0
        while measured != speed {
            let (renderer, source) = (output.synchronizer.currentTime().seconds, output.currentTimeSeconds)
            try await waitFor { output.synchronizer.currentTime().seconds > renderer + 1 }
            let (rendererNow, sourceNow) = (output.synchronizer.currentTime().seconds, output.currentTimeSeconds)
            measured = ((sourceNow - source) / (rendererNow - renderer) * 20).rounded() / 20
        }
    }

    @MainActor
    @Test("The factor is clamped, works with nothing loaded, and stop() returns it to 1")
    func engineKeepsTheFactor() throws {
        let engine = try AetherEngine()
        #expect(!engine.supportsVarispeed)
        engine.setVarispeed(0)
        #expect(engine.desiredVarispeed == AetherEngine.varispeedRange.lowerBound)
        engine.setVarispeed(.nan)
        #expect(engine.desiredVarispeed == AetherEngine.varispeedRange.lowerBound)
        engine.stop()
        #expect(engine.desiredVarispeed == 1)
    }
}
