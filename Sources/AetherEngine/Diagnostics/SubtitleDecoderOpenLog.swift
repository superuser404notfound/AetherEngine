import Foundation
import AetherLibavcodec

/// AE#1281: why an embedded subtitle stream got no decoder. The drainer only says `outcome=noDecoder`, and
/// every step that can refuse (host, stream lookup, codec lookup, parameters, open) used to return nil in
/// silence. The drainer retries on every tick, so one reason is logged at most every 30 s per stream.
enum SubtitleDecoderOpenLog {
    static let interval: TimeInterval = 30

    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastLogged: [String: Date] = [:]

    static func note(stream: Int32?, codec: AVCodecID?, reason: String, now: Date = Date()) {
        let codecName = codec.flatMap { avcodec_get_name($0) }.map { String(cString: $0) } ?? "unknown"
        let streamText = stream.map(String.init) ?? "?"
        let key = "\(streamText)|\(codecName)|\(reason)"
        guard shouldLog(key: key, now: now) else { return }
        EngineLog.emit("[AetherEngine] #1281 subtitle decoder refused stream=\(streamText) codec=\(codecName) reason=\(reason)",
                       category: .engine)
    }

    static func shouldLog(key: String, now: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if let last = lastLogged[key], now.timeIntervalSince(last) < interval { return false }
        lastLogged[key] = now
        return true
    }
}
