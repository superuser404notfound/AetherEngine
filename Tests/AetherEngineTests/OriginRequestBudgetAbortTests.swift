import Testing
import Foundation
@testable import AetherEngine

/// Audit DMX-112: a pump parked in `OriginRequestBudget.acquire` ignored `markClosed()`, so a torn
/// down session stayed in the origin's FIFO and in the race for the next pacer token, and could take
/// the very slot the new session was waiting for. `shouldAbort` is polled once per slice in both
/// waits, and an aborted caller consumes nothing.
@Suite("Origin request budget abort", .serialized, .timeLimit(.minutes(3)))
struct OriginRequestBudgetAbortTests {

    @Test("a strict metadata caller never overcommits a full origin on timeout")
    func strictSlotTimeout() {
        let budget = OriginRequestBudget()
        budget.setHostLimit(1, for: url)
        let held = budget.acquire(for: url, label: "holder", timeout: 1)
        defer { budget.release(held) }
        let refused = budget.acquire(for: url, label: "metadata", timeout: 0.01, allowOvercommit: false)
        #expect(refused == nil)
        #expect(budget.snapshot(for: url)?.inflight == 1)
        #expect(budget.snapshot(for: url)?.peakInflight == 1)
        #expect(budget.snapshot(for: url)?.waiting == 0)
    }

