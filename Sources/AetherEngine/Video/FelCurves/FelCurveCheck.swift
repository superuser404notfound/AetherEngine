// Needs both the DolbyVisionFelCurves and the DualLayerDolbyVision trait (both off by default). A measuring
// tool only: it composes the full FEL picture as the reference, which the fold itself never does.
#if DolbyVisionFelCurves && DualLayerDolbyVision
import AetherLibavcodec
import AetherLibavformat
import AetherLibavutil
import CoreMedia
import CoreVideo
import Dovi
import Foundation

/// How far one picture is from the composed FEL picture, in Delta E ITP (ITU-R BT.2124).
@_spi(Diagnostics)
public struct FelCheckError: Sendable, Codable {
    /// Mean over the whole picture.
    public var mean: Double
    /// Mean over the rows between the letterbox bars.
    public var activeMean: Double
    /// 99th percentile of the pixels between the letterbox bars.
    public var activeP99: Double
}

/// One frame of `felCheck`, three ways against the composed FEL picture.
@_spi(Diagnostics)
public struct FelCheckFrame: Sendable, Codable {
    public var seconds: Double
    /// The scene this frame belongs to: a new one at every `scene_refresh_flag`, or at every keyframe in a
    /// stream that never raises the flag.
    public var scene: Int
    /// The base layer alone, what an HDR10 display shows.
    public var base: FelCheckError
    /// The stream's own mapping without the residual: the Profile 8.1 conversion with the fold off.
    public var mapping: FelCheckError
    /// The stream's mapping with the folded luma curve, what the fold sends to the platform decoder.
    public var fold: FelCheckError
    /// The fold's Profile 8.1 conversion refused this frame's RPU, so playback shows the base layer and
    /// `fold` holds the base layer's error.
    public var foldShowsBase: Bool = false
}

@_spi(Diagnostics)
public struct FelCheckResult: Sendable {
    public let frames: [FelCheckFrame]
    public let fold: FelCurveFoldResult
    public let seconds: Double
}

