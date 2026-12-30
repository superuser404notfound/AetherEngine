import Foundation

/// A SUBTITLES rendition of the picked variant, resolved to an absolute playlist URL (AE#359).
/// Metadata only: nothing is fetched until the host selects the track, so a channel nobody watches
/// with subtitles costs no second HTTP loop.
struct LiveSubtitleRenditionInfo: Equatable, Sendable {
    let name: String
    let language: String?
    let isDefault: Bool
    let isForced: Bool
    let playlistURL: URL
}

/// Implemented by live readers to expose upstream cadence and companion audio; the engine uses these to shape the local playlist and side-demuxer.
protocol LiveIngestSourceInfo: AnyObject, Sendable {
    /// EXT-X-TARGETDURATION in seconds, nil until the resolver has fetched the first media playlist. This
    /// is the upstream's *self-declared* value: a valid lower bound on segment duration, but NOT evidence
    /// of real delivery cadence. Use `observedLiveCadenceSeconds` for blocking-reload / TARGETDURATION
    /// shaping (AetherEngine#167). Nothing derives from it: since AE#447 it is reported in the seal log
    /// and nowhere else, because a packager's habitual `segment + 1` padding used to become the session's
    /// served TARGETDURATION and cost `3 x` itself in first-serve holdback.
    var upstreamTargetDuration: Double? { get }

    /// How many clock restarts the playlist itself announced (EXT-X-DISCONTINUITY) in what was delivered so far.
    /// The seam of a rejoin is not one: the reader marks that itself, and media may repeat behind it.
    var announcedClockRestarts: Int { get }

    /// Longest CLOSED inter-arrival interval observed, nil until one has closed. Unlike
    /// `observedLiveCadenceSeconds` this excludes the currently-open gap, which inside the first-serve
    /// gate measures the engine's own wait rather than the source's cadence (AE#447).
    var closedLiveCadenceSeconds: Double? { get }

    /// Longest segment duration (EXTINF) the upstream has actually SERVED, nil until the first arrival.
    /// The measured counterpart to `upstreamTargetDuration`. Two things are read off it: a bound on
    /// the steady-state cadence when a join burst makes the arrival intervals look shorter than they
    /// will ever be (an upstream cutting 4 s segments cannot sustain 0.5 s, AE#447), and the unit the
    /// source delivers in, which the served TARGETDURATION covers whole (AE#684).
    var upstreamSegmentDurationSeconds: Double? { get }

    /// Summed EXTINF of the segments this reader joined with, nil until it has joined. Reported in
    /// the seal line; nothing is decided from it, because an upstream's EXTINF and its media need
    /// not agree (AE#684).
    var joinBacklogSeconds: Double? { get }

    /// Whether the join has been handed over in full AND consumed: every byte of the join batch has
    /// been committed to the reader (and to its companion audio reader, where there is one), and the
    /// consumer is parked on an empty reader, either of the two, waiting for the next upstream
    /// delivery. From then on nothing more can be cut until that delivery, which is
    /// what the first-serve gate needs to know before it waits for a deeper cushion (AE#684).
    var joinIsSpent: Bool { get }

    /// OBSERVED upstream segment-arrival cadence in seconds (recent max inter-arrival interval, widened by
    /// the currently-open gap), nil until the first arrival. Unlike `upstreamTargetDuration` this reflects
    /// how the origin actually delivers, so the engine can detect bursty relays that advertise a normal
    /// TARGETDURATION but push segments in irregular batches (AetherEngine#167).
    var observedLiveCadenceSeconds: Double? { get }

    /// Companion reader for a demuxed audio rendition (ARD-style: video-only variant + separate EXT-X-MEDIA:TYPE=AUDIO,URI=... playlist). nil means muxed audio. Installed before the first main-stream FIFO byte so any consumer that has received main bytes can trust nil to mean muxed. Prefetches eagerly when `OriginRequestBudget` allows overlap (otherwise starts on its first `read()`), and is closed by the main reader's `close()`.
    var companionAudioReader: IOReader? { get }

    /// SUBTITLES renditions the picked variant declares, empty when the master offers none or the
    /// source is a direct media playlist (AE#359). Set by the resolver before any main-stream byte
    /// flows, like `companionAudioReader`, so it is final once the load reads it.
    var subtitleRenditions: [LiveSubtitleRenditionInfo] { get }

    /// The URL the host gave the reader's headers for. A sibling rendition fetch sends the credential
    /// headers only to this origin, like the reader's own fetches (audit Vcred-101).
    var credentialOrigin: URL { get }

    /// EXT-X-PROGRAM-DATE-TIME of the segment this reader joined at, nil when the upstream carries no
    /// PDT. Together with the engine's clock at session start this is the wall-to-player mapping a
    /// sibling rendition needs (AE#359).
    var joinWallClock: Date? { get }

    /// FFmpeg demuxer name for THIS reader ("mpegts", "mp4", or "aac", "ac3" or "eac3" for packed audio). `Demuxer.open(reader:)` asks it and prefers it to the caller's hint. Blocks, bounded, until the first segment is classified. Classification happens before any FIFO byte; resolving consumes no stream data. Returns nil when the ingest went terminal or timed out.
    func resolveSegmentFormatHint() -> String?

    /// The reader ended its stream in front of a segment whose fMP4 init section (or carriage)
    /// changed. The source goes on; a fresh reader continues there.
    var endedAtCarriageSeam: Bool { get }

    /// `resolveSegmentFormatHint()` that gives up, returning nil, once `shouldAbort` returns true.
    func resolveSegmentFormatHint(abortingWhen shouldAbort: () -> Bool) -> String?

    /// Apple ID3v2 PRIV "com.apple.streaming.transportStreamTimestamp" of the first segment: 33-bit 90 kHz program-clock anchor for synthesized side-audio timestamps. nil for TS streams. Guaranteed non-nil when `resolveSegmentFormatHint()` returned "aac", "ac3" or "eac3" (packed audio without a parsable PRIV goes terminal with `demuxedAudioNotSupported`).
    var packedAudioTimestampOffset90k: Int64? { get }
}
