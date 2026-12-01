import Foundation

/// A native session the engine rebuilt on the software path because AVPlayer refused its media
/// (AE#561), published through `AetherEngine.softwarePathEscalations` the moment the rebuild is
/// taken (AE#629).
///
/// The failure it carries is the one the engine absorbed instead of surfacing, so a host with a
/// fallback ladder of its own can count it, log it, or decline the next one through
/// `LoadOptions.escalatesToSoftwarePath`. If the rebuild then fails, that failure arrives as `.error`
/// the usual way; if it succeeds, `videoRoute` moves to `.software`.
public struct SoftwarePathEscalationEvent: Sendable, Equatable {
    /// The failure the rebuild absorbed. `kind` is `.nativeItemFailed`; a failure the engine
    /// inferred from a frozen position across its own revives carries no underlying code.
    public let absorbedFailure: PlaybackErrorInfo
    /// Where the session was when the native path gave up, in seconds: the position the rebuild
    /// resumes at, which during a mount is the one the mount was handed rather than AVPlayer's clock.
    public let positionSeconds: Double
    /// True when a `load()` was still waiting on this session's startup. That `load()` keeps waiting
    /// across the rebuild and returns when the rebuilt session is up, instead of throwing the
    /// `CancellationError` a load superseded by the host would throw.
    public let duringStartup: Bool

    public init(absorbedFailure: PlaybackErrorInfo, positionSeconds: Double, duringStartup: Bool) {
        self.absorbedFailure = absorbedFailure
        self.positionSeconds = positionSeconds
        self.duringStartup = duringStartup
    }
}

/// The last rung under a native session AVPlayer will not play: hand the source to the engine's own
/// decoder instead of ending the session (AE#561).
///
/// Every recovery above this one reloads the SAME item against the SAME bytes: the #93 revive
/// reloads at the position that died, and the stage-2 chain refills the same segment. That is the
/// right answer to a transient, and no answer at all to a segment AVPlayer refuses on its merits,
/// which is what a damaged source produces. The reporter's capture shows the shape exactly: the
/// item dies with `-19602`, the reload lands on the same segment, and the replacement item dies on
/// it 62 ms later.
///
/// `SoftwarePlaybackHost` decodes with libavcodec, which answers a sample Apple's parser rejects by
/// skipping one frame, and it reads the demuxer directly rather than the loopback HLS the native
/// path is served over, so it also steps around a local-server wedge. One escalation per session,
/// because a second one could only repeat the first.
enum SoftwarePathEscalation {

    /// What the host hands the engine when it would otherwise surface a terminal failure.
    struct Request: Equatable, Sendable {
        /// The failure that prompted it, carried so the engine's log names the real cause.
        let domain: String
        let code: Int
        let message: String
        /// Where the session was, so the rebuild lands where the viewer was watching.
        let positionSeconds: Double
    }

    /// One session's single escalation, shared with the mount-time closure the host reads.
    ///
    /// A reference type because the host's probe is `@Sendable` and the latch it has to see lives on
    /// the engine. `take()` is what spends it, so two failures arriving together cannot both rebuild.
    final class Budget: @unchecked Sendable {
        private let lock = NSLock()
        private var spent = false

        var isSpent: Bool {
            lock.lock(); defer { lock.unlock() }
            return spent
        }

        /// True when this call took the escalation, false when it was already gone.
        func take() -> Bool {
            lock.lock(); defer { lock.unlock() }
            if spent { return false }
            spent = true
            return true
        }
    }

    /// What the session can still offer, answered by the engine because the host owns none of it.
    struct Availability: Equatable, Sendable {
        /// This session has spent its one escalation already.
        let alreadyEscalated: Bool
        /// The path the session is running on.
        let preferredDecodePath: DecodePath
        /// The remote-HLS bypass, where the engine decodes nothing at all.
        let nativeRemoteHLS: Bool
        /// `LoadOptions.escalatesToSoftwarePath`: false when the host re-plans a failing title itself.
        var hostAllowsEscalation: Bool = true
        /// AE#990: the bypass is playing a finite playlist, the one shape with an ingest to land on.
        var finitePlaylist: Bool = false
        /// The session can be rebuilt in place. A non-seekable custom source (a live ingest, a host's
        /// forward-only reader) refuses every rebuild, so the rung is not on offer (audit LOAD-204).
        var rebuildPossible: Bool = true
    }

    /// The rebuild a still-waiting `load()` hands its wait to (AE#629). `supersededGeneration` is the
    /// load generation the rebuild's teardown ended, so only the load that owned it can follow.
    struct Takeover {
        let supersededGeneration: UInt64
        let rebuild: Task<Void, Error>
        /// The claim runs immediately before the rebuild's own `stopInternal`, which moves the generation by one.
        var rebuildGeneration: UInt64 { supersededGeneration &+ 1 }
    }

