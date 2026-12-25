import Foundation
import CoreVideo

/// The copy out of FFmpeg's pool for a session with no GPU stage after the decoder, run on a queue of its
/// own in a `PipelinedFrameStage`.
///
/// The display layer must never get a buffer from FFmpeg's pool (#107), so with the upscaler off every
/// VideoToolbox frame is still copied. `VTPixelTransferSession` is synchronous and its caller mostly waits
/// for the hardware: 7.2 to 7.4 ms per 1080i input frame on an A15 (AE#1112), on the decoder's thread. Here
/// the decoder hands the frame over as it does under the upscaler, with a hold on a deinterlace graph
/// frame, and the wait happens on `queue`.
///
/// A frame whose copy fails is dropped, never shown from FFmpeg's pool. After `failuresBeforeSync` failures
/// in a row the decoder goes back to its own copy (`giveUp`).
final class AsyncPoolCopy: @unchecked Sendable {
    /// `AETHER_POOL_COPY=sync` keeps the copy on the decoder's thread.
    static let isEnabled = ProcessInfo.processInfo.environment["AETHER_POOL_COPY"] != "sync"
    static let failuresBeforeSync = 3
    /// Frames per `[PoolCopy] timing` line.
    static let logInterval = 240
    static let handOverLog = "[SWDecoder] VideoToolbox frames are copied off the decoder's thread"

    private let copy: (CVPixelBuffer) -> CVPixelBuffer?
    private let giveUp: () -> Void
    private let queue = DispatchQueue(label: "AetherEngine.AsyncPoolCopy", qos: .userInteractive)
    private let lock = NSLock()
    private var failuresInARow = 0
    private var gaveUp = false
    private var window = Window()
    private var _willCopy: (@Sendable () -> Void)?

    private struct Window {
        var frames = 0
        var copyMs = 0.0
        var maxCopyMs = 0.0
        var heldMs = 0.0
    }

    /// `giveUp` runs on the thread that submits frames.
    init(copy: @escaping (CVPixelBuffer) -> CVPixelBuffer?, giveUp: @escaping () -> Void) {
        self.copy = copy
        self.giveUp = giveUp
    }

    /// Runs on the copy queue before each copy (tests).
    var willCopy: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _willCopy }
        set { lock.lock(); _willCopy = newValue; lock.unlock() }
    }

    /// The pipeline's `begin`. A frame the decoder converted or copied itself carries no mark and passes through.
    func begin(_ buffer: CVPixelBuffer) -> PipelinedFrameStage.Begun {
        guard PoolFrameCopier.isMarked(buffer) else { return .passThrough }
        lock.lock()
        let givesUpNow = failuresInARow >= Self.failuresBeforeSync && !gaveUp
        if givesUpNow { gaveUp = true }
        lock.unlock()
        if givesUpNow {
            EngineLog.emit("[PoolCopy] \(Self.failuresBeforeSync) copies failed in a row; "
                           + "copying on the decoder's thread again", category: .swPlayback)
            giveUp()
        }
        let source = UncheckedSendable(buffer)
        return .later { [self] resume in
            queue.async { [self] in
                // Per frame, as in the decoder's `emit`: VideoToolbox leaves autoreleased objects behind.
                autoreleasepool {
                    willCopy?()
                    let start = DispatchTime.now().uptimeNanoseconds
                    let copied = copy(source.value)
                    note(copyMs: Self.elapsedMs(since: start), failed: copied == nil)
                    resume(copied.map { .ready($0) } ?? .drop)
                }
            }
        }
    }

    /// The decoder's frame handler: `pipeline`'s, timed, because a wait for a free slot holds the decoder's thread.
    func frameHandler(for pipeline: PipelinedFrameStage) -> DecodedFrameHandler {
        { [self] buffer, pts, hdr10Plus in
            let start = DispatchTime.now().uptimeNanoseconds
            pipeline.submit(buffer, pts: pts, hdr10Plus: hdr10Plus)
            let ms = Self.elapsedMs(since: start)
            lock.lock(); window.heldMs += ms; lock.unlock()
        }
    }

    private func note(copyMs: Double, failed: Bool) {
        lock.lock()
        failuresInARow = failed ? failuresInARow + 1 : 0
        window.frames += 1
        window.copyMs += copyMs
        window.maxCopyMs = max(window.maxCopyMs, copyMs)
        guard window.frames == Self.logInterval else { lock.unlock(); return }
        let done = window
        window = Window()
        lock.unlock()
        let n = Double(done.frames)
        EngineLog.emit(String(format: "[PoolCopy] timing: last %d frames: copy %.2f ms per frame, max %.2f ms, "
                              + "off the decoder's thread; hand-over held the decoder's thread %.2f ms per frame",
                              done.frames, done.copyMs / n, done.maxCopyMs, done.heldMs / n), category: .swPlayback)
    }

    private static func elapsedMs(since start: UInt64) -> Double {
        Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
    }
}
