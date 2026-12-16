import Testing
import Foundation
@_spi(Diagnostics) @testable import AetherEngine

/// Shared source bytes: the Atmos confirmation pass opens its demuxer with the session's
/// `SourceByteStore`, so a pass over bytes the session already fetched costs the origin nothing.
@Suite("The Atmos confirmation pass reads the session's source bytes", .offCooperativePool, .timeLimit(.minutes(3)))
struct AtmosConfirmationPassReadsTheSessionsSourceBytesTests {

    /// Opens a confirmation pass on `url` with `store`, runs it to its first decoded frame, and
    /// returns the outcome with the bytes the pass's own reader took off the network.
    static func pass(_ url: URL, store: SourceByteStore?) -> (outcome: AtmosDetectionOutcome, networkBytes: Int64)? {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        guard AetherEngine.openAtmosConfirmationDemuxer(
            demuxer, url: url, reader: nil, formatHint: nil, headers: [:],
            callerProbesize: nil, callerMaxAnalyzeDuration: nil, sourceByteStore: store) else { return nil }
        let outcome = AetherEngine.detectAtmos(demuxer: demuxer, targetIndex: 0, options: AtmosDetectionOptions())
        return (outcome, demuxer.avioBytesFetched)
    }

    @Test("a second pass over bytes the store holds sends the origin no body")
    func secondPassIsServedByTheStore() throws {
        let bytes = try #require(Data(base64Encoded: AtmosDetectionProbeIntegrationTests.eac3PlainBase64,
                                      options: .ignoreUnknownCharacters))
        let origin = try #require(KeepAliveRangeOrigin(data: bytes, contentType: "video/mp4"))
        defer { origin.stop() }
        let store = SourceByteStore(hostDescription: "test")
        defer { store.end() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.mp4"))

        let first = try #require(Self.pass(url, store: store))
        #expect(first.outcome.stopReason == .frameDecoded)
        #expect(first.networkBytes > 0)
        #expect(store.status.residentBytes > 0, "the first pass wrote nothing into the store")

        // Measured on the second pass's own reader, not on the origin: the first pass's tail prefetch
        // can still be on its way to the origin when that pass closes, and would land in an origin count.
        let second = try #require(Self.pass(url, store: store))
        #expect(second.outcome.stopReason == .frameDecoded)
        #expect(second.networkBytes == 0, "the second pass fetched bytes the store held: \(origin.servedRanges)")
        #expect(store.status.hitBytes > 0)
    }
}
