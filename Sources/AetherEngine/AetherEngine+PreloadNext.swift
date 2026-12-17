import Foundation
import AVFoundation
import Combine
import AetherLibavcodec

/// The next track of an audio-only playlist, handed to the engine while the current one still plays.
public struct PreloadItem: @unchecked Sendable {
    public var url: URL
    public var httpHeaders: [String: String]
    public var normalizationGainDB: Double?
    public var nowPlayingInfo: [String: any Sendable]?
    public var externalMetadata: [AVMetadataItem]?
    /// Echoed back in `preloadedNext` and `didAdvanceToPreloaded` so the host can tell its items apart.
    public var token: String

    public init(url: URL, token: String, httpHeaders: [String: String] = [:],
                normalizationGainDB: Double? = nil, nowPlayingInfo: [String: any Sendable]? = nil,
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
}

/// The preparation in flight. `probe` is marked closed on cancel; the task itself closes it once its
/// open has returned, so a close never races an open that is still blocking.
struct PreloadPreparationHandle {
    let id: UInt64
    let token: String
    let probe: Demuxer
    let task: Task<Void, Never>
}

/// What the off-main half of a preparation found.
private struct PreloadProbeOutcome: @unchecked Sendable {
    let opened: Bool
    let route: AudioOnlyRouteDecision?
    let audioStreamIndex: Int32
    let format: PreloadAudioFormat?
}

/// A next item handed to the FFmpeg audio host. `generation` is the `loadGeneration` at the handover,
/// so a crossing after a newer load or a stop advances nothing.
struct AudioJoinHandover {
    let item: PreloadItem
    let generation: UInt64
    let format: PreloadAudioFormat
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
    public func preloadNext(_ item: PreloadItem) {
        guard playbackBackend == .audio, !isLive, customReader == nil else {
            EngineLog.emit("[AetherEngine] preloadNext refused: not an audio-only VOD session (token=\(item.token))", category: .engine)
            dropPreload()
            preloadedNext = .failed(token: item.token)
            return
        }
        dropPreload()
        preloadedNext = .preparing(token: item.token)
        startPreparation(item)
    }

    /// Drops the preloaded item. Safe to call at any time.
    public func cancelPreloadedNext() {
        dropPreload()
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
            Self.discard(audioHost?.clearNextSource(), token: handover.item.token,
                         observer: preloadPreparationObserverForTesting)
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

    nonisolated static func preloadJoin(currentHost: AudioOnlyHostKind, nextHost: AudioOnlyHostKind,
                                        currentIsCustomOrLive: Bool, formatChange: Bool,
                                        rendererAcceptsFormatChange: Bool) -> PreloadJoin {
        if currentIsCustomOrLive || currentHost != nextHost { return .fallback }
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

    private func startPreparation(_ item: PreloadItem) {
        preloadPreparationCounter &+= 1
        let id = preloadPreparationCounter
        let probe = Demuxer()
        let currentHost: AudioOnlyHostKind = audioAVPlayerActive ? .avPlayer : .ffmpeg
        let currentIsCustomOrLive = customReader != nil || isLive
        let currentFormat = currentAudioOnlyFormat
        let options = loadedOptions
        // The same profile `load` opens with (probe budget, sequential origin, decryption, session headers).
        let profile = playbackOpenProfile(options: options)
        let observer = preloadPreparationObserverForTesting
        let task = Task { @MainActor [weak self] in
            let outcome = await Self.probePreload(item: item, probe: probe, profile: profile, options: options,
                                                  observer: observer)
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
                return
            }
            let formatChange = currentFormat != format
            let join = Self.preloadJoin(
                currentHost: currentHost, nextHost: route.hostKind,
                currentIsCustomOrLive: currentIsCustomOrLive, formatChange: formatChange,
                rendererAcceptsFormatChange: Self.rendererAcceptsFormatChange)
            let opensAtJoin = join == .gapless && route.hostKind == .ffmpeg
            let keepsDemuxer = opensAtJoin && Self.preloadKeepsOpenDemuxer(url: item.url)
            if !keepsDemuxer { Self.discard(probe, token: item.token, observer: observer) }
            let reopen = opensAtJoin && !keepsDemuxer
                ? PreloadReopen(url: item.url, httpHeaders: item.httpHeaders, profile: profile) : nil
            EngineLog.emit("[AetherEngine] preloadNext ready: codec=\(route.audioCodecID.rawValue) -> \(route.hostKind == .avPlayer ? "AVPlayer" : "FFmpeg")\(route.dispatchLogNote), \(format.sampleRate) Hz \(format.channelLayout.channels) ch, join=\(join)\(formatChange ? " (format differs from the playing item)" : "") (token=\(item.token))", category: .engine)
            self.preparedNext = PreparedNext(
                item: item, hostKind: route.hostKind, join: join, demuxer: keepsDemuxer ? probe : nil, reopen: reopen,
                audioStreamIndex: outcome.audioStreamIndex, sampleRate: format.sampleRate,
                channelLayout: format.channelLayout)
            self.preloadedNext = .ready(token: item.token, join: join)
            self.handPreparedNextToAudioHost()
        }
        preloadPreparation = PreloadPreparationHandle(id: id, token: item.token, probe: probe, task: task)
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
            defaultIndex: defaultIndex) ?? defaultIndex
    }

