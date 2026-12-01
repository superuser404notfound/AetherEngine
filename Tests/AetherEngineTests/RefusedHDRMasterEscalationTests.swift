import Foundation
import Combine
import Testing
@testable import AetherEngine

/// On an Apple TV 4K (A10X) an H.264 Main PQ film on the media playlist, with the panel in SDR after
/// `-11848`, showed wrong colours: SSIM 0.82 against the source, where the same film on a Mac reads 0.95.
/// The engine moves such a session to the software path itself, on the platform where that was measured,
/// whatever left it on the media playlist.
@Suite(.timeLimit(.minutes(3)))
struct RefusedHDRMasterEscalationTests {

    private let open = SoftwarePathEscalation.Availability(
        alreadyEscalated: false, preferredDecodePath: .automatic, nativeRemoteHLS: false)

    private static let h264HDROnMedia = SoftwarePathEscalation.MediaPlaylistRoute(
        isH264: true, sourceIsHDR: true, servingMasterPlaylist: false, panelKnownInSDR: true)

    private static func route(isH264: Bool = true, sourceIsHDR: Bool = true,
                              servingMasterPlaylist: Bool = false, panelKnownInSDR: Bool = true)
        -> SoftwarePathEscalation.MediaPlaylistRoute {
        .init(isH264: isH264, sourceIsHDR: sourceIsHDR,
              servingMasterPlaylist: servingMasterPlaylist, panelKnownInSDR: panelKnownInSDR)
    }

    @Test("only H.264 HDR on the media playlist to a panel known to be in SDR, and only where that misconverts")
    func whoGoesToSoftware() {
        #expect(SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(
            Self.h264HDROnMedia, mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(
            Self.route(isH264: false), mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(
            Self.route(sourceIsHDR: false), mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(
            Self.route(servingMasterPlaylist: true), mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(
            Self.route(panelKnownInSDR: false), mediaPlaylistMisconverts: true))
        #expect(!SoftwarePathEscalation.h264HDRMediaPlaylistGoesToSoftware(
            Self.h264HDROnMedia, mediaPlaylistMisconverts: false))
    }

    @Test("the panel counts as SDR only on a refusal, the latch or an ineligible display")
    func panelKnownInSDR() {
        #expect(SoftwarePathEscalation.panelKnownInSDR(
            masterRefusedByDisplay: true, refusalLatched: false, displayEligibleForHDR: true))
        #expect(SoftwarePathEscalation.panelKnownInSDR(
            masterRefusedByDisplay: false, refusalLatched: true, displayEligibleForHDR: true))
        #expect(SoftwarePathEscalation.panelKnownInSDR(
            masterRefusedByDisplay: false, refusalLatched: false, displayEligibleForHDR: false))
        #expect(!SoftwarePathEscalation.panelKnownInSDR(
            masterRefusedByDisplay: false, refusalLatched: false, displayEligibleForHDR: true))
        #expect(!SoftwarePathEscalation.panelKnownInSDR(
            masterRefusedByDisplay: false, refusalLatched: false, displayEligibleForHDR: nil))
    }

    @Test("only tvOS is measured to misconvert")
    func platformDefault() {
        #if os(tvOS)
        #expect(SoftwarePathEscalation.mediaPlaylistMisconvertsH264HDR)
        #else
        #expect(!SoftwarePathEscalation.mediaPlaylistMisconvertsH264HDR)
        #endif
    }

    @Test("the escalation follows the same host rules as a CoreMedia failure")
    func escalationRules() {
        let domain = SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain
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
    private static func engineWithSession() throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.loadedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("refused-hdr-\(UUID().uuidString).mkv")
        return engine
    }

    @MainActor
    @Test("an H.264 HDR session on the media playlist takes the escalation, with its own domain")
    func h264HDROnMediaEscalates() async throws {
        let engine = try Self.engineWithSession()
        defer { engine.stop() }
        var events: [SoftwarePathEscalationEvent] = []
        let sub = engine.softwarePathEscalations.sink { events.append($0) }
        defer { sub.cancel() }

        engine.escalateH264HDRMediaPlaylistIfDue(
            code: -11848, expectedGeneration: engine.loadGeneration,
            route: Self.h264HDROnMedia, mediaPlaylistMisconverts: true)

        try await waitFor { !events.isEmpty }
        #expect(events.count == 1)
        #expect(events.first?.absorbedFailure.underlyingDomain
                == SoftwarePathEscalation.h264HDRMediaPlaylistErrorDomain)
        #expect(events.first?.absorbedFailure.underlyingCode == -11848)
    }

    @MainActor
    @Test("HEVC HDR, a master and a panel not known to be in SDR are each left where they are")
    func othersStay() async throws {
        let engine = try Self.engineWithSession()
        defer { engine.stop() }
        var events: [SoftwarePathEscalationEvent] = []
        let sub = engine.softwarePathEscalations.sink { events.append($0) }
        defer { sub.cancel() }

        for route in [Self.route(isH264: false), Self.route(servingMasterPlaylist: true),
                      Self.route(panelKnownInSDR: false), Self.route(sourceIsHDR: false)] {
            engine.escalateH264HDRMediaPlaylistIfDue(
                code: 0, expectedGeneration: engine.loadGeneration,
                route: route, mediaPlaylistMisconverts: true)
        }
        engine.escalateH264HDRMediaPlaylistIfDue(
            code: 0, expectedGeneration: engine.loadGeneration,
            route: Self.h264HDROnMedia, mediaPlaylistMisconverts: false)
        await Task.yield()
        #expect(events.isEmpty)
        #expect(engine.softwarePathEscalationBudget.isSpent == false)
    }
}
