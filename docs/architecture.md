# Architecture

AetherEngine is a video and audio playback engine for Apple platforms. A host app gives it a URL or a byte source. The engine opens it with libavformat (FFmpeg's container library), picks a playback pipeline, and publishes one set of observable state, whichever pipeline runs. That state lives in `@Published` properties on the `@MainActor` `AetherEngine` facade.

This page is the overview for a new contributor: the pipelines in one picture, how a load picks one, the state a host sees, and which thread owns what. Depth lives in two companion pages and a file map:

- [architecture-native.md](architecture-native.md): the native AVPlayer route (segment plan, restarts, seeks, remote HLS, ingest, DASH, trick play, backgrounding, Now Playing, source connections, live sources).
- [architecture-software.md](architecture-software.md): the software host (decoders, clock, upscaling, Dolby Vision FEL, audio tap, the compressed packet cache).
- [source-map.md](source-map.md): which file owns what.

For using the engine, see [guide.md](guide.md) and [api.md](api.md). For format and codec details, see [formats.md](formats.md).

**Words this page uses.**

- **Host app**: the app that embeds the engine.
- **Playback host** (or just "host" in a type name such as `NativeAVPlayerHost`): the engine object that runs one pipeline for one session. Each session has exactly one.
- **Demuxer**: the code that opens a container (MKV, MP4, MPEG-TS) and splits it into audio, video and subtitle packets. Here that is `Demuxer`, built on libavformat.
- **Route**: the pipeline a session runs on, named by `videoRoute`.

Contents:

- [The engine in one picture](#the-engine-in-one-picture)
- [Playback pipelines](#playback-pipelines)
  - [How a load picks a route](#how-a-load-picks-a-route)
  - [Audio-only pipeline](#audio-only-pipeline-music-podcasts-audiobooks)
- [Published state](#published-state)
  - [Playback status](#playback-status-playbackphase)
  - [Effective video route](#effective-video-route-videoroute)
- [Threads and owners](#threads-and-owners)
  - [Byte-reader callback scheduling](#byte-reader-callback-scheduling)
  - [Blocking work and the cooperative pool](#blocking-work-and-the-cooperative-pool)
  - [Closing the old source before the next open](#closing-the-old-source-before-the-next-open)
  - [Subtitle recognition scheduling](#subtitle-recognition-scheduling)
- [Dependencies](#dependencies)
- [Where to read next](#where-to-read-next)

## The engine in one picture

```
                               Host app (SwiftUI / UIKit / AVKit)
                                   │  load / play / seek     ▲  @Published state, clock,
                                   ▼                         │  seekEvents, subtitle cues
                    ┌──────────────────────────────────────────────────────────┐
                    │  AetherEngine  (@MainActor facade, one per player)       │
                    │  routing at load · published state · Now Playing         │
                    └──────────────────────────────────────────────────────────┘
                         │ one host per session (TransportControllable)
       ┌─────────────────┼───────────────────────────┬───────────────────────────┐
       ▼                 ▼                           ▼                           ▼
 NativeAVPlayerHost   NativeAVPlayerHost      SoftwarePlaybackHost        AudioAVPlayerHost
 .loopback            .remoteBypass           .software                   AudioPlaybackHost
       │                 │                           │                    .audio
       ▼                 ▼                           ▼                           │
 Demuxer (AVIOReader)  AVPlayer on the        Demuxer (AVIOReader)        AVPlayer on the URL,
       │               origin's playlist             │                    or Demuxer + AudioDecoder
       ▼                                     ┌───────┴────────┐           into a sample-buffer
 HLSVideoEngine:                             ▼                ▼           audio renderer
 HLSSegmentProducer                    video decoders    audio producer
 → SegmentCache                        (dav1d, libavcodec, (PCM, E-AC-3 JOC,
 → VideoSegmentProvider                 VideoToolbox,      object-audio bed)
 → HLSLocalServer (loopback HTTP)       dual-layer FEL)         │
       │                                     ▼                  ▼
       ▼                               SampleBufferRenderer · AudioOutput
    AVPlayer                           (synchronizer = master clock)

 Subtitles: the demuxer's subtitle packets (and sidecar files) become cues the
 engine publishes for the host to draw; on .remoteBypass AVPlayer draws them.
```

Every route reads the source through the same `Demuxer`, except the two that hand a URL straight to AVPlayer (`.remoteBypass` and the AVPlayer audio host). Network sources reach the demuxer through `AVIOReader`, the engine's own HTTP byte reader. A local path is opened by libavformat itself. The rules for source connections are in [architecture-native.md, Source connections](architecture-native.md#source-connections).

Two more terms from the picture:

- **Loopback server** (`HLSLocalServer`): a small HTTP server inside the app, on the device's loopback address. AVPlayer only plays HLS from a URL, so the engine serves its own HLS to AVPlayer this way.
- **Producer** (`HLSSegmentProducer`): the thread that reads packets from the demuxer, cuts them into HLS segments and stores them in the segment cache for the loopback server to hand out.

## Playback pipelines

A session runs one pipeline at a time. `videoRoute` names it, so the docs, the code and the published state share one vocabulary:

| `videoRoute` | Host | What runs | In depth |
| --- | --- | --- | --- |
| `.loopback` | `NativeAVPlayerHost` + `HLSVideoEngine` | The engine demuxes the source, remuxes it into HLS-fMP4 (HLS with fragmented MP4 segments), serves it from a local HTTP server, and `AVPlayer` decodes. The default for video. | [Native AVPlayer pipeline](architecture-native.md#native-avplayer-pipeline-default) |
| `.remoteBypass` | `NativeAVPlayerHost` | `AVPlayer` plays a remote HLS playlist directly. No demuxer, no local media server. | [Native route variants](architecture-native.md#native-route-variants) |
| `.software` | `SoftwarePlaybackHost` | The engine decodes video and audio itself and presents through `AVSampleBufferDisplayLayer` and `AVSampleBufferAudioRenderer`. | [Software decoder pipeline](architecture-software.md#software-decoder-pipeline) |
| `.audio` | `AudioAVPlayerHost` or `AudioPlaybackHost` | Audio only: a bare `AVPlayer`, or libavcodec into a sample-buffer audio renderer. | [Audio-only pipeline](#audio-only-pipeline-music-podcasts-audiobooks) |
| `.none` | none | No session. | |

Host apps see the same `@Published` state on every route.

### How a load picks a route

The engine picks at load (`load(url:)` / `load(source:)`), in this order:

1. **Audio-only**, when `LoadOptions.audioOnly` is set.
2. Otherwise **by the video codec** (`VideoRoutingPolicy`).
   - The native side is an allowlist of what AVPlayer's HLS-fMP4 pipeline reliably accepts: HEVC, progressive H.264 and, on devices with a hardware AV1 decoder, AV1 (not on tvOS, AE#1144).
   - Everything else goes to the software host: AV1 without hardware decode or on tvOS, VP9, VP8, MPEG-4 Part 2, MPEG-2, VC-1, interlaced H.264 (for deinterlacing, except while an AirPlay receiver that shows video holds the route, AE#1070), profiles VideoToolbox cannot decode, and every other codec.
   - The full per-codec table, with the reason for each row, is in [formats.md, Software decode](formats.md#software-decode) and [Hardware decode](formats.md#hardware-decode).
3. **How the source reaches AVPlayer.** Remote HLS can go to AVPlayer directly. HLS the engine reads itself feeds the loopback. MPEG-DASH becomes a virtual MP4 file. See [Native route variants](architecture-native.md#native-route-variants).
4. **Optional stages**, all opt-in: low-resolution upscaling, picture processing (the HDR10 tone map) and Dolby Vision FEL composition (all three can move a session onto the software path), the FEL curve fold, rendered object audio, the I-frame rendition and live recording. See [Optional video stages](architecture-software.md#optional-video-stages), [Audio routes and object audio](architecture-native.md#audio-routes-and-object-audio), [Trick play and scrub stills](architecture-native.md#trick-play-and-scrub-stills) and [Live recording](architecture-native.md#live-recording).

A few recoveries move a running session to another pipeline:

- **Software escalation** (`SoftwarePathEscalation`): CoreMedia refuses the media mid-session, so the engine rebuilds the session on the software host.
- **Remote HLS carriage fallback** (`RemoteHLSIngestFallback`): AVPlayer cannot play a remote HLS stream directly, so the engine reads it itself and serves it through the loopback.
- **Return from the upscale or picture processing route**: the stage gives up and the session goes back to native.

`videoRoute` always reports the route actually running. The transitions are listed under [Effective video route](#effective-video-route-videoroute).

### Audio-only pipeline (music, podcasts, audiobooks)

When the host app sets `LoadOptions.audioOnly`, the engine skips the video machinery: no HLS loopback server, no segment producer, no display layer. Decoding is native first:

- Codecs on the `avPlayerCanDecodeAudio` whitelist hand the source URL straight to a bare `AVQueuePlayer` (`AudioAVPlayerHost`). It holds one item, and a second one only while a preloaded next item waits behind it (AE#1288).
- Everything else is demuxed by libavformat and decoded by libavcodec into an `AVSampleBufferAudioRenderer` (`AudioPlaybackHost`).

These cases take the libavcodec route even when the codec is on the whitelist:

| Case | Reason |
| --- | --- |
| A custom `IOReader` | AVPlayer needs a URL. |
| A container AVFoundation does not open (Matroska, Ogg, MPEG-TS, ASF, ...) | AVPlayer answers "Cannot Open" and the clock stays at 0. Only QuickTime/MP4/M4A, raw MP3/MP2, ADTS AAC, raw AC-3 / E-AC-3, raw FLAC, WAV, AIFF and CAF go to AVPlayer (`avPlayerReadsAudioContainer`). |
| A FLAC whose blocks are under CoreMedia's floor | AE#764. |
| An AAC whose layout sits in a PCE (`channelConfiguration` 0) | AVPlayer opens it and ends at 0 s with no duration (AE#1047). |
| A FLAC whose first frame is smaller than its `STREAMINFO` `max_blocksize` | AVPlayer times each frame by the declared size and runs its clock past the end. Read from a peeked first packet (AE#946). |
| Any FLAC in the raw `flac` container | CoreMedia ignores the `SEEKTABLE`, places a seek by an estimated byte rate, and stamps the requested time on the frame it reached, seconds early on real music (AE#946). FLAC in MP4 seeks exactly. |
| `LoadOptions.preferredDecodePath = .software` | The host app asked for it. |

**Atmos without a picture (AE#781).** The libavcodec host takes its producer from the same `SoftwareAudioProducerFactory` as the software video host. With `objectAudioRendering` on, a TrueHD Atmos or DTS:X track is rendered into the speaker bed (`SpatialAudioBridge` behind `SoftwareAPACProducer`) instead of being decoded to its 7.1 presentation, and an E-AC-3 JOC track in a container AVPlayer cannot open reaches the system's Atmos decoder. A Blu-ray audio rip in an `.mka` keeps its heights this way. With the option off nothing changes.

`audioOnlyUsesAVPlayer` holds the whole decision, except that a track the bitstream passthrough policy sends (`bitstreamPolicy`) always takes the FFmpeg host. `audioOnlyRoute` (`AetherEngine+AudioOnlyRoute.swift`) runs it on an opened probe, for a load and for a preloaded next item alike. Transport calls (`play` / `pause` / `seek`) go to the active host. `stopInternal` tears it down, so the next load can hand over cleanly to the video path.

```
audioOnly == true
   ├─ whitelisted codec and container, URL source, not .software ──► AVPlayer (AudioAVPlayerHost) ──► AVR / speakers
   └─ otherwise ──► Demuxer ──► AudioDecoder, or the object bed (AE#781) ──► AVSampleBufferAudioRenderer ──► AVR / speakers
```

(AVR: the AV receiver.) The AVPlayer audio host survives across tracks and does not pause when the app goes to the background. Now Playing for both audio hosts is under [Now Playing routes](architecture-native.md#now-playing-routes).

#### Joining the next track (AE#1288)

A host can stage the next track with `preloadNext(_:)` (contract: [api › Handing over the next audio track](api.md#handing-over-the-next-audio-track)). `AetherEngine+PreloadNext.swift` owns the slot. It probes the item off the main actor with `audioOnlyRoute`, compares its sample rate and channel layout with the playing item's, and decides `.gapless` or `.fallback`. A gapless item goes to the running host. A fallback item gets a `prewarm` and is loaded with an ordinary `load()` when the current one ends. An item on an origin limited to one request (`preloadDeclineReason`, the rule `atmosConfirmationDeclineReason` applies to every side reader) is not probed or warmed at all and is staged as `.fallback` straight away.

**On the FFmpeg host the join happens in the demux loop** (`AudioPlaybackHost+Join.swift`, `AudioJoinChain.swift`):

1. The loop reads the current item to its end of file and drains the decoder, as before.
2. It opens the next item if it is a network item (a local file is still open from the probe), builds its decoder and decodes the first buffers. It skips the open when the origin dropped to one request at a time since the preparation.
3. It compares the decoder's audio route and Atmos activator need with the current item's (`joinKeepsOutputRoute`), then the output format of the first buffers with the last buffer's. A join keeps the renderer and never runs `followAtmosOutput()`, so a route change would leave HDMI in the wrong mode. For a local file the route check already runs when the decoder is built right after the handover, and the engine takes the item back and stages it as `.fallback`. A bridge or Atmos route can decode two matching sources into different output, which only shows here. A mismatch ends the current item without a join, and the engine falls back to a load. A bitstream route on either side (`routesJoin`) is a mismatch too, so a passthrough track always gets a load at the end. The preload sees it first, from the same `bitstreamPolicy` a load reads, and stages such an item as `.fallback`.
4. It commits. That is one locked step, so a `cancelPreloadedNext()` at the same moment either comes first or is refused. From here the join is final.
5. Every buffer of the next item is shifted so its first sample lands right after the last one already queued (`AudioJoinTimeline`). The renderer's clock runs on, nothing is re-anchored, and no `.ended` fires.

The loop runs up to 8 s ahead of the clock, so the reader joins long before you hear it. The 250 ms time tick reports the crossing when the clock passes the boundary. Then `currentTime` restarts at 0, `duration`, `metadata`, the chapters and the track list describe the new item, and the engine sends `didAdvanceToPreloaded`.

A seek before the crossing that lands in the current item gives the join back to the chain. The loop rewinds a local next item and joins it again at the end. A network next item goes back to being a URL to open at the end. The seek only wakes a read the loop may have running on it, and the loop closes the reader itself once it is out of that read. A reader closed under a running read fails the read, and the loop would take that for a playback error. After the crossing a seek targets the new item, converted through `AudioJoinTimeline`.

**On the AVPlayer host the next item waits in the queue.** `AudioAVPlayerHost` owns an `AVQueuePlayer`. A gapless item is built like a loaded one (headers, gain tap, Now Playing info) and inserted after the current item. The player's move to it is the crossing, so the host keeps its `MPNowPlayingSession` and its remote commands. At a normal end the host leaves the queue alone, because the player moves on by itself. Only a player that stopped at the end (rate 0, or the item dropped from its queue) gets the queue rebuilt around the next item, which then starts cold. Measured joins: [formats › Gapless joins](formats.md#gapless-joins-between-audio-only-tracks-ae1288).


## Published state

Two published values summarise a session for the host app. Both are derived, never stored: each is a pure function of other state, recomputed whenever an input changes. The host contract for each is in [api.md, `playbackPhase`](api.md#playbackphase) and [api.md, Route and output](api.md#route-and-output). This section explains how they are derived.

### Playback status (`playbackPhase`)

`AetherEngine.playbackPhase` is the one value that says what playback is doing right now, on every route.

It is not a separate state machine. It is computed from `state`, `isBuffering`, `isSeeking` and a typed source-reconnect signal (the "reader axis", below). Each input's `didSet` triggers an idempotent recompute that re-emits only on an actual change, so the phase cannot get out of sync.

Precedence (highest first): `error > ended > idle > loading > stalled > seeking > rebuffering > playing/paused`.

**The reader axis outranks `isSeeking`.** The reader axis is the state of the source connection: `flowing` (bytes arrive) or reconnecting. A seek cannot land on a source that stopped delivering, so a seek stays up as long as the outage lasts. And that seek is not always the host app's: while it recovers, the producer's restart coalescer (the logic that merges restart requests into one) issues its own `nativeScrub` seeks. With `.seeking` on top, the engine's own recovery would hide the outage it is recovering from (#410, [measured](measurements.md#reader-stall-hidden-behind-seeking)).

A seek stays visible through `isSeeking` and `seekEvents`. The reader axis is visible nowhere else. On a source that delivers, nothing changes: the reader is `flowing` and a seek reads `.seeking`.

**`.rebuffering`** is a buffer underrun on a healthy connection. Either AVPlayer is waiting to play, or a software pump (a read and feed loop on the software host) has paused its synchronizer (the clock that drives audio and video, see [architecture-software.md](architecture-software.md#software-decoder-pipeline)) to refill. The live feeder pauses at a dry ring, live without a DVR window at a dry source (AE#1121), the on-demand loop when its audio lead is used up. `state` stays `.playing` throughout.

- The software host publishes its pumps' hold as `isRebuffering`. That is folded into `isBuffering` the same way the audio host's wait is, so the phase turns `.rebuffering` the moment the clock stops. A live source that merely pauses therefore reads `.rebuffering`, not `.playing` over a still picture ([history](measurements.md#live-pause-read-as-playing)).
- When the software on-demand loop pauses, and how it resumes: [architecture-software.md, Rebuffering on the on-demand loop](architecture-software.md#rebuffering-on-the-on-demand-loop).
- `rebufferProgress` reports how far a rebuffer is from resuming (AE#1168). The software pumps publish their own resume condition (`AudioLookaheadPolicy.rebufferProgress`). On the AVPlayer paths the engine reads AVPlayer's loaded ranges ahead of the on-screen frame, and has a target only when `liveRebufferResumeSeconds` lets `NativeAVPlayerHost` end the hold itself with `playImmediately`. The value follows the phase, not `isBuffering`, because the raw flag is also up during a live join's hold.

- On the native paths an item failure that is still being confirmed reads `.rebuffering` too (AE#1426). AVPlayer drops to rate 0 when an item fails mid-play and reports it like a pause, but the engine first watches whether the item recovers: 5 s before a remote HLS failure is surfaced, 3 s before a loopback item is reloaded. `AetherEngine+FailureHold.swift` keeps `state` at `.playing` with `isBuffering` up for that time, and across the reload until the fresh item plays. A pause, an interruption or a removed output ends it early, and the stop is then published as a pause.

**`.stalled(reconnecting:)`** is a problem with the source connection (a drop, or a 429 / 503 backoff) while the `AVIOReader` retries.

- It is a typed signal, not log text. The reader pushes a `flowing` / `reconnecting` phase through `Demuxer.onNetworkPhaseChanged`. The owning host forwards it (`HLSVideoEngine` on the native path, the software and audio hosts directly), and the engine hops it to the main actor.
- The flag is `true` while the reader retries. It is `false` once the reader has used up its retry ladder (its fixed series of retries with growing waits, #410). At that point the reader is out of the read, the producer's reopen owns the recovery, and the source is still down. The dying reader does not report `flowing` on its way out, so the reopen window never looks like a healthy source.

**Only bytes that crossed the network move the axis back to `flowing`.** This is the same line the reconnect ladders draw (#380, #410).

- Some reads are served from bytes the reader already holds: its resident window (the read-ahead in memory), the retained head and tail spans of the file (#281), or a resident detour block (a 4 MB range fetched earlier on its own request, outside the main connection). The origin paid for those bytes before it died. If such a serve reported delivery, the stall would vanish on the next read.
- A metered detour fetch (429 / 503 / 509 on the side connection that serves a throttling origin, #69/#71) reports `reconnecting`. Its give-up reports `exhausted`.
- One deliberate exception: the faulted-runway refill (#307/#309). It replaces a dead read-ahead connection while megabytes are still buffered, and stays silent, because playback continues meanwhile. If playback really starves, the empty-window ladder (the retries that run once the buffer is empty) reports it.
- The native text subtitle readers (WebVTT rendition prefetch) are deliberately not wired up, so their stalls never move `playbackPhase`. The subtitle overlay is fed from the main read through the subtitle packet tap and has no connection of its own.

**Paths that cannot report `.stalled`.** The direct AVPlayer-HLS live path (`nativeRemoteHLS`) and the whitelisted-codec audio host (`AudioAVPlayerHost`) have no demuxer or `AVIOReader`. A starved connection there reads as `.rebuffering`.

- On the audio host that flag comes from AVPlayer's own signals, `timeControlStatus == .waitingToPlayAtSpecifiedRate` and `AVPlayerItemPlaybackStalled`, and only once the item has played. The pre-roll wait of a fresh track is startup, not a rebuffer. A paused player is never rebuffering.
- So a dead progressive stream (an internet-radio origin dropping the connection) reads `.rebuffering` instead of `.playing` with a frozen clock ([history](measurements.md#audio-host-buffering-axis)).

**For host apps:** observe `$playbackPhase`. Do not combine `state == .loading`, `$isBuffering` and `$isSeeking` yourself, and do not regex-match `EngineLog` for stall or reconnect.

### Effective video route (`videoRoute`)

`LoadOptions.nativeRemoteHLS` records what the host app asked for, not what ends up serving the session. The engine reroutes based on what it finds. `playbackBackend` cannot tell the two native pipelines apart, because both are `.native`.

`AetherEngine.videoRoute` publishes the pipeline actually running. It is derived like `playbackPhase`: a pure function of `playbackBackend` and the session's effective options, recomputed from each one's `didSet`, re-emitted only on a real change. So it can never disagree with the session.

| Route | Meaning |
| --- | --- |
| `.remoteBypass` | AVPlayer on the origin URL. No demuxer, no local server. AVFoundation owns media selection, buffering and subtitle drawing. |
| `.loopback` | The demuxer plus the local HLS-fMP4 server, the default video route. The engine owns the source connection and the subtitle pipeline. |
| `.software`, `.audio`, `.none` | Mirror the matching backends. |

Routes the host app did not ask for:

| Transition | Trigger |
| --- | --- |
| `.remoteBypass` -> `.loopback` | The carriage watchdog (#168): readyToPlay, but no video track and no decoded picture for a master that advertises video (HEVC in MPEG-TS). Mid-session. |
| `.remoteBypass` -> `.loopback` | #199: the same master's verdict is remembered once the ingest opened, so the next load skips the doomed mount entirely. At load time. |
| (stays `.remoteBypass`) | AE#1221: the watchdog's last reroute opened a stream the ingest could not play (a demuxed audio rendition without audio). For 30 minutes, loads of that master stay native with the watchdog off. At load time. |
| `.remoteBypass` -> `.loopback` | AE#268: the playlist plus the first segment's PMT identify a finite HEVC-in-MPEG-TS VOD. At load time. |
| `.remoteBypass` -> `.software` | AE#990 and AE#1249: a finite or growing `EVENT` MPEG-TS playlist with `preferredDecodePath = .software`, at load time, or one AVPlayer refused on its media, through the AE#561 rebuild. |
| `.loopback` -> `.remoteBypass` | AE#154 / AE#246: an HLS playlist reached the loopback path, which cannot demux it. At load time. |

Branch on `videoRoute` where host app behaviour differs per pipeline:

- Who draws subtitles: AVPlayer on the bypass, the host app's renderer on loopback and software.
- Whether a composited PiP overlay makes sense at all.

Observing it also turns a mid-session reroute into an event instead of a log line.

## Threads and owners

`AetherEngine` is `@MainActor`: transport calls, routing and every published value live on the main actor. Work that blocks or runs continuously lives on threads and queues the engine owns. The rules for host apps (what to call from where, which callbacks arrive off the main actor) are in [api.md, Isolation, and what runs off the main actor](api.md#isolation-and-what-runs-off-the-main-actor).

| Owner | Runs on | What it does |
| --- | --- | --- |
| `AetherEngine` facade, `player.clock`, `diagnostics` | Main actor | Load and routing, transport, published state, Now Playing. |
| `HLSSegmentProducer` (native) | Its own thread, `AetherEngine.HLSSegmentProducer.pump` | Demux loop: reads packets, cuts and muxes segments into the cache. |
| `HLSLocalServer` (native) | An accept thread plus one thread per connection | Serves the playlists and segments to AVPlayer. |
| `SoftwarePlaybackHost` (software) | Serial queues `engine.sw.demux` (read loop), `engine.sw.feed` (live DVR feeder), `engine.sw.seek` (demuxer repositioning) | Reads, decodes and feeds the renderers. |
| `SoftwarePacketReadAhead` (software VOD) | Its own thread, with a priority that changes inside the loop | Fills the compressed packet cache (compressed packets read ahead of the decoder). See [Producer thread priority](architecture-software.md#producer-thread-priority). |
| `AudioPlaybackHost` (audio-only) | Serial queue `engine.audio.demux` | Demux and decode loop. |
| `AVIOReader`, held connections, prewarm | Their own serial URLSession delegate queues | Deliver source bytes. See [Byte-reader callback scheduling](#byte-reader-callback-scheduling). |
| Blocking engine tasks | `BlockingExecutor` on GCD's global queues | Demuxer opens, FIFO writes, joins. See [Blocking work and the cooperative pool](#blocking-work-and-the-cooperative-pool). |
| Bitmap subtitle OCR, AVFoundation diagnostic reads, audio tap reader | Dedicated threads | See [Subtitle recognition scheduling](#subtitle-recognition-scheduling), [Item diagnostics](architecture-native.md#item-diagnostics), [Audio tap](architecture-software.md#audio-tap). |
| `LiveRecordingWriter` | Its own utility queue | Writes the recording file. See [Live recording](architecture-native.md#live-recording). |

### Byte-reader callback scheduling

Three components fetch source bytes over URLSession:

- the AVIO reader (`AVIOReader`),
- the held HTTP transport (connections the engine keeps open across requests),
- the prewarm fetcher (which fetches the opening bytes of the next source before it is loaded).

Each uses its own serial URLSession delegate queue at user-initiated QoS. Held transport work also runs at user-initiated QoS.

**Why the queues are explicit.** These callbacks deliver playback bytes. They also release the origin-request tickets (the engine's per-origin request slots) that foreground demux threads wait for. A thread blocked on a semaphore cannot pass its priority to an implicit utility-QoS callback queue, so that queue would run late.

**Ticket release.**

- Finite AVIO requests release their ticket in the completion callback, before the waiting caller resumes to process the result.
- A lock-guarded lease makes that release idempotent against cancellation, early return and deallocation.
- Refusal responses are charged to the origin before its slot goes to another reader.
- Persistent and prewarm callbacks already return their tickets at completion.

What stays the same: per-origin caps, FIFO ordering, pacing, cancellation drains, and the timeout and overcommit policy. Each session keeps its own serial callback ordering.

**QoS is not a deadline.** A VOD segment already in the cache can still cross the slow-serve threshold while its serving thread is delayed. Its early chunked header (the response header sent before the body is ready) is still valid: the response carries the same cached bytes, and the notification alone does not restart the producer.

### Blocking work and the cooperative pool

**Rule:** engine code that blocks its thread never runs on the Swift cooperative pool. Examples: a demuxer open or packet read, a FIFO write under backpressure, a `close()` that joins a pump, a `waitForFinish`.

**Why.** The pool has one thread per core and does not grow. Each blocked job takes one core's worth of async work away from the whole process, including the host app.

**How.** Create a detached engine task with `BlockingWork.detached` (`BlockingWork.swift`), never `Task.detached`.

- The task prefers `BlockingExecutor`, which runs its jobs on GCD's global queues. GCD adds a thread when one blocks.
- Otherwise the task behaves like any detached task: it awaits, hops to the main actor, and can be cancelled.
- **Below iOS / tvOS 18 and macOS 15 there is no task executor.** The task runs on the pool like a plain `Task.detached`, as every engine task did before this rule.
- **Its priority is fixed when it is enqueued.** The job lands on the global queue of that QoS, and a caller that awaits it later does not raise it, unlike a plain `Task.detached`. So work a caller waits for gets the caller's priority. The software host's load waited 11.7 s on a `.utility` packet cache setup in a busy test run, and 4.4 s at `.userInitiated`.
- `BlockingWorkTests` pins both halves, and a test fails the build if a `Task.detached` comes back into `Sources/AetherEngine`.

**Testing it.** `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` narrows the pool to one thread and reproduces pool exhaustion on any Mac. The full suite has to pass under it. How CI found the problem: [measurements.md, Cooperative pool exhaustion on CI](measurements.md#cooperative-pool-exhaustion-on-ci).

**HTTP/1.1 body reads.** Persistent HTTP/1.1 body reads inherit the caller's isolation through the isolated parameter of `PersistentHTTP1Connection.readChunk`. The reason: the framing can own a mutable chunked-body decoder, and only one consumer may use it. So a read from a cancellation handler must not send that state to another executor. Cancellation still abandons the body through its existing drain-or-close path.

### Closing the old source before the next open

**Rule:** a load opens its source only after the main source of every session the engine had before is closed. A tuner or an IPTV plan with one allowed connection refuses the second one.

A close waits for the read it interrupts, so it can take a while. Where it runs depends on who ends the session:

| What ends the session | Software and audio-only route | Native route |
| --- | --- | --- |
| A `load()` that replaces it, or a rebuild by URL | in the background | in the background |
| `stop()`, a background teardown, a load cancelled by its caller | on the main actor, that session's source is closed when the call returns, its cancelled request may end a moment later | in the background |
| A rebuild on a custom reader, or a load of the reader that is already playing | on the main actor, because the same reader is opened again | in the background |

A custom reader closes after the demuxer that reads from it on the software and audio-only route, on the same thread. On the native route its `close()` always comes on the main actor, usually before the demuxer's: it ends the read the session may be parked in. A custom reader that is replaced while its source is still opening closes on the main actor on every route.

`SourceCloseGate` holds the closes that are still running, one gate per engine. The next load waits for them without holding the main actor, right before its first request.

- **Closed means every request has ended.** `close()` only asks URLSession to cancel, and the end comes later on another thread. So an HTTP source, and the engine's live playlist reader, count as closed once URLSession has reported the end of every request they started (`OpenRequests`). What the server makes of it is out of reach: one that needs a moment to notice that its client has left can still refuse the next request.
- **A source that was still opening counts too.** Its superseded load closes it on the way out, and the newer load waits for that. The same goes for a native session that was reopening its source: the reopen closes the connection it was bringing up. And for a load or a rebuild that opens its URL itself, because its probe failed or a rebuild has none (`openingDemuxers`).
- **A load or rebuild that failed counts as well** (`abandonedDemuxers`). Its source closes in the background, and the host's next load, often a retry, waits for it. When the engine itself goes on to another route inside the same load, that does not wait.
- **`stop()` then `load()`** waits the same way for whatever an earlier zap or the native route left closing. `stop()` itself does not wait for those: right after a zap it can return while the channel before is still closing.
- **A superseded load** that waits here ends at once with `CancellationError`.
- **A close that hangs** is waited for at most 5 s, counted from its start, or for a failed load from the next `load()` or `stop()`. Device sleep does not count, but time the app is suspended on a device that stays awake does. The engine then logs it and opens anyway, and no later load waits for it. A normal close takes milliseconds, and the longest wait inside a teardown is the 3 s a producer gets to finish. So a native zap away from a stuck producer can wait about 3 s.

**Not covered.** Only a session's main source (with its separate audio source, if it has one) is waited for. These close on their own:

- the source of a preloaded next item (`preloadNext`), which needs a second connection to exist at all
- side connections: scrub frame extractors, the subtitle prefetch, the I-frame side reader, the source prewarm
- a load that reroutes itself, between its probe and the route it moves to
- sources AVPlayer opens itself: `nativeRemoteHLS` and audio it decodes
- another `AetherEngine` instance in the same app: each waits for its own sources only
- the last request of other readers. A custom `IOReader`, a disc image over HTTP, DASH and an on-demand HLS playlist count as closed when their `close()` returns

A parked session holds files and no connection.

**Log lines.** Each ended session writes `teardown: main actor held N ms (route=…, final=…)`, and a load that had to wait writes `load waited N ms`. Numbers: [measurements.md, Main-actor time of a teardown](measurements.md#main-actor-time-of-a-teardown).

### Subtitle recognition scheduling

Bitmap subtitles (subtitles stored as images) are turned into text by OCR. Each image's recognition is awaited on a dedicated utility thread.

- `VNImageRequestHandler.perform` blocks while Vision works. Called directly from a Swift task, even `Task.detached`, it can exhaust the cooperative executor. So the embedded and sidecar OCR workers suspend during recognition instead of holding that executor.
- One process-wide admission slot stays taken until the native call actually returns, including after cancellation. Cancelled callers still waiting in the queue leave without starting another thread.
- The overlay's text reader (`recognizesBitmapSubtitleText`, AE#1114) goes through the same slot, so it never runs Vision next to the native worker.
- Completed cues stay in the store. An embedded worker cancelled mid-batch invalidates that batch's advanced cursor (its read position), so selecting the track again collects the batch again instead of skipping unfinished cues.

## Dependencies

| Package | License | Purpose |
| --- | --- | --- |
| [FFmpegBuild](https://github.com/superuser404notfound/FFmpegBuild), through [FFmpegBuild-SPM](https://github.com/superuser404notfound/FFmpegBuild-SPM) | LGPL-2.1-or-later | Slim FFmpeg 9.1 (avcodec / avformat / avutil / swresample / swscale / avfilter + zimg) for demux, HLS-fMP4 mux, AudioBridge E-AC-3 / FLAC encode, software-path dav1d decode, and sws_scale YUV → NV12 / P010. avfilter ships a trimmed filter set: zscale + tonemap + colorspace (HDR → SDR still extraction), bwdif + yadif + bwdif_videotoolbox + yadif_videotoolbox + hwupload (software and GPU deinterlacing), bwdecomb_videotoolbox (the `deinterlaceDecomb` opt-in, since FFmpegBuild 4.1.0), and the audio shaping graph (abuffer, abuffersink, aformat, aresample, pan, dialoguenhance, acompressor, alimiter; #923). The dca decoder's `x_heights` option decodes DTS:X height channels (#798). Bundles libzvbi for the DVB teletext decoder (#107). Shipped as dynamically linked frameworks, no GPL components. |
| [LibDovi](https://github.com/superuser404notfound/LibDovi) | MIT / Apache-2.0 | libdovi (the `dolby_vision` crate's C API) for live Dolby Vision Profile 7 to single-layer 8.1 RPU conversion (`dovi_convert_rpu_with_mode`, mode 2), so the Apple TV engages real DV on dual-layer UHD-BD remuxes instead of plain HDR10. The software FEL path uses the same library to read the reshaping and NLQ parameters for the Metal composer and to produce the per-frame 8.1 RPU it attaches as display metadata. The native FEL curve fold writes its polynomial mapping back with `dovi_rpu_set_polynomial_mapping`. Prebuilt xcframework, no Rust at the consumer's build time. |
| [SMBClient](https://github.com/kishikawakatsumi/SMBClient) | MIT | Pure-Swift SMB2 client over `NWConnection`, used only by the opt-in `AetherEngineSMB` product (never linked by the core engine). NTLMv2 / guest, SMB 2.0.2 / 2.1. Replaced AMSMB2/libsmb2, which `EPERM`s on tvOS / iOS. |
| [dav1d](https://code.videolan.org/videolan/dav1d) film grain synthesis, ported | BSD-2-Clause | `AV1FilmGrain.swift` (`AV1FilmGrainTables`) and `AV1FilmGrainShaderSource.swift` port dav1d's grain synthesis (`filmgrain_tmpl.c`, `fg_apply_tmpl.c`) to the CPU tables and the Metal pass of `GPUFrameConverter`, so the GPU route's picture matches dav1d's sample for sample. dav1d's notice is kept in both files. |
| [LibTrueHD](https://github.com/superuser404notfound/LibTrueHD) | MIT, plus Apache-2.0 parts | TrueHD decode for the object-audio bed (`objectAudioRendering`). Static library, linked only with the `TrueHDObjectAudio` trait. See [licensing.md](licensing.md#libtruehd). |
| [Anime4K](https://github.com/bloc97/Anime4K) Upscale, Upscale Denoise, Restore and Restore Soft CNNs (S, M, L), ported | MIT | The line-art scaler's kernels, compiled in as Metal source (`LineArtNetwork+*.swift`), whether or not a host app uses `upscaleScaler = .lineArt`. bloc97's notice is kept in the file. See [licensing.md](licensing.md#anime4k). |
| VideoToolbox | System | Native path video decode (hardware where available, Apple's bundled software dav1d on iOS / macOS). |
| AVFoundation | System | AVPlayer + AVDisplayManager (native path); AVSampleBufferDisplayLayer + AVSampleBufferRenderSynchronizer (software path). |
| CoreMedia | System | Sample descriptions, format-description tagging, CMTimebase. |

## Where to read next

- [architecture-native.md](architecture-native.md): the native AVPlayer route in depth, its variants, backgrounding, Now Playing, source connections and live sources.
- [architecture-software.md](architecture-software.md): the software host in depth, the optional video stages, the audio tap and the packet cache.
- [source-map.md](source-map.md): which file owns what, folder by folder.
- [formats.md](formats.md): which formats play on which route, HDR and Dolby Vision signaling, audio bridging, subtitles.
- [dolby-vision-fel.md](dolby-vision-fel.md): the Dolby Vision Profile 7 FEL stages.
- [api.md](api.md): the host contract for everything on this page.

## Moved sections

These sections now live on other pages. The headings stay here so existing links keep working.

### Native AVPlayer pipeline (default)
Moved to [architecture-native.md, Native AVPlayer pipeline (default)](architecture-native.md#native-avplayer-pipeline-default).

### 2:3 pulldown timing on 24p film
Moved to [architecture-native.md, 2:3 pulldown timing on 24p film](architecture-native.md#23-pulldown-timing-on-24p-film).

### Native route variants
Moved to [architecture-native.md, Native route variants](architecture-native.md#native-route-variants).

### Trick play and scrub stills
Moved to [architecture-native.md, Trick play and scrub stills](architecture-native.md#trick-play-and-scrub-stills).

### Software decoder pipeline
Moved to [architecture-software.md, Software decoder pipeline](architecture-software.md#software-decoder-pipeline).

### Optional video stages
Moved to [architecture-software.md, Optional video stages](architecture-software.md#optional-video-stages).

### Audio routes and object audio
Moved to [architecture-native.md, Audio routes and object audio](architecture-native.md#audio-routes-and-object-audio).

### App backgrounding
Moved to [architecture-native.md, App backgrounding](architecture-native.md#app-backgrounding).

### Now Playing routes
Moved to [architecture-native.md, Now Playing routes](architecture-native.md#now-playing-routes).

### Audio tap (#95)
Moved to [architecture-software.md, Audio tap (#95)](architecture-software.md#audio-tap).

### Source connections
Moved to [architecture-native.md, Source connections](architecture-native.md#source-connections).

### Shared outputs and the display switch
Moved to [architecture-native.md, Shared outputs and the display switch](architecture-native.md#shared-outputs-and-the-display-switch).

### Live sources
Moved to [architecture-native.md, Live sources](architecture-native.md#live-sources).

### Exact overlap after a live source reconnect
Moved to [architecture-native.md, Exact overlap after a live source reconnect](architecture-native.md#exact-overlap-after-a-live-source-reconnect).

### Live replay boundary
Moved to [architecture-native.md, Live replay boundary](architecture-native.md#live-replay-boundary).

### Native video output diagnostics
Moved to [architecture-native.md, Native video output diagnostics](architecture-native.md#native-video-output-diagnostics).

### Software live replay admission and recovery
Moved to [architecture-software.md, Software live replay admission and recovery](architecture-software.md#software-live-replay-admission-and-recovery).

### Software Live without DVR
Moved to [architecture-software.md, Software Live without DVR](architecture-software.md#software-live-without-dvr).

### Live playlist renewal after a longer GOP
Moved to [architecture-native.md, Live playlist renewal after a longer GOP](architecture-native.md#live-playlist-renewal-after-a-longer-gop).

### Live recording
Moved to [architecture-native.md, Live recording](architecture-native.md#live-recording).

### Software VOD compressed packet cache
Moved to [architecture-software.md, Software VOD compressed packet cache](architecture-software.md#software-vod-compressed-packet-cache).

### Storage
Moved to [architecture-software.md, Storage](architecture-software.md#storage).

### Limits
Moved to [architecture-software.md, Limits](architecture-software.md#limits).

### Coverage frontier
Moved to [architecture-software.md, Coverage frontier](architecture-software.md#coverage-frontier).

### Seeks
Moved to [architecture-software.md, Seeks](architecture-software.md#seeks).

### What hosts see
Moved to [architecture-software.md, What hosts see](architecture-software.md#what-hosts-see).

### Producer thread priority
Moved to [architecture-software.md, Producer thread priority](architecture-software.md#producer-thread-priority).

### Tests
Moved to [architecture-software.md, Tests](architecture-software.md#tests).

### SwiftUI `Menu` in custom player chrome
Moved to [guide.md, SwiftUI `Menu` in custom player controls](guide.md#swiftui-menu-in-custom-player-controls).

### Source map
Moved to [source-map.md, Source map](source-map.md).

### Top level
Moved to [source-map.md, Top level](source-map.md#top-level).

### `Audio/`
Moved to [source-map.md, `Audio/`](source-map.md#audio).

### `Decoder/`
Moved to [source-map.md, `Decoder/`](source-map.md#decoder).

### `Demuxer/`
Moved to [source-map.md, `Demuxer/`](source-map.md#demuxer).

### `Diagnostics/`
Moved to [source-map.md, `Diagnostics/`](source-map.md#diagnostics).

### `Disc/`
Moved to [source-map.md, `Disc/`](source-map.md#disc).

### `Display/`
Moved to [source-map.md, `Display/`](source-map.md#display).

### `FrameExtractor/`
Moved to [source-map.md, `FrameExtractor/`](source-map.md#frameextractor).

### `IO/`
Moved to [source-map.md, `IO/`](source-map.md#io).

### `Native/`
Moved to [source-map.md, `Native/`](source-map.md#native).

### `Network/`
Moved to [source-map.md, `Network/`](source-map.md#network).

### `Recording/`
Moved to [source-map.md, `Recording/`](source-map.md#recording).

### `Renderer/`
Moved to [source-map.md, `Renderer/`](source-map.md#renderer).

### `Subtitles/`
Moved to [source-map.md, `Subtitles/`](source-map.md#subtitles).

### `Video/`
Moved to [source-map.md, `Video/`](source-map.md#video).

### `View/`
Moved to [source-map.md, `View/`](source-map.md#view).

### `Sources/AetherEngineSMB/`
Moved to [source-map.md, `Sources/AetherEngineSMB/`](source-map.md#sourcesaetherenginesmb).

### `Sources/aetherctl/`
Moved to [source-map.md, `Sources/aetherctl/`](source-map.md#sourcesaetherctl).

### Segment plan

Moved to [Segment plan](architecture-native.md#segment-plan).

### Cutting segments at runtime

Moved to [Cutting segments at runtime](architecture-native.md#cutting-segments-at-runtime).

### AVC configuration changes

Moved to [AVC configuration changes](architecture-native.md#avc-configuration-changes).

### Restarts keep the same timeline

Moved to [Restarts keep the same timeline](architecture-native.md#restarts-keep-the-same-timeline).

### Constant-rate frame grid

Moved to [Constant-rate frame grid](architecture-native.md#constant-rate-frame-grid).

### Seeks and the segment cache

Moved to [Seeks and the segment cache](architecture-native.md#seeks-and-the-segment-cache).

### Seek deadline and recovery

Moved to [Seek deadline and recovery](architecture-native.md#seek-deadline-and-recovery).

### Seek events

Moved to [Seek events](architecture-native.md#seek-events).

### Restart latency diagnostics

Moved to [Restart latency diagnostics](architecture-native.md#restart-latency-diagnostics).

### Keeping AVPlayer from timing out (#93 round 3)

Moved to [Keeping AVPlayer from timing out](architecture-native.md#keeping-avplayer-from-timing-out).

### End-of-item recovery

Moved to [End-of-item recovery](architecture-native.md#end-of-item-recovery).

### Item diagnostics

Moved to [Item diagnostics](architecture-native.md#item-diagnostics).

### VP9 hardware decode

Moved to [VP9 hardware decode](architecture-software.md#vp9-hardware-decode).

### VideoToolbox output metadata

Moved to [VideoToolbox output metadata](architecture-software.md#videotoolbox-output-metadata).

### Clock and transport

Moved to [Clock and transport](architecture-software.md#clock-and-transport).

### Audio channel layout and timestamps

Moved to [Audio channel layout and timestamps](architecture-software.md#audio-channel-layout-and-timestamps).

### Live audio look-ahead and edge rebuffer

Moved to [Live audio look-ahead and edge rebuffer](architecture-software.md#live-audio-look-ahead-and-edge-rebuffer).

### Software renderer retirement

Moved to [Software renderer retirement](architecture-software.md#software-renderer-retirement).

### Low-resolution upscaling (#846, AE#1039)

Moved to [Low-resolution upscaling](architecture-software.md#low-resolution-upscaling).

### Dolby Vision Profile 7 FEL

Moved to [Dolby Vision Profile 7 FEL](architecture-software.md#dolby-vision-profile-7-fel).

### Background audio (iOS)

Moved to [Background audio (iOS)](architecture-native.md#background-audio-ios).

### Paused-background grace window (iOS, #127)

Moved to [Paused-background grace window (iOS)](architecture-native.md#paused-background-grace-window-ios).

### What a teardown hands the reload that follows it (#357)

Moved to [What a teardown hands the reload that follows it](architecture-native.md#what-a-teardown-hands-the-reload-that-follows-it).

### Keeping the native host across a teardown

Moved to [Keeping the native host across a teardown](architecture-native.md#keeping-the-native-host-across-a-teardown).

### Where the audio comes from

Moved to [Where the audio comes from](architecture-software.md#where-the-audio-comes-from).

### Lifecycle

Moved to [Lifecycle](architecture-software.md#lifecycle).

### Release window and memory

Moved to [Release window and memory](architecture-software.md#release-window-and-memory).

### `Audio/Shaping/`

Moved to [Audio/Shaping/](source-map.md#audioshaping).

### `Audio/Spatial/`

Moved to [Audio/Spatial/](source-map.md#audiospatial).

### `Audio/Tap/`

Moved to [Audio/Tap/](source-map.md#audiotap).

### `IO/DASH/`

Moved to [IO/DASH/](source-map.md#iodash).

### `IO/HLSIngest/`

Moved to [IO/HLSIngest/](source-map.md#iohlsingest).

### `Video/FelCurves/`

Moved to [Video/FelCurves/](source-map.md#videofelcurves).

### `Video/Metal/`

Moved to [Video/Metal/](source-map.md#videometal).

