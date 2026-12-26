import Foundation
import Testing
@testable import AetherEngine

/// A live source declared `sequentialOrigin` opened its URL twice: once through the forward-only
/// streaming GET, whose bytes nothing read, and once through the persistent connection that plays.
/// The second connection joins a feed that is already running, so a container whose header is sent
/// only at the start (FLV, Matroska) lost it, and an account with one connection spent two.
@Suite(.serialized)
struct LiveSequentialOpensOnceTests {

    @Test("a live open of a sequential origin sends one request", .timeLimit(.minutes(3)))
    func opensOnce() throws {
        let origin = try #require(Issue1100LiveSourceReuseTests.OneShotLiveOrigin(firstConnectionBytes: 64 << 20))
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/live"))
        let reader = AVIOReader(url: url, label: "live-seq-once", prefetchEnabled: true, isLive: true, sequentialOnly: true)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        var bytes = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0
        while total < 1 << 20 {
            let n = bytes.withUnsafeMutableBufferPointer { reader.read(into: $0.baseAddress!, size: Int32($0.count)) }
            #expect(n > 0)
            guard n > 0 else { break }
            total += Int(n)
        }
        #expect(origin.targets == ["/live"])
    }
}
