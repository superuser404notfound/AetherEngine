import Foundation
import Testing
@testable import AetherEngine

/// `LoadOptions.sharesSourceBytes` decides at load whether the session gets a byte store, and the
/// store is the one thing the readers look for. Off, or on a source the store cannot serve, there
/// is none and every reader fetches exactly as before.
@Suite("A session shares source bytes only when asked and when it can", .timeLimit(.minutes(3)))
struct SessionSharesSourceBytesOnlyWhenAskedTests {
    private let vod = URL(string: "https://media.example.test:8443/movie.mkv?token=secret")!

    private func shares(_ configure: (inout LoadOptions) -> Void = { _ in }, url: URL? = nil,
                        custom: Bool = false) -> Bool {
        var options = LoadOptions()
        configure(&options)
        return AetherEngine.sharesSourceBytes(url: url ?? vod, options: options, isCustomSource: custom)
    }

    @Test("off by default, so a load without the option gets no store")
    func offByDefault() {
        #expect(LoadOptions().sharesSourceBytes == false)
        #expect(LoadOptions().sourceByteStoreMemoryBytes == nil)
        #expect(!shares())
    }

    @Test("an HTTP(S) VOD load that asks gets a store")
    func vodThatAsksGetsOne() {
        #expect(shares { $0.sharesSourceBytes = true })
        #expect(shares({ $0.sharesSourceBytes = true }, url: URL(string: "http://127.0.0.1:9/a.mp4")!))
    }

    @Test("sources the store cannot serve get none, even when asked")
    func unservableSourcesGetNone() {
        #expect(!shares { $0.sharesSourceBytes = true; $0.isLive = true })
        #expect(!shares { $0.sharesSourceBytes = true; $0.nativeRemoteHLS = true })
        #expect(!shares({ $0.sharesSourceBytes = true }, custom: true))
        #expect(!shares({ $0.sharesSourceBytes = true }, url: URL(fileURLWithPath: "/tmp/a.mkv")))
    }

    @Test("a one-request origin (held connection, sequential) gets a store whose side readers read it only")
    func oneRequestOriginsGetAStoreReadOnlyBySideReaders() {
        #expect(shares { $0.sharesSourceBytes = true; $0.sequentialOrigin = true })
        #expect(shares { $0.sharesSourceBytes = true; $0.heldSourceConnection = true })
        var held = LoadOptions(); held.heldSourceConnection = true
        var sequential = LoadOptions(); sequential.sequentialOrigin = true
        #expect(AetherEngine.sideReadersReadStoreOnly(held))
        #expect(AetherEngine.sideReadersReadStoreOnly(sequential))
        #expect(!AetherEngine.sideReadersReadStoreOnly(LoadOptions()))
    }

    @Test("the store's log names host and port, never the path or query")
    func storeLogNamesHostOnly() {
        let capture = EngineLogCapture()
        defer { capture.end() }
        let store = SourceByteStore.forSession(url: vod, memoryBudgetBytes: 8 * 1024 * 1024)
        store.end()
        let lines = capture.lines.filter { $0.contains("[SourceByteStore]") }
        #expect(lines.contains { $0.contains("created key=media.example.test:8443 budget=8MB") })
        #expect(!lines.contains { $0.contains("movie") || $0.contains("token") })
    }

