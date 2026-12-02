import AVFoundation
import Foundation
import Testing
@testable import AetherEngine

/// AE#1151: a host that watches its own items saw a failure the engine was about to recover in place
/// (a display refusal handed to the media fallback) a millisecond before the engine claimed it, and
/// rebuilt the session. `failureDisposition(of:event:)` tells it, and the verdict is decided once per
/// item and event, so the host and the engine's own handler read the same answer in either order.
@MainActor
@Suite("A host can tell which item failures the engine absorbs (AE#1151)", .timeLimit(.minutes(3)))
struct ItemFailureDispositionTests {

    private func item() -> AVPlayerItem {
        AVPlayerItem(url: URL(string: "http://127.0.0.1:9/never.m3u8")!)
    }

    private func engineSource(_ name: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/AetherEngine/\(name)")
        return try String(contentsOf: url, encoding: .utf8)
    }

    @Test("an item the engine does not play is the host's")
    func foreignItemIsNotCurrent() throws {
        let engine = try AetherEngine()
        #expect(engine.failureDisposition(of: item(), event: .statusFailed) == .notCurrentItem)

        let host = NativeAVPlayerHost()
        host.adoptItemForTesting(item())
        engine.nativeHost = host
        #expect(engine.failureDisposition(of: item(), event: .statusFailed) == .notCurrentItem)
    }

    @Test("a plain startup failure is surfaced by the engine")
    func plainStartupFailureSurfaces() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let current = item()
        host.adoptItemForTesting(current)
        engine.nativeHost = host
        #expect(engine.failureDisposition(of: current, event: .statusFailed) == .surfaced)
    }

    @Test("a failure the readiness gate holds is absorbed, and stays so after the gate clears")
    func gateVerdictIsStable() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let current = item()
        host.adoptItemForTesting(current)
        engine.nativeHost = host
        host.startupReadinessGateActive = true
        #expect(engine.failureDisposition(of: current, event: .statusFailed) == .absorbed(.readinessGate))
        host.startupReadinessGateActive = false
        #expect(engine.failureDisposition(of: current, event: .statusFailed) == .absorbed(.readinessGate))
    }

    /// The 2D fallback is one-shot: the engine's handler disarms it when it acts. A host asking after
    /// that must still hear that the engine took the failure.
    @Test("a one-shot fallback answers the same after the engine consumed it")
    func stereoVerdictSurvivesTheDisarm() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let current = item()
        host.adoptItemForTesting(current)
        engine.nativeHost = host
        host.armStereoRefusalFallback(true)
        #expect(engine.failureDisposition(of: current, event: .statusFailed) == .absorbed(.stereoRefusal))
        host.armStereoRefusalFallback(false)
        #expect(engine.failureDisposition(of: current, event: .statusFailed) == .absorbed(.stereoRefusal))
    }

    /// A remote-live start can fire both signals for one item. Each keeps its verdict, so a host asking
    /// about the second after the engine consumed one-shot state on the first still hears the same.
    @Test("the two events of one item keep separate verdicts (AE#1151)")
    func eventsKeepSeparateVerdicts() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let current = item()
        host.adoptItemForTesting(current)
        engine.nativeHost = host
        host.armStereoRefusalFallback(true)
        #expect(engine.failureDisposition(of: current, event: .statusFailed) == .absorbed(.stereoRefusal))
        host.armStereoRefusalFallback(false)
        #expect(engine.failureDisposition(of: current, event: .failedToPlayToEnd) == .confirming)
        #expect(engine.failureDisposition(of: current, event: .statusFailed) == .absorbed(.stereoRefusal))
    }

    @Test("a new item starts without a verdict")
    func newItemClearsTheVerdict() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let first = item()
        host.adoptItemForTesting(first)
        engine.nativeHost = host
        host.armStereoRefusalFallback(true)
        #expect(engine.failureDisposition(of: first, event: .statusFailed) == .absorbed(.stereoRefusal))
        host.armStereoRefusalFallback(false)
        let second = item()
        host.adoptItemForTesting(second)
        #expect(engine.failureDisposition(of: second, event: .statusFailed) == .surfaced)
        #expect(engine.failureDisposition(of: first, event: .statusFailed) == .notCurrentItem)
    }

    /// The first of the two gaps in the issue: this death was only logged, so nothing followed.
    @Test("a loopback death before the first frame is confirmed, even while the gate runs (AE#1151)")
    func preFrameEndFailureIsOwned() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let current = item()
        host.adoptItemForTesting(current)
        engine.nativeHost = host
        #expect(engine.failureDisposition(of: current, event: .failedToPlayToEnd) == .confirming)

        let gated = item()
        host.adoptItemForTesting(gated)
        host.startupReadinessGateActive = true
        // The gate's poll only sees `.failed`, so it could never have answered this death.
        #expect(engine.failureDisposition(of: gated, event: .failedToPlayToEnd) == .confirming)
    }

    /// An item can die before its first frame, recover, and die again once it plays. The second death
    /// belongs to the #93 revive, not to the verdict the first one got.
    @Test("a death after the item played is judged anew, not by the pre-frame verdict")
    func laterDeathIsJudgedAnew() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        let current = item()
        host.adoptItemForTesting(current)
        engine.nativeHost = host
        #expect(engine.failureDisposition(of: current, event: .failedToPlayToEnd) == .confirming)
        #expect(host.failureRoute(for: current, event: .failedToPlayToEnd) == .confirmStartupEndFailure)
        host.markPlayedForTesting()
        #expect(host.failureRoute(for: current, event: .failedToPlayToEnd) == .reviveEndFailure)
    }

    @Test("every route maps to the disposition a host should read")
    func routeMapping() {
        #expect(ItemFailureRoute.displayRejection(code: -11848).disposition == .absorbed(.displayRejection))
        #expect(ItemFailureRoute.originRefusal.disposition == .absorbed(.originRefusal))
        #expect(ItemFailureRoute.softwarePath.disposition == .absorbed(.softwarePath))
        #expect(ItemFailureRoute.confirmAfterPlayback.disposition == .confirming)
        #expect(ItemFailureRoute.reviveEndFailure.disposition == .confirming)
        #expect(ItemFailureRoute.surface.disposition == .surfaced)
    }

    /// The second gap: the gate's media fallback discarded its readiness result, and the host had held
    /// the item's `.failed` for the gate, so a dead media item reached no one. The gate needs a live
    /// session to run, so this reads its source, as the AE#1143 tests do.
    @Test("the gate's media fallback ends the load when the media item dies")
    func mediaFallbackDeathEndsTheLoad() throws {
        let text = try engineSource("AetherEngine.swift")
        let start = try #require(text.range(of: "private func runStartupReadinessGate("))
        let end = try #require(text[start.upperBound...].range(of: "\n    }\n"))
        let gate = String(text[start.lowerBound..<end.upperBound])
        #expect(!gate.contains("_ = await host.awaitStartupReadiness"))
        #expect(gate.contains("if mediaOutcome == .dead {"))
    }

    /// The engine's own handler must read the shared verdict, or the host and the engine can disagree.
    @Test("the host's failure handler routes through the shared verdict")
    func handlerReadsTheSharedVerdict() throws {
        let text = try engineSource("Native/NativeAVPlayerHost.swift")
        let start = try #require(text.range(of: "private func handleItemFailed("))
        let end = try #require(text[start.upperBound...].range(of: "\n    }\n"))
        let handler = String(text[start.lowerBound..<end.upperBound])
        #expect(handler.contains("failureRoute(for: item, event: event)"))
        #expect(!text.contains("left to the startup watchdogs"))
    }
}
