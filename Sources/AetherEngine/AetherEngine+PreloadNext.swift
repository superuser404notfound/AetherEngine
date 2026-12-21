import Foundation
import AVFoundation
import Combine
import AetherLibavcodec

/// The next track of an audio-only playlist, handed to the engine while the current one still plays.
public struct PreloadItem: @unchecked Sendable {
    public var url: URL
    /// Empty (the default) inherits the session's request headers. Non-empty headers are the item's own.
    /// It opens with them, and they replace the session's headers once it plays.
    public var httpHeaders: [String: String]
    public var normalizationGainDB: Double?
    public var nowPlayingInfo: [String: Any]?
    public var externalMetadata: [AVMetadataItem]?
    /// Echoed back in `preloadedNext` and `didAdvanceToPreloaded` so the host can tell its items apart.
    public var token: String

    public init(url: URL, token: String, httpHeaders: [String: String] = [:],
                normalizationGainDB: Double? = nil, nowPlayingInfo: [String: Any]? = nil,
                externalMetadata: [AVMetadataItem]? = nil) {
        self.url = url
        self.token = token
        self.httpHeaders = httpHeaders
        self.normalizationGainDB = normalizationGainDB
        self.nowPlayingInfo = nowPlayingInfo
        self.externalMetadata = externalMetadata
    }
}

/// How the engine will join the preloaded item to the one that is playing.
public enum PreloadJoin: Equatable, Sendable {
    /// The next item starts on the sample after the last one, with no gap.
    case gapless
    /// The engine loads the next item when the current one ends. A short gap is possible.
    case fallback
}

public enum PreloadState: Equatable, Sendable {
    case none
    case preparing(token: String)
    case ready(token: String, join: PreloadJoin)
    case failed(token: String)
}

/// The channel count and, for a native-order layout, its speaker mask (0 otherwise).
struct PreloadChannelLayout: Equatable, Sendable {
    var channels: Int32
    var mask: UInt64
}

/// What the renderer would be asked to play for an audio-only item, read from its codec parameters.
struct PreloadAudioFormat: Equatable, Sendable {
    var sampleRate: Int32
    var channelLayout: PreloadChannelLayout
}

/// The next item once its preparation finished. Held by the engine while the slot is `.ready`.
struct PreparedNext: @unchecked Sendable {
    let item: PreloadItem
    let hostKind: AudioOnlyHostKind
    let join: PreloadJoin
    /// Kept only for a gapless join on the FFmpeg host from a local file. Every other join reopens the
    /// item, through AVQueuePlayer, through `load`, or through `reopen` at the join.
    let demuxer: Demuxer?
    /// Set for a gapless FFmpeg join from a network source: the demux loop opens this at the current
    /// item's end of file instead of a demuxer held open for the whole track.
    let reopen: PreloadReopen?
    let audioStreamIndex: Int32
    let sampleRate: Int32
    let channelLayout: PreloadChannelLayout
    /// The item's own header store when it brought headers, nil when it inherits the session's.
    let requestHeaders: RequestHeaderStore?
    /// The probe's audio tracks, published at an AVPlayer crossing, which has no demuxer to ask.
    let audioTracks: [TrackInfo]
    /// What a `load` of the item would publish from its probe, published at the crossing.
    let description: PreloadItemDescription
}

/// The item-scoped values a `load` publishes from its probe, read by the preparation's probe instead.
struct PreloadItemDescription: Equatable, Sendable {
    var metadata: MediaMetadata?
    var chapterSource: Demuxer.ContainerChapterSource?
    var containerFormat: String?

    static let empty = PreloadItemDescription(metadata: nil, chapterSource: nil, containerFormat: nil)
}

/// What the demux loop needs to open a network item at the join, the way the preparation opened it.
struct PreloadReopen: Sendable {
    let url: URL
    let httpHeaders: [String: String]
    let profile: DemuxerOpenProfile
}

/// Where a preparation is. Reported to `preloadPreparationObserverForTesting` only.
enum PreloadPreparationStep: Equatable, Sendable {
    case prewarmStarted(token: String)
    case prewarmFinished(token: String)
    /// `queue` is the label of the dispatch queue the open ran on.
    case probeOpening(token: String, queue: String)
    case discarded(token: String)
    /// The probe used up the warm bytes, and a fallback item opens through `load`, so it is warmed again.
    case fallbackRewarmStarted(token: String)
}

/// The preparation in flight. `probe` is marked closed on cancel; the task itself closes it once its
/// open has returned, so a close never races an open that is still blocking.
struct PreloadPreparationHandle {
    let id: UInt64
    let item: PreloadItem
    var token: String { item.token }
    let probe: Demuxer
    let task: Task<Void, Never>
}

/// What the off-main half of a preparation found.
private struct PreloadProbeOutcome: @unchecked Sendable {
    let opened: Bool
    let route: AudioOnlyRouteDecision?
    let audioStreamIndex: Int32
    let format: PreloadAudioFormat?
    let audioTracks: [TrackInfo]
    let description: PreloadItemDescription
}

