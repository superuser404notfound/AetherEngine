import Foundation

/// The old sources of one engine that are still closing off the main actor, and the wait of the next open on them.
///
/// Closing a source joins its read, which can take as long as the network does, so a load that replaces a session
/// no longer does it on the main actor. The next open still has to come after it: a tuner or an IPTV plan with one
/// allowed connection refuses a second one while the first is up.
///
/// One gate per engine. Engines in one process never wait for each other's sources.
@MainActor
final class SourceCloseGate {
    /// The longest any open waits for one close, counted from the start of that close, or for a failed load from the
    /// teardown after it. A normal close takes
    /// milliseconds, and the longest wait inside the engine's own teardown is the 3 s it gives a producer to
    /// finish. Past this the close is hung and is no longer waited for, by this load or by a later one.
    /// It does not run while the device sleeps, when no close can make progress either.
    nonisolated static let closeWaitSeconds: Double = 5

    private let closeWait: Duration
    let clock: any Clock<Duration>
    private var closing: [Int: Task<Void, Never>] = [:]
    private var nextID = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(closeWait: Duration = .seconds(SourceCloseGate.closeWaitSeconds), clock: any Clock<Duration> = SuspendingClock()) {
        self.closeWait = closeWait
        self.clock = clock
    }

    var isClosing: Bool { !closing.isEmpty }
    /// A load is waiting here.
    var hasWaiter: Bool { !waiters.isEmpty }

    /// Runs `work` off the main actor. The next open waits until it returned and the last of `requests` has ended.
    func close(ending requests: OpenRequests = OpenRequests(), _ work: @escaping @Sendable () -> Void) {
        expect { done in
            BlockingWork.detached(priority: .userInitiated) {
                work()
                requests.whenAllEnded(done)
            }
        }
    }

    /// The next open waits until somebody has closed `demuxer` and its network requests have ended.
    func expectClose(of demuxer: Demuxer) {
        if !demuxer.hasClosed { expect(demuxer.whenClosed) }
    }

    /// The next open waits until the last of `requests` has ended.
    func expectEnd(of requests: OpenRequests) {
        if !requests.isEmpty { expect(requests.whenAllEnded) }
    }

    private func expect(_ whenDone: (@escaping @Sendable () -> Void) -> Void) {
        let id = begin()
        whenDone { [self] in
            Task { @MainActor in finish(id) }
        }
    }

    /// Returns once no close is left to wait for, or once `releaseWaiters` ran. The caller checks afterwards
    /// whether its load is still the current one.
    func waitUntilClosed() async {
        guard isClosing else { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// A newer load or a stop took over: the loads waiting here have nothing left to open.
    func releaseWaiters() {
        let released = waiters
        waiters = []
        for waiter in released { waiter.resume() }
    }

    private func begin() -> Int {
        nextID += 1
        let id = nextID
        closing[id] = Task { [weak self, closeWait, clock] in
            guard (try? await Task.sleep(for: closeWait, clock: clock)) != nil, let self, self.closing[id] != nil else { return }
            EngineLog.emit(
                "[AetherEngine] an old source has not closed after \(closeWait); the next open no longer waits for it",
                category: .engine)
            self.finish(id)
        }
        return id
    }

    private func finish(_ id: Int) {
        guard let expiry = closing.removeValue(forKey: id) else { return }
        expiry.cancel()
        if closing.isEmpty { releaseWaiters() }
    }
}