    @Test("a budget below one block is raised to one block, nil is the platform budget")
    func budgetIsBounded() {
        #expect(SourceByteStore(hostDescription: "h", memoryBudgetBytes: 1).memoryBudgetBytes
                == Int(SourceByteStore.blockSize))
        #expect(SourceByteStore(hostDescription: "h").memoryBudgetBytes
                == SourceByteStore.platformMemoryBudgetBytes)
    }

    @Test("session parking normalizes sharesSourceBytes and sourceByteStoreMemoryBytes out of the key")
    func parkingKeyNormalizesStoreOptions() {
        var a = LoadOptions()
        a.sharesSourceBytes = true
        a.sourceByteStoreMemoryBytes = 16 * 1024 * 1024
        var b = LoadOptions()
        b.sharesSourceBytes = false
        b.sourceByteStoreMemoryBytes = nil
        #expect(a.normalizedForSessionParking == b.normalizedForSessionParking)
    }

    @Test("makeSourceByteStoreIfShared keeps a live store across a session-preserving reload and replaces it on a new load")
    @MainActor
    func keepExistingAcrossReload() throws {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.sharesSourceBytes = true
        engine.makeSourceByteStoreIfShared(url: vod, options: options)
        let first = engine.sourceByteStore
        #expect(first != nil)

        engine.makeSourceByteStoreIfShared(url: vod, options: options, keepExisting: true)
        #expect(engine.sourceByteStore === first, "a session-preserving reload must reuse the live store")

        engine.makeSourceByteStoreIfShared(url: vod, options: options, keepExisting: false)
        #expect(engine.sourceByteStore !== first, "a fresh load must replace the store")
        #expect(first?.isEnabled == false)
        engine.endSourceByteStore()
    }

    @Test("a native HTTP load shares the playback store with restarts and the disk tier", .timeLimit(.minutes(3)))
    @MainActor
    func nativePlaybackStore() async throws {
        let origin = try #require(KeepAliveRangeOrigin(data: ScrubLadderFixture.data, contentType: "video/mp4"))
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.mp4"))
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(autoplay: false)
        options.sharesSourceBytes = true
        try await engine.load(url: url, options: options)
        let store = try #require(engine.sourceByteStore)
        let session = try #require(engine.nativeVideoSession)
        #expect(session.openProfile.sourceByteStore === store)
        #expect(session.restartReopenProfile.sourceByteStore === store)
        #expect(session.companionOpenProfile.sourceByteStore == nil)
        #expect(store.diskFolder != nil)
        engine.stop()
        #expect(store.diskFolder == nil)
        #expect(!store.isEnabled)
    }

    @Test("an extractor on the loaded URL, built before the load, reads its stills from the session's bytes",
          .timeLimit(.minutes(3)))
    @MainActor
    func hostExtractorReadsTheStore() async throws {
        let origin = try #require(KeepAliveRangeOrigin(data: ScrubLadderFixture.data, contentType: "video/mp4"))
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.mp4"))
        let engine = try AetherEngine()
        defer { engine.stop() }
        let extractor = engine.makeFrameExtractor(url: url)
        var options = LoadOptions(autoplay: false)
        options.sharesSourceBytes = true
        try await engine.load(url: url, options: options)
        let store = try #require(engine.sourceByteStore)
        try #require(store.status.residentBytes == Int64(ScrubLadderFixture.data.count))
        // Nobody answers any more, so a picture can only come from the store.
        origin.stop()
        #expect(await extractor.snapshot(at: 1) != nil)
        await extractor.shutdown()
    }

    @Test("the lookup answers for the loaded URL and headers only, follows a new load and is empty after the end")
    @MainActor
    func lookupFollowsTheSession() throws {
        let engine = try AetherEngine()
        var options = LoadOptions()
        options.sharesSourceBytes = true
        let other = try #require(URL(string: vod.absoluteString + "?copy=1"))
        func found(_ url: URL, _ headers: [String: String] = [:]) -> SourceByteStore? {
            engine.sessionByteStores.store(for: url, headers: headers)
        }
        #expect(found(vod) == nil)
        engine.makeSourceByteStoreIfShared(url: vod, options: options)
        let first = try #require(engine.sourceByteStore)
        #expect(found(vod) === first)
        #expect(found(other) == nil)
        #expect(found(vod, ["Authorization": "x"]) == nil, "other headers may bring another answer")
        engine.makeSourceByteStoreIfShared(url: other, options: options)
        #expect(found(vod) == nil)
        #expect(found(other) === engine.sourceByteStore)
        engine.sourceByteStore?.forbidSideFetches()
        #expect(found(other) == nil, "a one-request origin")
        engine.endSourceByteStore()
        #expect(found(other) == nil)
    }

    @Test("an extractor already open before the load moves to the session's bytes", .timeLimit(.minutes(3)))
    @MainActor
    func openExtractorMovesToTheStore() async throws {
        let origin = try #require(KeepAliveRangeOrigin(data: ScrubLadderFixture.data, contentType: "video/mp4"))
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.mp4"))
        let engine = try AetherEngine()
        defer { engine.stop() }
        let extractor = engine.makeFrameExtractor(url: url)
        #expect(await extractor.snapshot(at: 0) != nil)
        var options = LoadOptions(autoplay: false)
        options.sharesSourceBytes = true
        try await engine.load(url: url, options: options)
        let store = try #require(engine.sourceByteStore)
        let before = store.status.hitBytes
        #expect(await extractor.snapshot(at: 1.5) != nil)
        #expect(store.status.hitBytes > before)
        await extractor.shutdown()
    }

    @Test("strict disk admission leaves the native source store in memory", .timeLimit(.minutes(3)),
          arguments: [true, false])
    @MainActor
    func strictDiskAdmission(hardLimit: Bool) async throws {
        let origin = try #require(KeepAliveRangeOrigin(data: ScrubLadderFixture.data, contentType: "video/mp4"))
        defer { origin.stop() }
        let url = try #require(URL(string: "http://127.0.0.1:\(origin.port)/movie.mp4"))
        let engine = try AetherEngine()
        defer { engine.stop() }
        var options = LoadOptions(autoplay: false)
        options.sharesSourceBytes = true
        if hardLimit { options.sessionCacheHardLimitBytes = 16 << 20 }
        else { options.sessionCacheFreeReserveBytes = 1 }
        try await engine.load(url: url, options: options)
        let store = try #require(engine.sourceByteStore)
        #expect(engine.nativeVideoSession?.openProfile.sourceByteStore === store)
        #expect(store.diskFolder == nil)
    }

    @Test("a validator mismatch stays disabled through reload, including the one-request restriction")
    @MainActor
    func disabledAcrossReload() throws {
        let engine = try AetherEngine()
        defer { engine.endSourceByteStore() }
        var options = LoadOptions()
        options.sharesSourceBytes = true
        engine.makeSourceByteStoreIfShared(url: vod, options: options)
        let store = try #require(engine.sourceByteStore)
        store.forbidSideFetches()
        #expect(store.admitResponse(totalLength: 10, etag: nil, lastModified: nil))
        #expect(!store.admitResponse(totalLength: 11, etag: nil, lastModified: nil))
        engine.makeSourceByteStoreIfShared(url: vod, options: options, keepExisting: true)
        #expect(engine.sourceByteStore === store)
        #expect(engine.sourceByteStore?.isEnabled == false)
        #expect(!store.sideFetchesAllowed)
    }

    @Test("the memprobe names the store only when the session has one")
    func memprobeFieldOnlyWithStore() {
        #expect(AetherEngine.sourceByteStoreFragment(nil) == "")
        let store = SourceByteStore(hostDescription: "h", memoryBudgetBytes: 8 * 1024 * 1024)
        #expect(AetherEngine.sourceByteStoreFragment(store.status) == "store=0/0MB storeHitMB=0 ")
        store.end()
        #expect(AetherEngine.sourceByteStoreFragment(store.status).hasSuffix("storeOff "))
    }
}
