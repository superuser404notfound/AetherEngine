import Foundation
import CoreMedia
import CoreVideo
import Metal

/// One frame's GPU work, encoded and not yet committed. `PipelinedFrameStage` adds its completion handler
/// and commits it; a synchronous caller commits and waits. `finish()` reads the result once the work
/// completed: the GPU time in milliseconds, or the command buffer's error.
struct EncodedGPUWork: @unchecked Sendable {
    let commandBuffer: MTLCommandBuffer
    /// The plane textures the work reads and writes and the texture cache they came from, held until it
    /// is done: the stage may drop its own cache while the work is still on the GPU (audit GPU-201).
    let textures: MetalTextureLease?
    let failure: (MTLCommandBufferStatus, Error?) -> Error

    /// `forcedError` stands in for the command buffer's own error (the stages' test seam).
    func finish(forcedError: Error? = nil) throws -> Double {
        withExtendedLifetime(textures) {}
        if let forcedError { throw failure(.error, forcedError) }
        guard commandBuffer.status == .completed else { throw failure(commandBuffer.status, commandBuffer.error) }
        return max(0, (commandBuffer.gpuEndTime - commandBuffer.gpuStartTime) * 1000)
    }

    /// A command buffer refused because the app is in the background (iOS), looked for through the
    /// stages' own wrappers: not a fault of the stage, so no stage counts it as a failure (audit GPU-203).
    static func isBackgroundRefusal(_ error: Error) -> Bool {
        if let wrapped = error as? GPUStageFailure, let underlying = wrapped.underlying {
            return isBackgroundRefusal(underlying)
        }
        let ns = error as NSError
        return ns.domain == MTLCommandBufferErrorDomain && ns.code == Int(MTLCommandBufferError.Code.notPermitted.rawValue)
    }

    /// The GPU itself failed: a command buffer that ran too long or faulted, or one discarded while the GPU
    /// recovered from that. Looked for through the stages' own wrappers, as above.
    static func isGPUFault(_ error: Error) -> Bool {
        if let wrapped = error as? GPUStageFailure, let underlying = wrapped.underlying {
            return isGPUFault(underlying)
        }
        let ns = error as NSError
        let faults: [MTLCommandBufferError.Code] = [.internal, .timeout, .pageFault, .accessRevoked]
        return ns.domain == MTLCommandBufferErrorDomain && faults.contains { Int($0.rawValue) == ns.code }
    }

    /// Commits and waits on the calling thread, as the stages did before the pipeline.
    func commitAndWait() throws -> Double {
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return try finish()
    }
}

/// AE#957: a per-frame GPU stage (the upscaler, the tone map, any later frame chain) with up to `depth`
/// frames on the GPU at once, delivered in the order they came in.
///
/// A stage that commits one frame and waits for it leaves the GPU idle between frames. On an A12 Apple TV,
/// MetalFX 720p to 2160p took 17.7 ms per frame one at a time and 9.9 ms with two in flight (three gave
/// nothing more), measured 2026-11-15. So the decoder's frame handler hands each frame to `submit`, which
/// encodes it, commits it and returns; the frame is delivered from `deliveryQueue` when its work completed.
///
/// - Order: frames leave in `submit` order, pass-through frames included.
/// - Back-pressure: `submit` waits while `depth` frames are not yet delivered.
/// - Flush and end of stream: the host calls `settle()` right after every decoder flush or drain, so what
///   is still on the GPU is delivered before the renderer flushes or drains, as when the stage waited.
/// - Seeks: `submit` takes the frame's generation (`stamp`, the generation the packet was read under) and
///   a frame is delivered only while `isCurrent` holds for it. Checking at delivery alone is not enough:
///   by then the demux loop may have moved its generation on to the new position, and a frame from
///   before the seek would pass (AE#491).
/// - Budget: `begin`'s completion gets the time the frame held the decoder's thread (waiting for a free
///   slot, then encoding). In steady state that is the stage's cost per frame, the number its overrun
///   check must compare with the frame interval.
final class PipelinedFrameStage: @unchecked Sendable {

    /// What a stage did with one frame.
    enum Begun {
        /// Deliver the original frame.
        case passThrough
        /// Deliver this buffer; nothing is on the GPU.
        case ready(CVPixelBuffer)
        /// Deliver what `complete` returns once `work` completed (nil: the original frame). `complete` gets
        /// the hold time in milliseconds and runs on a Metal completion thread.
        case gpu(EncodedGPUWork, complete: @Sendable (_ holdMs: Double) -> CVPixelBuffer?)
        /// The stage's first step runs off the submitting thread (the VideoToolbox ML pass). `start` is called
        /// on the submitting thread right after `begin`, may wait there for the step before (back-pressure),
        /// and returns once this frame's step is under way. It calls `resume` once, from any thread, with
        /// what to do next; a `.later` there delivers the original frame.
        case later(_ start: (_ resume: @escaping @Sendable (Begun) -> Void) -> Void)
        /// Deliver nothing: the stage could not produce the frame, and the original is no picture to show
        /// (the software decoder's conversion target, which nothing wrote). Its slot frees as a delivery's
        /// would. From `begin` or from a `.later` step's `resume`.
        case drop
    }

