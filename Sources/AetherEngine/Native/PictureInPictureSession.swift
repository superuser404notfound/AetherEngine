#if canImport(AVKit) && !os(watchOS)
import AVFoundation
import AVKit
import Combine
#if os(macOS)
import AppKit
#endif

/// One Picture in Picture window that outlives the item in it (AE#1334).
///
/// A window shows one layer, and most loads build a new one. This owns a single
/// `AVPictureInPictureController` and hands it the next layer once that layer has a picture: across
/// loads of one engine, across the native and the software route, and across engines
/// (`moveContent(to:)`). It also keeps `AetherEngine.pictureInPictureActive` up to date.
///
/// Make one per player screen, keep it for as long as the window may live, and do not build a second
/// controller on the same engine.
@MainActor
public final class PictureInPictureSession: NSObject {
    /// What happened to the window, or to the picture in it.
    public enum Event: Sendable, Equatable {
        case willStart
        case didStart
        /// The system did not open the window. Carries its message.
        case failedToStart(String)
        case willStop
        case didStop
        /// The engine let go of the picture in the open window. The window stays and waits for the next.
        case replacementStarted
        /// The window shows the new session, which plays on this route.
        case replaced(VideoRoute)
        /// No next picture is coming.
        case replacementFailed(ReplacementFailure)
    }

    /// Why an open window did not get its next picture.
    public enum ReplacementFailure: Error, Sendable, Equatable {
        /// The load ended in an error, see `AetherEngine.errorInfo`.
        case loadFailed
        /// The new session plays, but it has no picture a window can show (audio only, or a route
        /// without Picture in Picture).
        case noPicture
        /// Playback ended, the window closed, the task or the next engine's load was cancelled, or another
        /// `moveContent(to:)` took over.
        case cancelled
    }

    /// Whether the system offers Picture in Picture on this device.
    public static var isSupported: Bool { AVPictureInPictureController.isPictureInPictureSupported() }

    /// Window and replacement events, in order, on the main queue.
    public var events: AnyPublisher<Event, Never> { eventSubject.eraseToAnyPublisher() }
    /// Whether `start()` can open a window now.
    @Published public private(set) var isPossible = false
    /// True from will-start until the window is gone.
    @Published public private(set) var isActive = false
    /// The engine whose picture the window shows. Not retained.
    public private(set) weak var engine: AetherEngine?
    /// Called when the viewer returns to the app from the window. Bring the player back, then call the
    /// closure exactly once. Without a handler the system is told the player is back.
    public var onRestoreUserInterface: ((@escaping (Bool) -> Void) -> Void)?
    /// Close the window when a load on the same engine leaves it without a picture. Turn it off to try
    /// another load in the open window, and call `stop()` when giving up.
    public var closesWindowOnFailedReplacement = true
    #if os(iOS)
    /// Open the window when the viewer leaves the app, also from a player that does not fill the screen.
    /// For one that fills the width iOS opens it either way (iPhone, iOS 27).
    public var canStartAutomaticallyFromInline = false {
        didSet { controller?.canStartPictureInPictureAutomaticallyFromInline = canStartAutomaticallyFromInline }
    }
    #endif

    @MainActor
    enum Content {
        case native(AVPlayerLayer)
        case software(SoftwarePiPSource)

        var layer: CALayer {
            switch self {
            case .native(let layer): return layer
            case .software(let source): return source.layer
            }
        }
    }

    /// What the open window should do with the engine's current session.
    enum Step: Equatable {
        case wait
        case show
        case fail(ReplacementFailure)
    }

    @MainActor private final class Move {
        weak var target: AetherEngine?
        /// The load or stop the target was at when the move began.
        let generation: UInt64
        let continuation: CheckedContinuation<Void, any Error>
        var subscription: AnyCancellable?
        init(target: AetherEngine, continuation: CheckedContinuation<Void, any Error>) {
            self.target = target
            generation = target.loadGeneration
            self.continuation = continuation
        }
    }

    private let eventSubject = PassthroughSubject<Event, Never>()
    private var controller: AVPictureInPictureController?
    private(set) var content: Content?
    private var possibleObservation: NSKeyValueObservation?
    private var engineSubscription: AnyCancellable?
    private(set) var isReplacing = false
    private var move: Move?
    #if os(macOS)
    private var windowsBeforeStart = NSHashTable<NSWindow>.weakObjects()
    #endif

    public init(engine: AetherEngine) {
        super.init()
        follow(engine)
    }

    /// Open the window. The outcome arrives in `events`.
    public func start() {
        #if os(macOS)
        // The engine tells the PiP window from the app's own by what was there before it.
        windowsBeforeStart = .weakObjects()
        (NSApp?.windows ?? []).forEach(windowsBeforeStart.add)
        if case .software(let source)? = content { source.windowsBeforeController = windowsBeforeStart }
        #endif
        guard let controller else { return send(.failedToStart("There is no picture to show yet.")) }
        controller.startPictureInPicture()
    }

