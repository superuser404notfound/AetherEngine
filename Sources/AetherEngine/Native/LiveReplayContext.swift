import Foundation

/// What the software live path's replay admission, its read loops and the engine tell each other. They run on
/// different threads.
final class LiveReplayContext: @unchecked Sendable {
    /// How long after a new connection a step back in time is taken for what the source sends again.
    static let recentSeconds = 30.0

    private let lock = NSLock()
    private var played: Int32?
    private var chosen: Int32?
    private var replacedAt: Double?

    /// The audio stream the session plays, nil before the first pick.
    var playedAudioStream: Int32? {
        get { lock.lock(); defer { lock.unlock() }; return played }
        set { lock.lock(); played = newValue; lock.unlock() }
    }

    /// The audio stream the viewer or the host chose. Another one can stand in for it while the source leaves it out.
    var chosenAudioStream: Int32? {
        get { lock.lock(); defer { lock.unlock() }; return chosen }
        set { lock.lock(); chosen = newValue; lock.unlock() }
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
