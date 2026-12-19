import AVFoundation
import Combine
import Foundation
import Testing
@testable import AetherEngine

/// AE#1315: external AVPlayer seeks on `remoteBypass` and cached `loopback` publish `.nativeScrub`
/// on `seekEvents`, synchronize `clock.currentTime` before `.landed`, do not duplicate engine-owned
/// seeks, and share one ticket with any `onSeekStateChanged` producer restart that follows.
@Suite("Native external seek events", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct NativeExternalSeekEventTests {

    private static func hlsOrigin() throws -> RangeFilesOrigin {
        let origin = try #require(RangeFilesOrigin())
        origin.serve("/vod/index.m3u8", Data(TimelineOriginFixture.playlist.utf8),
                     contentType: "application/vnd.apple.mpegurl")
        for (name, data) in TimelineOriginFixture.files {
            origin.serve("/vod/\(name)", data, contentType: "video/mp4")
        }
        return origin
    }

    private static func isLanded(_ event: SeekEvent) -> Bool {
        if case .landed = event.outcome { return true }
        return false
    }

    @Test("paused external AVPlayer seek on remoteBypass emits one nativeScrub landing with clock synced")
    func remoteBypassPausedExternalSeekPublishesOnce() async throws {
        let origin = try Self.hlsOrigin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }

        var events: [(event: SeekEvent, clock: Double)] = []
        let sub = engine.seekEvents.sink { events.append(($0, engine.clock.currentTime)) }
        defer { sub.cancel() }

        _ = try await engine.load(
            url: try #require(URL(string: "\(origin.baseURL)/vod/index.m3u8")),
            options: LoadOptions(nativeRemoteHLS: true)
        )
        try await waitFor { engine.nativeHost?.isReady == true && engine.duration > 0 }
        engine.pause()
        try await waitFor { engine.playbackPhase == .paused }
        #expect(events.isEmpty)

        let player = try #require(engine.currentAVPlayer)
        _ = await player.seek(to: CMTime(seconds: 12, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitFor { events.contains { Self.isLanded($0.event) } }

        let landed = events.filter { Self.isLanded($0.event) }
        #expect(events.count == 2)
        #expect(events[0].event.origin == .nativeScrub)
        #expect(events[0].event.outcome == .began)
        #expect(landed.count == 1)
        #expect(landed[0].event.id == events[0].event.id)
        #expect(landed[0].event.origin == .nativeScrub)
        #expect(abs(landed[0].clock - 12) < 1.5, "clock must already reflect the landing before .landed fires")

        let extraArrived = try await waitFor(upTo: .milliseconds(300)) { events.count > 2 }
        #expect(!extraArrived, "external seek must publish exactly one began/landed pair")
    }

    @Test("paused engine seek on remoteBypass does not double-count with timeJumpedNotification")
    func remoteBypassPausedEngineSeekDoesNotDoubleCount() async throws {
        let origin = try Self.hlsOrigin()
        defer { origin.stop() }
        let engine = try AetherEngine()
        defer { engine.stop() }

        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        _ = try await engine.load(
            url: try #require(URL(string: "\(origin.baseURL)/vod/index.m3u8")),
            options: LoadOptions(nativeRemoteHLS: true)
        )
        try await waitFor { engine.nativeHost?.isReady == true && engine.duration > 0 }
        engine.pause()
        try await waitFor { engine.playbackPhase == .paused }

        await engine.seek(to: 12)
        let landedAfterEngineSeek = events.filter { Self.isLanded($0) }
        #expect(landedAfterEngineSeek.count == 1)
        #expect(landedAfterEngineSeek[0].origin == .programmatic)

        let duplicateArrived = try await waitFor(upTo: .milliseconds(300)) {
            events.filter { Self.isLanded($0) }.count > 1
        }
        #expect(!duplicateArrived, "late timeJumpedNotification from engine.seek must not emit a duplicate .nativeScrub")

        // A genuine external jump afterwards still publishes normally.
        let player = try #require(engine.currentAVPlayer)
        _ = await player.seek(to: CMTime(seconds: 6, preferredTimescale: 600),
                              toleranceBefore: .zero, toleranceAfter: .zero)
        try await waitFor {
            events.filter { Self.isLanded($0) }.count == 2
        }
        let externalLandings = events.filter { $0.origin == .nativeScrub && Self.isLanded($0) }
        #expect(externalLandings.count == 1)
    }

    @Test("cached loopback external jump folds display axis into clock.currentTime before .landed")
    func cachedLoopbackExternalJumpSyncsDisplayAxisBeforeLanding() async throws {
        let engine = try AetherEngine()
        engine.setLoadedOptionsForTesting(LoadOptions(nativeRemoteHLS: false))
        engine.playbackBackend = .native
        engine.state = .paused
        engine.duration = 200
        engine.playlistShiftSeconds = 100
        engine.clock.currentTime = 110

        var seen: [(event: SeekEvent, clock: Double)] = []
        let sub = engine.seekEvents.sink { seen.append(($0, engine.clock.currentTime)) }
        defer { sub.cancel() }

        engine.handleExternalNativeJump(itemSeconds: 50, loopback: (targetSegment: 8, inBuffer: true))

        #expect(seen.count == 2)
        #expect(seen[0].event.origin == .nativeScrub)
        #expect(seen[0].event.outcome == .began)
        #expect(seen[0].event.target == 150)
        #expect(seen[1].event.id == seen[0].event.id)
        #expect(seen[1].clock == 150)
        #expect(engine.clock.currentTime == 150)
        if case let .landed(rendered) = seen[1].event.outcome {
            #expect(rendered == 150)
        } else {
            Issue.record("expected .landed(150), got \(seen[1].event)")
        }
    }

    @Test("uncached loopback jump and following producer restart share one ticket even one segment below")
    func uncachedLoopbackJumpThenProducerRestartSharesTicket() async throws {
        let engine = try AetherEngine()
        engine.setLoadedOptionsForTesting(LoadOptions(nativeRemoteHLS: false))
        engine.playbackBackend = .native
        engine.state = .paused
        engine.duration = 200
        engine.nativeClockSeconds = 10
        engine.clock.currentTime = 10

        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        // AVPlayer jumps to 90s (segment 15); producer restarts at segment 14 (84s).
        engine.handleExternalNativeJump(itemSeconds: 90, loopback: (targetSegment: 15, inBuffer: false))
        #expect(events.count == 1)
        #expect(events[0].outcome == .began)
        let ticketID = events[0].id

        engine.setNativeScrubSeek(inFlight: true, target: 84, playlistTime: 84, restartSegment: 14)
        #expect(events.count == 1, "matching producer restart must reuse the open ticket without superseding")

        engine.pendingScrubLanding = AetherEngine.PendingScrubLanding(
            displayTarget: 84, playlistTarget: 84, frozenRendered: 10
        )
        engine.checkPendingScrubLanding(rendered: 90)

        #expect(events.count == 2)
        #expect(events[1].id == ticketID)
        #expect(engine.clock.currentTime == 90)
        if case let .landed(rendered) = events[1].outcome {
            #expect(rendered == 90)
        } else {
            Issue.record("expected .landed(90), got \(events[1])")
        }
    }

    @Test("producer restart followed by matching timeJumpedNotification shares one ticket")
    func producerRestartThenTimeJumpSharesTicket() async throws {
        let engine = try AetherEngine()
        engine.setLoadedOptionsForTesting(LoadOptions(nativeRemoteHLS: false))
        engine.playbackBackend = .native
        engine.state = .paused
        engine.duration = 200
        engine.nativeClockSeconds = 10
        engine.clock.currentTime = 10

        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        // Producer restarts first at segment 14 (84s), then drains and arms the landing watch.
        engine.setNativeScrubSeek(inFlight: true, target: 84, playlistTime: 84, restartSegment: 14)
        #expect(events.count == 1)
        let ticketID = events[0].id
        engine.pendingScrubLanding = AetherEngine.PendingScrubLanding(
            displayTarget: 84, playlistTarget: 84, frozenRendered: 10
        )

        // Matching timeJumped arrives at 90s (segment 15, now in buffer): lands the same ticket once.
        engine.handleExternalNativeJump(itemSeconds: 90, loopback: (targetSegment: 15, inBuffer: true))

        #expect(events.count == 2)
        #expect(events[1].id == ticketID)
        #expect(engine.clock.currentTime == 90)
        if case let .landed(rendered) = events[1].outcome {
            #expect(rendered == 90)
        } else {
            Issue.record("expected .landed(90), got \(events[1])")
        }
    }

    @Test("stalled programmatic seek ticket suppresses external jumps until late landing closes it")
    func stalledProgrammaticTicketSuppressesExternalJump() async throws {
        let engine = try AetherEngine()
        engine.state = .paused
        engine.duration = 200
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        engine.programmaticSeekTicket = AetherEngine.SeekTicket(
            id: 42, target: 90, origin: .programmatic, departure: 10
        )
        engine.reportSeekStalled()
        engine.handleExternalNativeJump(itemSeconds: 90)
        #expect(events.count == 1, "open stalled ticket must suppress external jump emission")

        engine.finalizeLateRecoverySeekLanding(rendered: 90)
        #expect(events.count == 2)
        #expect(events[1].id == 42)
        if case let .landed(rendered) = events[1].outcome {
            #expect(rendered == 90)
        } else {
            Issue.record("expected late .landed, got \(events[1])")
        }
    }

    @Test("checkPendingScrubLanding synchronizes clock.currentTime before emitting .landed")
    func pendingScrubLandingUpdatesClockBeforeEvent() async throws {
        let engine = try AetherEngine()
        engine.state = .paused
        engine.duration = 200
        engine.playlistShiftSeconds = 100
        engine.clock.currentTime = 110

        var clockAtLanding: Double?
        let sub = engine.seekEvents.sink { event in
            if case .landed = event.outcome {
                clockAtLanding = engine.clock.currentTime
            }
        }
        defer { sub.cancel() }

        engine.setNativeScrubSeek(inFlight: true, target: 150)
        engine.pendingScrubLanding = AetherEngine.PendingScrubLanding(
            displayTarget: 150, playlistTarget: 50, frozenRendered: 10
        )
        engine.checkPendingScrubLanding(rendered: 52)

        #expect(clockAtLanding == 152)
        #expect(engine.clock.currentTime == 152)
    }

    @Test("NativeAVPlayerHost suppresses internal echoes, retires stale echoes on playback, and forwards external jumps")
    func hostExternalJumpFilter() {
        let host = NativeAVPlayerHost()
        var received: [Double] = []
        host.onExternalTimeJump = { received.append($0) }

        // Not ready yet: ignored.
        host.notifyExternalTimeJumpIfEligible(12, ready: false)
        #expect(received.isEmpty)

        host.notifyExternalTimeJumpIfEligible(12, ready: true)
        #expect(received == [12])

        // Stall nudge suppresses its own echo, then allows a later jump elsewhere.
        host.nudgeStalledPlayer(to: 12)
        host.notifyExternalTimeJumpIfEligible(12.01, ready: true)
        #expect(received == [12])
        host.notifyExternalTimeJumpIfEligible(24, ready: true)
        #expect(received == [12, 24])

        // If playback advances away from an internal seek echo anchor without firing a late echo,
        // a later external seek back to that timestamp is NOT swallowed.
        host.nudgeStalledPlayer(to: 12)
        host.clearStaleInternalJumpEcho(at: 18)
        host.notifyExternalTimeJumpIfEligible(12, ready: true)
        #expect(received == [12, 24, 12])

        // End-of-media suppresses captureDisplayedFrame seeks.
        host.markEndOfMediaReached()
        host.notifyExternalTimeJumpIfEligible(23.999, ready: true)
        #expect(received == [12, 24, 12])
    }
}