/// A next item handed to the running audio host, the FFmpeg host's join or the AVPlayer host's queue.
/// `generation` is the `loadGeneration` at the handover, so a crossing after a newer load or a stop
/// advances nothing.
struct AudioJoinHandover {
    let item: PreloadItem
    let hostKind: AudioOnlyHostKind
    let generation: UInt64
    let format: PreloadAudioFormat
    /// The item's own header store, adopted as the session's at the crossing. Nil inherits.
    let requestHeaders: RequestHeaderStore?
    let audioTracks: [TrackInfo]
    let audioStreamIndex: Int32
    let description: PreloadItemDescription
}

/// The current item ended while the slot was still `.preparing`. `resumesPlaying` follows `play()` and
/// `pause()` during the wait and decides whether the next item starts playing or paused.
struct EndOfItemWait {
    let generation: UInt64
    var resumesPlaying: Bool
}

/// A fallback load scheduled for the next main-actor turn. A `stop()` or host `load()` before that turn
/// moves the generation or empties the slot, and the load does not run. `resumesPlaying` follows
/// `play()` and `pause()` until then.
struct FallbackAdvanceHop {
    let generation: UInt64
    let token: String
    var resumesPlaying: Bool
}

/// What the engine does when the current item reaches its end.
enum EndOfItemAction: Equatable {
    case publishEnded
    case awaitPreparationThenAdvance
    case advance(PreloadJoin)
}

extension AetherEngine {
    /// Hands the engine the next audio-only item. Call it while the current item plays, after
    /// `load` has returned. A second call replaces the first. When the current item ends, the engine
    /// moves to this one on its own and `didAdvanceToPreloaded` fires with its token. On a session that
    /// is not audio-only VOD the state goes to `.failed` and the host keeps driving `load` itself.
    ///
    /// In the last seconds of the current item the engine commits to the staged one. From then on a
    /// replacing call is refused, returns false and leaves the slot as it is, and the staged item plays.
    /// Returns true when the item was staged.
    @discardableResult
    public func preloadNext(_ item: PreloadItem) -> Bool {
        guard !fallbackAdvanceCommitted, withdrawHandedOverItem() else {
            EngineLog.emit("[AetherEngine] preloadNext refused: the engine already committed to the staged item (token=\(item.token))", category: .engine)
            return false
        }
        guard playbackBackend == .audio, !isLive, customReader == nil else {
            EngineLog.emit("[AetherEngine] preloadNext refused: not an audio-only VOD session (token=\(item.token))", category: .engine)
            dropPreload()
            preloadedNext = .failed(token: item.token)
            return false
        }
        dropPreload()
        preloadedNext = .preparing(token: item.token)
        startPreparation(item)
        return true
    }

    /// Drops the preloaded item. Safe to call at any time. Returns false, changing nothing, once the
    /// engine committed to the item in the last seconds of the current one. That item then plays.
    @discardableResult
    public func cancelPreloadedNext() -> Bool {
        guard !fallbackAdvanceCommitted, withdrawHandedOverItem() else {
            EngineLog.emit("[AetherEngine] cancelPreloadedNext refused: the engine already committed to the staged item", category: .engine)
            return false
        }
        dropPreload()
        // An end that waited for this item ends now.
        resolveEndOfItemWait()
        return true
    }

    /// The current item ended and the engine is about to load the staged one itself. That counts as a
    /// commit like a join, because the ended item has nothing left to fall back to.
    var fallbackAdvanceCommitted: Bool {
        guard let hop = fallbackAdvanceHop else { return false }
        return hop.generation == loadGeneration
    }

    /// Takes a handed-over item back from the FFmpeg audio host. False, with the handover and the slot
    /// untouched, when the host already committed to it. The host decides that in one locked step, so
    /// a commit racing this call either lands first and refuses it, or finds the item gone.
    /// Only `load` and `stop` undo a committed join.
    func withdrawHandedOverItem() -> Bool {
        guard let handover = audioJoinHandover else { return true }
        #if DEBUG
        beforeHandoverWithdrawForTesting?()
        #endif
        if handover.hostKind == .avPlayer {
            guard audioAVPlayerHost?.removeQueuedNext() ?? true else { return false }
            audioJoinHandover = nil
            Self.discard(nil, token: handover.item.token, observer: preloadPreparationObserverForTesting)
            return true
        }
        switch audioHost?.withdrawNextSource() {
        case .refused?:
            return false
        case .withdrawn(let demuxer)?:
            audioJoinHandover = nil
            Self.discard(demuxer, token: handover.item.token, observer: preloadPreparationObserverForTesting)
            return true
        case nil:
            return true
        }
    }

    /// Cancels a preparation in flight, closes a prepared demuxer and empties the slot.
    func dropPreload() {
        if let running = preloadPreparation {
            preloadPreparation = nil
            // Unblocks the open; the preparation's own task closes the probe once the open has returned.
            running.probe.markClosed()
            running.task.cancel()
        }
        if let prepared = preparedNext {
            preparedNext = nil
            Self.discard(prepared.demuxer, token: prepared.item.token, observer: preloadPreparationObserverForTesting)
        }
        if let handover = audioJoinHandover {
            audioJoinHandover = nil
            // `load` and `stop` empty the AVPlayer queue themselves, so a refusal here changes nothing.
            var demuxer: Demuxer?
            if handover.hostKind == .avPlayer {
                audioAVPlayerHost?.removeQueuedNext()
            } else {
                demuxer = audioHost?.clearNextSource()
            }
            Self.discard(demuxer, token: handover.item.token, observer: preloadPreparationObserverForTesting)
        }
        preloadedNext = .none
    }

