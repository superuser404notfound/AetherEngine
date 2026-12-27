import AVFoundation
import Combine
import Foundation
import ImageIO
import MediaPlayer
import Testing
import UniformTypeIdentifiers
@testable import AetherEngine

/// AE#1483, #1486, #1488: state a host used to mirror or wrap itself.
@MainActor
@Suite("State the engine publishes for a host", .timeLimit(.minutes(3)))
struct HostStateSurfaceTests {

    @Test("playbackRate follows the speed, its clamp, the path and stop, and not a pause")
    func playbackRate() throws {
        let engine = try AetherEngine()
        var seen: [Float] = []
        let subscription = engine.$playbackRate.sink { seen.append($0) }
        defer { subscription.cancel() }
        engine.audioAVPlayerActive = true
        #expect(engine.maxSupportedRate == 3)
        engine.setRate(5)
        engine.setRate(0)
        #expect(engine.playbackRate == 3)
        engine.audioAVPlayerActive = false
        #expect(engine.maxSupportedRate == 2)
        #expect(engine.playbackRate == 2)
        engine.stop()
        #expect(engine.playbackRate == 1)
        #expect(seen == [1, 3, 2, 1])
    }

    @Test("the restore flag is published, and only a real change is")
    func restoreFlagIsPublished() throws {
        let engine = try AetherEngine()
        var seen: [Bool] = []
        let subscription = engine.$needsForegroundVideoRestore.sink { seen.append($0) }
        defer { subscription.cancel() }
        engine.captureBackgroundTeardownSelection()
        engine.captureBackgroundTeardownSelection()
        _ = engine.consumeReloadSelection()
        #expect(seen == [false, true, false])
    }

    @Test("a released session is rebuilt only for a host that asked, where it can be and may stay")
    func restoreRule() {
        func restores(_ automatic: Bool = true, owed: Bool = true, reopenable: Bool = true,
                      background: Bool = false, kept: Bool = true) -> Bool {
            AetherEngine.restoresForegroundVideo(automatic: automatic, owed: owed, reopenable: reopenable,
                                                 inBackground: background, keptInBackground: kept)
        }
        #expect(restores())
        #expect(!restores(false))
        #expect(!restores(owed: false))
        #expect(!restores(reopenable: false))
        #expect(restores(background: true))
        #expect(!restores(background: true, kept: false))
    }

