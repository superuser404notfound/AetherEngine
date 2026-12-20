import Foundation

/// Bytes each source reader moved, by reader label (`pump`, `subs`, `extract`, `iframe`, ...), for
/// the whole process. `network` is what a reader received from the origin; `store` is what a reader
/// was served from the session source byte store instead (shared source bytes).
///
/// A diagnostics surface for `aetherctl play`, which prints it on the 1 Hz tick and in its end
/// summary. It is process wide on purpose: the question it answers ("who pulled what off the
/// origin") spans every reader a session opens, and readers are short-lived. Counts only grow;
/// `reset()` starts a new measurement.
@_spi(Diagnostics)
public final class SourceReaderByteLedger: @unchecked Sendable {
    public struct Counts: Sendable, Equatable {
        public var network: Int64 = 0
        public var store: Int64 = 0
    }

    public static let shared = SourceReaderByteLedger()

    private let lock = NSLock()
    private var counts: [String: Counts] = [:]

    init() {}

    /// Every label seen so far and its counts.
    public func snapshot() -> [String: Counts] {
        lock.withLock { counts }
    }

    /// Network bytes summed over every label.
    public var totalNetworkBytes: Int64 {
        lock.withLock { counts.values.reduce(0) { $0 + $1.network } }
    }

    /// Store-served bytes summed over every label.
    public var totalStoreBytes: Int64 {
        lock.withLock { counts.values.reduce(0) { $0 + $1.store } }
    }

    public func reset() {
        lock.withLock { counts.removeAll() }
    }

    func addNetwork(_ bytes: Int, label: String) {
        guard bytes > 0 else { return }
        lock.withLock { counts[label, default: Counts()].network += Int64(bytes) }
    }

    func addStore(_ bytes: Int, label: String) {
        guard bytes > 0 else { return }
        lock.withLock { counts[label, default: Counts()].store += Int64(bytes) }
    }

    /// `pump=12.3 subs=4.5` in MB, labels sorted, for one log or tick field. Store bytes follow a
    /// slash when any were served (`pump=12.3/8.0`).
    public static func describe(_ snapshot: [String: Counts]) -> String {
        snapshot.keys.sorted().map { label in
            let c = snapshot[label] ?? Counts()
            var s = "\(label)=" + String(format: "%.1f", Double(c.network) / 1_048_576)
            if c.store > 0 { s += "/" + String(format: "%.1f", Double(c.store) / 1_048_576) }
            return s
        }.joined(separator: " ")
    }
}
