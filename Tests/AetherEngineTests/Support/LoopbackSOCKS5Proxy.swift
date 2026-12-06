import Darwin
import Foundation

/// A SOCKS5 proxy on 127.0.0.1 for the `EngineNetwork.proxyConfigurations` tests (AE#1196).
///
/// It records every request a client sends it and connects each one to the same port on this
/// machine, whatever host the request named. That is what lets a test use a host name that exists
/// nowhere (`media.aether-proxy.test`): the name is resolved by the proxy, as SOCKS5 with a domain
/// address has it, so a request that arrives at a loopback origin under that name can only have come
/// through here. A request the session sent directly cannot resolve at all.
///
/// No authentication is offered or asked for: what a host puts in `applyCredential` is the
/// system's business, and none of it is the engine's code.
final class LoopbackSOCKS5Proxy: @unchecked Sendable {
    /// One request as it arrived: the command (1 is CONNECT), how the target was addressed, and
    /// the target itself.
    struct Request: Sendable, Equatable {
        enum Address: Sendable, Equatable { case domain, ipv4, ipv6 }
        let command: UInt8
        let address: Address
        let host: String
        let port: UInt16

        var isConnect: Bool { command == 1 }
    }

    let port: UInt16
    private let listener: LoopbackListener
    private let lock = NSLock()
    private var _requests: [Request] = []
    private var _descriptors: Set<Int32> = []
    private var _stopped = false

    init?() {
        guard let listener = LoopbackListener(backlog: 32) else { return nil }
        self.listener = listener
        port = listener.port
        listener.start { [self] fd in admit(fd) }
    }

    var requests: [Request] { lock.withLock { _requests } }

    /// Idempotent. Ends every connection in flight; each thread closes its own descriptors.
    func stop() {
        lock.lock()
        let alreadyStopped = _stopped
        _stopped = true
        for fd in _descriptors { shutdown(fd, SHUT_RDWR) }
        lock.unlock()
        guard !alreadyStopped else { return }
        listener.stop()
    }

    private func admit(_ fd: Int32) -> Bool {
        guard track(fd) else {
            close(fd)
            return false
        }
        Thread.detachNewThread { [self] in serve(fd) }
        return true
    }

    /// False once `stop()` has run, so a descriptor it could not have shut down is never left open.
    private func track(_ fd: Int32) -> Bool {
        lock.withLock {
            guard !_stopped else { return false }
            _descriptors.insert(fd)
            return true
        }
    }

    /// The one place a descriptor is closed, under the lock `stop()` reads the set with, so
    /// `stop()` never shuts down a number that already belongs to somebody else's socket.
    private func release(_ fd: Int32) {
        lock.withLock {
            _descriptors.remove(fd)
            close(fd)
        }
    }

    private func serve(_ client: Int32) {
        guard let request = handshake(client) else {
            release(client)
            return
        }
        lock.withLock { _requests.append(request) }
        guard request.isConnect, let upstream = dial(request.port), track(upstream) else {
            // 5 is "connection refused", 7 "command not supported".
            _ = send(client, [5, request.isConnect ? 5 : 7, 0, 1, 0, 0, 0, 0, 0, 0])
            release(client)
            return
        }
        guard send(client, [5, 0, 0, 1, 0, 0, 0, 0, 0, 0]) else {
            release(upstream)
            release(client)
            return
        }
        // One direction on this thread, the other on its own. Each end is half-closed when its
        // source runs dry, and both descriptors are closed only after both directions are done.
        let returned = NSCondition()
        nonisolated(unsafe) var done = false
        Thread.detachNewThread {
            Self.pump(from: upstream, to: client)
            shutdown(client, SHUT_WR)
            returned.lock()
            done = true
            returned.signal()
            returned.unlock()
        }
        Self.pump(from: client, to: upstream)
        shutdown(upstream, SHUT_WR)
        returned.lock()
        while !done { returned.wait() }
        returned.unlock()
        release(upstream)
        release(client)
    }

    /// Greeting, then the request. Nil for anything that is not SOCKS5.
    private func handshake(_ fd: Int32) -> Request? {
        guard let greeting = read(fd, 2), greeting[0] == 5, read(fd, Int(greeting[1])) != nil,
              send(fd, [5, 0]),
              let head = read(fd, 4), head[0] == 5
        else { return nil }
        let address: Request.Address
        let host: String
        switch head[3] {
        case 1:
            guard let bytes = read(fd, 4) else { return nil }
            address = .ipv4
            host = bytes.map(String.init).joined(separator: ".")
        case 3:
            guard let length = read(fd, 1), let bytes = read(fd, Int(length[0])) else { return nil }
            address = .domain
            host = String(decoding: bytes, as: UTF8.self)
        case 4:
            guard let bytes = read(fd, 16) else { return nil }
            address = .ipv6
            host = bytes.map { String(format: "%02x", $0) }.joined()
        default:
            return nil
        }
        guard let portBytes = read(fd, 2) else { return nil }
        return Request(command: head[1], address: address, host: host,
                       port: UInt16(portBytes[0]) << 8 | UInt16(portBytes[1]))
    }

    private func dial(_ port: UInt16) -> Int32? {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    private func read(_ fd: Int32, _ count: Int) -> [UInt8]? {
        guard count > 0 else { return [] }
        var bytes = [UInt8](repeating: 0, count: count)
        var got = 0
        while got < count {
            let n = bytes[got...].withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return nil }
            got += n
        }
        return bytes
    }

    @discardableResult
    private func send(_ fd: Int32, _ bytes: [UInt8]) -> Bool {
        Self.write(bytes[...], to: fd)
    }

    private static func write(_ bytes: ArraySlice<UInt8>, to fd: Int32) -> Bool {
        var sent = bytes.startIndex
        while sent < bytes.endIndex {
            let n = bytes[sent...].withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
            guard n > 0 else { return false }
            sent += n
        }
        return true
    }

    private static func pump(from source: Int32, to sink: Int32) {
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let n = recv(source, &chunk, chunk.count, 0)
            guard n > 0, write(chunk[..<n], to: sink) else { return }
        }
    }
}

/// A 127.0.0.1 port that refuses every connection for as long as this lives: bound, never
/// listening. A proxy that is not there, for the tests that need one.
final class RefusingLoopbackPort: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32

    init?() {
        var bound: (fd: Int32, port: UInt16)?
        var recycled: [Int32] = []
        defer { for fd in recycled { close(fd) } }
        for _ in 0..<64 {
            let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { return nil }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let ok = withUnsafeMutablePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
                }
            }
            guard ok else {
                close(fd)
                return nil
            }
            let port = UInt16(bigEndian: address.sin_port)
            // The same register the listening origins draw from, so no origin is handed this number.
            if LoopbackPort.claim(port) {
                bound = (fd, port)
                break
            }
            recycled.append(fd)
        }
        guard let bound else { return nil }
        fd = bound.fd
        port = bound.port
    }

    deinit { close(fd) }
}
