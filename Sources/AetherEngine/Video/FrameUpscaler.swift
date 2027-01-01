// VTLowLatencySuperResolutionScaler is not in the simulator SDKs.
#if !targetEnvironment(simulator)
import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import Metal
import VideoToolbox

/// The per-frame upscale stage (#846): the automatic scaler runs VT low-latency super resolution, then
/// Lanczos-3 to the plan's target size; line art and Lanczos are plans of their own. `upscale` returns nil
/// whenever the caller should deliver the original frame. A sustained overrun of an automatic stage first
/// drops the ML pass (Lanczos alone to the same target); failures and any further overrun disable it for
/// good, each logged once. An ML overrun is remembered for the process (`MLCostMemory`), so a later stage
/// at least as heavy and as fast starts without it. Built on `buildQueue` when one is given: starting the
/// VT session loads the model on the Neural Engine through a synchronous XPC (~4 s cold on Apple TV), so
/// frames pass through until it is ready.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class FrameUpscaler: @unchecked Sendable {

    struct Stats: Equatable, Sendable {
        var framesUpscaled: Int
        var failures: Int
        var meanMs: Double
        var maxMs: Double
        /// Per-stage means over the last budget window.
        var stageMeanMs = StageTimes()
    }

    /// Wall-clock milliseconds of one frame's steps; `metalGPU` is the command buffer's GPU time.
    struct StageTimes: Equatable, Sendable {
        var copy = 0.0, ml = 0.0, edge = 0.0, metal = 0.0, metalGPU = 0.0, attach = 0.0, total = 0.0

        static func mean(_ all: [StageTimes]) -> StageTimes {
            guard !all.isEmpty else { return StageTimes() }
            let n = Double(all.count)
            func avg(_ k: KeyPath<StageTimes, Double>) -> Double { all.reduce(0) { $0 + $1[keyPath: k] } / n }
            return StageTimes(copy: avg(\.copy), ml: avg(\.ml), edge: avg(\.edge), metal: avg(\.metal),
                              metalGPU: avg(\.metalGPU), attach: avg(\.attach), total: avg(\.total))
        }

        var breakdown: String {
            String(format: "copy %.1f, ml %.1f, edge %.1f, metal %.1f wall / %.1f gpu, attach %.1f",
                   copy, ml, edge, metal, metalGPU, attach)
        }

        func logLine(frames: Int, intervalMs: Double) -> String {
            String(format: "total %.1f ms (%@) over %d frames at %.1f ms interval", total, breakdown, frames, intervalMs)
        }
    }

    enum Event: Sendable {
        case firstFrame(UpscalePlan, degraded: Bool)
        /// The stage dropped a rung (the ML pass, a line-art rung, line art, EWA): `plan` is what
        /// runs now.
        case degraded(UpscalePlan, reason: String, stats: Stats)
        case disabled(reason: String, stats: Stats)
        /// The stage switched to a window for the view's zoom, or back to the whole frame (`plan.window`
        /// nil). Not a rung: `degraded` is whatever it was.
        case window(UpscalePlan, degraded: Bool)
    }

    static let budgetWindow = 48
    /// Timing lines logged per stage, one per budget window.
    static let timingLinesPerStage = 10
    /// The GPU lowers its clock until a regular load fills most of the frame interval (measured on an A15:
    /// work that takes 8.6 ms back to back reads 20.4 ms at 24 fps, 14.3 ms reads 31.7 ms, everything reads
    /// about 15.6 ms at 60 fps), so a stricter fraction trips on the clock, not on a stage that falls behind.
    static let budgetFraction = 0.9
    static let maxConsecutiveFailures = 3
    /// Frames after a pause, a seek or a stall that do not count against the budget. The GPU drops its
    /// clock while nothing is drawn and takes a moment to raise it again: on an A15 the line-art stage that
    /// had settled at 21 to 28 ms a frame read 48 to 57 ms for the first windows after a 35 s pause, and the
    /// ladder fell back to Lanczos for the rest of the process. Two windows, about 4 s at 24 fps.
    static let warmupFramesAfterGap = 2 * budgetWindow
    /// Time between two frames entering `begin` longer than this is a pause, a seek or a stall. Well above
    /// a frame period. A stage slow enough to hold a frame that long is over budget, and gets no warm-up.
    static let maxIdleSeconds = 1.5
    /// PTS deltas the live frame interval is the median of.
    static let intervalWindow = 8
    /// A gap longer than this is a seek or a stall, not a frame period.
    static let maxFrameDelta = 0.5

    /// Median of the last `intervalWindow` deltas, `configured` until that many exist. The deinterlacer
    /// doubles a field-rate source's frame rate, so the stream's declared rate is only a seed.
    static func liveInterval(deltas: [Double], configured: Double) -> Double {
        guard deltas.count >= intervalWindow else { return configured }
        let sorted = deltas.suffix(intervalWindow).sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 0 ? (sorted[mid - 1] + sorted[mid]) / 2 : sorted[mid]
    }

    /// Scale factors VT offers for a frame size, empty when the ML scaler is unsupported.
    static func mlScaleFactors(_ width: Int, _ height: Int) -> [Float] {
        guard VTLowLatencySuperResolutionScalerConfiguration.isSupported, !MLRefusalMemory.refused else { return [] }
        return VTLowLatencySuperResolutionScalerConfiguration
            .__supportedScaleFactors(forFrameWidth: width, frameHeight: height).map(\.floatValue)
    }

    /// Whether EWA Lanczos runs on this GPU: `MTLGPUFamily.apple4` (A11) and later, or a Mac GPU, until it
    /// hung the GPU once in this process. On an Apple TV 4K 1st gen (A10X, tvOS 26.6.1) the 1080p kernel hung
    /// the GPU for 5.5 s at a time on every start, while line art and the separable Lanczos ran there
    /// without a failure. Without EWA the separable Lanczos-3 takes the same plan.
    static func runsEWA(on device: MTLDevice?) -> Bool {
        guard let device, !EWAFaultMemory.faulted else { return false }
        return supportsEWA(apple4: device.supportsFamily(.apple4), mac2: device.supportsFamily(.mac2))
    }

    static func supportsEWA(apple4: Bool, mac2: Bool) -> Bool { apple4 || mac2 }

    /// A frame that held the GPU this long is a hang, whatever its command buffer reports.
    static let gpuHangMs = 1000.0

    var onEvent: (@Sendable (Event) -> Void)? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _onEvent }
        set { stateLock.lock(); _onEvent = newValue; stateLock.unlock() }
    }

    var isDisabled: Bool { stateLock.lock(); defer { stateLock.unlock() }; return _isDisabled }

    /// Why the stage switched itself off, nil while it runs.
    var disabledReason: String? { stateLock.lock(); defer { stateLock.unlock() }; return _disabledReason }

    var stats: Stats { stateLock.lock(); defer { stateLock.unlock() }; return _stats }

    /// The plan of the last `.firstFrame` or `.degraded` event, nil before the first upscaled frame.
    var deliveredPlan: UpscalePlan? { stateLock.lock(); defer { stateLock.unlock() }; return _deliveredPlan }
    private var _deliveredPlan: UpscalePlan?

    /// `deliveredPlan` with whether a rung was dropped, read together.
    var delivered: (plan: UpscalePlan, degraded: Bool)? {
        stateLock.lock(); defer { stateLock.unlock() }
        return _deliveredPlan.map { ($0, _isDegraded) }
    }

    /// True once the stage dropped a rung.
    var isDegraded: Bool { stateLock.lock(); defer { stateLock.unlock() }; return _isDegraded }

    var plan: UpscalePlan { processLock.lock(); defer { processLock.unlock() }; return stage?.plan ?? initialPlan }

    /// Timed-out ML passes whose buffers are still held back for a late completion.
    var abandonedMLPasses: Int { processLock.lock(); defer { processLock.unlock() }; return stage?.abandonedMLPasses ?? 0 }

    /// Test seam: replaces `VTFrameProcessor.process` for the ML pass.
    var mlSubmitOverride: MLSubmit? {
        get { processLock.lock(); defer { processLock.unlock() }; return _mlSubmitOverride }
        set { processLock.lock(); _mlSubmitOverride = newValue; processLock.unlock() }
    }
    typealias MLSubmit = (VTLowLatencySuperResolutionScalerParameters, @escaping @Sendable (Error?) -> Void) -> Void
    private var _mlSubmitOverride: MLSubmit?

    private let configuredInterval: Double
    private var frameInterval: Double
    /// The last `intervalWindow + 1` distinct PTS, in arrival order.
    private var recentPTS: [Double] = []
    private let gpu: GPU
    private let initialPlan: UpscalePlan
    private let buildQueue: DispatchQueue?
    /// The scaler the options picked, until a line-art overrun falls back to another (the automatic route or
    /// Lanczos). An automatic stage that runs without its ML pass keeps `.automatic` here.
    private var scaler: UpscaleScaler
    private let sizePolicy: UpscaleSizePolicy?
    /// Set once a line-art overrun fell back: the fallback stays for every later size. An ML pass dropped
    /// for cost is not such a fallback: later sizes follow the options, and `MLCostMemory` decides per size.
    private var fellBack = false
    /// Set once the ML pass failed here (`fallBackFromMLFailure`): every later size runs without it.
    private var mlDropped = false
    /// What a Lanczos plan runs at a new size: the option's EWA settings, nil once EWA overran. Taken from
    /// the size policy, not the first plan, so a live channel that starts in SD (separable) runs EWA once it
    /// moves to HD.
    private var ewa: EWALanczosSettings?
    /// The last frame's sample depth; the automatic route takes 8-bit only.
    private var lastInputEightBit = true
    /// The rung a line-art stage runs (`LineArtSettings`): the requested one, or one an overrun or the cost
    /// memory stepped down to. Every later size of the session keeps it.
    private var lineArtRung = LineArtSettings()

    /// The rung a `.lineArt` stage runs, nil for every other scaler.
    var runningLineArt: LineArtSettings? {
        processLock.lock(); defer { processLock.unlock() }
        return (stage?.plan ?? initialPlan).scaler == .lineArt ? lineArtRung : nil
    }
    /// AE#1317: the rung the host asked for while the session plays, until a stage runs it.
    private var lineArtRequest: LineArtSettings?
    /// The `buildGeneration` a stage for `lineArtRequest` is being built under.
    private var lineArtSwitchGeneration: Int?
    /// What that stage was asked for; a newer request can replace `lineArtRequest` meanwhile.
    private var lineArtSwitchAsked = LineArtSettings()
    /// nil while `buildQueue` builds it.
    private var stage: Stage?
    /// The zoom the view applies, while there is one; `begin` windows the stage to it
    /// (`UpscaleRouteDecision.windowPlan`). Guarded by `processLock`.
    private var windowRequest: UpscaleWindowRequest?
    /// The whole-frame stage, kept built while a windowed one runs, so the zoom's end switches back
    /// without building EWA, line art or the ML session again.
    private var parkedStage: Stage?
    /// Set once a windowed stage could not be built or overran: the zoom goes back to the compositor for
    /// the rest of the session, and nothing is counted against the whole-frame stage.
    private var windowRefused = false
    private var lastPassThroughNote: String?
    private var recentTimes: [StageTimes] = []
    /// When the last frame entered `begin`, for the idle check; nil before the first.
    private var lastBeginStart: UInt64?
    /// The clock the idle check reads; a test seam.
    var uptimeNanoseconds: @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds }
    /// Frames still to pass after a gap before the budget counts again (`warmupFramesAfterGap`).
    private var warmupFramesLeft = 0
    /// Test seam.
    var warmupFramesLeftForTesting: Int { processLock.lock(); defer { processLock.unlock() }; return warmupFramesLeft }
    private var degraded = false
    /// Set once a rung dropped for the rest of the session (a line-art rung, line art, EWA, a
    /// failing ML pass). An ML pass dropped for cost is per size: a later size whose pass the cost memory
    /// does not cover runs it again and is not degraded.
    private var sessionDegraded = false
    private var stageFrames = 0
    private var timingLines = 0
    private var totalMs = 0.0
    private var consecutiveFailures = 0
    /// True once a frame went through an ML pass on this upscaler.
    private var mlPassSucceeded = false
    private var firstFrameSent = false
    private var backgroundRefusalNoted = false
    private var rememberedOverrunNoted = false
    private var frameIndex: Int64 = 0
    private let processLock = NSLock()
    /// AE#957: what pipelined frames reported on completion, recorded at the next `begin`. `begin` holds
    /// `processLock` through the ML pass, so a completion that took it would wait for the next frame's
    /// pass before its frame could go out.
    private let completionLock = NSLock()
    private var completions: [Completion] = []
    private var _forcedCommandBufferError: Error?

    /// Test seam: stands in for the command buffer's error on every frame that completes while set.
    /// Under `completionLock`, which the completion takes anyway.
    var forcedCommandBufferError: Error? {
        get { completionLock.lock(); defer { completionLock.unlock() }; return _forcedCommandBufferError }
        set { completionLock.lock(); _forcedCommandBufferError = newValue; completionLock.unlock() }
    }
    private struct Completion {
        let stage: Stage
        let times: StageTimes
        let error: Error?
    }

    private let stateLock = NSLock()
    private var _onEvent: (@Sendable (Event) -> Void)?
    private var _isDisabled = false
    private var _disabledReason: String?
    private var _isDegraded = false
    private var _stats = Stats(framesUpscaled: 0, failures: 0, meanMs: 0, maxMs: 0)

    /// The queue the host builds its stages on, off the main actor.
    static let stageBuildQueue = DispatchQueue(label: "AetherEngine.FrameUpscaler.build", qos: .userInitiated)

    /// Without `buildQueue` the stage is built here and a failure returns nil; with it, a failure disables.
    /// `sizePolicy` picks the scaler for a mid-stream size change; nil keeps the plan's.
    init?(plan: UpscalePlan, frameInterval: Double, buildQueue: DispatchQueue? = nil,
          sizePolicy: UpscaleSizePolicy? = nil) {
        self.sizePolicy = sizePolicy
        guard let gpu = GPU() else {
            EngineLog.emit("[Upscale] stage unavailable: no Metal device", category: .swPlayback)
            return nil
        }
        self.gpu = gpu
        self.buildQueue = buildQueue
        let runsEWA = Self.runsEWA(on: gpu.device)
        self.ewa = runsEWA ? sizePolicy?.ewa ?? plan.ewa : nil
        self.configuredInterval = frameInterval
        self.frameInterval = frameInterval
        self.scaler = plan.scaler
        let costed = Self.planAfterMLCost(plan, mlDropped: false, frameInterval: frameInterval)
        if let overrun = costed.remembered {
            degraded = true
            _isDegraded = true
            EngineLog.emit("[Upscale] starting with Lanczos alone: " + Self.describe(overrun), category: .swPlayback)
        }
        var plan = costed.plan
        if !runsEWA { plan.ewa = nil }
        if plan.scaler == .lineArt {
            // AE#1317: the first rung of the ladder no remembered overrun covers. The load fell back already
            // when every rung is covered; a stage built after that changed runs the bottom rung.
            let start = LineArtCostMemory.startingRung(for: plan, frameInterval: frameInterval)
            let rung = start.rung ?? plan.lineArt.ladder.last ?? plan.lineArt
            if rung != plan.lineArt, let overrun = start.overrun {
                degraded = true
                _isDegraded = true
                sessionDegraded = true
                EngineLog.emit(String(format: "[Upscale] line art %@ overran on this device earlier (%.1f ms at %.1f ms), "
                                      + "starting on %@", plan.lineArt.logName, overrun.meanMs,
                                      overrun.frameInterval * 1000, rung.logName), category: .swPlayback)
            }
            plan.lineArt = rung
            lineArtRung = rung
        } else {
            // A later size can run line art (a live channel moving from 1080p to 720p under both options).
            lineArtRung = sizePolicy?.lineArt ?? plan.lineArt
        }
        self.initialPlan = plan
        guard let buildQueue else {
            do {
                stage = try Stage(plan: plan, gpu: gpu)
            } catch {
                EngineLog.emit("[Upscale] stage unavailable: \(error)", category: .swPlayback)
                return nil
            }
            return
        }
        buildAsync(plan, on: buildQueue, generation: 0)
    }

    /// Bumped by every switch of stage, so a build that finishes after a newer one was started is dropped.
    private var buildGeneration = 0
    /// The plan and reason an async `switchStage` published, until its stage is installed.
    private var pendingSwitch: (plan: UpscalePlan, reason: String)?

    private func buildAsync(_ plan: UpscalePlan, on queue: DispatchQueue, generation: Int) {
        let gpuBox = UncheckedSendable(gpu)
        queue.async { [weak self] in
            let start = DispatchTime.now().uptimeNanoseconds
            let built = Result {
                UncheckedSendable(try Stage(plan: plan, gpu: gpuBox.value))
            }
            self?.install(built, ms: elapsedMs(since: start), generation: generation)
            Self.warmLineArtLadder(plan, gpu: gpuBox.value)
        }
    }

    /// The rungs below a line-art stage compile once it is installed, so a step down on the decoder's thread
    /// finds its kernels built (the large networks take a few hundred ms to compile). On a queue of their
    /// own, so the next session's first stage build does not wait behind them; a step down that comes
    /// while they compile waits for the cache instead of compiling the same network a second time.
    private static let lineArtWarmQueue = DispatchQueue(label: "AetherEngine.lineArtWarm", qos: .utility)

    /// Forgets the compiled line-art kernels, after what is still warming.
    static func resetLineArtKernelsForTesting() {
        lineArtWarmQueue.sync {}
        LineArtKernels.resetForTesting()
    }

    private static func warmLineArtLadder(_ plan: UpscalePlan, gpu: GPU) {
        guard plan.scaler == .lineArt, plan.lineArt.cheaper != nil else { return }
        let device = UncheckedSendable(gpu.device)
        lineArtWarmQueue.async { LineArtKernels.warm(plan.lineArt, size: (plan.sourceWidth, plan.sourceHeight), device: device.value) }
    }

    private func install(_ built: Result<UncheckedSendable<Stage>, Error>, ms: Double, generation: Int) {
        processLock.lock()
        defer { processLock.unlock() }
        guard generation == buildGeneration else {
            if case let .success(box) = built { box.value.release() }
            return
        }
        switch built {
        case let .success(box):
            guard !isDisabled else { box.value.release(); return }
            if lineArtSwitchGeneration == generation {
                lineArtSwitchGeneration = nil
                finishLineArtSwitch(to: box.value)
                return
            }
            stage = box.value
            EngineLog.emit(String(format: "[Upscale] stage built in %.0f ms", ms), category: .swPlayback)
            // An async switch published the plan it asked for. The stage can build another one (an ML output
            // past the target runs Lanczos alone), and the next frame is no first frame, so correct it here.
            if let switched = pendingSwitch, box.value.plan != switched.plan {
                stateLock.lock()
                _deliveredPlan = box.value.plan
                let stats = _stats
                let handler = _onEvent
                stateLock.unlock()
                handler?(.degraded(box.value.plan, reason: switched.reason, stats: stats))
            }
            pendingSwitch = nil
        case let .failure(error):
            if lineArtSwitchGeneration == generation {
                lineArtSwitchGeneration = nil
                lineArtRequest = nil
                EngineLog.emit("[Upscale] line art stays on \(lineArtRung.logName), the other stage was not built: \(error)",
                               category: .swPlayback)
                return
            }
            disable(reason: "stage not built: \(error)")
        }
    }

    /// The zoom the bound view applies to the picture, nil for none. The next frame switches the stage:
    /// to one Lanczos pass from the visible window while there is a zoom, back to the whole-frame stage
    /// when it ends. A line-art or ML stage stays whole (`windowsUnderZoom`). Each windowed frame carries its window (`UpscaleWindowTag`), so the renderer can
    /// lay the layer out to it from the frame on that the window applies to.
    func setWindowRequest(_ request: UpscaleWindowRequest?) {
        processLock.lock()
        windowRequest = request
        processLock.unlock()
    }

    /// Whether the stage cuts a window under a zoom, or may once it is built: a fallback from line art builds
    /// Lanczos off this thread, and its first frame already follows the request it finds.
    var windowsUnderZoom: Bool {
        processLock.lock(); defer { processLock.unlock() }
        guard !isDisabled, !windowRefused else { return false }
        guard let stage else { return true }
        return stage.plan.scaler == .lanczos
    }

    /// The overrun budget per frame, from the live frame interval.
    var frameBudgetMs: Double {
        processLock.lock(); defer { processLock.unlock() }
        return Self.budgetFraction * frameInterval * 1000
    }

    /// How long one ML pass may take before the original frame goes out.
    var mlTimeout: Double {
        processLock.lock(); defer { processLock.unlock() }
        return currentMLTimeout
    }

    private var currentMLTimeout: Double { max(0.05, 3 * frameInterval) }

    /// One frame, start to finish on the calling thread: nil delivers the original frame. The tests and
    /// the benchmark use it; playback goes through `begin` and a `PipelinedFrameStage`.
    func upscale(_ input: CVPixelBuffer, pts: CMTime) -> CVPixelBuffer? {
        let start = DispatchTime.now().uptimeNanoseconds
        var begun = begin(input, pts: pts)
        if case let .later(startStep) = begun {
            let resumed = SyncBox<PipelinedFrameStage.Begun>()
            startStep { resumed.put($0) }
            begun = resumed.take()
        }
        let output: CVPixelBuffer?
        switch begun {
        case .passThrough, .later, .drop: output = nil
        case let .ready(buffer): output = buffer
        case let .gpu(work, complete):
            work.commandBuffer.commit()
            work.commandBuffer.waitUntilCompleted()
            output = complete(elapsedMs(since: start))
        }
        processLock.lock()
        recordCompletions()
        processLock.unlock()
        return output
    }

    /// The pipelined form of `upscale` (AE#957): encodes the frame's GPU work and returns it uncommitted.
    /// Its completion records the frame (budget, events, failures) with the time the frame held the
    /// caller's thread, which the overrun ladder compares with the frame interval.
    func begin(_ input: CVPixelBuffer, pts: CMTime) -> PipelinedFrameStage.Begun {
        processLock.lock()
        defer { processLock.unlock() }
        let now = uptimeNanoseconds()
        recordCompletions()
        guard !isDisabled else { return .passThrough }
        notePTS(pts)
        noteIdle(now: now)
        guard let built = stage else {
            notePassThrough("stage still building")
            return .passThrough
        }

        let format = CVPixelBufferGetPixelFormatType(input)
        lastInputEightBit = format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        if built.plan.scaler != .automatic {
            guard FrameChain.supportedFormats.contains(format) else {
                notePassThrough("pixel format \(fourCC(format)) is not 8 or 10-bit 4:2:0")
                return .passThrough
            }
        } else {
            guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                    || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange else {
                notePassThrough("pixel format \(fourCC(format)) is not 8-bit 4:2:0")
                return .passThrough
            }
        }
        let picture = Self.pictureRegion(of: input)
        if picture.width != built.plan.sourceWidth || picture.height != built.plan.sourceHeight {
            guard rebuild(for: input, width: picture.width, height: picture.height) else { return .passThrough }
        }
        applyRememberedOverrun()
        applyLineArtRequest()
        applyWindow(input: input, picture: picture)
        // An EWA stage that was parked or still building when another one hung.
        if let plan = stage?.plan, plan.ewa != nil, EWAFaultMemory.faulted {
            runSeparableInsteadOfEWA(reason: "hung the GPU earlier in this process", plan: plan)
        }
        guard !isDisabled, let stage else { return .passThrough }
        lastPassThroughNote = nil

        let start = DispatchTime.now().uptimeNanoseconds
        frameIndex += 1
        var times = StageTimes()
        if stage.runsMLOffThread {
            return beginOffThread(input, picture: picture, stage: stage, start: start, times: times)
        }
        let encoded: (output: CVPixelBuffer, work: EncodedGPUWork?)
        do {
            encoded = try stage.encode(input, picture: picture, frameIndex: frameIndex,
                                       mlTimeout: currentMLTimeout, submit: _mlSubmitOverride, times: &times)
        } catch {
            recordFailure(error)
            return .passThrough
        }
        stage.tagWindow(on: encoded.output)
        guard let work = encoded.work else {
            times.total = elapsedMs(since: start)
            recordSuccess(times, stage: stage)
            return .ready(encoded.output)
        }
        let output = UncheckedSendable(encoded.output)
        let ran = UncheckedSendable(stage)
        let encodedTimes = times
        return .gpu(work) { [weak self] holdMs in
            guard let self else { return nil }
            return self.complete(work, output: output.value, stage: ran.value, times: encodedTimes, holdMs: holdMs)
        }
    }

    /// AE#957: an ML plan's frame, with `processLock` held. The crop happens here; the ML pass starts in
    /// `.later`, after `begin` let go of the lock, and `afterML` encodes Lanczos from its callback. So the
    /// decoder's thread waits only for the pass before this one, and the next frame's pass overlaps this
    /// frame's Lanczos work on the GPU.
    private func beginOffThread(_ original: CVPixelBuffer, picture: PictureRegion, stage: Stage, start: UInt64,
                                times: StageTimes) -> PipelinedFrameStage.Begun {
        var times = times
        let input: CVPixelBuffer
        do {
            input = try stage.cropInput(original, picture: picture, times: &times)
        } catch {
            recordFailure(error)
            return .passThrough
        }
        let ran = UncheckedSendable(stage)
        let frames = UncheckedSendable((original, input))
        let index = frameIndex, timeout = currentMLTimeout, submit = _mlSubmitOverride, startTimes = times
        return .later { [weak self] resume in
            guard let self else { resume(.passThrough); return }
            ran.value.startML(frames.value.1, original: frames.value.0, frameIndex: index, timeout: timeout,
                              submit: submit, times: startTimes) { [weak self] result, times in
                resume(self?.afterML(result, stage: ran.value, original: frames.value.0, times: times,
                                     start: start) ?? .passThrough)
            }
        }
    }

    /// The ML pass answered (or timed out), on its finish queue: Lanczos encoded for the pipeline to commit,
    /// the ML output where it is already the target, or the original frame. The result is counted at the
    /// next `begin`.
    private func afterML(_ result: Result<UncheckedSendable<CVPixelBuffer>, Error>, stage ran: Stage,
                         original: CVPixelBuffer, times: StageTimes, start: UInt64) -> PipelinedFrameStage.Begun {
        processLock.lock()
        defer { processLock.unlock() }
        // A stage replaced while the pass ran (a fallback, a rebuild) is not the one to encode on. One parked
        // for a zoom still is: its frame is whole and goes out as one, ahead of the windowed frames.
        guard ran === stage || ran === parkedStage, !isDisabled else { return .passThrough }
        var times = times
        do {
            let mlOut = try result.get().value
            let encoded = try ran.encodeAfterML(original, mlOut: mlOut, times: &times)
            guard let work = encoded.work else {
                times.total = elapsedMs(since: start)
                queueCompletion(Completion(stage: ran, times: times, error: nil))
                return .ready(encoded.output)
            }
            let output = UncheckedSendable(encoded.output)
            let box = UncheckedSendable(ran)
            let encodedTimes = times
            return .gpu(work) { [weak self] holdMs in
                self?.complete(work, output: output.value, stage: box.value, times: encodedTimes, holdMs: holdMs)
            }
        } catch {
            queueCompletion(Completion(stage: ran, times: times, error: error))
            return .passThrough
        }
    }

    private func queueCompletion(_ completion: Completion) {
        completionLock.lock()
        completions.append(completion)
        completionLock.unlock()
    }

    /// A frame's GPU work completed, on Metal's completion thread. It only queues the result, under its
    /// own short lock, and the frame goes out at once; `recordCompletions` counts it.
    private func complete(_ work: EncodedGPUWork, output: CVPixelBuffer, stage ran: Stage,
                          times encodedTimes: StageTimes, holdMs: Double) -> CVPixelBuffer? {
        var times = encodedTimes
        let result: CVPixelBuffer?
        let completion: Completion
        do {
            times.metalGPU = try work.finish(forcedError: forcedCommandBufferError)
            times.total = holdMs
            completion = Completion(stage: ran, times: times, error: nil)
            result = output
        } catch {
            completion = Completion(stage: ran, times: times, error: error)
            result = nil
        }
        queueCompletion(completion)
        return result
    }

    /// Counts the queued completions, with `processLock` held. A frame of a stage that has since been
    /// replaced (a fallback or a rebuild) was delivered, but no longer counts for the stage that runs now.
    private func recordCompletions() {
        completionLock.lock()
        let done = completions
        completions.removeAll()
        completionLock.unlock()
        for c in done {
            // Also for a stage no longer current (parked for a zoom, or replaced): its next frame hangs too.
            if let hang = Self.ewaHang(plan: c.stage.plan, times: c.times, error: c.error) {
                EWAFaultMemory.record()
                if c.stage === stage, !isDisabled {
                    if c.error != nil {
                        stateLock.lock(); _stats.failures += 1; stateLock.unlock()
                    }
                    runSeparableInsteadOfEWA(reason: "hung the GPU, " + hang, plan: c.stage.plan)
                }
                continue
            }
            guard c.stage === stage, !isDisabled else { continue }
            if let error = c.error { recordFailure(error) } else { recordSuccess(c.times, stage: c.stage) }
        }
    }

    private func notePTS(_ pts: CMTime) {
        guard pts.isNumeric else { return }
        recentPTS = Self.recentPTS(recentPTS, adding: pts.seconds)
        frameInterval = Self.liveInterval(deltas: Self.framePeriods(recentPTS), configured: configuredInterval)
    }

    /// `window` with `seconds` added: a PTS more than `maxFrameDelta` outside the window is a seek and
    /// starts a new one, a repeat is ignored, and the oldest arrival leaves past `intervalWindow + 1`.
    static func recentPTS(_ window: [Double], adding seconds: Double) -> [Double] {
        guard let lo = window.min(), let hi = window.max(),
              seconds >= lo - maxFrameDelta, seconds <= hi + maxFrameDelta else { return [seconds] }
        guard !window.contains(seconds) else { return window }
        return Array((window + [seconds]).suffix(intervalWindow + 1))
    }

    /// The gaps between neighbouring PTS in presentation order. Sorting first matters: VideoToolbox hands
    /// frames over in decode order, where the gap between two arrivals is up to a whole mini-GOP (measured
    /// 83.5 ms against a 41.7 ms period on 1080p HEVC, which doubled the budget).
    static func framePeriods(_ window: [Double]) -> [Double] {
        let sorted = window.sorted()
        return zip(sorted, sorted.dropFirst()).map { $1 - $0 }.filter { $0 > 0 && $0 <= maxFrameDelta }
    }

    // MARK: - Rebuild and pass-through

    private func rebuild(for input: CVPixelBuffer, width: Int, height: Int) -> Bool {
        // The window follows the new size from the whole-frame plan built here.
        parkedStage?.release()
        parkedStage = nil
        // The options decide the scaler for the new size, unless an overrun already moved the stage down.
        if fellBack {
            // A line-art fallback picks per size by the fallback's own rule, so a later 720p size runs Lanczos.
            scaler = UpscaleRouteDecision.lineArtFallbackScaler(width: width, height: height, eightBit: lastInputEightBit)
        } else if let sizePolicy {
            guard let next = sizePolicy.scaler(width: width, height: height) else {
                notePassThrough("no upscale option takes \(width)x\(height)")
                return false
            }
            scaler = next
        }
        guard UpscaleRouteDecision.sizeAllowed(width: width, height: height, scaler: scaler) else {
            notePassThrough("\(width)x\(height) is " + (scaler == .automatic ? "not below 1080p" : "larger than 1920x1080"))
            return false
        }
        let sar = Self.pixelAspectRatio(of: input)
        let display = CGSize(width: initialPlan.displayWidth, height: initialPlan.displayHeight)
        guard var plan = UpscaleRouteDecision.makePlan(
                source: SourceGeometry(width: width, height: height, sarNum: sar.0, sarDen: sar.1),
                display: display, mlScaleFactors: Self.mlScaleFactors, scaler: scaler),
              plan.targetWidth > width || plan.targetHeight > height,
              plan.scaler != .lanczos || plan.scalesUpOnly else {
            notePassThrough("\(width)x\(height) is not smaller than the display")
            return false
        }
        let costed = Self.planAfterMLCost(plan, mlDropped: mlDropped, frameInterval: frameInterval)
        let withoutML = costed.plan.scaler != plan.scaler
        plan = costed.plan
        plan.lineArt = lineArtRung
        // A size the remembered overruns cover starts lower, like the first stage.
        // Every rung covered means the bottom one, as in `init`: the stage this size gets is line art anyway.
        if plan.scaler == .lineArt, case let start = LineArtCostMemory.startingRung(for: plan, frameInterval: frameInterval),
           let rung = start.rung ?? (start.overrun != nil ? lineArtRung.ladder.last : nil), rung != lineArtRung {
            EngineLog.emit("[Upscale] line art \(lineArtRung.logName) overran on this device earlier, \(width)x\(height) "
                           + "starts on \(rung.logName)", category: .swPlayback)
            lineArtRung = rung
            plan.lineArt = rung
            sessionDegraded = true
        }
        // Degraded follows the plan built for this size: a cost drop holds only where the memory covers it.
        degraded = sessionDegraded || withoutML
        stateLock.lock(); _isDegraded = degraded; stateLock.unlock()
        // A Lanczos stage an overrun fell back to (line art, or an ML pass dropped) stays separable: it fell
        // back for cost. SD stays separable too (`ewaAboveSD`).
        if !fellBack, !withoutML, let settings = plan.ewaAboveSD(ewa),
           EWACostMemory.overrun(covering: plan, settings: settings, frameInterval: frameInterval) == nil {
            plan.ewa = settings
        }
        // An EWA stage compiles its kernel the first time a ratio comes up (580 ms on an A15), so it is built
        // off the decoder's thread while frames pass through, like the first stage. So is a line-art stage whose
        // kernels are not compiled: an odd width or height has pipelines of its own (AE#1363), and a size
        // policy can reach line art for the first time here.
        let compilesLineArt = plan.scaler == .lineArt
            && !LineArtKernels.areCompiled(plan.lineArt, size: (width, height), device: gpu.device)
        if plan.ewa != nil || compilesLineArt, let buildQueue {
            stage?.release()
            stage = nil
            buildGeneration += 1
            firstFrameSent = false
            stageFrames = 0
            timingLines = 0
            EngineLog.emit("[Upscale] input size changed: \(width)x\(height) -> \(plan.targetWidth)x\(plan.targetHeight), "
                           + "building " + (compilesLineArt ? "line art" : "EWA Lanczos"), category: .swPlayback)
            buildAsync(plan, on: buildQueue, generation: buildGeneration)
            return false
        }
        let rebuilt: Stage
        do {
            rebuilt = try Stage(plan: plan, gpu: gpu)
        } catch {
            disable(reason: "rebuild for \(width)x\(height) failed: \(error)")
            return false
        }
        stage = rebuilt
        Self.warmLineArtLadder(rebuilt.plan, gpu: gpu)
        // The next upscaled frame republishes the plan.
        firstFrameSent = false
        stageFrames = 0
        timingLines = 0
        let built = rebuilt.plan
        EngineLog.emit("[Upscale] input size changed: \(width)x\(height) -> \(built.targetWidth)x\(built.targetHeight)"
                       + (built.mlScale.map { " (ML \(String(format: "%g", $0))x" + (built.needsFinalScale ? ", then Lanczos)" : ")") }
                          ?? (built.scaler == .lanczos ? " (Lanczos)" : "")), category: .swPlayback)
        return true
    }

    private func notePassThrough(_ note: String) {
        guard note != lastPassThroughNote else { return }
        lastPassThroughNote = note
        EngineLog.emit("[Upscale] passing frames through: \(note)", category: .swPlayback)
    }

    /// The clean aperture when the buffer carries one smaller than itself (cropped streams such as H.264
    /// coded 1280x736 shown 1280x720), else the whole buffer. The origin is kept even for 4:2:0 chroma.
    static func pictureRegion(of buffer: CVPixelBuffer) -> PictureRegion {
        let bw = CVPixelBufferGetWidth(buffer), bh = CVPixelBufferGetHeight(buffer)
        let whole = PictureRegion(x: 0, y: 0, width: bw, height: bh)
        guard let ap = CVBufferCopyAttachment(buffer, kCVImageBufferCleanApertureKey, nil) as? [String: Any],
              let aw = (ap[kCVImageBufferCleanApertureWidthKey as String] as? NSNumber)?.doubleValue,
              let ah = (ap[kCVImageBufferCleanApertureHeightKey as String] as? NSNumber)?.doubleValue
        else { return whole }
        let ho = (ap[kCVImageBufferCleanApertureHorizontalOffsetKey as String] as? NSNumber)?.doubleValue ?? 0
        let vo = (ap[kCVImageBufferCleanApertureVerticalOffsetKey as String] as? NSNumber)?.doubleValue ?? 0
        let w = min(bw, Int(aw.rounded(.down))), h = min(bh, Int(ah.rounded(.down)))
        guard w > 0, h > 0, w < bw || h < bh else { return whole }
        let x = min(max(0, Int(((Double(bw) - aw) / 2 + ho).rounded(.down))) & ~1, bw - w)
        let y = min(max(0, Int(((Double(bh) - ah) / 2 + vo).rounded(.down))) & ~1, bh - h)
        return PictureRegion(x: x, y: y, width: w, height: h)
    }

    struct PictureRegion: Equatable {
        var x: Int, y: Int, width: Int, height: Int
    }

    private static func pixelAspectRatio(of buffer: CVPixelBuffer) -> (Int, Int) {
        guard let par = CVBufferCopyAttachment(buffer, kCVImageBufferPixelAspectRatioKey, nil) as? [String: Any],
              let h = (par[kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String] as? NSNumber)?.intValue,
              let v = (par[kCVImageBufferPixelAspectRatioVerticalSpacingKey as String] as? NSNumber)?.intValue
        else { return (1, 1) }
        return (h, v)
    }

    // MARK: - Accounting

    /// A pause, seek or stall since the last frame: the next `warmupFramesAfterGap` frames do not count, so
    /// the GPU's climb back to its clock is not read as a stage that cannot keep up. Only for a stage that
    /// kept up before the gap: one that was already over budget, or whose own frames make the gaps, gets no
    /// warm-up, or stalls it causes would keep it from ever being judged. With `processLock` held.
    private func noteIdle(now: UInt64) {
        defer { lastBeginStart = now }
        guard let last = lastBeginStart, now > last else { return }
        let idle = Double(now - last) / 1e9
        guard idle > Self.maxIdleSeconds, !recentTimes.isEmpty,
              StageTimes.mean(recentTimes).total <= Self.budgetFraction * frameInterval * 1000 else { return }
        warmupFramesLeft = Self.warmupFramesAfterGap
        EngineLog.emit(String(format: "[Upscale] %.1f s without a frame (pause, seek or stall): the next %d frames "
                              + "do not count against the budget, while the GPU clock comes back",
                              idle, Self.warmupFramesAfterGap), category: .swPlayback)
    }

    private func recordSuccess(_ times: StageTimes, stage: Stage) {
        consecutiveFailures = 0
        if stage.plan.mlScale != nil { mlPassSucceeded = true }
        backgroundRefusalNoted = false
        totalMs += times.total
        if warmupFramesLeft > 0 {
            warmupFramesLeft -= 1
        } else {
            recentTimes.append(times)
        }
        if recentTimes.count > Self.budgetWindow { recentTimes.removeFirst() }
        let windowMean = StageTimes.mean(recentTimes)
        stateLock.lock()
        _stats.framesUpscaled += 1
        _stats.meanMs = totalMs / Double(_stats.framesUpscaled)
        _stats.maxMs = max(_stats.maxMs, times.total)
        _stats.stageMeanMs = windowMean
        let handler = _onEvent
        stateLock.unlock()

        if !firstFrameSent {
            firstFrameSent = true
            stateLock.lock()
            _deliveredPlan = stage.plan
            stateLock.unlock()
            handler?(.firstFrame(stage.plan, degraded: degraded))
        }
        stageFrames += 1
        if stageFrames % Self.budgetWindow == 0, timingLines < Self.timingLinesPerStage {
            timingLines += 1
            EngineLog.emit("[Upscale] timing: " + windowMean.logLine(frames: recentTimes.count, intervalMs: frameInterval * 1000),
                           category: .swPlayback)
        }
        let budgetMs = Self.budgetFraction * frameInterval * 1000
        if recentTimes.count == Self.budgetWindow, windowMean.total > budgetMs {
            let over = String(format: "%.2f ms mean over %d frames against %.2f ms",
                              windowMean.total, Self.budgetWindow, budgetMs)
            if stage.plan.window != nil {
                refuseWindow(reason: "over budget, " + over)
            } else if stage.plan.scaler == .lineArt, let next = lineArtRung.cheaper {
                stepDownLineArt(to: next, over: over, window: windowMean, plan: stage.plan)
            } else if stage.plan.scaler == .lineArt {
                fallBackFromLineArt(over: over, window: windowMean, plan: stage.plan)
            } else if stage.plan.ewa != nil {
                fallBackFromEWA(over: over, window: windowMean, plan: stage.plan)
            } else if stage.plan.scaler == .automatic, stage.plan.mlScale != nil {
                dropMLPass(over: over, window: windowMean, plan: stage.plan)
            } else {
                disable(reason: "over budget, " + over)
            }
        }
    }

    /// A line-art rung overran and has one below it (`LineArtSettings.cheaper`): remember it, rebuild on
    /// the next rung (its kernels were compiled after the stage was built, so this is quick and stays on
    /// this thread) and start a fresh budget window.
    private func stepDownLineArt(to next: LineArtSettings, over: String, window: StageTimes, plan: UpscalePlan) {
        LineArtCostMemory.record(plan: plan, rung: lineArtRung, frameInterval: frameInterval, meanMs: window.total)
        var lower = plan
        lower.lineArt = next
        // The old stage goes first, so its textures are free before the lower one allocates (Metal keeps
        // what a frame still in flight uses): restore L at 1080p holds about 90 MB.
        stage?.release()
        stage = nil
        let rebuilt: Stage
        do {
            rebuilt = try Stage(plan: lower, gpu: gpu)
        } catch {
            fallBackFromLineArt(over: over, window: window, plan: plan)
            return
        }
        let from = lineArtRung
        lineArtRung = next
        sessionDegraded = true
        stage = rebuilt
        EngineLog.emit("[Upscale] degraded: line art \(from.logName) over budget (\(over)), stepping down to "
                       + "\(next.logName) (\(window.breakdown))", category: .swPlayback)
        recentTimes.removeAll()
        stageFrames = 0
        timingLines = 0
        stateLock.lock()
        _isDegraded = true
        _deliveredPlan = lower
        let stats = _stats
        let handler = _onEvent
        stateLock.unlock()
        handler?(.degraded(lower, reason: "line art \(from.logName) over budget, " + over, stats: stats))
    }

    /// The line-art rung overran: remember it for the process, then hand a source below 1080p to the
    /// automatic route (VT super resolution, then Lanczos), and anything else to Lanczos
    /// (`UpscaleRouteDecision.lineArtFallback`), built off this thread while frames pass through.
    private func fallBackFromLineArt(over: String, window: StageTimes, plan: UpscalePlan) {
        LineArtCostMemory.record(plan: plan, rung: lineArtRung, frameInterval: frameInterval, meanMs: window.total)
        // Not a plan that already switched itself off here.
        guard let fallback = UpscaleRouteDecision.lineArtFallback(for: plan, eightBit: lastInputEightBit,
                                                                  mlScaleFactors: Self.mlScaleFactors),
              !UpscaleFailureMemory.contains(fallback, frameRate: 1 / frameInterval) else {
            disable(reason: "over budget, " + over)
            return
        }
        scaler = fallback.scaler
        fellBack = true
        sessionDegraded = true
        let run = Self.planAfterMLCost(fallback, mlDropped: mlDropped, frameInterval: frameInterval).plan
        if run.scaler == .lanczos {
            EngineLog.emit("[Upscale] degraded: line art over budget (\(over)), falling back to Lanczos",
                           category: .swPlayback)
        } else {
            EngineLog.emit("[Upscale] degraded: line art over budget (\(over)), falling back to the automatic scaler"
                           + (run.mlScale.map { ", ML \(String(format: "%g", $0))x" } ?? "")
                           + (run.needsFinalScale ? ", then Lanczos" : ""), category: .swPlayback)
        }
        switchStage(to: run, reason: "line art over budget, " + over)
    }

    /// EWA Lanczos overran: remember it for the process, and run the separable Lanczos-3 on the same
    /// geometry, built off this thread while frames pass through, for the rest of the session.
    private func fallBackFromEWA(over: String, window: StageTimes, plan: UpscalePlan) {
        if let settings = plan.ewa {
            EWACostMemory.record(plan: plan, settings: settings, frameInterval: frameInterval, meanMs: window.total)
        }
        runSeparableInsteadOfEWA(reason: "over budget, " + over, plan: plan)
    }

    /// What shows that an EWA frame hung the GPU, nil when it did not. Every further try costs seconds
    /// without a picture, so the first hang is the last in this process, for every size and rate (`runsEWA`).
    static func ewaHang(plan: UpscalePlan, times: StageTimes, error: Error?) -> String? {
        guard plan.ewa != nil else { return nil }
        if let error { return EncodedGPUWork.isGPUFault(error) ? "\(error)" : nil }
        return times.metalGPU > gpuHangMs ? String(format: "a frame took %.0f ms on the GPU", times.metalGPU) : nil
    }

    private func runSeparableInsteadOfEWA(reason: String, plan: UpscalePlan) {
        var fallback = plan
        fallback.ewa = nil
        guard !UpscaleFailureMemory.contains(fallback, frameRate: 1 / frameInterval) else {
            disable(reason: "EWA Lanczos " + reason)
            return
        }
        EngineLog.emit("[Upscale] degraded: EWA Lanczos \(reason), falling back to Lanczos", category: .swPlayback)
        ewa = nil
        sessionDegraded = true
        consecutiveFailures = 0
        switchStage(to: fallback, reason: "EWA Lanczos " + reason)
    }

    /// The first rung of an automatic stage's overrun ladder: the ML pass is what costs, so it goes, and
    /// Lanczos takes the source to the same target. Remembered for the process, so a later size or stage
    /// whose ML pass is at least as heavy, at a rate no slower, starts without it.
    private func dropMLPass(over: String, window: StageTimes, plan: UpscalePlan) {
        MLCostMemory.record(MLCostMemory.Overrun(
            width: plan.mlOutputWidth, height: plan.mlOutputHeight, frameInterval: frameInterval, meanMs: window.total))
        let fallback = plan.withoutMLPass
        guard !UpscaleFailureMemory.contains(fallback, frameRate: 1 / frameInterval) else {
            disable(reason: "over budget, " + over)
            return
        }
        EngineLog.emit("[Upscale] degraded: over budget (\(over)), dropping the ML pass, Lanczos alone to "
                       + "\(fallback.targetWidth)x\(fallback.targetHeight) (\(window.breakdown))", category: .swPlayback)
        switchStage(to: fallback, reason: "over budget, " + over)
    }

    /// An automatic stage whose ML pass an earlier overrun in this process covers (the live frame interval
    /// can turn out shorter than the stream declared) continues with Lanczos alone.
    private func applyRememberedOverrun() {
        guard let stage, stage.plan.scaler == .automatic else { return }
        let costed = Self.planAfterMLCost(stage.plan, mlDropped: false, frameInterval: frameInterval)
        guard let overrun = costed.remembered else { return }
        let reason = Self.describe(overrun)
        guard !UpscaleFailureMemory.contains(costed.plan, frameRate: 1 / frameInterval) else {
            disable(reason: reason)
            return
        }
        if !rememberedOverrunNoted {
            rememberedOverrunNoted = true
            EngineLog.emit("[Upscale] continuing with Lanczos alone: " + reason, category: .swPlayback)
        }
        switchStage(to: costed.plan, reason: reason)
    }

    /// `plan` as this session runs it: an automatic plan goes without its ML pass when the pass failed here
    /// (`mlDropped`) or an ML overrun in this process covers it (`remembered`). Every path that builds a
    /// stage asks this, so they agree on the plan, and the caller marks the result degraded.
    static func planAfterMLCost(_ plan: UpscalePlan, mlDropped: Bool,
                                frameInterval: Double) -> (plan: UpscalePlan, remembered: MLCostMemory.Overrun?) {
        guard plan.scaler == .automatic, plan.mlScale != nil else { return (plan, nil) }
        if mlDropped { return (plan.withoutMLPass, nil) }
        if let overrun = MLCostMemory.overrun(covering: plan, frameInterval: frameInterval) {
            return (plan.withoutMLPass, overrun)
        }
        return (plan, nil)
    }

    private static func describe(_ overrun: MLCostMemory.Overrun) -> String {
        String(format: "the ML pass to %dx%d overran on this device earlier (%.1f ms at %.1f ms)",
               overrun.width, overrun.height, overrun.meanMs, overrun.frameInterval * 1000)
    }

    /// Runs `plan` for the rest of the session in place of the current stage, built off this thread while
    /// frames pass through when there is a build queue, and publishes it as degraded with `reason`.
    private func switchStage(to plan: UpscalePlan, reason: String) {
        stage?.release()
        stage = nil
        parkedStage?.release()
        parkedStage = nil
        buildGeneration += 1
        var published = plan
        if let buildQueue {
            pendingSwitch = (plan, reason)
            buildAsync(plan, on: buildQueue, generation: buildGeneration)
        } else {
            do {
                let built = try Stage(plan: plan, gpu: gpu)
                stage = built
                published = built.plan
            } catch {
                disable(reason: reason + "; fallback not built: \(error)")
                return
            }
        }
        degraded = true
        // The published plan changes here; the next frame is not a new first frame.
        firstFrameSent = true
        recentTimes.removeAll()
        stageFrames = 0
        timingLines = 0
        stateLock.lock()
        _isDegraded = true
        _deliveredPlan = published
        let stats = _stats
        let handler = _onEvent
        stateLock.unlock()
        handler?(.degraded(published, reason: reason, stats: stats))
    }

    // MARK: - Line art, changed while playing

    /// AE#1317: runs another mode or size from a later frame on. False when this stage runs no line art; then
    /// nothing changes. The current stage keeps delivering while the new one is built.
    func requestLineArt(_ settings: LineArtSettings) -> Bool {
        processLock.lock()
        defer { processLock.unlock() }
        guard !isDisabled, !fellBack, (stage?.plan ?? pendingSwitch?.plan ?? initialPlan).scaler == .lineArt else { return false }
        lineArtRequest = settings
        return true
    }

    /// With `processLock` held, before a frame is encoded. A size change or an overrun can replace the stage
    /// while the build runs; the request then stands and the next frame builds again.
    private func applyLineArtRequest() {
        guard !isDisabled, let requested = lineArtRequest, let current = stage else { return }
        guard current.plan.scaler == .lineArt else { lineArtRequest = nil; return }
        if lineArtSwitchGeneration == buildGeneration { return }
        var plan = current.plan
        plan.lineArt = requested
        // A rung that overran here before is not tried again, as at a load.
        plan.lineArt = LineArtCostMemory.startingRung(for: plan, frameInterval: frameInterval).rung
            ?? requested.ladder.last ?? requested
        guard plan.lineArt != lineArtRung else { settleLineArtRequest(requested, on: current); return }
        buildGeneration += 1
        lineArtSwitchAsked = requested
        if let buildQueue {
            lineArtSwitchGeneration = buildGeneration
            buildAsync(plan, on: buildQueue, generation: buildGeneration)
            return
        }
        do {
            finishLineArtSwitch(to: try Stage(plan: plan, gpu: gpu))
        } catch {
            lineArtRequest = nil
            EngineLog.emit("[Upscale] line art stays on \(lineArtRung.logName), the other stage was not built: \(error)",
                           category: .swPlayback)
        }
    }

    /// Puts a stage built for `lineArtRequest` in, unless the picture changed size or left line art meanwhile.
    private func finishLineArtSwitch(to built: Stage) {
        guard let current = stage, current.plan.scaler == .lineArt,
              current.plan.sourceWidth == built.plan.sourceWidth,
              current.plan.sourceHeight == built.plan.sourceHeight else {
            built.release()
            return
        }
        EngineLog.emit("[Upscale] line art \(lineArtRung.logName) -> \(built.plan.lineArt.logName), asked for by the host",
                       category: .swPlayback)
        current.release()
        stage = built
        lineArtRung = built.plan.lineArt
        recentTimes.removeAll()
        stageFrames = 0
        timingLines = 0
        settleLineArtRequest(lineArtSwitchAsked, on: built)
    }

    /// The next frame publishes the rung that runs, and whether it is the one asked for.
    private func settleLineArtRequest(_ asked: LineArtSettings, on running: Stage) {
        if lineArtRequest == asked { lineArtRequest = nil }
        let below = lineArtRung != asked
        sessionDegraded = below
        degraded = below
        firstFrameSent = false
        stateLock.lock(); _isDegraded = below; stateLock.unlock()
        Self.warmLineArtLadder(running.plan, gpu: gpu)
    }

    private func recordFailure(_ error: Error) {
        // The line-art chain's errors are `FrameChain.Failure`, which this did not look through (audit GPU-203).
        if EncodedGPUWork.isBackgroundRefusal(error) {
            if !backgroundRefusalNoted {
                backgroundRefusalNoted = true
                EngineLog.emit("[Upscale] GPU work not permitted in the background, passing frames through",
                               category: .swPlayback)
            }
            return
        }
        consecutiveFailures += 1
        stateLock.lock()
        _stats.failures += 1
        stateLock.unlock()
        if let timeout = error as? MLTimeout, timeout.outstanding > MLScaler.maxAbandoned {
            disable(reason: "too many ML timeouts, \(timeout.outstanding) passes never completed")
            return
        }
        if consecutiveFailures >= Self.maxConsecutiveFailures {
            if stage?.plan.window != nil {
                consecutiveFailures = 0
                refuseWindow(reason: "\(Self.maxConsecutiveFailures) consecutive failures, last: \(error)")
                return
            }
            if error is MLPassFailure, fallBackFromMLFailure(error) { return }
            disable(reason: "\(consecutiveFailures) consecutive failures, last: \(error)")
        }
    }

    /// The ML pass failed `maxConsecutiveFailures` times in a row: run the same plan without it, Lanczos
    /// from the source to the target, instead of switching the stage off, and every later size without it
    /// too. VT super resolution can report support and refuse every pass (an A12 Apple TV on tvOS 27.2,
    /// GitHub's macOS VMs); when it never delivered a frame here, the process stops offering ML factors
    /// (`MLRefusalMemory`). False when that plan switched itself off here before.
    private func fallBackFromMLFailure(_ error: Error) -> Bool {
        guard let stage, stage.plan.scaler == .automatic, stage.plan.mlScale != nil else { return false }
        let plan = stage.plan.withoutMLPass
        guard !UpscaleFailureMemory.contains(plan, frameRate: 1 / frameInterval) else { return false }
        let neverWorked = !mlPassSucceeded
        if neverWorked { MLRefusalMemory.record() }
        mlDropped = true
        sessionDegraded = true
        let reason = "ML pass failed \(consecutiveFailures) times in a row (last: \(error))"
        EngineLog.emit("[Upscale] degraded: \(reason), continuing with Lanczos alone to "
                       + "\(plan.targetWidth)x\(plan.targetHeight)"
                       + (neverWorked ? "; VT super resolution is off for this process" : ""), category: .swPlayback)
        consecutiveFailures = 0
        switchStage(to: plan, reason: reason)
        return true
    }

    private func disable(reason: String) {
        stateLock.lock()
        guard !_isDisabled else { stateLock.unlock(); return }
        _isDisabled = true
        _disabledReason = reason
        let stats = _stats
        let handler = _onEvent
        stateLock.unlock()
        EngineLog.emit(String(format: "[Upscale] disabled: %@ (frames %d, failures %d, mean %.2f ms, max %.2f ms)",
                              reason, stats.framesUpscaled, stats.failures, stats.meanMs, stats.maxMs)
                       + (stats.framesUpscaled > 0 ? " (\(stats.stageMeanMs.breakdown))" : ""),
                       category: .swPlayback)
        handler?(.disabled(reason: reason, stats: stats))
        stage?.release()
        parkedStage?.release()
    }

    // MARK: - Window

    /// Switches the stage to the window the request asks for, or back to the whole frame. With
    /// `processLock` held, before the frame is encoded. A windowed stage builds in a few milliseconds
    /// (Lanczos taps, kernels already compiled), so it is built on this thread; the whole-frame stage stays
    /// built beside it (`parkedStage`).
    ///
    /// Only a Lanczos stage is windowed: the window is a Lanczos pass, and under line art or the ML pass it
    /// would trade the scaler the title asked for against a sharper zoom. Those keep the whole frame and the
    /// compositor zooms it.
    private func applyWindow(input: CVPixelBuffer, picture: PictureRegion) {
        guard let current = stage else { return }
        let wanted: UpscalePlan? = windowRefused || current.plan.scaler != .lanczos ? nil : windowRequest.flatMap { request in
            let sar = Self.pixelAspectRatio(of: input)
            let display = CGSize(width: initialPlan.displayWidth, height: initialPlan.displayHeight)
            return UpscaleRouteDecision.windowPlan(
                source: SourceGeometry(width: picture.width, height: picture.height, sarNum: sar.0, sarDen: sar.1),
                area: request.area, scaling: request.scaling, box: request.outputBox(display: display),
                display: display)
        }
        if let wanted {
            guard current.plan != wanted else { return }
            let whole = current.plan.window == nil ? current : parkedStage
            guard let whole else { return }
            let built: Stage
            do {
                built = try Stage(plan: wanted, gpu: gpu, wholeFrame: whole.plan)
            } catch {
                refuseWindow(reason: "windowed stage not built: \(error)")
                return
            }
            if current !== whole { current.release() }
            parkedStage = whole
            stage = built
            noteWindowSwitch(to: built.plan, from: whole.plan)
        } else if current.plan.window != nil {
            leaveWindow()
        }
    }

    /// Back to the parked whole-frame stage. With `processLock` held.
    private func leaveWindow() {
        guard let windowed = stage, windowed.plan.window != nil, let whole = parkedStage else { return }
        windowed.release()
        parkedStage = nil
        stage = whole
        noteWindowSwitch(to: whole.plan, from: windowed.plan)
    }

    /// A windowed stage that cannot run: the zoom stays the compositor's for the session. Not a failure of
    /// the whole-frame stage, so nothing is remembered and nothing degrades.
    private func refuseWindow(reason: String) {
        windowRefused = true
        EngineLog.emit("[Upscale] window refused (\(reason)): the zoom stays in the compositor", category: .swPlayback)
        leaveWindow()
    }

    private func noteWindowSwitch(to plan: UpscalePlan, from previous: UpscalePlan) {
        recentTimes.removeAll()
        stageFrames = 0
        timingLines = 0
        if let window = plan.window {
            EngineLog.emit("[Upscale] window: \(plan.sourceWidth)x\(plan.sourceHeight) [\(window)] -> "
                           + "\(plan.targetWidth)x\(plan.targetHeight) (Lanczos, one pass; whole frame "
                           + "\(previous.targetWidth)x\(previous.targetHeight))", category: .swPlayback)
        } else {
            EngineLog.emit("[Upscale] window ended: whole frame \(plan.sourceWidth)x\(plan.sourceHeight) -> "
                           + "\(plan.targetWidth)x\(plan.targetHeight)", category: .swPlayback)
        }
        stateLock.lock()
        _deliveredPlan = plan
        let degradedNow = _isDegraded
        let handler = _onEvent
        stateLock.unlock()
        handler?(.window(plan, degraded: degradedNow))
    }
}

