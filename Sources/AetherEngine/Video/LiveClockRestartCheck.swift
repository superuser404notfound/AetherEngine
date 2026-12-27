import CryptoKit
import Foundation

/// Tells the two things a live MPEG-TS source can mean by starting its 33-bit clock again from zero.
///
/// An origin that restarted its stream sends media this session has already played, under new
/// timestamps (#405). A source that carries on with new media restarts its clock the same way: at a
/// file boundary on a channel made of files, or in the middle of a program when the origin's encoder
/// or muxer starts again. The timestamps are the same in both cases, so the pictures decide: two
/// keyframes in a row behind the restart that repeat two played in a row before it are a replay, and
/// anything else is new media.
///
/// One keyframe alone proves nothing. Files often open on the same black picture or station ident. A
/// still picture proves nothing either, all its keyframes are the same. And the first keyframes may be
/// unknown in a real replay, when the origin starts before the place where this session joined.
///
/// Pump-thread-only. It keeps digests of the latest keyframes, never their payloads.
struct LiveClockRestartCheck {
    /// Keyframes remembered. At a keyframe every 0.5 s that is over a minute of source, and an
    /// origin that restarts from its buffer goes back seconds, not minutes.
    static let rememberedKeyframes = 128
    /// Keyframes behind a restart that are compared with the ones played before it.
    static let followedKeyframes = 16

    private var order: [SHA256.Digest] = []
    private var next = 0
    /// When each remembered keyframe was played last, counted in keyframes.
    private var playedAt: [SHA256.Digest: Int] = [:]
    private var played = 0
    private var followed = LiveClockRestartCheck.followedKeyframes
    private var previousMatch: (digest: SHA256.Digest, playedAt: Int)?

    /// The clock restarted. The keyframes from here on are compared.
    mutating func restartSeen() {
        followed = 0
        previousMatch = nil
    }

    /// Whether this keyframe, one behind a restart that the pump is about to accept, proves a replay. Call it
    /// before `remember(keyframe:)`.
    mutating func repeatsPlayedMedia(keyframe payload: UnsafeRawBufferPointer) -> Bool {
        guard followed < Self.followedKeyframes else { return false }
        followed += 1
        let digest = SHA256.hash(data: payload)
        let match = playedAt[digest].map { (digest: digest, playedAt: $0) }
        defer { previousMatch = match }
        guard let match, let previousMatch else { return false }
        return match.playedAt == previousMatch.playedAt + 1 && match.digest != previousMatch.digest
    }

    /// A keyframe the pump has accepted.
    mutating func remember(keyframe payload: UnsafeRawBufferPointer) {
        let digest = SHA256.hash(data: payload)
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