    @Test("play, seek and the return to the foreground rebuild a released session", arguments: [0, 1, 2])
    func restoresOnTransport(trigger: Int) async throws {
        let movie = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: movie) }
        let engine = try AetherEngine()
        engine.automaticallyRestoresForegroundVideo = true
        var options = LoadOptions()
        options.autoplay = false
        try await engine.load(url: movie, options: options)
        engine.captureBackgroundTeardownSelection()
        engine.stopInternal(resetDisplayCriteria: false, keepNativeHost: true, keepCustomReader: true)
        engine.state = .paused
        #expect(engine.needsForegroundVideoRestore)

        switch trigger {
        case 0: engine.play()
        case 1: await engine.seek(to: 2)
        default: engine.startForegroundVideoRestore(playing: false)
        }
        await engine.foregroundRestoreTask?.value
        #expect(!engine.needsForegroundVideoRestore)
        #expect(engine.playbackBackend != .none)
        #expect(engine.loadedOptions.autoplay == (trigger == 0))
        engine.stop()
    }

    @Test("a pause right after the play that started the restore holds")
    func pauseRightAfterPlay() async throws {
        let movie = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: movie) }
        let engine = try AetherEngine()
        engine.automaticallyRestoresForegroundVideo = true
        try await engine.load(url: movie, options: LoadOptions())
        engine.captureBackgroundTeardownSelection()
        engine.stopInternal(resetDisplayCriteria: false, keepNativeHost: true, keepCustomReader: true)
        engine.state = .paused
        engine.play()
        engine.pause()
        await engine.foregroundRestoreTask?.value
        #expect(!engine.needsForegroundVideoRestore)
        #expect(!engine.loadedOptions.autoplay)
        engine.stop()
    }

    @Test("of two seeks during the restore the newer one wins")
    func newestSeekWins() async throws {
        let movie = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: movie) }
        let engine = try await releasedEngine(movie)
        defer { engine.stop() }
        let first = Task { @MainActor in await engine.seek(to: 1) }
        while engine.needsForegroundVideoRestore { await Task.yield() }
        await engine.seek(to: 3)
        await first.value
        #expect(engine.foregroundRestoreSeekCount == 2)
        for _ in 0..<200 where abs(engine.currentTime - 3) > 0.3 { try await Task.sleep(for: .milliseconds(25)) }
        #expect(abs(engine.currentTime - 3) <= 0.3)
    }

    @Test("a seek that waited for the restore does not land in the next item")
    func seekDoesNotReachTheNextItem() async throws {
        let movie = try await ItemSwapStillTests.fixtureURL()
        defer { try? FileManager.default.removeItem(at: movie) }
        let engine = try await releasedEngine(movie)
        defer { engine.stop() }
        let seek = Task { @MainActor in await engine.seek(to: 3) }
        while engine.needsForegroundVideoRestore { await Task.yield() }
        var options = LoadOptions()
        options.autoplay = false
        try await engine.load(url: movie, options: options)
        await seek.value
        try await Task.sleep(for: .milliseconds(300))
        #expect(engine.currentTime < 1)
    }

    private func releasedEngine(_ movie: URL) async throws -> AetherEngine {
        let engine = try AetherEngine()
        engine.automaticallyRestoresForegroundVideo = true
        var options = LoadOptions()
        options.autoplay = false
        try await engine.load(url: movie, options: options)
        engine.captureBackgroundTeardownSelection()
        engine.stopInternal(resetDisplayCriteria: false, keepNativeHost: true, keepCustomReader: true)
        engine.state = .paused
        return engine
    }

    @Test("a sink may set the speed in answer to a new limit")
    func setRateFromASink() throws {
        let engine = try AetherEngine()
        let subscription = engine.$maxSupportedRate.sink { [unowned engine] in engine.setRate($0) }
        defer { subscription.cancel() }
        engine.audioAVPlayerActive = true
        #expect(engine.maxSupportedRate == 3)
        #expect(engine.playbackRate == 3)
        engine.audioAVPlayerActive = false
        #expect(engine.playbackRate == 2)
    }

    @Test("a rebuild does not show the lower speed limit in between")
    func rateHoldsAcrossRebuild() throws {
        let engine = try AetherEngine()
        engine.audioAVPlayerActive = true
        engine.setRate(3)
        engine.sessionPreservingReloadInFlight = true
        engine.audioAVPlayerActive = false
        #expect(engine.playbackRate == 3)
        #expect(engine.currentRateCap == 2)
        engine.sessionPreservingReloadInFlight = false
        #expect(engine.playbackRate == 2)
        #expect(engine.maxSupportedRate == 2)
    }

    @Test("title and album are staged at once, the cover follows, and stop drops a cover on its way")
    func nowPlayingMetadata() async throws {
        let engine = try AetherEngine()
        engine.setNowPlayingMetadata(MediaMetadata(title: "Film", artist: nil, album: "Series", artworkData: try png()))
        #expect(engine.pendingVideoNowPlayingInfo[MPMediaItemPropertyTitle] as? String == "Film")
        #expect(engine.pendingAudioNowPlayingInfo[MPMediaItemPropertyAlbumTitle] as? String == "Series")
        #expect(engine.pendingVideoNowPlayingInfo[MPMediaItemPropertyArtwork] == nil)
        await engine.nowPlayingMetadataTask?.value
        let artwork = engine.pendingVideoNowPlayingInfo[MPMediaItemPropertyArtwork] as? MPMediaItemArtwork
        #expect(artwork?.bounds.size == CGSize(width: 4, height: 4))
        #expect(engine.pendingVideoNowPlayingInfo[MPMediaItemPropertyTitle] as? String == "Film")

        engine.setNowPlayingMetadata(MediaMetadata(title: "Next", artist: nil, album: nil, artworkData: try png()))
        let late = engine.nowPlayingMetadataTask
        engine.setNowPlayingInfo([MPMediaItemPropertyTitle: "Own"])
        await late?.value
        #expect(engine.pendingVideoNowPlayingInfo.count == 1)

        engine.setNowPlayingMetadata(MediaMetadata(title: "Bad", artist: nil, album: nil, artworkData: Data([1, 2, 3])))
        await engine.nowPlayingMetadataTask?.value
        #expect(engine.pendingVideoNowPlayingInfo[MPMediaItemPropertyArtwork] == nil)
        engine.setNowPlayingMetadata(nil)
        #expect(engine.pendingVideoNowPlayingInfo.isEmpty)
    }

    private func png() throws -> Data {
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let image = try #require(context.makeImage())
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(target, image, nil)
        #expect(CGImageDestinationFinalize(target))
        return data as Data
    }
}
