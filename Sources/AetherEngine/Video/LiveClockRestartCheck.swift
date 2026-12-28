import CryptoKit
import Foundation

/// Tells the two things a live MPEG-TS source can mean by starting its 33-bit clock again from zero.
///
/// An origin that restarted its stream sends media this session has already played, under new
/// timestamps (#405). A source that carries on with new media restarts its clock the same way: at a
/// file boundary on a channel made of files, or in the middle of a program when the origin's encoder
/// or muxer starts again. The timestamps are the same in both cases, so the pictures decide: three
/// different keyframes in a row behind the restart that repeat three played in a row before it are a
/// replay, and anything else is new media.
///
/// Fewer prove nothing. Files often open on the same black picture or station ident, and the keyframes of
/// a still picture are all the same, or two that alternate: x264 flips `idr_pic_id` on every IDR. The first
/// keyframes may be unknown in a real replay, when the origin starts before the place where this session
/// joined.
///
/// Keyframes behind the restart are compared with those from before it only, never with each other.
///
/// Pump-thread-only. It keeps digests of the latest keyframes, never their payloads.
struct LiveClockRestartCheck {
    /// Keyframes remembered. At a keyframe every 0.5 s that is over a minute of source, and an
    /// origin that restarts from its buffer goes back seconds, not minutes.
    static let rememberedKeyframes = 128
    /// Keyframes behind a restart that are compared with the ones played before it.
    static let followedKeyframes = 16
    /// Different keyframes in a row that have to repeat.
    static let keyframesThatProve = 3

    private var order: [SHA256.Digest] = []
    private var next = 0
    /// When each remembered keyframe was played last, counted in keyframes.
    private var playedAt: [SHA256.Digest: Int] = [:]
    private var played = 0
    private var followed = LiveClockRestartCheck.followedKeyframes
    /// The keyframes in a row that matched last, and where the latest of them was played.
    private var run: [SHA256.Digest] = []
    private var runEnd = 0
    /// Accepted while a restart was still being compared. They join the history when that is over.
    private var held: [SHA256.Digest] = []

    /// The clock restarted. The keyframes from here on are compared.
    mutating func restartSeen() {
        releaseHeld()
        followed = 0
        run.removeAll()
    }

    /// Whether this keyframe, one behind a restart that the pump is about to accept, proves a replay. Call it
    /// before `remember(keyframe:)`.
    mutating func repeatsPlayedMedia(keyframe payload: UnsafeRawBufferPointer) -> Bool {
        guard followed < Self.followedKeyframes else { return false }
        followed += 1
        let digest = SHA256.hash(data: payload)
        guard let at = playedAt[digest] else {
            run.removeAll()
            return false
        }
        if at != runEnd + 1 { run.removeAll() }
        run.append(digest)
        runEnd = at
        return Set(run).count >= Self.keyframesThatProve
    }

    /// A keyframe the pump has accepted.
    mutating func remember(keyframe payload: UnsafeRawBufferPointer) {
        let digest = SHA256.hash(data: payload)
        if followed < Self.followedKeyframes {
            held.append(digest)
        } else {
            releaseHeld()
            remember(digest)
        }
    }

    private mutating func releaseHeld() {
        for digest in held { remember(digest) }
        held.removeAll()
    }

    private mutating func remember(_ digest: SHA256.Digest) {
        played += 1
        if order.count < Self.rememberedKeyframes {
            order.append(digest)
        } else {
            let expired = order[next]
            if let last = playedAt[expired], last <= played - Self.rememberedKeyframes {
                playedAt.removeValue(forKey: expired)
            }
            order[next] = digest
            next = (next + 1) % Self.rememberedKeyframes
        }
        playedAt[digest] = played
    }
}
