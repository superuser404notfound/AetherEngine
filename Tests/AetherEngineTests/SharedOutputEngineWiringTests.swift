import Testing
import Foundation
@testable import AetherEngine

@Suite("Engine wiring to the shared output coordinator (Sodalite#175)")
@MainActor
struct SharedOutputEngineWiringTests {

    @Test("only the last engine out, with a release owed, deactivates the session")
    func deactivationFollowsOnlyLastOut() {
        #expect(AetherEngine.shouldDeactivateAudioSession(after: .lastOut(releaseSession: true)))
        #expect(!AetherEngine.shouldDeactivateAudioSession(after: .lastOut(releaseSession: false)))
        #expect(!AetherEngine.shouldDeactivateAudioSession(after: .othersRemain(1)))
        #expect(!AetherEngine.shouldDeactivateAudioSession(after: .notMember))
    }

    @Test("a release scheduled by the last engine drops when another engine joined meanwhile")
    func pendingReleaseDropsWhenSomeoneJoined() async {
        let c = SharedOutputCoordinator()
        final class Token {}
        let tokenA = Token(), tokenB = Token()
        let a = ObjectIdentifier(tokenA), b = ObjectIdentifier(tokenB)
        c.join(a, role: .primary, tag: nil)
        let outcome = c.leave(a, releasesSession: true)
        #expect(outcome == .lastOut(releaseSession: true))
        c.join(b, role: .secondary, tag: "tile2")
        #expect(!AetherEngine.releaseStillWanted(coordinatorIsEmpty: c.isEmpty, scheduledAt: 3, generation: 3))
    }

    @Test("a release survives its engine, and drops only for a newer load (AE#1302)")
    func pendingReleaseOutlivesTheEngine() {
        #expect(AetherEngine.releaseStillWanted(coordinatorIsEmpty: true, scheduledAt: 3, generation: 3))
        #expect(!AetherEngine.releaseStillWanted(coordinatorIsEmpty: true, scheduledAt: 3, generation: 4))
        #expect(AetherEngine.releaseStillWanted(coordinatorIsEmpty: true, scheduledAt: 3, generation: nil),
                "the host let the engine go right after stop()")
        #expect(!AetherEngine.releaseStillWanted(coordinatorIsEmpty: false, scheduledAt: 3, generation: nil))
    }

    @Test("an engine's log tag is the host's")
    func logTagIsHostSet() throws {
        let engine = try AetherEngine()
        engine.logTag = "tile2"
        #expect(engine.logTag == "tile2")
    }
}
