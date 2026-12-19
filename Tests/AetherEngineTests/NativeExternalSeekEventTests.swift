import AVFoundation
import Combine
import Foundation
import Testing
@testable import AetherEngine

/// AE#1315: a paused native seek must reach subscribers with the display clock already settled.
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

        engine.handleExternalNativeJump(itemSeconds: 50)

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

    @Test("dropping recovery intent retires a stalled ticket")
    func abandonedRecoveryRetiresStalledTicket() throws {
        let engine = try AetherEngine()
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }
        engine.programmaticSeekTicket = .init(id: 42, target: 90, origin: .programmatic)
        engine.setPendingRecoverySeekTarget(90)
        engine.reportSeekStalled()
        engine.abandonRecoverySeek()
        #expect(events.map(\.outcome) == [.stalled, .superseded])
        #expect(engine.programmaticSeekTicket == nil)
        #expect(engine.pendingRecoverySeekClockTarget == nil)
    }

    @Test("an external jump supersedes a stalled seek and releases the recovery clock")
    func externalJumpSupersedesStalledSeek() throws {
        let engine = try AetherEngine()
        engine.state = .paused
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }

        engine.programmaticSeekTicket = .init(id: 42, target: 90, origin: .programmatic)
        engine.setPendingRecoverySeekTarget(90)
        engine.pendingRecoverySeekDeadlineExpired = true
        engine.reportSeekStalled()
        engine.handleExternalNativeJump(itemSeconds: 12)
        engine.finalizeLateRecoverySeekLanding(rendered: 90)

        #expect(events.map(\.outcome) == [.stalled, .superseded, .began, .landed(renderedTime: 12)])
        #expect(events.prefix(2).map(\.id) == [42, 42])
        #expect(events.last?.origin == .nativeScrub)
        #expect(engine.pendingRecoverySeekClockTarget == nil)
        #expect(engine.clock.currentTime == 12)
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

        engine.setNativeScrubSeek(inFlight: true, target: 50)
        engine.pendingScrubLanding = AetherEngine.PendingScrubLanding(
            itemTarget: 50, frozenRendered: 10
        )
        engine.checkPendingScrubLanding(rendered: 52)

        #expect(clockAtLanding == 152)
        #expect(engine.clock.currentTime == 152)
    }

    @Test("the scrub watch, external landing and clock follow the same seam and live item offset")
    func itemAxisLandings() throws {
        let engine = try AetherEngine()
        engine.state = .paused
        engine.videoRoute = .loopback
        var map = PresentationAxisMap.anchored(shiftSeconds: 100)
        map.appendSeam(shiftSeconds: 200, activatingAtItemSeconds: 50)
        engine.setPresentationAxis(map)
        engine.playlistShiftSeconds = 100
        var events: [SeekEvent] = []
        let sub = engine.seekEvents.sink { events.append($0) }
        defer { sub.cancel() }
        for expected in [252.0, 52.0, 82.0] {
            engine.displayAxisIsItemAxis = expected == 52
            engine.isLive = expected == 82
            if engine.isLive {
                engine.liveDisplayShiftSeconds = 20
                engine.liveItemAxisOffsetSeconds = 10
            }
            engine.setNativeScrubSeek(inFlight: true, target: 50)
            engine.pendingScrubLanding = .init(itemTarget: 50, frozenRendered: 10)
            engine.checkPendingScrubLanding(rendered: 52)
            #expect(events.last?.outcome == .landed(renderedTime: expected))
            #expect(engine.clock.currentTime == expected)
            engine.handleExternalNativeJump(itemSeconds: 53)
            #expect(engine.clock.currentTime == expected + 1)
            engine.applyNativeHostClockTick(54)
            #expect(engine.clock.currentTime == expected + 2)
        }
    }

    @Test("repeat evidence at rest is ignored, but a nearby jump still lands")
    func hostExternalJumpFilter() {
        let host = NativeAVPlayerHost()
        var received: [Double] = []
        host.onExternalTimeJump = { received.append($0) }
        host.notifyExternalTimeJumpIfEligible(12, ready: false)
        #expect(received.isEmpty)
        host.notifyExternalTimeJumpIfEligible(12, ready: true)
        host.notifyExternalTimeJumpIfEligible(12, ready: true)
        host.notifyExternalTimeJumpIfEligible(12.01, ready: true)
        host.markEndOfMediaReached()
        host.notifyExternalTimeJumpIfEligible(24, ready: true)
        #expect(received == [12, 12.01])
    }
}
