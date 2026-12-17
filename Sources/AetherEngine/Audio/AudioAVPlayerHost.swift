import Foundation
import AVFoundation
import Combine
import MediaPlayer

/// Native audio-only host: source URL straight to an AVPlayer (no HLS/loopback/display layer) for codecs AVPlayer
/// decodes natively (AAC, MP3, ALAC, FLAC, AC-3). Others use AudioPlaybackHost (FFmpeg). Mirrors AudioPlaybackHost's
/// published surface so the engine wires both paths the same way.
@MainActor
final class AudioAVPlayerHost {

    // MARK: - Published state (mirrors AudioPlaybackHost surface)

    @Published private(set) var isReady: Bool = false
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var duration: Double = 0
    @Published private(set) var rate: Float = 0
    /// Mirrors avPlayer.timeControlStatus so the engine reconciles transport when the system (Control Center,
    /// Siri Remote, AirPods) plays/pauses the AVPlayer directly. Without it `state` goes stale and the play/pause
    /// toggle is swallowed (looks like "only pause works").
    @Published private(set) var timeControlStatus: AVPlayer.TimeControlStatus = .paused
    /// The item has played and is now starved: AVPlayer is `waitingToPlayAtSpecifiedRate`, or it posted
    /// `AVPlayerItemPlaybackStalled` and has not resumed since. The engine folds this into `isBuffering`,
    /// so `playbackPhase` reads `.rebuffering` on this path too (the architecture docs promised that; the flag
    /// never existed). Startup spin-up before the first `.playing` is not a rebuffer, and a paused player
    /// is never one. See `rebufferingFlag(hasStartedPlaying:status:waitingReason:stalledSinceLastPlaying:)`.
    @Published private(set) var isRebuffering: Bool = false
    /// #376: carries the classification with the message, so the engine can publish both.
    @Published private(set) var failure: PlaybackErrorInfo?
    @Published private(set) var didReachEnd: Bool = false
    /// AE#1288: bumped when the player moved on to the queued item, which is the current one from then on.
    @Published private(set) var crossedIntoNext: Int = 0
    /// AE#1288: the queued item failed before it played. The host drops it, so the current item's end
    /// is a real end again.
    var onQueuedItemFailed: (() -> Void)?

    // MARK: - Output

    /// Created once, reused across item swaps for the host's lifetime. A queue player, so a preloaded
    /// item can follow the current one without a gap (AE#1288).
    let avPlayer = AVQueuePlayer()

    #if os(iOS) || os(tvOS) || os(visionOS)
    /// Now-Playing session bound to THIS player. The SHARED MPRemoteCommandCenter / MPNowPlayingInfoCenter aren't
    /// reliably bound to a bare AVPlayer: on background pause (rate 0) the app is dropped as active Now-Playing app
    /// and the shared center stops receiving ANY command (play button never returns). Binding a session keeps
    /// ownership across pause. WWDC22 guidance is "don't use MPNowPlayingSession on tvOS WHEN USING AVKit" (AVKit
    /// owns its own); for a bare AVPlayer with custom UI, owning the session explicitly is sanctioned. Mixing in the
    /// shared singletons is what produces the half-working state.
    let nowPlayingSession: MPNowPlayingSession
    #endif
    /// Sodalite#175: false for a `.secondary` engine, which never claims Now Playing. Set per load, the
    /// host outlives a role change.
    var ownsNowPlaying: Bool

    // MARK: - Private state

    private var playerItem: AVPlayerItem?
    /// AE#1288: the item queued after `playerItem`, with what becomes the host's state once it plays.
    private struct QueuedItem {
        let item: AVPlayerItem
        let normalizationGainDB: Double?
        let normalizationTap: NormalizationTap?
        let normalizationRefusal: String?
        let nowPlayingInfo: [String: Any]?
        let externalMetadata: [AVMetadataItem]?
    }
    private var queued: QueuedItem?
    /// Bumped by every enqueue, removal, `load` and `stop`, so an enqueue that awaited its tap can tell
    /// that the queue moved on without it.
    private var queueToken: UInt64 = 0
    private var queuedStatusObservation: NSKeyValueObservation?
    private var currentItemObservation: NSKeyValueObservation?
    /// The current item played to its end. Kept apart from `didReachEnd`, which is published only when
    /// nothing follows it.
    private var currentItemReachedEnd = false
    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var waitingReasonObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var errorLogObserver: NSObjectProtocol?
    private var itemDiagnostics: AVPlayerItemDiagnostics?
    private let diagnosticPool: ItemDiagnosticReadPool
    private let diagnosticRead: AVPlayerItemDiagnostics.Read