// MARK: - Process-wide ML cost

/// ML pass overruns seen in this process: a stage whose ML output is at least as large as a recorded one,
/// at a frame interval no longer, would overrun again, so it starts with Lanczos alone.
enum MLCostMemory {
    struct Overrun: Equatable, Sendable {
        /// The ML pass's output size, which its cost follows.
        var width: Int, height: Int
        var frameInterval: Double
        var meanMs: Double
        var pixels: Int { width * height }

        /// 1% slack, so 24 fps counts as at least as fast as 23.976.
        func covers(pixels other: Int, frameInterval interval: Double) -> Bool {
            other >= pixels && interval <= frameInterval * 1.01
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var overruns: [Overrun] = []

    static func record(_ overrun: Overrun) {
        lock.lock(); defer { lock.unlock() }
        guard !overruns.contains(where: { $0.pixels <= overrun.pixels && $0.frameInterval >= overrun.frameInterval })
        else { return }
        overruns.removeAll { $0.pixels >= overrun.pixels && $0.frameInterval <= overrun.frameInterval }
        overruns.append(overrun)
    }

    /// The overrun covering `plan`'s ML pass, nil for a plan without one.
    static func overrun(covering plan: UpscalePlan, frameInterval: Double) -> Overrun? {
        guard plan.mlScale != nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        return overruns.first { $0.covers(pixels: plan.mlOutputWidth * plan.mlOutputHeight, frameInterval: frameInterval) }
    }

    static func reset() {
        lock.lock(); overruns.removeAll(); lock.unlock()
    }
}

/// Set once VT super resolution failed every pass of a stage in this process: it reported support and
/// then refused, which is a property of the device, so later plans are made without an ML pass.
enum MLRefusalMemory {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _refused = false

