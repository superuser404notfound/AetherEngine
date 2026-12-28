import Foundation

/// What the producers of one native live session hand on about the audio stream the viewer or the host chose. A reopen
/// or a rebuilt muxer replaces the producer, and the new one starts on the chosen stream again. Without this it would
/// take a stream that is absent behind a clock step for one that has not begun yet, and stay silent.
final class LiveChosenAudioState: @unchecked Sendable {
    private let lock = NSLock()
    private var delivered = false
    private var behindStep = false

    var carried: (delivered: Bool, behindClockStep: Bool) { lock.withLock { (delivered, behindStep) } }

    func noteDelivered() { lock.withLock { delivered = true } }
    /// The picture crossed a clock step.
    func noteStep() { lock.withLock { behindStep = true } }
    /// The chosen stream was read next to the picture again.
    func noteStepFollowed() { lock.withLock { behindStep = false } }
}
