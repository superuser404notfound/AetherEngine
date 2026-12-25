import Foundation

/// #377: one request budget per origin, shared by every path the reader fetches on.
///
/// `httpMaximumConnectionsPerHost` is a per-`URLSession` cap, and `AVIOReader` fetches over four
/// pools: `persistentSession` (2) for the pump's ranges, `chunkSession` (2) for detour blocks,
/// `probeSession` on `URLSessionConfiguration.default` (6) for size probes and HEAD, plus a
/// per-call streaming session. Those caps do not compose. Against one signed CDN URL a pump range,
/// a detour block and a probe can all be open at once, and a second reader (the subtitle side
/// demuxer) shares the same static pools, so the ceiling is a sum nobody wrote down.
///
/// The cap also measures the wrong thing. `httpMaximumConnectionsPerHost` bounds TCP connections,
/// and over HTTP/2 URLSession multiplexes every request of a session onto one of them, so a cap of
/// 1 there bounds nothing at all while the origin still counts the requests. This budget counts
/// requests, which is what an origin metering us counts, and is therefore equally true on h2 and
/// http/1.1. `ReaderTransportLog` records which one is actually in use.
///
/// Counting is unconditional; capping is not. With no limit set, `acquire` hands out a ticket
/// immediately and only tallies, so a healthy origin sees exactly the behaviour it saw before this
/// existed. A limit arrives one of two ways: the host names it (`LoadOptions.maxConcurrentSourceRequests`),
/// or the origin does, by answering 429/503/509, after which the budget halves from the concurrency
/// it had actually reached. There is no automatic increase: an origin that has metered us once is
/// treated as metering for the rest of the process, which costs some parallelism and no correctness.
/// A refusal also arms a request-rate pacer for that origin. It is deliberately learned rather than
/// host-configured: the measured CDN served eight parallel 32 MB reads but first refused a run of
/// 256 KB reads after 36 requests in 10 seconds, so concurrency and request rate are separate limits.
/// Sixty seconds without another refusal disarms pacing; the learned concurrency ceiling remains
/// because its recovery policy belongs to the existing budget.
///
/// A redirect chain is ONE origin here (#388). A metered source is routinely a portal that 302s to
/// the host serving the bytes, and the host loading it can only name the portal: keeping a separate
/// bucket per hop meant the declared ceiling stopped at the proxy, the pump's slot was booked
/// against an origin it had stopped fetching from, and a detour block opened as a second request
/// against a host whose books showed nothing in flight. `noteRedirect` folds them.
///
/// Deadlock is excluded structurally rather than managed. A reader that already holds a ticket must
/// never block on a second one, so at `limit == 1` the speculative parallel paths (detour blocks,
/// the tail prefetch, the staggered probe fan) are switched off instead of queued, and each of them
/// already has a serial fallback: the detour's is repositioning the persistent connection, the
/// probe fan's is running its probes in order. What remains queueing on the semaphore are requests
/// that no reader holds a ticket across.
final class OriginRequestBudget: @unchecked Sendable {

    static let shared = OriginRequestBudget()

    /// The cold probe first refused 36 requests in 10 seconds, but the atlas.2 device run refused
    /// the third pump request in 2.1 seconds 45 seconds after the prior refusal, stalling for 35
    /// seconds. A two-request bucket refilling one every two seconds keeps the warm link quieter.
    static let pacerCapacity = 2.0
    static let pacerRefillPerSecond = 0.5
    private static let firstQuietPeriod: TimeInterval = 2
    private static let maximumQuietPeriod: TimeInterval = 15
    private static let quietSecondsToDisarm: TimeInterval = 60
    /// Longest single wait a paced caller takes before re-reading the books. Only an injected clock
    /// needs this to be shorter than the whole debt: a clock that moves without the wall clock
    /// cannot shorten a wait that has already been entered.
    private static let pacerWaitSliceSeconds: TimeInterval = 0.25

    /// Test seam: caps the quiet period a refusal arms on THIS budget, and **zero leaves the pacer
    /// unarmed entirely**. The ladder is wall-clock by design, so a suite whose subject is the
    /// concurrency ceiling or the resolved-URL ladder would otherwise block a thread for 2 to 15 s
    /// per refusal on a rule it is not testing, and five such tests were enough to starve unrelated
    /// suites of threads on a CI runner. Pinned on `.shared` by those suites; the pacer's own tests
    /// build their own instances and keep the shipped ladder.
    ///
    /// Setting it directly is for a budget a test owns. On `.shared` use `pinQuietPeriodCapForTesting`:
    /// a suite that set it in `init` and never put it back left `.shared` without a quiet ladder for
    /// the rest of the process, so a test asserting `isPaced` there passed under `--filter` and failed
    /// in a full run, which was the reading order and not a flake.
    var quietPeriodCapForTesting: TimeInterval?

    /// How many pins are alive, and the cap in force before the first of them. Guarded by `lock`.
    private var quietPeriodCapPins = 0
    private var quietPeriodCapBeforePins: TimeInterval?

    /// Pins `quietPeriodCapForTesting` for as long as the returned token lives, then puts back what was
    /// there before the first live pin. Suites run in parallel, so pins count: the cap is restored when
    /// the last one is released, not when the first suite finishes. A test suite keeps the token in a
    /// stored property, which lives exactly as long as the suite instance serving one test.
    /// All pins on one budget are expected to pin the same cap: the last pin's value stays in force until
    /// the last release.
    func pinQuietPeriodCapForTesting(_ cap: TimeInterval?) -> QuietPeriodCapPin {
        lock.lock(); defer { lock.unlock() }
        if quietPeriodCapPins == 0 { quietPeriodCapBeforePins = quietPeriodCapForTesting }
        quietPeriodCapPins += 1
        quietPeriodCapForTesting = cap
        return QuietPeriodCapPin(budget: self)
    }

    /// The token `pinQuietPeriodCapForTesting` hands out. Released exactly once, by `release()` or by
    /// `deinit`, whichever comes first.
    final class QuietPeriodCapPin: @unchecked Sendable {
        private let tokenLock = NSLock()
        private var budget: OriginRequestBudget?

        fileprivate init(budget: OriginRequestBudget) { self.budget = budget }

        deinit { release() }

        func release() {
            let held = tokenLock.withLock { () -> OriginRequestBudget? in
                let held = budget
                budget = nil
                return held
            }
            held?.releaseQuietPeriodCapPin()
        }
    }

    fileprivate func releaseQuietPeriodCapPin() {
        lock.lock(); defer { lock.unlock() }
        quietPeriodCapPins -= 1
        if quietPeriodCapPins == 0 {
            quietPeriodCapForTesting = quietPeriodCapBeforePins
            quietPeriodCapBeforePins = nil
        }
    }

    /// Scheme + host + port, matching `SuffixRangeSupport.originKey`. Deliberately NOT the full
    /// URL: a metered CDN hands out signed URLs with a rotating token, so a per-URL budget would
    /// start at zero on every refresh and cap nothing. What meters us is the host.
    static func originKey(for url: URL) -> String? {
        SuffixRangeSupport.originKey(for: url)
    }

    /// A held slot. Released exactly once, by `release`, whoever ends the request. Not a
    /// `deinit`-based guard on purpose: the pump's slot is held across a connection, so its
    /// lifetime is the connection's, not a scope's.
    struct Ticket {
        /// The origin key the request was made against, NOT the chain it belongs to: a redirect
        /// folds this origin into a chain after the slot was taken, so the bucket is resolved when
        /// the ticket is returned rather than when it was handed out (#388).
        let key: String
        let label: String
        /// Time spent waiting for a concurrency slot or the refusal pacer. Diagnostic only.
        let waitedMs: Double
        /// False when no room came free within the caller's budget and it proceeded anyway.
        let granted: Bool
    }

    /// A finite request ends on the delegate queue, before its synchronous caller resumes.
    /// Cancellation/early return may race that callback, so the ticket is returned only once.
    final class Lease: @unchecked Sendable {
        private let lock = NSLock()
        private let budget: OriginRequestBudget
        private var ticket: Ticket?

        init(_ ticket: Ticket?, budget: OriginRequestBudget = .shared) {
            self.ticket = ticket
            self.budget = budget
        }

        deinit { release() }

        func release() {
            let held = lock.withLock {
                let held = ticket
                ticket = nil
                return held
            }
            budget.release(held)
        }
    }

