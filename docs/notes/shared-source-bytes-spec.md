# Shared source bytes: one download per byte, whoever reads it first

Status: proposal, not implemented. Written on 15 December 2026 against upstream `main` `66aaed03` (release 7.83.1).

Companion: [shared-source-bytes-code-map.md](shared-source-bytes-code-map.md) lists every reader, cache and constant this spec touches, with file pointers, and how to measure.

## Summary

Every reader the engine opens on a source downloads its bytes on its own. On an interleaved container (Matroska, MP4) the subtitle lookahead reader therefore downloads the whole video a second time, and so do the native subtitle readers, the I-frame reader, the still ladder, the attachment reader, the Atmos confirmation pass and every producer reopen. Nothing hands bytes from one reader to another, apart from a one-shot prewarm handoff.

This spec adds a **session source byte store**: one store per playing source, shared by every reader of that source in the session.

- Every byte any reader receives from the origin is written into the store.
- Every reader looks in the store before it asks the origin, and waits for a connection that is already bringing the bytes instead of opening a second one.
- Whoever fetches a range first, the others reuse it: a subtitle reader ahead of the video leaves video the pump no longer downloads, and a pump ahead of a side reader leaves bytes the side reader reads for free.

With the store, a subtitled Matroska session asks the origin for each byte about once, instead of about twice, and a subtitle lookahead stops being a cost at all: it becomes video read-ahead.

## Contents

