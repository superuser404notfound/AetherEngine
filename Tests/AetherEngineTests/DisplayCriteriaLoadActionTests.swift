import Foundation
import Testing
@testable import AetherEngine

@Suite("Display-criteria action on the load() seam", .timeLimit(.minutes(3)))
struct DisplayCriteriaLoadActionTests {

    @Test("Video load with the engine as criteria writer applies fresh criteria in place")
    func videoEngineWriterAppliesFresh() {
        #expect(AetherEngine.loadDisplayCriteriaAction(engineWritesCriteria: true, audioOnlyPath: false) == .applyFresh)
    }

    @Test("Suppressed (AVKit-sole-writer) load clears a stale engine criteria instead of applying")
    func suppressedClearsStale() {
        // A previous non-suppressed session may have left its criteria applied across the preserved
        // load seam; leaving it in place alongside AVKit's own write recreates the dual-writer fight.
        #expect(AetherEngine.loadDisplayCriteriaAction(engineWritesCriteria: false, audioOnlyPath: false) == .clearStale)
    }

    @Test("Audio-only load clears a stale criteria so music cannot inherit the video session's panel mode")
    func audioOnlyClearsStale() {
        #expect(AetherEngine.loadDisplayCriteriaAction(engineWritesCriteria: true, audioOnlyPath: true) == .clearStale)
    }

    @Test("Suppressed audio-only load also clears")
    func suppressedAudioOnlyClearsStale() {
        #expect(AetherEngine.loadDisplayCriteriaAction(engineWritesCriteria: false, audioOnlyPath: true) == .clearStale)
    }
}

@Suite("Remote-HLS display-criteria reset on the load() bypass", .serialized, .timeLimit(.minutes(3)))
@MainActor
struct RemoteHLSDisplayCriteriaBypassTests {

    private static let minimalPlaylist = """
    #EXTM3U
    #EXT-X-VERSION:3
    #EXT-X-TARGETDURATION:2
    #EXT-X-PLAYLIST-TYPE:VOD
    #EXTINF:2.0,
    seg0.ts
    #EXT-X-ENDLIST
    """

    private static func makeOrigin() throws -> (origin: CannedHTTPOrigin, url: URL) {
        let origin = try #require(CannedHTTPOrigin())
        origin.route("/index.m3u8", .body(minimalPlaylist, contentType: "application/vnd.apple.mpegurl"))
        let url = try #require(URL(string: "\(origin.baseURL)/index.m3u8"))
        return (origin, url)
    }