    struct Snapshot {
        var inflight: Int
        var peakInflight: Int
        var limit: Int?
        var paced: Bool
        var refusals: Int
        var secondsSinceLastRefusal: Double?
        /// How many callers are parked waiting for a slot right now. Reported so a test can wait on
        /// the state it means to set up rather than on a sleep long enough to "probably" reach it,
        /// which is a margin against a derived time bound and fails on a slower machine.
        var waiting: Int
    }

    enum OvercommitPolicy: Sendable {
        /// Proceed (counted in `inflight`) if either the pacer or the concurrency-slot wait expires.
        case allow
        /// Return `nil` if either the pacer wait or the concurrency-slot wait expires.
        case never
        /// Never exceed `limit` when all concurrency slots stay full past `timeout` (return `nil`),
        /// but if `waitForPacerToken` spends `timeout` (`case .spent`), fall through to the
        /// concurrency-slot check so a free slot (`inflight < limit`, or `limit == nil`) is still granted
        /// instead of failing an unbooked origin on pacer delay alone.
        case pacerOnly
        /// Proceed on timeout only when every participating bucket with an explicit `hostLimit` still has
        /// free capacity (`inflight < hostLimit`); never overcommits a host-declared ceiling.
        case learnedOnly
    }

    /// Thread-safe abort signal that wakes any parked pacer or concurrency-slot wait immediately on `abort()`.
    final class AbortSignal: @unchecked Sendable {
        private let lock = NSLock()
        private var aborted = false
        private var waiters: [DispatchSemaphore] = []

        init() {}

        var isAborted: Bool {
            lock.lock(); defer { lock.unlock() }
            return aborted
        }

        func abort() {
            lock.lock()
            if aborted {
                lock.unlock()
                return
            }
            aborted = true
            let toSignal = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in toSignal {
                waiter.signal()
            }
        }

        /// Registers `semaphore` to be signalled on `abort()`. Returns `false` if already aborted
        /// so the caller avoids parking.
        fileprivate func register(_ semaphore: DispatchSemaphore) -> Bool {
            lock.lock(); defer { lock.unlock() }
            if aborted { return false }
            waiters.append(semaphore)
            return true
        }

        fileprivate func unregister(_ semaphore: DispatchSemaphore) {
            lock.lock(); defer { lock.unlock() }
            if let index = waiters.firstIndex(where: { $0 === semaphore }) {
                waiters.remove(at: index)
            }
        }
    }

    private final class SingleWaiter {
        let seq: UInt64
        let semaphore = DispatchSemaphore(value: 0)
        var active = true

        init(seq: UInt64) {
            self.seq = seq
        }
    }

    private final class MultiWaiter {
        let seq: UInt64
        /// Destination first, then the parents (`admissionKeysLocked`).
        let rawKeys: [String]
        var destinationKey: String { rawKeys[0] }
        let label: String
        let semaphore = DispatchSemaphore(value: 0)
        var grantedTickets: [Ticket]?
        var seenFree: Set<String> = []
        var active = true

        init(seq: UInt64, rawKeys: [String], label: String) {
            self.seq = seq
            self.rawKeys = rawKeys
            self.label = label
        }
    }

    private struct OriginState {
        var inflight = 0
        var peakInflight = 0
        /// nil = count only. Effective ceiling (`hostLimit ?? learnedLimit`).
        var limit: Int?
        var hostLimit: Int?
        var learnedLimit: Int?
        var refusals = 0
        var lastRefusalAt: DispatchTime?
        /// nil `quietUntil` means the request-rate pacer is inert. The bucket remains untouched
        /// until the first refusal so an unmetered origin keeps its old request shape exactly.
        var tokens = 0.0
        var lastRefillAt: DispatchTime?
        var quietUntil: DispatchTime?
        var refusalStreak = 0
        /// FIFO of waiters. Front is served first, so the pump cannot re-take the slot it just
        /// released ahead of a detour that has been waiting.
        var waiters: [SingleWaiter] = []
        /// #377 round 5: targets this chain resolved to and then DROPPED for refusals, by origin
        /// key, until one is seen answering again. Kept HERE rather than on the reader because the
        /// reader is the one thing in this picture that does not survive: a metered revive builds a
        /// fresh demuxer, and a fresh demuxer's reader starts with an empty history, so the target
        /// the previous reader dropped seconds ago reads to it as one the source resolved freshly.
        /// That is the single verdict that puts metering back on the table, and the readers that
        /// most need the history were the only ones without it, because the rebuild is what creates
        /// them (reporter's capture: the same host answered as `dropped and minted again` 8 times
        /// from the reader that dropped it and as `resolved freshly` 32 times from the rebuilds).
        var droppedTargets: Set<String> = []
    }

    private let lock = NSLock()
    private var origins: [String: OriginState] = [:]
    private var multiWaiters: [MultiWaiter] = []
    private var nextWaiterSeq: UInt64 = 0

    /// A request's place in the wait queue, kept across its retries. A caller that waits, times out
    /// and asks again with the same position is served in the order it first asked, instead of
    /// behind every request that arrived while it slept. Read and written only under `lock`.
    final class QueuePosition: @unchecked Sendable {
        fileprivate var seq: UInt64?
        init() {}
    }

    private func enqueueSeqLocked(_ position: QueuePosition?) -> UInt64 {
        if let seq = position?.seq { return seq }
        nextWaiterSeq += 1
        position?.seq = nextWaiterSeq
        return nextWaiterSeq
    }
    /// #388: member origin key -> the key its chain is kept under. A redirect target is not a
    /// second origin as far as a request budget is concerned: every request keyed on either end is
    /// answered by the same server, so both ends share one set of books.
    private var chainHead: [String: String] = [:]
    private let now: () -> DispatchTime

    init(now: @escaping () -> DispatchTime = { .now() }) {
        self.now = now
    }

    /// Resolve an origin key to the key its chain is kept under. Called under `lock`.
    private func headLocked(_ key: String) -> String {
        var current = key
        // Bounded rather than trusting the map to be acyclic: `noteRedirect` never builds a cycle,
        // and a walk that cannot terminate is not worth the certainty it would need.
        for _ in 0..<8 {
            guard let next = chainHead[current], next != current else { return current }
            current = next
        }
        return current
    }

    /// Whether the host declared a ceiling of one request for this origin.
    func hostAllowsOneRequest(for url: URL) -> Bool {
        guard let key = Self.originKey(for: url) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return origins[headLocked(key)]?.hostLimit == 1
    }

    // MARK: - Redirect chains