    /// Rebuffer inputs for the current item; reset per `load()` / `stop()`. `hasStartedPlaying` latches
    /// on the first `.playing` so the pre-roll wait of a fresh item never reads as a stall;
    /// `stalledSinceLastPlaying` latches on `AVPlayerItemPlaybackStalled` and clears on the next `.playing`,
    /// covering the notification arriving ahead of the status change (or a player configured not to wait).
    private var hasStartedPlaying = false
    private var stalledSinceLastPlaying = false
    /// Mirrors avPlayer.reasonForWaitingToPlay for the rebuffer fold (Sodalite#168).
    private var waitingReason: AVPlayer.WaitingReason?

    private var lastRate: Float = 1.0
    /// Whether the engine last asked this host to play. AVPlayer's own rate drops to 0 at an end, so it
    /// cannot say whether an item moved on to after that end should play.
    private var transportIntentPlaying = false

    // MARK: - Normalization (Sodalite#242)

    /// The track's loudness correction in dB, nil for none. Set before `load`; change it on a running
    /// item with `setNormalizationGain(_:)`.
    var normalizationGainDB: Double?
    /// The tap carrying the gain on the current item, nil when none is installed.
    private var normalizationTap: NormalizationTap?
    /// Why the tap could not be installed, for the report; nil when it is (or nothing was asked).
    private var normalizationTapRefusal: String?
    /// The part of the gain `avPlayer.volume` carries when there is no tap: a cut, never a lift.
    private var volumeFallbackFactor: Float = 1
    /// The host's volume as the engine set it, before the fallback factor.
    private var hostVolume: Float = 1
    /// Bumped by every `load` and `stop`, so a load that awaited the asset's tracks can tell a newer
    /// one replaced it and must not put its item back on the shared player.
    private var loadToken: UInt64 = 0

    /// Start-position seconds stashed at load(); performed once readyToPlay, then cleared.
    private var pendingSeek: Double?

    /// Now-playing externalMetadata. externalMetadata feeds AVKit's on-screen info pane; on a bare AVPlayer (no
    /// AVPlayerViewController) it does NOT surface in system Now-Playing. The Now-Playing channel is `nowPlayingInfo`.
    private var pendingExternalMetadata: [AVMetadataItem] = []

    /// Per-item Now-Playing dictionary (MPMediaItemProperty keys + the host's force-decoded, @Sendable-wrapped
    /// MPMediaItemArtwork) that the auto-publishing MPNowPlayingSession reads from AVPlayerItem.nowPlayingInfo.
    /// Stashed so a back-to-back item swap (replaceCurrentItem) replays it onto the new item.
    #if os(iOS) || os(tvOS) || os(visionOS)
    private var pendingNowPlayingInfo: [String: Any] = [:]
    #endif

    // MARK: - Init

    init(ownsNowPlaying: Bool = true,
         diagnosticPool: ItemDiagnosticReadPool = .shared,
         diagnosticRead: @escaping AVPlayerItemDiagnostics.Read = ItemDiagnosticSnapshot.read) {
        self.ownsNowPlaying = ownsNowPlaying
        self.diagnosticPool = diagnosticPool
        self.diagnosticRead = diagnosticRead
        #if os(iOS) || os(tvOS) || os(visionOS)
        nowPlayingSession = MPNowPlayingSession(players: [avPlayer])
        // Apple's documented path for a bare AVPlayer (WWDC22 110338, MPNowPlayingSession.h): the session
        // auto-publishes Now-Playing from the player (elapsed/rate/state/duration) merged with the per-item
        // AVPlayerItem.nowPlayingInfo we stamp. With YES, nowPlayingInfoCenter must NOT be written (we never do).
        // The host supplies a guaranteed-valid, force-decoded, @Sendable-wrapped artwork so the system never has to
        // fall back to (and decode) the asset's own embedded cover, which crashes on a corrupt one. This replaced a
        // manual-publish design whose MPMediaItemArtwork closure was non-@Sendable and tripped
        // dispatch_assert_queue_fail when MediaPlayer requested the bitmap off-actor.
        nowPlayingSession.automaticallyPublishesNowPlayingInfo = true
        if ownsNowPlaying { nowPlayingSession.becomeActiveIfPossible(completion: { _ in }) }
        #endif
    }

    /// Re-assert this session as active Now-Playing app on track start, reclaiming ownership if lost (keeps the
    /// Home overlay + remote commands alive across a background pause).
    func becomeActiveNowPlaying() {
        #if os(iOS) || os(tvOS) || os(visionOS)
        guard ownsNowPlaying else { return }
        nowPlayingSession.becomeActiveIfPossible(completion: { _ in })
        #endif
    }

    // MARK: - Load