    /// Whether `AudioOutput` can take a new sample rate or channel layout without a flush.
    ///
    /// No. `AudioOutput` hands every buffer straight to one `AVSampleBufferAudioRenderer` and never looks at
    /// its format. The renderer configures the output for the format it was first fed, and its header says
    /// that when the content no longer matches, the client should flush and re-enqueue so the hardware is
    /// set up again (`AVSampleBufferAudioRendererOutputConfigurationDidChangeNotification`). Nothing here
    /// observes that, so a mid-stream change would play on the old configuration or flush itself (AE#549).
    nonisolated static let rendererAcceptsFormatChange = false

    /// An item on the bitstream route, on either side, loads at the end: IEC 61937 bursts across an
    /// in-stream join are unmeasured, and the receiver locks onto the stream again anyway.
    nonisolated static func preloadJoin(currentHost: AudioOnlyHostKind, nextHost: AudioOnlyHostKind,
                                        currentIsCustomOrLive: Bool, formatChange: Bool,
                                        rendererAcceptsFormatChange: Bool,
                                        currentSendsBitstream: Bool = false,
                                        nextMightSendBitstream: Bool = false) -> PreloadJoin {
        if currentIsCustomOrLive || currentHost != nextHost { return .fallback }
        if currentSendsBitstream || nextMightSendBitstream { return .fallback }
        // AVQueuePlayer builds a render chain per item, so only the FFmpeg host's shared renderer cares.
        if currentHost == .ffmpeg, formatChange, !rendererAcceptsFormatChange { return .fallback }
        return .gapless
    }

    nonisolated static func preloadAudioFormat(demuxer: Demuxer, streamIndex: Int32) -> PreloadAudioFormat? {
        guard streamIndex >= 0, let par = demuxer.stream(at: streamIndex)?.pointee.codecpar else { return nil }
        let layout = par.pointee.ch_layout
        let mask = layout.order == AV_CHANNEL_ORDER_NATIVE ? layout.u.mask : 0
        return PreloadAudioFormat(
            sampleRate: par.pointee.sample_rate,
            channelLayout: PreloadChannelLayout(channels: layout.nb_channels, mask: mask))
    }

    /// The same profile `load` opens with (probe budget, sequential origin, decryption, session headers).
    /// An item that brings its own headers opens with them instead of the session's store. The session's
    /// source byte store holds the playing item's bytes, and the next item is another source, so it opens
    /// without one (`LoadOptions.sharesSourceBytes`).
    func preloadOpenProfile(options: LoadOptions, itemHeaders: RequestHeaderStore?) -> DemuxerOpenProfile {
        let profile = playbackOpenProfile(options: options).withSourceByteStore(nil)
        return itemHeaders.map { profile.withRequestHeaders($0) } ?? profile
    }