    /// Two frames in flight: the A12 measurement above.
    static let defaultDepth = 2
    /// How long `settle()` waits for the frames in flight before it gives up (logged). The host calls it
    /// on the main actor in stop, a DVR rewind and the video recoveries, so it stays short; a frame that
    /// misses it is still dropped by its generation after a seek.
    static let settleTimeout = 0.5

    let depth: Int
    /// `settleTimeout` unless a test needs `settle()` to outlast a slow runner: the settle test holds a
    /// frame for a 200 ms window and then releases it, and on a loaded CI runner that took past 0.5 s,
    /// so `settle()` gave up first and the test read the timeout as an early return.
    let settleTimeout: Double
    private let deliver: DecodedFrameHandler
    /// What a frame the stage passed through becomes before it is delivered: the copy out of FFmpeg's
    /// pool for a frame the decoder handed over uncopied (`PoolFrameCopier`). Nil drops the frame.
    private let passThroughCopy: (CVPixelBuffer) -> CVPixelBuffer?
    /// What keeps a submitted buffer from being reused until the frame is delivered (`PoolFrameCopier`'s
    /// hold for a deinterlace graph frame); kept by the frame's entry and let go in `hand`.
    private let takeHold: (CVPixelBuffer) -> AnyObject?
    private let begin: (CVPixelBuffer, CMTime, Data?) -> Begun
    private let stamp: @Sendable () -> UInt64
    private let isCurrent: @Sendable (UInt64) -> Bool
    private let slots: DispatchSemaphore
    private let undelivered = DispatchGroup()
    private let deliveryQueue = DispatchQueue(label: "AetherEngine.PipelinedFrameStage.delivery", qos: .userInteractive)
    private let lock = NSLock()
    private var entries: [Entry] = []
    /// True while `drain` delivers entries it already took off `entries`.
    private var delivering = false

    private final class Entry: @unchecked Sendable {
        let original: CVPixelBuffer
        let pts: CMTime
        let hdr10Plus: Data?
        let generation: UInt64
        /// Let go in `hand`, once the frame was delivered or dropped; only `submit` and `hand` touch it.
        var hold: AnyObject?
        var output: CVPixelBuffer?
        var done = false
        /// Set by `.drop`: the frame frees its slot without reaching `deliver`.
        var dropped = false
        /// When the frame let go of the submitting thread (uptime ns), under the pipeline's lock.
        var released: UInt64?
        init(original: CVPixelBuffer, pts: CMTime, hdr10Plus: Data?, generation: UInt64) {
            self.original = original
            self.pts = pts
            self.hdr10Plus = hdr10Plus
            self.generation = generation
        }
    }

    /// `deliver` is the decoder's own frame handler; `begin` runs on the submitting thread. `stamp` reads
    /// the generation a frame was decoded under, `isCurrent` says whether a generation is still live.
    init(depth: Int = defaultDepth,
         settleTimeout: Double = PipelinedFrameStage.settleTimeout,
         stamp: @escaping @Sendable () -> UInt64 = { 0 },
         isCurrent: @escaping @Sendable (UInt64) -> Bool = { _ in true },
         deliver: @escaping DecodedFrameHandler,
         passThroughCopy: @escaping (CVPixelBuffer) -> CVPixelBuffer? = { $0 },
         takeHold: @escaping (CVPixelBuffer) -> AnyObject? = { _ in nil },
         begin: @escaping (CVPixelBuffer, CMTime, Data?) -> Begun) {
        self.depth = max(1, depth)
        self.passThroughCopy = passThroughCopy
        self.takeHold = takeHold
        self.settleTimeout = settleTimeout
        self.deliver = deliver
        self.begin = begin
        self.stamp = stamp
        self.isCurrent = isCurrent
        slots = DispatchSemaphore(value: self.depth)
    }

    /// The frame handler to give the decoder.
    var frameHandler: DecodedFrameHandler {
        { [self] buffer, pts, hdr10Plus in submit(buffer, pts: pts, hdr10Plus: hdr10Plus) }
    }