    static var refused: Bool { lock.lock(); defer { lock.unlock() }; return _refused }
    static func record() { lock.lock(); _refused = true; lock.unlock() }
    static func reset() { lock.lock(); _refused = false; lock.unlock() }
}

/// Set once EWA Lanczos hung the GPU in this process, so no later plan or stage runs it.
enum EWAFaultMemory {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _faulted = false

    static var faulted: Bool { lock.lock(); defer { lock.unlock() }; return _faulted }
    static func record() { lock.lock(); _faulted = true; lock.unlock() }
    static func reset() { lock.lock(); _faulted = false; lock.unlock() }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
extension FrameUpscaler {
    static func resetEWAFaultMemoryForTesting() { EWAFaultMemory.reset() }
    static func resetMLRefusalMemoryForTesting() { MLRefusalMemory.reset() }
    static func resetMLCostMemoryForTesting() { MLCostMemory.reset() }
    /// Test seam: stands in for the ML output size the fit check sees, so a test can make VT's output
    /// overshoot the target without a device that rounds that way. nil keeps VT's size for that plan, so a
    /// test keys it to a source size no other test uses.
    nonisolated(unsafe) static var mlOutputSizeForTesting: ((UpscalePlan, Int, Int) -> (Int, Int)?)?
    static func resetLineArtCostMemoryForTesting() { LineArtCostMemory.reset() }
    static func resetEWACostMemoryForTesting() { EWACostMemory.reset() }
    static func recordEWAOverrunForTesting(_ plan: UpscalePlan, frameInterval: Double) {
        EWACostMemory.record(plan: plan, settings: plan.ewa ?? EWALanczosSettings(), frameInterval: frameInterval,
                             meanMs: 40)
    }
}

// MARK: - GPU state shared across rebuilds

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private struct UpscaleError: GPUStageFailure, CustomStringConvertible {
    let description: String
    let underlying: Error?
    init(_ description: String, underlying: Error? = nil) {
        self.description = description
        self.underlying = underlying
    }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class GPU {
    let device: MTLDevice
    let queue: MTLCommandQueue
    let io: MetalFrameIO

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let io = MetalFrameIO(device: device)
        else { return nil }
        self.device = device
        self.queue = queue
        self.io = io
    }
}

// MARK: - One plan's processing chain

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class Stage {
    private(set) var plan: UpscalePlan
    private let gpu: GPU
    private var ml: MLScaler?
    /// The `.lineArt` plan's whole processing; nil otherwise.
    private let chain: FrameChain?
    /// The `.lanczos` plan's whole processing; nil otherwise.
    private var lanczos: LanczosPlaneScaler?
    /// The same for a `.lanczos` plan with EWA settings.
    private let ewa: EWAPlaneScaler?
    /// An `.automatic` plan's rest of the way, ML output to target; nil when the ML output is the target.
    private let afterMLScaler: LanczosPlaneScaler?
    private var outputPools: [OSType: CVPixelBufferPool] = [:]
    private var cropPools: [OSType: CVPixelBufferPool] = [:]
    /// What a windowed stage attaches to its frames; nil for a whole-frame stage.
    private let windowTag: UpscaleWindowTag?

    /// A `.lineArt` plan runs the rung `plan.lineArt` names. An `.automatic` plan without an ML pass runs as its `withoutMLPass` Lanczos plan. A windowed
    /// plan names the whole-frame plan it stands in for, whose target is the picture's size on screen.
    init(plan: UpscalePlan, gpu: GPU, wholeFrame: UpscalePlan? = nil) throws {
        self.gpu = gpu
        windowTag = plan.window.map { window in
            let whole = wholeFrame ?? plan
            return UpscaleWindowTag(window: window.normalized(toWidth: plan.sourceWidth, height: plan.sourceHeight),
                                    logicalSize: CGSize(width: whole.targetWidth, height: whole.targetHeight))
        }
        let plan = plan.scaler == .automatic && plan.mlScale == nil ? plan.withoutMLPass : plan
        // EWA that cannot be built (a kernel past the device's thread or threadgroup-memory limits) runs the
        // separable Lanczos-3 instead of costing the stage, and the plan says so, so nothing remembers the
        // EWA plan as a failure.
        var planned = plan
        var built: EWAPlaneScaler?
        if plan.scaler == .lanczos, let settings = plan.ewa {
            do {
                built = try EWAPlaneScaler(device: gpu.device, queue: gpu.queue,
                                           sourceWidth: plan.sourceWidth, sourceHeight: plan.sourceHeight,
                                           targetWidth: plan.targetWidth, targetHeight: plan.targetHeight,
                                           settings: settings)
            } catch {
                EngineLog.emit("[Upscale] EWA Lanczos not built (\(error)), using Lanczos", category: .swPlayback)
                planned.ewa = nil
            }
        }
        self.plan = planned
        if let built {
            ml = nil
            chain = nil
            lanczos = nil
            ewa = built
            afterMLScaler = nil
            return
        }
        ewa = nil
        if plan.scaler == .lanczos {
            ml = nil
            chain = nil
            lanczos = try LanczosPlaneScaler(device: gpu.device, queue: gpu.queue,
                                             sourceWidth: plan.sourceWidth, sourceHeight: plan.sourceHeight,
                                             targetWidth: plan.targetWidth, targetHeight: plan.targetHeight,
                                             window: plan.window)
            afterMLScaler = nil
            return
        }
        lanczos = nil
        if plan.scaler == .lineArt {
            ml = nil
            chain = try FrameChain(device: gpu.device, queue: gpu.queue,
                                   sourceWidth: plan.sourceWidth, sourceHeight: plan.sourceHeight,
                                   targetWidth: plan.targetWidth, targetHeight: plan.targetHeight,
                                   stages: [LineArtStage(settings: plan.lineArt)])
            afterMLScaler = nil
            return
        }
        chain = nil
        guard let mlScale = plan.mlScale else { throw UpscaleError("automatic plan without an ML pass") }
        let ml = try MLScaler(width: plan.sourceWidth, height: plan.sourceHeight, scale: mlScale)
        // VT's output size can differ from the plan's estimate by its own rounding. Lanczos only scales up,
        // so an output past the target on an axis would fail the whole stage; Lanczos alone runs instead.
        let fitted = FrameUpscaler.mlOutputSizeForTesting?(plan, ml.outputWidth, ml.outputHeight)
            ?? (ml.outputWidth, ml.outputHeight)
        guard plan.fitsTarget(mlOutputWidth: fitted.0, height: fitted.1) else {
            ml.end()
            let fallback = plan.withoutMLPass
            EngineLog.emit("[Upscale] ML output \(fitted.0)x\(fitted.1) exceeds the target "
                           + "\(plan.targetWidth)x\(plan.targetHeight), running Lanczos alone", category: .swPlayback)
            self.plan = fallback
            self.ml = nil
            lanczos = try LanczosPlaneScaler(device: gpu.device, queue: gpu.queue,
                                             sourceWidth: fallback.sourceWidth, sourceHeight: fallback.sourceHeight,
                                             targetWidth: fallback.targetWidth, targetHeight: fallback.targetHeight)
            afterMLScaler = nil
            return
        }
        self.ml = ml
        if ml.outputWidth != plan.targetWidth || ml.outputHeight != plan.targetHeight {
            afterMLScaler = try LanczosPlaneScaler(device: gpu.device, queue: gpu.queue,
                                                   sourceWidth: ml.outputWidth, sourceHeight: ml.outputHeight,
                                                   targetWidth: plan.targetWidth, targetHeight: plan.targetHeight,
                                                   io: gpu.io)
        } else {
            afterMLScaler = nil
        }
    }

    deinit { release() }

    func release() { ml?.end() }

    /// Marks `output` with this stage's window, if it has one.
    func tagWindow(on output: CVPixelBuffer) {
        windowTag?.attach(to: output)
    }

    var abandonedMLPasses: Int { ml?.abandonedCount ?? 0 }

    func process(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, frameIndex: Int64,
                 mlTimeout: Double, submit: FrameUpscaler.MLSubmit?,
                 times: inout FrameUpscaler.StageTimes) throws -> CVPixelBuffer {
        let t0 = DispatchTime.now().uptimeNanoseconds
        let encoded = try encode(original, picture: picture, frameIndex: frameIndex, mlTimeout: mlTimeout,
                                 submit: submit, times: &times)
        if let work = encoded.work {
            times.metalGPU = try work.commitAndWait()
            times.metal = elapsedMs(since: t0) - times.copy - times.ml - times.edge - times.attach
        }
        return encoded.output
    }

    /// One frame up to its GPU work, encoded and not committed (AE#957): `PipelinedFrameStage` commits it
    /// and delivers `output` when it completed. `work` is nil when nothing runs on the GPU (an ML output
    /// that is already the target). The output's attachments are already set; they do not depend on the
    /// pixels.
    func encode(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion, frameIndex: Int64,
                mlTimeout: Double, submit: FrameUpscaler.MLSubmit?,
                times: inout FrameUpscaler.StageTimes) throws -> (output: CVPixelBuffer, work: EncodedGPUWork?) {
        if let chain {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let (output, work) = try chain.encode(original, picture: picture)
            times.metal = elapsedMs(since: t0)
            return (attach(to: output, from: original, times: &times), work)
        }
        if let ewa {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let (output, work) = try ewa.encode(original, picture: picture)
            times.metal = elapsedMs(since: t0)
            return (attach(to: output, from: original, times: &times), work)
        }
        if let lanczos {
            let t0 = DispatchTime.now().uptimeNanoseconds
            let (output, work) = try lanczos.encode(original, picture: picture)
            times.metal = elapsedMs(since: t0)
            return (attach(to: output, from: original, times: &times), work)
        }
        guard let ml else { throw UpscaleError("plan has no stage") }
        let input = try cropInput(original, picture: picture, times: &times)
        let mlOut = try ml.process(input, frameIndex: frameIndex, timeout: mlTimeout, submit: submit, times: &times)
        return try encodeAfterML(original, mlOut: mlOut, times: &times)
    }

    /// AE#957: an automatic plan runs its ML pass off the decoder's thread (`startML`, then
    /// `encodeAfterML` from its callback).
    var runsMLOffThread: Bool { ml != nil }

    /// The picture of `original` (its clean aperture), as a buffer of its own when it is smaller.
    func cropInput(_ original: CVPixelBuffer, picture: FrameUpscaler.PictureRegion,
                   times: inout FrameUpscaler.StageTimes) throws -> CVPixelBuffer {
        guard picture.width != CVPixelBufferGetWidth(original) || picture.height != CVPixelBufferGetHeight(original)
        else { return original }
        let format = CVPixelBufferGetPixelFormatType(original)
        let t0 = DispatchTime.now().uptimeNanoseconds
        if cropPools[format] == nil {
            cropPools[format] = try makePool(width: picture.width, height: picture.height, format: format)
        }
        let input = try pooledBuffer(cropPools[format]!)
        try copyPlanes(from: original, to: input, origin: (picture.x, picture.y))
        times.copy += elapsedMs(since: t0)
        return input
    }

    /// Starts this frame's ML pass and returns; `done` runs once, off this thread (see `MLScaler.start`).
    func startML(_ input: CVPixelBuffer, original: CVPixelBuffer, frameIndex: Int64, timeout: Double,
                 submit: FrameUpscaler.MLSubmit?, times: FrameUpscaler.StageTimes,
                 done: @escaping @Sendable (Result<UncheckedSendable<CVPixelBuffer>, Error>, FrameUpscaler.StageTimes) -> Void) {
        guard let ml else { done(.failure(UpscaleError("plan has no ML pass")), times); return }
        ml.start(input, original: original, frameIndex: frameIndex, timeout: timeout, submit: submit,
                 times: times, done: done)
    }

    /// Everything after the ML pass: Lanczos to the target encoded and not committed, or the ML output
    /// itself where it is the target already.
    func encodeAfterML(_ original: CVPixelBuffer, mlOut: CVPixelBuffer,
                       times: inout FrameUpscaler.StageTimes) throws -> (output: CVPixelBuffer, work: EncodedGPUWork?) {
        // The ML pass carries sample values through unchanged, so a buffer format other than the decoder's
        // (420f against 420v) only misnames the range; the output keeps the decoder's. Lanczos reads the
        // planes as they are and writes the decoder's format. Only an ML output that is the target already,
        // with no Lanczos pass, needs a copy to change its format.
        let format = CVPixelBufferGetPixelFormatType(original)
        let source = mlOut
        guard let afterMLScaler else {
            guard CVPixelBufferGetPixelFormatType(mlOut) != format else {
                return (attach(to: mlOut, from: original, times: &times), nil)
            }
            let t0 = DispatchTime.now().uptimeNanoseconds
            let output = try makeOutput(format: format, width: CVPixelBufferGetWidth(mlOut),
                                        height: CVPixelBufferGetHeight(mlOut))
            try copyPlanes(from: mlOut, to: output)
            times.copy += elapsedMs(since: t0)
            return (attach(to: output, from: original, times: &times), nil)
        }
        // Lanczos places the chroma by the buffer's siting tag, and VT's output may carry none.
        for key in [kCVImageBufferChromaLocationTopFieldKey, kCVImageBufferChromaLocationBottomFieldKey] {
            if let tag = CVBufferCopyAttachment(original, key, nil) {
                CVBufferSetAttachment(source, key, tag, .shouldNotPropagate)
            } else {
                CVBufferRemoveAttachment(source, key)
            }
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let picture = FrameUpscaler.PictureRegion(x: 0, y: 0, width: CVPixelBufferGetWidth(source),
                                                  height: CVPixelBufferGetHeight(source))
        let (output, work) = try afterMLScaler.encode(source, picture: picture, outputFormat: format)
        // The ML output lives as long as the work that reads it.
        work.textures?.hold(source)
        times.metal = elapsedMs(since: t0)
        return (attach(to: output, from: original, times: &times), work)
    }

    private func attach(to output: CVPixelBuffer, from original: CVPixelBuffer,
                        times: inout FrameUpscaler.StageTimes) -> CVPixelBuffer {
        let t0 = DispatchTime.now().uptimeNanoseconds
        // The chain's stages may declare a new colour volume; the other paths keep the source's.
        FrameChainOutputAttachments.carry(from: original, to: output, volume: chain?.outputColorVolume ?? .unchanged)
        let square: [String: Int] = [kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String: 1,
                                     kCVImageBufferPixelAspectRatioVerticalSpacingKey as String: 1]
        CVBufferSetAttachment(output, kCVImageBufferPixelAspectRatioKey, square as CFDictionary, .shouldPropagate)
        times.attach = elapsedMs(since: t0)
        return output
    }

    private func makeOutput(format: OSType, width: Int, height: Int) throws -> CVPixelBuffer {
        if outputPools[format] == nil {
            outputPools[format] = try makePool(width: width, height: height, format: format)
        }
        return try pooledBuffer(outputPools[format]!)
    }
}

// MARK: - VT low-latency super resolution

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class MLScaler: @unchecked Sendable {
    let outputWidth: Int
    let outputHeight: Int
    private let processor = VTFrameProcessor()
    private let sourcePool: CVPixelBufferPool
    private let destinationPool: CVPixelBufferPool
    /// Unpadded output, nil when there is no margin to crop.
    private let croppedPool: CVPixelBufferPool?
    private let sourceFormat: OSType
    /// Mirrored source samples per side; an axis without room in VT's size limits keeps 0.
    private let pad: (x: Int, y: Int)
    /// `pad` in output samples.
    private let crop: (x: Int, y: Int)
    private var copiesInput = false
    private var ended = false
    private let abandoned = AbandonedPasses()
    /// AE#957: one pass at a time off the decoder's thread. The low-latency scaler numbers its frames, and
    /// the next frame's Lanczos work must be committed after this one's. Held from `start` until the
    /// callback has handed its frame on (or the pass timed out).
    private let passGate = DispatchSemaphore(value: 1)
    /// Where a pass's callback does its CPU work (crop, edges) and hands the frame on.
    private static let finishQueue = DispatchQueue(label: "AetherEngine.FrameUpscaler.ml", qos: .userInteractive)

    /// Outstanding timed-out passes past which the stage disables itself.
    static let maxAbandoned = 8
    var abandonedCount: Int { abandoned.count }

    init(width: Int, height: Int, scale: Float) throws {
        pad = Self.padding(width: width, height: height, scale: scale)
        crop = (Int((Float(pad.x) * scale).rounded()), Int((Float(pad.y) * scale).rounded()))
        let paddedW = width + 2 * pad.x, paddedH = height + 2 * pad.y
        let config = VTLowLatencySuperResolutionScalerConfiguration(frameWidth: paddedW, frameHeight: paddedH, scaleFactor: scale)
        let src = config.sourcePixelBufferAttributes
        let dst = config.destinationPixelBufferAttributes
        let dstW = (dst[kCVPixelBufferWidthKey as String] as? NSNumber)?.intValue ?? Int((Float(paddedW) * scale).rounded())
        let dstH = (dst[kCVPixelBufferHeightKey as String] as? NSNumber)?.intValue ?? Int((Float(paddedH) * scale).rounded())
        outputWidth = dstW - 2 * crop.x
        outputHeight = dstH - 2 * crop.y
        sourceFormat = (src[kCVPixelBufferPixelFormatTypeKey as String] as? NSNumber)?.uint32Value
            ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        sourcePool = try makePool(attributes: src, width: paddedW, height: paddedH)
        destinationPool = try makePool(attributes: dst, width: dstW, height: dstH)
        croppedPool = pad.x == 0 && pad.y == 0 ? nil : try makePool(attributes: dst, width: outputWidth, height: outputHeight)
        try processor.startSession(configuration: config)
    }

    deinit { end() }

    /// `mlEdgePad` on each axis whose padded size VT still takes at `scale`, preferring both, then the
    /// taller margin's axis. A margin whose output size is odd would split a chroma sample, so it is left off.
    static func padding(width: Int, height: Int, scale: Float) -> (x: Int, y: Int) {
        let p = mlEdgePad
        guard (Float(p) * scale).rounded() == Float(p) * scale, Int(Float(p) * scale) % 2 == 0 else { return (0, 0) }
        let candidates = [(p, p), (0, p), (p, 0)].filter { width > 2 * $0.0 && height > 2 * $0.1 }
        for (x, y) in candidates
        where FrameUpscaler.mlScaleFactors(width + 2 * x, height + 2 * y).contains(scale) {
            return (x, y)
        }
        return (0, 0)
    }

    /// Off the decode thread: after timed-out passes VT may be wedged, and nothing waits for the session to end.
    func end() {
        guard !ended else { return }
        ended = true
        let processor = UncheckedSendable(processor)
        DispatchQueue.global(qos: .utility).async { processor.value.endSession() }
    }

    func process(_ input: CVPixelBuffer, frameIndex: Int64, timeout: Double,
                 submit: FrameUpscaler.MLSubmit?, times: inout FrameUpscaler.StageTimes) throws -> CVPixelBuffer {
        if !copiesInput, croppedPool == nil, CVPixelBufferGetPixelFormatType(input) == sourceFormat,
           CVPixelBufferGetIOSurface(input) != nil {
            do {
                return try run(input, original: input, frameIndex: frameIndex, timeout: timeout, submit: submit, times: &times)
            } catch let error as MLTimeout {
                throw error
            } catch where EncodedGPUWork.isBackgroundRefusal(error) {
                throw error
            } catch {
                copiesInput = true
                EngineLog.emit("[Upscale] ML scaler refused the decoder buffer (\(error)), copying input from now on",
                               category: .swPlayback)
            }
        }
        let t0 = DispatchTime.now().uptimeNanoseconds
        let copy = try pooledBuffer(sourcePool)
        try copyPlanes(from: input, to: copy, mirroring: pad)
        times.copy += elapsedMs(since: t0)
        return try run(copy, original: input, frameIndex: frameIndex, timeout: timeout, submit: submit, times: &times)
    }

    /// AE#957: `process` off the calling thread. Waits only for the pass before (bounded by `timeout`),
    /// starts this one and returns. `done` runs once, on `finishQueue`, with the output or the error: an
    /// `MLTimeout` when VT did not answer in `timeout`, whose buffers stay out of the pools until it does.
    /// `done` must hand the frame on (and commit its GPU work) before it returns: the next pass starts then.
    func start(_ input: CVPixelBuffer, original: CVPixelBuffer, frameIndex: Int64, timeout: Double,
               submit: FrameUpscaler.MLSubmit?, times: FrameUpscaler.StageTimes,
               done: @escaping @Sendable (Result<UncheckedSendable<CVPixelBuffer>, Error>, FrameUpscaler.StageTimes) -> Void) {
        guard passGate.wait(timeout: .now() + timeout) == .success else {
            done(.failure(MLTimeout(seconds: timeout, outstanding: abandoned.count)), times)
            return
        }
        let direct = !copiesInput && croppedPool == nil && CVPixelBufferGetPixelFormatType(input) == sourceFormat
            && CVPixelBufferGetIOSurface(input) != nil
        launch(UncheckedSendable(input), original: UncheckedSendable(original), direct: direct, frameIndex: frameIndex,
               timeout: timeout, submit: submit, times: times, done: done)
    }

    private func launch(_ input: UncheckedSendable<CVPixelBuffer>, original: UncheckedSendable<CVPixelBuffer>,
                        direct: Bool, frameIndex: Int64, timeout: Double, submit: FrameUpscaler.MLSubmit?,
                        times: FrameUpscaler.StageTimes,
                        done: @escaping @Sendable (Result<UncheckedSendable<CVPixelBuffer>, Error>, FrameUpscaler.StageTimes) -> Void) {
        var times = times
        let source: CVPixelBuffer, destination: CVPixelBuffer, params: VTLowLatencySuperResolutionScalerParameters
        do {
            if direct {
                source = input.value
            } else {
                let t0 = DispatchTime.now().uptimeNanoseconds
                source = try pooledBuffer(sourcePool)
                try copyPlanes(from: input.value, to: source, mirroring: pad)
                times.copy += elapsedMs(since: t0)
            }
            destination = try pooledBuffer(destinationPool)
            let pts = CMTime(value: frameIndex, timescale: 600)
            guard let sf = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: pts),
                  let df = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: pts)
            else { throw UpscaleError("VTFrameProcessorFrame refused a buffer") }
            params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: sf, destinationFrame: df)
        } catch {
            passGate.signal()
            done(.failure(error), times)
            return
        }
        // The callbacks below run on other queues, so they get a constant copy of the copy stage's timing.
        let launchTimes = times
        let pass = AsyncPass()
        let retrySubmit = UncheckedSendable(submit)
        let buffers = UncheckedSendable((source, destination))
        let abandoned = abandoned
        let gate = passGate
        let t0 = DispatchTime.now().uptimeNanoseconds
        let callback: @Sendable (Error?) -> Void = { [self] error in
            let (first, abandonedID) = pass.finish()
            guard first else {
                // The pass answered after its timeout: its buffers may go back to the pools.
                if let abandonedID { abandoned.remove(abandonedID) }
                return
            }
            Self.finishQueue.async { [self] in
                var times = launchTimes
                times.ml += elapsedMs(since: t0)
                if let error {
                    if direct, !EncodedGPUWork.isBackgroundRefusal(error) {
                        // As in `process`: VT may refuse the decoder's buffer; copy it from now on.
                        copiesInput = true
                        EngineLog.emit("[Upscale] ML scaler refused the decoder buffer (\(error)), copying input from now on",
                                       category: .swPlayback)
                        launch(input, original: original, direct: false, frameIndex: frameIndex, timeout: timeout,
                               submit: retrySubmit.value, times: times, done: done)
                        return
                    }
                    gate.signal()
                    done(.failure(EncodedGPUWork.isBackgroundRefusal(error) ? error : MLPassFailure(underlying: error)), times)
                    return
                }
                let result: Result<UncheckedSendable<CVPixelBuffer>, Error>
                let t1 = DispatchTime.now().uptimeNanoseconds
                do {
                    result = .success(UncheckedSendable(try finishOutput(buffers.value.1, original: original.value)))
                } catch {
                    result = .failure(error)
                }
                times.edge = elapsedMs(since: t1)
                done(result, times)
                gate.signal()
            }
        }
        if let submit {
            submit(params) { callback($0) }
        } else {
            processor.process(parameters: params) { _, error in callback(error) }
        }
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + timeout) {
            // VT may still write these later: keep them out of the pools until it calls back.
            guard pass.timeOut({ abandoned.insert(buffers.value.0, buffers.value.1) }) else { return }
            gate.signal()
            done(.failure(MLTimeout(seconds: timeout, outstanding: abandoned.count)), launchTimes)
        }
    }