    /// A request against `source` is being answered by `target`, i.e. the reader has just been
    /// redirected. Fold the two origins into one budget.
    ///
    /// The ceiling is the reason this exists. A host that declares
    /// `LoadOptions.maxConcurrentSourceRequests` knows what its PROVIDER allows and can only name
    /// the URL it loads; on the shape this comes from (an Xtream portal that 302s to the media host
    /// that actually counts the connections) that ceiling stopped at the proxy hop, and the host
    /// cannot route around it - resolving the redirect itself before `load` would spend the one
    /// connection the panel allows.
    ///
    /// Counting is the other half. The pump takes its slot against the URL it asks for, so after a
    /// 302 it streams from a host whose books show nothing in flight, and the next reader to look
    /// there sees a free slot that is not free. Folding the chain fixes both without re-keying a
    /// ticket mid-connection: the slot the pump holds is already the chain's.
    ///
    /// Deliberate consequence: a refusal now lowers the whole chain, including the portal. #377
    /// kept them apart on the reasoning that the proxy did not refuse us, which is true and no
    /// longer the point - a request to the proxy for this source IS a request to the host that
    /// refused, because the proxy only ever answers it with a redirect there.
    ///
    /// A target that already belongs to a chain keeps it: two portals handing out links on one edge
    /// host would otherwise let a ceiling declared for one of them spread to the other.
    func noteRedirect(from source: URL, to target: URL) {
        guard let sourceKey = Self.originKey(for: source),
              let targetKey = Self.originKey(for: target) else { return }
        lock.lock()
        let head = headLocked(sourceKey)
        let targetHead = headLocked(targetKey)
        guard head != targetHead else { lock.unlock(); return }
        // Already somebody's redirect target: leave it on the chain it joined first.
        guard targetHead == targetKey else { lock.unlock(); return }

        var merged = origins[head] ?? OriginState()
        let joining = origins[targetHead]
        if let joining {
            merged.inflight += joining.inflight
            merged.peakInflight = max(max(merged.peakInflight, joining.peakInflight), merged.inflight)
            merged.refusals += joining.refusals
            merged.learnedLimit = Self.tighter(merged.learnedLimit, joining.learnedLimit)
            merged.hostLimit = Self.tighter(merged.hostLimit, joining.hostLimit)
            merged.limit = merged.hostLimit ?? Self.tighter(merged.learnedLimit, Self.tighter(merged.limit, joining.limit))
            if let theirs = joining.lastRefusalAt {
                merged.lastRefusalAt = merged.lastRefusalAt.map { max($0, theirs) } ?? theirs
            }
            if let theirQuiet = joining.quietUntil {
                if let ourQuiet = merged.quietUntil {
                    merged.tokens = min(merged.tokens, joining.tokens)
                    if let theirRefill = joining.lastRefillAt {
                        merged.lastRefillAt = merged.lastRefillAt.map { max($0, theirRefill) }
                            ?? theirRefill
                    }
                    merged.quietUntil = max(ourQuiet, theirQuiet)
                    merged.refusalStreak = max(merged.refusalStreak, joining.refusalStreak)
                } else {
                    merged.tokens = joining.tokens
                    merged.lastRefillAt = joining.lastRefillAt
                    merged.quietUntil = theirQuiet
                    merged.refusalStreak = joining.refusalStreak
                }
            }
            merged.droppedTargets.formUnion(joining.droppedTargets)
            // Their waiters are parked on semaphores this bucket now owns; dropping them would hang
            // every one of them for its full acquire budget.
            merged.waiters.append(contentsOf: joining.waiters)
        }
        origins[targetHead] = nil
        chainHead[targetHead] = head
        origins[head] = merged
        let limit = merged.limit
        let woken = tryGrantWaitersLocked()
        lock.unlock()
        for sem in woken { sem.signal() }

        // #377 round 4: this fires on a target's FIRST fold and never again, because the chain is
        // process-wide and only ever grows. Read as "a fresh target was reached just now" it says
        // something it cannot know, and a grep that took its absence for an absent hop is what put
        // a whole round on the wrong shape. The scope belongs in the line: the reader of a capture
        // has no other way to see it.
        EngineLog.emit(
            "[OriginBudget] \(targetKey) is served through \(head); one request budget for both"
            + (limit.map { " (limit \($0))" } ?? "")
            + ". First fold of this target this process, later hops through it are silent, "
            + "so an absent line is not an absent hop.",
            category: .demux)
    }

    private static func tighter(_ a: Int?, _ b: Int?) -> Int? {
        guard let a else { return b }
        guard let b else { return a }
        return min(a, b)
    }

    // MARK: - Acquire / release

    private static func elapsedSeconds(from earlier: DispatchTime, to later: DispatchTime) -> Double {
        guard later.uptimeNanoseconds >= earlier.uptimeNanoseconds else { return 0 }
        return Double(later.uptimeNanoseconds - earlier.uptimeNanoseconds) / 1_000_000_000
    }

    private func disarmPacerLocked(_ state: inout OriginState) {
        state.tokens = 0
        state.lastRefillAt = nil
        state.quietUntil = nil
        state.refusalStreak = 0
    }

    private func disarmPacerIfQuietLocked(_ state: inout OriginState, at instant: DispatchTime) {
        guard state.quietUntil != nil, let refusedAt = state.lastRefusalAt,
              Self.elapsedSeconds(from: refusedAt, to: instant) >= Self.quietSecondsToDisarm
        else { return }
        disarmPacerLocked(&state)
    }

    private func refillPacerLocked(_ state: inout OriginState, at instant: DispatchTime) {
        guard let lastRefillAt = state.lastRefillAt else {
            state.lastRefillAt = instant
            return
        }
        let elapsed = Self.elapsedSeconds(from: lastRefillAt, to: instant)
        state.tokens = min(Self.pacerCapacity,
                           state.tokens + elapsed * Self.pacerRefillPerSecond)
        state.lastRefillAt = instant
    }

    private enum PacerWait {
        case passed(milliseconds: Double, consumedRefusalEpoch: Int?)
        /// `timeout` measured from `started` ran out first.
        case spent
        /// The caller's `abortSignal` or `shouldAbort` fired before a token was taken. Nothing was consumed.
        case aborted
    }

    private func refundPacerTokensLocked(_ consumed: [(raw: String, refusalsAtConsume: Int)]) {
        for entry in consumed {
            let key = headLocked(entry.raw)
            guard var state = origins[key],
                  state.quietUntil != nil,
                  state.refusals == entry.refusalsAtConsume else { continue }
            state.tokens = min(Self.pacerCapacity, state.tokens + 1)
            origins[key] = state
        }
    }

    private func resolveUniqueHeadsLocked(_ rawKeys: [String]) -> [(head: String, raw: String)] {
        var repByHead: [String: String] = [:]
        for raw in rawKeys {
            let head = headLocked(raw)
            if repByHead[head] == nil {
                repByHead[head] = raw
            }
        }
        return repByHead.keys.sorted().compactMap { head in
            repByHead[head].map { (head: head, raw: $0) }
        }
    }

    private func canOvercommitLearnedLocked(_ pairs: [(head: String, raw: String)]) -> Bool {
        for (head, _) in pairs {
            guard let state = origins[head], let hostLimit = state.hostLimit else { continue }
            if state.inflight >= hostLimit { return false }
        }
        return true
    }

    private func grantAllLocked(_ pairs: [(head: String, raw: String)], label: String,
                                waitedMs: Double, granted: Bool) -> [Ticket] {
        var tickets: [Ticket] = []
        tickets.reserveCapacity(pairs.count)
        for (head, raw) in pairs {
            var state = origins[head] ?? OriginState()
            state.inflight += 1
            state.peakInflight = max(state.peakInflight, state.inflight)
            origins[head] = state
            tickets.append(Ticket(key: raw, label: label, waitedMs: waitedMs, granted: granted))
        }
        return tickets
    }

    private enum QueuedWaiter {
        case single(head: String, waiter: SingleWaiter)
        case multi(waiter: MultiWaiter)

        var seq: UInt64 {
            switch self {
            case .single(_, let w): return w.seq
            case .multi(let mw): return mw.seq
            }
        }
    }

    private func availableCapacityLocked(for head: String, in cache: inout [String: Int]) -> Int {
        if let cached = cache[head] { return cached }
        let state = origins[head] ?? OriginState()
        let avail = max(0, (state.limit ?? Int.max) - state.inflight)
        cache[head] = avail
        return avail
    }

    /// What each head has left once the parked waiters ahead of `bound` took theirs (all of them
    /// when `bound` is nil, a request that has no place in the queue yet).
    private func simulateWaiterReservationsLocked(before bound: UInt64? = nil) -> [String: Int] {
        var allWaiters: [QueuedWaiter] = []
        for (headKey, state) in origins where !state.waiters.isEmpty {
            for w in state.waiters where w.active && bound.map({ w.seq < $0 }) ?? true {
                allWaiters.append(.single(head: headKey, waiter: w))
            }
        }
        for mw in multiWaiters where mw.active && bound.map({ mw.seq < $0 }) ?? true {
            allWaiters.append(.multi(waiter: mw))
        }
        guard !allWaiters.isEmpty else { return [:] }
        allWaiters.sort { $0.seq < $1.seq }
        var availCache: [String: Int] = [:]
        for item in allWaiters {
            switch item {
            case .single(let head, _):
                let cur = availableCapacityLocked(for: head, in: &availCache)
                if cur > 0 { availCache[head] = cur - 1 }
            case .multi(let mw):
                let mwPairs = resolveUniqueHeadsLocked(mw.rawKeys)
                var seenHeads = Set(mw.seenFree.map { headLocked($0) })
                for (head, _) in mwPairs where availableCapacityLocked(for: head, in: &availCache) >= 1 {
                    seenHeads.insert(head)
                    mw.seenFree.insert(head)
                }
                if mwPairs.allSatisfy({ seenHeads.contains($0.head) }) {
                    reserveDestinationLocked(of: mw, in: &availCache)
                }
            }
        }
        return availCache
    }

    /// A multi-origin waiter that has seen every head free keeps its destination's free slot from
    /// newer requests, so it is not starved there. It never holds a parent (the portal) that way:
    /// with the destination full, that slot would sit idle while the portal's own playlist
    /// refreshes wait behind it.
    private func reserveDestinationLocked(of mw: MultiWaiter, in availCache: inout [String: Int]) {
        let head = headLocked(mw.destinationKey)
        let cur = availableCapacityLocked(for: head, in: &availCache)
        if cur > 0 { availCache[head] = cur - 1 }
    }

