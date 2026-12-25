import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore

/// Reads, shrinks and delivers the frames of one video tap on its own queue (AE#1383).
///
/// A software frame reaches the display queue ahead of its time. It is shrunk right away, so the decoder
/// gets its buffer back, and the small copy waits here until the clock reaches it. A native frame is
/// pulled from the video output when it is due.
final class VideoFrameTapWorker: @unchecked Sendable {

    typealias Deliver = @Sendable (VideoTapFrame) -> Void

    /// Decoder buffers held for shrinking at once. More would drain the decoder's pool behind a slow scale.
    static let maxInFlight = 2
    /// Small copies waiting for their time. The display queue holds a second or two of frames.
    static let maxWaiting = 256

    let maxFPS: Int
    let maxWidth: Int
    private let deliver: Deliver
    private let queue = DispatchQueue(label: "aether.videoframetap", qos: .utility)

    // Queue only.
    private let scaler = VideoFrameTapScaler()
    private var timer: DispatchSourceTimer?
    private var waiting: [VideoTapFrame] = []
    private var waitingGeneration: UInt64 = 0
    private var lastDelivered: Double?
    private var pullsOnThisTick = false

    private let lock = NSLock()
    private var inFlight = 0
    private var admittedSlots: [Int] = []
    private var admittedGeneration: UInt64?
    private var output: AVPlayerItemVideoOutput?
    private var itemToSourceSeconds = 0.0
    private var softwareClock: (@Sendable () -> Double?)?
    private var stopped = false

    init(maxFPS: Int, maxWidth: Int, deliver: @escaping Deliver) {
        self.maxFPS = min(max(maxFPS, 1), 60)
        self.maxWidth = min(max(maxWidth, 1), 512)
        self.deliver = deliver
    }

    // MARK: - Control

    /// Ticks at twice `maxFPS` while `running`, otherwise the queue has nothing to wake up for. Waiting
    /// software frames are looked at on every tick: at `maxFPS` two of a 24 fps source fell due between
    /// two ticks and one was lost. A native frame is read on every second one, which is its rate limit.
    func setRunning(_ running: Bool) {
        queue.async { [self] in
            guard running, !isStopped else {
                timer?.cancel()
                timer = nil
                return
            }
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let interval = 0.5 / Double(maxFPS)
            timer.schedule(deadline: .now(), repeating: interval, leeway: .milliseconds(2))
            timer.setEventHandler { [weak self] in self?.tick() }
            self.timer = timer
            timer.resume()
        }
    }

    func setOutput(_ output: AVPlayerItemVideoOutput?) {
        lock.lock(); self.output = output; lock.unlock()
    }

    func setItemToSource(seconds: Double) {
        lock.lock(); itemToSourceSeconds = seconds; lock.unlock()
    }

    /// Source seconds of the software master clock, nil while it stands.
    func setSoftwareClock(_ clock: (@Sendable () -> Double?)?) {
        lock.lock(); softwareClock = clock; lock.unlock()
    }

    func stop() {
        lock.lock()
        stopped = true
        output = nil
        softwareClock = nil
        lock.unlock()
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            waiting.removeAll()
        }
    }

    private var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    // MARK: - Software frames

    /// Called on the decode thread for every frame the display queue accepted. Costs a lock and a
    /// comparison for a frame that is not taken. `generation` changes with every flush of the queue.
    func offer(_ buffer: CVPixelBuffer, sourceSeconds: Double, generation: UInt64) {
        guard sourceSeconds.isFinite, admit(sourceSeconds: sourceSeconds, generation: generation) else { return }
        let box = UncheckedSendable(buffer)
        queue.async { [self] in
            let frame = isStopped ? nil : shrink(box.value, sourceSeconds: sourceSeconds)
            lock.lock(); inFlight -= 1; lock.unlock()
            guard let frame else { return }
            wait(frame, generation: generation)
        }
    }

    /// At most one frame per 1/maxFPS slot of the source axis. By slot and not by distance from the last
    /// one, because the arrival-order path hands frames over in decode order. The half offset keeps a
    /// source that runs at exactly maxFPS from losing frames to rounding.
    private func admit(sourceSeconds: Double, generation: UInt64) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, inFlight < Self.maxInFlight else { return false }
        if admittedGeneration != generation {
            admittedGeneration = generation
            admittedSlots.removeAll(keepingCapacity: true)
        }
        let slot = (sourceSeconds * Double(maxFPS) + 0.5).rounded(.down)
        guard abs(slot) < 1e15 else { return false }
        guard !admittedSlots.contains(Int(slot)) else { return false }
        admittedSlots.append(Int(slot))
        if admittedSlots.count > 32 { admittedSlots.removeFirst() }
        inFlight += 1
        return true
    }

    private func wait(_ frame: VideoTapFrame, generation: UInt64) {
        guard generation >= waitingGeneration else { return }
        if generation > waitingGeneration {
            waitingGeneration = generation
            waiting.removeAll(keepingCapacity: true)
        }
        guard waiting.count < Self.maxWaiting else { return }
        let index = waiting.firstIndex { $0.presentationTime > frame.presentationTime } ?? waiting.endIndex
        waiting.insert(frame, at: index)
    }

    // MARK: - Delivery

    private func tick() {
        lock.lock()
        let output = self.output, clock = softwareClock, offset = itemToSourceSeconds, stopped = self.stopped
        lock.unlock()
        guard !stopped else { return }
        guard let output else {
            if let now = clock?() { release(at: now) }
            return
        }
        pullsOnThisTick.toggle()
        if pullsOnThisTick { pull(output, offset: offset) }
    }

    /// Delivers the newest waiting frame that is due and drops the ones it overtook.
    private func release(at clock: Double) {
        guard let due = waiting.lastIndex(where: { $0.presentationTime <= clock }) else { return }
        let frame = waiting[due]
        waiting.removeSubrange(...due)
        send(frame)
    }

    private func pull(_ output: AVPlayerItemVideoOutput, offset: Double) {
        let itemTime = output.itemTime(forHostTime: CACurrentMediaTime())
        guard itemTime.isNumeric, output.hasNewPixelBuffer(forItemTime: itemTime) else { return }
        var shownAt = CMTime.invalid
        guard let buffer = output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: &shownAt) else { return }
        let seconds = (shownAt.isNumeric ? shownAt : itemTime).seconds + offset
        if let frame = shrink(buffer, sourceSeconds: seconds) { send(frame) }
    }

    private func shrink(_ buffer: CVPixelBuffer, sourceSeconds: Double) -> VideoTapFrame? {
        autoreleasepool {
            scaler.scale(buffer, maxWidth: maxWidth).map {
                VideoTapFrame(width: $0.width, height: $0.height, rgba: $0.rgba, presentationTime: sourceSeconds)
            }
        }
    }

    private func send(_ frame: VideoTapFrame) {
        guard frame.presentationTime != lastDelivered else { return }
        lastDelivered = frame.presentationTime
        deliver(frame)
    }

    /// Test seams: run a delivery pass now, and wait for the frames offered so far.
    func tickForTesting() { queue.sync { tick() } }
    func drainForTesting() { queue.sync {} }
}