    /// The pass's destination without its margin, with its edge band rescaled on every side (AE#846).
    private func finishOutput(_ destination: CVPixelBuffer, original: CVPixelBuffer) throws -> CVPixelBuffer {
        var output = destination
        if let croppedPool {
            output = try pooledBuffer(croppedPool)
            try copyPlanes(from: destination, to: output, origin: crop)
        }
        try rescaleEdges(of: output, from: original)
        return output
    }

    private func run(_ source: CVPixelBuffer, original: CVPixelBuffer, frameIndex: Int64, timeout: Double,
                     submit: FrameUpscaler.MLSubmit?, times: inout FrameUpscaler.StageTimes) throws -> CVPixelBuffer {
        let t0 = DispatchTime.now().uptimeNanoseconds
        var mlTimed = false
        defer { if !mlTimed { times.ml += elapsedMs(since: t0) } }
        let destination = try pooledBuffer(destinationPool)
        let pts = CMTime(value: frameIndex, timescale: 600)
        guard let sf = VTFrameProcessorFrame(buffer: source, presentationTimeStamp: pts),
              let df = VTFrameProcessorFrame(buffer: destination, presentationTimeStamp: pts)
        else { throw UpscaleError("VTFrameProcessorFrame refused a buffer") }
        let params = VTLowLatencySuperResolutionScalerParameters(sourceFrame: sf, destinationFrame: df)
        let done = Completion()
        if let submit {
            submit(params) { done.finish($0) }
        } else {
            processor.process(parameters: params) { _, error in done.finish(error) }
        }
        guard let result = done.wait(timeout: timeout) else {
            // VT may still write these later: keep them out of the pools until it calls back.
            let abandoned = abandoned
            let id = abandoned.insert(source, destination)
            if !done.abandon(onLateFinish: { abandoned.remove(id) }) { abandoned.remove(id) }
            throw MLTimeout(seconds: timeout, outstanding: abandoned.count)
        }
        if let error = result {
            throw EncodedGPUWork.isBackgroundRefusal(error) ? error : MLPassFailure(underlying: error)
        }
        times.ml += elapsedMs(since: t0)
        mlTimed = true
        let t1 = DispatchTime.now().uptimeNanoseconds
        defer { times.edge = elapsedMs(since: t1) }
        return try finishOutput(destination, original: original)
    }
}

