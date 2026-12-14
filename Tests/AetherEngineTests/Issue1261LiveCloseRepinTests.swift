import Testing
import Foundation
@testable import AetherEngine

/// AE#1261: an IPTV panel that ends a live stream cleanly has ended the session behind the pinned
/// redirect target, the same as a cut with an error. The first 509 against that pin re-resolves
/// through the source at once, instead of riding the keep-pin grace for three refusals. NowSeen on
/// an IPTV panel: 406 and three 509s against the pin over 4 s, then the first request through the
/// source played, and the 5.5 s gap rebuffered the session.
@Suite("AE#1261 live close re-pins on the first refusal", .serialized, .offCooperativePool,
       .timeLimit(.minutes(3)))
struct Issue1261LiveCloseRepinTests {

    private let quietCapPin = OriginRequestBudget.shared.pinQuietPeriodCapForTesting(0)

    /// One response per connection. The source redirects every request to the edge with a fresh
    /// lease. The edge serves the first lease once, a live body it ends cleanly after `firstBody`,
    /// refuses that lease with 509 from then on, and serves any later lease.
    private final class PanelOrigin: @unchecked Sendable {
        let port: UInt16
        private let listener: LoopbackListener
        private let lock = NSLock()
        private let respond: @Sendable (String) -> (status: Int, headers: [String: String], body: Data)
        private(set) var paths: [String] = []

        init?(respond: @escaping @Sendable (String) -> (status: Int, headers: [String: String], body: Data)) {
            self.respond = respond
            guard let listener = LoopbackListener(backlog: 16) else { return nil }
            self.listener = listener
            port = listener.port
            listener.start { [weak self] conn in
                guard let self else { close(conn); return false }
                Thread.detachNewThread { [weak self] in self?.serve(conn) }
                return true
            }
        }

        func stop() { listener.stop() }

        var requestPaths: [String] { lock.withLock { paths } }

        private func serve(_ conn: Int32) {
            defer { close(conn) }
            var request = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while request.range(of: Data("\r\n\r\n".utf8)) == nil {
                let n = read(conn, &buf, buf.count)
                guard n > 0 else { return }
                request.append(contentsOf: buf[0..<n])
            }
            let line = String(decoding: request.prefix(while: { $0 != 0x0D }), as: UTF8.self)
            let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            lock.withLock { paths.append(path) }
            let answer = respond(path)
            var header = "HTTP/1.1 \(answer.status) Status\r\nContent-Type: video/mp2t\r\n"
            for (field, value) in answer.headers { header += "\(field): \(value)\r\n" }
            header += "Content-Length: \(answer.body.count)\r\nConnection: close\r\n\r\n"
            _ = header.withCString { write(conn, $0, strlen($0)) }
            answer.body.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let n = write(conn, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    guard n > 0 else { return }
                    offset += n
                }
            }
        }
    }

    private static func streamBytes(packets: Int, from first: Int = 0) -> Data {
        var data = Data(capacity: packets * 188)
        for packet in first..<(first + packets) {
            var ts = [UInt8](repeating: UInt8(truncatingIfNeeded: packet), count: 188)
            ts[0] = 0x47
            data.append(contentsOf: ts)
        }
        return data
    }

    private final class Leases: @unchecked Sendable {
        private let lock = NSLock()
        private var minted = 0
        private var firstServed = false
        func mint() -> Int { lock.withLock { minted += 1; return minted } }
        func mintedCount() -> Int { lock.withLock { minted } }
        /// The first lease's first request, and only that one.
        func takeFirstServe() -> Bool { lock.withLock { defer { firstServed = true }; return !firstServed } }
    }

    @Test("a live stream the panel closed re-resolves on the first 509 against the pin")
    func cleanLiveCloseDropsThePinOnTheFirstRefusal() throws {
        let firstBody = Self.streamBytes(packets: 2_000)
        let rest = Self.streamBytes(packets: 2_000, from: 2_000)
        let leases = Leases()
        let edgeMaybe = PanelOrigin { path in
            let lease = Int(path.components(separatedBy: "lease=").last ?? "") ?? 0
            if lease == 1 {
                return leases.takeFirstServe() ? (200, [:], firstBody) : (509, [:], Data())
            }
            return (200, [:], rest)
        }
        let edge = try #require(edgeMaybe)
        defer { edge.stop() }
        let edgePort = edge.port
        let sourceMaybe = PanelOrigin { _ in
            (302, ["Location": "http://127.0.0.1:\(edgePort)/edge/1.ts?lease=\(leases.mint())"], Data())
        }
        let source = try #require(sourceMaybe)
        defer { source.stop() }

        let reader = AVIOReader(url: URL(string: "http://127.0.0.1:\(source.port)/live/user/pass/1.ts")!,
                                label: "live", prefetchEnabled: true, isLive: true, backoffScale: 0.02)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let wanted = firstBody.count + 64 * 1024
        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64 * 1024)
        defer { buf.deallocate() }
        var got = 0
        while got < wanted {
            let n = reader.read(into: buf, size: Int32(min(64 * 1024, wanted - got)))
            if n <= 0 { break }
            got += Int(n)
        }
        #expect(got == wanted, "read stopped at \(got) of \(wanted)")

        let refusedOnThePin = edge.requestPaths.filter { $0.hasSuffix("lease=1") }.count - 1
        #expect(refusedOnThePin == 1,
                "expected one refusal on the pin, then the re-resolve, got \(refusedOnThePin): \(edge.requestPaths)")
        #expect(leases.mintedCount() == 2, "healing costs one source resolve: \(source.requestPaths)")
    }

    @Test("what counts as a cut connection")
    func cutRule() {
        typealias R = AVIOReader
        // A clean end of a live open-ended body is the panel ending the session.
        #expect(R.deliveringConnectionWasCut(error: nil, deliberateEnd: false, firstDataSeen: true,
                                             isLive: true, openEnded: true))
        // VOD, or a live range we bounded, ends cleanly by design.
        #expect(!R.deliveringConnectionWasCut(error: nil, deliberateEnd: false, firstDataSeen: true,
                                              isLive: false, openEnded: true))
        #expect(!R.deliveringConnectionWasCut(error: nil, deliberateEnd: false, firstDataSeen: true,
                                              isLive: true, openEnded: false))
        // Our own end, or a connection that never delivered, is no cut.
        #expect(!R.deliveringConnectionWasCut(error: nil, deliberateEnd: true, firstDataSeen: true,
                                              isLive: true, openEnded: true))
        #expect(!R.deliveringConnectionWasCut(error: nil, deliberateEnd: false, firstDataSeen: false,
                                              isLive: true, openEnded: true))
        // A transport error stays a cut, a cancel stays ours.
        #expect(R.deliveringConnectionWasCut(error: URLError(.networkConnectionLost), deliberateEnd: false,
                                             firstDataSeen: true, isLive: false, openEnded: false))
        #expect(!R.deliveringConnectionWasCut(error: URLError(.cancelled), deliberateEnd: false,
                                              firstDataSeen: true, isLive: true, openEnded: true))
    }
}