    private func canFastPathGrantLocked(_ pairs: [(head: String, raw: String)],
                                        remainingOut: inout [String: Int],
                                        before bound: UInt64? = nil) -> Bool {
        for (head, _) in pairs {
            let state = origins[head] ?? OriginState()
            if state.inflight >= (state.limit ?? Int.max) {
                remainingOut = simulateWaiterReservationsLocked(before: bound)
                return false
            }
        }
        var availCache = simulateWaiterReservationsLocked(before: bound)
        let ok = pairs.allSatisfy { availableCapacityLocked(for: $0.head, in: &availCache) >= 1 }
        remainingOut = availCache
        return ok
    }

    private func canFastPathGrantLocked(_ pairs: [(head: String, raw: String)],
                                        before bound: UInt64? = nil) -> Bool {
        var unused: [String: Int] = [:]
        return canFastPathGrantLocked(pairs, remainingOut: &unused, before: bound)
    }

    private func tryGrantWaitersLocked() -> [DispatchSemaphore] {
        // Read the books first and write back only the heads that dropped a waiter. Writing every
        // state back inside the loop copied the whole dictionary on each release, and `origins`
        // keeps every origin this process has seen.
        var allWaiters: [QueuedWaiter] = []
        var pruned: [String] = []
        for (headKey, state) in origins where !state.waiters.isEmpty {
            var hasInactive = false
            for w in state.waiters {
                if w.active {
                    allWaiters.append(.single(head: headKey, waiter: w))
                } else {
                    hasInactive = true
                }
            }
            if hasInactive { pruned.append(headKey) }
        }
        for headKey in pruned {
            origins[headKey]?.waiters.removeAll { !$0.active }
        }
        multiWaiters.removeAll { !$0.active }
        for mw in multiWaiters {
            allWaiters.append(.multi(waiter: mw))
        }
        guard !allWaiters.isEmpty else { return [] }
        allWaiters.sort { $0.seq < $1.seq }

        var availCache: [String: Int] = [:]
        var woken: [DispatchSemaphore] = []
        for item in allWaiters {
            switch item {
            case .single(let head, let w):
                guard w.active else { continue }
                let cur = availableCapacityLocked(for: head, in: &availCache)
                if cur >= 1 {
                    w.active = false
                    var state = origins[head] ?? OriginState()
                    state.waiters.removeAll { $0 === w }
                    state.inflight += 1
                    state.peakInflight = max(state.peakInflight, state.inflight)
                    origins[head] = state
                    availCache[head] = cur - 1
                    woken.append(w.semaphore)
                }
            case .multi(let mw):
                guard mw.active else { continue }
                let pairs = resolveUniqueHeadsLocked(mw.rawKeys)
                var seenHeads = Set(mw.seenFree.map { headLocked($0) })
                for (head, _) in pairs where availableCapacityLocked(for: head, in: &availCache) >= 1 {
                    seenHeads.insert(head)
                    mw.seenFree.insert(head)
                }
                if pairs.allSatisfy({ availableCapacityLocked(for: $0.head, in: &availCache) >= 1 }) {
                    mw.active = false
                    multiWaiters.removeAll { $0 === mw }
                    mw.grantedTickets = grantAllLocked(pairs, label: mw.label, waitedMs: 0, granted: true)
                    for (head, _) in pairs {
                        availCache[head] = max(0, (availCache[head] ?? 1) - 1)
                    }
                    woken.append(mw.semaphore)
                } else if pairs.allSatisfy({ seenHeads.contains($0.head) }) {
                    reserveDestinationLocked(of: mw, in: &availCache)
                }
            }
        }
        return woken
    }

    /// Wait until this origin's pacer allows one more request, or until `timeout` measured from
    /// `started` runs out, or until `abortSignal`/`shouldAbort` says the caller no longer wants it (audit DMX-112:
    /// a pump parked here for a session that has been torn down must not take the next session's
    /// token, so the check comes before a token is consumed, every slice).
    ///
    /// **Nothing is held while this waits.** A pacer token is consumed, not held, so a caller
    /// parked here occupies no slot. Waiting for the token INSIDE a slot (the shape this replaces)
    /// turned a rate rule into a concurrency rule: on a single-slot origin one paced request parked
    /// every other path behind it for the whole quiet period, and a suite full of readers doing that
    /// blocked enough threads that unrelated tests could not get one.
    private func waitForPacerToken(raw: String, label: String, started: DispatchTime,
                                   timeout: TimeInterval, abortSignal: AbortSignal?,
                                   shouldAbort: (() -> Bool)?) -> PacerWait {
        var pacingStarted: DispatchTime?
        let sleeper = DispatchSemaphore(value: 0)
        if let abortSignal, !abortSignal.register(sleeper) {
            return .aborted
        }
        defer { abortSignal?.unregister(sleeper) }
        while true {
            if abortSignal?.isAborted == true || shouldAbort?() == true { return .aborted }
            let instant = now()
            lock.lock()
            let key = headLocked(raw)
            var state = origins[key] ?? OriginState()
            disarmPacerIfQuietLocked(&state, at: instant)

            guard let quietUntil = state.quietUntil else {
                origins[key] = state
                lock.unlock()
                return .passed(milliseconds: pacedMilliseconds(since: pacingStarted, label: label, spent: false),
                               consumedRefusalEpoch: nil)
            }

            let waitNeeded: TimeInterval
            if instant < quietUntil {
                waitNeeded = Self.elapsedSeconds(from: instant, to: quietUntil)
            } else {
                refillPacerLocked(&state, at: instant)
                if state.tokens >= 1 {
                    state.tokens -= 1
                    let epoch = state.refusals
                    origins[key] = state
                    lock.unlock()
                    return .passed(milliseconds: pacedMilliseconds(since: pacingStarted, label: label, spent: false),
                                   consumedRefusalEpoch: epoch)
                }
                waitNeeded = (1 - state.tokens) / Self.pacerRefillPerSecond
            }
            origins[key] = state
            lock.unlock()

            let remaining = timeout - Self.elapsedSeconds(from: started, to: DispatchTime.now())
            guard remaining > 0 else {
                _ = pacedMilliseconds(since: pacingStarted, label: label, spent: true)
                return .spent
            }

            if pacingStarted == nil { pacingStarted = DispatchTime.now() }
            // One wait for as long as the pacer actually owes, rather than a 10 ms poll: the old
            // shape woke a blocked thread up to a hundred times a second for a quiet period that
            // reaches 15 s. The slice cap is what an injected test clock needs, since a clock that
            // moves without the wall clock cannot shorten a wait already entered.
            let slice = min(remaining, max(0.001, min(waitNeeded, Self.pacerWaitSliceSeconds)))
            _ = sleeper.wait(timeout: .now() + slice)
            if abortSignal?.isAborted == true || shouldAbort?() == true { return .aborted }
        }
    }

    private func pacedMilliseconds(since pacingStarted: DispatchTime?, label: String,
                                   spent: Bool) -> Double {
        guard let pacingStarted else { return 0 }
        let ms = Self.elapsedSeconds(from: pacingStarted, to: DispatchTime.now()) * 1_000
        EngineLog.emit(
            "[OriginBudget] \(label) paced \(Int(ms))ms" + (spent ? ", budget spent" : ""),
            category: .demux, level: .verbose)
        return ms
    }