/// VT super resolution rings in the outer samples of its output, as if it padded the frame with zeros
/// (measured up to 147 code values on a flat field at 1.5x). The source therefore gets this many mirrored
/// samples on each side and the scaled margin is cropped off again, so the ringing falls in the discarded part.
let mlEdgePad = 16

/// The outer output samples (half in chroma) on every side are a bilinear scale of the source. Where VT's size
/// limit leaves no room for the margin (1280 wide at 1.5x) this hides the ringing, past it that stays within 4
/// code values. Everywhere else it hides the dark half-lines at a DVD's frame edge, which the ML pass sharpens
/// into a bright line three rows in (156 on a 126 field, AE#846); the band reaches past it.
let mlEdgeBand = 8

/// Rewrites the `mlEdgeBand` outer columns and/or rows of `output` with a bilinear scale of `source`.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private func rescaleEdges(of output: CVPixelBuffer, from source: CVPixelBuffer) throws {
    CVPixelBufferLockBaseAddress(source, .readOnly)
    CVPixelBufferLockBaseAddress(output, [])
    defer {
        CVPixelBufferUnlockBaseAddress(output, [])
        CVPixelBufferUnlockBaseAddress(source, .readOnly)
    }
    for plane in 0..<2 {
        guard let s = CVPixelBufferGetBaseAddressOfPlane(source, plane)?.assumingMemoryBound(to: UInt8.self),
              let d = CVPixelBufferGetBaseAddressOfPlane(output, plane)?.assumingMemoryBound(to: UInt8.self)
        else { throw UpscaleError("plane \(plane) has no base address") }
        let channels = plane == 0 ? 1 : 2
        let band = plane == 0 ? mlEdgeBand : mlEdgeBand / 2
        let sw = CVPixelBufferGetWidthOfPlane(source, plane), sh = CVPixelBufferGetHeightOfPlane(source, plane)
        let w = CVPixelBufferGetWidthOfPlane(output, plane), h = CVPixelBufferGetHeightOfPlane(output, plane)
        let sStride = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
        let dStride = CVPixelBufferGetBytesPerRowOfPlane(output, plane)
        guard w > 2 * band, h > 2 * band else { continue }
        let xs = BilinearTaps(count: w, source: sw, step: channels)
        let ys = BilinearTaps(count: h, source: sh, step: sStride)
        defer { xs.deallocate(); ys.deallocate() }
        var y = 0
        while y < h {
            let r0 = UnsafePointer(s + ys.i0[y]), r1 = UnsafePointer(s + ys.i1[y]), out = d + y * dStride
            if y < band || y >= h - band {
                bilinearSpan(out, r0, r1, ay: ys.a[y], xs, from: 0, to: w, channels: channels)
            } else {
                bilinearSpan(out, r0, r1, ay: ys.a[y], xs, from: 0, to: band, channels: channels)
                bilinearSpan(out, r0, r1, ay: ys.a[y], xs, from: w - band, to: w, channels: channels)
            }
            y += 1
        }
    }
}

