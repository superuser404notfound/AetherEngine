import Foundation

/// What the software host learned about how each live origin delivers, kept for the process.
///
/// A raw MPEG-TS join cannot see a source's burst rhythm before the first gap after the connect
/// burst. It either waits up to `SoftwareLiveJoinPolicy.burstSilenceSeconds` to find out, or starts
/// on what it saw last time. IPTV panels serve every channel from one origin in the same rhythm, so
/// after the first channel the next zap on that panel starts at once, at the right depth.
///
/// Keyed by scheme, host and port. Bounded, least recently used out.
final class LiveSourceCadenceMemory: @unchecked Sendable {
    enum Verdict: Equatable, Sendable {
        /// Delivers without gaps of `LiveBurstCadenceMeter.minimumGapSeconds` or more.
        case continuous
        /// Delivers in bursts this many seconds apart.
        case bursts(Double)
    }

    static let shared = LiveSourceCadenceMemory()
    static let capacity = 32

    private let lock = NSLock()
    private var verdicts: [String: Verdict] = [:]
    private var order: [String] = []

    /// The origin a live URL is remembered under; nil for anything that is not HTTP(S).
    static func originKey(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        return "\(scheme)://\(host):\(port)"
    }

    func verdict(for key: String?) -> Verdict? {
        guard let key else { return nil }
        return lock.withLock { verdicts[key] }
    }

    func record(_ verdict: Verdict, for key: String?) {
        guard let key else { return }
        lock.withLock {
            verdicts[key] = verdict
            order.removeAll { $0 == key }
            order.append(key)
            if order.count > Self.capacity {
                let evicted = order.removeFirst()
                verdicts[evicted] = nil
            }
        }
    }

    func removeAll() {
        lock.withLock {
            verdicts.removeAll()
            order.removeAll()
        }
    }
}