    private let url = URL(string: "https://abort.example.com:443/movie.mkv")!

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var _value = false
        var value: Bool { lock.withLock { _value } }
        func set() { lock.withLock { _value = true } }
    }

    private final class Result: @unchecked Sendable {
        private let lock = NSLock()
        private var _done = false
        private var _ticket: OriginRequestBudget.Ticket?
        var done: Bool { lock.withLock { _done } }
        var ticket: OriginRequestBudget.Ticket? { lock.withLock { _ticket } }
        func finish(_ ticket: OriginRequestBudget.Ticket?) { lock.withLock { _ticket = ticket; _done = true } }
    }

    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var nanoseconds: UInt64 = 1_000_000_000
        func now() -> DispatchTime { lock.withLock { DispatchTime(uptimeNanoseconds: nanoseconds) } }
        func advance(by seconds: TimeInterval) {
            lock.withLock { nanoseconds += UInt64((seconds * 1_000_000_000).rounded()) }
        }
    }

    @Test("a caller parked for a slot leaves on abort without taking or holding one",
          .timeLimit(.minutes(3)))
    func slotWaitAborts() async throws {
        let budget = OriginRequestBudget()
        budget.setHostLimit(1, for: url)
        let held = budget.acquire(for: url, label: "holder", timeout: 1)
        let abort = Flag()
        let outcome = Result()
        let target = url
        Thread.detachNewThread {
            // 120 s: the abort, not this budget, is what must end the wait.
            outcome.finish(budget.acquire(for: target, label: "pump", timeout: 120,
                                          shouldAbort: { abort.value }))
        }
        try await waitFor { budget.snapshot(for: url)?.waiting == 1 }

        abort.set()
        try await waitFor { outcome.done }
        #expect(outcome.ticket == nil, "an aborted acquire must not hand out a ticket")
        #expect(budget.snapshot(for: url)?.waiting == 0, "the aborted caller left the FIFO")
        #expect(budget.snapshot(for: url)?.inflight == 1, "only the holder is on the books")

        // The slot the holder gives back goes to the next caller, not to a waiter that left.
        budget.release(held)
        let next = budget.acquire(for: url, label: "next", timeout: 1)
        #expect(next?.granted == true)
        #expect(next?.waitedMs == 0)
        budget.release(next)
        #expect(budget.snapshot(for: url)?.inflight == 0)
    }

    @Test("a caller parked for the pacer leaves on abort and leaves the tokens alone",
          .timeLimit(.minutes(3)))
    func pacerWaitAborts() async throws {
        let clock = ManualClock()
        let budget = OriginRequestBudget(now: clock.now)
        budget.noteRefusal(for: url, status: 429)
        let abort = Flag()
        let outcome = Result()
        let target = url
        Thread.detachNewThread {
            outcome.finish(budget.acquire(for: target, label: "pump", timeout: 120,
                                          shouldAbort: { abort.value }))
        }
        try await waitFor { budget.snapshot(for: url)?.paced == true && budget.snapshot(for: url)?.inflight == 0 }

        abort.set()
        try await waitFor { outcome.done }
        #expect(outcome.ticket == nil)
        #expect(budget.snapshot(for: url)?.inflight == 0, "an aborted caller is not on the link")

        // The bucket holds its full burst of two once the quiet period has passed: the aborted
        // caller consumed none of it.
        clock.advance(by: 4)
        for _ in 0..<2 {
            let ticket = budget.tryAcquire(for: url, label: "next")
            #expect(ticket?.granted == true, "a token went to the caller that had left")
            budget.release(ticket)
        }
    }

    @Test("an abort that is already set returns before anything is taken")
    func abortBeforeTheWait() {
        let budget = OriginRequestBudget()
        #expect(budget.acquire(for: url, label: "pump", timeout: 1, shouldAbort: { true }) == nil)
        #expect(budget.snapshot(for: url) == nil, "nothing was counted for an aborted caller")
    }

    @Test("a caller that is never aborted waits and is granted as before")
    func noAbortKeepsTheOldBehaviour() async throws {
        let budget = OriginRequestBudget()
        budget.setHostLimit(1, for: url)
        let held = budget.acquire(for: url, label: "holder", timeout: 1)
        let outcome = Result()
        let target = url
        Thread.detachNewThread {
            outcome.finish(budget.acquire(for: target, label: "pump", timeout: 120,
                                          shouldAbort: { false }))
        }
        try await waitFor { budget.snapshot(for: url)?.waiting == 1 }
        budget.release(held)
        try await waitFor { outcome.done }
        #expect(outcome.ticket?.granted == true)
        budget.release(outcome.ticket)
        #expect(budget.snapshot(for: url)?.inflight == 0)
    }

    @Test("pacerOnly overcommit grants a free concurrency slot after pacer timeout")
    func pacerOnlyGrantsFreeConcurrencySlotAfterPacerTimeout() {
        let clock = ManualClock()
        let budget = OriginRequestBudget(now: clock.now)
        budget.noteRefusal(for: url, status: 429)

        let ticket = budget.acquire(for: url, label: "paced", timeout: 0.02, overcommit: .pacerOnly)
        #expect(ticket?.granted == true)
        #expect(budget.snapshot(for: url)?.inflight == 1)
        budget.release(ticket)
        #expect(budget.snapshot(for: url)?.inflight == 0)

        // Also verify when one slot is already held below a multi-slot limit.
        let multiBudget = OriginRequestBudget(now: clock.now)
        multiBudget.setHostLimit(2, for: url)
        let held = multiBudget.acquire(for: url, label: "holder", timeout: 1)
        defer { multiBudget.release(held) }
        multiBudget.noteRefusal(for: url, status: 429)

        let second = multiBudget.acquire(for: url, label: "second", timeout: 0.02, overcommit: .pacerOnly)
        #expect(second?.granted == true)
        #expect(multiBudget.snapshot(for: url)?.inflight == 2)
        #expect(multiBudget.snapshot(for: url)?.peakInflight == 2)
        multiBudget.release(second)
        #expect(multiBudget.snapshot(for: url)?.inflight == 1)
    }

    @Test("pacerOnly overcommit returns nil when concurrency limit is full")
    func pacerOnlyRefusesWhenConcurrencyLimitIsFull() {
        // Unpaced saturated origin.
        let unpaced = OriginRequestBudget()
        unpaced.setHostLimit(1, for: url)
        let unpacedHeld = unpaced.acquire(for: url, label: "holder", timeout: 1)
        defer { unpaced.release(unpacedHeld) }
        let unpacedRefused = unpaced.acquire(
            for: url, label: "caller", timeout: 0.02, overcommit: .pacerOnly
        )
        #expect(unpacedRefused == nil)
        #expect(unpaced.snapshot(for: url)?.inflight == 1)
        #expect(unpaced.snapshot(for: url)?.peakInflight == 1)
        #expect(unpaced.snapshot(for: url)?.waiting == 0)

        // Paced AND saturated origin.
        let clock = ManualClock()
        let paced = OriginRequestBudget(now: clock.now)
        paced.setHostLimit(1, for: url)
        let pacedHeld = paced.acquire(for: url, label: "holder", timeout: 1)
        defer { paced.release(pacedHeld) }
        paced.noteRefusal(for: url, status: 429)

        let pacedRefused = paced.acquire(
            for: url, label: "caller", timeout: 0.02, overcommit: .pacerOnly
        )
        #expect(pacedRefused == nil)
        #expect(paced.snapshot(for: url)?.inflight == 1)
        #expect(paced.snapshot(for: url)?.peakInflight == 1)
        #expect(paced.snapshot(for: url)?.waiting == 0)
    }

    @Test("AbortSignal wakes parked slot and pacer waits immediately without leaking slots",
          .timeLimit(.minutes(3)))
    func abortSignalWakesSlotAndPacerWaitsImmediately() async throws {
        let target = url

        // 1. Concurrency-slot wait with 120 s timeout wakes immediately on abortSignal.abort().
        let slotBudget = OriginRequestBudget()
        slotBudget.setHostLimit(1, for: target)
        let held = slotBudget.acquire(for: target, label: "holder", timeout: 1)
        let slotSignal = OriginRequestBudget.AbortSignal()
        let slotOutcome = Result()
        Thread.detachNewThread {
            slotOutcome.finish(slotBudget.acquire(
                for: target, label: "waiter", timeout: 120, abortSignal: slotSignal
            ))
        }
        try await waitFor { slotBudget.snapshot(for: target)?.waiting == 1 }

        slotSignal.abort()
        try await waitFor { slotOutcome.done }
        #expect(slotOutcome.ticket == nil)
        #expect(slotBudget.snapshot(for: target)?.waiting == 0)
        #expect(slotBudget.snapshot(for: target)?.inflight == 1)

        slotBudget.release(held)
        let next = slotBudget.acquire(for: target, label: "next", timeout: 1)
        #expect(next?.granted == true)
        #expect(next?.waitedMs == 0)
        slotBudget.release(next)
        #expect(slotBudget.snapshot(for: target)?.inflight == 0)

        // 2. Pacer wait with 120 s timeout wakes immediately on abortSignal.abort() without consuming tokens.
        let clock = ManualClock()
        let pacerBudget = OriginRequestBudget(now: clock.now)
        pacerBudget.noteRefusal(for: target, status: 429)
        let pacerSignal = OriginRequestBudget.AbortSignal()
        let pacerOutcome = Result()
        Thread.detachNewThread {
            pacerOutcome.finish(pacerBudget.acquire(
                for: target, label: "waiter", timeout: 120, abortSignal: pacerSignal
            ))
        }
        try await waitFor {
            pacerBudget.snapshot(for: target)?.paced == true
                && pacerBudget.snapshot(for: target)?.inflight == 0
        }

        pacerSignal.abort()
        try await waitFor { pacerOutcome.done }
        #expect(pacerOutcome.ticket == nil)
        #expect(pacerBudget.snapshot(for: target)?.inflight == 0)

        clock.advance(by: 4)
        for _ in 0..<2 {
            let tokenTicket = pacerBudget.tryAcquire(for: target, label: "next")
            #expect(tokenTicket?.granted == true)
            pacerBudget.release(tokenTicket)
        }

        // 3. Back-to-back release() and abort() returns the handed-off slot cleanly rather than leaking it.
        let raceBudget = OriginRequestBudget()
        raceBudget.setHostLimit(1, for: target)
        let raceHeld = raceBudget.acquire(for: target, label: "holder", timeout: 1)
        let raceAborted = Flag()
        let raceSignal = OriginRequestBudget.AbortSignal()
        let raceOutcome = Result()
        Thread.detachNewThread {
            raceOutcome.finish(raceBudget.acquire(
                for: target, label: "waiter", timeout: 120,
                abortSignal: raceSignal, shouldAbort: { raceAborted.value }
            ))
        }
        try await waitFor { raceBudget.snapshot(for: target)?.waiting == 1 }

        raceAborted.set()
        raceBudget.release(raceHeld)
        raceSignal.abort()
        try await waitFor { raceOutcome.done }
        #expect(raceOutcome.ticket == nil)
        #expect(raceBudget.snapshot(for: target)?.waiting == 0)
        #expect(raceBudget.snapshot(for: target)?.inflight == 0)

        let postRace = raceBudget.acquire(for: target, label: "post-race", timeout: 1)
        #expect(postRace?.granted == true)
        raceBudget.release(postRace)
        #expect(raceBudget.snapshot(for: target)?.inflight == 0)
    }

    @Test("acquireAll never holds parent slot idle while waiting on destination and survives concurrent noteRedirect")
    func acquireAllNeverHoldsParentSlotWhileWaitingOnDestinationAndSurvivesConcurrentRedirect() async throws {
        // 1. Capped parent (a-portal) must remain inflight == 0 while acquireAll waits on full z-cdn.
        let budget = OriginRequestBudget()
        let portal = URL(string: "https://a-portal.example/master.m3u8")!
        let videoCDN = URL(string: "https://z-video-cdn.example/v1.ts")!
        budget.setHostLimit(1, for: portal)
        budget.setHostLimit(1, for: videoCDN)

        let cdnHolder = try #require(budget.tryAcquire(for: videoCDN, label: "cdn-holder"))
        defer { budget.release(cdnHolder) }

        let abortSignal = OriginRequestBudget.AbortSignal()
        final class MultiResult: @unchecked Sendable {
            private let lock = NSLock()
            private var _done = false
            private var _tickets: [OriginRequestBudget.Ticket]?
            var done: Bool { lock.withLock { _done } }
            var tickets: [OriginRequestBudget.Ticket]? { lock.withLock { _tickets } }
            func finish(_ t: [OriginRequestBudget.Ticket]?) { lock.withLock { _tickets = t; _done = true } }
        }
        let videoOutcome = MultiResult()
        Thread.detachNewThread {
            videoOutcome.finish(budget.acquireAll(
                for: videoCDN, parents: [portal], label: "video",
                timeout: 60, overcommit: .pacerOnly, abortSignal: abortSignal
            ))
        }
        try await waitFor { budget.snapshot(for: videoCDN)?.waiting == 1 || videoOutcome.done }
        try #require(!videoOutcome.done, "the video waiter left before it parked")
        // Portal must NOT be held idle while video waits on videoCDN.
        #expect(budget.snapshot(for: portal)?.inflight == 0)
        let companionRefresh = budget.tryAcquire(for: portal, label: "companion-playlist")
        #expect(companionRefresh?.granted == true)
        budget.release(companionRefresh)

        abortSignal.abort()
        try await waitFor { videoOutcome.done }
        #expect(videoOutcome.tickets == nil)

        // 2. Concurrent noteRedirect folding a shared CDN into a-portal must never AB-BA deadlock.
        let redirectBudget = OriginRequestBudget()
        let portalA = URL(string: "https://a-portal.example/m.m3u8")!
        let portalB = URL(string: "https://b-portal.example/m.m3u8")!
        let cdnC = URL(string: "https://c-cdn.example/seg.ts")!
        redirectBudget.setHostLimit(1, for: portalA)
        redirectBudget.setHostLimit(1, for: portalB)
        redirectBudget.setHostLimit(1, for: cdnC)

        // Occupy cdnC temporarily so Reader 1 parks cleanly without grabbing portalB.
        let tempC = try #require(redirectBudget.tryAcquire(for: cdnC, label: "tempC"))
        let r1 = MultiResult()
        Thread.detachNewThread {
            r1.finish(redirectBudget.acquireAll(
                for: cdnC, parents: [portalB], label: "r1", timeout: 60, overcommit: .pacerOnly
            ))
        }
        // 60 s and the `done` exit for the reason in fifoArrivalOrderPreventsMutualWaiterStarvation: a
        // starved poll must not outlast the waiter and then wait for a `waiting == 1` that never comes.
        try await waitFor { redirectBudget.snapshot(for: cdnC)?.waiting == 1 || r1.done }
        // Fold cdnC under portalA while r1 is parked, then release tempC so 1 slot per chain is free.
        redirectBudget.noteRedirect(from: portalA, to: cdnC)
        redirectBudget.release(tempC)

        try await waitFor { r1.done }
        #expect(r1.tickets != nil)
        for t in r1.tickets ?? [] { redirectBudget.release(t) }
        #expect(redirectBudget.snapshot(for: portalA)?.inflight == 0)
        #expect(redirectBudget.snapshot(for: portalB)?.inflight == 0)
    }

    @Test("abort during pacer .spent and slot-deadline handoff returns nil without leaking slots or burning pacer tokens")
    func abortDuringPacerSpentAndSlotDeadlineHandoffReturnsNilWithoutLeakingOrBurningTokens() async throws {
        // 1. Pacer .spent fallthrough under .pacerOnly when shouldAbort becomes true right as pacer spends timeout.
        let clock = ManualClock()
        let pacerSpentBudget = OriginRequestBudget(now: clock.now)
        pacerSpentBudget.noteRefusal(for: url, status: 429)
        var calls = 0
        let leaked = pacerSpentBudget.acquire(
            for: url, label: "spent-abort", timeout: 0.002,
            overcommit: .pacerOnly,
            shouldAbort: {
                calls += 1
                // False on entry + initial pacer check, true once pacer spend falls through.
                return calls >= 3
            }
        )
        #expect(leaked == nil)
        #expect((pacerSpentBudget.snapshot(for: url)?.inflight ?? 0) == 0)

        // 2. Aborting during concurrency-slot wait refunds the pacer token consumed before entering the slot queue.
        let tokenClock = ManualClock()
        let tokenBudget = OriginRequestBudget(now: tokenClock.now)
        tokenBudget.setHostLimit(1, for: url)
        let holder = try #require(tokenBudget.acquire(for: url, label: "holder", timeout: 1))
        tokenBudget.noteRefusal(for: url, status: 429)
        // Advance past quiet period (5 s) + 2 s refill => 1.0 pacer token available while slot is still full.
        tokenClock.advance(by: 7)

        let slotAbort = OriginRequestBudget.AbortSignal()
        let waiterRes = Result()
        let target = url
        Thread.detachNewThread {
            waiterRes.finish(tokenBudget.acquire(
                for: target, label: "aborted-waiter", timeout: 60,
                overcommit: .pacerOnly, abortSignal: slotAbort
            ))
        }
        try await waitFor { tokenBudget.snapshot(for: url)?.waiting == 1 || waiterRes.done }
        try #require(!waiterRes.done, "the waiter left before it parked")
        slotAbort.abort()
        try await waitFor { waiterRes.done }
        #expect(waiterRes.ticket == nil)
        tokenBudget.release(holder)

        // Replacement caller must get the refunded pacer token immediately via tryAcquire.
        let replacement = tokenBudget.tryAcquire(for: url, label: "replacement")
        #expect(replacement?.granted == true)
        tokenBudget.release(replacement)
    }

    @Test("originKey normalization collapses RFC 6454 equivalents and setHostLimit(nil) clears unrefused host caps")
    func originKeyNormalizationAndSetHostLimitNilReset() {
        let budget = OriginRequestBudget()
        let implicit = URL(string: "https://EXAMPLE.COM/live/master.m3u8")!
        let explicit = URL(string: "HTTPS://example.com:443/live/seg1.ts")!

        budget.setHostLimit(1, for: implicit)
        #expect(budget.sharesBudget(between: implicit, and: explicit))
        #expect(budget.admissionKeys(for: explicit, parents: [implicit]).count == 1)
        #expect(budget.limit(for: explicit) == 1)

        // Clearing host limit on an unrefused origin restores nil limit.
        budget.setHostLimit(nil, for: implicit)
        #expect(budget.limit(for: implicit) == nil)
        #expect(budget.limit(for: explicit) == nil)

        // Clearing host limit on an origin that also witnessed an HTTP refusal preserves the learned refusal limit.
        let clock = ManualClock()
        let refusedBudget = OriginRequestBudget(now: clock.now)
        let t1 = refusedBudget.acquire(for: implicit, label: "a", timeout: 1)
        let t2 = refusedBudget.acquire(for: implicit, label: "b", timeout: 1)
        let t3 = refusedBudget.acquire(for: implicit, label: "c", timeout: 1)
        let t4 = refusedBudget.acquire(for: implicit, label: "d", timeout: 1)
        refusedBudget.noteRefusal(for: implicit, status: 429) // peak 4 -> learned limit 2
        refusedBudget.release(t1); refusedBudget.release(t2); refusedBudget.release(t3); refusedBudget.release(t4)
        #expect(refusedBudget.limit(for: implicit) == 2)
        refusedBudget.setHostLimit(1, for: implicit)
        #expect(refusedBudget.limit(for: implicit) == 1)
        refusedBudget.setHostLimit(nil, for: implicit)
        #expect(refusedBudget.limit(for: implicit) == 2)
    }

    @Test("FIFO arrival order prevents mutual starvation between single-origin waiters and MultiWaiters, and stamps waitedMs")
    func fifoArrivalOrderPreventsMutualWaiterStarvation() async throws {
        final class FlagBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: T
            init(_ value: T) { self._value = value }
            var value: T {
                get { lock.withLock { _value } }
                set { lock.withLock { _value = newValue } }
            }
        }

        // The waiters' timeouts only bound a real starvation: the barging loops keep running until the
        // waiter is served, so a starved waiter still fails at its timeout. At 0.5 and 0.6 s a loaded CI
        // runner ran past them between steps and failed a fair grant (CI, 2026-12-12). At 5 s the
        // one-thread pool left the `waiting == 1` poll unscheduled until the waiter had timed out, and
        // the poll then waited forever (extended CI, main 8c8300064). Two waits of 60 s stay inside the
        // suite's 3 min limit, and each poll also ends once its waiter is done.
        let waiterTimeout: TimeInterval = 60
        let budget = OriginRequestBudget()
        let portal = URL(string: "https://portal.fair.example/master.m3u8")!
        let cdn = URL(string: "https://cdn.fair.example/seg.ts")!

        // Direction 1: portal hostLimit=1, cdn uncapped. Single-origin playlist waiter arrives BEFORE
        // two MultiWaiter [cdn, portal] segment workers and must be granted before they monopolize portal.
        budget.setHostLimit(1, for: portal)
        let seed = try #require(budget.acquire(for: portal, label: "seed", timeout: 1))

        let playlistTicketsBox = FlagBox<[OriginRequestBudget.Ticket]?>(nil)
        let playlistDone = FlagBox(false)
        Thread.detachNewThread {
            playlistTicketsBox.value = budget.acquireAll(
                for: portal, parents: [portal], label: "playlist", timeout: waiterTimeout, overcommit: .pacerOnly)
            playlistDone.value = true
        }
        try await waitFor { budget.snapshot(for: portal)?.waiting == 1 || playlistDone.value }

        let stopLoop = FlagBox(false)
        for idx in 0..<2 {
            Thread.detachNewThread {
                while !stopLoop.value {
                    if let tickets = budget.acquireAll(
                        for: cdn, parents: [portal], label: "seg-\(idx)", timeout: 0.2, overcommit: .pacerOnly) {
                        Thread.sleep(forTimeInterval: 0.015)
                        for t in tickets { budget.release(t) }
                    }
                }
            }
        }
        try await waitFor { (budget.snapshot(for: portal)?.waiting ?? 0) >= 2 || playlistDone.value }
        budget.release(seed)

        try await waitFor { playlistDone.value }
        stopLoop.value = true
        let playlistTickets = try #require(playlistTicketsBox.value, "single-origin playlist waiter starved behind MultiWaiters")
        for t in playlistTickets { budget.release(t) }
        try await waitFor { (budget.snapshot(for: portal)?.inflight ?? 0) == 0 && (budget.snapshot(for: portal)?.waiting ?? 0) == 0 }

        // Direction 2: portal hostLimit=1, cdn hostLimit=1. MultiWaiter [cdn, portal] arrives BEFORE
        // staggered single-origin callers and must be granted via head-of-line reservation with waitedMs > 0.
        budget.setHostLimit(1, for: cdn)
        let holdPortal = try #require(budget.acquire(for: portal, label: "hold-p", timeout: 1))
        let holdCDN = try #require(budget.acquire(for: cdn, label: "hold-c", timeout: 1))

        let multiResultBox = FlagBox<[OriginRequestBudget.Ticket]?>(nil)
        let multiDone = FlagBox(false)
        Thread.detachNewThread {
            multiResultBox.value = budget.acquireAll(
                for: cdn, parents: [portal], label: "multi", timeout: waiterTimeout, overcommit: .pacerOnly)
            multiDone.value = true
        }
        try await waitFor { budget.snapshot(for: cdn)?.waiting == 1 || multiDone.value }

        let stopSingles = FlagBox(false)
        let portalBarged = FlagBox(0)
        Thread.detachNewThread {
            while !stopSingles.value {
                if let t = budget.acquire(for: portal, label: "barge-p", timeout: 0.1, overcommit: .pacerOnly) {
                    portalBarged.value += 1
                    Thread.sleep(forTimeInterval: 0.015)
                    budget.release(t)
                }
            }
        }
        Thread.detachNewThread {
            while !stopSingles.value {
                if let t = budget.acquire(for: cdn, label: "barge-c", timeout: 0.1, overcommit: .pacerOnly) {
                    Thread.sleep(forTimeInterval: 0.015)
                    budget.release(t)
                }
            }
        }

        budget.release(holdPortal)
        _ = try await waitFor(upTo: .milliseconds(35)) { portalBarged.value >= 1 }
        budget.release(holdCDN)

        try await waitFor { multiDone.value }
        stopSingles.value = true
        let multiTickets = try #require(multiResultBox.value, "MultiWaiter starved behind staggered single-origin callers")
        #expect(multiTickets.allSatisfy { $0.waitedMs > 0 })
        for t in multiTickets { budget.release(t) }
    }

    @Test("noteRedirect wakes already-parked single-origin waiters when merged limit frees slots without latecomer barging")
    func noteRedirectWakesParkedSingleOriginWaiters() async throws {
        final class FlagBox<T>: @unchecked Sendable {
            private let lock = NSLock()
            private var _value: T
            init(_ value: T) { self._value = value }
            var value: T {
                get { lock.withLock { _value } }
                set { lock.withLock { _value = newValue } }
            }
        }

        let clock = ManualClock()
        let budget = OriginRequestBudget(now: clock.now)
        let portal = URL(string: "https://portal.redir.example/start.m3u8")!
        let cdn = URL(string: "https://cdn.redir.example/seg.ts")!

        budget.setHostLimit(4, for: portal)
        let h1 = try #require(budget.acquire(for: cdn, label: "h1", timeout: 1))
        let h2 = try #require(budget.acquire(for: cdn, label: "h2", timeout: 1))
        budget.noteRefusal(for: cdn, status: 429) // learnedLimit = 1
        budget.release(h2)
        clock.advance(by: 65) // disarm pacer so we isolate concurrency-slot queueing
        #expect(budget.limit(for: cdn) == 1)

        let parkedTicket = FlagBox<OriginRequestBudget.Ticket?>(nil)
        let parkedDone = FlagBox(false)
        // The waiter has to still be parked when the test looks for it. With 0.4 s it gave up while a
        // loaded CI runner left this task unscheduled, `waiting == 1` never came true, and the run hung.
        // The redirect wakes it at once; the suite's time limit catches a waiter that stays stranded.
        Thread.detachNewThread {
            parkedTicket.value = budget.acquire(for: cdn, label: "w1", timeout: 600, overcommit: .pacerOnly)
            parkedDone.value = true
        }
        try await waitFor { budget.snapshot(for: cdn)?.waiting == 1 }

        // Folding portal (hostLimit=4) onto cdn raises merged limit to 4 with inflight=1, waking w1 immediately.
        budget.noteRedirect(from: portal, to: cdn)
        try await waitFor { parkedDone.value }
        let w1 = try #require(parkedTicket.value, "parked single-origin waiter was stranded across noteRedirect")
        budget.release(w1)
        budget.release(h1)
    }

    @Test("learnedOnly overcommit never breaches a full explicit hostLimit while permitting heuristic learnedLimit fallback when parent has room")
    func learnedOnlyOvercommitHonorsExplicitHostLimitAndAllowsHeuristicFallback() {
        let clock = ManualClock()
        let budget = OriginRequestBudget(now: clock.now)
        let portal = URL(string: "https://portal.learned.example/master.m3u8")!
        let cdn = URL(string: "https://cdn.learned.example/seg.ts")!

        // Case 1: portal has explicit hostLimit=1 (full), cdn has heuristic learnedLimit=1 -> learnedOnly returns nil.
        budget.setHostLimit(1, for: portal)
        let holdPortal = budget.acquire(for: portal, label: "hold-p", timeout: 1)
        let c1 = budget.acquire(for: cdn, label: "c1", timeout: 1)
        let c2 = budget.acquire(for: cdn, label: "c2", timeout: 1)
        budget.noteRefusal(for: cdn, status: 429) // learnedLimit = 1
        budget.release(c2)
        clock.advance(by: 65)
        #expect(budget.isBlockedByExplicitHostLimit(for: cdn, parents: [portal]))
        let denied = budget.acquireAll(
            for: cdn, parents: [portal], label: "denied", timeout: 0.02, overcommit: .learnedOnly)
        #expect(denied == nil)
        #expect(budget.snapshot(for: portal)?.peakInflight == 1)

        // Case 2: portal has explicit hostLimit=4 with 3 free slots, while cdn is full on heuristic learnedLimit=1 ->
        // learnedOnly proceeds without blocking on portal's explicit limit.
        budget.setHostLimit(4, for: portal)
        #expect(!budget.isBlockedByExplicitHostLimit(for: cdn, parents: [portal]))
        let fallback = budget.acquireAll(
            for: cdn, parents: [portal], label: "fallback", timeout: 0.02, overcommit: .learnedOnly)
        #expect(fallback?.count == 2)
        for t in fallback ?? [] { budget.release(t) }
        budget.release(c1)
        budget.release(holdPortal)
    }

    @Test("a retry that keeps its queue position is served before a request that queued while it slept",
          .timeLimit(.minutes(3)))
    func retryKeepsQueuePosition() async throws {
        let budget = OriginRequestBudget()
        budget.setHostLimit(1, for: url)
        let holder = try #require(budget.tryAcquire(for: url, label: "holder"))

        let position = OriginRequestBudget.QueuePosition()
        let firstTry = budget.acquire(for: url, label: "retry", timeout: 0.05,
                                      allowOvercommit: false, position: position)
        #expect(firstTry == nil)

        let newer = Result()
        Thread.detachNewThread {
            newer.finish(budget.acquire(for: url, label: "newer", timeout: 60, allowOvercommit: false))
        }
        try await waitFor { budget.snapshot(for: url)?.waiting == 1 || newer.done }

        let retry = Result()
        Thread.detachNewThread {
            retry.finish(budget.acquire(for: url, label: "retry", timeout: 60,
                                        allowOvercommit: false, position: position))
        }
        try await waitFor { budget.snapshot(for: url)?.waiting == 2 || retry.done || newer.done }

        budget.release(holder)
        try await waitFor { retry.done }
        #expect(retry.ticket != nil)
        #expect(!newer.done)

        budget.release(retry.ticket)
        try await waitFor { newer.done }
        #expect(newer.ticket != nil)
        budget.release(newer.ticket)
    }

    @Test("a multi-origin waiter that saw every head free never holds the portal slot while its CDN is full",
          .timeLimit(.minutes(3)))
    func multiWaiterNeverReservesPortal() async throws {
        let budget = OriginRequestBudget()
        let portal = URL(string: "https://a-portal.example/master.m3u8")!
        let cdn = URL(string: "https://z-video-cdn.example/v1.ts")!
        budget.setHostLimit(1, for: portal)
        budget.setHostLimit(1, for: cdn)

        let cdnHolder = try #require(budget.tryAcquire(for: cdn, label: "cdn-holder"))
        let abortSignal = OriginRequestBudget.AbortSignal()
        let multiDone = Flag()
        Thread.detachNewThread {
            let tickets = budget.acquireAll(for: cdn, parents: [portal], label: "video", timeout: 60,
                                            overcommit: .pacerOnly, abortSignal: abortSignal)
            for ticket in tickets ?? [] { budget.release(ticket) }
            multiDone.set()
        }
        try await waitFor { budget.snapshot(for: cdn)?.waiting == 1 || multiDone.value }
        try #require(!multiDone.value, "the MultiWaiter left before it parked")

        // The waiter saw the portal free when it queued; it sees the CDN free on this release while
        // the portal is busy, so it has now seen every head free.
        let portalHolder = try #require(budget.tryAcquire(for: portal, label: "portal-holder"))
        budget.release(cdnHolder)
        // Something else takes the CDN past the waiter (an overcommit after its own wait).
        let cdnOvercommit = budget.acquire(for: cdn, label: "overcommit", timeout: 0.05, allowOvercommit: true)
        #expect(cdnOvercommit != nil)
        budget.release(portalHolder)

        // The CDN is full again, so the portal's free slot must stay usable.
        let refresh = budget.tryAcquire(for: portal, label: "companion-playlist")
        #expect(refresh?.granted == true)
        budget.release(refresh)

        abortSignal.abort()
        try await waitFor { multiDone.value }
        budget.release(cdnOvercommit)
    }
}
