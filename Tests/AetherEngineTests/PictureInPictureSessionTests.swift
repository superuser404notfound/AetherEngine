#if canImport(AVKit) && !os(watchOS)
import AVFoundation
import AVKit
import Combine
import Testing
@testable import AetherEngine

/// AVKit opens no window in a test process, so the delegate calls stand in for it.
@Suite("One Picture in Picture window across items (AE#1334)", .timeLimit(.minutes(3)))
@MainActor
struct PictureInPictureSessionTests {
    private typealias Session = PictureInPictureSession

    /// A controller only for the delegate signatures.
    private let controller = AVPictureInPictureController(playerLayer: AVPlayerLayer())

    @MainActor private final class Recorder {
        var events: [PictureInPictureSession.Event] = []
        var subscription: AnyCancellable?
        init(_ session: PictureInPictureSession) {
            subscription = session.events.sink { [weak self] in self?.events.append($0) }
        }
    }

    private func give(_ engine: AetherEngine, picture: Bool) {
        engine.softwarePiPSource = SoftwarePiPSource(layer: AVSampleBufferDisplayLayer(), isLive: false, engine: engine)
        engine.hasFirstFrameReadyForDisplay = picture
    }

    @Test("a native session shows on readiness, a software one on its first frame")
    func readinessPerRoute() {
        func step(_ state: PlaybackState, _ route: VideoRoute, native: Bool = false, software: Bool = false,
                  ready: Bool = false, frame: Bool = false) -> Session.Step {
            Session.step(state: state, route: route, hasNative: native, hasSoftware: software,
                         isSessionReady: ready, hasFirstFrame: frame)
        }
        // No first frame is ever reported for a player layer in a window.
        #expect(step(.playing, .loopback, native: true, ready: true) == .show)
        #expect(step(.loading, .loopback, native: true) == .wait)
        #expect(step(.loading, .none, native: true, ready: true) == .wait)
        #expect(step(.playing, .software, software: true, ready: true) == .wait)
        #expect(step(.loading, .software, software: true, frame: true) == .show)
        #expect(step(.loading, .none) == .wait)
        #expect(step(.idle, .none) == .wait)
        #expect(step(.playing, .audio, ready: true) == .fail(.noPicture))
        #expect(step(.error("x"), .none, native: true, ready: true) == .fail(.loadFailed))
    }

    #if !os(tvOS)
    @Test("a load in an open window waits for the next picture, then reports it")
    func loadReplacesPicture() async throws {
        let controller = try #require(controller)
        let engine = try AetherEngine()
        give(engine, picture: true)
        let session = Session(engine: engine)
        let recorder = Recorder(session)
        session.pictureInPictureControllerWillStartPictureInPicture(controller)
        #expect(engine.pictureInPictureActive)

        engine.stopInternal()
        #expect(session.isReplacing)
        #expect(engine.pictureInPictureActive)
        engine.state = .loading
        give(engine, picture: false)
        await mainTurns()
        #expect(recorder.events == [.willStart, .replacementStarted])

        engine.playbackBackend = .software
        engine.hasFirstFrameReadyForDisplay = true
        try await waitFor { recorder.events.last == .replaced(.software) }
        #expect(!session.isReplacing)
    }

    @Test("a window that opens in the middle of a load gets the next picture")
    func opensDuringLoad() async throws {
        let controller = try #require(controller)
        let engine = try AetherEngine()
        give(engine, picture: true)
        let session = Session(engine: engine)
        let recorder = Recorder(session)
        engine.stopInternal()
        engine.state = .loading
        session.pictureInPictureControllerWillStartPictureInPicture(controller)
        give(engine, picture: true)
        try await waitFor { recorder.events.count == 3 }
        #expect(recorder.events.prefix(2) == [.willStart, .replacementStarted])
        #expect(session.content?.layer === engine.softwarePiPSource?.layer)
    }