    private func startPreparation(_ item: PreloadItem) {
        preloadPreparationCounter &+= 1
        let id = preloadPreparationCounter
        let probe = Demuxer()
        let currentHost: AudioOnlyHostKind = audioAVPlayerActive ? .avPlayer : .ffmpeg
        let currentIsCustomOrLive = customReader != nil || isLive
        let currentFormat = currentAudioOnlyFormat
        let options = loadedOptions
        // The running FFmpeg host builds the joined producer with the policy it got at load, which a speed
        // or route change that rebuilt nothing leaves behind the live one. Any other item loads fresh at
        // the end and meets the live policy there.
        let passthrough = currentHost == .ffmpeg ? (audioHost?.bitstreamPassthrough ?? bitstreamPolicy) : bitstreamPolicy
        let itemHeaders = item.httpHeaders.isEmpty ? nil : RequestHeaderStore(item.httpHeaders)
        let profile = preloadOpenProfile(options: options, itemHeaders: itemHeaders)
        let observer = preloadPreparationObserverForTesting
        if let reason = Self.preloadDeclineReason(url: item.url, options: options) {
            // No probe, no reopen and no warm. Each is one more request on an origin that takes one at a
            // time, and it would take the slot the playing item streams through. `load` opens it at the end.
            EngineLog.emit("[AetherEngine] preloadNext: \(reason), so the item loads at the end (join=fallback, token=\(item.token))", category: .engine)
            preparedNext = PreparedNext(
                item: item, hostKind: currentHost, join: .fallback, demuxer: nil, reopen: nil,
                audioStreamIndex: -1, sampleRate: 0, channelLayout: PreloadChannelLayout(channels: 0, mask: 0),
                requestHeaders: itemHeaders, audioTracks: [], description: .empty)
            preloadedNext = .ready(token: item.token, join: .fallback)
            resolveEndOfItemWait()
            return
        }
        let task = Task { @MainActor [weak self] in
            let outcome = await Self.probePreload(item: item, probe: probe, profile: profile, options: options,
                                                  passthrough: passthrough, observer: observer)
            #if DEBUG
            if let hook = self?.beforePreloadPreparationSettlesForTesting { await hook() }
            #endif
            guard let self, self.preloadPreparation?.id == id, !Task.isCancelled else {
                Self.discard(probe, token: item.token, observer: observer)
                return
            }
            self.preloadPreparation = nil
            guard outcome.opened, let route = outcome.route, outcome.audioStreamIndex >= 0,
                  let format = outcome.format else {
                EngineLog.emit("[AetherEngine] preloadNext failed: \(item.url.lastPathComponent) did not open as audio (token=\(item.token))", category: .engine)
                Self.discard(probe, token: item.token, observer: observer)
                self.preloadedNext = .failed(token: item.token)
                self.resolveEndOfItemWait()
                return
            }
            let formatChange = currentFormat != format
            let currentSendsBitstream = self.sessionSendsBitstream
            let bitstreamSide = currentSendsBitstream || route.mightSendBitstream
            let join = Self.preloadJoin(
                currentHost: currentHost, nextHost: route.hostKind,
                currentIsCustomOrLive: currentIsCustomOrLive, formatChange: formatChange,
                rendererAcceptsFormatChange: Self.rendererAcceptsFormatChange,
                currentSendsBitstream: currentSendsBitstream,
                nextMightSendBitstream: route.mightSendBitstream)
            let opensAtJoin = join == .gapless && route.hostKind == .ffmpeg
            let keepsDemuxer = opensAtJoin && Self.preloadKeepsOpenDemuxer(url: item.url)
            if !keepsDemuxer { Self.discard(probe, token: item.token, observer: observer) }
            let reopen = opensAtJoin && !keepsDemuxer
                ? PreloadReopen(url: item.url, httpHeaders: item.httpHeaders, profile: profile) : nil
            EngineLog.emit("[AetherEngine] preloadNext ready: codec=\(route.audioCodecID.rawValue) -> \(route.hostKind == .avPlayer ? "AVPlayer" : "FFmpeg")\(route.dispatchLogNote), \(format.sampleRate) Hz \(format.channelLayout.channels) ch, join=\(join)\(formatChange ? " (format differs from the playing item)" : "")\(bitstreamSide ? " (bitstream route, loads at the end)" : "") (token=\(item.token))", category: .engine)
            self.preparedNext = PreparedNext(
                item: item, hostKind: route.hostKind, join: join, demuxer: keepsDemuxer ? probe : nil, reopen: reopen,
                audioStreamIndex: outcome.audioStreamIndex, sampleRate: format.sampleRate,
                channelLayout: format.channelLayout, requestHeaders: itemHeaders, audioTracks: outcome.audioTracks,
                description: outcome.description)
            self.preloadedNext = .ready(token: item.token, join: join)
            if join == .fallback {
                observer?(.fallbackRewarmStarted(token: item.token))
                BlockingWork.detached(priority: .utility) {
                    _ = await AetherEngine.prewarm(url: item.url, httpHeaders: item.httpHeaders)
                }
            }
            // The current item ended while this ran, so no host can take the item any more.
            if let wait = self.endOfItemWait {
                if wait.generation == self.loadGeneration {
                    self.resolveEndOfItemWait()
                    return
                }
                self.endOfItemWait = nil
            }
            self.handPreparedNextToAudioHost()
        }
        preloadPreparation = PreloadPreparationHandle(id: id, item: item, probe: probe, task: task)
    }

    /// Why the preparation must not open a second reader on the item's origin, or nil when it may. The
    /// same rule every side reader follows (`atmosConfirmationDeclineReason`): an origin limited to one
    /// request at a time, or one the session declared sequential or held. A local file has no origin.
    nonisolated static func preloadDeclineReason(url: URL, options: LoadOptions) -> String? {
        guard !url.isFileURL else { return nil }
        return atmosConfirmationDeclineReason(
            originSerial: OriginRequestBudget.shared.requiresSerialRequests(url),
            sequentialOrigin: options.sequentialOrigin, heldSourceConnection: options.heldSourceConnection)
    }

    /// Whether a prepared demuxer may stay open until the join. Only for a local file: an open network
    /// reader keeps its pump running, reads up to `streamHighWaterDefault` ahead and holds an
    /// `OriginRequestBudget` ticket, which would take the playing item's uplink for the whole track.
    /// AVIOReader has no way to park a reader after its probe, so a network item reopens at the join.
    nonisolated static func preloadKeepsOpenDemuxer(url: URL) -> Bool {
        url.isFileURL
    }

    /// The audio stream a `load` of the item would start on: the session's language and object-audio
    /// preferences, no per-load override, else the container default.
    nonisolated static func preloadAudioStreamIndex(tracks: [TrackInfo], defaultIndex: Int32,
                                                    options: LoadOptions) -> Int32 {
        selectAudioIndex(
            tracks: tracks, override: nil, preferredLanguages: options.preferredAudioLanguages,
            prefersObjectAudio: prefersObjectAudio(options), rendersDTSX: options.rendersDTSXObjectAudio,
            prefersLossless: options.audioBridgeMode == .lossless, defaultIndex: defaultIndex) ?? defaultIndex
    }

