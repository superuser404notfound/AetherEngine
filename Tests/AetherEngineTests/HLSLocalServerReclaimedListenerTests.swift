import Testing
import Foundation
@testable import AetherEngine

/// AE#1217 device run: iOS reclaimed the loopback listener while the app was suspended. The accept loop
/// left without a word, `port` and every URL still described a live server, and the AirPlay item swap
/// on return pointed the receiver at a dead port (-1004). `ensureListening()` binds the same port again.
@Suite(.timeLimit(.minutes(3)))
struct HLSLocalServerReclaimedListenerTests {

    @Test("a reclaimed listener is bound again on the same port and serves")
    func reclaimedListenerRebindsOnTheSamePort() throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        defer { server.stop() }
        let port = server.port
        let path = "/\(server.pathToken)/media.m3u8"
        #expect(Self.status(port: port, path: path) == 200)

        server.reclaimListenerForTesting()
        #expect(Self.singleStatus(port: port, path: path, extraHeaders: []) == 0, "nothing listens now")

        #expect(server.ensureListening())
        #expect(server.port == port, "the URLs AVPlayer and the receiver hold stay valid")
        #expect(Self.status(port: port, path: path) == 200)
    }

    @Test("a live listener is left alone")
    func liveListenerIsLeftAlone() throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        defer { server.stop() }
        let port = server.port
        #expect(server.ensureListening())
        #expect(server.port == port)
        #expect(Self.status(port: port, path: "/\(server.pathToken)/media.m3u8") == 200)
    }

    @Test("a stopped server is not brought back")
    func stoppedServerStaysStopped() throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        server.stop()
        #expect(!server.ensureListening())
        #expect(server.port == 0)
    }

    /// Status line of a plain GET, or 0 when the request could not be completed. A 0 is never the
    /// answer under test, and a loaded CI runner has dropped one exchange mid-suite while the
    /// requests around it on the same server were answered, so it is retried before it counts.
    static func status(port: UInt16, path: String, extraHeaders: [String] = []) -> Int {
        for attempt in 0..<3 {
            if attempt > 0 { usleep(100_000) }
            let code = singleStatus(port: port, path: path, extraHeaders: extraHeaders)
            if code != 0 { return code }
        }
        return 0
    }

    static func singleStatus(port: UInt16, path: String, extraHeaders: [String]) -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return 0 }
        let extra = extraHeaders.map { "\($0)\r\n" }.joined()
        let request = "GET \(path) HTTP/1.1\r\nHost: 127.0.0.1\r\n\(extra)Connection: close\r\n\r\n"
        let sent = Array(request.utf8).withUnsafeBytes { send(fd, $0.baseAddress, $0.count, 0) }
        guard sent > 0 else { return 0 }
        var buffer = [UInt8](repeating: 0, count: 256)
        let received = recv(fd, &buffer, buffer.count, 0)
        guard received > 0,
              let line = String(bytes: buffer[0..<received], encoding: .utf8)?
                  .components(separatedBy: "\r\n").first else { return 0 }
        let parts = line.split(separator: " ")
        return parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
    }
}

/// Smallest provider that lets the server build and serve a media playlist.
private final class StubProvider: HLSSegmentProvider, @unchecked Sendable {
    func initSegment() -> Data? { Data([0x00]) }
    func mediaSegment(at index: Int) -> Data? { Data([0x00]) }
    var segmentCount: Int { 1 }
    func segmentDuration(at index: Int) -> Double { 4.0 }
    var playlistType: HLSPlaylistType { .vod }
}