    func submit(_ buffer: CVPixelBuffer, pts: CMTime, hdr10Plus: Data?) {
        // A frame decoded from a packet read before a seek never reaches the GPU.
        let generation = stamp()
        guard isCurrent(generation) else { return }
        let start = DispatchTime.now().uptimeNanoseconds
        slots.wait()
        undelivered.enter()
        let entry = Entry(original: buffer, pts: pts, hdr10Plus: hdr10Plus, generation: generation)
        entry.hold = takeHold(buffer)
        lock.lock()
        // Nothing ahead of it: a frame that needs no GPU goes out on this thread, as without the pipeline.
        let alone = entries.isEmpty && !delivering
        entries.append(entry)
        lock.unlock()

        switch begin(buffer, pts, hdr10Plus) {
        case .passThrough:
            finish(entry, output: nil, inline: alone)
        case let .ready(output):
            finish(entry, output: output, inline: alone)
        case .drop:
            finish(entry, output: nil, inline: alone, dropped: true)
        case let .gpu(work, complete):
            release(entry)
            commit(entry, work, complete: complete, start: start)
        case let .later(startStep):
            startStep { [self] next in
                switch next {
                case .passThrough, .later: finish(entry, output: nil, inline: false)
                case let .ready(output): finish(entry, output: output, inline: false)
                case .drop: finish(entry, output: nil, inline: false, dropped: true)
                case let .gpu(work, complete): commit(entry, work, complete: complete, start: start)
                }
            }
            release(entry)
        }
    }

    private func release(_ entry: Entry) {
        lock.lock(); entry.released = DispatchTime.now().uptimeNanoseconds; lock.unlock()
    }

    /// Commits `work`; its completion delivers the frame with the time it held the submitting thread. A
    /// `.later` frame whose step resumed before `start` returned counts until its completion instead.
    private func commit(_ entry: Entry, _ work: EncodedGPUWork,
                        complete: @escaping @Sendable (Double) -> CVPixelBuffer?, start: UInt64) {
        work.commandBuffer.addCompletedHandler { [self] _ in
            lock.lock(); let released = entry.released ?? DispatchTime.now().uptimeNanoseconds; lock.unlock()
            finish(entry, output: complete(Double(released - start) / 1_000_000), inline: false)
        }
        work.commandBuffer.commit()
    }

    /// Delivers every frame still in flight, then returns. Call it after a decoder flush or drain, never
    /// from the delivery itself.
    func settle() {
        if undelivered.wait(timeout: .now() + settleTimeout) == .timedOut {
            lock.lock(); let left = entries.count; lock.unlock()
            EngineLog.emit("[FramePipeline] settle: \(left) frame(s) still in flight after "
                           + "\(settleTimeout) s", category: .swPlayback)
        }
    }

    /// Frames submitted and not yet delivered.
    var inFlight: Int { lock.lock(); defer { lock.unlock() }; return entries.count }

    private func finish(_ entry: Entry, output: CVPixelBuffer?, inline: Bool, dropped: Bool = false) {
        lock.lock()
        entry.output = output
        entry.dropped = dropped
        entry.done = true
        if inline, entries.first === entry, !delivering {
            entries.removeFirst()
            lock.unlock()
            hand(entry)
            return
        }
        lock.unlock()
        deliveryQueue.async { [self] in drain() }
    }

    /// Delivers the leading frames whose work is done, in order.
    private func drain() {
        while true {
            lock.lock()
            guard let head = entries.first, head.done else { delivering = false; lock.unlock(); return }
            entries.removeFirst()
            delivering = true
            lock.unlock()
            hand(head)
        }
    }

    private func hand(_ entry: Entry) {
        // A seek since `submit` makes the frame stale, and a dropped frame has no picture: either frees its
        // slot without reaching the renderer.
        if !entry.dropped, isCurrent(entry.generation),
           let buffer = entry.output ?? passThroughCopy(entry.original) {
            deliver(buffer, entry.pts, entry.hdr10Plus)
        }
        // Nothing reads the original after this: a closure that still holds the entry must not keep it.
        entry.hold = nil
        slots.signal()
        undelivered.leave()
    }
}

/// A stage's error that wraps the one that caused it, which `EncodedGPUWork.isBackgroundRefusal` looks at.
protocol GPUStageFailure: Error {
    var underlying: Error? { get }
}

/// A stage hands a `Begun` from its ML callback to the pipeline; the buffers in it belong to one frame.
extension PipelinedFrameStage.Begun: @unchecked Sendable {}

/// Carries a value the compiler cannot prove `Sendable` into a `@Sendable` closure, where the code
/// guarantees it is not used from two threads at once (a frame buffer handed from encode to completion).
struct UncheckedSendable<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}
