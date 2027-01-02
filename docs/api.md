# Public API reference

This file lists every public surface a host app uses, and the contracts where the host has to act. The README shows the shape of an integration; this file is what you check an integration against.

Every public symbol is part of the [stability contract](installation.md#stability-and-versioning). `Tests/AetherEngineTests/PublicAPIDocumentationTests.swift` fails the build when a host-facing public declaration is named nowhere in the docs, so this file cannot fall behind the code unnoticed.

The host contracts come first. A mistake there costs a shipped app a bug report, not a compile error. A working example of the live contracts, compiled against the engine: [`Examples/LiveHost/LiveChannelHost.swift`](../Examples/LiveHost/LiveChannelHost.swift).

- [The contracts a host has to answer](#the-contracts-a-host-has-to-answer)
- [Constructing and binding](#constructing-and-binding)
- [Loading](#loading)
- [Custom byte sources (`IOReader`)](#custom-byte-sources-ioreader)
- [Transport](#transport)
- [Time](#time)
- [What the session is doing](#what-the-session-is-doing)
- [Audio tracks](#audio-tracks)
- [Subtitles](#subtitles)
- [Live and DVR](#live-and-dvr)
- [Recording a live stream](#recording-a-live-stream)
- [Picture, layers and PiP](#picture-layers-and-pip)
- [Now Playing and the audio session](#now-playing-and-the-audio-session)
- [Stills and thumbnails](#stills-and-thumbnails)
- [Certificate trust](#certificate-trust)
- [Proxy configurations](#proxy-configurations)
- [Diagnostics](#diagnostics)
- [Optional components](#optional-components)
- [LoadOptions](#loadoptions)
- [Value types](#value-types)
- [Public but not host API](#public-but-not-host-api)

## The contracts a host has to answer

| Contract | What the host does |
| --- | --- |
| [How a load ends](#how-a-load-ends) | Let `CancellationError` through, count a failure once, classify on `$errorInfo` |
| [`.ended` is terminal](#ended-is-terminal) | Call `load(...)` again to replay |
| [Live: the retune request](#live-the-retune-request) | Subscribe to `liveSourceReset`, retry with `retryLiveSourceRecovery()` |
| [Live: exhausted verified replay](#live-exhausted-verified-replay) | With `hostRetriesExhaustedLiveReplay`, retry on `liveSourceReplayExhausted` |
| [Live: a resume that had to move](#live-a-resume-that-had-to-move) | Tell the viewer when `liveResumeClamped` fires |
| [The system asks for captions](#the-system-asks-for-captions) | Select a matching track on `systemCaptionRequest` |
| [The engine moves a refused session onto the software path](#the-engine-moves-a-refused-session-onto-the-software-path) | Observe `softwarePathEscalations`, or opt out |
| [A host that watches its own items](#a-host-that-watches-its-own-items) | Ask `failureDisposition(of:event:)` before acting on an item failure |
| [The audio tap ends with its session](#the-audio-tap-ends-with-its-session) | Re-install the tap when its stream ends |
| [The video frame tap](#the-video-frame-tap) | Install it again once the next session is ready, follow `$videoFrameTapState` for the neutral state |
| [Handing over the next audio track](#handing-over-the-next-audio-track) | On `didAdvanceToPreloaded`, move your queue and do not call `load()` for that item |
| [Correcting a `LoadOption` without restarting the item](#correcting-a-loadoption-without-restarting-the-item) | Use `reloadAtCurrentPosition(applying:)`, handle its refusals |
| [Rotating a credential without a rebuild](#rotating-a-credential-without-a-rebuild) | Call `updateRequestHeaders(_:)`, watch `sourceAuthorizationRefused` |
| [Overriding the decode path](#overriding-the-decode-path) | Set `preferredDecodePath = .software` when a native session shows nothing |
| [Reading whether the audio was delivered](#reading-whether-the-audio-was-delivered) | Demote on `.droppedNoPipeline` |
| [What must be set before `load()`](#what-must-be-set-before-load) | Set those engine properties first; know which options cost a reload |
| [Isolation, and what runs off the main actor](#isolation-and-what-runs-off-the-main-actor) | Call the blocking and threaded APIs from the right place |
| [Running several engines at once](#running-several-engines-at-once) | Use `.secondary` roles, `logTag`, and always `stop()` |
| [One FFmpeg, and it has to be the engine's](installation.md#one-ffmpeg-and-it-has-to-be-the-engines) (in Installation) | Keep a second FFmpeg from taking the engine's symbols |
| [Holding a second player beside the engine](installation.md#holding-a-second-player-beside-the-engine) (in Installation) | Link the engine into its own dynamic framework when the other FFmpeg is static |

The event subjects below (`liveSourceReset`, `liveSourceReplayExhausted`, `liveResumeClamped`, `systemCaptionRequest`, `softwarePathEscalations`) are `PassthroughSubject`s that live as long as the engine.

- Subscribe once, before the first `load()`. One subscription covers every later session.
- Nothing is replayed, so a late subscriber misses earlier events.
- Subscribing again on every load stacks duplicate sinks.
- Only the engine sends on them, never the host.

### How a load ends

**What the host must do:** let `CancellationError` pass without treating it as a failure, count a failure once (it is reported twice), and classify failures on `$errorInfo`, never on the message text. Every kind a failure can carry is listed under [`PlaybackErrorKind`](#playbackerrorkind) below.

`load(...)` reports a failure twice on purpose: it throws, and `state` publishes `.error`. A host that counts both counts one failure as two.

| What happened | `load()` | `state` |
| --- | --- | --- |
| The source could not be opened, probed, or routed | throws | `.error(message)` is published as well |
| The native session reported a terminal source failure while starting (AE#1124) | throws | `.error(message)`; `errorInfo` carries that failure's kind (for example `.storageExhausted`), not `.sourceOpenFailed` |
| A newer `load()` or a `stop()` superseded this one | throws `CancellationError` | belongs to the successor, untouched |
| The Task awaiting it was cancelled while it ran (Sodalite#173) | throws `CancellationError` | `.idle`; the native host is kept for the next load, as with a newer `load()` |
| AVPlayer refused the media during startup, and the engine rebuilt the session on the software path (AE#561) | keeps waiting, then returns (or throws what the rebuild threw) | whatever the rebuilt session reaches; `softwarePathEscalations` fires with `duringStartup` |
| The readiness gate's last fallback, the media playlist, died too (AE#1151) | throws | `.error(message)` with the failure the gate held |
| A custom `IOReader` whose initial probe failed | throws | `.error` |
| Dolby Vision Profile 5 that VideoToolbox cannot open on the software host ([Known limitations](formats.md#known-limitations)), or Profile 20 | throws `AetherEngineError.dolbyVisionUnplayableOnSoftwarePath(profile:)` | `.error` |
| An HLS playlist handed to the raw live path by a custom reader | throws `AetherEngineError.hlsPlaylistOnRawLivePath` | `.error` |
| An encrypted MP4 loaded without `LoadOptions.decryption` keys for it (AE#1180) | throws `AetherEngineError.encryptedWithoutKey` | `.error` |
| An encrypted MP4 whose `LoadOptions.decryption` key is wrong, or names none of its key IDs (AE#1180) | throws `AetherEngineError.decryptionFailed` | `.error` |
| An encrypted MP4 whose first samples are clear meets a sample the keys do not cover after the load returned (AE#1180) | already returned | `.error(message)`, `errorInfo.kind` `.encryptedWithoutKey` or `.decryptionFailed` |
| The session died after the load returned (source loss, a reload that never became ready, a track switch that failed) | already returned | `.error(message)` only |
| A live session the engine cannot revive | already returned | no `.error`; `liveSourceReset` fires instead |

#### `CancellationError` is not a playback failure

Let `CancellationError` through untouched. A superseded load throws it at its first checkpoint, so every channel zap, every next-episode call and every `stop()` during a load produces one. A host that retries, falls back to a second engine, or shows an error whenever "load threw" ends up reacting to its own navigation.

A load the ENGINE superseded does not throw it. When the software-path rebuild (below) takes over the startup, the `load()` the host awaits follows the rebuild and keeps waiting, as it does across a #361 reroute (AE#629).

#### The message is a payload, `errorInfo` is the key

Log the message inside `.error` verbatim, but do not classify on it. It comes from two places:

- **The engine's own sentence.** It names the cause, not the symptom. Examples: `"AVFoundation built no track for it within 45s and the source's carriage could not be identified"` (the number follows `LoadOptions.nativeRemoteHLSReadinessBudgetSeconds`), `"Live source unavailable"`, or the Dolby Vision hardware refusal. A host timeout that fires first replaces it with the host's own sentence.
- **Forwarded from the failure underneath.** On the native paths this is `AVPlayerItem.error.localizedDescription` verbatim. AVFoundation localizes it into the device language. The `NSError` domain and code survive only if the localized text happens to contain them.

`$errorInfo` publishes a `PlaybackErrorInfo` beside the state. Its fields:

- `kind`: a `PlaybackErrorKind` naming what failed, in a form that survives a locale and a release
- `underlyingDomain`, `underlyingCode`: the underlying `NSError` domain and code wherever a Foundation / AVFoundation failure is involved. A non-nil `underlyingDomain` also marks the messages whose text the OS has localized.
- `hlsDiagnosticReason`: see [HLS ingest failures](#hls-ingest-failures)
- `ffmpegErrorCode`: see [FFmpeg error codes](#ffmpeg-error-codes)
- `message`: the payload described above

```swift
player.$state
    .sink { state in
        guard case .error = state, let info = player.errorInfo else { return }
        analytics.record(failure: info.kind.rawValue,          // stable token, carries no origin
                         domain: info.underlyingDomain,
                         code: info.underlyingCode,
                         route: player.videoRoute.rawValue,
                         checkpoint: player.startupProgress?.checkpoint.rawValue)
        log(info.message)                                      // for a human, not for a bucket
    }
```

- `errorInfo` is assigned before `state`, so a `$state` sink reads this failure's info, not the previous one's.
- It is cleared when the state leaves `.error`, so the two cannot drift apart.
- Classify on `kind`. Substring rules over the message put every non-English device into "other".

#### `PlaybackErrorKind`

A string-backed struct, not an enum, so a kind added in a minor release cannot break a host's `switch`. Raw values are API and do not change.

The kinds: `.sourceOpenFailed`, `.sourceRefused`, `.customSourceProbeFailed`, `.hlsFormatUnsupported`, `.hlsIngestFailed`, `.liveSourceUnavailable`, `.hlsPlaylistOnRawLivePath`, `.dolbyVisionRequiresHardware`, `.demuxedAudioLiveUnsupported`, `.nativeItemFailed`, `.airPlayReceiverRefused`, `.noPlayableTrackWithinBudget`, `.masterPlaylistRejected`, `.vodSourceFailed`, `.sourceRateLimited`, `.softwarePipelineFailed`, `.audioSessionFailed`, `.reloadFailed`, `.liveReloadNeverReady`, `.audioTrackSwitchFailed`, `.audioBridgeProducedNoOutput`, `.storageExhausted`, `.sourceCertificateRejected`, `.sourceFabricatesRanges`, `.encryptedWithoutKey`, `.decryptionFailed`.

Kinds that need their own handling:

- **`.sourceRateLimited`** is the one to branch on separately: the source is being metered, not lost. See [Origin refusals](#origin-refusals-sourcerefused-and-sourceratelimited).
- **`.sourceRefused`**: the origin answered an HTTP status other than a rate limit instead of media; `underlyingCode` is the status. See [Origin refusals](#origin-refusals-sourcerefused-and-sourceratelimited).
- **`.sourceCertificateRejected`**: the transport was refused over certificate trust; `underlyingCode` is the `NSURLErrorDomain` code. See [Certificate refusals](#certificate-refusals-sourcecertificaterejected).
- **`.audioBridgeProducedNoOutput`** means demote to another player, not stop. The source's audio had to be transcoded into fMP4 (MP3, MP2, DTS, TrueHD, Vorbis, PCM) and produced no encoded audio at all. The mp4 muxer derives its sample entry from a written packet, so it could not build one (AE#396). The source is neither gone nor unreadable: a second player that decodes the track itself plays the file. See also [Reading whether the audio was delivered](#reading-whether-the-audio-was-delivered).
- **`.storageExhausted`** is neither a source nor an audio failure. The volume holding the loopback segment cache (the temporary directory) filled up, so no segment could be written (`underlyingCode` is `-28`, `AVERROR(ENOSPC)`). The source, its audio and every other player are fine. The same load succeeds once space is freed. It also fires when a write would break `sessionCacheHardLimitBytes` or `sessionCacheFreeReserveBytes` ([Whole-session segment storage admission](#whole-session-segment-storage-admission)), with the same `-28`, even though the volume itself may still have room.
  - Before the first segment is stored it arrives at once, without a muxer rebuild: every rebuild would fail the same way and restart at 0:00, losing the resume position. Later in a session the rebuilds run first, since a brief dip below the free reserve can clear.
  - A track switch or reload that rebuilds the session onto a full volume reports `.storageExhausted` too, not `.audioTrackSwitchFailed`. Switching again would fail the same way.
- **`.sourceFabricatesRanges`** asks for a different load, not a retry. Load the source again with `sequentialOrigin` and `declaredDurationSeconds` (see [`sequentialOrigin`](#sequentialorigin)). The origin answered a byte range with other bytes (AE#958): a `206` named the requested offset, but the body did not hold the bytes the reader already had there. An IPTV timeshift archive answering on its own chunk boundary does this. Nothing past byte 0 can be placed.
- **`.encryptedWithoutKey`** asks for keys, not a retry. The source's audio or video is CENC-encrypted and `LoadOptions.decryption` held no key for it. Load it again with the keys (see [`decryption`](#decryption)).
- **`.decryptionFailed`** asks for the right key, not a retry. Keys were given, but the samples they decrypt do not decode, or a track's key ID has none of them. Fetch the key again and load with it.
- **`.airPlayReceiverRefused`** is about the TV, not the source. The AirPlay receiver failed the item with `-11870`, or refused the master with an error (`-11870`, `-11868` or `-11848`) and then never started on the media playlist (AE#1356, AE#1541). Before, the first case arrived as `.nativeItemFailed` and the second not at all. Offer playback on the device or another receiver. See [Catching the silent refusal](formats.md#wireless-airplay-86-227).
- **`.liveSourceUnavailable`**, **`.hlsFormatUnsupported`**, **`.hlsIngestFailed`**, **`.customSourceProbeFailed`**: see the sections below.

How these kinds arrived in earlier releases is in [measurements.md › API history notes](measurements.md#api-history-notes).

#### Which kind a failed source open publishes

- **Custom source probe failed:** `.customSourceProbeFailed`, with the probe error's `underlyingDomain` and `underlyingCode` when available. It is set before the terminal `.error` state arrives, so a state observer reads the cause from `errorInfo` without parsing the message.
- **The engine's own live HLS ingest** is the exception. This is `HLSLiveIngestReader`, which a known HLS playlist URL on the live path loads through. When its probe failed because the origin refused the live playlist, the load publishes the origin's answer, as an HTTP reader's failed open does: `.sourceRateLimited` (429/503/509) or `.sourceRefused` with the status in `underlyingCode`. When the playlist could not be reached at all, it publishes `.liveSourceUnavailable`. So a host does not mistake a refusal for a stream it cannot play.
- **A plain-URL live open** (`isLive`) that the origin answers with a status fails the same way (#796). A 500 or 502 is asked once more first. A 2xx answer with a short text notice instead of media fails the same way too: that is how an Xtream panel at its connection cap answers, and it publishes `.sourceRateLimited` with 509 (#925).
- **A TLS trust refusal** on either publishes `.sourceCertificateRejected`.
- **Only a live open that reaches nothing** publishes `.liveSourceUnavailable`. The reconnect ladder first tries to ride out a transport failure. When the start gives up, the last connection's URL error domain and code are in `underlyingDomain` / `underlyingCode`. A transport failure does not prove that the media format is unsupported.
- **A live open that gets only a few bytes per request** publishes `.liveSourceUnavailable` too. Some panels answer a channel that is still starting with a short body labelled as TS, or with text and no length. A connection that ends with 64 KiB or less does not count as delivering, so the open retries on the never-productive ladder (five requests, about 15 s) and then fails. A low-bitrate stream that closes its connection every few hundred KB still reconnects at once.
- **A dead live channel whose server keeps answering** ends too (AE#1520). Some servers answer every request with 200, the channel's last few hundred KB and a clean close. More than ten such connections within a second are followed by a wait. So are more than ten in a row within 10 s that start with the same bytes and hold 512 KB or less, which is what a slower server sends. When every answer starts with the same bytes, the wait grows from 1 s to 8 s, the reader gives up after twelve of them, and the session goes on as with any lost live source. `playbackPhase` stays `.stalled(reconnecting: true)` through those waits and the answers between them. Answers with new bytes wait 1 s and are never given up on.

#### Origin refusals: `.sourceRefused` and `.sourceRateLimited`

Both kinds mean the origin answered the source request with an HTTP status instead of media. `underlyingCode` is that status.

- `.sourceRefused` is the origin's verdict on the resource or on itself: a 401/403 refusal (on a connection-capped IPTV panel this most often means "the slot is still held"), a 404, a 5xx.
- `.sourceRateLimited` is the same answer in the rate-limit shapes (429/503/509). It is split off because the recovery differs: the source is being metered, not lost. The same request is expected to work later, and a handoff to a second player meets the same meter (AE#377).

**The seekable TS ingest does not re-ask a refusing origin at once (AE#1084).** A 429/503/509 on one of its segments is booked on the playlist's origin, as the HTTP reader books it, and ends the ingest. The session then revives it on the same widening wait as a metered HTTP source (3, 8, 20, then 45 s) and publishes `.sourceRateLimited` once that budget is spent. A reset, a stall or another 5xx on a segment is still retried in place, up to three times, 0.5 and 1 s apart.

Both differ from `.sourceOpenFailed`, which is what a corrupt or unreadable source produces.

#### A source that keeps dropping: `.vodSourceFailed`

A VOD source that drops the connection mid-session (a reset, a short read, a close without a status) is reopened by the engine at the playhead. Each reopen reads as `.stalled(reconnecting: true)` while it runs. Two limits decide when the engine stops and publishes `.vodSourceFailed` instead:

- **A source that sends nothing at all gets a minute (AE#1496).** After the first reopen, a drop without one new byte from the source is not counted below. The engine waits 2, 4, 8 and then 15 s between tries, 60 s in all, and reports `.stalled(reconnecting: true)` meanwhile. New bytes end that stretch. The reader's own reconnects (84 s or more) come before it.
- **Two drops in a row without new media.** Once the session stored a segment after a reopen, the next drop counts as a new outage, so a long film that heals every outage keeps playing.
- **Five reopens in any ten minutes, progress or not (AE#1085).** A source that is cut every few seconds and delivers a little in between used to be reopened for the whole film. On a panel that allows one connection per account, that churn is what gets an address blocked. The sixth drop inside the window now ends the session, so the host's own reconnect policy decides whether and when to open the source again.

The software path keeps the failure to itself while it still has packets to play, and asks the source again every 5 to 30 s (AE#1497, see [A source that comes back](architecture-software.md#a-source-that-comes-back)). It publishes `.softwarePipelineFailed` only when those packets have run out.

Refusals (above) and refused credentials (see [Rotating a credential without a rebuild](#rotating-a-credential-without-a-rebuild)) have budgets of their own and do not count here.

#### Certificate refusals: `.sourceCertificateRejected`

The transport was refused over certificate trust, so there was never a response to carry a status.

- `underlyingCode` is the `NSURLErrorDomain` code (-1200 through -1206).
- The message is the engine's own English sentence rather than the OS one, so a pasted report says the same thing on every device.
- It reaches a host from either path. On the FFmpeg path the reader types the failed open. On the native path the engine finds the URL error under AVFoundation's own error, which is where it sits.

Nothing about the media is wrong and no retry helps. A self-signed or private-CA origin needs a trust decision the host makes (AE#495, see [Certificate trust](#certificate-trust)).

#### HLS ingest failures

Outside live startup:

- `.hlsFormatUnsupported` identifies an HLS segment, encryption or demuxed-audio layout the ingest cannot handle.
- `.hlsIngestFailed` identifies invalid playlists, invalid responses, decryption failures or an ingest stall.

Both keep the underlying `HLSIngestError`; for diagnosis, use the optional subreason below. These kinds describe the failure. They do not pick a host's retry or fallback policy. Live startup keeps `.liveSourceUnavailable`, except for HTTP and TLS refusals; the original cause stays available as described under [Diagnostics](#diagnostics).

`PlaybackErrorInfo.hlsDiagnosticReason` carries an optional `HLSIngestDiagnosticReason` (a fixed set of values) taken from an underlying `HLSIngestError`, also through Foundation error wrappers. `HLSIngestError.diagnosticReason` exposes the same value directly.

- Each of these causes has its own stable raw value: missing EXTM3U, missing TARGETDURATION, an empty segment list, invalid response/encoding, an `EXT-X-BYTERANGE` the playlist or the origin's answer cannot satisfy (`invalidByteRange`), unsupported encryption, and key/decryption failures.
- An unknown playlist or decryption message maps to a fixed fallback value, never to a new token that contains the message.
- The field adds detail only. It does not change the failure's classification or recovery policy.
- Explicit `HLSIngestError` NSError codes match the historical Swift bridge; its error domain and human-readable descriptions are kept.
- The message is still free-form payload, not safe structured telemetry.

#### FFmpeg error codes

`PlaybackErrorInfo.ffmpegErrorCode` optionally carries the original negative FFmpeg result of a demux failure, also through an NSError wrapper. It is separate from `underlyingCode`, where the historical `AetherEngine.DemuxerError` case codes remain
0 (open), 1 (stream information), and 2 (read).

- A thrown demux NSError carries the same FFmpeg value under `AetherFFmpegErrorCode` in `userInfo`.
- Missing or invalid metadata leaves the field nil. The existing error domain, message and case code keep their meaning.
- For FFmpeg-specific diagnostics or compatibility decisions, use this field. Do not read a case code as an FFmpeg result.

#### Software live read failures

A read failure on a software live source, including an interrupted verified replay, reports `liveSourceUnavailable`, not `softwarePipelineFailed`. The source broke off; that is no evidence that the codec needs a different engine. The host picks retry timing through its usual live recovery policy. The software route's error stays available through `$errorInfo` and `.error`.

### `.ended` is terminal

`.ended` is terminal for the engine's own calls. One exception is below.

**What the host must do:** to replay, call `load(...)` again.

`.ended` means the source played to completion, on any backend. It is not a pause at the last frame:

- `seek(to:)` is rejected with `SeekEvent.Rejection.noActiveSession`
- `play()` and `togglePlayPause()` do not revive the session

This is on purpose: a play press racing a host's end card must not quietly restart a finished session (#63/#164).

**The one way out: a seek on the AVPlayer itself** (native route, AE#1353). AVKit's scrubber, the native PiP window, or a host calling `currentAVPlayer.seek(to:)` can move an ended item back. Once the item stands more than 2 s from where it ended, the state follows the transport again: `.paused`, `.playing` when the player rolls, or `.loading` while it waits for data. The next end publishes `.ended` again.

**What the host must do:** treat leaving `.ended` as the viewer dismissing the end. Close the end card, cancel an autoplay countdown, and keep end handling (marking watched, advancing) safe to run a second time for the same item.

A VOD **parked at its final frame** without having ended (scrubbed or paused there) is a different case. It does resume: `play()` rewinds to the start first.

The clock stops too, on both backends. `clock.currentTime` and `clock.sourceTime` settle on the last sample and stay there. A progress bar bound to them holds at the end instead of running past `duration`.

Builds before 6.28.0 (software path) and 7.27.0 (audio-only path) behave differently here: [measurements.md › The clock after `.ended`](measurements.md#the-clock-after-ended).

### Live: the retune request

**What the host must do:** subscribe to `liveSourceReset` once, before the first live load (the subject lives as long as the engine and has no replay). When it fires, back off, then call `retryLiveSourceRecovery()`. If that returns `false`, run a bounded full-load policy. Keep one recovery in flight.

```swift
player.liveSourceReset            // PassthroughSubject<Void, Never>; one subscription per engine, no replay
```

Left unsubscribed, a channel stops while the engine still reports a session. From the outside that looks like a slow session. The guard, written out: [`Examples/LiveHost/LiveChannelHost.swift`](../Examples/LiveHost/LiveChannelHost.swift).

**When it fires.** The event asks the host to negotiate the source again. It fires when:

- the engine's bounded recovery round cannot continue acquiring the source, for example after a changed track layout, or ordinary source loss that used up in-engine recovery
- the stalled consumer asks for the source to be acquired again
- a live MPEG-TS source restarted its clock, the audio stream the session plays is absent from what follows, and the sound is on a stream the session cannot take in place ([formats.md › Discontinuities in a live MPEG-TS source](formats.md#discontinuities-in-a-live-mpeg-ts-source))
- verified replay cannot reach new media (by default; see [exhausted verified replay](#live-exhausted-verified-replay) for the opt-in alternative)
- a live HLS ingest reaches an fMP4 init section (`EXT-X-MAP`) whose bytes changed and the session cannot continue in place: a changed video configuration, a demuxed audio rendition, or the software route ([formats.md › fMP4 segments](formats.md#fmp4-segments-ext-x-map))

**What the engine tries first.** An interrupted exact replay first tries the bounded in-engine source reopen, when there is a URL or a fresh-reader factory. The reopen:

- keeps the same cache, player item and bounded exact-packet history, so media already in the DVR window is not appended twice, even when the viewer is behind live
- retires the failed connection before opening the replacement
- continues in place when the new data overlaps completely; an ambiguous clock reset gets ordinary discontinuity handling

Recovery onto a fresh source ends an active recording with `sourceReset`. It never splices a new source into the old file.

**How to answer.** After your own backoff, try `retryLiveSourceRecovery()` first. A native live session that has produced media before can renew its source and keep its DVR timeline, even before any replay was detected.

- `false` means fresh negotiation is needed, for example after a changed track layout, or for a custom reader without a reopen factory. Use a bounded full-load policy then.
- Do not turn ordinary source loss into a decoder compatibility failure just because an origin stays unavailable.

**A same-URL retune is cheap.** The engine remembers the #168 carriage verdict (a master that advertises HEVC but delivers MPEG-TS) per exact absolute URL for six hours, 32 entries. So the retune goes straight onto the live ingest, and does not pay again for the doomed native mount and its watchdog grace.

A URL with a rotated per-session token misses that memory, so every retune pays the one-time discovery again. That matters where the first-frame budget is measured on retunes too.

**Where the token rotates**, the host has a key the memory lacks: the channel. `$videoRoute` publishes the reroute as it happens (`.remoteBypass` becomes `.loopback`). A host can store that verdict under its own channel id and open the channel's next session on the ingest directly, in one of two ways:

- with `nativeRemoteHLS: false` (from 6.24.0 an `m3u8` on the raw live path is routed onto the ingest reader, at the cost of one failed open)
- by handing `HLSLiveIngestReader` to `.custom(_:formatHint: "mpegts")` itself, which costs nothing at all

Either way skips the native mount and up to 4 s of carriage-watchdog grace per retune, whatever the URL looks like this time.

### Live: a one-shot live URL

**What the host must do, if its origin replays:** set `liveReopenURL` before `load`, and return the URL with a fresh session id. Return nil to reopen the loaded URL.

```swift
player.liveReopenURL = { loaded in
    var parts = URLComponents(url: loaded, resolvingAgainstBaseURL: false)
    parts?.queryItems = parts?.queryItems?.map {
        $0.name == "SessionID" ? URLQueryItem(name: "SessionID", value: UUID().uuidString) : $0
    }
    return parts?.url
}
```

**Why.** Some origins treat a live URL as one session. An HDHomeRun tuner opened a second time with the same `ClientID` and `SessionID` replays that session from its start instead of joining at live (AE#1100: the second open delivered the first one's bytes again, 25 MB in 6 s). Every reopen of the loaded URL then puts the viewer minutes behind.

**When the engine asks.** Before each time it opens a live URL source again inside the session:

- an audio-track switch that reloads the session (not the in-place switch of the software live route)
- `reloadAtCurrentPosition()`, which the return from the background also runs
- each reconnect of a live connection that dropped, on both routes, and each attempt of the native route's own source reopen

It is handed the URL the session loaded, every time, so the closure needs no state of its own. The reconnects run off the main actor, so keep it quick and never block in it. It is not asked for a custom source or for VOD. The native route reads the value the session loaded with, so set it before `load`.

### Live: exhausted verified replay

**What the host must do:** only if it sets `LoadOptions.hostRetriesExhaustedLiveReplay = true`, subscribe to `liveSourceReplayExhausted` and retry with `retryLiveSourceRecovery()` under its own backoff.

`liveSourceReplayExhausted` is an engine-lifetime subject (one subscription per engine, no replay). It fires when native HLS recovery has verified the packets it already admitted but cannot reach new media.

- It fires only for a session loaded with `LoadOptions.hostRetriesExhaustedLiveReplay = true`. Without that option, the same exhaustion publishes `liveSourceReset`, so a host that only knows that event still retunes.
- Production pauses, while the cached DVR media and the replay history stay available.
- It is a source recovery event, not a codec failure, and not a requirement to show an error.

`retryLiveSourceRecovery() -> Bool` resumes source acquisition into the same cache and consumer item.

| Returns | When |
| --- | --- |
| `true` | the retained session accepts the request, or has a retry in flight |
| `false` | after stop/replacement, on unsupported routes, or when a changed track layout requires fresh negotiation |

- Concurrent calls coalesce.
- A stalled live producer can be renewed this way too. Its reader is cancelled, and its pump must finish before the history moves to a replacement.
- A new exhaustion publishes the subject again. Retry delays, cancellation and any overall limit are the host's to decide.
- Calling `load` or switching decoders instead throws this history away and can replay the old broadcast.

Once a session has verified replay, a later source-open exhaustion keeps this same contract, even if an earlier reconnect produced new media. A changed track layout still uses `liveSourceReset` for fresh negotiation.

### Live: a resume that had to move

**What the host must do:** subscribe to `liveResumeClamped` and tell the viewer when the resume moves. Hosts that manage their own position can disable the pause clamp and stall recovery independently.

```swift
player.liveResumeClamped          // PassthroughSubject<LiveResumeClamp, Never>; one subscription per engine, no replay

public struct LiveResumeClamp {
    public let skippedSeconds: Double      // content skipped by the resume
    public let behindLiveSeconds: Double   // where the resume landed; 0 for an edge snap
    public let cause: Cause                // .pause, .stall or .outage
}
```

A session paused for longer than its DVR depth has lost the position it was parked on: the sliding window dropped it. So the resume cannot start where the pause stopped. `clampsLiveResumeToWindow` (default on) moves it to the oldest retained point, or to the live edge on a live-only session. This event fires when that happens.

It exists so the host can tell the viewer; without it, the resume moves silently ([measurements.md › Live resume clamp](measurements.md#live-resume-clamp)). Both fields are ready to show, with no arithmetic against a window the host cannot see: "you missed fourteen seconds", or "continuing twenty-five seconds behind live".

`LoadOptions.clampsLiveResumeToWindow = false` leaves pause recovery to the host. The engine logs the deferral.

[Live-only catch-up](#catching-up-after-a-stall) also sends this event, with `cause` `.stall` or `.outage`. A notice worded for a pause ("the pause outlasted the buffer") should check for `.pause`, since the viewer of a stall never paused. An outage swap reports the target when the engine replaces the item. The playlist may grow during the swap and AVPlayer can start on a segment boundary. `behindLiveSeconds` is zero for a join at the item's live edge. Set `LoadOptions.rejoinsLiveEdgeAfterStall = false` to keep the held position after buffering and outages.

### The system asks for captions

**What the host must do:** subscribe to `systemCaptionRequest` and answer by selecting its own matching track, if it wants the behaviour.

```swift
player.systemCaptionRequest       // PassthroughSubject<SystemCaptionRequest, Never>; one subscription per engine, no replay
```

iOS 26's Automatic Subtitles (shown when muted, on skip back, or on a language mismatch) turn captions on, and there is no API to read that setting. The selection itself is the only request a host can see. The engine deselects its own rendition, because in fullscreen it would draw a caption box over the host's overlay. Then it forwards the request with the language the system named.

Each request carries `trackID`, the id of the engine's subtitle track behind the picked option (the same id as in `subtitleTracks`). Select by that id when it is there. Two tracks in one language, like a forced English ahead of a full one, share the language, and only the id says which one was picked (AE#1141). It is nil when no track backs the option; then fall back to `language`.

### The engine moves a refused session onto the software path

**What the host must do:** nothing, unless it runs its own fallback ladder. Then set `escalatesToSoftwarePath = false` and handle the failure as `.error`. Either way, `softwarePathEscalations` reports each rebuild.

```swift
player.softwarePathEscalations   // PassthroughSubject<SoftwarePathEscalationEvent, Never>; one subscription per engine, no replay
options.escalatesToSoftwarePath  // default true; false declines the rebuild
```

**What it does.** Sometimes AVPlayer fails a native item over the MEDIA itself (`CoreMediaErrorDomain`, typically `-19602` on a sample Apple's parser refuses). Every native recovery would reload the same bytes. So the engine does not end the session: it spends one rebuild per session on `SoftwarePlaybackHost`, at the session's playhead (AE#561). libavcodec skips the frame Apple refused and plays on.

**Where it applies.**

- On the remote-HLS bypass, only for a finite playlist (AE#990) or a growing `EVENT` one (AE#1249). The rebuild is the same load with `.software`. A playlist of MPEG-TS segments plays from the seekable TS ingest. Any other playlist mounts on AVPlayer once more and surfaces that failure.
- A live bypass keeps its own reroutes onto the live ingest.
- Not on a session already asked onto `.software`.
- Not for a URL-loading failure, which both paths would read through the same reader.
- Whether the software path can serve the source at all is the same check a `preferredDecodePath` correction runs.

**What the event carries.** It fires the moment the rebuild starts. It carries:

- the failure it absorbed, as the `PlaybackErrorInfo` it would have published (`kind` `.nativeItemFailed`)
- the position
- whether a `load()` was still waiting

- If the rebuild fails, the original failure is published as `.error` the usual way.
- If it succeeds, `videoRoute` moves to `.software`.
- A take during startup does not end the host's `load()` with a `CancellationError`. That call keeps waiting across the rebuild and returns the probe it already assembled.

**Opting out.** A host that re-plans a failing title with its own ladder (a transcode rung, a second player) sets `escalatesToSoftwarePath = false` and gets the failure as `.error`. It is a tuning field, correctable through `reloadAtCurrentPosition(applying:)`.

**H.264 HDR on the media playlist on tvOS.** When an H.264 HDR source plays the media playlist to a panel known to be in SDR (after a display refusal the engine latched, in this session or an earlier one, or on a display not eligible for HDR), AVPlayer shows it in wrong colours on tvOS. The engine takes the same step there, once the media playlist is mounted. The absorbed failure carries the domain `AetherEngine.H264HDRMediaPlaylist` and the code of this session's refusal, whether the playing item was refused or the #35 gate absorbed it. It carries 0 when the route was media-direct from the start (an earlier title's refusal latched, or a display not eligible for HDR). The media playlist still plays here, only in the wrong colours, so a rebuild refused before it tore the session down publishes no `.error`: the session stays on the media playlist. See [formats › HDR routing](formats.md#hdr-routing).

**Live joins.** A live join takes the same step when the source delivers video for the whole keyframe wait (15 s), but no picture the native route can start a segment on: no IDR, and no recovery point with `recovery_frame_cnt` 0. A feed that carries only gradual intra refresh looks like this (AE#627). Reopening would join the same bitstream, so the first join does not spend its reopen cycles on it.

- The absorbed failure carries the domain `AetherEngine.LiveJoin`.
- With `escalatesToSoftwarePath = false`, or when the step is not on offer, the join ends as `liveSourceReset` right there. The reopen cycles would have ended it the same way a minute later.
- A starvation after the session has produced segments keeps its reopens.

### A host that watches its own items

**What the host must do:** nothing, if it only watches `state`. A host that observes `currentAVPlayer`'s items itself asks the engine before it acts on a failure.

```swift
// in your AVPlayerItem.status or failedToPlayToEndTimeNotification handler, on the main actor
switch player.failureDisposition(of: item, event: .statusFailed) {   // or .failedToPlayToEnd
case .notCurrentItem: handleItYourself()
case .absorbed, .confirming, .surfaced: break   // the engine recovers, or publishes state = .error
}
```

**Why it exists (AE#1151).** A host's observer and the engine's see the same KVO change about a millisecond apart, and the host's often runs first. So a failure the engine was about to recover in place looked like one it had left to the host. On an Apple TV behind a panel that refuses HDR, a host rebuilt a session the engine had already moved to the media playlist: ready came after 10.4 s instead of about 5 s, and the AE#1095 parked session was lost.

**Why the order does not matter.** The verdict is decided once per item and event, by whichever asks first, and the other reads the same one. That holds even where the engine consumes one-shot state on the way (the 2D fallback, the origin reroute).

| Answer | Meaning |
| --- | --- |
| `.absorbed(reason)` | The engine took the failure over: `.readinessGate`, `.displayRejection`, `.originRefusal`, `.stereoRefusal` or `.softwarePath`. A new item follows, or `state = .error` if the recovery fails. |
| `.confirming` | The engine watches for 5 s whether the player recovers by itself, then clears the failure, recovers, or publishes `state = .error`. |
| `.surfaced` | The engine publishes `state = .error` for it. |
| `.notCurrentItem` | Not the item the engine plays: one it replaced already, or any item while the session runs on the software path. |

Every failure of the engine's current item ends in a recovered item or in `state = .error`. Two used to end in neither, which is why hosts kept their own observers. A loopback `failedToPlayToEndTime` before the first frame was only logged; it is now confirmed over the same 5 s window and then handled as a startup failure, with the error the notification carried. And the readiness gate's last fallback, the media playlist, discarded its own outcome while the host had held the item's `.failed` for the gate; a dead media item now ends the load.

### The audio tap ends with its session

**What the host must do:** re-install the tap whenever its stream ends, and check `audioTapHasDeliverySource` right after installing.

`installAudioTap()` returns an `AsyncStream<AudioTapBuffer>` bound to the session it was installed against. It finishes on:

- `load()`
- `stop()`
- a **session-preserving reload**: an audio-track switch, a subtitle-track switch, a disc-title switch, `reloadAtCurrentPosition()`

Re-install on stream end to follow the new session (#356). This is on purpose. Each install gets a fresh monotonic filter, so the new session's timeline starts clean. Otherwise it would be stitched across a reload that resumes slightly behind the old position.

Read `audioTapHasDeliverySource` synchronously after installing. `false` means the stream will finish without yielding anything: no session, a video-only source, or a backend with no tap path. Fail loudly then, instead of awaiting an empty stream.

**Dialogue only.** `installAudioTap(channels: .dialogue)` builds the mono output from the front-centre channel alone, not from every channel (#908). On a 5.1 or 7.1 mix the dialogue sits there. A speech recognizer working on the full downmix hears it under the score and effects of the other channels.

- The format does not change.
- A source with no centre (mono, stereo, 2.1, a discrete layout) is delivered as the downmix. Every `AudioTapBuffer` says which it carries in `channels`, so a host can tell an isolated centre from the fallback.
- A source that states only a channel count is read in the default order for that count.
- Dialogue that lives only in Atmos objects is not in the centre channel and is missed either way.

### Correcting a `LoadOption` without restarting the item

**What the host must do:** to change an option on a playing session, call `reloadAtCurrentPosition(applying:)`, not a fresh `load()`. Handle its two refusals, and do not use it to change `autoplay`.

`reloadAtCurrentPosition(applying:)` is the session-preserving rebuild, but it replays options the host corrected instead of the session's own (#460).

```swift
try await player.reloadAtCurrentPosition { $0.httpHeaders["Authorization"] = "Bearer \(fresh)" }
```

The closure receives the options the session is CURRENTLY running on. That is not always what was passed to `load`, because the engine rewrites its own routing fields on a reroute. Change what needs correcting and leave the rest alone.

The change is installed into the session before the rebuild. So every internal reopen after it (an audio switch, a background reload) replays the correction and does not fall back to the load-time value.

**Why not a fresh `load()`.** `load` cannot set `subtitleSessionCarryover` or `isLiveRejoin`; only the engine can. So a fresh load wipes the following, and re-derives it by auto-selection:

- the id-exact external-subtitle registry
- every mid-session `addExternalSubtitleTrack`
- the host's explicit subtitle authority (subtitles explicitly OFF included)
- the live rejoin contract

This reload keeps all of it, at the same teardown cost as the plain `reloadAtCurrentPosition()`.

#### What the call returns

The call hands back a `SessionOptionCorrectionOutcome`:

- `applied`: the fields the correction applied
- `sessionOwned`: the fields the session owns and kept
- `rebuilt`: whether the session was torn down at all

A field the session owns costs no rebuild, because there is nothing for a rebuild to carry (AE#464 round 4). Neither does a `dolbyVisionHandling` change that resolves to the handling the source already plays under (AE#1157); it comes back in `applied` with `rebuilt` false. Two empty lists with `rebuilt` true mean the session was already running on that correction; that case does rebuild.

```swift
let outcome = try await player.reloadAtCurrentPosition { $0.autoplay = false }
// outcome.applied == [], outcome.sessionOwned == ["autoplay"], outcome.rebuilt == false
```

The result is `@discardableResult`, so a host that only needs the refusals can ignore it.

**`autoplay` cannot be changed this way.** To change the transport, call `play()` / `pause()` around the correction. The rebuild comes back in the transport state the session is actually in (AE#464 round 2), so a correction that sets `autoplay` is overwritten, not refused.

- The log says so. The field is not named in `#460: reload applying ...`; it gets its own `#460: autoplay not applied, the session owns it` line (AE#464 round 3).
- It costs no teardown and comes back as `sessionOwned` (round 4).
- The one rebuild that DOES apply the flag is the resume after a background teardown (#357). It has no session transport left to keep, so there the field is named as applied.

**`inverseTelecine` belongs to the load, not to the session** (#853). The load decided it together with the display rate it asked for, and every rebuild keeps both.

- A correction of it comes back in `sessionOwned` and does not change the running session. The engine keeps it for the loads it makes itself later (a disc title switch), and a host's own `load()` takes what it passes.
- With a session up, it costs no teardown (`rebuilt` false).
- After a background teardown (#357) the call is the restore itself, so it still rebuilds (`rebuilt` true) and keeps the session's old decision.

**`resumeSnapBackSeconds` also belongs to the load, not to the session.** A rebuild keeps the exact current position and never snaps.

- A correction of `resumeSnapBackSeconds` comes back in `sessionOwned`, is stored for later loads, and costs no rebuild while a session is up (`rebuilt` false).
- After a background teardown (#357) the call is the restore itself, so it still rebuilds (`rebuilt` true) without snapping.

#### Refusals

Both refusals are thrown BEFORE any teardown, so a refused correction leaves the session playing. Both are all-or-nothing: if one field is refused, none of the correction is installed.

| Thrown | When |
| --- | --- |
| `AetherEngineError.loadIdentityNotCorrectable(fields:)` | the closure changed `isLive`, `audioOnly`, `nativeRemoteHLS`, `sequentialOrigin`, `heldSourceConnection`, `sharesSourceBytes`, `sourceByteStoreMemoryBytes`, `sharedOutputRole`, `timelineOrigin`, `decryption` or `sourceDiagnosticsContext`. Load the source again instead. See note 1. |
| `AetherEngineError.sessionNotReloadable(_:)` | there is no session, or the source is a custom `IOReader` that reported itself non-seekable and cannot be reopened at the current position. Its `SessionReloadRefusal` says which (`.noActiveSession` / `.customSourceNotSeekable`); a correction can also throw the cases below. |
| `AetherEngineError.sessionNotReloadable(.softwarePathCannotRepresentSource)` | the correction moves a native session onto the software path, and it is Dolby Vision Profile 20, or a Profile 5 that VideoToolbox cannot open there ([Known limitations](formats.md#known-limitations)). Its colours would come out green and purple there. |
| `AetherEngineError.sessionNotReloadable(.dualLayerRouteNeedsFreshLoad)` | the correction changes `preferDualLayerDolbyVision` (or `dolbyVisionHandling` or `dualLayerRoute` while the preference is on) on a custom `IOReader` Profile 7 session. The in-place rebuild keeps the route the session was loaded with; call `load()` again with the new option. |
| `AetherEngineError.sessionNotReloadable(.upscaleRouteNeedsFreshLoad)` | the correction turns `upscalesLowResolutionVideo` or `upscalesFullHDVideo` on, or changes `upscaleScaler` while the former is on (AE#1039), or changes `lineArt` while the line-art scaler is chosen (AE#1317), or changes `ewaLanczos` while a Lanczos plan can run (AE#1229), or changes `upscaleYieldsToAtmos` while upscaling is on, for a custom `IOReader` session. Call `load()` again with the new option. See note 2. |
| `AetherEngineError.sessionNotReloadable(.videoProcessingRouteNeedsFreshLoad)` | the correction turns `videoProcessing` on, or changes its target while it is on, for a custom `IOReader` session (#957). Call `load()` again with the new option. See note 2. |
| `AetherEngineError.sessionNotReloadable(.untaggedVideoColorNeedsFreshLoad)` | the correction changes `untaggedVideoColor` for a custom `IOReader` session (AE#1103). Call `load()` again with the new option. See note 2. |
| `AetherEngineError.sessionNotReloadable(.demuxedAudioLiveIsNativeOnly)` | the correction moves a demuxed-audio live session onto the software path. The side-audio merge does not exist there, so it would play silent. |

1. **Identity fields.** These name the session rather than tune it: each opens the source on a different pipeline or gives the session a different role. Changing one makes a different item, not a correction.
   - The engine writes `nativeRemoteHLS` and `sequentialOrigin` itself.
   - `heldSourceConnection` picks the transport when the source is opened, so a correction could not take effect (AE#377).
   - `sharesSourceBytes` and `sourceByteStoreMemoryBytes` make the session's byte store at load, with its budget.
   - `timelineOrigin` is written into the playlists the session was opened on.
   - `sourceDiagnosticsContext` identifies the original load and its requests. Pass a different context to a fresh `load()`. A tuning correction that keeps the context is allowed.
2. **Upscale and picture processing routes.** `load()` decides the route, and the in-place rebuild does not re-run it. Turning upscaling off is honoured in place: the rebuilt session stays on the software path, delivers frames as decoded and clears `$activeUpscale`. Turning `videoProcessing` off works the same way and clears `$activeVideoProcessing`. URL sources re-run `load()` and are not refused.

`SessionReloadRefusal` is a public enum that gains cases over time; switch over it with a `default:`.

`sessionReloadRefusal` predicts the two session-level refusals (`.noActiveSession`, `.customSourceNotSeekable`) without attempting a reload. It is nil when a rebuild would happen. The correction-specific refusals depend on the proposed options, so only the throw reveals them.

#### Where a correction lands

- **A URL source** rebuilds through the full `load`, so every field applies.
- **A custom `IOReader` source** rebuilds through a narrower reopen that keeps the retained reader. That path replays `loadedOptions` field by field instead of passing the struct through `load`:
  - The routing, probe-budget, live-join, deinterlace and subtitle-preparation fields all apply.
  - The four fields `load` itself consumes (`preferredAudioLanguages`, `externalSubtitles`, `maxConcurrentSourceRequests`, `autoplay`) are installed and take effect at the next load. The custom reload carries the session's explicit audio pick and its own subtitle re-arm, so the two language lists would have nothing to decide on that path anyway.

`preferredDecodePath` is in the first group. The reopen asks the same routing policy as `load`, starting from the session's current backend, so the correction lands on both source shapes.

This is safe because it only goes one way. `DecodePath` has no `.native`, so the reopen can only flip native to software, and the software path is the general one. What the software path cannot REPRESENT is refused before any teardown (the `.softwarePathCannotRepresentSource` and `.demuxedAudioLiveIsNativeOnly` rows above). Inside `load` those guards run after the routing decision; reaching them on a correction would fail a session that is already torn down.

#### Errors

- This call always throws when there is nothing to rebuild. The plain `reloadAtCurrentPosition()` is different: it throws `sessionNotReloadable` only on a custom source (no session, or a forward-only reader, AE#526), and on a URL source with no session it returns without doing anything. A host correcting a session needs to tell "corrected" from "did nothing", to decide whether to fall back to a fresh load.
- A rebuild that FAILS also throws what the rebuild threw, on both source shapes.
- A rebuild superseded by a newer `load` or `stop` throws `CancellationError`, on both source shapes. That is not a failure: the newer load owns the session. Let it pass, as after a superseded `load()`.

### Reading the session's options

`$sessionOptions` publishes the options the current session runs on (AE#1398). It is read-only and nil without a session.

| Field | Meaning |
| --- | --- |
| `requested` | what the session was last asked for |
| `applied` | what it last came up on, nil until the first load of the title returned |
| `isApplied` | whether `requested` has taken effect |

What a reader or subscriber sees:

| Moment | `requested` | `applied` | `isApplied` |
| --- | --- | --- | --- |
| before the first load, after `stop()`, after a cancelled load | `sessionOptions` is nil | | |
| during a first load | the new options | nil | false |
| after a load or rebuild returned | the options in force | the same | true |
| during `reloadAtCurrentPosition(applying:)` | the proposal | the options before it | false |
| the correction was refused | unchanged, nothing is published | unchanged | unchanged |
| the rebuild failed | the proposal, which a retry with `reloadAtCurrentPosition()` uses | the last options that worked | false |

- A value set on the running session (`setAudioDelay`, `setAudioShaping`, `setNormalizationGain`, `updateRequestHeaders`, the teletext page) is in both at once.
- The engine writes some options itself. `nativeRemoteHLS` turns true when a URL proves to be a playlist, for example.
- A change to `inverseTelecine` alone is kept for the next load, so `isApplied` stays false until then.
- **Credentials are left out.** `httpHeaders` and `externalSubtitles` (their URLs can carry a token) are empty, `decryption` and `sourceDiagnosticsContext` are nil. So do not pass these values to `load()`. `isApplied` compares the full options, so it is also false while a rebuild for a new header runs.

### Rotating a credential without a rebuild

**What the host must do:** when a bearer token is about to expire, call `updateRequestHeaders(_:)` with the new set. Subscribe to `sourceAuthorizationRefused` to renew as soon as the origin refuses one.

Some media servers require a bearer token on every request, and the token can expire while a title plays. Then the next request needs a new header, and nothing else should change. `updateRequestHeaders(_:)` does exactly that, without the teardown of `reloadAtCurrentPosition(applying:)` (AE#792):

```swift
let outcome = player.updateRequestHeaders(["Authorization": "Bearer \(fresh)"])
```

How it works:

- **The set replaces the session's headers**, the way `LoadOptions.httpHeaders` sets them at `load`. It is not merged.
- **The next request carries it.** Every source reader of the session reads its headers per request from one store, created at `load`. That covers the playback demuxer, the producer's reopens and revives, the I-frame and embedded-subtitle side readers, and the still extractor that `makeFrameExtractor()` returns for the session's own source.
- **A request already in flight** finishes with the headers it was sent with.
- **A reconnect already backing off** after a refusal sends the new set on its next attempt. So a session stalled on a lapsed credential (`.stalled(reconnecting: true)`) recovers without a rebuild once the host supplies a current one. Renewing before the expiry avoids the stall entirely.
- **Rebuilds keep it.** The set is also installed into the session's options, so every rebuild that replays them (an audio switch, a background return, `reloadAtCurrentPosition()`) opens with it.
- **Redirect scoping is unchanged:** a credential still does not follow a cross-origin redirect.
- The log names the header names it replaced, never their values.

The call returns a `RequestHeaderUpdateOutcome`:

| Outcome | When |
| --- | --- |
| `.appliedToLiveRequests` | every source request is made by the session's own readers: the `.loopback`, `.software` and FFmpeg `.audio` routes, and a load still opening. |
| `.installedForNextRebuild` | the requests come from something that fixed its headers when the session was built (see the note below). Call `reloadAtCurrentPosition()` if the set is needed now. |
| `.noActiveSession` | nothing is loaded; nothing was installed. |

Headers fixed at build time: AVFoundation on `.remoteBypass` or an AVPlayer-hosted audio item, a custom `IOReader` the host built, a remote disc image, a DASH manifest.

#### When the credential lapses anyway

A 401 or 403 mid-session is not treated as a dropped connection.

1. The reader gives it a short ladder of its own: the refused request, then two retries, about 3 s. The first retry re-resolves an expired signed redirect through the source.
2. The first refusal of a header set is published on `sourceAuthorizationRefused` (`AnyPublisher<Int, Never>`, the status). The host can renew right away. A timer based on the token's expiry would miss a token an admin revoked early.
3. A renewal that arrives while the reader is still retrying gives it a fresh ladder.
4. Once the reader has given up, the native loopback session waits up to 10 s for new headers. A renewal in that time rebuilds the producer at the playhead (up to three times per session). Otherwise the session ends with `PlaybackErrorKind.sourceRefused` and the status as `underlyingCode`, not `vodSourceFailed`.
5. The software path has no producer to rebuild. It reports the same `sourceRefused` when its reader's last answer was a refusal.

```swift
player.sourceAuthorizationRefused
    .sink { _ in
        Task { @MainActor in
            if let fresh = try? await auth.renewedHeaders() { player.updateRequestHeaders(fresh) }
        }
    }
    .store(in: &cancellables)
```

### Overriding the decode path

**What the host must do:** if a native session reaches `readyToPlay` but renders nothing, move it to the software path with `LoadOptions.preferredDecodePath = .software`.

`LoadOptions.preferredDecodePath` is the per-session escape onto `SoftwarePlaybackHost` (#461).

```swift
// at load
options.preferredDecodePath = .software
// or on a session that is already playing, through the #460 reload
try await player.reloadAtCurrentPosition { $0.preferredDecodePath = .software }
```

**Why it is needed.** `VTCapabilityProbe.canHardwareDecode` **fails open by design**: four classes it cannot classify keep the native path. They are no extradata, Annex-B extradata, in-band parameter sets, and a format-description build failure. That is the right default, but occasionally wrong. When VideoToolbox then cannot build a decoder for what arrives, the item reaches `readyToPlay` and renders nothing. In-band parameter sets (`hev1` / `avc1` with an empty config record) are the class where the deciding evidence truly is not there at load time.

A live H.264 / HEVC load never reaches that check. For those codecs it is VOD-only, so a live session keeps the native path without being classified. Live AV1 is judged by profile, as for VOD (High and Professional go software).

**Detecting the symptom** is the host's job, and it is simple: call `hasRenderedVideoFrame()` some seconds after `readyToPlay`. It answers for both backends. (`softwareHostFramesEnqueued` is the software route's own counter and stays zero on the native path.) Do not use `setForceSoftwarePathForTesting` instead: it is process-global and drags along every concurrent session on a shared engine.

What to know:

- **One-way.** `DecodePath` has `.automatic` and `.software`, and no `.native`. The engine only sends a route to software when the native path cannot serve it (AV1 without hardware decode or on tvOS, VP9, a forward-only source, MVC carriage). Forcing native there gives a black screen. A host's evidence can only ever be "this native session is not decoding".
- **It does not override what the software path cannot represent.** Dolby Vision Profile 20, and a Profile 5 that VideoToolbox cannot open on the software host ([Known limitations](formats.md#known-limitations)), still fail the load with `dolbyVisionUnplayableOnSoftwarePath`, instead of rendering green and purple. A demuxed-audio live source still fails instead of playing silent. An override picks which host serves the session, not what that host can do.
- **`nativeRemoteHLS` is a different route, with one exception.** There AVPlayer plays the remote playlist and the engine demuxes and decodes nothing, so usually there is no decode path to prefer. The engine logs that it ignored the preference, so it does not look applied. See the note on the exception below.
- **An audio-only session honours it too.** With `audioOnly`, `.software` sends a codec AVPlayer could play (FLAC, ALAC, AAC, MP3, LPCM...) to the FFmpeg host (internal `AudioPlaybackHost`) instead of the AVPlayer audio host (internal `AudioAVPlayerHost`). The audio dispatch line in the log says the host asked for it. The cost is the system Now-Playing session: as for every audio-only source the FFmpeg host plays, `audioNowPlayingSession` is nil. A host that registers its transport commands on that session must drive Now Playing itself for such a session, through `MPNowPlayingInfoCenter.default()` and `MPRemoteCommandCenter.shared()`.
- **A mid-play correction lands on both source shapes**, URL and custom `IOReader` alike. It moves the session at its own playhead, without a restart. On a source the software path cannot represent, the correction is refused before any teardown with `SessionReloadRefusal` `.softwarePathCannotRepresentSource` or `.demuxedAudioLiveIsNativeOnly`, so the session keeps playing.

The `nativeRemoteHLS` exception (AE#990): a finite, unencrypted playlist of MPEG-TS segments. With `.software` it moves onto the seekable TS ingest that the AE#268 HEVC route uses, and decodes in software whatever the codec. The ingest serves `startPosition` and seeks. This covers a playlist reached through the AE#154 reroute of a `.url` load too. fMP4, live and encrypted playlists keep the bypass.

A recording that is still being written counts too (AE#1249). That is an MPEG-TS playlist with `#EXT-X-PLAYLIST-TYPE:EVENT` and no `EXT-X-ENDLIST` yet, loaded with `isLive: false`. The ingest re-reads it until `EXT-X-ENDLIST`, `duration` grows with every read, and a seek reaches what is already recorded. Without the EVENT tag a playlist without `EXT-X-ENDLIST` keeps the bypass.

Positions on that ingest are playlist time. The first segment is zero whatever its timestamps say, also when its MPEG-TS starts at ffmpeg's 1.4 s.

If a read drops or changes a known segment, or five reads in a row fail, the ingest stops following the recording. The session keeps what was listed, plays it to the end and ends there. A slid window is never joined onto the recording. A changed query string on a known segment counts as the same segment, since origins re-sign their links.

A mid-play correction follows the same rule: where HEVC decodes in hardware, Profile 8.1 and a regular Profile 5 move to the software host and keep their Dolby Vision.

### Reading whether the audio was delivered

**What the host must do:** a fallback ladder demotes on `$audioDelivery == .droppedNoPipeline`. Show `$activeAudioDecoder` to people, but never classify on it.

`$audioDelivery` publishes an `AudioDelivery`: how this session's audio reaches the renderer, as a typed fact (AE#462).

| Value | Meaning |
| --- | --- |
| `.none` | no session |
| `.noAudioInSource` | the source carries no audio track |
| `.streamCopy` | the source bitstream reaches the renderer unchanged. See note 1. |
| `.bridged` | decoded and re-encoded for the fMP4 pipeline. See note 2. |
| `.decoded` | libavcodec decodes to PCM and the engine renders it (the software path without an object-audio route, the FFmpeg audio-only host) |
| `.droppedNoPipeline` | the source HAS audio, but none of it could be delivered. The session plays video-only, silently. See note 3. |
| `.playerManaged` | AVFoundation owns the audio (the remote-HLS bypass, the native audio-only host). The engine has no pipeline of its own to classify and does not answer for AVFoundation. |

1. **`.streamCopy`**: muxed into fMP4 (Atmos, DTS-HD and everything else as authored). Or, on the software host off tvOS under `objectAudioRendering`, an E-AC-3 JOC track handed to the sample-buffer renderer still compressed.
2. **`.bridged`** has two forms:
   - The channel bridge to FLAC or E-AC-3. Lossless for the bed channels; object metadata is lost in the PCM intermediate.
   - Under `objectAudioRendering`, in a build with the `TrueHDObjectAudio` / `DTSXObjectAudio` package traits (off by default): rendered with its objects and heights into a speaker bed, on the loopback route and on the software host alike. The bed is delivered as lossless PCM (the `.render` default) or as APAC (lossy: on AirPlay, or forced with `.apac`).
   - On the software host it also covers E-AC-3 JOC that the system's Atmos decoder decoded into a PCM bed: on tvOS always (AE#995), on iOS and macOS under a shaping that runs on the bed (AE#923).
3. **`.droppedNoPipeline`** causes: no decoder for it in this build; the bridge could not be built or could not write its header; the probe left its parameters empty, so no stream could be picked; or (live only) the bridge was built but its decoder produced nothing, after which the engine rebuilds the session without the track (AE#641).

```swift
player.$audioDelivery
    .filter { $0 == .droppedNoPipeline }
    .sink { _ in ladder.demote(reason: .silentVideo) }
```

**`.droppedNoPipeline` is the value a fallback ladder acts on**, just as it demotes on `PlaybackErrorKind.audioBridgeProducedNoOutput`. The two are the same outcome for the viewer, seen from opposite ends:

- `audioBridgeProducedNoOutput` fails loudly when a VOD bridge WAS built and then decoded nothing, the FLAC route included (AE#641).
- `.droppedNoPipeline` reports a bridge that could never be built at all.
- A live session whose bridge decodes nothing also ends at `.droppedNoPipeline`, not at the error. Its video is playable, and a live source has no position to hand to a second player. So the engine rebuilds it video-only by itself, and the value changes from `.bridged` to `.droppedNoPipeline` (AE#641).

Neither has to end the ladder. Serving the source again with audio the pipeline can carry plays it: a server-side transcode, or a second player that decodes the audio itself.

It is not a `PlaybackErrorKind`, because those are terminal: `state` moves to `.error`, and `errorInfo` is cleared when the state moves on. Video-only playback is not terminal, and not an error for every host.

**`$activeAudioDecoder`** is the same fact for a human (`"Stream-copy (EAC3+JOC Atmos)"`, `"TrueHD → FLAC bridge"`, `"libavcodec AC3 → CoreAudio"`). Show it in a stats overlay. Do not classify on it: it cannot tell a source with no audio from a source whose audio was dropped. Both publishers are written by the pipeline that serves the session, so `.droppedNoPipeline` and a nil label arrive together.

### What must be set before `load()`

**What the host must do:** set the engine properties below before calling `load()`. A later change does not reach the running session. The `LoadOptions` fields further down go into `load()` anyway; for them, the point is that changing one later costs a reload.

#### Engine properties to set before `load()`

| Property | Why |
| --- | --- |
| `ownsVideoNowPlayingSession` | read when the native host is created; a host preserved across a native to native reload keeps what it was created with |
| `ownsSoftwareNowPlaying`, `remoteSkipInterval` | read when the software host is built |
| `pictureInPictureActive` | governs the background teardown decision at the moment it happens |
| `logTag` | written into the shared-output book when the load joins it; a tag set later is missing from those log lines until the next `load()` |
| `rendererAudioSessionActivationEnabled` | read by software and audio-renderer loads; see [Host-managed renderer audio activation](#host-managed-renderer-audio-activation) |
| `nativeAudioSessionActivationEnabled` | read after the play gate of each native load and in-place native reload; see [Native activation for hosts on the bare player layer](#native-activation-for-hosts-on-the-bare-player-layer-ae1110) |

#### `LoadOptions` that cost a reload to change

These take effect inside `load` itself. To change one on a playing session, use [`reloadAtCurrentPosition(applying:)`](#correcting-a-loadoption-without-restarting-the-item). Defaults and full descriptions are in [LoadOptions](#loadoptions).

| Option | Why |
| --- | --- |
| [`preferredAudioLanguages`](#audio) | the picked audio track is muxed at the first frame; a later `selectAudioTrack` costs a reload |
| [`prepareNativeSubtitles`, `externalSubtitles`](#subtitles-and-scrubbing) | the native renditions are declared in the init segment |
| [`panelIsInHDRMode`, `panelPresentsDolbyVision`, `matchContentEnabled`](#display-and-hdr) | the display-criteria handshake and the format clamp both run synchronously inside `load` |

### Isolation, and what runs off the main actor

**What the host must do:** drive the engine from the main actor. Call `probe` from a background queue, and make the frame-time observers and log handlers thread-safe.

`AetherEngine` is `@MainActor`. Every method and property in this reference is main-actor isolated unless it says otherwise. A host drives it from the main actor and receives its published values there.

The notable exceptions:

- **`AetherEngine.probe(...)` and `probeDetectingAtmos(...)` are `nonisolated` and synchronous**, and they open the source: a HEAD plus an initial range on a network URL, and a real decode pass for the Atmos variant. Call them from a detached task or a background queue. On the main actor they block it as long as the origin takes, which on a slow origin is seconds. The same holds for `probeDolbyVisionEnhancementLayer(url:options:)`.
- **The prewarm statics are `nonisolated`**: `prewarm(url:httpHeaders:byteBudget:startPosition:vodSegmentDuration:)`, `isPrewarmed(url:)`, `discardPrewarmedSources()` and `prewarmDualLayerDolbyVision()`. So is `AetherEngine.version`. `defaultPrewarmByteBudget` is not; it is read on the main actor.
- **`presentationAxisMap` is `nonisolated`**, so a compositor pairing samples off the main actor can convert without hopping actors.
- **The two frame-time observers are `@Sendable` and run on the pipeline's own threads.** `NativeVideoFrameTimeObserver` runs on the producer pump, in decode order. `SoftwareVideoFrameTimeObserver` runs on the software decode thread, inline with the handover to the renderer, in presentation order. Neither may block or assume the main actor.
- **`subtitleFrameOverlayProvider` is `@Sendable` and runs synchronously on the software video render thread.** It must be thread-safe and must not hop synchronously onto `@MainActor`.
- **`EngineLog.handler` and `EngineLog.structuredHandler` fire on whatever thread emitted the line** (demuxer, producer, local server, audio bridge). Hop onto your own queue before writing anywhere.

`AetherEngine.init()` does not throw since 8.0.0. A host that still writes `try AetherEngine()` keeps compiling and gets a warning about the unneeded `try`.

`player.clock` is a separate `@MainActor ObservableObject` on purpose. Otherwise its ~10 Hz ticks would fire `objectWillChange` on the engine and re-render every view observing it; on tvOS that rebuilds open `Menu` dropdowns while the viewer uses them. Time-driven UI observes `clock`; everything else observes the engine. `diagnostics` is split out for the same reason, at 1 Hz.

`FrameExtractor` is an `actor`, so its `thumbnail` / `preview` / `snapshot` / `prewarm` / `shutdown` are `await`ed from anywhere. The audio tap's `AsyncStream` can be consumed from any task too; only `installAudioTap()` itself is main-actor.

### Running several engines at once

**What the host must do:** load one engine as `.primary` and the others as `.secondary`, set `logTag` on each before `load()`, switch the audible one with `volume`, and `stop()` every engine before letting go of it.

```swift
let tile = LoadOptions(sharedOutputRole: .secondary)
```

Every engine keeps decoding its audio, so switching the audible one is a volume change, not a reload.

**What `.secondary` changes.** A `.secondary` engine never writes display criteria and never owns Now Playing, whatever `suppressDisplayCriteria` and `ownsVideoNowPlayingSession` say. This holds on the audio-only path too. It also skips the play gate's wait for a criteria write, and the panel readout (`criteriaPanelReadout` is nil, as for any suppressed load). So its HDR labelling relies on `panelIsInHDRMode`.

- The role is fixed for a session, but a later `load()` may change it. As an identity field it only blocks corrections (Sodalite#175).
- A host that opted into `ownsVideoNowPlayingSession` and changes the role without a `stop()` keeps the native host's original Now Playing ownership until the next stop.

**What the engines share.** Each `AetherEngine` has its own loopback server, caches and lifecycle, so two or more can play side by side (a multiview grid). They share the process: the audio session, its channel preference, and the panel's display criteria. The engine keeps one internal record of who is still playing (`SharedOutputCoordinator`) and acts on it:

- **Audio session.** Only the last engine to stop releases it, and only if some engine in that round had `deactivatesAudioSessionOnStop`.
- **Channel count.** The preferred output channel count follows the widest source among the playing engines, so a muted stereo tile cannot downmix a 5.1 one.
- **Channel count after a renderer path.** The software and audio-only paths set the session's preferred channel count themselves; the native path leaves it to AVKit. When the last engine on a renderer path stops, or moves on to a native title without stopping, the engine writes back the value the session had before (0, "no preference", in a fresh process). Before this, a stereo title after a software-path 5.1 title reached a Sonos Arc as 5.1 PCM until the app restarted (Sodalite#256).
- **A refused 7.1 preference.** When the route refuses a preference of 8, the engine asks for 6 next. tvOS does not try a smaller layout by itself. On a Sonos Arc, 8 was refused with error -50 and the output stayed in stereo, while 6 gave 5.1. Only a refusal counts: the output count right after a write can lag while the HDMI link renegotiates.
- **Display criteria.** A reset waits until the last engine stops. That includes the resets a load runs to clear stale criteria. An engine that loads again as `.primary` in the meantime cancels its own pending reset; one that loads again as `.secondary` keeps it.
- **Disk.** Each session gets an allowance for seek and timeshift history: a quarter of the free space, at most 2 GiB per session unless `liveDVRByteBudget` lifts it on the software route. It is taken from what the other running engines have not claimed yet, so side-by-side engines cannot claim the same space twice. A claim ends with the session.
- **Stop every engine before you let go of it.** An engine counts as playing from `load()` until `stop()`, whatever its state, `.error` and `.ended` included. Stop an engine kept for reuse when its tile ends or fails, or the last real stop will not release the session. An engine released without `stop()` is noticed and dropped the next time another engine asks; until then it counts as playing.

## Constructing and binding

```swift
let player = AetherEngine()
```

| Symbol | What it is |
| --- | --- |
| `AetherEngine()` | `public init()`, `@MainActor`, an `ObservableObject`. Use one engine per playback surface. See note 1. |
| `AetherPlayerSurface(engine:)` | SwiftUI view. Drop it in the tree; it mounts and binds an `AetherPlayerView` for you. |
| `AetherPlayerView` | UIKit / AppKit view (`PlatformBaseView` is `UIView` or `NSView`). Hosts the engine's layer. On iOS the picture follows the view's animated resize, a rotation included (AE#1167). |
| `bind(view:)` | Attach a view. The engine swaps the hosted `CALayer` per session (`AVPlayerLayer` or `AVSampleBufferDisplayLayer`), so a bound host needs no per-route branch. See note 2. |
| `unbind(view:)` | Detach. The engine holds its views weakly, so this is for hosts that reuse one engine across surfaces. Unbinding the view the layer is on moves the layer to the most recently bound view still alive. |

1. **`AetherEngine()`.** Several engines against one origin cost that origin one long-lived request each (see `maxConcurrentSourceRequests`). The audio-session category is declared off the main thread at the first load in the process, and left alone if the host already chose `.playback`. The engine never activates the session here: AVKit activates it per playback, and that is what lets tvOS negotiate the HDMI route (#24).
2. **`bind(view:)`.** The layer shows on the most recently bound view that is still alive. An earlier view stays a fallback until it is unbound or released. That keeps the picture when a surface is remounted by identity on the same engine (AE#536). Binding a view another engine held takes it over from that engine; this is the common case when a multiview grid reuses a view.

## Loading

```swift
try await player.load(url: url)
try await player.load(url: url, startPosition: 347.5, options: LoadOptions(...))
try await player.load(source: .custom(reader, formatHint: "matroska"), options: ...)
try await player.reloadAtCurrentPosition()
```

| Symbol | Contract |
| --- | --- |
| `load(url:startPosition:options:audioSourceStreamIndex:discTitleID:discPlaylist:)` | `async throws -> SourceProbe?`. Discardable. Tears down any running session first. Returns the load's own `SourceProbe`, so no second probe is needed. nil on the `nativeRemoteHLS` bypass (no probe runs there), and when a URL source plays although its probe failed. |
| `load(source:startPosition:options:audioSourceStreamIndex:discTitleID:discPlaylist:)` | Same, for `MediaSource.url` or `.custom(IOReader, formatHint:)`. A custom source whose initial probe fails throws, since it cannot be reopened by URL. |
| `reloadAtCurrentPosition()` | `async throws`. Background reopen at the current position, keeping the options. See note 1 and [below](#reloading-at-the-current-position). |
| `prepareForItemReplacement()` | One-shot. Keeps the current native `AVPlayerItem` attached until the next `load()` replaces it atomically. See note 2. |
| `stop(resetDisplayCriteria:finalTeardown:)` | Ends the session: `state` becomes `.idle`, `startupProgress` becomes nil. See note 3. |
| `AetherEngine.externalSubtitleTrackIDBase` | `100_000`. Synthetic ids of external subtitle tracks start here. |

`discPlaylist` opens a Blu-ray title by its playlist file (`00800.mpls`, as `TitleInfo.playlist` names it; case and the `.mpls` suffix do not matter) and wins over `discTitleID`. The name has to be one of `discTitles`: a name the disc lacks, a playlist the engine leaves out of the list (under 10 s, or a repeated-clip decoy), or any name on a DVD opens the main title. `discTitles` stays the whole disc, so a folder with a `preferredPlaylist` reads every playlist for it, on every open of the session; a name equal to the preference keeps the one-playlist read (AE#1171).

1. **`reloadAtCurrentPosition()` with nothing to reload.** On a custom source it throws `sessionNotReloadable` when there is no session or the reader is forward-only (AE#526). On a URL source with no session it returns without doing anything. Read `sessionReloadRefusal` first to tell the two apart.
2. **`prepareForItemReplacement()`** is for a host that mounts the engine's own player layer. Without it, that layer shows black across the nil-item gap of a foreground episode or playlist change. The next `load()` consumes it, `stop()` cancels it, and it has no effect when the outgoing session is not native. PiP hosts do not need it: an active PiP window already forces the handover (AE#158). Nor does a load while a video plays in the background (AE#1217, see [Background behaviour](#background-behaviour)).

   It keeps the outgoing item's picture, not a still of it. A host that shrinks the outgoing picture into a tile uses `holdOutgoingPicture(on:)` instead, and not both: with the handover the full-size paused picture stays under the tile until the next item mounts. See [Held pictures across an episode change](#held-pictures-across-an-episode-change).
3. **`stop` parameters.** `resetDisplayCriteria: false` keeps the panel in its current mode across an item handoff. `finalTeardown` (default: the value of `resetDisplayCriteria`) says the host is leaving playback, not handing off to another `load()`. Only a final teardown honours `deactivatesAudioSessionOnStop`. To keep the panel mode and still release the session, pass `resetDisplayCriteria: false, finalTeardown: true`.

A custom source (`IOReader`, the disc-folder readers) is described under [Custom byte sources](#custom-byte-sources-ioreader).

### A DASH manifest the host builds

An API that returns separate video and audio URLs with `SegmentBase` ranges, and no MPD, can still play (AE#1181). Write an on-demand MPD for them to a local file ending in `.mpd`, and load its `file://` URL like any other.

```swift
let mpd = FileManager.default.temporaryDirectory.appendingPathComponent("\(itemID).mpd")
try manifestXML.write(to: mpd, atomically: true, encoding: .utf8)
var options = LoadOptions()
options.httpHeaders = ["Referer": "https://example.com/"]
try await player.load(url: mpd, options: options)
```

- Give the MPD element an absolute http(s) `BaseURL`. Representation URLs resolve against it, and credential headers in `httpHeaders` go only to its origin. Every other header goes to every representation host.
- Keep the file until the session ends. The engine reads it again when a route change or a reload reopens the source.
- Give every item a file of its own. The engine keys session state by the URL, so episode 2 written over episode 1's file would be read by episode 1's next reopen.
- The same profile and refusals apply as for a remote MPD. See [formats.md, MPEG-DASH](formats.md#mpeg-dash-on-demand).

### Reloading at the current position

`reloadAtCurrentPosition()` is session-preserving:

- It finishes an installed audio tap and keeps the native host where it can.
- It keeps the session's TRANSPORT instead of replaying `autoplay`. A session that was playing comes back playing, and a paused one comes back paused, whatever the mount was given (AE#464 round 2).
- A `play()` or `pause()` that arrives while it runs is newer, and decides how it comes back.
- The one exception is the resume after a background teardown. It has no transport left to read, so it is the host's call, and the mount flag still decides.
- The kept transport includes a pause the viewer made in AVKit's own controls, which call the `AVPlayer` directly.
- **Position.** A VOD session comes back at the playhead; a playhead at or below 1 s restarts from the beginning. A live session does not keep its position: it rejoins at the live edge, and the DVR window starts over.
- **It ends an active recording** with `.ended(.sourceReset)`, because the reopened source can bring back different codecs (see [Recording a live stream](#recording-a-live-stream)).
- **Cancelling the caller's Task.** A URL source reopens through `load()`, so a cancel ends it the way [Cancelling a load](#cancelling-a-load) describes. A custom source rebuilds in place and does not stop for a cancel: only a `stop()` or a newer `load()` supersedes it, and then it throws `CancellationError`. If that rebuild fails, it throws the failure and publishes `.error`, cancelled Task or not.

To change options at the same time, use [`reloadAtCurrentPosition(applying:)`](#correcting-a-loadoption-without-restarting-the-item).

### Cancelling a load

Cancelling the Task that awaits `load()` ends the load at once: it throws `CancellationError` instead of running its connect, open, retry and probe budgets to the end.

**What is aborted.** These all stop, typically within tens of milliseconds: a blocked network read, `avformat_open_input` / `find_stream_info`, a size probe, an `HLSLiveIngestReader` retry, and a custom reader's blocking `read`. The one step it cannot cut short is the AE#532 Dolby Vision record audit. That is a detached read, and the load waits for it before it throws.

**What is left.** The same state a newer `load()` leaves: the generation moves on, a custom reader is closed, and `state` becomes `.idle`. The native host and AVPlayer (#15), an AE#158 handover item and the panel mode are kept for the next load. Until that next `load()` or a `stop()`:

- the engine reads `.idle` but still holds the native host and its AVPlayer, with the item unloaded
- Now Playing may stay registered
- the audio session stays active
- with an AE#158 handover, the previous item can keep playing in PiP

A host that LEAVES on cancel (a dismissed view, say) must call `stop()`.

**Edge cases.**

- A cancellation only ends the load it belongs to. One that arrives after a newer `load()` or `stop()` took over, or after the load returned, changes nothing.
- A load that follows an engine rebuild (AE#629) ends that rebuild when cancelled.
- A `load()` called from a Task that is already cancelled throws before it touches the running session.
- A real failure at the same moment as the cancellation is reported as `CancellationError` too, and `state` ends `.idle`. A brief `.error` may have been published on the way.
- The same holds for a `reloadAtCurrentPosition()` of a URL source, which goes through `load()`.
- A load that returned before the cancellation is not undone. On the `nativeRemoteHLS` bypass `load()` returns at the mount, so a host leaving that startup calls `stop()`.
- Not cancelling changes nothing.

### Probing without playing

The probe functions read a source's metadata without starting a session. They are `nonisolated static` and synchronous, and they open the source, so call them off the main actor (see [Isolation](#isolation-and-what-runs-off-the-main-actor)).

| Symbol | Contract |
| --- | --- |
| `AetherEngine.probe(url:options:)` / `probe(source:options:)` | `nonisolated static throws -> SourceProbe`. Reads container and stream metadata, with no detail-pass decoder and no session. See note 1. |
| `AetherEngine.probeDetectingAtmos(url:options:atmosDetection:)` / `probeDetectingAtmos(source:options:atmosDetection:)` | `probe` plus a bounded decode pass that settles E-AC-3 JOC for an Atmos badge. Always more expensive; never use it on the playback-start path. Decode-side failures degrade to "not confirmed" instead of throwing. Same as `probe(url:detecting: .atmos)`. |
| `AetherEngine.probeDolbyVisionEnhancementLayer(url:options:)` | `nonisolated static throws -> DolbyVisionEnhancementLayer?`. Reads the first RPU's `el_type` for a details screen or badge, with no decode and no session. Synchronous and opens the source, so call it from a detached task or a background queue. See note 2. |
| `AetherEngine.probe(url:options:detecting:atmosDetection:hdr10PlusDetection:)` / `probe(source:...)` | `probe` plus the opt-in passes named in `ProbeDetail`, over one demuxer. See note 3. |
| `ProbeDetail` | `OptionSet`: `.atmos`, `.hdr10Plus`, `.hdrVivid`, `.dolbyVisionEnhancementLayer`. |
| `HDR10PlusDetectionOptions` | Bounds for the HDR10+ / HDR Vivid packet scan (one pass for both): `maxPackets` (32), `maxBytes` (16 MiB), `timeBudget` (2 s). See note 4. |
| `ProbeLimits` | Optional whole-probe controls: `maxInputBytes` (8 MiB), `maxPackets` (128), `maxPacketBytes` (2 MiB), `timeBudget` (5 s). Values must be nonnegative; the time budget must be finite. |
| `ProbeCancellation` | Thread-safe, one-shot token: `init()`, `isCancelled`, `cancel()`. Available on every URL/custom header, detail and `probeDetectingAtmos` overload. Cancellation is a request, not a completion notification. |
| `ProbeError` | `invalidLimits`, `inputLimit`, `packetLimit`, `packetSizeLimit`, `timedOut`, `invalidReaderResult`, `unsupportedURL`, `sourceBusy`; `errorDescription` describes the stop. Explicit caller cancellation throws `CancellationError` instead. |

1. **`probe`.** `options` is read for `httpHeaders` and `skipsContainerAttachments` only. Optional trailing `limits` and `cancellation` control the whole operation (below). For a custom reader the caller keeps ownership: `close()` is not called, and the cursor is left unspecified.
   - `probe`, `probeDetectingAtmos` and `probe(...detecting:)` take a trailing `discTitleID` (AE#1172) and `discPlaylist` (AE#1171, the title by its playlist file, as on `load`); `probeDolbyVisionEnhancementLayer` takes neither. On a disc it opens that title, so tracks, duration and `discChapters` describe it; an id the disc lacks opens the main title, as `load` does. `selectedDiscTitleID` says which one was opened.
2. **`probeDolbyVisionEnhancementLayer`** reads within the load path's own packet and byte ceilings. `options` is read for `httpHeaders` only. Nil when the source is not Profile 7, or no RPU turns up in the budget. Not for the playback-start path.
   - Single-track sources only: an enhancement layer on its own PID or track is not joined here.
   - URL only, and the caller cannot bound it. For a custom source, a byte budget or cancellation, ask `probe(source:detecting: .dolbyVisionEnhancementLayer, limits:cancellation:)` instead.
3. **The detail passes:**
   - `.atmos`: the bounded JOC decode above for E-AC-3; for TrueHD, the first major sync (#1035).
   - `.hdr10Plus`: structurally validated ST 2094-40 carriage.
   - `.hdrVivid`: structurally validated CUVA HDR Vivid carriage in HEVC, scanned in the same packet pass as `.hdr10Plus`.
   - `.dolbyVisionEnhancementLayer`: FEL or MEL from the first RPU of a single-track Profile 7 source, in the same pass and budget. Skipped without a read when `dvProfile` is not 7 (#1030).

   All passes share the optional trailing `limits` and `cancellation`. So `probe(source: .custom(...))` answers the enhancement layer for a source behind an `IOReader`, under the caller's byte budget, and can be stopped. An empty set is the header probe with the same controls. The passes only ever SET `isAtmos` / `trueHDAtmos` / `carriesHDR10PlusMetadata` / `carriesHDRVividMetadata` / `dolbyVisionEnhancementLayer`. Ordinary pass failures and per-pass caps leave the detail unconfirmed. A whole-probe stop throws, with no partial result.
4. **`HDR10PlusDetectionOptions`.** On UHD remuxes the byte cap is the one that binds, because a single keyframe runs to several MB. It also bounds the total source read to four times `maxBytes` (at least 4 MiB), below the demuxer, so blocks of dropped streams count.

**Reading the answers.** A successful probe with `carriesHDR10PlusMetadata == false`, or an unconfirmed Atmos track, means **not confirmed within the requested passes/budgets**. It never proves absence.

- `isAtmos` means E-AC-3 JOC only.
- TrueHD Atmos answers in `TrackInfo.trueHDAtmos` instead (#1035). That is a `TrueHDAtmosVerdict`, and it IS three-state: `.atmos`, `.noAtmos` (a major sync was read and declares no Atmos presentation) or `.unsettled` (no major sync of the track within `AtmosDetectionOptions`). It is nil when the pass did not run for the track.
- The TrueHD pass needs no decoder and runs only for the targeted track (`AtmosDetectionOptions.targetTrackID`, else the default audio track). A profile the header probe already named Atmos costs no read. `.atmos` also sets `profile` to "Dolby TrueHD + Dolby Atmos".
- Under `ProbeLimits`, the byte budget covers this pass too. A TrueHD track that starts beyond `maxInputBytes` stops the probe with `ProbeError.inputLimit` instead of answering `.noAtmos`. A host that wants the answer for a late track sizes the budget to reach it.
- These answers describe the source's metadata. They are no evidence of HDMI output or display mode.
- Container-declared Dolby Vision stays primary even when HDR10+ is also confirmed.

### Whole-probe limits and cancellation

**Defaults.** Existing calls keep their open policy: `limits: nil, cancellation: nil`.

- Passing `limits: .init()` does three things. It starts a monotonic deadline before opening the source. It shares one input budget across disc recognition, container open, `avformat_find_stream_info`, the HDR scan, and the Atmos rewind and decode. And it turns off speculative HTTP prefetch.
- Passing only `cancellation` allows interruption without numeric limits.
- The open keeps the ordinary playback analysis budget, with `probesize` clamped to `maxInputBytes`. So a controlled probe does not answer from a shallower read than the same call without limits.
- Controlled URL probes support files, HTTP and HTTPS. Other transports can use an independent `.custom` reader.

```swift
let cancellation = ProbeCancellation()
let worker = Task.detached {
    try AetherEngine.probe(
        url: mediaURL, options: .init(httpHeaders: headers),
        detecting: [.hdr10Plus, .atmos],
        limits: .init(), cancellation: cancellation)
}
let result = try await withTaskCancellationHandler {
    try await worker.value // completion means the synchronous native call actually returned
} onCancel: {
    cancellation.cancel()
}
```

Cancelling the awaiting Swift task alone does not stop a synchronous probe; wire the handler as above. Do not share a custom reader's cursor with playback. The caller still owns and closes it.

**Threads.** `probe` blocks its thread until the native call returns. A detached task is not a background thread: it runs on the Swift cooperative pool, which has one thread per core. A host that probes several sources at once does better with its own GCD queue or `TaskExecutor`. The engine's own detached work goes through one (see Architecture, "Blocking work and the cooperative pool").

#### What the limits count

- **`maxInputBytes`** counts all bytes the underlying reader delivers to the probe, including bytes read again after a seek. Reads are clipped to the remaining allowance **before** the reader is called. It is **not a network/wire cap**: HTTP headers, transport buffers, requests that resolve the length, and reader-internal prefetch can use more.
- **HTTP range sizes.** An HTTP probe reads in byte ranges. They start at 64 KiB and double while each one continues the last in full, up to 4 MiB. A seek starts over at 64 KiB, and no range is longer than the input allowance still left (AE#927).
  - A grown range gets a request budget in proportion to its size, so it needs the same throughput a 64 KiB range needs in 2 s. The 2 s idle timeout still ends a stalled one.
  - So the 50 MiB playback analysis depth costs a few dozen round trips instead of ~800. The deadline is spent on the origin's bandwidth, not its latency.
- **`maxPackets`** counts every packet returned for inspection across both passes, including other streams. FFmpeg-internal packets during open/seek are bounded by input and time, not by this counter.
- **`maxPacketBytes`** rejects an oversized packet payload before parsing/decode, after FFmpeg has allocated it.
- None of these is a hard native-memory ceiling. The separate per-pass byte caps also reject a packet that would exceed the remaining allowance, instead of accepting an overshoot.

#### How interruption works

- The deadline and the token interrupt HTTP requests and call a custom `IOReader.cancel()` concurrently, also during open/seek. A blocking custom reader must implement thread-safe cancellation, unblock promptly, and handle cancellation racing an operation's start. The default no-op cannot do that.
- FFmpeg also gets an interrupt callback.
- This is cooperative interruption, **not a hard real-time return guarantee**: native computation and a reader that does not cooperate cannot be forcibly stopped.
- The call waits for native work to return before freeing its state, and drains interruption callbacks before handing the reader back. It never publishes a positive answer obtained after a stop.
- Cancelled HTTP requests finish their task callbacks before the probe releases their origin slots or returns.
- A controlled HTTP probe waits for an origin request slot until its own deadline, then gives up with `sourceBusy`. The deadline watchdog cannot interrupt a slot wait, so the deadline bounds it directly.
- Normal playback's redirect, cookie, authentication and response policies are unchanged.

**One detail a controlled probe cannot reach.** The recordless Dolby Vision audit (AE#567) opens the source a SECOND time by URL to read its first RPU. This probe's budget and cancellation do not cover that traffic, so a controlled probe skips the audit. As a result, an untagged 10-bit HEVC source whose container has no Dolby Vision record comes back without one from `probe(url:limits:)`, while `probe(url:)` synthesizes it. Probe that kind of source without limits, or treat the absence as unconfirmed.

### Warming a source before it is loaded

```swift
await AetherEngine.prewarm(url: nextEpisodeURL, httpHeaders: headers)
```

A cold open costs time. On a non-fast-start MP4 it takes two to three sequential round trips before the first sample read. On a slow origin, waiting for the first byte of the data connection is the whole start time the viewer notices. A host whose UI knows what comes next can spend those seconds in advance.

| Symbol | Contract |
| --- | --- |
| `AetherEngine.prewarm(url:httpHeaders:byteBudget:startPosition:vodSegmentDuration:)` | `nonisolated static async -> SourcePrewarmReport`. Discardable. Fetches the opening bytes of a source the engine is not playing; the next `load()` of that exact URL adopts them instead of fetching. Needs no engine instance, audio session or layer, so a host warms while its player is still on the current item. Cancelling the task cancels the fetch and stores nothing. |
| `AetherEngine.prewarmDualLayerDolbyVision()` | `nonisolated static async -> Bool`. Discardable. Compiles the Profile 7 FEL composer's Metal shaders now (about 300 ms cold), so the first composed frame does not wait for them. Once per process; safe to run during playback. False without the `DualLayerDolbyVision` trait, with no Metal device, or when the shaders fail to compile. |
| `AetherEngine.isPrewarmed(url:)` | `nonisolated static -> Bool`. Whether that URL is warm right now, without consuming it. False again after the load that adopted it. |
| `AetherEngine.discardPrewarmedSources()` | `nonisolated static`. Drops every warmed source, for a host leaving the context they were made for. |
| `AetherEngine.defaultPrewarmByteBudget` | `8 * 1024 * 1024`. A byte budget, not a duration: a duration needs the bitrate, which is known only after the probe this tries to get ahead of. |
| `SourcePrewarmReport` | `retainedBytes`, `contentLength`, `startPositionBytes`, `declined`, `isWarm`. `declined` is one sentence naming why nothing was retained; the engine logs it either way. |

**What it fetches.** One ranged GET from byte zero, for the budget. A second one fetches the trailing object, but only where the head says the session will go looking for it. Two layouts do:

- an MP4 whose `moov` sits behind the media
- a Matroska whose SeekHead names a level-1 object past the warm head (usually its Cues). The span runs from that object to the end of the source. Above 1 MB it is declined, because a trailing object that large is a download, not an index.

**A film the viewer will resume.** Pass the resume position:

```swift
await AetherEngine.prewarm(url: filmURL, httpHeaders: headers, startPosition: 3600)
```

Without it, a resumed load finds its header warm and still has to fetch its first picture after Play. With it, the warm sends one more request for up to `byteBudget` bytes at that position. So a warm with the default budget reads about 16 MB. An MP4 can add up to 4 MB for the audio in front of the picture.

- The place comes out of the index in the bytes the warm already holds. That needs a Matroska with Cues within the last 1 MB, or an MP4 whose `moov` fits into the head. For any other source the warm is the same as without a position, and `startPositionBytes` is 0.
- A natively played load reads from the start of the segment that holds the position, up to a few seconds before it. A load on the software path reads from the last keyframe before the position. The warm tells them apart by what the file declares (codec, interlacing). It does not know load options that move a film to the software path, such as upscaling, and may then read a few seconds too early. Pass the load's `LoadOptions.vodSegmentDuration` as `vodSegmentDuration` if you set one, so both cut at the same place.
- `load(startPosition:)` uses these bytes when it starts in that same segment. A load that starts elsewhere, from the beginning for example, uses the head as before.
- A load that comes while these bytes are still arriving takes what is there (from 256 KB up) and fetches the rest itself.
- Remote disc images and `heldSourceConnection` loads use the head only.

**Where the bytes live.** A warm also hands the load the resolved location:

- A resolver URL that answers 302 with a temporary edge target is resolved once, by the warm. The session starts at that target and does not resolve the chain again. If that lease has run out by then, it falls back to the source URL through the same ladder a mid-session expiry uses.
- Credential headers never travel to a cross-origin target, whether reached through a redirect or pinned from a warm.
- A credential header is one of `Authorization`, `Proxy-Authorization`, `Cookie`, `X-Emby-Token`, `X-Emby-Authorization`, `X-MediaBrowser-Token`, `X-Plex-Token`, `X-Api-Key`, `Api-Key` and `X-Profile-Token` (added in AE#1159), case ignored. Any other header goes to every target, like `User-Agent`, because a header-dependent proxy (#8) needs it there.
- An https source that redirects to plain http is followed over https instead (#954). That holds on every transport the engine runs, its own HTTP/1.1 ones included.
- A hop back to the origin that sent the redirect (same host, and the same port once upgraded) is always upgraded, whatever the app's ATS settings allow, because that origin just answered over TLS (AE#1159). Before, an app with `NSAllowsArbitraryLoads` followed it over plain http.
- The exception is the redirecting URL itself sent to http. That server means it, and asking again over https would only loop, so the next rule decides.
- A hop to any other origin is upgraded when it is a public name, because App Transport Security would refuse the http hop. Local names, IP literals and hosts the app's own `NSAppTransportSecurity` already allows over http keep that redirect as sent, without credentials.

**Remote disc images** (`.iso` / `.img` / `.udf` over HTTP) adopt a warm too (#647).

- The disc reader takes the size from the warm instead of probing for it. It answers the disc layer's structure reads and the title's opening extents from the head, and starts its first request where the warm ends.
- Its forks (the subtitle side reader, the forward prefetcher) share the same bytes without a copy.
- It does not pin the warm's redirect target, because that reader follows redirects per request.
- A disc-image URL that is not a disc after all hands the warm on to the streaming reader.

**Limits that are part of the contract:**

- **It never queues for the origin.** A warm takes a request slot only if one is free right now. It declines when the origin is metered down to one request at a time or is pacing the engine (`maxConcurrentSourceRequests`, #377). A prewarm that would have to wait for the playing session's uplink no longer helps.
- **The bytes live in memory, and only until they are used.** They do not survive the app. The first `load()` of that URL takes them over without copying. This is a head start, not an offline download, and there is no disk cache behind it.
- **All warms share one 64 MiB budget across the process.** When a new warm would exceed it, the oldest warms are dropped first. Under memory pressure every warm is dropped.
- **`LoadOptions.nativeRemoteHLS` is out of scope.** On that route AVPlayer makes the requests and the engine sees none of them, so there is nothing to adopt. Warming helps the paths where the engine fetches itself: the loopback native path, the software host, and the side demuxers.
- **The URL is the key, matched exactly, and so are the headers.** A signed URL warmed under one signature is not adopted under another. A warm fetched with other `httpHeaders` than the load's is not adopted either. An origin that varies on Referer, User-Agent or Authorization can answer a different body, and a different size, under one URL, and nothing in the bytes would show it. Pass the load's headers to the warm.

When an adopted head already covers the entire source, opening it makes neither a data connection nor a speculative suffix request. A partial warm still fetches the missing data and, when needed, the tail.

Warms run one at a time across the process. A second `prewarm` while one is in flight waits its turn instead of being refused. That costs the origin nothing: a queued warm holds no request slot and has sent nothing. What never queues is a request against the origin.

### Handing over the next audio track

```swift
engine.preloadNext(PreloadItem(url: nextURL, token: "track-7", normalizationGainDB: gain,
                               nowPlayingInfo: info))
```

An audio-only host hands the engine the next track while the current one plays. When the current track ends, the engine moves on by itself, with no `.ended` and no fresh `load()`. On the FFmpeg audio host the next track starts on the sample after the last one. The measured joins per format are in [formats › Gapless joins](formats.md#gapless-joins-between-audio-only-tracks-ae1288).

There is one slot. The host keeps its own queue and hands over one item at a time.

| Symbol | Contract |
| --- | --- |
| `AetherEngine.preloadNext(_:)` | Stages one item and returns `true` (discardable). A second call replaces the first. Works on an audio-only VOD session loaded from a URL. On any other session (none, video, live, custom source) it returns `false`, `preloadedNext` goes to `.failed` and the host keeps driving `load()` itself. Also returns `false`, changing nothing, once the engine committed to the staged item. |
| `AetherEngine.cancelPreloadedNext()` | Drops the staged item and returns `true` (discardable). Safe at any time. Returns `false`, changing nothing, once the engine committed to the staged item. |
| `AetherEngine.preloadedNext` | `PreloadState`, published. `.none`, `.preparing(token:)`, `.ready(token:join:)` or `.failed(token:)`. |
| `AetherEngine.didAdvanceToPreloaded` | `AnyPublisher<String, Never>`. Sends the token once the engine has moved to the preloaded item. Never sends for an item a later `load()` or `stop()` replaced. |
| `AetherEngine.didFailAdvanceToPreloaded` | `AnyPublisher<String, Never>`. Sends the token when the staged item could not be loaded at the end of the current one. The `.error` is published as for any failed load. The host decides what to play next. A preparation that fails while the current item plays sends nothing. |
| `PreloadItem` | `url`, `token`, `httpHeaders`, `normalizationGainDB`, `nowPlayingInfo`, `externalMetadata`. The token is the host's own key and comes back unchanged. `nowPlayingInfo` is the same `[String: Any]` dictionary `setAudioNowPlayingInfo(_:)` takes, artwork included. For `httpHeaders` see the header rule below. |
| `PreloadJoin` | `.gapless` (the running host continues into the item) or `.fallback` (the engine loads it when the current one ends, so a short gap is possible). |

**What the host does on `didAdvanceToPreloaded`.** Move its own queue to the item with that token, report the old track as stopped and the new one as started, update its UI, and preload the track after it. It must not call `load()` for that item. The engine already plays it. `duration`, `metadata`, `mediaChapters`, `sourceContainerFormat`, `audioTracks`, `activeAudioTrackIndex` and Now Playing describe the new item when the event fires, and `currentTime` counts from the new item's start.

**The header rule.** Empty `httpHeaders` (the default) means the item uses the session's headers. Non-empty headers are the item's own. The item opens with them, and they become the session's headers once it plays. A host whose queue spans servers or tokens passes them, one that stays on one server passes nothing.

The session decides everything else. Options such as `audioBridgeMode`, `objectAudioRendering` and `preferredDecodePath` come from the running session and cannot change per item. An item without its own `nowPlayingInfo` or `externalMetadata` keeps the current item's.

An item that brings only one of the two replaces both. The other one is cleared, so no key of the previous track shows on the new track's card.

#### When the join is gapless

The engine probes the item off the main actor, with the same routing a `load()` would use, and sets `.ready(join:)`:

- **`.gapless`** when the item plays on the host that plays the current one, and on the FFmpeg host only if its sample rate and channel layout match too. The FFmpeg host's renderer would need a flush to change either, and a flush is a gap.
- **`.fallback`** in every other case. The commonest is a pair split across hosts. A raw `.flac` always plays on the FFmpeg host, for example, while a `.m4a` usually plays on AVPlayer ([Audio-only files](formats.md#audio)). Bitstream passthrough is another (`audioBitstreamPassthroughCodecs`): when either track goes to the receiver as bursts, even two AC-3 tracks in a row, the item loads at the end. Bursts across a join are unmeasured, and the receiver has to lock onto the stream again anyway ([Bitstream passthrough](formats.md#bitstream-passthrough-to-the-receiver-tvos-experimental)). So does a TrueHD next track with `.trueHD` in the set while tvOS has not yet been asked for the eight channels its transport needs. A load asks before it decides, but a preload cannot ask while another track plays.

Two more cases only show later, and the slot moves from `.ready(join: .gapless)` to `.ready(join: .fallback)` when they do:

- **Another audio route on the FFmpeg host.** The host learns the next item's route when it builds its decoder (for a local file right after the handover, for a network item at the join). An item that changes the route, or whether HDMI has to switch into Atmos, is loaded instead. A TrueHD Atmos track rendered to a 7.1 bed and a plain 7.1 FLAC both decode to 8 channels at 48 kHz, but only the first wants the Atmos output mode. Switching that mode is a gap anyway.
- **An origin that takes one request at a time.** The engine does not probe, warm or reopen an item whose origin `OriginRequestBudget` holds to one request, nor one on a session with `sequentialOrigin` or `heldSourceConnection`. A second reader there would take the slot the playing track streams through. Such an item is `.ready(join: .fallback)` at once, with no request sent, and `load()` opens it when the current item ends. The same applies when the origin drops to one request while the track plays, after a 429 or 503. The host then does not open the item at the join, and the engine loads it.

On the FFmpeg host a local file stays open from the probe on. A network item is closed after the probe and opened again when the current item reaches its end of file, so it holds no connection while the current track plays. A seek back into the current track in its last seconds closes such an item again after the engine opened it, and it opens once more at the end.

#### When the engine commits

The engine commits to the staged item at a point where taking it back would cost a gap:

- **FFmpeg host:** when its reader reaches the current item's end of file. The reader runs up to 8 s ahead of what you hear, so this happens in the last seconds of the track.
- **AVPlayer host:** when its `AVQueuePlayer` has made the item current.
- **Either host:** when the current item has ended and the engine is loading the staged item itself (a pending fallback).

From then on `cancelPreloadedNext()` and a replacing `preloadNext(_:)` return `false`, and the staged item plays. A seek back into the current item before the crossing keeps the committed item and plays into it again.

Every `load()` and `stop()` clears the slot, a committed item included. A `load()` the engine issues to continue the same session (a rebuild or reroute) keeps the item and prepares it again for the rebuilt host. The slot reads `.preparing` until then.

#### What happens when the current item ends

Exactly one side moves on. The engine does when the slot holds an item, the host does otherwise.

| Slot at the end | What the engine does |
| --- | --- |
| `.ready(join: .gapless)` | The host continues into the item and no `.ended` is published. The FFmpeg host joins it on the same renderer. The AVPlayer host queued it behind the current item on its `AVQueuePlayer`, with its own gain and Now Playing info, and keeps the same `MPNowPlayingSession`. An item queued just as the player stopped at the end still crosses, because the host moves the player on to it. |
| `.ready(join: .fallback)` | The engine calls `load()` for the item itself, with the session's options, the item's headers (empty means the session's) and its gain. `state` passes `.loading`. `didAdvanceToPreloaded` fires after that load returned. A `stop()` or `load()` right after the end still wins, and a `pause()` there makes the item start paused. The same happens to a gapless item the host could not take at the end. |
| `.preparing` | `state` shows `.loading` until the preparation is done, then the engine loads the item as above. A `pause()` during the wait makes it start paused, a `play()` makes it start playing. A `load()` or `stop()` ends the wait. |
| `.failed` or `.none` | `.ended`, as without a preload. The host advances with its own `load()`. |

A fallback load that fails is published like any failed load (`.error`). The slot then reads `.failed`, `didAdvanceToPreloaded` does not fire, and `didFailAdvanceToPreloaded` sends the token. A `.failed` slot alone does not mean the end was reached, because a preparation that fails while the current item plays sets it too.

## Custom byte sources (`IOReader`)

`MediaSource.custom(reader, formatHint:)` hands the engine a host-owned byte source: a memory buffer, an encrypted container, a tuner spool, anything that is not a plain URL. It plays through the same decode paths as a URL.

`formatHint` names the libavformat demuxer to open with (`"mp4"`, `"matroska"`, `"mpegts"`). It is not weighed against the bytes. A known name skips content probing, so a Matroska hint on MP4 bytes fails the open instead of falling back. Pass `nil` when you only have a filename and are not sure of the content; the engine then probes the bytes, and `SourceProbe.containerFormat` tells you what it found. A name libavformat does not know behaves like `nil`.

**What the host must do:**

- implement `read`, `seek` and `close`
- make `cancel()` wake a parked `read` without making the reader unusable
- report and accept positions on one byte axis
- before opting into in-place rebuilds, re-key any position arithmetic that is tied to handing over a stream

All of it is explained below.

- `read`, `seek` and `close` are required. `cancel()`, `makeIndependentReader()` and `discImageProbeEnabled` have defaults. Implementing the first two enables unblocking on teardown, and embedded subtitles plus scrub stills.
- `discImageProbeEnabled` defaults to `true`, so the engine checks a custom source for an ISO/UDF image before opening it. A reader that knows it serves a regular media file returns `false` to skip those signature reads. A `DiscDirectoryReader` is recognized as a disc whatever it returns.
- Every call arrives on the engine's demux thread, never main, inside an autorelease pool the engine opens. So a reader built on `FileHandle` or `NSData` does not leak one autoreleased object per read on a pump thread that runs for the whole session (#445).

| Symbol | Contract |
| --- | --- |
| `DiscDirectoryReader`, `HTTPDiscDirectoryReader` | A Blu-ray ripped as a `BDMV` folder, or a DVD-Video as a `VIDEO_TS` folder, for `.custom(reader)`. See the note below and [Blu-ray folders](formats.md#disc-dvd--blu-ray-iso). |

`discFiles` lists the files (root-relative path and size), `openDiscFile(_:)` opens one, and `preferredPlaylist` optionally names the title's `.mpls`, which is then the only playlist read and the only title. `discPlaylist` on `load` or `probe` overrides it and reads the whole disc. `HTTPDiscDirectoryReader(files:preferredPlaylist:httpHeaders:)` serves each `File` (path, size, url) from its own `Range` origin.

### `cancel()` unblocks, it does not invalidate

Its only job is to wake a parked `read`, so teardown does not hang. A memory or file reader leaves it at the default no-op.

A reader the engine may rebuild in place must be able to serve again right afterwards, because the rebuild reuses it. If `cancel()` is terminal (as a socket's cancel of an in-flight request is), the rebuilt session is dead. How it dies depends on the reader's own convention, so one host defect has two symptoms:

- A latched reader whose read returns a negative value: the reopen fails on its first read, and the session lands in `.error` carrying libavformat's `Operation not permitted`.
- One that returns `0`: this is mapped to `AVERROR_EOF`, and the session ENDS instead of failing. On a live source, that is the end of a stream that was never supposed to end (cmcpherson274).

The engine cancels a reader it intends to reuse exactly once, before the successor opens.

### In-place rebuilds reuse the reader

These all tear the pipeline down and reopen on the retained reader, not on a URL: `reloadAtCurrentPosition()` and `reloadAtCurrentPosition(applying:)`, an audio-track switch, a disc-title switch, and a background return. So a custom source gets the same session-preserving rebuild as a URL source. Exceptions:

- `load()` decides the Profile 7 dual-layer route. On a custom Profile 7 source, `reloadAtCurrentPosition(applying:)` refuses a `preferDualLayerDolbyVision` change (or a `dolbyVisionHandling` change while the preference is on) with `SessionReloadRefusal.dualLayerRouteNeedsFreshLoad`.
- A reader that reports itself non-seekable is refused (`SessionReloadRefusal.customSourceNotSeekable`), because the rebuild cannot reposition it.

### Where the reopen starts

A fresh `AVIOContext` always starts its byte axis at 0, so the reader's cursor and that axis must agree. How they are made to agree depends on whether the source is live:

- **VOD.** The reader is rewound to 0, and the axis starts there. The reopen re-reads the container header, then the backend seeks to the resume position.
- **Live.** The reader stays exactly where the session left it, and the axis moves to the cursor instead (`[Demuxer] live reopen aligned to the reader's cursor at N bytes`). A live source keeps receiving during the rebuild, so a rewind would replay the host's whole delivered window. Measured on `aetherctl customio --live`: the rewind dropped the playhead from 41.5 s to 1.9 s and asked the host to re-deliver 15 MB, a 61 s window, at I/O speed. With the alignment, the rebuild becomes the same edge rejoin that `LiveReloadPolicy` performs on the URL branch.

The live case has one cost. The reopen re-probes the container from a byte offset in the middle of the stream, so the source must be joinable there. MPEG-TS resyncs on its own sync bytes and recovers within a GOP. A live reader that does not answer `seek(0, SEEK_CUR)` cannot be aligned to. It is rewound like a VOD source, and the engine says so instead of doing it silently.

### The axis a reader reports on is the axis it is asked on

The live alignment reads the cursor with `seek(0, SEEK_CUR)` and hands that number straight back as a `SEEK_SET`. The seekability probe makes the same round trip at every open, and libavformat's own probe seeks use the same axis.

- **Both of these are fine:** absolute file offsets, or offsets counted from wherever this install's stream joined. A reader that counts from its join is reported on that axis (`aligned to the reader's cursor at N bytes` then carries bytes since the join, not a position in a file).
- **What breaks:** reporting on one axis and taking `SEEK_SET` on the other. The round trip then MOVES the source by the join offset, during a probe meant to move nothing. The session then reads from a stretch the host has not delivered yet.

Both halves are checked:

- The probe compares its own return against the position it was just told. This costs no extra callback and runs on every open, including every in-place rebuild.
- The alignment asks once more where the reader is, so a live reopen never reports an alignment that did not hold.

```
[Demuxer] custom source: the reader reported byte 2097152 and answered a seek back to it with
4194304, so its position report and its SEEK_SET argument are not on the same axis; the source
has been repositioned by the seekability probe
```

### Host position arithmetic keyed to vending a stream

**A host whose own position arithmetic is keyed to vending a stream has to re-key it before opting into in-place rebuilds** (cmcpherson274's corollary, and the reason his wrapper still refuses one).

A rebuild consumes no new stream. Anything a host sets up at the moment it hands a stream over is not set up again by a rebuild, and will disagree with the session that comes back. Examples: a live clock baseline, a DVR join anchor, or the per-stream ownership that makes an unguarded cursor safe. The engine's alignment fixes the bytes. It cannot fix a clock it cannot see.

### Endless fragmented MP4: `FragmentedSegmentBoundarySource`

A live fragmented-MP4 stream that never ends, a go2rtc `/live/mse` WebSocket say, reaches the engine as a custom `IOReader`. FFmpeg's `mp4` demuxer treats a source it believes is seekable as a file and reads it to its end before the first packet, so such a reader must also conform to `FragmentedSegmentBoundarySource`, the public signal that the source is forward-only and delivered one segment at a time. `HLSLiveIngestReader` is the engine's own conformer.

Conform when the reader delivers the stream one `moof`+`mdat` segment per `read` at most, refuses the open-time seekability probe (`seek` returns negative), and can report when the delivered bytes end on a segment. Load it with the exact `"mp4"` hint and `isLive`: `"mp4"` is the only hint that clears `AVIOContext.seekable` for a conforming reader. A `nil` or `"mov"` hint still lets the demuxer read the stream ahead, although the container-based trim below can still be on. A live load keeps the reader where the stream is.

```swift
var options = LoadOptions()
options.isLive = true
try await engine.load(source: .custom(reader, formatHint: "mp4"), options: options)
```

A conforming reader. `append` runs on the receive task; `read` and `deliveredUpToSegmentBoundary`
run on the engine's demux thread, while `cancel` can arrive from any thread (its job is to wake a
`read` that is parked on the demux thread). One lock guards the state, which meets `IOReader`'s
`Sendable` requirement via `@unchecked Sendable`:

```swift
final class FMP4WebSocketReader: IOReader, FragmentedSegmentBoundarySource, @unchecked Sendable {
    private let condition = NSCondition()
    private var buffer = Data()                    // appended by the receive task
    private var readOffset = 0
    private var segmentEndOffsets: [Int] = []      // ascending; every offset is past readOffset
    private var lastReadEndedOnSegmentBoundary = false
    private var isFinished = false                 // no more data will ever arrive
    private var isCancelled = false

    var deliveredUpToSegmentBoundary: Bool {
        condition.lock(); defer { condition.unlock() }
        return lastReadEndedOnSegmentBoundary
    }
    var discImageProbeEnabled: Bool { false }      // an ordinary fMP4 stream, not a disc image

    /// Call from the receive task for each WebSocket frame. go2rtc sends exactly one `moof` +
    /// `mdat` per message; a frame that is not one records no boundary, so the trim is only ever
    /// deferred, never misplaced.
    func append(_ frame: Data) {
        condition.lock(); defer { condition.unlock() }
        guard !isFinished, !isCancelled else { return }
        // Append first: the offset must be where the segment ends. Recording its start would make
        // `read` fail once the reader has caught up.
        buffer.append(frame)
        if Self.isSingleMoofMdat(frame) { segmentEndOffsets.append(buffer.count) }
        condition.broadcast()
    }

    /// Call when the stream is truly over (socket closed, error, teardown); wakes a parked read.
    func finish() {
        condition.lock(); defer { condition.unlock() }
        isFinished = true
        condition.broadcast()
    }

    func read(_ target: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
        guard let target, size > 0 else { return -1 }
        condition.lock(); defer { condition.unlock() }
        // Block until a byte arrives or the stream ends. 0 means EOF, so return it only once the
        // stream is really over and drained, never while it merely waits for the next frame.
        while buffer.count - readOffset == 0, !isFinished, !isCancelled { condition.wait() }
        guard !isCancelled else { return -1 }
        // Never return bytes of two segments: cap at the first segment end past the cursor.
        var count = min(Int(size), buffer.count - readOffset)
        if let nextEnd = segmentEndOffsets.first { count = min(count, nextEnd - readOffset) }
        guard count > 0 else { return isFinished ? 0 : -1 }
        buffer.withUnsafeBytes { raw in
            target.update(from: raw.baseAddress!.assumingMemoryBound(to: UInt8.self)
                .advanced(by: readOffset), count: count)
        }
        readOffset += count
        // The value the trim reads describes this completed read.
        lastReadEndedOnSegmentBoundary = segmentEndOffsets.first == readOffset
        if lastReadEndedOnSegmentBoundary { segmentEndOffsets.removeFirst() }
        // (A production reader also drops the consumed prefix of `buffer` to bound memory on a
        //  stream that never ends; the recorded offsets would shift by the same amount.)
        return Int32(count)
    }

    func seek(offset: Int64, whence: Int32) -> Int64 { -1 }   // forward-only: refuse the probe

    /// The engine calls this at teardown to wake a parked read. It is final here: `isCancelled`
    /// sticks and every later `read` returns -1. That is acceptable because a non-seekable custom
    /// source is refused for in-place rebuilds, so a new load needs a new reader.
    func cancel() {
        condition.lock(); defer { condition.unlock() }
        isCancelled = true
        isFinished = true
        condition.broadcast()
    }

    func close() { finish() }

    /// True when `frame` is exactly one `moof` box followed by its `mdat`, the two summing to the
    /// frame size. The init frame (`ftyp` + `moov`) and any malformed frame return false.
    private static func isSingleMoofMdat(_ frame: Data) -> Bool {
        frame.withUnsafeBytes { raw -> Bool in
            guard raw.count >= 16 else { return false }
            // `loadUnaligned`, not `load`: the mdat header sits at `moofSize`, which comes from the
            // stream and need not be 4-aligned, and a `Data` slice can start at any address.
            let moofSize = Int(raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian)
            guard moofSize >= 8, moofSize < raw.count,
                  raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian == 0x6D6F_6F66 else { return false }
            let mdatStart = moofSize
            guard mdatStart + 8 <= raw.count,
                  raw.loadUnaligned(fromByteOffset: mdatStart + 4, as: UInt32.self).bigEndian == 0x6D64_6174 else { return false }
            let mdatSize = Int(raw.loadUnaligned(fromByteOffset: mdatStart, as: UInt32.self).bigEndian)
            return mdatSize >= 8 && mdatStart + mdatSize == raw.count
        }
    }
}
```

`deliveredUpToSegmentBoundary` reports a segment end only where the next byte starts a new segment (`moof`, or an `styp`/`sidx` before it); a boundary inside a `moof`+`mdat` pair resets the demuxer mid-fragment. Return false when unsure: the live index trim is deferred to a later boundary, never wrong. The value describes the last completed `read` and stays the same until the next one, even if more data is appended meanwhile; it is read on the engine's demux thread, so a reader fed from another thread has to synchronize it. For a forward-only conforming reader over a fragmented-MP4 container the engine enables that trim, which keeps the demuxer's sample index from growing for the life of the stream. A conforming reader that seeks is left alone: its byte axis is real.

### Endless fragmented MP4 over HTTP

A live fragmented MP4 behind a plain HTTP URL needs no reader of the host's. Load the URL with `isLive`. The engine reads it forward-only, follows its boxes and drops the `mp4` demuxer's index after each `mdat`, as it does for a conforming reader.

- **When the connection ends or stalls**, the engine does not continue the feed on another one, because MP4 has no sync byte to find its place again. On the native route the live reopen starts it over from the new connection's own `moov`. The software and audio-only routes have no such reopen, so there the session ends with an error and the host has to load again. A long pause on a fast feed counts too, because the reader closes the connection when it is 64 MB behind.
- **A finite MP4 loaded this way is refused at the open.** Its `moov` lists samples, or comes after the `mdat`. A fragmented feed whose `moov` also carries its first samples is refused too.
- **A fragmented event that ends is not told apart from a dropped connection.** The native route opens it again, and a server that sends it from the start plays it again.
- **The body has to begin with `ftyp`.** A connection that joins the feed behind it is not recognised as MP4.

## Transport

| Symbol | Notes |
| --- | --- |
| `play()` | Rewinds first when parked at the final frame of a VOD; a no-op on `.ended`. During a `load()` it waits for the load, see below. |
| `pause()`, `togglePlayPause()` | `togglePlayPause()` is ignored while seeking, idle, ended or failed. |
| `seek(to:)` | `async`. Source-axis seconds. See [Seeking](#seeking). |
| `seek(to:exact:)` | `async`. `seek(to:)` is this with `exact: false`. See [Seeking](#seeking). |
| `canSeek` | Whether the ready session accepts a seek. Live needs retained DVR history, remote HLS a measured item range (also one that collapsed onto the end, where AVPlayer still lands seeks), and VOD a byte source proven seekable (a container duration alone is not proof). |
| `isSourceSeekable` | `@Published Bool?` for this load: nil is unknown or AVFoundation-owned, false is forward-only, true is a seekable byte source. A forward-only VOD ignores a saved `startPosition` and mounts at 0. Back to nil during every load or rebuild, until the new source is open. |
| `seek(toSourceTime:)` | Deprecated alias for `seek(to:)`. The clock is unified onto source PTS, so the two are the same call. |
| `setRate(_:)` | Playback speed. See [Playback speed](#playback-speed). |
| `$maxSupportedRate` | 2.0 for video on the native path, 3.0 for video on the software path (AE#1433) and for audio-only. 2.0 while idle. Published (AE#1483), it changes when the session changes its path. Size a speed picker against it. |
| `$playbackRate` | The playback speed: what `setRate(_:)` asked for, clamped to `maxSupportedRate` (AE#1483). See [Playback speed](#playback-speed). |
| `setVarispeed(_:)`, `varispeedRange`, `supportsVarispeed` | A speed whose pitch follows, on top of `setRate`. Audio-only sessions. See [Varispeed](#varispeed). |
| `audioDelaySeconds`, `setAudioDelay(_:)` | Lip-sync correction. See [Audio delay](#audio-delay). |
| `volume` | Pass 0.0 to 1.0 (not clamped). A write before a session exists is remembered and applied at load. |
| `selectTitle(id:)`, `selectTitle(playlist:)`, `selectChapter(id:)` | Disc titles and chapters. See the note below. |

**`play()` during a load.** A `play()` while a `load()` is still running does not reach AVPlayer and does not change `state` (AE#1117). The engine holds it, and only the end of the load acts on it.

- An autostarting load starts by itself after its play gate (the wait for a display mode switch), so the press adds nothing. The load stays `.loading` until then.
- A paused mount (`autoplay: false`) still settles at `.paused` when its item is ready, and starts playing when `load()` returns.
- A `pause()` after the press withdraws it, and so does a second `togglePlayPause()`. A new title's `load()` and `stop()` drop it.
- A session-preserving rebuild (`reloadAtCurrentPosition`, an audio switch) is not affected; it keeps the press its own way (AE#464).

Before, such a press wrote `.playing` at once. On the harness that was 30 ms into the load, about 2 s before the first frame, so a host spinner fell early. On a paused mount the press was lost: the state read `.playing` for a moment and the session ended up paused.

**Titles and chapters.** `selectTitle` is synchronous and returns before the switch. It rebuilds the session at the start of the new title, like a fresh load. A pick made while a `load` is still running waits for that load to return, as an audio pick does. When several picks wait like that, only the last one rebuilds. It ignores an unknown id, the title already playing, and a forward-only custom source; a reload that fails is only logged. `selectTitle(playlist:)` names the Blu-ray title by its playlist file and switches the same way. On a folder opened with `preferredPlaylist`, whose list holds one title, it reads the named playlist alone and opens it; a name the folder does not list is ignored (AE#1171). `selectChapter` looks only in `discChapters` and seeks with `exact: true`. It cannot reach container chapters (`mediaChapters`): pass their `startSeconds` to `seek(to:exact: true)`.

### Seeking

`seek(to:)` is rejected when the session is idle, errored, ended, live without a DVR window, or on a forward-only VOD source.

- A seek made while the session is still `.loading` is not rejected. The latest target is kept and replayed once the session is ready, or dropped if the load fails.
- The forward-only case rejects with `SeekEvent.Rejection.sourceNotSeekable`, without a false landing. A seek queued during load drops its optimistic clock too.
- A sequential origin rejects the same way, except for a target the loopback session still holds; the rule is under [`sequentialOrigin`](#sequentialorigin).
- While `duration` is 0 (a remote HLS `EVENT` playlist opened before its `EXT-X-ENDLIST`), the end of what the playlist lists bounds the target: the end of the range AVPlayer reports as seekable, plus the hold-back it keeps that range short by while the playlist grows, and never less than the playhead. Any other source without a duration takes the target as given. `canSeek` is true there as soon as the item reports a range.

Where a seek lands:

- **Native.** A seek reports a landing only when AVPlayer completed it no more than 0.75 s short of the target (an overshoot in the seek direction counts). An interrupted or clamped seek is not a landing.
- **Before a late audio track.** AVPlayer does not land a seek where only the picture has media. A session opened at 0 still runs its clock from 0. When the selected track's first frame lies more than 0.75 s after the picture it was produced with, a backward seek to a point before that frame lands where the track begins, and `.landed` reports that position. A seek to 0 on a dub that starts at 16.9 s lands at 16.9 s.
- **Before the first keyframe.** Some sources start mid-GOP, so their first keyframe comes after their first timestamp. A target in that gap, a seek to 0 among them, goes to AVPlayer as the start of the item and lands on that first keyframe (AE#1117).
- **Start of a remote HLS playlist that ended while it played.** AVPlayer can refuse exactly 0 there. The engine then asks once more for 0.05 s, and `.landed` reports that position (PR #1540).
- **Software host, AV1 decoded by dav1d.** The seek lands on the keyframe nearest the target, within 10 s (and within half the seek's own distance), and never on the far side of the playhead. The candidates are the keyframes the packet cache retains or the container's index lists. `.landed` reports that keyframe's position. Without such a keyframe at or after the target, the seek stays exact ([formats › Containers and codecs](formats.md#containers-and-codecs)).
- **`seek(to:exact: true)`** lands exactly on the target on that software AV1 route too, for a chapter mark or the end of an intro. It costs decoding from the keyframe before the target up to it. Every other route is exact either way. A seek stashed during load keeps the flag.

### Playback speed

`setRate(_:)` is clamped to `maxSupportedRate`; `0` pauses. For 2.5x or 3x video load with `preferredDecodePath = .software`. The device then decodes three times as many frames, which a 1080p24 film allows and 2160p60 does not. Reverse playback is not supported. A negative rate, NaN or an infinity is ignored: the speed, `$playbackRate` and the transport stay as they are (AE#1511).

**`$playbackRate`** publishes the speed for a control that shows it (AE#1483).

- `setRate(5)` reads back as the clamped value. A session that moves to a path with a lower limit lowers it.
- A pause does not change it, so a menu keeps its tick. `setRate(0)` counts as a pause. For the transport, read `state`.
- It returns to 1.0 on `stop()` and when a different source loads.
- `setVarispeed(_:)` is separate and not part of it.

What a non-zero rate does in each situation:

- During an audio interruption on the software or audio-renderer path, a non-zero rate does not restart the audio the system paused. It is stored and applies when playback resumes.
- While the session is paused, a non-zero rate does not resume it. It becomes the rate the next `play()` starts at, and `state` stays `.paused` (#730). The same holds for a paused mount (`autoplay = false`) that `load` returned at `.loading`, before readiness settles it `.paused` (AE#1187).
- During a rebuild (an audio switch, a reload at position), a non-zero rate follows the transport the rebuild comes back in. A paused session stays paused and starts at the new rate on the next `play()`. A playing one changes speed at once (AE#1187).
- During a seek, a non-zero rate follows the transport the seek lands in. A scrub started while paused, or a seek a paused load held and replays, stays paused and starts at the new rate on the next `play()` (AE#1190).
- While `load` is still running, a non-zero rate is the rate the load starts at. It does not start playback ahead of the load (AE#1187).
- A rate set right after `load` returns, before the first sample plays, is the rate playback starts at. The audio-only FFmpeg host reads it when its clock arms (AE#1186).
- A `pause()` in that same moment holds too. The clock arms stopped and stays stopped until `play()` (AE#1186).
- The speed holds across pause and resume, and across the rebuilds a session makes on its own (reload at position, audio-track switch, AirPlay LAN swap, background return).
- It belongs to the item: loading a different source, or `stop()`, returns to 1.0.
- Pitch-preserving on both decode routes: `audioTimePitchAlgorithm` is pinned to TimeDomain on the native player item and on the software path's audio renderer, so a speed control never has to be gated on which route a title took.

### Varispeed

`setVarispeed(_:)` plays the sound faster or slower and lets the pitch follow, the way a turntable does (AE#1461). It multiplies with `setRate`, which keeps the pitch. 1 is off, and the factor is clamped to `varispeedRange`, 0.25 to 4.

- **When to use which.** `setRate` is for a speed someone picks. Every change of it silences the renderer for 30 to 100 ms, so it cannot follow a hand. Varispeed resamples the sound ahead of the renderer and can change any number of times without a gap. Only the first change away from 1 costs silence, because the renderer's queue has to go: about 100 ms on a Mac, and the output latency of the route on top elsewhere (not measured on a device yet). Passing 1 on the way costs nothing; after a second at 1 the next change is a first one again.
- **Delay.** A change is heard about 100 ms later, plus the output latency of the route.
- **Where it applies.** `supportsVarispeed` is true for an audio-only session the engine decodes to PCM itself. It is false for video, for the audio-only files AVPlayer plays, and for object audio or bitstreams. There the factor is kept but nothing changes. Query it after load.
- **Position.** `currentTime` follows the sound, so at 0.5 it moves half as fast. After a seek or in a network stall it stands still until there is sound again.
- **High frequencies.** There is no low-pass filter in front of the resampler. Above 1, content above half the sample rate divided by the factor folds back: at 4 and 48 kHz that is everything above 6 kHz.
- **Lifetime.** The same as the rate's: it holds across pause, seek and the session's own rebuilds, and returns to 1 when a different source is loaded or with `stop()`. A gapless join to a preloaded next item keeps it.
- The Now Playing card shows the `setRate` speed only. A position that drifts from it is published again.

### Audio delay

`audioDelaySeconds` / `setAudioDelay(_:)` correct lip sync for the viewer's chain, in seconds. Positive presents audio later than video.

- Clamped to +/-2 s. Like `setRate`, it belongs to the session and holds across the rebuilds a session makes on its own.
- **Where it applies.** Only where the engine still holds the timestamps: the stamped sample PTS on `.software`, and the audio track of the fMP4 segments on `.loopback`.
  - AVFoundation exposes no equivalent a host can reach. So on `.remoteBypass` and on audio-only sessions the value is only kept for the session's own rebuilds, and the log says it had no effect.
  - A new `load()` starts from `LoadOptions.audioDelaySeconds`. A host that keeps the viewer's setting passes it there on every load.
- **A change re-anchors at the playhead.** Unlike `setRate`, it has a cost: audio already decoded or fetched carries the previous value and cannot be re-timed in place.
  - On `.software` the re-anchor is a seek to the current position.
  - On `.loopback` it is the session-preserving reload, so like any reload it ends an installed audio tap and an active recording. A seek would not do: seeking to the position AVPlayer already holds hits its buffer and plays out the old-offset segments anyway.
  - Measured on a 30 fps H.264 fixture: about 0.3 s of held picture on the loopback route, position kept.
- A live session without a DVR window has no position to return to. It takes the new value at the next seam it makes on its own.
- **Rapid presses.** Presses that arrive while a re-anchor runs are folded into it, instead of stacking one re-anchor per press (AE#464 round 3). A press after the running re-anchor read the value gets exactly one catch-up pass. The call does not carry the value with it, so the rebuild in flight delivers the newest one. Presses at a human pace arrive after a re-anchor has finished, and each gets its own.
- A re-anchor or a `reloadAtCurrentPosition(applying:)` raised right as a previous rebuild returned, before the new host has published a position, rebuilds at the position that rebuild was mounted at, not at the start (round 5).
- A call that arrives while the session is being rebuilt is neither applied nor refused. It is kept in the options the load in flight reads, and the log says so.

## Time

Time lives on `player.clock`, a separate `ObservableObject`, so its ~10 Hz ticks never fire `objectWillChange` on the engine.

| Symbol | Axis |
| --- | --- |
| `clock.$currentTime` | playback clock, the scrubber axis |
| `clock.$sourceTime` | source PTS of the displayed frame; render subtitle overlays against this. On `nativeRemoteHLS` it is item time, corrected while possible; see [below](#sourcetime-on-nativeremotehls). |
| `clock.$sourceTimeFollowsPicture` | whether `sourceTime` is known to follow the displayed frame. Always true except on `nativeRemoteHLS`, where it is true only while the lead has been measured since the last time jump (AE#616). |
| `clock.$progress` | `currentTime / duration`, 0 to 1. 0 while the duration is unknown. On live it is the place inside `seekableLiveRange`, with 1 at its newest end, and 0 without a DVR window. |
| `clock.$bufferedPosition` | source-axis position buffered ahead. Never below `currentTime`. While a native seek is pending, it is measured from the seek target (where `currentTime` already stands), not from the frame AVPlayer still shows. |
| `clock.$liveEdgeTime`, `clock.$seekableLiveRange`, `clock.$behindLiveSeconds`, `clock.$isAtLiveEdge` | live-window surfaces. See [The rewind depth a live session really has](#the-rewind-depth-a-live-session-really-has). |
| `$residentRanges` | where the loopback segment cache or software VOD packet cache holds picture right now, as disjoint ascending spans on the `currentTime` axis. See [Resident ranges](#resident-ranges). |
| `player.currentTime`, `sourceTime`, `sourceTimeFollowsPicture`, `progress`, `bufferedPosition`, `liveEdgeTime`, `seekableLiveRange`, `behindLiveSeconds`, `isAtLiveEdge` | non-published mirrors of the same values for one-shot reads |
| `$duration` | seconds; a `LoadOptions.declaredDurationSeconds` outranks the container's |

**`seekableLiveRange`** is where the DVR window (the policy) and what the segment cache really holds and can play forward from (the fact) overlap. So a rewind strip can be scaled on it, and `seek(to:)` clamps to the same floor (AE#441).

- The window and the cache differ for the whole first `dvrWindowSeconds` of a session, and again whenever retention evicts faster than the window slides.
- Software live sessions hold a packet ring instead. It evicts by the same byte budget as the native cache: a quarter of the volume's free space, at most 2 GiB unless `liveDVRByteBudget` sets a larger budget, at least 64 MiB. Once eviction has moved the ring past the window, the range's floor follows the ring.

**`bufferedPosition`.** On native loopback playback it also refreshes while paused, as segments arrive or are evicted. It describes the contiguous stretch ahead of the rendered position, not the sum of separate cached ranges. On loopback it is what AVPlayer already holds or the disk cache band from the playhead, whichever reaches further. A live session has no disk band, so it is AVPlayer's loaded range alone, refreshed on every change of that range. The refresh does not advance playback. On `.remoteBypass` there is no engine segment cache, so it is the end of AVPlayer's own loaded range that touches the playhead (`AVPlayerItem.loadedTimeRanges`). It refreshes on every change of those ranges, including while paused (AE#935).

### Resident ranges

`$residentRanges` is what the cache really holds, not AVPlayer's `loadedTimeRanges`. In one measured session the cache held 64 segments over four minutes, in several separate islands. AVPlayer exposed roughly twelve seconds around the playhead, and forgot an island the viewer had seeked ahead to as soon as the playhead left it.

- Empty is the nil-equivalent.
- A live session always publishes empty. Its rewind depth is `seekableLiveRange`, which answers a different question.
- Residency does not promise that a seek inside a span is instant. The player may still re-anchor and decode at the target, and a segment can start mid-GOP (AE#412).
- At most four updates a second; cleared on `load()` and teardown.
- Draw these spans directly on the `currentTime` axis. `bufferedPosition` alone only reaches forward, so it cannot tell where the cache starts behind the playhead.

**Software VOD.** `residentRanges` is where video coverage and the selected audio stream overlap, even if muted. A video-only source needs no audio.

- H.264/HEVC, VC-1, VP9, AV1 and [WMV1/2](notes/wmv-cache-coverage.md) use verified intervals up to the next frame's PTS. So the final picture, which has no known successor, does not get an invented end.
- Ranges are clipped against retained keyframes and discarded packet timestamps. Unknown or invalid coverage stays empty. Metadata limits may leave out old spans, to be safe, instead of claiming packets that no longer exist.
- AVI MPEG-4 sessions that suppress generated packet PTS can qualify a separate presentation axis for the cache. It comes from the existing MPEG-4 parser and the same decoder's repaired frame timestamps. The packet delivered to the decoder is unchanged. Packets whose ownership is unqualified or ambiguous stay uncovered. Retiring temporary timing pairs does not by itself evict confirmed ranges or retained seek anchors. See the [synthetic reproduction and scope](notes/avi-mpeg4-cache-repro.md).
- The software sampler builds an immutable snapshot in the background and publishes it on the main actor, including while paused. Cached seeks keep retained spans; a cache miss clears them when the old store is discarded. Seek, replacement and teardown guards reject a late snapshot.
- Live playback keeps exposing its separate seekable window, not VOD resident ranges.

### Software VOD positioning and read failures

After a source read failure, the software packets already committed and their verified ranges stay. Cached seeks may replay them, but draining those packets still throws the original read failure. The error does not turn into EOF, and does not flush unresolved successor timestamps. Storage or packet-envelope failures make the cache unusable instead. A cold seek starts a new source lifetime.

Software VOD resume and cache-miss seek positioning run off the main actor with a **30 s positioning
budget**, measured after acquiring demux access.

- Waiting for an earlier read can add to the total call time.
- A cold byte probe with a deadline uses the existing streaming reconnect at once. Detour blocks already resident stay usable, and ordinary parsing without a deadline keeps its detour policy.
- So keyframe searches that need several probes on slow remote storage can finish, while I/O still has a finite deadline. The flip side: an unavailable source can take longer to report failure.

Failures:

- A failed software resume throws before readiness or a requested clock anchor is published.
- A failed software seek reports `.stalled` and `.softwarePipelineFailed` and clears the in-flight state. It does not resume decoding or mark the target as landed. An AVPlayer seek stays pending for a late landing; this software failure is final for the host.
- Stop, cancellation and newer seeks still prevent stale completions from changing the active session.

### Remote HLS through the engine

A remote HLS film plays on AVPlayer by default, and the engine demuxes nothing of it. `LoadOptions.prefersHLSIngest = true` changes that for a finished playlist of MPEG-TS segments. The engine then reads the segments itself and plays them like a file:

- its own subtitles, audio handling and statistics work as on a file,
- DTS and TrueHD get sound (with `nativeRemoteHLS` at false they do without the option too, when they are the only audio),
- a Dolby Vision film stays Dolby Vision. A server's MPEG-TS copy names no profile, so the engine reads it from the picture data (Profile 5 and 8, not 7),
- seeks, `startPosition` and `clock.sourceTime` go by playlist time, whatever timestamps the segments carry. External subtitles fit as they do on the file.

This fits a media server that copies one audio track out of a large file into HLS. Ask the server for MPEG-TS segments and load the playlist URL with `nativeRemoteHLS` left at false.

**Resuming on a media server.** Set `hlsIngestTimestampOrigin` too. It is the timestamp the server's segments give the start of the film: 10 on Jellyfin, Emby and Plex, 1.4 for a plain ffmpeg (twice its `-max_delay`). Without it the engine reads the first segment to measure it, so the server starts its ffmpeg for the first segment and again for the resume point. Measured on a Jellyfin film resumed at 11 minutes: 10.4 s to the picture without it, about 6 s with it, 4.5 s on AVPlayer. A value off by more than one segment is ignored. One off by less moves the whole film against its clock by that much, and with it subtitles, chapters and the resume point, so leave it nil for a server you have not measured.

**Plex.** Ask its transcoder for `offset=0` and give the resume point to `startPosition`. Started at another offset, Plex answers requests for earlier segments with an empty one until the first real one has gone out, and the engine begins reading two segments before the resume point.

A server may list even segment lengths although the keyframes lie elsewhere, as Plex and Emby do. A resume or seek then starts at the keyframe before the segment, at most one picture group early.

Of a master playlist only the variant with the highest bandwidth plays. Its subtitle renditions and the other variants are not offered, so load external subtitles as sidecars.

AVPlayer keeps every other shape, and the option is ignored there:

- fMP4 segments,
- live playlists,
- a playlist whose first segment is encrypted,
- a playlist with separate audio,
- a playlist with an `EXT-X-DISCONTINUITY` (joined recordings, inserted ads), unless it carries HEVC,
- a load with `timelineOrigin`.

A reload cannot change either option.

### `sourceTime` on `nativeRemoteHLS`

(AE#616.) The engine sees no segment on this route, so the clock is AVPlayer's item time.

**The problem.** Some origins place a segment at its slot in the playlist, while the segment itself starts at the keyframe before that slot. A Jellyfin transcode restarted by `-ss <slot> -noaccurate_seek -copyts` does this. Item time then runs ahead of the frame on screen, by a different amount after every seek: 1.1 s to 8.3 s measured. AVPlayer keeps the anchor of the first segment it loaded after the seek.

**How the engine corrects it.** The engine injects WebVTT renditions (#316) for `LoadOptions.externalSubtitles`. They are placed by media timestamp, so each line reaches AVPlayer's legible output at its cue start plus that lead. The engine watches its own renditions with a non-suppressing legible output, and matches each presented line back to the cue it wrote. It then publishes `sourceTime` as item time minus the measured lead. Log line: `AE#616: item time leads the presented frame by ...`.

- It re-measures on every line. Between a seek and the next line it keeps the previous value.
- On an MPEG-TS transcode whose timestamps start later than its playlist, the lead is measured against cues moved by that offset ([Timing of the bypass renditions](formats.md#timing-of-the-bypass-renditions)). If such a server also restarts at an earlier keyframe, `sourceTime` still leads by that gap (AE#763).
- `clock.sourceTimeFollowsPicture` is false from the time jump until that line, so a host can hold its overlay instead of detecting seeks itself.
- Without an injected rendition selected, nothing is measured: `sourceTime` is item time and `sourceTimeFollowsPicture` stays false.
- `currentTime`, `seek(to:)` and the scrubber stay on item time throughout, so a seek round-trips.
- A host drawing its own overlay from `sourceTime` (libass) can keep the rendition selected behind its own suppressing `AVPlayerItemLegibleOutput` to keep the measurement running.

## What the session is doing

### Playback state

| Symbol | Reading |
| --- | --- |
| `$state` | `.idle`, `.loading`, `.playing`, `.paused`, `.seeking`, `.ended`, `.error(String)`. Transport INTENT, not motion. |
| `$errorInfo` | `PlaybackErrorInfo?`, the machine-readable half of `.error`: a `PlaybackErrorKind` token, plus the underlying `NSError` domain and code where one is involved. Non-nil exactly while `state` is `.error`, and assigned before it. Classify on this, never on the message. See [How a load ends](#how-a-load-ends). |
| `$playbackPhase` | The one derived state to rely on, and **the only one of these that tracks motion**. See [`playbackPhase`](#playbackphase). |
| `$isBuffering`, `$isSeeking`, `$seekTarget` | The raw inputs `playbackPhase` combines. See the note below. |
| `$rebufferProgress` | `RebufferProgress?`: how far a rebuffer is from resuming, for a determinate bar. Non-nil exactly while the phase is `.rebuffering`. See [Rebuffer progress](#rebuffer-progress). |
| `sourceAuthorizationRefused` | `AnyPublisher<Int, Never>`: the origin answered 401 or 403 to the session's request headers mid-session. One value (the status) per header set. Renew and call `updateRequestHeaders(_:)`; see [Rotating a credential without a rebuild](#rotating-a-credential-without-a-rebuild). |
| `seekEvents` | `AnyPublisher<SeekEvent, Never>`. See [Seek events](#seek-events). |
| `$isClockHeld`, `clockHoldEvents` | The software host's clock hold (#800). See [Clock hold](#clock-hold). |
| `$isSessionReady` | The session is ready in the AVFoundation sense. Not the edge a black cover comes off on. |
| `$hasFirstFrameReadyForDisplay` | The picture for **this** load is up. See [First frame](#first-frame). |
| `hasRenderedVideoFrame()` | Asynchronous point read of local presentation evidence. See [First frame](#first-frame). |
| `$startupProgress` | `StartupProgress?` for a determinate loading bar. See [Startup progress](#startup-progress). |
| `$isAwaitingDisplaySwitch` | True while a loaded session holds its start for the display: the post-load play gate waits for a mode switch (Match Content, a dynamic-range change) to settle. Cleared when the gate ends and at every `load()` / `stop()` (AE#1000). See the note below. |
| `softwarePathEscalations`, `SoftwarePathEscalationEvent` | A native session AVPlayer refused, rebuilt on the software path, with the failure it absorbed. See [The engine moves a refused session onto the software path](#the-engine-moves-a-refused-session-onto-the-software-path). |

- **`$isBuffering`.** On the AVPlayer paths, a wait while AVPlayer evaluates its buffering rate (every resume from pause, a frame or two) is not a rebuffer. One that moves on to minimizing stalls is (Sodalite#168).
- **`$isAwaitingDisplaySwitch`.** During that wait `playbackPhase` reads `.loading`, and the first frame can already be up with `startupProgress` at `.presenting`. This flag is what says the wait is the panel's, not the source's. A host that keeps its spinner hidden during a switch in `.preparingDisplay` can key on it for the same stretch after the session is built.

#### `playbackPhase`

Prefer `$playbackPhase` over stitching `state` + `isBuffering` + `isSeeking` together, and over matching log text.

- **It tracks motion.** `state` is transport INTENT. It turns `.playing` the moment the engine has called `play()`, which on a live join can be seconds before playback actually starts moving (AE#440). The phase stays `.loading` until the transport has moved once in a load, and turns `.playing` when it does.
- **It adds** `.rebuffering` and `.stalled(reconnecting:)`.
- **Precedence**, highest first: `error > ended > idle > loading > stalled > seeking > rebuffering > playing/paused`. A source that stopped delivering stays visible while a seek is in flight, because no seek can land over it; `isSeeking` / `seekEvents` still carry the seek (#410).
- **`.stalled(reconnecting: true)`** is a reader that is retrying. **`false`** is a reader that has used up its retries and handed recovery to the producer's reopen. Both mean the source is down. On a live source it stays `false` once the reopens are used up too, until a source delivers again. A `liveSourceReset` for another reason, such as lost sound, does not change the phase.
- **`.rebuffering`** is published on the AVPlayer-backed paths: the native loopback session, direct remote HLS, and the bare-AVPlayer audio host (a starved progressive stream, once the item has played). `.stalled` cannot occur there, because there is no reader. The software video host publishes it too, from the moment one of its pumps pauses the synchronizer to refill (a dry ring at the live edge, a dry source on live without a DVR window, or an audio lead used up on demand).
- **A mid-play failure still being confirmed** is `.rebuffering` too on the native paths, with `state` still `.playing`. AVPlayer stops the moment an item fails, and the engine then watches for a few seconds whether it recovers. A pause, an interruption or a removed output in that time reads `.paused`, and `play()` after it reads `.rebuffering` again. So does a play made directly on the AVPlayer after a pause, but not after an interruption or a removed output. A seek back in that time does not read as a pause, and one that lands after the failure leaves `.error` standing. So a host that reopens the source after `.error` can go by the last phase before it (AE#1426).
- A source whose connection is retrying reads as `.stalled` on the FFmpeg-backed hosts (software video, FFmpeg audio) once the reader's ladder is running.

#### Rebuffer progress

`$rebufferProgress` says how far a rebuffer is from resuming. It is non-nil exactly while `playbackPhase` is `.rebuffering`, and it is set before the phase, so a `$playbackPhase` sink can read it (AE#1168).

| Field | Meaning |
|---|---|
| `bufferedSeconds` | Seconds buffered ahead of the playhead, by the measure the resume waits on. nil where the path cannot measure it. |
| `targetSeconds` | The buffer at which the engine resumes. nil where AVPlayer decides. |
| `fraction` | `bufferedSeconds / targetSeconds`, capped at 1. nil without both. |

A target exists only where the engine itself decides when playback resumes:

| Path | `bufferedSeconds` | `targetSeconds` |
|---|---|---|
| Software host | The audio lead, or the media buffered ahead when the cushion is further from its threshold. | 2 s of audio lead, or the live cushion. With `liveStartAudioLeadSeconds`, that lead for the start hold and for a single late delivery. Always set. |
| AVPlayer video paths (loopback, `nativeRemoteHLS`) | Media AVPlayer holds contiguously ahead of the on-screen frame. | Only for a live session loaded with `liveRebufferResumeSeconds`. |
| Audio-only hosts | nil | nil |

**Why the AVPlayer paths have no target by default.** AVPlayer resumes on its own estimate of the delivery rate, and no API exposes that threshold. A bar drawn against a guessed target either fills before playback resumes or is cut off halfway. `LoadOptions.liveRebufferResumeSeconds` moves the decision to the engine: once that much media stands ahead of the playhead, the engine calls `playImmediately(atRate:)`, and the option's value becomes the target. AVPlayer can still roll earlier by itself. The bar then ends short of full, but it never stands full while playback waits.

The target is shown only for a hold the engine will actually end: after the session's first roll, while AVPlayer waits to minimize stalls, and with no seek in flight. Any other hold reports `bufferedSeconds` with no target.

**Picking the value.** About 2 s matches the software path. AVPlayer never buffers past its forward buffer, 4 s on the loopback, so a target closer than 1 s to it is lowered to 1 s under it and logged once per load. A target above the live cushion is never reached either, and then AVPlayer resumes first on every stall.

**On the software host** the fraction reaches 1 exactly when the pump resumes the clock. The reading the resume was granted on is published last, so a bar ends full. With a live cushion two conditions gate the resume, and the reading names whichever is further from its threshold, so `bufferedSeconds` and `targetSeconds` can switch between the audio lead and the cushion within one hold. Draw `fraction`, not the seconds. A source that ends during the hold resumes at once, whatever the fraction says.

**What the host must do:** key the bar's visibility on `$playbackPhase` and its value on `fraction`. Fall back to an indeterminate spinner when `fraction` is nil. For a spoken status (VoiceOver), `fraction` changes in steps of at least 0.1 s of buffer, so announce on a coarser grid of your own.

#### Seek events

`seekEvents` publishes `.began`, `.landed(renderedTime:)`, `.stalled`, `.superseded` and `.rejected(SeekEvent.Rejection)`. Each carries its `target`, an `id` that spans the seek, and a `SeekEvent.Origin`:

- `.programmatic`: a `seek(to:)` from the host, or the engine's own live rejoin.
- `.nativeScrub`: a seek AVPlayer made itself (AVKit's scrubber, a receiver) that restarted the producer. A restart for the segment right after the player's previous request is the player reading on past the cache, not a scrub, and so is a retry of that request after the source kept it waiting (AE#1496). Neither publishes an event or `isSeeking` (AE#1217).
- `.deferred`: a seek the session could not take yet. This is where the engine publishes an optimistic `currentTime` for a position nothing has reached.
- `.remoteCommand`: a skip or a position change from the system (Control Center, the lock screen, the iPhone Remote, AirPods) that the engine carried out itself. That happens on a route where the engine owns Now Playing and `nowPlayingCommandInterceptor` did not take the command. A command the host handles, or one AVKit answers on a route the engine does not own, never shows up here.
- `.pictureInPicture`: a skip button in the software route's PiP window (`softwarePiPSource`). On the native route AVKit seeks the player itself, and the engine sees no seek.

A seek made directly on the AVPlayer publishes nothing when no producer restart follows: on `remoteBypass`, and on loopback when the target is already loaded. The engine does not infer such seeks from `AVPlayerItem.timeJumpedNotification`. On a paused item it fires with no seek when an output is attached or removed (entering PiP does that), and one seek can fire it twice (AE#1315).

Use it where the moment `$isSeeking` turns false matters. A plain Boolean cannot say whether a seek landed, gave up, or was superseded, and a `.stalled` seek can still land later under the same id.

The value is a struct: `id`, `origin`, `target`, `departure` and `outcome` (a `SeekEvent.Outcome`, the cases named above), plus `isTerminal`, true for every outcome except `.began`.

`departure` is where the playhead stood when the seek was asked for, on the same axis as `target`. Every event of one seek carries the same value. A remote skip reports the position its target was computed from. A seek replayed from the load stash keeps the position from before the stash, not the target the stash published on the clock. It is nil for `.nativeScrub` and for the engine's own live rejoin.

Telling a skip back from other seeks takes the `.began` alone: `target < departure`. A host that reacts to every skip back (subtitles for the line you missed, say) reads both fields there, whatever button sent it (AE#1088).

- `id` rises per engine instance.
- Every `.began` ends in exactly one `.landed`, `.stalled` or `.superseded` under its id.
- A `.rejected` stands alone, with no `.began`. `SeekEvent.Rejection` names why:

- `.noActiveSession`: the engine is idle, errored or ended.
- `.liveWithoutDVR`: a live source with no DVR window to land in.
- `.sourceNotSeekable`: a forward-only source.

Two seeks publish no rejection. A non-finite target (NaN, infinity) is dropped with a log line and no event. A seek during `.loading` is not rejected: the latest one is stashed and replayed when the session settles, with origin `.deferred` (#178). The replay then carries the origin of the seek that was stashed, so a remote skip during a load reads `.deferred` first and `.remoteCommand` once it runs. One stashed seek is not replayed: when a rebuild (an audio switch, for example) already opened the item at the seek's target and the item plays there, the seek ends with `.landed` under its own id and the origin `.deferred`, and no `.remoteCommand` event follows. Wait for the id's outcome, not for that origin.

#### Clock hold

After a start, a seek, an in-place switch or a resume, the software host's clock stands still (rate 0) at its new position. It waits until the decoder has frames from that position in the layer, then starts 0.25 s later (#800). A host that judges playback from the clock must not count that wait as a stall.

`clockHoldEvents` is `AnyPublisher<ClockHoldEvent, Never>`: `.began`, then exactly one `.released(ClockHoldRelease)` with one of:

- `.ready(waitedSeconds:)`
- `.timedOut(waitedSeconds:)`: the decoder produced nothing for 2 s, or produced without reaching the position for 6 s
- `.cancelled`: a seek, pause, rate change or the end of the session took over

It is per engine instance, so several engines at once can be told apart without reading `EngineLog`. These never hold: the AVPlayer paths, the audio-only host, live streams off the FEL route, and a start whose frames are already queued.

#### First frame

**`$hasFirstFrameReadyForDisplay`** means a picture, not motion. A live join shows its first frame and can then hold it, completely still, for seconds while AVPlayer decides whether to start (AE#440). A host that hides its spinner here hides it over a frozen frame. For "it is moving", use `$playbackPhase`.

- Latched for the load, cleared at the next `load()` / `stop()`.
- Audio-only sessions never set it.
- On an external screen (`isExternalPlaybackActive`) the local layer never becomes ready. So the item's readiness is the honest signal, and the flag latches there (#315).

**`hasRenderedVideoFrame()`** is an asynchronous one-off check for evidence that a picture was rendered locally.

- Native playback requires this load's first-frame readiness and a currently ready `AVPlayerLayer`. It can briefly return false during item swaps or recovery reloads, which the load-scoped latch deliberately hides. A host may latch a positive result when it dismisses a startup poster. It should not bring that poster back, or conclude playback was lost, from a single false.
- Software playback requires at least one frame counted and not dropped by the renderer it currently owns. Those software counters are cumulative, so this does not prove continuing motion, or that a picture is still visible after a flush.
- Unlike the load-scoped latch above, it does not treat external-player readiness as a locally rendered frame.
- Returns false for no video, unavailable metrics (including visionOS 1.0), cancellation, or a session replaced during the read.
- It does not start playback or wait for a future frame.

#### Startup progress

`StartupProgress` carries `checkpoint`, `completed`, `total`, `fraction`, `stage` (a `StartupStage` naming the work in flight, for a label beside the bar), `generation` and `isComplete`. Every value is work some part of the load has finished, never a timer or an estimate. So the bar holds during a slow stretch and jumps over a skipped one. The checkpoints, in order:

| `StartupCheckpoint` | Finished work | `stage` until the next checkpoint |
| --- | --- | --- |
| `.dispatched` | `load()` accepted the request; the previous session is torn down | `.connecting` |
| `.sourceOpened` | the source is open and its first bytes arrived (connection, redirects, size probe) | `.openingContainer` |
| `.containerOpened` | `avformat_open_input` returned: the container is identified | `.analyzingStreams` |
| `.streamsProbed` | `avformat_find_stream_info` returned. On a slow origin the longest single stretch, and the one nothing else exposes | `.preparingDisplay` |
| `.displayPrepared` | the display-criteria handshake settled, or the path had none | `.selectingRoute` |
| `.routed` | native, software, audio or remote-HLS bypass is chosen | `.buildingSession` |
| `.sessionConstructed` | the backend host is built and holds its item | `.preparingPlayback` |
| `.ready` | the session reports itself ready | `.awaitingFirstFrame` |
| `.presenting` | the first frame is on screen. The end of the ladder, deliberately not `.playing` | `.presenting` (nothing in flight) |

- `.dispatched` is the starting point, not a step, so a fresh sequence publishes `completed == 0` and `total` is eight.
- A path that skips work records the checkpoint it does reach, and that alone credits the ones before it. Nothing ever waits for a checkpoint its path will never emit.
- `generation` counts the startups a user waited through, not teardowns. So a reroute the engine starts continues the bar instead of resetting it.
- Record the furthest checkpoint at the moment a host gives up, and a failure counter becomes a map of where loads die.

### Route and output

| Symbol | Reading |
| --- | --- |
| `$videoRoute` | `VideoRoute`: which pipeline is actually serving, one of `.none`, `.remoteBypass`, `.loopback`, `.software`, `.audio`. Branch on this, above all for who draws subtitles. See the note below. |
| `$audioDelivery` | `AudioDelivery`: how the audio reaches the renderer, one of `.none`, `.noAudioInSource`, `.streamCopy`, `.bridged`, `.decoded`, `.droppedNoPipeline`, `.playerManaged`. A fallback ladder demotes on `.droppedNoPipeline` (AE#641). See [Reading whether the audio was delivered](#reading-whether-the-audio-was-delivered). |
| `failureDisposition(of:event:)`, `ItemFailureDisposition`, `ItemFailureEvent` | Whether a failure of an item the host observes is the engine's to recover or the host's. See [A host that watches its own items](#a-host-that-watches-its-own-items). |
| `$currentAVPlayer`, `$currentAVPlayerItem` | The live AVFoundation objects, re-emitted on every reload. Both nil on `.software`, which renders into its own layer. A host that only hands `currentAVPlayer` to an `AVPlayerViewController` gets audio over an empty video plane on that route (#298). |
| `$airPlayPictureStaysLocal` | iOS: true while a wireless AirPlay receiver holds the audio route but the session runs on the software host. See [AirPlay and the software host](#airplay-and-the-software-host). |
| `$airPlayActive` | iOS, macOS: true while AVPlayer plays to a wireless AirPlay receiver, on the remote-HLS bypass too (AE#1484). It stays true across the short drop AVPlayer reports while an item is replaced, so it needs no debounce. A wired display does not count. |
| `$airPlayPictureCanMoveToReceiver` | iOS: true while the picture stays local and `setAirPlayReceiverShowsVideo(true)` would move it to the receiver. |
| `$airPlayRouteAwaitsLoad` | iOS: true while the session's route was decided for a receiver answer that no longer holds and only the host's next `load()` moves it (interlaced H.264, an upscaled title or a transcode-route source, on a custom source). |
| `$airPlayPictureFollowsReceiver` | iOS: true while the picture stays local only because no video receiver was reported at this load; reporting one moves it, on a custom source at the host's next load. |
| `$videoTranscode` | iOS: what the transcode route encodes this session's video to (`VideoTranscodeStatus`), nil off the route. |
| `LoadOptions.transcodesVideoForAirPlayReceiver` | iOS: let a source the receiver cannot be handed as it is reach a video receiver as a hardware transcode. Default `false`. |
| `setScreenMirrored(_:)` | iOS: tell the engine whether the screen is being mirrored. |
| `setAirPlayReceiverShowsVideo(_:)` | iOS: tell the engine whether the AirPlay receiver on the audio route shows video. |

- **`$videoRoute`.** `LoadOptions.nativeRemoteHLS` is only a request. The carriage watchdog, the remembered verdict and the HLS reroutes move a session between routes, also mid-session.
- **`$audioDelivery`.** `.droppedNoPipeline` is a source that HAS audio playing video-only: no pipeline could be built for it, or a live bridge decoded nothing.

#### AirPlay and the software host

**`$airPlayPictureStaysLocal`** is true on iOS while a wireless AirPlay receiver holds the audio route but the session runs on the software host (VP9, AV1 without hardware decode, deinterlaced MPEG-2 / VC-1 / H.264, `preferredDecodePath = .software`). That host draws into an `AVSampleBufferDisplayLayer`, and only its audio renderer follows the route, so the receiver plays sound only. Nothing fails, so the engine flags it: show the viewer that this title's picture stays on the device.

- False on the native paths, where the receiver gets the stream, and everywhere off iOS.
- False too while the host reports the screen as mirrored (`setScreenMirrored(_:)`), because the mirror carries the layer.

**`$airPlayPictureCanMoveToReceiver`** (iOS, AE#1070) is true while `airPlayPictureStaysLocal` is true and `setAirPlayReceiverShowsVideo(true)` would move the picture to the receiver. Show a "show it on the TV" action exactly while it is true, and call that setter when the viewer taps it. The engine reloads at the playhead onto the native route, and both flags drop.

- Without the transcode route that covers interlaced H.264 on a URL source that can reopen at its position (seekable VOD, or live). VP9, AV1 without hardware decode, MPEG-2 and VC-1 have no native route then, so it stays false there.
- It also covers a title that only the upscaler put on the software path, on the same kind of source. AV1 needs the transcode route for that.
- With `LoadOptions.transcodesVideoForAirPlayReceiver` it covers every source that route takes.
- A host's `preferredDecodePath = .software` keeps the picture local either way.

**`$airPlayPictureFollowsReceiver`** (iOS) is the same question for every source shape: true while `airPlayPictureStaysLocal` is true only because no video receiver was reported at this load. On a URL source it reads like `airPlayPictureCanMoveToReceiver`; on a seekable custom source it is true as well, where the move waits for the host's load (`airPlayRouteAwaitsLoad`). Use it to keep "the picture stays on this device" off the screen for the moment between a receiver taking the route and the picture following it.

**`LoadOptions.transcodesVideoForAirPlayReceiver`** (iOS, default `false`) turns the transcode route on. While a wireless AirPlay output holds the route and `setAirPlayReceiverShowsVideo(true)` is in force, a source the receiver cannot be handed as it is loads on the native route as a hardware transcode, so the receiver shows it.

- **What it takes.** Whatever the routing sends to the software host for its codec (VP9, AV1 without a hardware decoder, MPEG-2, VC-1, MPEG-4 Part 2, an H.264 or HEVC profile VideoToolbox does not decode), interlaced H.264, which is deinterlaced here instead of handed over combed, and AV1 this device decodes in hardware.
- **What it encodes to.** HEVC, Main10 with the source's colour tags and HDR10 static metadata for a 10-bit or HDR source. An SDR source falls to H.264 on a receiver that never started the HEVC; an HDR source has no rung below. A receiver's first refusal of a codec lapses after ten minutes, in case it was only slow; a second one stays for the process. A start that failed on this device (the item failed, or the session is in `.error`) is no refusal and is not booked. `$videoTranscode` says what is in use.
- **What stays the same.** Audio, subtitles, seeks, pause and track switches are the native route's. `deinterlaceMode` and `deinterlaceFieldRate` apply as on the software path; inverse telecine does not. Expect about a second more at start and at a seek that leaves the cached window.
- **What it does not have.** The I-frame rendition and the scrub stills, which read the source's keyframes.
- **When it is not taken.** A live or forward-only source, `preferredDecodePath = .software`, the dual-layer, stereo and picture-processing routes, a Dolby Vision source without a base layer, a device without a hardware encoder for the format. The load logs `[AirPlay] transcode route not taken (<reason>)`, and `airPlayPictureStaysLocal` reads as it does today. AV1 this device decodes in hardware moves to the software host when the receiver refused every codec, no hardware encoder takes it, or it is Dolby Vision 10.0 (AE#1543): the picture stays on the device and `airPlayPictureStaysLocal` is true, where the receiver would otherwise get AV1 and show nothing.
- **How it follows the receiver.** Like AE#1070: a URL source reloads at its position when a video receiver takes or leaves the route, a custom source raises `airPlayRouteAwaitsLoad`. An answer that changes while a load runs counts as well: the engine asks again once `load` has returned and the session is playing or paused, also for a load with `autoplay = false` (AE#1542). Your own `load` call is not cancelled by that reload. An audio-only output (`setAirPlayReceiverShowsVideo(false)`) never takes the route, so a HomePod costs no encode.
- **Cost.** One hardware encode beside the software decode, for as long as the producer runs ahead of the playhead. Measured on an M3 Mac at 1080p: 4.6 to 5.8 times realtime, 6 to 7 ms a frame, about 100 MiB over the session's footprint. On an iPhone 18 Pro Max to an Apple TV 4K (AE#1217): VP9 1080p about 12 times realtime in the foreground and about 4 times with the phone locked, thermal state nominal over 25 minutes.
- **In the background and on the lock screen.** The route keeps going. A title loaded there with an HDR source goes to the receiver as the media playlist straight away: a receiver that refused the HDR master would park the player, and iOS refuses a start from the background, so the usual fallback could not play (AE#1217). A receiver that already started on an HDR master in this process keeps getting the master, subtitle renditions included. The same holds without the transcode route. iOS invalidates the encoder when the app leaves the foreground, and the route builds a new one and goes on from a keyframe. A deinterlaced source switches to the software deinterlacer there, since iOS refuses GPU work in the background.

**`$airPlayRouteAwaitsLoad`** (iOS) is the same rule for a source the engine cannot reopen at its position by itself: interlaced H.264, an upscaled title, or a source the transcode route takes, on a seekable custom source. It also turns true when a receiver refused the transcode it was handed, so the next load can offer it the rung below. Its route was decided for the receiver answer at load, and a custom source keeps that route until the next `load()`. When the answer changes (`setAirPlayReceiverShowsVideo(_:)`, or the wireless route comes or goes), the flag turns true. A host that wants the picture to follow the receiver loads the source again at the playhead with its own selections; that load decides the route again, and the flag drops.

- False for a URL source, which the engine reloads by itself, and for a forward-only custom source, which has no playhead to load again at.
- False everywhere off iOS.

**`setScreenMirrored(_:)`** (iOS). Pass `true` for a mirror only, derived from `UITraitCollection.sceneCaptureState`; a screen recording also reads as captured there. A mirror carries the software host's layer to the receiver, so `airPlayPictureStaysLocal` reads false while it is on. No effect off iOS.

**`setAirPlayReceiverShowsVideo(_:)`** (iOS) tells the engine whether the AirPlay receiver on the audio route shows video (an Apple TV or a TV).

- The audio session reports every AirPlay output as the same port type, so the engine cannot tell a TV from a HomePod on its own. The default is false (audio-only or unknown).
- A host has the same limit, so pass what it knows itself: the viewer's own choice (for example a "playing to a TV" control), or a host-owned `AVPlayer`'s `isExternalPlaybackActive`.
- While true and a wireless route is active, a Profile 7 FEL source loads on the native route (8.1 where the display takes Dolby Vision, no enhancement layer), so the receiver gets a picture. The dual-layer route would draw into a layer no receiver picks up.
- Interlaced H.264 does the same (AE#1070): native while a video receiver holds the route, so the receiver gets the stream without this device's deinterlacer, and the software deinterlacer otherwise. For it the engine does not wait for the next load. A session the interlace rule routed reloads at its position by itself when this value or the wireless route changes (VOD on a seekable URL source, or live). A host can therefore offer "show it on the TV" when `airPlayPictureStaysLocal` turns true and only call this setter.
- A title that only the upscaler put on the software path moves too. When a video receiver takes the route, the session reloads at its position without the upscaler and the receiver gets the picture. AV1 moves only with `LoadOptions.transcodesVideoForAirPlayReceiver`, because no Apple TV decodes it. A custom source waits for the host's next `load()` (`$airPlayRouteAwaitsLoad`). When the receiver leaves, the title stays on the native path until the next load (AV1 on the transcode route reloads back).
- Opt-in: nothing changes for a host that never calls it.
- Read at each load. For a FEL source, `reloadAtCurrentPosition()` on a URL source decides again; a custom source keeps its route until the next `load()`.
- No effect off iOS.

### Source and format

| Symbol | Reading |
| --- | --- |
| `$videoFormat` | The format being presented: `.sdr`, `.hdr10`, `.hdr10Plus`, `.dolbyVision`, `.hlg`. See [Presented format](#presented-format). |
| `$dynamicRangeState` | A `VideoDynamicRangeState` that says which dynamic range the **mounted route** puts on the display, for an overlay that has to match the picture (subtitle brightness). `.confirmed(format)` is what the display presents. `.unconfirmedSent(format)` is an HDR or Dolby Vision master sent to a tvOS panel that has not proven HDR yet (`videoFormat` still `.sdr`); it turns `.confirmed` once the panel answers. Its `videoFormat` property reads the format either case carries. The format is the route's, not the source's. Dolby Vision Profile 8.2 reads `.sdr`, a source served as its base layer reads `.hdr10` or `.hlg`, a genuine Profile 5 stays `.dolbyVision` on a display that presents Dolby Vision. A tvOS display that refuses the HDR master reads `.confirmed(.sdr)` with `videoRoute` still `.loopback`. On `.remoteBypass` a tvOS panel reads `.unconfirmedSent` unless the host asserts `panelIsInHDRMode`. Idle, audio-only, stop, the start of every `load()` and any failure read `.confirmed(.sdr)`; a session-preserving rebuild keeps the value until its route remounts. Every rule per route and platform: [formats › What the display gets](formats.md#what-the-display-gets-dynamicrangestate-ae1227). |
| `$sourceVideoFormat` | The format the **source** carries, before any mapping for the panel. An honest badge needs both: for HDR content on an SDR panel they differ. |
| `$sourceDVProfile`, `$sourceVideoFrameRate`, `$sourceVideoBitrate` | Source detail for an info panel. |
| `$sourceVideoScan` | A `VideoScan` (AE#983): `.progressive`, `.interlaced(VideoFieldOrder)` or `.unknown`. See [Scan type](#scan-type). |
| `$sourceVideoStereoLayout` | A `VideoStereoLayout?`: the 3D layout the source declares, such as `.sideBySide(rightViewFirst:)` or `.multiview`. nil when it declares none. See [Stereo layout](#stereo-layout). |
| `$sourceVideoProjection` | A `VideoProjection?`: the projection the source declares, such as `.equirectangular` (360°) or `.rectilinear` (flat). nil when it declares none. See [Projection](#projection). |
| `sourceDVBLCompatID`, `sourceDolbyVisionBaseLayerPresentable` | Read-only source capability snapshot on the main actor (not publishers). See [Dolby Vision base layer](#dolby-vision-base-layer). |
| `$dolbyVisionConversion` | A `DolbyVisionConversion?`: the Dolby Vision profile rewrite applied to the served stream. nil when the session serves the source's own profile, or no Dolby Vision. Set when the loopback session starts, cleared on stop. See note 1. |
| `$dolbyVisionFoldState` | A `DolbyVisionFoldState?` (AE#1158): what the FEL curve fold does in this session, `.active`, `.paused(_)`, `.off(_)` with its reason, `.notApplicable` (MEL), `.failed` or `.notBuilt`. nil without a Profile 7 conversion and until the fold is decided; `.off` is decided before the source is read, so a MEL reads it too. See [Dolby Vision FEL › Curve fold](dolby-vision-fel.md#7-curve-fold-on-the-native-route). |
| `$sourceVideoCodecName` | The source video codec in libavcodec's spelling ("hevc", "h264", "av1"), nil when the source has no video. Answers on every route. See note 2. |
| `$sourceContainerFormat` | The container libavformat opened ("matroska,webm", "mpegts"). See note 3. |
| `$sourceVideoStreamFormat` | A `VideoStreamFormat?` (AE#658): the source video stream's pixel format, depth and colour. See [Stream and decoded format](#stream-and-decoded-format). |
| `$decodedVideoFormat` | A `DecodedVideoFormat?` (AE#658): what the engine's own decoder actually produced. **nil on every native route.** See [Stream and decoded format](#stream-and-decoded-format). |
| `$activeVideoDecoder`, `$activeAudioDecoder` | The decoder names actually in use, for a stats overlay. This is the honest answer to "what is decoding this"; `playbackBackend` is not. See note 4. |
| `$metadata` | `MediaMetadata` parsed at load (title / artist / album / cover). |
| `$mediaChapters`, `$discChapters`, `$discTitles`, `$selectedDiscTitle` | Container chapters, and disc titles / chapters for DVD and Blu-ray ISO sources. |
| `$discPlaylistInventory` | Blu-ray: the playlists `discTitles` leaves out, with the reason, and whether the scan read them all (AE#1255). |
| `AetherEngine.displayCapabilities` | `static DisplayCapabilities`: `supportsHDR`, `supportsDolbyVision`, `supportsHDR10`, `supportsHLG` for the current display. See [Display capabilities](#display-capabilities). |

1. **`.profile7ToProfile81`** is a Profile 7 source played on a display presenting Dolby Vision. `$videoFormat` reads `.dolbyVision` and `$sourceDVProfile` keeps 7, so a label can say "P7 -> P8.1". The conversion drops the enhancement layer. **`.hdr10PlusToProfile81`** is an HDR10+ source served as Profile 8.1 (`LoadOptions.convertsHDR10PlusToDolbyVision`). `$videoFormat` reads `.dolbyVision` and `$sourceDVProfile` stays nil.
2. **`$sourceVideoCodecName`.** The probe-free remote-HLS bypass maps it back from the item's video sample type, which is why it answers on every route. It answers a different question than `$activeVideoDecoder`: a codec has several decoders, and which one runs depends on the hardware.
3. **`$sourceContainerFormat`** is nil on the remote-HLS bypass, where AVFoundation opens the source and there is no libav context to ask. It is the container that ARRIVED. On a remux or transcode session, that is not the one a host's library metadata describes.
4. **Decoder names.** The software playback host can use VideoToolbox for HEVC, and through libavcodec's hwaccel for H.264. Then `$activeVideoDecoder` reports `VideoToolbox HEVC (HW)` or `VideoToolbox H264 (HW)` on load and reload, even though `playbackBackend` is `.software`. When the hwaccel falls back to the CPU mid-session, the label changes to `libavcodec ... (SW)`. Show `$activeAudioDecoder`, but classify on `$audioDelivery`: a label cannot tell a source without audio from a source whose audio was dropped.

#### Presented format

`$videoFormat` is the format being presented, after the panel-driven mapping.

- **macOS** has no per-mode capability table. Suppose the clamp sent a Dolby Vision session to `.hdr10` (or `.hdr10Plus`, when the source carries HDR10+ too). Once the item AVFoundation plays turns out to carry a `dvh1` / `dvhe` sample entry, or the engine served a Dolby Vision record in `init.mp4` (Profile 8.1, and Profile 7 served as 8.1), the format is upgraded back to `.dolbyVision` at `readyToPlay` (AE#515, Sodalite#268). A display presenting no HDR keeps `.sdr`.
- **tvOS.** The panel side does not come from the headroom alone. A session serving an HDR master that AVFoundation has not refused publishes the presented format half a second in. A display that takes an HDR master is presenting HDR; one that does not refuses within 54 to 61 ms. `currentEDRHeadroom` has been measured reading 1.00 through exactly that acceptance (AE#459).

#### Scan type

`$sourceVideoScan` is resolved at load from the same evidence the routing reads. So a panel can tell 1080i from 1080p without guessing from the height. `VideoFieldOrder` is the display order: `.topFieldFirst`, `.bottomFieldFirst`, or `.unknown` (the H.264 SPS case below).

- **Sources of evidence:** the probe's field order; the H.264 SPS when the demuxer leaves it open (`.interlaced(.unknown)`); and a sample of decoded frames on seekable VOD. That sample turns a source declared interlaced but with progressive pictures (1080i25 Blu-ray carriage) into `.progressive`.
- AV1, VP9 and VP8 have no field coding and read `.progressive`.
- `.unknown` before load, on the probe-free remote-HLS bypass, and when nothing settles it.
- Kept across audio-switch and background reloads, re-read on a disc title switch, reset on stop.
- Whether a deinterlacer actually runs is `decodedVideoFormat?.deinterlace`.

#### Stereo layout

`$sourceVideoStereoLayout` is the 3D layout the source declares. A host that shows a 3D badge, or draws the two views itself, reads it instead of guessing from the file name.

| Value | The source declares |
| --- | --- |
| `.mono` | 2D (Matroska `StereoMode` mono, an MP4 `st3d` mono) |
| `.multiview` | The second view in a layer of its own (MV-HEVC) |
| `.sideBySide(rightViewFirst:)` | Both views side by side in each frame (Matroska `left_right`, `right_left`) |
| `.overUnder(rightViewFirst:)` | One view over the other in each frame (Matroska `top_bottom`, `bottom_top`) |
| `.frameSequence(rightViewFirst:)` | Both views in one track, one after the other (Matroska `block_lr`, `block_rl`: a 3D Blu-ray MVC remux) |
| `.other` | A checkerboard, row or column interleaving, or stereo with no layout given |

- **Sources of evidence:** the video stream's `AV_PKT_DATA_STEREO3D` side data (Matroska `StereoMode`, an MP4's `st3d` or `vexu`) and its multilayer disposition. A multilayer stream reads `.multiview`, whatever side data comes with it.
- **When the stream declares no layout:** for on-demand H.264 and HEVC video, the engine checks at most 32 KiB of the first key packet delivered by the probe demuxer. It never reads ahead. A frame packing message (SEI) that applies beyond one picture can supply the layout once `hasFirstFrameReadyForDisplay` is true.
- Observe `$sourceVideoStereoLayout` for that one update. It describes the sampled sequence, not later changes or cancellations. It does not change the presentation selected at load.
- `rightViewFirst` is the declared inverted order: the right view comes first (on the left, on top, or first in time).
- A packed frame does not declare whether each view keeps full or half size. The frame size and `sourceVideoPixelAspectRatio` tell.
- It is the declaration, not the presentation. It reads the same under every `stereoPresentation` and on every system, those that play 3D in 2D included.
- nil before load, without video, when the source declares nothing, and on the probe-free remote-HLS bypass.
- A Matroska anaglyph `StereoMode` (FFmpeg reports no layout for it) and a 3D Blu-ray played from its BDMV folder or ISO do not by themselves publish a layout.
- Rebuilding the same title keeps its layout, also when an audio switch comes before the first picture. The one exception is a URL source switched before the engine has read any picture data. It reports nil until the next `load`. A fresh `load` (including a URL reload) or a disc title switch checks the source again. Stop clears the layout.

#### Projection

`$sourceVideoProjection` is the projection the source declares, read at load, one case per projection FFmpeg reports. A host that maps 180° or 360° video onto a sphere itself reads it instead of guessing from the file name. It is the declaration, not the presentation. The engine itself maps nothing onto a sphere.

| Value | The source declares |
| --- | --- |
| `.equirectangular` | The whole sphere, equirectangular (360°) |
| `.halfEquirectangular` | The front half of the sphere, equirectangular (180°): APMP `hequ`, or an equirectangular tile that keeps the middle half of the width and the full height (VR180) |
| `.equirectangularTile(left:top:right:bottom:)` | Another part of the sphere, equirectangular. Each bound is the fraction of the whole sphere's width or height the picture leaves out on that side |
| `.cubemap(padding:)` | The sphere on the six faces of a cube, each face padded by `padding` pixels at its edges |
| `.fisheye` | Apple's fisheye projection |
| `.parametricImmersive` | Apple's parametric immersive projection |
| `.rectilinear` | A flat picture, such as APMP `rect` |
| `.other` | A projection a later FFmpeg reports that this list does not name yet |

- **Sources of evidence:** the video stream's `AV_PKT_DATA_SPHERICAL` side data (an MP4's `sv3d`, APMP's `vexu { proj }`, Matroska `Projection`).
- A VR180 tile may split the left-out half unevenly. Up to 1% of the width either way still reads `.halfEquirectangular`, and so does a top or bottom bound of up to 1% of the height.
- Some VR180 files declare the whole sphere with no tile and read `.equirectangular`. The frame size tells them apart: each view is about square for 180°, 2:1 for 360°.
- The view orientation a source may also declare (yaw, pitch, roll) is not read.
- `.fisheye` and `.parametricImmersive` come without lens parameters, since the side data carries none.
- The two eyes of a 3D source are in `$sourceVideoStereoLayout`.
- The native route passes the declaration on. The fMP4 it serves AVPlayer keeps the source's spherical side data, which movenc writes as `sv3d`, so AVKit may read the projection itself. Not checked on a Vision Pro.
- nil before load, without video, when the source declares none, and on the probe-free remote-HLS bypass.
- Kept across reloads, reset on stop. A disc title reads nil, since a disc's MPEG-TS or PS declares no projection.

#### Dolby Vision base layer

`sourceDVBLCompatID` and `sourceDolbyVisionBaseLayerPresentable` are a read-only source capability snapshot on the main actor, not publishers.

- The optional compatibility ID comes from the DV record; nil means unavailable. An ID of 2 describes an SDR-compatible base (P8.2/P10.2), not HDR10.
- The Boolean is the existing VUI-aware eligibility for `dolbyVisionHandling = .baseLayerOnly`. It is not a promise about the panel or an accepted reload.
- Load/stop reset them to nil/false.
- They are assigned before `sourceVideoFormat` and `sourceDVProfile`, so they are already current inside a `$sourceDVProfile` or `$sourceVideoFormat` callback. This snapshot has no notification of its own.
- The profile alone is not enough: a contradicted P5 record may have a presentable YCbCr base, while an IPT-only source does not.
- Hosts still honour the engine's reload refusals. Neither field changes routing or enables FEL.

`sessionDolbyVisionHandling` is the `dolbyVisionHandling` the session plays under, resolved against the loaded source: `.automatic` or `.baseLayerOnly`, never `.baseLayerOnlyForProfile7` (AE#1157). Read it after `load` returns. It counts a Profile 5 record its RPU corrected to 7, which `sourceDVProfile` does not show. It is current inside a `$sourceDVProfile` callback too.

A source with a Profile 7 or 8 record whose stream carries no RPU reads `.baseLayerOnly` whatever the option says (AE#1310). There is no Dolby Vision to present, and served as Dolby Vision AVPlayer shows no picture. See [formats › A Dolby Vision record with no RPU in the stream](formats.md#a-dolby-vision-record-with-no-rpu-in-the-stream).

#### Stream and decoded format

**`$sourceVideoStreamFormat`** carries the source video stream's `pixelFormat` ("yuv420p10le"), `bitDepth`, `colorPrimaries`, `transfer`, `matrix`, `range` and `profile` ("Main 10"). They use libav's names, as the container and the probe's decoder declared them.

- A field the stream leaves unspecified is nil. The engine never guesses BT.709 on its own, except for the readings listed next.
- Three readings the demuxer writes into the stream count as declared and show up here. An untagged standard-definition stream reports BT.601, a stream that names a standard system but no transfer reports that system's curve ([formats › HDR routing](formats.md#hdr-routing)), and a stream marked by `untaggedVideoColor` reports what that option made it.
- `colorPrimariesLabel`, `transferLabel`, `matrixLabel` and `rangeLabel` give the names a viewer reads ("BT.2020", "PQ (SMPTE ST 2084)", "BT.2020 NCL", "Limited").
- nil before load and without video.
- On the probe-free remote-HLS bypass it describes the DELIVERED stream, read back from AVPlayer's item video track once that resolves. Colour and range come from the format description. `profile`, `bitDepth` and `pixelFormat` come from its avcC / hvcC record (nil where the codec has neither, AV1 and VP9 included). Under a server-side transcode this describes the transcode, not the library's file; that is the point of reading it there.

**`$decodedVideoFormat`** is what the engine's own decoder actually produced.

- `frame` is a `VideoStreamFormat` for the decoded picture: libavcodec's output pixel format, or the libav name of the VideoToolbox buffer on the software host's hardware decoder.
- `pixelBufferFormat` is the CoreVideo buffer it was displayed from (`420v`, `x420`); `pixelBufferLabel` reads "P010 (x420)".
- `deinterlace` is a `VideoDeinterlace?` (AE#983) naming the deinterlace graph the frames pass through: `filter` (`bwdif_videotoolbox`, `bwdecomb_videotoolbox` with `deinterlaceDecomb`, `yadif_videotoolbox`, `bwdif`, `yadif`), `isHardware`, `fieldRate`, `inverseTelecine` (#853: `fieldmatch` and `decimate` run around `filter`, which then only touches frames left combed, and the output is film at 4/5 of the source rate), `inverseTelecineIsHardware` (AE#1108: those two run on the GPU as `fieldmatch_videotoolbox` and `decimate_videotoolbox`; only ever true with `inverseTelecine` and `isHardware`), `outputFramesPerSourceFrame` (frames the deinterlacer emits per frame it takes in: 2 at field rate) and `outputFrameRateFactor` (multiply `sourceVideoFrameRate` by it for the output rate: 2 at field rate, 1 at frame rate, 0.8 under inverse telecine). nil while frames go out as decoded. The graph starts on the first frame flagged interlaced and stays until a seek. A filter error drops the graph and the next interlaced frame builds a new one (a hardware graph that failed is replaced by the software one, except a failed `bwdecomb_videotoolbox`, which hands over to `bwdif_videotoolbox`; a GPU filter that fails to build is passed over for the next, `yadif_videotoolbox` after `bwdif_videotoolbox`). After three errors in a session the frames go out as decoded. At the end of a stream the graph is flushed first, so the last picture is not lost.
- Republished when any of these changes mid-stream.
- **nil on every native route.** AVPlayer decodes there, and its frames never pass through the engine. A panel shows `$sourceVideoStreamFormat` and names AVPlayer as the decoder, instead of inventing a pixel format nobody measured.

#### Display capabilities

A settings screen reads `AetherEngine.displayCapabilities` instead of guessing from the device model.

- **macOS:** the table comes from `AVPlayer.eligibleForHDRPlayback` (there is no per-mode API there) and does not claim Dolby Vision. `LoadOptions.panelPresentsDolbyVision` is for that.
- **tvOS and iOS:** the per-mode table is `AVPlayer.availableHDRModes`, but since 6.82.0 it may only ADD. `supportsHDR10` and `supportsHLG` use eligibility as their minimum, because the table under-reports HLG over HDMI on a panel whose EDID advertises it (AE#459). Dolby Vision still comes from the table alone on those platforms, where it is measured correct in both directions.
- **visionOS:** `supportsHDR` comes from `AVPlayer.eligibleForHDRPlayback`; `supportsHDR10`, `supportsHLG` and `supportsDolbyVision` are all false.
- **It answers at CALL TIME**, so a stored value is a snapshot of one moment. On tvOS a backgrounded process gets an answer for its own state: every term reads false until the app returns.
- A session reads it once, at the load, and every route and rebuild of that session answers to that one table (AE#535).

## Audio tracks

| Symbol | Notes |
| --- | --- |
| `$audioTracks` | `[TrackInfo]`. Leaves out an audio stream whose codec FFmpeg could not identify (`AV_CODEC_ID_NONE`, see [Audio the demuxer cannot name](formats.md#audio-the-demuxer-cannot-name)). Republished when `LoadOptions.confirmAtmos` confirms a track, and when the DTS:X decoder confirms the playing track as DTS:X (`isDTSX`). On `.remoteBypass`, see below. |
| `$activeAudioTrackIndex` | The selected track's id. On `.remoteBypass`, the enabled item track's. |
| `switchesAudioInPlace` | `Bool`, not published. True while the session is a software live session that can switch to another of its audio tracks in place. See [Switching audio tracks](#switching-audio-tracks). |
| `selectAudioTrack(index:)` | Session-preserving reload, or an in-place switch on a software live session. `index` is `TrackInfo.id`. See [Switching audio tracks](#switching-audio-tracks). |
| `audioShaping`, `setAudioShaping(_:)`, `$audioShapingState` | Shape the session's audio before it reaches the output (AE#923). See [Audio shaping](#audio-shaping). |
| `normalizationGainDB`, `setNormalizationGain(_:)`, `normalizationGainReport` | Per-track loudness gain on audio-only sessions, lift included. See [Track loudness on audio-only sessions](#track-loudness-on-audio-only-sessions). |
| `installAudioTap(channels:)`, `removeAudioTap()`, `audioTapHasDeliverySource`, `AetherEngine.audioTapFormat` | Opt-in decoded PCM, mono Float32 48 kHz with source-PTS stamps, off the render path. `channels` is an `AudioTapChannels`: `.downmix` (default) or `.dialogue` (the centre channel alone). See [the audio tap contract](#the-audio-tap-ends-with-its-session). |

**`$audioTracks` on `.remoteBypass`** lists the audio tracks AVPlayer built for the item, normally just the one playing. They are read from their format descriptions:

- `codec` in libavcodec's spelling (`eac3`, `ac3`, `aac`), `channels`, `sampleRate`
- `profile`: AAC's object type; "Dolby Digital Plus + Dolby Atmos" with `isAtmos` when the E-AC-3 dec3 record announces JOC
- `language`, from the track or the selected audible option

The ids are synthetic (from 400000 up), because there is no stream index on that route. Compare them only with `activeAudioTrackIndex`.

### Switching audio tracks

`selectAudioTrack(index:)` is a session-preserving reload. The one exception is the software live route, which switches in place (next paragraph).

**Software live with a ring: no reload (AE#1100).** A live session on the software path that has a packet ring (`dvrWindowSeconds`, or `liveEdgeCushionSeconds`) keeps every audio track of the source in that ring, not only the one playing. A pick opens a decoder for the new track and reseeds the feeder at the playhead, the way a DVR seek to the same spot would. So:

- the source is not opened again, and an origin that replays a session opened twice (HDHomeRun) cannot put the viewer back at the tune-in
- the position and the whole rewind window stay, and a rewind behind the switch plays the new track too
- it also works on a forward-only custom source, which could not switch at all before
- the picture holds through the reseed, like a DVR seek

The extra tracks cost ring space: each one adds its own bitrate (an AC-3 track at 192 to 448 kbit/s next to 8 to 19 Mbit/s of broadcast MPEG-2, so a few percent). A pick made before the session's clock has started waits up to 10 s for it, on either software live route, and then switches in place. A session that still cannot switch in place falls back to the reload and logs why, except on a forward-only custom source, which keeps its track. A software live session without a ring switches in place too (next paragraph). Every other live session reloads, which opens the source again; see [Live: a one-shot live URL](#live-a-one-shot-live-url).

**Software live without a ring: no reload either.** A live session on the software path with neither option reads through the direct read-ahead, whose read loop already receives every audio track of the source and decodes one. It keeps the last 16 s of each track in memory (768 KB for a 384 kbit/s AC-3 track), because it has read about 4 s of audio past the clock, and up to 12 s after a source stall. The playing track is kept as well, so a switch straight back has its sound too. A pick opens a decoder for the new track; at its next pass the loop flushes the queued audio, feeds the new track's kept packets from 0.25 s past the clock, and decodes that track from then on. The picture is not touched. There is no rewind window, so nothing is reseeded. A live source with sound only still reloads.

`switchesAudioInPlace` tells a host whether a pick on the current session switches in place (either way above) rather than reloading, for example so it can call `selectAudioTrack` on a live channel it would otherwise reopen itself.

The rest of this section describes the reload.

- **Native path.** The old item stays mounted while the source reopens. Its last picture is held until the new item's first frame, so the switch shows a still, not black. How and where it is held (still view, PiP, Dolby Vision, software path): [Held pictures across an audio switch](#held-pictures-across-an-audio-switch). Audio is not gapless, and a media-services reset still discards the item.
- **Elsewhere** expect roughly 0.5 to 1 s of black.
- **Rapid picks** are merged, so only one rebuild runs at a time. A pick back to the active track costs nothing, and `stop()` or a new `load` drops what is queued.
- **A pick during a load** waits until that `load` returns, then rebuilds. `audioTracks` is published before the load's display handshake, and a rebuild that replaced the load there lost the HDR route (AE#1061). The host's `load()` now also returns normally instead of throwing `CancellationError`. To skip the extra rebuild, pass the track to `load` as `audioSourceStreamIndex`.
- **Transport.** Like `reloadAtCurrentPosition()`, it comes back in the session's transport state: a paused session stays paused. A `play()` or `pause()` that arrives while the rebuild waits on I/O decides the final state.
- **Seeking survives it.** `canSeek` keeps the source's answer on both paths, so a scrubber stays up after the switch.
- **A seek during the switch is kept.** The switch raises `.loading` before it tears the old session down, so a seek that lands then is stashed like any seek during a load (#178). On VOD the teardown no longer rejects it, and `isSeeking` stays true across it. The rebuild reopens at the seek's target. When the item then plays within 0.5 s of it, that is the landing and the seek reports `.landed` there. Otherwise (paused, an exact seek, the software route, a forward-only source) the stashed seek replays once the rebuild settles, and the replay reports `.landed`. A target within 2 s of the end (`rebuildReopenEndMarginSeconds`) reopens at the old playhead instead, and the replay ends playback like any seek to the end. If the rebuild fails, the seek ends `.rejected(.noActiveSession)`. Only a host seek (`.programmatic`, a remote command or a PiP skip) is kept, and only by a rebuild of the same title. A title switch starts the new title at its head, as before.
- **On live a seek during the switch is still rejected** (`.rejected(.noActiveSession)`). The teardown resets the DVR window and the timeline the target was measured on, so the rebuild rejoins at the live edge. Seek again once the switch is done.
- **A live session stays live.** The rebuild keeps `$isLive` and the DVR window as `load` set them, so `startRecording(to:)` works after a switch. A recording running at the switch ends with `.ended(.sessionEnded)`, as at any session end.

It does nothing in these cases. Every refusal is logged, so a picker that does nothing can be explained:

- when out of range or already active
- on a forward-only custom source (live ingest included), which cannot rebuild its pipeline, unless the software live route switches it in place (above). Otherwise a track change there is a fresh `load` naming the stream.
- on a sequential origin (`$isSequentialOrigin`): a track change there is a fresh `load`, see [`sequentialOrigin`](#sequentialorigin).
- on `.remoteBypass`, where AVPlayer owns the audio selection and the track list is informational. A different language there is a different URL.

### Live: when the source leaves the chosen audio track out

When a live MPEG-TS source restarts its clock and the playing track is absent from what follows, an ad block for example, the session moves to another track, the same language first. The host sees it like this:

- `activeAudioTrackIndex` changes without a call from the host, and names what is playing.
- `audioTracks` can grow by one entry in the same moment, when the sound is on a stream the source added after the open. A track menu built once at load misses it.
- The track the viewer or the host chose is kept. The session goes back to it once it delivers steadily again, and a rebuild of the session opens it.
- A pick of the stand-in makes it the choice, and the session stays there. A forward-only custom source on the native path is the exception: it cannot switch tracks at all, so the pick is ignored and the session goes back. A pick of the track that is still the choice changes nothing.
- A track that only goes silent, with no restart of the clock, is not left for another track the source already had.
- A session that is rebuilt while the chosen track is absent opens on a track the source has then, and that becomes the choice.

This does not apply to live HLS, where the source announces its ads. See [the native path](architecture-native.md#a-played-audio-stream-that-is-absent-after-a-clock-step) and [the software path](architecture-software.md#a-played-audio-stream-that-is-absent-after-a-clock-step).

### Audio shaping

`audioShaping` / `setAudioShaping(_:)` take an `AudioShaping`, which carries:

- a channel cap (`maxChannels`)
- a dialogue lift (`dialogueGainDB`)
- night-mode compression (`compressor`; `AudioShaping.Compressor.night` is the engine's preset). With `ratio: 1` it is a plain gain of `makeupGainDB` into the limiter.
- a loudness target (`loudnessTargetLUFS`, clamped to `AudioShaping.loudnessTargetRange`, -36 to -12 LUFS). It raises a quiet source to that programme loudness, by at most `AudioShaping.maxLoudnessGainDB` (18 dB), and never lowers one (AE#1036).
- an LFE level for a fold that drops the LFE (`lfeMixDB`, clamped to `AudioShaping.lfeMixRange`, -20 to +10 dB; nil drops it). It only acts together with a `maxChannels` cap that folds the LFE away, so `AudioShaping(maxChannels: 2, lfeMixDB: 0)` is the stereo downmix for a 2.1 system. On its own it is not active shaping (AE#1044).
- binaural rendering for headphones (`binaural`). A source above two channels is rendered to two-channel stereo through Apple's `AUSpatialMixer` instead of being folded, each channel placed as a virtual speaker. Mono and stereo sources stay as they are, and a `maxChannels` of 1 wins. Set on its own, without any other shaping field, it keeps `objectAudioRendering`, and the rendered TrueHD Atmos or DTS:X bed, heights included, is what goes binaural. See [Binaural for headphones](formats.md#binaural-for-headphones).

Values are clamped, and read back clamped. The default shapes nothing and leaves every route as it was.

- **Active shaping needs PCM.** While it is on, a stream-copied track is decoded and bridged. Turning it off goes back to stream copy.
- **Atmos keeps its heights** when the shaping has no `maxChannels` cap and no `binaural`: TrueHD Atmos, DTS:X and E-AC-3 JOC are rendered into the `objectAudioRendering` bed and shaped there (E-AC-3 JOC through the system decoder, on a PCM route; on iOS and macOS the first such load registers the Atmos decoder, up to 1 s once per process, mostly overlapping the load). With a cap the stream's channel presentation is shaped instead; `binaural` on its own keeps the object render ([formats.md › Audio shaping](formats.md#audio-shaping)).
- **Every change is the session-preserving reload** (`reloadAtCurrentPosition`), because it changes which pipeline the session runs. Changes that arrive during that rebuild are folded into it, as with `setAudioDelay(_:)`. The exception is a change between two inactive values (an `lfeMixDB` without a cap): it is stored, and nothing is rebuilt.
- **`$audioShapingState`** publishes an `AudioShapingState`: `.off` (nothing asked, or the rebuild that carries a new value is still on the way), `.applied`, or `.unavailable` (AVPlayer owns the audio on `.remoteBypass` and the native audio-only host, or the session plays no audio).

See [Audio shaping](formats.md#audio-shaping) for what each setting does to the signal.

### Track loudness on audio-only sessions

`LoadOptions.normalizationGainDB` applies a fixed gain in dB to an `audioOnly` session: the track's ReplayGain, or a server's measured normalization gain (Jellyfin's `NormalizationGain`). nil (the default) applies none. Video sessions ignore it.

- **It can lift.** `volume` stops at 1.0, so a quiet track could only be turned down before. This gain runs inside the engine with a -1 dBFS lookahead limiter behind it (`NormalizationGainReport.ceilingDBFS`), so a lift cannot clip.
- **The track stays on its host.** On the AVPlayer audio host the gain runs in an `MTAudioProcessingTap` on the item. On the FFmpeg audio host it runs in the decoder, ahead of `audioShaping`.
- **A rendered Atmos bed takes it too** (AE#781). When `objectAudioRendering` renders a TrueHD Atmos or DTS:X track on the FFmpeg host, the gain runs on the bed before it is packed or encoded, across every channel at once, and the report says `stage == .decoder`. An E-AC-3 JOC track loaded with a gain keeps the PCM decode instead of its Atmos route, as it does under shaping, because no E-AC-3 Atmos route applies the gain. A gain set only after such a track took its Atmos route is not applied: the report then says `stage == .none` with `appliedDB` 0, and its `note` gives the reason.
- **Clamped** to `NormalizationGainReport.gainRange`, -30 to +18 dB.
- **The limiter delays the audio by 5 ms.** A track starts 5 ms later than without the gain, and the FFmpeg host pushes the held tail out at the end.
- **`setNormalizationGain(_:)`** changes it on the running track. The gain ramps to the new value over one audio buffer, no rebuild. nil turns it off; a tap already on the item stays at 0 dB until the track ends.
- **`normalizationGainReport`** returns a `NormalizationGainReport`: the gain asked for and applied, the host, the stage (`.tap`, `.decoder`, `.volume`, `.none`), the limiter's largest reduction in dB (`limiterMaxReductionDB`) and the share of played audio it was reducing (`limitingShare`, 0 to 1). Between tracks it holds the last session's figures, captured at teardown, which also writes them to the log. Read it before loading the next track to log the finished one.
- **Where less is applied.** If AVPlayer gives the tap no audio track to bind to, `volume` carries the cut part of the gain and a lift is dropped (`stage == .volume`, `appliedDB` below `requestedDB`, `note` says why).

## Subtitles

| Symbol | Notes |
| --- | --- |
| `$subtitleTracks` | `[TrackInfo]`: embedded text, embedded bitmap, external files and a live channel's HLS renditions in one list. |
| `selectSubtitleTrack(index:)`, `clearSubtitle()` | Drives the host-overlay path, or AVPlayer's media selection on `.remoteBypass`. `clearSubtitle()` keeps `nativeSubtitleTracks` listed and the native renditions' cues stored; only `load` / `stop` reset them. |
| `$subtitleCues` | `[SubtitleCue]`: `.text`, `.richText([SubtitleTextRun])`, or `.image(SubtitleImage)`, with an optional `SubtitleTextPlacement`. Cues carry raw source PTS. See [Cue retention](#cue-retention). |
| `$isSubtitleActive`, `$isLoadingSubtitles` | State for a subtitle toggle: active is the selection, loading is a sidecar or side-demuxer pass in flight. |
| `$activeSubtitleTrackIndex` | The selected id, including one resolved by `preferredSubtitleLanguages`. |
| `$sidecarASSHeader` | The ASS header for the active primary sidecar, for hosts rendering authored styling. |
| `addExternalSubtitleTrack(_:)`, `removeExternalSubtitleTrack(id:)` | Register or unregister an `ExternalSubtitleTrack` at runtime. Returns the `TrackInfo` it is listed as. Tracks added after load are overlay-only; to have them join the native renditions, declare them in `LoadOptions.externalSubtitles`. |
| `externalSubtitleTrackIDs(for:)` | The ids of the registered external tracks that read this URL, in registration order. Several when one container is registered once per `sourceStreamIndex`. Empty when the file is unknown and after `stop()`. A new source knows only the tracks its own load declares. |
| `selectSidecarSubtitle(url:httpHeaders:)` | One-shot sidecar decode without listing a track. Prefer `addExternalSubtitleTrack` + `selectSubtitleTrack`, which keeps the track listed and `activeSubtitleTrackIndex` set. nil headers inherit `LoadOptions.httpHeaders` for a same-origin URL only (see [External subtitle request headers](#external-subtitle-request-headers)). |
| `maximumSubtitleOffsetSeconds` | The largest subtitle offset, of either sign, the host applies to its overlay against `clock.sourceTime`. Setting it sets both of the next two; reading it gives the larger. Default 60. See [Cue retention](#cue-retention). |
| `maximumSubtitleDelaySeconds`, `maximumSubtitleAdvanceSeconds` | The same reach per direction (AE#1031): the largest LATER offset (cues shown after their time) and the largest EARLIER one. Default 60 each. See [Cue retention](#cue-retention). |
| `setSoftwareSubtitleDelay(_:)`, `softwareSubtitleDelaySeconds` | Media-time offset for both channels composited into software PiP frames: positive delays cues, negative advances them. Default 0. See the note below. |
| `SubtitleCaptionStyle`, `SubtitleCaptionStyle.current()`, `SubtitleCaptionStyle.observeChanges(_:)`, `SubtitleCaptionStyle.standard` | The user's system caption style. See [System caption style](#system-caption-style). |
| `teletextPage`, `setTeletextPage(_:)` | The DVB teletext caption page, at load and while the channel plays. |
| `a53ClosedCaptionTrackID`, `cea708ClosedCaptionTrackIDBase` | The `TrackInfo.id`s of closed captions embedded in the video, which have no stream of their own. The main caption track is `a53ClosedCaptionTrackID` (codec `eia_608`). Under `LoadOptions.embeddedClosedCaptionPreference = .both`, and for a second or later service, a CEA-708 service has the id `cea708ClosedCaptionTrackIDBase` plus its service number (codec `eia_708`). A track appears in `subtitleTracks` when its first caption text arrives, not at load. |

**`setSoftwareSubtitleDelay(_:)`.** Non-finite values are ignored, and the value survives later loads on the same engine. It takes effect on the next composited frame, without a seek, reopen or A/V clock change. A host overlay applies the same value as `clock.sourceTime - delay`. AVPlayer-owned native renditions, native PiP and AirPlay are not shifted; a host offering a timing control should tell the viewer so.

### Cue retention

`$subtitleCues` holds the active track's cues from 300 s behind the playhead to the decode lead ahead.

Sorted by start time; cues that start together keep the source's order, on every route (CEA-608 and sidecar files included).

- Bitmap cues (PGS/DVB/DVD) are kept as decoded RGBA. Those that ended further back than `maximumSubtitleDelaySeconds` (at least 15 s) are also dropped, oldest first, once their images exceed 64 MiB (AE#879). Once the host has set any of the three reach properties, all of them are dropped at once (AE#929).
- Before those, cues that start beyond the decode lead, and that the drain has not reached yet, are dropped, furthest first. After a backward seek these are the old position's cues. The drain decodes them again on its way there (AE#929).
- A seek back re-decodes what was dropped.

**The offset reach** (default 60 each way) sets how much bitmap cue history the engine keeps, and whether embedded subtitles cost a second read of a remote source. The two directions cost different things, so they can be set separately (AE#1031):

- `maximumSubtitleDelaySeconds`, for LATER offsets: the history behind the playhead that the 64 MiB budget never evicts. It reads nothing twice, because a later offset only needs cues the main reader has already passed.
- `maximumSubtitleAdvanceSeconds`, for EARLIER offsets: how far ahead the drain decodes (at most 60 s), and whether the forward prefetch below runs.
- `maximumSubtitleOffsetSeconds` sets both. Each edge stays at least 15 s. A positive `softwareSubtitleDelaySeconds` is always covered by the history, a negative one by the lead.
- A host whose control shifts subtitles only later, or much further later than earlier, sets `maximumSubtitleAdvanceSeconds = 0` and puts its later range in `maximumSubtitleDelaySeconds`.
- Setting it also drops every bitmap cue that ended behind that history at once, instead of keeping them up to the 64 MiB budget. Past that point a cue serves no offset, and a seek back re-decodes its own window anyway.
- A host without a subtitle offset control should set 0. On a dense PGS track that keeps 15 s of decoded images on each side, instead of a protected 120 s plus 64 MiB of history (AE#929).
- The text drain lead is unaffected. Negative and non-finite values are ignored. A change takes effect on the next drain tick.

**An advance of 0 also turns off the forward subtitle prefetch (AE#1015).**

- **Why.** That reader exists only to have cues ready for an advance offset. On a remote MKV or MP4 it downloads the video a second time.
- **Text tracks.** With an advance of 0, embedded text subtitles come from the main reader alone, which covers a zero or positive offset.
- **Bitmap tracks** (PGS, DVB, DVD) keep the reader for seek landings only (AE#1022). After each seek, and at the start, it reads from 15 s before the landing to 2 s past it, then waits for the next seek. That is how the line a seek lands inside is found: the main reader repositions on a video keyframe and never reads a set that began before it. Cost per seek: the window itself, plus up to one 32 MiB range the origin delivers in full.
- **Exceptions.** The prefetch still runs while `softwareSubtitleDelaySeconds` is negative or the OCR worker is armed (PiP, AirPlay, external display on a bitmap track). It starts or stops at once when either changes.

What each setting reads over HTTP, measured: [measurements.md › Subtitle offset reach and prefetch cost](measurements.md#subtitle-offset-reach-and-prefetch-cost).

### Native renditions (PiP, AirPlay, external display)

| Symbol | Notes |
| --- | --- |
| `$nativeSubtitleTracks`, `setNativeSubtitleSelected(track:markerOnly:)` | The WebVTT renditions declared by `prepareNativeSubtitles`, for PiP / AirPlay / external display. nil deselects. `markerOnly: true` ticks the track in AVKit's menu but serves it empty, for a host that draws the track itself ([formats](formats.md#showing-the-hosts-pick-in-avkits-menu-markeronly)). |
| `$nativeSubtitleSelectionState` | Where the last native select stands, as a `NativeSubtitleSelectionState`: `idle`, `preparing(ordinal:)`, `selected(ordinal:)` or `refused(ordinal:)`. For a host that follows AVKit's subtitle menu: treat an empty legible selection as Off only while `emptySelectionMeansOff` is true ([formats](formats.md#following-avkits-menu-the-selection-state)). |
| `$nativeSubtitleDefaultOrdinal` | The rendition marked `DEFAULT=YES`, resolved from `nativeSubtitlePreferredLanguages`. A programmatic legible selection only renders if it is the default, so select **this** ordinal. |
| `$nativeSubtitleRenditionAvailable` | At least one cue exists for the native track. Gate the AVMediaSelection picker on it. |
| `$nativeSubtitleRenditionsServed` | Whether the served playlist is the master. Only a reload signal and a diagnostic: whether a legible rendition reaches a wired external display is up to AVKit and cannot be observed from here. |
| `setNativeSubtitleRendering(_:)` | Hand subtitle drawing to AVKit while the video leaves the host's view hierarchy, and take it back on return. See below. |

`setNativeSubtitleRendering(_:)` is used for PiP, AirPlay and a wired external display.

- It is a standing request: it holds until called with `false` or until the session ends, and survives the engine's own AirPlay reload.
- The engine makes the same request by itself for a wireless AirPlay receiver (AE#955) and for the open window of a `PictureInPictureSession` (AE#1485). A host using that class does not have to call this for PiP. A host with its own PiP controller does.
- Both need `LoadOptions.prepareNativeSubtitles`, without which there is no rendition. A rendition you selected yourself with `setNativeSubtitleSelected(track:)` stays as it is.
- The requests of the host, the receiver and the window stand next to each other. The rendition stays selected until the last one is withdrawn. So `false` after PiP does not take the subtitles off a receiver that still shows the picture.
- A bitmap track (PGS / DVB / DVD) gets an OCR-fed rendition, selected once the recognized cues cover AVKit's fetch window ([formats](formats.md#native-subtitle-renditions-webvtt-for-pip-airplay-and-external-display)).
- No-op for a track added after load, which has no rendition until the next reload.

### System caption style

`SubtitleCaptionStyle` is the user's system caption style: font, size, text, background and window colour and opacity, and edge style. The software host reads it itself, because it has no AVKit legible output that would apply it.

- The engine applies it to the text cues it composites into software PiP frames, and re-renders on a change.
- A host drawing its own overlay calls `current()` and `observeChanges(_:)` (hold the returned `Observation`) to match.
- A field is non-nil only where the user's value differs from the system default. (The system's `UseValue` flag does not mean a change.)
- Each field carries a `Precedence`. `overridesCue` ranks user, then cue, then engine default. `yieldsToCue` ranks cue, then user, then default. For a field whose `Choice` is non-nil, a host drawing its own overlay calls `Choice.resolved(cue:)`. It returns the user's value or the cue's, as the field's `Precedence` says.
- `standard` (nothing customised) keeps the cue's own styling and the default look.
- `observeChanges(_:)` calls its handler on an arbitrary thread, and not again once the `Observation` is released.
- Bitmap cues are never restyled.

### Secondary subtitles

An independent second track, for bilingual viewing or language learning.

| Symbol | Notes |
| --- | --- |
| `selectSecondarySubtitleTrack(index:)`, `selectSecondarySidecarSubtitle(url:httpHeaders:)`, `clearSecondarySubtitle()`, `$secondarySubtitleCues`, `$isSecondarySubtitleActive`, `$isLoadingSecondarySubtitles` | The second track's controls and state. |
| `canSelectSecondarySubtitleTrack(index:)` | Whether this track can be the second one in the running session. False for closed captions (`TrackInfo.isClosedCaption`), for tracks AVPlayer or a live playlist renders, for embedded tracks of an audio-only session, for a codec without a decoder, and for ids that are not listed. It does not leave out the track that is already the primary one. |
| `$activeSecondarySubtitleTrackIndex` | Read-only selected `TrackInfo.id` for embedded and registered external secondary tracks. nil means off **or** a one-shot URL selection; use `isSecondarySubtitleActive` to tell them apart. |
| `$secondarySidecarASSHeader` | Independent ASS header for the active secondary sidecar when `preserveASSMarkup` is enabled. Pair it with `secondarySubtitleCues`, never with the primary header: script resolution and styles can differ. |

Selection:

- Selecting a registered external ID keeps the old secondary cues, ASS header, identity and bitmap drainer active while the new track decodes. Only a successful preparation that is still current replaces them. A failure keeps the old selection and ends loading.
- A bitmap decoder must be created before the replacement.
- The older one-shot URL API keeps its behaviour: it replaces the old track as soon as it starts.
- Reloads save the pending selection, so an audio switch or repeated rebuild does not quietly bring back the old pick.
- Primary and secondary may select the same track.

`$activeSecondarySubtitleTrackIndex`:

- A registered external selection publishes its ID when the decoded replacement commits, together with its cues. While it decodes, and after a failed decode, the previous ID stays with the previous cues. Prepared selections also publish only at commit.
- Clearing, stop/load and the restore after a rebuild update the same identity. Re-selecting the same ID does not emit a duplicate.
- As with other `@Published` fields, a synchronous subscriber uses the delivered value instead of re-reading during willSet.

`$secondarySidecarASSHeader` is nil by default, for a committed non-ASS selection, and after clearing or stopping. A registered secondary replacement keeps the old header while preparing; session-preserving reloads decode it again with the restored track.

#### Secondary subtitles across audio rebuilds

An active registered secondary subtitle survives an audio-track rebuild through its original registry id, including `ExternalSubtitleTrack.httpHeaders` and `sourceStreamIndex`.

- A one-shot secondary sidecar is still restored through its URL.
- Switching to an embedded secondary track clears the previous sidecar URL.
- Internal teardown clears the active secondary identity while the rebuild's saved selection can restore it. A decode result from an older load cannot republish cues or loading state in the new one.
- This adds no bitmap/ASS capabilities, and does not forbid selecting the same track in both channels.

### External subtitle request headers

When an external subtitle has no explicit `httpHeaders`, it inherits the media headers only if its URL has the same HTTP scheme, host and effective port as the media URL.

- An omitted default port counts as equal to an explicit default port.
- A scheme change, HTTP to HTTPS included, makes a different origin for this first sidecar request.
- Unknown media origins and local files inherit nothing.
- This applies to primary and secondary overlays, native subtitle cue-store fills and remote-HLS sidecar renditions.
- For a subtitle server requiring authentication at another origin, set `ExternalSubtitleTrack.httpHeaders` or the sidecar call's `httpHeaders` explicitly. An explicit empty dictionary disables inheritance.
- Redirects still follow the existing redirect-header policy, and certificate trust still uses `EngineTLS.serverTrustEvaluator` independently.

### Prepared external subtitle selection

Use this to decode a downloaded subtitle file first and commit it only if it worked, without disturbing the current selection.

- `prepareExternalSubtitle(_:policy:)` decodes a downloaded regular SRT, WebVTT, ASS or SSA file without changing the active tracks, preferences or cue lists.
- `prepareExternalSubtitle(id:policy:)` prepares an existing registry entry without creating another ID.
- Preparation requires a playing, paused or seeking session, and returns a MainActor-owned `PreparedExternalSubtitle`. Success means it did not throw: a file with no cues throws `.empty`, so a returned handle always has a `cueCount` above zero. `cueCount` is for display, such as a "1,204 lines" label.
- The existing `preserveASSMarkup` option governs ASS output.
- `commitExternalSubtitle(_:secondary:)` consumes the handle once and publishes the already-decoded cues synchronously. It does not reopen or decode the file. It returns the `TrackInfo` the track is listed under (discardable). When it rejects the handle, it throws `ExternalSubtitlePreparationError` (`.stale`, `.cancelled`).
- `discard()` releases an unused candidate.
- `ExternalSubtitlePreparationError` distinguishes `unsupportedFormat`, `empty`, `resourceLimit`, `decodeFailed`, `cancelled` and `stale`. A failed preparation or rejected commit keeps the prior selection.

**Limits.** `ExternalSubtitlePreparationPolicy` bounds:

| Field | Default |
| --- | --- |
| `maximumFileBytes` | 4 MiB |
| `maximumCueCount` | 50,000 |
| `maximumCueBytes` | 8,192 UTF-8 bytes |
| `maximumTextBytes` | 8 MiB |

Hosts can supply other positive limits. Ordinary subtitle selection behaves as before. A track registered by a successful prepared commit remembers its policy for later selections.

**Files.**

- Preparation runs the file metadata checks and the decoding on the existing blocking worker, not on the MainActor.
- Downloading a remote file is still the host's job.
- The local filename must have a supported extension; `formatHint` does not open the API to arbitrary containers.
- Do not change the file while it is being prepared.
- Non-regular files, symbolic links, unsupported codecs and multistream containers are outside this API.

**Invalidation.** A prepared candidate belongs to one engine, one load/stop generation and one shared subtitle-selection intent.

- These invalidate older candidates: a selection or clear on **either** channel, registry removal, a successful commit, stop, or a new load.
- So two candidates prepared separately are not an atomic primary/secondary pair: committing one invalidates the other. That keeps a late picker result from replacing a newer user choice.
- The same registered subtitle stays selectable on both channels; the engine adds no host-specific exclusivity policy.

## Live and DVR

| Symbol | Notes |
| --- | --- |
| `$isLive` | Mirrors `LoadOptions.isLive` for the session, across its rebuilds too (an audio-track switch). |
| `$isSequentialOrigin` | True while a VOD session is served as a sequential origin, declared or found by the reader. Set during `load()` and kept across its rebuilds (an audio-track switch), cleared on stop. See [`sequentialOrigin`](#sequentialorigin). |
| `seekToLiveEdge(offsetSeconds:)` | `async`. Lands `offsetSeconds` behind the usable edge (default 0; negative or non-finite read as 0), clamped to retained media. The safety margin is the host's call. On a live-only session it moves the native item to its own seekable end minus the offset. |
| `currentItemLiveEdgeTime` | The native item's usable live edge on the display axis. nil before the item has a range, and on the software route. See the note below. |
| `liveTargetDurationSeconds` | The TARGETDURATION the engine's own live playlist is serving. nil on remote HLS live, on the software path and before the first playlist build. |
| `setNativeLiveDVRLimits(_:availableCapacityBytes:)` | Renews the native loopback session's DVR allowance without a reload or a second source. See [DVR limits](#dvr-limits). |
| `nativeLiveDVRMandatoryBytes` | The finite pinned playback payload that may exceed that allowance. Excludes init and subtitle data, muxer staging, AVPlayer's buffers, filesystem overhead and recordings. |
| `setSoftwareLiveDVRLimits(_:availableCapacityBytes:)`, `softwareLiveDVRBytes` | The same lease for the software live spool, which needs `LoadOptions.softwareDVRRetention`. `softwareLiveDVRBytes` is the retained packet payload. See [DVR limits](#dvr-limits). |
| `liveSourceReset` | The [retune contract](#live-the-retune-request). |
| `liveReopenURL` | `(@Sendable (URL) -> URL?)?`. The URL to open when the engine opens a live URL source again inside one session. See [Live: a one-shot live URL](#live-a-one-shot-live-url). |
| `liveSourceReplayExhausted` | Verified replay exhausted one bounded recovery round. Cached DVR stays readable; retry via `retryLiveSourceRecovery()` under the host's backoff without losing packet history. See [exhausted verified replay](#live-exhausted-verified-replay). |
| `liveResumeClamped`, `LiveResumeClamp` | Reports a forward move after a pause, stall or outage. See [a resume that had to move](#live-a-resume-that-had-to-move). |
| `liveScrubThumbnail(atSessionSeconds:maxWidth:)` | Still on the live session axis, decoded from what the session already holds. A native session reads its DVR segment cache; a software session reads its DVR packet ring (#544). So a tuner channel the box decodes in software has a scrub preview too. |
| `$playlistShiftSeconds` | Seconds the producer subtracted from source PTS. Published values already add it back; it is exposed for hosts pairing their own samples against AVPlayer's raw clock. |
| `HLSLiveIngestReader(playlistURL:)`, `HLSLiveIngestReader(playlistURL:httpHeaders:diagnosticContext:)` | The ready-made `IOReader` for ingesting an upstream HLS playlist directly (MPEG-TS or fMP4 segments), with AES-128 clear-key and SSAI handling. See below. |

**`currentItemLiveEdgeTime`.** While AVPlayer's copy of the range lags behind the retained history, only resident media that has already played and is contiguous counts, never prefetched media.

**Timestamp resets.** When the origin resets its timestamps on the native loopback path, `currentTime`, the seekable range, item placement and seek targets keep the session's initial timeline shift, so the displayed time stays continuous. `clock.sourceTime` stays the presented frame's source PTS for cue matching. So the two differ after a reset, on purpose.

**`HLSLiveIngestReader`.** Allocates one ephemeral `URLSession` per tune (64 connections per host, private in-memory cookie store), shared by its companion audio reader and live reopen. Unsupported shapes surface a typed `HLSIngestError`.

- **Headers.** They go with the playlist, every segment and every AES key, because a tokenized IPTV origin checks them per request.
- **Credentials.** Credential headers (the set listed under [Warming a source before it is loaded](#warming-a-source-before-it-is-loaded)) go only to the playlist's own origin, never downgraded from https to http. A URI the playlist points at another host gets the non-credential headers without them, the same rule a redirect follows.
- **Cookies.** When a caller passes a `Cookie` header, the tune's stored `Set-Cookie` values merge with it instead of being suppressed. Another host gets the stored cookies scoped to it: the ones it set itself (a CDN session cookie such as Akamai `hdntl`) and any a server set for a shared parent domain. Another port or plain http on the playlist's host gets no stored cookies, since cookies are not scoped by port.
- **Lifetime.** `cancel()` is `close()`, because the underlying FIFO is one-shot. A failed `load()`, `stop()` or `releaseVideoPipelineForBackground()` closes the reader and invalidates its tune transport; supply a fresh instance to retune.

The reader names its own demuxer (`resolveSegmentFormatHint()`: `"mpegts"`, `"aac"`, `"ac3"` or `"eac3"` for packed audio, or `"mp4"` for an `EXT-X-MAP` playlist), and that answer wins over the `formatHint` passed with it. So `.custom(reader, formatHint: "mpegts")` plays an fMP4 channel too. Details in [formats.md › fMP4 segments](formats.md#fmp4-segments-ext-x-map).

### Catching up after a stall

By default a live-only session on the native loopback skips ahead after a stall (AE#1304). The target is the end of the newest complete segment minus the playlist's `HOLD-BACK`. That is three target durations or the validated `liveEdgeCushionSeconds`, whichever is greater, and deeper still for a raw source that delivers in bursts ([formats.md › Raw live MPEG-TS and the live join](formats.md#raw-live-mpeg-ts-and-the-live-join)).

It only moves for a real backlog. A target less than one target duration ahead is the normal distance of a viewer at the edge, so the playhead stays where it is. And it only answers a stall that began at the newest media, where the source ran dry. A viewer further back (a recording watched from its start with `liveJoinsAtPlaylistStart`, for example) keeps their place.

- After buffering, the engine lets playback advance for half a second while the producer processes a burst. As soon as the item's seekable range allows a move of more than one target duration, it seeks forward a single time, at most to the end of that range. The opportunity ends after one target duration of playback, or after up to four when the backlog is already in the segment cache but AVPlayer's view of the edge has not caught up yet.
- When a source outage drains a closed playlist, the replacement item joins at the live edge minus `HOLD-BACK` once fresh media is past the held position, or stays at the held position so it never replays media. A backlog that lands just after that swap still gets one catch-up once the new item plays.

A DVR session keeps its place. Set `LoadOptions.rejoinsLiveEdgeAfterStall = false` if your app manages rewind itself or needs every frame. The software route catches up after a source pause on its own and does not read this option ([architecture-software.md › Live audio look-ahead and edge rebuffer](architecture-software.md#live-audio-look-ahead-and-edge-rebuffer)). `liveRebufferResumeSeconds` controls when playback can resume. `clampsLiveResumeToWindow` applies to a viewer pressing Play after a pause.

### DVR limits

`setNativeLiveDVRLimits(_:availableCapacityBytes:)` takes a `LiveDVRLimits` (`windowSeconds`, `maximumBytes`, `minimumFreeBytes`, `capacityValidUntil` on the `systemUptime` clock) plus the caller's capacity sample.

- Cache eviction, playlist sizing and producer admission share it.
- A missing, invalid or expired sample withdraws the optional history (`seekableLiveRange` goes nil), and a timer frees the space even while playback is paused. Renewing needs a fresh sample and deadline.
- The engine's own per-volume budget still applies on top.
- Returns false on a software, remote or unready session.

`setSoftwareLiveDVRLimits(_:availableCapacityBytes:)` is the same lease for the software live spool.

- Expiry withdraws the seekable history and prunes at the next append. So while no packets arrive, the disk space is not freed at once.
- A feeder whose cursor was evicted re-anchors through its normal seek before pumping again. A newer seek, pause, stop or source change wins over that recovery.

### Where a live start's seconds go

On the loopback live path (a raw stream, or an HLS source the engine ingests itself), the join does not cost probe or decode work. It costs one response the engine holds back on purpose.

**What the host must do:** read `startupProgress` before treating a slow live start as a decode problem. Key the "playing" chrome on `$playbackPhase`. Choose the join trade with `liveJoinProfile` and `liveJoinStartsImmediately`; both default to the fast side.

**The holdback.** The engine serves AVPlayer a playlist of its own. AVPlayer starts a live session at the edge minus a holdback of `3 x TARGETDURATION`, the RFC 8216bis minimum that the served playlist advertises. So the engine holds the first `/media.m3u8` until the window carries that much content behind the edge. Serving earlier puts AVPlayer's opening seek inside its own stall-danger zone, where it restarts in a loop instead of playing (#189).

- An origin that hands over a backlog fills it at I/O speed.
- A strict-realtime origin fills it in wall-clock time.
- The native bypass has no such gate, so a host measuring both sees the wait only on the paths that ingest.

**How to see it.** Read these before treating a slow live start as a decode problem:

- `startupProgress` stops at `sessionConstructed` for the whole wait. The checkpoint at the slow moment tells this apart from the demux probe (`streamsProbed`) and the display handshake (`routed`).
- The first serve logs how long it held, the window it served, and the holdback it was measured against, whether it waited or not.

The measurements behind the rules below are in [measurements.md › Live join](measurements.md#live-join-sealing-over-the-upstream-segment).

#### `liveJoinProfile` and `.fastZap`

`LoadOptions.liveJoinProfile` is the lever, and `.fastZap` is its default. It shrinks `TARGETDURATION` to the source's keyframe interval, and the holdback shrinks with it. So the gain depends on the source's GOP, not on the flag: `TARGETDURATION` can never fall below `ceil(max EXTINF)`, so a long-GOP source keeps most of its wait under either profile.

Where the engine cuts the segments itself, each segment is a whole GOP, and the value is fixed ("sealed") from the first few. So it leaves headroom for a GOP 1.5 x the longest seen (AE#670). The headroom is the smallest value under which that longer GOP still lists (RFC 8216 rounds EXTINF to the nearest integer) and finishes inside AVPlayer's `1.5 x TARGETDURATION` patience with 0.5 s to spare.

- 1 s GOPs serve TARGETDURATION 2 and a 6 s holdback.
- So does a 59.94 fps stream whose scene-cut keyframes merge GOPs into 80 to 89-frame segments (up to 1.666 s seal 2).

#### A raw stream that opens with a backlog

**A `.fastZap` join of a raw stream waits for the source's connect backlog to land, then starts near the live point.** Many IPTV panels answer a connect with the last stretch of the channel at link speed, then send in real time. A first window served while that lands holds two segments. AVPlayer then starts at its head, the rest of the backlog lands ahead of it, and nothing catches up: the session plays the backlog minus the holdback behind the live point, off the edge.

- **The wait.** The first serve waits while the source is read faster than 1.5 x real time, for at most 1.5 s past the moment it could have gone out. A source that sends in real time reads about 1x by its second segment and is served at once. So is a backlog that lands too slowly to move the start within that time (a slow link): it starts as it did before, once the source has been read for a full second. Until then the connection is still speeding up, and its read speed says too little.
- **The placement.** The engine reads it from the first playlist the server delivers to the item, the one AVPlayer places it against. When the segments after that playlist's first segment hold at least a holdback, it leaves the join to AVPlayer, which starts a holdback behind the newest segment: where `seekToLiveEdge()` lands. Otherwise it seeks to the playlist's first segment, as before, unless the item is already ready to play by then: it has started at that segment itself, and the seek is not made. A host seek made before that playlist arrives takes the place of the mount seek.
- **How near.** Measured on a fast link with 2 s segments: an 18 s or 30 s backlog read 2.2 s behind the live point at its first 1 Hz reading, at the edge, and stayed at the edge. That is one segment further back than it could be: the wait can end before the segment holding the end of the burst is cut, and an 8 s backlog, seeked to its head, read 0.2 s. A backlog the wait ended before it had landed (at the 1.5 s bound, or at a quiet moment between two chunks) starts from what had landed: nearer than before, not at the live point.
- **The backlog stays in the window,** so a DVR session can rewind into it.
- **What it costs.** On a source with a backlog, the first picture comes later by the time the backlog takes to land, plus the 0.25 s it takes to see the read rate calm. A backlog that lands too slowly to move the start waits until that full second is up, usually less than half a second and never past the 1.5 s, for nothing. So does one that slows during the wait, for up to 1.5 s. And a session that starts near the live point has less received media ahead of it to play through a source freeze: the same runway a host's Jump to Live (`seekToLiveEdge()`) leaves today.
- **Not covered.** Rejoins (which already leave the placement to AVPlayer), a load with a start position (its seek stays), `.standard`, an ingested HLS source and a session with `liveEdgeCushionSeconds` join as before.

- **A source that bursts after its backlog.** The same wait also runs for a join that has to tell whether the source still flows once its backlog has landed, including `.standard` and a session with `liveEdgeCushionSeconds`. That covers a raw stream from an origin the engine has not seen yet, or one remembered as bursting. A source that has stopped is served a deeper HOLD-BACK so its next burst does not find AVPlayer dry ([formats.md › Raw MPEG-TS that arrives in bursts](formats.md#raw-live-mpeg-ts-and-the-live-join)). Only the wait runs then. The placement above stays as it was for those joins.

Nothing for the host to do. Mechanism: [architecture-native.md › Joining after a connect backlog](architecture-native.md#joining-after-a-connect-backlog). Measured: [measurements.md › Live join: a connect backlog on a raw stream](measurements.md#live-join-a-connect-backlog-on-a-raw-stream).

#### An ingested HLS upstream: sealing over the whole upstream segment

**An ingested HLS upstream seals over the segment it is delivered in, as far as its join pays for it, under either profile** (AE#684).

The engine re-cuts an upstream segment (at its GOPs under `.fastZap`, at about 4 s under `.standard`). But the window still changes only once per UPSTREAM segment. So the seal asks for the longest segment the upstream has served, whole. The upstream's advertised target duration is not read.

The seal is bounded three ways:

1. **By the join, which is not made deeper for it on an upstream with uniform segment lengths.** A seal means a holdback of `3 x` itself, and the join there is three upstream segments. Their last GOP stays open until the next delivery. So three 6 s segments are 18 s joined and 16 s cut, and the seal is 5 (the largest value whose holdback that window holds), not 6. Three 10 s segments cut 28 s and seal 9.
2. **By a ceiling.** Segments longer than 10 s (`LiveEdgePolicy.upstreamSegmentSealCeilingSeconds`) are not asked for whole: a 20 s one seals 14, because the live-only window is 60 s.
3. **Never below the seal the re-cut segments give on their own.** Where that already covers the segment, nothing changes: 2 s segments keep 2 and a 6 s holdback, and `.standard` keeps its 6 on anything up to 6 s.

**Alternating segment lengths.** The one change to the join: on an upstream whose segment lengths alternate, the join depth is evened out over the PHASES. A tune never loads more than the deepest tune of the same channel already did.

- The depth is the deepest the coverage rule picks across the tune itself and the tunes one, two, ... segments earlier that its own join still reaches. It is at most one segment more than its own.
- Alternating 6 s and 4 s segments join four in both phases and seal 6. The phase that would have joined three loads one extra short segment at the join.
- Shapes whose phases already join alike keep their join: 10 s / 8 s stays at three segments and seals 8; 6 s / 6 s / 4 s stays at three and seals 4. A shape like 6 s / 5 s keeps a seal that follows the phase (5 in one, 4 in the other). The evening out is about how much a tune loads, not what it seals.

**The resulting seal and holdback:**

| Upstream | Seal (holdback) |
| --- | --- |
| uniform 6 s, `.fastZap` | 5 (15 s) |
| uniform 10 s, either profile | 9 (27 s) |
| alternating 6 s / 4 s, both phases | 6 (18 s) |
| 3 s segments with 1 s GOPs | 2: three joined segments cut 8 s, which pays for no more |

**What the log says.** The seal line says how much the join covered (`of which the join pays 5s of 6s (16.000s cut of the 18.000s it listed)`). "The join has no more to give" is a fact the reader states (its join batch is handed over and its consumer is waiting). It is not arithmetic on EXTINF, which would go wrong on a playlist that rounds its durations up.

**Demuxed audio.** With a demuxed audio rendition, the cutter states that fact instead of one reader: both join batches are handed over, and the cutter is waiting on either of them. An audio rendition whose segments end a little before the video's runs dry first, so the video reader is never the one being waited on.

**A slow join.** A join SLOWER than the `.fastZap` grace (a single-connection provider or a slow link) takes the bounded start before the grace runs out. It then seals the full value (6 or 10, not 5 or 9) over a window shorter than its holdback. AVPlayer logs a `-16832` warning about that at the start.

**What it costs a host.**

- **A host that allows fewer parallel requests than the join has segments** (`maxConcurrentSourceRequests` of 3 or less) sees its first picture later, because the gate waits until the join is handed over.
- **Standing latency** behind the upstream's edge follows the holdback in the table above.
- The seal does not change the time to first picture on a uniform upstream.

**What it does not do:**

- On a 6 s provider `-12888` still comes: 7.5 s of patience still loses to a 9 s delivery gap. The seal only changes the holdback under it.
- `.standard` on 6 s segments still takes about 6.3 s to its first picture, waiting for the next upstream segment. Its seal there is its own `1.5 x cut target` minimum, which three joined segments never cover.
- A real outage longer than the holdback's low point stalls under any of these.

#### An HLS source with its own window fills the cushion at the join

**An HLS source with a window of its own fills the cushion at the join, not in wall-clock time.** The ingest joins with the coverage its own policy targets, which on short segments is several times three segments. So the gate does not wait one upstream segment duration for content the origin already holds in its window.

- A window at the three-segment minimum has nothing deeper to offer and joins at three. So does a long-segment provider, whose coverage target is met within three segments.
- The deeper entry is not paid back later. It is caught up at I/O speed and does not become a standing lag behind the live edge.
- It does not affect a source with no playlist at all (raw MPEG-TS over HTTP). There is no window to enter further back, and the content does not exist yet.

Measured effect: [measurements.md › Live join: filling the cushion from the origin's window](measurements.md#live-join-filling-the-cushion-from-the-origins-window).

### The tail after the first serve, and which signal survives it

**What the host must do:** key chrome on `$playbackPhase`. Leave `liveJoinStartsImmediately` on unless the host wants AVPlayer's own policy for the join.

A serve is not motion. After it, AVPlayer can show the first frame, publish `waitingToPlayAtSpecifiedRate` with `AVPlayerWaitingToMinimizeStallsReason`, and hold that frame perfectly still for seconds. Meanwhile it decides whether its cushion will sustain playback (AE#440).

- Nothing on the item shortens it. `preferredForwardBufferDuration` has no effect there, because the wait is a rate evaluation, not a buffer target.
- Treat it as a policy of the player on the device, not something a different served playlist could avoid. It does not reproduce on a macOS loopback harness.

Two consequences for a host:

**Key chrome on `$playbackPhase`, not on `state` or `$hasFirstFrameReadyForDisplay`.** Both of those fire before playback starts moving, and correctly so: one is intent, the other is a picture. `playbackPhase` is `.loading` for the whole hold and turns `.playing` when playback starts moving.

**`liveJoinStartsImmediately` cuts the hold short.** It acts once per load, on a live session, when AVPlayer reports the buffer as non-empty and it holds at least 1.5 s ahead of the playhead.

- It is the other half of the trade `.fastZap` already makes: playback starts on a thinner cushion. A source that hiccups just after the join then rebuffers, where it would otherwise have started later and played through.
- Every later hold in the session keeps AVPlayer's own policy, so a mid-stream rebuffer is untouched.

**It is on by default.** The first picture comes at the same time, so the option removes exactly the frozen tail and nothing else. The cold case is untouched, because the guards keep it out of a starved join. Set it `false` to keep AVPlayer's own policy for the join. The device A/B behind the default: [measurements.md › Live join: the hold after the first serve](measurements.md#live-join-the-hold-after-the-first-serve).

**Why it checks the depth, not just the empty flag.** `isPlaybackBufferEmpty` is the precondition `AVPlayer.h` documents, not a measure of safety: one served fragment reads `false` just like a four-second cushion. On the measured stack the hold is AVPlayer waiting on its own rate estimate, never starvation at the edge, so cutting it short costs nothing there. Behind the same `false`, though, a starved join holds a fraction of a second, and starting there would trade a still picture for an immediate stall. So the guard reads the depth.

- The depth is the contiguous span ahead of the playhead; an island past a gap does not count.
- When the minimum is not met, the engine logs it once per load (`leaving the stall-avoidance wait alone (buffer ahead ...s, ...)`). In a report after the fact, that tells the two causes apart.

**And the item has to be able to play (AE#684).** The depth is measured from the item's own `currentTime()`. Before `readyToPlay` that is where the loader began fetching, not where playback will begin. Under an `EXT-X-START` placement (how a rejoin lands a fresh item where the session was), AVPlayer first fetches from about 6 s below the target, so the reading would only measure that lookback.

So a hold on an item that cannot play yet is left alone (`leaving the stall-avoidance wait alone on an item that cannot play yet ...; asked again at readiness`). It is decided again when the item becomes ready, from the playhead it really starts on.

### The rewind depth a live session really has

`seekableLiveRange` is where the DVR window and what the cache really holds overlap. `seek(to:)` clamps to it, so a target the range accepts is a target the seek reaches.

The floor is found by walking back, without gaps, from the newest resident segment. It is not the cache's lowest index: a lowest index does not prove coverage, and a rewind offered below a hole in the middle cannot play forward. Where an arithmetic window promised too much: [measurements.md › `seekableLiveRange` before it asked the cache](measurements.md#seekableliverange-before-it-asked-the-cache).

**Resuming behind live.** When a session has fallen behind, `play()` recovers a playhead that no longer exists:

- it snaps a live-only source more than 45 s back to the edge
- it lands a DVR session whose window has slid past the playhead just above the retained floor

Both are recoveries, not opinions about where a viewer should be. Both are silent, unless the host listens to `liveResumeClamped`. A host with its own live-pause behaviour (a long pause that re-tunes, say) sets `clampsLiveResumeToWindow: false`. Then `play()` moves nothing, and `seekToLiveEdge()` performs the same recovery on request. The engine keeps reporting; the host decides.

**Where did a seek land?** Use `SeekEvent.landed(renderedTime:)` on `$seekEvents`. `await seek(to:)` returns no position, so a harness that records its own requested target reports an intention, not an outcome.

### Starting a recording in progress from its beginning

Set `liveJoinsAtPlaylistStart: true` and load the recording's live playlist through the ingest. The session then plays as if it had been tuned in when the recording started (AE#1090).

```swift
let reader = HLSLiveIngestReader(playlistURL: recordingPlaylistURL)
try await engine.load(source: .custom(reader, formatHint: "mpegts"),
                      options: LoadOptions(isLive: true, dvrWindowSeconds: 4 * 3600,
                                           liveJoinsAtPlaylistStart: true))
```

The playlist has to list the whole recording. A DVR serves that for a recording that is still running: Plex's live session playlist with `offset=0`, for one, starts at `#EXT-X-MEDIA-SEQUENCE:0` and keeps growing. A live HLS URL the engine routes onto its own ingest takes the flag too.

**What happens.** The join delivers the same few seconds an edge join would (8 s or more, see [Where a live start's seconds go](#where-a-live-starts-seconds-go)), so the first picture comes as fast as on any live channel. The rest of the backlog is fetched at 1x, one segment as the previous one is needed. The rewind window grows from the start of the recording, as far as `dvrWindowSeconds` and the disk budget allow.

**It stays behind live.** Nothing past the playhead plus those few seconds has been fetched, so a seek forward ends at the session's own edge, not at the recording's. That is deliberate: fetching an hour of backlog at link speed would push the start out of the window before anyone watched it. For "jump to live", load again without the flag.

**Limits.**

- The ingest path only. `nativeRemoteHLS` keeps AVPlayer's own edge join and ignores the flag.
- An in-engine reopen after an ingest failure resumes at the first segment the old reader had not delivered, not at the edge. A host retune is a new load and starts wherever the host's options say.
- On a playlist that slides, the session runs about one window behind live. If the window ever slides past what the session still needs, it rejoins at the live edge with a discontinuity and logs `AE#1090: ... rejoined at the live edge`.

## Recording a live stream

| Symbol | Notes |
| --- | --- |
| `startRecording(to:)` | `async throws`. Records the live source to a file, fed from the connection the session already holds. |
| `startRecording(to:from:)` | `async throws`. The same, but the file starts at `from`, a point behind the live edge on the session axis. Needs `LoadOptions.recordingLookbackSeconds`. See [Recording from behind the edge](#recording-from-behind-the-edge-ae1257). |
| `stopRecording()` | `async`. Ends the recording and closes the file. Idempotent, and a no-op when nothing is recording. |
| `$recordingState` | A `RecordingState`: `.idle`, `.recording(RecordingProgress)`, `.ended(RecordingEndReason)`, `.failed(RecordingFailure)`. Progress republishes at 1 Hz, not per packet. |

**No second connection is opened.** That is the point of the feature. An IPTV plan often caps an account at 1 to 3 simultaneous connections. A host that opens its own connection to record either fails outright or knocks the viewer off the channel. The engine already holds the one permitted connection and already demuxes every packet.

**What is written.** A **stream copy of the source packets into MPEG-TS**, taken before any audio bridging. Nothing is decoded and nothing is re-encoded.

- A TrueHD or DTS channel records its original audio, while playback listens to the bridged FLAC rendition.
- A file cut short by a crash or a kill is still playable up to where it stops. That is why the container is MPEG-TS and not fragmented MP4.
- The file starts at the first video keyframe after the call, so it begins on a decodable picture, not mid-GOP. With `from` it starts at the keyframe at or before that point instead.
- It follows the source, not the playhead. Pausing, or scrubbing back inside the DVR window, does not interrupt it. The source is read ahead of the playhead, so a stopped file runs a few seconds past the picture the viewer saw last.

**Which routes can record.** Only the two where the engine owns the byte path:

| `videoRoute` | Who holds the source connection | Recordable |
| --- | --- | --- |
| `.loopback` | The engine: demuxer, segment producer, local server | yes |
| `.software` | The engine: demuxer, software playback host | yes |
| `.remoteBypass` | AVFoundation, directly against the origin | no |

On `.remoteBypass` (`LoadOptions.nativeRemoteHLS`) the engine never sees a byte. There is nothing to record without opening the second connection the feature exists to avoid, so `startRecording(to:)` throws `.unsupportedRoute(.remoteBypass)` instead of recording nothing.

The way out is the one under [Where the token rotates](#live-the-retune-request): reload with `nativeRemoteHLS: false`, and the session moves onto the ingest reader and `.loopback`. The engine does not reroute by itself. That would visibly interrupt the picture as a side effect of pressing Record, and the routing decision belongs to the host.

**The two reporting channels are separate.** One failure is never reported through both.

- Thrown from `startRecording(to:)` and `startRecording(to:from:)`: conditions a host can act on before anything is written. `.notLive`, `.unsupportedRoute`, `.alreadyRecording`, `.cannotCreateFile`, `.noStreamsToCopy`, and `.lookbackUnavailable` for a `from` the engine no longer holds.
- Published through `$recordingState` as `.failed`: conditions that only show up while writing, long after the call returned. `.diskFull`, `.writeFailed`, `.writeTooSlow`.

**`.writeTooSlow`: the engine drops the recording, not the picture.** Writes go into a bounded queue that is drained off the demux thread. When that queue fills, the recording ends and says so. Otherwise the demux thread would wait on a slow disk and stall playback, and the engine does not make that trade.

**A bad timestamp does not end the recording.** The TS muxer refuses a packet whose decode timestamp does not rise past the stream's last one. The writer lifts such a timestamp to the previous one plus one tick and logs the first repair. A packet the muxer still refuses is dropped, and only a long run of refusals ends the recording as `.writeFailed`.

**A reset ends the recording.** When `liveSourceReset` fires, or the host calls `reloadAtCurrentPosition`, the file is closed cleanly and `$recordingState` publishes `.ended(.sourceReset)`.

- The recording does not continue in the same file. A reset can bring back different codecs, different parameter sets or a different program. Writing that into streams declared from the old source gives a file that is unplayable, or silently wrong, past the seam.
- The host gets the event and starts part two if it wants one.
- `stop()` and a new `load()` end it the same way, with `.ended(.sessionEnded)`. A recording never outlives its session.

**Timing of `.ended`.** It is published once the file is closed. The queued tail and the trailer are written off the main actor, so it can arrive a moment after the call that ended the recording.

- `stopRecording()` returns only after it.
- A `startRecording(to:)` issued in that moment waits for it first. If a `stopRecording()` or a new `load()` overtakes that wait, the start throws `CancellationError` and records nothing.
- A stop that lands while the writer is already tearing itself down after a failure (`.writeTooSlow`, `.diskFull`, `.writeFailed`) waits for that teardown and publishes the failure, not `.ended`.

### Recording from behind the edge (AE#1257)

`startRecording(to:from:)` starts the file at a point the viewer has already seen. A viewer rewinds 20 seconds after a goal, presses Record, and the goal is in the file.

```swift
// at load
var options = LoadOptions(isLive: true)
options.recordingLookbackSeconds = 120

// when Record is pressed
try await engine.startRecording(to: fileURL, from: engine.currentTime)
```

`from` is on the session axis, the one `currentTime`, `seekableLiveRange` and `seek(to:)` use. The file starts at the video keyframe at or before it (any packet on an audio-only channel). It then continues live with no gap and no repeated packet. It is still a stream copy of the source packets, so the original audio stays.

**It needs `LoadOptions.recordingLookbackSeconds`.** The DVR buffers cannot serve this. On `.loopback` they hold remuxed fMP4 with bridged audio, not source packets. So the engine keeps a separate lookback of source packets, fed by the same tap the recording uses.

- The cost is a second write of every source packet, into a ring of files in the temp directory. That costs disk writes at the channel's bitrate and about `recordingLookbackSeconds` of it on disk. With 0, the default, nothing is kept and nothing is written.
- The tap only copies a packet into memory. The ring writes to disk on its own queue, so playback never waits on it. If the disk falls far behind, the ring throws its history away and logs a `[Recording] lookback cleared` line.
- The lookback starts empty at the load, at every source reopen (`liveSourceReset`, `reloadAtCurrentPosition`, a background return) and at every timestamp seam (a program boundary, a PTS rollback). So a file never spans such a jump. After an SSAI ad break, for example, it reaches back only to the end of the break.
- A timestamp that jumps more than 10 s ahead counts as a seam too. A network outage after which the source's clock simply ran on therefore empties the lookback as well. A shorter jump does not. `from` still means the position the viewer saw, on either side of it.
- The writer copies the lookback first and then catches up with the packets that arrived meanwhile, from the same ring, before it takes live packets directly. A long lookback on a high-bitrate channel therefore never fills the live queue and never ends the recording as `.writeTooSlow`.

**A `from` the lookback no longer holds throws `.lookbackUnavailable(earliestSessionSeconds:)`** before anything is written. The value is the earliest point a recording can start from now, on the same axis as `from`, so a host can offer it or retry with it. It is nil when the lookback is off or still empty.

**A `from` at or past the newest packet** starts like `startRecording(to:)`, at the next keyframe.

**A stop right after the start** may come while the writer is still copying the lookback. The copy stops there and the live packets queued behind it are dropped, so the file ends where the copy stopped instead of jumping over a hole.

## Picture, layers and PiP

| Symbol | Notes |
| --- | --- |
| `videoGravity` | Fill mode of whichever layer is mounted (`AVPlayerLayer` or the software display layer). Settable; this is the aspect-fit / aspect-fill control. |
| `setFillPictureArea(_:scaling:animated:)`, `fillPictureArea`, `fillPictureScaling` | Zooms the picture so a part of it covers (or fits) the bound view: the fill for a film whose black bars are painted into the frame. See [Filling past bars in the picture](#filling-past-bars-in-the-picture). |
| `declaredCleanAperture` | The part of the frame the native route's init segments declare as a clean aperture for `LoadOptions.declaredPictureArea`, or nil. See [Declaring the picture area to AVKit](#declaring-the-picture-area-to-avkit). |
| `detectedPictureArea` | What the load's picture area survey found for `LoadOptions.declaresDetectedPictureArea`: a `PictureAreaDetection`, or nil when none ran. See [Measuring the area during the load](#measuring-the-area-during-the-load). |
| `PictureFillGeometry` | The zoom as plain math, for a host that renders through AVKit or lays overlays out against the zoomed picture. Same section. |
| `AetherStillView`, `bindStillView(_:)`, `unbindStillView(_:)` | Holds the outgoing picture across the item swap of an audio switch, for a host that renders the native path through AVKit rather than `AetherPlayerView`. See [Held pictures across an audio switch](#held-pictures-across-an-audio-switch). An `AetherStillView` is also the surface for `holdOutgoingPicture(on:)`. |
| `heldPictureFrameWaitSeconds` | The longest a native audio switch waits for the outgoing frame it holds. Default 0.5 s. See [Held pictures across an audio switch](#held-pictures-across-an-audio-switch). |
| `holdOutgoingPicture(on:)`, `releaseOutgoingPicture()` | Holds the outgoing picture on an `AetherStillView` the host places, across the host's own next `load()`, until the host releases it. For an episode change that shrinks and fades the old picture. See [Held pictures across an episode change](#held-pictures-across-an-episode-change). |
| `nativePlayerLayer` | The engine's own `AVPlayerLayer`, for a host building `AVPictureInPictureController` around a layer rather than around `currentAVPlayer`. |
| `$softwarePiPSource` | `SoftwarePiPSource` for sample-buffer PiP on the software path. See [Picture in Picture on the software path](#picture-in-picture-on-the-software-path). |
| `$softwareDisplaySize` | The rectangle the software path's picture is shown at: the coded size under the decoder's pixel aspect. It follows the stream (not latched), so a mid-stream resolution change reshapes it. nil on every other path. |
| `$activeUpscale` | `UpscaleStatus?`: what the upscale stage (`LoadOptions.upscalesLowResolutionVideo`, #846, or `upscalesFullHDVideo`) does for this session. See [Upscale status](#upscale-status). |
| `$upscalerHoldsSoftwarePath` | True while the upscaler alone keeps the session on the software path, so the same source plays natively with both upscale options off. On tvOS, where Picture in Picture needs the native path, a host can turn them off with `reloadAtCurrentPosition(applying:)` and then start it. A custom source needs a new `load()` for that. |
| `$activeVideoProcessing` | `VideoProcessingStatus?`: what the picture processing (`LoadOptions.videoProcessing`, #957) does for this session. See [Picture processing status](#picture-processing-status). |
| `sourceVideoWidth`, `sourceVideoHeight`, `sourceVideoPixelAspectRatio` | The source's CODED size, and the multiplier that turns it into the presented one (`width * ratio`), read once from the probe. See note 1. |
| `pictureInPictureActive` | Host-set. Keeps the pipeline and the loopback server alive across a background transition, and keeps the software path decoding video for the window. |
| `$needsForegroundVideoRestore` | Published (AE#1486). True after the background policy actually released the video item (see [Background behaviour](#background-behaviour)). Before play, restore with `reloadAtCurrentPosition(applying:)` and choose the transport intent you want. False when video was retained, or after stop/load. |
| `automaticallyRestoresForegroundVideo` | Default false. The engine does that rebuild itself (AE#1486). See [Letting the engine restore the video](#letting-the-engine-restore-the-video). |
| `retainsVideoPipelineWhenBackgrounded` | Opt in to keeping a paused video pipeline through background suspension. Default false. Set before backgrounding. See [Background behaviour](#background-behaviour). |
| `backgroundPlaybackEnabled`, `backgroundTeardownGraceSeconds` | Background audio policy. See note 2. |
| `presentationAxisMap` | `PresentationAxisMap`: `sourceSeconds(forItemSeconds:)`, `itemSeconds(forSourceSeconds:)`, `shiftSeconds(atItemSeconds:)`, `seams` (each a `PresentationAxisMap.Seam` of `itemSeconds` and `shiftSeconds`), `isEmpty`. Readable off the main actor. See note 3. |
| `setNativeVideoFrameTimeObserver(_:)` | Takes a `NativeVideoFrameTimeObserver`, called per muxed frame on both axes (`NativeVideoFrameTime`: `source`, `item`, `segmentIndex`, `isKeyframe`, `epoch`). Runs on the producer pump thread in **decode** order, so `source` is not monotonic under B-frames. `epoch` rises process-wide. A load that reuses a kept session's segments reports their frames too, see [Keeping the segment cache across a stop](#keeping-the-segment-cache-across-a-stop). |
| `setVideoPacketMetadataObserver(_:)` | Takes a `VideoPacketMetadataObserver`, called per muxed video packet on the native path with a `VideoPacketMetadata`: `sourceSeconds`, `isKeyframe`, `doviRPU` (the HEVC type 62 NAL unit with its header, still escaped) and `hdr10Plus` (the T.35 payload from the country code), read as the producer's pump receives the packet, before the Profile 7 conversion, the RPU gap fill and `hdr10PlusHandling` stripping (a frame the file gives no RPU reads nil; under the FEL curve fold the RPU is kept as read, and the packets the fold already buffered when the observer is installed mid-session are not reported), plus the producer `epoch`. Both payloads are read from H.264 / HEVC only (the RPU from HEVC), so an AV1 source, Dolby Vision Profile 10 included, reports nil in both. Reported once each packet is muxed. Runs on the producer pump thread in decode order; a restarted producer reports a re-read range again under a newer epoch. Survives restarts and outlives a `load()`; nil removes it. Hand the RPU to libdovi only after the host's own checks, as the engine does with `DoviRpuGuard`. |
| `setSoftwareVideoFrameTimeObserver(_:)`, `softwarePresentationTimebase` | The software-path equivalent: a `SoftwareVideoFrameTimeObserver` over `SoftwareVideoFrameTime` (`presentation`, `generation`), in ascending presentation order, on the same axis as the cues. `generation` moves on every renderer flush. |

1. **Source size.** On `.remoteBypass` it comes from AVPlayer's item video track once that resolves, so it is the delivered size. The ratio is 1 on square pixels, and on a declared ratio the engine refuses (#290); it is never a guess. On the paths that draw, prefer what is on screen (`softwareDisplaySize`, `AVPlayerLayer.videoRect`) over recomputing it from these.
2. **Background policy.** `backgroundPlaybackEnabled` defaults to `true` (iOS: PiP and background audio; tvOS: the PiP keepalive). On iOS it also sets the native AVPlayer's `audiovisualBackgroundPlaybackPolicy` (`.continuesIfPossible` when on, `.automatic` when off), including on a player that already exists. Under `.automatic`, iOS pauses any item with video once the app leaves the foreground. The host still declares the `audio` background mode and a playback audio session. The grace window (15 s default) lets a paused session survive a quick app switch. It applies on iOS only and is ignored on tvOS; 0 restores the immediate teardown. On Mac Catalyst neither property does anything, see [Background behaviour](#background-behaviour).
3. **`presentationAxisMap`.** Cue times and `sourceTime` live on the source axis; `AVPlayerItem.currentTime()` lives on the item axis. They differ by the producer shift.
   - The property itself is never nil. Its three conversions return nil, not a guess, where no seam covers the position.
   - A host or test can also build its own: `init(seams:)`, `anchored(shiftSeconds:)` (one shift covering everything), `appendSeam(shiftSeconds:activatingAtItemSeconds:)`, and `maxSeams` (64; older seams are dropped beyond that).

### Filling past bars in the picture

`setFillPictureArea(_:scaling:animated:)` makes a chosen part of the picture cover the bound `AetherPlayerView`, or with `.fit` fill as much of it as it can without cropping. Use it for a 2.39 film delivered as a 16:9 file with the bars painted in. `.resizeAspectFill` finds nothing to crop there, because the raster already matches the screen. nil turns it off and `videoGravity` applies again.

- **The area** is normalized to the frame, 0...1 with the origin top-left. It is usually a `PictureArea.rect` from [Finding the picture area](#finding-the-picture-area). The full frame `(0, 0, 1, 1)` gives exactly what aspect fill gives.
- **`scaling`** picks how far it zooms. `.cover` (the default) zooms until the area covers the view on both axes and crops what sticks out. `.fit` zooms only until the area touches the view on one axis, so nothing of it is cut off. On the other axis the view shows what lies past the area in the frame. For a detected area those are the painted bars, for a hand-picked area it can be real picture.
- **When to use `.fit`.** A phone is narrower than a 2.39 film. `.cover` cuts the sides of a 2.39 band there, and `.fit` keeps its full width. The full frame with `.fit` is plain aspect fit. With no area the scaling reads `.cover` again.
- **How it draws.** While an area is set, the engine's layers lay out aspect-fit and the view zooms them with one sublayer transform. That moves the video, the Dolby Vision FEL overlay and a held still together. The view clips the overflow. The native plane is read off `AVPlayerLayer.videoRect`, the software one off `softwareDisplaySize`, and both are followed as they change.
- **Picture in Picture** turns the zoom off while a PiP fit shapes the layer, because the system window copies the layer's own geometry.
- **`animated: true`** eases the change over 0.35 s. Use it when a result arrives mid-playback and nothing should jump.
- **It outlives a load**, like `videoGravity`. A host clears or replaces it on an item switch, or the next title inherits the zoom.
- **While the picture size is unknown** (a held still across a rebuild, a reused native item before its first frame), the zoom stays as it was instead of dropping to the letterboxed picture.
- **With the upscaler on and a Lanczos scaler running** (software path, SDR, see [`upscalesLowResolutionVideo`](#upscaleslowresolutionvideo)), the stage scales only the part of the picture the zoom leaves on screen, in one Lanczos-3 pass to the screen pixels it covers. Before, it scaled the whole frame and the compositor zoomed that up. One pass scores about 2 VMAF NEG higher ([measurements](measurements.md#one-pass-under-a-zoom-sodalite118)). `UpscaleStatus.window` says when it runs.
  - The windowed pass starts 0.4 s after an animated zoom change, once the zoom has settled. Until then the whole frame is zoomed as before.
  - A zoom that shows more of the picture waits for the wider frames before it moves (up to 0.6 s), so no black edge shows. While paused, the paused frame is decoded again in place for it, which publishes a programmatic seek to the current position. A paused live session decodes nothing, so there the zoom waits until play resumes.
  - A still held on an `AetherStillView` (`holdOutgoingPicture(on:)`) from a windowed frame shows that part at its place in the whole picture, with the rest of the tile empty.
  - Around each switch the frame on screen is held for about six refreshes, so the new frame and its layout appear together.
  - While paused, a zoom into the picture keeps the whole frame zoomed until play resumes.
  - Line art (`upscaleScaler = .lineArt`) and the ML pass for SD keep running on the whole frame under a zoom, and the compositor zooms their picture. `UpscaleStatus.window` stays nil. In 7.85.0 a zoom replaced them with Lanczos.
  - The windowed pass is always the separable Lanczos-3, also where the whole frame runs EWA Lanczos. If it overruns or cannot be built, the zoom goes back to the compositor for the rest of the session. Picture in Picture shows the whole frame.

`PictureFillGeometry` is the same zoom (cover or fit) as plain functions, all top-left based:

- `transform(presentationSize:area:bounds:scaling:)` and `transform(plane:area:bounds:scaling:)` give the scale about the centre of `bounds` that makes the area cover or fit it. `coverTransform(...)` is the same with `.cover`.
- `planeRect(presentationSize:area:bounds:scaling:)` says where the whole picture lands afterwards. A host lays bitmap subtitles out against it.
- `visibleArea(presentationSize:area:bounds:scaling:)` is the part of the picture the zoom leaves on screen, normalized to the picture. The whole picture without an area.
- `changesPicture(presentationSize:area:bounds:scaling:)` is false when the zoom would change nothing (the area already covers, or already fits, the screen), so a host can grey out its control. `scaling` defaults to `.cover` in both.
- `sublayerTransform(_:bounds:anchorPoint:yUp:)` re-expresses the transform for a layer with another anchor, or a y-up macOS backing layer.

A host that renders the native path through `AVPlayerViewController` applies `transform(plane:area:bounds:scaling:)` to AVKit's own `AVPlayerLayer`. The engine's property does not reach that layer.

```swift
engine.setFillPictureArea(area.rect, animated: true)                 // zoom past the bars
engine.setFillPictureArea(area.rect, scaling: .fit, animated: true) // keep the whole area visible
engine.setFillPictureArea(nil)                                        // back to videoGravity
```

### Declaring the picture area to AVKit

`LoadOptions.declaredPictureArea` tells the native route which part of the frame is picture. The init segment then carries it as a clean aperture (a `clap` box), and AVPlayer presents only that part. A 2.39:1 film painted into 1920x1080 reports a `presentationSize` of 1920x816, so AVKit letterboxes it itself, and the tvOS double-tap, the Tap-to-Zoom setting and `.resizeAspectFill` have real bars to remove. Picture in Picture and AirPlay size to it too. The bitstream is not touched.

Use it when the host renders through `AVPlayerViewController` and wants AVKit's own zoom. `setFillPictureArea` is the other way: it zooms the engine's own view and leaves AVKit's gravity out of it.

```swift
var options = LoadOptions()
options.declaredPictureArea = area.rect   // a PictureArea from PictureAreaScanner, or the host's own measurement
try await engine.load(url: url, options: options)
let shown = engine.declaredCleanAperture  // nil: the engine declared nothing for this source
```

- **The area** is normalized like `PictureArea.rect`, 0...1 with the origin top-left. It has to be known before the load. The engine's own `PictureAreaScanner` only answers after playback started, and changing the box mid-session would change the presentation size, so a scanner result goes in with the next load or `reloadAtCurrentPosition(applying:)`. To have the engine measure it during the load instead, see the next section.
- **The crop is centred.** Each axis keeps the thinner of its two bars on both sides, so the box carries no offset. tvOS applies a `clap` offset with the opposite sign to the spec and to macOS, and a centred box shows the same lines on both. An area off centre is therefore cropped less than asked, never more.
- **Even lines, no slivers.** Each bar is rounded down to an even count, and an axis whose bars are under 1% stays whole. An area under 25% of an axis is read as a bad measurement and declares nothing.
- **SDR only.** PQ, HLG and Dolby Vision get no box, because AVFoundation squeezes the whole frame into an HDR aperture instead of cropping (AE#1094).
- **The source wins.** A source with a crop of its own (an MP4 `clap`, an exported conformance window) keeps it, and the 3840x2176 padding route on newer Apple TVs keeps its 2160 crop.
- **Every init of the session carries the same box**: segments after a seek and the I-frame rendition. Scrub previews keep the full frame.
- **VOD only.** A live init can be rebuilt mid-session from bare parameter sets that carry no colour or crop, so the HDR rule could not hold there.
- **Not on the software path or `nativeRemoteHLS`**, which mux nothing. `declaredCleanAperture` reads nil there.
- **`$declaredCleanAperture`** publishes the box that was written, normalized to the coded frame. It is set when a native session is installed and cleared when it goes, so a host that zooms AVKit's layer can follow it across reloads. The log names it: `AE#1260 clap declares 1920x816 of 1920x1080`.
- **With `setFillPictureArea`.** The host keeps giving its fill area in full-frame coordinates. Under a declared box the engine moves it into the presented picture before zooming its own view, so nothing is cropped twice. A host that applies `PictureFillGeometry` to AVKit's layer itself does the same move: AVKit's `videoRect` now describes only the aperture.

### Measuring the area during the load

`LoadOptions.declaresDetectedPictureArea` has the engine measure the picture area itself before the first init is built, and declare it under the rules above. If the measurement has no clear answer within `pictureAreaDetectionBudgetSeconds` (default 3), nothing is declared and the film starts as it would without the option.

```swift
var options = LoadOptions()
options.declaresDetectedPictureArea = true
options.declaredPictureArea = cache[fileID]   // a settled area from an earlier play wins and skips the survey
try await engine.load(url: url, options: options)
if case .settled(let area) = engine.detectedPictureArea { cache[fileID] = area.rect }
```

The measurement is a `PictureAreaSurvey`. It is stricter than `PictureAreaScanner`, because a declared box cannot grow during the session: a wider passage it misses stays cropped even when the viewer never zooms. So it gives up rather than guess.

- **Samples.** Up to 31 keyframes from 5 % to 95 % of the runtime, taken in an order that stays spread over the film however many fit the budget. A still that is not back by the deadline is abandoned, so the load waits at most the budget.
- **Opening and ending.** Four more keyframes, at 2 %, 3.5 %, 96.5 % and 98 %, can widen the area but never help it settle. They are taken after the first 15, so a very slow source may not reach them. The first and last 2 % are never looked at, because a full-frame distributor logo there would cost the film its box. For the same reason a sample less than 120 s from either end is left out, so a title under about 57 minutes gets none of the four.
- **Early end.** Once the area is the full frame, the survey stops and settles on it. More samples could not change that, so a film without bars usually costs one or a few keyframes.
- **When it settles on bars.** At least 12 samples between 5 % and 95 % answered, at least 6 of them bright enough to define the edges, and no stretch longer than 15 % of the runtime without evidence. A dark frame is evidence too (see [Finding the picture area](#finding-the-picture-area)): white credits on black agree with the bars instead of leaving a hole. A fully black frame or a failed decode is not.
- **Precise, not snapped.** Stills are measured at up to 1920 wide, so a 1080p film is exact to the line. The area is the union as measured, never rounded to a cinema ratio: 1920x816 is 2.353:1, and a snap to 2.35 would cost lines.
- **Where it runs.** Only where a declared box could apply: an SDR VOD on the native route whose source carries no crop of its own. It also skips an origin that punishes a second request (`sequentialOrigin`, `heldSourceConnection`, a one-request limit) and a source that cannot seek. A set `declaredPictureArea` always wins and skips it. A reload of the same source reuses the answer, so the presentation size stays the same.
- **`$detectedPictureArea`** publishes a `PictureAreaDetection`: `.settled(area)`, where a full-frame area means there are no bars, or `.unsettled`. nil means no survey ran for this source. Every `load` clears it.
- **Cost.** The survey opens its own reader and decodes one keyframe per sample. On a Mac, a release build took all 35 samples of a local 1080p file in 0.4 to 0.5 s, open included, and under 0.1 s on one without bars. A slow remote source fits fewer samples in the budget and gives up more often; that case is not measured yet.
- **The remaining risk.** A passage wider than the rest (an IMAX sequence) that falls between two samples is cropped for the session. Samples are about three and a half minutes apart on a two-hour film when all of them fit the budget, and about seven after the first 15. So is a wider passage that is dark at every sample: its lit part sits inside the bars, and it agrees just like white credits on black, which the survey cannot tell apart from it. Pass a known area instead when there is one.
- **The budget** is clamped to 0 to 60 seconds.
- **Logs.** One line per survey: `[PictureArea] AE#1260 survey: samples=31 defining=29 lit=2 black=0 failed=0 edges=4 settled rect=(...) took=...ms`. `edges` counts the samples near the opening and the ending, which the other counts leave out.

### Held pictures across an audio switch

An audio-track switch swaps the item in place, and `replaceCurrentItem` blanks the player layer until the new item's first frame. The engine holds the outgoing picture over that gap on the bound `AetherStillView` (or, without one, on the bound `AetherPlayerView`).

- **Placement.** The still view is transparent and takes no input. Place it above the video and below the host's controls, for example at the top of `AVPlayerViewController.contentOverlayView`, and set its `videoGravity` to the host player's fill.
- **Software path.** It holds its renderer's last picture across the rebuild the same way.
- **Dolby Vision without a displayable base layer** (Profile 5, AV1 Profile 10) cannot be held as the output delivers it.
  - Without the `DolbyVisionStillReshaping` trait, the engine remuxes the resident segment's video into a standalone file. A player that belongs to the holding surface seeks it frame-exactly to the outgoing position. So the system compositor colours the held frame the same way it colours playback (pixel-identical to the paused outgoing picture on the clips measured; shown within 165 to 220 ms on an M1).
  - With the trait, the frame is a 960-wide still decoded through the scrub stills' RPU reshaping.
  - Either way the switch waits for it (up to 3 s, with the outgoing picture paused meanwhile).
- Other profiles hold their base layer.
- **How long the native read waits.** The frame is read from the paused outgoing item, which answers in about 20 ms. The switch waits up to 0.5 s for that frame and swaps with nothing held when none arrives.
  - Some apps' outputs vend no paused frame at all. After one read comes back empty, later switches only wait 0.15 s, until a read succeeds again. So a switch stands still for the full wait once, not every time.
  - `heldPictureFrameWaitSeconds` changes the bound. 0 holds nothing on the native path, and values above 3 s are read as 3 s.
  - The Dolby Vision bullet above and the software path are not affected.
- Nothing is held in PiP or on external playback.

### Held pictures across an episode change

`holdOutgoingPicture(on:)` keeps the outgoing episode's picture on screen while the host loads the next one, on an `AetherStillView` the host gives it. The host can shrink and fade that view, and it decides when the picture comes down (AE#1113).

```swift
let tile = AetherStillView(frame: playerBounds)   // placed above the video, below the controls
await engine.holdOutgoingPicture(on: tile)
try await engine.load(url: nextEpisode, options: options)
// Animate tile's frame and alpha. Start when the next item shows its first frame:
//   engine.$hasFirstFrameReadyForDisplay turns true after the load
engine.releaseOutgoingPicture()   // once the fade is done
```

- **What is held.** The frame on screen, read by the same routes an audio switch uses: the native output, the software renderer, and for Dolby Vision without a displayable base layer the compositor or the reshaped still. An HDR source is held as HDR. Panel mode across the load is unchanged, since a `load()` keeps the display criteria anyway.
- **It pauses playback first.** The native output vends a paused frame in about 20 ms and a playing one only after ~300 ms. An item that already played to its end vends nothing to a new output, so the engine steps it 1 ms back, which makes it render its last frame again (about 17 ms on a Mac), and puts it back at its end after the read. When the audio runs past the last frame, the step starts from where the picture ends (the end of the seekable range), because a step that lands after the picture renders nothing. The call returns once the picture is up; call `load()` after it.
- **Dolby Vision through the compositor.** That still plays from a file in the session's cache, which the next `load()` deletes. The hold moves the file out first and deletes it when the picture comes down.
- **Its own surface.** Pass a view of its own, not the one bound with `bindStillView(_:)`. An audio switch never lays its still on a view that holds the host's picture; it holds nothing there instead.
- **It survives every `load()`,** whichever route the next item takes (native to software and back).
- **When it comes down.**
  - The host calls `releaseOutgoingPicture()`. This is the normal end.
  - `stop()` runs, or a newer `holdOutgoingPicture(on:)` replaces it.
  - The next load fails or its caller cancels it (`state` becomes `.error` or `.idle`).
  - Safety nets: 8 s after the next item's first frame, or 60 s with no next first frame at all.
- **Animating the view.** Each still sits in an autoresizing subview of the still view, so a change of the view's frame inside an animation carries the picture along on the same curve. Before, the still was a bare sublayer and would have run Core Animation's own 0.25 s default. Alpha fades the whole view, and the still keeps the view's `videoGravity`. The resize is pinned by a macOS test; the curve on tvOS is not measured yet.
- **Returns false** in PiP, on external playback, without video, or when no frame could be read. Nothing is held then. Playback was paused if a read ran, so a host that does not load after all calls `play()`.
- Not checked on a device yet: whether an HDR or Dolby Vision still in a small tile keeps the panel's mode on every TV.

### One window across items

`PictureInPictureSession(engine:)` owns one `AVPictureInPictureController` and keeps its window open from item to item (AE#1334). Make one per player screen and retain it. Do not build a second controller on the same engine, and leave `pictureInPictureActive` alone, the session sets it.

| Member | What it does |
|---|---|
| `isSupported` (static) | Whether the system offers PiP at all. |
| `$isPossible`, `$isActive` | Whether `start()` can open a window now, and whether one is open. |
| `start()`, `stop()` | Open and close the window. The outcome arrives in `events`. |
| `events` | Publisher of `PictureInPictureSession.Event`, see below. |
| `engine` | The engine whose picture the window shows. Not retained. |
| `moveContent(to:)` | `async throws`. Hands the window to another engine, see below. |
| `onRestoreUserInterface` | Called when the viewer returns to the app from the window. Bring the player back and call the closure once. |
| `closesWindowOnFailedReplacement` | Default true. With false the window stays open after a failed load, so you can try another. Call `stop()` when giving up. |
| `canStartAutomaticallyFromInline` | iOS, default false. Opens the window when the viewer leaves the app, also from a player that does not fill the screen. For a player that fills the width iOS opened it with false too (iPhone, iOS 27). |

**Events.** `willStart`, `didStart`, `failedToStart`, `willStop` and `didStop` are AVKit's. The other three are about the picture in an open window:

- `replacementStarted`: the engine let go of the old item. The window waits.
- `replaced(VideoRoute)`: the window shows the new session. A reload of the same item (an audio switch, for example) reports it too.
- `replacementFailed(ReplacementFailure)`: `loadFailed` (see `errorInfo`), `noPicture` (audio only, or a route without PiP) or `cancelled` (a final `stop()`, a closed window, a cancelled move, another move).
- A cancelled `load()` alone reports nothing, since the next one usually follows, for example when the viewer skips twice. The window waits. Call `stop()` when no load follows.

**When the switch happens.** On the software route with the first frame. On the native route when the item is ready (`isSessionReady`). There is no first-frame signal there: `AVPlayerLayer.isReadyForDisplay` turns false when the window opens, so `hasFirstFrameReadyForDisplay` stays false for an item loaded in PiP (measured on an iPhone, iOS 27). A host with its own controller must not wait for it either.

**`moveContent(to:)`** is for a host with one engine per item.

- Start the load on the new engine first, then call it. An engine that is still in an error from an earlier load counts as failed.
- The window shows the old engine until the new one has a picture. Both engines run until you stop the old one, so pause it first if you do not want to hear it.
- It returns when the session follows the new engine. Then stop the old one.
- It throws a `ReplacementFailure` when the new engine fails, is stopped or has its load cancelled, and the window stays on the old engine.
- Without an open window, or when the viewer closes it meanwhile, it returns right away and the session follows the new engine.

**tvOS.** AVKit shows no sample-buffer content there, so an item on the software route ends in `noPicture`.

### Picture in Picture on the software path

`$softwarePiPSource` publishes a `SoftwarePiPSource`: the display layer, plus transport answers on the axis of the enqueued frames. In practice iOS only: tvOS AVKit does not evaluate sample-buffer content sources (FB9751461).

**Building the controller.**

- `SoftwarePiPSource.isSupported` (static) says whether the system offers PiP at all.
- `makePictureInPictureController()` returns a ready `AVPictureInPictureController` (nil when `isSupported` is false). Its content source uses `playbackDelegate`, a `SoftwarePiPPlaybackDelegate` that maps play, pause, skip (clamped to the VOD duration) and the time range onto the engine's transport.
- The host keeps the controller and sets `pictureInPictureActive` from its callbacks: true in `willStart`, false in `didStop` and in `failedToStartPictureInPictureWithError` (AVKit can fail after `willStart`). On macOS, false in `willStop` instead of `didStop`, see below.
- A reload replaces `softwarePiPSource`, and the content source holds its delegate weakly. So rebuild the controller on every `$softwarePiPSource` change. A host with its own controller can swap the content source instead, see below.

**Lifecycle.**

- When `state` or `duration` changes, the source invalidates the playback state of the controller it made (the latest one).
- When `softwarePiPSource` becomes nil (the session ended) and the controller came from `makePictureInPictureController()`, the engine stops that controller and resets `pictureInPictureActive` to false.
- For such a controller, any load that replaces a software session ends PiP the same way, because each load builds a new display layer. (The native path hands the item over instead.)
- **A host with its own controller can keep the window open across a load.** When the new `softwarePiPSource` arrives, give the same controller a new `contentSource` with that source's `layer` and its `playbackDelegate` (or your own delegate). The old source's delegate answers "paused" once that source is gone. The engine leaves `pictureInPictureActive` alone during the load, so a next episode that starts in the background keeps its picture. If you close the window instead, set the flag to false yourself.
- iOS ignores `stopPictureInPicture()` while the app is in the background (iPhone, iOS 27). To close your own controller's window there, also set its `contentSource` to nil.
- After a native session the old picture stays in the window, muted, until the next session has a picture or its load fails (AE#1334). Swap the source by then, afterwards the old player is torn down and iOS closes a window that still shows it.
- Sometimes no new `softwarePiPSource` arrives: the load failed, or the title plays on the native or audio route. On the native route, give your controller a content source with `nativePlayerLayer`. Otherwise close the window and set the flag to false.
- A final `stop()` of a software session resets the flag for both kinds of host, also when the load after it failed or was still opening. Close your own controller at that point.

**Layer geometry.** While `pictureInPictureActive`, a bound `AetherPlayerView` sizes the display layer to the picture's rectangle for the active `videoGravity`. The PiP window copies the layer's own geometry, so this shapes the window.

- `resizeAspect` and `resize`: the aspect-fit rectangle.
- `resizeAspectFill`: the larger aspect-fill rectangle, clipped by the view.
- Afterwards it restores the full-view frame. A gravity change during PiP is applied at once.
- A host that mounts `softwarePiPSource.layer` in its own view must size the layer to the picture itself.

**Custom subtitle overlays in software PiP.** By default, `SubtitleFrameCompositor` draws active cues into software-path frames using CoreText and `SubtitleCaptionStyle` while `pictureInPictureActive` is true. A host that renders its own subtitles (for example with `libass` or custom styling) can supply a `SubtitleFrameOverlayProvider` through `subtitleFrameOverlayProvider`:

- While `subtitleFrameOverlayProvider` is non-nil and `pictureInPictureActive` is true, the compositor calls the provider on the video render thread with `(ptsSeconds, frameSize, hasCachedOverlay)`. `ptsSeconds` is on the raw source axis; `softwareSubtitleDelaySeconds` is not applied. `frameSize` is the coded pixel size before the pixel aspect ratio is applied, so on anamorphic video (such as a DVD) an overlay drawn for square pixels is stretched along with the picture.
- Return `SubtitleFrameOverlayResult.none` for zero-copy passthrough, `.unchanged` to reuse the compositor's cached overlay when `hasCachedOverlay` is true, or `.image(CGImage)` to composite a premultiplied-RGBA overlay and cache it. An image whose dimensions differ from `frameSize` is stretched to `frameSize` (x and y scaled independently).
- `hasCachedOverlay` is false on the first frame, after `.none`, after a frame-size change, after `invalidateSubtitleFrameOverlay()`, and after a session rebuild. Return `.image` (or `.none`) whenever it is false.
- Call `invalidateSubtitleFrameOverlay()` when host-side subtitle styling, delay, track selection, or fonts change so the next frame re-renders.
- `subtitleFrameOverlayProvider` persists across `load()`, `reloadAtCurrentPosition()`, and `stop()` until set back to nil. IPT frames (Dolby Vision Profile 5 and AV1 10.0) always pass through without calling the provider.
- On iOS (excluding Mac Catalyst), compositing switches to a CPU `CIContext` while the app is in the background so PiP frames do not submit Metal GPU work.

**macOS.**

- The bound view also follows the system PiP window. It finds it through public AppKit: a new visible panel with the picture's aspect, when exactly one matches. The search stops after a few seconds. It runs again when the window goes away, or when the picture's aspect changes while no window was found.
- The layer is laid out at the window's size, so the layer's own `videoGravity` fits the picture. A window matched under a known aspect is kept through later aspect changes until PiP ends, and the layout follows its size as the window resizes to the new picture. Without a match, the picture-shaped layout stays.
- Clear `pictureInPictureActive` in `willStop`. Clearing it restores the full-view layout, and when that lands during the window's teardown (`didStop`), Apple's `PIPAgent` process crashes while it frees the window (AE#1201: 7 of 7 runs on macOS 27.0 with a host window larger than the PiP window, none in 14 runs with `willStop`). The native route does not crash either way.
- The system draws an opaque bar over the top of that window for sample-buffer sources, covering part of the picture. There is no public API to remove it or read its height (FB22411168).

### Upscale status

`$activeUpscale` is published on the first upscaled frame, not when the load decides the route. nil while no stage runs, and cleared with the session.

- **Republished with `degraded` true, `scaler` `.lanczos` and `mlScale` nil** when an automatic stage keeps overrunning its frame budget. It drops the VideoToolbox pass and carries on with Lanczos alone, from the source to the same `targetSize`.
  - The overrun is remembered for the process. A stage built later, whose VideoToolbox output is at least that large at a frame interval at least as short, starts with Lanczos alone and `degraded` true. It logs `[Upscale] starting with Lanczos alone: ...`.
- **Republished with `degraded` true and `mlScale` nil** when the VideoToolbox pass fails three times in a row: the stage carries on with Lanczos alone, from the source to the same `targetSize`. If the pass never delivered a frame, the device is taken to refuse it (an A12 Apple TV on tvOS 27.2 reports support and fails every pass), and later loads in the process plan without it.
- **Republished with `disabledReason` set** if the stage cannot be built, or switches itself off: after repeated failures, or a sustained overrun when it has nothing left to drop. Frames are then delivered as decoded.
- **Republished with `window` set** while a fill zoom makes the stage scale only the visible part of the picture (see [Filling past bars in the picture](#filling-past-bars-in-the-picture)). `scaler` then reads `.lanczos` and `targetSize` is that part's size on screen. When the zoom ends, `window` is nil again and the whole frame's plan comes back. This is not a degradation: `degraded` does not change.

### Picture processing status

`$activeVideoProcessing` is published on the first processed frame, not when the load decides the route. nil while no processing runs, and cleared with the session.

- It names the stages that run (`.toneMap`), the source peak the tone map starts from and which value set it (`sourcePeak`: `.mastering`, or `.maxCLL` when that is lower), and the target.
- The source peak is the frame's own: a frame whose HDR10 metadata differs from the container's rebuilds the curve, logged as `[VideoProcessing] chain rebuilt ...`, and the status is republished with the new peak.
- **Republished with `disabledReason` set** when the processing switches itself off (see [`videoProcessing`](#videoprocessing)). Frames are then delivered as decoded.

### Background behaviour

In the background the engine keeps a session only while something is still playing or showing. Everything else is released before the app can be suspended, and `needsForegroundVideoRestore` turns true.

**What keeps a session in the background (iOS):**

- Audio-only sessions, always.
- A playing native video, for its audio, while `backgroundPlaybackEnabled` is on (AE#1080).
- A playing software session, in audio-only mode, when it renders audio of its own.
- An active PiP window.
- A paused video, only with `retainsVideoPipelineWhenBackgrounded` (below).

On tvOS only a PiP window (and the retention opt-in) keeps a video session; everything else is released at once.

**Mac Catalyst releases nothing.** A Mac does not suspend a hidden app, so the engine keeps the session there, as it does on macOS. A playing title also keeps playing while the app is hidden (Cmd-H), with `backgroundPlaybackEnabled` on or off, so the option has no effect there. To stop playback then, call `stop()` or `pause()` yourself. Closing the only window ended our test app altogether, and playback with it. An app with several windows keeps running, so call `stop()` when the player's window closes.

**Closing the PiP window in the background counts as well (AE#1372).** AVKit pauses the player just before the window goes, while `pictureInPictureActive` is still true. The engine decides again when the host clears the flag, on iOS and tvOS. A paused video then gets its grace window (iOS) or is released (tvOS). On iOS, one that is still playing follows the rules above: it keeps playing for its audio while `backgroundPlaybackEnabled` is on.

**A pause is a pause, whoever made it.** A paused video in the background is released after the grace window (`backgroundTeardownGraceSeconds`, 15 s by default). That holds for `pause()`, and also for a pause the system makes without the engine: AVPlayer pausing when AirPods are taken out, AVKit pausing from its own controls.

**Loads and seeks wait.** A decision that falls into a `load()` or seek is made when it returns, never under it. That includes a pause pressed during a load, and a load the host starts in the background (next-episode autoplay, a playlist advance).

**A load while a video plays in the background keeps it playing (AE#1217).** A host that loads the next title in the background (an episode autoplay, a playlist advance, a new cast) gets the item handover a PiP window gets: the playing item stays attached until the new one replaces it. Before, the load paused and emptied the player, the app was no longer playing, and iOS refused every start of the new item (`SetRateFailed`), on AirPlay and off it.

**The loopback server after a suspension (AE#1217, iOS and tvOS).** The system reclaims the sockets of an app it suspends, the native session's loopback listener included. On tvOS this concerns the sessions kept there: a native session with an active PiP window while `backgroundPlaybackEnabled` is on, and a paused session kept with `retainsVideoPipelineWhenBackgrounded`. The others are released before the app is suspended. On `willEnterForeground`, and before an AirPlay item swap, the engine binds the same port again, so the URLs AVPlayer and a receiver hold stay valid. When the port is taken, the session reloads at its position on a new server. A dead listener used to show up as `-1004` on return.

The engine finds a dead listener by connecting to its own port (AE#1373). It asks the same before it reloads a stalled or dead item, so a listener lost at any other time is replaced too. How that works is in [architecture-native.md](architecture-native.md#the-loopback-listener-after-a-suspension).

**Phone calls and Siri.** A pause from an interruption is a pause like any other, so a paused video in the background is released after the grace window.

- A native item that dies around the stop is replaced as usual, but the fresh one stays paused until the resume or a play press. The same goes for unplugged headphones (AE#1427).
- When the interruption ends inside that window and the system grants `.shouldResume`, the session resumes, native video in the background included.
- A longer call finds the session released. It stays paused, and `needsForegroundVideoRestore` is true as after any background teardown.
- With `backgroundPlaybackEnabled` off, the end of an interruption never restarts a video in the background.
- On tvOS a video session is released at background entry, interruption or not.
- Removing headphones, AirPods or another private output during the interruption cancels the resume, so the film does not come back on the speaker.
- On tvOS an HDMI output that goes away also begins an interruption, and the system sends no end for it. The engine ends it when the output is back: a session that was playing resumes, one the viewer paused stays paused. If a call or another app interrupts meanwhile, the engine waits for the end of that interruption.

#### Letting the engine restore the video

With `automaticallyRestoresForegroundVideo = true` the engine rebuilds a released session itself (AE#1486).

- When the app comes back, the session is rebuilt paused at its position. Live rejoins at the live edge.
- A `play()` or `seek(to:)` on a released session rebuilds it first and is then carried out. That covers the engine's own remote commands. `play()` returns at once, `seek(to:)` when it has landed.
- Of several seeks made while the session is being rebuilt, the last one counts. A load of another item drops them.
- In the background a `play()` or a seek, from the lock screen for example, rebuilds the session only on iOS with `backgroundPlaybackEnabled` on. Otherwise the policy would release it again.
- A forward-only custom source cannot be reopened, and neither can a live playlist the engine moved onto its own ingest. Such a session is left alone and `needsForegroundVideoRestore` stays true, so the host loads again.
- A rebuild that fails shows in `state` and `errorInfo`, like any failed load.
- Leave it off when the host restores by itself, for example with `reloadAtCurrentPosition(applying:)` and a fresh token.

**`retainsVideoPipelineWhenBackgrounded`** (default false; set before backgrounding):

- By opting in, the host accepts that decoder sessions the system invalidated can still need `reloadAtCurrentPosition()`. In return it saves a rebuild when the pipeline survives.
- It does not enable background playback. A retained session that resumes while still in the background gets the playing-session policy at that point: teardown with background playback off, software audio-only.
- A seek or reload started from the retained pause postpones that decision until it settles, including a Play request that arrives meanwhile. A reload that stays paused keeps the retention.
- On play, failed software video queues are flushed before the feeder wakes; healthy buffered frames stay.

## Now Playing and the audio session

The engine can own the system Now-Playing card (lock screen, Control Center, the Apple TV overlay, the Mac's Now Playing widget) and the transport commands behind it, on every host and every platform. Each route is a separate opt-in; otherwise a host that builds its own card would get a second one.

| Symbol | Notes |
| --- | --- |
| `ownsAudioNowPlaying` | Card and commands for audio-only sessions, on both audio hosts. Off by default. See [Where the engine publishes](#where-the-engine-publishes). |
| `ownsVideoNowPlayingSession` | Card for the native **video** path. Off by default, on purpose: an `AVPlayerViewController` host already gets this from AVKit, and opting in costs it AVKit's card, its `externalMetadata` and its transport commands. Read at host creation, so set it before `load()`. |
| `ownsVideoNowPlayingCommands` | With `ownsVideoNowPlayingSession`, the engine also answers the transport commands for native video. Off by default, so hosts that register their own on `videoNowPlayingSession.remoteCommandCenter` keep working. |
| `ownsSoftwareNowPlaying`, `softwareNowPlayingActive` | Card and commands for the software host. See [Now Playing on the software host](#now-playing-on-the-software-host). |
| `remoteSkipInterval` | Skip distance (default 10 s) on every route the engine answers commands for. |
| `setNowPlayingInfo(_:)` | The item's identity (title, artist, album, artwork) for whichever route `load()` picks, on every platform. Elapsed, rate and duration come from the host; do not stage them. Pass an empty dictionary to clear. |
| `setNowPlayingMetadata(_:)` | The same from a `MediaMetadata`: title, artist, album and cover bytes (AE#1488). The texts are staged at once, the cover is decoded off the main thread and follows. A newer call or `stop()` drops a cover still on its way. nil clears. |
| `setVideoNowPlayingInfo(_:)`, `setAudioNowPlayingInfo(_:)` | The same, for the video or the audio routes only. The video identity is cleared by `stop()`, the audio one is not. |
| `setNowPlayingTrackCommands(next:previous:)` | Next and previous track handlers (a playlist or an album queue). nil for a direction that does not exist right now. While either is set the card shows track buttons instead of the skip pair. |
| `nowPlayingCommandInterceptor` | Optional. Sees every remote command first (a `NowPlayingRemoteCommand`: play, pause, toggle, skip, change position, next, previous); return true when the host handled it. Use it for commands whose meaning depends on host state, such as play after the end of an item. A skip or position change it leaves to the engine shows up in `seekEvents` with origin `.remoteCommand`, so a host that only wants to know about remote skips does not need to intercept them. |
| `claimNowPlaying()` | Hands the shared surface to this engine when several engines publish there. See [Several engines in one process](#several-engines-in-one-process). |
| `videoNowPlayingSession`, `audioNowPlayingSession` | The `MPNowPlayingSession` of the native video host and of the AVPlayer audio host. Declared on iOS, tvOS and visionOS only: a macOS host does not see these two members. nil on the software and FFmpeg hosts, and with no host. |
| `setExternalMetadata(_:)` | AVKit's on-screen info pane on the video path. Also the base identity of a card the engine publishes on the shared center. Safe before `load()`; replayed at host creation. |
| `deactivatesAudioSessionOnStop` | Off by default. See [The audio session](#the-audio-session). |
| `rendererAudioSessionActivationEnabled` | Default `true`. See [Host-managed renderer audio activation](#host-managed-renderer-audio-activation). |
| `nativeAudioSessionActivationEnabled` | Default `false`. Turn on for a host on the bare player layer. See [Native activation for hosts on the bare player layer](#native-activation-for-hosts-on-the-bare-player-layer-ae1110). |
| `logTag` | A short name for this instance (`tile2`), carried by the `[SharedOutput]` lines and by a `[AetherEngine:<tag>] state=` line per transition. On a host that runs several engines at once, set it on every engine before `load()` (the tag is captured when the engine joins). |

A host that opts into everything needs no MediaPlayer code of its own:

```swift
engine.ownsAudioNowPlaying = true
engine.ownsSoftwareNowPlaying = true
engine.ownsVideoNowPlayingSession = true      // not with AVPlayerViewController
engine.ownsVideoNowPlayingCommands = true
engine.setNowPlayingInfo([
    MPMediaItemPropertyTitle: title,
    MPMediaItemPropertyArtist: artist,
    MPMediaItemPropertyArtwork: artwork,      // decoded up front, @Sendable request handler
])
engine.setNowPlayingTrackCommands(next: hasNext ? { queue.next() } : nil,
                                  previous: hasPrevious ? { queue.previous() } : nil)
try await engine.load(url: url)
```

**Do not write `MPNowPlayingInfoCenter` yourself on native video on tvOS 26.** Manual writes race the HLS-loopback path inside `libdispatch`.

- An `AVPlayerViewController` with its standard transport bar needs nothing: AVKit publishes the card through its private MediaRemote registration.
- A custom transport sets `ownsVideoNowPlayingSession` (and `ownsVideoNowPlayingCommands`) instead. The native host then binds its `MPNowPlayingSession` to the player, replays the identity from `setNowPlayingInfo(_:)` onto every fresh `AVPlayerItem`, and lets the session publish elapsed time, rate and duration. So nothing writes `MPNowPlayingInfoCenter.default().nowPlayingInfo` on this path.
- Never set the flag under AVKit. Two owners leave a half-working card: an empty identity replaces AVKit's, and remote commands go to a session with no handlers.

### Where the engine publishes

| Host | iOS, tvOS, visionOS | macOS |
| --- | --- | --- |
| Native video (`NativeAVPlayerHost`) | The host's `MPNowPlayingSession` publishes the card; with `ownsVideoNowPlayingCommands` the engine binds the commands on the session's center. | No session exists and a bare `AVPlayer` publishes nothing, so the engine writes the shared info center (commands with `ownsVideoNowPlayingCommands`). |
| AVPlayer audio (`AudioAVPlayerHost`) | The host's session publishes the card; with `ownsAudioNowPlaying` the engine binds the commands on its center. | Shared centers, card and commands. |
| FFmpeg audio (`AudioPlaybackHost`) | Shared centers, card and commands. | Same. |
| Software video (`SoftwarePlaybackHost`) | Shared centers, card and commands. | Same. |

On the shared centers the card is republished on state, rate, duration and buffering changes, and on a clock jump. In between, the system extrapolates elapsed time.

- A remote play reactivates the audio session first (iOS and tvOS, unless `rendererAudioSessionActivationEnabled` is off). The system may have deactivated it during the pause, and a player resumed on an inactive session stays silent.
- Every command the engine receives logs a `[NowPlaying] remote command` line.
- On tvOS a `pause` that arrives while the engine is paused and the Atmos activator's silent stream still plays (its 60 s pause grace) is performed as `play`, and `nowPlayingCommandInterceptor` sees it as `.play`. tvOS sends the remote's Play/Pause button as `pause` while the app plays audio, and that stream counts, so this is the press that should resume (AE#1284). The same goes for a bitstream title for the whole pause, because its audio output keeps running.
- Between two items (the next track, a reload) the card stays on the shared center until the next item publishes over it, so it does not blink out. `stop()` clears it, and so does a load on a route the engine does not own.

**`audioNowPlayingSession` on the two audio-only hosts.**

- The AVPlayer host (`AudioAVPlayerHost`) always owns its session on iOS, tvOS and visionOS (there is no AVKit alternative there).
- The FFmpeg host (`AudioPlaybackHost`) has no session, so the property is nil there. With `ownsAudioNowPlaying` the engine publishes for it; without, the host drives Now Playing through the shared centers.
- The FFmpeg host serves: codecs off the AVPlayer whitelist, a custom `IOReader`, a FLAC under CoreMedia's block-size minimum, a FLAC whose frames are smaller than its `STREAMINFO` declares, any raw `.flac` file, and `preferredDecodePath = .software`.

### Several engines in one process

The shared centers exist once per process. Two engines publishing there at once would overwrite each other's card and both answer every command, so a toggle would fire twice and cancel itself. The engine that claimed last holds the surface:

- An engine claims when it starts playing, and when the host calls `claimNowPlaying()` (a player window becoming key, for instance).
- An engine whose route starts while another holds the surface waits behind it.
- When the holder stops, the most recent claimant still waiting takes over.

Routes published through an `MPNowPlayingSession` take no part: the system arbitrates between sessions, and each session has its own command center. A secondary `sharedOutputRole` never publishes at all.

### Now Playing on the software host

`ownsSoftwareNowPlaying` opts the software host (the Dolby Vision FEL route, which has no `AVPlayer`) into publishing its own Now-Playing card on the shared `MPNowPlayingInfoCenter` and serving play, pause, toggle, skip and change-position from `MPRemoteCommandCenter.shared()`.

- Off by default, and independent of `ownsVideoNowPlayingSession`, so the native path is untouched. A secondary role never takes it.
- Identity comes from `setExternalMetadata`, overlaid by `setNowPlayingInfo` (or `setVideoNowPlayingInfo`).
- The engine never fills the card from the file's own tags, which are often empty or wrong for video. A host that wants them passes them on: `engine.$metadata.compactMap { $0 }.sink { engine.setNowPlayingMetadata($0) }`. Without the `compactMap` a reload blanks the card for a moment, because it clears `metadata`.
- `softwareNowPlayingActive` is true while the engine is publishing for the software host. It turns true once the engine's command targets are on `MPRemoteCommandCenter.shared()`, so a host may replace some of them from its observer. It is false while the engine waits behind another one for the shared surface, and turns false again when it loses the surface or stops.
- To answer a command yourself, `nowPlayingCommandInterceptor` is the simpler route: it sees each command before the engine and never fights over targets.

The centers are process-wide. The engine writes `MPNowPlayingInfoCenter.default()` and registers its own targets on `MPRemoteCommandCenter.shared()`, as it does on every shared route. At stop it:

- removes only those targets
- restores each command's `isEnabled` to its value before the session; a command another owner changed meanwhile keeps that owner's `isEnabled`
- clears the info and playback state only while the center still holds what the engine last published (matched on elapsed, rate, title and duration), so a host that took over meanwhile keeps its card
- touches next and previous only while the host has handed in track handlers, so a host that registers its own keeps them

### The audio session

**When the session is declared and activated.** The engine declares the category (`.playback`, mode `.moviePlayback`) and multichannel support off the main actor at the first load in the process, once, and does not activate the session there.

- **Route-sharing policy differs by platform (#116).** tvOS declares `.longFormAudio`, iOS declares `.default`. `.longFormAudio` marks the process as a long-form audio client. That pins `AVPictureInPictureController.isPictureInPicturePossible` to false for any PiP controller a host builds around the engine's player layer, which is why iOS does not use it. Hosts do not need to re-declare the session for PiP.
- **Why not at launch (#24).** Activating at launch pins the route to whatever the HDMI link reports at that moment. With tvOS Continuous Audio Connection off, the link idles at stereo. The route would be negotiated to 2 channels and stay there, downmixing non-Atmos multichannel for the whole session.
- **Who activates.** On the native video path the host's `AVPlayerViewController` activates the session per playback. The renderer paths (software decode, audio-only) activate it themselves, off the main actor (AE#538). A host that mounts the bare `AVPlayerLayer` (`nativePlayerLayer`, `AetherPlayerSurface`) instead of an `AVPlayerViewController` turns on `nativeAudioSessionActivationEnabled`, see below.
- **When a software video load activates (AE#1099).** After the play gate, the wait for the display mode switch, and before the first `play()` or the paused mount. On the native path AVKit's player view activates at `play()` (or the engine at the same point, with `nativeAudioSessionActivationEnabled` on), so both paths now negotiate the HDMI audio link with the panel already in its new mode. Before, the software path activated before it built its host, while the panel could still be switching. The silent Atmos stream that keeps a receiver in Atmos (`AtmosOutputActivator`) starts at the same point. A track reload has no play gate and still activates before its host is built. Audio-only loads activate before their host too. A VOD load already reads and decodes during the gate (AE#800), but holds its audio in the engine until the activation, so the audio renderer still gets nothing before it.
- **Stereo from the receiver.** An AVR that caches its HDMI EDID wrongly after standby can still report 2 channels and force a downmix. Power-cycling the receiver fixes it.
- **Atmos is unaffected** either way: E-AC-3 with JOC ships as MAT 2.0 over a 2-channel carrier.
- **The eight-channel bitstream route switches the mode to `.default` (tvOS, AE#1302).** While Remote IO plays TrueHD or DTS-HD bursts over eight channels, the engine sets the mode to `.default`, whatever it was before, the host's own mode included. In movie playback mode tvOS adds Enhance Dialogue to the mix and the bursts reach the receiver as static. When the last such output stops, the engine puts the replaced mode back, but only if the mode is still `.default` then. A host that changed it meanwhile keeps its change. `AETHER_BITSTREAM_REMOTEIO_KEEP_MODE` leaves the mode alone. Details in [formats.md](formats.md#bitstream-passthrough-to-the-receiver-tvos-experimental).

**`deactivatesAudioSessionOnStop`** (off by default). The engine declares the audio-session category at the first load but never activates it on the native path. AVKit activates it per playback, and that is what lets tvOS negotiate the HDMI route (#24). So the engine never deactivates it either.

- Set it true only when the app owns the session outright. The engine then releases it on a genuine final teardown: `stop()`, never a reload, handoff or live retune.
- Final means `stop()` with its default `resetDisplayCriteria: true`, or any `stop(...)` with `finalTeardown: true`. A `stop(resetDisplayCriteria: false)` alone is a handoff and keeps the session; see [Loading](#loading).
- With several engines in one process, the last one to stop releases it. A stop while another engine is still active keeps the session and logs `[SharedOutput] ... still active, session kept`.
- The release runs shortly after `stop()` returns. You can let the engine go right away, it still happens (up to 7.85.0 it was dropped then, AE#1302).

### Host-managed renderer audio activation

`rendererAudioSessionActivationEnabled` defaults to `true`. Set it to `false` before loading when the host decides which player is audible and owns `AVAudioSession.setActive(true)` across several players.

- Software and audio-renderer loads, track reloads and interruption recovery then skip the engine's own activation and channel preference changes.
- With the engine in charge, a route change that needs fewer channels is followed at once. One that allows more is followed after 2.5 s: on an Apple TV 4K, asking for 5.1 the moment an HDMI output came back hung for 10 s and restarted the media services (AE#1521).
- The host must activate the session before audible playback.
- The first load in the process still declares the category and multichannel support, off the main thread. That declaration is shared by concurrent engines and never repeated after it succeeds, so a host that changes the mode afterwards keeps its change. The one exception is the eight-channel bitstream route, which holds `.default` while it plays (see [The audio session](#the-audio-session)).
- A session the host already put on `.playback` before that first load keeps its mode and policy.
- Native AVKit activation is unchanged.
- If the host also owns deactivation, leave `deactivatesAudioSessionOnStop` false (its default).

### Native activation for hosts on the bare player layer (AE#1110)

`nativeAudioSessionActivationEnabled` defaults to `false`. Set it to `true` before loading when the host shows the native path through the bare `AVPlayerLayer` (`AetherPlayerSurface`, `nativePlayerLayer`) instead of an `AVPlayerViewController`.

- **Why.** AVKit's player view activates the session at `play()`. Without that view the host had to activate on its own, and it had no good moment. Before `load()` is before the display mode switch, so the HDMI audio link could be negotiated mid-switch (what AE#1099 removed on the software path). A sink on `videoRoute` turning native lands after `play()` whenever the play gate does not wait.
- **When.** After the play gate and before the first `play()` or the paused mount, on a fresh native load and on an in-place native reload. That is the same point the software path uses.
- **Remote HLS bypass.** `nativeRemoteHLS` has no play gate, so the engine activates right before its `play()` or paused mount, the latest point that route has.
- **Resumes.** The end of an audio interruption, a second Play during one, and a remote Play from a pause reactivate too, since no AVKit view hands the session back.
- **What.** `setActive(true)` only, through the engine's ordered session queue. The channel count stays AVPlayer's to negotiate.
- **Hosts with `AVPlayerViewController`** leave it off. Their view already activates per playback.
- **Hosts that own activation across several players** leave it off too, like `rendererAudioSessionActivationEnabled`.

## Stills and thumbnails

Two families: cache-backed stills from the active session (no second connection), and `FrameExtractor` for stills off playback. A screenshot of the frame on screen has its own call, see [The frame on screen](#the-frame-on-screen).

### Stills from the active session

| Symbol | Notes |
| --- | --- |
| `scrubThumbnail(atSeconds:maxWidth:)` | Cache-backed still for the active session, live or VOD. Decodes bytes the session already holds, so it opens no second connection. See note 1. |
| `vodScrubThumbnail(atSeconds:maxWidth:)`, `liveScrubThumbnail(atSessionSeconds:maxWidth:)` | The two variants, for callers that know which axis they hold. See note 2. |
| `supportsCacheBackedStills` | True while the session can serve `scrubThumbnail` without a second connection. See below. |
| `scrubPreviewFrame(atSeconds:refined:maxWidth:isCancelled:)` | The timestamped form of `scrubThumbnail`. See [Timestamped scrub frames](#timestamped-scrub-frames). |
| `scrubPreviewDrawsInView`, `showScrubPreview(atSeconds:in:)`, `AetherScrubPreviewView`, `ScrubPreviewPlacement` | The scrub preview for Dolby Vision without a displayable base layer. See [Scrub previews for Dolby Vision Profile 5](#scrub-previews-for-dolby-vision-profile-5). |
| `scrubPreviewSourceGeneration` | A fresh `UUID` on every teardown, distinct across engine instances, so a host can fence a preview that resolved after its source went away. |
| `clearResidentPreviewFrames()` | Cancels in-flight resident previews and drops their cached approximations; playback media is untouched. |
| `releaseScrubPreviewDecoders()` | Closes every still decoder and returns once they are closed, the software session's own still decoder included. Playback goes on. Call it when a scrub ends. Cached stills stay. See [Memory while scrubbing](#memory-while-scrubbing). |

1. **`scrubThumbnail`** works on single-connection sources where a second demuxer is refused (debrid / torrent links, IPTV accounts capped at one request). A native session decodes from its segment cache; a software session from its packet cache (VOD, AE#605) or its DVR packet ring (live, #544). A VOD target outside what is retained returns nil, not the nearest retained frame. A still whose session ended while it decoded (a `stop()`, a new `load()`) also returns nil, so a zap never puts the old item's picture on the new timeline.
2. **The two variants** also serve software sessions. The live one reads the DVR packet ring (#544). The VOD one reads the packet cache its seeks land in (AE#605), from keyframe to target, on the same axis `seek(to:)` takes.

**`supportsCacheBackedStills`** is true for any native session, a software live session, a software VOD session reading a remote source, and one playing a local file. A local `.mpd` counts as a remote source: its media is remote. False before load.

- Show or hide the scrub-preview feature based on it. It reports capability, not whether a given frame is available. A brief nil from `scrubThumbnail` while a segment is still being produced, or for a position the cache does not hold, is expected and means "time only, no image".
- A software session playing a local file keeps no packet cache, so a `FrameExtractor` decodes its stills from the file. No connection is opened. `scrubPreviewFrame` honours `isCancelled` and the 750 ms / 900 packet bound, and reports the decoded frame's own time as `actualSeconds`. A Dolby Vision Profile 7 title shows its base layer. A file URL on a network mount opens a second file handle to that mount.
- A Dolby Vision Profile 5 / 10.0 source without the `DolbyVisionStillReshaping` trait reads false here; `scrubPreviewDrawsInView` is its preview.

### Timestamped scrub frames

`scrubPreviewFrame(atSeconds:refined:maxWidth:isCancelled:)` is for a preview that labels the frame it shows, not the position asked for.

- It reads only resident native segments or software packets. It never seeks playback, and never opens a second source.
- It returns a `ScrubFrame`: the image, the measured `actualSeconds` on the same axis `seek(to:)` takes, `refined`, and the resident `validRange` the frame's run covers.
- `refined: false` stops at the first decoded frame (cached per segment at the same width). `true` decodes toward the target. `refined` in the result means that decode reached the target, not that the two times are equal.
- Missing, cancelled, replaced or stale work returns nil.
- Decode is bounded at 750 ms and 900 packets per request.

### Memory while scrubbing

A still decoder costs memory in proportion to the video's size. On an Apple TV 4K one VideoToolbox decoder for 4K HEVC 10-bit holds 100 to 160 MB of reference frames, a 1080p one a quarter of that (AE#1059).

- The engine keeps up to six recent segments ready for stills. Their open decoders share a budget of six 1080p pictures, so a 1080p title keeps all six open and a 4K title keeps one. The others close down to their cached still, and a repeat request at the same width is still answered from that cache.
- Live and VOD sessions follow the same rules, and every still API shares the one list.
- Before a decoder opens, the older ones close, so the budget holds at the peak and not only after it.
- A resident segment's decoder closes by itself after 3 s without a request.
- Call `releaseScrubPreviewDecoders()` when the scrub ends to close the rest at once.
- A software session decodes its stills from the packet cache or the DVR ring with one decoder of its own. It opens on the first still request and stays open until the session stops or `releaseScrubPreviewDecoders()` closes it. The next still opens it again (AE#1153).

**The keyframe still ladder.** On a native VOD session, a position no resident segment covers is answered from the keyframe still ladder instead of nil. The ladder is a sparse set of keyframe stills the engine collects in the background.

- The engine builds it only while the origin is idle: no pump range open, nothing queued, no refusal in the last two minutes, at least 30 s buffered ahead, and at least 15 s into the session.
- It reads one keyframe every 2 s from the source: first one per minute across the whole title, then one every 30 s, nearest the playhead first. It uses the same per-origin request budget as the pump, so a plan that allows one connection never sees two at once.
- A ladder frame is the nearest step within 60 s (at or before the target, else after it) and is never refined. Its `actualSeconds` and `validRange` name that step's own segment, so a host can tell it from a frame at the target.
- The lookup itself never touches the source.

### Scrub previews for Dolby Vision Profile 5

**Only for a build without the `DolbyVisionStillReshaping` trait.** The trait is on by default, and then `scrubThumbnail` serves these titles like any other.

This is the scrub preview for Dolby Vision without a displayable base layer (Profile 5, AV1 Profile 10.0) on a native VOD session. Its base layer is IPT-PQ, and no system still API applies the RPU (the Dolby Vision metadata). Without the trait only the system compositor colours it right.

- `scrubPreviewDrawsInView` is true for such a session in a build without the `DolbyVisionStillReshaping` trait. With the trait, the session serves reshaped stills through `scrubThumbnail` (and the still ladder and I-frame rendition), and `scrubPreviewDrawsInView` stays false.
- `showScrubPreview(atSeconds:in:)` takes the same playlist/output seconds as `scrubThumbnail`. It cuts the keyframe that opens the plan segment holding that time into a standalone one-sample fMP4. It then shows it in the `AetherScrubPreviewView`, through that view's own muted `AVPlayer`.
- **Inside the resident window** the keyframe comes from the segment cache, with no second connection.
- **Outside it**, the engine reads that keyframe from the source with a side demuxer of its own, as the I-frame rendition reads its entries (seek to the segment's start, one packet, nothing decoded). See the note below.
- The result is a `ScrubPreviewPlacement`: `actualSeconds` of the keyframe on screen and the `validRange` of its segment.
- On one view the latest request wins. The outgoing picture stays up until the next one can be displayed (two players alternate), so a superseded or failed request leaves the previous picture.
- Call `clear()` when the preview is hidden, which releases the view's decoders.
- Measured: 26 to 45 ms from request to picture on an M1 for a new segment, 1 ms for the one already shown, and a 4K preview next to 4K Profile 5 playback on an Apple TV 4K (3rd generation) without disturbing it.
- Never attach an `AVPlayerItemVideoOutput` to a player meant to show such a picture: AVFoundation switches the Dolby Vision processing off for the layer as soon as one is attached.

**The read outside the resident window.** The engine wraps the keyframe with the session's own sample entry, `dvcC` and `colr`. The result is byte-identical to the source's keyframe, and the same picture the cache would give.

- The read is withheld wherever the I-frame rendition would be: a plan whose boundaries are not keyframes; a sequential, serial or held-connection origin; a disc; a source that cannot be reopened by URL.
- It waits out a seek or producer restart, and skips a request a newer one has superseded.
- Those cases answer nil.

### The frame on screen

`captureDisplayedFrame()` returns the frame the screen shows, at source resolution, for a screenshot button (mpv's `screenshot-raw`). It returns a `CapturedFrame`, or nil.

```swift
engine.pause()
if let frame = await engine.captureDisplayedFrame() {
    save(frame.image)                 // sRGB, 8 bits per channel, source size
}
```

**Pause first.** Paused, both paths read back the exact frame on screen. The copy and the draw into the image run off the main actor. Playing, the native path still reads the frame current at the read, and the software path decodes the frame at the playhead again, because its renderer reads back only at rate 0.

`CapturedFrame` carries three things:

- `image`: a `CGImage` in sRGB, 8 bits per channel. An HDR frame is tone-mapped by CoreGraphics. A source with non-square pixels is drawn at its display aspect: the width stays the coded width, the height follows the pixel aspect.
- `pixelBuffer`: the decoded frame at source size, in its own colour space, with its colour attachments. Use it to keep HDR or to encode the frame yourself. It is read-only, and nil when no buffer could be made for the frame. On the `.decoded` route it is 4:2:0 in 8 or 10 bits, and nil for a grey or RGB source. Up to 8.0.0 it was always nil on the `.decoded` route.
- `route`, a `FrameCaptureRoute`: `.displayed` when the frame was read back from the screen, `.decoded` when it was decoded again at the playhead.

**A screenshot that leaves the player alone.** Attaching the output can flash the picture on some devices (AE#1499, seen on an iPhone 12 Pro Max). `captureDisplayedFrame(.decodedOnly)` never attaches one and never reads the renderer. It decodes the frame at the playhead: from the segment the session holds on the native path, with a second reader of the source on the software path. `route` is always `.decoded`. It answers nil where the decode cannot run (see below) and does not fall back to the output. A live session therefore always gets nil.

**Only the sRGB picture.** `captureDisplayedFrame(output: .imageOnly)` leaves `pixelBuffer` nil. `image` is the same. On the `.decoded` route the buffer is not made at all, which saves a Dolby Vision Profile 5 frame its second conversion and any other frame a copy. A frame read off the screen takes as long as before. It combines with both policies.

**How each path reads the frame, with the default `.screenFirst`:**

| Session | Route |
| --- | --- |
| Native, not Dolby Vision | An `AVPlayerItemVideoOutput` attached for the read. About 20 ms paused, about 300 ms playing, at most 500 ms. |
| Native, Dolby Vision | Decoded from the segment the session holds. Attaching an output switches the layer's Dolby Vision processing off, so it is never attached. Profile 5 and AV1 Profile 10.0 need the `DolbyVisionStillReshaping` trait. |
| Native, external playback (AirPlay) | Decoded from the held segment. The item renders on the receiver. |
| Software, paused | The renderer's frame, copied out of its pool with the colour of the frames it was fed. While the upscaler runs, its frames are display-sized, so the frame is decoded instead. |
| Software, playing | Decoded at the playhead by a second reader of the source (`makeFrameExtractor()`). |

**What a Dolby Vision frame looks like in `pixelBuffer`.** No still format carries Dolby Vision, so it is an ordinary HDR picture:

- Profiles 7, 8 and AV1 10.1 / 10.4 give their base layer as it is, HDR10 or HLG. Profiles 8.2 and 9 have an SDR one. The RPU's per-frame mapping and an enhancement layer are not applied.
- Profile 5 and AV1 Profile 10.0 have no such base layer. The frame is reshaped with its RPU to 10-bit BT.2020 PQ, without tone mapping. That needs the `DolbyVisionStillReshaping` trait, like the still itself.

A decode route gives up after 10 s. Converting a 4K Dolby Vision Profile 5 frame takes about 0.1 s for `image` and 0.07 s for `pixelBuffer` on an M1, on all cores. Each decoded capture logs how long its steps took, for example `[FrameCapture] 3840x2160: 31 frames decoded in 700 ms, pixel buffer 60 ms, image 70 ms`. The decode starts at the keyframe before the playhead, so its share depends on where in the segment that is.

**When it returns nil:**

- Nothing is loaded, or a `load()` or `stop()` ran during the read.
- A live session that needs the decode. Only a read of the screen works live.
- A software session that needs the decode, on a source that allows no second reader.
- A native Dolby Vision title in its first second, before its first segment is written whole. Ask again.
- The decode ran past its 10 s budget.

### The video frame tap

`installVideoFrameTap(maxFPS:maxWidth:)` delivers small sRGB pictures of what is on screen while it plays (AE#1383). It is made for ambient light that follows the picture, such as Philips Hue. For one full-size picture use `captureDisplayedFrame()`.

```swift
for await frame in engine.installVideoFrameTap(maxFPS: 20, maxWidth: 64) {
    lights.update(frame.rgba, width: frame.width, height: frame.height)
}
```

A `VideoTapFrame` holds `width`, `height`, `rgba` and `presentationTime` (on the axis of `sourceTime`). `rgba` is tightly packed, four bytes per pixel, rows from top to bottom, the fourth byte always 255. The height follows the display aspect, and a [declared picture area](#declaring-the-picture-area-to-avkit) is cropped to, so its bars are not in the picture. HDR10 and HLG are tone-mapped. Subtitles the host draws are not in the picture.

**Timing.** Each frame arrives when it is shown. The software path decodes ahead, so the engine holds its small copies back until the clock reaches them.

**What the host must do:**

- Install the tap again for the next session. Like the audio tap it belongs to its session: `load()`, `stop()` and a session-preserving reload (an audio-track switch, for example) finish the stream.
- Wait for that session first. The stream ends when the old session goes, and an install made before the new one exists finishes at once. Install when `$isSessionReady` turns true: it goes false with every rebuild and comes back with the new session.
- Watch `$videoFrameTapState` to know when to set the lights to neutral. While the tap cannot read the picture, the stream stays open and silent.

| `videoFrameTapState` | Meaning |
| --- | --- |
| `.off` | No tap, or its stream has ended. |
| `.active` | Frames are delivered. |
| `.suspended(.notPlaying)` | Paused, seeking, buffering or ended. |
| `.suspended(.background)`, `.suspended(.pictureInPicture)`, `.suspended(.externalPlayback)` | The picture is not on this screen, or not in the app. |
| `.suspended(.dolbyVision)` | No frames for this title, see below. |
| `.suspended(.formatPending)` | Remote HLS whose dynamic range AVPlayer has not reported yet. |

`removeVideoFrameTap()` takes the tap off and finishes the stream. Ending the task that reads it does the same.

**Dolby Vision.** On the native path a Dolby Vision title delivers nothing. Reading its frames needs an `AVPlayerItemVideoOutput`, and attaching one switches the layer's Dolby Vision processing off. A second decode beside playback would avoid that, but costs too much on older devices. On the software path, profiles with a normal HDR10, HLG or SDR base layer deliver that base layer. Profile 5, 20 and AV1 Profile 10 deliver nothing.

**Limits.** `maxFPS` is clamped to 1...60 and `maxWidth` to 1...512. The stream keeps only the newest frame, so a slow consumer loses frames and never slows playback down. Without a tap nothing is attached or copied. With one, a 1080p HDR10 title at 20 fps cost about 8 % of one core on an M1 (release build).

### `FrameExtractor`

`FrameExtractor` is an `actor` that takes stills off playback: `thumbnail(at:maxWidth:)`, `preview(at:maxWidth:)`, `snapshot(at:maxSize:)`, `prewarm()`, `shutdown()`. Create it over a URL with `init(url:httpHeaders:selectTitleID:yieldWhile:)` or over an `IOReader` with `init(reader:formatHint:selectTitleID:yieldWhile:)`. On a disc source (an ISO, a `DiscDirectoryReader` folder), `selectTitleID` picks the title the stills come from; nil is the main title. It opens its own demuxer, so it needs a source that tolerates a second connection.

It never touches the playback pipeline, the HLS loopback server or the engine's shared state, so a scrub-preview decode cannot disturb the frame on screen.

- `makeFrameExtractor()` builds one for the loaded session. It is nil when nothing is loaded, or when a custom reader cannot give an independent clone.
- On a disc it follows the title playing when it is built, for a URL and a custom reader alike. After `selectTitle(id:)`, build a new one.
- The engine does not retain it, so the caller owns its lifecycle.
- `makeFrameExtractor(url:httpHeaders:)` takes a URL you choose, for example the original file beside a transcode. When it is the loaded URL with the same headers, it reuses the bytes of a session with [`sharesSourceBytes`](#sharessourcebytes).
- For an item with no session (a Recents row), create one directly.

```swift
let frames = engine.makeFrameExtractor()           // nil if nothing is loaded
// or, for an arbitrary item:
let frames = FrameExtractor(url: url, httpHeaders: headers)

await frames.prewarm()                             // optional: hide the cold start at gesture begin
let preview = await frames.thumbnail(at: 612.0)    // CGImage?, nearest keyframe
let still   = await frames.snapshot(at: 612.0)     // CGImage?, frame-accurate
await frames.shutdown()                            // prompt teardown of the decode context
```

**Lifecycle.**

- Blocking FFmpeg work runs on a dedicated serial queue, never on the cooperative thread pool.
- The decode context opens lazily on first use; `prewarm()` opens it early.
- Results land in a bounded LRU cache, thumbnails bucketed by second.
- After 10 s idle the context closes and the cache drops. The next request reopens lazily.
- An open that fails because of the source itself (no video stream, no codec parameters, no decoder for the video codec) is not retried. Every later request returns nil without reading the source again, for the life of the extractor. Other open failures, such as a refused or dropped connection, are retried on the next request.
- Such a failure counts as final only when the stream analysis ran to its end or to its size or time limit. If a read error or a stop cut it short, the next request tries again.
- `shutdown()` is the explicit, permanent teardown.

| Method (`FrameMode`) | What it returns |
| --- | --- |
| `thumbnail(at:maxWidth:)` (`FrameMode.thumbnail`) | The nearest keyframe, no forward decode, scaled to `maxWidth` (default 320). For scrub previews and Recents lists. |
| `preview(at:maxWidth:)` (`FrameMode.preview`) | Decodes forward to the requested time at `maxWidth`. |
| `snapshot(at:maxSize:)` (`FrameMode.snapshot`) | Decodes forward to the exact time, at native or `maxSize`-bounded dimensions. For user-triggered stills. |

- `maxSize` bounds apply after sample-aspect correction, so anamorphic stills fit both dimensions. HDR tone mapping uses the same square-pixel dimensions and native-width cap as SDR.
- Preview and snapshot decoding keep full reconstruction and bicubic scaling (HDR tone mapping included; the `DolbyVisionStillReshaping` converter still samples nearest-neighbour).
- Cache entries include the requested dimensions, so one extractor may serve several sizes. Thumbnails reuse their position bucket. Previews (with their own cache, bounded by count) and snapshots reuse only an identical requested time, so requests for neighbouring frames stay distinct.
- A preview or snapshot up to 2 s after the one before it, in the same mode, keeps decoding from where that one stopped instead of seeking back to the keyframe. A request that lands on the frame handed out last gets that frame again without a decode. This is what makes a slow scrub cheap: each step decodes only the frames between the two positions. Stepping backwards, changing mode or a longer jump seeks as before, and the result is the same frame either way.
- On uncached requests, previews step aside while `yieldWhile` reports that playback is starving. A newer extraction or `shutdown()` cancels them.
- This API uses the ordinary extraction cancellation and HTTP read timeouts. When the caller needs a total deadline of its own, use `boundedSnapshot`.

**`boundedSnapshot(at:maxSize:limits:cancellation:)`** is the single-use form. One `ProbeLimits` / `ProbeCancellation` budget from the caller covers open, stream analysis, seek and decode, a stalled HTTP header included. The result is a `BoundedStillFrame`. Use a fresh extractor: an already-open context is refused, not charged to the budget. The context closes on every outcome.

**One current request per extractor.** `FrameExtractor.thumbnail`, `preview`, `snapshot`, `boundedSnapshot` and resident previews share one current request per extractor.

- A valid request supersedes an older decode, even when the newer result is cached or yields to playback.
- Cancelling its awaiting Task cancels that request. A cancelled or superseded request returns nil instead of publishing a late image.
- Requests with invalid timestamps, and already-cancelled requests, do not replace another caller's work.
- Replacement across modes is intentional: even a cached ordinary or resident preview cancels an in-flight `boundedSnapshot` and the caller's `ProbeCancellation`. Use separate extractors for independent concurrent requests.
- Cancellation is checked between decode steps; a source read already in flight still runs to its normal timeout. For an explicit total deadline, use `boundedSnapshot`.
- After a cancellation or a yield to playback, idle cleanup of an opened context is still scheduled. A superseded completion cannot reset the newer request's idle timer.

## Certificate trust

Self-hosted media servers often sit behind a self-signed or private-CA certificate. URLSession refuses such a certificate; the network code inside the demuxer, which the engine replaced, never did. So a host whose own API layer bypasses trust ends up split: browsing works, and every engine fetch fails its handshake before a byte is read.

| Symbol | Notes |
| --- | --- |
| `EngineTLS` | Trust policy for the engine's outbound HTTP connections. Off by default: no evaluator is set and every challenge keeps the system's default handling. |
| `EngineTLS.serverTrustEvaluator` | `(@Sendable (URLProtectionSpace) -> Bool)?`, asked per challenge about the origin the challenge came from. nil, the default, keeps default handling everywhere. See the note below. |

**`serverTrustEvaluator`** is read per challenge, so replacing it applies from the next connection without rebuilding sessions. It is called off the main actor, from whichever queue raised the challenge, so it must be thread-safe.

```swift
EngineTLS.serverTrustEvaluator = { $0.host == "media.lan" }
```

It is a per-origin closure, not a flag. A host often has a LAN address behind a private certificate and a WAN address with a real one, and accepting the first must not quietly relax the second. A host that pins an SPKI hash reads the protection space and decides. Returning true for everything is the blunt version, in one line.

**Coverage.** This governs the sessions the engine owns. It also covers the one route where AVPlayer does its own networking. On native remote HLS the origin URL would go to `AVURLAsset`, which asks no delegate about the certificate and which an ATS exception does not reach. So the engine puts a loopback relay in front of the origin and makes the request itself.

- That happens only for an origin the system actually refuses. One handshake decides: an origin the system trusts is one AVPlayer reaches on its own.
- Media is relayed as it arrives, not read whole, so the player's first byte and its throughput estimate are the origin's, not the loopback's.
- Nothing about this is configurable: setting an evaluator is the whole opt-in.

A certificate the host does not accept still reaches the host as `PlaybackErrorKind.sourceCertificateRejected`, not as unreadable media, on the relayed route too.

## Network service type

`EngineNetwork.networkServiceType` marks the engine's own network traffic with a service type (AE#1352). A host sets that on its own sessions with `URLSessionConfiguration.networkServiceType`, but the engine builds its sessions itself.

```swift
EngineNetwork.networkServiceType = .avStreaming     // before load()
```

- `.default` is the default and leaves every session as it was. The type is Foundation's `NSURLRequest.NetworkServiceType`, so any of its values works.
- It covers every session the engine builds: media, playlists, sidecar subtitles, probes and prewarms. The host's own sessions (library API, artwork, downloads) are not touched.
- It is read when a session is built, by the same rules as the [proxy list](#proxy-configurations). A change applies from the next `load`. A reader that is already open keeps the service type it was opened with, but a fetch that builds a session each time, such as the reconnect of a forward-only download, uses the new value. Every change rebuilds the process-wide sessions; setting the value it already has does nothing. It can be set from any thread.
- **It is a hint, not a reservation.** The system marks what this device sends. For a download that is the request and the acknowledgements, not the media coming from the server. Whether that helps when another app is using the connection has not been measured. What reaches the socket has, see [measurements.md](measurements.md#what-the-network-service-type-changes-on-a-socket).
- **AVPlayer's own requests are not covered.** On native remote HLS and native audio-only playback of a remote file, AVPlayer fetches the URL itself. When the engine's loopback relay is mounted (for a proxy list or [certificate trust](#certificate-trust)), the relay's requests to the origin do carry the type.

## Proxy configurations

A host that sends one source through a SOCKS5 or HTTP CONNECT endpoint sets that on its own sessions with `URLSessionConfiguration.proxyConfigurations`. The typical case is a media server at home, reached through a tunnel that lives inside the app's process. The engine builds its sessions itself, so the host hands the same list to the engine (AE#1196).

| Symbol | Notes |
| --- | --- |
| `EngineNetwork` | Network settings for the engine's outbound HTTP connections: this list and the [network service type](#network-service-type). Off by default: the list is empty and no session is touched. |
| `EngineNetwork.proxyConfigurations` | `[ProxyConfiguration]` (Network.framework), put on every session the engine builds. Empty, the default, is exactly the behaviour without it. See the notes below. |
| `AetherEngineError.proxiedOriginRelayUnavailable` | Thrown by a native remote HLS load when the list covers the origin and the local relay could not start. See *AVPlayer* below. |

```swift
var home = ProxyConfiguration(socksv5Proxy: .hostPort(host: "127.0.0.1", port: tunnelPort))
home.matchDomains = ["media.example"]          // only this source
EngineNetwork.proxyConfigurations = [home]     // before load()
```

**Engine-wide, scoped by the configurations.** The list is not a `LoadOptions` field: several of the engine's sessions are process-wide, and some fetches run before a load exists (a prewarm, a sidecar). One source is singled out with `ProxyConfiguration.matchDomains` and `excludedDomains`, which the system reads as follows (measured, see [measurements.md](measurements.md#which-hosts-a-proxy-configuration-takes)):

- A configuration with no `matchDomains` takes every host. With some, it takes a host that equals an entry or is a subdomain of one. `excludedDomains` takes hosts out again.
- A host outside `matchDomains` is fetched **directly**. That includes a host a redirect or a playlist names, so a source whose media sits on another domain needs that domain in the list too.
- A request to the machine itself (`localhost`, `127.0.0.1`) never goes to a proxy.

**When a change applies.** The list is read when a network session is built, so a change applies from the next `load`.

- A reader that is already open keeps the proxy list it was opened with, also when it moves to a new connection. Requests in flight finish where they started.
- Some fetches take a session each time they run, and read the list as it stands at that moment: a reconnect of the forward-only download (a source that cannot seek) or of [`heldSourceConnection`](#heldsourceconnection), a live subtitle rendition poll, a sidecar download and a carriage probe.
- Every set of the list rebuilds the engine's process-wide sessions, and their open connections go with them. Set it when it changes, not before every load.
- Anything that opens the source again reads the list again: `reloadAtCurrentPosition`, an audio track switch that rebuilds the session, a live reopen. So set the list before the load it is meant for and leave it alone while that item plays.
- It can be set from any thread.
- Build a new `ProxyConfiguration` for every change and set the list again. A copy of a `ProxyConfiguration` shares its state with the original (measured), so editing one that was handed over would change the engine's sessions with no new session being built.

**The engine does not touch the configurations.** `allowFailover` stays what the host set. False, the system's default, fails a request whose proxy is unreachable rather than sending it directly, and the load then fails with the usual network error. Credentials are the host's `applyCredential`. Names are resolved at the proxy.

**AVPlayer.** AVPlayer takes no proxy configuration, so the engine never hands it a URL the list covers:

- On native remote HLS the engine puts its loopback relay in front of the origin, the one [certificate trust](#certificate-trust) uses, and fetches playlists, keys and segments on a session that carries the list.
- That happens for every remote origin while the list holds anything, not only for a covered one. A playlist or a redirect can lead from an uncovered host to a covered one, and AVPlayer would fetch that one past the proxy. The relay's session still fetches an uncovered host directly. Only a source on this machine (`localhost`, `127.0.0.1`) goes to AVPlayer as before.
- If that relay cannot start, the load throws `AetherEngineError.proxiedOriginRelayUnavailable`. It does not fall back to the origin URL.
- A remote audio-only source is decoded by libavcodec while the list holds anything, not by AVPlayer, so its bytes come through the engine's sessions. A redirect to a covered host is the reason here too.

**What it covers.** Every HTTP session the engine owns, [`heldSourceConnection`](#heldsourceconnection) and the other stream-task transports included. It does not cover a custom `IOReader`, which does its own I/O, or the SMB reader.

## Diagnostics

| Symbol | Notes |
| --- | --- |
| `AetherEngine.version` | The engine release this source descends from, as the string a published tag carries. See note 1. |
| `diagnostics.liveTelemetry` | 1 Hz `LiveTelemetry?` snapshot while playing or paused, nil while idle. See [Live telemetry](#live-telemetry). |
| `LiveTelemetry.softwareCacheSeekHits`, `softwareCacheSeekMisses`, `softwareCacheSourceEpoch` | Optional cumulative counters of the software-VOD packet cache. `nil` on other paths. See note 2. |
| `LiveTelemetry.objectAudio` | An `ObjectAudioActivity` while `objectAudioRendering` plays TrueHD Atmos or DTS:X. See [Live telemetry](#live-telemetry). |
| `diagnostics.sessionCacheStatus` | The VOD session cache's budget and state. See [Session cache budget and status](#session-cache-budget-and-status). |
| `EngineLog.handler` | Mirror every info-level line into a host capture path. Fires on whatever thread emitted the line, so it must be thread-safe and non-blocking. |
| `EngineLog.structuredHandler` | `handler` with each line's `Category` and `Level` passed along (AE#897). For a log viewer that files or filters lines by subsystem. See note 3. |
| `EngineLog.subsystem`, `EngineLog.Category` | `de.superuser404.AetherEngine`, one category per subsystem: `engine`, `ffmpeg`, `session`, `muxer`, `demux`, `hls.server`, `audio.bridge`, `sw.playback`, `scrub`. These are the raw values Console.app filters on. In Swift, three cases are spelled differently: `.hlsServer`, `.audioBridge`, `.swPlayback`. |
| `EngineLog.Level` | `.info` reaches os_log and the host handler. `.verbose` is a per-segment trace and reaches os_log's debug level **only**, never the handler, so a mirrored stream stays readable. Read the verbose lines with `log stream --level debug`. |
| `EngineLog.registerSecret(_:)`, `EngineLog.unregisterSecret(_:)`, `EngineLog.redacted(_:)` | Name a value that must never be logged. See [Log redaction](#log-redaction). |
| `EngineLog.emit(_:category:level:)` | Emit a host line into the same stream, for a host that wants its own events interleaved with the engine's. |
| `segmentCacheDiskBytes`, `softwareHostFramesEnqueued` | Point reads for a stats overlay. |
| `activeProducerShiftSeconds`, `frameAhead`, `clockLeadSeconds` | Divergence diagnostics for tracing a clock that disagrees with the picture. Not for production playback logic. |
| `nativeItemReading()` -> `NativeItemReading?` | AE#509. The native item's own account of itself. See below. |

1. **`AetherEngine.version`.** SwiftPM resolves a package to a revision, not a tag, so an About panel or a diagnostic log header has nothing else to name the engine with. Between releases, and under a pin on an unreleased commit, it names the last published version the checkout descends from.
2. **Software cache counters.** A hit repositions the retained consumer cursor without changing the source epoch; a miss repositions the demuxer and advances the epoch. On software VOD, `cachedBytes` includes the retained compressed packet records. That is separate from the decoded `displayCushionSeconds` and from the underlying byte-reader window.
3. **`structuredHandler`.** Without it, a viewer has to guess from the `[Prefix]` at the start of the text, which is a convention, not API, and missing on some lines. It gets the same redacted lines, in the same order, with the same threading rules. It is independent of `handler`: install both and each gets every line. The level is always `.info` today, because `.verbose` never reaches a host handler.

**`nativeItemReading()`** returns:

- `playhead`: `AVPlayerItem.currentTime()`, on the ITEM axis
- `loadedRangeCount`: 0 means nothing has been PLACED yet, which no buffer depth can tell you
- `status`: 0 unknown, 1 ready, 2 failed

It is async and read off the main actor; nil when no native item is mounted. The engine's published clock is `item + playlistShiftSeconds`. On a live source whose encoder clock is hours in, the two are thousands of seconds apart in a healthy session, so quote both or neither.

`thumbnailOutcome(at:maxWidth:)` returns the same still as a `StillOutcome`: `.image`, `.yielded` when the request stood back (a starved pipeline, a cancel or a newer request, all worth repeating), or `.unavailable`. `FrameExtractor` conforms to `StillSource`, the one-method protocol a scanner samples through.

A session-coupled extractor (`makeFrameExtractor()`, `makeFrameExtractor(url:httpHeaders:)`) yields on every playback path. Earlier releases armed the gate only for the native loopback session. A remote HLS transcode and the software host read stills unthrottled, and on a transcode that is the line already too thin for the original file. The native paths measure health by the forward buffer. The software path counts a paused tick as healthy, since a paused pipeline cannot starve. A playing tick is healthy while the decoded cushion is not empty, the reader has at least 4 MB fetched ahead of the demuxer (when it has a reader), and the host is not rebuffering.

Two cases differ. A live session skips the 4 MB rule, because near the edge the reader only holds what the origin has sent so far. A tick during a seek or a load gives no verdict, so the healthy run keeps counting and previews come back right after the seek.

A file on a disk in the device does not yield on the native path. Its stills use no link, so there is nothing to step aside for. The one exception is a session that transcodes its video for an AirPlay receiver, which needs the CPU. A file on a mounted network share yields like a stream.

### Finding the picture area

`PictureAreaScanner` learns where the picture sits inside the frame, for a film whose black bars are painted into the raster. It samples keyframes through any `StillSource` and returns a `PictureArea`: a normalized `rect`, the cinema ratio it snapped to (`snappedRatio`), and `isFullFrame`.

```swift
let frames = engine.makeFrameExtractor(url: url)          // a second extractor, not the scrub one
let scanner = PictureAreaScanner(source: frames, duration: duration,
                                 displayAspect: presented.width / presented.height,
                                 seed: cachedArea)
let first = await scanner.firstPass()                     // nil: too few usable frames yet
// later, every few seconds while playing:
if let wider = await scanner.advance(playhead: now) { engine.setFillPictureArea(wider.rect, animated: true) }
```

- **First pass.** Twelve samples from 10 % to 90 % of the runtime. Samples that yielded are retried every 2 s until the task is cancelled.
- **Call order.** Start `advance(playhead:)` only after `firstPass()` returned. The actor would interleave the two, which only duplicates readings, but the look-ahead is meant to build on the first pass.
- **Look-ahead.** `advance(playhead:)` samples one point of a 30 s grid inside the 180 s ahead of the playhead. The area only grows, so a zoom built on it only shrinks, and it shrinks before a wider passage (an IMAX sequence) is on screen. It stops once the area is the full frame.
- **Conservative by design.** A mostly dark frame never defines the edges, so it is never read as bars. Frames combine by union. Burned-in text in a bar counts as picture. Fewer than five usable frames give no answer.
- **Dark frames still count where they are lit.** Whatever is lit in a dark frame is picture, so it joins the union: a dark frame can widen the area or agree with it, never define it. A fully black frame says nothing.
- **Snapping** uses `displayAspect`, the frame's presented aspect with the pixel aspect applied. An anamorphic DVD then snaps against the shape it is shown at. The ratios are 4:3, 1.66, 1.78, 1.85, 2.00, 2.20, 2.35, 2.39 and 2.40, within 2 %.
- **Use a second extractor.** A `FrameExtractor` cancels its in-flight decode on every new request, so sharing the scrub-preview one would cost the user previews.
- **Logs.** Each first pass and each change writes one `[PictureArea]` line (samples, usable frames, rect, ratio).

`PictureAreaDetector` exposes the per-frame reading (`reading(of:)`), the per-frame evidence (`evidence(of:maxWidth:)`, a `PictureAreaEvidence`: `.defines`, `.lit` or `.black`) and the union (`combine(_:lit:displayAspect:)`) on their own, with its thresholds as static constants.

### Live telemetry

`diagnostics.liveTelemetry` lives on a separate `ObservableObject`, so its ticks cannot re-render a host observing the engine.

**On the loopback and software routes**, `instantBitrateMbps` and `averageBitrateMbps` are the rate of the MEDIA played, not of the transfer (AE#514). They count the bytes of the video and audio packets the playhead crossed, over the media seconds it crossed: about the last 10 s for the first, the whole session for the second.

- Read-ahead, a re-fetch after a seek, and a paused live source filling its DVR window do not move them. Both stand still through a pause.
- The transfer rate is `networkThroughputMbps`.

**On `.remoteBypass`** it is fed from AVPlayer's access log alone:

- `instantBitrateMbps` and `averageBitrateMbps` are what the playing variant declares (BANDWIDTH, and AVERAGE-BANDWIDTH, or BANDWIDTH where the master omits it). The bytes AVPlayer transferred are buffer fill at link speed, not the stream's rate.
- `networkThroughputMbps` is the access log's `observedBitrate`.
- `networkTransferredBytes` and `droppedFrameCount` are its session totals.
- `forwardBufferSeconds` is the loaded range ahead of the playhead.
- `avSyncGapMs` and `observedFps` are nil.
- The loopback counters (`producerRestartCount`, `muxedBytesLifetime`, `serverBytesSentLifetime`, `serverRequestCount`, `demuxerBytesFetched`) read 0 because there is no loopback.

**The other fields**, one snapshot per second. On an optional field, nil means "cannot be measured on this route right now":

| Field | Unit and route |
| --- | --- |
| `audioBridgeBitrateMbps` | Mbps of the audio bridge's encoded output on the loopback route, measured from its byte counter (the FLAC bridge is lossless VBR and has no fixed rate). nil without a bridge (stream copy, AVPlayer-native audio) and before the first measurement interval. |
| `observedFps` | Frames per second presented. nil on native, where AVPlayer has no usable live counter. |
| `droppedFrameCount` | Frames the display dropped this session: the access log on native, the render synchronizer on software. nil where the OS has no `videoPerformanceMetrics`. |
| `forwardBufferSeconds` | Seconds of AVPlayer's loaded range ahead of the playhead. nil on software. |
| `displayCushionSeconds` | Seconds of decoded video queued ahead of the clock on software. Sub-second by design. nil on native. |
| `readerWindowAheadBytes` | Bytes the playback reader fetched that the demuxer has not consumed yet: the runway ahead of the read cursor. Both routes; nil for a disc or custom source. Divide by `averageBitrateMbps` for seconds. |
| `accumulatedFrameDelaySeconds` | Seconds of accumulated late-frame delay on software, cumulative for the session (difference two ticks for a rate). nil on native and before the first read. |
| `cachedBytes` | Compressed resident bytes: the software packet spool or the loopback segment cache. nil on every other route. |
| `avSyncGapMs` | The loopback producer's last audio/video gate gap, in source-clock ms. 0 before the first audio gate opens; nil on software. |
| `audioBridgeLiveBytes` | Bytes held inside the audio bridge right now (its FIFO plus resampler delay). 0 without a bridge. A leak shows as steady growth. |
| `rssMb` | The whole process's resident memory in MiB, not the engine's share. 0 when the read fails. |

**`LiveTelemetry.objectAudio`** is reported on the loopback route and on the software host alike. It is nil on every other audio path, and always nil in a build without the `TrueHDObjectAudio` / `DTSXObjectAudio` traits. It reports:

- `layout`: the bed the presentation is rendered into
- `objects`: the objects it declares
- `activeObjects`: how many of them its latest metadata update plays
- `elevatedObjects`: how many of those sit above ear level with elevation allowed
- `heightChannels`: its bed channels on height speakers (where DTS:X's standard presentation carries its four heights)

These are counted from the metadata, like the `bed levels` log line, so an active object can be silent. A seek sets the playing counts to zero until the decoder restates them.

### Log redaction

`EngineLog.registerSecret(_:)` names a value that must never be logged, such as an IPTV password the host holds. Every line that reaches os_log or the handler has it replaced, raw or percent-encoded, wherever it appears.

- The engine already strips on its own: named parameters (also camelCase names such as `apiToken`), `Bearer` / `Basic` credentials, a request `Cookie` header whole, userinfo (up to its last `@`), encoded payloads and the Xtream Codes path layout, also inside a URL carried percent-encoded in another URL's query. This call covers what only the host can know, such as a provider URL carrying the password as a bare path segment.
- Registrations are counted: a value registered twice stays redacted until it is unregistered twice.
- Returns false for a value under four bytes.
- `redacted(_:)` returns a line as the handler would receive it, for a line a host or tool prints itself next to the engine's.
- `LoadOptions.decryption` keys need no registration. The engine never writes them to a log line (see [`decryption`](#decryption)).

### Failed live starts

A failed live start keeps `PlaybackErrorKind.liveSourceUnavailable`, with its original URL error in `underlyingDomain` / `underlyingCode`.

- That cause is for diagnosis only. The reconnect ladder still tries to ride out a transport failure at open; the URL error is attached when the start finally gives up.
- HTTP refusals remain `sourceRefused` / `sourceRateLimited`, and TLS trust failures remain `sourceCertificateRejected`.
- Keeping a cause does not reclassify a dead live channel as a VOD `sourceOpenFailed`.
- `HLSIngestError.playlistUnreachable(status:)` also carries refused segment or AES key requests; its historical name and NSError case code are kept.

### Source network events

`SourceNetworkDiagnostics.handler` optionally observes real source-request events.

- It is a process-wide observer and runs on the thread that emits the event, so a host callback must be thread-safe and non-blocking.
- Events from players running at the same time can interleave. Filter by captured context or request identity, not by arrival order.
- Installing a handler does not change request or TLS policy.

**Event shape.** `SourceNetworkDiagnostics.Event` carries a per-request `requestID`, `role`, `phase`, status/URL error code, byte and timing metrics, and an optional `context`. All event fields are immutable. `SourceNetworkDiagnostics.Role` and `SourceNetworkDiagnostics.Phase` are string-backed structs with stable `rawValue` tokens, and `init(rawValue:)` for future values. Hosts should handle unknown values.

| Roles (raw value) | Phases (raw value) |
| --- | --- |
| `persistentRead` (`PersistentRead`) | `response` |
| `chunkFetch` (`ChunkFetch`) | `redirect` |
| `streaming` (`Streaming`) | `completed` |
| `probe` (`Probe`) | `metrics` |
| `tailPrefetch` (`TailPrefetch`) | `bodyLimitExceeded` (`body_limit_exceeded`) |
| `hlsPlaylist` (`HLSPlaylist`) | `abandoned` |
| `hlsSegment` (`HLSSegment`) | |
| `hlsKey` (`HLSKey`) | |
| `boundedBody` (`BoundedBody`) | |

**Privacy.** Events contain no response bodies, header values or localized errors. Their `originalURL` and `url` are raw source URLs, for matching on the host side. The host must redact them before storing or forwarding them, and chooses its own logging and retention policy.

**Attributing requests to a playback.** Set `LoadOptions.sourceDiagnosticsContext` to a `SourceNetworkDiagnostics.Context(playbackID:attemptID:)` before `load()`.

- Both UUIDs are opaque identifiers the host owns. The engine does not create a host session, and never sends the identifiers in HTTP headers or URLs.
- The optional task-local `SourceNetworkDiagnostics.context` supplies the same context while a standalone `HLSLiveIngestReader(playlistURL:httpHeaders:diagnosticContext:)` or other instrumented reader is constructed. An explicit `diagnosticContext` picks that reader's context instead.
- AVIO readers capture it when created and pass it on explicitly to probes, ranged reads, reconnects, chunk fetches, streaming and tail prefetch, including requests started on detached or FFmpeg threads.
- HLS playlist, segment, key and carriage-probe requests capture their context when created and keep it through redirects and completion. They keep the source's context across internal reader reloads.
- A late event keeps the identifiers of the attempt that is going away.
- A request without context stays unattributed. A handler must not fill it in from whichever player happens to be active when it arrives.
- The context identifies the load: `reloadAtCurrentPosition(applying:)` refuses a changed context before teardown, so the running session and its attribution stay intact.

**The held HTTP/1 HLS transport** emits the same event contract:

- A streamed body emits `completed` only when it ends or fails, `body_limit_exceeded` when its bound is exceeded, and `abandoned` when the consumer drops or abandons it.
- The byte count excludes bytes discarded by a background drain.
- An open that fails after a response head arrived reports the hop that answered (the redirect target, not the original URL) and that head's status.

AVPlayer's own internal network requests are not exposed, and a source path without instrumentation or captured context cannot be attributed by this API.

### The `open timings` line

Every playback, probe and restart open logs one `[Demuxer] open timings (<reader>)` line in the `demux` category: `connect`, `open_input`, `find_stream_info` and `total` in ms, the stream count and the probe budget (`probesize N MiB, analyzeduration N s`).

An open that ran the stream analysis appends how it ended, after the budget:

`; probe stop=<resolved|probesize|analyzeduration|eof|read-error|stopped|interrupted>, unresolved=<n>, programs=<n>, pmtMissing=<n>, headerWait=<released@Nms|->, probeBytes=<n>, closeToReturn=<Nms|->, attachmentsParked=<n>`

- `stop` is the first cause that applies, in this order:
  - a close (`stopped`)
  - a probe limit or cancellation (`interrupted`)
  - a read error
  - the end of the input
  - every stream resolved with no header wait left (`resolved`). FFmpeg's own frame-rate and first-timestamp checks are not visible here, so a pass that spent its duration budget on those also reads `resolved`.
  - the byte budget
  - otherwise the duration budget
- `unresolved` counts the audio and video streams still missing their size, or their sample rate and channels.
- `pmtMissing` counts the MPEG-TS programs whose PMT never arrived, and `headerWait` says when the engine released the wait for one (see [A PAT program that never sends its PMT](formats.md#raw-live-mpeg-ts-and-the-live-join)).
- `probeBytes` is what the analysis read from the source, `closeToReturn` how long it took to end after a close.
- `attachmentsParked` counts the attached files without a codec id that the analysis skipped, mostly fonts labelled `font/ttf` or `font/otf` (see [Authored ASS styling](formats.md#authored-ass-styling), AE#1129). A slow open of a font-heavy MKV that shows `0` here has another cause.

A failed analysis adds `; find_stream_info failed (<code>)` after those fields. The line carries no URL, header or payload.

### Native video frame diagnostics and recovery

**`LoadOptions.nativeVideoFrameDiagnostics`** opts into decoded-frame observation on SDR native loopback playback. Default `false`.

- Excluded: remote bypass, HDR, external playback, mobile background activity, PiP (including its foreground transition), pause and seek.
- An extra `AVPlayerItemVideoOutput` samples frame timestamps, without suppressing the player layer or keeping pixel buffers.
- `EngineLog` reports output progress, gaps and resumption, and delays of the observing task.
- A gap in decoded output does not prove the screen froze. Unavailable output is reported as such. The observation never seeks, retries, changes decoder routing or publishes a playback error.

**`LoadOptions.nativeVideoFrameRecovery`** separately opts into a bounded recovery. It acts when an SDR native-loopback output that has shown pictures stops advancing while the item clock keeps running. Default `false`; turning on diagnostics alone does not turn this on.

- Recovery turns on the same sampling. It ignores unavailable or stale observations and the modes above, and uses the same bounded repair at the current position as missing-layer recovery.
- Short gaps are only observed. Recovery does not promise to rebuild source pictures that never arrived.
- It also acts when pictures keep arriving but only one per group of pictures, so the film runs like a slideshow (AE#1346). Three pictures in a row that each come at least 0.2 s (or five frame durations) after the last one count as that, if the source has at least three more pictures in every gap between the shown ones. So a session that resumes in the middle and shows only keyframes from the start is repaired, and a slide show is left alone. Only pictures right after a seek, a pause, a rebuffer or a return from faster playback to normal speed are judged. Above normal speed nothing is judged, because AVPlayer may drop pictures there on purpose. If it lasts 1 s more, the engine holds playback for half a second without a seek. If that does not help within a few seconds, it replaces the item. `state` stays `.playing` during the hold. Each seek gives this repair its attempts back. The log says `reason=output_sparse`. The frame rate comes from AVPlayer, or from the engine's own probe where AVPlayer reports none, which is the case on the loopback. The `event=attached` line shows it as `rate`. A source without a known frame rate is left alone, and so is a source whose own pictures are that far apart.
- It is re-armed by healthy decoded progress, not by a brief readiness flag after a swap.
- The `aetherctl play --native-video-frame-recovery` flag exercises the same policy.
- `ReplayVideoBoundary` logs counts of damaged, replaced and unreplaced pictures at confirmed seams, separately from the number of duplicates removed. `superseded` counts conflicting unflagged copies resolved within the verified pending batch. `untimed` counts unpositioned fragments discarded from the held damaged boundary. Unrelated source timestamp resets do not trigger this.

**Native presentation recovery** is also turned on by `nativeVideoFrameRecovery` (off by default). It watches the player layer's readiness.

- Suppose a video layer that was visible and attached stays unready, while foreground playback has both clock progress and buffered media. The engine first seeks to its current position, and can then replace the consumer item in place.
- It keeps the live source, the retained DVR and the current position. A live replacement waits when that position cannot be placed in retained media.
- Recovery is bounded, until a sustained healthy presentation re-arms it.
- Excluded: PiP, external playback, user pauses, seeks, hidden surfaces and buffering.
- `pictureInPictureActive` must be set before the PiP transition starts and cleared when it ends (also on a failed start). Otherwise an inline layer that is rightly unready could be treated as missing video.
- `EngineLog` reports readiness, buffer, PiP/foreground eligibility, and repair and resumption, separately from the optional decoded-output samples.

### Session cache budget and status

**The budget.** `LoadOptions.sessionCacheByteBudget` is an optional byte request for the temporary VOD cache.

- Nil keeps automatic sizing: the existing 2 GiB default (relaxed for an explicitly large forward window), the volume safety clamp, and the process-wide `RetentionClaims` allocation all stay in force.
- Explicit requests are nonnegative. They are clamped to a quarter of the capacity left after the other sessions' unwritten claims. Unknown capacity keeps the 2 GiB ceiling.
- Zero means "playback window only", not zero memory or zero disk I/O. Nothing outside the playback window is kept, and the producer pauses once it is 10 segments ahead. Any request the volume clamp reduces to zero behaves the same.
- The software disk path keeps a bounded working spool (its existing packet-retention mechanism, not the fMP4 segment window). The tvOS memory-store default and the live DVR retention policies are unchanged.

**The status.** Observe `diagnostics.sessionCacheStatus` on `EngineDiagnostics`, separately from the engine's UI state. `SessionCacheStatus` reports:

- `route` (`SessionCacheRoute`: `none`, `loopbackFMP4`, `nativeRemoteHLS`)
- `capability` (`SessionCacheCapability`: `inactive`, `active`, `unsupported`)
- `requestedBudgetBytes`, `volumeSafetyLimitBytes`, `baseEffectiveBudgetBytes`, `playbackSafeFloorBytes`, `effectiveBudgetBytes`
- `currentResidentBytes`, `currentForwardBytes`, `forwardWindowSegments`, `backwardWindowSegments`
- `producerParked`, `evictionCount` and `hardWindowFloorExceeded`
- `cleanupReason` (`SessionCacheCleanupReason`: `sessionStopped`, `sourceChanged`, `loadFailed`) and `cleanupResult` (`SessionCacheCleanupResult`: `notRun`, `succeeded`, `failed`), describing asynchronous deletion after the producer stops
- `lastFailure` (`SessionCacheFailureReason`: `sessionDirectoryCreationFailed`, `writeFailed`, `adoptFailed`, `staleSweepFailed`, `cleanupFailed`), a credential-free category

What the values mean:

- A protected playback window can exceed the byte request. The snapshot reports that, instead of claiming a strict cap that could starve playback.
- Live fMP4 sessions report `unsupported` for this VOD byte policy and keep their separate live DVR limits.
- Closed caches report `inactive` with the final cleanup result. `inactive` is the empty snapshot.
- The detailed snapshot describes fMP4 segment caching. Remote HLS is managed by AVPlayer and the server, so it reports unsupported, not a successful zero-byte cache. `nativeRemoteHLS(requestedBudgetBytes:)` builds that unsupported route state.
- Software packet storage keeps its own separate telemetry.
- Callbacks from an old session cannot replace a newer session's state.

**Direct `HLSVideoEngine` users** may call `sessionCacheStatus()` off the main thread, and receive lifecycle updates through `onSessionCacheStatusChanged`. `stop(reason:)` records the cleanup reason; the existing zero-argument `stop()` and its callback type remain available.

**Cost and cleanup.** The engine reads its in-memory byte count off the main thread at the existing telemetry rate, without listing files on the UI thread. A successful cleanup removes the whole session UUID directory. A bounded sweep removes abandoned session directories: segment caches under `aether-segments/` and disk packet spools under `aether-software-packets/`, once they are an hour old and no live owner holds their marker. Each lives in a folder of its own, so the sweep lists only that folder, never the whole temporary directory, which a non-sandboxed process shares with every other process of the user. It runs off the caller's path when an `AetherEngine` is created and at every `load()`, whatever its route (AE#1148), at most once every ten minutes. A folder that does not exist yet counts as nothing to sweep, not as a failure. A new segment cache or disk spool runs the same sweep. The sweep never takes over their bytes, and it is no offline or cross-launch cache. The one exception within a process is the opt-in [kept segment cache](#keeping-the-segment-cache-across-a-stop).

### Whole-session segment storage admission

Two opt-in options bound how much disk one session's segment cache may use. Both are off by default, and then nothing changes.

- **`LoadOptions.sessionCacheHardLimitBytes`** caps one VOD loopback session at that many bytes, resident segments plus the ones still being written ("staging"). `nil` keeps the old behaviour. Live sessions ignore it.
- **`LoadOptions.sessionCacheFreeReserveBytes`** keeps that many bytes of the volume free. The engine checks it before every segment write, with or without the cap, on VOD and on live. `0` turns it off.

Both are per session, not a process-wide total. Two players with a 256 MiB cap can use 512 MiB together.

**What the cap gives up.** To make room, the cap evicts backward history that the normal retention would keep, so a seek back there can restart the producer. After a seek back to a segment that is no longer cached, it may also evict the farthest forward segments AVPlayer already fetched, so the requested one can land.

**When a write does not fit.** A writer blocked by the cap waits for playback to move on. It stops waiting when the session is cancelled or closed. A segment larger than the cap, or a write the reserve refuses, ends playback with `PlaybackErrorKind.storageExhausted`. Cancelling does not. Another process can still fill the volume between the measurement and the write.

**Status fields.** `SessionCacheStatus` reports `hardLimitBytes`, `freeDiskReserveBytes`, `stagingBytes` and `rejectedDiskWrites`. `currentDiskBytes` is resident plus staging bytes, but staging is only counted while one of the two options is set, so with both off it equals the resident bytes. `diskAdmissionWaiting` is true while a writer waits for disk room. That is different from `producerParked`, which means the producer is waiting on the forward window.

**Source byte store fields.** With [`sharesSourceBytes`](#sharessourcebytes) on, `sourceStoreResidentBytes` is what the session's byte store holds in memory, `sourceStoreHitBytes` what the session's readers read from it instead of the origin, and `sourceStoreNetworkBytes` what they fetched and wrote into it, both since the load. `sourceStoreDiskBytes` is what it holds on disk, in complete blocks memory evicted, inside the session cache budget. All four are 0 without a store, and only the native route reports them.

### Keeping the segment cache across a stop

`LoadOptions.retainsSessionCacheAfterStop` (AE#1095) is for the viewer who leaves a title to its detail page and presses Resume a few minutes later. Without it `stop()` deletes the session's segments within a second, and the reopen fetches them again. With it the segments stay on disk, and the next `load()` of the same source serves them from there and fetches only what is missing. Off by default, and then nothing changes.

Measured with `aetherctl play --host-calls stopreopen@25` on a 1080p MKV from an origin with 150 ms per response and 4 MB/s: the clock moved 0.71 to 0.81 s after the reopen, against 3.66 to 3.70 s without the option (three runs each).

**What is kept.** At most one stopped session per process, in its own directory under `aether-segments/`, for as long as the process lives. Parking adds no disk writes: the files are moved, not copied. The embedded subtitles the session had read stay in RAM with it (kilobytes for text, at most the subtitle store's own caps for bitmap tracks).

**When it is reused.** Only when all of these hold. Anything else deletes the kept session, and the load runs as it does today.

- The URL is the same, and the `LoadOptions` are equal apart from `sourceDiagnosticsContext`, `progressiveSegmentDelivery` and `autoplay`. A paused mount and a playing one share the kept session. A different signature in a signed URL is a different source.
- What the engine derives on top (display capabilities, the audio stream, the Dolby Vision handling, the audio delay and shaping) is the same.
- The source gives the same segment plan.

The new session takes the kept segments below the first one missing at or after its start position, and its producer starts there. Its first segment lands at once, and so does its clock.

**Frame times.** A `NativeVideoFrameTimeObserver` gets the frames of the reused segments as well (AE#1319), in one go when the new session's producer starts, before the first frame it packages itself. `item` is on the new item's axis, and `epoch` is the new producer's, so it ranks above everything from the session before. When a seek restarts the producer, it reports every stored segment again under its newer epoch. A segment it then packages itself is reported a second time in that epoch, and the later report counts. The observer only has to be installed before the second `load()`. The times stay in RAM with the segments, 24 bytes a frame, about 6 MB for three hours at 24 fps. `setVideoPacketMetadataObserver` stays silent for reused segments.

**A per-play id in the URL or the headers defeats it.** The URL is compared with every query item, and the options with every header in `httpHeaders`. A server API that puts a fresh session id into each play request (a `PlaySessionId` query item, a session header) makes every reopen a different source, and the log says `discarded the parked session … a load of another source` (or `the next load differs in its load options` for a header). For a Resume of the same item and version, hand the engine the URL and headers of the previous load, and keep the fresh id for the progress reports.

**A file without a keyframe index.** On an MKV without Cues the start scans for keyframes until a 10 s cap and then cuts on a fixed grid. The kept session remembers that it hit the cap, and the next load of the same file (same byte size and duration) skips the scan instead of paying it again. The segment plan is still compared, so a file replaced under the same URL is caught there.

**When it is deleted.**

- A `load()` of any other source, or a load without the option.
- The end of the process. After a crash or a kill, the sweep removes it once it is an hour old: at the next engine start or `load()`, in whichever process runs it.
- `AetherEngine.discardRetainedSessionCache()`, for a host that knows the viewer will not return (signed out, switched profile). `AetherEngine.retainedSessionCacheBytes` reports the size, 0 when nothing is kept.

**What never keeps a session.** Only the host's own `stop()` parks. An internal reload, a reroute, an audio switch, the next `load()` while playing, and a session that ended in `.error` delete the cache as before, so a reopen after a failure never gets the segments it may have failed on. Live, custom IO, `sequentialOrigin`, `nativeRemoteHLS` and the software path never park.

### Per-frame benchmark

`AetherEngine.runPerFrameBenchmarks(iterations:width:height:)` times the software path's work around each decoded frame on the device it runs on, and returns a `PerFrameBenchmarkReport` (device, OS, picture size, one `PerFrameBenchmarkResult` per case with min, median, p95, p99 and max in microseconds). Both are `Codable`, so a report can be saved and compared with a later build: `report.regressions(against: baseline, tolerance: 0.2)` returns one `PerFrameBenchmarkRegression` (case `name`, `reason`) per case that got slower than the tolerance and `PerFrameBenchmarkReport.regressionFloorMicroseconds`, or that ran in the baseline and is skipped or missing now. `width` and `height` set the picture of the metadata and frame chain cases; the upscale cases use fixed 480p, 720p and 1080p sources for a 3840x2160 display. It plays nothing and needs no session; call it on the main actor, away from playback, because it keeps the CPU, GPU and Neural Engine busy for several seconds (each VT super-resolution session takes about 4 s to start on an Apple TV). The cases and the regression rule are in [cli.md › bench](cli.md#bench).

## Optional components

Six parts of the engine are compiled only with their package trait. Five are off by default, `DolbyVisionStillReshaping` is on ([Installation › Optional components](installation.md#optional-components)). The options that ask for them stay in the API and do nothing without the trait. So a host compiles the same either way, and asks at run time whether a setting would do anything:

| Symbol | Notes |
| --- | --- |
| `AetherEngine.OptionalComponent` | `CaseIterable`. Cases: `.trueHDObjectAudio`, `.dtsxObjectAudio` (`objectAudioRendering` per codec), `.dualLayerDolbyVision` (`preferDualLayerDolbyVision`), `.dolbyVisionStillReshaping` (stills of Dolby Vision Profile 5 / AV1 Profile 10.0 sources), `.dolbyVisionFelCurves` (the FEL curve fold, below), `.bitstreamMediaClock` (`audioBitstreamMediaClock`, TrueHD bitstream output on tvOS). |
| `OptionalComponent.isBuiltIn` | Whether this build carries the component. Fixed for the process; hide a toggle whose component reads false. |
| `OptionalComponent.traitName` | The package trait that compiles it, for a diagnostics screen. |

**`.dolbyVisionFelCurves`** folds a Profile 7 FEL source's enhancement layer into the Profile 8.1 RPU on the native route. The stream's mapping is kept, and its luma curve is lifted per scene.

- It is on whenever built in; `foldsDolbyVisionFEL` turns it off per load.
- It pauses on its own on a tvOS HDR10 panel without Dolby Vision.
- See [dolby-vision-fel.md §7](dolby-vision-fel.md#7-curve-fold-on-the-native-route).

**Without `DolbyVisionStillReshaping`** (on by default, off when a host lists traits without it), a Profile 5 / 20 / 10.0 source yields no still instead of a wrong one. Its planes are IPT, which the standard path would read as YCbCr:

- `scrubThumbnail`, `scrubPreviewFrame` and the extractor's stills return nil
- `supportsCacheBackedStills` is false
- the I-frame rendition is absent (`dolbyVisionStillsNotBuiltIn`)
- an audio switch holds no picture

The session log says so once per session. Playback itself is unaffected.

## LoadOptions

All fields default to safe values; the tables below are the full set. Options with a longer contract have a details section after the tables. More depth on the media-related ones is in [formats.md](formats.md).

Every field is a `var`. All but five are also `init` parameters. The five exceptions are `sourceDiagnosticsContext`, `softwareDVRRetention`, `liveDVRByteBudget`, `prefersHLSIngest` and `hlsIngestTimestampOrigin`: set them as properties after `LoadOptions(...)`.

A "tuning field" is one that `reloadAtCurrentPosition(applying:)` can correct on a running session. `isLive`, `audioOnly`, `nativeRemoteHLS`, `prefersHLSIngest`, `hlsIngestTimestampOrigin`, `sequentialOrigin`, `sourceDiagnosticsContext`, `heldSourceConnection`, `sharesSourceBytes`, `sourceByteStoreMemoryBytes`, `sharedOutputRole` and `decryption` identify the session and cannot be corrected (see [Correcting a `LoadOption`](#correcting-a-loadoption-without-restarting-the-item)).

### Source and network

| Option | Default | What it does |
| --- | --- | --- |
| `httpHeaders` | empty | Extra headers on every probe, range and segment fetch. On `nativeRemoteHLS` they go into the `AVURLAsset`, so IPTV origins that check headers work. Same-origin sidecar subtitle fetches inherit them unless overridden (see [External subtitle request headers](#external-subtitle-request-headers)). **Scoping differs by route**: see [`httpHeaders` scoping](#httpheaders-scoping). |
| `sourceDiagnosticsContext` | nil | Optional opaque `SourceNetworkDiagnostics.Context`, kept by AVIO/HLS requests and internal reloads for host-side diagnostics. No effect on headers sent, request policy or playback. See [Source network events](#source-network-events). |
| `maxConcurrentSourceRequests` | nil | Most requests the reader may have open against this origin at once. See [`maxConcurrentSourceRequests`](#maxconcurrentsourcerequests). |
| `sourceOpenPolicy` | `SourceOpenPolicy()` | HTTP VOD opening budgets: `firstByteTimeout` (15 s) and `sizeProbeTimeout` (25 s). See [`sourceOpenPolicy`](#sourceopenpolicy). |
| `detourBlockBudgetSeconds` | nil | The longest one detour block fetch waits before the reader reconnects, for this load only. nil keeps 4 s. See [`detourBlockBudgetSeconds`](#detourblockbudgetseconds). |
| `sourceTailPrefetchBytes` | nil (64 KB) | How much of the source's tail is fetched beside its head at open. Clamped to 64 KB...4 MB. See [`sourceTailPrefetchBytes`](#sourcetailprefetchbytes). |
| `boundsResumedHeadFetch` | false | Ask for only the first 4 MB when a VOD load starts at a resume position. See [`boundsResumedHeadFetch`](#boundsresumedheadfetch). |
| `heldSourceConnection` | false | Ask the source **once** and pull it, instead of asking again every 8 to 16 MB of drain (AE#377). **Names the session.** See [`heldSourceConnection`](#heldsourceconnection). |
| `sharesSourceBytes` | false | Every reader of an HTTP(S) VOD source shares the bytes the session already fetched, so a range crosses the link once. **Names the session.** See [`sharesSourceBytes`](#sharessourcebytes). |
| `sourceByteStoreMemoryBytes` | nil | Memory the `sharesSourceBytes` store may hold. nil is 64 MiB on iOS, tvOS and visionOS, 256 MiB on macOS. **Names the session.** |
| `sequentialOrigin` | false | Declare an origin that fakes its range answers: one long-lived unranged GET, no ranged probes, a non-seekable byte source (pb). See [`sequentialOrigin`](#sequentialorigin). |
| `declaredDurationSeconds` | nil | Trusted duration, overriding the container's. Required together with `sequentialOrigin` on VOD, where the tail read is gone. |
| `probesize`, `maxAnalyzeDuration` | nil | Caller-bounded open-time probe budget (defaults 50 MiB / 60 s on VOD, 50 MiB / 15 s on live). `probesize` is in bytes, `maxAnalyzeDuration` in **microseconds** (60 s is `60_000_000`). See the note below. |
| `skipsContainerAttachments` | false | Never read a Matroska source's attached files (AE#956). See [`skipsContainerAttachments`](#skipscontainerattachments). |
| `readsContainerAttachmentsAtOpen` | false | Read a Matroska source's attached files while it opens, before the first frame, instead of after it (AE#1129). See [`readsContainerAttachmentsAtOpen`](#readscontainerattachmentsatopen). |
| `readsContainerAttachmentsAtFirstFrame` | false | Start the deferred read of those files as soon as the first frame is up, without the wait for a 15 s buffer. For a host that renders ASS with the embedded fonts. See [`readsContainerAttachmentsAtOpen`](#readscontainerattachmentsatopen). |
| `decryption` | nil | Clear-key CENC keys (`ClearKeyDecryption`) for an encrypted MP4 or fragmented MP4 (AE#1180). **Names the session.** See [`decryption`](#decryption). |

**`probesize`, `maxAnalyzeDuration`.** They fail **open** as long as some stream resolves: a budget that is too tight loads, with late-resolving tracks silently missing. If you tighten them, check that the tracks you need are there. A budget within which no stream resolves throws. Do not pass `0` for `maxAnalyzeDuration`; FFmpeg maps it to a shorter heuristic. Live loads default to 50 MiB / 15 s with a 6-frame `fps_probe_size` cap. That skips FFmpeg's 20-frame frame-rate wait on MPEG-TS while keeping mid-GOP HEVC headroom. Audio-only live HLS and companion audio renditions default to 8 MiB / 5 s with the same 6-frame cap. Raw live HTTP streams whose initial bytes carry at least three aligned 188-byte TS or 192-byte M2TS packets with valid TS headers and a non-text `Content-Type` open directly as `mpegts`.

### Buffering and caching

| Option | Default | What it does |
| --- | --- | --- |
| `forwardBufferSegments` | nil (10, about 40 s) | How far the producer may run ahead, and how much the cache keeps resident. Clamped to 4...2700. Ignored on `nativeRemoteHLS`. See notes 1 and 5. |
| `vodSegmentDuration` | nil (4 s) | How long the native loopback cuts a VOD segment. Clamped to 1...4 s. VOD only; ignored on live, `nativeRemoteHLS` and the software path. See note 5. |
| `vodStartsPromptly` | false | Start, and continue after a seek, as soon as the buffer is deep enough and fills faster than it plays, instead of waiting for AVPlayer's own estimate. Loopback VOD only. See note 6. |
| `resumeSnapBackSeconds` | nil | Start a native VOD resume on the covering segment's keyframe when that keyframe lies at most this many seconds before `startPosition`, so the first picture does not wait to decode intermediate frames. `nil` resumes at the exact `startPosition`. See note 7. |
| `sessionCacheByteBudget` | nil | Optional byte request for the temporary VOD cache. See [Session cache budget and status](#session-cache-budget-and-status). |
| `sessionCacheHardLimitBytes` | nil | Opt-in per-session disk cap for resident plus staging bytes on VOD loopback. See [Whole-session segment storage admission](#whole-session-segment-storage-admission). |
| `sessionCacheFreeReserveBytes` | 0 | Opt-in free-volume reserve checked before segment writes; independent of the hard cap and also available to live sessions. See [Whole-session segment storage admission](#whole-session-segment-storage-admission). |
| `retainsSessionCacheAfterStop` | false | Keep the segment cache after `stop()` and reuse it when the same source loads again, so a Resume serves from disk what the last session fetched. One kept session per process. See [Keeping the segment cache across a stop](#keeping-the-segment-cache-across-a-stop). |
| `progressiveSegmentDelivery` | true | Serve each VOD loopback segment while it is being written. VOD only; ignored on live, `nativeRemoteHLS` and the software path. See note 2. |
| `softwarePacketCacheStorage` | `.automatic` | `SoftwarePacketCacheStorage` picks where seekable software VOD stores compressed packets. The choice survives session reloads. See note 3. |
| `generatesBackgroundScrubPreviews` | true | Build the sparse scrub-still ladder while the source is idle. Correctable through `reloadAtCurrentPosition(applying:)`. See note 4. |

1. **`forwardBufferSegments`.** Above the historical 150, the real bound is the session's disk budget, so a "buffer without limit" option can pass `Int.max`. Native HLS retention is readable as `$residentRanges` (see [Time](#time)). Software VOD applies the same forward-window and volume-budget policy to its compressed packet read-ahead. Its continuous selected A/V frontier is `bufferedPosition`, and its retained spans (including history and gaps) are `$residentRanges`.
2. **`progressiveSegmentDelivery`.** The muxer flushes a fragment about every half second, and the loopback server sends each one as it lands. So AVPlayer shows and starts on a segment's first fragments instead of waiting for the whole cut.
   - On a source fast enough to cut segments before AVPlayer asks, it changes nothing.
   - On a slow link it removes a whole segment's download from startup, and from a seek outside the buffer.
   - It is on by default since AE#1129. A file whose first keyframe interval was 10.7 s started after 5.8 s without it and 2.8 s with it, at 25 Mbit/s. Set it to false to serve each segment only once it is cut.
   - A segment the producer abandons (restart, failed cut) ends its connection without the final chunk, so AVPlayer asks for it again.
3. **`softwarePacketCacheStorage`.**
   - `automatic` keeps the defaults: purgeable memory on tvOS, disk on other platforms. When that disk has no room, the packets go to memory there too.
   - `disk` opts into temporary files, with the existing safeguards for the volume and the multi-session budget. Disk can compete with tvOS flash I/O; choosing it is no performance recommendation.
   - `memory` uses the existing bounded purgeable-memory store. Played history in memory may disappear and then need a source seek.
   - Local files that bypass packet caching, live DVR, and native HLS are unchanged.
4. **`generatesBackgroundScrubPreviews`.** Set false when the host shows no scrub previews; then no ladder step or ladder side reader is created. With `serveIFramePlaylist` it also stops the rendition's prefetch (see [`serveIFramePlaylist`](#serveiframeplaylist)), so AVKit's thumbnails are then read only when AVKit asks. It does not turn off on-demand snapshots, held pictures across an item swap, or Dolby Vision compositor/reshaping. When true, all existing source eligibility and request-budget checks still apply.
5. **`vodSegmentDuration`.** A start and a seek outside the buffer wait for whole segments. On a high-bitrate source a shorter cut is a shorter wait.
   - Only a source cut on its own keyframe index follows it. Without a usable index, on HLS and DASH sources, and on a video transcode, the cut stays what it was.
   - A segment is never shorter than the source's keyframe interval, so a source with a keyframe every 5 s gains nothing.
   - The default `forwardBufferSegments` window grows with the shorter cut and still covers about 40 s. So do the producer's minimum lead under a disk budget and the scrub window of `serveIFramePlaylist`. A count you set yourself stays that count: at 1 s, 12 segments are 12 s.
   - It costs more playlist entries, cache files and loopback requests.
   - It is part of what `retainsSessionCacheAfterStop` matches on: a session cut at 1 s does not reuse segments cut at 4 s.
6. **`vodStartsPromptly`.** AVPlayer shows the first frame and then holds it until it trusts the link. The engine ends that hold once 1.5 s is buffered ahead and the buffer has filled at 1.5 times the playing rate or faster since the start or the seek.
   - At a faster rate both bars rise with it: at 2x, 3 s filled at 3 times real time.
   - A paused session stays paused. A stall later in playback, and the engine's own recovery from one, are left to AVPlayer.
   - A fast link does not rule the hold out. On an Apple TV over a wired LAN, `load` to playing went from about 2.6 s to 0.5 s (AE#1312).
   - Where AVPlayer rolls by itself before the conditions are met, nothing changes. A display mode switch at the start can also hide the hold, and then there is nothing to gain.
   - A first segment that arrives in one piece counts as a fill too (AE#1312). AVPlayer asks for the second segment only once it plays, so the buffer jumps to the first segment's depth and stops there. 4 s of media within 0.3 s of the start reads as about 13 times the playing rate.
   - The cost: a source that delivers fast and then collapses within the first seconds stalls where it would have started later.
   - `liveJoinStartsImmediately` is the live counterpart.

   Measured numbers for both are in [measurements.md](measurements.md#play-vod-start-and-seek-levers).
7. **`resumeSnapBackSeconds`.** A resume snaps back only on native VOD loads whose segment plan is cut on the container's keyframe index.
   - `resumeSnapBackSeconds` has no effect when the segment plan is not cut on the container's keyframe index (for example, a uniform grid or source-declared boundaries), on `nativeRemoteHLS`, on video transcodes, on sequential origins, on live streams, or on the software path.
   - Playback and `currentTime` start earlier than `startPosition` by up to `resumeSnapBackSeconds`; hosts that save progress or compare the clock against the requested resume point will observe that earlier start.
   - Seeks and rebuilds (`reloadAtCurrentPosition`) keep the exact position and never snap.

### Live

| Option | Default | What it does |
| --- | --- | --- |
| `isLive` | false | Treat the source as live. Set it explicitly; duration-based auto-detection is too noisy. |
| `dvrWindowSeconds` | nil | Timeshift window. nil means live-only, and `seek` does nothing. The window is a ceiling, not a guarantee. See note 1. |
| `liveJoinProfile` | `.fastZap` | A `LiveJoinProfile`. `.fastZap` shrinks TARGETDURATION to the source GOP, plus headroom for one 1.5 x longer (AE#670), and bounds the first serve, so an IPTV join costs seconds instead of a full holdback. `.standard` always waits for the full `3 x TARGETDURATION` holdback (at least 18 s, 30 s on a 10 s GOP). See [Where a live start's seconds go](#where-a-live-starts-seconds-go). |
| `liveStartupGraceSeconds` | nil (no wait) | `.fastZap` loopback live joins only: an extra wait before the first serve, once a finalized window qualifies. See note 2. |
| `liveStartupSingleSegmentMinimumSeconds` | nil | `.fastZap` only: lets ONE finalized segment at least this long qualify to start the session, instead of waiting for a second one. See note 3. |
| `liveDVRByteBudget` | nil | Disk budget in bytes for the software live DVR ring. nil keeps the default (a quarter of the free space, at most 2 GiB). Software route only. See note 4. |
| `softwareDVRRetention` | nil | Opts the software live spool into `SoftwareDVRRetentionOptions` (`startupMaximumBytes`, `playbackCushionBytes`, `playbackCushionSeconds`), and with that into `setSoftwareLiveDVRLimits`. nil keeps the default spool. |
| `clampsLiveResumeToWindow` | true | Whether `play()` may move a behind-live playhead by itself: a snap to the edge on a live-only source more than 45 s behind, or a landing above the retained floor when a DVR window has slid past it. `false` hands the whole decision to the host, which then also owns the eviction case. |
| `liveEdgeCushionSeconds` | nil | How far behind the live edge a live session plays, in seconds. See [`liveEdgeCushionSeconds`](#liveedgecushionseconds). |
| `recordingLookbackSeconds` | 0 | Seconds of source packets kept so `startRecording(to:from:)` can start behind the edge. 0 keeps nothing. See [Recording from behind the edge](#recording-from-behind-the-edge-ae1257). |
| `liveJoinsAtPlaylistStart` | false | Joins a live HLS ingest at the oldest segment its playlist lists instead of near the edge, for "start from the beginning" on a recording in progress. See [Starting a recording in progress from its beginning](#starting-a-recording-in-progress-from-its-beginning). |
| `liveJoinStartsImmediately` | true | Cuts AVPlayer's stall-avoidance wait short once at the live join, on an item that has reached `readyToPlay`, over a buffer that is non-empty and at least 1.5 s deep (AE#684). No host can reach this join wait otherwise. See [The tail after the first serve](#the-tail-after-the-first-serve-and-which-signal-survives-it). |
| `liveStartAudioLeadSeconds` | nil | Software path, live sessions without a DVR window. The session shows its first picture and plays on once this many seconds of audio stand ahead of the clock, so a real-time source that is briefly late does not pause it. At most 2 s. A source that opens with the lead is not held. A later pause waits for the same lead, and for 2 s when it comes within 30 s of the one before it (the start hold does not count). The start hold is reported as `.rebuffering` with this lead as its target, so a host that draws a spinner for it draws one over the first picture. See [Rebuffer progress](#rebuffer-progress). |
| `rejoinsLiveEdgeAfterStall` | true | Catch up after buffering or an outage on the native loopback when the session has no DVR window. See [Catching up after a stall](#catching-up-after-a-stall). |
| `liveRebufferResumeSeconds` | nil | Ends a mid-stream rebuffer of a live session on the AVPlayer paths with `playImmediately` once this many seconds stand buffered ahead, and publishes the value as `rebufferProgress.targetSeconds` (AE#1168). Never for the join, a seek or a pause. Ignored for VOD and on the software path. Lowered to 1 s under the forward buffer when it would not fit. A resume on a thinner cushion can stall again sooner. See [Rebuffer progress](#rebuffer-progress). |
| `liveBlockingReload` | nil (auto) | LL-HLS blocking-reload override for loopback live sessions. Auto decides from the observed upstream cadence, which is what keeps a bursty relay out of a `-15410` loop. |
| `nativeRemoteHLS` | false | Hand a remote `master.m3u8` straight to AVPlayer: no demuxer probe, no loopback. Built for `isLive: true`; a remote HLS VOD URL reaches this route anyway (AE#154). The clock here is item time; see `clock.$sourceTime` (AE#616). |
| `nativeRemoteHLSIngestFallback` | true | The #168 / #293 carriage recovery and the #363 recovery after a 401/403 refusal on the bypass. Setting it false turns both off. |
| `prefersHLSIngest` | false | Play a finished MPEG-TS playlist through the engine also where AVPlayer could play it. See [Remote HLS through the engine](#remote-hls-through-the-engine). |
| `hlsIngestTimestampOrigin` | nil | With `prefersHLSIngest`: the timestamp the segments give the start of the film, so a resume opens at its own segment. See [Remote HLS through the engine](#remote-hls-through-the-engine). |
| `nativeRemoteHLSReadinessBudgetSeconds` | nil (45 s) | How long a `nativeRemoteHLS` session may show no readiness, no failure and no reroute before it ends with `.noPlayableTrackWithinBudget` (#334). Raise it for a server transcode that is slow to start (AE#1123). Kept between 45 s and an hour. A tuning field. |
| `hostRetriesExhaustedLiveReplay` | `false` | The host owns the retry after a verified live replay exhausts the in-engine reopen: the engine publishes `liveSourceReplayExhausted` and holds production until `retryLiveSourceRecovery()`. `false` publishes `liveSourceReset` for the same exhaustion. |

1. **`dvrWindowSeconds`.** The disk budget bounds what is actually kept: a quarter of the free space, at most 2 GiB unless `liveDVRByteBudget` lifts it on the software route. So a long window on a high-bitrate channel, or on a small volume, holds less than it asks for. With several engines running, each one's quarter comes from the free space the others have not claimed yet, so a tile added on a tight volume holds less history than the first one (AE#687).
2. **`liveStartupGraceSeconds`.** nil, 0 and invalid values serve (admit) as soon as the minimum media exists, once a connect backlog has landed ([A raw stream that opens with a backlog](#a-raw-stream-that-opens-with-a-backlog)). A positive value waits up to that long for a deeper first window, and ends early once the next keyframe cannot arrive inside it (AE#936). The manifest deadline still bounds it. Before 7.71 nil meant one observed segment duration, clamped to 0.5 to 2 s. That cost every raw MPEG-TS start 1 to 2 s and prevented no rebuffer ([measurements.md › Live join: the first-serve grace](measurements.md#live-join-the-first-serve-grace)).
3. **`liveStartupSingleSegmentMinimumSeconds`.** On a long-GOP source, a second segment is another whole GOP of waiting. nil, nonpositive or non-finite values keep the two-segment minimum. A shallow first playlist can rebuffer if the next segment is late; that trade-off is the host's. `Scripts/test-long-gop-startup.sh` exercises it against paced long-GOP MPEG-TS on macOS AVPlayer.
4. **`liveDVRByteBudget`.** An explicit value replaces the 2 GiB cap, for a window that has to hold hours of broadcast, such as a recording still in progress fed in as a live source. It is still clamped to a quarter of the free space the other sessions have not claimed, and never goes below the ring's 64 MiB playback minimum.

Neither live startup option (`liveStartupGraceSeconds`, `liveStartupSingleSegmentMinimumSeconds`) changes segment cuts, TARGETDURATION, HOLD-BACK, `.standard` joins or the remote HLS bypass, and explicit holdback floors and cancellation still win.

### Audio

| Option | Default | What it does |
| --- | --- | --- |
| `audioOnly` | false | Lean audio pipeline, no video machinery. Also set automatically when the probe finds no video stream. |
| `audioBridgeMode` | `.surroundCompat` | Bridge encoder for codecs that cannot be stream-copied into fMP4. `.surroundCompat` uses EAC3 for a source with more than two channels, and FLAC for two or fewer (no surround to carry). `.lossless` uses FLAC up to 7.1 throughout and needs a sink that accepts multichannel LPCM. It also changes the language pick: a lossless track wins over a lossy one of the same language (see `preferredAudioLanguages`). A layout FLAC cannot label in fMP4 (7.1(wide) and others) goes out as 24-bit PCM instead ([formats › Layouts FLAC cannot label](formats.md#layouts-flac-cannot-label)). So does a 7.1.4 or 9.1.6 PCM bed under `.lossless`; `.surroundCompat` plays it as stereo ([formats › PCM wider than 7.1](formats.md#pcm-wider-than-71)). |
| `objectAudioRendering` | `.off` | TrueHD Atmos and DTS:X with heights (#731), in a build with the object-audio traits. See [`objectAudioRendering`](#objectaudiorendering). |
| `rendersDTSXObjectAudio` | true | `false` keeps DTS:X on the channel bridge while `objectAudioRendering` still renders TrueHD Atmos (#1060). See [`objectAudioRendering`](#objectaudiorendering). |
| `audioBitstreamPassthroughCodecs` | `[]` | tvOS, experimental: the codecs (`BitstreamCodec`) that go to an HDMI receiver undecoded, as IEC 61937 bursts. `.ac3`, `.eac3`, `.dts` (the core of any DTS track), `.dtsHD` (DTS-HD MA / DTS:X whole, type IV) and `.trueHD` (MAT, eight channels at 192 kHz). `BitstreamCodec.compressed` and `.lossless` are the two usual groups. A DTS-HD track goes whole with `.dtsHD`, as its core with only `.dts`. With both it goes as its core where the session refuses 192 kHz, and with `.dtsHD` alone it decodes there. Takes the FFmpeg host, also under a picture. VOD at speed 1 only: live, another speed, audio shaping and a route that is not HDMI decode, and a change mid-session rebuilds at the playhead. The renderer stays at full volume on this route. Needs Continuous Audio Connection off; with it on the engine decodes as before. `.trueHD` also needs `audioBitstreamMediaClock` and the `BitstreamMediaClock` trait, and decodes without them. Stereo transports need neither. The bursts go out through Remote IO, with the renderer as the clock. TrueHD decodes where tvOS grants fewer than eight channels. A host must not change the audio session's category, mode or preferred sample rate while a bitstream title plays. The engine notices a changed sample rate or mode, logs it and rebuilds, then decodes. See [formats › Bitstream passthrough](formats.md#bitstream-passthrough-to-the-receiver-tvos-experimental). |
| `audioBitstreamDTSHDHighBitRate` | false | tvOS, experimental: DTS-HD under `.dtsHD` goes over eight channels at 192 kHz (HDMI high bit rate) through Remote IO, instead of stereo. Carries the DTS:X peaks that stereo sends as their core. Some receivers play it as noise (two Denons did), so leave it to the user. Falls back to stereo where tvOS grants fewer than eight channels. Also needs `audioBitstreamMediaClock` and the `BitstreamMediaClock` trait. Without them DTS-HD always goes in stereo. See [formats › Bitstream passthrough](formats.md#bitstream-passthrough-to-the-receiver-tvos-experimental). |
| `audioBitstreamDecodesDTSX` | false | tvOS, experimental: a DTS:X track decodes instead of going out over the stereo transport, where many of its frames only fit as their DTS core and a receiver can drop out at every switch. Other DTS tracks still go. DTS:X still goes whole over eight channels where `audioBitstreamDTSHDHighBitRate` takes effect. Goes by the probe's profile, which misses some DTS:X tracks. |
| `audioBitstreamIgnoresDialnorm` | false | tvOS, experimental: Dolby Digital and Dolby Digital Plus tracks that go to the receiver carry a dialogue level (dialnorm) of -31, so it does not turn them down. A receiver may then play an Atmos track without Atmos. TrueHD and DTS go out unchanged. See [formats › Dialogue level](formats.md#dialogue-level-dialnorm-of-dolby-bitstreams). |
| `audioBitstreamMediaClock` | false | tvOS, experimental: names the HDMI output as Remote IO's clock, through a property Apple does not document (2024). Only does something in a build with the `BitstreamMediaClock` trait ([Optional components](installation.md#optional-components)), which an App Store app should leave off: Guideline 2.5.1 allows public APIs only. TrueHD and DTS-HD over eight channels go out only with it. Without it TrueHD decodes and DTS-HD goes in stereo. Stereo transports do not need it ([formats › Bitstream passthrough](formats.md#bitstream-passthrough-to-the-receiver-tvos-experimental)). |
| `audioBitstreamPassthrough`, `audioBitstreamPassthroughLossless` | false | Deprecated shorthands for `audioBitstreamPassthroughCodecs`. The first adds `BitstreamCodec.compressed` (false empties the set), the second adds `BitstreamCodec.lossless` (false takes it out), and as before only counts while passthrough is on. |
| `confirmAtmos` | false | Confirms JOC per track in the background, and republishes `audioTracks` as tracks are confirmed. Never on the start path; skipped for live and forward-only readers. On a disc it checks the selected title, and a title switch checks the new title's tracks again. |
| `preferredAudioLanguages` | empty | Audio pick for the first frame, from the engine's single probe. Ordered BCP-47 / ISO 639 tags; region and script are normalized and rank within one preference (#590). Under `audioBridgeMode = .lossless`, a lossless track beats a lossy one of the same language and at least the same channel count (AE#1303). An explicit `audioSourceStreamIndex` still wins. |
| `audioShaping` | `AudioShaping()` | Start the session with audio shaping in force (AE#923). Same value `setAudioShaping(_:)` reads and writes. |
| `audioDelaySeconds` | 0 | Start the session with a lip-sync offset already in force; positive presents audio later. Same value `setAudioDelay(_:)` reads and writes, and a `reloadAtCurrentPosition(applying:)` can correct it. |

### Subtitles and scrubbing

| Option | Default | What it does |
| --- | --- | --- |
| `preferredSubtitleLanguages` | empty | Turns on a subtitle after load, on the host-overlay path. Ranks how specifically the language matches (an explicitly opposite script is rejected, not demoted) before the descriptor. Pure convenience: unlike the audio equivalent, no reload and no extra probe. On the remote-HLS bypass it selects the matching rendition in AVPlayer once the item is ready, ahead of the system language (AE#1487). Without a match AVPlayer's own choice stands. |
| `externalSubtitles` | empty | Sidecar files registered at load, so they rank in the language preference and can join the native renditions. |
| `initialSubtitleTrackID` | nil | Turns on a subtitle after load by `TrackInfo.id`, for a host that already knows the track, such as a server's default. The id is an embedded stream index, or `externalSubtitleTrackIDBase` plus the index in `externalSubtitles`. Wins over `preferredSubtitleLanguages`; an id that names no track falls back to it instead of failing the load. |
| `prepareNativeSubtitles` | false | Declare WebVTT renditions so subtitles survive PiP / AirPlay / external display. |
| `eagerNativeSubtitleReaders` | false | Populate those renditions at load instead of on first selection, for playlists AVKit auto-selects. Only meaningful with `prepareNativeSubtitles`. |
| `nativeAudioTrackMenu` | false | List every audio track in the master so a stock `AVPlayerViewController` offers them all in its audio menu; a pick switches through `selectAudioTrack`. See [Formats › Every audio track in AVKit's audio menu](formats.md#every-audio-track-in-avkits-audio-menu). |
| `nativeSubtitlePreferredLanguages` | empty | Which rendition is marked `DEFAULT=YES`. Resolved by the same BCP-47 matching as the overlay pick, so inline and PiP / AirPlay agree (#590). Read back as `nativeSubtitleDefaultOrdinal`. It does not turn on the overlay path, so subtitles cannot show twice next to the native render. |
| `recognizesBitmapSubtitleText` | false | Read the text of bitmap cues (PGS / DVB / DVD) on the overlay path with Vision and republish each cue with `SubtitleImage.recognizedText`, for a host that draws picture subtitles in its own caption style (AE#1114). No extra reads. See [formats.md › Bitmap cues as text](formats.md#bitmap-cues-as-text-ae1114). |
| `preserveASSMarkup` | false | Emit raw ASS event lines instead of extracted text; pair with `TrackInfo.assHeader`. ASS / SSA codecs only, embedded and sidecar alike, so a session mixing an ASS track with a SubRip one switches between them without a reload (AE#587). |
| `teletextPage` | nil | Fix the DVB teletext caption page instead of letting libzvbi auto-detect. |
| `embeddedClosedCaptionPreference` | `.prefer708` | Which closed-caption format is read from captions embedded in the video. An `EmbeddedClosedCaptionPreference`: `.prefer708` shows CEA-708 and falls back to CEA-608 where 708 carries no text, on one track; `.prefer608` reads 608 only; `.both` lists the two formats as separate tracks. The default is `EmbeddedClosedCaptionPreference.engineDefault`. A reload that changes it moves a selected track that CEA-708 feeds to the track that carries that text under the new value. See [formats.md › In-band CEA-708 closed captions](formats.md#in-band-cea-708-closed-captions). |
| `serveIFramePlaylist` | false | Serve an I-frame rendition next to the master, so a stock `AVPlayerViewController` shows scrub thumbnails and scans on I-frames with no host code. See [`serveIFramePlaylist`](#serveiframeplaylist). |

### Display and HDR

| Option | Default | What it does |
| --- | --- | --- |
| `displayCriteriaOwner` | `.engine` | A `DisplayCriteriaOwner`: who writes `preferredDisplayCriteria` (AE#842). See [Display criteria](#display-criteria). |
| `suppressDisplayCriteria` | false | The engine writes no display criteria because AVKit does. The older spelling of `displayCriteriaOwner = .avKit`. See [Display criteria](#display-criteria). |
| `matchContentEnabled` | true | Mirror of `AVDisplayManager.isDisplayCriteriaMatchingEnabled`. False routes HDR through the auto-tonemap path. |
| `panelIsInHDRMode` | false | **Host assertion** that the panel is presenting HDR right now. See [`panelIsInHDRMode`](#panelisinhdrmode). |
| `attemptsHDRMasterOnUnprovenPanel` | true | Serve the HDR master to an HDR-eligible display whose panel state is unproven, and let AVFoundation's answer be the readout (AE#459). See [`attemptsHDRMasterOnUnprovenPanel`](#attemptshdrmasteronunprovenpanel). |
| `panelPresentsDolbyVision` | false | **Host assertion** that this display presents Dolby Vision, for the platforms where the engine cannot observe it (AE#493). See [`panelPresentsDolbyVision`](#panelpresentsdolbyvision). |
| `untaggedVideoColor` | `.standard` | An `UntaggedVideoColor`. `.hdr10` or `.hlg` shows a 10-bit stream with no colour description at all as HDR10 or HLG (AE#1103). See [`untaggedVideoColor`](#untaggedvideocolor). |
| `omitCriteriaColorExtensions` | false | Diagnostic lever: leave colour out of `AVDisplayCriteria` so AVPlayer re-reads it from the bitstream. |
| `keepDvh1TagWithoutDV` | false | Diagnostic lever: force dvh1 tags and a master playlist regardless of display capability. |
| `stereoPresentation` | `.automatic` | How a 3D source is presented where the system shows stereo. See [`stereoPresentation`](#stereopresentation). |
| `declaredPictureArea` | nil | The part of the frame that is picture, for a film with bars painted in. On SDR the native route declares it as a clean aperture (`clap`), so AVKit's own zoom works (AE#1260). See [Declaring the picture area to AVKit](#declaring-the-picture-area-to-avkit). |
| `declaresDetectedPictureArea` | false | Measure the picture area during the load and declare it like `declaredPictureArea` when the samples clearly agree (AE#1260). See [Measuring the area during the load](#measuring-the-area-during-the-load). |
| `pictureAreaDetectionBudgetSeconds` | 3 | The most that measurement may add to the load. Without a clear answer by then nothing is declared. |

### Dolby Vision

| Option | Default | What it does |
| --- | --- | --- |
| `dolbyVisionHandling` | `.automatic` | A `DolbyVisionHandling`. `.baseLayerOnly` presents the HDR10 / HLG base layer of a Dolby Vision source, and leaves Dolby Vision out of the container on every display. `.baseLayerOnlyForProfile7` does that for Profile 7 sources only (AE#1157). See [`dolbyVisionHandling`](#dolbyvisionhandling). |
| `forceDolbyVisionOnNonDVDisplay` | false | **Experimental (AE#455).** Serve an HEVC Profile 8.1 source as Profile 5 on a display with no Dolby Vision of its own. See [`forceDolbyVisionOnNonDVDisplay`](#forcedolbyvisiononnondvdisplay). |
| `convertsHDR10PlusToDolbyVision` | false | On a display with Dolby Vision, serve an HEVC HDR10+ source as Dolby Vision Profile 8.1, with metadata generated from its HDR10+. VOD on the native path only. Fixed at load: `reloadAtCurrentPosition(applying:)` refuses to change it. See [HDR10+ to Dolby Vision](formats.md#hdr10-to-dolby-vision). |
| `hdr10PlusHandling` | `.keep` | An `HDR10PlusHandling`. `.strip` removes HDR10+ from an H.264 / HEVC source, so the stream presents, and `videoFormat` reads, as plain HDR10. The native path drops the ST 2094-40 SEI messages (other messages in the same SEI unit stay) and `AV_PKT_DATA_DYNAMIC_HDR10_PLUS` side data before muxing, the I-frame playlist included. The software host attaches no HDR10+ to its frames (any codec). On the native path other codecs pass unchanged, so an AV1 source keeps its HDR10+ OBU metadata and still reads `.hdr10Plus`. A `nativeRemoteHLS` session plays the origin's segments as they are, so nothing is stripped there. Dolby Vision RPUs and the static HDR10 metadata are untouched. It also keeps `preferHDR10PlusOverForcedDolbyVision` from yielding. Correctable. A change rebuilds the session, and the HDR10+ label the old session found is dropped until the new one finds HDR10+ again. See [formats.md › Removing HDR10+](formats.md#hdr10-dynamic-metadata). |
| `preferHDR10PlusOverForcedDolbyVision` | false | Sodalite#245. A source that carries HDR10+ skips the `forceDolbyVisionOnNonDVDisplay` route and keeps its HDR10+. Set it when the panel takes HDR10+. See [`preferHDR10PlusOverForcedDolbyVision`](#preferhdr10plusoverforceddolbyvision). |
| `preferDualLayerDolbyVision` | false | Opt in to composing Profile 7 FEL sources on the GPU. Not recommended for a distributed app. See [`preferDualLayerDolbyVision`](#preferduallayerdolbyvision). |
| `foldsDolbyVisionFEL` | true | With the `DolbyVisionFelCurves` trait: fold a Profile 7 FEL source's enhancement layer into the Profile 8.1 RPU's luma curve. False keeps the plain conversion and its start speed (#1018). Ignored without the trait. See [dolby-vision-fel.md §7](dolby-vision-fel.md#7-curve-fold-on-the-native-route). |
| `dualLayerRoute` | `DualLayerRoute.softwareHost` | Which route composes a Profile 7 FEL picture once `preferDualLayerDolbyVision` has taken the dual-layer route. See [`dualLayerRoute`](#duallayerroute). |

### Decode and routing

| Option | Default | What it does |
| --- | --- | --- |
| `preferredDecodePath` | `.automatic` | A `DecodePath`. `.software` serves this source through `SoftwarePlaybackHost`, whatever the routing concluded. One-way: there is no `.native`. See the note below and [Overriding the decode path](#overriding-the-decode-path). |
| `softwarePathHardwareDecode` | false | H.264 and HEVC on the software path decode through libavcodec's VideoToolbox hwaccel instead of on the CPU. A session that only the upscaler, the picture processing or the 8-bit PQ rule on tvOS moved to the software path does this without the option. Open-GOP H.264 on the Apple TV 4K (1st generation) stays on the CPU either way. See [Hardware decode for H.264 and HEVC](architecture-software.md#hardware-decode-for-h264-and-hevc). |
| `transcodesVideoForAirPlayReceiver` | `false` | iOS: while a video receiver holds the wireless AirPlay route, a source it cannot be handed as it is (what the software host would draw, and AV1) is decoded here, encoded by the hardware encoder and served on the native route, so the receiver shows it. See [AirPlay and the software host](#airplay-and-the-software-host). |
| `escalatesToSoftwarePath` | `true` | Whether a failing native session may be rebuilt once on the software path (AE#561). `false` surfaces the failure as `.error` instead, for a host with its own fallback ladder (AE#629). Correctable. See the note below. |
| `upscalesLowResolutionVideo` | false | Opt in to upscaling SDR video below 1080p to the display's native pixel size (#846). See [`upscalesLowResolutionVideo`](#upscaleslowresolutionvideo). |
| `upscalesFullHDVideo` | false | Opt in to upscaling SDR 1080p video to the display with Lanczos-3. See [`upscalesFullHDVideo`](#upscalesfullhdvideo). |
| `ewaLanczos` | nil | An `EWALanczosSettings`: run a Lanczos plan whose ratio repeats (1080p and 720p to 4K) as libplacebo's EWA Lanczos (one radial pass) instead of the separable Lanczos-3. nil keeps the separable one. See [`ewaLanczos`](#ewalanczos). |
| `upscaleYieldsToAtmos` | false | tvOS: a title that starts on a Dolby Digital Plus track with Atmos stays on the native path and is not upscaled, where the software path would drop the Atmos (`objectAudioRendering` off). See [`upscaleYieldsToAtmos`](#upscaleyieldstoatmos). |
| `upscaleScaler` | `.automatic` | The scaler that upscale stage runs. `.lineArt` is a 2x line-art network for animation that also takes 1080p and 10-bit SDR (AE#1039). See [`upscaleScaler`](#upscalescaler). |
| `lineArt` | mode A, small | A `LineArtSettings`: which Anime4K mode and network size `.lineArt` runs (AE#1317). See [`lineArt`](#lineart). |
| `videoProcessing` | nil | A `VideoProcessingOptions`: tone map HDR10 titles brighter than the display to its peak (#957). nil is off. See [`videoProcessing`](#videoprocessing). |
| `deinterlaceMode` | `.auto` | A `DeinterlaceMode` for the software path: the Metal / VideoToolbox graph with a CPU bwdif fallback, or `.software` to force the CPU path. |
| `deinterlaceFieldRate` | `.field` | A `DeinterlaceFieldRate`: the hardware deinterlacer emits one frame per field (25i to 50p) or one per frame. The software fallback always runs at frame rate: doubling a CPU bwdif is the wrong trade, and a fallback should not jump to a higher cost. |
| `deinterlaceDecomb` | false | Opt in to `bwdecomb_videotoolbox` in `bwdif_videotoolbox`'s place (AE#1230): bwdif plus a per-block weave of fields that come from one picture, so 30p shows and progressive series sent as fields keep their vertical detail. Not under inverse telecine. Falls back to `bwdif_videotoolbox` when the filter is missing or fails. See [formats › Decomb](formats.md#decomb-opt-in-ae1230). |
| `inverseTelecine` | `.auto` | An `InverseTelecineMode` (#853) for hard-telecined film on the software path: `.auto` samples interlaced NTSC-rate MPEG-2, VC-1 and H.264 at load (HD where the GPU runs the filters) and, on film, matches the fields back into 23.976 fps film frames and asks the display for 23.976 Hz; `.off` always deinterlaces; `.force` matches fields whatever the sample says. Decided per load and kept for the session, see [formats › Inverse telecine](formats.md#inverse-telecine). A host that owns the display criteria (`displayCriteriaOwner = .host`) writes them before the decision exists; on a 59.94 Hz mode the film frames then show in a 3:2 rhythm, as before. |
| `nativeVideoFrameDiagnostics` | false | Decoded-frame observation on SDR native loopback playback. See [Native video frame diagnostics and recovery](#native-video-frame-diagnostics-and-recovery). |
| `nativeVideoFrameRecovery` | false | Bounded recovery when native output stops advancing. See [Native video frame diagnostics and recovery](#native-video-frame-diagnostics-and-recovery). |

- **`preferredDecodePath`.** The override applies to this session only and costs the source nothing: seeks, the audio switch and the title switch all keep working. It is the way out for the formats `VTCapabilityProbe` deliberately cannot classify, and for live H.264 / HEVC, which never reaches that check at all. On an `audioOnly` session it sends the audio to the FFmpeg host instead of AVPlayer.
- **`escalatesToSoftwarePath`** covers three cases: a native session AVPlayer refuses over the media itself (`CoreMediaErrorDomain`), a live join without an entry point the native route can open (`AetherEngine.LiveJoin`, AE#627), and on tvOS an H.264 HDR source on the media playlist to a panel known to be in SDR (`AetherEngine.H264HDRMediaPlaylist`, PR #1165).

### Session

| Option | Default | What it does |
| --- | --- | --- |
| `sharedOutputRole` | `.primary` | A `SharedOutputRole`: `.primary` or `.secondary`. A secondary engine never writes display criteria and never owns Now Playing. **Names the session.** See [Running several engines at once](#running-several-engines-at-once). |
| `autoplay` | true | False mounts paused: the load skips the terminal `play()` and settles at `.paused`, for a host that resumes later. See [`autoplay`](#autoplay). |

### Option details

#### `httpHeaders` scoping

- **On the plain `nativeRemoteHLS` bypass**, AVFoundation itself sends the headers to every host the playlists name (variants on other hosts, segments and `EXT-X-KEY` URIs), and carries them across 302 redirects. So credential headers there reach every such host, and the engine cannot narrow that. A credential that must not reach every host a playlist names should not go in `httpHeaders` on the bypass.
- **On the routes the engine fetches itself**, the per-origin credential scoping described for `HLSLiveIngestReader` applies: the ingest, the disc reader, the origin relay, the remote-HLS stand-in, the audio tap and the live subtitle renditions.

#### `maxConcurrentSourceRequests`

The most requests the reader may have open against this origin at once. It counts every path the reader fetches on: pump ranges, detour blocks, size probes, tail prefetch, the subtitle side reader, and the HLS live ingest's playlist, segment and key fetches (whose prefetch window shrinks to it, AE#678).

- nil counts without capping, and lowers the ceiling by itself after a 429/503/509.
- Set it when the provider states a limit. `1` also turns off the speculative parallel paths, which exist only to overlap with the pump.
- It counts **requests**, not TCP connections. Over HTTP/2 a session carries every request on one connection, but the origin still counts each one (AE#377).
- It is also the only ceiling. Several engines playing from one origin are bounded by this value and by what the origin refuses, not by a transport pool underneath (AE#450).
- **Live HLS ingest (`HLSLiveIngestReader`):**
  - An explicit cap that stays full ends the session with a timeout (`URLError.timedOut`) after about 70 s; the declared ceiling is never exceeded. Each fetch uses a 10 s per-attempt admission wait and retries within the 60 s contention budget, without spending the 12 s network-unreachable budget.
  - A learned cap goes over its limit once, after the first 10 s wait. Live playback cannot sit out 70 s for a limit the engine only guessed.
  - A fetch keeps its place in the wait queue across those retries, so requests that arrive while it waits between attempts do not pass it.
  - Destination and parent playlist origins are reserved atomically, so a blocked media or key CDN never holds a capped portal slot idle.
  - Multi-slot caps partition across main video and an active companion audio reader.

#### `sourceOpenPolicy`

HTTP VOD opening budgets for the playback reader and its reopens.

- `firstByteTimeout` (15 s) bounds the wait for the first data.
- `sizeProbeTimeout` (25 s) bounds the one retry and the whole size discovery, slot waits included.
- Nonpositive or non-finite values take the defaults; anything above 120 s is capped.
- A request that gets no response is retried once with an open-ended Range, and that connection stays the playback connection. Two unanswered requests fail as `.sourceOpenFailed`, instead of demoting the source to forward-only.
- A response that really has no length, or ignores Range, keeps the ordinary sequential handling.
- Origins that allow a single request run the size probes one after another. Others run them in parallel and wait for the slower ones before playback starts.
- When an open drops a failed ranged connection and switches to forward-only playback, the dropped connection's transport error cannot fail the replacement. A refusal or transport failure from the replacement itself still reaches the host.
- Live, `sequentialOrigin`, remote HLS and disposable probes keep their own budgets.

#### `detourBlockBudgetSeconds`

A detour block is a request the reader sends beside the pump's connection, for a read outside the stream (an index at the end of the file, a sparse subtitle sample far ahead). It waits at most 4 s. Then the reader gives up on it and opens a fresh connection at that offset (the rescue reconnect, #93).

Some origins answer a block they already hold at once, and anything else only behind the one upstream connection the pump is using. A local proxy that reads its provider over a single connection behaves like this. There, a block that is not held waits the whole 4 s, and the reconnect after it serves in milliseconds.

- It applies to this load's playback reader, its reopens and the attachment side reader. Other loads and other engines keep 4 s.
- It only shortens the wait. A value above 4 s keeps 4 s.
- It also caps the wait for a free request slot on the origin, which the block takes before it is sent. On an origin limited to one request at a time (`maxConcurrentSourceRequests: 1`), a block that finds the pump holding the slot reconnects after the cap.
- Values below 0.05 s are read as 0.05 s. nil, or a non-finite value, keeps the engine's cap.
- The tail prefetch beside the open keeps 4 s. It is asked once and is worth its wait.
- **Set it only for an origin like that.** On a normal remote origin a 4 MB block takes about 1 s. A cap below that sends every detour block to the reconnect, which re-anchors the stream and counts toward the #71 rate-limit streak.
- It is a tuning field: a correction through `reloadAtCurrentPosition(applying:)` takes effect when the rebuild reopens the source.

#### `sourceTailPrefetchBytes`

Every seekable HTTP VOD open fetches the last 64 KB of the file beside its head (#281). That covers the small index objects at the end of an MP4. A Matroska file keeps its whole index (the Cues) there, at roughly 20 to 30 bytes per keyframe. Once it is larger than 64 KB, reading it costs one more request in series with the start.

- `LoadOptions(sourceTailPrefetchBytes: 512 * 1024)` covers a three-hour film with a keyframe every second.
- Values are clamped to 64 KB...4 MB. nil keeps 64 KB.
- The cost is that many bytes on every open, whether or not the file keeps anything there. On a slow link they compete with the head.
- A read that needs the tail waits for the fetch only as long as the first byte of the open suggests, then reconnects. A size the link cannot deliver in that time is wasted.
- A larger tail that times out does not count against the server. Only the default size's failures can stop the engine asking that server for its tail.
- A file shorter than the size comes back whole, and that is used as the tail.
- It applies to the playback reader and its reopens. Live and `sequentialOrigin` loads fetch no tail, and a source warmed with `prewarm` keeps the tail the warm fetched.

#### `boundsResumedHeadFetch`

A VOD open asks for the first 32 MB of the file. A load with a start position reads the header from it and then seeks to the resume point. The seek cancels the rest, and a cancelled HTTP/1.1 body takes its connection with it, so the resume point pays a new connection.

With this option such a load asks for the first 4 MB only. If they have arrived by the time of the seek, the request has ended by itself and the seek goes out on the same connection.

- It pays on a fast link with a costly handshake. On a link that has not delivered 4 MB by then, the request is cancelled as before and nothing is gained.
- It costs one more request when the open itself reads past 4 MB (a large `moov`, large attachments read at open).
- It is ignored without a start position, on live, and with `heldSourceConnection`.

#### `heldSourceConnection`

Ask the source **once** and keep pulling from that connection (AE#377). Without it, the reader ends the connection when its window is full and asks again every 8 to 16 MB of drain.

**When to use it.** For an origin that punishes repeated requests, not concurrency. Some CDNs refuse new requests for minutes at a time, while serving an already open connection at full rate. Against those, the number of requests is the problem, at any range size. Measured at the reporting origin: raising 32 MB ranges to 256 MB made eight times fewer requests, and the refusals stayed the same. `maxConcurrentSourceRequests` bounds how many requests are in flight; this option removes the second request.

**Limits.** The read path is the engine's own HTTP/1.1 over a demand-driven stream task, so:

- **HTTP/1.1 only** (no ALPN; an HTTP/2-only origin is out of scope)
- the **system proxy configuration does not apply**; [`EngineNetwork.proxyConfigurations`](#proxy-configurations) does, a stream task follows its session's list like any other task
- TLS is the OS's, through the same host trust decision as every other engine session, but it has not been tested against a self-signed origin

**Behaviour.**

- When the viewer pauses, the connection ends after five seconds; resuming costs one request where the read stopped. A held connection nobody reads would cause the process-wide Network.framework starvation of AE#310.
- It applies to the playback reader. The subtitle and enrichment side readers keep the default transport, because they sit idle for minutes at a time.
- The open-time check for an origin that ignores `Range` (see `sequentialOrigin`) does not cover it, because its open is open-ended.
- **Names the session**: the transport is chosen at open, so a reload that changes it is refused.

**HLS VOD (AE#732).** A finite HLS VOD on the HEVC-in-MPEG-TS ingest (AE#268) is covered too. Playlist, key and segment requests run over one persistent HTTP/1.1 connection per origin, reused across segments, one request at a time. This is for origins that refuse h2 or new connections but serve consecutive requests on one keep-alive connection.

- Each body is streamed into the ingest as it arrives.
- When the FIFO is full, the current body may finish, but no next segment or key request starts until playback makes room. Seek, close or cancellation ends that wait.
- Only the wait for a response head has a wall-clock ceiling (45 s). A body ends on its size limit or after 30 s without a byte, never because of its duration.
- A new connection opens only on a server close, an origin change, or a seek that abandons a body with more than 2 MB left, or one too slow to arrive within 3 s. Otherwise the rest is drained and the connection kept, and the next request waits for it.
- The log names each connection's protocol and request count.

#### `sharesSourceBytes`

Readers of an HTTP(S) VOD source reuse bytes the session still holds. Concurrent random-access misses can each fetch the same range. The option is off by default.

**What shares.** The playback reader, the subtitle forward prefetcher and its landing reader, the scrub restart, every reopen of the source, the native subtitle readers, the attachment read, the Atmos confirmation pass (`confirmAtmos`), the I-frame reader and the extractor `makeFrameExtractor()` returns. `makeFrameExtractor(url:httpHeaders:)` shares too while its URL and headers are exactly the ones the session loaded with, also when the host built it before `load()`. They read from one in-memory store of source bytes in 4 MiB blocks and fetch only what it does not hold, the head and the tail an open reads included. An extractor built on a URL with `FrameExtractor(url:)`, and every custom reader, keeps its own requests.

**Two readers, one stretch.** Before a reader asks the origin for a range it claims it. A second reader that wants bytes inside a claim follows the claim's bytes from the store instead of asking again, as long as the claim gets there within 10 s. A recovery open reuses held bytes but can fetch a range still claimed by the stalled playback reader. The playback reader never waits on a side reader: it takes the stretch over, the side reader's request ends, and the side reader follows the playback reader's bytes. A reader stops its request once the next 8 MiB are already held, and continues from the store.

**Sharing the link.** A subtitle side reader still leaves the link to the video while the video fetches, but only for reads that would go to the origin: a read the store serves goes through. A waiting side reader ends its own request rather than filling its window, and the 60 s valve that lets it take the link back fires only while the video has at least 30 s buffered ([Sharing the link with video](architecture-native.md#sharing-the-link-with-video)).

**Memory.** The store holds at most `sourceByteStoreMemoryBytes` (64 MiB on iOS, tvOS and visionOS, 256 MiB on macOS). It keeps the source's head and tail and the 24 MiB behind and 32 MiB ahead of the playback reader first, then what lies ahead of any reader, and drops what every reader has passed. A block that is worth less than all it would replace is not kept.

**Disk.** A complete 4 MiB block that memory lets go of moves to the session's segment cache folder and is read back from there. It shares the session cache budget ([`sessionCacheByteBudget`](#session-cache-budget-and-status)) with the segments, which come first: the store may hold on disk only what the segments leave, and drops its least recently used blocks as they grow. Live sessions keep no blocks on disk. A session with `sessionCacheHardLimitBytes` set or a positive `sessionCacheFreeReserveBytes` keeps shared source bytes in memory only. This leaves all disk writes for these two caches subject to the segment writer's admission checks. `SessionCacheStatus.sourceStoreDiskBytes` reports the disk tier.

**Lifetime.** Created at load, kept across scrub restarts, reopens and reloads, and dropped by `stop()` and the next `load()`. A background teardown empties it, so a suspended app holds no source bytes. An item staged with [`preloadNext`](#handing-over-the-next-audio-track) is another source, so it opens without the store, and the crossing into it replaces the store with an empty one. When a response reports a different length, `ETag` (strong) or `Last-Modified` than the first one, the store empties and stays off for the session, and the log says `[SourceByteStore] validators changed`.

**One-request origins.** With [`heldSourceConnection`](#heldsourceconnection) or [`sequentialOrigin`](#sequentialorigin) (declared, or found by the reader) the playback reader's one request writes everything it brings into the store, and the side readers read only from it: they send no request of their own. Without `sharesSourceBytes` these sessions are unchanged.

What a side reader does there:

- It reads what the store holds, and waits for bytes the playback reader has not reached yet. The playback reader's writes wake it, never a timer.
- While its demuxer is still opening, it waits only for bytes up to 32 MiB ahead of the playback reader. A container's open reads its trailing elements (Matroska keeps Tags and Cues near the end), and on a sequential origin the playback reader gets there only after the whole file. Such a read ends at once with end of file, as on a truncated file, and the open goes on without them. The same holds while a subtitle reader prewarms its index right after the open. On a sequential origin that side reader then seeks by byte estimate instead of the Matroska index.
- When no playback reader is at or before its position (it has passed, or a restart has not registered the new one yet), it waits 2 seconds before it gives up.
- Giving up after the open is an I/O error, not end of file, until a seek moves the reader. So a subtitle reader restarts later instead of taking the track for finished. During the open it is end of file.
- An extractor from `makeFrameExtractor(url:httpHeaders:)` is the exception. It does not share here and sends its own requests, as without the option.
- A side reader whose open finds neither the source's length nor its head in the store does not open.

A sequential origin's GET is kept only when its answer states the length (`Content-Length`). Once the session ends, a reader that outlives it (an extractor `makeFrameExtractor()` returned and the host kept) reads the origin again. A session that ends in an error keeps the ban until `stop()` or the next load, because its readers may still be mounted and would otherwise all ask the origin at once.

**Ignored** for live sources, custom readers and `nativeRemoteHLS`. **Names the session**: a reload that changes it is refused.

`aetherctl play --shares-source-bytes` turns it on; its tick and end summary count network and store bytes per reader.

#### `sequentialOrigin`

Declares an origin that fakes its range answers: one long-lived unranged GET, no ranged probes, a non-seekable byte source (pb). Requires `declaredDurationSeconds` on VOD. `$isSequentialOrigin` reports whether a session is served this way, declared or found by the reader.

**What the host must do.** A host that needs a position this session cannot reach reopens the source (an IPTV archive at a shifted start) or tells the user. An audio switch is a fresh `load` at the position with `audioSourceStreamIndex`.

- **The session plays from the start**, so a `startPosition` given to `load()` is not honoured.
- **The engine seeks to 0 by itself once the item is ready.** AVPlayer treats the growing append playlist as an EVENT playlist and would otherwise start a few seconds behind its edge. On an autostarting load the seek waits for `.loading` to end and logs `replaying seek stashed during load to 0.00s (#178)`, the same line a host seek stashed during the load prints. It is not one, and the host has nothing to do about it.
- **Seeking outside what the session holds is unavailable.** On the loopback route, a target inside the `$residentRanges` span that reaches the producer's current end (the last span) lands from the segment cache. Any other target, and every seek on the software host, is rejected as `.sourceNotSeekable`; the host re-requests the archive at a shifted start (AE#958). `canSeek` stays false, so a host offering in-cache seeks checks `residentRanges` itself.
- **`selectAudioTrack` is ignored**, because it could only reopen at byte 0.
- **On a live load** it does not change how the source is opened: a live source is read over one connection from where it joins, declared or not.
- **A seek is never repaired with a restart.** Elsewhere a seek into a segment without a keyframe in reach re-cuts that segment first (AE#412). That re-cut is a restart, which this session does not have, so the seek goes out as asked and AVPlayer starts on the next keyframe (AE#1117).
- The first append playlist waits for more media than AVPlayer's first reload interval (one `TARGETDURATION`), at most 2 s past the first segment.
- An AirPlay hop on such a session moves the item onto the LAN address instead of reopening the source, since a reopen could only start again from byte 0.

**Found without the declaration.** The reader may find a URL source forward-only by itself: the origin ignores `Range`, or refused the ranged open twice and served a plain GET (AE#693). If its container states a duration, it is served this way without the declaration.

- For an MPEG-TS source, a stated `Content-Length` allows estimating a duration.
- The open confirms a 200 answer with a one-byte range, because some CDNs answer a cache miss that way.
- `loadedOptions` then reads `true`, with that duration declared.
- Without a duration it stays on the software path.

**Caught when undeclared.** An undeclared origin that fakes ranges is caught at the first ranged reconnect that starts inside bytes the reader already holds: it asks for 4 KB early and compares them. The session fails as `.sourceFabricatesRanges` before any of that body is played (AE#958).

#### `timelineOrigin`

The item second a remote HLS stream's first segment shows. Set it when a server restarts a remux at a resume point and lists only what follows, numbering it from zero (Silo's `timeline_offset_seconds`). The engine then presents the stream on the item's timeline, so the host reads item time everywhere and maps nothing:

- AVPlayer's own time and duration, and with them AVKit's Now Playing (elapsed time, length, scrubbing in Control Center).
- `currentTime`, `sourceTime`, `duration`, `startPosition` and `seek(to:)`.
- External sidecar cues, which are timed on the item.

**How.** The load always puts the local relay in front of the origin, and every media playlist it serves starts with `#EXT-X-GAP` entries that cover `0..<origin`. AVPlayer never fetches those, and it counts the item from the playlist's first entry, not from the segments' timestamps. A playlist that is finished when the load opens it reads `origin + stream` as its duration. One AVPlayer opened while it still grew (`EVENT`, no `EXT-X-ENDLIST`) keeps no duration for the whole session, even after the end arrives (measured on macOS 27: `item.duration` stays indefinite, only `seekableTimeRanges` grows), so `duration` stays 0 there and AVKit shows no length.

**Seeks before the origin.** That part of the item is not in the stream. A `seek(to:)` there is not performed: the engine sends the target on `timelineGapSeek`, `seekEvents` reports it as `.rejected(.beforeTimelineOrigin)`, and playback stays where it was. That holds while the session loads or rebuilds too: such a seek is refused at once instead of being held for after the load. A jump there that the engine did not make (AVKit's transport, Control Center, the lock screen) is reported the same way once the scrub has settled for 0.3 s, with where it ended, and AVPlayer waits paused in the gap meanwhile. The host reopens the stream at the target. A target less than 0.05 s before the origin lands on the origin, and so does a `startPosition` before it.

**Rules.**

- Needs `nativeRemoteHLS`, a URL and a VOD source. Otherwise the load throws `AetherEngineError.timelineOriginNeedsRemoteHLS` before it touches the running session. A live window slides, and the gap entries would take numbers real segments held a refresh earlier.
- An HLS stream in MPEG-TS stays on the bypass too: the finite-TS ingest reroute (AE#268, AE#990) is skipped, since only the bypass carries the gap.
- If the relay cannot start, the load throws `AetherEngineError.timelineOriginRelayUnavailable` rather than play on the stream's own clock.
- nil, zero, negative and non-finite values mean no origin, and such a load is exactly what it was before.
- A load-identity field: `reloadAtCurrentPosition(applying:)` refuses a change. A reopen at another point is a new `load` with that point's origin.

#### `skipsContainerAttachments`

Matroska carries the fonts of its ASS subtitles as attachments, tens of megabytes on anime releases. By default the engine reads them after the first frame on a second reader (see [`readsContainerAttachmentsAtOpen`](#readscontainerattachmentsatopen)). With this option on, it does not read them at all.

- `fontAttachments` stays empty, and a Matroska cover image is not reported in `metadata`. Tracks, their indices and packets are unchanged.
- It suits a host that renders text subtitles itself, or does without the embedded fonts. A host that renders ASS with them (see [formats.md › Authored ASS styling](formats.md#authored-ass-styling)) leaves it off.
- Other containers are unaffected.
- Correctable through `reloadAtCurrentPosition(applying:)` on a URL source, which re-runs `load()`.
- `AetherEngine.probe(...)` honours it too (AE#1029). Without it, a probe of a Matroska file pays for the whole attachment set, so a probe under a `ProbeLimits.maxInputBytes` smaller than the fonts stops with `ProbeError.inputLimit` instead of answering from the header. With it, `SourceProbe.metadata` has no Matroska cover image.

#### `decryption`

Clear-key CENC keys for an MP4 or fragmented MP4 whose samples are encrypted (ISO/IEC 23001-7). No DRM system is involved. The host holds the keys in the clear (AE#1180).

```swift
let keys = ClearKeyDecryption(defaultKey: key)                 // one key for every track
let byID = ClearKeyDecryption(keysByKeyID: [keyID: key])       // keys by the key ID in the track's tenc box
try await player.load(url: url, options: LoadOptions(decryption: keys))
```

- **`ClearKeyDecryption(defaultKey:keysByKeyID:)`** takes 16-byte keys and 16-byte key IDs. It returns nil for any other length, and when no key is given at all. With both, a sample whose key ID is not in `keysByKeyID` uses `defaultKey`.
- **The demuxer decrypts every sample** before either route sees it. The native route serves clear fMP4 (plain `avc1` / `mp4a` sample entries, no protection boxes), and the software path decodes clear samples. Every open of the session carries the keys. That covers the probe, each reopen and rebuild, the scrub stills (`makeFrameExtractor()`), the I-frame rendition, the embedded subtitle readers, the Dolby Vision record audit and the Atmos confirmation. `probe(url:options:)`, `probeDolbyVisionEnhancementLayer(url:options:)` and `swDecodeProbe(url:options:)` read them too.
- **Without keys, an encrypted source fails the load** with `AetherEngineError.encryptedWithoutKey` and `PlaybackErrorKind.encryptedWithoutKey`. Nothing is decoded. Before this option the same file reached a decoder as ciphertext and stalled with a black picture. A demuxer that meets an encrypted sample it has no key for drops it and fails the read, whichever reader it is, so a `FrameExtractor(url:)` a host builds itself refuses the source too.
- **A probe under `ProbeLimits` or a `ProbeCancellation` does not refuse at open.** Its base pass reads no packets by contract, so it reports the streams from the header. A detail pass that reads a sample meets the same refusal.
- **A wrong key fails the load** with `AetherEngineError.decryptionFailed` and `PlaybackErrorKind.decryptionFailed`. CENC has no key check value and a wrong key of the right length decrypts to noise, so while the source opens the engine decodes the first few samples of every audio and video track from its first sync sample (`DecryptionKeyCheck.samplesPerStream`). A track with more failed or concealed frames than clean ones did not decode. The load fails when a video track did not decode, or when no track did. An audio track FFmpeg cannot decode beside tracks that play does not refuse the source. The check runs once per load, not again on scrub restarts, stills or the I-frame reader. A `keysByKeyID` that names none of a track's key IDs, with no `defaultKey`, fails the same way. Measured on 320x240 H.264 + AAC: the load failed in 0.1 to 1 s on both routes. Before, the native route played a black picture to `.ended` and the software route showed noise and stopped, with no error on either.
- **Keys for a clear source change nothing.** Its samples decode, so the check passes.
- **A file that starts clear fails where its encryption is read.** A packager can leave the first seconds clear (a "clear lead"). The checks at open read only the start, so such a file opened without keys passes them. The session fails with `.encryptedWithoutKey` when a reader reaches the first encrypted sample, and no revive reads the sample again. On the software route that is when playback gets there. On the native route the segment producer reads ahead of the playhead, so it fails within seconds of the start, or `load()` itself throws `AetherEngineError.encryptedWithoutKey` when the producer gets there before the load returns. A key ID that first appears later in the file, with no key for it and no `defaultKey`, fails the same way with `.decryptionFailed`. A VOD session only; a live one keeps its own recovery (`liveSourceReset`, `.liveSourceUnavailable`).
- **A wrong key on such a file is not caught.** The clear samples decode at open, and the encrypted part plays as noise.
- **Which stretch counts as clear is movdec's reading.** A fragment without a `senc` box under a `tenc` that defaults to clear is clear. movdec reads no `seig` sample group, so a stretch marked clear only by one is read as encrypted. Without keys that fails the load with `.encryptedWithoutKey`. With keys the clear samples are decrypted to noise, and the load fails with `.decryptionFailed`.
- **The keys are secrets.** The engine never logs them, and `ClearKeyDecryption`'s `description`, `debugDescription` and mirror report only whether a default key is set and how many key IDs there are. They need no `EngineLog.registerSecret(_:)`.
- **Names the session.** `reloadAtCurrentPosition(applying:)` refuses a change. Load the source again with the new keys.
- **Scope.** MP4 and fragmented MP4 only. Encrypted HLS, DASH `ContentProtection` and DRM (FairPlay, Widevine) are not handled here. Which schemes the demuxer decrypts is in [formats.md › Encrypted MP4 (clear-key CENC)](formats.md#encrypted-mp4-clear-key-cenc).

#### `readsContainerAttachmentsAtOpen`

Off by default. The session's own open then passes over a Matroska source's attached files, and a second reader fetches them once the first frame is up (AE#1129). The fonts used to sit in front of the first frame: 94 MB of them took the first frame from about 1 s to 12 s over a 68 Mbit/s link.

- **`fontAttachments` and a Matroska cover arrive after `load()` returns.** Both are `@Published`, so observe `$fontAttachments` (and `$metadata` for the cover) instead of reading them once at load. A host that keeps the fonts in a per-title cache can render with that cache at once and refresh when the list lands.
- **The second reader shares the link with playback.** It starts once the first frame is up and playback holds 15 s ahead, or everything is buffered (it waits at most 10 s for that after the first frame, and up to 30 s for the first frame itself; a source without a picture skips that part). It reads the attachments in one pass, so they take longer than at open: 16.4 s instead of 11.5 s for the 94 MB above. Playback did not stall meanwhile.
- **On the software path the cushion depends on `bufferedPosition`,** which before AE#1202 stopped at the first audio timestamp jump of a Matroska file. The wait then always ran its full 10 s. It now reads the real read-ahead, so on a fast link the fonts land about a second after the first frame on both paths. AE#1246 closed the same stall for FLAC audio, whose blocks do not fit whole milliseconds.
- **`readsContainerAttachmentsAtFirstFrame` skips that wait.** The second reader then opens right after the first frame (still up to 30 s for the frame itself). The first frame is not delayed, because the session's own open still passes over the attachments, but the read now shares the link with the thinnest part of the startup. It is meant for a host that draws ASS with the embedded fonts on a slow link, where the default can leave the signs of the first 10 s in a fallback font. No effect where the read happens at open or not at all.
- **It runs on every Matroska source,** because only an open can tell whether a file has attachments. On a file without them it costs two requests and about 390 KB (the head and a 64 KB tail read), 92 ms in the measurement above.
- **It follows the session's requests.** It uses the session's header store, so a token rotated through `updateRequestHeaders(_:)` reaches it, and it does not start on an origin that has dropped to one request at a time since the load (`[Attachments] skipped: ...`).
- **Turn this on** for a host that reads `fontAttachments` once at load and cannot follow the publisher. The read then happens at open, as before, and the list is complete when `load()` returns.
- **The engine reads at open by itself where a second reader is not possible:** live sources, a custom reader without an independent cursor, `sequentialOrigin`, `heldSourceConnection`, and an origin already limited to one request at a time. The log says why with `[Attachments] read at open: <reason>`.
- **`$attachmentReadState` says when the read is over (AE#1226).** `fontAttachments` publishes nothing for a file without fonts or a read that failed, so a host that holds its ASS lines until the fonts are there ends the hold on this instead:

  | State | Meaning |
  | --- | --- |
  | `.notApplicable` | Nothing to read: no load, a load that failed, `skipsContainerAttachments`, a container other than Matroska (set as soon as the probe knows it), or the `nativeRemoteHLS` bypass. |
  | `.pending` | The load is running or the side read has not finished. `fontAttachments` may still change. |
  | `.finished(fonts:bytes:)` | The read is over. `fonts` is 0 for a file without fonts. Set after `fontAttachments`, so a sink on this finds the list filled. |
  | `.failed` | The side read did not finish: its open or read failed, the custom reader gave no independent cursor, or the origin dropped to one request at a time. `fontAttachments` stays empty. |

  A read at open (this option, or the cases the engine picks itself) is `.finished` when `load()` returns. Every load reads again, a reload of the same item too (an audio switch, `reloadAtCurrentPosition`): the state goes back to `.pending`, and on the side read `fontAttachments` is empty until it lands again. A host that keeps the fonts it already staged for the title need not hold its lines for that.
- The side read logs `[Attachments] side read: <n> font(s), <bytes> B, cover=<yes|no>, <ms> ms`, or that it failed. A failure leaves `fontAttachments` empty and never fails the session. The log text is for people; key code on `$attachmentReadState`.
- No other reader reads attachments: the embedded subtitle readers, scrub stills, I-frames, the Atmos and Dolby Vision passes and every reopen of the source skip them.
- Ignored when `skipsContainerAttachments` is on. Correctable through `reloadAtCurrentPosition(applying:)` on a URL source.

#### `liveEdgeCushionSeconds`

How far behind the live edge a live session plays, in seconds. It is the buffer a viewer on a slow or unsteady link has against the channel (other players call it "buffer duration" for IPTV).

- It only ever moves the playhead further back than the path's own safe distance, clamped to `LiveEdgePolicy.maximumEdgeCushionSeconds` (45 s).
- The join waits until that much media is available behind the newest. A live HLS origin's listed backlog fills it at link speed (the ingest joins deep enough). A raw MPEG-TS channel fills it only at real-time speed (1x) after its connect burst.
- A session holding the cushion reads `isAtLiveEdge`.
- It cannot help a link slower than the channel's bitrate.

Per route:

- **Loopback:** raises the served `HOLD-BACK` and the first-serve gate, sets the minimum for `.fastZap`'s bounded start, and extends the first-serve deadline. The gate is waited out before the item is attached, so AVPlayer's playlist timer (about 20 s on tvOS) never runs during it (AE#851).
- **Software path:** sets the join lead, the landing holdback, and the cushion a rebuffer refills before resuming. Without `dvrWindowSeconds` the host keeps a packet ring that deep but still publishes no rewind window, so seeks stay refused.
- **Software path, ring depth:** without `dvrWindowSeconds` that ring starts deep enough for a join on a source that delivers in 10 s bursts: the join lead plus one burst plus 15 s (41 s for a 2.5 s cushion), or the cushion plus 15 s when that is deeper. The ring fills while the connect burst lands, before the join knows how the source delivers, so a shallower one would already have dropped the keyframe a deep start needs. A source with longer bursts grows it further. A rebuffer never waits for more media than the ring can hold: its resume target, which grows with the source's delivery unit and with any stall the source has had, is capped 2 s under the ring's depth (AE#1267). A playhead the ring has already dropped (a long pause, or a hold past the ring) moves to the keyframe at the join lead behind the newest media, never further back than the ring reaches, and plays on from there. The oldest keyframe would be the next one the ring drops.
- **`nativeRemoteHLS`:** sets `AVPlayerItem.configuredTimeOffsetFromLive`, kept across stalls and never below the origin's `recommendedTimeOffsetFromLive`.

#### `objectAudioRendering`

Renders TrueHD Atmos and DTS:X with heights (#731). Needs a build with the `TrueHDObjectAudio` / `DTSXObjectAudio` package traits (off by default, [Installation › Optional components](installation.md#optional-components)).

- Without a codec's trait, the option is accepted, but that codec keeps `audioBridgeMode` (the channel bridge), and the automatic audio pick does not prefer it.
- `AetherEngine.OptionalComponent` tells a host which codecs a build renders.

**Values.**

- `.render(SpatialSpeakerLayout)` builds that bed from TrueHD Atmos's lossless channel presentation steered by its objects, or routes DTS:X's heights into it (`.l512`, `.l514`, `.l712`, `.l714`, `.l916`). It delivers the bed in the form the output route carries, chosen at load:
  - 24-bit PCM (`ipcm` over HLS, 1.15 Mbit/s per bed channel, the rendered bed bit for bit), unless the route plays over AirPlay (an AirPlay port in the session's route; on macOS an AirPlay default output device)
  - then Apple Positional Audio (lossy, 320 kbps per bed channel)
- `.apac(SpatialSpeakerLayout)` and `.lpcm(SpatialSpeakerLayout)` force one form.
- `SpatialSpeaker` names the positions.

tvOS sends either form to an Atmos receiver as Dolby MAT, and iOS plays either as Spatial Audio. The rendered bed replaces the lossless 7.1 the bridge would deliver, so it is the host's choice.

**Which sources.** At 48 kHz, on OS 26+, only these:

- TrueHD that FFmpeg marks Atmos
- DTS-HD Master Audio whose first frames decode as DTS:X, whatever FFmpeg's label. DTS:X renders into `.l714` or `.l916`, and a smaller layout gets `.l714` (the receiver maps it onto its speakers).

Anything else, or any failure to start, keeps `audioBridgeMode` (on the software host, the PCM decode).

**Software host.** It honours the option too, on VOD sessions.

- TrueHD Atmos and DTS:X are rendered for the sample-buffer audio renderer, as PCM or APAC by the same rule.
- An E-AC-3 JOC track (6 channels, 48 kHz) is handed to the renderer still compressed, once the system's Atmos decoder is registered in the process. So its objects survive, not just the channel-bed core.

**Automatic audio pick.** With the option on, the automatic pick prefers a track labelled TrueHD Atmos or DTS:X over the other tracks of the same language. "The same language" is that of the `preferredAudioLanguages` match; or of the default track when no preference decides; or every track when no audio track is tagged at all.

- It never prefers across a language or dub, and never over an explicit `audioSourceStreamIndex`.
- It only applies where the bed can be rendered: a VOD video session, on the loopback route or the software host, on OS 26 or later.

**Keeping DTS:X on the bridge.** `rendersDTSXObjectAudio = false` keeps every DTS track of the load on `audioBridgeMode`, while TrueHD Atmos still renders into the asked layout (#1060).

- Use it when TrueHD Atmos should go into a small bed (5.1.2, say) but DTS:X should stay on the 7.1 bridge instead of becoming 7.1.4.
- It holds for the whole load, so a viewer switching between a TrueHD Atmos track and a DTS-HD MA track needs no reload, and the host does not have to know before the first frame whether a DTS-HD MA track carries X.
- The automatic audio pick then does not prefer a DTS:X track.
- The default, `true`, renders both codecs as before. A `reloadAtCurrentPosition(applying:)` can change it.

See [formats.md](formats.md#truehd-atmos-with-heights) and [DTS:X](formats.md#dtsx-with-heights).

#### `serveIFramePlaylist`

Serves an I-frame rendition next to the master, so a stock `AVPlayerViewController` shows scrub thumbnails and scans on I-frames with no host code. Hosts with their own transport bar use `scrubThumbnail` instead.

- One still per segment. An SDR source gets its own keyframes at full resolution. An HDR10, HLG or Dolby Vision source gets tone-mapped 640-pixel Motion JPEG stills, because AVKit shows no scrub thumbnail from a PQ or Dolby Vision keyframe.
- Opens a second reader on the source.
- Reads ahead while the link is idle. Every segment within 30 of the playhead's is read first, nearest first, then the coarse rungs of the still ladder. An HDR source's JPEG is built at the same time, so a thumbnail near the playhead is answered from the cache instead of after a read and a tone map. The prefetch runs under the still ladder's rules (15 s after the start, 30 s buffered, nothing else in flight on the origin) and stops with `generatesBackgroundScrubPreviews = false`. Inside the window it reads back to back as long as those hold; the coarse rungs after it keep one read every 2 s.
- AVKit's requests come before the prefetch, and the newest request goes first. When the scrubber opens, AVKit asks for dozens of stills spread over the whole title (57 in one measurement); the still under the finger no longer waits behind them. A request AVKit gave up on (its connection closed) reads nothing. The ladder then shares the rendition's reader and cache instead of opening its own. The log says `[StillLadder] reading through the I-frame rendition`.
- It is absent in these cases, and one log line says why:
  - live
  - sources whose segment boundaries are not keyframes (`planNotKeyframeAligned`)
  - `sequentialOrigin`, `heldSourceConnection`, single-request origins, discs
  - a custom `IOReader` whose `makeIndependentReader()` returns nil, so there is no second reader for the stills (`noSecondReader`)
  - media-playlist routing. The usual case is an HDR10, HLG or Dolby Vision title on an output that is not presenting HDR, such as an Apple TV locked to SDR, where AVFoundation accepts no master form for PQ content (AE#682).
  - a Dolby Vision Profile 5 / 10.0 source in a build without the `DolbyVisionStillReshaping` trait

#### Display criteria

`displayCriteriaOwner` says who writes `preferredDisplayCriteria` (AE#842):

| Value | Meaning |
| --- | --- |
| `.engine` | Writes range and rate before the item loads, and defers to `suppressDisplayCriteria`. |
| `.avKit` | AVKit's write from the item. |
| `.host` | A host that writes its own criteria before `load()`, or none, so the panel stays in the output format chosen in tvOS Settings (a Dynamic Range "System" setting). See the note below. |

- **`.engine`.** A primary engine load credits elapsed load time since its synchronous criteria write against the 200 ms brief play-gate grace, while still running an immediate entry poll before starting playback.
- **`.engine` after a failed probe.** When the first open of a VOD URL fails, the engine opens it once more. On the native route it writes no criteria until that second open has read the format and frame rate (AE#1460). If the second open fails too, the load throws and the panel stays in the mode it had, which can be the previous title's HDR mode until `stop()` or the next load. On the software route it only clears what the previous title left behind; if only the second open finds that the URL is an HLS playlist, it clears before handing off to the remote-HLS route below. If the first open already finds that, nothing is cleared up front and the remote-HLS rule below applies.
- **`.engine` on remote HLS.** There is no probe on this route, so the engine acts once AVPlayer reports the format. HDR writes criteria, and SDR clears what the previous title left behind.
- **`.host`.** The engine never writes, and clears only criteria it left applied itself. It uses the full 200 ms brief play-gate budget instead of AVKit's one second, reads the panel as on its own path, and still waits out a switch it sees running.
- `.avKit` and `.host` win over `suppressDisplayCriteria`. A `.secondary` engine never writes.

**`suppressDisplayCriteria`.** The engine writes no display criteria because AVKit does (`AVPlayerViewController.appliesPreferredDisplayCriteriaAutomatically`). It is the older spelling of `displayCriteriaOwner = .avKit`, and the setting for previews and headless runs.

- On HDR and Dolby Vision content, the play gate waits up to a second for AVKit's write, and the panel readout is skipped. A host that keeps the panel in its system format wants `.host` instead (AE#842).
- A host may clear `preferredDisplayCriteria` itself between loads (when leaving full screen for a preview). That no longer leaves the engine wrongly skipping its write for "the same format": the next non-suppressed load reads the display manager, finds nothing set, and writes again (AE#678). Clearing through `stop()` is still cleaner, because it resets the engine's record in the same step.

#### `panelIsInHDRMode`

A **host assertion** that the panel is presenting HDR right now. It also decides whether the HDR10-to-DV upgrade is accepted up front.

- On every platform it is added to the engine's own readout (either one is enough); it does not replace it. It is no longer limited to `suppressDisplayCriteria` hosts (AE#459).
- The readout it backs up is `currentEDRHeadroom > 1`, which only answers around a dynamic-range transition. An Apple TV whose output format is locked to HDR never makes one, so it reads as an SDR panel forever. On tvOS 27 the property has stopped answering at all on at least one box.
- A wrong assertion costs one in-place media-playlist fallback (`-11848`), not the item.
- An in-place rebuild (an audio pick, a custom-source reload) runs no handshake. It routes on the load's readout and display eligibility, together with the session's current assertion and the remembered refusal, not on this option alone (AE#541).

#### `attemptsHDRMasterOnUnprovenPanel`

Serves the HDR master to an HDR-eligible display whose panel state is unproven. AVFoundation's acceptance or refusal then provides the answer `UIScreen` will not give (AE#459). VOD and live. Set it false on a host that knows its display is SDR.

**Why.** It replaces `currentEDRHeadroom` as the signal, and that property is measurably unreliable. On one Apple TV 4K 3rd gen on tvOS 26.6 it read a flat 1.00 across 46 samples of HDR content, while the TV's own info display reported HDR. Later the same day, with the same box, output format and title, it read 1.20. The panel was presenting HDR and the property was wrong; what moves it is unknown.

**What the media-playlist fallback costs** on such a panel is not the picture but parts of the manifest: the SUBTITLES rendition, the AUDIO rendition (the only place AVFoundation reads an HLS language from), and SUPPLEMENTAL-CODECS.

**Behaviour.**

- A panel that already proves HDR through the headroom skips the attempt.
- A refusal costs one in-place media fallback, measured at 223 ms end to end (`-11868` after 54 ms, zero `errorLog` events, position kept, no visible black frame). It is remembered for the process, so a truly SDR display pays it once, not per title.
- A panel that refuses silently costs more. The refusal then only shows when the withheld i-frame playlist times out, about 3.2 s on an Apple TV 4K over a cable that cannot carry the HDR link (AE#1143). A return from the background clears the latch, so such a panel pays that once per foregrounding.
- Live tries too: the refusal arrives before the first frame, so the live fallback's rejoin at the edge (#130) lands where the session was joining anyway.
- An ATTEMPT does not change the published `videoFormat`. An ACCEPTANCE does: a master AVFoundation has not refused after the settle window publishes the presented format. That is a stronger reading than the headroom, not a replacement for it.

#### `panelPresentsDolbyVision`

A **host assertion** that this display presents Dolby Vision, for the platforms where the engine cannot observe it (AE#493). `AVPlayer.availableHDRModes` is `API_UNAVAILABLE(macos)`, so a Mac has no per-mode table at all. `eligibleForHDRPlayback` answers for HDR10 and HLG but not for this: it proves EDR, not that AVFoundation will accept a DV variant here.

**What setting it does.**

- Publishes `videoFormat = .dolbyVision` and asks the tvOS display-criteria handshake for `dvh1`.
- It implies HDR support, because DV is an HDR format. It does not imply HDR10 or HLG capability.
- Profile 7 and AV1 Dolby Vision are still gated on it.
- Asserting also disables `forceDolbyVisionOnNonDVDisplay`, the tvOS route for that panel class (AE#455).
- An assertion only ever adds, so `false` cannot hide a capability the system reports.

**What it does not decide.** The packaging of a Profile 5, 8.1 or 8.4 source. Those three serve byte-identical manifests and segments either way (measured on macOS against the matched Dolby grades).

**A wrong assertion** costs one in-place media-playlist fallback (`-11868` / `-11848`) at the same position, where AVPlayer tone-maps the base layer. It is correctable mid-session through `reloadAtCurrentPosition(applying:)`. That safety net covers only item failures. The claim still affects HDR readiness on the route, since it implies `supportsHDR`.

#### `stereoPresentation`

How a 3D source is presented where the system shows stereo (visionOS; every other system plays it 2D as before).

- `StereoPresentation.automatic` keeps an MV-HEVC stream's second view (`lhvC` in the init) and presents the side-by-side or over-under packing a container declares (Matroska `StereoMode`).
- `.sideBySide` / `.overUnder` say what a file's name alone says.
- `.mono` plays 2D.
- A stereo session declares `REQ-VIDEO-LAYOUT="CH-STEREO"` (EXT-X-VERSION 12), and a packed frame gets Apple's `vexu` in its sample entry.
- Frame packing is signalled on HEVC only (AVPlayer refuses a packed H.264 init over HLS), so a packed H.264 frame plays 2D.
- A stereo session that AVPlayer refuses at startup is rebuilt once in 2D, at the same position (`stereo: AVPlayer refused the 3D session at startup; rebuilding it in 2D` in the log). A `load()` still waiting follows the rebuild. The 2D session arms nothing, so it cannot loop.
- `$sourceVideoStereoLayout` reads what the source declares, whatever the presentation. See [Stereo layout](#stereo-layout).

**Dolby Vision Profile 20** is Dolby Vision on MV-HEVC. Its base view is a Profile 5 base view with a Profile 5 RPU (the per-frame Dolby Vision metadata), and the second view sits in NAL units of its own layer.

- In stereo it goes out as it is: `CODECS="dvh1.20.LL"`, the source's own record (profile 20, version 3.0), and `lhvC` in the init.
- In 2D (every system but visionOS, or `.mono`) it is served as Profile 5: `CODECS="dvh1.05.LL"`, the record rewritten to profile 5. The second view stays in the samples and the decoder skips it.
- The rewrite also sets the record's version to 1.0. VideoToolbox refuses a Profile 5 record that says 3.0 (`-12910`).
- Not yet confirmed on a Vision Pro. The macOS 27 AVPlayer and the visionOS 27 simulator both refuse `dvh1.20` over HLS (`-12927` with `CH-STEREO`; macOS says `-11848` without it), while the same init and segments play as a local file on both. On such a refusal the session falls back to 2D (above), so the title still plays.
- A tuning field: `reloadAtCurrentPosition(applying:)` carries a change.

#### `dolbyVisionHandling`

`.baseLayerOnly` presents the HDR10 / HLG base layer of a Dolby Vision source, and leaves Dolby Vision out of the container on every display: plain `hvc1` / `av01` sample entry, `dvcC` stripped, no `SUPPLEMENTAL-CODECS`, HDR10 / HLG display criteria. `videoFormat` reads the base layer's format, while `sourceVideoFormat` and `sourceDVProfile` keep saying what the file carries.

**When to use it.** It is the route a host offers as "Dolby Vision: off (HDR10)", for a source whose Dolby Vision is wrong but whose base layer is right. The reported case: a remux carrying a Profile 7 RPU under a container record that claims Profile 5. A player that believes the record decodes YCbCr as IPT, and the picture comes out green / violet.

**Applies to** HEVC Profile 7 / 8.1 / 8.4, AV1 Profile 10.1 / 10.4, and a Profile 5 (or AV1 10.0) record whose VUI declares a BT.2020 YCbCr PQ or HLG base. A Profile 5 whose VUI is unspecified carries IPT-PQ-c2. It has no base layer to present, so it keeps its route, and the engine says so in the log.

- Takes precedence over `forceDolbyVisionOnNonDVDisplay`.
- A tuning field, correctable through `reloadAtCurrentPosition(applying:)`. Under it, a Profile 5 record the VUI contradicts also stops refusing the software path.

**Profile 7 only.** `.baseLayerOnlyForProfile7` (AE#1157) is `.baseLayerOnly` for a Profile 7 source and `.automatic` for every other profile. It is for a host that offers "play Profile 7 as HDR10" next to the FEL curve fold (`foldsDolbyVisionFEL = true`) and the plain 8.1 conversion (`false`), without taking Dolby Vision away from streaming-style 8.1, 8.4, 10.x or Profile 5 titles.

- The load decides it once the source is open, so it costs no second open and no extra mode switch.
- The profile is the one the session routes as. A Profile 5 record whose own RPU reads Profile 7 ([#532](formats.md#a-profile-5-record-its-own-rpu-contradicts-532)) counts as Profile 7. That check runs only for a VOD URL source, so on a custom reader or a live source such a record stays Profile 5 and keeps its route.
- `AetherEngine.sessionDolbyVisionHandling` says what it resolved to, `.automatic` or `.baseLayerOnly`, once `load` returns. Read that rather than resolving `sourceDVProfile` yourself, which shows the record, not the #532 correction.
- The `[AetherEngine] dolbyVisionHandling=baseLayerOnlyForProfile7 resolved to ...` log line says the same.
- Also a tuning field. A correction that resolves to the handling the title already plays under (`.baseLayerOnly` to `.baseLayerOnlyForProfile7` on a Profile 7, `.automatic` to it on an 8.1) is installed without a rebuild, and the outcome reads `rebuilt: false`.

See [formats.md](formats.md#dolby-vision-signaling).

#### `untaggedVideoColor`

Tells the engine what a video stream is when the stream says nothing about its colour (AE#1103). `.standard` is the default and keeps the engine's own reading, which is SDR shown as BT.709 (AE#654), or BT.601 for a stream under 1280 wide and at most 576 high. `.hdr10` makes the stream BT.2020 / PQ and `.hlg` makes it BT.2020 / HLG, both with the BT.2020 non-constant-luminance matrix.

**When to use it.** Some IPTV and re-encoded files are HDR10 with every tag stripped. They carry no VUI colour, no HDR SEI and no container colour, so nothing tells them from SDR and they play pale. A host that knows better sets the option, from its own check of the decoded frames or from a per-title "Force HDR" switch.

**Applies only when all of these hold**, so it is safe to set for a whole library:

- the stream is at least 10 bit,
- primaries, transfer and matrix are all unspecified, in the bitstream and in the container,
- the stream is not Dolby Vision. A container record rules it out, and so does a Dolby Vision RPU in the first video packets of an HEVC stream, which catches a Profile 5 without a record on every source type.

A stream that declares even one of the three keeps its own description. The range stays as declared, and is limited where the stream says nothing.

**What follows from it.** The demuxer writes the description into the stream's parameters right after the stream analysis, so every later reader sees the same answer. That covers the route, the display criteria, `VIDEO-RANGE`, the `colr` box of the native stream, the software path's frame tags, the session's scrub previews, `videoFormat` and `probe(url:options:)`. Every reopen and rebuild of the session carries it.

- The log says `AE#1103 ... shown as hdr10` when it applied. A refusal because of Dolby Vision is logged too. A tagged or 8-bit stream only gets a verbose line, so a library-wide setting does not fill the host's log.
- No HDR10 mastering metadata is invented. The display gets PQ without static metadata, as it would for an HDR10 encode that carries none.
- A `FrameExtractor` the host builds itself opens the file as it is and does not know the option.

**Correcting it.** A tuning field, correctable through `reloadAtCurrentPosition(applying:)` on a URL source, which re-runs `load()`. That is how a per-title switch takes effect on the playing title. On a custom `IOReader` source any change is refused with `SessionReloadRefusal.untaggedVideoColorNeedsFreshLoad`, because the in-place rebuild keeps the route and display criteria it chose for the old description. Call `load()` again there.

#### `forceDolbyVisionOnNonDVDisplay`

**Experimental (AE#455).** On a display with no Dolby Vision of its own, serve an HEVC Profile 8.1 source the way a Profile 5 source is served (`dvh1` sample entry, `dvcC` rewritten to profile 5 / compatibility 0, `CODECS="dvh1.05.LL"`). AVPlayer then applies the RPU itself, instead of handing the panel the HDR10 base layer with static metadata.

- The bitstream is untouched; only the container's claim about it changes.
- Ignored on a display that does Dolby Vision. Profile 8.1 only.
- See [formats.md](formats.md#dolby-vision-signaling) for what it gains and what it risks.

#### `preferHDR10PlusOverForcedDolbyVision`

Lets a source's own HDR10+ win over the `forceDolbyVisionOnNonDVDisplay` route. Default false (Sodalite#245).

Many Profile 8.1 remuxes also carry HDR10+ in their HDR10 base layer. The forced route hands the panel composed HDR10, so that HDR10+ never arrives. With this option on, such a source keeps the native Profile 8.1 route, and an HDR10+ panel gets the base layer with its HDR10+ metadata. A source without HDR10+ still takes the forced route.

- **How the engine knows.** The load reads the first video packets before it picks the route (`[AetherEngine] Sodalite#245 HDR10+ head scan: found / none` in the log). Most of them are already queued from stream analysis, so it rarely costs a read. A seekable VOD only: a live load keeps the forced route.
- **Why it is the host's call.** tvOS cannot report whether the panel takes HDR10+ (`AVPlayer.HDRMode` has no such value). On a panel with static HDR10 only, this option gives up the Dolby Vision composition for exactly the sources that carry HDR10+.
- **Scope.** Read only where the forced route would apply: no Dolby Vision on the display, HEVC Profile 8.1 or 7, `dolbyVisionHandling == .automatic`.
- A tuning field. A rebuild through `reloadAtCurrentPosition(applying:)` also counts HDR10+ that playback has seen since, so turning it on mid-session takes effect.
- **With `hdr10PlusHandling = .strip`.** The session removes the HDR10+ it would yield to, so the option has no effect. The head scan is skipped and the forced route stands.

#### `preferDualLayerDolbyVision`

Opt in to composing Profile 7 FEL sources on the GPU, instead of taking the native route (the single-layer 8.1 conversion where the display takes Dolby Vision, the HDR10 base layer where it does not). See [dolby-vision-fel.md](dolby-vision-fel.md).

**Not recommended for a distributed app.** The composer itself evaluates the RPU's MMR chroma prediction and the enhancement layer, steps covered by live Dolby patents. The `DolbyVisionFelCurves` trait brings back most of a FEL source's enhancement layer on the native route without that ([Dolby Vision FEL › Curve fold](dolby-vision-fel.md#7-curve-fold-on-the-native-route)).

**Needs the `DualLayerDolbyVision` package trait** (off by default, [Installation › Optional components](installation.md#optional-components)). Without it the option is accepted but changes nothing, and a `reloadAtCurrentPosition(applying:)` that flips it is not refused.

**When the route is taken.** When true, and all of these hold:

- `dolbyVisionHandling` is `.automatic`
- the source is a seekable VOD
- the first RPU says `el_type` FEL
- VideoToolbox decodes HEVC in hardware
- the stream fits the real-time budget (UHD at 30 fps for the base layer plus a 1080p enhancement layer; a 24p UHD master uses 80% of it)

then Profile 7 routes through `SoftwarePlaybackHost` + `DualLayerVideoDecoder`:

- Both layers decode in VideoToolbox.
- `DoviFelComposer` rebuilds the picture in Metal and delivers 10-bit P010.
- Every frame carries its RPU, converted to Profile 8.1, as a `DolbyVisionRPUData` attachment. tvOS applies it as Dolby Vision display management.

A Profile 7 MEL source, and anything the device cannot decode twice in real time, keeps the native route: 8.1 where the display takes Dolby Vision, the HDR10 base layer where it does not. (The conversion is lossless only for MEL.) The load logs one `DV P7 dual-layer route: taken` / `not taken (<reason>)` line either way.

**What it gives up.** Against the native route: Picture in Picture, scrub thumbnails, subtitles, AirPlay. See [dolby-vision-fel.md](dolby-vision-fel.md#523-what-the-route-gives-up-against-the-native-route).

**Audio.** The route runs on the software host, whose audio is decoded by FFmpeg and played through the sample-buffer audio renderer.

- With `objectAudioRendering` off (the default), an E-AC-3 (JOC) track plays as its channel-bed core (5.1 or 7.1), without the objects.
- With `objectAudioRendering` set (and the object-audio traits built in), TrueHD Atmos and DTS:X are rendered into the bed, PCM or APAC as the option picks ([Atmos on the receiver](formats.md#atmos-on-the-receiver-tvos)).
- E-AC-3 JOC goes to the renderer compressed. With a PCM bed the system's Atmos decoder turns it into the bed instead: on tvOS always, because the renderer plays compressed JOC silently there, and on iOS and macOS under a shaping that runs on the bed, because the compressed stream has no PCM to shape.

**The display is not consulted.** With the flag on and a display that does not take Dolby Vision, the route is still taken. The composed full-FEL picture is presented with its attached metadata, and how tvOS presents it is up to the platform. (The native route would have played the HDR10 base layer there.) The audio notes above apply there too.

**Correcting it.** A tuning field, correctable through `reloadAtCurrentPosition(applying:)` on a URL source, which re-runs `load()` and decides the route again. On a custom `IOReader` source, a Profile 7 session refuses with `SessionReloadRefusal.dualLayerRouteNeedsFreshLoad` a change of this option, or of `dolbyVisionHandling` while this option is on. The in-place rebuild keeps the route the session was loaded with; call `load()` again with the new option.

#### `dualLayerRoute`

Which route composes a Profile 7 FEL picture once `preferDualLayerDolbyVision` has taken the dual-layer route.

- **`.softwareHost`** (default) is the route described under [`preferDualLayerDolbyVision`](#preferduallayerdolbyvision).
- **`.avPlayerOutput`** is a second route behind the same `DualLayerDolbyVision` trait, opt-in and off by default. See [dolby-vision-fel.md](dolby-vision-fel.md#524-the-avplayer-output-route).

**How `.avPlayerOutput` works.**

- AVPlayer decodes and times the base layer (the engine's loopback HLS stream, Profile 8.1 RPU) and plays the audio.
- The engine takes the decoded frames from an `AVPlayerItemVideoOutput` (biplanar 10-bit, no colour conversion). It pairs each frame with its enhancement layer, which it taps in-process from the segment producer's single read of the source. There is no second connection and no full-file scan.
- It composes them with the same `DoviFelComposer` the software host uses, and presents the result in an `AVSampleBufferDisplayLayer` that follows the item's timebase. AVPlayer's own picture is hidden with the public `suppressesPlayerRendering`.
- The item owns the clock, so `currentTime`, `seek(to:)`, `play()` and `pause()` are AVPlayer's, and so is the audio. (The Atmos trade-off of `preferDualLayerDolbyVision` does not apply.)

**Enhancement-layer ring.** The enhancement-layer packets of the most recent stretch are kept in a bounded on-disk ring that keeps the newest bytes: 1 GiB at most, in the temporary directory, unlinked at once so nothing outlives the process. So a seek back into content the ring still holds finds its enhancement layer.

- The session's forward-buffer window is capped at 10 segments on this route. The producer's lead uses up ring space, and a lead longer than the ring would leave the playhead without an enhancement layer.
- While a position has no enhancement layer (a seek beyond what the ring holds, a gap), the picture is AVPlayer's own base-layer frame, shown at once. The composed picture returns when the layers pair again (after a seek beyond the ring: once the playhead reaches packets the ring holds).
- A base-layer frame whose enhancement packet is only late waits 0.1 s, then goes out as the base layer.

**Platforms.** Compiled for macOS, tvOS and iOS. Only macOS has been run. tvOS and iOS compile and the route can be selected, but it has not been run on a device.

**Drawing.** The route draws in the engine's `AetherPlayerView`.

- A host that puts `nativePlayerLayer` into its own view sees no picture from it (the property is nil while the route runs).
- Picture in Picture is not offered on this route (`nativePlayerLayer` is nil and there is no `softwarePiPSource`), so a host cannot build a window that would be blank.
- Subtitles are not checked on it.
- When an AirPlay video receiver or an external display holds the picture (at load, or after a route change mid-session), the route stops. AVPlayer then shows its own picture, the Profile 8.1 base layer, without the enhancement layer. The log carries `[DualLayerOutputRoute] another screen ...`, and the route is decided again at the next load or rebuild of the session.

**When it changes nothing.** It only acts when the preference is on and the route decision takes the dual-layer route. A MEL source, a build without the trait, a source whose packets are not hvcC-framed (Annex B), and a stream without a usable frame rate load as with `.softwareHost` (the log says why).

**Picture difference.** The composed picture differs from the software host's only in the dither pattern. Both dither on whether a frame index is odd or even: the host counts compositions, and this route uses the frame's position in the stream.

**Correcting it.** A tuning field, correctable through `reloadAtCurrentPosition(applying:)` on a URL source. On a custom `IOReader` Profile 7 session, a change of it while `preferDualLayerDolbyVision` is on is refused with `SessionReloadRefusal.dualLayerRouteNeedsFreshLoad`.

The load logs `DV P7 dual-layer: AVPlayer-output route (...)` after the usual `DV P7 dual-layer route: taken` line.

#### `upscalesLowResolutionVideo`

Opt in to upscaling SDR video below 1080p (coded width under 1920 and height under 1080) to the display's native pixel size (#846).

**How.** Such a source routes through `SoftwarePlaybackHost`. What scales it depends on its size. Needs tvOS / iOS / macOS 26. Status is published as `$activeUpscale`.

- **SD** (at most 1024 wide and 576 tall: DVD, SD broadcast, 960x540). Each decoded frame runs VideoToolbox low-latency super resolution where the device and frame size allow it. Then Lanczos-3 fits it, at the source's display aspect, into the display, never beyond it. Where VideoToolbox offers no factor for that size (an A12 Apple TV, or a device that refused the pass earlier), Lanczos-3 alone takes the source there, and `UpscaleStatus.scaler` reads `.lanczos`.
- **Above SD** (720p, and anything else wider than 1024 or taller than 576, below 1080p). Lanczos-3 straight to the display, as [`upscalesFullHDVideo`](#upscalesfullhdvideo) does for 1080p, or EWA Lanczos where [`ewaLanczos`](#ewalanczos) is set. `UpscaleStatus.scaler` reads `.lanczos` (AE#1229).

Why the split: measured on 13 scenes, one 4K frame each, brought down and scaled back to 4K, VMAF NEG on an M1 ([measurements › Which scaler below 1080p](measurements.md#which-scaler-below-1080p-ae1229)). At 720p the super-resolution chain scored far below Lanczos-3 (63.7 against 83.6 clean, 58.0 against 67.3 after x264 CRF 20), because its 1.5x pass sharpens past the picture and leaves halos, and it costs ten times as much. At SD it is the other way round on real material: on MPEG-2 compressed DVD frames it scored 49.2 against 46.0, since it smooths the compression damage that Lanczos keeps. That gain is the VideoToolbox pass alone: finishing with Lanczos scores 49.26 against MetalFX's 49.23, so Lanczos finishes every plan and the stage needs no MetalFX.

**Not taken** for these; they keep their usual route:

- HDR (PQ, HLG; an unspecified transfer counts as SDR), and Dolby Vision
- a display no larger than the source
- any wireless AirPlay route, whether a receiver shows the video or AirPlay speakers play the sound: the software path sends only the sound there
- a demuxed-audio live stream
- an OS before 26
- the simulator, for the automatic route only: it builds no stage (`[Upscale] not taken (the upscale stage is not built for the simulator)`)
- a source whose coded size is unknown
- a plan the stage switched itself off for earlier in the process (see below)
- on tvOS with [`upscaleYieldsToAtmos`](#upscaleyieldstoatmos), a title that starts on a Dolby Digital Plus track whose Atmos the software path would drop
- under the default `.automatic` scaler, an SD source that is not 8-bit 4:2:0, 10-bit SDR included (see [`upscaleScaler`](#upscalescaler)). Above SD the Lanczos stage takes 10-bit too.

The load logs one `[Upscale] taken: <source> -> <target> (<stages>)` / `[Upscale] not taken (<reason>)` line either way.

**It never stops playback.** A frame the stage cannot process is delivered as decoded.

- **Building.** The stage is built off the main thread, because starting VideoToolbox super resolution loads its model on the Neural Engine (about 4 s cold on Apple TV). Until it is ready, frames are delivered as decoded. This is logged once as `[Upscale] passing frames through: stage still building`, then `[Upscale] stage built in ... ms`. A stage that cannot be built switches itself off like a failing one (`disabledReason` `stage not built: ...`).
- **Overrun.** The frame budget is 90% of the frame interval, measured over 48 frames. The time counted is how long each frame holds the decoder's thread: the stage keeps two frames on the GPU at once ([architecture-software.md › Two frames in flight on the GPU](architecture-software.md#two-frames-in-flight-on-the-gpu)).
  - It is that generous because the GPU lowers its clock until a steady load fills most of the interval. On an A15, work that takes 14 ms back to back reads 32 ms at 24 fps. A stricter budget would trip on the clock, not on a stage that really falls behind.
  - After a pause, a seek or a stall (more than 1.5 s between two frames) the next 96 frames do not count, for a stage that kept up before it. The GPU comes back from a pause at a low clock: on an Apple TV 4K (A15) the line-art stage that had settled at 21 to 28 ms a frame read 48 to 57 ms right after a 35 s pause, and fell back to Lanczos. A stage that was over budget before the gap gets no warm-up, so stalls it causes itself cannot keep it from being judged. Logged as `[Upscale] ... s without a frame (pause, seek or stall): ...`.
  - A sustained overrun of an SD stage first drops the VideoToolbox pass, the part that costs, and keeps Lanczos to the same target. This is logged once as `[Upscale] degraded: ...` and published as `UpscaleStatus.degraded`.
  - The overrun is remembered for the process. A later session or in-session rebuild that is at least as heavy and as fast starts with Lanczos alone.
- **In the background (iOS).** iOS refuses GPU work while the app is in the background. Such a frame is delivered as decoded and is no failure (logged once as `[Upscale] GPU work not permitted in the background, passing frames through`).
- **A failing VideoToolbox pass.** Three ML failures in a row drop the pass instead of switching the stage off: Lanczos takes the source to the same target (logged as `[Upscale] degraded: ML pass failed ...`). When the pass never delivered a frame, `FrameUpscaler.mlScaleFactors` offers no factor for the rest of the process, so later loads plan Lanczos alone.
- **Switching off.** Repeated failures, or an overrun with nothing left to drop, switch it off for the session (logged once, and published through `$activeUpscale`).
  - A stage that switched itself off stays off for the rest of the session, also across in-session rebuilds (audio switch, background return), and `$activeUpscale` keeps its `disabledReason`.
  - Its plan (source, ML output and target size) is remembered for the process, together with the source frame rate. A later load with the same plan, at that rate or faster, logs `[Upscale] not taken (the stage disabled itself for this plan earlier in this process)`.
- **Timing log.** For the first ten 48-frame windows of each stage, it logs a per-step timing line (`[Upscale] timing: total ... ms (copy, ml, edge, metal wall / gpu, attach) over 48 frames at ... ms interval`).
  - A host's Debug build compiles the engine without optimisation, and `copy` and `edge` are CPU steps, so they read higher there. `edge` on a 720p source reads about 5 ms on an Apple TV 4K (A15) in a Debug build and about 0.5 ms optimised (AE#1097). Judge a device's budget from a Release build.

**Going back to native.** A URL VOD session that only the stage put on the software path goes back to the native path when the stage switches itself off. Once no load is in flight, it reloads at the current position (`reloadAtCurrentPosition()`, logged as `[Upscale] stage disabled on a session it alone put on the software path: ...`). A custom `IOReader` source and a live session stay on the software path, with frames delivered as decoded.

**Correcting it.** A tuning field, correctable through `reloadAtCurrentPosition(applying:)` on a URL source, which re-runs `load()` and decides the route again. On a custom `IOReader` source, turning it off is honoured in place (the session stays on the software path and delivers frames as decoded). Turning it on is refused with `SessionReloadRefusal.upscaleRouteNeedsFreshLoad`.

#### `upscalesFullHDVideo`

Opt in to upscaling SDR 1080p video to the display's native pixel size, with Lanczos-3 (`UpscaleScaler.lanczos`). It takes anything larger than 1280x720 on either axis and at most 1920x1080, so cropped rips (1916x1036, 1904x800) count as 1080p.

**Why.** An Apple TV shows 1080p on a 4K display by scaling it bilinearly, on the native path and the software path alike (measured on an A15, tvOS 27.2, from 4K screenshots against the reference). Over 13 Netflix and SVT test scenes brought from 4K down to 1080p and back up, VMAF NEG reads 85.5 for that bilinear picture, 92.1 for MetalFX spatial scaling and 94.0 for Lanczos-3. [measurements.md › Lanczos for 1080p](measurements.md#lanczos-for-1080p) has the numbers.

**How.** Separable per plane, along the rows and then the columns, six taps each, straight on the luma and chroma planes (`LanczosPlaneScaler`). One kernel per plane runs both passes for a tile of the output, the row pass's float32 results held in threadgroup memory. Each thread computes two neighbouring samples and writes them as one texel, so 1080p to 2160p takes about 0.17 ms of GPU on an M1 Max (a CbCr plane of odd width runs one sample per thread). Every kernel's tile fits the 16 KB of threadgroup memory of A8 and A10X GPUs, so every GPU runs the same kernels. There is no RGB round trip, so the matrix and range do not matter, and 10-bit stays 10-bit. Samples are rounded to the plane's codes and clamped only to the code range, so the ringing Lanczos leaves at hard edges (about a tenth of the step) stays as it is.

**What it costs.**

- The software path. Like the low-resolution stage it moves the title onto `SoftwarePlaybackHost`, which for most 1080p titles means a route they would otherwise play natively. That path's rules apply: on tvOS E-AC-3 Atmos plays as a decoded bed, PiP goes through `softwarePiPSource`, no native subtitle renditions. This is why it is its own option: 1080p is most of a library.
- About 8 ms of GPU time per frame for 1080p to 2160p on an A15 (Apple TV 4K, 3rd generation) in playback at 24 fps, where line art reads about 21 ms. About 3 ms on an M1. Both readings are from before the passes were fused into one kernel per plane, which took 43% off the GPU time on an M1 Max with the same output ([measurements.md › Lanczos for 1080p](measurements.md#lanczos-for-1080p)).

**Not taken** for the same sources as `upscalesLowResolutionVideo` (HDR, Dolby Vision, a display no larger than the source, a wireless AirPlay route, a demuxed-audio live stream), and for 720p or smaller (`[Upscale] not taken (source is 720p or smaller and upscalesLowResolutionVideo is off)`) or above 1920x1080. Lanczos only scales up: a plan that would shrink one axis (a non-square source on a smaller display) is not taken.

**With both options on**, the source's size picks the scaler (`UpscaleSizePolicy`): a `.lineArt` title keeps line art up to 1080p, anything larger than 720p gets Lanczos, and the rest gets `upscaleScaler`. A size change mid-stream (an adaptive ladder, a live channel moving between 720p and 1080i) picks again by the same rule. After a line-art overrun it picks by the fallback's rule instead: the automatic route for 8-bit SD, Lanczos for everything else.

**How it behaves.** The same stage as the low-resolution one, with the same budget, logs and switch-off. The load logs `[Upscale] taken: 1920x1080 -> 3840x2160 (Lanczos)`, and `UpscaleStatus.scaler` is `.lanczos` with `mlScale` nil. A Lanczos stage that overruns has nothing below it and switches off. With `ewaLanczos` set it runs EWA Lanczos instead, which falls back to this one (see [`ewaLanczos`](#ewalanczos)).

**Correcting it.** A tuning field like `upscalesLowResolutionVideo`, with the same rule on a custom `IOReader` source: turning it on there is refused with `SessionReloadRefusal.upscaleRouteNeedsFreshLoad`, turning it off is honoured in place.

#### `upscaleYieldsToAtmos`

tvOS: keep Atmos on the receiver instead of upscaling. Off by default.

The upscaler runs on the software path. There tvOS decodes a Dolby Digital Plus track with Atmos (E-AC-3 JOC), and without [`objectAudioRendering`](#loadoptions) that decode is a plain channel mix. The heights are gone and the receiver no longer shows Atmos. With this option on, such a title plays natively and keeps its Atmos. The load logs `[Upscale] not taken (the Dolby Digital Plus track carries Atmos, which only the native path would keep)`.

- **With `objectAudioRendering` on the title is upscaled.** The software path then decodes the track into a bed with heights and keeps the receiver in Atmos ([dolby-vision-fel.md](dolby-vision-fel.md)). This covers a 5.1 track at 48 kHz in a VOD title. Any other track, and live, gets the plain mix, so there the title still stays native.
- **It covers every scaler and size,** line art and SD included.
- **The track the load starts on decides.** Switching to an Atmos track during playback keeps the upscaler, and switching away from one does not start it.
- **It does not apply** when something else already put the title on the software path, or while `audioShaping` is active, which decodes the track on either path.
- **A track that goes out as a bitstream does not count** ([`audioBitstreamPassthroughCodecs`](#loadoptions)). It takes the software path with or without the upscaler, so the title is upscaled. The receiver gets the track unchanged and decides what it shows: a Sonos plays it as Dolby Digital Plus 5.1 ([formats.md](formats.md)).
- **Atmos is read from the open probe,** which has to decode a frame of the track to see it. With a very small `probesize` it can miss one, and the title is then upscaled.
- **iOS and macOS ignore it.** Their software path keeps the Atmos.

**Correcting it.** A tuning field, correctable through `reloadAtCurrentPosition(applying:)` on a URL source. On a custom `IOReader` source, changing it while upscaling is on is refused with `SessionReloadRefusal.upscaleRouteNeedsFreshLoad`. Changing `objectAudioRendering`, `audioBitstreamPassthroughCodecs` or `audioShaping` there is not refused, and the session keeps the route it loaded with. Call `load()` again if the rule should decide anew.

#### `ewaLanczos`

Runs a Lanczos plan (`upscalesFullHDVideo`, `upscaleScaler = .lanczos`, and a source above SD under the default `.automatic` scaler) as libplacebo's EWA Lanczos instead of the separable Lanczos-3, where the ratio repeats. nil, the default, keeps the separable one.

**Where it runs.** Only where EWA runs its fast kernel: a ratio that repeats every 4 outputs or fewer (2x, 3x, 4x, 3/2, 4/3), or a target a snap reaches (below). That covers 1080p and 720p to a 4K display, their scope crops, and 720p to 1080p. Every other plan runs the separable Lanczos-3 from the start, with the option set: every SD source (720x480, 704x480, 640x480, 720x576, and 960x540 although 4x repeats), 1440x1080 HDV and any other ratio. SD reaches Lanczos only where the automatic route has no ML pass, as a fallback (`UpscalePlan.ewaAboveSD`). EWA there needs the any-ratio kernel, 20 ms a frame for 480p on an Apple TV 4K (A15), past a 60 fps budget, and it scored below Lanczos-3 there (`EWATaps.repeats`). The engine picks again at every size change, so a live channel that moves between an SD subchannel and HD switches with it.

```swift
LoadOptions(upscalesFullHDVideo: true, ewaLanczos: EWALanczosSettings())        // libplacebo's ewa_lanczos
LoadOptions(upscalesFullHDVideo: true,
            ewaLanczos: EWALanczosSettings(filter: .ewaLanczosSharp))          // its high_quality upscaler
```

**What it is.** EWA ("elliptical weighted average") weighs every source sample inside a circle around the output's position by its distance alone, in one 2D pass. The separable Lanczos-3 runs one pass along the rows and one along the columns, which treats a diagonal edge differently from a level one. EWA treats every direction the same. The kernel is a jinc windowed by a jinc, cut where it falls below 1e-3, with each output's weights normalized to sum to 1 (`EWATaps`, written from the published math).

| `EWALanczosSettings.Filter` | libplacebo name | Radius | Blur | Taps per output at 2x | Own anti-ringing |
|---|---|---|---|---|---|
| `.ewaLanczos` (default) | `ewa_lanczos` | 3.2383 | 1 | 30 | none |
| `.ewaLanczosSharp` | `ewa_lanczossharp` | 3.2383 | 0.98125 | 30 | none |
| `.ewaLanczos4Sharpest` | `ewa_lanczos4sharpest` | 4.2411 | 0.88451 | 41 | 0.8 |

- `antiringing` (nil, or 0 to 1) is a soft clamp of each output to the range of its taps inside the kernel's first zero. nil is the filter's own value.
- `sigmoid` (default false) sigmoidizes the luma plane around the scaling, center 0.75 and slope 6.5 as libplacebo, which softens dark halos beside bright edges.
- Chroma runs the same filter at the chroma plane's size, keeping its siting.
- `EWALanczosSettings.Filter.libplaceboName` gives the libplacebo name, for a settings screen or a log.

**What it costs.** About the same as the separable Lanczos-3 at 2x and 3x, more at 4/3, and about twelve times as much at a ratio that does not repeat. GPU time per frame on an Apple M1 Max, 10-bit, measured back to back ([measurements › EWA Lanczos](measurements.md#ewa-lanczos-ewalanczos)):

| Source to target | Separable Lanczos-3 | `ewa_lanczos` | `ewa_lanczos4sharpest` |
|---|---|---|---|
| 1920x1080 to 3840x2160 | 0.24 ms | 0.24 ms | 0.50 ms |
| 1280x720 to 3840x2160 | 0.22 ms | 0.22 ms | 1.02 ms |
| 1916x1036 to 3840x2076 | 0.23 ms | 0.25 ms | 0.49 ms |
| 1920x1080 to 2560x1440 | 0.14 ms | 0.20 ms | 0.57 ms |
| 1904x800 to 3840x1612 | 0.18 ms | 2.22 ms | 4.13 ms |

On an Apple TV 4K (A15, tvOS 27.2.1), `runPerFrameBenchmarks`, wall time per frame back to back. EWA costs about twice the separable stage there, unlike on the M1 Max, and still fits a 60 fps budget (15 ms) with room:

| Source to 3840x2160 | Separable Lanczos-3 | `ewa_lanczos` |
|---|---|---|
| 1920x1080 | 2.8 ms | 6.0 ms |
| 1916x1036 (snapped) | | 5.8 ms |
| 1280x720 | 2.5 ms | 5.3 ms |
| 720x480 (any-ratio kernel, never picked) | 5.1 ms | 20.3 ms |
| 1904x800 (any-ratio kernel, never picked) | | 15.9 ms |

**What it scores.** Below the separable Lanczos-3 on every measured scene. `ewa_lanczos` is 0.35 VMAF NEG lower, `ewa_lanczossharp` 0.27 and `ewa_lanczos4sharpest` 1.28 (its anti-ringing costs detail). It is here for its look, the same in every edge direction, and for hosts that offer libplacebo's scalers by name, not for a higher score.

**How it runs** (`EWAPlaneScaler`). One kernel per plane, one pass, no intermediate texture. A threadgroup reads the source samples it needs into threadgroup memory once. Luma runs one lane, CbCr two. Which kernel a plane gets depends on the ratio.

- **A ratio that repeats every 4 outputs or fewer** (2x, 3x, 3/2, 4/3), such as 1080p and 1920x800 to a 4K display, 720p to 4K, 1080p to 1440p. The kernel is generated for the plan, with every tap's weight and offset written into its source, and one thread computes one repeat (a 2x2 block at 2x). At 2x the thread writes each row's two samples as one texel. Where the plane's width allows it, the source is read four luma or two CbCr samples at a time; the output is the same either way. The planes and the border run in one concurrent encoder. It is compiled when the stage is built and kept for the process.
- **A target a few samples off such a ratio**, at most 8 samples smaller on an axis, both sizes even, the aspect within 0.3%. The stage scales at the repeating ratio and centers the picture in the target with a black border. 1916x1036 goes 2x to 3832x2072 inside 3840x2076, a border of 4 and 2 samples. The load logs `[Upscale] EWA Lanczos: 1916x1036 to 3832x2072, centered in 3840x2076 (repeating ratio)`.
- **Any other ratio** (1904x800 to 3840x1612). One thread per output, with the weights from a table of 1024 entries over the squared distance, interpolated linearly. It costs about ten times the repeating kernel, so a plan never picks EWA at such a ratio (see where it runs). The kernel stays for a GPU whose repeating tile does not fit (below) and for `aetherctl bench`.

Output samples are rounded to the plane's codes and clamped only to the code range, as with the separable stage.

Every kernel dispatches whole threadgroups, so none needs non-uniform threadgroup support (A10X). On a GPU with 16 KB of threadgroup memory (A8, A10X) a repeating plan whose source tile does not fit runs the any-ratio kernel, which takes at most 12 KB. No ratio in the table above needs that. The output is the same either way.

**How it behaves.**

- Same route, sizes and bit depths as `.lanczos`. The load logs `[Upscale] taken: 1920x1080 -> 3840x2160 (EWA Lanczos: ewa_lanczos)`, and `UpscaleStatus.ewaLanczos` carries the settings.
- **An overrun falls back to the separable Lanczos-3** on the same geometry for the rest of the session: `[Upscale] degraded: EWA Lanczos over budget (...), falling back to Lanczos`. `UpscaleStatus.ewaLanczos` is then nil and `degraded` true. A host rebuilt in the session (an audio switch, a rebind) starts on the separable stage too. A separable stage that overruns as well switches off.
- A second overrun is remembered for the process (`EWACostMemory`, counted like line art's, so a GPU clock that dropped during a pause costs one session, not every later one). It counts the work, output samples times the filter's footprint, not the source size: 720p and 1080p to 4K cost about the same, and a wider filter more. A later plan with at least as much work, at a frame rate at least as high, then starts on the separable stage and logs why.
- **A kernel the device cannot build** (past its thread or threadgroup-memory limits) runs the separable Lanczos-3 instead: `[Upscale] EWA Lanczos not built (...), using Lanczos`. The stage stays on and nothing is remembered as a failure.
- **A GPU older than A11 never runs EWA** (the Apple TV 4K 1st gen with its A10X, and A8). Its plans take the separable Lanczos-3, and the load logs `[Upscale] EWA Lanczos does not run on this GPU (older than A11), a Lanczos plan uses Lanczos-3`. On an A10X the 1080p to 4K kernel hung the GPU for about 5.5 s at a time on every start ([measurements](measurements.md#ewa-lanczos-on-an-a10x)).
- **A GPU hang ends EWA at once**, on every device: a command buffer the GPU reported as faulted or timed out, or a frame that took more than a second on the GPU. The stage goes on with the separable Lanczos-3 (`[Upscale] degraded: EWA Lanczos hung the GPU, ...`), and no later title in the process runs EWA.
- **A size change mid-stream** that needs a new EWA kernel builds it off the decoder's thread. The kernel compiles the first time a ratio comes up (580 ms on an A15); frames pass through untouched meanwhile.
- A line-art stage that falls back to Lanczos takes the separable one, since it fell back for cost.
- A mid-stream size change picks again by the same rule: EWA for a repeating ratio, the separable stage for any other, and the separable stage for the rest of the session once EWA fell back.

**Correcting it.** A tuning field. On a custom `IOReader` source a change is refused with `SessionReloadRefusal.upscaleRouteNeedsFreshLoad` while a Lanczos plan can run, because the rebuild keeps the session's plan.

**Where this differs from libplacebo and FFmpeg.** The filters and their values are libplacebo's. These are the places the stage works differently, and why:

| | libplacebo (mpv, FFmpeg's `vf_libplacebo`) | Here | Why |
|---|---|---|---|
| What is scaled | Chroma is upsampled to the luma grid, converted to RGB, and the RGB image is scaled | The Y' plane and the CbCr plane are each scaled straight to the target, which stays 4:2:0 | The display layer takes NV12 / P010. A 4K RGB frame would be 2 to 4 times the output traffic, another format, and a color conversion the engine avoids. The planes match libplacebo's own polar sampler on the same plane within 0.58 codes |
| Sigmoid | On by default, on RGB | Off by default, an option, on Y' only | On Y' it approximates an RGB operation. It raised EWA's VMAF by 0.12 on average, which still leaves it below Lanczos-3 ([measurements](measurements.md#ewa-lanczos-ewalanczos)), so it stays a host's choice |
| Dither | Blue noise on the output by default | None, rounded to the nearest code | Input and output have the same bit depth, as with the separable stage. Dither would add noise to every frame |
| Weights | A 256-entry lookup texture with linear filtering, at every ratio | Exact (computed in double precision, stored as float) for a repeating ratio; a 1024-entry table over the squared distance for any other | Exact weights cost nothing when compiled into the kernel. The table is over the squared distance so the kernel needs no square root |
| Anti-ringing taps | Every tap inside the first zero | The same, except a tap on the zero itself with a weight of about -1e-9 | That tap can make the soft maximum divide by a negative sum, which moved single samples by up to 200 codes in testing |
| `antiringing` | A filter's own value applies | nil keeps the filter's own value; a number replaces it | So `ewaLanczos4Sharpest` can also run without |
| Size | Exactly the size asked for | A target within 8 samples of a repeating ratio gets that ratio and a black border | The any-ratio kernel costs ten times as much |
| Where it lives | One scaler setting of a renderer (`upscaler=ewa_lanczos`); FFmpeg's own scaler, swscale, has no EWA | A stage of its own beside the separable one, chosen by its own option on a Lanczos plan rather than a new `UpscaleScaler` | It keeps every route rule of `.lanczos` (sizes, bit depths, the line-art fallback), and the separable stage is the rung EWA falls back to |

#### `upscaleScaler`

Which scaler the upscale stage runs while `upscalesLowResolutionVideo` is on (AE#1039). Ignored while that option is off.

| Value | What it does | Takes |
| --- | --- | --- |
| `.automatic` (default) | By size, as described above: SD gets VideoToolbox super resolution, then Lanczos-3 (Lanczos-3 alone without a super-resolution factor); above SD gets Lanczos-3 (or EWA Lanczos) | SD: SDR 8-bit 4:2:0. Above SD, below 1080p: SDR 8 or 10-bit 4:2:0 |
| `.lineArt` | A 2x line-art network, then a bilinear resample to the display box where 2x does not land on it | SDR, 8 or 10-bit 4:2:0, up to 1920x1080 |
| `.lanczos` | Lanczos-3 straight to the display box, on the Y'CbCr planes (see [`upscalesFullHDVideo`](#upscalesfullhdvideo)) | SDR, 8 or 10-bit 4:2:0, up to 1920x1080 |

**What `.lineArt` is.** [Anime4K](https://github.com/bloc97/Anime4K) (MIT licence) as native Metal compute kernels in half precision. `LoadOptions.lineArt` picks the mode and the network size; the default is "mode A" in the small size: Clamp_Highlights, Restore CNN (S), then Upscale CNN x2 (S). See [`lineArt`](#lineart) for the others.

- The restore pass cleans up compression traces and blur and darkens the lines before the upscale. The clamp keeps the result from overshooting at bright edges.
- It is made for drawn content and suits nothing else, so a host sets it per title (from the genre, or a per-show switch).

**What it costs.** For the default, about 15.6 ms of GPU time per frame for 1080p to 2160p on an A15 (Apple TV 4K, 3rd generation) with the GPU at full clock, 8.6 ms without the restore pass. The other rungs are in [`lineArt`](#lineart).

- In playback the GPU lowers its clock to match the load, so the stage's timing lines read about 32 ms at 24 fps (20 ms without restore). That is the clock, not a limit.
- At exactly 2x, the network's last step writes the output planes directly, with no 2x RGB texture in between.
- It needs no Neural Engine. The small networks build in well under a second. The rungs below the one that runs compile on the build queue after the first frames, so a step down does not compile on the decoder's thread.
- Like `.automatic`, it moves the title onto the software path, with that path's costs.

**How it behaves.** The same as the automatic stage, except:

- The load logs `[Upscale] taken: <source> -> <target> (line art 2x to <size>)`, with `, then bilinear` when 2x does not land on the target.
- It is not taken for a source that is neither 8 nor 10-bit 4:2:0 (`[Upscale] not taken (source is not 8 or 10-bit 4:2:0)`) or larger than 1920x1080 (`source is larger than 1920x1080`).
- Output frames keep the decoder's pixel format: 10-bit stays 10-bit.
- **Falling back.**
  - A sustained overrun steps down one rung of the ladder ([`lineArt`](#lineart)): a size smaller in the same mode, then, from the small size, the bare upscale without the restore pass and the clamp. This is logged as `[Upscale] degraded: line art <rung> over budget (...), stepping down to <rung>` and republished with `degraded` true, `scaler` still `.lineArt`, and `lineArt` naming the rung that runs now. A later host of the same session (an audio switch, a rebind) starts on that rung.
  - Each overrun is remembered for the process (`LineArtCostMemory`) once it has happened in two stages: one stage's overrun can be the device (a GPU still clocked down, other GPU work), so the next stage tries again, and a stage that overruns there too is remembered. A remembered overrun covers every rung at least as heavy, so a later stage starts on the first rung below it, logged as `[Upscale] line art <rung> overran on this device earlier (...), starting on <rung>`.
  - When the bottom rung overruns as well, an 8-bit source below 1080p falls back to the automatic route for the rest of the session: VideoToolbox super resolution, then Lanczos-3. The new stage builds off the decode thread while frames pass through, and `$activeUpscale` is republished with `degraded` true and `scaler` `.automatic`.
  - A 1080p source, a 10-bit one, and one the device offers no VideoToolbox pass for fall back to `.lanczos` instead, which costs about a third of line art. A Lanczos stage that overruns as well switches off.
  - A later load whose every rung a remembered overrun covers (at least as large, at least as fast) starts on that fallback directly, logged as `[Upscale] line art overran on this device earlier, ...`.
- **Turning it on again forgets.** A session correction that turns upscaling on (neither `upscalesLowResolutionVideo` nor `upscalesFullHDVideo` was on, and one of them is now, as when a viewer switches the stage back on) clears every remembered overrun and disabled plan, so the stage is tried as asked again. A plan that fails for real fails again within a few frames and is remembered anew. Logged as `[Upscale] turned on again: remembered overruns forgotten, ...`.
- `UpscaleStatus.scaler` is `.lineArt`, `lineArt` names the rung that runs, and `mlScale` is nil.

**Correcting it.** A tuning field, correctable through `reloadAtCurrentPosition(applying:)` on a URL source. On a custom `IOReader` source, switching it while `upscalesLowResolutionVideo` stays on is refused with `SessionReloadRefusal.upscaleRouteNeedsFreshLoad`, because the in-place rebuild keeps the session's plan.

#### `lineArt`

Which Anime4K mode and network size `upscaleScaler` `.lineArt` runs (AE#1317), as a `LineArtSettings`. The default, `LineArtSettings(mode: .restore, size: .small)`, is what `.lineArt` ran before the option existed. Ignored for any other scaler.

```swift
var options = LoadOptions()
options.upscalesLowResolutionVideo = true
options.upscaleScaler = .lineArt
options.lineArt = LineArtSettings(mode: .restoreSoft, size: .medium)
```

**Changing it while playing.** `setLineArt(_:)` switches the mode and size without a reload while a line-art stage runs:

```swift
if !player.setLineArt(LineArtSettings(mode: .denoise, size: .medium)) {
    try await player.reloadAtCurrentPosition { $0.lineArt = LineArtSettings(mode: .denoise, size: .medium) }
}
```

- It returns false and changes nothing when no line-art stage runs. Turning line art on or off, or another `upscaleScaler`, needs the reload.
- The old stage keeps delivering while the new one is built, a few hundred ms for a size that was not compiled yet. `activeUpscale?.lineArt` changes with the first frame of the new one.
- Later rebuilds of the session (an audio switch, a return from the background) keep the new setting.

There is no way to load custom GLSL. The networks are generated from Anime4K's GLSL at build time (`Scripts/generate-line-art-shader.py`, weights unchanged) and compiled into the engine.

**Modes.** Anime4K's own advice is that the correct mode is the one that looks best. What each one is made for, after its documentation:

| `Mode` | Networks | Made for |
| --- | --- | --- |
| `.restore` (default) | Clamp_Highlights, Restore CNN, Upscale CNN x2 (Anime4K mode A) | Most 1080p anime, older 720p and SD anime: blur, resampling artifacts, compression smear. Reconstructs lines and darkens them. Can smooth grain and painted texture away. |
| `.restoreSoft` | Clamp_Highlights, Restore CNN Soft, Upscale CNN x2 (mode B) | Most 720p anime, 1080p downscaled to 720p: little blur, some ringing. Gentler than `.restore`. |
| `.denoise` | Clamp_Highlights, Upscale Denoise CNN x2 (mode C) | Clean sources with no degradation. Reduces noise; can amplify ringing that is already there. |
| `.upscaleOnly` | Upscale CNN x2 | Keeps grain and texture as they are, only sharper than Lanczos. The bottom rung of every mode with a restore network. |

**Sizes.** `.small`, `.medium` and `.large` are Anime4K's S, M and L networks. VL and UL are left out: VL alone took 96 ms a frame for 1080p on an A15, past any frame budget. The cost follows the networks' multiply-adds per source pixel, relative to the small upscale alone:

| `Size` | `.restore`, `.restoreSoft` | `.denoise`, `.upscaleOnly` |
| --- | --- | --- |
| `.small` | 1.9x | 1x |
| `.medium` | 4.2x | 2.1x |
| `.large` | 8.6x | 4.4x |

Measured, 1080p to 2160p, GPU time per frame with the GPU at full clock:

| Rung | A15 (Apple TV 4K, 3rd generation) | A19 (Apple TV 4K, 4th generation) | M1 (8-core GPU) |
| --- | --- | --- | --- |
| upscale only, small | 8.6 ms | 2.2 ms | 4.2 ms |
| restore, small (default) | 15.6 ms | 4.5 ms | 8.0 ms |
| upscale only, medium | 20.6 ms\* | 4.5 ms | 8.8 ms |
| restore, medium | 39.2 ms\* | 9.2 ms | 18.2 ms |
| upscale only, large | 30.5 ms\* | 9.1 ms | 15.2 ms |
| restore, large | not measured | 18.3 ms | 30.4 ms |

The A19 column is the first of three runs by Savahd on 2026-12-27, tvOS 27.3 ([AE#1473](https://github.com/superuser404notfound/AetherEngine/issues/1473)). It has the faster kernels too.

The M1 column is from 2026-12-25, with the faster kernels of AE#1363 ([measurements](measurements.md#line-art-kernels-on-a-base-m1)). The A15 column is older than those kernels, so an A15 should now read lower; nobody has timed it yet. On the A15 the small rungs are the engine's own; the starred ones come from an earlier test app that still went through a 2x RGB texture, which costs the small upscale 11.6 ms instead of 8.6, so they read high. A 720p source costs about half: mode A large takes 13.8 ms on the M1.

The frame budget is 90% of the frame interval: 37.5 ms at 24 fps, 15 ms at 60 fps. On an A15 Apple TV only the small rungs fit in playback, where the GPU's clock runs lower than in these numbers. A base M1 runs every rung at film rates on paper: mode A large takes 30.4 ms of the 37.5 ms for 1080p. In playback the lower clock can still use that up. A host that wants more on a stronger device asks for it there, and the ladder catches a device that cannot keep up.

**The ladder.** A rung that overruns the frame budget gives way to the next one down:

1. One size smaller in the same mode, so the look stays (`.large` to `.medium` to `.small`).
2. From `.small`, the bare upscale (`.upscaleOnly`, small), for a mode with a restore network. `.denoise` small costs what the bare upscale does, so it has no step here.
3. Then the stage leaves line art: the automatic route or Lanczos, as described under [`upscaleScaler`](#upscalescaler).

`UpscaleStatus.lineArt` names the rung that runs; with `degraded` true it is below the one asked for.

**GPU memory.** Each network's intermediate results are textures at the source size, 16.6 MB each for 1080p. A texture no later pass reads is reused, and the upscale network takes over the restore network's, so mode A large at 1080p holds about 90 MB of them, mode A medium about 140 MB and the small default about 60 MB. A step down frees the old rung before it builds the next.

**Compiling.** A stage compiles its own rung when it is built, off the decoder's thread. The rungs below compile right after, on a queue of their own, so a step down does not stall frames for a compile. A size change mid-stream that needs kernels not compiled yet, like the first odd width or height, builds them off the decoder's thread too, and frames pass through untouched meanwhile.

**Correcting it.** A tuning field like `upscaleScaler`. On a custom `IOReader` source, changing it while line art runs is refused with `SessionReloadRefusal.upscaleRouteNeedsFreshLoad`.

#### `videoProcessing`

Opt in to picture processing for HDR10 titles brighter than the display (#957). A `VideoProcessingOptions` with one field, `targetPeakNits`: the display's peak luminance. nil (the default) is off.

**What it costs.** A processed title plays on `SoftwarePlaybackHost`, not AVPlayer:

- no AVPlayer Picture in Picture; the host presents `softwarePiPSource` instead
- less over AirPlay: the receiver gets the sound alone, the picture stays on this device (a wireless route at load is not processed, see below)
- an E-AC-3 Atmos (JOC) track plays as its channel bed, without the objects, because on tvOS only AVPlayer emits them

**What it does.** Every decoded frame runs a BT.2390 tone map in the PQ domain (see [Picture processing](architecture-software.md#picture-processing)):

- from the source peak (MaxCLL when it is known and below the mastering peak, else the mastering peak) to `targetPeakNits`
- below the knee nothing changes; above it, highlights roll off into the target's top instead of clipping
- the frame goes out with HDR10 metadata that says the target (mastering peak, and MaxCLL / MaxFALL mapped by the same curve), so the display does not tone map it again
- needs tvOS / iOS / macOS 26; on the A12 Apple TV a 4K frame costs about 5.3 ms, which fits 59.94 fps ([measurements](measurements.md#tone-map-at-4k60-on-the-a12-ae957))

Status is published as `$activeVideoProcessing`.

**Not taken** for these; they keep their usual route:

- Dolby Vision (the native route keeps Apple's Dolby Vision)
- a source that is not HDR10 (SDR, HLG)
- HDR10+ found before the route is decided (see below for HDR10+ found later)
- a display that does not take HDR10, or a panel the load routes as SDR
- a source whose container (or `hvcC` / `av1C`) declares no mastering display and no MaxCLL
- a source peak at or below the target, or a target below a third of the source peak on the PQ scale (about 5 nit for a 1000 nit source)
- a source that is not 8 or 10-bit 4:2:0, or whose coded size is unknown
- any wireless AirPlay route, and a demuxed-audio live stream (as for the upscaler)
- an OS before 26
- a title the processing switched itself off for earlier in the process (see below)

The load logs one `[VideoProcessing] taken: <size>, tone map <source> nit (<mastering|maxCLL>) to <target> nit, knee at <knee> nit` / `[VideoProcessing] not taken (<reason>)` line either way.

**It never stops playback.** A frame the stage cannot process is delivered as decoded.

- **Passing through.** A frame that is not PQ or not 4:2:0, or whose own metadata gives no curve to the target, is delivered as decoded, logged once as `[VideoProcessing] passing frames through: ...`. That is no failure.
- **Overrun.** The same frame budget and window as the upscaler (see [`upscalesLowResolutionVideo`](#upscaleslowresolutionvideo)). A sustained overrun switches it off; there is no lighter step to drop to.
- **In the background (iOS).** iOS refuses GPU work while the app is in the background. Such a frame is delivered as decoded and is no failure (logged once as `[VideoProcessing] GPU work not permitted in the background, passing frames through`).
- **HDR10+.** HDR10+ metadata in a frame switches it off: the display applies HDR10+ to the picture it receives, which would then be mapped twice. The container does not declare HDR10+, so the load usually cannot see it before the first frames.
- **Switching off.** Repeated failures, a sustained overrun or HDR10+ switch it off for the session (logged once as `[VideoProcessing] disabled: ...`, and published through `$activeVideoProcessing`).
  - It stays off for the rest of the session, also across in-session rebuilds, and `$activeVideoProcessing` keeps its `disabledReason`.
  - The title (size, declared metadata and target) is remembered for the process: with the source frame rate after an overrun or failures, at any rate after HDR10+. A later load it covers logs `[VideoProcessing] not taken (the processing disabled itself for this title earlier in this process)`.
- **Timing log.** For the first ten 48-frame windows, it logs `[VideoProcessing] timing: ... ms mean over 48 frames at ... ms interval`.

**Going back to native.** As for the upscaler: a URL VOD session that only the processing put on the software path reloads at the current position on the native path once it switches itself off (logged as `[VideoProcessing] processing disabled on a session it alone put on the software path: ...`). A custom `IOReader` source and a live session stay on the software path, with frames delivered as decoded.

**Correcting it.** A tuning field, correctable through `reloadAtCurrentPosition(applying:)` on a URL source, which re-runs `load()` and decides the route again. On a custom `IOReader` source, turning it off is honoured in place. Turning it on, or changing `targetPeakNits` while it is on, is refused with `SessionReloadRefusal.videoProcessingRouteNeedsFreshLoad`.

#### `autoplay`

`autoplay` describes THIS MOUNT and nothing after it. The rebuilds a session makes on its own (`reloadAtCurrentPosition`, an option correction, the AirPlay LAN swap, an audio-delay change) come back in the transport state the session is in, not in this one.

So correcting it through `reloadAtCurrentPosition(applying:)` does nothing. Call `play()` or `pause()` instead.

- The log names it as not applied (AE#464 round 3).
- The call returns it as `sessionOwned` with `rebuilt` false, instead of spending a teardown on it (AE#464 round 4).

## Value types

| Type | Carries |
| --- | --- |
| `SourceProbe` | `url`, `durationSeconds`, `containerFormat`, `videoFormat`, `videoCodecID` / `videoCodecName`, `videoWidth` / `videoHeight`, `videoFrameRate`, `isDolbyVision`, `dvProfile`, `dvBLCompatID`, `carriesHDR10PlusMetadata`, `carriesHDRVividMetadata`, `dolbyVisionEnhancementLayer`, `discTitles`, `selectedDiscTitleID`, `discChapters`, `discPlaylistInventory`, `audioTracks`, `subtitleTracks`, `metadata`, `isLive`, `videoStreamFormat` (the same `VideoStreamFormat` a session publishes as `$sourceVideoStreamFormat`). See below. |
| `DolbyVisionEnhancementLayer` | `.fel` (the residual changes the picture; only the dual-layer route shows it) or `.mel` (the residual is empty; the base layer and RPU are the picture). Returned by `probeDolbyVisionEnhancementLayer`, and in `SourceProbe.dolbyVisionEnhancementLayer` by a probe asked for `.dolbyVisionEnhancementLayer`. |
| `TrackInfo` | See [`TrackInfo`](#trackinfo). |
| `MediaMetadata` | `title`, `artist`, `album`, `artworkData`, `hasDisplayMetadata`. There is no separate album-artist field: a container's album artist is a fallback the parser folds into `artist`. |
| `SubtitleCue` | `id`, `startTime`, `endTime`, `body` (a `SubtitleCue.Body`: `.text`, `.richText`, `.image`), `placement`, plus `text`, `isForced` and `recognizedText` conveniences. Equality compares `id`, the times and the recognized text. |
| `SubtitleTextRun` | `text`, `color`, `isBold`, `isItalic`, `isUnderlined`, `isStruckThrough`, `fontName`, `fontSize`, `isStyled`. |
| `SubtitleTextPlacement` | `alignment` (numpad), `position` (a [0, 1] anchor). |
| `SubtitleImage` | `cgImage`, `position`, `canvasSize`, `isForced`, `recognizedText` (nil unless `recognizesBitmapSubtitleText` is on and the picture was read). |
| `SubtitleFrameOverlayResult`, `SubtitleFrameOverlayProvider` | Host-supplied subtitle overlay result (`.none`, `.unchanged`, `.image(CGImage)`) and render-thread callback for software-route PiP. See [Picture in Picture on the software path](#picture-in-picture-on-the-software-path). |
| `SubtitleRecognizedText` | `lines` (each a `Line` with `text`, `confidence` 0 to 1, and a `boundingBox` normalized to the picture with a top-left origin), `language` (the pin used, nil when unpinned), `level` (`.accurate` or `.fast`), plus a `text` convenience joining the lines. See [formats.md › Bitmap cues as text](formats.md#bitmap-cues-as-text-ae1114). |
| `ExternalSubtitleTrack` | `url`, `name`, `language`, `isForced`, `isHearingImpaired`, `isDefault`, `httpHeaders` (nil inherits `LoadOptions.httpHeaders` for a same-origin URL only, see [External subtitle request headers](#external-subtitle-request-headers)), `formatHint` for URLs whose path hides the format, and `sourceStreamIndex` for a container holding several subtitle streams. That index addresses the container at `url`, not the played media. `language` also picks the code page of a sidecar whose text is not UTF-8, see [formats.md › Text codecs](formats.md#text-codecs). |
| `NativeSubtitleTrack` | `ordinal`, `language`, `displayName`, plus `sameLanguageRank(of:in:)` for telling same-language options apart (eng Full against eng SDH). |
| `NativeSubtitleSelectionState` | `idle`, `preparing(ordinal:)`, `selected(ordinal:)`, `refused(ordinal:)`, plus `ordinal` and `emptySelectionMeansOff`. Published by `nativeSubtitleSelectionState`. |
| `RecordingState` | `.idle`, `.recording(RecordingProgress)`, `.ended(RecordingEndReason)`, `.failed(RecordingFailure)`. What the session's live recording is doing. |
| `RecordingProgress` | `url`, `startedAt`, `bytesWritten`, `durationSeconds`. Republished at 1 Hz while recording. |
| `RecordingEndReason` | `.stoppedByHost`, `.sourceReset`, `.sessionEnded`. Why a recording stopped without failing; the file is closed and playable in every case. |
| `RecordingFailure` | `.unsupportedRoute(VideoRoute)`, `.notLive`, `.alreadyRecording(URL)`, `.cannotCreateFile(String)`, `.noStreamsToCopy`, `.diskFull(bytesWritten:)`, `.writeFailed(String)`, `.writeTooSlow(bytesWritten:queuedBytesDropped:)`. The first five are thrown out of `startRecording(to:)`; the last three arrive through `$recordingState`. |
| `TitleInfo` | `id` (0-based, longest first; id 0 is the main feature and the key for `selectTitle`), `name`, `durationSeconds`, `chapterCount`, `playlist` (Blu-ray: the `.mpls` file name, e.g. "00800.mpls"), `titleSet` (DVD: the `NN` of `VTS_NN`), `clips` and `streams` (Blu-ray, AE#1172). See note 1. |
| `DiscPlaylistInventory` | Blu-ray: `excluded` (every `.mpls` that is not a title, sorted by name), `scanStop` (a `DiscPlaylistInventory.ScanStop`: `.fileLimit`, `.byteLimit`, `.playItemLimit`, `.unreadableRun`, `.directoryIncomplete`, `.preferredPlaylistOnly`, nil when the scan read every playlist) and `isComplete`. Published as `$discPlaylistInventory` and on `SourceProbe`; nil on a DVD and for a source that is no disc (AE#1255). See note 1. |
| `ExcludedDiscPlaylist` | `playlist` ("00802.mpls") and `reason`: `.tooShort`, `.repeatedClipDecoy`, `.unreadable`, `.unparsable`, `.tooLarge`, `.notScanned`. |
| `DiscClipInfo` | One PlayItem of a Blu-ray playlist: `clipID` ("00001"), `inTicks` / `outTicks` (`IN_time` / `OUT_time` on the clip's clock, 45 kHz), `stcID`, `connectionCondition` (1 a plain cut, 5 and 6 seamless), and `durationSeconds`. |
| `DiscStreamInfo` | One STN stream: `kind` (`.video`, `.audio`, `.subtitle`, `.interactiveGraphics`), `pid`, `codingType` (the STN `stream_coding_type`), `codec` (the libavcodec codec name, nil for IG and MVC; `TrackInfo.codec` names the decoder, so PGS reads `hdmv_pgs_subtitle` here and `pgssub` there, DTS `dts` and `dca`), `language` (ISO 639-2, nil when unset or "und"). |
| `ChapterInfo` | `id`, `name`, `startSeconds`, `durationSeconds`. The two publishers use different time axes. See note 2. |
| `AudioShaping` | `maxChannels` (nil or 1...8, never upmixes), `dialogueGainDB` (0...`maxDialogueGainDB`, 12), `compressor`, `loudnessTargetLUFS` (nil or within `loudnessTargetRange`, -36...-12; raises by at most `maxLoudnessGainDB`, 18 dB), `lfeMixDB` (nil or within `lfeMixRange`, -20...+10; the LFE level in a fold that drops it), `clamped`, `isActive`, `summary` (the wording the engine's log uses). |
| `AudioShaping.Compressor` | `thresholdDB` (clamped to -60...0 dBFS), `ratio` (1...20), `makeupGainDB` (0...24 dB), `attackMilliseconds` (0.1...200), `releaseMilliseconds` (10...2000), `kneeDB` (0...18); a non-finite value reads back as a neutral default. `clamped`, and the `night` preset (-30 dB, 4:1, +10 dB makeup, 5 ms attack, 250 ms release, 6 dB knee). |
| `AudioShapingState` | `.off`, `.applied`, `.unavailable`; see `$audioShapingState`. |
| `UpscaleStatus` | `sourceSize` (the decoded size the stage receives), `mlScale` (the VideoToolbox super-resolution factor; nil when no VideoToolbox pass runs: line art or Lanczos), `targetSize` (the delivered size: the source's display aspect fitted into the display), `disabledReason` (set when the stage switched itself off mid-session), `degraded` (see note 3), `scaler` (the `UpscaleScaler` the stage runs), `ewaLanczos` (the `EWALanczosSettings` a `.lanczos` stage runs, nil for the separable Lanczos-3), `lineArt` (the `LineArtSettings` rung a `.lineArt` stage runs, nil for every other scaler), `window` (the visible part of the picture, normalized, while a fill zoom has the stage scale only that; nil for the whole frame). See `$activeUpscale`. |
| `UpscaleScaler` | `.automatic`, `.lineArt` or `.lanczos`, the scaler `LoadOptions.upscaleScaler` selects (`.lanczos` is also what `upscalesFullHDVideo` runs). See [`upscaleScaler`](#upscalescaler). |
| `LineArtSettings` | `mode` (a `LineArtSettings.Mode`: `.restore`, `.restoreSoft`, `.denoise`, `.upscaleOnly`; default `.restore`), `size` (a `LineArtSettings.Size`: `.small`, `.medium`, `.large`; default `.small`). `LoadOptions.lineArt`; see [`lineArt`](#lineart). |
| `EWALanczosSettings` | `filter` (an `EWALanczosSettings.Filter`, default `.ewaLanczos`), `antiringing` (nil for the filter's own value, or 0 to 1), `sigmoid` (default false). `LoadOptions.ewaLanczos`; see [`ewaLanczos`](#ewalanczos). |
| `EWALanczosSettings.Filter` | `.ewaLanczos`, `.ewaLanczosSharp`, `.ewaLanczos4Sharpest`, libplacebo's three EWA Lanczos presets; `libplaceboName` gives `ewa_lanczos`, `ewa_lanczossharp`, `ewa_lanczos4sharpest`. |
| `VideoProcessingOptions` | `targetPeakNits`, the display's peak in nit. `LoadOptions.videoProcessing`; see [`videoProcessing`](#videoprocessing). |
| `VideoProcessingStatus` | `stages` (`[VideoProcessingStage]`), `sourcePeakNits`, `sourcePeak` (a `ToneMapSourcePeak`), `targetPeakNits`, `disabledReason` (set when the processing switched itself off mid-session). See [Picture processing status](#picture-processing-status). |
| `VideoProcessingStage` | `.toneMap`, the BT.2390 tone map. |
| `ToneMapSourcePeak` | `.mastering` or `.maxCLL`: which of the source's values set the peak the tone map starts from. |
| `AudioTapChannels` | `.downmix` (every channel summed) or `.dialogue` (the front-centre channel, falling back to the downmix on a source without one). |
| `AudioTapBuffer` | `buffer` (`AVAudioPCMBuffer`), `sourceTime`, `discontinuity`, `channels` (what this buffer actually carries). Non-discontinuity buffers are strictly increasing and non-overlapping, which is what SpeechAnalyzer's input timeline requires. |
| `LiveTelemetry` | The 1 Hz snapshot: bitrates, observed fps, dropped frames, cache and network bytes, A/V gap, RSS. |
| `ObjectAudioActivity` | `layout`, `objects`, `activeObjects`, `elevatedObjects`, `heightChannels`: what object audio is doing, as `LiveTelemetry.objectAudio`. |
| `PlaybackErrorInfo` | Published as `$errorInfo` beside a `.error` state. Fields under [The message is a payload, `errorInfo` is the key](#the-message-is-a-payload-errorinfo-is-the-key). |
| `PlaybackErrorKind` | The stable token inside it. Every kind, and the ones that need their own handling: [`PlaybackErrorKind`](#playbackerrorkind). |
| `DisplayCapabilities`, `StartupProgress`, `SeekEvent`, `PresentationAxisMap`, `NativeVideoFrameTime`, `SoftwareVideoFrameTime`, `SoftwarePiPSource`, `SystemCaptionRequest`, `AetherEngineError`, `HLSIngestError` | Covered in their sections above. |
| `LiveDVRLimits`, `SoftwareDVRRetentionOptions` | The live DVR lease and the software spool's opt-in bounds; covered in [Live and DVR](#live-and-dvr). |
| `ScrubFrame` | `image`, `actualSeconds`, `refined`, `validRange`. Returned by `scrubPreviewFrame`. |
| `BoundedStillFrame` | `image`, `actualSeconds`. nil `actualSeconds` means the decoded frame carried no PTS, so the caller labels the requested time rather than claiming a measured one. |
| `FontAttachment` | Attached font files for authored ASS rendering: `filename`, `mimeType`, `data`. |

1. **`TitleInfo`.** `id` is a position in the current scan. `playlist` and `titleSet` name the title on the disc, so store those to recognize a title at a later open.
   - `clips` and `streams` come from the playlist alone, so every title has them without opening a clip (AE#1172). Both are empty for a DVD title.
   - `clips` holds the playlist's own times. Playback cuts each part at the clip's keyframes (AE#1169), so what plays can start and end a few frames inside them. To find two playlists that play the same thing, compare `clipID`, `inTicks` and `outTicks`; the first item's `connectionCondition` is arbitrary.
   - The title a probe or load opened reports the duration and chapters of the cut parts, the others the playlist's. So the same title can read a slightly different `durationSeconds` in two probes. `clips` never changes.
   - `streams` merges every PlayItem's STN table by PID: primary video, primary audio, PG and text subtitles (PiP PG among them), IG. Secondary audio and video are left out.
   - Playlists under 10 s and repeated-clip decoys are not titles, so they are not in `discTitles` either.
   - `discPlaylistInventory` names each of them with the reason, and also the playlists that could not be read or parsed, so every `.mpls` is a title or an entry there (AE#1255). With `isComplete` false the scan stopped early and the rest are `.notScanned` (at most 4,000). A host should not treat a missing title as gone then. A folder read for its `preferredPlaylist` is never complete; `discPlaylist` reads every playlist and is.
2. **`ChapterInfo`.** `discChapters` are relative to the title and reached through `selectChapter(id:)`. `mediaChapters` are on the 0-based `currentTime` / `seek(to:)` axis (the container start already subtracted): a host passes `startSeconds` straight to `seek(to:)`, and `selectChapter` does nothing for them.
3. **`UpscaleStatus.degraded`** is true when the stage runs below its top step. A sustained overrun, a remembered one or a failing VideoToolbox pass left Lanczos alone at the same `targetSize` (`scaler` `.lanczos`, `mlScale` nil), a line-art overrun stepped down a rung (`lineArt` names it) or fell back to the automatic scaler or Lanczos, a remembered line-art overrun started the stage below the rung asked for, or EWA fell back to the separable Lanczos-3. It stays true when the stage later switches itself off. A dropped VideoToolbox pass is per size: after a size change whose pass no earlier overrun covers, the stage runs it again and `degraded` reads false.

**`SourceProbe` HDR flags.**

- `carriesHDR10PlusMetadata` is `false` unless the probe was asked for `.hdr10Plus`. A `false` means "not asked, or not seen within the budget", never "proven absent".
- When it is true and the container said HDR10, `videoFormat` reads `.hdr10Plus`. A Dolby Vision source keeps `.dolbyVision` and carries the flag alongside.
- `carriesHDRVividMetadata` follows the same contract for `.hdrVivid` (#699), and never changes `videoFormat`: HDR Vivid sits on an HLG or PQ base, which stays the label.
- `dolbyVisionEnhancementLayer` is nil unless the probe was asked for `.dolbyVisionEnhancementLayer`. nil also covers "not Profile 7" and "no RPU within the budget", so it never means MEL (#1030).

**`SourceProbe` container facts (#1032).** Three fields carry what a loaded session publishes, read from the same open demuxer, so a details screen has them before the first playback.

- `containerFormat` is the libavformat name (`"matroska,webm"`, `"mov,mp4,m4a,3gp,3g2,mj2"`, `"mpegts"`), the same string as `sourceContainerFormat`. It names what the bytes are: an MP4 renamed to `.mkv` reads `"mov,mp4,..."`.
- `dvBLCompatID` is the base-layer signal compatibility id from the `dvcC` / `dvvC` record, the same value as `sourceDVBLCompatID` (1 HDR10, 2 SDR, 4 HLG, 6 Blu-ray HDR10, 0 none; nil without a record). So Profile 8.1 / 8.2 / 8.4 need no guess from the transfer.
- `discTitles` is the same list as the session's `discTitles`, longest first, empty for a source that is not a disc. An id from it is valid for `load(..., discTitleID:)`.
- `discPlaylistInventory` is the same value as the session's: the Blu-ray playlists that are not titles, and whether the scan read them all (AE#1255).
- `selectedDiscTitleID` is the title the probe opened, and `discChapters` its chapters, title-relative like the session's `discChapters` (AE#1172). Probe with `discTitleID` to read another title's tracks and chapters. Both are nil and empty for a source that is not a disc.

### `TrackInfo`

Fields: `id`, `name`, `codec`, `language`, `channels`, `bitrate`, `isDefault`, `isForced`, `isHearingImpaired`, `isCommentary`, `isVisualImpaired`, `isAtmos`, `isDTSX`, `trueHDAtmos`, `assHeader`, `isExternal`, `isNativelyRenderedSubtitle`; for audio also `sampleRate`, `bitsPerSample`, `sampleFormat`, `channelLayout`; and `profile` for every track (AE#658).

- `codec` is the name of the libavcodec decoder. That is often the codec's own name, but not always. Examples are `srt` for SubRip, `pgssub`, `dvbsub` and `dvdsub` for bitmap subtitles, `libzvbi_teletextdec` for DVB teletext, `dca` for DTS and `mp3float` for MP3. Where no decoder is built, it is the codec's name (`eia_608`). An external file has the name its URL or `formatHint` gives.
- `isVisualImpaired` is audio description, from the container's `VISUAL_IMPAIRED` disposition (AE#919).
- `bitsPerSample` is 0 where the codec has no fixed depth (AAC, AC-3, E-AC-3 and Opus decode to float).
- `sampleFormat` is the probe decoder's output in libav's names ("fltp", "s32").
- `profile` is libavcodec's profile name, and the place DTS:X ("DTS-HD MA + DTS:X") and TrueHD Atmos ("Dolby TrueHD + Dolby Atmos") show up. `isAtmos` covers E-AC-3 JOC only.
- `trueHDAtmos` (#1035) is a probe's `.atmos` answer for a TrueHD track, read from its major sync: `.atmos`, `.noAtmos` or `.unsettled`; nil when that pass did not run for the track. libavcodec names the profile only for a track the header probe decoded a frame of, so a nil `profile` alone cannot tell plain TrueHD from Atmos.
- `isDTSX` is set from that DTS:X profile at probe time. The probe labels it from the frames it read, so it is also set later, once the DTS:X decoder confirms a track FFmpeg labelled plain DTS-HD MA while `objectAudioRendering` plays it. `audioTracks` is then republished, and the flag stays for that source.
- `isNativelyRenderedSubtitle` marks a subtitle the playback backend draws itself (a remote-HLS rendition AVFoundation renders). No cue reaches `subtitleCues`, so an overlay control (position, delay, styling) has nothing to act on.

## Public but not host API

These are public for the CLI, the test suite, or a diagnostic overlay, and are outside the API this reference documents. Nothing here should carry playback logic.

- The `@_spi(Diagnostics)` entries are outside the SemVer contract and may change in any release.
- The other entries stay source-compatible, like the rest of the public surface.

- **Test hooks**: `setForceSoftwarePathForTesting`, `setForceAudioPipelineFailureForTesting`, `setForceMasterPlaylistForTesting`, `setSourceThrottleKbpsForTesting`, `setSoftwareBackgroundAudioOnlyForTesting`, `softwareVideoFramesEnqueuedForTesting`, `invalidateSoftwareVideoSessionForTesting`, `setLargeAllocationCensusEnabled`, `forceStalledConsumerReloadForTesting`, `stallRendererClockForTesting`, `rendererClockRateForTesting`.
- **`FrameExtractor`'s yield policy** (`shouldYield`, `yieldMinForwardBufferSeconds`, `yieldHealthyTicksRequired`): internal tuning, public so the tests can pin it.
- **`playbackBackend`**: the internal rendering backend, exposed read-only for overlays. Hosts must not branch on it; `videoRoute` is the surface that answers the same question honestly.
- **`HLSVideoEngine`** and its `DiagnosticStats`: the loopback session's own machinery, public because `aetherctl` drives it directly. (Its `sessionCacheStatus()` is described under [Session cache budget and status](#session-cache-budget-and-status).)
- **`DiscInspection`**, `DoviRpuConverter` and its probe, `VideoNALFraming`, `AudioTapProbe`, `SoftwareDecodeProbeResult`: reproduction and inspection tools behind `aetherctl` subcommands. `VideoNALFraming` is the framing argument of that converter: `.annexB` for start-code delimited NAL units as in MPEG-TS, `.lengthPrefixed(size:)` for the 1 to 4 byte length prefixes of MP4 and Matroska, read from the avcC/hvcC record. The wrong one does not fail; it finds nothing.
- **`HLSLiveIngestReader`'s internals** (`terminalError`, `upstreamTargetDuration`, `observedLiveCadenceSeconds`, `closedLiveCadenceSeconds`, `upstreamSegmentDurationSeconds`, `companionAudioReader`): fixture and diagnostic reads. `closedLiveCadenceSeconds` and `upstreamSegmentDurationSeconds` are the measured values the served TARGETDURATION is sealed from (AE#447). `upstreamTargetDuration` is the upstream's own claim, reported in the seal line; nothing is derived from it.
- **`SubtitleChannel`**: the primary / secondary selector on the engine's internal subtitle routing. No public signature takes one; a host picks the channel by calling the primary or the secondary method.

**`@_spi(Diagnostics)` surfaces.** Hosts import none of these.

- **Dolby Vision Profile 7 FEL tooling.** The host surface of the FEL route is `LoadOptions.preferDualLayerDolbyVision` and, in `SessionReloadRefusal`, the case `.dualLayerRouteNeedsFreshLoad`. See [Dolby Vision FEL](dolby-vision-fel.md) and [CLI](cli.md).

  | API | `aetherctl` | Availability |
  | --- | --- | --- |
  | `FelProbeResult` / `felDecodeProbe` | `feltest` | |
  | `felResidualEnabled` | `play --cycle-el` | |
  | `DmPassthroughReport` / `dmPassthroughReport` | `dmpass` (the display-metadata passthrough measurement) | |
  | `DoviFrameDump` / `doviFrameDump` | `elframe` | `DualLayerDolbyVision` trait only |
  | `DoviResidualSurveyResult` / `DoviResidualFrame` / `doviResidualSurvey` | `elsurvey` | `DualLayerDolbyVision` trait only |
  | `DoviRpuSurvey` / `DoviRpuSurveyResult` / `DoviRpuFrameSurvey` / `doviRpuSurvey` | `dvsurvey` | |
  | `FelCurveFoldResult` / `felCurveFold` | `felcurves` | `DolbyVisionFelCurves` trait only |
  | `FelCheckResult` / `FelCheckFrame` / `FelCheckError` / `felCheck` | `felcheck` | `DolbyVisionFelCurves` and `DualLayerDolbyVision` traits |
  | `armDolbyVisionPinTest` / `dolbyVisionPinIsArmed` / `dolbyVisionPinIsActive` | `play --dv-pin` | `DEBUG` builds with the `DualLayerDolbyVision` trait only |

- **AV1 Dolby Vision switches**: `attachesAV1DolbyVisionRPU` (default on; off shows the HDR10 base layer of 10.1 or the HLG one of 10.4 for A/B viewing, from the next frame on; 10.0 has none and comes out in wrong colours) and `decodesAV1DolbyVisionInSoftware` (default off; on uses dav1d even where VideoToolbox decodes AV1, so a Mac reproduces the Apple TV route). Hosts set neither: the route has no host option ([formats › Dolby Vision signaling](formats.md#dolby-vision-signaling)).
- **`usesHardwareAV1OnTVOS`** (default off): on lets tvOS use the hardware AV1 decoder again, for the native route and for Dolby Vision 10.1 and 10.4 on the software host. It exists to check a later tvOS on the Apple TV 4K (4th generation), where the native route shows a black picture on tvOS 27.0. No effect elsewhere. Applies to the next load ([formats › AV1](formats.md#av1), AE#1144).
- **`convertsAV1FramesOnGPU`** (default on): off hands 10-bit AV1 back to `sws_scale` and lets dav1d apply the film grain, for CPU comparisons. Read when a decoder opens. Hosts never set it ([formats › Containers and codecs](formats.md#containers-and-codecs)).
- **`snapsAV1SeeksToKeyframes`** (default on): off keeps every AV1 seek on the software host exact instead of landing it on the nearest keyframe, and keeps a cache hit on the keyframe before the last one, for comparisons. Read when a session opens its decoder. Hosts never set it ([Transport › `seek(to:)`](#transport)).

## Moved sections

These headings moved. They stay here so older links keep working.

### One FFmpeg, and it has to be the engine's

Moved to [Installation › One FFmpeg, and it has to be the engine's](installation.md#one-ffmpeg-and-it-has-to-be-the-engines).

### Holding a second player beside the engine

Moved to [Installation › Holding a second player beside the engine](installation.md#holding-a-second-player-beside-the-engine).

### Sequential origins

Moved to [`sequentialOrigin`](#sequentialorigin).

### An ingested HLS upstream: sealing over the whole upstream segment (AE#684)

Moved to [An ingested HLS upstream: sealing over the whole upstream segment](#an-ingested-hls-upstream-sealing-over-the-whole-upstream-segment). The measurements are in [measurements.md](measurements.md#live-join-sealing-over-the-upstream-segment).

### An HLS source with its own window fills the cushion at the join (6.77.0)

Moved to [An HLS source with its own window fills the cushion at the join](#an-hls-source-with-its-own-window-fills-the-cushion-at-the-join). The measurements are in [measurements.md](measurements.md#live-join-filling-the-cushion-from-the-origins-window).