    /// The warm, the open and the route check, all off the main actor. The open runs on the blocking
    /// executor, never on the playing host's demux queue, whose block does not return while it plays.
    private nonisolated static func probePreload(
        item: PreloadItem, probe: Demuxer, profile: DemuxerOpenProfile, options: LoadOptions,
        passthrough: BitstreamPassthroughPolicy, observer: (@Sendable (PreloadPreparationStep) -> Void)?
    ) async -> PreloadProbeOutcome {
        let failed = PreloadProbeOutcome(opened: false, route: nil, audioStreamIndex: -1, format: nil, audioTracks: [],
                                         description: .empty)
        observer?(.prewarmStarted(token: item.token))
        // Declines on its own when the origin has no free request slot, and does nothing for a file URL.
        _ = await prewarm(url: item.url, httpHeaders: item.httpHeaders)
        observer?(.prewarmFinished(token: item.token))
        guard !Task.isCancelled else { return failed }
        return await BlockingWork.detached(priority: .utility) { [probe] in
            observer?(.probeOpening(token: item.token, queue: String(cString: __dispatch_queue_get_label(nil))))
            do {
                try probe.open(url: item.url, extraHeaders: item.httpHeaders, profile: profile)
            } catch {
                return failed
            }
            let tracks = probe.audioTrackInfos()
            let index = preloadAudioStreamIndex(
                tracks: tracks, defaultIndex: probe.audioStreamIndex, options: options)
            let route = audioOnlyRoute(
                probe: probe, probeOpened: true, streamIndex: index, isCustomSource: false,
                url: item.url, preferred: options.preferredDecodePath, bitstreamPassthrough: passthrough)
            // The same reads `load` makes of its probe, so the crossing publishes what a load would.
            let description = PreloadItemDescription(
                metadata: probe.mediaMetadata(),
                chapterSource: probe.discTitleInfos().isEmpty ? probe.containerChapterSource() : nil,
                containerFormat: probe.containerFormatName)
            return PreloadProbeOutcome(
                opened: true, route: route, audioStreamIndex: index,
                format: preloadAudioFormat(demuxer: probe, streamIndex: index), audioTracks: tracks,
                description: description)
        }.value
    }

    private nonisolated static func discard(_ demuxer: Demuxer?, token: String,
                                            observer: (@Sendable (PreloadPreparationStep) -> Void)?) {
        guard let demuxer else {
            observer?(.discarded(token: token))
            return
        }
        demuxer.markClosed()
        BlockingWork.detached {
            demuxer.close()
            observer?(.discarded(token: token))
        }
    }

    /// A gapless item goes to the running host. The FFmpeg host continues into it at the current item's end
    /// of file and owns its demuxer from here on. The AVPlayer host queues it behind the current item.
    /// Either way `preparedNext` lets go of it and `audioJoinHandover` names it until the crossing.
    func handPreparedNextToAudioHost() {
        guard let prepared = preparedNext, prepared.join == .gapless, playbackBackend == .audio else { return }
        if prepared.hostKind == .avPlayer {
            guard audioAVPlayerActive, let host = audioAVPlayerHost else { return }
            preparedNext = nil
            let generation = loadGeneration
            audioJoinHandover = handover(for: prepared, generation: generation)
            let item = prepared.item
            // Empty item headers inherit the session's, as at the FFmpeg join.
            let headers = item.httpHeaders.isEmpty ? loadedOptions.httpHeaders : item.httpHeaders
            Task { @MainActor [weak self, weak host] in
                guard let self, let host, self.loadGeneration == generation,
                      self.audioJoinHandover?.item.token == item.token else { return }
                let nowPlaying = Self.itemNowPlaying(item)
            await host.enqueueNext(url: item.url, httpHeaders: headers,
                                   normalizationGainDB: item.normalizationGainDB,
                                   nowPlayingInfo: nowPlaying?.info,
                                   externalMetadata: nowPlaying?.externalMetadata)
            }
            return
        }
        guard !audioAVPlayerActive, let host = audioHost else { return }
        let origin: AudioNextSourceOrigin
        if let demuxer = prepared.demuxer {
            origin = .demuxer(demuxer)
        } else if let reopen = prepared.reopen {
            origin = .reopen(reopen)
        } else {
            return
        }
        preparedNext = nil
        guard host.setNextSource(origin, audioStreamIndex: prepared.audioStreamIndex,
                                 normalizationGainDB: prepared.item.normalizationGainDB,
                                 token: prepared.item.token) else {
            EngineLog.emit("[AetherEngine] AE#1288 the audio host refused the next item, it is committed to another (token=\(prepared.item.token))", category: .engine)
            return
        }
        audioJoinHandover = handover(for: prepared, generation: loadGeneration)
    }

    private func handover(for prepared: PreparedNext, generation: UInt64) -> AudioJoinHandover {
        AudioJoinHandover(
            item: prepared.item, hostKind: prepared.hostKind, generation: generation,
            format: PreloadAudioFormat(sampleRate: prepared.sampleRate, channelLayout: prepared.channelLayout),
            requestHeaders: prepared.requestHeaders, audioTracks: prepared.audioTracks,
            audioStreamIndex: prepared.audioStreamIndex, description: prepared.description)
    }

