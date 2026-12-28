import Foundation

/// AE#1496: paces the VOD revives of a source that cannot be reached at all.
///
/// A revive opens the source again at once. That is right for a connection that broke, and wrong while
/// the source is down: the open fails within milliseconds, the old reader hands out what it still holds,
/// and the next death follows. All five revives were gone in 20 to 80 ms, and a source that came back
/// seconds later found a failed session.
///
/// A death is barren when not one byte arrived from the source since the revive before it. Barren
/// deaths leave the ordinary budget alone and wait between tries. They share one stretch of wall
/// clock, which only new bytes restart: a revive that spends a whole reconnect ladder of its own uses
/// it up, so a source that is gone still fails the session.
struct BarrenReviveBudget {

    /// The reader has ridden out 84 s or more by itself before the first revive.
    static let defaultBudgetSeconds: TimeInterval = 60

    let budgetSeconds: TimeInterval
    private(set) var attempts = 0
    private var bytesAtLastRevive: Int64?
    private var startedAt: DispatchTime?

    init(budgetSeconds: TimeInterval = defaultBudgetSeconds) { self.budgetSeconds = budgetSeconds }

    enum Verdict: Equatable {
        /// Bytes arrived since the last revive, or there was none: the ordinary budget decides.
        case ordinary
        case wait(TimeInterval)
        case spent
    }

    /// `sourceBytes` counts what the session has read from its source. 0 means the source does not
    /// count (a custom reader may not), and then nothing can be called barren.
    mutating func noteDeath(sourceBytes: Int64, now: DispatchTime = .now()) -> Verdict {
        defer { bytesAtLastRevive = sourceBytes }
        guard sourceBytes > 0, let last = bytesAtLastRevive, sourceBytes <= last else {
            attempts = 0
            startedAt = nil
            return .ordinary
        }
        let started = startedAt ?? now
        startedAt = started
        let spent = Double(now.uptimeNanoseconds &- started.uptimeNanoseconds) / 1_000_000_000
        guard spent < budgetSeconds else { return .spent }
        attempts += 1
        return .wait(min(Self.delay(attempt: attempts), budgetSeconds - spent))
    }

    static func delay(attempt: Int) -> TimeInterval {
        let ladder: [TimeInterval] = [2, 4, 8, 15]
        return ladder[min(max(attempt, 1), ladder.count) - 1]
    }
}
