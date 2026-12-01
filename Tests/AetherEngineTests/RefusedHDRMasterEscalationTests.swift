import Foundation
import Combine
import Testing
@testable import AetherEngine

/// After `-11848` a session whose HDR master the display refused plays on the media playlist in SDR.
/// On an Apple TV 4K (A10X) an H.264 Main PQ film then showed wrong colours: SSIM 0.82 against the
/// source, where the same film on a Mac reads 0.95. The engine moves such a session to the software path
/// itself, on the platform where that was measured.
struct RefusedHDRMasterEscalationTests {

    private let open = SoftwarePathEscalation.Availability(
        alreadyEscalated: false, preferredDecodePath: .automatic, nativeRemoteHLS: false)

    @Test("only a display-refused H.264 HDR master, and only where the media playlist misconverts it")
    func whoGoesToSoftware() {
        #expect(SoftwarePathEscalation.refusedH264HDRMasterGoesToSoftware(
            masterRefusedByDisplay: true, isH264: true, mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.refusedH264HDRMasterGoesToSoftware(
            masterRefusedByDisplay: true, isH264: false, mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.refusedH264HDRMasterGoesToSoftware(
            masterRefusedByDisplay: false, isH264: true, mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.refusedH264HDRMasterGoesToSoftware(
            masterRefusedByDisplay: true, isH264: true, mediaPlaylistMisconverts: false))
    }

    @Test("only tvOS is measured to misconvert")
    func platformDefault() {
        #if os(tvOS)
        #expect(SoftwarePathEscalation.mediaPlaylistMisconvertsRefusedH264HDR)
        #else
        #expect(!SoftwarePathEscalation.mediaPlaylistMisconvertsRefusedH264HDR)
        #endif
    }

    @Test("the refusal takes the one escalation like a CoreMedia failure, under the same host rules")
    func escalationRules() {
        let domain = SoftwarePathEscalation.displayRefusalErrorDomain
        #expect(SoftwarePathEscalation.shouldEscalate(errorDomain: domain, availability: open))

        var declined = open
        declined.hostAllowsEscalation = false
        #expect(!SoftwarePathEscalation.shouldEscalate(errorDomain: domain, availability: declined))

        let spent = SoftwarePathEscalation.Availability(
            alreadyEscalated: true, preferredDecodePath: .automatic, nativeRemoteHLS: false)
        #expect(!SoftwarePathEscalation.shouldEscalate(errorDomain: domain, availability: spent))

        let onSoftware = SoftwarePathEscalation.Availability(
            alreadyEscalated: false, preferredDecodePath: .software, nativeRemoteHLS: false)
        #expect(!SoftwarePathEscalation.shouldEscalate(errorDomain: domain, availability: onSoftware))
    }

    @MainActor
    @Test("a session that is not a refused H.264 HDR master is left on the media playlist")
    func nothingWithoutTheRefusal() throws {
        let engine = try AetherEngine()
        var events: [SoftwarePathEscalationEvent] = []
        let sub = engine.softwarePathEscalations.sink { events.append($0) }
        defer { sub.cancel() }
        engine.masterRefusedByDisplay = false
        engine.escalateRefusedH264HDRMasterIfDue(code: -11848, expectedGeneration: engine.loadGeneration)
        #expect(events.isEmpty)
        #expect(engine.softwarePathEscalationBudget.isSpent == false)
    }
}
