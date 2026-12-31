import Testing
import Foundation
import CoreMedia
import CoreVideo
@testable import AetherEngine

@Suite("AE#1383: the video frame tap", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct VideoFrameTapTests {

    // MARK: - Scaler

    static func buffer(_ width: Int, _ height: Int, format: OSType = kCVPixelFormatType_32BGRA) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        let attributes: [String: Any] = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: String]()]
        CVPixelBufferCreate(nil, width, height, format, attributes as CFDictionary, &made)
        return try #require(made)
    }

    /// BGRA filled by `colour(x, y)` as (r, g, b).
    static func bgra(_ width: Int, _ height: Int, _ colour: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        let made = try buffer(width, height)
        CVPixelBufferLockBaseAddress(made, [])
        defer { CVPixelBufferUnlockBaseAddress(made, []) }
        let base = try #require(CVPixelBufferGetBaseAddress(made)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(made)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = colour(x, y)
                let p = base + y * stride + x * 4
                p[0] = b; p[1] = g; p[2] = r; p[3] = 255
            }
        }
        return made
    }

    /// 10-bit video range, neutral chroma, `luma` per line.
    static func grey10(_ width: Int, _ height: Int, transfer: CFString, luma: (Int) -> UInt16) throws -> CVPixelBuffer {
        let made = try buffer(width, height, format: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        CVPixelBufferLockBaseAddress(made, [])
        for plane in 0...1 {
            let base = try #require(CVPixelBufferGetBaseAddressOfPlane(made, plane)).assumingMemoryBound(to: UInt16.self)
            let stride = CVPixelBufferGetBytesPerRowOfPlane(made, plane) / 2
            for y in 0..<CVPixelBufferGetHeightOfPlane(made, plane) {
                (base + y * stride).update(repeating: (plane == 0 ? luma(y) : 512) << 6, count: stride)
            }
        }
        CVPixelBufferUnlockBaseAddress(made, [])
        CVBufferSetAttachment(made, kCVImageBufferTransferFunctionKey, transfer, .shouldPropagate)
        return made
    }

    static func pixel(_ rgba: Data, width: Int, x: Int, y: Int) -> [Int] {
        (0..<4).map { Int(rgba[(y * width + x) * 4 + $0]) }
    }

    @Test("a colour keeps its place and its channel order")
    func scalerColour() throws {
        // Red on the left, blue on the right, the lower half black.
        let source = try Self.bgra(1280, 720) { x, y in y >= 360 ? (0, 0, 0) : (x < 640 ? (255, 0, 0) : (0, 0, 255)) }
        let small = try #require(VideoFrameTapScaler().scale(source, maxWidth: 64))
        #expect(small.width == 64)
        #expect(small.height == 36)
        #expect(small.rgba.count == 64 * 36 * 4)
        let left = Self.pixel(small.rgba, width: 64, x: 10, y: 8)
        let right = Self.pixel(small.rgba, width: 64, x: 54, y: 8)
        let below = Self.pixel(small.rgba, width: 64, x: 10, y: 30)
        #expect(left[0] > 230 && left[1] < 40 && left[2] < 40, "\(left)")
        #expect(right[2] > 230 && right[0] < 40 && right[1] < 40, "\(right)")
        #expect(below[0] < 10 && below[1] < 10 && below[2] < 10, "\(below)")
        #expect(left[3] == 255)
    }

    @Test("fine detail is averaged, not picked", arguments: [(1920, 7), (3840, 7), (3840, 22)])
    func scalerAverages(width: Int, period: Int) throws {
        // Horizontal lines, 2/7 to 4/11 of them white: a sampler that skips lines reads black or white,
        // never the share.
        let white = period * 3 / 8
        let source = try Self.grey10(width, width * 9 / 16, transfer: kCVImageBufferTransferFunction_ITU_R_709_2) {
            $0 % period < white ? 940 : 64
        }
        let small = try #require(VideoFrameTapScaler().scale(source, maxWidth: 64))
        let column = (2..<34).map { Self.pixel(small.rgba, width: 64, x: 30, y: $0)[1] }
        let low = try #require(column.min()), high = try #require(column.max())
        let share = 255 * white / period
        #expect(abs(low - share) < 25 && abs(high - share) < 25, "\(low)...\(high), share \(share)")
    }

    @Test("non-square pixels come out in the display shape, a small source is not enlarged")
    func scalerAspect() throws {
        let anamorphic = try Self.bgra(720, 576) { _, _ in (90, 90, 90) }
        CVBufferSetAttachment(anamorphic, kCVImageBufferPixelAspectRatioKey, [
            kCVImageBufferPixelAspectRatioHorizontalSpacingKey: 64,
            kCVImageBufferPixelAspectRatioVerticalSpacingKey: 45,
        ] as CFDictionary, .shouldPropagate)
        let scaler = VideoFrameTapScaler()
        let wide = try #require(scaler.scale(anamorphic, maxWidth: 64))
        #expect(wide.width == 64)
        #expect(wide.height == 36)
        // The same scaler goes on with another size.
        let tiny = try #require(scaler.scale(try Self.bgra(32, 18) { _, _ in (0, 200, 0) }, maxWidth: 64))
        #expect(tiny.width == 32)
        #expect(tiny.height == 18)
        #expect(Self.pixel(tiny.rgba, width: 32, x: 16, y: 9)[1] > 180)
    }

    @Test("the clean aperture is cropped to")
    func scalerAperture() throws {
        // 2.39:1 grey between black bars, declared as the engine declares a picture area.
        let source = try Self.grey10(1920, 1080, transfer: kCVImageBufferTransferFunction_ITU_R_709_2) {
            (140..<940).contains($0) ? 502 : 64
        }
        CVBufferSetAttachment(source, kCVImageBufferCleanApertureKey, [
            kCVImageBufferCleanApertureWidthKey: 1920, kCVImageBufferCleanApertureHeightKey: 800,
            kCVImageBufferCleanApertureHorizontalOffsetKey: 0, kCVImageBufferCleanApertureVerticalOffsetKey: 0,
        ] as CFDictionary, .shouldPropagate)
        let small = try #require(VideoFrameTapScaler().scale(source, maxWidth: 64))
        #expect(small.width == 64)
        #expect(small.height == 27)
        for y in [0, 13, 26] {
            let value = Self.pixel(small.rgba, width: 64, x: 32, y: y)[0]
            #expect(abs(value - 128) < 8, "row \(y) reads \(value)")
        }
    }

    @Test("a Dolby Vision record beside hvc1 is seen")
    func dolbyVisionRecord() {
        let key = kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String
        #expect(RemoteHLSFormatDetection.carriesDolbyVisionRecord(extensions: [key: ["hvcC": Data(), "dvvC": Data()]]))
        #expect(!RemoteHLSFormatDetection.carriesDolbyVisionRecord(extensions: [key: ["hvcC": Data()]]))
        #expect(!RemoteHLSFormatDetection.carriesDolbyVisionRecord(extensions: [:]))
    }

    @Test("PQ goes through its own curve")
    func scalerHDR() throws {
        // PQ code 0.51 is about 100 nits, a bright grey in SDR; read as BT.709 it would be a middle grey.
        let code = UInt16(64 + 0.51 * 876)
        let hdr = try #require(VideoFrameTapScaler().scale(
            try Self.grey10(640, 360, transfer: kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ) { _ in code }, maxWidth: 64))
        let sdr = try #require(VideoFrameTapScaler().scale(
            try Self.grey10(640, 360, transfer: kCVImageBufferTransferFunction_ITU_R_709_2) { _ in code }, maxWidth: 64))
        let pq = Self.pixel(hdr.rgba, width: 64, x: 32, y: 18), plain = Self.pixel(sdr.rgba, width: 64, x: 32, y: 18)
        #expect(abs(plain[0] - 130) < 20, "\(plain)")
        #expect(pq[0] > plain[0] + 15, "PQ \(pq), 709 \(plain)")
        #expect(abs(pq[0] - pq[2]) < 6, "\(pq)")
    }

    // MARK: - Worker

    final class Sink: @unchecked Sendable {
        private let lock = NSLock()
        private var _times: [Double] = []
        private var _clock: Double? = 0
        var times: [Double] { lock.lock(); defer { lock.unlock() }; return _times }
        var clock: Double? {
            get { lock.lock(); defer { lock.unlock() }; return _clock }
            set { lock.lock(); _clock = newValue; lock.unlock() }
        }
        private var host = 0.0
        /// Host time for the next delivery pass, a second on, so the rate limit stays out of the way.
        func tick() -> Double { host += 1; return host }
        func take(_ frame: VideoTapFrame) { lock.lock(); _times.append(frame.presentationTime); lock.unlock() }
    }

    static func worker(fps: Int = 20) -> (VideoFrameTapWorker, Sink) {
        let sink = Sink()
        let worker = VideoFrameTapWorker(maxFPS: fps, maxWidth: 16) { sink.take($0) }
        worker.setSoftwareClock { sink.clock }
        return (worker, sink)
    }

    @Test("a software frame waits for the clock, and overtaken ones are dropped")
    func holdsUntilDue() throws {
        let (worker, sink) = Self.worker()
        let frame = try Self.bgra(64, 36) { _, _ in (1, 2, 3) }
        for index in 0..<10 {
            worker.offer(frame, sourceSeconds: Double(index) * 0.1, generation: 1)
            worker.drainForTesting()
        }
        sink.clock = 0.05
        worker.tickForTesting(at: sink.tick())
        #expect(sink.times == [0])
        worker.tickForTesting(at: sink.tick())
        #expect(sink.times == [0], "nothing new is due")
        sink.clock = 0.55
        worker.tickForTesting(at: sink.tick())
        #expect(sink.times == [0, 0.5])
        sink.clock = nil
        worker.tickForTesting(at: sink.tick())
        #expect(sink.times.count == 2, "a standing clock delivers nothing")
    }

    @Test("frames offered in decode order are delivered in display order")
    func decodeOrder() throws {
        let (worker, sink) = Self.worker()
        let frame = try Self.bgra(64, 36) { _, _ in (1, 2, 3) }
        for time in [0.0, 0.4, 0.2, 0.1, 0.3] {
            worker.offer(frame, sourceSeconds: time, generation: 1)
            worker.drainForTesting()
        }
        for clock in [0.0, 0.1, 0.2, 0.3, 0.4] {
            sink.clock = clock
            worker.tickForTesting(at: sink.tick())
        }
        #expect(sink.times == [0, 0.1, 0.2, 0.3, 0.4])
    }

    @Test("a flush drops what waited, also when the seek went backwards")
    func flushGeneration() throws {
        let (worker, sink) = Self.worker()
        let frame = try Self.bgra(64, 36) { _, _ in (1, 2, 3) }
        for time in [50.0, 50.1] { worker.offer(frame, sourceSeconds: time, generation: 1); worker.drainForTesting() }
        worker.offer(frame, sourceSeconds: 10, generation: 2)
        worker.drainForTesting()
        worker.offer(frame, sourceSeconds: 50.2, generation: 1)
        worker.drainForTesting()
        sink.clock = 60
        worker.tickForTesting(at: sink.tick())
        #expect(sink.times == [10])
    }

    @Test("a faster source is thinned to maxFPS, one at maxFPS keeps every frame",
          arguments: [(60.0, 20, 20), (25.0, 25, 25), (24.0, 60, 24)])
    func throttle(source: Double, maxFPS: Int, perSecond: Int) throws {
        let (worker, sink) = Self.worker(fps: maxFPS)
        let frame = try Self.bgra(64, 36) { _, _ in (1, 2, 3) }
        for index in 0..<Int(source * 2) {
            worker.offer(frame, sourceSeconds: Double(index) / source, generation: 1)
            worker.drainForTesting()
            sink.clock = Double(index) / source
            worker.tickForTesting(at: Double(index) / source)
        }
        #expect(abs(sink.times.count - perSecond * 2) <= 1, "\(sink.times.count)")
    }

    @Test("maxFPS holds in real time at every playback speed", arguments: [(2.0, true), (2.0, false), (0.5, true)])
    func playbackRate(rate: Double, told: Bool) throws {
        // Not told: the frames were thinned for normal speed before the viewer sped up.
        let (worker, sink) = Self.worker(fps: 20)
        if told { worker.setPlaybackRate(rate) }
        let frame = try Self.bgra(64, 36) { _, _ in (1, 2, 3) }
        for index in 0..<240 {
            let source = Double(index) / 60
            worker.offer(frame, sourceSeconds: source, generation: 1)
            worker.drainForTesting()
            sink.clock = source
            worker.tickForTesting(at: source / rate)
        }
        let perSecond = Double(sink.times.count) / (4 / rate)
        #expect(abs(perSecond - 20) <= 1.5, "\(perSecond) fps")
    }

    @Test("a tap that was off for a while does not open with an old picture")
    func discardsWaiting() throws {
        let (worker, sink) = Self.worker()
        let frame = try Self.bgra(64, 36) { _, _ in (1, 2, 3) }
        worker.offer(frame, sourceSeconds: 1, generation: 1)
        worker.discardWaiting()
        worker.drainForTesting()
        worker.offer(frame, sourceSeconds: 600, generation: 1)
        worker.drainForTesting()
        sink.clock = 599
        worker.tickForTesting(at: sink.tick())
        #expect(sink.times.isEmpty)
        sink.clock = 600
        worker.tickForTesting(at: sink.tick())
        #expect(sink.times == [600])
    }

    @Test("a stopped worker delivers nothing")
    func stopped() throws {
        let (worker, sink) = Self.worker()
        let frame = try Self.bgra(64, 36) { _, _ in (1, 2, 3) }
        worker.offer(frame, sourceSeconds: 0, generation: 1)
        worker.stop()
        worker.tickForTesting(at: sink.tick())
        worker.offer(frame, sourceSeconds: 1, generation: 1)
        #expect(sink.times.isEmpty)
    }

    // MARK: - Gate

    static func suspension(native: Bool = true, _ format: VideoFormat?, profile: Int? = nil, background: Bool = false,
                           pip: Bool = false, external: Bool = false, playing: Bool = true) -> VideoFrameTapSuspension? {
        AetherEngine.videoFrameTapSuspension(
            isNative: native, videoFormat: format, dolbyVisionProfile: profile, backgrounded: background,
            pictureInPicture: pip, externalPlayback: external, playing: playing)
    }

    @Test("what suspends the tap")
    func gate() {
        #expect(Self.suspension(.sdr) == nil)
        #expect(Self.suspension(.hdr10) == nil)
        #expect(Self.suspension(.sdr, playing: false) == .notPlaying)
        #expect(Self.suspension(.sdr, background: true) == .background)
        #expect(Self.suspension(.sdr, pip: true) == .pictureInPicture)
        #expect(Self.suspension(.sdr, external: true) == .externalPlayback)
        #expect(Self.suspension(nil) == .formatPending)
        // An unknown format must hold through a pause too, or the output would be attached there.
        #expect(Self.suspension(nil, playing: false) == .formatPending)
        #expect(Self.suspension(.dolbyVision, profile: 8, playing: false) == .dolbyVision)
        #expect(Self.suspension(native: false, .dolbyVision, profile: 8) == nil)
        #expect(Self.suspension(native: false, .dolbyVision, profile: 5) == .dolbyVision)
    }

    @Test("a native frame's time is on the axis of sourceTime")
    func itemToSource() {
        func convert(_ axis: AtomicPresentationAxisMap, remote: Bool = false, itemAxis: Bool = false) -> @Sendable (Double) -> Double {
            AetherEngine.videoFrameTapItemToSource(
                isRemote: remote, remoteOffset: 0.5, displayAxisIsItemAxis: itemAxis, axis: axis, fallbackShift: 7)
        }
        var map = PresentationAxisMap.anchored(shiftSeconds: 10)
        map.appendSeam(shiftSeconds: 3600, activatingAtItemSeconds: 60)
        let axis = AtomicPresentationAxisMap(map)
        #expect(convert(axis, remote: true)(20) == 19.5)
        #expect(convert(axis, itemAxis: true)(250) == 250)
        #expect(convert(AtomicPresentationAxisMap())(20) == 27)
        let loopback = convert(axis)
        #expect(loopback(59) == 69)
        #expect(loopback(61) == 3661)
        // A seam that arrives later counts at once.
        map.appendSeam(shiftSeconds: 0, activatingAtItemSeconds: 90)
        axis.set(map)
        #expect(loopback(91) == 91)
    }

    // MARK: - Sessions

    @Test("nothing loaded finishes the stream at once")
    func idleEngine() async throws {
        let engine = AetherEngine()
        var frames = 0
        for await _ in engine.installVideoFrameTap() { frames += 1 }
        #expect(frames == 0)
        #expect(engine.videoFrameTapState == .off)
    }

    @Test("a playing session delivers its frames, and stop() ends the stream", arguments: [false, true])
    func session(software: Bool) async throws {
        let file = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = AetherEngine()
        defer { engine.stop() }
        let view = AetherPlayerView(frame: CGRect(x: 0, y: 0, width: 320, height: 180))
        engine.bind(view: view)
        var options = LoadOptions()
        if software { options.preferredDecodePath = .software }
        _ = try await engine.load(url: file, options: options)
        #expect((engine.softwareHost != nil) == software)
        engine.setRate(0.25)
        let stream = engine.installVideoFrameTap(maxFPS: 20, maxWidth: 32)
        var frames: [VideoTapFrame] = []
        var lead = -Double.infinity
        for await frame in stream {
            frames.append(frame)
            // The running clock where there is one. The published time is as old as the main actor's last turn,
            // and a busy machine then read a frame as early that was not (AE#1325).
            let now = engine.softwareHost?.rendererSourceClock?.seconds ?? engine.sourceTime
            lead = max(lead, frame.presentationTime - now)
            if frames.count == 4 { engine.stop() }
        }
        #expect(frames.count >= 4)
        #expect(frames.allSatisfy { $0.width == 32 && $0.height == 18 && $0.rgba.count == 32 * 18 * 4 })
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.presentationTime < $1.presentationTime })
        #expect(lead < 0.5, "a frame came \(lead) s before its time")
        #expect(engine.videoFrameTapState == .off)
        #expect(engine.videoFrameTapController == nil)
    }

    @Test("a pause suspends the tap without ending it, and PiP takes the output off the item")
    func suspends() async throws {
        let file = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: file) }
        let engine = AetherEngine()
        defer { engine.stop() }
        _ = try await engine.load(url: file)
        engine.setRate(0.25)
        _ = engine.installVideoFrameTap()
        // An unread stream is dropped here, which must not leave the tap installed.
        try await waitFor { engine.videoFrameTapState == .off }
        let stream = engine.installVideoFrameTap()
        try await waitFor { engine.videoFrameTapState == .active }
        let item = try #require(engine.nativeHost?.avPlayer.currentItem)
        #expect(item.outputs.count == 1)
        engine.pause()
        try await waitFor { engine.videoFrameTapState == .suspended(.notPlaying) }
        #expect(item.outputs.count == 1)
        engine.pictureInPictureActive = true
        #expect(engine.videoFrameTapState == .suspended(.pictureInPicture))
        #expect(item.outputs.isEmpty)
        engine.pictureInPictureActive = false
        engine.removeVideoFrameTap()
        #expect(item.outputs.isEmpty)
        for await _ in stream {}
        #expect(engine.videoFrameTapState == .off)
    }
}
