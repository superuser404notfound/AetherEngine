import CryptoKit
import Foundation

/// What both live routes learned about how each live origin delivers.
///
/// A raw MPEG-TS join cannot see a source's burst rhythm before the first gap after the connect
/// burst. Without a memory it guesses from whether the source still flows when the burst has landed,
/// and a continuous source caught between two chunks starts deeper than it needs to. IPTV panels
/// serve every channel from one origin in the same rhythm, so after the first channel the next join
/// there starts at the depth that origin showed.
///
/// Keyed by scheme, host, port and the URL's folder (its path without the last component). An Xtream
/// panel's folder is the account (`/live/<user>/<pass>/`), so its channels share one verdict. A media
/// server's Live TV puts a stream id in the folder, so each of its streams is judged on its own
/// instead of one tuner deciding for another. The key is a hash: those folders carry credentials.
/// Bounded, least recently used out. Kept in the caches directory, so
/// the first zap after a relaunch starts right too; a cache the system cleared only costs one join
/// that has to guess again. A test process keeps it in memory only.
final class LiveSourceCadenceMemory: @unchecked Sendable {
    enum Verdict: Equatable, Sendable, Codable {
        /// Delivers without gaps of `LiveBurstCadenceMeter.minimumGapSeconds` or more.
        case continuous
        /// Delivers in bursts this many seconds apart.
        case bursts(Double)
    }

    static let shared = LiveSourceCadenceMemory(fileURL: defaultFileURL(), learnsFromSessions: !isTestProcess)

    private static var isTestProcess: Bool { NSClassFromString("XCTestCase") != nil }
    static let capacity = 32
    /// A remembered unit this close to a new measurement is not written again.
    static let rewriteToleranceSeconds: Double = 0.5

    private struct Entry: Codable {
        var origin: String
        var verdict: Verdict
    }

    private let lock = NSLock()
    private var verdicts: [String: Verdict] = [:]
    private var order: [String] = []
    private let fileURL: URL?
    private let writeQueue = DispatchQueue(label: "aether.live-source-cadence", qos: .utility)

    /// Off in a test process: fixture origins on reused local ports must not steer later tests'
    /// joins. A test records what it needs itself (`record`).
    let learnsFromSessions: Bool

    init(fileURL: URL? = nil, learnsFromSessions: Bool = true) {
        self.fileURL = fileURL
        self.learnsFromSessions = learnsFromSessions
        guard let fileURL, let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return }
        for entry in entries.suffix(Self.capacity) {
            verdicts[entry.origin] = entry.verdict
            order.append(entry.origin)
        }
    }

    private static func defaultFileURL() -> URL? {
        guard !isTestProcess,
              let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        return caches.appendingPathComponent("AetherEngine", isDirectory: true)
            .appendingPathComponent("live-source-cadence.json")
    }

    /// The key a live URL is remembered under; nil for anything that is not HTTP(S).
    static func originKey(for url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else { return nil }
        let port = url.port ?? (scheme == "https" ? 443 : 80)
        let folder = url.deletingLastPathComponent().path
        let digest = SHA256.hash(data: Data("\(scheme)://\(host):\(port)\(folder)".utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func verdict(for key: String?) -> Verdict? {
        guard let key else { return nil }
        return lock.withLock { verdicts[key] }
    }

    func record(_ verdict: Verdict, for key: String?) {
        guard let key else { return }
        let snapshot: [Entry]? = lock.withLock {
            let unchanged: Bool
            switch (verdicts[key], verdict) {
            case (.continuous?, .continuous): unchanged = true
            case (.bursts(let old)?, .bursts(let new)): unchanged = abs(old - new) < Self.rewriteToleranceSeconds
            default: unchanged = false
            }
            order.removeAll { $0 == key }
            order.append(key)
            guard !unchanged else { return nil }
            verdicts[key] = verdict
            if order.count > Self.capacity {
                let evicted = order.removeFirst()
                verdicts[evicted] = nil
            }
            return order.compactMap { origin in verdicts[origin].map { Entry(origin: origin, verdict: $0) } }
        }
        guard let snapshot, let fileURL else { return }
        writeQueue.async {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(),
                                                     withIntermediateDirectories: true)
            try? data.write(to: fileURL, options: .atomic)
        }
    }

    /// Waits for the writes queued so far, for tests that read the file back.
    func flushForTesting() {
        writeQueue.sync {}
    }

    /// What a playing session measured. Ignored where `learnsFromSessions` is off.
    func learn(_ verdict: Verdict, for key: String?) {
        guard learnsFromSessions else { return }
        record(verdict, for: key)
    }

    func removeAll() {
        lock.withLock {
            verdicts.removeAll()
            order.removeAll()
        }
    }
}
