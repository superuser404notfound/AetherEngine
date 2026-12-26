import Testing
import Foundation
@_spi(Diagnostics) @testable import AetherEngine

/// Shared source bytes: `aetherctl play` reports how many bytes each reader label pulled
/// off the origin, so a duplicate download shows up by name (`pump` against `subs`). These pin the
/// counter to what the origin actually served, and the recording origin the later phases assert with.
@Suite("Per-reader network byte counters", .offCooperativePool, .timeLimit(.minutes(3)))
struct ReaderNetworkBytesAreCountedPerLabelTests {

    private static func blob(_ size: Int) -> Data {
        PatternBytes.data(count: size, multiplier: 31, shift: 9)
    }

    @Test("a reader's network bytes land under its label and match what the origin served")
    func networkBytesAreCountedUnderTheReaderLabel() throws {
        let size = 3 * 1024 * 1024
        let origin = try #require(KeepAliveRangeOrigin(data: Self.blob(size)))
        defer { origin.stop() }
        let label = "ledger-\(UUID().uuidString.prefix(8))"
        let reader = AVIOReader(url: URL(string: "http://127.0.0.1:\(origin.port)/a.bin")!, label: label)
        defer { reader.markClosed(); reader.close() }
        try reader.open()

        let buf = UnsafeMutablePointer<UInt8>.allocate(capacity: 256 * 1024)
        defer { buf.deallocate() }
        var read = 0
        while read < size {
            let n = reader.read(into: buf, size: 256 * 1024)
            if n <= 0 { break }
            read += Int(n)
        }
        #expect(read == size)

        // The reader may still be fetching. Its own count, read on both sides, says when nothing came between.
        var counted: Int64 = 0
        var fetched: Int64 = -1
        for _ in 0..<500 {
            fetched = reader.cumulativeBytesFetched
            counted = SourceReaderByteLedger.shared.snapshot()[String(label)]?.network ?? 0
            if counted == fetched, reader.cumulativeBytesFetched == fetched { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(counted == fetched)
        #expect(counted >= Int64(size))
        // The reader can only count what arrived, and everything that arrived was written by the origin.
        #expect(counted <= Int64(origin.servedByteCount))
        #expect(origin.uniqueServedByteCount == size)
    }

    @Test("the recording origin counts repeated bytes once in the unique total")
    func recordingOriginSeparatesRepeatsFromUniqueBytes() throws {
        let size = 1024 * 1024
        let origin = try #require(KeepAliveRangeOrigin(data: Self.blob(size)))
        defer { origin.stop() }
        let url = URL(string: "http://127.0.0.1:\(origin.port)/a.bin")!
        for range in ["bytes=0-524287", "bytes=262144-786431"] {
            var request = URLRequest(url: url)
            request.setValue(range, forHTTPHeaderField: "Range")
            let done = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: request) { _, _, _ in done.signal() }.resume()
            done.wait()
        }
        #expect(origin.servedByteCount == 1024 * 1024)
        #expect(origin.uniqueServedByteCount == 786_432)
        #expect(origin.servedBytes(in: 262_144..<524_288) == 2 * 262_144)
    }
}
