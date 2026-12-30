import Darwin
import Foundation

/// A live MPEG-TS origin with one tuner, the way an HDHomeRun or a one-connection IPTV plan behaves: while one
/// client is connected, every other request is answered with a 503 and counted. The tuner is free again only once
/// the client's end of the connection is closed.
final class SingleConnectionLiveOrigin: @unchecked Sendable {
    let port: UInt16
    private let listener: LoopbackListener
    private let program: [UInt8]
    private let lock = NSLock()
    private var streaming: Set<Int32> = []
    private var servedPaths: [String] = []
    private var refusedPaths: [String] = []
    private var stopped = false

    /// `program` is sent over and over, faster than real time for its first pass and paced after it.
    init?(program: [UInt8]) {
        guard let listener = LoopbackListener(backlog: 16) else { return nil }
        self.listener = listener
        self.program = program
        port = listener.port
        listener.start { [self] fd in
            Thread.detachNewThread { [self] in serve(fd) }
            return true
        }
    }

    func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    var served: [String] { lock.withLock { servedPaths } }
    var refused: [String] { lock.withLock { refusedPaths } }

    func stop() {
        lock.withLock { stopped = true }
        listener.stop()
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        var request = [UInt8]()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while !request.contains(0x0A) {
            let n = recv(fd, &chunk, chunk.count, 0)
            guard n > 0, request.count < 65_536 else { return }
            request += chunk[..<n]
        }
        let line = String(decoding: request.prefix { $0 != 0x0D }, as: UTF8.self).split(separator: " ")
        guard line.count >= 2 else { return }
        let path = String(line[1])
        let admitted = lock.withLock { () -> Bool in
            // Asked of the sockets, not of this origin's threads, which may not have run since the client left.
            guard streaming.allSatisfy(Self.clientLeft) else {
                refusedPaths.append(path)
                return false
            }
            servedPaths.append(path)
            streaming.insert(fd)
            return true
        }
        guard admitted else {
            _ = write(fd, Array("HTTP/1.1 503 Busy\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        defer { _ = lock.withLock { streaming.remove(fd) } }
        guard write(fd, Array("HTTP/1.1 200 OK\r\nContent-Type: video/mp2t\r\nConnection: close\r\n\r\n".utf8)),
              line[0] != "HEAD" else { return }
        var paced = false
        while true {
            for start in stride(from: 0, to: program.count, by: 188 * 64) {
                if lock.withLock({ stopped }) || Self.clientLeft(fd) { return }
                guard write(fd, Array(program[start..<min(start + 188 * 64, program.count)])) else { return }
                if paced { Thread.sleep(forTimeInterval: 0.05) }
            }
            paced = true
        }
    }

    private static func clientLeft(_ fd: Int32) -> Bool {
        var byte: UInt8 = 0
        let n = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)
    }

    private func write(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        var sent = 0
        while sent < bytes.count {
            let n = bytes[sent...].withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return false }
            sent += n
        }
        return true
    }
}
