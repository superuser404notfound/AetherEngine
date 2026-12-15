import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// AE#1287, second round: the Atmos activator and the renderer's clock start read the route on the
/// main actor too. `currentRoute` and `outputLatency` are calls to the audio server, which takes
/// seconds to answer while HDMI renegotiates, and both reads happened exactly then.
@MainActor
@Suite("AE#1287: the activator and the clock start never read the route on the main actor",
       .serialized, .timeLimit(.minutes(3)))
struct Issue1287RouteReadsOffMainTests {

    @Test("the activator reads its ports off the main actor and starts the stream when they land")
    func activatorReadsPortsOffMain() async throws {
        let release = DispatchSemaphore(value: 0)
        let reads = PortReadProbe()
        let activator = AtmosOutputActivator(readPortTypes: {
            reads.record(onMain: Thread.isMainThread)
            // Bounded, so a read back on the main actor fails the test instead of hanging the run.
            _ = release.wait(timeout: .now() + 5)
            return ["HDMIOutput"]
        }, pauseGrace: .seconds(60))
        defer { activator.detach() }

        activator.attachRenderer { true }
        #expect(!activator.isPlayingStream, "no stream before the route is known")
        try await waitFor { reads.count > 0 }
        #expect(reads.anyOnMain == false)

        release.signal()
        try await waitFor { activator.isPlayingStream }
    }

    @Test("a read that lands after detach changes nothing")
    func lateReadAfterDetachIsDropped() async throws {
        let release = DispatchSemaphore(value: 0)
        let activator = AtmosOutputActivator(readPortTypes: {
            _ = release.wait(timeout: .now() + 5)
            return ["HDMIOutput"]
        }, pauseGrace: .seconds(60))
        activator.attachRenderer { true }
        activator.detach()
        release.signal()
        await drainRouteReads()
        #expect(!activator.holdsStreamPlayer)
    }

    @Test("a clock start with no latency read yet starts unscheduled")
    func unknownLatencyStartsUnscheduled() async throws {
        let output = AudioOutput(outputLatency: { nil })
        output.videoPrerollSatisfied = { _ in true }
        output.seekClock(to: CMTime(seconds: 5, preferredTimescale: 90000), rate: 1)
        #expect(output.synchronizer.rate == 1)
        // A start scheduled `prerollStartLead` out would still stand at 5 here.
        try await Task.sleep(for: .milliseconds(150))
        #expect(output.synchronizer.currentTime().seconds > 5.05)
    }

    @Test("the latency cache answers what was stored")
    func latencyCacheAnswersTheStoredValue() {
        let cache = AudioRouteDescription.OutputLatencyCache()
        #expect(cache.seconds == nil)
        cache.store(0.08)
        #expect(cache.seconds == 0.08)
    }

    /// Two passes: a read on the route queue, then its landing on the main queue.
    private func drainRouteReads() async {
        await withCheckedContinuation { continuation in
            AudioRouteDescription.readQueue.async {
                DispatchQueue.main.async { continuation.resume() }
            }
        }
    }
}

private final class PortReadProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var onMain: [Bool] = []

    var count: Int { lock.withLock { onMain.count } }
    var anyOnMain: Bool { lock.withLock { onMain.contains(true) } }

    func record(onMain value: Bool) { lock.withLock { onMain.append(value) } }
}
