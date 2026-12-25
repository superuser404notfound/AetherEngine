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
        let cache = AudioRouteDescription.RouteCache(readPorts: {
            reads.record(onMain: Thread.isMainThread)
            // Bounded, so a read back on the main actor fails the test instead of hanging the run.
            _ = release.wait(timeout: .now() + 5)
            return ["HDMIOutput"]
        }, readLatency: { 0.08 }, observesRouteChanges: false)
        let activator = AtmosOutputActivator(routeCache: cache, pauseGrace: .seconds(60))
        defer { activator.detach() }

        activator.attachRenderer { true }
        #expect(!activator.isPlayingStream, "no stream before the route is known")
        try await waitFor { reads.count > 0 }
        #expect(reads.anyOnMain == false)

        release.signal()
        try await waitFor { activator.isPlayingStream }
    }

    @Test("a known route starts the stream inside the attach, as before, and a reattach keeps it known")
    func knownRouteStartsAtOnce() async throws {
        let cache = AudioRouteDescription.RouteCache(readPorts: { ["HDMIOutput"] }, readLatency: { 0.08 },
                                                     observesRouteChanges: false)
        await refreshed(cache)
        let activator = AtmosOutputActivator(routeCache: cache, pauseGrace: .seconds(60))
        activator.attachRenderer { true }
        #expect(activator.isPlayingStream)
        activator.detach()
        #expect(!activator.isPlayingStream)
        // The ports describe the route, not the session: the next attach does not wait for a read.
        activator.attachRenderer { true }
        defer { activator.detach() }
        #expect(activator.isPlayingStream)
    }

    @Test("a route that turns away from HDMI stops the stream when the read lands")
    func routeChangeStopsTheStream() async throws {
        let ports = PortSequence(["HDMIOutput"])
        let cache = AudioRouteDescription.RouteCache(readPorts: { ports.current }, readLatency: { 0.08 },
                                                     observesRouteChanges: false)
        await refreshed(cache)
        let activator = AtmosOutputActivator(routeCache: cache, pauseGrace: .seconds(60))
        defer { activator.detach() }
        activator.attachRenderer { true }
        #expect(activator.isPlayingStream)
        ports.set(["AirPlay"])
        await refreshed(cache)
        #expect(!activator.holdsStreamPlayer)
    }

    @Test("a detached activator ignores a read that lands later")
    func detachedActivatorIgnoresLaterReads() async throws {
        let ports = PortSequence([])
        let cache = AudioRouteDescription.RouteCache(readPorts: { ports.current }, readLatency: { 0.08 },
                                                     observesRouteChanges: false)
        let activator = AtmosOutputActivator(routeCache: cache, pauseGrace: .seconds(60))
        activator.attachRenderer { true }
        activator.detach()
        ports.set(["HDMIOutput"])
        await refreshed(cache)
        #expect(!activator.holdsStreamPlayer)
    }

    @Test("a latency stored after activation is not overwritten by a read queued before it")
    func storedLatencyWinsOverAnOlderRead() async {
        let release = DispatchSemaphore(value: 0)
        let cache = AudioRouteDescription.RouteCache(readPorts: { [] }, readLatency: {
            _ = release.wait(timeout: .now() + 5)
            return 2.0
        }, observesRouteChanges: false)
        cache.refresh()
        cache.storeOutputLatency(0.08)
        release.signal()
        await withCheckedContinuation { continuation in
            AudioRouteDescription.decisionQueue.async { continuation.resume() }
        }
        #expect(cache.outputLatency == 0.08)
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

    /// Waits for one refresh of `cache` to land on the main queue.
    private func refreshed(_ cache: AudioRouteDescription.RouteCache) async {
        await withCheckedContinuation { continuation in
            cache.refresh { continuation.resume() }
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

private final class PortSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var ports: [String]

    init(_ ports: [String]) { self.ports = ports }

    var current: [String] { lock.withLock { ports } }
    func set(_ ports: [String]) { lock.withLock { self.ports = ports } }
}
