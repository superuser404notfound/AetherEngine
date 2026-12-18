import Foundation
import Testing
@testable import AetherEngine

/// A session's byte store holds the bytes of one source. `preloadNext` opens another one while the
/// first still plays, so it must neither read that store nor leave it to the item it crosses into.
@Suite("A preloaded next item never shares the playing item's source bytes", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct PreloadedNextKeepsItsOwnSourceBytesTests {
    private let origin: RangeFilesOrigin

    init() throws { origin = try #require(RangeFilesOrigin()) }

    /// Serves a FLAC file of `blocks` whole blocks.
    private func serveFLAC(_ path: String, blocks: Int, sampleRate: Int = 44100) throws -> (url: URL, length: Int) {
        let file = try GaplessAudioFixture.writeFLAC(
            seconds: (Double(blocks) - 0.5) * Double(GaplessAudioFixture.blockSize) / Double(sampleRate),
            sampleRate: sampleRate)
        defer { try? FileManager.default.removeItem(at: file) }
        let data = try Data(contentsOf: file)
        origin.serve(path, data, contentType: "audio/flac")
        return (try #require(URL(string: origin.baseURL + path)), data.count)
    }

    private func sharingSession(_ url: URL) async throws -> AetherEngine {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.audioOnly = true
        options.autoplay = false
        options.preferredDecodePath = .software
        options.sharesSourceBytes = true
        _ = try await engine.load(url: url, options: options)
        #expect(engine.playbackBackend == .audio)
        return engine
    }

    @Test("the next item opens without the session's store, with or without its own headers")
    func nextItemOpensWithoutTheStore() async throws {
        defer { origin.stop() }
        let playing = try serveFLAC("/a.flac", blocks: 10)
        let engine = try await sharingSession(playing.url)
        defer { engine.stop() }
        let options = engine.loadedOptions
        #expect(engine.playbackOpenProfile(options: options).sourceByteStore === engine.sourceByteStore)
        #expect(engine.sourceByteStore != nil)
        #expect(engine.preloadOpenProfile(options: options, itemHeaders: nil).sourceByteStore == nil)
        let headers = RequestHeaderStore(["Authorization": "Bearer b"])
        let own = engine.preloadOpenProfile(options: options, itemHeaders: headers)
        #expect(own.sourceByteStore == nil)
        #expect(own.requestHeaders === headers)
    }

    @Test("an item of another length leaves the playing item's store on")
    func otherLengthItemLeavesTheStoreOn() async throws {
        defer { origin.stop() }
        let playing = try serveFLAC("/a.flac", blocks: 20)
        let next = try serveFLAC("/b.flac", blocks: 10)
        let engine = try await sharingSession(playing.url)
        defer { engine.stop() }
        let store = try #require(engine.sourceByteStore)
        engine.preloadNext(PreloadItem(url: next.url, token: "b"))
        try await waitFor { engine.preloadedNext != .preparing(token: "b") }
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        #expect(engine.sourceByteStore === store)
        #expect(store.isEnabled)
        #expect(store.knownLength == Int64(playing.length))
    }

    @Test("the crossing ends the old item's store and starts one for the new item")
    func crossingReplacesTheStore() async throws {
        defer { origin.stop() }
        let playing = try serveFLAC("/a.flac", blocks: 10)
        let next = try serveFLAC("/b.flac", blocks: 20)
        let engine = try await sharingSession(playing.url)
        defer { engine.stop() }
        let first = try #require(engine.sourceByteStore)
        var advanced: [String] = []
        let sub = engine.didAdvanceToPreloaded.sink { advanced.append($0) }
        defer { sub.cancel() }
        engine.preloadNext(PreloadItem(url: next.url, token: "b"))
        try await waitFor { engine.preloadedNext != .preparing(token: "b") }
        #expect(engine.preloadedNext == .ready(token: "b", join: .gapless))
        engine.play()
        try await waitFor { !advanced.isEmpty || engine.state == .ended }
        #expect(advanced == ["b"])
        #expect(engine.audioHost?.joinCommitsForTesting == 1)
        #expect(engine.loadedURL == next.url)
        #expect(!first.isEnabled)
        let second = try #require(engine.sourceByteStore)
        #expect(second !== first)
        #expect(second.isEnabled)
    }
}