    /// Close the window.
    public func stop() {
        controller?.stopPictureInPicture()
        // iOS ignores the call while the app is in the background and leaves a dead window up. Without
        // content it closes (iPhone, iOS 27). In the foreground that would cut the way back short.
        if isActive, engine?.appIsInBackground ?? true { mount(nil) }
    }

    /// Hand the window to another engine, for a host that runs one engine per item.
    ///
    /// Call it after starting the load on `next`. The window keeps the current engine's picture until
    /// `next` has its own, then this returns, and the old engine can be stopped. Without an open window
    /// it returns at once. When it throws, the session still follows the old engine and the window
    /// still shows it.
    public func moveContent(to next: AetherEngine) async throws {
        finishMove(with: .failure(ReplacementFailure.cancelled))
        guard next !== engine else { return }
        guard isActive else { return follow(next) }
        // Without the flag a load in the background counts as having no window and drops its video.
        next.pictureInPictureActive = true
        send(.replacementStarted)
        let id = UUID()
        moveID = id
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let move = Move(target: next, continuation: continuation)
                self.move = move
                if Task.isCancelled { return finishMove(with: .failure(ReplacementFailure.cancelled)) }
                move.subscription = changes(of: next).sink { [weak self] in self?.settleMove() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.moveID == id else { return }
                self.finishMove(with: .failure(ReplacementFailure.cancelled))
            }
        }
    }
    private var moveID: UUID?

    // MARK: - Engine side

    /// The engine tears its session down. `final` means playback is over, otherwise a load follows.
    func engineReleasesContent(final: Bool) {
        guard isActive else { return }
        if final {
            if isReplacing {
                isReplacing = false
                send(.replacementFailed(.cancelled))
            }
            stop()
        } else if !isReplacing {
            isReplacing = true
            send(.replacementStarted)
        }
    }

    /// The first frame is the honest signal on the software route. The native route has none in a
    /// window: `AVPlayerLayer.isReadyForDisplay` turns false when the window opens and stays there
    /// (iPhone, iOS 27), so the item's readiness stands in.
    static func step(state: PlaybackState, route: VideoRoute, hasNative: Bool, hasSoftware: Bool,
                     isSessionReady: Bool, hasFirstFrame: Bool) -> Step {
        if case .error = state { return .fail(.loadFailed) }
        if hasNative { return isSessionReady && route != .none ? .show : .wait }
        if hasSoftware { return hasFirstFrame ? .show : .wait }
        if state == .playing || state == .paused, route != .none { return .fail(.noPicture) }
        return .wait
    }

    private static func step(for engine: AetherEngine) -> (Step, Content?) {
        let next = content(of: engine)
        var native = false, software = false
        switch next {
        case .native: native = true
        case .software: software = true
        case nil: break
        }
        return (step(state: engine.state, route: engine.videoRoute, hasNative: native, hasSoftware: software,
                     isSessionReady: engine.isSessionReady, hasFirstFrame: engine.hasFirstFrameReadyForDisplay), next)
    }

    private static func content(of engine: AetherEngine) -> Content? {
        if let layer = engine.nativePlayerLayer { return .native(layer) }
        #if os(tvOS)
        // AVKit takes a sample-buffer source here and shows nothing (FB9751461).
        return nil
        #else
        return engine.softwarePiPSource.map(Content.software)
        #endif
    }

    // MARK: - Following an engine

    private func changes(of engine: AetherEngine) -> AnyPublisher<Void, Never> {
        // `@Published` fires before the value is stored, so the read happens one main turn later.
        Publishers.MergeMany(
            engine.$state.map { _ in () }.eraseToAnyPublisher(),
            engine.$videoRoute.map { _ in () }.eraseToAnyPublisher(),
            engine.$currentAVPlayer.map { _ in () }.eraseToAnyPublisher(),
            engine.$softwarePiPSource.map { _ in () }.eraseToAnyPublisher(),
            engine.$isSessionReady.map { _ in () }.eraseToAnyPublisher(),
            engine.$hasFirstFrameReadyForDisplay.map { _ in () }.eraseToAnyPublisher())
            .receive(on: DispatchQueue.main)
            .eraseToAnyPublisher()
    }

    private func follow(_ next: AetherEngine) {
        if let engine, engine !== next, engine.pictureInPictureSession === self {
            engine.pictureInPictureSession = nil
            engine.openPictureInPictureSession = nil
            engine.pictureInPictureActive = false
        }
        if isActive { next.openPictureInPictureSession = self }
        engine = next
        next.pictureInPictureSession = self
        engineSubscription = changes(of: next).sink { [weak self] in self?.settle() }
        settle()
    }

    private func settle() {
        guard let engine else { return }
        let (step, next) = Self.step(for: engine)
        guard isActive else {
            if next?.layer !== content?.layer { mount(next) }
            return
        }
        guard isReplacing else { return }
        switch step {
        case .wait:
            break
        case .show:
            isReplacing = false
            if next?.layer !== content?.layer { mount(next) }
            engine.releasePictureInPictureOutgoingHost()
            engine.updatePictureInPictureSubtitleRendering(itemReplaced: true)
            send(.replaced(engine.videoRoute))
        case .fail(let failure):
            isReplacing = false
            send(.replacementFailed(failure))
            if closesWindowOnFailedReplacement { stop() }
        }
    }

    private func settleMove() {
        guard let move else { return }
        guard let target = move.target else {
            return finishMove(with: .failure(ReplacementFailure.cancelled))
        }
        // Idle before its load is one thing, idle after it was stopped or cancelled another.
        if target.state == .idle, target.loadGeneration != move.generation {
            return finishMove(with: .failure(ReplacementFailure.cancelled))
        }
        let (step, next) = Self.step(for: target)
        switch step {
        case .wait:
            break
        case .show:
            isReplacing = false
            if next?.layer !== content?.layer { mount(next) }
            follow(target)
            send(.replaced(target.videoRoute))
            finishMove(with: .success(()))
        case .fail(let failure):
            finishMove(with: .failure(failure))
        }
    }

    private func finishMove(with result: Result<Void, any Error>) {
        guard let move else { return }
        self.move = nil
        moveID = nil
        move.subscription = nil
        if case .failure(let error) = result {
            move.target?.pictureInPictureActive = false
            send(.replacementFailed(error as? ReplacementFailure ?? .cancelled))
        }
        move.continuation.resume(with: result)
    }

    private func mount(_ next: Content?) {
        content = next
        let source: AVPictureInPictureController.ContentSource?
        switch next {
        case .native(let layer):
            source = .init(playerLayer: layer)
        case .software(let software):
            source = .init(sampleBufferDisplayLayer: software.layer, playbackDelegate: software.playbackDelegate)
            #if os(macOS)
            software.followWindow(knownBefore: windowsBeforeStart)
            #endif
        case nil:
            source = nil
        }
        EngineLog.emit("[PiPSession] content=\(next.map { "\(type(of: $0.layer))" } ?? "none") window=\(isActive ? "open" : "closed")",
                       category: .engine)
        if let controller {
            controller.contentSource = source
        } else if let source {
            makeController(source)
        }
        if case .software(let software)? = next, let controller { software.invalidatesPlaybackState(of: controller) }
    }

    private func makeController(_ source: AVPictureInPictureController.ContentSource) {
        guard Self.isSupported else { return }
        let made = AVPictureInPictureController(contentSource: source)
        made.delegate = self
        #if os(iOS)
        made.canStartPictureInPictureAutomaticallyFromInline = canStartAutomaticallyFromInline
        #endif
        controller = made
        possibleObservation = made.observe(\.isPictureInPicturePossible, options: [.initial]) { [weak self] _, _ in
            Task { @MainActor in
                guard let self, let controller = self.controller else { return }
                let possible = controller.isPictureInPicturePossible
                if self.isPossible != possible { self.isPossible = possible }
            }
        }
    }

    /// One main turn later, in order: some of these start inside the engine's teardown, where a host that
    /// answers with a `load()` or `stop()` would cut into it.
    private func send(_ event: Event) {
        DispatchQueue.main.async { [eventSubject] in eventSubject.send(event) }
    }

    private func windowClosed() {
        guard isActive else { return }
        isActive = false
        if isReplacing, move == nil {
            var failure = ReplacementFailure.cancelled
            if let engine, case .fail(let reason) = Self.step(for: engine).0 { failure = reason }
            send(.replacementFailed(failure))
        }
        isReplacing = false
        engine?.pictureInPictureActive = false
        engine?.openPictureInPictureSession = nil
        if let move, let target = move.target {
            // Nothing left to keep open: the host still wants the session on the next engine.
            target.pictureInPictureActive = false
            follow(target)
            finishMove(with: .success(()))
        } else {
            settle()
        }
    }
}

// @preconcurrency: AVKit delivers these on the main thread, and the flag has to be up before
// will-start returns.
extension PictureInPictureSession: @preconcurrency AVPictureInPictureControllerDelegate {
    public func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
        isActive = true
        engine?.openPictureInPictureSession = self
        engine?.pictureInPictureActive = true
        send(.willStart)
        // Opened in the middle of a load, whose teardown ran before there was a window to tell.
        if engine?.state == .loading, !isReplacing {
            isReplacing = true
            send(.replacementStarted)
        }
    }

    public func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
        send(.didStart)
    }

    public func pictureInPictureController(_ controller: AVPictureInPictureController,
                                           failedToStartPictureInPictureWithError error: Error) {
        windowClosed()
        send(.failedToStart(error.localizedDescription))
    }

    public func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
        #if os(macOS)
        // Cleared any later, the layout change crashes PIPAgent (AE#1201).
        engine?.pictureInPictureActive = false
        move?.target?.pictureInPictureActive = false
        #endif
        send(.willStop)
    }

    public func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
        windowClosed()
        send(.didStop)
    }

    public func pictureInPictureController(
        _ controller: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        guard let onRestoreUserInterface else { return completionHandler(true) }
        onRestoreUserInterface(completionHandler)
    }
}
#endif