/// Source taps of a bilinear scale from `source` to `count` samples, centres aligned and clamped to the edge,
/// as offsets of `step` per sample.
///
/// Raw pointers and `while` loops here and in `bilinearSpan`, because a host's Debug build compiles the
/// engine without optimisation. With tuple arrays and range loops the edge band took 18.8 ms per 1080p frame
/// there on an M1 (0.18 ms optimised), enough to put a 60 fps upscale over budget by itself (AE#1097).
/// This form takes 2 ms unoptimised and writes the same bytes.
private struct BilinearTaps {
    let i0: UnsafeMutablePointer<Int>, i1: UnsafeMutablePointer<Int>, a: UnsafeMutablePointer<Float>

    init(count: Int, source: Int, step: Int) {
        i0 = .allocate(capacity: count)
        i1 = .allocate(capacity: count)
        a = .allocate(capacity: count)
        let f = Double(source) / Double(count)
        var i = 0
        while i < count {
            let p = min(max((Double(i) + 0.5) * f - 0.5, 0), Double(source - 1))
            let k = Int(p)
            i0[i] = k * step
            i1[i] = min(k + 1, source - 1) * step
            a[i] = Float(p - Double(k))
            i += 1
        }
    }

    func deallocate() {
        i0.deallocate()
        i1.deallocate()
        a.deallocate()
    }
}