    func load(url: URL, startPosition: Double?, httpHeaders: [String: String]) async throws {
        // Clean prior observers before swapping in a new item so a back-to-back load() doesn't leak or double-fire.
        teardownObservers()
        dropQueued()

        let asset = Self.makeAsset(url: url, httpHeaders: httpHeaders)
        loadToken &+= 1
        let token = loadToken
        let item = AVPlayerItem(asset: asset)
        AudioRatePolicy.apply(to: item)
        // Sodalite#242: the mix has to be on the item before AVPlayer renders a sample of it, or the
        // first moments of a lifted track play at the source level.
        await installNormalization(on: item, asset: asset, token: token)
        guard token == loadToken else {
            EngineLog.emit("[AudioAVPlayerHost] load superseded while preparing normalization; item dropped",
                           category: .swPlayback)
            return
        }
        // externalMetadata is unavailable on macOS (package builds there for tests/aetherctl).
        #if !os(macOS)
        item.externalMetadata = pendingExternalMetadata
        #endif
        // Stamp the per-item Now-Playing dict the auto-publishing session reads (iOS/tvOS 16+). Replays across swaps.
        #if os(iOS) || os(tvOS) || os(visionOS)
        item.nowPlayingInfo = pendingNowPlayingInfo.isEmpty ? nil : pendingNowPlayingInfo
        #endif
        playerItem = item

        failure = nil
        didReachEnd = false
        currentItemReachedEnd = false
        isReady = false
        currentTime = 0
        duration = 0
        hasStartedPlaying = false
        stalledSinceLastPlaying = false
        waitingReason = nil
        isRebuffering = false
        if let start = startPosition, start > 0 {
            pendingSeek = start
            currentTime = start
        } else {
            pendingSeek = nil
        }

        EngineLog.emit(
            "[AudioAVPlayerHost] load url=\(url.absoluteString) "
            + "startPos=\(startPosition.map { String(format: "%.2fs", $0) } ?? "nil") "
            + "headers=\(httpHeaders.isEmpty ? "none" : "\(httpHeaders.count)")",
            category: .swPlayback
        )

        attachItemObservers(to: item)
        attachPlayerObservers()

        // What AVPlayer.replaceCurrentItem did. Whatever was queued goes with the item it followed.
        avPlayer.actionAtItemEnd = .pause
        avPlayer.removeAllItems()
        avPlayer.insert(item, after: nil)
        // No auto-play: the engine calls play() after load(), mirroring
        // AudioPlaybackHost.
    }

    private static func makeAsset(url: URL, httpHeaders: [String: String]) -> AVURLAsset {
        if httpHeaders.isEmpty { return AVURLAsset(url: url) }
        return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": httpHeaders])
    }