    /// The domain of a media failure, i.e. AVFoundation could not make sense of what it was served.
    static let mediaErrorDomain = "CoreMediaErrorDomain"
    static let videoConfigurationErrorDomain = "AetherEngine.VideoConfiguration"

    /// AE#627: a live join that read video for the whole keyframe wait and found no picture the native
    /// route can open a segment on (a feed without IDRs or recovery points, or with gradual refresh
    /// only). Like a CoreMedia failure it is a verdict on the media, and libavcodec starts on such a
    /// stream by decoding through it.
    static let liveJoinErrorDomain = "AetherEngine.LiveJoin"

    /// An H.264 HDR session playing the media playlist to a panel in SDR on a platform where AVPlayer's
    /// conversion of it is wrong (`h264HDRMediaPlaylistGoesToSoftware`). A verdict on what the native route
    /// does with this source on this display, which the software host, drawing its own tagged buffers, does
    /// not share.
    static let h264HDRMediaPlaylistErrorDomain = "AetherEngine.H264HDRMediaPlaylist"

    /// Whether AVPlayer shows an H.264 HDR source wrongly when it plays the media playlist to a panel in
    /// SDR. Measured on an Apple TV 4K (A10X) with an H.264 Main PQ film after `-11848`: SSIM 0.82 against
    /// the source, where the same film on a Mac reads 0.95. The software path on the same box reads 0.87,
    /// against 0.54 on the media playlist with the same judge. Only tvOS was measured, so only tvOS answers
    /// yes; HEVC and AV1 HDR keep the media playlist everywhere.
    #if os(tvOS)
    static let mediaPlaylistMisconvertsH264HDR = true
    #else
    static let mediaPlaylistMisconvertsH264HDR = false
    #endif

    /// What a native session is serving, read when the route has settled or after a fallback.
    struct MediaPlaylistRoute: Equatable, Sendable {
        let isH264: Bool
        let sourceIsHDR: Bool
        let servingMasterPlaylist: Bool
        /// The panel is known to be in SDR: a display refused this session's HDR master
        /// (`masterRefusedByDisplay`), an earlier refusal is latched for the process (`panelRefusedHDRMaster`),
        /// or the display is not eligible for HDR. Not the FEL fold gate's flag, which a playlist parse
        /// failure also clears and which starts false on a box locked to HDR output.
        let panelKnownInSDR: Bool
    }

    /// `MediaPlaylistRoute.panelKnownInSDR` from what the engine knows. An unknown display (`nil`) is not
    /// evidence of SDR.
    static func panelKnownInSDR(masterRefusedByDisplay: Bool, refusalLatched: Bool,
                                displayEligibleForHDR: Bool?) -> Bool {
        masterRefusedByDisplay || refusalLatched || displayEligibleForHDR == false
    }

    /// Whether the session moves to the software path instead of staying on the media playlist. Decided on
    /// the state that shows the wrong colours, not on how the session got there: a refusal in this session,
    /// a refusal latched by an earlier title (`panelRefusedHDRMaster`) and a display that never took HDR all
    /// leave an H.264 HDR source on the media playlist to a panel in SDR.
    static func h264HDRMediaPlaylistGoesToSoftware(
        _ route: MediaPlaylistRoute,
        mediaPlaylistMisconverts: Bool = mediaPlaylistMisconvertsH264HDR
    ) -> Bool {
        mediaPlaylistMisconverts && route.isH264 && route.sourceIsHDR
            && !route.servingMasterPlaylist && route.panelKnownInSDR
    }

    /// Whether a failed native item is worth handing to the engine's own decoder.
    ///
    /// The domain is the discriminator. A CoreMedia failure is a verdict on the MEDIA, which is the
    /// one thing a second decoder can disagree with. A URL-loading failure is a verdict on the
    /// SOURCE, which both paths read through the same reader, so escalating one would only spend a
    /// rebuild to fail the same way a few seconds later. Nil availability means no engine answered,
    /// which is never a reason to swallow a failure.
    static func shouldEscalate(errorDomain: String?, availability: Availability?) -> Bool {
        guard let availability, !availability.alreadyEscalated else { return false }
        // AE#629: a host with its own fallback ladder needs the failure, not a rescue it cannot see.
        guard availability.hostAllowsEscalation else { return false }
        guard availability.rebuildPossible else { return false }
        // Already there, or the host asked for a path this cannot improve on.
        guard availability.preferredDecodePath == .automatic else { return false }
        // The bypass decodes nothing itself. AE#990: a finite playlist's rebuild re-runs the load with
        // `.software`, which takes the seekable TS ingest when the playlist is MPEG-TS and otherwise
        // mounts AVPlayer once more, whose failure then surfaces. A live one has its own reroutes.
        guard !availability.nativeRemoteHLS || availability.finitePlaylist else { return false }
        return errorDomain == mediaErrorDomain || errorDomain == liveJoinErrorDomain
            || errorDomain == videoConfigurationErrorDomain || errorDomain == h264HDRMediaPlaylistErrorDomain
    }
}