/// Output samples `x0..<x1` of one row, between source rows `r0` and `r1` at `ay`.
private func bilinearSpan(_ out: UnsafeMutablePointer<UInt8>, _ r0: UnsafePointer<UInt8>, _ r1: UnsafePointer<UInt8>,
                          ay: Float, _ xs: BilinearTaps, from x0: Int, to x1: Int, channels: Int) {
    var x = x0
    while x < x1 {
        let a0 = xs.i0[x], a1 = xs.i1[x], ax = xs.a[x]
        var c = 0
        while c < channels {
            let p00 = Float(r0[a0 + c]), p01 = Float(r0[a1 + c])
            let p10 = Float(r1[a0 + c]), p11 = Float(r1[a1 + c])
            let top = p00 + (p01 - p00) * ax
            let bottom = p10 + (p11 - p10) * ax
            out[x * channels + c] = UInt8(top + (bottom - top) * ay + 0.5)
            c += 1
        }
        x += 1
    }
}

private func elapsedMs(since start: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
}


@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class Completion: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var error: Error?
    private var finished = false
    private var onLateFinish: (@Sendable () -> Void)?
    func finish(_ error: Error?) {
        lock.lock()
        self.error = error
        finished = true
        let late = onLateFinish
        onLateFinish = nil
        lock.unlock()
        semaphore.signal()
        late?()
    }
    /// After a timed-out wait: `onLateFinish` runs when the pass completes. False when it already has.
    func abandon(onLateFinish: @escaping @Sendable () -> Void) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !finished else { return false }
        self.onLateFinish = onLateFinish
        return true
    }
    /// nil on timeout, else `.some(error)`.
    func wait(timeout: Double) -> Error?? {
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        lock.lock(); defer { lock.unlock() }
        return .some(error)
    }
}