    /// The FFmpeg audio host's clock passed into the handed-over item, which the engine now describes.
    func audioHostCrossedIntoNext(_ host: AudioPlaybackHost) {
        guard audioHost === host, let handover = audioJoinHandover, handover.hostKind == .ffmpeg,
              handover.item.token == host.lastCrossedToken else {
            EngineLog.emit("[AetherEngine] AE#1288 crossing into \(host.lastCrossedToken ?? "nil") matches no handover", category: .engine)
            return
        }
        // Cleared first, so the advance's drop does not report the item that just started as discarded.
        audioJoinHandover = nil
        adoptCrossedItem(handover, hostDuration: host.duration)
        audioTracks = host.activeAudioTrackInfos
        activeAudioTrackIndex = host.activeAudioStreamIndex >= 0 ? Int(host.activeAudioStreamIndex) : nil
        activeAudioDecoder = Self.softwareAudioDecoderLabel(
            audioTracks: audioTracks, activeIndex: host.activeAudioStreamIndex, route: host.audioRoute)
        adoptCrossedNowPlaying(handover)
        refreshSoftwareNowPlaying()
        advanceToPreloaded(token: handover.item.token, generation: handover.generation)
    }

    /// The FFmpeg audio host built the handed-over item's producer and found it on another audio route than
    /// the item before it (`AudioPlaybackHost.joinKeepsOutputRoute`). The engine takes it back and stages it
    /// as a fallback, which `load` plays with the output set up for its route. A host that already committed
    /// refuses the take-back and refuses the join itself at the end of file.
    func audioHostNextItemJoinsAsFallback(_ host: AudioPlaybackHost, token: String?) {
        guard audioHost === host, let handover = audioJoinHandover, handover.hostKind == .ffmpeg,
              handover.item.token == token, case .ready(_, .gapless) = preloadedNext,
              withdrawHandedOverItem() else { return }
        EngineLog.emit("[AetherEngine] AE#1288 next item plays on another audio route; staged as a fallback (token=\(handover.item.token))", category: .engine)
        preparedNext = PreparedNext(
            item: handover.item, hostKind: .ffmpeg, join: .fallback, demuxer: nil, reopen: nil,
            audioStreamIndex: handover.audioStreamIndex, sampleRate: handover.format.sampleRate,
            channelLayout: handover.format.channelLayout, requestHeaders: handover.requestHeaders,
            audioTracks: handover.audioTracks, description: handover.description)
        preloadedNext = .ready(token: handover.item.token, join: .fallback)
    }

    /// The AVPlayer audio host's queue player moved on to the queued item. Its Now Playing came with the
    /// item, and the `MPNowPlayingSession` is the one the session started with.
    func audioAVPlayerHostCrossedIntoNext(_ host: AudioAVPlayerHost) {
        guard audioAVPlayerActive, audioAVPlayerHost === host, let handover = audioJoinHandover,
              handover.hostKind == .avPlayer else {
            EngineLog.emit("[AetherEngine] AE#1288 AVPlayer crossing matches no handover", category: .engine)
            return
        }
        audioJoinHandover = nil
        adoptCrossedItem(handover, hostDuration: host.duration)
        audioTracks = handover.audioTracks
        activeAudioTrackIndex = handover.audioStreamIndex >= 0 ? Int(handover.audioStreamIndex) : nil
        adoptCrossedNowPlaying(handover)
        advanceToPreloaded(token: handover.item.token, generation: handover.generation)
    }

    /// What both hosts' crossings change. From here on the session describes the handed-over item, with
    /// the values a `load` of it would have published from its probe.
    private func adoptCrossedItem(_ handover: AudioJoinHandover, hostDuration: Double) {
        // Reloads, the audio tap and the request headers read these, and they now mean the new item.
        loadedURL = handover.item.url
        // An item with its own headers brings its own store, which its reader already reads. It becomes
        // the session's, so `updateRequestHeaders` reaches that reader. Without headers the item inherits.
        if let store = handover.requestHeaders {
            setLoadedHTTPHeaders(handover.item.httpHeaders)
            sessionRequestHeaders = store
            relayCredentialRefusals(of: store)
        }
        // The old item's source bytes are no use to the new one. Its reader opened without a store, so the
        // fresh one serves what opens from here on (a reload, for example).
        makeSourceByteStoreIfShared(url: handover.item.url, options: loadedOptions)
        setLoadedNormalizationGain(handover.item.normalizationGainDB)
        // A host declared it for the item that ended. Left in place, the duration sink writes it back over
        // the new item's own whenever its host republishes a duration.
        clearLoadedDeclaredDuration()
        let description = handover.description
        metadata = description.metadata
        sourceContainerFormat = description.containerFormat
        // Before `duration`, whose observer republishes the chapters from this source. Set after it, the
        // list would show the old item's chapters for a moment.
        containerChapterSource = description.chapterSource
        if hostDuration > 0 { duration = hostDuration }
        republishMediaChapters()
    }

    /// The item's Now Playing replaces the previous item's. An item that brings neither part keeps the
    /// previous card, as the AVPlayer queue does with an item that carries none.
    private func adoptCrossedNowPlaying(_ handover: AudioJoinHandover) {
        currentAudioOnlyFormat = handover.format
        guard let nowPlaying = Self.itemNowPlaying(handover.item) else { return }
        setExternalMetadata(nowPlaying.externalMetadata)
        setAudioNowPlayingInfo(nowPlaying.info)
    }