    /// Take a slot for one request against `url`, waiting up to `timeout` when the origin is
    /// capped and full, or after a refusal while its request-rate pacer has no token.
    ///
    /// By default (`overcommit: .allow` via `allowOvercommit: true`), a caller that could not be
    /// given room within its budget gets a ticket with `granted == false` and proceeds: the budget
    /// is a throttle over an origin's tolerance, not a correctness barrier, and blocking a read
    /// forever to honour a guess about someone else's rate limiter trades a slow session for a dead
    /// one. The un-granted case is counted and logged, because a budget that is being routinely
    /// overrun is worth seeing.
    ///
    /// `abortSignal` wakes any parked pacer or concurrency-slot wait immediately on `abort()`,
    /// whereas `shouldAbort` (audit DMX-112) is polled once per `pacerWaitSliceSeconds`. Either way,
    /// a caller that has been torn down while parked gets nil back with nothing consumed: no pacer
    /// token, no slot, and its place in the FIFO given up, so it cannot take what the next session
    /// is waiting for. nil is also what an unkeyable URL returns, so a caller that passes
    /// `abortSignal` or `shouldAbort` tells the two apart by asking its own abort state.
    /// `overcommit` (or `allowOvercommit: false`, which maps to `.never`) controls timeout behavior:
    /// `.never` refuses both pacer and concurrency overcommit, while `.pacerOnly` falls through on
    /// pacer timeout so a free concurrency slot can still be granted without exceeding `limit`.
    func acquire(for url: URL, label: String, timeout: TimeInterval,
                 allowOvercommit: Bool = true,
                 overcommit: OvercommitPolicy? = nil,
                 abortSignal: AbortSignal? = nil,
                 shouldAbort: (() -> Bool)? = nil,
                 position: QueuePosition? = nil) -> Ticket? {
        if abortSignal?.isAborted == true || shouldAbort?() == true { return nil }
        guard let raw = Self.originKey(for: url) else { return nil }

        let policy = overcommit ?? (allowOvercommit ? .allow : .never)
        let started = DispatchTime.now()
        let checkAbort: (() -> Bool)? = (abortSignal != nil || shouldAbort != nil)
            ? { (abortSignal?.isAborted == true) || (shouldAbort?() == true) }
            : nil
        // Rate before concurrency. The two rules bind different things and only this order lets a
        // caller wait for the rate rule without holding the concurrency one.
        let pacedMs: Double
        var consumedPacerKeys: [(raw: String, refusalsAtConsume: Int)] = []
        switch waitForPacerToken(raw: raw, label: label, started: started,
                                 timeout: timeout, abortSignal: abortSignal,
                                 shouldAbort: shouldAbort) {
        case .aborted:
            return nil
        case .passed(let milliseconds, let consumedEpoch):
            if let consumedEpoch {
                consumedPacerKeys.append((raw: raw, refusalsAtConsume: consumedEpoch))
            }
            if checkAbort?() == true {
                if !consumedPacerKeys.isEmpty {
                    lock.lock(); refundPacerTokensLocked(consumedPacerKeys); lock.unlock()
                }
                return nil
            }
            pacedMs = milliseconds
        case .spent:
            if checkAbort?() == true { return nil }
            switch policy {
            case .never:
                return nil
            case .allow, .learnedOnly:
                lock.lock()
                let spentKey = headLocked(raw)
                var spent = origins[spentKey] ?? OriginState()
                if policy == .learnedOnly, let hostLimit = spent.hostLimit, spent.inflight >= hostLimit {
                    lock.unlock()
                    return nil
                }
                spent.inflight += 1
                spent.peakInflight = max(spent.peakInflight, spent.inflight)
                origins[spentKey] = spent
                lock.unlock()
                let waitedMs = Self.elapsedSeconds(from: started, to: DispatchTime.now()) * 1_000
                EngineLog.emit(
                    "[OriginBudget] \(label) proceeded without waiting the pacer out after "
                    + "\(Int(waitedMs))ms", category: .demux)
                return Ticket(key: raw, label: label, waitedMs: waitedMs, granted: false)
            case .pacerOnly:
                // Fall through so an unbooked or non-full origin can still grant a free concurrency
                // slot instead of failing on pacer delay alone.
                pacedMs = Self.elapsedSeconds(from: started, to: DispatchTime.now()) * 1_000
            }
        }

        lock.lock()
        let key = headLocked(raw)
        var state = origins[key] ?? OriginState()
        if canFastPathGrantLocked([(head: key, raw: raw)], before: position?.seq) {
            state = origins[key] ?? state
            state.inflight += 1
            state.peakInflight = max(state.peakInflight, state.inflight)
            origins[key] = state
            lock.unlock()
            return Ticket(key: raw, label: label, waitedMs: pacedMs, granted: true)
        }
        let waiter = SingleWaiter(seq: enqueueSeqLocked(position))
        let semaphore = waiter.semaphore
        state.waiters.append(waiter)
        origins[key] = state
        lock.unlock()

        // What the pacer already spent comes off the slot's budget, so the caller's total wait is
        // the one figure it asked for rather than that figure per gate.
        let slotBudget = max(0, timeout - Self.elapsedSeconds(from: started, to: DispatchTime.now()))
        var signalled = false
        var aborted = false
        if let checkAbort {
            if let abortSignal, !abortSignal.register(semaphore) {
                aborted = true
            } else {
                defer { abortSignal?.unregister(semaphore) }
                let deadline = DispatchTime.now() + slotBudget
                while true {
                    if checkAbort() { aborted = true; break }
                    let remaining = Self.elapsedSeconds(from: DispatchTime.now(), to: deadline)
                    let slice = shouldAbort != nil ? min(remaining, Self.pacerWaitSliceSeconds) : remaining
                    if semaphore.wait(timeout: .now() + slice) == .success {
                        if checkAbort() { aborted = true; break }
                        signalled = true
                        break
                    }
                    if checkAbort() { aborted = true; break }
                    if DispatchTime.now() >= deadline { break }
                }
            }
        } else {
            signalled = semaphore.wait(timeout: .now() + slotBudget) == .success
        }
        let waitedMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000

        if aborted {
            lock.lock()
            let keyNow = headLocked(raw)
            if waiter.active {
                waiter.active = false
                var parked = origins[keyNow] ?? OriginState()
                parked.waiters.removeAll { $0 === waiter }
                origins[keyNow] = parked
                refundPacerTokensLocked(consumedPacerKeys)
                lock.unlock()
                return nil
            }
            refundPacerTokensLocked(consumedPacerKeys)
            lock.unlock()
            // A release counted the slot in and signalled between the last slice and this lock, so
            // the slot is ours already; it goes back rather than to a caller that has left.
            release(Ticket(key: raw, label: label, waitedMs: waitedMs, granted: true))
            return nil
        }

        if signalled {
            // `release` counted us in before signalling, so the slot is already ours.
            return Ticket(key: raw, label: label, waitedMs: waitedMs, granted: true)
        }

        // Timed out. Drop out of the queue and proceed uncounted-for: a slot handed to us between
        // the timeout and the lock would otherwise be leaked by a waiter that is no longer waiting.
        lock.lock()
        // Resolved again: a redirect seen while this caller was parked folds its origin into a
        // chain, and the bucket it queued on is then kept under the chain's key.
        let keyNow = headLocked(raw)
        var timedOut = origins[keyNow] ?? OriginState()
        if waiter.active {
            waiter.active = false
            timedOut.waiters.removeAll { $0 === waiter }
            let canProceedOnTimeout: Bool = {
                switch policy {
                case .allow: return true
                case .learnedOnly:
                    guard let hostLimit = timedOut.hostLimit else { return true }
                    return timedOut.inflight < hostLimit
                case .never, .pacerOnly:
                    return false
                }
            }()
            if checkAbort?() == true || !canProceedOnTimeout {
                origins[keyNow] = timedOut
                let woken = tryGrantWaitersLocked()
                refundPacerTokensLocked(consumedPacerKeys)
                lock.unlock()
                for sem in woken { sem.signal() }
                return nil
            }
            timedOut.inflight += 1   // proceeding anyway; stay honest about what is on the link
        } else {
            // The release raced the deadline and already granted this caller a real slot.
            if checkAbort?() == true {
                refundPacerTokensLocked(consumedPacerKeys)
                lock.unlock()
                release(Ticket(key: raw, label: label, waitedMs: waitedMs, granted: true))
                return nil
            }
            if policy != .allow && policy != .learnedOnly {
                lock.unlock()
                return Ticket(key: raw, label: label, waitedMs: waitedMs, granted: true)
            }
        }
        timedOut.peakInflight = max(timedOut.peakInflight, timedOut.inflight)
        let limitDesc = timedOut.limit.map(String.init) ?? "none"
        origins[keyNow] = timedOut
        lock.unlock()

        EngineLog.emit(
            "[OriginBudget] \(label) proceeded without a slot after \(Int(waitedMs))ms "
            + "(limit \(limitDesc))",
            category: .demux, level: .verbose)
        return Ticket(key: raw, label: label, waitedMs: waitedMs, granted: false)
    }

