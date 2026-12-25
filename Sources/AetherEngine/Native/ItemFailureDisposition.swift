import Foundation

/// Which AVPlayerItem signal a host is asking about (AE#1151).
public enum ItemFailureEvent: Sendable, Hashable {
    /// `AVPlayerItem.status` turned `.failed`.
    case statusFailed
    /// `AVPlayerItem.failedToPlayToEndTimeNotification` arrived. The item's status can still read
    /// `.readyToPlay` then.
    case failedToPlayToEnd
}

/// What the engine does with a failure of the item it is playing (AE#1151).
///
/// A host that watches `currentAVPlayer`'s items sees a failure at the same moment the engine does,
/// often a millisecond earlier. Ask `AetherEngine.failureDisposition(of:event:)` from that handler to
/// learn whether the failure is yours to act on. Only `.notCurrentItem` is: in every other case the
/// engine ends the failure itself, either with a recovered item or with `state = .error`.
public enum ItemFailureDisposition: Sendable, Equatable {
    /// The engine took the failure over and recovers in place: a reload, a fallback playlist, a 2D
    /// rebuild or the software path. A new item follows, or `state = .error` if the recovery fails.
    case absorbed(Reason)
    /// The engine waits a few seconds for the player to recover by itself, then either clears the
    /// failure or recovers or publishes `state = .error`.
    case confirming
    /// The engine publishes the failure as `state = .error`.
    case surfaced
    /// The item is not the one the engine is playing (it was replaced already, or the session plays
    /// on the software path). Nothing follows from the engine for it.
    case notCurrentItem

    public enum Reason: Sendable, Equatable {
        /// The startup readiness gate holds the item and decides between a master reload, a fallback
        /// playlist and a terminal error.
        case readinessGate
        /// The display refused the HDR or Dolby Vision master, or an AirPlay receiver refused the master
        /// (AE#1356); the engine serves the media playlist.
        case displayRejection
        /// The origin refused the native mount; the engine's own live ingest takes the session.
        case originRefusal
        /// The system refused a 3D presentation; the engine rebuilds the session in 2D.
        case stereoRefusal
        /// AVFoundation refused the media; the engine's own decoder takes the session.
        case softwarePath
    }
}

/// The host's verdict on one failure, decided once per item and event and shared by the host's own
/// handler and `failureDisposition(of:event:)`, so both read the same answer whichever runs first.
enum ItemFailureRoute: Equatable {
    case readinessGate
    case originRefusal
    case displayRejection(code: Int)
    /// AE#1356: the AirPlay receiver refused the master; the engine hands it the media playlist.
    case receiverRefusal(code: Int)
    case stereoRefusal
    case softwarePath
    case surface
    /// A failure after playback was established: the 5 s deferred confirmation.
    case confirmAfterPlayback
    /// A loopback death after the first frame, counted for the #93 revive escalation.
    case reviveEndFailure
    /// A loopback death before the first frame outside the readiness gate (AE#1151): confirmed after
    /// the deferred window, then handled like a startup failure.
    case confirmStartupEndFailure

    var disposition: ItemFailureDisposition {
        switch self {
        case .readinessGate: return .absorbed(.readinessGate)
        case .originRefusal: return .absorbed(.originRefusal)
        case .displayRejection, .receiverRefusal: return .absorbed(.displayRejection)
        case .stereoRefusal: return .absorbed(.stereoRefusal)
        case .softwarePath: return .absorbed(.softwarePath)
        case .surface: return .surfaced
        case .confirmAfterPlayback, .reviveEndFailure, .confirmStartupEndFailure: return .confirming
        }
    }
}
