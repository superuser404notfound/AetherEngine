import Darwin
import Foundation

/// A loopback origin that serves one byte blob with Range support over keep-alive connections and
/// counts the connections that are still open. A client that leaves its `URLSession` uninvalidated
/// leaves its pooled socket here, which is the only place that leak is visible from outside: the
/// session has no public liveness and the origin is the one party that sees the socket.
///
/// It also records every body it serves (`servedRanges`): where the range started and how many bytes
/// were actually written to the socket before the client went away. That is what a "one download per
/// byte" assertion reads: `servedByteCount` against `uniqueServedByteCount`.
final class KeepAliveRangeOrigin: @unchecked Sendable {
    /// One response body: the first byte, the last byte asked for, and the bytes written.
    struct ServedRange: Sendable, Equatable {
        let start: Int
        let requestedEnd: Int
        var bytes: Int
        var written: Range<Int> { start..<(start + bytes) }
    }
    let port: UInt16
    private let listener: LoopbackListener
    private var blob: Data
    private var data: Data { lock.withLock { blob } }
    private let contentType: String?
    private let lock = NSLock()
    private var connections: Set<Int32> = []
    private var stopped = false
    private var accepted = 0
    private var served: [ServedRange] = []
    /// Set by `holdBodies(after:)`: each body stops after this many bytes until `releaseBodies()`.
    private var holdAfter: Int?
    private let released = NSCondition()
    private var bodiesReleased = false

    init?(data: Data, contentType: String? = nil) {
        self.blob = data
        self.contentType = contentType
        guard let listener = LoopbackListener(backlog: 16) else { return nil }
        self.listener = listener
        port = listener.port
        listener.start { [self] fd in admit(fd) }
    }

    var openConnectionCount: Int { lock.withLock { connections.count } }
    var acceptedConnectionCount: Int { lock.withLock { accepted } }

    /// Serves `data` from the next request on, as an origin whose file changed under the same URL.
    func replaceData(_ data: Data) { lock.withLock { blob = data } }
    var servedRanges: [ServedRange] { lock.withLock { served } }
    var servedByteCount: Int { servedRanges.reduce(0) { $0 + $1.bytes } }
    /// Bytes of the blob that at least one body carried.
    var uniqueServedByteCount: Int {
        var covered = 0
        var reach = 0
        for range in servedRanges.map(\.written).filter({ !$0.isEmpty }).sorted(by: { $0.lowerBound < $1.lowerBound }) {
            let from = max(range.lowerBound, reach)
            if range.upperBound > from { covered += range.upperBound - from }
            reach = max(reach, range.upperBound)
        }
        return covered
    }
    /// Bytes inside `range` that bodies carried, counting repeats.
    func servedBytes(in range: Range<Int>) -> Int {
        servedRanges.reduce(0) { sum, r in
            let lo = max(r.written.lowerBound, range.lowerBound), hi = min(r.written.upperBound, range.upperBound)
            return sum + max(0, hi - lo)
        }
    }

    /// Stops every body after `bytes` bytes until `releaseBodies()`, so a test can hold a transfer
    /// in flight and act while it is on the wire, without a clock.
    func holdBodies(after bytes: Int) {
        released.lock(); bodiesReleased = false; released.unlock()
        lock.withLock { holdAfter = bytes }
    }

    func releaseBodies() {
        lock.withLock { holdAfter = nil }
        released.lock(); bodiesReleased = true; released.broadcast(); released.unlock()
    }

    func stop() {
        lock.lock()
        let already = stopped
        stopped = true
        for fd in connections { shutdown(fd, SHUT_RDWR) }
        lock.unlock()
        releaseBodies()
        guard !already else { return }
        listener.stop()
    }

    private func admit(_ fd: Int32) -> Bool {
        lock.lock()
        if stopped {
            lock.unlock()
            shutdown(fd, SHUT_RDWR)
            close(fd)
            return false
        }
        connections.insert(fd)
        accepted += 1
        lock.unlock()
        Thread.detachNewThread { [self] in serve(fd) }
        return true
    }

    private func serve(_ fd: Int32) {
        defer {
            lock.lock()
            connections.remove(fd)
            close(fd)
            lock.unlock()
        }
        while let head = readRequestHead(fd) {
            let data = self.data
            var start = 0
            var end = data.count - 1
            if let range = Self.range(in: head) {
                start = range.start
                end = min(end, range.end ?? end)
            } else if let suffix = Self.suffixLength(in: head) {
                start = max(0, data.count - suffix)
            }
            guard start < data.count, end >= start else {
                guard writeAll(fd, Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\n\r\n".utf8))
                else { return }
                continue
            }
            let header = "HTTP/1.1 206 Partial Content\r\n"
                + "Content-Length: \(end - start + 1)\r\n"
                + "Content-Range: bytes \(start)-\(end)/\(data.count)\r\n"
                + (contentType.map { "Content-Type: \($0)\r\n" } ?? "")
                + "Accept-Ranges: bytes\r\nConnection: keep-alive\r\n\r\n"
            guard writeAll(fd, Data(header.utf8)) else { return }
            let index: Int = lock.withLock {
                served.append(ServedRange(start: start, requestedEnd: end, bytes: 0))
                return served.count - 1
            }
            var next = start
            while next <= end {
                if let hold = lock.withLock({ holdAfter }), next - start >= hold {
                    released.lock()
                    while !bodiesReleased { released.wait() }
                    released.unlock()
                }
                let stop = min(end + 1, next + 64 * 1024)
                guard writeAll(fd, data.subdata(in: next..<stop)) else { return }
                lock.withLock { served[index].bytes += stop - next }
                next = stop
            }
        }
    }

    /// `bytes=-N`: the last N bytes.
    private static func suffixLength(in head: String) -> Int? {
        guard let line = head.components(separatedBy: "\r\n")
            .first(where: { $0.lowercased().hasPrefix("range:") }),
              let equals = line.range(of: "bytes=-") else { return nil }
        return Int(line[equals.upperBound...].trimmingCharacters(in: .whitespaces))
    }

    private static func range(in head: String) -> (start: Int, end: Int?)? {
        guard let line = head.components(separatedBy: "\r\n")
            .first(where: { $0.lowercased().hasPrefix("range:") }),
              let equals = line.range(of: "bytes=") else { return nil }
        let parts = line[equals.upperBound...].split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, let start = Int(parts[0].trimmingCharacters(in: .whitespaces)) else { return nil }
        return (start, Int(parts[1].trimmingCharacters(in: .whitespaces)))
    }

    private func readRequestHead(_ fd: Int32) -> String? {
        var collected = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let terminator = Data("\r\n\r\n".utf8)
        while collected.range(of: terminator) == nil {
            let count = recv(fd, &buffer, buffer.count, 0)
            guard count > 0 else { return nil }
            collected.append(contentsOf: buffer.prefix(count))
            guard collected.count <= 64 * 1024 else { return nil }
        }
        return String(decoding: collected, as: UTF8.self)
    }

    private func writeAll(_ fd: Int32, _ bytes: Data) -> Bool {
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let count = write(fd, base.advanced(by: sent), raw.count - sent)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }
}