    /// Take a slot only if one is free right now, never waiting. For SPECULATIVE requests: the tail
    /// prefetch exists to save a round trip it is already racing, so a version of it that queues has
    /// given up the only thing it was for and still costs the origin a request. nil means "do not
    /// make this request at all", which is a complete answer for a fetch nobody is waiting on.
    func tryAcquire(for url: URL, label: String) -> Ticket? {
        guard let raw = Self.originKey(for: url) else { return nil }
        lock.lock(); defer { lock.unlock() }
        let key = headLocked(raw)
        var state = origins[key] ?? OriginState()
        let instant = now()
        disarmPacerIfQuietLocked(&state, at: instant)
        origins[key] = state
        guard canFastPathGrantLocked([(head: key, raw: raw)]) else {
            return nil
        }
        state = origins[key] ?? state
        if let quietUntil = state.quietUntil {
            guard instant >= quietUntil else {
                origins[key] = state
                return nil
            }
            refillPacerLocked(&state, at: instant)
            guard state.tokens >= 1 else {
                origins[key] = state
                return nil
            }
            state.tokens -= 1
        }
        state.inflight += 1
        state.peakInflight = max(state.peakInflight, state.inflight)
        origins[key] = state
        return Ticket(key: raw, label: label, waitedMs: 0, granted: true)
    }

    func release(_ ticket: Ticket?) {
        guard let ticket else { return }
        lock.lock()
        // Resolved at RELEASE time, not at acquire time: the redirect that folds this request's
        // origin into a chain arrives after the slot was taken, which is the whole shape of #388.
        let key = headLocked(ticket.key)
        guard var state = origins[key] else { lock.unlock(); return }
        state.inflight = max(0, state.inflight - 1)
        origins[key] = state
        let woken = tryGrantWaitersLocked()
        lock.unlock()
        for sem in woken { sem.signal() }
    }

    // MARK: - Learning the limit

    /// The origin answered 429/503/509. Halve the concurrency it was actually given, floor 1,
    /// and arm its request-rate pacer.
    ///
    /// Halving from the observed peak rather than dropping straight to 1 keeps the answer
    /// proportionate to what we were doing: an origin refused while four requests were open has
    /// said something about four, not about one. Repeated refusals halve again, so an origin that
    /// really allows one connection reaches 1 within a few refusals. A host limit always wins.
    /// Returns the limit now in force, if any.
    ///
    /// #388: on a chain the answer is charged to the chain. The host that refused and the host we
    /// asked are one origin as far as requests are concerned, so halving only the far end would
    /// leave the near end free to open exactly the request that was just refused.
    @discardableResult
    func noteRefusal(for url: URL, status: Int, retryAfter: TimeInterval? = nil) -> Int? {
        guard let raw = Self.originKey(for: url) else { return nil }
        let instant = now()
        lock.lock()
        let key = headLocked(raw)
        var state = origins[key] ?? OriginState()
        disarmPacerIfQuietLocked(&state, at: instant)
        state.refusals += 1
        state.lastRefusalAt = instant
        state.refusalStreak += 1
        // A cap of zero means "do not arm at all", not "arm with a zero quiet period": arming empties
        // the bucket, and an empty bucket alone still costs two seconds a request at the refill rate.
        if quietPeriodCapForTesting != 0 {
            state.tokens = 0
            state.lastRefillAt = instant
            let exponent = min(state.refusalStreak - 1, 3)
            let exponentialQuiet = min(
                Self.maximumQuietPeriod,
                Self.firstQuietPeriod * pow(2, Double(exponent)))
            let asked = retryAfter.map { max(0, $0) } ?? exponentialQuiet
            state.quietUntil = instant + (quietPeriodCapForTesting.map { min(asked, $0) } ?? asked)
        }
        let previous = state.limit
        let basis = state.learnedLimit ?? state.limit ?? max(1, state.peakInflight)
        state.learnedLimit = max(1, basis / 2)
        state.limit = state.hostLimit ?? state.learnedLimit
        let limitNow = state.limit
        let peak = state.peakInflight
        origins[key] = state
        lock.unlock()

        if previous != limitNow, let limitNow {
            EngineLog.emit(
                "[OriginBudget] \(key) answered \(status); concurrency budget "
                + "\(previous.map(String.init) ?? "uncapped") -> \(limitNow) (peak was \(peak))",
                category: .demux)
        }
        return limitNow
    }

    /// Record that a refusal happened while fetching this source, WITHOUT touching the concurrency
    /// budget of the URL passed in.
    ///
    /// A metered source is routinely two origins: a proxy that mints signed links and 302s to a CDN
    /// that serves them. The refusal comes back from the CDN, so that is the host whose concurrency
    /// budget must come down. But the engine's revive arm only ever knows the URL the host loaded,
    /// which is the proxy's, and asking the proxy's key whether the CDN refused us returns false
    /// forever: the classification would be built, published, and silently never reached. So the
    /// source URL carries the timestamp too, and only the timestamp.
    func noteRefusalWitnessed(for url: URL) {
        guard let raw = Self.originKey(for: url) else { return }
        let instant = now()
        lock.lock(); defer { lock.unlock() }
        let key = headLocked(raw)
        var state = origins[key] ?? OriginState()
        state.lastRefusalAt = instant
        origins[key] = state
    }

    /// True when this origin refused a request within `window`. The engine's revive arm asks this
    /// to tell "the source is gone" from "the source is metering us", which the FFmpeg-side error
    /// code (-1) cannot carry.
    func refusedRecently(_ url: URL, within window: TimeInterval) -> Bool {
        guard let raw = Self.originKey(for: url) else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let last = origins[headLocked(raw)]?.lastRefusalAt else { return false }
        let elapsed = Self.elapsedSeconds(from: last, to: now())
        return elapsed <= window
    }

    // MARK: - Dropped redirect targets (#377 round 5)

    /// The ladder dropped `target` because requests through it were being refused. Recorded on the
    /// SOURCE's chain, so the next reader for the same source finds it whatever instance it is.
    ///
    /// A pin is only ever written down from a 2xx, deliberately: pinning a target that just refused
    /// would key the whole session on it. The consequence is that a re-resolve landing back on a
    /// refusing target is recorded nowhere, and off the responding host alone the three shapes that
    /// need three different fixes are indistinguishable. The reader kept this ledger and the reader
    /// is replaced by the very recovery that most needs it, so it lives here.
    func noteTargetDropped(_ target: URL, from source: URL) {
        guard let targetKey = Self.originKey(for: target),
              let sourceKey = Self.originKey(for: source) else { return }
        lock.lock(); defer { lock.unlock() }
        // Keyed under the SOURCE's chain head, which is the only side a later reader can ask from:
        // it knows the URL it was handed, not the target the last reader was redirected to.
        let head = headLocked(sourceKey)
        var state = origins[head] ?? OriginState()
        state.droppedTargets.insert(targetKey)
        origins[head] = state
    }

    /// `target` answered. It is no longer a dropped target, so a refusal from it later in the
    /// session describes that later window rather than dragging an old one forward: "dropped and
    /// minted again" has to mean dropped and NOT seen healthy since, or it becomes true for the
    /// rest of the process and says nothing.
    func noteTargetHealthy(_ target: URL) {
        guard let targetKey = Self.originKey(for: target) else { return }
        lock.lock(); defer { lock.unlock() }
        let head = headLocked(targetKey)
        guard var state = origins[head], state.droppedTargets.contains(targetKey) else { return }
        state.droppedTargets.remove(targetKey)
        origins[head] = state
    }

    /// Targets dropped for refusals on this source's chain and not seen answering since.
    func droppedTargets(for url: URL) -> Set<String> {
        guard let raw = Self.originKey(for: url) else { return [] }
        lock.lock(); defer { lock.unlock() }
        return origins[headLocked(raw)]?.droppedTargets ?? []
    }

    /// #377 round 5: what the books can say about WHY this origin refused, for the line that ends
    /// a session. Empty when they have nothing to add.
    ///
    /// Two facts are held here and nowhere else, and they pick different fixes. A peak of one
    /// request in flight cannot have exceeded a concurrency ceiling, whatever the status code says,
    /// so a session refused throughout at peak 1 was not refused for asking too much at once. And a
    /// target that was dropped and handed back by the source is one refusing target rather than an
    /// origin metering us. Stated as counts, not as a conclusion about the far end: the engine sees
    /// its own asks, not the quota behind them.
    func refusalShapeNote(for url: URL) -> String {
        guard let snapshot = snapshot(for: url), snapshot.refusals > 0 else { return "" }
        let dropped = droppedTargets(for: url).sorted()
        var parts = ["peak \(snapshot.peakInflight) in flight", "\(snapshot.refusals) refusals"]
        if !dropped.isEmpty {
            parts.append("\(dropped.count) target\(dropped.count == 1 ? "" : "s") dropped for "
                         + "refusals and not seen answering since (\(dropped.joined(separator: ", ")))")
        }
        var note = " Books for this origin: " + parts.joined(separator: ", ") + "."
        if snapshot.peakInflight <= 1 && !dropped.isEmpty {
            note += " One request at a time cannot exceed a concurrency ceiling, so what refused is"
                + " that target, not our concurrency."
        }
        return note
    }