extension AetherEngine {
    /// Diagnostic: folds a Profile 7 FEL source like playback does, then decodes it again frame by frame and
    /// measures the base layer, the stream's mapping and the folded curve against the picture composed with
    /// the enhancement layer. `every` measures one frame in so many (all are decoded); `pixelStep` samples
    /// every so many pixels in both directions.
    @_spi(Diagnostics)
    public nonisolated static func felCheck(url: URL, every: Int = 1, pixelStep: Int = 2, options: LoadOptions = .init(),
                                            progress: (@Sendable (Int) -> Void)? = nil) throws -> FelCheckResult {
        enum CheckError: Error { case composerUnavailable, residualSwitchedOff, notFEL }
        let start = Date()
        guard DoviFelComposer.residualEnabled else { throw CheckError.residualSwitchedOff }
        guard let composer = DoviFelComposer() else { throw CheckError.composerUnavailable }
        composer.chromaFormat = .yuv420

        let folded = try felCurveFold(url: url, options: options)
        guard folded.rpus.count == folded.pts.count, !folded.rpus.isEmpty else { throw CheckError.notFEL }
        var foldedByPts: [Int64: [UInt8]] = [:]
        for (pts, rpu) in zip(folded.pts, folded.rpus) { foldedByPts[pts] = [0x7C, 0x01] + rpu }

        let demuxer = Demuxer()
        defer { demuxer.close() }
        try demuxer.open(url: url, extraHeaders: options.httpHeaders)
        let videoIdx = demuxer.videoStreamIndex
        guard videoIdx >= 0, let stream = demuxer.stream(at: videoIdx), let par = stream.pointee.codecpar else {
            throw AetherEngineError.noVideoStream
        }
        let framing = A53SEIParser.nalFraming(codec: .hevc, extradata: par.pointee.extradata.map { UnsafePointer($0) },
                                              size: Int(par.pointee.extradata_size))
        let timeBase = stream.pointee.time_base
        let store = FelCheckPictures(timeBase: timeBase)

        let base = HardwareVideoDecoder()
        defer { base.close() }
        try base.open(stream: stream) { buffer, time, _ in store.put(buffer, at: time, layer: 0) }
        var enhancement: HardwareVideoDecoder?
        defer { enhancement?.close() }

        struct Pending { let rpu: [UInt8] }
        var pending: [Int64: Pending] = [:]
        var measured: [(pts: Int64, errors: [FelCheckError], foldShowsBase: Bool)] = []
        // Every frame's scene marks, measured or not, so a scene that starts on a skipped frame still counts.
        var marks: [(pts: Int64, keyframe: Bool, sceneRefresh: Bool)] = []
        // One frame in `every` by presentation order, fixed before decoding, so two runs measure the same frames.
        // A frame the fold left without an RPU is measured whatever its place, since it is what the check is for.
        let sortedPts = folded.pts.sorted()
        let chosen = Set(stride(from: 0, to: sortedPts.count, by: max(1, every)).map { sortedPts[$0] })

        func drain() {
            for (pts, pair) in store.takePairs() {
                guard let info = pending.removeValue(forKey: pts) else { continue }
                let foldRpu = foldedByPts[pts]
                guard chosen.contains(pts) || foldRpu == nil,
                      let errors = measure(pair: pair, rpu: info.rpu, foldRpu: foldRpu, composer: composer,
                                           pixelStep: pixelStep) else { continue }
                measured.append((pts, errors, foldRpu == nil))
                progress?(measured.count)
            }
        }

        while let packet = try demuxer.readPacket() {
            var owned: UnsafeMutablePointer<AVPacket>? = packet
            defer { trackedPacketFree(&owned) }
            guard packet.pointee.stream_index == Int32(videoIdx) else { continue }
            let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            let keyframe = packet.pointee.flags & AV_PKT_FLAG_KEY != 0
            let layers = DoviRpuConverter.separateDualLayers(packet, framing: framing, extractEL: true, extractParams: false)
            var el = layers.elPacket
            defer { if el != nil { trackedPacketFree(&el) } }
            if let rpu = layers.rpuData {
                var refresh = false
                rpu.withUnsafeBufferPointer { b in
                    guard let p = b.baseAddress, let parsed = DoviRpuGuard.parse(p, b.count) else { return }
                    defer { dovi_rpu_free(parsed) }
                    refresh = FelRpuInfo.read(parsed)?.sceneRefresh ?? false
                }
                pending[pts] = Pending(rpu: rpu)
                marks.append((pts, keyframe, refresh))
            }
            base.decode(packet: packet)
            if let el {
                if enhancement == nil {
                    enhancement = FelCurveLookahead.enhancementDecoder(from: el, timeBase: timeBase) { buffer, time, _ in
                        store.put(buffer, at: time, layer: 1)
                    }
                }
                enhancement?.decode(packet: el)
            }
            drain()
        }
        base.flushKeepingEpoch()
        enhancement?.flushKeepingEpoch()
        drain()

        marks.sort { $0.pts < $1.pts }
        let marksScenes = marks.contains { $0.sceneRefresh }
        var sceneOf: [Int64: Int] = [:]
        var scene = -1
        for m in marks {
            if scene < 0 || (marksScenes ? m.sceneRefresh : m.keyframe) { scene += 1 }
            sceneOf[m.pts] = scene
        }
        measured.sort { $0.pts < $1.pts }
        let seconds = av_q2d(timeBase)
        let frames = measured.map { m in
            FelCheckFrame(seconds: Double(m.pts) * seconds, scene: sceneOf[m.pts] ?? 0,
                          base: m.errors[0], mapping: m.errors[1], fold: m.errors[2], foldShowsBase: m.foldShowsBase)
        }
        return FelCheckResult(frames: frames, fold: folded, seconds: Date().timeIntervalSince(start))
    }

    /// Base, mapping and fold against the composed FEL picture, in that order. Without a fold RPU (the fold's
    /// conversion refused the frame) playback shows the base layer, so that is the fold's picture.
    private nonisolated static func measure(pair: (CVPixelBuffer, CVPixelBuffer), rpu: [UInt8], foldRpu: [UInt8]?,
                                composer: DoviFelComposer, pixelStep: Int) -> [FelCheckError]? {
        func params(_ bytes: [UInt8]) -> DoviMetalParams? {
            bytes.withUnsafeBufferPointer { b in
                guard let p = b.baseAddress, let parsed = DoviRpuGuard.parse(p, b.count) else { return nil }
                defer { dovi_rpu_free(parsed) }
                return DoviFelComposer.parseRpuParameters(rpu: parsed)
            }
        }
        guard var fel = params(rpu) else { return nil }
        // A frame whose RPU switches the residual off has no FEL picture to measure against.
        guard !fel.flags.contains(.disableResidual) else { return nil }
        fel.ditherMode = .fullPrecision
        var mapping = fel
        mapping.flags.insert(.disableResidual)
        guard let reference = composer.compose(baseBuffer: pair.0, enhancementBuffer: pair.1, params: fel),
              let mapped = composer.compose(baseBuffer: pair.0, enhancementBuffer: pair.1, params: mapping) else { return nil }
        guard let foldRpu else {
            return FelCheckMetric.errors(reference: reference, candidates: [pair.0, mapped], step: pixelStep)
                .map { $0 + [$0[0]] }
        }
        guard var fold = params(foldRpu) else { return nil }
        fold.ditherMode = .fullPrecision
        fold.flags.insert(.disableResidual)
        guard let folded = composer.compose(baseBuffer: pair.0, enhancementBuffer: pair.1, params: fold) else { return nil }
        return FelCheckMetric.errors(reference: reference, candidates: [pair.0, mapped, folded], step: pixelStep)
    }
}