    /// The Now Playing an item replaces the previous one with. When it brings one part only, the other is
    /// empty, so nothing of the previous item merges into its card. Nil when it brings neither.
    nonisolated static func itemNowPlaying(_ item: PreloadItem)
        -> (externalMetadata: [AVMetadataItem], info: [String: Any])? {
        guard item.externalMetadata != nil || item.nowPlayingInfo != nil else { return nil }
        return (item.externalMetadata ?? [], item.nowPlayingInfo ?? [:])
    }

    /// The AVPlayer host dropped a queued item that failed before it played. The slot says so, and the
    /// current item's end is an end.
    func audioAVPlayerHostQueuedItemFailed() {
        guard let handover = audioJoinHandover, handover.hostKind == .avPlayer else { return }
        audioJoinHandover = nil
        preloadedNext = .failed(token: handover.item.token)
    }

    /// Fires with the token of the preloaded item once the engine has moved to it. Fires after the
    /// item is playing, so `duration`, `metadata`, `mediaChapters`, `sourceContainerFormat`, the audio
    /// tracks, `activeAudioTrackIndex` and Now Playing already describe the new item.
    public var didAdvanceToPreloaded: AnyPublisher<String, Never> {
        didAdvanceSubject.eraseToAnyPublisher()
    }

    /// Fires with the token of the staged item when the engine could not load it at or after the end of
    /// the current item (its URL went stale, for example). The `.error` is published as for any failed
    /// load, and no `didAdvanceToPreloaded` follows. The host decides what plays next. Every other end
    /// that does not reach the staged item (a `.failed` or empty slot, a preparation that fails while the
    /// engine waits at the end) publishes `.ended` instead, and a preparation that fails while the
    /// current item still plays sends nothing.
    public var didFailAdvanceToPreloaded: AnyPublisher<String, Never> {
        didFailAdvanceSubject.eraseToAnyPublisher()
    }

    nonisolated static func endOfItemAction(for slot: PreloadState) -> EndOfItemAction {
        switch slot {
        case .none, .failed: return .publishEnded
        case .preparing: return .awaitPreparationThenAdvance
        case .ready(_, let join): return .advance(join)
        }
    }

    /// Clears the slot and sends the event. A host sink passes the `loadGeneration` it captured when it
    /// scheduled the advance. A `load` or `stop` since then bumped it, so the event is dropped and the
    /// host never hears about an item that was replaced.
    func advanceToPreloaded(token: String, generation: UInt64) {
        guard generation == loadGeneration else { return }
        switch preloadedNext {
        case .preparing(let t), .ready(let t, _), .failed(let t):
            guard t == token else { return }
        case .none:
            return
        }
        // The join has taken `preparedNext` by now if it needed it; whatever is left is dropped.
        dropPreload()
        didAdvanceSubject.send(token)
    }

    // MARK: - End of item

    private var stateIsError: Bool {
        if case .error = state { return true }
        return false
    }

    /// The item the slot names, wherever it is held (with a host, prepared, or still in preparation).
    var preloadSlotItem: PreloadItem? {
        audioJoinHandover?.item ?? preparedNext?.item ?? preloadPreparation?.item
    }

    /// The current item ended. Exactly one side advances. With a `.ready` or `.preparing` slot the engine
    /// does and `.ended` is never published. With an empty or `.failed` one the host does, as before.
    func handleEndOfItem() {
        switch Self.endOfItemAction(for: preloadedNext) {
        case .publishEnded:
            state = .ended
        case .advance(let join):
            // The host reached its end, so it did not take the item. That is a fallback, an item handed over
            // too late, or a gapless join the host refused (format at the join, failed reopen, no decoder).
            EngineLog.emit("[AetherEngine] AE#1288 end of item with a \(join) item ready; the engine loads it", category: .engine)
            startFallbackAdvance(resumesPlaying: state == .playing)
        case .awaitPreparationThenAdvance:
            EngineLog.emit("[AetherEngine] AE#1288 end of item while the next one is still preparing; waiting for it", category: .engine)
            endOfItemWait = EndOfItemWait(generation: loadGeneration, resumesPlaying: state == .playing)
            state = .loading
        }
    }

    /// The item left its end through a seek the engine did not make (see `NativeAVPlayerHost.onLeftEnd`).
    /// `.ended` is terminal for the engine's own calls, but here AVPlayer holds a playable position, so the
    /// state follows the transport again. The next end publishes `.ended` the usual way.
    func resumeAfterExternalSeekPastEnd(host: NativeAVPlayerHost, itemSeconds: Double) -> Bool {
        guard state == .ended else { return false }
        let resumed = Self.stateAfterLeavingEnd(transport: host.timeControlStatus)
        EngineLog.emit(
            "[AetherEngine] external seek off the end to item " + String(format: "%.2f", itemSeconds)
            + "s; .ended -> .\(resumed)",
            category: .engine)
        state = resumed
        return true
    }

    nonisolated static func stateAfterLeavingEnd(transport: AVPlayer.TimeControlStatus) -> PlaybackState {
        switch transport {
        case .playing: return .playing
        case .waitingToPlayAtSpecifiedRate: return .loading
        case .paused: return .paused
        @unknown default: return .paused
        }
    }