    /// The warm, the open and the route check, all off the main actor. The open runs on the blocking
    /// executor, never on the playing host's demux queue, whose block does not return while it plays.
    private nonisolated static func probePreload(
        item: PreloadItem, probe: Demuxer, profile: DemuxerOpenProfile, options: LoadOptions,
        observer: (@Sendable (PreloadPreparationStep) -> Void)?
    ) async -> PreloadProbeOutcome {
        let failed = PreloadProbeOutcome(opened: false, route: nil, audioStreamIndex: -1, format: nil)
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
            let index = preloadAudioStreamIndex(
                tracks: probe.audioTrackInfos(), defaultIndex: probe.audioStreamIndex, options: options)
            let route = audioOnlyRoute(
                probe: probe, probeOpened: true, streamIndex: index, isCustomSource: false,
                url: item.url, preferred: options.preferredDecodePath)
            return PreloadProbeOutcome(
                opened: true, route: route, audioStreamIndex: index,
                format: preloadAudioFormat(demuxer: probe, streamIndex: index))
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

    /// A gapless FFmpeg item goes to the running FFmpeg audio host, which continues into it at the current
    /// item's end of file. The host owns its demuxer from here on, so `preparedNext` lets go of it.
    func handPreparedNextToAudioHost() {
        guard let prepared = preparedNext, prepared.join == .gapless, prepared.hostKind == .ffmpeg,
              playbackBackend == .audio, !audioAVPlayerActive, let host = audioHost else { return }
        let origin: AudioNextSourceOrigin
        if let demuxer = prepared.demuxer {
            origin = .demuxer(demuxer)
        } else if let reopen = prepared.reopen {
            origin = .reopen(reopen)
        } else {
            return
        }
        preparedNext = nil
        host.setNextSource(origin, audioStreamIndex: prepared.audioStreamIndex,
                           normalizationGainDB: prepared.item.normalizationGainDB)
        audioJoinHandover = AudioJoinHandover(
            item: prepared.item, generation: loadGeneration,
            format: PreloadAudioFormat(sampleRate: prepared.sampleRate, channelLayout: prepared.channelLayout))
    }

    /// The FFmpeg audio host's clock passed into the handed-over item: the engine now describes it.
    func audioHostCrossedIntoNext(_ host: AudioPlaybackHost) {
        guard audioHost === host, let handover = audioJoinHandover else { return }
        if host.duration > 0 { duration = host.duration }
        audioTracks = host.activeAudioTrackInfos
        activeAudioDecoder = Self.softwareAudioDecoderLabel(
            audioTracks: audioTracks, activeIndex: host.activeAudioStreamIndex, route: host.audioRoute)
        currentAudioOnlyFormat = handover.format
        if let metadata = handover.item.externalMetadata { setExternalMetadata(metadata) }
        if let info = handover.item.nowPlayingInfo { setAudioNowPlayingInfo(info.mapValues { $0 as Any }) }
        refreshSoftwareNowPlaying()
        advanceToPreloaded(token: handover.item.token, generation: handover.generation)
    }

    /// Fires with the token of the preloaded item once the engine has moved to it. Fires after the
    /// item is playing, so `duration`, `metadata` and the track lists already describe the new item.
    public var didAdvanceToPreloaded: AnyPublisher<String, Never> {
        didAdvanceSubject.eraseToAnyPublisher()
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
}