/// Decoded pictures of both layers by presentation time, written from VideoToolbox's callback queues.
private final class FelCheckPictures: @unchecked Sendable {
    private let lock = NSLock()
    private let timeBase: AVRational
    private var layers: [[Int64: CVPixelBuffer]] = [[:], [:]]
    static let maxWaiting = 48

    init(timeBase: AVRational) { self.timeBase = timeBase }

    func put(_ buffer: CVPixelBuffer, at time: CMTime, layer: Int) {
        let t = CMTimeGetSeconds(time)
        guard t.isFinite else { return }
        let pts = Int64((t / av_q2d(timeBase)).rounded())
        lock.withLock { layers[layer][pts] = buffer }
    }

    func takePairs() -> [(Int64, (CVPixelBuffer, CVPixelBuffer))] {
        lock.withLock {
            var out: [(Int64, (CVPixelBuffer, CVPixelBuffer))] = []
            for (pts, base) in layers[0] {
                if let el = layers[1][pts] { out.append((pts, (base, el))) }
            }
            for (pts, _) in out {
                layers[0][pts] = nil
                layers[1][pts] = nil
            }
            // A picture whose partner never comes (an EL picture lost, base pictures before the EL decoder
            // opened) would stay to the end of a film. VideoToolbox does not hand pictures out strictly in
            // order, so the oldest go only past a bound well above any reorder depth.
            for layer in 0..<2 where layers[layer].count > Self.maxWaiting {
                for pts in layers[layer].keys.sorted().prefix(layers[layer].count - Self.maxWaiting) {
                    layers[layer][pts] = nil
                }
            }
            return out.sorted { $0.0 < $1.0 }
        }
    }
}

/// Delta E ITP between P010 pictures (BT.2020, PQ, video range), sampled on a grid.
enum FelCheckMetric {
    struct ITP { var i: Float; var t: Float; var p: Float }

    static func errors(reference: CVPixelBuffer, candidates: [CVPixelBuffer], step: Int) -> [FelCheckError]? {
        guard let ref = Picture(reference) else { return nil }
        defer { ref.unlock() }
        let others = candidates.compactMap(Picture.init)
        defer { others.forEach { $0.unlock() } }
        guard others.count == candidates.count,
              others.allSatisfy({ $0.width == ref.width && $0.height == ref.height }) else { return nil }

        let step = max(1, step)
        let rows = Array(stride(from: 0, to: ref.height, by: step))
        let columns = Array(stride(from: 0, to: ref.width, by: step))
        // Letterbox: leading and trailing rows whose reference luma never leaves black.
        let bright = rows.map { y in columns.contains { ref.luma(x: $0, y: y) > 70 } }
        let top = bright.firstIndex(of: true) ?? rows.count
        let bottom = (bright.lastIndex(of: true) ?? -1) + 1

        let bins = 2_000, binWidth: Float = 0.05
        final class Partial: @unchecked Sendable {
            var sum: [Double], active: [Double], hist: [[Int]]
            init(_ n: Int, bins: Int) {
                sum = Array(repeating: 0, count: n); active = sum
                hist = Array(repeating: Array(repeating: 0, count: bins), count: n)
            }
        }
        // One accumulator per worker chunk, not per row: each holds a histogram per candidate.
        let chunks = min(rows.count, max(1, ProcessInfo.processInfo.activeProcessorCount * 2))
        let partials = (0..<chunks).map { _ in Partial(others.count, bins: bins) }
        // The pictures are locked and only read here, so every worker may share them.
        let pictures = UncheckedSendable((ref: ref, others: others))
        DispatchQueue.concurrentPerform(iterations: chunks) { c in
          let part = partials[c]
          let (ref, others) = pictures.value
          for r in stride(from: c, to: rows.count, by: chunks) {
            let y = rows[r]
            let inside = r >= top && r < bottom
            for x in columns {
                let a = ref.itp(x: x, y: y)
                for (k, other) in others.enumerated() {
                    let b = other.itp(x: x, y: y)
                    let di = a.i - b.i, dt = a.t - b.t, dp = a.p - b.p
                    let de = 720 * (di * di + dt * dt + dp * dp).squareRoot()
                    part.sum[k] += Double(de)
                    if inside {
                        part.active[k] += Double(de)
                        part.hist[k][min(bins - 1, Int(de / binWidth))] += 1
                    }
                }
            }
          }
        }
        let all = Double(rows.count * columns.count)
        let activeCount = Double(max(0, bottom - top) * columns.count)
        return (0..<others.count).map { k in
            let sum = partials.reduce(0) { $0 + $1.sum[k] }
            let act = partials.reduce(0) { $0 + $1.active[k] }
            var hist = [Int](repeating: 0, count: bins)
            for part in partials { for b in 0..<bins { hist[b] += part.hist[k][b] } }
            var p99 = 0.0
            if activeCount > 0 {
                let target = 0.99 * activeCount
                var running = 0.0
                for b in 0..<bins {
                    running += Double(hist[b])
                    if running >= target { p99 = Double(b + 1) * Double(binWidth); break }
                }
            }
            return FelCheckError(mean: sum / all, activeMean: activeCount > 0 ? act / activeCount : sum / all,
                                 activeP99: p99)
        }
    }

