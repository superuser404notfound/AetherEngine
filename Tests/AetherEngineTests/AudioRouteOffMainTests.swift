import Foundation
import Testing
@testable import AetherEngine

/// AE#1287: a route read for a log line blocks for seconds while HDMI or AirPlay renegotiates, so it
/// must never hold up the caller, least of all the main actor.
@Suite("AE#1287: route log lines read the route off the main actor", .timeLimit(.minutes(3)))
struct AudioRouteOffMainTests {

    @MainActor
    @Test("log returns while the read is still blocked, and the read is not on the main thread")
    func logDoesNotWaitForTheRead() async {
        let release = DispatchSemaphore(value: 0)
        let probe = ReadProbe()
        let started = Date()
        AudioRouteDescription.log(category: .engine, read: {
            probe.record(onMain: Thread.isMainThread)
            // Bounded, so a read that went back onto the main actor fails the test instead of hanging the run.
            _ = release.wait(timeout: .now() + 5)
            return nil
        }) { $0 }
        #expect(Date().timeIntervalSince(started) < 0.5, "log must not wait for the audio server")

        await probe.waitForRead()
        #expect(probe.readOnMain == false)
        release.signal()
    }

    @Test("reads run one at a time, in the order they were asked for")
    func readsKeepTheirOrder() async {
        let probe = ReadProbe()
        for index in 0..<20 {
            AudioRouteDescription.log(category: .engine, read: {
                probe.append(index)
                return nil
            }) { $0 }
        }
        await withCheckedContinuation { continuation in
            AudioRouteDescription.readQueue.async { continuation.resume() }
        }
        #expect(probe.order == Array(0..<20))
    }
}

private final class ReadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private let read = DispatchSemaphore(value: 0)
    private var onMain: Bool?
    private var indices: [Int] = []

    var readOnMain: Bool? { lock.withLock { onMain } }
    var order: [Int] { lock.withLock { indices } }

    func record(onMain: Bool) {
        lock.withLock { self.onMain = onMain }
        read.signal()
    }

    func append(_ index: Int) { lock.withLock { indices.append(index) } }

    func waitForRead() async {
        await withCheckedContinuation { continuation in
            Thread.detachNewThread {
                self.read.wait()
                continuation.resume()
            }
        }
    }
}
