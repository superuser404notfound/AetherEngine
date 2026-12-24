import Foundation

/// Outcome of one startup-readiness attempt: did the freshly (re)loaded item reach a playable state,
/// die, or run out the settle window without doing either?
enum StartupReadiness: Sendable, Equatable {
    /// The item produced a non-zero presentation size or actually started playing (hasEverPlayed).
    case ready
    /// `item.status == .failed` (e.g. -11819 "Cannot Complete Action" / -11868 cold DV handshake).
    case dead
    /// The settle window elapsed with the item neither ready nor failed, but with media already loaded:
    /// the silent 0-track park (`AVPlayerWaitingWithNoItemToPlayReason`, `asset.tracks` empty), i.e. the
    /// cold DV/HDCP decode failure the gate was written for.
    case timedOut
    /// The settle window elapsed with 0 tracks AND no media loaded yet: the master's first segment has
    /// not been served, not a decode failure. Resuming into the tail (AetherEngine#169) anchors the
    /// master on the final segment, still being produced over a slow link; treating this as a cold
    /// failure would reload and fall back to the media playlist, needlessly dropping DV. The gate waits
    /// for the first segment's data (bounded) before judging the master dead.
    case awaitingData
}

/// Terminal failure thrown when the readiness gate exhausts the master budget and has no media
/// fallback. Routes through `load()`'s catch so the host surfaces a real error instead of the item
/// sitting failed-but-silent (its startup failure was consumed while the gate held it).
struct StartupGateFailure: LocalizedError {
    let message: String
    /// AE#1356: set when the last item died of the AirPlay receiver's refusal, which has its own kind.
    var receiverRefusal: PlaybackErrorInfo? = nil
    var errorDescription: String? { message }
}

/// The gate's next move after one attempt.
enum StartupGateAction: Sendable, Equatable {
    /// Item is playable; stop the gate and keep playing.
    case proceed
    /// Reload the master with a fresh asset and try again (the failed cold attempt warmed the link).
    case reloadMaster
    /// Master is not recovering; reload the media playlist once (HDR10 base, no DV upgrade).
    case fallBackToMedia
    /// The first segment has not been served yet (slow production over a slow link); keep the current
    /// master and keep waiting rather than misreading unstarted production as a decode failure.
    case keepAwaitingData
    /// Nothing left to try (no media URL, or already fell back); surface a terminal failure.
    case giveUp
}

/// Pure decision for the DV/HDR cold-start readiness gate (Sodalite #35). A DV master (P7 signalled as
/// P8.1, or any HDR master) instantiated while the HDMI DV/HDCP decode path is still warming right after
/// an SDR->HDR panel switch resolves to zero playable tracks (silent park) or fails
/// `AVFoundationErrorDomain -11819` "Cannot Complete Action". Neither is a -11868/-11848 display
/// rejection, so the reactive `MasterFallbackDecision` path never fires and the startup surfaces
/// "Playback stopped"; a second launch "just works" because the failed attempt warmed the link.
///
/// This gate reloads the master a bounded number of times (each fresh asset re-probes the now-warmer
/// link), then falls back to the media playlist, so a cold DV resume can never hang forever on 0 tracks.
/// Kept pure and separate (matching `MasterFallbackDecision` / `ItemDeathReviveGate`) so the state
/// machine is testable offline; the AVFoundation-facing polling and reloads live in `AetherEngine`.
enum StartupReadinessGate {

    /// Master attempts before falling back to media. Attempt 1 is the item the load path already
    /// created; the remainder are fresh reloads that re-probe the warming link. Two total.
    static let masterAttempts = 2

    /// How many consecutive `awaitingData` settle windows the gate rides while the first segment is still
    /// being produced, before giving up and treating it as a cold failure. At `startupGateReloadSeconds`
    /// (3 s) per round this is ~24 s of patience: comfortably longer than a slow-link final-segment
    /// production (reopen + a ~4 s / ~12 MB fetch), yet bounded so a genuinely wedged producer still
    /// falls through to reload/fallback instead of waiting forever.
    static let maxDataWaitRounds = 8

    /// What the media playlist gives up against the master, for the gate's fallback line. Only a
    /// master with DV in `SUPPLEMENTAL-CODECS` has an HDR10 base under a DV upgrade. A Profile 5
    /// master (`dvh1.05`, no base) or a plain HDR10 one plays the same video from the media playlist,
    /// and the old wording claimed an HDR10 base that P5 does not have (AE#1143 retest).
    static func mediaFallbackLoss(masterCarriesSupplementalCodecs: Bool) -> String {
        masterCarriesSupplementalCodecs
            ? "HDR10 base; DV upgrade and subtitle renditions dropped this session"
            : "same video; subtitle renditions dropped this session"
    }

    /// Classify a settle-window timeout: no media loaded means the first segment has not been served
    /// (slow production, `awaitingData`); media loaded but still 0 tracks is the cold decode park
    /// (`timedOut`).
    static func timeoutOutcome(hasLoadedMedia: Bool) -> StartupReadiness {
        hasLoadedMedia ? .timedOut : .awaitingData
    }

    /// Decide the next action after `attempt` master attempts (1-based) produced `outcome`.
    /// `dataWaitRounds` counts the consecutive `awaitingData` windows already ridden this gate run.
    /// `productionFinished` reports pump liveness (AE#169 round 3): the data-wait exists for a
    /// first segment still being produced; production that already exited with nothing served can
    /// never satisfy it, so riding the rounds is pure false hope.
    ///
    /// AE#1143: `refusedByDisplay` means the item failed with a display rejection, the -11868/-11848
    /// pair or the withheld I-frame playlist that stands in for it. That is an answer, not a warm-up:
    /// the #35 cold start fails with -11819 or parks silently, and a reload of the same master onto
    /// the same panel was measured refusing again 3 s later. So it skips the data-wait and the reload.
    ///
    /// AE#1356: `refusedByReceiver` is the same kind of answer from an AirPlay receiver (-11870).
    static func nextAction(
        outcome: StartupReadiness,
        attempt: Int,
        masterAttempts: Int = masterAttempts,
        masterAlreadyFellBack: Bool,
        hasMediaFallbackURL: Bool,
        dataWaitRounds: Int = 0,
        maxDataWaitRounds: Int = maxDataWaitRounds,
        productionFinished: Bool = false,
        refusedByDisplay: Bool = false,
        refusedByReceiver: Bool = false
    ) -> StartupGateAction {
        // Ahead of `.ready`: a refusing receiver can flicker to .playing, which latches as ready.
        if outcome == .ready, !refusedByReceiver { return .proceed }
        if refusedByDisplay || refusedByReceiver {
            return !masterAlreadyFellBack && hasMediaFallbackURL ? .fallBackToMedia : .giveUp
        }
        // First segment not served yet: keep the current master (DV preserved) and keep waiting, bounded
        // by the data-wait budget. Only once the budget is spent, or production has provably exited
        // without serving anything (AE#169 round 3), does an unstarted first segment fall through to
        // the cold-failure reload/fallback below (a genuinely wedged producer still terminates).
        if outcome == .awaitingData && dataWaitRounds < maxDataWaitRounds && !productionFinished {
            return .keepAwaitingData
        }
        if attempt < masterAttempts { return .reloadMaster }
        if !masterAlreadyFellBack && hasMediaFallbackURL { return .fallBackToMedia }
        return .giveUp
    }
}