    /// Observers that belong to the current item (diagnostics, status, end, failure, stall, error log).
    private func attachItemObservers(to item: AVPlayerItem) {
        let diagnostics = AVPlayerItemDiagnostics(item: item, pool: diagnosticPool, read: diagnosticRead)
        itemDiagnostics = diagnostics
        diagnostics.onSnapshot = { [weak self, weak diagnostics] snapshot, _ in
            guard let self, let diagnostics, self.itemDiagnostics === diagnostics else { return }
            for event in diagnostics.newErrors(in: snapshot) {
                guard self.itemDiagnostics === diagnostics else { return }
                EngineLog.emit(
                    "[AudioAVPlayerHost] item error log: domain=\(event.domain) status=\(event.code) "
                    + "comment=\(event.comment ?? "-") uri=\(event.uri ?? "-")",
                    category: .swPlayback)
            }
        }

        // Status KVO: readyToPlay publishes duration + isReady and performs the pending seek; failed publishes the
        // error. Observer hops to its own queue, so round-trip back to MainActor. `.initial` because a queued item
        // that becomes current is usually ready already and posts no further change.
        statusObservation = item.observe(\.status, options: [.initial]) { [weak self] item, _ in
            switch item.status {
            case .readyToPlay:
                Task { @MainActor [weak self] in
                    guard let self, let item = self.playerItem else { return }
                    let itemDuration = CMTimeGetSeconds(item.duration)
                    var resolved = itemDuration.isFinite && itemDuration > 0 ? itemDuration : 0
                    if resolved == 0 {
                        // item.duration can still be indefinite at the first readyToPlay edge; try the asset's.
                        if let assetDuration = try? await item.asset.load(.duration) {
                            let s = CMTimeGetSeconds(assetDuration)
                            if s.isFinite, s > 0 { resolved = s }
                        }
                    }
                    guard item === self.playerItem else { return }
                    self.duration = resolved
                    self.isReady = true
                    // Belt-and-suspenders for the M4A/MP4 shape that exposes the cover as a still-image VIDEO track:
                    // disable it so AVPlayer never decodes it. FLAC/MP3 embedded pictures arrive as common metadata
                    // (no track here, tracks=1) and are handled by supplying our own artwork on item.nowPlayingInfo.
                    self.disableEmbeddedImageTracks(on: item)
                    if let seek = self.pendingSeek {
                        self.pendingSeek = nil
                        await self.avPlayer.seek(
                            to: CMTime(seconds: seek, preferredTimescale: 600),
                            toleranceBefore: .zero,
                            toleranceAfter: .zero
                        )
                    }
                }
            case .failed:
                let message = item.error?.localizedDescription ?? "AVPlayerItem failed (no description)"
                let info = PlaybackErrorInfo(kind: .audioSessionFailed, message: message, underlying: item.error)
                Task { @MainActor [weak self] in
                    self?.failure = info
                }
            default:
                break
            }
        }

        // End-of-track for THIS item. With a queued successor it is not an end. The player moves on and the
        // current-item change reports the crossing. A late delivery after that crossing names an item that
        // is no longer current and is dropped.
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self, weak item] _ in
            Task { @MainActor [weak self, weak item] in
                #if DEBUG
                if let hook = self?.beforeItemEndHandledForTesting { await hook() }
                #endif
                guard let self, let item, item === self.playerItem else { return }
                self.currentItemReachedEnd = true
                guard self.queued != nil else {
                    self.didReachEnd = true
                    return
                }
                self.moveOnIfStoppedAtEnd()
            }
        }

        failObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let err = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let message = err?.localizedDescription ?? "Playback failed to reach end"
            let info = PlaybackErrorInfo(kind: .audioSessionFailed, message: message, underlying: err)
            Task { @MainActor [weak self] in
                self?.failure = info
            }
        }

        // A dry buffer mid-item. With `automaticallyWaitsToMinimizeStalling` (this host never turns it off)
        // the status flips to `.waitingToPlayAtSpecifiedRate` alongside; latch it anyway so the order of the
        // two signals cannot leave a stall unpublished.
        stallObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.playbackStalledNotification,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                EngineLog.emit("[AudioAVPlayerHost] playback stalled (buffer ran dry)", category: .swPlayback)
                self.stalledSinceLastPlaying = true
                self.refreshRebuffering()
            }
        }

        // The item's own account of a failing fetch, otherwise invisible: no demuxer / reader logs on this path.
        errorLogObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.newErrorLogEntryNotification,
            object: item,
            queue: .main
        ) { [weak diagnostics] _ in
            MainActor.assumeIsolated {
                diagnostics?.request(.error)
            }
        }
    }

    /// Observers on the player itself (rate, transport status, waiting reason, the clock and the current item).
    private func attachPlayerObservers() {
        // Mirror player rate into published `rate`. timeControlStatus and rate move together; rate is simplest.
        rateObservation = avPlayer.observe(\.rate, options: []) { [weak self] player, _ in
            let r = player.rate
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.rate = r
                // A player that stops after the end, with an item still queued, did not move on to it.
                if r == 0 { self.moveOnIfStoppedAtEnd() }
            }
        }

        // Mirror timeControlStatus so the engine reconciles transport on system-driven play/pause, and fold
        // it into the rebuffer flag: the first `.playing` opens the window in which a wait is a stall.
        timeControlObservation = avPlayer.observe(\.timeControlStatus, options: []) { [weak self] player, _ in
            let status = player.timeControlStatus
            let reason = player.reasonForWaitingToPlay?.rawValue
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.waitingReason = reason.map(AVPlayer.WaitingReason.init(rawValue:))
                self.timeControlStatus = status
                if status == .playing {
                    self.hasStartedPlaying = true
                    self.stalledSinceLastPlaying = false
                }
                self.refreshRebuffering()
            }
        }
        waitingReasonObservation = avPlayer.observe(\.reasonForWaitingToPlay, options: []) { [weak self] player, _ in
            // A cleared reason arrives just ahead of the status that ends the wait; that edge settles it.
            guard let reason = player.reasonForWaitingToPlay?.rawValue else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.waitingReason = AVPlayer.WaitingReason(rawValue: reason)
                self.refreshRebuffering()
            }
        }

        // currentTime mirror at 4 Hz (matches AudioPlaybackHost's 250 ms). The auto-publishing session derives the
        // system scrubber/elapsed from the player itself, so we only mirror our own published clock here.
        timeObserver = avPlayer.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { [weak self] time in
            let seconds = CMTimeGetSeconds(time)
            guard seconds.isFinite, seconds >= 0 else { return }
            Task { @MainActor [weak self] in
                self?.currentTime = seconds
            }
        }

        currentItemObservation = avPlayer.observe(\.currentItem, options: []) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.promoteQueuedIfCurrent()
            }
        }
    }

    // MARK: - Queue (AE#1288)

    /// Builds the next item the way `load` builds one (headers, rate policy, its own gain, its own Now
    /// Playing) and queues it after the current one. Replaces an item queued before. Dropped when the
    /// current item already ended, or when a `load`, `stop` or removal came while its tap was built.
    func enqueueNext(url: URL, httpHeaders: [String: String], normalizationGainDB: Double?,
                     nowPlayingInfo: [String: Any]?, externalMetadata: [AVMetadataItem]?) async {
        // An earlier queued item that already became current plays; this one has nowhere to go.
        guard removeQueuedNext() else { return }
        let ticket = queueToken
        let loadTicket = loadToken
        guard let current = playerItem, !currentItemReachedEnd, !Self.hasPlayedToEnd(current) else { return }
        let asset = Self.makeAsset(url: url, httpHeaders: httpHeaders)
        let item = AVPlayerItem(asset: asset)
        AudioRatePolicy.apply(to: item)
        var tap: NormalizationTap?
        var refusal: String?
        if let gain = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB) {
            do {
                if let track = try await asset.loadTracks(withMediaType: .audio).first {
                    if let made = NormalizationTap(gainDB: gain) {
                        tap = made
                        item.audioMix = made.audioMix(for: track)
                    } else {
                        refusal = "MTAudioProcessingTapCreate failed"
                    }
                } else {
                    refusal = "asset has no audio track"
                }
            } catch {
                refusal = "audio track did not load (\(error.localizedDescription))"
            }
        }
        guard ticket == queueToken, loadTicket == loadToken, playerItem === current, !currentItemReachedEnd,
              !Self.hasPlayedToEnd(current), avPlayer.canInsert(item, after: current) else {
            EngineLog.emit("[AudioAVPlayerHost] AE#1288 queued item dropped, the queue moved on while it was built",
                           category: .swPlayback)
            return
        }
        // Without its own, the item carries the current one's, as the engine's software publisher does.
        #if !os(macOS)
        item.externalMetadata = externalMetadata ?? pendingExternalMetadata
        #endif
        #if os(iOS) || os(tvOS) || os(visionOS)
        let info = nowPlayingInfo ?? pendingNowPlayingInfo
        item.nowPlayingInfo = info.isEmpty ? nil : info
        #endif
        queued = QueuedItem(item: item, normalizationGainDB: normalizationGainDB, normalizationTap: tap,
                            normalizationRefusal: refusal, nowPlayingInfo: nowPlayingInfo,
                            externalMetadata: externalMetadata)
        queuedStatusObservation = item.observe(\.status, options: [.initial]) { [weak self, weak item] observed, _ in
            guard observed.status == .failed else { return }
            let message = observed.error?.localizedDescription ?? "no description"
            Task { @MainActor [weak self, weak item] in
                guard let self, let item else { return }
                self.queuedItemFailed(item, message: message)
            }
        }
        avPlayer.actionAtItemEnd = .advance
        avPlayer.insert(item, after: current)
        EngineLog.emit("[AudioAVPlayerHost] AE#1288 queued \(url.lastPathComponent) after the current item"
                       + (tap != nil ? ", with its own normalization tap" : ""), category: .swPlayback)
    }

    /// Takes the queued item back. False, changing nothing, once the player made it the current item:
    /// from then on it plays, and the crossing reports it.
    @discardableResult
    func removeQueuedNext() -> Bool {
        if let queued, avPlayer.currentItem === queued.item { return false }
        // The current item ended with this one queued, so the player is moving on to it.
        if queued != nil, currentItemReachedEnd { return false }
        if let queued { avPlayer.remove(queued.item) }
        dropQueued()
        return true
    }

    /// Forgets the queued item without touching the player's queue (the caller clears it, or already did).
    private func dropQueued() {
        queueToken &+= 1
        queuedStatusObservation?.invalidate()
        queuedStatusObservation = nil
        queued = nil
        avPlayer.actionAtItemEnd = .pause
    }

    private func queuedItemFailed(_ item: AVPlayerItem, message: String) {
        guard let queued, queued.item === item else { return }
        EngineLog.emit("[AudioAVPlayerHost] AE#1288 queued item failed before it played: \(message)",
                       category: .swPlayback)
        if avPlayer.currentItem !== item { avPlayer.remove(item) }
        dropQueued()
        onQueuedItemFailed?()
        // Its predecessor may already have ended while it waited behind it.
        if currentItemReachedEnd { didReachEnd = true }
    }

    /// The player moved on to the queued item. It becomes the host's current item, with its own gain, Now
    /// Playing and observers, and `crossedIntoNext` tells the engine.
    private func promoteQueuedIfCurrent() {
        guard let next = queued, avPlayer.currentItem === next.item else { return }
        queuedStatusObservation?.invalidate()
        queuedStatusObservation = nil
        queued = nil
        avPlayer.actionAtItemEnd = .pause
        teardownItemObservers()
        playerItem = next.item
        currentItemReachedEnd = false
        pendingSeek = nil
        normalizationGainDB = next.normalizationGainDB
        normalizationTap = next.normalizationTap
        normalizationTapRefusal = next.normalizationRefusal
        if next.normalizationTap != nil || next.normalizationGainDB == nil {
            setVolumeFallback(nil)
        } else {
            setVolumeFallback(next.normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB))
        }
        if let metadata = next.externalMetadata { pendingExternalMetadata = metadata }
        #if os(iOS) || os(tvOS) || os(visionOS)
        if let info = next.nowPlayingInfo { pendingNowPlayingInfo = info }
        #endif
        let itemDuration = CMTimeGetSeconds(next.item.duration)
        if itemDuration.isFinite, itemDuration > 0 { duration = itemDuration }
        currentTime = 0
        attachItemObservers(to: next.item)
        // A player that had stopped at the previous end comes out of `moveOnIfStoppedAtEnd` paused.
        // The engine still asked to play.
        if transportIntentPlaying, avPlayer.rate == 0 { avPlayer.play() }
        EngineLog.emit("[AudioAVPlayerHost] AE#1288 crossed into the queued item", category: .swPlayback)
        crossedIntoNext &+= 1
    }

    /// The current item ended with an item queued. Normally the item was queued before the end, so
    /// AVFoundation found `actionAtItemEnd` at `.advance` and moves on by itself, keeping the rate. That
    /// advance carries the join, and the current-item change promotes the item. Touching the queue there
    /// starts the item cold, a 64 to 108 ms gap measured with `aetherctl gapless`.
    ///
    /// An item queued after AVFoundation already finished the current one (the end raced the insert) sees
    /// `.pause` instead. The player then stops at the end, rate 0, with the item listed behind the ended
    /// one or dropped. Only that stopped player, or an item no longer listed, gets the item put on here.
    /// The end handler and the rate observer both call this, so whichever comes second sees the stop.
    private func moveOnIfStoppedAtEnd() {
        guard currentItemReachedEnd, let next = queued?.item, avPlayer.currentItem !== next else { return }
        let listed = avPlayer.items().contains(next)
        if listed, avPlayer.rate != 0 { return }
        EngineLog.emit("[AudioAVPlayerHost] AE#1288 the player stopped at the end with an item queued (listed=\(listed)); moving on to it",
                       category: .swPlayback)
        // `advanceToNextItem()` makes the item current here, but the stopped player then empties its queue
        // and waits with no item (measured on macOS). Rebuilding the queue around it, as `load` does, plays.
        avPlayer.removeAllItems()
        guard avPlayer.canInsert(next, after: nil) else {
            endWithQueuedItemStranded(next)
            return
        }
        avPlayer.insert(next, after: nil)
        guard avPlayer.currentItem === next else {
            endWithQueuedItemStranded(next)
            return
        }
    }

    /// The player cannot move on to the queued item. It is dropped, and the end is published, so the engine
    /// loads the item instead.
    private func endWithQueuedItemStranded(_ stranded: AVPlayerItem) {
        EngineLog.emit("[AudioAVPlayerHost] AE#1288 the queued item was stranded behind the end; publishing the end",
                       category: .swPlayback)
        if avPlayer.items().contains(stranded) { avPlayer.remove(stranded) }
        dropQueued()
        didReachEnd = true
    }

    /// The item's time is at its end. AVFoundation pauses there before the end notification reaches the
    /// main actor, so an item queued now would sit behind a player that never moves on.
    private static func hasPlayedToEnd(_ item: AVPlayerItem) -> Bool {
        #if DEBUG
        if enqueueIgnoresEndPositionForTesting { return false }
        #endif
        let duration = item.duration
        guard duration.isNumeric, duration > .zero else { return false }
        return CMTimeCompare(item.currentTime(), duration) >= 0
    }

    #if DEBUG
    /// Runs in the end handler before it looks at the queue.
    var beforeItemEndHandledForTesting: (@MainActor () async -> Void)?
    /// Lets a test queue an item in the gap between the end and its handler, which the position check
    /// otherwise closes.
    static var enqueueIgnoresEndPositionForTesting = false
    var queuedItemForTesting: AVPlayerItem? { queued?.item }
    var queuedNowPlayingInfoForTesting: [String: Any]? { queued?.nowPlayingInfo }
    #endif

    /// Disable any embedded still-image presented as a video track (e.g. MP4/M4A cover art), so the audio path never
    /// decodes it. Logs the asset's track makeup so a device run can confirm what was excluded.
    private func disableEmbeddedImageTracks(on item: AVPlayerItem) {
        #if os(iOS) || os(tvOS)
        var disabled = 0
        for track in item.tracks where track.assetTrack?.mediaType == .video {
            track.isEnabled = false
            disabled += 1
        }
        EngineLog.emit(
            "[AudioAVPlayerHost] tracks=\(item.tracks.count) disabledImageTracks=\(disabled) autoPublish=on",
            category: .swPlayback
        )
        #endif
    }

    // MARK: - Transport

    /// Set now-playing metadata applied to current and subsequent items' externalMetadata.
    func setExternalMetadata(_ items: [AVMetadataItem]) {
        pendingExternalMetadata = items
        #if !os(macOS)
        playerItem?.externalMetadata = items
        #endif
    }

    /// Stage the per-item Now-Playing dictionary (current and subsequent items). The auto-publishing session merges
    /// these keys with the player's elapsed/rate/duration. Pass an empty dict to clear. Writing the per-item
    /// AVPlayerItem.nowPlayingInfo property is the documented, queue-safe channel (no MPNowPlayingInfoCenter write).
    #if os(iOS) || os(tvOS) || os(visionOS)
    func setNowPlayingInfo(_ info: [String: Any]) {
        pendingNowPlayingInfo = info
        playerItem?.nowPlayingInfo = info.isEmpty ? nil : info
    }
    #endif

    func play() {
        // #436: the speed rides on `defaultRate`, which is the rate play() starts at, so a resume no
        // longer needs a second rate write behind AVPlayer's back (that write also lost every play()
        // this host does not issue itself, e.g. from the remote command centre).
        avPlayer.play()
        transportIntentPlaying = true
        rate = lastRate
    }

    func pause() {
        avPlayer.pause()
        transportIntentPlaying = false
        rate = 0
    }

    func setRate(_ newRate: Float) {
        // #436: zero is a pause, not a speed. Remembered as one it becomes the rate the next play()
        // resumes at, and the session comes back paused from its own resume.
        if newRate != 0 {
            lastRate = newRate
            avPlayer.defaultRate = newRate
        }
        if avPlayer.timeControlStatus != .paused {
            avPlayer.rate = newRate
        }
        rate = newRate
    }

    func setResumeRate(_ rate: Float) {
        guard rate != 0 else { return }
        lastRate = rate
        avPlayer.defaultRate = rate
    }

    func seek(to seconds: Double) async {
        await avPlayer.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
        currentTime = seconds
    }

    func stop() {
        loadToken &+= 1
        transportIntentPlaying = false
        teardownObservers()
        dropQueued()
        avPlayer.pause()
        avPlayer.removeAllItems()
        isReady = false
        playerItem = nil
        currentItemReachedEnd = false
        hasStartedPlaying = false
        stalledSinceLastPlaying = false
        waitingReason = nil
        isRebuffering = false
        // Clear the staged dict so the next track starts clean; the auto-publishing session drops the Now-Playing
        // entry when the player has no current item.
        #if os(iOS) || os(tvOS) || os(visionOS)
        pendingNowPlayingInfo = [:]
        #endif
        // Host is persistent across tracks; clear terminal flags so the next load's subscriptions (wired before
        // host.load) don't replay them: stale didReachEnd=true fired .idle mid-load (double-skip on auto-advance
        // hosts), stale failure flipped the new track to .error before it started.
        didReachEnd = false
        failure = nil
    }

    var volume: Float {
        get { hostVolume }
        set {
            hostVolume = newValue
            avPlayer.volume = newValue * volumeFallbackFactor
        }
    }

    // MARK: - Normalization

    /// Builds the tap for `item`, or, when the asset has no audio track to bind it to or MediaToolbox
    /// refuses one, lets `avPlayer.volume` carry the cut part of the gain.
    private func installNormalization(on item: AVPlayerItem, asset: AVURLAsset, token: UInt64) async {
        normalizationTap = nil
        normalizationTapRefusal = nil
        setVolumeFallback(nil)
        guard let gain = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB) else { return }
        let track: AVAssetTrack?
        var refusal: String?
        do {
            track = try await asset.loadTracks(withMediaType: .audio).first
        } catch {
            track = nil
            refusal = "audio track did not load (\(error.localizedDescription))"
        }
        // Audit AUD-204: the tap, the refusal and the volume cut are the host's, and a newer load owns
        // them once it has started. Only the item this load built is still its own.
        guard token == loadToken else { return }
        normalizationTapRefusal = refusal
        attachTap(gainDB: gain, item: item, track: track)
    }

    private func attachTap(gainDB: Double, item: AVPlayerItem, track: AVAssetTrack?) {
        guard let track else {
            if normalizationTapRefusal == nil { normalizationTapRefusal = "asset has no audio track" }
            setVolumeFallback(gainDB)
            return
        }
        guard let tap = NormalizationTap(gainDB: gainDB) else {
            normalizationTapRefusal = "MTAudioProcessingTapCreate failed"
            setVolumeFallback(gainDB)
            return
        }
        normalizationTap = tap
        normalizationTapRefusal = nil
        setVolumeFallback(nil)
        item.audioMix = tap.audioMix(for: track)
        EngineLog.emit(String(format: "[AudioAVPlayerHost] normalization tap installed, gain %+.1f dB", gainDB),
                       category: .swPlayback)
    }

    /// nil clears the fallback; a gain puts its cut part (never a lift) on `avPlayer.volume`.
    private func setVolumeFallback(_ gainDB: Double?) {
        volumeFallbackFactor = gainDB.map { Float(pow(10, min(0, $0) / 20)) } ?? 1
        avPlayer.volume = hostVolume * volumeFallbackFactor
        if let gainDB {
            EngineLog.emit(String(format: "[AudioAVPlayerHost] normalization without a tap (%@): "
                                  + "volume carries %+.1f dB of %+.1f dB", normalizationTapRefusal ?? "-",
                                  min(0, gainDB), gainDB), category: .swPlayback)
        }
    }

    /// Change the gain on the running item. A tap already in place ramps to it; otherwise one is
    /// installed on the item now.
    func setNormalizationGain(_ gainDB: Double?) {
        normalizationGainDB = gainDB
        let clamped = gainDB.map(NormalizationGainProcessor.clampedGainDB)
        if let tap = normalizationTap {
            // Kept at 0 dB rather than removed: swapping the mix mid-item can drop a buffer.
            tap.context.setGainDB(clamped ?? 0)
            return
        }
        guard let item = playerItem else { return }
        guard let clamped else {
            setVolumeFallback(nil)
            return
        }
        let track = item.tracks.lazy.compactMap(\.assetTrack).first { $0.mediaType == .audio }
        attachTap(gainDB: clamped, item: item, track: track)
    }

    /// visionOS has no external playback on AVPlayer.
    private var externalPlaybackActive: Bool {
        #if os(visionOS)
        false
        #else
        avPlayer.isExternalPlaybackActive
        #endif
    }

    /// What normalization did on the current item; nil when none was asked for and none ran.
    var normalizationReport: NormalizationGainReport? {
        let requested = normalizationGainDB.map(NormalizationGainProcessor.clampedGainDB)
        if let tap = normalizationTap {
            let stats = tap.context.statistics
            switch tap.context.preparation {
            case .unsupported(let format):
                return NormalizationGainReport(requestedDB: requested ?? 0, appliedDB: 0, host: .avPlayer,
                                               stage: .none, statistics: stats,
                                               note: "tap got a format it does not read (\(format))")
            case .pending, .running:
                let ran = (stats?.frames ?? 0) > 0
                let note: String? = !ran ? "tap has not processed audio yet"
                    : externalPlaybackActive ? "external playback active, the receiver may render the source"
                    : nil
                return NormalizationGainReport(requestedDB: requested ?? 0, appliedDB: ran ? tap.context.gainDB : 0,
                                               host: .avPlayer, stage: ran ? .tap : .none, statistics: stats,
                                               note: note)
            }
        }
        guard let requested else { return nil }
        let applied = min(0, requested)
        return NormalizationGainReport(requestedDB: requested, appliedDB: applied, host: .avPlayer,
                                       stage: applied < 0 ? .volume : .none, statistics: nil,
                                       note: normalizationTapRefusal)
    }

    // MARK: - Internal

    /// Remove time observer, invalidate KVO, unregister notification observers. Idempotent: each handle is niled
    /// after removal so a second call (load() then stop()) can't double-remove.
    private func teardownObservers() {
        teardownItemObservers()
        if let timeObserver {
            avPlayer.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        rateObservation?.invalidate()
        rateObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        waitingReasonObservation?.invalidate()
        waitingReasonObservation = nil
        currentItemObservation?.invalidate()
        currentItemObservation = nil
    }

    /// The current item's observers only, for a crossing that keeps the player's.
    private func teardownItemObservers() {
        itemDiagnostics?.cancel()
        itemDiagnostics = nil
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        if let failObserver {
            NotificationCenter.default.removeObserver(failObserver)
            self.failObserver = nil
        }
        if let stallObserver {
            NotificationCenter.default.removeObserver(stallObserver)
            self.stallObserver = nil
        }
        if let errorLogObserver {
            NotificationCenter.default.removeObserver(errorLogObserver)
            self.errorLogObserver = nil
        }
    }

    // MARK: - Rebuffering

    /// Idempotent recompute; publishes only on change so a redundant status write never fires the engine.
    private func refreshRebuffering() {
        let next = Self.rebufferingFlag(
            hasStartedPlaying: hasStartedPlaying,
            status: timeControlStatus,
            waitingReason: waitingReason,
            stalledSinceLastPlaying: stalledSinceLastPlaying
        )
        if isRebuffering != next { isRebuffering = next }
    }

    /// Pure fold behind `isRebuffering`: a wait counts only once the item has played (`.playing` seen for
    /// this item), never while the player is paused; a stall latched since the last `.playing` counts on
    /// its own so a notification that lands ahead of the status change is not lost. A resume's
    /// `evaluatingBufferingRate` wait is not a stall (Sodalite#168).
    nonisolated static func rebufferingFlag(
        hasStartedPlaying: Bool,
        status: AVPlayer.TimeControlStatus,
        waitingReason: AVPlayer.WaitingReason?,
        stalledSinceLastPlaying: Bool
    ) -> Bool {
        guard hasStartedPlaying, status != .paused else { return false }
        return AetherEngine.nativeWaitIsRebuffer(status: status, reason: waitingReason) || stalledSinceLastPlaying
    }
}
