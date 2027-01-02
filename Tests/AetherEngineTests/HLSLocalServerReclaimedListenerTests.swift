import Testing
import Foundation
@testable import AetherEngine

/// AE#1217 device run: iOS reclaimed the loopback listener while the app was suspended. The accept loop
/// left without a word, `port` and every URL still described a live server, and the AirPlay item swap
/// on return pointed the receiver at a dead port (-1004). `ensureListening()` binds the same port again.
@Suite(.timeLimit(.minutes(3)))
struct HLSLocalServerReclaimedListenerTests {

    @Test("AE#1217: a reclaimed listener is bound again on the same port and serves")
    func reclaimedListenerRebindsOnTheSamePort() async throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        defer { server.stop() }
        let port = server.port
        let path = "/\(server.pathToken)/media.m3u8"
        try await waitFor { await Self.answer(port: port, path: path) == 200 }

        server.reclaimListenerForTesting()
        #expect(await Self.answer(port: port, path: path) == 0, "nothing listens now")

        #expect(server.ensureListening())
        #expect(server.port == port, "the URLs AVPlayer and the receiver hold stay valid")
        try await waitFor { await Self.answer(port: port, path: path) == 200 }
    }

    @Test("AE#1373: a listener whose descriptor still names the port but refuses connections is bound again")
    func defunctListenerRebindsOnTheSamePort() async throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        defer { server.stop() }
        let port = server.port
        let path = "/\(server.pathToken)/media.m3u8"
        try await waitFor { await Self.answer(port: port, path: path) == 200 }

        #expect(!HLSLocalServer.refusesConnections(port: port))
        try #require(server.defunctListenerForTesting())
        #expect(HLSLocalServer.refusesConnections(port: port))
        #expect(await Self.answer(port: port, path: path) == 0, "nothing listens now")

        #expect(server.ensureListening())
        #expect(server.port == port)
        try await waitFor { await Self.answer(port: port, path: path) == 200 }
    }

    @Test("AE#1373: a stalled item gets a rebuild only when the server is gone and the session can be rebuilt")
    func stalledItemRebuildDecision() {
        #expect(AetherEngine.lostServerNeedsRebuild(serverListening: false, refusal: nil))
        #expect(!AetherEngine.lostServerNeedsRebuild(serverListening: true, refusal: nil))
        #expect(!AetherEngine.lostServerNeedsRebuild(serverListening: false, refusal: .customSourceNotSeekable))
    }

    @Test("AE#1217: a live listener is left alone")
    func liveListenerIsLeftAlone() async throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        defer { server.stop() }
        let port = server.port
        #expect(server.ensureListening())
        #expect(server.port == port)
        let path = "/\(server.pathToken)/media.m3u8"
        try await waitFor { await Self.answer(port: port, path: path) == 200 }
    }

    @Test("AE#1217: a stopped server is not brought back")
    func stoppedServerStaysStopped() throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        server.stop()
        #expect(!server.ensureListening())
        #expect(server.port == 0)
    }

    @Test("a stop ends the accept loop's wait instead of waiting it out")
    func stopWakesTheAcceptLoop() async throws {
        let server = HLSLocalServer(provider: StubProvider())
        try server.start()
        let port = server.port
        // Served once, so the loop is known to run and to be back in its wait.
        try await waitFor {
            await Self.answer(port: port, path: "/\(server.pathToken)/media.m3u8") == 200
        }
        server.stop()
        let half = Duration.milliseconds(Int(HLSLocalServer.wokenPollMilliseconds) / 2)
        #expect(try await waitFor(upTo: half) { HLSLocalServer.refusesConnections(port: port) })
    }

    @Test("a server can start and stop many times without leaving descriptors behind")
    func descriptorsAreReturned() async throws {
        func open() -> Int { (0..<getdtablesize()).count { fcntl($0, F_GETFD) != -1 } }
        let before = open()
        for _ in 0..<20 {
            var ports: [UInt16] = []
            for _ in 0..<10 {
                let server = HLSLocalServer(provider: StubProvider())
                try server.start()
                ports.append(server.port)
                server.stop()
            }
            // The accept threads close what they own on their way out. Each batch ends before the next begins, so the
            // test never holds more than a few descriptors of the process all suites share.
            for port in ports { try await waitFor { HLSLocalServer.refusesConnections(port: port) } }
        }
        // Other suites open sockets of their own meanwhile, so only a leak of one per start counts.
        try await waitFor { open() < before + 150 }
    }

    /// Status of one plain GET on a thread of its own, 0 when nothing answered.
    static func answer(port: UInt16, path: String) async -> Int {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                continuation.resume(returning: singleStatus(port: port, path: path, extraHeaders: []))
            }
        }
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