- [Problem](#problem)
- [Goals and non-goals](#goals-and-non-goals)
- [How reading works today](#how-reading-works-today)
- [Design](#design)
- [Reader integration](#reader-integration)
- [Policies that change once bytes are shared](#policies-that-change-once-bytes-are-shared)
- [Scope and exclusions](#scope-and-exclusions)
- [API, options and diagnostics](#api-options-and-diagnostics)
- [Alternatives considered](#alternatives-considered)
- [As built](#as-built)
- [Not built yet](#not-built-yet)
- [Test plan](#test-plan)
- [Acceptance criteria](#acceptance-criteria)
- [Risks](#risks)
- [Docs to update with the implementation](#docs-to-update-with-the-implementation)
- [Open questions](#open-questions)

## Problem

### Every reader fetches its own bytes

A native VOD session over HTTP can have all of these open on one URL, each with its own `Demuxer` and its own `AVIOReader`:

| Reader | When it runs | What it downloads |
|---|---|---|
| Producer pump | Always | The video, audio and subtitle stream, front to back from each seek |
| Producer reopen (`restartReopen`) | A wedged or failed restart (#79, #93) | Head, probe, then the pump's range again |
| Subtitle forward prefetcher (#151) | A subtitle track is selected and `maximumSubtitleAdvanceSeconds > 0` (default 60), or a negative `softwareSubtitleDelaySeconds`, or the OCR worker is armed | On Matroska, every block, up to 75 s past the playhead (270 s with OCR) |
| Subtitle landing reader (AE#1022) | A bitmap track with an advance reach of 0 | 15 s behind each seek landing to 2 s past it |
| Native subtitle readers | `prepareNativeSubtitles` | The source again for WebVTT renditions |
| I-frame side reader (AE#682) | `serveIFramePlaylist` | One keyframe per plan segment |
| Keyframe still ladder | `generatesBackgroundScrubPreviews` (default on) | One keyframe per rung |
| Host frame extractors | `makeFrameExtractor()` | Keyframes on demand |
| Attachment side reader (AE#956) | Deferred attachments | The attachment elements |
| Atmos confirmation | `confirmAtmos` | A bounded decode pass per E-AC-3 track |
| Probe, Dolby Vision audits, FEL and enhancement-layer probes | Load-time checks | Head and sampled ranges |

Each `AVIOReader` keeps a private window (16 MB high water inside a 32 MB ranged request) and a private detour cache (eight 4 MiB blocks, growing on cyclic misses, #909). When it closes, its bytes go with it.

### What it costs (measured)

From [measurements.md](../measurements.md), over HTTP with `aetherctl`:

- **The forward prefetch (AE#1015).** One minute of 1080p read **243.6 MB** with an embedded SRT selected, against **104.5 MB** without.
- **Later-only reach.** A 70 s, 20 Mbit/s MKV with PGS every 3 s: **375 MB** requested at a reach of 60, against **215 MB** with the reader parked.
- **The bitmap landing role (AE#1022).** A 2.7 Mbit/s 1080p MKV, four seeks: **168 MB** against **87 MB** without it, and **299 MB** at the default reach.

Measured on a link below the media rate (15 December 2026, `aetherctl play`, `Scripts/slowrange.py` at 3 Mbit/s with a 100 ms header delay, a synthetic 12 Mbit/s 1080p H.264 Matroska file with 10 s GOPs, AAC and an English SRT, start at 30 s, 150 s run, upstream `7927455b`, progressive delivery on, two runs each, identical):

| Session | Playback reached |
|---|---|
| No subtitle track | 63.3 s |
| English SRT, `maximumSubtitleAdvanceSeconds` 60 (default) | **46.3 s**, two valve take-backs |
| English SRT, reach 0 (no forward prefetcher) | 63.3 s |
| English SRT, reach 60, three seeks (90, 60, 120 s) | 124.4 s |
| English SRT, reach 0, the same seeks | 134.9 s and 137.8 s |

The 17 s lost with the default reach are the second download.

### Why the current mitigations are not enough

- **Link sharing (#240)** decides who gets the link, not whose bytes count. The side reader yields to the pump, takes the link back after 60 s (the valve), and whatever it reads is still thrown away after the subtitle packets are picked out.
- **Reach 0 (AE#1015)** removes the cost only for a host without an advance control. A host that offers "subtitles earlier" pays the second download on every subtitled session.
- **The detour cache** is per reader and evicts at 32 MB. It serves a parser's ping-pong, not another reader.
- **`SourcePrewarmStore` (#551)** hands bytes from the warm to the first open only, once.

### Other duplicate downloads the store removes

- **Producer reopen.** A reopen reads the head and probe again and then refetches the range the old reader had in its window.
- **Restart discards.** A restart that re-anchors the pump at a keyframe refetches bytes the previous connection already delivered. A field session on a 2 to 5 Mbit/s link lost up to 27 s of download per restart this way (AE#169 escalation, four restarts in eight minutes).
- **Audio-track switch and `reloadAtCurrentPosition`.** A reload opens new readers at the same position.
- **Stills and I-frames inside the buffered range.** The ladder and the I-frame reader fetch keyframes the pump already downloaded (the native route serves stills from the segment cache where it can, but the I-frame reader and the ladder outside resident segments read the source).
- **Software escalation.** A route change from native to software re-reads the same region.

## Goals and non-goals

### Goals

1. **One download per byte per session.** A byte any reader of the session received from the origin is served to every other reader of that session from the store while it is retained.
2. **Whoever fetches first, the others reuse.** It works in both directions: side reader ahead of the pump, and pump ahead of a side reader.
3. **No parallel duplicate in flight.** When one connection is already bringing a range, a second reader that needs it waits for those bytes instead of opening a request for the same bytes.
4. **The video path keeps priority.** Nothing a side reader does may make the pump wait longer than today.
5. **Transparent to hosts.** No host code change; defaults stay safe. A load option can turn it off.
6. **Bounded memory and disk.** The store lives inside the session's existing disk budget and a fixed memory budget per platform.
7. **Fail closed on identity.** Bytes are never served across sources, across differing request headers that could change the body, or after the origin's body changed.

### Non-goals

- Caching across sessions or across app launches. (The retained session cache, AE#1095, may park the store with its session; see [Lifecycle](#lifecycle). Nothing else persists.)
- HLS and DASH sources (the engine fetches their segments through other paths), live sources, and the remote HLS bypass.
- Changing the segment cache (the producer's output side). The store is on the input side.
- Changing what the video pump reads or how segments are cut.
- Parallel downloading of one source over several connections (measured on 15 December 2026 against one real origin: four connections shared the same total, so it raises no ceiling there).

## How reading works today

Short version; file pointers are in the [code map](shared-source-bytes-code-map.md).

- `Demuxer.open(url:...)` creates an `AVIOReader` per open (`Demuxer.openHTTPStream`), configured by a `DemuxerOpenProfile` (`playback`, `restartReopen`, `stillExtraction`, `iFrameSideDemuxer`, `subtitleSideDemuxer`, `attachmentSideReader`, ...).
- `AVIOReader` has three modes: **persistent** (playback: one open-ended or 32 MB ranged GET into a sliding window, reconnect on drop), **seekable chunked** (stills: discrete 1 MB or 4 MB ranges), **streaming** (no length: one GET).
- Inside the persistent mode:
  - `ChunkedByteWindow` holds the delivered chunks (AE#619), with `winHighWater` 16 MB before the reader parks the connection.
  - `DetourBlockCache` holds 4 MiB aligned blocks for out-of-window reads (an index at the end, a backward scrub), fetched over a second, bounded pool. Window bytes are spilled into it on a seek (up to eight blocks).
  - `ResidentSpan` serves an open window kept across a parse seek and the speculative tail.
- `OriginRequestBudget` counts requests per origin across all readers (#377), and learns a limit from 429, 503 and 509.
- `SideReaderLinkPolicy`, `SideReaderLinkGate` and `SideReaderLinkArbiter` make subtitle side readers yield while the pump fetches or a seek is in flight, with an 8 s anchor grace and a 60 s yield cap (#240).
- `SourceContentLengthCache` shares the resolved length across opens (#112). `SourcePrewarmStore` hands warmed head and tail bytes to the next load of the same URL and headers (#551).
- The segment cache (`SegmentCache`) keeps the muxed fMP4 output on disk inside the session retention budget (`HLSVideoEngine.sessionRetentionBudgetBytes`, a quarter of free temporary space).

## Design

### Overview

```
                    ┌────────────────────────────────────────────┐
 origin ──HTTP──►   │ AVIOReader (pump)      ─┐                  │
 origin ──HTTP──►   │ AVIOReader (prefetch)  ─┼─► write ─► SourceByteStore (per session, per source)
 origin ──HTTP──►   │ AVIOReader (iframe)    ─┘                  │        ▲
                    │                                            │        │ read / wait
                    │ every reader's read(): store first, then   │────────┘
                    │ a claimed in-flight range, then the origin │
                    └────────────────────────────────────────────┘
```

Three parts:

1. **`SourceByteStore`**: a byte-range store for one source in one session, with a memory tier and a disk tier.
2. **Range claims**: a registry of what each open connection is about to deliver, so a reader can wait for bytes already on their way.
3. **Reader integration**: every `AVIOReader` path writes what it receives and reads what is there before it asks the origin.

### Source identity

A store belongs to one **source key**, scoped to one session (an engine load and its internal rebuilds):

```swift
struct SourceKey: Hashable, Sendable {
    /// The URL the host loaded (not the resolved redirect target, which rotates).
    let loadedURL: URL
    /// The request headers that can change the body: every header the host passed, minus the ones
    /// known to only authorize (see below). Same rule as `PrewarmedSource.requestHeaders`.
    let bodyHeaders: [String: String]
}

struct SourceValidators: Sendable, Equatable {
    let totalLength: Int64          // from the first Content-Range or Content-Length
    let etag: String?               // strong ETag only; a weak one is ignored
    let lastModified: String?
}
```

- **Within a session** every reader is the same source by construction. The store is created by the session (`HLSVideoEngine` or `SoftwarePlaybackHost` or the audio host) and handed to every reader it opens, through `DemuxerOpenProfile` (see [Reader integration](#reader-integration)).
- **Validation.** The first response that carries a total length (or a strong ETag, or Last-Modified) seeds the validators. Every later response checks them. A mismatch means the origin changed the body mid-session:
  - the store is purged at once,
  - the reader that saw the mismatch continues on its network bytes,
  - one `[SourceByteStore] validators changed` line is logged,
  - the store stays disabled for the rest of the session (fail closed).
- **Headers that rotate.** A credential the host rotates through `RequestHeaderStore` (AE#792) does not change the key: the key is fixed at session start. A host that changes body-shaping headers (Accept-Language, Range-affecting proxies) is not a case the engine supports mid-session today either.
- **Redirect targets.** The pinned target (#12) and its expiry ladder are unchanged. Bytes are keyed by offset in the loaded source, not by the URL that served them.

### Block model

- **Block size 4 MiB, aligned to the source's byte 0.** The same as `AVIOReader.detourBlockSize`, so a detour fill is exactly one block and the existing spill code maps one to one.
- **Partial blocks are first class.** A block holds a sorted set of filled byte ranges (`ResidentRanges`, a small interval set). A read is served if the requested bytes are covered, whether or not the block is complete. This matters because the pump's window delivers 16 KB to 1 MB chunks and a side reader may need bytes the pump has only half of.
- **The last block** is short when the source length is not a multiple of 4 MiB. Its full length is `totalLength - start`.
- **Writes are idempotent.** Writing bytes already present is a no-op after a cheap equality check in debug builds (`assert` that overlapping bytes are identical; in release, keep the first copy). A mismatch in debug is a validator failure in disguise and fails the test that hit it.

```swift
final class SourceByteStore: @unchecked Sendable {
    let key: SourceKey
    private(set) var validators: SourceValidators?
    let blockSize = 4 * 1024 * 1024

    /// Copies up to `maxLength` resident bytes starting at `offset` into `buffer`.
    /// Returns the count copied (0 when `offset` is not resident). Never blocks on the network.
    func read(at offset: Int64, into buffer: UnsafeMutableRawBufferPointer, maxLength: Int) -> Int

    /// The longest resident run starting at `offset`, in bytes (0 when not resident).
    func residentRun(from offset: Int64, limit: Int64) -> Int64

    /// The first non-resident offset at or after `offset`, below `limit` (nil when all resident).
    func firstHole(from offset: Int64, limit: Int64) -> Int64?

    /// Adds bytes a reader received from the origin. Validates on first use.
    func write(_ bytes: UnsafeRawBufferPointer, at offset: Int64, from reader: ReaderTag)

    /// Waits until `[offset, offset + length)` is resident, a claim covering it is released, or
    /// `deadline` passes. Returns what happened. Wakes at once on `abort` (the reader's AbortSignal).
    func waitForResident(offset: Int64, length: Int, deadline: ContinuousClock.Instant,
                         abort: AbortSignal) -> ResidentWait

    /// Pins (raises the retention priority of) a range, for example around the playhead.
    func setPin(_ pin: StorePin, range: Range<Int64>?)

    func purge(reason: PurgeReason)
}

enum ResidentWait { case resident, claimReleased, timedOut, aborted, storeDisabled }
```

### Tiers: memory and disk

- **Memory tier.** Hot blocks as `Data` (or a pooled allocation). Budget per platform, held as a static with its measurement:
  - tvOS and iOS: 64 MiB to start (about 16 blocks), measured against the existing memory probes (`memprobe` lines) before raising it.
  - macOS: 256 MiB.
  - visionOS: as iOS.
- **Disk tier.** Complete blocks move to disk when they leave the memory tier, as one file per block in the session's existing segment cache directory (`SegmentCache`'s session folder), read back with `mmap` the way the segment cache serves segments. Partial blocks stay in memory until complete or evicted.
- **One disk budget.** Store bytes count against the same session retention budget as the segment cache (`HLSVideoEngine.sessionRetentionBudgetBytes`, `sessionCacheByteBudget`, `sessionCacheHardLimitBytes`, `sessionCacheFreeReserveBytes`). The segment cache keeps priority: when the budget is short, store blocks are evicted first. `SessionCacheStatus` reports store bytes as a separate field (see [API, options and diagnostics](#api-options-and-diagnostics)).
- **Software route.** Same tiers; the software host has no segment cache directory, so it creates a session folder under the same temporary root and sweep (the one-hour stale sweep).

### Retention and eviction

Eviction works on whole blocks. Each block gets a priority from the pins that cover it:

| Pin | Range | Priority |
|---|---|---|
| `pumpAnchor` | From the byte offset of the keyframe the pump's current segment starts at, to the pump's read cursor | Never evicted while pinned: a restart re-anchors there and must find these bytes |
| `pumpAhead` | The pump's read cursor to the end of its forward window (`forwardBufferSegments` converted to bytes through the plan's segment offsets) | High: these are bytes the pump will read next |
| `index` | Container index and head (Cues, `moov`, SeekHead, the first block) | High |
| `sideReader(label)` | 8 MiB around each side reader's cursor | Normal |
| none | Everything else | Low, LRU |

- The session updates `pumpAnchor` and `pumpAhead` on the 1 Hz telemetry tick (`LiveTelemetrySampler`) and on every seek and restart.
- Within a priority, least recently used goes first.
- A block a side reader fetched ahead of the pump inside `pumpAhead` is high priority: it is exactly the read-ahead the pump will consume. This is what turns the subtitle lookahead into useful work.
- **Bytes the pump has already consumed** are low priority on the native route: the segment cache holds what they became. They stay while the budget allows, because a side reader's landing backscan, a still, an I-frame, a reload or a route change may want them. On the software route the compressed packet cache plays the segment cache's part.

### Range claims (single flight)

An open connection that is delivering bytes registers a **claim**:

```swift
struct RangeClaim: Sendable {
    let id: UInt64
    let reader: ReaderTag          // label + generation, for logs
    var cursor: Int64              // next byte this connection will deliver
    var end: Int64?                // exclusive end of the request, nil for open-ended
    var rate: Double               // bytes per second over the last few seconds (EWMA)
    var parked: Bool               // the reader's window is full and the connection is idle
}
```

- **Register** when a request's first body byte arrives (not at request time: a request that never answers must not hold others back). **Update** `cursor` and `rate` as chunks land. **Release** on completion, cancel, error or reader close, and wake waiters.
- **When a reader needs `[o, o + n)` that is not resident:**
  1. If a claim covers `o` (cursor ≤ o < end), is not parked, and its expected arrival `(o - cursor) / rate` is below the reader's **wait budget**, wait for it (`waitForResident`).
  2. Otherwise fetch from the origin as today.
- **Wait budgets.**
  - The pump waits for another reader's claim only if the expected arrival is under `pumpClaimWaitSeconds` (start at 2 s, measure) **and** the claim's rate is at least the pump's own recent rate. The pump must never wait on a slower side reader.
  - A side reader waits up to `sideClaimWaitSeconds` (start at 10 s) for the pump: it usually needs bytes the pump is about to bring anyway.
  - A claim that goes parked releases its waiters at once (they then fetch or wait for the next claim).
- **A deadline is not a timing trick.** Every wait ends on an event (bytes resident, claim released, claim parked, abort) or on the existing read deadline the reader already has (`bounded seek` budgets, `connStallTimeout`). No new fixed sleeps. The wait budget only decides whether to wait at all, from measured rate and distance.

### Avoiding two connections on the same bytes

Claims stop a second request for bytes already coming. The other half is a connection that runs into bytes the store already has:

- **Persistent reader, open-ended request.** When the pump's cursor reaches a resident run of at least `skipRunBytes` (start at 8 MiB, two blocks), the reader:
  1. serves the run from the store,
  2. cancels its connection only if continuing would download that run again (that is, the connection's cursor is inside the run),
  3. reconnects at the first hole after the run (`firstHole(from:limit:)`), through the existing reconnect path (same ladder, same budget, same pinned target).

  Short runs are read through the connection, because a reconnect costs a round trip and a new request slot. At 30 Mbit/s a 200 ms round trip is worth about 0.75 MB of transfer, so skipping pays only for runs well above that. Start `skipRunBytes` at 8 MiB and tune it with the bench.
- **Ranged requests (32 MB persistent ranges, detour blocks, still chunks).** Before issuing, trim the request to the first hole and the last hole of the range. If the whole range is resident, issue nothing.
- **Side reader ahead of the pump.** The side reader's connection runs ahead; when the pump arrives, its bytes are resident and the pump skips them as above. Both never download the same block at the same time because the pump, reaching a claimed range, waits on the claim (rule 1) when the side reader is faster, or keeps reading and makes the side reader's later reads resident hits when the pump is faster.

### Concurrency and threading

- One leaf lock per store protects the block map, the pins and the claim registry. It is never held across the network, across a disk read, or across a `Data` copy larger than one chunk. Disk I/O for the disk tier happens outside the lock on the reader's own thread (`mmap` reads) or a store-owned serial queue (writes).
- Waiters use a condition per store (or per block, if contention shows in measurements), signalled on every write that completes a waited range, on claim release and on purge.
- Reads run on demux threads (AVIO callbacks), writes on URLSession delegate queues (`AVIOReader` byte delivery). Both are already off the main actor. Nothing in the store touches the main actor.
- `AbortSignal` (the reader's cancel) wakes a waiting reader at once, the same contract parked slot waits have today (#377).
- Blocking rules from [architecture.md, Blocking work](../architecture.md#blocking-work-and-the-cooperative-pool) apply: no store wait on the cooperative pool.

### Lifecycle

- **Created** by the session at load, after the source is known to be eligible ([Scope](#scope-and-exclusions)).
- **Survives** producer restarts, reopens (`restartReopen`), audio-track switches, `reloadAtCurrentPosition(applying:)`, a native-to-software escalation and the subtitle readers' own rebuilds. These are the cases that refetch today.
- **Ends** at `stopInternal` (the teardown that every stale-state bug traces back to): pins dropped, claims released, waiters woken with `.storeDisabled`, memory freed, disk blocks deleted with the session folder.
- **Retained sessions.** With `retainsSessionCacheAfterStop` (AE#1095), the store's disk tier is kept with the parked segment cache and adopted by the next load that matches the parking key, revalidated with the validators on the first response. Memory tier is dropped at stop.

### Prewarm

`SourcePrewarmStore` stays as the cross-load handoff, but adoption becomes a write into the new session's store (head span and tail span at their offsets). The adopted bytes are then available to every reader of the session, not only to the first open.

## Reader integration

### Plumbing

- `DemuxerOpenProfile` gains `sourceByteStore: SourceByteStore?` (nil: today's behaviour) and is set with a chainable `withSourceByteStore(_:)`, like `withRequestHeaders`.
- `Demuxer.openHTTPStream` passes it to `AVIOReader.init`.
- Every call site that opens a reader on the session's source chains it on: the pump and reopen profiles (`basePlaybackOpenProfile`, `restartReopen`), `subtitleSideDemuxer` (forward prefetcher, landing reader, native subtitle readers), `iFrameSideDemuxer`, the still ladder and `makeFrameExtractor()` (`makeFrameExtractor(url:httpHeaders:)` looks the store up by URL and headers; for another URL, other headers or a one-request origin it gets none), `attachmentSideReader`, Atmos confirmation, and the load-time probes and audits when they run inside the session.

### AVIOReader paths

| Path | Write | Read first | Claim |
|---|---|---|---|
| Persistent window delivery | Every chunk, as it lands | Yes, before reconnecting and while advancing (skip resident runs) | Open connection |
| Detour block fetch | The block | Yes: a detour hit in the store needs no fetch | The block request |
| Window spill on seek | Already written, nothing to do | n/a | n/a |
| Tail prefetch and head span | Yes | Yes: a tail already resident is not requested | Yes |
| Seekable chunked (stills, I-frames) | Each chunk | Yes, trimmed to holes | Yes |
| Streaming (no length) | Not stored (no length, no validators) | No | No |
| Held connection (#377) | Every pulled chunk | Yes | Yes |
| Size probe | Body bytes if any | n/a | No |

- `DetourBlockCache` becomes a view on the store when a store is present: `block(idx)` reads a complete block from the store, `insert` writes one. Keep the class for readers without a store (tests, probes outside a session).
- `ResidentSpan` stays for the open window kept across a parse seek; its bytes are also written to the store.
- `ChunkedByteWindow` stays the pump's working window. The store does not replace it; the window is what keeps the pump's reads allocation-free.

### The producer and restarts

- A restart that re-anchors the pump at a keyframe offset reads from the store first. The bytes the previous connection delivered are resident, so the restart costs nothing for them and reconnects at the first hole. This removes the refetch behind the AE#169 escalation cost.
- A reopen (`restartReopen`) reads head and probe from the store. Its `boundedInitialFetch` request is trimmed to holes.

### Subtitle readers

- The forward prefetcher keeps its role and its positioning code (`SubtitleForwardPrefetcher.reposition`, AE#1142 anchor rule). Its reader now writes every block into the store.
- Where it reads ahead of the pump inside the pump's forward window, those blocks are pinned `pumpAhead` and the pump consumes them later without fetching.
- Where it reads bytes the pump already has (the landing backscan, a reader started behind the pump), it reads from the store and costs nothing.

## Policies that change once bytes are shared

### Link sharing (#240)

Today the side reader yields because its bytes are waste. With the store, a side reader reading inside `pumpAhead` is doing the pump's read-ahead. Proposed rule changes, each behind measurement:

These work as [As built › Link sharing](#link-sharing) describes: rule 1 became "a read the store serves never yields", rule 2 gained "a wait ends the side reader's own request".

1. **Inside the pump's forward window, the side reader does not need to yield.** It is fetching what the pump will fetch. Two connections on one link still share the rate, so the pump and the side reader must not fetch two different ranges at once: when both want the link, the one whose bytes the playhead needs sooner goes first. In practice that is the pump at its cursor; the side reader continues from where the pump's resident run ends.
2. **Beyond the pump's forward window**, the side reader's bytes will be evicted before the pump needs them unless the budget holds them. There it keeps today's yield rules.
3. **The 60 s valve** stays as the guard against a pump that never parks, but it fires only while the video has at least 30 s buffered ahead (the floor the keyframe still ladder already uses, `KeyframeStillLadder.minimumForwardBufferSeconds`).

### One reader when the pump already reads far enough ahead

With the store in place, a simpler mode becomes safe: when the session's forward window (`forwardBufferSegments` in seconds) is at least the advance reach plus the 15 s margin, the pump's own read-ahead already covers the lookahead. The forward prefetcher then runs only in its landing role (read the 15 s behind a landing, park). This is an optimisation on top of the store, not a replacement for it: it removes the second connection entirely in the common case and leaves the store to handle the rest (seeks, landings, stills).

### Still ladder and I-frames

Inside resident ranges a keyframe read is a store hit. The ladder may then fill fine rungs inside the buffered range for free, and should not take a request slot for a resident rung (`OriginRequestBudget` is not touched on a hit).

## Scope and exclusions

| Source shape | Shared | Notes |
|---|---|---|
| HTTP(S) VOD with a known length, ranged | Yes | The target. Native and software routes, audio-only included |
| HTTP VOD with `heldSourceConnection` | Yes | One connection by contract. With a store, side readers read only from the store and never open their own request; a side reader that needs a hole waits for the held connection or gives up (no second request on a held origin, as today) |
| `sequentialOrigin` (AE#693) | Yes | One unranged GET by contract. The store holds what the GET delivered; side readers read only from it |
| Custom `IOReader` (SMB, disc adapters, host readers) | Not yet | Needs a store hook in `CustomIOReaderBridge` and per-reader identity from the host's reader (clone). SMB is local-network and usually fast, so lower priority |
| Disc images over HTTP (`HTTPDiscIOReader`) | Not yet | Same as custom readers |
| Streaming (no length) | Out | No validators; one GET anyway |
| Live (any) | Out | Content past the edge does not exist; live reconnect alignment has its own rules |
| HLS and DASH sources, remote HLS bypass | Out | Segment fetches, not one byte source |
| ClearKey encrypted sources (AE#1180) | Yes | The store keeps ciphertext as received; decryption happens after the demuxer, unchanged |

`OriginRequestBudget` is unchanged: a store hit takes no slot, a claim wait takes no slot, a network fetch takes one as today.

## API, options and diagnostics

### Load option

```swift
/// Share source bytes between every reader of a VOD session (the pump, its restarts and reopens,
/// subtitle side readers, the I-frame reader, stills, attachments, Atmos confirmation), so a byte
/// is downloaded once per session. Default false until host field passes.
public var sharesSourceBytes: Bool = false

/// Memory the session source byte store may hold. nil keeps the platform default
/// (64 MiB on iOS, tvOS and visionOS, 256 MiB on macOS). Disk bytes count against the session
/// retention budget (`sessionCacheByteBudget`).
public var sourceByteStoreMemoryBytes: Int? = nil
```

- Both are tuning fields, correctable through `reloadAtCurrentPosition(applying:)`.
- Both must be added to `normalizedForSessionParking` decisions explicitly: `sharesSourceBytes` does not change a byte of a segment, so it is normalized out of the parking key; the memory budget too.
- Public API rule: both need `docs/api.md` entries in the same commit (`PublicAPIDocumentationTests`), and their default numbers pinned by `DocumentedConstantsTests`.

### Diagnostics

- **`SessionCacheStatus`**: add `sourceStoreResidentBytes`, `sourceStoreDiskBytes`, `sourceStoreHitBytes`, `sourceStoreNetworkBytes`.
- **Per reader label** (`pump`, `prefetch`, `iframe`, `extract`, `attach`, ...): network bytes and store-served bytes, for the log and for `aetherctl`.
- **Log lines** (category `.session`, rate-limited like `ConnStartLogGate`):
  - `[SourceByteStore] created key=<host only> length=<n> budget=<mem>/<disk>`
  - `[SourceByteStore] <label> served <n> B from store, fetched <m> B` every 30 s while active
  - `[SourceByteStore] <label> waited <ms> ms on claim of <label2> (<outcome>)`
  - `[SourceByteStore] validators changed (<field>); store disabled for this session`
  - `[SourceByteStore] evicted <n> blocks (<reason>)`
- **Never** log URLs with query strings, tokens or headers (the existing redirect-hop logging rule: host and port only).
- **`aetherctl play`**: a `store=<hit MB>/<net MB>` field on the 1 Hz tick when the option is on, and `--shares-source-bytes` / `--source-store-mb N` flags. Document both in `docs/cli.md`.

## Alternatives considered

### A. Session source byte store (this spec)

One store, every reader reads through it. Covers every duplicate listed above (subtitles, reopens, restarts, reloads, stills, I-frames, attachments, Atmos confirmation, escalation), in both directions. Costs: a new component in the hottest I/O path, eviction policy, identity rules.

### B. Drop the side reader; extend the pump's read-ahead instead

Harvest subtitles only from the pump, and make the pump read further ahead when a lookahead is wanted. Simple and removes the subtitle duplicate. But it does not help reopens, restarts, reloads, stills, I-frames or attachments; it changes the pump's park (#102), which several measured behaviours depend on; and a landing backscan still needs bytes behind the pump's position. Kept as the [one reader optimisation](#one-reader-when-the-pump-already-reads-far-enough-ahead) on top of A.

### C. Feed the side reader's demuxed packets to the producer

The forward prefetcher demuxes every block anyway; it could pass video and audio packets to the producer. Rejected: the producer's timestamp repairs, segment plan and keyframe verification are tied to its own demuxer state, and two demuxers' packet streams are not interchangeable (Matroska lacing, the #409 repair window, reorder depth from `find_stream_info`). Sharing bytes below the demuxer avoids all of that.

### D. URLCache or an HTTP caching proxy

`URLSession`'s cache does not cache partial (206) responses usefully and is disabled on purpose (`urlCache = nil`, a leak fix). A loopback caching proxy (like `HLSOriginRelay`) would put every byte through a second local hop and still needs the same range bookkeeping, claims and eviction. Rejected for cost and latency.

### E. Keep link sharing only (the #240 valve with a video-lead floor)

Stops the side reader from taking the link during stalls, but the bytes it reads are still thrown away. Measured on the 3 Mbit/s case above: 51.8 s reached against 46.3 s at the default, and 63.3 s with no second reader. A partial fix, worth keeping as rule 3 of [Link sharing](#link-sharing-240).

## As built

The implementation differs from the design above where a code review or the bench showed the design was wrong. Bench: [measurements.md › play: shared source bytes](../measurements.md#play-shared-source-bytes).

### Claims and following

- **A claim is reserved before the request, not at its first body byte.** `SourceByteStore.plan(at:end:...)` looks up residency and claims in one locked step and registers the claim when it answers `.fetch`. Registering at the first body byte (as [Range claims](#range-claims-single-flight) proposed) lets two readers issue the same GET.
- **The pump never waits on a side reader.** It takes the range over: the side reader's claim is dropped, its `preempt` closure ends its connection like a range end, and the side reader plans again and follows the pump. The "wait if the claim is faster" rule and `pumpClaimWaitSeconds` are not implemented.
- **A follower is a virtual connection.** A reader whose plan says `.feed` installs a store-fed `PersistentTransfer` that delivers through the same `appendPersistentData` path as a network connection, so the window, backpressure and the read loop are unchanged. When the feed ends (nothing resident and nothing claimed at the next byte) the connection ends as at a range end and the reader plans again at its frontier. There is no `waitForResident` API: waiting is the reader's own window wait, woken by feed deliveries, under its own deadlines (`connStallTimeout`).
- **A claim covers only what it reaches soon.** A claim's request runs to its end (32 MiB), but it covers an offset only within `sideFollowSeconds` of delivery at its measured rate (8 MiB before it has one). Counting the whole range made the pump take over the prefetcher's claim 30 MB behind it on every write and the prefetcher reconnect at once (18 reconnects in seconds on the bench).
- **The open's first request cannot be single-flight.** A reader that opens before any reader has a response has no length to plan with; it claims its range (`claimForFetch`) so later readers follow it, but two readers opening in the same instant both ask for byte 0. The pump and the forward prefetcher always open after the pump has its response; the I-frame and still readers do not.

### Retention and validators

- **Pins are reader positions, not a session tick.** Each reader reports its read position. Retention tiers: head, tail and the pump's neighbourhood (24 MiB behind, 32 MiB ahead), then bytes ahead of some reader (furthest ahead evicted first), then bytes behind every reader (LRU). The budget is a hard limit; a block worth less than everything it would displace is not stored.
- **Validators** are the length, a strong `ETag` and `Last-Modified`; weak ETags are ignored and missing ones tolerated. A mismatch purges and disables the store (fail closed). Writes carry the claim's epoch and a purge bumps it, so late writes are dropped. Bytes a reader already consumed are not undone (a documented limit).

### Link sharing

- **The yield gates network fetches only (rule 1).** Before each read a side reader asks its `AVIOReader.nextReadIsShared`: true for a store feed, or with no connection open when the store holds, or a claim is about to bring, the next connection's first byte (`SourceByteStore.wouldFeed`, excluding the reader's own claim). Such a read goes through while the pump fetches and while a seek is in flight.
- **Bytes in the reader's own window do not count.** A waiting side reader stops its connection only by not reading: the window fills and the connection parks on backpressure. Treating held window bytes as free drains the window and restarts the fetch the yield holds back.
- **A wait ends the side reader's own request (rule 2).** `parkForLinkYield` ends a store session's side network connection at its frontier when a wait begins. Without it the connection kept filling the window, up to `streamHighWater` (64 MiB) at half the link: 18 MB on the 3 Mbit/s bench that the pump never read. The next read plans again, so bytes the pump brought meanwhile come from the store.
- **The valve needs a buffered video (rule 3)**, as proposed. The engine's 1 Hz still-ladder tick feeds the video's contiguous forward buffer to the link gate; with no reading the valve keeps its old rule.

### Readers

- **Native sessions carry the store.** The playback probe had the store, but the native session built a separate profile without it. The session now installs the store before start for its own opens, restarts, keyframe reads and disk link. Companion audio stays separate. A hard disk cap or free-space reserve keeps the store memory-only so source spills cannot bypass segment admission.
- **Reader lifetime.** Abandoning a ranged open releases its claim before fallback. A closed playback reader no longer keeps side feeds waiting. Crossing a missing byte by any distance wakes them, and a feed that reaches EOF leaves the subscription table. A validator mismatch still disables sharing after a session-preserving reload.
- **Preloaded next item (AE#1288).** The store holds one source. `preloadOpenProfile` opens the next item without it, and `adoptCrossedItem` replaces it with an empty store for the new URL, so a later reload never reads the old item's bytes.
- **Every session reader of a ranged HTTP(S) source finds the store on its open profile**: the native subtitle readers, the attachment reader, the Atmos confirmation pass, the I-frame reader, `makeFrameExtractor()`, and `makeFrameExtractor(url:httpHeaders:)` on the loaded URL. Left out on purpose: the Dolby Vision record audit (it can open before the store exists), the public `probe(url:)` and `probeDolbyVisionEnhancementLayer` (no session), a host-built `FrameExtractor(url:)`, and custom readers.
- **An open's tail prefetches read and feed the store.** The 64 KiB suffix prefetch and the SeekHead-guided trailing span install their span from the store when it holds every byte (also on a one-request origin, where the store is a side reader's only source), and a fetched tail is written back after `admitResponse` validates the `206`. Before, every reopen and side reader open fetched the tail again: found by the Atmos pass test, where a second pass over a held file still sent the suffix request.
- **The random-access (chunk) path joins without claims.** A chunk read serves from the store's resident run, trims its request at the next held byte, writes what it fetched back after `admitResponse` validates the response, and an open takes the length from the store instead of a size probe. Two chunk readers asking for the same chunk at once both fetch. A hit takes no request slot, which is the "a resident rung takes no request slot" of [Still ladder and I-frames](#still-ladder-and-i-frames).

### Disk tier

- **One file per complete 4 MiB block**, written asynchronously on a store-owned serial spill queue when memory evicts the block and read back with `pread` (not `mmap`) outside the store lock by reads and feeds. Every live backing allocation (resident blocks plus queued, active and cancelled spills) stays charged to `allocatedBytes` until physically freed, and is freed in the same critical section that takes it out of the count, so a new block is never allocated against a buffer that is still live (only the final purge, which admits no more writes, frees after unlocking). Evicting a disk block unlinks its file under the lock, so a re-spill of the same index cannot race it; [measurements](../measurements.md#play-shared-source-bytes) give the cost of both. Spill memory is bounded by a fixed spill staging slice inside `memoryBudgetBytes` (4 MiB for 8 to 60 MiB budgets, 8 MiB for 64 MiB and up, or one transient staging block at the 4 MiB minimum floor); when staging is full an evicted block is dropped instead of stalling writers or exceeding the memory bound. The spill writes a unique temporary file outside the lock and atomically renames into `block-<index>.bin` under the lock on commit, pinning its `(dev, ino)` so off-lock `pread` validates the block generation and store epoch before committing bytes. Writer-triggered feed deliveries also run on a store-owned serial feed queue with per-feed coalescing, keeping playback writes and position updates non-blocking while `subscribe` still delivers initial resident bytes on the caller's thread. Validator mismatches and fabricated-range detection disable and purge the store atomically in a single metadata critical section. An incomplete block is dropped, as without a disk tier, and ending the store deletes its files.
- **The budget is the segment cache's, segments first.** `SourceByteStoreDiskLink` attaches the tier where `HLSVideoEngine` builds its `SegmentCache` and detaches it in `stop()` before `SegmentCache.close()` deletes the session directory: the folder is `source-bytes/` inside the cache's session directory, so the stale-session sweep removes it, and the allowance is the retention budget minus the segments' bytes, refreshed on every resident-set change. A smaller allowance drops the least recently used disk blocks. The cross-session retention claim counts both. Live sessions have none.

### One-request origins

- **The store is kept for `heldSourceConnection` and `sequentialOrigin`** (declared, or found by the reader). The held connection writes through the ordinary append path; the sequential reader's one GET claims the source from byte 0 and writes each chunk once `sizeFromResponse` at offset 0 gave a length the store admitted. Without a stated length nothing is kept. Prewarmed head and tail spans are also written into the store on adoption.
- **Side readers never fetch there** (`SourceByteStore.forbidSideFetches`, `AVIOReader.readsStoreOnly`). The session forbids side fetches at load for a declared origin; the reader does it when its one GET starts. A side reader checks `SourceByteStore.storeOnlyReach` without registering a claim and either follows a feed or gives up. Every one-off request is refused immediately (`AVIOReaderError.sideFetchForbidden` at `syncRequest`, skipping chunk retry sleeps and detour fetches), and the tail prefetches and the startup size probe check the same flag. An open fails without the length (and, for a streaming reader, the head) in the store.
- **Waiting reads positions, not claims.** A side reader waits only for an offset a registered playback reader reads at or before (`playbackWillReach`). The playback reader's claim is released and re-made on every reconnect, so a rule on claims ended waiting feeds in the gap. The feed wakes on every write, when a playback reader jumps past a block or reaches EOF, and when a playback reader unregisters. The read loop's stall wait skips such a feed and the low-water refill skips a reader that gave up, so nothing reconnects on a timer.
- **A reader still opening waits only 32 MiB ahead** (`SourceByteStore.openWaitAheadBytes`, from `AVIOReader.open()` to `markOpenPhaseFinished`). Matroska's open seeks to the SeekHead's trailing targets, and on a sequential origin the playback reader gets there only after the whole file, so without the bound a subtitle open waited until the file had streamed through (found in the PR #1290 review). Such a read is `.never` and ends at once with end of file. The bound also counts from a covering claim's cursor: a pump at LAN speed reaches hundreds of MB ahead within `sideFollowSeconds`, and following its claim would have lifted the bound. The same bound holds while a subtitle reader prewarms its index right after the open (`Demuxer.withBoundedSourceStoreWaits`), because Matroska parses its Cues at the first seek, from the tail.
- **The price on a sequential origin is the Matroska index of that side reader.** A SeekHead target that fails to parse makes libavformat give up the deferred Cues for the demuxer's life (`cues_parsing_deferred = -1`), so its time seeks use the byte estimate. The index would only arrive after the whole file there anyway. On a held origin the pump's own open made the tail resident, so the parse succeeds.
- **A playback reader that looks gone gets 2 s** (`playbackAbsenceGraceSeconds`). A restart unregisters the old pump before the new one registers, and a pump's open reads the tail, so `.absent` waits before it gives up. The feed times its own grace, and the reader remembers where its absence began (`storeOnlyAbsence`), so the plan after an ended feed gives up instead of starting the grace again.
- **Giving up after the open is an I/O error** (`FFmpegErr.eio`), during the open end of file. End of file made a native subtitle reader mark its track finished and the forward prefetcher note the whole program harvested, for a track that was not over. An error is restartable.
- **The ban lasts while the session lives**, also after validators disabled the store, and lifts at `end()`: a reader that outlives the session (an extractor a host kept, open question 4) reads the origin as it would without a store.
- **A refused store delivery ends the generation.** A feed whose bytes no longer continue the reader's window used to stop silently, and the read waited out the 20 s stall timeout before planning again (seen once in a parallel run, not reproduced in 40 more). It now ends like a range end and the read plans again at once.
- **Settled by the maintainer (2026-12-20, PR #1290).** On a held or sequential origin, side readers read only the store and send no request of their own. A second request breaks the one connection such an origin allows, so this is the contract. The cost is that a side reader gets nothing ahead of the playback reader. Behaviour changes only with `sharesSourceBytes` on.

### Measured

- **One-request origins gain the most.** With the store, a held connection's subtitle side readers stop sending requests beside the pump's: 210 MB against 290 MB at 18 Mbit/s with seeks, with rebuffering down from 27.0 s to 9.2 s. At 3 Mbit/s the first frame comes at 22.6 s against 35.8 s, and playback reaches as far as without subtitles. A sequential origin fetches 246 MB against 275 MB and plays 7 s further.
- **Ranged origins without subtitles change nothing** but the start, about 1 s sooner at 3 Mbit/s.
- **A 16 MiB store costs nothing** on the 3 Mbit/s seek cell, and every cell stays within its platform budget (acceptance criterion 5).
- **Native disk-tier reuse confirmed (2026-12-16).** The ranged and one-request bench did not exercise native disk reuse: the native session had no store attached in that build. With the native session carrying the store, and disk reads, spill writes and feed drains off the store lock, a 45 s native run at 18 Mbit/s with English subtitles, a 16 MiB store (`--source-store-mb 16`), and seeks from 10 s to 130 s and back to 20 s served 38.3 MB from the store, of which **35 MB came directly from the disk tier** (`diskHit 35MB`, `peakDisk 48MB`, `peak 16MB`, process peak RSS 161.3 MB), largely serving the subtitle prefetcher and attachment reader that the segment cache does not cover. With segment retention on, the disk tier saves origin bytes for side readers, restarts off the retained band, and secondary tracks. Default enablement is the maintainer's call (open question 5).
- **Seek cells on a slow link race the first seek.** A seek cell's "first playing" measures the start only when the first frame beats the first seek (about 27.7 s in). With the option on the first frame wins that race in every run and with it off it loses, so the 3 Mbit/s seek rows differ by the race, not by the store.
- **Open: a sequential origin on a link slower than the video does not start.** At 3 Mbit/s every `--sequential-origin` run failed: AVPlayer's playlist load gave up after about 42 s with `resource unavailable`. That happens with the option off too, so the store did not cause it. It is a separate defect of sequential sessions.

### Measured and rejected

- **Two first-frame fixes for subtitles on.** At 3 Mbit/s with English subtitles at reach 60, the first frame came at 27.4 s with the store serving the pump and the prefetcher, against 22.8 s without subtitles. Neither fix below landed.
  - *Hold side readers off the link until the first frame, as during a seek.* This gave 27.1 s, but the position fell from 62.7 s to 60.5 s, under the acceptance line, and half the cues were published.
  - *Note a playback reposition before the prefetcher's anchor seek.* The anchor seek's 15 MiB read went to the parse detour, which fetched an aligned 4 MiB block and spent its 4 s budget on 0.75 MB the reader never used. Noting the reposition (AE#782) removed that fetch. But the first frame stayed at 27.1 s, the position fell to 61.3 s, and the store-off cell got worse.
  - The first frame sits near 27.1 s whatever the side reader does on the link. The next thing to measure is whether the start waits on the subtitle selection itself, which lands at about 5 s, not on link bytes.

### Open

- **The first frame comes later with subtitles on**: 27.4 s against 22.8 s without them at 3 Mbit/s (36.3 s with the option off). It is not the prefetcher's anchor grace: the prefetcher pulls 1 MB from the origin, and holding it off the link until the first frame (see [Measured and rejected](#measured-and-rejected)) left the first frame at 27.1 s and cost position and cues. The prefetcher's open and Matroska cue-index prewarm beside the pump's first segment are the next suspects.

### Testing

- **URLSession hands response headers over only with body bytes**, so a test cannot hold a body at 0 bytes and observe the response. Tests hold bodies after a first chunk (`KeepAliveRangeOrigin.holdBodies(after:)`) and declare a `Content-Type` so no sniffing delays them.
- **The reader is not deterministic below its window.** A return below `winStart` takes the detour or a reconnect depending on measured throughput, so the option-off regression guard reads a file inside one window, front to back, and compares the request pattern captured against the pre-store reader.
- **Mutation-checked:**
  - the chunk path: serve, trim, write-back, store length;
  - the disk tier: spill, write skip over disk blocks, disk budget, allowance trim, re-attach, refresh, off-lock write, cancellation;
  - the tail prefetches: the store read, the write-back, and the Atmos pass's store.
- **Benches and test suites do not run at the same time.** `aetherctl play` runs AVPlayer, and concurrent AVPlayer processes starve the AVPlayer tests. Once, with four other AVPlayer processes running, `ItemSwapStillTests` saw AVPlayer's clock stall at 0. The test now waits for the clock to move.

## Not built yet

This change builds the store, every session reader on it, the disk tier and one-request origins, behind `sharesSourceBytes` (default off). Each item below is its own pull request, with tests, docs, a CHANGELOG entry and measurements on the bench below.

- Flip `sharesSourceBytes` to true after a field pass on hosts (the maintainer decides).
- Retained session adoption of the disk tier.
- Custom `IOReader` and HTTP disc readers.
- The one-reader optimisation.

## Test plan

House rules ([CONTRIBUTING.md](../../CONTRIBUTING.md)): swift-testing, files named after the behaviour, `waitFor` from `Tests/AetherEngineTests/Support/TestWaiting.swift`, no sleeps, no blocking syscalls on the test's own thread, `.offCooperativePool` where a test blocks.

### Unit tests (pure, no network)

- `ResidentRanges`: insert, merge, split, coverage queries, first hole, resident run, at block edges and at the short last block.
- `SourceByteStore`: read and write at arbitrary offsets and lengths; idempotent overlapping writes; reads across a block boundary; the last block; purge wakes waiters with `.storeDisabled`.
- Validators: a different total length, a different strong ETag, a weak ETag ignored, missing validators tolerated; purge and disable on mismatch.
- Eviction: pins respected, LRU inside a priority, memory budget enforced, partial blocks stay in memory, complete blocks spill to disk, the segment cache keeps priority on a short disk budget.
- Claims: register on first byte, update, release on each end reason; wait outcomes (resident, claim released, parked, aborted, deadline); the pump never waits on a slower claim (rate rule); a parked claim releases waiters at once.
- Concurrency: many writers and readers on one store with a deterministic schedule (no timing); no lock held across a simulated network call (assert with a lock-ownership probe).

### Reader tests (local HTTP origin)

- Two readers on one source: the second reads a range the first fetched, and the origin serves it once.
- Side reader ahead of the pump: the pump's later reads are store hits, and its connection reconnects at the first hole (assert the origin's served ranges).
- Pump ahead of a side reader: the side reader's reads are hits, no request.
- In-flight dedupe: two readers asking for one range at once cause one origin request.
- Restart at a keyframe inside delivered bytes: no refetch of the delivered part.
- Reopen: head and probe from the store.
- Validator change mid-session (origin swaps the file): store disabled, playback continues on network bytes, one log line.
- `OriginRequestBudget` limit of 1: a store hit and a claim wait take no slot; a second reader on a one-request origin reads only from the store.
- Teardown: `stopInternal` with readers waiting returns promptly and frees memory and disk.
- `sharesSourceBytes = false`: byte-for-byte today's request pattern (a regression guard on the served ranges).

### Contract suites to keep green

These suites cover what the store touches; they must stay green unchanged with the option off, and pass with it on where the behaviour is the same:

| Area | Test files |
|---|---|
| Detour cache, window, resident spans | `DetourBlockCacheTests`, `DetourBlockBudgetTests`, `DetourOriginTicketTests`, `Issue619ChunkedByteWindowTests`, `ResidentSpanTests`, `FragmentHeaderFetchTests` |
| Prewarm | `SourcePrewarmStoreTests`, `Issue551RedirectHandoffTests`, `Issue550CuePrewarmPolicyTests` |
| Origins and connections | `Issue377HeldConnectionTests` (and the other `Issue377*`), `Issue732PersistentHTTP1Tests`, `ForwardOnlyHeadIsKeptTests`, `DemuxerProfileTests` |
| Subtitle side readers | `Issue151SubtitleForwardPrefetchTests`, `Issue1022LandingWindowTests`, `Issue220PrefetchTimeBaseTests`, `Issue230PrefetchReadPositionParkTests`, `Issue240SideReaderLinkPriorityTests`, `Issue1031SplitOffsetReachTests` |
| I-frames and stills | `IFrameSideReaderTests`, `IFrameRenditionTests`, `IFrameSessionTests`, `IFrameRenditionEligibilityTests` |
| Restarts and parking | `Issue169*`, `Issue1095ParkedSessionCacheTests`, `Issue276RetainedCoverageTests` |
| Encrypted sources | `ClearKeyCENCDecryptionTests` |

Then the full default and all-traits runs:

```bash
swift test > /tmp/t.log 2>&1; echo "EXIT=$?"
swift test --enable-all-traits --scratch-path .build-alltraits
```

### Bench (real engine, local throttled origin)

Fixture: a synthetic 180 s 1080p H.264 Matroska at 12 Mbit/s CBR with 10 s GOPs, AAC, and an English SRT cue every 5 s (recipe in the [code map](shared-source-bytes-code-map.md#fixtures)). A second fixture with 2 s GOPs. A PGS fixture for the landing role.

Origin: `python3 Scripts/slowrange.py <file> <port> <kbps> 0.1`.

Matrix (two runs each, report both):

| Link | Subtitles | Reach | Seeks |
|---|---|---|---|
| 3 Mbit/s | off, SRT, PGS | 0, 60 | none; 90, 60, 120 s |
| 18 Mbit/s | off, SRT | 0, 60 | none; a burst of five 1 s apart |
| 60 Mbit/s | SRT | 60 | none |

Report per run: origin bytes, unique bytes (bytes covered at least once), the ratio, per-label network bytes, store hit bytes, position reached, rebuffer time, seek landings, memory peak (`memprobe`), disk peak.

## Acceptance criteria

1. **Duplicate ratio.** Subtitled Matroska at reach 60, 3 Mbit/s, no seeks: origin bytes over unique bytes at most **1.10** (today about 2).
2. **Playback.** The same run reaches within 5 % of the no-subtitle run's position (today 46.3 s against 63.3 s).
3. **No regression without subtitles.** Every no-subtitle cell within 2 % of today on position, rebuffer time and seek landings, and origin bytes no higher.
4. **Restart refetch.** A restart at a keyframe inside delivered bytes fetches 0 bytes of the delivered part (served ranges at the origin).
5. **Memory.** Peak resident store memory at or under the platform budget in every cell.
6. **Disk.** Store plus segment cache inside the session retention budget; the segment cache never loses a segment to the store.
7. **Off means off.** With `sharesSourceBytes = false` the origin sees the same ranges as today, in every cell.
8. **Suites.** Default and all-traits runs green; the doc checks (`Scripts/check-doc-links.py`, `Scripts/check-source-map.py`, `Scripts/check-test-hygiene.py`) pass.

## Risks

| Risk | Mitigation |
|---|---|
| Serving wrong bytes (origin changed, different headers) | Session-scoped key, validators on every response, purge and disable on mismatch, debug-build overlap equality asserts |
| The pump waits on a side reader and stalls | Rate rule: the pump waits only on a faster claim and only under `pumpClaimWaitSeconds`; parked claims release waiters; tests assert it |
| Lock contention on the hot read path | Leaf lock, short critical sections, copies outside the lock; measure with the existing `cpuprobe` lines; split per block if needed |
| Memory pressure on tvOS | 64 MiB default, partial blocks only in memory, complete blocks to disk, budget enforced on write |
| Disk use | One budget with the segment cache, segment cache first, free reserve honoured (`sessionCacheFreeReserveBytes`) |
| Reconnect churn from skipping resident runs | `skipRunBytes` threshold, measured; reconnects go through the existing ladder and budget |
| Teardown races (stale state between loads) | Store owned by the session, ended in `stopInternal`, waiters woken with `.storeDisabled`, a test that reloads during waits |
| Origins that punish extra requests | Hits and claim waits take no request slot; held and sequential origins never open side requests |

## Docs to update with the implementation

Same commit as the code, per the repository rules:

- `docs/architecture-native.md`: [Source connections](../architecture-native.md#source-connections) (a new bullet for the store), [Forward prefetcher](../architecture-native.md#forward-prefetcher) and [Sharing the link with video](../architecture-native.md#sharing-the-link-with-video) (what changes once bytes are shared).
- `docs/architecture-software.md`: the software host reads through the store.
- `docs/api.md`: the two load options and the `SessionCacheStatus` fields.
- `docs/formats.md`: the "prefetch costs a second read" line under Subtitles changes.
- `docs/measurements.md`: the bench results.
- `docs/cli.md`: the new flags and the tick field.
- `docs/source-map.md`: the new files (`Scripts/check-source-map.py` fails otherwise).
- `CHANGELOG.md` under `[Unreleased]`.

## Open questions

1. **Block size.** 4 MiB matches the detour cache. A 1 MiB block would waste less on short reads (stills, I-frames) and cost more bookkeeping. Measure with the matrix before changing.
2. **Claim waits for the pump.** Should the pump ever wait on a side reader's claim, or always fetch and let the side reader's later reads hit? The rate rule allows it only when the side reader is faster; measure whether that case occurs often enough to keep.
3. **Software packet cache.** The software host has its own compressed packet cache (`SoftwarePacketReadAhead`). The store sits below it and does not replace it; check that the two budgets do not starve each other on macOS.
4. **Host frame extractors bound to the session.** `makeFrameExtractor()` returns an extractor a host may keep after the session ends. Answered: an ended store plans nothing, so its readers fall back to network reads, and the one-request side-fetch ban lifts at `end()`, except after a failure: `publishError` ends the store with the ban kept, since the failed session's readers may still be mounted, and `stop()` or the next load lifts it.
5. **Default on.** The maintainer decides when to turn the option on by default, after host field passes.