    /// A slot that was `.preparing` at the end of the item settled, or was emptied.
    func resolveEndOfItemWait() {
        guard let wait = endOfItemWait else { return }
        guard wait.generation == loadGeneration else {
            endOfItemWait = nil
            return
        }
        switch preloadedNext {
        case .preparing:
            return
        case .ready:
            endOfItemWait = nil
            // The item that ended is gone from its host, so even a gapless item opens through `load`.
            startFallbackAdvance(resumesPlaying: wait.resumesPlaying)
        case .none, .failed:
            endOfItemWait = nil
            state = .ended
        }
    }

    /// Records a `play()` or `pause()` that came while the engine waits for the next item. True when one
    /// was waiting, so the transport call has nothing else to do. The ended item cannot play again.
    func noteTransportDuringEndOfItemWait(playing: Bool) -> Bool {
        if let hop = fallbackAdvanceHop {
            if hop.generation == loadGeneration {
                fallbackAdvanceHop?.resumesPlaying = playing
                return true
            }
            fallbackAdvanceHop = nil
        }
        guard endOfItemWait != nil else { return false }
        guard endOfItemWait?.generation == loadGeneration else {
            endOfItemWait = nil
            return false
        }
        endOfItemWait?.resumesPlaying = playing
        return true
    }

    /// Loads the slot's item with the running session's options, its own headers (empty inherits) and its
    /// own gain, then sends the event. The item is taken before `load`, which empties the slot.
    func startFallbackAdvance(resumesPlaying: Bool) {
        guard let item = preloadSlotItem else {
            state = .ended
            return
        }
        let generation = loadGeneration
        fallbackAdvanceHop = FallbackAdvanceHop(generation: generation, token: item.token,
                                                resumesPlaying: resumesPlaying)
        Task { @MainActor [weak self] in
            #if DEBUG
            if let hook = self?.beforeFallbackAdvanceRunsForTesting { await hook() }
            #endif
            guard let self else { return }
            guard let hop = self.fallbackAdvanceHop, hop.generation == generation, hop.token == item.token,
                  self.loadGeneration == generation else {
                EngineLog.emit("[AetherEngine] AE#1288 fallback load of \(item.token) dropped, a stop or load came first", category: .engine)
                return
            }
            guard self.slotToken == item.token else {
                // Cancel and replace are refused during the hop, so this should not happen.
                EngineLog.emit("[AetherEngine] AE#1288 fallback load of \(item.token) dropped, the slot holds \(self.slotToken ?? "nothing") now", category: .engine)
                self.fallbackAdvanceHop = nil
                self.state = .ended
                return
            }
            self.fallbackAdvanceHop = nil
            var options = self.loadedOptions
            if !item.httpHeaders.isEmpty { options.httpHeaders = item.httpHeaders }
            options.normalizationGainDB = item.normalizationGainDB
            options.autoplay = hop.resumesPlaying
            // Described the item that ended, not this one.
            options.declaredDurationSeconds = nil
            // Staged before the load, which hands them to the host it builds.
            if let nowPlaying = Self.itemNowPlaying(item) {
                self.setExternalMetadata(nowPlaying.externalMetadata)
                self.setAudioNowPlayingInfo(nowPlaying.info)
            }
            do {
                _ = try await self.load(url: item.url, options: options)
            } catch is CancellationError {
                // A newer `load` or a `stop` took over, and with it the slot.
                return
            } catch {
                EngineLog.emit("[AetherEngine] AE#1288 the fallback load of the next item failed: \(error.localizedDescription) (token=\(item.token))", category: .engine)
                if self.preloadedNext == .none { self.preloadedNext = .failed(token: item.token) }
                if !self.stateIsError {
                    self.publishError(.sourceOpenFailed, "Failed to load: \(error.localizedDescription)", underlying: error)
                }
                // After the error, so a host that moves on with its own load replaces the error state.
                self.didFailAdvanceSubject.send(item.token)
                return
            }
            // Sent with nothing in between. The load returned on this actor, so its session is current.
            self.didAdvanceSubject.send(item.token)
        }
    }

    private var slotToken: String? {
        switch preloadedNext {
        case .preparing(let t), .ready(let t, _), .failed(let t): return t
        case .none: return nil
        }
    }

    /// A rebuild or reroute keeps the session but stops its host, and with it a handed-over item or a queued
    /// one. The slot's item is taken here and prepared again once the rebuilt host runs. The slot keeps
    /// naming it as `.preparing` in between. Nil when the slot holds nothing to carry, or an outer rebuild
    /// already carries it.
    func takePreloadAcrossRebuild() -> PreloadItem? {
        guard let item = preloadSlotItem else { return nil }
        dropPreload()
        preloadedNext = .preparing(token: item.token)
        return item
    }

    func restorePreloadAfterRebuild(_ item: PreloadItem) {
        // A host call since the take replaced or emptied the slot; that call wins.
        guard preloadedNext == .preparing(token: item.token), preloadPreparation == nil,
              preparedNext == nil, audioJoinHandover == nil else { return }
        preloadedNext = .none
        if stateIsError {
            preloadedNext = .failed(token: item.token)
            return
        }
        EngineLog.emit("[AetherEngine] AE#1288 the session was rebuilt; preparing the next item again (token=\(item.token))", category: .engine)
        preloadNext(item)
    }
}
