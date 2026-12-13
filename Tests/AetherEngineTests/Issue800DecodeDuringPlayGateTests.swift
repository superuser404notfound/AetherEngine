import Foundation
import AVFoundation
import CoreMedia
import CoreVideo
import Testing
@testable import AetherEngine

/// AE#800 round 3: a fresh software load started its loops only once the play gate had opened, so the
/// decode from the keyframe to the start position followed the panel's mode switch instead of running
/// beside it. A reporter measured the first picture 2.0 to 2.3 s later on 7.80.0 than on 7.44.0 (4K
/// AV1 on an Apple TV 4K). The loops now run during the gate, and what they decode is held: frames in
/// the renderer, audio in the output, until the audio session is active (AE#1099).
@Suite("Issue 800: a software load decodes during the play gate", .serialized, .timeLimit(.minutes(3)))
struct Issue800DecodeDuringPlayGateTests {

    private static let fixture = Task { try await ItemSwapStillTests.fixtureURL() }

    private static func pixelBuffer() -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
        return pb!
    }

    private static func time(_ index: Int) -> CMTime { CMTime(value: Int64(index) * 1000, timescale: 24000) }

    private static func audioBuffer(pts: Double) -> CMSampleBuffer? {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 1, mBitsPerChannel: 32, mReserved: 0)
        var format: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: &asbd, layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil, extensions: nil,
                                             formatDescriptionOut: &format) == noErr, let format else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: 4096,
                                                 blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: 4096,
                                                 flags: kCMBlockBufferAssureMemoryNowFlag,
                                                 blockBufferOut: &block) == noErr, let block else { return nil }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000),
                                        presentationTimeStamp: CMTime(seconds: pts, preferredTimescale: 48000),
                                        decodeTimeStamp: .invalid)
        var out: CMSampleBuffer?
        guard CMSampleBufferCreate(allocator: kCFAllocatorDefault, dataBuffer: block, dataReady: true,
                                   makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
                                   sampleCount: 1024, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                   sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &out) == noErr
        else { return nil }
        return out
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool) async throws {
        while !condition() { try await Task.sleep(nanoseconds: 20_000_000) }
    }

    // MARK: - Renderer

    @Test("Held frames stay off the layer, go out in order on release, and fill up to the cap")
    @MainActor
    func rendererHoldsAndReleasesInOrder() {
        let renderer = SampleBufferRenderer()
        renderer.readyForMoreMediaDataForTesting = { true }
        renderer.setReorderDepth(SampleBufferRenderer.presentationOrderReorderDepth)
        let handed = ProbeTestBox<[Double]>([])
        renderer.setFrameEnqueuedObserver { frame in handed.update { $0.append(frame.presentation.seconds) } }
        renderer.holdHandover(frameRate: nil)
        let pixels = Self.pixelBuffer()
        let cap = SampleBufferRenderer.playGateHeldFrameCap
        // One frame stays in the reorder buffer for its duration, so cap + 1 frames hand over `cap`.
        for i in 0...cap { renderer.enqueue(pixelBuffer: pixels, pts: Self.time(i)) }
        #expect(handed.value.isEmpty, "nothing reaches the layer while held")
        #expect(renderer.heldHandoverCount == cap)
        #expect(!renderer.isReadyForMoreMediaData, "a full hold parks the loops on their back-pressure")

        #expect(renderer.releaseHandover() == cap)
        #expect(handed.value == (0..<cap).map { Self.time($0).seconds })
        #expect(renderer.isReadyForMoreMediaData)
        renderer.enqueue(pixelBuffer: pixels, pts: Self.time(cap + 1))
        #expect(handed.value.count == cap + 1, "after the release frames go straight through")
    }

    @Test("The cap covers the clock's preroll at the stream's rate")
    func capFollowsFrameRate() {
        #expect(SampleBufferRenderer.playGateHeldFrameCap(frameRate: nil) == 3)
        #expect(SampleBufferRenderer.playGateHeldFrameCap(frameRate: 23.976) == 4)
        #expect(SampleBufferRenderer.playGateHeldFrameCap(frameRate: 60) == 9)
        // The frames the cap holds reach the preroll past the first one.
        for rate in [23.976, 24, 25, 30, 50, 59.94, 60] {
            let cap = SampleBufferRenderer.playGateHeldFrameCap(frameRate: rate)
            #expect(Double(cap - 1) / rate >= SampleBufferRenderer.videoPrerollSeconds - 1e-9)
        }
    }

    @Test("On the arrival-order path the floor is promised only once the held frames are in the layer")
    @MainActor
    func arrivalOrderFloorWaitsForTheRelease() {
        // The FEL route: a floor promised over frames the layer has not got would make it drop them.
        let renderer = SampleBufferRenderer()
        renderer.readyForMoreMediaDataForTesting = { true }
        renderer.setFELLookahead(enabled: true, frameRate: 24)
        renderer.setArrivalOrderHandover(frameRate: 24)
        let handed = ProbeTestBox<[Double]>([])
        renderer.setFrameEnqueuedObserver { frame in handed.update { $0.append(frame.presentation.seconds) } }
        renderer.holdHandover(frameRate: 24)
        let pixels = Self.pixelBuffer()
        for i in 0..<3 { renderer.enqueue(pixelBuffer: pixels, pts: Self.time(i)) }
        #expect(handed.value.isEmpty)
        #expect(renderer.heldFloorPromiseForTesting != nil, "the raised floor waits with its frames")
        #expect(renderer.releaseHandover() == 3)
        #expect(handed.value == (0..<3).map { Self.time($0).seconds })
        #expect(renderer.heldFloorPromiseForTesting == nil, "promised on release")

        renderer.holdHandover(frameRate: 24)
        for i in 3..<5 { renderer.enqueue(pixelBuffer: pixels, pts: Self.time(i)) }
        renderer.flush()
        #expect(renderer.heldFloorPromiseForTesting == nil, "a flush drops the promise with its frames")
    }

    @Test("A flush drops held frames and keeps holding")
    @MainActor
    func rendererFlushDropsHeldFrames() {
        let renderer = SampleBufferRenderer()
        renderer.readyForMoreMediaDataForTesting = { true }
        renderer.setReorderDepth(SampleBufferRenderer.presentationOrderReorderDepth)
        renderer.holdHandover(frameRate: nil)
        let pixels = Self.pixelBuffer()
        for i in 0...2 { renderer.enqueue(pixelBuffer: pixels, pts: Self.time(i)) }
        #expect(renderer.heldHandoverCount == 2)
        renderer.flush()
        #expect(renderer.heldHandoverCount == 0)
        for i in 10...11 { renderer.enqueue(pixelBuffer: pixels, pts: Self.time(i)) }
        #expect(renderer.heldHandoverCount == 1, "a seek during the gate is still held")
    }

    // MARK: - Audio output

    @Test("Held audio reaches the renderer only on release, and a flush or stop drops it")
    func audioOutputHoldsUntilRelease() throws {
        let output = AudioOutput()
        let delivered = ProbeTestBox(0)
        output.afterRendererEnqueueForTesting = { delivered.update { $0 += 1 } }
        output.holdEnqueue()
        for i in 0..<3 {
            #expect(output.enqueue(sampleBuffer: try #require(Self.audioBuffer(pts: Double(i))), ifEpoch: output.epoch))
        }
        #expect(delivered.value == 0)
        #expect(output.heldBufferCount == 3)
        #expect(output.releaseHeldEnqueue() == 3)
        #expect(delivered.value == 3)
        _ = output.enqueue(sampleBuffer: try #require(Self.audioBuffer(pts: 3)))
        #expect(delivered.value == 4, "after the release buffers go straight through")

        output.holdEnqueue()
        _ = output.enqueue(sampleBuffer: try #require(Self.audioBuffer(pts: 4)))
        output.flush()
        #expect(output.heldBufferCount == 0, "a seek's flush drops what was held for the old position")
        let stale = output.epoch
        output.flush()
        #expect(!output.enqueue(sampleBuffer: try #require(Self.audioBuffer(pts: 5)), ifEpoch: stale),
                "the epoch check still comes first")
        _ = output.enqueue(sampleBuffer: try #require(Self.audioBuffer(pts: 6)))
        output.stop()
        #expect(output.heldBufferCount == 0)
        #expect(delivered.value == 4)
    }

    // MARK: - Engine

    private struct GateReading {
        var loopsStarted = false
        var framesDecoded = 0
        var heldFrames = 0
        var heldCapacity = 0
        var clockRate: Float = 0
        var layerFrames = 0
        var heldAudio = 0
        var audioDelivered = 0
    }

    @MainActor
    private func loadThroughAHeldGate(autoplay: Bool)
        async throws -> (AetherEngine, GateReading, [String], ProbeTestBox<Int>) {
        let file = try await Self.fixture.value
        let engine = try AetherEngine()
        engine.volume = 0
        let audioDelivered = ProbeTestBox(0)
        let journal = ProbeTestBox<[String]>([])
        var reading = GateReading()
        var clockRatesDuringGate: [Float] = []
        engine.softwareHostLoadedForTesting = { host in
            host.audioOutputForTesting?.afterRendererEnqueueForTesting = { audioDelivered.update { $0 += 1 } }
        }
        engine.playGateHoldForTesting = { [weak engine] in
            guard let host = engine?.softwareHost else { return }
            // A panel switch that takes as long as the decode needs: until a frame and some audio are in.
            let deadline = Date().addingTimeInterval(20)
            while (host.framesDecodedForTesting == 0 || host.heldAudioBuffersForTesting == 0), Date() < deadline {
                try? await Task.sleep(nanoseconds: 20_000_000) // hygiene: allow the gate hook cannot throw
            }
            // And a while longer, so the loops would have overrun the cap if it did not hold.
            try? await Task.sleep(nanoseconds: 300_000_000) // hygiene: allow the gate hook cannot throw
            clockRatesDuringGate.append(host.clockRateForTesting ?? 0)
            reading = GateReading(loopsStarted: host.loopsStartedForTesting,
                                  framesDecoded: host.framesDecodedForTesting,
                                  heldFrames: host.heldFramesForTesting,
                                  heldCapacity: host.heldFrameCapacityForTesting,
                                  layerFrames: host.layerFramesForTesting,
                                  heldAudio: host.heldAudioBuffersForTesting,
                                  audioDelivered: audioDelivered.value)
            reading.clockRate = clockRatesDuringGate.max() ?? 0
            journal.update { $0.append("gate") }
        }
        engine.rendererAudioActivationForTesting = {
            journal.update { $0.append("activation audioDelivered=\(audioDelivered.value)") }
        }
        var options = LoadOptions()
        options.preferredDecodePath = .software
        options.autoplay = autoplay
        _ = try await engine.load(url: file, options: options)
        return (engine, reading, journal.value, audioDelivered)
    }

    @Test("The loops decode during the gate and nothing leaves the host until the audio session is up")
    @MainActor
    func decodesDuringTheGate() async throws {
        let (engine, reading, journal, audioDelivered) = try await loadThroughAHeldGate(autoplay: true)
        defer { engine.stop() }
        #expect(engine.playbackBackend == .software)

        #expect(reading.loopsStarted)
        #expect(reading.framesDecoded > 0)
        #expect(reading.heldFrames >= 1)
        // A soft cap: it is checked before a packet is decoded, so one frame in flight can still land.
        #expect(reading.heldFrames <= reading.heldCapacity + 1)
        #expect(reading.clockRate == 0, "the clock stands while the panel switches")
        #expect(reading.layerFrames == 0, "the layer takes nothing while the panel switches")
        #expect(reading.heldAudio > 0)
        #expect(reading.audioDelivered == 0)
        #expect(journal == ["gate", "activation audioDelivered=0"],
                "the audio renderer gets its first buffer after the activation (AE#1099)")

        let host = try #require(engine.softwareHost)
        #expect(!host.playGateHoldActive)
        #expect(host.isPlaying)
        try await waitFor { host.layerFramesForTesting > 0 && audioDelivered.value > 0 }
        try await waitFor { engine.currentTime > 0.3 }
    }

    @Test("A paused mount releases the hold too and shows its first frame without playing")
    @MainActor
    func pausedMountReleases() async throws {
        let (engine, reading, _, _) = try await loadThroughAHeldGate(autoplay: false)
        defer { engine.stop() }
        #expect(reading.loopsStarted)
        #expect(reading.layerFrames == 0)
        let host = try #require(engine.softwareHost)
        #expect(!host.playGateHoldActive)
        #expect(!host.isPlaying)
        try await waitFor { host.layerFramesForTesting > 0 }
        let pausedAt = engine.currentTime
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(engine.currentTime == pausedAt, "the clock stays where the paused mount put it")
    }
}
