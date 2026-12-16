import Testing
import Foundation
@_spi(Diagnostics) @testable import AetherEngine

/// Shared source bytes: the Atmos confirmation pass opens its demuxer with the session's
/// `SourceByteStore`, so a pass over bytes the session already fetched costs the origin nothing.
@Suite("The Atmos confirmation pass reads the session's source bytes", .offCooperativePool, .timeLimit(.minutes(3)))
struct AtmosConfirmationPassReadsTheSessionsSourceBytesTests {

    /// Opens a confirmation pass on `url` with `store` and runs it to its first decoded frame.
    static func pass(_ url: URL, store: SourceByteStore?) -> AtmosDetectionOutcome? {
        let demuxer = Demuxer()
        defer { demuxer.close() }
        guard AetherEngine.openAtmosConfirmationDemuxer(
            demuxer, url: url, reader: nil, formatHint: nil, headers: [:],
            callerProbesize: nil, callerMaxAnalyzeDuration: nil, sourceByteStore: store) else { return nil }
        return AetherEngine.detectAtmos(demuxer: demuxer, targetIndex: 0, options: AtmosDetectionOptions())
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
        #expect(first.stopReason == .frameDecoded)
        #expect(store.status.residentBytes > 0, "the first pass wrote nothing into the store")
        let servedAfterFirst = origin.servedByteCount

        let second = try #require(Self.pass(url, store: store))
        #expect(second.stopReason == .frameDecoded)
        #expect(origin.servedByteCount == servedAfterFirst,
                "the second pass fetched bytes the store held: \(origin.servedRanges)")
        #expect(store.status.hitBytes > 0)
    }
}