    @Test("a session the host lets go of still hears its window close")
    func releasedWithOpenWindow() throws {
        let controller = try #require(controller)
        let engine = try AetherEngine()
        weak var released: PictureInPictureSession?
        do {
            let session = Session(engine: engine)
            session.pictureInPictureControllerWillStartPictureInPicture(controller)
            released = session
        }
        #expect(engine.pictureInPictureActive)
        try #require(released).pictureInPictureControllerDidStopPictureInPicture(controller)
        #expect(!engine.pictureInPictureActive)
        #expect(engine.openPictureInPictureSession == nil)
    }

    @Test("a failed load reports it, a final stop cancels, a closed window clears the flag")
    func failures() async throws {
        let controller = try #require(controller)
        let engine = try AetherEngine()
        give(engine, picture: true)
        let session = Session(engine: engine)
        let recorder = Recorder(session)
        session.pictureInPictureControllerWillStartPictureInPicture(controller)
        engine.stopInternal()
        engine.state = .error("gone")
        try await waitFor { recorder.events.last == .replacementFailed(.loadFailed) }

        engine.stopInternal()
        engine.stopInternal(finalTeardown: true)
        await mainTurns()
        #expect(recorder.events.suffix(2) == [.replacementStarted, .replacementFailed(.cancelled)])

        session.pictureInPictureControllerDidStopPictureInPicture(controller)
        #expect(!session.isActive)
        #expect(!engine.pictureInPictureActive)
    }

    @Test("closing in the background takes the content away, and the closed window gets it back")
    func stopInBackground() async throws {
        let controller = try #require(controller)
        let engine = try AetherEngine()
        give(engine, picture: true)
        let session = Session(engine: engine)
        session.pictureInPictureControllerWillStartPictureInPicture(controller)
        session.stop()
        #expect(session.content != nil)
        engine.isBackgrounded = true
        session.stop()
        #expect(session.content == nil)
        await mainTurns()
        #expect(session.content == nil)
        session.pictureInPictureControllerDidStopPictureInPicture(controller)
        #expect(session.content?.layer === engine.softwarePiPSource?.layer)
    }

    @Test("moving to another engine waits for its picture and hands the flag over")
    func moveBetweenEngines() async throws {
        let controller = try #require(controller)
        let old = try AetherEngine(), next = try AetherEngine()
        give(old, picture: true)
        let session = Session(engine: old)
        session.pictureInPictureControllerWillStartPictureInPicture(controller)

        next.state = .loading
        let move = Task { try await session.moveContent(to: next) }
        try await waitFor { next.pictureInPictureActive }
        await mainTurns()
        #expect(session.engine === old)
        #expect(old.pictureInPictureActive)

        give(next, picture: true)
        try await move.value
        #expect(session.engine === next)
        #expect(!old.pictureInPictureActive)
        #expect(next.pictureInPictureActive)
        // The old engine no longer reaches the window.
        old.stopInternal(finalTeardown: true)
        #expect(!session.isReplacing)
    }

    @Test("a failed or cancelled move leaves the window on the old engine")
    func moveFails() async throws {
        let controller = try #require(controller)
        let old = try AetherEngine(), next = try AetherEngine()
        give(old, picture: true)
        let session = Session(engine: old)
        session.pictureInPictureControllerWillStartPictureInPicture(controller)

        next.state = .loading
        let failing = Task { try await session.moveContent(to: next) }
        try await waitFor { next.pictureInPictureActive }
        next.state = .error("gone")
        await #expect(throws: Session.ReplacementFailure.loadFailed) { try await failing.value }
        #expect(session.engine === old)
        #expect(!next.pictureInPictureActive)

        next.state = .loading
        let cancelled = Task { try await session.moveContent(to: next) }
        try await waitFor { next.pictureInPictureActive }
        cancelled.cancel()
        await #expect(throws: Session.ReplacementFailure.cancelled) { try await cancelled.value }
        #expect(session.engine === old)
        #expect(old.pictureInPictureActive)
    }

