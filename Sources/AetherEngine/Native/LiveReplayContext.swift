import Foundation

/// What the software live path's replay admission and its read loops tell each other. They run on two threads when
/// the source is read ahead.
final class LiveReplayContext: @unchecked Sendable {
    /// How long after a new connection a step back in time is taken for what the source sends again.
    static let recentSeconds = 30.0

    private let lock = NSLock()
    private var played: Int32?
    private var replacedAt: Double?

    /// The audio stream the session plays, nil before the first pick.
    var playedAudioStream: Int32? {
        get { lock.lock(); defer { lock.unlock() }; return played }
        set { lock.lock(); played = newValue; lock.unlock() }
    }

    func noteConnectionReplaced(now: Double = ProcessInfo.processInfo.systemUptime) {
        lock.lock()
        replacedAt = now
        lock.unlock()
    }

    func isConnectionRecent(now: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return replacedAt.map { now - $0 < Self.recentSeconds } ?? false
    }
}