    /// PQ to linear, normalised to 10 000 cd/m2.
    static func pqToLinear(_ e: Float) -> Float {
        let m1: Float = 2610.0 / 16384, m2: Float = 2523.0 / 4096 * 128
        let c1: Float = 3424.0 / 4096, c2: Float = 2413.0 / 4096 * 32, c3: Float = 2392.0 / 4096 * 32
        let ep = powf(max(0, min(1, e)), 1 / m2)
        return powf(max(ep - c1, 0) / (c2 - c3 * ep), 1 / m1)
    }

    static func linearToPQ(_ y: Float) -> Float {
        let m1: Float = 2610.0 / 16384, m2: Float = 2523.0 / 4096 * 128
        let c1: Float = 3424.0 / 4096, c2: Float = 2413.0 / 4096 * 32, c3: Float = 2392.0 / 4096 * 32
        let yp = powf(max(0, y), m1)
        return powf((c1 + c2 * yp) / (1 + c3 * yp), m2)
    }

    /// BT.2020 non-constant-luminance Y'CbCr (normalised) to ICtCp, with T halved as BT.2124 weights it.
    static func itp(y: Float, cb: Float, cr: Float) -> ITP {
        let r = pqToLinear(y + 1.4746 * cr)
        let g = pqToLinear(y - 0.16455 * cb - 0.57135 * cr)
        let b = pqToLinear(y + 1.8814 * cb)
        let l = linearToPQ((1688 * r + 2146 * g + 262 * b) / 4096)
        let m = linearToPQ((683 * r + 2951 * g + 462 * b) / 4096)
        let s = linearToPQ((99 * r + 309 * g + 3688 * b) / 4096)
        return ITP(i: 0.5 * l + 0.5 * m,
                   t: 0.5 * (6610 * l - 13613 * m + 7003 * s) / 4096,
                   p: (17933 * l - 17390 * m - 543 * s) / 4096)
    }

    /// A locked P010 buffer read with the full 16-bit word, so the composer's bits below the 10-bit code count.
    struct Picture {
        let buffer: CVPixelBuffer
        let width: Int, height: Int
        let y: UnsafeRawPointer, uv: UnsafeRawPointer
        let yStride: Int, uvStride: Int
        let chromaShiftX: Int, chromaShiftY: Int

        init?(_ buffer: CVPixelBuffer) {
            guard CVPixelBufferGetPlaneCount(buffer) == 2,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
            guard let y = CVPixelBufferGetBaseAddressOfPlane(buffer, 0),
                  let uv = CVPixelBufferGetBaseAddressOfPlane(buffer, 1) else {
                CVPixelBufferUnlockBaseAddress(buffer, .readOnly)
                return nil
            }
            self.buffer = buffer
            self.y = UnsafeRawPointer(y)
            self.uv = UnsafeRawPointer(uv)
            width = CVPixelBufferGetWidthOfPlane(buffer, 0)
            height = CVPixelBufferGetHeightOfPlane(buffer, 0)
            yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
            uvStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
            chromaShiftX = CVPixelBufferGetWidthOfPlane(buffer, 1) < width ? 1 : 0
            chromaShiftY = CVPixelBufferGetHeightOfPlane(buffer, 1) < height ? 1 : 0
        }

        func unlock() { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }

        /// The 10-bit code, fraction dropped.
        func luma(x: Int, y yy: Int) -> Int {
            Int(y.load(fromByteOffset: yy * yStride + x * 2, as: UInt16.self) >> 6)
        }

        func itp(x: Int, y yy: Int) -> ITP {
            let l = Float(y.load(fromByteOffset: yy * yStride + x * 2, as: UInt16.self)) / 64
            let c = (yy >> chromaShiftY) * uvStride + (x >> chromaShiftX) * 4
            let cb = Float(uv.load(fromByteOffset: c, as: UInt16.self)) / 64
            let cr = Float(uv.load(fromByteOffset: c + 2, as: UInt16.self)) / 64
            return FelCheckMetric.itp(y: (l - 64) / 876, cb: (cb - 512) / 896, cr: (cr - 512) / 896)
        }
    }
}
#endif
