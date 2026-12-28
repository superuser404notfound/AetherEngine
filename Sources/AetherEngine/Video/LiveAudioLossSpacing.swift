import Foundation

/// Keeps the requests for a fresh session that a live session makes over lost sound apart.
///
/// The fresh session's connection can start before the clock restart that took the sound away, because
/// an origin sends its backlog first. It then binds the old stream and loses it again within seconds. A
/// host answers one retune at a time and gives a channel up when the next request comes too soon (the
/// guard in `docs/api.md`, the retune request). So the engine remembers across its sessions when it
/// last asked, and a session that loses its sound again keeps the picture running until it may ask.
final class LiveAudioLossSpacing: @unchecked Sendable {
    /// Hosts refuse a retune that comes less than 20 s after the last one (`Examples/LiveHost`), and they start
    /// counting later than the engine does.
    static let seconds = 25.0

    private let lock = NSLock()
    private var askedAt: Double?

    func mayAsk(now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        secondsUntilMayAsk(now: now) == 0
    }

    func secondsUntilMayAsk(now: Double = ProcessInfo.processInfo.systemUptime) -> Double {
        lock.lock()
        defer { lock.unlock() }
        return askedAt.map { max(0, Self.seconds - (now - $0)) } ?? 0
    }

    func noteAsked(now: Double = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        defer { lock.unlock() }
        askedAt = now
    }
}
