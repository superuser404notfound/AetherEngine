import Foundation
import AVFoundation
import Combine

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
            preloadedNext = .failed(token: item.token)
            return
        }
        preloadedNext = .preparing(token: item.token)
    }

    /// Drops the preloaded item. Safe to call at any time.
    public func cancelPreloadedNext() {
        preloadedNext = .none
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
        preloadedNext = .none
        didAdvanceSubject.send(token)
    }
}
