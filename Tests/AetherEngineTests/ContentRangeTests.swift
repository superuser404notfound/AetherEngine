import Foundation
import Testing
@testable import AetherEngine

/// Audit DMX-R202: the five readers that parsed a Content-Range each had their own rules.
@Suite("Content-Range parsing", .timeLimit(.minutes(3)))
struct ContentRangeTests {
    @Test("the unit is case-insensitive and the fields are read the same everywhere")
    func parsesTheUsualForms() throws {
        let plain = try #require(ContentRange("bytes 100-199/1000"))
        #expect(plain.start == 100 && plain.end == 199 && plain.total == 1000 && plain.length == 100)
        #expect(ContentRange("Bytes 0-1/2")?.total == 2)
        #expect(ContentRange("  BYTES 0-0/*  ")?.total == nil)
        #expect(ContentRange("  BYTES 0-0/*  ") != nil)
    }

    @Test("an incoherent or unreadable value is refused", arguments: [
        "", "garbage", "bytes", "bytes 5-4/10", "bytes 0-9/9", "bytes -1-5/10", "bytes 0-/10", "bytes 0-1",
        "items 0-1/2", "bytes0-1/2", "bytes 0-9223372036854775807/*",
    ])
    func refusesJunk(value: String) {
        #expect(ContentRange(value) == nil)
    }

    @Test("a size no reader can count with is an unknown one", .timeLimit(.minutes(3)))
    func absurdSizes() {
        let most = ContentRange.maximumTotal
        #expect(ContentRange("bytes 0-0/\(most)")?.total == most)
        for total in [most + 1, .max] {
            let range = ContentRange("bytes 4096-8191/\(total)")
            #expect(range?.start == 4096 && range?.end == 8191 && range?.total == nil)
            #expect(HLSByteRange.contentRangeStart("bytes 0-999/\(total)") == 0)
        }
        #expect(ContentRange("bytes 9223372036854775800-9223372036854775806/*") == nil)
        let whole = HTTPURLResponse(url: URL(string: "http://h/x")!, statusCode: 200, httpVersion: "HTTP/1.1",
                                    headerFields: ["Content-Length": "\(Int64.max)"])!
        #expect(AVIOReader.sizeFromResponse(whole, requestedOffset: 0) == nil)
        #expect(DASHManifest.parseByteRange("9223372036854775800-9223372036854775807") == nil)
        #expect(HTTPDiscIOReader.rangeHeader(offset: 9_223_372_036_854_775_800, length: 8)
                == "bytes=9223372036854775800-9223372036854775807")
    }

    @Test("every caller sees the same answer for a capitalised unit")
    func callersAgree() {
        #expect(AVIOReader.contentRangeSpan(response(206, "Bytes 0-1/10"))?.start == 0)
        #expect(HTTPDiscIOReader.parseContentRangeStart("Bytes 0-1/10") == 0)
        #expect(HTTPDiscIOReader.parseContentRangeTotal("Bytes 0-1/10") == 10)
        #expect(HLSByteRange.contentRangeStart("Bytes 0-1/10") == 0)
    }

    private func response(_ status: Int, _ range: String) -> HTTPURLResponse {
        HTTPURLResponse(url: URL(string: "http://h/x")!, statusCode: status, httpVersion: "HTTP/1.1",
                        headerFields: ["Content-Range": range])!
    }
}