    @Test("a window that closes during a move ends the wait on the next engine")
    func windowClosesDuringMove() async throws {
        let controller = try #require(controller)
        let old = try AetherEngine(), next = try AetherEngine()
        give(old, picture: true)
        let session = Session(engine: old)
        session.pictureInPictureControllerWillStartPictureInPicture(controller)
        next.state = .loading
        let move = Task { try await session.moveContent(to: next) }
        try await waitFor { next.pictureInPictureActive }
        session.pictureInPictureControllerDidStopPictureInPicture(controller)
        try await move.value
        #expect(session.engine === next)
        #expect(!next.pictureInPictureActive)
    }

    @Test("without a window a move takes the next engine at once")
    func moveWithoutWindow() async throws {
        let old = try AetherEngine(), next = try AetherEngine()
        let session = Session(engine: old)
        try await session.moveContent(to: next)
        #expect(session.engine === next)
        #expect(!next.pictureInPictureActive)
    }

    @Test("the native picture stays for an open window until the software session has one")
    func outgoingNativeHostIsKept() async throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        host.avPlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        #expect(!engine.keepForPictureInPicture(host))

        engine.pictureInPictureActive = true
        #expect(engine.keepForPictureInPicture(host))
        #expect(host.avPlayer.isMuted)
        // A second one never reached the window.
        let second = NativeAVPlayerHost()
        second.avPlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        #expect(!engine.keepForPictureInPicture(second))
        engine.hasFirstFrameReadyForDisplay = true
        try await waitFor { engine.pictureInPictureOutgoingHost == nil }
        #expect(host.avPlayer.currentItem == nil)

        host.avPlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        #expect(engine.keepForPictureInPicture(host))
        engine.pictureInPictureActive = false
        #expect(engine.pictureInPictureOutgoingHost == nil)

        // The host's own controller: a failed load closes the window as before.
        host.avPlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        engine.pictureInPictureActive = true
        #expect(engine.keepForPictureInPicture(host))
        engine.state = .error("gone")
        try await waitFor { engine.pictureInPictureOutgoingHost == nil }

        host.avPlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        #expect(engine.keepForPictureInPicture(host))
        engine.stopInternal(finalTeardown: true)
        #expect(engine.pictureInPictureOutgoingHost == nil)
    }

    @Test("a second load before the first one mounted still finds the item in the window")
    func secondLoadKeepsItem() throws {
        let engine = try AetherEngine()
        let host = NativeAVPlayerHost()
        host.avPlayer.replaceCurrentItem(with: AVPlayerItem(url: URL(fileURLWithPath: "/dev/null")))
        engine.nativeHost = host
        engine.pictureInPictureActive = true
        engine.playbackBackend = .native
        engine.stopInternal(keepNativeHost: true, keepCurrentItem: true)
        #expect(engine.playbackBackend == .none)
        #expect(engine.pictureInPictureHoldsNativeItem)

        engine.pendingInPlaceItemHandover = false
        engine.endCancelledGeneration(engine.loadGeneration)
        #expect(host.avPlayer.currentItem != nil)
        engine.pictureInPictureActive = false
        #expect(!engine.pictureInPictureHoldsNativeItem)
    }

    @Test("a stopped or cancelled next engine ends the move")
    func nextEngineGoesIdle() async throws {
        let controller = try #require(controller)
        let old = try AetherEngine(), next = try AetherEngine()
        give(old, picture: true)
        let session = Session(engine: old)
        session.pictureInPictureControllerWillStartPictureInPicture(controller)
        // Idle because the load has not started yet is no reason to give up.
        let move = Task { try await session.moveContent(to: next) }
        try await waitFor { next.pictureInPictureActive }
        await mainTurns()
        #expect(next.pictureInPictureActive)
        next.stop()
        await #expect(throws: Session.ReplacementFailure.cancelled) { try await move.value }
        #expect(session.engine === old)
        #expect(!next.pictureInPictureActive)
    }
    #endif

    /// Let queued main-actor reads run.
    private func mainTurns() async {
        for _ in 0..<5 { await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } } }
    }
}
#endif