/// One value handed from another thread to a waiting one.
private final class SyncBox<Value>: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private var value: Value?
    func put(_ value: Value) { self.value = value; semaphore.signal() }
    func take() -> Value { semaphore.wait(); return value! }
}

/// AE#957: an ML pass started off the decoder's thread, raced by its timeout. The first of the two wins.
private final class AsyncPass: @unchecked Sendable {
    private let lock = NSLock()
    private var state = 0  // 0 pending, 1 finished, 2 timed out
    private var abandonedID: Int?
    /// VT called back: true when it was in time, else the abandoned buffers' id to release.
    func finish() -> (first: Bool, abandonedID: Int?) {
        lock.lock(); defer { lock.unlock() }
        guard state == 0 else { return (false, abandonedID) }
        state = 1
        return (true, nil)
    }
    /// The timeout fired first: `abandon` parks the buffers, under the lock, so a late callback finds them.
    func timeOut(_ abandon: () -> Int) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard state == 0 else { return false }
        state = 2
        abandonedID = abandon()
        return true
    }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private final class AbandonedPasses: @unchecked Sendable {
    private let lock = NSLock()
    private var nextID = 0
    private var buffers: [Int: (CVPixelBuffer, CVPixelBuffer)] = [:]
    var count: Int { lock.lock(); defer { lock.unlock() }; return buffers.count }
    func insert(_ source: CVPixelBuffer, _ destination: CVPixelBuffer) -> Int {
        lock.lock(); defer { lock.unlock() }
        nextID += 1
        buffers[nextID] = (source, destination)
        return nextID
    }
    func remove(_ id: Int) { lock.lock(); buffers[id] = nil; lock.unlock() }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
/// VT's ML pass returned an error (not a timeout, not a background refusal): three in a row fall back
/// to Lanczos alone (`fallBackFromMLFailure`).
private struct MLPassFailure: Error, CustomStringConvertible {
    let underlying: Error
    var description: String { "ML pass failed: \(underlying)" }
}

private struct MLTimeout: Error, CustomStringConvertible {
    let seconds: Double
    let outstanding: Int
    var description: String { String(format: "ML pass did not complete within %.0f ms", seconds * 1000) }
}

// MARK: - Buffers

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
func makePool(width: Int, height: Int, format: OSType) throws -> CVPixelBufferPool {
    try makePool(attributes: [kCVPixelBufferPixelFormatTypeKey as String: format], width: width, height: height)
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private func makePool(attributes: [String: Any], width: Int, height: Int) throws -> CVPixelBufferPool {
    try MetalFrameIO.makePixelBufferPool(attributes: attributes, width: width, height: height) { UpscaleError($0) }
}

@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
func pooledBuffer(_ pool: CVPixelBufferPool) throws -> CVPixelBuffer {
    try MetalFrameIO.allocatePooledBuffer(pool) { UpscaleError($0) }
}

/// Plane-by-plane copy of `dst`'s size from `src` at `origin` (even), 8-bit bi-planar; the values carry over as is.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private func copyPlanes(from src: CVPixelBuffer, to dst: CVPixelBuffer, origin: (x: Int, y: Int) = (0, 0)) throws {
    guard origin.x % 2 == 0, origin.y % 2 == 0,
          CVPixelBufferGetWidth(src) >= origin.x + CVPixelBufferGetWidth(dst),
          CVPixelBufferGetHeight(src) >= origin.y + CVPixelBufferGetHeight(dst),
          CVPixelBufferGetPlaneCount(src) == 2, CVPixelBufferGetPlaneCount(dst) == 2
    else { throw UpscaleError("plane copy between mismatched buffers") }
    CVPixelBufferLockBaseAddress(src, .readOnly)
    CVPixelBufferLockBaseAddress(dst, [])
    defer {
        CVPixelBufferUnlockBaseAddress(dst, [])
        CVPixelBufferUnlockBaseAddress(src, .readOnly)
    }
    for plane in 0..<2 {
        guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane),
              let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane)
        else { throw UpscaleError("plane \(plane) has no base address") }
        let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
        let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
        let shift = plane == 0 ? 0 : 1
        let rowBytes = CVPixelBufferGetWidthOfPlane(dst, plane) * (plane == 0 ? 1 : 2)
        let from = s + (origin.y >> shift) * sStride + (origin.x >> shift) * (plane == 0 ? 1 : 2)
        for row in 0..<CVPixelBufferGetHeightOfPlane(dst, plane) {
            memcpy(d + row * dStride, from + row * sStride, rowBytes)
        }
    }
}

/// `copyPlanes` into a buffer `pad` samples (even) larger on each side, the margin mirrored about the edge sample.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
private func copyPlanes(from src: CVPixelBuffer, to dst: CVPixelBuffer, mirroring pad: (x: Int, y: Int)) throws {
    guard pad.x != 0 || pad.y != 0 else { return try copyPlanes(from: src, to: dst) }
    guard pad.x % 2 == 0, pad.y % 2 == 0,
          CVPixelBufferGetWidth(dst) == CVPixelBufferGetWidth(src) + 2 * pad.x,
          CVPixelBufferGetHeight(dst) == CVPixelBufferGetHeight(src) + 2 * pad.y,
          CVPixelBufferGetPlaneCount(src) == 2, CVPixelBufferGetPlaneCount(dst) == 2
    else { throw UpscaleError("mirrored copy between mismatched buffers") }
    CVPixelBufferLockBaseAddress(src, .readOnly)
    CVPixelBufferLockBaseAddress(dst, [])
    defer {
        CVPixelBufferUnlockBaseAddress(dst, [])
        CVPixelBufferUnlockBaseAddress(src, .readOnly)
    }
    for plane in 0..<2 {
        guard let s = CVPixelBufferGetBaseAddressOfPlane(src, plane),
              let d = CVPixelBufferGetBaseAddressOfPlane(dst, plane)
        else { throw UpscaleError("plane \(plane) has no base address") }
        let bytes = plane == 0 ? 1 : 2
        let px = plane == 0 ? pad.x : pad.x / 2, py = plane == 0 ? pad.y : pad.y / 2
        let w = CVPixelBufferGetWidthOfPlane(src, plane), h = CVPixelBufferGetHeightOfPlane(src, plane)
        let sStride = CVPixelBufferGetBytesPerRowOfPlane(src, plane)
        let dStride = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
        guard w > px, h > py else { throw UpscaleError("plane \(plane) smaller than its margin") }
        for row in 0..<(h + 2 * py) {
            let sy = row < py ? py - row : (row >= h + py ? 2 * (h - 1) - (row - py) : row - py)
            let from = s + sy * sStride, to = d + row * dStride
            memcpy(to + px * bytes, from, w * bytes)
            for x in 0..<px {
                memcpy(to + (px - 1 - x) * bytes, from + (x + 1) * bytes, bytes)
                memcpy(to + (px + w + x) * bytes, from + (w - 2 - x) * bytes, bytes)
            }
        }
    }
}

// MARK: - Benchmark

/// One plan's stage built as playback builds it (VT session, Lanczos, line-art chain), for
/// `PerFrameBenchmark`: the bench times what a frame really costs, not a copy of the stage.
@available(tvOS 26, iOS 26, macOS 26, visionOS 26, *)
final class UpscaleBenchmarkStage {
    /// The plan the stage runs, as built (an automatic plan without an ML pass runs as Lanczos).
    let plan: UpscalePlan
    private let stage: Stage
    private var frameIndex: Int64 = 0

    init(plan: UpscalePlan) throws {
        guard let gpu = GPU() else { throw UpscaleError("no Metal device") }
        stage = try Stage(plan: plan, gpu: gpu)
        self.plan = stage.plan
    }

    /// Runs one frame through the stage and returns its step times. `mlTimeout` is generous: a bench
    /// waits for the ML pass instead of dropping it as playback does.
    func process(_ frame: CVPixelBuffer, mlTimeout: Double = 1) throws -> FrameUpscaler.StageTimes {
        frameIndex += 1
        var times = FrameUpscaler.StageTimes()
        _ = try stage.process(frame, picture: FrameUpscaler.pictureRegion(of: frame), frameIndex: frameIndex,
                              mlTimeout: mlTimeout, submit: nil, times: &times)
        return times
    }
}

private func fourCC(_ code: OSType) -> String {
    let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
    return bytes.allSatisfy { $0 >= 32 && $0 < 127 } ? String(decoding: bytes, as: UTF8.self) : String(code)
}
#endif