    /// Host-declared ceiling for this origin. Takes precedence over anything learned, in both
    /// directions: a host that knows its provider allows one connection should not have to wait
    /// for the engine to be refused a few times to find that out.
    func setHostLimit(_ limit: Int?, for url: URL) {
        guard let raw = Self.originKey(for: url) else { return }
        lock.lock()
        let key = headLocked(raw)
        var state = origins[key] ?? OriginState()
        state.hostLimit = limit.map { max(1, $0) }
        state.limit = state.hostLimit ?? state.learnedLimit
        origins[key] = state
        let woken = tryGrantWaitersLocked()
        lock.unlock()
        for sem in woken { sem.signal() }
    }

    /// True when any participating bucket has an explicit `hostLimit` that is currently full (`inflight >= hostLimit`).
    func isBlockedByExplicitHostLimit(for destination: URL, parents: [URL]) -> Bool {
        lock.lock(); defer { lock.unlock() }
        for url in [destination] + parents {
            guard let raw = Self.originKey(for: url) else { continue }
            let head = headLocked(raw)
            if let state = origins[head], let hostLimit = state.hostLimit, state.inflight >= hostLimit {
                return true
            }
        }
        return false
    }

    /// The effective ceiling for this origin, or nil while it is uncapped. On a redirect chain that
    /// is the chain's ceiling, which is the point of #388: the host names the URL it loads, the
    /// bytes come from somewhere else, and both answers have to be the same one.
    func limit(for url: URL) -> Int? {
        guard let raw = Self.originKey(for: url) else { return nil }
        lock.lock(); defer { lock.unlock() }
        return origins[headLocked(raw)]?.limit
    }

    /// The origin keys `acquireAll` charges: the destination first, then each capped or paced parent
    /// (an IPTV portal) whose chain is not already in the list.
    private func admissionKeysLocked(destination destRaw: String, parents: [URL]) -> [String] {
        var seenHeads: Set<String> = [headLocked(destRaw)]
        var selected = [destRaw]
        for parent in parents {
            guard let pRaw = Self.originKey(for: parent) else { continue }
            let pHead = headLocked(pRaw)
            guard origins[pHead]?.limit != nil || origins[pHead]?.quietUntil != nil else { continue }
            if seenHeads.insert(pHead).inserted {
                selected.append(pRaw)
            }
        }
        return selected
    }

    /// The origin keys `acquireAll` would charge for this request. Internal for tests.
    func admissionKeys(for destination: URL, parents: [URL]) -> [String] {
        guard let destRaw = Self.originKey(for: destination) else { return [] }
        lock.lock(); defer { lock.unlock() }
        return admissionKeysLocked(destination: destRaw, parents: parents)
    }

