import Testing
import Foundation
@testable import AetherEngine

/// #551: the store a prewarm fills and a later `load()` empties.
///
/// The rule the tests are here to pin is that adoption TAKES the entry. A session that has the
/// bytes owns them through its own reader, so a copy left behind would hold megabytes for an item
/// that is now playing, and the cap would then be spent on sources nobody is going to open.
@Suite("Source prewarm store (#551)")
struct SourcePrewarmStoreTests {

    @Test("Adoption owns the bytes even if completion runs before take returns", .timeLimit(.minutes(3)))
    func adoptWhileCommitting() async throws {
        let store = SourcePrewarmStore(totalByteCap: 1 << 20)
        let key = url("race")
        let handle = InFlightPrewarm(requestHeaders: [:])
        let prefix = entry(head: SourcePrewarmStore.inFlightAdoptionMinimumBytes)
        let complete = entry(head: 512 * 1024)
        let (stream, gate) = AsyncStream<Void>.makeStream()
        defer { gate.finish() }
        handle.earlyTail.startIfNeeded {
            Task {
                for await _ in stream {}
                return nil
            }
        }
        let task = try #require(handle.earlyTail.activeTask())
        store.registerInFlight(handle, for: key)
        handle.attach(snapshot: { minimum in prefix.head.data.count >= minimum ? prefix : nil }, cancel: {
            // Re-enter at the instant adoption has won but the handle is still registered.
            #expect(store.commitCompleted(complete, replacing: handle, for: key) == .adoptedInFlight)
        })
        #expect(store.take(for: key)?.byteCount == prefix.byteCount)
        #expect(task.isCancelled)
        gate.finish()
        _ = await task.value
        #expect(store.take(for: key) == nil)
        #expect(store.retainedBytes == 0)

        let winner = InFlightPrewarm(requestHeaders: [:])
        store.registerInFlight(winner, for: key)
        winner.attach(snapshot: { _ in prefix }, cancel: { Issue.record("Completed fetch cancelled") })
        #expect(store.commitCompleted(complete, replacing: winner, for: key) == .stored)
        #expect(winner.adoptIfReady(minimumBytes: 1, matchingHeaders: nil) == nil)
        #expect(store.take(for: key)?.byteCount == complete.byteCount)
        #expect(store.take(for: key) == nil)
    }

    private func url(_ name: String) -> URL {
        URL(string: "http://origin.test/\(name).mkv")!
    }

    private func entry(head: Int, at start: Int64 = 0, contentLength: Int64 = 1 << 30) -> PrewarmedSource {
        PrewarmedSource(head: ResidentSpan(start: start, data: Data(count: head)),
                        tail: nil,
                        contentLength: contentLength,
                        requestHeaders: [:],
                        resolvedURL: nil)
    }

    @Test("a stored source is served once and then gone")
    func adoptionTakesTheEntry() {
        let store = SourcePrewarmStore(totalByteCap: 1 << 20)
        store.store(entry(head: 4096, contentLength: 900), for: url("a"))

        let first = store.take(for: url("a"))
        #expect(first?.head.data.count == 4096)
        #expect(first?.contentLength == 900)
        #expect(store.take(for: url("a")) == nil, "the entry survived its adoption")
        #expect(store.retainedBytes == 0)
    }

    @Test("a source nobody warmed is a miss, not an empty span")
    func missIsNil() {
        let store = SourcePrewarmStore(totalByteCap: 1 << 20)
        #expect(store.take(for: url("never-warmed")) == nil)
    }

    @Test("the cap evicts the least recently stored source, not the newest one")
    func capEvictsOldest() {
        let store = SourcePrewarmStore(totalByteCap: 3000)
        store.store(entry(head: 1000), for: url("a"))
        store.store(entry(head: 1000), for: url("b"))
        store.store(entry(head: 1000), for: url("c"))
        #expect(store.retainedBytes == 3000)

        store.store(entry(head: 1000), for: url("d"))

        #expect(store.take(for: url("a")) == nil, "the oldest entry should have gone first")
        #expect(store.take(for: url("d"))?.head.data.count == 1000)
        #expect(store.take(for: url("b")) != nil)
        #expect(store.take(for: url("c")) != nil)
    }

    /// A budget larger than the whole store would otherwise evict every other entry to make room
    /// for one it cannot hold either. Refusing is the honest answer, and the caller hears it.
    @Test("an entry larger than the cap is refused and displaces nothing")
    func oversizedEntryIsRefused() {
        let store = SourcePrewarmStore(totalByteCap: 2000)
        store.store(entry(head: 1500), for: url("keeper"))

        let accepted = store.store(entry(head: 4000), for: url("too-big"))

        #expect(accepted == false)
        #expect(store.take(for: url("too-big")) == nil)
        #expect(store.take(for: url("keeper"))?.head.data.count == 1500,
                "an oversized store evicted an entry it then could not replace")
    }

    @Test("re-warming a source replaces its entry rather than counting twice")
    func restoreReplaces() {
        let store = SourcePrewarmStore(totalByteCap: 1 << 20)
        store.store(entry(head: 1000), for: url("a"))
        store.store(entry(head: 2000), for: url("a"))

        #expect(store.retainedBytes == 2000)
        #expect(store.take(for: url("a"))?.head.data.count == 2000)
    }

    @Test("the tail span counts toward the cap and travels with the entry")
    func tailCountsAndTravels() {
        let store = SourcePrewarmStore(totalByteCap: 1 << 20)
        let withTail = PrewarmedSource(head: ResidentSpan(start: 0, data: Data(count: 1000)),
                                       tail: ResidentSpan(start: 9000, data: Data(count: 500)),
                                       contentLength: 9500,
                                       requestHeaders: [:],
                                       resolvedURL: nil)
        store.store(withTail, for: url("a"))
        #expect(store.retainedBytes == 1500)

        let taken = store.take(for: url("a"))
        #expect(taken?.tail?.start == 9000)
        #expect(taken?.tail?.data.count == 500)
    }

    @Test("clear empties the store")
    func clearEmpties() {
        let store = SourcePrewarmStore(totalByteCap: 1 << 20)
        store.store(entry(head: 1000), for: url("a"))
        store.clear()
        #expect(store.retainedBytes == 0)
        #expect(store.take(for: url("a")) == nil)
    }
}