    private static func makeEngine(coordinator: SharedOutputCoordinator = SharedOutputCoordinator()) throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.sharedOutputCoordinator = coordinator
        return engine
    }

    @Test("Host- or AVKit-owned remote HLS load clears stale display criteria on the bypass",
          arguments: [DisplayCriteriaOwner.host, .avKit])
    func nonEngineOwnerClearsOnBypass(owner: DisplayCriteriaOwner) async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: owner,
            nativeRemoteHLS: true,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(resetEvents == [false])
    }

    @Test("Legacy suppressDisplayCriteria clears stale display criteria on the remote HLS bypass")
    func suppressedFlagClearsOnBypass() async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            suppressDisplayCriteria: true,
            nativeRemoteHLS: true,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(resetEvents == [false])
    }

    @Test("Audio-only remote HLS load clears stale display criteria even when the engine owns criteria")
    func audioOnlyClearsOnBypass() async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: .engine,
            audioOnly: true,
            nativeRemoteHLS: true,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(resetEvents == [false])
    }

    @Test("Engine-owned video remote HLS load does not reset display criteria at the bypass seam")
    func engineOwnedVideoSkipsResetOnBypass() async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: .engine,
            audioOnly: false,
            nativeRemoteHLS: true,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(resetEvents.isEmpty)
    }

    @Test("Host-owned remote HLS load defers its criteria reset while another engine is active")
    func hostOwnedLoadDefersResetWhileAnotherEngineIsActive() async throws {
        let (origin, url) = try Self.makeOrigin()
        let coordinator = SharedOutputCoordinator()
        let other = try Self.makeEngine(coordinator: coordinator)
        let engine = try Self.makeEngine(coordinator: coordinator)
        defer {
            engine.stop()
            other.stop()
            origin.stop()
        }
        let otherOptions = LoadOptions(
            nativeRemoteHLS: true,
            autoplay: false,
            sharedOutputRole: .secondary
        )
        _ = try await other.load(source: .url(url), options: otherOptions)

        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: .host,
            nativeRemoteHLS: true,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        // Deferred rather than resetting the panel out from under `other`.
        #expect(resetEvents == [true])
        engine.stop()
        // `stop()` also defers while `other` is still active.
        #expect(resetEvents == [true, true])
        other.stop()
        // The deferred reset drains once the last engine leaves.
        #expect(resetEvents == [true, true, false])
    }

    @Test("AE#154 reroute clears stale display criteria for host- or AVKit-owned loads",
          arguments: [DisplayCriteriaOwner.host, .avKit])
    func nonEngineOwnerClearsOnAE154Reroute(owner: DisplayCriteriaOwner) async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: owner,
            nativeRemoteHLS: false,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(engine.loadedOptions.nativeRemoteHLS)
        #expect(engine.loadedOptions.hlsPlaylistProvenByBody)
        #expect(resetEvents == [false])
    }

    @Test("Legacy suppressDisplayCriteria clears stale display criteria on the AE#154 reroute")
    func suppressedFlagClearsOnAE154Reroute() async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            suppressDisplayCriteria: true,
            nativeRemoteHLS: false,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(engine.loadedOptions.nativeRemoteHLS)
        #expect(engine.loadedOptions.hlsPlaylistProvenByBody)
        #expect(resetEvents == [false])
    }

    @Test("AE#154 reroute clears stale display criteria for audio-only loads even when the engine owns criteria")
    func audioOnlyClearsOnAE154Reroute() async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: .engine,
            audioOnly: true,
            nativeRemoteHLS: false,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(engine.loadedOptions.nativeRemoteHLS)
        #expect(engine.loadedOptions.hlsPlaylistProvenByBody)
        #expect(resetEvents == [false])
    }

    @Test("AE#154 reroute does not reset display criteria for engine-owned video loads")
    func engineOwnedVideoSkipsResetOnAE154Reroute() async throws {
        let (origin, url) = try Self.makeOrigin()
        let engine = try Self.makeEngine()
        defer { engine.stop(); origin.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: .engine,
            audioOnly: false,
            nativeRemoteHLS: false,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(engine.loadedOptions.nativeRemoteHLS)
        #expect(engine.loadedOptions.hlsPlaylistProvenByBody)
        #expect(resetEvents.isEmpty)
    }

    @Test("AE#154 reroute defers its criteria reset while another engine is active")
    func ae154RerouteDefersResetWhileAnotherEngineIsActive() async throws {
        let (origin, url) = try Self.makeOrigin()
        let coordinator = SharedOutputCoordinator()
        let other = try Self.makeEngine(coordinator: coordinator)
        let engine = try Self.makeEngine(coordinator: coordinator)
        defer {
            engine.stop()
            other.stop()
            origin.stop()
        }
        let otherOptions = LoadOptions(
            nativeRemoteHLS: true,
            autoplay: false,
            sharedOutputRole: .secondary
        )
        _ = try await other.load(source: .url(url), options: otherOptions)

        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        let options = LoadOptions(
            displayCriteriaOwner: .host,
            nativeRemoteHLS: false,
            autoplay: false
        )
        _ = try await engine.load(source: .url(url), options: options)

        #expect(engine.loadedOptions.nativeRemoteHLS)
        #expect(engine.loadedOptions.hlsPlaylistProvenByBody)
        // Deferred rather than resetting the panel out from under `other`.
        #expect(resetEvents == [true])
        engine.stop()
        // `stop()` also defers while `other` is still active.
        #expect(resetEvents == [true, true])
        other.stop()
        // The deferred reset drains once the last engine leaves.
        #expect(resetEvents == [true, true, false])
    }

    private static func playlist(segmentURI: String) -> String {
        """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXT-X-TARGETDURATION:2
        #EXT-X-PLAYLIST-TYPE:VOD
        #EXTINF:2.0,
        \(segmentURI)
        #EXT-X-ENDLIST
        """
    }

    @Test("Load superseded while makeIfMPEGTS declines emits no reset and leaves successor options untouched")
    func supersededLoadDuringIngestProbeDecline() async throws {
        try await HLSVODIngestReader.$requestTimeoutForTesting.withValue(600) {
            let origin = try #require(CannedHTTPOrigin())
            defer { origin.stop() }
            let held = try #require(HeldHTTPOrigin())
            defer { held.stop() }
            origin.route(
                "/index.m3u8",
                .body(Self.playlist(segmentURI: held.url("/seg0.ts").absoluteString),
                      contentType: "application/vnd.apple.mpegurl")
            )
            origin.route(
                "/other.m3u8",
                .body(Self.playlist(segmentURI: "other-seg0.ts"),
                      contentType: "application/vnd.apple.mpegurl")
            )
            let url1 = try #require(URL(string: "\(origin.baseURL)/index.m3u8"))
            let url2 = try #require(URL(string: "\(origin.baseURL)/other.m3u8"))

            let engine = try Self.makeEngine()
            defer { engine.stop() }
            var resetEvents: [Bool] = []
            engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

            let firstLoad = Task { @MainActor in
                try await engine.load(
                    source: .url(url1),
                    options: LoadOptions(
                        displayCriteriaOwner: .host,
                        nativeRemoteHLS: false,
                        autoplay: false
                    )
                )
            }
            try await waitFor { held.heldRequests(for: "/seg0.ts") == 1 }

            // Supersede Load 1 while it is parked inside HLSVODIngestReader.makeIfMPEGTS.
            _ = try await engine.load(
                source: .url(url2),
                options: LoadOptions(
                    displayCriteriaOwner: .host,
                    nativeRemoteHLS: true,
                    autoplay: false
                )
            )
            // Clear Load 2's own reset so only stale events from Load 1 can show up below.
            #expect(resetEvents == [false])
            resetEvents.removeAll()

            // Unblock the held carriage probe with 404 so makeIfMPEGTS declines (returns nil).
            held.release()

            await #expect(throws: CancellationError.self) {
                _ = try await firstLoad.value
            }

            #expect(resetEvents.isEmpty)
            #expect(engine.loadedOptions.nativeRemoteHLS)
            #expect(!engine.loadedOptions.hlsPlaylistProvenByBody)
        }
    }

    @Test("Engine-owned remote HLS clears stale display criteria on SDR detection")
    func engineOwnedRemoteHLSClearsOnSDRDetection() throws {
        let engine = try Self.makeEngine()
        defer { engine.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        engine.applyRemoteHLSDisplayCriteria(
            format: .sdr,
            options: LoadOptions(displayCriteriaOwner: .engine, audioOnly: false)
        )

        #expect(resetEvents == [false])
    }

    @Test("Engine-owned remote HLS does not reset display criteria on HDR detection",
          arguments: [VideoFormat.hdr10, .hdr10Plus, .dolbyVision, .hlg])
    func engineOwnedRemoteHLSSkipsResetOnHDRDetection(format: VideoFormat) throws {
        let engine = try Self.makeEngine()
        defer { engine.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        engine.applyRemoteHLSDisplayCriteria(
            format: format,
            options: LoadOptions(displayCriteriaOwner: .engine, audioOnly: false)
        )

        #expect(resetEvents.isEmpty)
    }

    @Test("Remote HLS SDR detection skips reset for audio-only and host-owned loads")
    func remoteHLSSDRDetectionSkipsAudioOnlyAndHostOwned() throws {
        let engine = try Self.makeEngine()
        defer { engine.stop() }
        var resetEvents: [Bool] = []
        engine.onDisplayCriteriaResetForTesting = { deferred in resetEvents.append(deferred) }

        engine.applyRemoteHLSDisplayCriteria(
            format: .sdr,
            options: LoadOptions(displayCriteriaOwner: .engine, audioOnly: true)
        )
        engine.applyRemoteHLSDisplayCriteria(
            format: .sdr,
            options: LoadOptions(displayCriteriaOwner: .host, audioOnly: false)
        )

        #expect(resetEvents.isEmpty)
    }
}