    /// Atomically reserve slots across `destination` and any capped or paced `parents`.
    ///
    /// Pacer waits complete before claiming any concurrency slot, and concurrency slots are claimed
    /// atomically under `lock` across all dynamically resolved chain heads only when every required
    /// bucket has room, so a parent/portal slot is never held idle while waiting on a destination
    /// pacer or semaphore and concurrent `noteRedirect` chain folds cannot invert lock order.
    func acquireAll(for destination: URL, parents: [URL], label: String, timeout: TimeInterval,
                    overcommit: OvercommitPolicy = .pacerOnly,
                    abortSignal: AbortSignal? = nil,
                    shouldAbort: (() -> Bool)? = nil,
                    position: QueuePosition? = nil) -> [Ticket]? {
        if abortSignal?.isAborted == true || shouldAbort?() == true { return nil }
        guard let destRaw = Self.originKey(for: destination) else { return nil }

        let rawKeys: [String] = {
            lock.lock(); defer { lock.unlock() }
            return admissionKeysLocked(destination: destRaw, parents: parents)
        }()

        if rawKeys.count == 1 {
            return acquire(
                for: destination, label: label, timeout: timeout,
                overcommit: overcommit, abortSignal: abortSignal, shouldAbort: shouldAbort,
                position: position
            ).map { [$0] }
        }

        let checkAbort: (() -> Bool)? = (abortSignal != nil || shouldAbort != nil)
            ? { (abortSignal?.isAborted == true) || (shouldAbort?() == true) }
            : nil
        let started = DispatchTime.now()
        var totalPacedMs = 0.0
        var consumedPacerKeys: [(raw: String, refusalsAtConsume: Int)] = []
        var pacerSpent = false

        for raw in rawKeys {
            switch waitForPacerToken(raw: raw, label: label, started: started,
                                     timeout: timeout, abortSignal: abortSignal,
                                     shouldAbort: shouldAbort) {
            case .aborted:
                if !consumedPacerKeys.isEmpty {
                    lock.lock(); refundPacerTokensLocked(consumedPacerKeys); lock.unlock()
                }
                return nil
            case .passed(let ms, let consumedEpoch):
                if let consumedEpoch {
                    consumedPacerKeys.append((raw: raw, refusalsAtConsume: consumedEpoch))
                }
                totalPacedMs += ms
                if checkAbort?() == true {
                    if !consumedPacerKeys.isEmpty {
                        lock.lock(); refundPacerTokensLocked(consumedPacerKeys); lock.unlock()
                    }
                    return nil
                }
            case .spent:
                if checkAbort?() == true {
                    if !consumedPacerKeys.isEmpty {
                        lock.lock(); refundPacerTokensLocked(consumedPacerKeys); lock.unlock()
                    }
                    return nil
                }
                switch overcommit {
                case .never:
                    if !consumedPacerKeys.isEmpty {
                        lock.lock(); refundPacerTokensLocked(consumedPacerKeys); lock.unlock()
                    }
                    return nil
                case .allow, .learnedOnly:
                    pacerSpent = true
                case .pacerOnly:
                    totalPacedMs = Self.elapsedSeconds(from: started, to: DispatchTime.now()) * 1_000
                }
            }
            if pacerSpent { break }
        }

        if pacerSpent {
            lock.lock()
            let pairs = resolveUniqueHeadsLocked(rawKeys)
            if overcommit == .learnedOnly && !canOvercommitLearnedLocked(pairs) {
                refundPacerTokensLocked(consumedPacerKeys)
                lock.unlock()
                return nil
            }
            let waitedMs = Self.elapsedSeconds(from: started, to: DispatchTime.now()) * 1_000
            let tickets = grantAllLocked(pairs, label: label, waitedMs: waitedMs, granted: false)
            lock.unlock()
            return tickets
        }

        lock.lock()
        let initialPairs = resolveUniqueHeadsLocked(rawKeys)
        var initialRemaining: [String: Int] = [:]
        if canFastPathGrantLocked(initialPairs, remainingOut: &initialRemaining, before: position?.seq) {
            let tickets = grantAllLocked(initialPairs, label: label, waitedMs: totalPacedMs, granted: true)
            lock.unlock()
            return tickets
        }
        let mw = MultiWaiter(seq: enqueueSeqLocked(position), rawKeys: rawKeys, label: label)
        for (head, _) in initialPairs where availableCapacityLocked(for: head, in: &initialRemaining) >= 1 {
            mw.seenFree.insert(head)
        }
        multiWaiters.append(mw)
        lock.unlock()

        let slotBudget = max(0, timeout - Self.elapsedSeconds(from: started, to: DispatchTime.now()))
        var signalled = false
        var aborted = false
        if let checkAbort {
            if let abortSignal, !abortSignal.register(mw.semaphore) {
                aborted = true
            } else {
                defer { abortSignal?.unregister(mw.semaphore) }
                let deadline = DispatchTime.now() + slotBudget
                while true {
                    if checkAbort() { aborted = true; break }
                    let remaining = Self.elapsedSeconds(from: DispatchTime.now(), to: deadline)
                    let slice = shouldAbort != nil ? min(remaining, Self.pacerWaitSliceSeconds) : remaining
                    if mw.semaphore.wait(timeout: .now() + slice) == .success {
                        if checkAbort() { aborted = true; break }
                        signalled = true
                        break
                    }
                    if checkAbort() { aborted = true; break }
                    if DispatchTime.now() >= deadline { break }
                }
            }
        } else {
            signalled = mw.semaphore.wait(timeout: .now() + slotBudget) == .success
        }

        let waitedMs = Double(DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000

        lock.lock()
        if mw.active {
            mw.active = false
            multiWaiters.removeAll(where: { $0 === mw })
            let pairs = resolveUniqueHeadsLocked(rawKeys)
            let canProceedOnTimeout: Bool = {
                switch overcommit {
                case .allow: return true
                case .learnedOnly: return canOvercommitLearnedLocked(pairs)
                case .never, .pacerOnly: return false
                }
            }()
            if aborted || checkAbort?() == true || !canProceedOnTimeout {
                let woken = tryGrantWaitersLocked()
                refundPacerTokensLocked(consumedPacerKeys)
                lock.unlock()
                for sem in woken { sem.signal() }
                return nil
            }
            let tickets = grantAllLocked(pairs, label: label, waitedMs: waitedMs, granted: false)
            lock.unlock()
            return tickets
        } else {
            let granted = mw.grantedTickets ?? []
            if aborted || checkAbort?() == true {
                refundPacerTokensLocked(consumedPacerKeys)
                lock.unlock()
                for t in granted { release(t) }
                return nil
            }
            lock.unlock()
            _ = signalled
            return granted.map { Ticket(key: $0.key, label: $0.label, waitedMs: waitedMs, granted: $0.granted) }
        }
    }

    /// True when `lhs` and `rhs` resolve to the same origin budget bucket (directly or through a
    /// recorded redirect chain).
    func sharesBudget(between lhs: URL, and rhs: URL) -> Bool {
        guard let leftRaw = Self.originKey(for: lhs),
              let rightRaw = Self.originKey(for: rhs) else { return false }
        lock.lock(); defer { lock.unlock() }
        return headLocked(leftRaw) == headLocked(rightRaw)
    }

    /// True when this origin is down to one request at a time. The reader asks this to switch OFF
    /// its speculative parallel paths rather than queue them: a detour block, the tail prefetch and
    /// the staggered probe fan all exist to overlap with the pump, and overlapping is the one thing
    /// a single-slot origin does not allow. Each has a serial fallback, so switching them off costs
    /// throughput and nothing else, while queueing them behind a slot the caller itself holds would
    /// deadlock.
    func requiresSerialRequests(_ url: URL) -> Bool {
        limit(for: url) == 1
    }

    /// True while this origin's learned request-rate pacer remains armed. Resolve through the
    /// redirect chain so the relay URL a host loaded reports the CDN's pacing state (#388), and
    /// apply the same 60-second quiet disarm every other pacer query uses.
    func isPaced(_ url: URL) -> Bool {
        guard let raw = Self.originKey(for: url) else { return false }
        lock.lock(); defer { lock.unlock() }
        let key = headLocked(raw)
        guard var state = origins[key] else { return false }
        disarmPacerIfQuietLocked(&state, at: now())
        origins[key] = state
        return state.quietUntil != nil
    }

    func snapshot(for url: URL) -> Snapshot? {
        guard let raw = Self.originKey(for: url) else { return nil }
        lock.lock(); defer { lock.unlock() }
        let key = headLocked(raw)
        guard var state = origins[key] else { return nil }
        let instant = now()
        disarmPacerIfQuietLocked(&state, at: instant)
        origins[key] = state
        let since = state.lastRefusalAt.map {
            Self.elapsedSeconds(from: $0, to: instant)
        }
        let blockedHere = state.inflight >= (state.limit ?? Int.max)
        let activeSingleCount = state.waiters.filter(\.active).count
        let multiBlockedCount = blockedHere ? multiWaiters.filter { mw in
            mw.active && mw.rawKeys.contains(where: { headLocked($0) == key })
        }.count : 0
        return Snapshot(inflight: state.inflight, peakInflight: state.peakInflight,
                        limit: state.limit, paced: state.quietUntil != nil,
                        refusals: state.refusals,
                        secondsSinceLastRefusal: since,
                        waiting: activeSingleCount + multiBlockedCount)
    }

    func resetForTesting() {
        lock.lock()
        var toWake: [DispatchSemaphore] = []
        for (_, state) in origins {
            for w in state.waiters where w.active {
                w.active = false
                toWake.append(w.semaphore)
            }
        }
        for mw in multiWaiters where mw.active {
            mw.active = false
            toWake.append(mw.semaphore)
        }
        multiWaiters.removeAll()
        origins.removeAll()
        chainHead.removeAll()
        lock.unlock()
        for sem in toWake { sem.signal() }
    }
}

/// #377: which transport a source is actually being fetched over, recorded once per origin.
///
/// The reporter's open question was whether a `httpMaximumConnectionsPerHost` cap does anything
/// against their CDN, and it cannot be answered from outside the engine: over HTTP/2 a URLSession
/// multiplexes its requests onto one connection and the cap bounds nothing, over http/1.1 it bounds
/// connections exactly. `URLSessionTaskMetrics.networkProtocolName` is the only place that says
/// which, so it gets logged once per origin, at the first metrics callback we receive.
///
/// One line per origin, not per request: it is a property of the server, and a line per 32 MB range
/// would say the same thing a few hundred times a session.
///
/// Connection reuse used to ride along on that same line, and it could not be read. Emitted at the
/// FIRST metrics callback for an origin, "connection new" is what a first connection nearly always
/// is, so every http/1.1 origin reported it and the line invited the reading "a fresh handshake per
/// range". Whether reads share a connection is a property of a session, not of its first request,
/// so it is now tallied across the connections to that origin and reported once, when there is a
/// sample worth reading. The line says "reader connections" rather than "requests" because only the
/// persistent read path reports metrics: detour blocks, probes and the tail prefetch run on
/// completion-handler tasks with no delegate, so they are outside this tally and the wording must
/// not imply otherwise.
enum ReaderTransportLog {
    /// How many connections an origin has to show before the reuse tally is worth a line. Low on
    /// purpose: these are streaming (re)connects rather than ranges, so a whole session produces a
    /// handful of them, and a threshold that reads well in theory would never print in the traces
    /// this line exists for.
    static let reuseSampleSize = 4

    private struct Tally {
        let proto: String
        var connections: Int
        var reused: Int
        var reportedReuse: Bool
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var tallies: [String: Tally] = [:]

    static func note(_ metrics: URLSessionTaskMetrics, for url: URL) {
        guard let key = OriginRequestBudget.originKey(for: url),
              let transaction = metrics.transactionMetrics.last,
              let proto = transaction.networkProtocolName else { return }
        note(protocolName: proto, reusedConnection: transaction.isReusedConnection, originKey: key)
    }

    /// Split out from the metrics callback so the tally is reachable from a test:
    /// `URLSessionTaskMetrics` has no public initializer, so nothing about this could be pinned
    /// through the other entry point.
    static func note(protocolName proto: String, reusedConnection reused: Bool, originKey key: String) {
        lock.lock()
        let existing = tallies[key]
        var tally = existing ?? Tally(proto: proto, connections: 0, reused: 0, reportedReuse: false)
        tally.connections += 1
        if reused { tally.reused += 1 }
        let announceTransport = existing == nil
        let announceReuse = !tally.reportedReuse && tally.connections >= reuseSampleSize
        if announceReuse { tally.reportedReuse = true }
        tallies[key] = tally
        lock.unlock()

        if announceTransport {
            let multiplexed = proto.hasPrefix("h2") || proto.hasPrefix("h3")
            EngineLog.emit(
                "[AVIOReader] origin transport: \(proto) at \(key) "
                + (multiplexed
                   ? "(multiplexed, so a per-session connection cap bounds nothing)"
                   : "(one request per connection, so a per-session connection cap bounds requests)"),
                category: .demux)
        }
        if announceReuse {
            EngineLog.emit(
                "[AVIOReader] origin connections: \(tally.reused) of \(tally.connections) reader "
                + "connections reused at \(key)"
                + (tally.reused == 0 ? ", every one paid a fresh handshake" : ""),
                category: .demux)
        }
    }

    static func resetForTesting() {
        lock.lock(); defer { lock.unlock() }
        tallies.removeAll()
    }
}
