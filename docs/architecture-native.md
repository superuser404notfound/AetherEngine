# Architecture: the native route

The native route is the default for video. The engine reads the source file, repackages its streams as HLS with fragmented MP4 segments, serves that from a local HTTP server, and lets `AVPlayer` decode and present it. Apple's stack does all the decoding.

This page covers that route in depth, plus the parts of a session that sit around it: timestamp repairs for broken files, other ways a source reaches AVPlayer (remote HLS, HLS ingest, DASH), trick play, subtitles, audio routes, backgrounding, Now Playing, source connections, shared outputs and live sources.

Start with the overview in [architecture.md](architecture.md). The other route, the **software host** (the engine decodes with FFmpeg and renders the frames itself), has its own page: [architecture-software.md](architecture-software.md).

**Terms used throughout this page:**

| Term | Meaning |
| --- | --- |
| demux / remux | Split a container (MKV, MP4, MPEG-TS) into its compressed audio and video streams / write those streams into another container without re-encoding. |
| loopback | The engine's local HTTP server on `127.0.0.1`, and the route that plays through it. |
| producer | `HLSSegmentProducer`, the loop that reads packets from the demuxer and writes HLS segments. |
| pump | The producer's source-reading loop. It "parks" (pauses reading) once it is far enough ahead of the playhead. |
| segment plan | The list of segment boundaries the playlist advertises before any segment exists. |
| PTS / DTS | Presentation and decode timestamp of a compressed picture (what `CMSampleBuffer` calls presentation and decode time). |
| composition offset | PTS minus DTS. It is non-zero when the encoder reorders pictures (B-frames). |
| GOP | Group of pictures: a keyframe and the pictures that depend on it. |
| VOD / live | A finite title with a known duration / a stream that keeps growing. |

Contents:

- [Native AVPlayer pipeline (default)](#native-avplayer-pipeline-default)
  - [Segment plan](#segment-plan) and [cutting segments at runtime](#cutting-segments-at-runtime)
  - [Restarts keep the same timeline](#restarts-keep-the-same-timeline)
  - [Constant-rate frame grid](#constant-rate-frame-grid) and [2:3 pulldown timing](#23-pulldown-timing-on-24p-film)
  - [Seeks and the segment cache](#seeks-and-the-segment-cache), [seek deadline](#seek-deadline-and-recovery), [seek events](#seek-events)
  - [Keeping AVPlayer from timing out](#keeping-avplayer-from-timing-out) and [item diagnostics](#item-diagnostics)
- [Timestamp repairs for broken files](#timestamp-repairs-for-broken-files)
- [Native route variants](#native-route-variants): remote HLS bypass, HLS ingest, MPEG-DASH
- [Trick play and scrub stills](#trick-play-and-scrub-stills)
- [Subtitle cue pipeline](#subtitle-cue-pipeline): harvest, prefetch, PGS ends, holes, landings
- [Audio routes and object audio](#audio-routes-and-object-audio) and [audio route lines](#audio-route-lines)
- [App backgrounding](#app-backgrounding)
- [Now Playing routes](#now-playing-routes)
- [Source connections](#source-connections)
- [Shared outputs and the display switch](#shared-outputs-and-the-display-switch)
- [Live sources](#live-sources): reconnect overlap, replay boundary, playlist renewal, recording

## Native AVPlayer pipeline (default)

The native path works in four steps:

1. libavformat (FFmpeg's container library) demuxes the source.
2. The elementary streams are re-muxed on the fly into HLS-fMP4 (HLS with fragmented MP4 segments).
3. A local HTTP server on an ephemeral port serves them. The player is handed `127.0.0.1:<port>/<session-token>/...`.
4. `AVPlayer` plays that playlist. Apple's stack does all decode, all HDR / Dolby Vision signaling over HDMI, and all audio routing.

The server listens on all interfaces so an AirPlay receiver can reach it over the LAN. It is protected by:

- a per-session path token,
- a cap of 32 connections, 24 of them for non-loopback peers,
- a 10 s head deadline for unauthenticated connections.

This path handles the codecs AVPlayer's HLS-fMP4 pipeline reliably accepts:

- HEVC,
- progressive H.264,
- AV1, on devices with a hardware AV1 decoder, except Apple TV (AE#1144: the native route shows a black picture there, so tvOS plays AV1 with dav1d).

Interlaced H.264 goes to the software path, which can deinterlace it (#107). The exception is an AirPlay receiver that shows video: then it stays here, and field-coded frames are joined into one sample each (`H264FieldPairJoiner`, AE#1070). Atmos passthrough, the Dolby Vision (DV) HDMI handshake, and HDR10 / HDR10+ tone-mapping by the system all live on this path.

### The transcode route

With `LoadOptions.transcodesVideoForAirPlayReceiver` on and a video receiver on the wireless AirPlay route, this path also serves what it otherwise refuses: everything the routing sends to the software host for its codec or its interlace, and AV1 wherever it was routed. The software host draws into a local layer, so without this the receiver plays the sound of a picture it never gets.

- **Where it sits.** `VideoTranscodeStage` stands between the Demuxer and the pump of `HLSSegmentProducer`, where `H264FieldPairJoiner` stands for field-coded H.264. Video packets go in as the source's codec and come out as the encoder's; everything downstream (the muxer, the cache, the playlists, the AirPlay hand-off) is the path's own.
- **Decode.** `SoftwareVideoDecoder`, the decoder of the software host, with the host's `deinterlaceMode` and `deinterlaceFieldRate`: the GPU deinterlacer at field rate puts out one frame a field, the software one one a frame. Inverse telecine stays off on this route.
- **Encode.** `VideoTranscoder`, one hardware `VTCompressionSession` for the session, shared by every producer so they all emit samples for one `init.mp4`. HEVC Main, Main10 for a 10-bit or HDR source with its colour tags and HDR10 static metadata, H.264 High as the rung below for SDR. No frame reordering, so `dts == pts`.
- **Segments.** Any frame can be a keyframe, so the plan is the uniform 4 s grid and the stage forces a keyframe on the first frame that reaches each boundary. It decides that with a copy of the producer's own `VODSegmentCutter`, fed the timestamps the producer will see.
- **Seeks.** A restart seeks to the keyframe before its target, decodes up to it, and encodes from the target on; the first frame out is a keyframe.
- **Encoder.** Not in real time: the producer runs ahead of the playhead, and a real-time encoder may drop the frame forced as a segment's keyframe. Whether the hardware encoder takes the source is asked with the exact configuration the session will open, and only while a receiver holds the route.
- **Encoder loss.** The system invalidates the compression session when the app goes to the background (measured on an iPhone 18 Pro Max, iOS 27.2.1) or loses its media services. `VideoTranscoder` builds a new one with the same configuration record and goes on from a keyframe. A replacement can be dead too while the system is still resetting, so it is made up to three times, 0.25 s apart, before the session fails. The invalidation arrives either as the submit's status or only in the frame's handler (macOS 27.2.1 takes every frame with noErr and fails each one there), and both trigger the rebuild.
- **Bounds.** The stage is pulled by the pump, which parks at the forward window like any producer, so the encoder runs as far ahead of the playhead as a remux does and then idles. At most `VideoTranscoder.maxFramesInFlight` decoded frames wait on the encoder.
- **What is absent.** The I-frame rendition and the scrub stills read the source's own keyframes, so a transcoded session has neither.
- **Which codec.** Nothing reports what a receiver decodes. `AirPlayTranscodeDecision` offers HEVC, a watchdog remembers a receiver whose clock never ran on it, and the next decision offers that receiver H.264 (SDR only), then nothing: the source plays on the software host, with the picture on this device (AE#1543). The watchdog is armed when a load or a rebuild settles on a receiver, paused or playing, and when a session that started on the device goes onto one by an item swap. It counts playback since the last seek or play, so a seek or a pause is never read as a refusal, and it gives no verdict on an item that failed on this side. A rebuild carries the codec on only while the route still applies; one the receiver has refused since goes to the software host instead. A first refusal lapses after ten minutes and a start on a codec takes its refusal away, so a receiver that was only slow is offered the codec again; a second refusal stays for the process.

Not taken for a live or forward-only source, `preferredDecodePath = .software`, the dual-layer, stereo, upscale and picture-processing routes, a Dolby Vision source without a base layer, or a device without a hardware encoder for the format. Interlaced H.264 then keeps the AE#1070 route above.

```
Source URL ──► Demuxer ──► [FelCurveLookahead] ──► HLSSegmentProducer ──► SegmentCache
                            (opt-in FEL fold)        (+ AudioBridge for          │
                                                      audio AVPlayer can't take) ▼
                                                                         VideoSegmentProvider
                                                                                 │
                                                                                 ▼
                                                                          HLSLocalServer
                                                                                 │
                                                                                 ▼
                                                                             AVPlayer
                                                                                 │
                                                                                 ├─► VideoToolbox (HW decode)
                                                                                 └─► AVR / speakers (Atmos via MAT 2.0)
```

What the boxes do:

- `HLSSegmentProducer` (the producer) writes the segments into `SegmentCache`. Its `AudioBridge` re-encodes audio AVPlayer cannot take.
- `VideoSegmentProvider` answers the server's requests from the cache. When a request falls outside the cache, it restarts the producer there.
- `HLSLocalServer` is the loopback HTTP server.

Two optional stages plug into this chain: the [Dolby Vision FEL stages](architecture-software.md#dolby-vision-profile-7-fel) (FEL is the full enhancement layer of a Dolby Vision profile 7 disc; the "fold" moves its brightness effect into the Dolby Vision metadata so AVPlayer can play the base layer alone) and the [object-audio render](#audio-routes-and-object-audio). The AVPlayer-output FEL route also taps the producer's reads. On the output side, Atmos reaches the receiver wrapped in MAT 2.0 (Dolby's container for sending Atmos over HDMI).

**Why HLS-fMP4 instead of handing `AVPlayer` the source URL.** HLS-fMP4 is the most permissive input AVPlayer has.

- AVPlayer's progressive-download path does not accept arbitrary MKV containers.
- Even for MP4 it is brittle around Dolby Vision sample-description quirks and EAC3 `dec3` box variants.
- libavformat's `hls` muxer produces bytes identical to `ffmpeg -f hls -hls_segment_type fmp4`, which is what Apple's HLS spec is defined against.

### Segment plan

A VOD playlist lists every segment before any of them exists, so the engine must know every boundary up front. These boundaries come from a keyframe-aligned plan built in `HLSVideoEngine+SegmentPlanning.swift`. It mirrors the `hls` muxer's cut rule: segment N ends at the first IRAP (a random-access keyframe) at or after `(N+1) * targetSegmentDuration`. The target is 4 s, or what the load asked for with `LoadOptions.vodSegmentDuration` (see [A shorter cut](#a-shorter-cut-opt-in)).

The plan needs the source's keyframe positions, read from the container's keyframe index:

- **MP4 / MOV, AVI:** the index is read at open (the MP4 `stss` sync-sample table, the AVI `idx1`).
- **MKV / WebM, ASF:** the demuxer reads its index on the first seek, so a cue prewarm runs: a bounded seek just past the first indexed keyframe, or past zero when none is indexed yet (`cuePrewarmTargetSeconds`, 1 ms), that loads Matroska Cues stored after the clusters, or the ASF simple index. The seek lands in the head the open already read without falling below entry 0 on delayed-start titles. A seek to the middle cost a read there, and with no Cues a linear scan up to the 10 s cap.
- **The duration is read again after the prewarm.** A Matroska file that keeps the timestamps of a longer source can declare its end timestamp as its Duration (ffmpeg does, mkvmerge writes the span). The loaded Cues tell the two apart, and where they cannot (one keyframe, or no Cues) the last Cluster in the file does, so the plan takes `duration` after the prewarm and that tail read, not before it (AE#1236, [formats › Files with broken timestamps](formats.md#files-with-broken-timestamps-or-bitstreams)).
- **A track that doesn't play can't lengthen the plan.** The container's duration is its longest track's. Take a 49-minute film with a 58-minute second audio track: its complete index ends nine minutes short, so the tail check below rejects it, and the uniform plan lists segments past the last frame. `playedTracksDuration` uses the longer of the video and the chosen audio track, from the Matroska `DURATION` tags or the MP4 media headers. ffmpeg writes a track's end timestamp into that tag, so for its files a late start is subtracted. All of this has to hold, or the container's duration stays:
  - The source can seek.
  - The chosen audio starts within 0.5 s of the video (`playedTracksStartToleranceSeconds`).
  - The index fails the checks below against the container's duration, and passes them against the shorter one.
  - The index ends before the stated end of the video.
  - A Matroska file whose tracks start more than 0.5 s late was written by ffmpeg and has no mkvmerge statistics tags. Otherwise the tag could be either.

  Choosing the long track rebuilds the session at full length. A duration the host declares still sets `duration`, and the software path still reports the container's.
- **No prewarm** where the seek cannot load an index or would cost too much: a forward-only source (the seek would be a linear read of the producer's only pass, AE#550), a segmented HLS ingest (every reposition refetches a segment, #268), and an MPEG-DASH source (a fragmented MP4 with no `stss`, AE#1075). `cuePrewarmMayRun` holds that rule. `cuePrewarmCanLoadIndex` skips it for every container other than those above, and for a disc title. A Matroska file whose Cues come before the clusters skips it too: its index already reaches to within two segments of the end at open (`keyframeIndexIsCompleteAtOpen`).
- **MPEG-TS / M2TS:** these have no index, so only whatever `avformat_find_stream_info` happened to scan. They get no prewarm: on a remote file the seek was a byte-space binary search that could run to the 10 s cap, and the index it left was still too sparse to trust.

`keyframeIndexIsTrustworthy` runs three checks before trusting that index. If one fails, the engine uses a uniform-stride plan instead (boundaries at even intervals).

| Check | Rule | What it catches |
| --- | --- | --- |
| Gap | The largest gap between consecutive keyframes stays under a cap. | A clustered TS index gaps by thousands of seconds. Trusting it builds a first segment thousands of seconds long, which the `frag_custom` muxer buffers whole in RAM (#64). |
| Coverage | First to last indexed keyframe spans at least one `targetSegmentDuration`. | A remote MKV whose Cues tail read fails. The prewarm loads nothing; only the keyframes seen at open (the first few seconds) survive. Their gaps are tiny, so the gap check passes, but no keyframe reaches the first segment boundary. The plan would collapse into one whole-file segment, from which AVPlayer loads zero tracks (`kFigAssetError_TrackNotFound`, #91). |
| Tail | The coverage reaches within 60 s of the source duration. | A dense index that stops minutes short is a partial index, for example an MKV whose Cues cover only the start of the file or point past EOF. Trusting it cuts a last segment from the final indexed keyframe to the end of the title, which the producer can never finish (PR #703). |

The uniform fallback anchors segment 0 at the content start, so a title that starts late does not advertise empty leading segments.

**Seeking in a Matroska file without Cues (AE#1320).** libavformat parses every cluster from the last index entry it has up to the target, so a resume in the middle read half the file first. The demuxer now finds the place itself (`Demuxer.seekMatroskaByClusterLocked`):

- Every Matroska Cluster starts with its own timestamp. The demuxer guesses a byte offset from the target time, reads on to the next Cluster, and narrows the range until it stands at most 8 s before the target. That is usually one or two reads.
- Where the host asked for few requests (`heldSourceConnection`, or `maxConcurrentSourceRequests = 1`), one seek makes eight such reads at most, usually four or five, since each is a request of its own there (AE#1441). It then reads on from the best Cluster found, which can lie further before the target.
- The producer starts there, and its keyframe gate drops what comes before the segment. A caller that decodes from the landing (the software host, still extraction, the transcode route) gets the last keyframe before the target instead. If finding it takes more than 3 s, the seek lands about 20 s back and drops packets up to the next keyframe. A file whose GOP is longer than the 60 s it looks back starts from the last keyframe it knows.
- The search stops after 15 s, or at the caller's own deadline. A producer seek then starts from the closest cluster found.
- An index that reaches to within 10 s of the target keeps libavformat's own seek, so nothing changes for a file with Cues.

**Declared boundaries come first.** Three sources say where their random-access points are, and the plan is cut on those instead of on the index (`buildSegmentedSourcePlan`):

- **HLS VOD ingest:** the playlist's segment starts, summed from `EXTINF` (#268).
- **MPEG-DASH:** the video `sidx`, which marks each subsegment that starts with a SAP (a random-access point) and gives its time (AE#1075). Only SAP types 1 and 2 count (closed GOP). If one subsegment lacks such a SAP, the source declares nothing and the plan falls back as above.
- **Fragmented MP4 with a lazy index:** the `mfra`'s video random-access points, when they do not agree with the fragments the demuxer has read. When they agree, they stand in for the full index and the keyframe-aligned plan is built from them ([Fragmented MP4 over HTTP](formats.md#fragmented-mp4-over-http)).

Each boundary is pulled up to 0.5 s below its declared time. The declared time and the container timestamp can differ by rounding, and a boundary that lands past its keyframe would open the segment one GOP late.

DASH needs one more rule. In the virtual MP4, an audio subsegment that starts just before a video one is read whole before it, so audio runs ahead of video by up to one audio subsegment. A plan segment shorter than that loses its keyframe: the audio crosses the next boundary first, and the keyframe lands in the following segment. So `coalescedRandomAccessStarts` drops a SAP closer to the previous kept one than the target length, or the longest audio subsegment plus the backoff, whichever is larger. On an irregular-GOP fixture with 4 s audio subsegments, `segverify` found 35 of 35 segments independent this way, 27 of 30 without the rule, and 25 of 40 with the uniform fallback.

#### A shorter cut (opt-in)

`LoadOptions.vodSegmentDuration` moves the cut target of one load between 1 and 4 s. `VODSegmentCut` holds the value and everything that follows from it. The session captures it at construction, so two sessions of one process can differ.

Only the keyframe-aligned plan follows it:

| Plan | Cut |
| --- | --- |
| Keyframe index | The option's. Still never finer than the source's GOP. |
| Uniform grid (no usable index) | 4 s. Its boundaries sit on no known keyframe, and a grid finer than the GOP advertises segments the cutter cannot open (#358). |
| Declared boundaries (HLS ingest, DASH, lazy fragment index) | The source's own, joined up to 4 s where they are coalesced. |
| Video transcode | 4 s, with a keyframe placed on every boundary. |
| Live | `liveJoinProfile`'s. |

The three index checks keep their 4 s measures too, so the option never changes whether an index is trusted.

Two things are sized in segments and have to follow the cut:

- **The fold of short segments.** `collapseShortSegments` folds a planned segment under 1 s into its neighbour, which is meant for the 40 ms segments of a keyframe cluster. At a 1 s cut a source with a keyframe every 0.96 s plans mostly segments of one GOP. Each of them would fold into the one before, and segments of 24 s come out. So the floor is half the cut, and never above 1 s. The last slot still folds under 4 s (AE#169).
- **The cache windows.** The forward window (10 segments) and the backward window (20) stand for 40 s and 80 s. `VODSegmentCut.windowScale` multiplies both, and the 2700 ceiling, by how much finer the plan came out on average. A source whose GOP is longer than the cut gets no extra segments. A `forwardBufferSegments` the host sets is taken as it is.
- **The producer's floor and the scrub window.** The producer may always run 10 segments ahead of the consumer, whatever the disk budget says (`PrefetchDiskBudget.minAheadSegments`), and a served I-frame rendition reads 30 segments on each side of the playhead first (`KeyframeStillLadder.iFrameWindowSegments`). Both are scaled the same way, so they keep their 40 s and two minutes.

### Cutting segments at runtime

Every segment starts on its own random-access point and never depends on the segment before it. So a fresh decode at a boundary (rebuffer recovery) shows no corruption (#92).

A remote playlist can break this. Plex and Emby may list even segment lengths whatever the keyframes do. A restart there goes back to the keyframe before the boundary, so the segment covers its listed start and begins up to one picture group early.

The producer follows the plan with `VODSegmentCutter`, a cut in decode order that waits for a keyframe:

- A segment opens only at the IRAP that reaches the next boundary. That IRAP is the segment's first sample.
- Its open-GOP leading pictures (pictures after the keyframe in decode order that display before it) stay with it.
- This matches the live path and the `hls` muxer.

**Audio that is ahead in the file waits for the picture (AE#1319).** Audio goes to a segment by its own time. Some MKVs store it a few hundred milliseconds before the picture it belongs to. It used to open the next segment, and the last pictures of the previous GOP then landed in it, before the keyframe. The producer now holds such audio (`heldAudio`) until one of these happens:

- the keyframe opens the segment,
- the video passes the boundary without a keyframe,
- the audio is more than 4 s ahead (`heldAudioMaxLeadSeconds`), as in a file that ends in sound without picture.

In the last two cases a segment can still open on another picture. The placement reading allows for that, because it goes by the segment's first video sample, whatever kind it is. Live and sequential sources do not need the wait: their audio follows the video cut. The numbers are in [measurements.md](measurements.md#picture-probe-and-segment-placement-ae418-ae481).

Background: [measurements.md, Segment cutting by decode time](measurements.md#segment-cutting-by-decode-time).

**Both playlists say so.** A VOD media playlist on a keyframe-aligned plan carries `EXT-X-INDEPENDENT-SEGMENTS`, as the master always did. The engine hands AVPlayer the media playlist directly whenever it needs no master (most SDR H.264 films: no HDR, no subtitle or audio rendition). Without the tag there, AVPlayer assumed a segment could depend on the one before it and began every exact seek 1 to 3 segments early, more for a longer GOP. A seek to 60 s on 4 s segments asked seg13 instead of seg15 at a 2 s GOP, and on a 6 Mbit/s link a 4 s GOP file landed in 17 s instead of 7.7 s (AE#1128). A plan without a usable keyframe index (MPEG-TS, a remote MKV whose Cues could not be read, a sequential archive) does not carry it either. Its uniform grid opens a segment at the first keyframe past the boundary, up to a GOP late, so the frames before that keyframe sit in the segment before. Live playlists do not carry it, because a live cut can be forced (an ad seam) and a join starts mid-GOP.

**Which timestamp "reaches" a boundary depends on the container.** The plan's boundaries are the container's own index entries, and containers disagree on what an entry means:

- a mov/mp4 sample table holds decode times,
- a Matroska Cue holds a presentation time.

So the gate compares a packet on the plan's own axis (`PlanBoundaryAxis`, picked from the demuxer's format name). Each mismatch breaks playback:

- **Presentation packet against decode boundaries.** A keyframe could reach boundaries beyond its own by its composition offset (a couple of frames on an ordinary encode, 3 s on a remux with an edit list). That used up plan indices that never opened a segment while the playlist still offered them (#358).
- **Decode packet against presentation boundaries.** No keyframe reaches its own boundary on any Matroska file whose video has composition offsets, which is every MKV with B-frames. The gate never opens on the planned IRAP.

  Audio is routed by boundary, not gated, so audio opens each segment instead. Every segment then begins mid-GOP, about one IRAP below its own first random-access point. AVPlayer does not notice while it decodes straight through the boundaries. The first time it has to start decoding at one, it fails with `CoreMediaErrorDomain -19602`. Where that happens depends on the encode, not on elapsed time (AE#561).

`PlanBoundaryAxisTests` pins this with one HEVC stream muxed into both containers, where only the timestamps differ.

**A folded index reached by playing on.** When damaged bytes take the keyframe at a boundary, the cutter keeps writing the segment before it up to the media after the hole, and the folded index never opens (#358). A request for it straight after its predecessor (`VideoSegmentProvider.foldReanchorContinuesRun`) does not rebuild it there. Re-aiming below the boundary would hand AVPlayer, in the middle of its run, media it had already queued. On an Apple TV the picture absorbed that, and the sound fell to dropouts, then silence. The engine instead seeks to the segment after the one the fold landed in, which starts on its own boundary. A host that does not take the skip (`onSkipPastDamage` unset, as in `aetherctl serve`) keeps the re-anchor. A seek onto a folded index starts a fresh run, so it keeps the re-anchor. See [Damaged stretches in a file](formats.md#damaged-stretches-in-a-file).

### AVC configuration changes

**AVC VOD configuration changes are judged before native muxing.** Some H.264 (AVC) VOD streams change their decoder configuration mid-title. The engine does not rely on a static VOD playlist refreshing an `EXT-X-MAP` (the init segment that carries the configuration) after AVPlayer has already loaded it. Instead, `H264ConfigurationTracker` catches the change before the changed sample reaches the native muxer, and hands the session to the software path.

- **Detection.** It starts from the producer's effective `avcC` (the configuration record in the init segment). It follows length-prefixed SPS/PPS (the parameter sets that describe the stream) in NAL order. Each IDR (an H.264 keyframe) names an SPS, and that SPS is checked against the baseline by its decoder signature (profile through cropping). PPS, VUI and level do not count, because the native decoder takes them in band.
- **Stop.** On a mismatch the pump exits with a typed reason before the changed sample is written. The session keeps the verdict if the pump finishes before its owning load is installed. Producer epoch and load generation checks reject superseded events.
- **Recovery.** The existing `SoftwarePathEscalation` takeover rebuilds the session on the software path, under its normal route and host opt-in constraints. The rebuild starts from the pending user seek or the actual playhead, never from the producer's read-ahead position.

### Restarts keep the same timeline

A restarted producer must write segments on the same media timeline an uninterrupted run would have given them. The loopback server's contract with AVPlayer is "static VOD server", and AVPlayer places fMP4 segments by their `tfdt` (the fragment's base decode time).

Each restart creates a fresh mp4 muxer, and movenc (FFmpeg's MP4 muxer) starts each new instance's timeline at zero by default. Left alone, a restarted segment would carry `tfdt=0` while the playlist places it at its plan offset: a hidden timeline break on every restart. Plain playback hides it, but other consumers break:

- AVKit's legible (subtitle) renderer detaches mid-PiP (Sodalite#32),
- the playhead drifts away from the loaded ranges (#93).

So the engine keeps absolute timestamps:

- The muxer sets `movflags +frag_discont` with `avoid_negative_ts=disabled`, so `tfdt` carries the producer's absolute output timestamps.
- The restart audio gate inherits the session shift (the video shift, rescaled) instead of snapping audio onto the video seam.
- Leading audio at the head of the stream that would map below 0 is dropped, since the muxer no longer absorbs negative timestamps.

The result: a restarted segment is byte-identical to the same segment from an uninterrupted run, except for the per-muxer `mfhd` sequence number. `RestartTimelineContinuityTests` pins this on a committed A/V fixture.

One exception on Matroska sources: the demuxer synthesizes DTS per sample after a seek, which shifts the DTS split and which segment a boundary frame lands in by a frame or two. Presentation timestamps and `tfdt` anchoring still stay the same across restarts.

**Negative timestamps are clamped.** `tfdt` is an `unsigned int(64)`, so with this setting a negative output axis cannot be represented at all. The published first timestamp is therefore clamped at zero (AE#509).

The case this covers: MPEG-TS timestamps are 33-bit and wrap around. When an MPEG-TS's first DTS sits within 60 s of that wrap, libavformat serves every timestamp `2^33` ticks low (`AV_PTS_WRAP_SUB_OFFSET`). Unclamped, a live join there publishes `baseMediaDecodeTime = 2^64 - |dts|` against a playlist starting at 0. AVPlayer then fetches the whole window and places none of it, with no error and no stall.

### Constant-rate frame grid

**The problem.** The video track's output time base (the tick size of its timestamps) is normally the source's, which movenc scales up to at least 10000 (Matroska's 1/1000 becomes 1/16000). That keeps the container's rounding, which hurts on a constant-rate track:

- 23.976 fps on 1 ms ticks reaches AVPlayer as 41 and 42 ms steps.
- At a 59.94 Hz output every second frame sits exactly on a refresh boundary, where half a millisecond of rounding decides which vsync shows it (AE#886).

**The fix.** `CFRFrameGrid` puts the frames on an exact grid (CFR: constant frame rate) for a VOD track when both are true:

- the source tick is 0.1 ms or coarser, and
- the frame rate probes as exactly a standard rate the tick cannot represent.

It then uses a time base with one frame in whole ticks (1/24000 with 1001 ticks for 23.976, 1/24000 with 1000 ticks for 24), anchored at the stream's start time. On the anchored grid, `HLSSegmentProducer` moves each packet whose source-axis PTS lies within one source tick of a grid slot onto that slot (the DTS onto its own slot, never past the PTS), and rescales everything else as before. The producers use the drift band described below instead of that one-tick test.

The grid is derived once per session, before the first producer runs, from the stream's declared rate. So every producer of a session writes the same `init.mp4` timescale, and a restarted segment still matches its continuous twin.

**A track that drifts.** A real track's frame is not always exactly the standard rate's. A Blu-ray remux can run a few hundred-thousandths of a millisecond long per frame, and that adds up to more than one source tick within minutes. Anchored at the stream's start, the grid then loses most of the track's frames:

- They pass through unsnapped, between neighbours that still snap.
- The fragments cut from that mix join a frame apart, so the first frame of a fragment lands on its neighbour and leaves a hole behind it.
- AVPlayer counts no dropped frame. The picture hitches every few seconds.

So each producer checks frames against the track's own band instead of the anchored slot (`CFRFrameGrid.Phase`):

- The first frame of a segment opens the band: its offset from the nearest slot.
- A later frame of the same segment snaps while all snapped frames of the segment stay within two source ticks of each other. Rounding spans one tick, and the drift inside one segment is hundredths of a millisecond.
- A frame outside the band is irregular and keeps its own time.
- A decode time snaps within two source ticks of the band's middle and never widens the band. The muxer's timestamp sanitizer keeps decode times rising.
- Frames keep their own slot numbers, so the output time is still `slot × frame`, exact.

Two guards keep the band from doing harm, because it can move a frame by more than a third of a frame:

- **An irregular keyframe.** The segment's first frame is its keyframe. If the next frame does not fit, the keyframe stood alone, and the band opens once more on that frame. That frame itself keeps its own time if it is more than a source tick from its slot. Without the second opening, one keyframe 6 ms off would take its whole segment off the grid.
- **Order.** A frame only snaps where it stays in presentation order with the segment's recent frames, snapped or not, and moves less than the smallest spacing the segment has shown. The second rule covers frames that have not come yet. Both matter only in a variable-rate stretch whose frames sit closer than three eighths of a frame, which a constant-rate track never has.

The band starts empty at every segment, and the segment's first frame opens it from that segment's own packets.

**A section at another rate (AE#1376).** Some files change rate in the middle, like 29.97 inside a 23.976 track. Five 29.97 frames last as long as four at 23.976, so every fifth frame of the section has the same offset. A band opened there fits those and moved them by up to three eighths of a slot, between four frames that kept their time. So the band has to prove itself:

- When three of the last eight frames miss the band, the segment is running at another rate. The rest of it goes back to the one-tick test, which moves no frame by more than one source tick.
- The segment that follows on starts without a band too. The producer still follows the band there, without placing anything by it.
- A segment that never misses that often gives the next one its band back. An irregular keyframe is allowed for there as well.

An edit or a joined file that shifts the track inside a segment looks the same at first. It costs the rest of that segment and the one after it, both on the one-tick test.

A producer that starts inside such a section does not know that yet and opens a band. In most sections it moves a frame or two at most before it notices. A section only 0.1% off (24 in 23.976, 59.94 in 60) is the slow case, because its frames creep out of the band over a second or two. Measured with 24 in 23.976, 37 frames were moved by 9.5 ms.

**Moving on one slot (AE#1273).** A drifting track crosses half a slot once per drift cycle. Near that point the first frame's rounding alone would decide which of two slots a segment takes, so consecutive segments could flip between them, and each flip puts one fragment's first frame on top of its neighbour. So a segment takes its side from the segment before:

- A band that follows straight on from the previous segment's (within two source ticks of its middle) stays on that slot up to five eighths of a slot.
- Past that it moves on one slot, once per drift cycle. A track that runs slow shows that as one frame step of two frames.
- A track that runs fast loses a slot there. The order check carries the previous segment's last frames (for order only, not for the spacing rule), so no frame lands on the last one that segment wrote. Whichever frame would, keeps its own time between the two slots. If that is the segment's first frame, it stays on the previous slot instead and the next frame takes the short step, because a fragment's first sample must not be left to its own time (see the fragment join below).
- A segment's first frame with no band to follow opens on the nearest slot while it is within three eighths of it. Further out, between three and five eighths, it opens the band on the later slot but keeps its own time, because an irregular keyframe could be what sits there.

What this bounds. A snapped frame sits at most five eighths of a frame (plus two source ticks) from its own time: 10.4 ms at 60 fps, 26 ms at 23.976. Before, the band could only open within three eighths, so for a quarter of every drift cycle a 60 fps track left the grid entirely and went out as 16 and 17 ms steps. At 2 ppm that stretch lasted 35 minutes.

**Restart equality, with two exceptions.** A producer restarted at a segment writes it exactly as the continuous one did, except behind a segment at another rate (above), where the restarted one opens a band and the continuous one has none, and while the continuous producer follows on past three eighths of a slot. In that second case the restarted one has no side to follow and takes the later slot. Its join to the old producer's segments is then one frame long at worst, never two frames on one time. A track that runs fast is restarted on the same slots as its twin, apart from the one frame that takes the short step when the band moves on.

A segment where a restart may pick the other slot is marked in its lineage (`SegmentLineage.gridContested`, set when an edge of its band came within two source ticks of half a slot from its slot, or past it, since rounding moves single frames by up to half a tick). A segment that started without a band is marked as well, because a restarted producer would open one there. A restarted producer never parks in front of a resident run that contains one (AE#1109), and a producer whose own band is contested does not park at all. Otherwise a restart on the later slot could join an earlier producer's segments with two frames on one time.

A third case is 24p film, where the pulldown retimer decides which packets reach the grid, and its window carries history across segments.

**The fragment join.** movenc starts every fragment at the decode time where the previous sample ended, and moves the first sample's presentation time by the same step when its decode time differs. On the grid the previous sample ends one frame after its decode time, so when the band moved on at a cut, the new keyframe was pulled a slot back onto a neighbour (measured, two frames on one time). The producer therefore gives a gridded fragment's first sample that decode time itself (`HLSSegmentProducer.fragmentStartDts`), so its presentation time stays where the grid put it. Decode times stay rising, and the sample's own presentation time is never passed.

The opposite case is a first sample that decodes before the previous one ended. movenc then drops its presentation time and shows the frame at its decode time, on top of a neighbour. A fraction of a millisecond is enough, for example when one decode time took its grid slot and the next one did not. It can happen at every fragment, and a long segment is flushed as several. So `MP4SegmentMuxer` moves such a decode time up to the end of the previous sample (AE#1376).

**When the declared rate is not a standard rate.** Then `SourceFrameRateMeasurement` fits a rate to the times of the first frames, and the load uses that instead (Sodalite#236). An MP4 names those times in its sample table, which is in memory once the file is open, so no packet is read for it. Any other container, and an MP4 with fewer than 48 indexed frames, is measured on the head packets that `find_stream_info` already queued and as many more as it needs (peeked, not consumed). This matters because mkvmerge writes the first frame's duration as a track's DefaultDuration, so film carrying 2:3 pulldown timing declares 20 fps while it runs at 23.976.

### 2:3 pulldown timing on 24p film

**The problem.** Some encodes of soft-telecined DVDs (film stored at 24 fps with flags that tell a player to show it at 59.94 fields per second) keep the film's progressive frames but stamp each with the time its first field would appear on a 59.94 Hz field clock. Frames then last three fields, then two (50 ms, 33 ms), averaging 23.976.

On a 23.976 Hz panel a 33 ms frame can fall between two refreshes and never be shown. Whether it does depends on the vsync phase, which every start and seek re-rolls. The result is a pan that stutters on one pass and plays clean on the next (Sodalite#236).

**The fix.** These frames lie 8 to 17 ms from a grid slot, far past `CFRFrameGrid`'s one-tick tolerance. So on a 24p grid, `PulldownCadenceRetimer` owns every video packet instead:

- It keeps a window of the last 48 packets (decode order) and calls the stretch film when every spacing among them, in presentation order, is two or three fields and they average two and a half. Anything else (true 30p or 60p video, a constant-rate stretch) goes through `CFRFrameGrid.place` unchanged.
- In film, each frame goes to its nearest slot on a 24p grid whose origin follows the film. An edit that drops or repeats a field moves the film one field against the grid; the retimer re-centres on the running mean deviation, so no frame moves more than about one field from its source time.
- A frame only moves where it stays strictly between its neighbours in presentation order, checked against the whole window. Otherwise the grid re-anchors on that frame, or the frame keeps its own time.
- `PulldownCadenceLatch` carries the verdict across the session's producers, so a producer started by a seek retimes from its first frame instead of waiting for its window.

The producer's finish line counts `pulldownRetimed=` next to `onGrid=` and `offGrid=`.

### Seeks and the segment cache

Seeks are demand-driven: `AVPlayer` simply fetches segments at the new position, and the engine serves them.

- If `SegmentCache` holds the segment, the request is a cache hit.
- Otherwise `VideoSegmentProvider` tears the producer down and re-anchors it at the requested index (`restartHandler`, with bursts coalesced by `RestartCoalescer`).

A restart is the expensive path: it re-seeks the demuxer, which is slow on remote sources (#93). Most rules below exist to avoid restarts or keep them cheap.

**VOD cache retention.**

- The cache has a hard window around the target (the segment being played), `[target - backwardWindow, target + forwardWindow]`, that is never evicted.
- For VOD it also keeps already-produced segments outside that window, under a byte budget: 2 GiB, clamped to a quarter of the tmp volume's free capacity. Once full, it evicts the segments farthest from the target first.
- A host can set the byte budget itself with `LoadOptions.sessionCacheByteBudget`. The volume clamp still applies.
- Concurrent sessions share that clamp: each is sized from the free space minus the other sessions' unwritten claims (`RetentionClaims`, #687).
- Because the hard window is never evicted, the budget only bounds the extras around it. That holds by construction as long as the forward window stays at or below the historical 150-segment ceiling (~1.5 GB of 4K HEVC).
- A seek back into the retained span, and the forward march after it, is a pure cache hit with zero producer restarts. Only a seek into never-produced content restarts.
- Live sessions keep a newest-first suffix up to the native DVR retention budget, so the whole advertised DVR window stays resident. Live has no restart handler that could re-produce a deleted segment.

**A cache that outlives its session (opt-in, AE#1095).** With `retainsSessionCacheAfterStop`, the host's `stop()` moves the sealed segments into a parked directory (`ParkedSegmentSession`, one per process in `ParkedSegmentSessionStore`) instead of deleting them. The next session for the same source adopts the ones below the first gap at its start position and starts its producer at that gap. That is the state a session is in after a restart ahead of a playhead that still plays from the cache, so the provider needs no new rule. Six things travel with the files, because the bytes alone do not describe the segments:

- the `EpochAxisTable` below the gap, plus an opening at the start segment, so the fresh item's first placement publishes the axis the bytes carry (without it a source with a 600 s origin reopened at -557 s). On a plan cut on decode times, the item's first placement also adds the distance from the advertised start to the segment's first video sample, normally its keyframe (`adoptedStartLead`, AE#1319). That stays out of the table, because the same segment adds nothing when it is played into;
- each segment's `VideoReach` and the fold counts;
- each segment's `SegmentLineage`, with its held-start offset, the time of its first video sample and its frame times (`SegmentFrameTimes`, AE#1319). Only a producer reports `NativeVideoFrameTime`, and none of this session muxes the adopted span, so each one reports the kept times before its first read, under its own epoch;
- the `SubtitlePacketStore` with its coverage, because the new pump never reads the adopted span;
- the closed captions decoded so far (`ClosedCaptionHarvest`, AE#1380), for the same reason. No packet store holds them;
- the late audio starts whose picture begins below the gap (`HLSSegmentProducer.LateAudioStart`), because no producer of the new session measures them, and a backward seek before the audio needs them to know where it lands.

The key that decides reuse is the URL, the options without the diagnostics label, the session's own derived output configuration (`ParkingOutputConfiguration`) and the segment plan.

Two things keep a Resume of a file without a keyframe index from paying the index work again:

- The candidate is taken before the cue prewarm. When the parked session's prewarm found no usable index (it hit its cap, or the index it left failed `keyframeIndexIsTrustworthy`) and its plan fell back to the uniform stride (`ParkedSegmentSession.UnindexedSource`, the file's byte size and duration), a load of the same file skips the prewarm. On a remote MKV without Cues that was the whole 10 s cap before every Resume, back when the prewarm seeked to the middle.
- A session that adopted segments seeks its first producer on the pump thread (`HLSSegmentProducer.positionBeforeFirstRead`) instead of in `prepare()`. Without an index that seek is a linear read up to the frontier, and the playhead has the adopted span to play meanwhile. A restart that meets the pump still in it takes the wedged-read path (fresh demuxer after 5 s).

**Whole-source prefetch (opt-in).** A forward window larger than that is an explicit host opt-in through `LoadOptions.forwardBufferSegments` (up to 2700 segments, ~3 h, #207). It drops the budget's 2 GiB default cap but keeps the quarter-of-free-space clamp.

The producer parks once the segments it has written ahead of the consumer target fill that budget, and resumes as eviction behind the playhead frees room (`PrefetchDiskBudget`). So an opt-in prefetch follows the disk budget, not the source length.

**A restart below a resident band stops at the band (AE#1109).** A backward seek past the first resident segment restarts the producer there. Once it reaches a resident run it could only reproduce, it parks instead of cutting the run again (`awaitResidentRunHandover`). Without this the forward park never held a whole-source prefetch, because its target sits thousands of segments below the head, and one rewind before a resume point fetched the rest of the title a second time (4.8 GB of a 6.7 GB film in the report).

A segment counts toward such a run only when all of this holds:

- An earlier producer wrote it with the same video shift, audio shift and audio delay as this one. The cache records that per segment at adoption (`SegmentLineage`), and a parked session (AE#1095) hands it on with the segments.
- It is not the first segment of its epoch. That one may open below its boundary and has its leading pictures before the keyframe dropped, so the producer cuts it again and parks after it.
- Its lineage is known. A plain `store` carries none.

The run ends at the first hole or at the first segment that does not count. That segment is evicted while the consumer has not asked for it yet, so the consumer misses there and the provider restarts a producer at it, instead of serving it as the continuation of the kept run.

The pump parks only when the run reaches at least 8 segments past its head, or the last plan index (the provider's forward-wait window). When the consumer plays past the run's end, the provider restarts a producer there.

That needs the provider to know where the active producer is. It resets the write front (`resetHighWaterForRestart`) and moves its anchor for every restart it fires. A restart the engine fires itself, such as the revive after a read error or a wedge recovery, does both when it runs (`noteEngineRestart`, `performRestart`, AE#1494). A queued one that a newer seek drops moves nothing. Before that, a revive below a deep band kept the dead producer's front, the evicted segment counted as on its way, and playback froze there with the source healthy.

The park lets go only for a gap in those 8 segments that the consumer has not reached yet. The provider waits on the active producer for an index that close to its restart point instead of restarting, so nobody else would fill it. A gap behind the consumer is an eviction behind the playhead, and cutting there would pull the band through a second time.

The reader's open window still drains after the pump parks, a few MB in the measurements. On a 597 MB file resumed at 300 s and rewound to 0, the source traffic after the seek fell from 569 MB to 301 MB, and the 0 to 300 s stretch that had never been fetched is about 298 MB of that.

**A seek onto a resident band moves the producer to the band's gap.** A band left on disk by an earlier producer ends in a gap, and after a seek into it the active producer is still where the viewer was. Two failures followed from that:

- **Forward.** The producer sits below the new target, so no backpressure stops it, and it kept fetching the region the viewer left. The gap was asked for only when AVPlayer reached it, a few seconds before the band ran out, which is less time than one long segment takes to arrive. Playback froze well after the seek had landed.
- **Backward.** The producer restarted at the target and cut the band a second time at link speed, while the band was all there was to play. A band of 8 segments or more kept the old producer instead, which is the forward failure.

Now `VideoSegmentProvider.aimProducerPastResidentTarget` restarts the producer at the first missing segment after the band, in both directions, so the band plays while the gap fills. The restart:

- Starts after the band, so nothing on disk is fetched again.
- Runs off the thread serving the target, which is served from disk meanwhile.
- Is not published as a seek, because the picture is not moving there.
- Still runs when it was queued behind another restart and the consumer has meanwhile reached the gap (a band served from disk is read in moments). It also runs while the consumer waits on a segment up to 8 past the gap that is not on disk, because the serve path waits on the queued restart for that window.
- Is dropped when a newer restart has taken over or the consumer has jumped off the band. The producer's restart point then goes back to the last restart that actually ran, never to another queued one. A jump decided while it was queued read that point as the producer's march, so it is decided again.
- Is skipped when the active producer's march reaches the gap, when the band reaches the end of the title, and on live and sequential origins. A march that reaches the gap covers a short skip inside the producer's own output, and the Continuous-Audio handover refetch about 7 to 10 segments back into what the pump is still writing, where a restart re-arms the FLAC bridge and glitches the audio. While a restart runs, the engine has no producer installed, so the one being started counts as sitting at its restart point. A second jump onto the same band therefore does not queue a second restart at the same gap.
- Is skipped when the gap is an index a pump folded away (#358). Rebuilding it is what the fold path avoids: the consumer playing on into it is moved past the damage instead.

The seek-deadline check (`activeMarchCovers`) counts a resident target whose band reaches the producer's restart point as covered, so a slow landing on such a target does not re-anchor the producer back onto the band. It counts only while a producer really is at that point or on its way there (installed there, restarting, or a gap restart queued for it). A restart the engine fires on its own does not move the provider's restart point.

Measured with `aetherctl play` on a 300 s 1080p file at 15 Mbps with 10 s GOPs, through `Scripts/slowrange.py` at 22 Mbps and 100 ms:

| Seeks | Band | Before | After |
|---|---|---|---|
| Start 120 s, to 30 s, forward to 120 s | resident through 170 s | landed in 0.2 s, then froze 30 s at 169.9 s | no stall, about 60 s buffered ahead at 170 s |
| Start 120 s, to 250 s, back to 120 s | resident through 190 s | band fetched again (126 MB), buffered edge stuck at 190 s for 55 s, lead down to 11 s | no refetch, buffered edge 190 s to 230 s in the next 35 s, lead about 80 s |

**Stopping the previous producer.** A restart interrupts an outstanding source read before waiting for the producer to stop. It clears the interrupt after the wait so the new producer can use the same reader.

**Where a restart seeks.** A non-disc VOD restart seeks to the exact IRAP stored in the segment plan, on the video stream's own timestamp axis, with that timestamp as the lower bound. A seek on the global time axis can land a whole GOP earlier on multi-stream MP4, and the producer then has to read forward to the IRAP, which is a long remote read (#191). Disc plans use folded multi-clip timestamps (one timeline across several clip files) and keep the global-time seek.

**Restarts on a slow link.** These rules keep a slow remote source from turning one restart into many (#93):

- A fetch waiting on an in-flight restart follows that restart's progress instead of burning a fixed retry budget into a 503. It never re-fires a restart at its own stale index.
- The fresh reopen after a wedged restart skips `find_stream_info`, because the session already holds saved codec configs and the segment plan.
- Lazy native subtitle readers wait while a restart runs.
- A native subtitle reader that fails mid-read (a transport error, not EOF) restarts under the same budget as the forward prefetcher (#231). Only a real EOF marks a whole-program store finished. When the budget runs out the store is marked failed and serves what it has, so a truncated file is never taken for a complete one.
- The first producer of a resumed session anchors directly at the resume segment, instead of producing seg0 into an immediate teardown. With `LoadOptions.resumeSnapBackSeconds`, a keyframe-indexed VOD load can move the initial mount (and startup, AirPlay, and subtitle anchors) back to that segment's keyframe when the gap is within the configured tolerance; rebuilds (`reloadAtCurrentPosition`) keep the exact position.
- With nothing in the cache, a request at the producer's anchor or up to 2 segments past it waits for that producer (a cold start). A request below the anchor restarts at once, because a producer never writes below where it was anchored.

**Holes in the cache.** Scrubbing leaves retained bands of segments with gaps between them, inside the cache's stored min/max index range. So an index inside that range is no proof the segment exists. A fetch inside the range waits (2 s) only when the active producer's forward march actually covers the requested index. Otherwise it restarts at once (#129).

The march covers an index from the producer's base up to its write front plus `forwardWaitWindow` (8 segments). Before AE#1217 the window was counted from the base. A producer more than eight segments into its run then disowned the segment it was about to write whenever a retained band sat above it, and restarted itself every nine segments. Each restart was an 8 s `nativeScrub` the host saw as `isSeeking`, ending in a stalled seek. The transcode route met it on every seek back, because its producer is level with the player, but any route with a band above the march and a player that catches up with the front could.

**A short forward jump waits only while the march is faster than a restart (#932, AE#1128).** A request 1 to 8 segments past the producer's front (`forwardWaitWindow`) can either wait for the running producer to get there or restart it at the target. `MarchRateTracker` measures how fast the producer seals segments, and the provider waits only while the march would arrive sooner than a restart costs (3 s until one has been measured in the session).

Before the producer has a rate of its own, the player estimates the wait from the distance between indexed keyframes in bytes and the measured download rate. Bytes the reader already holds ahead of its position are left out, since marching through them costs no download. It restarts if that wait exceeds the last restart cost, with a 1.5 s minimum. Missing offsets or an unknown rate keep the request waiting.

While the request waits, the player reassesses after each segment finishes. A new measurement can still trigger a restart. Before AE#1128 the request held until AVPlayer timed it out and asked again: 5 s of a 14.5 s landing in the report, and 26 s against 18.7 s to land in the repro (`aetherctl play --seek-after`, see the CLI docs).

### Ending the wait after a start or a seek

AVPlayer shows the first frame of a landing and then waits (`AVPlayerWaitingToMinimizeStallsReason`) until it trusts the link. `LoadOptions.vodStartsPromptly` lets the engine end that wait with `playImmediately`. It is off by default.

`NativeAVPlayerHost` owns the player and makes the call. `VODPromptStart` holds the decision, as a value without a player:

- **A landing** is the mount or the last seek the engine issued. It is over when the item rolls, when the engine has ended the wait once, or when the clock is more than 0.75 s away from it. A stall later in playback has no landing, so AVPlayer's own policy answers it.
- **The engine's own swaps and recoveries open none.** An in-place item swap (the #65 and #93 reloads, the readiness gate, the media fallback, the AirPlay hand-over and return) and the AE#287 re-seek end any open landing and leave the wait to AVPlayer. Most of them follow a stall or a failed start, and the AirPlay ones change the route the fill was measured on.
- **The evidence** is 1.5 s of contiguous buffer past the playhead, the same floor as the live join (AE#440), and a fill rate of at least 1.5 times the playing rate. Faster than 1x, the depth scales with the rate too, so 2x asks for 3 s filled at 3x. The rate is read over the whole landing and at least 1 s of growth, because a segment served while it is written arrives in fragments and two of them can land together.
- **A first segment that arrives whole** is read from the landing itself (AE#1312). During the hold AVPlayer asks only for the first segment, and for the second once it rolls. So the buffer jumps from nothing to the first segment's depth (about 4 s) and then stops, and growth after the first media never reaches 1 s. Until it does, the rate counts the media that arrived since the landing opened against the time since then. That time includes the wait for the connection, so it can only read slower than the link is. Media already buffered when the landing opened does not count, so a seek into the buffer shows nothing about the link, and neither does a range update read before the landing.
- **The refusals** are a host that paused, a seek that has not landed, and a premature-end recovery. Readiness is not asked for, unlike the live lever (AE#684): a VOD landing is an exact seek the engine issued, so the depth is measured from a known place before the item is ready. The player's status and wait reason are read from the player in the same main-actor turn as the call, not from the published mirrors, so a pause that came in between is respected.

It is asked on events only: the buffer growing, the status or the wait reason changing, and a seek landing. The session contract carries the option, so the item after an in-place swap still has it for its next seek. Live, `nativeRemoteHLS` and the software path never arm it.

### Seek deadline and recovery

The public `seek(to:)` on the native path waits for AVPlayer's real landing (the first frame shown at the target), so `isSeeking` covers it (#37/#38). The wait is capped at 8 s (#65, #129).

At the deadline the engine sets the published clock to AVPlayer's rendered frame and returns to the caller. It does not stack a second unbounded seek, because repeated source stalls could chain those past 40 s.

After the deadline:

- The original AVPlayer seek stays alive as the recovery intent (`pendingRecoverySeekClockTarget`).
- The producer is re-anchored at the target only when it is really starved. A healthy but slow producer keeps its progress.
- A producer that opened at the target's own segment and is still writing it is waited for as long as source bytes keep arriving, up to four more windows of 4 s (AE#1457). It starts at the segment's keyframe, so AVPlayer shows nothing at the target until it has almost got there, and a restart would fetch the same bytes again.
- The scrub clock is held while the intent is pending, so recovery nudges cannot bounce it (#37).
- A late landing sets the clock from the rendered frame, re-anchors subtitles once, and reconciles transport state afterwards. Both orders of the landing/deadline race on the MainActor are handled.

Transport state is reconciled from live `timeControlStatus`:

- An external AVKit / MediaRemote play or pause issued mid-seek wins.
- A spurious pause during active stall recovery is re-asserted inside the bounded recovery window.
- A paused scrub still lands paused and never restarts playback (#122).

### Seek events

A host can observe a seek in two ways:

- `isSeeking` / `seekTarget` are a **level**: a seek is in flight, and where to.
- `seekEvents` is a **stream** that says what happened to it. It exists because the level's falling edge is ambiguous by design (#38 follow-up).

Every accepted seek emits `.began` and then exactly one of `.landed(renderedTime:)`, `.stalled` or `.superseded`, under the same id. A seek that never reaches a host emits a standalone `.rejected`.

One asymmetry is deliberate: a `.stalled` seek stays alive as recovery intent, so its `.landed` can still arrive minutes later on a source that finally serves the target. No level signal can express that.

Four paths feed the stream:

- **Programmatic seeks** report from their finalize step, so the clock is already at the target when the event fires.
- **Seeks stashed before the session can take them** (#127/#178) hold the level for the whole stash window. The engine publishes their target on `currentTime` optimistically, and a consumer that broadcasts it needs to know nothing has reached it yet. A seek stashed during a rebuild that reopens at its target ends on the item's own roll there and is not carried out again.
- **Remote command and PiP skips** (AE#1088) go through the programmatic path, with origin `.remoteCommand` or `.pictureInPicture`. `SoftwareNowPlayingPolicy.perform` hands the engine the position it computed the target from, and that becomes the event's `departure`.
- **Native AVKit scrubs** end their window when the picture reaches the restarted region, watched on `$renderedTime` and capped at 8 s.

  They do not end when the coalesced producer restart drains. Draining only means the producer is producing at the new index; the picture arrives a fetch and a decode later ([measured](measurements.md#native-scrub-picture-latency)).

  A restart that a programmatic seek itself caused is left to that seek's events, since the restart segment can sit below where the picture ends up.

### Restart latency diagnostics

Restart latency explains itself in the log (#93):

- The "producer restarted" line carries a phase split (`stopWait/reopen/seek/build`).
- A producer's first source read is timed.
- Any single `AVIOReader` read over 2 s emits one `slow read` summary that names where the time went: detour fetches with network time, `connStallTimeout` waits, reconnects, backoff sleeps, bytes dropped by the stale-generation guard, and the generation span.

A slow read with all-zero counters means the wait happened before the read loop.

### Serving a segment while it is written

AVPlayer gets each VOD segment while the producer is still writing it, not after the cut (`LoadOptions.progressiveSegmentDelivery`, on by default since AE#1129).

- The muxer flushes a fragment (a `moof` plus its `mdat`) about every 0.5 s (`HLSSegmentProducer.progressiveFragmentSeconds`). Without the option it holds up to 8 s.
- The producer registers the segment's staging file with the cache as it opens it. The file is only appended to, then renamed as it stands when it is adopted, so a reader always sees a growing prefix of the final segment.
- The loopback server answers with a chunked response and sends each fragment as it lands (`ProgressiveSegmentReader`). It ends at the seal.
- The reader sleeps on the cache until the muxer reports a write, a seal or an abandon (`SegmentCache.noteStagingGrew`), with a 250 ms fallback (`ProgressiveSegmentReader.fallbackWaitSeconds`). It used to poll the file every 20 ms. Each chunk is read into one buffer the reader keeps, not a fresh one per chunk.
- A client that closes its connection mid-segment ends the serve at the reader's next wait, not when the producer seals the segment.
- Accepted connections set `TCP_NODELAY`. A chunk is three sends (size line, bytes, CRLF), and with Nagle's algorithm the small ones waited for the client's delayed ACK of the one before. They set no send timeout: AVPlayer stops reading while its buffer is full, and a timed-out send would end a healthy connection.
- A segment the producer abandons (restart, failed cut, teardown) ends its connection without the final chunk. AVPlayer then asks again instead of taking the partial bytes for a whole segment.
- Each chunk sent counts as fetch activity for the #65 wedge watchdog. Otherwise one long transfer would read as AVPlayer having stopped fetching.

Why it matters: a segment is cut at a keyframe, so its length follows the source's GOP. A file whose first keyframe interval is 10.7 s has a 10.7 s first segment, 11 MB at 8 Mbit/s, and without this AVPlayer showed nothing until all of it had crossed the link. On a fast source the segment is cut before AVPlayer asks and nothing changes.

Cut points do not move, so every segment still opens on its own keyframe and the playlists still declare `EXT-X-INDEPENDENT-SEGMENTS`. Live, the remote HLS bypass and the software path do not use it.

### Keeping AVPlayer from timing out

A request during a restart must never leave AVPlayer waiting in silence (#93). AVPlayer's media watchdog logs `-12889 "No response for media file"` after ~3.5 s without response headers. Holding the connection open does not help, and three strikes fail the item.

So a VOD serve still running at 2 s sends the response headers early: a `200` with `Transfer-Encoding: chunked` (`SlowServeSignal`, armed by `VideoSegmentProvider.mediaSegment(at:onSlow:)`).

- The segment follows as a single chunk when it is ready.
- A serve that finally misses aborts the connection (truncated transfer, AVPlayer retries) instead of sending a cacheable empty 200.
- Fast serves keep the byte-identical `Content-Length` response.

**If the item dies anyway.** `failedToPlayToEndTime` parks the item at rate 0 / `timeControlStatus == .paused`, with `item.status` often still `readyToPlay`. A recovery layer that respects pauses would read that as the viewer pausing and end the session for good. So:

- The host counts end failures on the loopback path (`endFailureCount`).
- A death counts once the item has shown its first frame (a non-zero `presentationSize`), not only after the first `.playing`. The window between the two is real: a host that waits for the display mode switch before calling `play()` can lose the HDMI link there, and before AE#1043 that death belonged to neither the startup watchdogs nor this escalation, so the session sat on a frozen frame forever.
- A death before the first frame does not count. Before AE#1151 it was only logged, so the session sat on a black screen and nothing reached the host. It now goes through the same deferred window: a player that starts playing clears it, one that reached a frame meanwhile counts here, and one still without a frame is decided as a startup failure (the media fallback, the software path, or `.error`), with the error the notification carried.
- The `#35` readiness gate never holds such a death: its poll only sees `item.status == .failed`, and this death leaves the status at `readyToPlay`. While the gate runs, the decision waits for it, because the gate may still replace the item.
- A repeat death of the same item joins the running window instead of restarting it, so a source that dies every few seconds is still decided.
- The engine confirms the death through the same deferred window as the `.failed` KVO. It then reloads the item through the stage-2 chain (the engine's item-reload recovery) with the pause guard bypassed.
- The reload aims at the item's rendered position. An item that died before its first frame reads 0 there, so it aims at the position the session was rebuilt for instead (`itemDeathPosition`). An audio switch whose new item failed used to start the title over (AE#1338).
- `ItemDeathReviveGate` caps this at 3 attempts per dead spot. Playback progress, or a user seek away, restores the budget.
- The fresh item resumes only if the host's play intent says the viewer was playing. A paused title whose item dies (a tvOS screensaver taking the display is one way) is reloaded and stays paused.

**If AVPlayer stalls and stops fetching.** A stall arms a two-stage watchdog (#65, #93). After 6 s with no media fetch (`stallReengageGraceSeconds`), stage 1 nudges AVPlayer with a seek to its own position. After a second silent window, stage 2 replaces the item at that position, because the `-15628` loader poison ignores seeks.

Both stages take the position from the rendered-position mirror, never from `AVPlayer.currentTime()` (AE#422). That getter is a synchronous XPC round trip to the media server, and these stages run on the main actor while that server is the thing not answering. One such read froze a host for 13.3 s.

### Where a producer revive aims

When a VOD pump dies (a read error, a refused credential renewed by the host, a muxer failure, the AE#222 audio moov prime), the engine rebuilds the producer at one spot. `consumerRecoveryTarget()` picks it, in this order:

1. A seek the viewer asked for that never landed.
2. The load's start position, while no frame has rendered yet. AVPlayer was mounted there and asks for a segment near it (AE#1126).
3. AVPlayer's rendered position.

Rule 2 is what keeps a resume. Before the first frame the rendered position is still 0, so a revive during startup used to restart the producer at seg0 while AVPlayer waited for a segment near the resume point. A sequential origin is the exception: its first producer reads from byte 0 anyway, so there is no start position to keep.

### A revive while the source is still down

`BarrenReviveBudget` paces the read-error revives of a source that cannot be reached (AE#1496). A revive opens a fresh demuxer. While the source is down that open fails within milliseconds, the old reader is reused, serves what its window still holds, and fails again. Without a pause every revive was spent in 20 to 80 ms.

A death counts as barren when the session read no byte from its source since the revive before it (`demuxerBytesFetched`). Stored segments are no measure here, because a segment cut again from bytes the reader already held is stored too. A barren death leaves `readErrorReviveGate` alone and waits 2, 4, 8, then 15 s. The stretch ends after 60 s of wall clock, and a revive that rides a whole reconnect ladder of its own uses that up as well. The aim is read when the wait is over, since playback may have gone on from the buffer.

A source that does not count its bytes (a custom reader without `SourceTransferCounting`) keeps the ordinary budget.

A revive is published as a seek only while a seek of the viewer is still pending. Otherwise the picture plays on from what AVPlayer holds, and `isSeeking` would be wrong.

### A stall while AVPlayer waits on the loopback

The stall watchdog (#65, #93) nudges AVPlayer 6 s into a stall with no media fetch and replaces its item 6 s later. That ladder is for a consumer whose loader died (`-15628`), which asks for nothing.

A VOD stall can look the same while AVPlayer is still waiting on us. It asked for a segment, and the producer behind that request is waiting on a source that went quiet. A satellite link handing over (airplane Wi-Fi) goes silent for 10 to 15 s, and `AVIOReader` replaces a silent connection after 20 s. A nudge or a fresh item at 6 or 12 s only throws the request away and asks for the same segment again.

So on VOD the ladder holds while a media request is open on the loopback and its client still reads (`HLSLocalServer.hasWaitingMediaServe`):

- **What holds.** Each rung (stage 1, stage 2, and the stage 2 the wedge re-anchor arms) checks before it acts. Nothing else changes: the fetch count is frozen when a rung gets there, and a progressive chunk counts as a fetch, so the producer has delivered nothing to that request.
- **Waiting means waiting on the producer.** A request counts only while its serve waits for the segment or for the next progressive chunk, never while it writes. A write blocked on a client that stopped reading is the dead loader the ladder exists for.
- **Release.** The hold ends early when a media fetch arrives or the request leaves the loopback (answered, or dropped by its client). The hold is polled once a second. A release is not taken as recovery on its own, since a dead loader's open socket still takes chunks until its send buffer fills. Stage 1 re-watches as it does for fetch activity. Stage 2 watches one more 6 s grace window at a time and stands down only when the player plays or the fetches keep moving (`maxStallWatchPasses`).
- **Cap.** One window of 30 s from the stall (`stallHoldCapSeconds`), shared by both rungs. The wedge-path stage 2 counts it from its nudge, since it has no stall. If stage 1 used the whole window, it nudges at about 30 s and stage 2 sleeps its 6 s grace and replaces the item without holding again. So a `-15628` loader that died with a request still open gets its fresh item at about 36 s instead of 12 s.
- **Live is unchanged.** A live stall with nothing finalized goes to the host retune at once (#405). The live ingest and the reopen own a lost source there. On the native path the ingest's longer budget for a lost link (28 s, [Formats › HLS live ingest](formats.md#hls-live-ingest)) therefore bridges a dropout only while AVPlayer's buffer lasts plus the ladder's 12 s.
- **Log lines:** `#65 stage-1 held`, `released`, `hold ended after`.

### End-of-item recovery

When an item ends, native recovery first records the highest published clock value and how fresh it is, then awaits AVFoundation's off-main reading. A slow reading therefore cannot invalidate that proof of the end and replay an audio tail that already finished.

Before applying the result, the host checks both the session generation and the seek generation. If a replacement or seek happened in between, that one owns the transport, and the old end notification is suppressed.

Both end checks, the premature end and the tail park, judge AVPlayer's position on the display axis, which `duration` is on (AE#1177). A session that started mid-title can open on a keyframe above its start while AVPlayer still places that segment at its advertised time. AVPlayer's own clock then runs behind the display axis for the rest of the session, and a real end read raw looks early. The engine hands the host the fold the published clock takes (`nativeEndJudgeSeconds`). The recovery's re-seek stays on AVPlayer's axis. Measurement in [measurements.md](measurements.md#a-resumed-title-at-its-end-ae1177).

### Item diagnostics

**Item diagnostics must not become playback work.** `accessLog()` and `errorLog()` can block while waiting on AVFoundation's media-service queues, even when called from an item notification. So these callers go through `AVPlayerItemDiagnostics`:

- the video host's log notifications and failure dump,
- the audio-only error observer,
- the reconciliation of the outgoing item's counters.

How it works:

- Each reader owns its original item, merges pending reasons, and hands log values (not native log objects) to the main actor.
- Failure track arrays are also fetched off-main. The SDK's UI-actor-isolated track handles then use async asset-property loaders.
- A stop or load invalidates publication, including queued callbacks, without waiting for a read.
- Delivery rechecks ownership after synchronous log handlers and state subscribers, because they can replace the item while its diagnostic batch is being consumed.
- Merged error batches look at unseen entries, so a fetch error in between cannot hide the startup `-15628` loader-poison signal (a stall after which AVPlayer fetches no more media).
- Access-log notification output is capped at five entries per item. A failure still dumps the complete available logs.

**Admission.** Admission is process-wide: at most **two concurrent diagnostic reads**, plus **one pending retirement
read** kept beyond those lanes. A retirement read is the final read of an item that has just been replaced (see item swaps below).

- Current-item and error work goes before optional retirement work.
- Cancellation never frees a lane that is still inside a native getter.
- One stuck lane leaves the other available. Two stuck lanes defer diagnostics rather than spawn more threads.
- Telemetry keeps its own separate, serial read path.

This contains diagnostic stalls only: it does not fix an underlying media-server failure, and it does not make every other AVPlayer operation nonblocking.

**Item swaps in one session.** On a swap, the engine folds in the outgoing item's last observed totals (transferred bytes, dropped frames) without calling a getter at the handover. Later it reconciles only the difference found by its final background read.

- Telemetry readings also refresh that cache, so an older diagnostic snapshot cannot move it backwards or count the outgoing item twice.
- If swaps outpace blocked readers, an older retirement read that has not started is discarded. Its observed totals stay, but the final totals are incomplete. This is reported once per session, never made up.
- A new playback session (including an episode handover on the same player) clears those totals and rejects any old reconciliation.


## Timestamp repairs for broken files

The engine repairs these file shapes at the demuxer or the session muxer. The host-facing summary (symptom, repair, cost) is in [formats › Files with broken timestamps or bitstreams](formats.md#files-with-broken-timestamps-or-bitstreams).

### MP4 without composition offsets

**The problem.** Some writers emit a sample table with no `ctts` (MP4's composition-offset table) while the H.264 or HEVC bitstream still reorders pictures. Every sample then reports `PTS == DTS`. The native route stream-copies those timestamps into fMP4, so AVPlayer is handed decode order as presentation order. Each future reference picture is then shown before the B pictures that should come before it (#409, [measured](measurements.md#mp4-without-composition-offsets)).

**The repair.** The container lost the information, but the bitstream did not. Every slice header carries a picture order count (POC), which is display order. libavcodec's H.264 and HEVC parsers read it without decoding a pixel, and take MP4's length-prefixed payload directly.

`H264CompositionOffsetRepair` samples the head of the stream (twelve pictures at most, held rather than re-read, so no rewind and no second fetch). If the source is confirmed broken, it rewrites the timestamps at the demuxer boundary. In the formula, `rank` is a picture's display position within its sequence, `step` is one frame duration, and `reorderDelay` is how many pictures the encoder reorders across:

    PTS = (decode time of the picture that opened this coded video sequence) + shift + rank * step
    DTS = DTS + shift - reorderDelay * step

- Pulling decode time back by the reorder delay is what keeps `PTS >= DTS`. A healthy file carries the same negative head.
- `shift` is 0 or one reorder delay, depending on whether the writer left the sample ladder on the presentation axis or kept the edit list that trims the reorder head. It is clamped to that range so a malformed header cannot drag the picture off its audio.
- The rewrite happens once, in the demuxer, so the fMP4 producer, the segment plan, the software decoder and the still extractor all read one axis.
- The source keeps hardware decode: a missing table costs no route change.
- The container's own index is folded onto the same ladder, because the segment plan is built from index entries and then filled with these packets.

**Detection** is fail-closed (when in doubt, the file is left alone) and costs a healthy file almost nothing. The first real PTS-DTS offset ends the sample. That is usually the first packet, since a reordered file's head sample sits one delay below zero. A source is repaired only when all of these hold:

- every sampled pair is equal,
- the decode ladder (the sequence of decode timestamps) is uniform,
- the picture order regresses,
- the ranks it produces are distinct and fill the sampled window, or a decode-order prefix of at least nine pictures fills its own range exactly (this covers a hierarchical mini-GOP, the run of B pictures between two anchors, that is longer than the reorder delay, #699).

Anything short of that (a picture order that does not advance one rank per picture, a sample that starts nowhere it can be anchored) is delivered exactly as the container wrote it. Reported by @orut34iop; the HEVC case (#699) by @ijuniorfu.

#### A first sample with a damaged unit

**The problem.** The reporting file, an MP4 written by VLC 2.0.3's stream output, opens its first sample with x264's version SEI minus its one-byte NAL header. The SEI's payload type, 5, then reads as an IDR slice unit with `nal_ref_idc` 0. libavcodec's parser reads the first slice unit it meets, so it reported picture order -1 for a picture whose real IDR slice, the next unit, says 0. A head that does not start at 0 cannot be anchored, so the repair left the file alone (AE#1387, [measured](measurements.md#h264-mp4-with-a-damaged-first-sample)).

The same unit also cost the picture. VideoToolbox answers such a sample with -12909, and without its keyframe nothing decodes until the next one. AVPlayer showed no picture for 8.3 s and reported no failure, and the software route with VideoToolbox (the upscaler's) started at the second keyframe (AE#1388).

**The rule.** H.264 (7.4.1) forbids `nal_ref_idc` 0 on an IDR slice unit. The demuxer takes such units off the head of a length-prefixed sample when the picture's real IDR slice is what follows them (`NALUnitChain.leadingStrayIDRBytes`). Every route, the still extractor and the timestamp repairs read through the demuxer, so they all get the clean sample.

- Nothing is copied. Only the start of the packet moves.
- A well-formed sample stays whole. So does a sample in which a length up to the IDR slice does not fit the packet, and one where anything but an IDR slice follows the damaged unit: that unit may then be the picture's only slice. Lengths behind the slice are not checked here.
- Only H.264 in `avcC` framing is looked into. HEVC and Annex B samples are passed as they are.
- The first cut of a session is logged as `[Demuxer] #1388`.

**Fixtures.** `Scripts/vlc203-mp4-fixture.py` rewrites an x264 MP4 into this shape with the picture data copied byte for byte, so the source is the control.

#### H.264 with a changing decode cadence

For H.264 only, a changing decode cadence can instead use the original-slot policy (keep the timestamps the file already has and hand them out again by display rank) described in [MP4 with composition offsets missing only in later regions](#mp4-with-composition-offsets-missing-only-in-later-regions). This fallback requires:

- a progressive IDR head with equal PTS/DTS,
- a container start/index lead that exactly matches the observed reorder head,
- a complete, distinct picture-order prefix whose timestamps pass the slot policy.

It assigns existing slots plus that lead rather than fitting a frame rate. DTS, audio and the keyframe index stay unchanged. An ambiguous head stays untouched.

#### Writers that push timestamps to keep them monotonic

**The problem.** Some writers go one step further: after dropping `ctts` they force the presentation times, in decode order, to rise monotonically.

- Each B picture decoded after another picture is pushed 1001 ticks (at 90 kHz, a third of a 29.97 fps frame) past the picture before it.
- On some files each anchor (an I or P picture that others reference) is pushed too.

There is then no even ladder to read a step from, so the uniform-ladder check above skips such a file as non-uniform ([the reporting files](measurements.md#writers-that-push-timestamps)).

**Choosing the step.** When nothing above takes such a head, it is repaired with the step taken from the stream's average frame rate. Two conditions apply:

- the sampled span matches the time its pictures take at that rate, within the reorder delay plus two pictures,
- every other check above still passes.

How the step is refined:

- The step is then remeasured on the anchors when the writer left them on the presentation axis. The average rate is only an estimate: a 60-picture 29.97 fps clip reports 29.80.
- The reporting file pushed its P pictures as well (each anchor 1001 ticks past the picture before it), so no two anchors agree. The rate is then the one the bitstream's VUI timing (frame-rate fields in the SPS) states, if that is within 1% of the average rate, snapped to a standard frame rate (any whole rate up to 240, or an NTSC one such as 23.976 or 29.97) within 0.01%.
- The stated rate may be within 1% of the average rate either as rounded to whole ticks or before rounding. On a `1/1001` time base a 29.97 fps picture is 33.4 ticks, and rounding the average to 33 alone puts it 1.2% away (AE#1387). This applies to the stated rate only: the rule below still measures against the rounded average.
- Without a VUI rate, it is the standard rate nearest the average rate, if that is within 1%.
- A head with neither is left untouched.
- The VUI is what tells 24 from 23.976 on a short clip whose pushed tail drags the average.
- Pictures are placed on that rate as an exact fraction of a tick, so a 23 fps file (3913.04 ticks at 90 kHz) does not lose a tick every 25 pictures.
- DTS is rebuilt from each picture's decode slot rather than shifted, since a pushed B picture's DTS can sit after its own presentation time.

**Pushed keyframes.** The writer pushes keyframes as well, and only ever later, which leaves a gap or puts the next GOP in front of the last pictures of the previous one. So a later IDR continues the sequence before it, unless:

- it is later than the reorder delay plus two and a half pictures (a real discontinuity), or
- it is within half a tick per picture (all a rounded step can be off by).

An earlier IDR keeps its own time, which is how a chain started on a pushed keyframe after a seek moves back into place.

**Clock drift.** Counting frames at the stated rate is not enough, because the writer's clock does not run at exactly that rate. A counted chain drifts behind the writer and then overlaps where an earlier keyframe pulls it back.

So a continued sequence also leans toward the earliest origin the pictures before it point to, by at most an eighth of a picture per GOP. The writer only ever pushes a picture later, so the earliest origin is the nearest the truth. A seek landing holds its first **8 pictures** and takes the earliest origin they point to in the same way.

**Segment boundaries.** A keyframe moved back like this sits before its index entry, by at most the reorder delay plus two and a half pictures. The HLS segment plan, though, is built from the index. So the VOD cutter and the restart gate reach that far back for the keyframe each boundary names, never as far as the keyframe before it.

Without the reach, the keyframe would stay in the previous segment and the next one would open on audio, mid-GOP. With it, every segment is independent, including segments a restart produced (`aetherctl segverify` checks this).

**Long P runs.** Some of these files open every GOP on twelve P pictures before the first B. So a head that has not reordered after twelve pictures, with `PTS == DTS` throughout, is sampled on to its first regression plus a mini-GOP, up to
**48 pictures**. The sampled span is checked against the rounded step with a tick per picture to spare.

**Open-GOP seeks.** After a seek onto an open-GOP keyframe, which kept its own presentation time, the sequence origin is taken from its display rank rather than its decode slot.

Some ladders that reach this repair were never pushed. Their decode times are even and only cut to whole ticks, as in the VLC 2.0.3 recording (AE#1387). There the keyframe's written time is its decode slot, so the origin is counted from that slot, and the pictures behind it do not move it. A keyframe that comes late follows pictures that are really missing, so it keeps its time and is not moved back. The plan recognises such a ladder when every sampled decode time is within a quarter picture of its slot (one tick at least).

**Shift clamp.** The shift is what puts the first keyframe on the stream's start time. It is clamped to **16 pictures**, enough for a writer that leaves the keyframe four pictures ahead.

**Fixtures.** `Scripts/make-clamped-ladder-fixture.sh` generates twins for each shape (900 pictures at 29.97 fps); the repaired fixtures demux to the healthy twin's timestamps. Before and after counts: [measurements.md, Clamped timestamp ladders](measurements.md#clamped-timestamp-ladders).

### Matroska with presentation slots in coding order

**The problem.** Matroska block timestamps are presentation timestamps by specification, and the format has no composition-offset table to lose. Some writers fill them packet by packet while the bitstream reorders pictures. Nothing is lost then: every presentation slot (timestamp value) is still in the file. But each one is attached to the picture *decoded* at that position rather than the one *displayed* there. The presentation clock steps back once per mini-GOP for the length of the file (#511, [measured](measurements.md#matroska-slots-in-coding-order)).

**The repair.** `H264MatroskaSlotPermutation` reorders the existing slots rather than computing new ones: a picture gets the slot its own display rank owns, read from the file.

- Nothing fits a cadence. A ladder quantized from a fractional frame rate is reproduced exactly rather than to within a tick, and a slot the writer clamped onto its cluster origin survives as written.
- Decode timestamps do not move either. libavformat derives them from the rising slot ladder, which is the stream's real decode order, and a picture at most its own reorder delay behind its slot cannot violate `PTS >= DTS`.
- The container index is untouched for the same reason: it holds keyframe slots, and a keyframe is the first picture of its own sequence.

**Latency.** The slot a picture needs is a packet away, not a plan away. A picture coded ahead of the slot it owns waits for the packet carrying that slot, which is the mini-GOP reorder (a few video packets). Nothing waits for the end of a sequence.

**Detection** is fail-closed and costs a healthy file almost nothing. One stepped-back slot is the container doing what the format says, and it ends the sample on what is normally the third packet. `PTS != DTS` is not an eligibility test here, because libavformat synthesizes a decode ladder from a rising presentation one just as readily as from a reordered one. A source is repaired only when:

- the sampled slots rise strictly,
- the picture order regresses,
- the ranks are distinct, fill the sampled window and are a multiple of one measured step,
- no picture sits further behind its own slot than the reorder delay the container declares.

A stream that later stops being that shape, or a wait that no mini-GOP explains, hands its packets back exactly as they arrived rather than permuting half a sequence. Diagnosed by @orut34iop on PR #511, whose numeric ladder is the regression fixture.

### MP4 with composition offsets missing only in later regions

**The problem.** A healthy head does not prove a healthy table for the whole file. Some mixed MP4s keep valid offsets at the head, then give later reordered pictures zero offsets. Seeking into that region can produce persistent judder despite normal aggregate FPS and enough network buffering.

**The repair.** When a healthy origin picture corroborates the container's edit/index lead, the demuxer keeps a zero-hold healthy path and watches for zero-offset IDRs.

- Progressive pictures are parsed as they arrive. Valid equal PTS/DTS and distinct even POC let the streaming slot ladder assign original DTS slots plus the corroborated presentation lead, by display rank.
- Original DTS, audio and the already published keyframe index never move.
- Actual timestamp slots, rather than an average-FPS clock, preserve interval changes and quantization within a sequence.

**Bounds.** As in the Matroska policy above, the slot a picture needs is a packet away, not a plan away: a picture coded ahead of its own slot waits the mini-GOP the reorder created. Nothing waits for the end of a sequence, and no sequence is too long to repair.

- Backward displacement stays bounded by the declared reorder delay.
- A forward-coded anchor farther ahead needs a bounded, complete decode-prefix proof, as in #700: distinct ranks fill a prefix, the backward delay still fits, and the observed slots plus lead pass a dry run. Only the measured forward distance is then allowed, limited to **16 pictures**. That proof resets at each candidate IDR.
- The packets held behind it stay bounded by **1024 interleaved packets and
32 MiB**, which is a ceiling on a container's interleaving rather than on its GOP.
- A candidate sequence has to show its reordering within **64 pictures** before a single picture is rewritten.

**Refusals.** Healthy nonzero offsets resume unchanged delivery. Fields, missing timestamps, incomplete POC, a rank claimed twice, arithmetic overflow and insufficient lead are not guessed at.

- **Every refusal hands the held packets back exactly as they arrived** and lets the rest of that sequence stream through, so a shape this policy does not own costs the repair and never the session.
- The next IDR is a fresh candidate.
- Seek and teardown release both unpublished input and pending output.
- No decoder-route or host-UI change is needed.

The uniform whole-file policy above is unchanged. Its strictly proven variable-cadence H.264 fallback reuses this same slot ladder.

See the [partial-composition regression and reproduction](notes/partial-composition-regression.md) for generated fixtures, original numeric evidence and verification limits.

### A video sample whose NAL chain overruns it

**The problem.** A sample in an mp4 video track is a run of NAL units (the codec's basic data packets). Each unit starts with a big-endian length, whose width the `avcC` / `hvcC` record declares, and a parser walks the run by adding up those lengths. A damaged source can carry a length that reaches past the end of its own sample. The two consumers answer that differently:

- libavcodec logs `Invalid NAL unit size`, skips the frame and plays on.
- Apple's fMP4 parser answers the whole SEGMENT with `CoreMediaErrorDomain -19602`, which ends the session and every reload onto that segment.

So a file like that plays in mpv, plays after an MKVToolNix remux (which drops the unparsable tail), and dies here at whichever position AVPlayer first has to decode across the damaged sample.

**The fix.** The session muxer walks each video sample's chain before the write and cuts it at its last complete NAL, which gives the same bytes the remux would have written.

- A healthy sample is left alone.
- An Annex B payload is refused rather than walked as lengths.
- A sample with no complete unit at all is dropped instead of written empty.
- An HEVC unit shorter than its two-byte NAL header (for example a one-byte EOS at the end of an M2TS) is
  removed, even when the length chain fits exactly. The picture and any Dolby Vision RPU around it stay.
  This only runs on confirmed length-prefixed HEVC. A shared packet is made writable before the bytes move,
  and a sample left with no complete unit is dropped (#960).

The fixture generator `Scripts/nal-overrun-fixture.py` forges the shape into any length-prefixed source by rewriting four bytes, so the healthy original stands as the control arm (AE#561).

**Last rung: software takeover.** Some cases the cut cannot reach. Every native recovery then serves the same bytes again: the #93 revive reloads the item at the position that died, and the stage-2 chain refills the same segment. A segment AVPlayer refuses on its merits would end the session, with each replacement item dying milliseconds after the one before. So a failure in the CoreMedia domain is offered to `SoftwarePlaybackHost` before it is made terminal:

- The session is rebuilt at its playhead with `preferredDecodePath = .software`, which decodes with libavcodec (one skipped frame rather than a dead session) and reads the demuxer directly instead of the loopback HLS.
- Once per session, and only for a verdict on the MEDIA. A URL-loading failure is a verdict on the SOURCE, which both paths read through the same reader.
- Whether the software path can serve the source at all is the existing #461 `decodePathRefusal`, so a source it cannot serve costs a refusal and the original failure, not a second dead session.

## Native route variants

The native pipeline above is the **loopback** route: the engine demuxes, remuxes and serves. Three source shapes reach AVPlayer another way. `videoRoute` reports which one runs (see [Effective video route](architecture.md#effective-video-route-videoroute)).

### Remote HLS bypass

**Remote HLS bypass (`.remoteBypass`).** AVPlayer gets the origin's own playlist. There is no demuxer, no producer and no segment cache. This route runs with `LoadOptions.nativeRemoteHLS`, and for a remote HLS VOD URL that reached the loopback path (AE#154).

The `Native/RemoteHLS*` types cover what is left for the engine: media selection (`RemoteHLSMediaSelection`), the readiness deadline, the subtitle cue clock and the carriage watchdog (`RemoteHLSIngestFallback`), which notices when AVPlayer cannot play the stream's carriage and falls back to ingest.

- **Subtitle names are the origin's own.** `subtitleTracks` lists the legible options in group order. Each name is the rendition's playlist `NAME`, so CC1, CC2 and "English SDH" stay apart. AVFoundation's `displayName` is only the fallback, because it is built from the language and reads the same for every rendition in one language. The `codec` stays `webvtt`.
- **Local proxy, only when needed.** The engine puts its local server in front of the origin's master playlist for three reasons only (`RemoteHLSStandIn`). It can declare host sidecar subtitles as renditions in a master of its own (#316). It can relay the media through a URLSession the engine owns, so the host's TLS trust answer applies (`HLSOriginRelay`, AE#495). The first two compose. The third is a resume (AE#1122, below): with neither of the others, the proxy mounts to serve the variant and run the resume warm.
- **The proxy serves the variant it fetched.** To learn the program's length, the proxy already reads the master's first variant playlist. With no relay in front, its master points AVPlayer at that copy (`/origin_variant.m3u8`, every URI made absolute) instead of the origin's, so AVPlayer does not fetch it again. On a Jellyfin transcode one variant fetch takes 0.8 to 1.8 s (AE#1122). A variant stays at the origin when its answer or the master's set a cookie: the proxy's session keeps that cookie, and AVPlayer would then ask for the segments without it.
- **A resume asks for the resume segment first (AE#1122).** With a start position, AVPlayer requests the fMP4 init before the segment it starts in. A Jellyfin transcode builds that init from a job at position 0, then kills the job for the segment request and starts again at the resume point: two ffmpeg starts in a row. `RemoteHLSResumeWarm` turns the order around. The first request for the served variant waits until the origin has answered a GET for the resume segment (capped at 8 s), and only then goes out, so AVPlayer finds the init and the segment on disk.
  - The warm sends the User-Agent of that variant request. Jellyfin names the job after the User-Agent too, so a warm with URLSession's own agent started a second job that AVPlayer never used. On AirPlay the variant request comes from the receiver, which is also the client that then asks for the segments.
  - It only runs where it can help: a finished playlist with `EXT-X-MAP`, a single variant, a start past the first segment, and a segment that is not a byte range of a static file.
  - It needs the proxy, because without it there is no variant request to hold. A VOD resume with no text sidecars mounts the proxy whenever its one variant can be served. Its master injects nothing and declares no subtitles group the origin did not; only the variant moves to `/origin_variant.m3u8`. The warm runs where the checks above find a segment, and either way AVPlayer does not fetch the playlists a second time.
  - Nothing is mounted, and AVPlayer opens the origin as before, for a load from the head, a live load, a master with several variants (refused before its variant is fetched), and a master or variant whose answer set a cookie.
  - Not behind the AE#495 relay: the relay serves no variant of its own, so there is nothing to hold.
  - On iOS a mounted proxy makes every wireless AirPlay route change reload the item at its position (`AirPlayPlaylistDecision.routeChangeNeedsReload` with `bypassServesLoopbackOrigin`), because the receiver cannot reach the loopback master. Each reload fetches the master and variant again. A sidecar session already paid this, and a resume without sidecars now does too. A session started from the head gets there as well: any rebuild at its position (`reloadAtCurrentPosition()`, the return from a background teardown, a host's option correction) re-enters the load past zero and mounts the proxy, and from then on every AirPlay edge reloads.
  - AVPlayer on macOS waited out a variant held for 8 s and played (measured with the segment held at the origin). On tvOS that is not measured yet.
- **No media bytes.** The engine sees none here. Recording and prewarm do not apply, a starved connection reads as `.rebuffering` rather than `.stalled`, and the audio tap fetches its own copy of the segments (`AudioTapHLSReader`).

### HLS ingest into the loopback

Some HLS sources AVPlayer cannot play directly, so the engine reads them itself and feeds the ordinary loopback pipeline. Both readers in `IO/HLSIngest/` are `IOReader`s (the byte-source protocol the demuxer reads from). They expose the playlist's segments as one byte stream for the demuxer: MPEG-TS (`formatHint: "mpegts"`), or for a live `EXT-X-MAP` playlist the init section and its fMP4 segments, which the live reader reports as `"mp4"` and `Demuxer` opens as such whatever the hint.

| Reader | What it does | When the engine routes onto it |
| --- | --- | --- |
| `HLSLiveIngestReader` | Picks the highest-bandwidth variant, polls the media playlist, prefetches up to 4 segments in flight (streaming clear MPEG-TS join segment 0 progressively into the FIFO once the first 4 KB pass TS sync and PAT/PMT verification, resuming a partial drop by Range and failing terminally if the origin declines 206) and commits them in playlist order over one ephemeral `URLSession` per tune (64 connections per host, private in-memory cookie store), shared by its companion audio reader and live reopen. A demuxed audio rendition gets a companion reader (started eagerly on uncapped or multi-slot origins). AES-128 clear-key segments are decrypted on the way (`HLSSegmentDecryptor`), with a tune-scoped key cache, speculative cold key overlap on uncapped origins, and serialized fetches on capped origins; fMP4 segments (`EXT-X-MAP`) go out behind their init section, each read ending at a segment end so the `mp4` demuxer's index stays bounded; a changed init ends the stream for the live reopen ([formats.md](formats.md#fmp4-segments-ext-x-map)). | A known HLS playlist URL on the live path with `nativeRemoteHLS` off (AE#678). A bypass that built no video track for a master that advertises one, typically HEVC in MPEG-TS (#168); the verdict is remembered per master (#199), and `HLSCarriageProbe` can settle it early from the playlist and the first segment's PMT (AE#293), decrypting the head of an AES-128 segment first (AE#1089). |
| `HLSVODIngestReader` | One finite playlist, or a growing `EVENT` playlist on the software path, re-read until `EXT-X-ENDLIST` while the producer waits at its newest segment (AE#1249). A seek restarts at the segment before the target, on an elapsed-time axis, and the demuxer's packet gate drops frames before the exact target. With `heldSourceConnection`, every request goes over one persistent HTTP/1.1 connection per origin (`PersistentHTTP1Transport`, AE#732). | A finite HEVC-in-MPEG-TS VOD, at load (AE#268). Any finite MPEG-TS playlist with `preferredDecodePath = .software`, which then decodes on the software host (AE#990), and a growing `EVENT` one the same way (AE#1249). |

Closing a companion reader cancels only its own AES-128 key waiters. The shared request stays
alive for the main reader and releases its origin slot on cancellation of the last waiter.

A waiter joins a shared key request in two steps: it reserves a place, then starts waiting. A
companion that closes between the two steps stays cancelled, even when the request finishes before
the waiter would have started (PR #1178).

### MPEG-DASH

**MPEG-DASH (on-demand)** is not a route of its own. The `Demuxer` opens an MPD through `DASHSourceOpener`, which lays the selected representations out as one fragmented MP4 served by `DASHVirtualMP4Reader`. libavformat's `mov` demuxer reads that like any file, so everything downstream is the ordinary loopback or software pipeline. Details and limits: [formats.md, MPEG-DASH](formats.md#mpeg-dash-on-demand).

## Trick play and scrub stills

Scrub images (the thumbnails shown while the viewer drags the timeline) come from bytes the session already holds wherever it can, so they cost no second connection. Host API: [api.md, Stills and thumbnails](api.md#stills-and-thumbnails).

- **Cache-backed stills.** `scrubThumbnail` decodes what the session holds: the loopback segment cache on the native route (`AetherEngine+ScrubThumbnail.swift`), and the DVR packet ring (the buffer of recent live packets) or the packet cache on the software host (`SoftwareStillExtractor`). The software extractor drives a real `SoftwareVideoDecoder`, so deinterlacing and pixel aspect match the picture on screen.
- **The segment's init is named by a number.** A cache-backed still names its source by the segment and the init it decodes with. The init is named by a generation the segment cache bumps whenever the init changes (`SegmentCache.peekInitWithGeneration`), not by a base64 copy of the init, so a still request no longer encodes a few KB into a string.
- **The HDR tone-map graph is kept.** An HDR still goes through a libavfilter graph (zscale, tonemap, zscale). `HDRToneMapper` keeps one built graph and reuses it while every input it was built for stays the same: size, pixel format, colour tags, pixel aspect, time base, output width and quality. Anything else builds a new graph, and an error drops it. The cache-backed scrub extractors get one extractor per segment, so they all share the engine's `scrubToneMapper`; `releaseScrubPreviewDecoders()` and the session's end drop its graph and free it on a background queue, because freeing waits for the graph's worker threads (685 ms on a Mac's main thread, AE#1307). If a still is being tone-mapped at that moment, the wait for it moves to the background queue as well, so `stop()` never waits for a running still. A mapper that is released frees its graph the same way, which covers a still that was in flight at stop and built a graph after the reset. A mapper busy on another thread is not waited for, the caller builds a one-off graph. A kept graph gives the same pixels a fresh one gives (`HDRToneMapGraphReuseTests`). Building the graph was about 3.6 of the 4.1 ms a 1080p still took ([measured](measurements.md#hdr-still-tone-map-graph)).
- **Sparse still ladder.** For VOD stretches nothing resident covers, `KeyframeStillLadder` reads one keyframe per rung (one evenly spaced position) off the source while the link is idle. It uses a slot of the pump's per-origin request budget (`generatesBackgroundScrubPreviews`). A one-request origin gets no ladder (AE#937).
- **I-frame rendition.** With `serveIFramePlaylist` (AE#682), the master lists an I-frame playlist (a playlist of keyframes only), so a stock `AVPlayerViewController` shows scrub thumbnails with no host code. The local server answers `iframe_init.mp4` and `iframe{N}.mp4` through `IFrameRendition`:
  - `IFrameSideReader` reads the keyframe that opens plan segment N on a demuxer of its own, one request at a time, and `IFramePayloadCache` keeps it on disk. Its Range follows the largest keyframe it has read so far (`IFrameSideReader.rangeCap`, at least the 256 KB AVIO buffer), instead of the 1 MB chunk a 30 KB keyframe used to cost.
  - `IFrameRequestGate` decides which request reads next. The newest request goes first, because when a scrub moves on, the frame under the finger matters and the ones it passed do not. The ladder's prefetch goes only when no request waits. A request whose client closed the connection while it waited reads nothing (`HLSLocalServer.peerHasClosed`).
  - `IFrameFragmentBuilder` wraps it in one fMP4 fragment on the main rendition's timeline. Each fragment gets a fresh muxer, because AVKit asks for I-frames in any order.
  - The still ladder fills the rendition ahead of AVKit (`IFrameRendition.prefetch`). While the rendition is served, the ladder reads through it instead of opening a reader of its own: first every segment within `KeyframeStillLadder.iFrameWindowSegments` (30) of the playhead's, then its coarse rungs. The window reads back to back while the link stays idle: each read that lands starts the next one instead of waiting for the 1 Hz tick and the ladder's 2 s gap (`fineWindowSpacingSeconds`). The coarse rungs keep that gap. For a JPEG rendition it builds the fragment inside that window too. Without this, every thumbnail waited on its read (and for HDR on decode, tone map and encode), and AVKit showed its grey placeholder in the meantime.
  - HDR and Dolby Vision sources get one SDR Motion JPEG per keyframe instead (`IFrameJPEGBuilder`), because the tvOS scrubber gives up on PQ I-frames.
  - The JPEG builder shares one tone-map graph across its fragments. A fragment that finds it busy builds a one-off graph instead of waiting. A tone-mapped picture that is already 8-bit sRGB at the JPEG's size goes to the encoder as it is; only another picture is redrawn first.
  - The rendition is all or nothing (`IFrameRenditionEligibility`). Live sessions, sequential and held origins, serial origins, disc sources and plans whose boundaries are not keyframes list none.

<!-- Subtitle cue pipeline (route-neutral: it serves the native and the software path alike; put it wherever the shared pipeline lives, but keep the anchor subtitle-cue-pipeline and the H3/H4 headings, formats.md links to them) -->
## Subtitle cue pipeline

The host-facing behaviour is in [formats › Subtitles](formats.md#subtitles). This is how the engine collects embedded cues and keeps the list correct. It serves the native and the software path alike. The field reports behind these rules are in [measurements.md, Subtitle cue pipeline reports](measurements.md#subtitle-cue-pipeline-reports).

### Harvest, store and drain

Subtitles move through three stages: a tap harvests their packets, a store keeps them, and a drainer decodes the ones near the playhead.

- **Harvest.** EVERY embedded subtitle stream (text and bitmap) stays in the session demuxer's keep-set (the streams it does not discard). A tap on the host's existing source read harvests them. Each packet is observed and then dropped, never muxed.
- **Store.** Harvested packets are kept compressed in a per-session `SubtitlePacketStore` (300 s trailing window, byte-capped per stream).
- **Drain.** A drainer paced by the playhead decodes the selected stream near the playhead into the overlay.
- **Drain pace.** The drainer runs every 0.5 s and decodes at most 256 packets per run (`subtitleDrainMaxPacketsPerTick`), always to the end of a timestamp, so the main actor never holds a whole dense window at once. A run the cap cut short starts the next one at once while its cursor is less than 10 s ahead of the playhead (`subtitleDrainCatchUpHorizonSeconds`, AE#1174). Without that, the cap was a ceiling of about 512 packets a second, and a typeset ASS passage at 60 events a frame needs about 1,440, so a host drawing ASS itself got the lines after their end time.
- **PGS in MPEG-TS (Blu-ray).** PGS is the Blu-ray bitmap subtitle format; one subtitle image is a display set. In MPEG-TS a display set arrives split across several PES packets (PCS|WDS|PDS|ODS|END, some without a PTS of their own). The store reassembles those chunks into one self-contained entry at the PCS presentation PTS before keeping it, so the drainer always decodes complete display sets. Matroska already carries one complete set per packet and is stored as-is.
- **Instant selection.** Enabling any embedded track is instant: the selection backfills synchronously from the store, with no positioning seek and no recovery machinery, even on remote disc images.
- **Seeks and restarts.** The tap re-attaches with the producer across seeks and restarts.

<a id="forward-prefetcher-151"></a>

### Forward prefetcher

**Why it exists.** The tap only sees what the producer reads, and the producer parks a few seconds past the playhead on direct play (its forward park, #102). So on VOD sessions a background side reader that reads subtitles only, the forward prefetcher (#151), extends the store further ahead.

**How far ahead.**

- It reads past the drainer's 60 s lead window by a 15 s margin, so the set at the window's forward edge still has its own successor stored (#362).
- While a bitmap track's OCR rendition (bitmap subtitles turned into text) is armed, the lead is raised to 270 s. That clears the OCR worker's own 240 s window by 30 s, so the store actually holds what the worker is about to read.
- The result: `subtitleCues` holds cues ahead of the playhead for a host-applied ADVANCE sync offset, text and bitmap alike.
- Live sessions skip it: content past the live edge does not exist.

**Only when something reads ahead (AE#1015).** On an interleaved container the side reader downloads the video a second time, so it runs only when one of these holds:

- the host's advance reach is above 0 (`maximumSubtitleAdvanceSeconds`, default 60, also set by `maximumSubtitleOffsetSeconds`; the later reach `maximumSubtitleDelaySeconds` never starts it, AE#1031),
- `softwareSubtitleDelaySeconds` is negative,
- the OCR worker is armed.

With an advance of 0, a text track reads from the tap alone.

**The landing role (AE#1022).** A landing is the position playback arrives at after a start or a seek. With an advance of 0, a bitmap track keeps the reader for its landings only. After each positioning it reads from 15 s before the landing (`subtitleDrainBackscanSeconds`) to 2 s past it, and parks there until the next one instead of following the playhead.

- The tap cannot serve a landing on its own. It repositions on a video keyframe at or before the target, so a set that began before that keyframe is never read. A set it does read has no read ground behind it (no proof of what came before), which the #416 check refuses.
- A software seek sends the reader to the landing as the seek goes out, so the ground is read by the first drain tick after preroll.
- A landing the check refused anyway is reconstructed once its ground reads (`subtitleLandingAwaitingGround`).

**Every session reads from 15 s behind its landing (AE#1022)**, in either role, and claims its coverage from there. A set that began just before a start position or a far seek is therefore proven like any other.

**An open set is closed where playback left (AE#1022 round 2).** A bitmap set whose clear was not read yet still has its open placeholder end, so it would be drawn over the landing of a seek. When a software seek goes out, such a set is closed at the departure, the position playback left from. Its clear was still unread there and the harvest runs ahead of the playhead, so the set really lasted that long, and nothing past it is known. A set that starts after the departure was never on screen. If it starts before the landing of a forward seek, it is closed at its own start, and a re-decode replaces it (`insertCueSorted`). Closing at the landing instead, as round 1 did, claimed the whole stretch the seek jumped over, and a later seek back into it drew the set again.

**Nothing publishes between that closing and the landing (AE#1022 round 3).** Until a software seek lands, the clock still reports the frame it is leaving. A drain tick planned there decodes around the departure and would publish a set whose clear is unread as open again, after the closing ran, so the clock draws it at the landing until the landing's reset closes it. So a tick planned under an earlier seek generation is dropped when its batch comes back, and no tick is planned while a seek that closed its departure is in flight (`subtitleDepartureClosedSeekGeneration`). The cursors stay where they were, and the first tick after the landing is the reset that reconstructs it.

**Other rules.**

- It is best-effort. If it cannot open or wedges, the tap-fed behavior above is unchanged.
- **Positioning (#234).** Its positioning seek is anchored on the subtitle stream's own timestamp axis. Left to libavformat's default, the anchor follows whichever stream is not fully discarded. That is the pacing stream that gives the park its control point (#230), so the seek would land on video keyframes. On Matroska that lands in a later cluster and drops a landing cue that starts further back than the destination.
- **Which subtitle stream anchors (AE#1142).** Only a routed stream whose index reaches the target can anchor. Matroska raises the target to the anchor's first cue, so a forced track whose first line is at 900 s sent a seek to 6 s to 900 s, and past the anchor's last cue it parses clusters to EOF. Among the streams that reach the target, the earliest landing within the 15 s drain backscan wins, so a line still on screen is kept. Without one libavformat picks, which lands on video next to the target. The choice is made per move (`Demuxer.sideReaderSeekAnchor`), and the native WebVTT readers use the same rule.
- **Re-anchoring.** A playhead jump re-anchors the running session in place rather than rebuilding it. A rebuild pays an open, the Matroska cue-index prewarm and a positioning seek, and the origin delivers each of those bounded ranges in full.

<a id="sharing-the-link-with-video-240"></a>

### Sharing the link with video

The side reader shares the source link with the video pump, and the video path has priority (#240). With [`sharesSourceBytes`](api.md#sharessourcebytes) on, it also stops downloading the pump's bytes a second time; measured in [play: shared source bytes](measurements.md#play-shared-source-bytes).

On Matroska the side reader downloads a second full copy of the stream: `matroska_parse_cluster` reads every block off the wire, and only `matroska_parse_block` then honours the discard flag. So a subtitled session asks the link for about twice the media rate. Where the link has little headroom the two would starve each other. A side reader therefore:

- fetches while the pump is parked,
- yields while the pump is fetching, and yields completely while a seek is in flight,
- keeps a bounded grace window after each anchor so a freshly selected track still fills,
- takes the link back after a 60 s continuous yield, so a pump that never parks cannot disable lookahead for the session.

With [`sharesSourceBytes`](api.md#sharessourcebytes) the second copy goes away: the forward prefetcher and its landing reader read the bytes the pump already fetched from the session's store, and follow the pump's connection when they are just behind it (see [Source connections](#source-connections)). The yield then changes in three ways:

- **It gates network fetches, not reads.** Before each read the side reader asks its `AVIOReader` whether the next bytes cost the link anything (`nextReadIsShared`): a store feed, or no connection open and the store holding or about to receive the next connection's first byte. Such a read goes through while the pump fetches and while a seek is in flight. Bytes already in the reader's own window do not count, because a waiting reader parks its connection by not reading.
- **A wait ends the reader's own request.** When a wait begins, the reader's network connection ends at its frontier (`parkForLinkYield`). Without it the connection would keep filling the window, up to 64 MiB at half the link. The next read plans again from the frontier, so bytes the pump brought meanwhile come from the store.
- **The 60 s valve needs a buffered video.** It fires only while the video has at least 30 s buffered ahead (`KeyframeStillLadder.minimumForwardBufferSeconds`, fed by the 1 Hz still-ladder tick). A valve that fires during a stall takes half the link from a pump that is not parked because it cannot keep up. With no reading of the buffer (no native session, a seek pending) the valve fires as before.

Bench result: [measurements.md, Subtitle side reader link sharing](measurements.md#subtitle-side-reader-link-sharing).

### Ending a PGS cue

A PGS composition (one subtitle image) carries no end time of its own. The disc ends it with the next composition, or with a clear (an empty composition that removes the image). The engine publishes it with FFmpeg's open-ended placeholder end (`end_display_time = UINT32_MAX`) and closes it when that successor arrives.

**The normal case: the next stored packet (#362).** A set's authored end is the PTS of the next packet on its stream, and the packet store holds that packet long before the drain window reaches it. So every tick (one drain pass) closes each still-open cue at `SubtitlePacketStore.firstPTS(streamIndex:after:)`.

- Without this, the drain window's forward edge decides the end whenever it falls between a set and its clear. The set publishes open, the cursor moves past it, and the next thing to touch it is a composition at the next landing, tens or hundreds of seconds later.
- For the store to be able to answer, the harvest has to lead the decode. The forward prefetcher parks a 15 s margin BEYOND the drain window (`subtitleForwardPrefetchLeadMarginSeconds`), because with both lines at 60 s the set at the edge is systematically the one whose clear is stored nowhere.
- Where the store genuinely has nothing after a set (its harvest frontier, a stream cut short), the cue stays open and #357's boundary close still owns it. The engine never invents an end there.

**The last resort: the seek boundary (#357).** A seek can outrun the successor. The retention prune cannot help, because it filters on `endTime`, and a placeholder end never ages out. Left alone, a jump past an open cue would leave it in the published window, covering the new playhead until the next composition displaced it.

So on a seek, the drain closes every still-open cue that began before its reconstruction window (playhead minus the 15 s backscan), at that window's start. Before that line nothing is re-decoded, so nothing there can be confirmed as still open.

- The cue stays in the kept list for a backward seek. Only its unconfirmed end retires.
- An authored duration is never touched.
- The #100 stale-arrival hold is dropped on the same tick, for the same reason.

<a id="holes-in-the-packet-store-362-941-1021"></a>

### Holes in the packet store

**The problem** (#362, #941, #1021). After a seek, the pump restarts behind the landing and fills forward. The store still holds an island (a stretch of packets) that the previous run harvested further ahead. The drain window then reads as "packets, hole, packets".

Decoding across that hole carries the drain cursor to its far side, and the cursor only moves forward. The hole's packets land a second later and are never read. A stretch of the film then carries no subtitles at all until some later seek resets the window behind it. The set before the hole is also closed at the island rather than at its own clear.

**Why not a gap threshold.** The size of a gap cannot tell a hole from a silence the author left. A threshold on it is actively harmful, since a set is separated from its own clear by its display duration.

**Harvest order (#362).** The order of harvesting can tell. Each harvested packet carries a sequence number. A run (one reader's continuous pass) reads a stream forwards, so within one run PTS and sequence rise together. A pair whose PTS rises while its sequence DESCENDS is two runs meeting over a span neither of them has read. A tick stops at that boundary and waits (`harvestGapCut`).

- This costs nothing visible, because the drain runs its lead ahead of the playhead.
- The wait ends when the filling run re-harvests across the boundary, or when the playhead comes within two seconds of its far side, so an authored silence never stalls delivery.
- There is no other tick budget (#941). A wall-time budget would expire during seeks and rebuffers while the playhead stands still, and decode the island over the sets the refill is about to harvest.
- A tick that waited says so, as `outcome=harvestHole gapAt=`.

**Three runs meeting (#941).** Order alone misses some holes. Seek past the producer's front and straight back into the stretch that jump skipped, and three runs meet:

- the original run, up to just past the landing,
- the forward run's island, further on,
- the restart behind the landing, which has not written anything yet.

The island was harvested after the near side, so the sequence ASCENDS across the hole and no pair descends. A tick reading order alone would decode straight across, losing every set the restart then harvests in between. A re-harvest of the island does the same to a wait that did fire, because it stamps the island newer than the held position.

The coverage ledger ([below](#the-landing-after-a-seek)) knows both cases. `harvestGapCut` also stops at a pair whose span no reader has read.

**The ledger decides alone (#1021).** Order also sees holes that are not there:

- A track selected at load starts the forward prefetch with the session, so the prefetch stores the next 75 s first.
- The main reader then reads each of those packets again a few seconds ahead of the playhead, and a re-harvest takes the fresh sequence.
- So every pair at the main reader's front descends. A drain that stopped at each one would never get more than a few seconds ahead of the playhead, and a host's advance offset would show nothing until the first seek.

So where the ledger has heard from a reader, it is the whole answer, both for a cut and for the end of a wait. A pair whose span some run read is decoded through; one nobody read is a hole, whatever the sequences say. Order stays the rule only on a store whose readers never report coverage.

**The ground in front of the first packet (AE#1104).** A reset after a seek has no packet in front of its first entry, so no pair covers that stretch. A backward seek past the session's earliest reading shows why it matters:

- A file opened at 46.2 s holds only what the load read, from 27.5 s on.
- After a seek to 0 that island is the first entry in the window, and the stretch from 0 to 27.5 s is unread.
- Decoding the island first put the cursor past it, so the cues the readers then found from 0 s on were stored behind the cursor and never shown.

So a reset also asks the ledger about the stretch from its window start (clamped at 0, like every reader's read start) to the first entry. Unread means the tick decodes nothing, leaves the cursor at the window start and waits there, under the same rules as any other wait. Without a ledger the reset decodes as before, since order has nothing to compare at a window boundary.

One case is still open. A first entry that is already due (within the release lead of the playhead) decodes at once, so the landing line is never held back. If the ground in front of it is unread, a cue that starts there and is still on screen at the landing arrives behind the cursor and is not shown. That takes a short backward seek into a stretch the session never read. A cursor that steps back for packets stored behind it would close it.

On a link near the media bitrate, two more rules make this work:

- **No reach claim during a seek.** The pump's reach claim ("it rendered the playhead, so it read up to there") is not made while a seek is in flight. `sourceTime` still reports the frame the seek is leaving while the producer is already re-anchored behind it, so the claim would stretch the fresh run across exactly the skipped ground.
- **Release on the far side.** A wait ends when the playhead closes on the FAR side of the hole (within `subtitleDrainHarvestGapReleaseLeadSeconds`), not on the near one. A refill at about 1x keeps the playhead just behind the filling run. The playhead passes the last packet before the hole while the hole is still ahead, and releasing there would decode the island over the sets the refill is a second from harvesting.

<a id="the-landing-after-a-seek-416"></a>

### The landing after a seek

**The problem** (#416). A hole behind the playhead also affects the landing itself. At a seek target, a gate reconstructs the subtitle line that should be on screen. It seeds that line from the newest set decoded behind the playhead. That set is the right line only if nothing on its stream happened in between, and the store's silence is read as that proof. Over a stretch nobody read, silence proves nothing.

A run re-aimed just after it harvested a set leaves that set's own clear on the far side of the skipped ground. The set then decodes at the landing looking unclosed and publishes over the new scene. It ends at the next stored packet, which is the far side of the authored silence rather than its own successor.

**Why the packets alone cannot show it** (#362). A reader re-anchored FORWARD hangs its packets in ascending order behind the stretch it skipped, so the pair looks exactly like an authored silence. Only a reader restarted BEHIND leaves the descending sequence `harvestGapCut` reads.

**The coverage ledger.** So the readers report what they read. `SubtitleHarvestCoverage` in the packet store keeps one span per run, anchored where the reader positioned and extended as it goes:

- The forward prefetcher reports its own read position.
- The pump's run begins where the producer opens or restarts, and reaches at least the playhead, since playback is rendering there.
- On the software path that run begins at the load's start position and at every seek. The load states its start before the clock does (AE#1480). A track selected during the load otherwise opened the run at 0, and the next tick counted the whole film in front of the resume point as read.
- A set whose ground up to the playhead is not covered cannot claim the landing (`landingWithheld=` on the delivery line), and the pass ends on the next authored set as it would have anyway.
- A store nobody reports to has no ledger to ask (`harvestReadCheck()` is nil), so a path without coverage notes behaves exactly as it did: the landing is not withheld and holes are read from harvest order.

**Cost.** The landing line is lost when a set really is still up but the proof is missing. That needs a set displayed long enough to span the whole unread stretch. Without the ledger, every normally authored set that ends inside such a stretch would publish over the new scene instead.

## Audio routes and object audio

How a track's audio leaves the engine depends on its codec and the pipeline. Host-facing detail is in [formats.md, Audio](formats.md#audio); this is where each route sits.

Terms in the table: JOC is the object-audio extension of E-AC-3 (Atmos in streaming); object audio is sound positioned in 3D space rather than tied to a channel; a speaker bed is a fixed set of speaker channels the objects are rendered into; APAC is Apple's spatial audio codec.

| Route | Native (loopback) | Software host |
| --- | --- | --- |
| Stream copy | Codecs AVPlayer decodes go into the fMP4 untouched, E-AC-3 JOC included. AVPlayer decodes the objects and sends Atmos on ([Dolby Atmos](formats.md#dolby-atmos)). | With `objectAudioRendering` on, a VOD E-AC-3 JOC track goes to the audio renderer compressed (`SoftwareEAC3Passthrough`) once the system's Atmos decoder is registered (`AtmosDecoderPrimer`). On tvOS, where the renderer plays that silent, the system decoder renders it to PCM first (`SoftwareEAC3AtmosDecoder`). |
| Channel bridge or decode | `AudioBridge` re-encodes what AVPlayer cannot take (TrueHD, DTS and the rest) to E-AC-3 or FLAC ([Audio bridge modes](formats.md#audio-bridge-modes)). | libavcodec decodes to PCM (`AudioDecoder`). This is the default for every codec, and always on live sessions. |
| Object render | With `objectAudioRendering`, TrueHD Atmos and DTS:X are rendered into a speaker bed by `SpatialAudioBridge` and muxed as PCM (`ipcm`) or APAC (`HLSVideoEngine+SpatialAudio.swift`). | The same bridge, wrapped by `SoftwareAPACProducer`, hands its packets to the renderer as sample buffers. VOD only. The audio-only FFmpeg host builds the same producer (AE#781). |
| Shaped bed (AE#923) | Night mode, a dialogue lift or a loudness target with no channel cap: the rendered bed is shaped before it is packed (`ShapedBedSink`), and E-AC-3 JOC skips stream copy for the system decoder's bed (`EAC3JOCBedBridge`, `HLSVideoEngine+JOCBed.swift`). | The same `ShapedBedSink` in the object render; E-AC-3 JOC shapes the bed `SoftwareEAC3AtmosDecoder` decodes (iOS and macOS register the Atmos decoder first). |

`SoftwareAtmosRoute` picks the software host's column per track.

**The object render** (`Audio/Spatial/`) is one bridge on both paths:

- **Decode.** `TrueHDObjectAudioDecoder` (over LibTrueHD) or `DTSXObjectAudioDecoder` (over FFmpeg's `dca` with FFmpegBuild's `x_heights` option) delivers the stream's channel presentation plus its objects or heights.
- **Regression.** `BedRegression` builds every speaker of the `SpatialSpeakerLayout` bed from the channel presentation alone. The objects and heights only steer that mix as statistics; they are never played themselves.
- **Output.** `SpatialBedFormat`: 24-bit PCM, or APAC over AirPlay (`APACEncoder`). On tvOS `AtmosOutputActivator` plays a silent E-AC-3 Atmos stream beside it, because some receivers otherwise never switch to Atmos.
- **Gates.** It needs the `TrueHDObjectAudio` / `DTSXObjectAudio` package traits (off by default), 48 kHz and OS 26 or later. TrueHD must be marked Atmos by FFmpeg, and DTS-HD MA must decode as DTS:X. Anything else, or any failure to start, keeps the bridge (or the PCM decode).

See [TrueHD Atmos with heights](formats.md#truehd-atmos-with-heights) and [DTS:X with heights](formats.md#dtsx-with-heights).

### Audio route lines

**The route is never read on the main actor for a log line.** The `audioRoute` lines (native `readyToPlay` and `settled`, the software session start, every route, rendering-mode and spatial change), the `otherAudio` and `silenceHint` fields of the interruption lines, and the route counts the native downmix warnings compare against all go through `AudioRouteDescription.readQueue`, one serial utility queue.

The reason is the audio server. Every `AVAudioSession` getter is a synchronous XPC call to it, and right after a load or a return to the foreground the HDMI or AirPlay route is renegotiating. Field hang reports caught the main thread blocked 2.5 to 5.5 s in these reads, mostly on Apple TV 4K (AE#1287).

The queue is serial, so one read is outstanding at a time and the lines keep their order. Use `AudioRouteDescription.log` for a new route line, and `AudioRouteDescription.channels()` when code needs the counts.

Three reads that steer playback follow the same rule. They go through one shared cache, `AudioRouteDescription.routeCache`. It reads the ports and the output latency on a second queue, `decisionQueue`, holds them in memory and reads again on every route change. It is first filled at engine setup.

- **`AtmosOutputActivator`** takes the route's ports from the cache, so a play right after attach still starts the silent Atmos stream inside that call. It runs again whenever a read lands, which is how it follows a route change. Before the very first read the route counts as empty and the stream stays off, as for a route in transition.
- **The renderer's clock start** (`AudioOutput`) needs the route's output latency to choose a start on the host clock or an unscheduled one. It takes it from the cache. When the renderer session goes active, `applyRendererAudioSession` stores the active session's value, and a read queued before that cannot overwrite it. With no value yet the start is unscheduled, which is correct on every route.
- **The bitstream passthrough policy** takes "is every output HDMI" from the cache (`BitstreamOutput.lastKnownRouteIsHDMI`). A load, a route change and the end of a transport change first await a fresh read (`refreshRoute`). Without that, the policy would still see HDMI right after a move to headphones and keep sending bursts there.

**A load that needs the route as it is now waits for a fresh read** instead of using the cache. `AudioRouteDescription.readOffMain` runs the read on `decisionQueue`, so it does not stand behind log lines, and the load suspends without blocking the main actor. Such a load has to check afterwards that it is still the current one.

- **PCM or APAC for a rendered bed** goes through `SpatialBedFormat.resolve`. It reads the route only when the two formats lead to different answers. An unknown route must not count as "not AirPlay" here, because the session would keep the wrong format until the next load.
- **The wireless AirPlay check** and the receiver's id for the video transcode of an iOS load, and the producer factory's own HDMI check before it builds bursts.

Some session calls still run on the main actor: the iOS AirPlay checks that react to a route change or a player flag, an iOS load's reads while AirPlay is already active (`airPlayAdjustedPlayback`, `settleHeldExternalPlaybackEdgeBeforeFreshLoad`), `BitstreamOutput.prepare`, which sets up the output for bursts, and the channel count passthrough reads when a load has no Continuous Audio answer yet.

## App backgrounding

None of this runs on Mac Catalyst. The `didEnterBackground` observer is not installed there, because hiding the app (Cmd-H) posts that notification on a Mac without a suspension behind it. Closing the only window posts it too, and `willTerminate` follows at once. In a probe app on macOS 27.2, `deactivate` and minimizing the window posted nothing.

The software path does not need its audio-only mode there either. With a VP9 title playing and the app hidden, the display layer kept taking about 24 frames a second and the audio lead stayed at 4.0 s, over 14 s on an M1.

### Background audio (iOS)

When the app goes to the background while playing, the engine keeps audio going instead of tearing the pipeline down.

**The decision.** Every entry point asks one pure, unit-tested function, `backgroundDecision(_:trigger:)` in `AetherEngine+Background.swift` (audit LIF-R201). The entry points are `didEnterBackground`, a pause (from `pause()` or from the player itself), a load or seek that settles, a PiP window closing, and the grace window's expiry.

- It first owes the decision while a load or seek is in flight. The load's own exit settles it.
- An interruption gets no hold of its own (review R-P5-1). A session a call paused gets the grace window like any other paused one. Only that window's background-task assertion keeps the app running, so a hold past it would let the app suspend with the whole pipeline, which is the `mediaserverd` wedge the teardown exists for. iOS does not promise an interruption ENDED at all.
- It does nothing for a session the background teardown already released.
- Otherwise it applies `backgroundAction(isAudioBackend:hasSoftwareHost:softwareHostHasAudio:keepVideoAlive:pipActive:state:retainPausedVideoPipeline:)` and, for the step, `backgroundStep(action:state:supportsGraceWindow:graceSeconds:)`.

- `keepVideoAlive` comes from `shouldKeepVideoAlive(enabled:pipActive:state:)` on iOS.
- tvOS tears down unless a PiP window is active (`shouldKeepVideoAliveTV`), for safety: a frozen decode session crossing a multi-hour suspension can wedge `mediaserverd`.
- On any platform a host can keep a paused session's pipeline through the background with `retainsVideoPipelineWhenBackgrounded` (AE#870, see [api.md, Background behaviour](api.md#background-behaviour)).

The host contract for all of this is in that api.md section; this page covers the mechanism.

**Native path.** Keeping audio alive just means not tearing down. `AVPlayer` under the `.playback` session keeps decoding.

**Software path.** There is no `AVPlayer`. The combined demux loop normally paces itself (audio and video) on the video renderer's `isReadyForMoreMediaData`. Once `AVSampleBufferDisplayLayer` stops draining in the background, that gate never reopens and audio would starve. So the host enters `backgroundAudioOnly`:

- The loop drops video packets and paces on the audio renderer (`AudioOutput.isReadyForMoreMediaData`) instead, which keeps `AVSampleBufferAudioRenderer` fed and the synchronizer running.
- On return to the foreground the flag clears, the video decoder and renderer flush, and video resyncs at the next keyframe while audio continues.
- A software host that renders no audio of its own never enters this mode (AE#739). The loop would have nothing to pace on and would drop the rest of the file within moments, parking the clock at end of media in the background. Such a session is released like a paused one and reloaded on return.

**VideoToolbox session.** The software host's VideoToolbox (VT) decode session is rebuilt on every return to the foreground. An iOS screen lock invalidates it, and in audio-only mode nothing decodes video to notice.

A loss seen while video is wanted (`kVTInvalidSessionErr` from a decode) is reported by `HardwareVideoDecoder.onSessionLost`. The host rebuilds the session and repositions to the playhead, so the picture comes back on the frame the audio is at. If that happens in the background, or VT refuses the rebuild, the recovery waits for the next foreground return.

**Scope.** The combined VOD loop, and live-without-DVR, which shares it. The DVR feeder loop is unchanged; `backgroundAudioOnly` also disables the live ring reader's headroom hold so the video gate does not stall audio when the display layer stops draining (see [architecture-software.md](architecture-software.md#live-audio-look-ahead-and-edge-rebuffer)). Test it headless with `aetherctl bgaudio` (see [cli.md](cli.md)).

### Paused-background grace window (iOS)

A paused session waits a short grace window before it tears down in the background (#127). Without it, the teardown would run as soon as the app goes to the background, and a 10-30 s app switch would pay a full pipeline rebuild (demuxer reopen, segment-plan scan, AVPlayer item reload).

**How it works.**

- The teardown is deferred by `backgroundTeardownGraceSeconds` (default 15 s; 0 restores the immediate teardown), held under a `UIBackgroundTask` assertion.
- `didBecomeActive` cancels the window, so a quick switch resumes on the live pipeline.
- At expiry the action is evaluated again (PiP can start, and lock-screen play can resume, during the window). The teardown runs while the app is still really running, never across an idle suspension. The assertion's expiration handler is a synchronous backstop.
- Each window ends only its own assertion. A window that expired is still draining its teardown (3.5 s) when the app can come back and leave again, and the new window's assertion must outlive that drain.
- The step decision is the pure `backgroundStep(action:state:supportsGraceWindow:graceSeconds:)`.
- A playing teardown (background playback disabled) stays immediate, because its audio would keep sounding through the window. tvOS keeps the teardown, with the same PiP and `retainsVideoPipelineWhenBackgrounded` exceptions.

**Hardening that ships with it.**

- Host seeks that arrive while the (re)built AVPlayer item is not yet ready are deferred (`shouldDeferHostSeek`), and the latest one replays at readiness. An early seek would clamp to 0 against empty seekable ranges and replace `load()`'s own startPosition seek.
- Hosts observe the published `isSessionReady` to gate corrective actions (restore watchdogs, position clamps), instead of guessing readiness from `currentTime` being stuck at 0.

### The loopback listener after a suspension

iOS and tvOS shut down the sockets of an app they suspend. The session's loopback listener is then dead, and `HLSLocalServer.ensureListening()` binds the same port again (AE#1217). It runs on `willEnterForeground`, before an AirPlay item swap, and before the engine reloads a stalled or dead item.

**The descriptor does not tell.** After the shutdown, `getsockname` still answers with the old port, and the accept loop's `poll` sees no connection to wake it (AE#1373). Only new connections are refused. So the check makes a non-blocking connect to `127.0.0.1` on its own port (`refusesConnections`), and only `ECONNREFUSED` counts as dead. A full backlog or a process out of descriptors does not.

**The dead socket is closed before the port is bound again.** `/dev/null` takes over its descriptor number, which the accept loop still owns and closes on its way out.

**When the port cannot be bound**, the session is rebuilt at its position on a new server. A session that cannot be rebuilt (`sessionReloadRefusal`) keeps the plain item reload, and its failure reaches the host.

To see this state on a Mac, call `pid_shutdown_sockets(pid, 2)` on a process with a listener. It is a private libc call, so it belongs in a probe, not in the engine.

### What a teardown hands the reload that follows it

The background teardown saves the viewer's track selection for the later reload: it parks a `BackgroundTeardownSelection` before `stopInternal` (the engine's internal teardown), and `reloadAtCurrentPosition` claims it once.

The reason: every other reload path snapshots the state it restores (the #170 subtitle carryover, the audio pick, the disc title) right before its own `stopInternal`. That only works while teardown and reload are the same call. The background path splits them. It tears down when the app sleeps and reloads on return, so a snapshot taken by the reload would run long after the state was wiped (#357, symptoms in [measurements.md](measurements.md#lost-subtitle-selection-after-a-background-teardown)).

How the two sources combine:

- The live read stays authoritative for what survives a teardown (the external registry, its ordinal counter, the host's subtitle authority) and for a selection made after it, which is newer intent.
- The snapshot fills only the fields the teardown wiped.

### Keeping the native host across a teardown

The background teardown also keeps one object: the `NativeAVPlayerHost` shell (`keepNativeHost`), which owns the `AVPlayer`. AVKit registers its MediaRemote Now-Playing client once per `AVPlayer` instance and never registers again against a swapped one (issue #15). A new `AVPlayer` would leave the system Now-Playing card dead.

On the way back, the reload decides whether to keep it with `shouldPreserveNativeHostAcrossLoad(backend:nativeHostSurvives:)`. That asks whether a host is still there, not which backend is running. The teardown leaves `playbackBackend` at `.none`, so checking the backend alone would throw away exactly the instance the teardown kept, and the card would be dead after the return (Sodalite#149).

A load that then routes to software or audio-only releases the kept host in its own dispatch branch.

## Now Playing routes

The engine publishes the system Now-Playing card and answers the remote commands only where the host opted in: `ownsAudioNowPlaying`, `ownsVideoNowPlayingSession` (plus `ownsVideoNowPlayingCommands`) and `ownsSoftwareNowPlaying`. Host contract: [api.md, Now Playing and the audio session](api.md#now-playing-and-the-audio-session).

`AetherEngine+NowPlaying.swift` decides per route, in one pure function (`nowPlayingPlan`), which of two ways it publishes. A secondary `sharedOutputRole` never publishes.

| Plan | Hosts | What the engine does |
| --- | --- | --- |
| Session commands | AVPlayer audio host and native video host, on iOS, tvOS and visionOS | The host's `MPNowPlayingSession` publishes the card from its player. The engine binds the transport commands on that session's center. |
| Shared center | Software host, FFmpeg audio host, every host on macOS (no `MPNowPlayingSession` there) | The engine writes `MPNowPlayingInfoCenter.default()` and answers `MPRemoteCommandCenter.shared()`. `SoftwareNowPlaying.swift` maps engine state to the card and commands to engine actions. |

**Session hosts.**

- The AVPlayer audio host owns its session unconditionally (exposed as `audioNowPlayingSession`). It keeps the overlay bound to the app across a background pause and carries `externalMetadata`.
- A preloaded next track keeps that session (AE#1288). It waits as a second item on the host's `AVQueuePlayer` with its own Now Playing info, so the card only changes its content at the join. A fallback load reuses the same host, so the session stays too. Only a media services reset builds a new host and session. On the FFmpeg audio host the engine swaps the shared center's dictionary at the crossing.
- The native video host creates one only with `ownsVideoNowPlayingSession`, read when the host is created. The video player also serves `AVPlayerViewController` hosts, and AVKit owns Now Playing there through its own private registration. A session claimed underneath AVKit costs that host its card and its working transport commands, so it is the host's call.
- That session lives on `NativeAVPlayerHost`, so it survives native-to-native reloads (issue #15). The identity staged with `setNowPlayingInfo(_:)` is replayed onto every fresh `AVPlayerItem` (readiness-gate master reloads, media fallback, in-place PiP swaps).

**Shared center.**

- The shared centers exist once per process. `NowPlayingArbiter` (#1041) keeps several engines from overwriting each other's card and both answering every command.
- The engine that claimed last holds the surface: it claims when it starts playing and on `claimNowPlaying()`. When it leaves, the most recent claimant still waiting takes over.
- Session routes do not enlist, because the system arbitrates between sessions.
- Between two items the card stays on the center until the next route publishes over it, so it does not blink out. `stop()` clears it, and so does a load on a route the engine does not own.
- A remote play reactivates the audio session first (iOS and tvOS). `nowPlayingCommandInterceptor` sees every command before the engine acts on it, and `setNowPlayingTrackCommands(next:previous:)` adds a queue's track buttons.

## Source connections

`AVIOReader` (`Demuxer/`) reads the engine's HTTP sources. These mechanisms change how it treats an origin (the server a source comes from). The host contracts are in api.md.

- **One request budget per origin.** `OriginRequestBudget` counts requests, not TCP connections, across every path a reader fetches on: the pump's ranges, detour blocks (out-of-order reads, for example an index at the end of the file), size probes and the side readers.

  A limit comes from the host (`maxConcurrentSourceRequests`) or is learned when the origin answers 429, 503 or 509 (#377). Speculative paths (prewarm, the still ladder) take a slot only when one is free right now. Parked slot and pacer waits wake at once when a caller cancels or closes a reader (`AbortSignal`), and multi-slot caps partition across active live HLS video and companion audio pipelines on a shared origin.
- **Held source connection** ([`heldSourceConnection`](api.md#heldsourceconnection), AE#377). The default reader ends its connection once its read-ahead window is full, and sends a new request every 8 to 16 MB the player consumes.

  Some origins punish repeated requests. Against those, `HeldSourceConnection` asks once and pulls over a `URLSessionStreamTask`, with the engine's own HTTP/1.1 framing. On the HLS VOD ingest the same option uses one persistent HTTP/1.1 connection per origin (see [HLS ingest](#hls-ingest-into-the-loopback)).
- **Slow connections** (AE#1504). A connection can be far too slow for the film while the next one is fine. HTTP keep-alive would hand it from one range to the next, so the reader leaves it behind.

  | While reads wait | What ends the connection | How often |
  | --- | --- | --- |
  | Any on-demand source | Less than 2 MiB in 20 s (about 0.8 Mbit/s), or less than the source's average bitrate if that is lower | Every time |
  | The average bitrate is known | Less than that average over 20 s from its first byte, or over a range | Once per stall |

  A stall starts when a read has to wait. It ends when the window holds a second of playback again (8 MB at most), or when a producer restart moves playback to another position. So a link that is simply slow pays for one extra connection per stall.

  Within the same stall, a further connection is only left behind when it brings less than a quarter of the best rate since the last replacement. That is a second bad connection, not an uneven link.

  The 20 s stretches follow each other. A connection that turns slow in the middle of one can take up to 40 s to be judged.

  A range is measured without its first second, in which a distant connection is still getting up to speed, and only when at least another second follows.

  The next request runs on a new `URLSession`, because `URLSession.flush` does not force a new connection ([measured](measurements.md#what-replaces-a-slow-source-connection)). Only the playback reader is measured against the average, and not in these cases:

  - On a held connection, whose origin may refuse the next request.
  - While the origin is refusing requests (429, 503).
  - On an origin known to take one request at a time.

  A connection that brings nothing at all for 20 s is ended too, and the next request then also runs on a new session. Over HTTP/2 it would otherwise go out on the same dead connection. A live source, an origin that is refusing requests and one that takes one request at a time stay on their session.

  A live source arrives at its own bitrate, so neither rule in the table applies to it. A Matroska file whose declared duration may be its end timestamp (AE#1236) counts as one with an unknown average.
- **Sequential origins** ([`sequentialOrigin`](api.md#sequentialorigin), AE#693, AE#958). An origin that ignores `Range`, or answers ranges it does not honour, is read as one long unranged GET. The session plays front to back, and seeks land only inside the resident span that reaches the producer's frontier.
- **An archive that starts mid-GOP** (AE#958). When the probe found no H.264 SPS/PPS (the parameter sets a decoder needs first), the session starts at the first keyframe that carries them, on demand as on live. Without them in the init segment, AVPlayer refuses the item with `-19601`.

  An undeclared origin that fabricates ranges is caught at the first ranged reconnect and fails as `.sourceFabricatesRanges`. `$isSequentialOrigin` reports it ([Sequential origins](api.md#sequentialorigin)).
- **Prewarm** ([Warming a source](api.md#warming-a-source-before-it-is-loaded), #551). Prewarm fetches a source's first bytes before the host loads it, so the start is faster. `AetherEngine.prewarm(url:httpHeaders:byteBudget:startPosition:vodSegmentDuration:)` is static and needs no engine.

  `SourcePrewarmFetcher` issues one ranged GET from byte zero, plus a tail request only where `SourcePrewarmPlan` says the open will look there. `SourcePrewarmStore` keeps the bytes in memory, keyed by URL and headers, and the next `load()` of that URL takes them. Prewarm keeps a `URLSession` of its own, so a warm never takes the two connections per host that a playing reader's detour and tail fetches share. A load with matching headers can take over an in-flight prewarm once 256 KB have arrived, cancelling the remaining speculative work.

  With a `startPosition`, the warm also reads the place a resumed film begins at. `SourcePrewarmStartPoint` opens the head and tail as a sparse file and plans segments from the index there, with the planner the session uses. The first data connection still starts behind the head. When playback reads the span, the reader moves the connection behind it.
- **Matroska opens.** The player can fetch a distant index while the header downloads. It reads the SeekHead after 16 KB on a cold open or 64 KB during prewarm. Prewarm overlaps requests only where the origin permits it.
- **Resume.** A producer starting at a later segment skips the trip back to byte zero. With `boundsResumedHeadFetch` on, the first read of a resumed load also asks for only 4 MB.
- **Forward seeks.** The player keeps the connection for short skips and reconnects for longer ones. Download speed and connection latency set the cutoff. An origin that is pacing requests after a 429 or 503 keeps the full 8 MB, since each reconnect there draws more refusals. Time parked behind a full window does not count toward download speed.
- **Scrubbing back.** When a seek discards the read window, the player keeps up to eight complete 4 MiB blocks nearest the cursor. A return to those bytes needs no new request. They take only free room in the block cache or an older kept block's place, never a block fetched over the network.
- **Detour block budget** ([`detourBlockBudgetSeconds`](api.md#detourblockbudgetseconds)). A detour block waits at most 4 s before the reader gives up on it and reconnects at that offset (#93). A host whose origin serves only the blocks it already holds at once can lower that wait for one load. `DemuxerOpenProfile` carries it to the playback reader and every reopen.
- **Tail prefetch and resumed head** ([`sourceTailPrefetchBytes`](api.md#sourcetailprefetchbytes), [`boundsResumedHeadFetch`](api.md#boundsresumedheadfetch)). An open asks for the head and, beside it, for the last 64 KB (#281). A host can raise the second for files with a large index at the end, and bound the first to 4 MB when the load resumes somewhere else. Both are set in `playbackOpenProfile`, so the probe, the loaders and the reload rebuild agree.

- **Shared source bytes** ([`sharesSourceBytes`](api.md#sharessourcebytes)). How it works in detail: [the spec › As built](notes/shared-source-bytes-spec.md#as-built).
  - **One store per load.** `SourceByteStore` (`Demuxer/`) holds the source bytes the session fetched, in 4 MiB blocks. `DemuxerOpenProfile.withSourceByteStore(_:)` hands it to the playback reader, every reopen, the subtitle forward prefetcher, the native subtitle readers, the attachment reader, the Atmos confirmation pass, the I-frame reader and `makeFrameExtractor()`. An extractor from `makeFrameExtractor(url:)` looks the store up by URL and headers at each request (`SessionByteStoreLookup`), and gets none on a one-request origin.
  - **A plan before each request.** A reader asks the store first. Bytes it holds, or bytes another reader's connection is about to bring, come from the store (`StoreFeedTransfer`). Otherwise the reader claims the range, fetches it and writes it into the store. The pump takes a side reader's range over and never waits on it.
  - **The rank is set, not guessed.** `DemuxerOpenProfile.sourceStorePriority` makes the pump's profiles the playback reader. Every side reader is made with `asSideReader(label:)`.
  - **Fail closed.** The first response's length, strong `ETag` and `Last-Modified` key the store. A response that disagrees, or a fabricated-range origin (`RangeHonestyProbe`), empties the store and turns it off for the session.
  - **Native sessions.** The session installs the store on its own open profile before `start()`, so restarts and keyframe reads use it. Companion audio keeps its own bytes.
  - **Disk tier.** A complete block that memory evicts moves to a `source-bytes/` folder inside the segment cache's session folder (`SourceByteStoreDiskLink`). It takes only what the segments leave of the retention budget, and segments come first. `stop()` detaches it before the cache deletes the folder. A hard disk limit or a free-space reserve keeps the store in memory. Live sessions have no disk tier.
  - **One-request origins.** On a `heldSourceConnection` or `sequentialOrigin` the one connection writes into the store, and side readers read only from it (`AVIOReader.readsStoreOnly`). A side reader waits for bytes the playback reader will bring, and reads end of file anywhere else. It never sends a request of its own.
  - **Diagnostics.** `aetherctl play` counts network and store bytes per reader label (`SourceReaderByteLedger`).
  - **Measured** in [play: shared source bytes](measurements.md#play-shared-source-bytes): on a held connection at 18 Mbit/s with subtitles and seeks, 210 MB against 290 MB and a third of the rebuffering.

These apply to the software host too: it reads through the same `AVIOReader`.

## Timeline origin on the remote HLS bypass

[`timelineOrigin`](api.md#timelineorigin) puts a stream that starts mid-item on the item's timeline. AVPlayer counts an HLS item from its media playlist's first entry and ignores the segments' timestamps for that (measured on macOS 27: segments stamped from 30 s still play from 0), so shifting timestamps cannot move its clock. The engine changes the playlist instead.

- The bypass always mounts the AE#495 relay for such a load (`prepareRemoteHLSStandIn`), and `HLSOriginRelay` passes every media playlist it serves through `RemoteHLSTimelineGap.prefixed`. Masters stay as they are.
- The prefix is `#EXT-X-GAP` entries of at most the target duration (a fractional one is floored) that add up to the origin to the millisecond, placed after the playlist's header tags and `EXT-X-MAP`. It adds no discontinuity and keeps `MEDIA-SEQUENCE`, so each refresh of a growing `EVENT` playlist gets the same prefix, including the first one that lists no segment yet. A forward `EXT-X-START` moves by the origin, and `EXT-X-VERSION` is raised to 8, the version that defines `EXT-X-GAP`.
- The #316 whole-program subtitle rendition is one entry of `origin + program`, since its cues are item time already.
- A seek below the origin never reaches AVPlayer (`timelineGapTarget`), and during `.loading` it is refused before the #178 stash, since the origin is a load option and needs no settled session; one within 0.05 s of it lands on it (`timelineSeekLanding`), and a growing stream (duration 0) is not clamped to 0 but to the listed end (next bullet). `TimelineGapObserver` watches `timeJumpedNotification` for jumps the engine did not make and reports a scrub once, 0.3 s after its last jump. Both publish `timelineGapSeek`, and neither snaps back.
- The listed end is the end of the range the item reports as seekable plus its `recommendedTimeOffsetFromLive`, because AVPlayer keeps that range a hold-back short of the playlist (6 s with 2 s segments) and still plays and lands seeks in between. The bound is never below the playhead, which can catch up with the last refresh.
- The engine's `duration` stays 0 for a playlist opened while it still grew, even after `EXT-X-ENDLIST`, because the host reads it once, at `readyToPlay`. So `duration` reads `origin + stream` only for a load that found the playlist finished.
- The item itself does get a finite duration after `EXT-X-ENDLIST`, and its seekable range then reaches the real end (measured on macOS, PR #1475). `recommendedTimeOffsetFromLive` still reads 6 s there, so the hold-back counts only while the item has no duration.
- On tvOS that range can instead collapse onto the end when the `EXT-X-ENDLIST` arrives during playback (`seekable=[64.33-64.33]` with everything loaded, tvOS 26.6.1, PR #1540). AVPlayer then refuses a seek to exactly 0 and lands every later one. `NativeAVPlayerHost.startWasRefused` recognises that, the seek is asked again once at 0.05 s in the same generation, and `canSeek` stays true.
- `HLSOriginRelay.stop()` sets a flag under the lock its fetches create tasks under, so a request still in flight when the relay stops fails with a 502 instead of creating a task on the invalidated session, which raises an uncaught exception.

## Shared outputs and the display switch

**Several engines in one process.** Each `AetherEngine` has its own loopback server, caches and hosts. The audio session, its preferred channel count and the panel's display criteria (the TV's video mode) exist once per process. `SharedOutputCoordinator` keeps track of which engines still use them: an engine joins when a load starts and leaves on a final teardown.

- The audio session is released only by the last engine out.
- The preferred output channel count is the widest playing source.
- A display criteria reset waits for the last engine.
- Every engine's audio session activation and release run on one queue, so they keep their order.
- A `.secondary` `SharedOutputRole` (a multiview tile, say) never writes display criteria and never publishes Now Playing (Sodalite#175).

Disk retention is shared the same way, through `RetentionClaims`. Host contract: [api.md, Running several engines at once](api.md#running-several-engines-at-once).

**Display criteria and the play gate.** On tvOS `DisplayCriteriaController` writes `AVDisplayManager.preferredDisplayCriteria` (dynamic range and frame rate) before the item loads, so the panel's mode switch runs in parallel with the start. Elsewhere it is a stub. `DisplayCriteriaOwner` says who writes for a load: the engine (the default), AVKit, or the host.

After the session is built, a play gate (`waitForSwitch`) holds the start until a switch settles, on the native and the software path alike. When the engine wrote the criteria itself, elapsed load time since that write is credited against Stage 1's brief (200 ms) start grace while still running an immediate entry poll. `isAwaitingDisplaySwitch` is raised around that gate (AE#1000). `playbackPhase` reads `.loading` throughout, so this flag is how a host tells a panel wait from a source wait. Details: [api.md, Display criteria](api.md#display-criteria).

**The panel's rate before the write.** The write for an SDR title asks for a refresh rate and nothing else, and tvOS does not always announce the end of such a switch. So the gate may also open once a display link reads the requested rate. That only counts when the panel did not have to switch to get there, because the link reads the new rate long before the TV shows a picture again (AE#950). The engine therefore reads the panel's rate before it writes. On a fast source the write can come before the display link's first tick, and then it waits for that tick, for at most 50 ms (AE#1522).

**A panel at a multiple of the title's rate.** 29.97 fps on a 59.94 Hz panel needs no switch, each picture just shows twice. A multiple alone does not prove that, because the TV may still be about to switch to 29.97 Hz. So the gate wants to see it for 300 ms without a break (#449). When the panel ran at that multiple before the write as well, in SDR and with no switch under way, the gate opens on the first reading (AE#1523). On the Apple TV that was measured on, tvOS kept such a panel at the multiple in every start. That matters by more than the 300 ms. tvOS announces a mode switch of about 2.5 s for such a write although nothing changes, and AVPlayer waits for its end when `play()` comes too long after the item is ready. Numbers: [measurements.md](measurements.md#play-vod-start-and-seek-levers).

**When the panel may be in HDR, the 300 ms stay.** From a home screen in HDR the same write is a real switch. The engine recognises that by raised EDR headroom (how much brighter than SDR white the screen can go) or because the panel has shown HDR since the app last went to the background. On an Apple TV whose headroom always reads 1.00, an HDR home screen looks like SDR until the first HDR title, and the gate then opens at once.

The software path decodes during that gate and holds the result until it is over (AE#800), see [Decoding during the play gate](architecture-software.md#decoding-during-the-play-gate-ae800).

Once a switch is known to have started, the gate ends on tvOS's mode-switch end notification, a rise in EDR headroom, or the system's in-progress flag clearing, whichever comes first, and otherwise at a cap. Before a start is seen, the flag alone does not end the wait, because it is unreliable right after a write.

The flag can also stay set long after a switch has ended. On one Apple TV 4K (3rd gen, tvOS 27.2.1) it read true for 8 s after the end notification, with the panel idle. A gate that opens with both a start and an end on record therefore does not wait for another end. It watches for a follow-on switch until one second after the recorded end, and waits that one out if it starts (AE#1067).

**The mode check line.** About 2.5 s into every tvOS load the engine logs `[DisplayCriteria] mode check`: the content rate, the rate it asked for, the panel's measured refresh rate, and `player=`, the frame rate AVPlayer itself reports. A judder report can then tell a panel that ignored the request from one that took a rate that does not divide the content.

The `player=` value needs care, because its getter (`currentVideoFrameRate`) can block for seconds while the item comes up (AE#1228). So it is read only after the player has played for 1 s without a stall, at most 10 s into the check, and off the main actor. Only one such read runs per process; while one is stuck in the getter, the next check skips it. `player=n/a` therefore means a paused mount, a start that took longer than that, the software route (no AVPlayer), or a read still stuck from an earlier load.

## Live sources

How the engine joins a live source that opens with a backlog, and how it recovers when a live source reconnects, replays media it already sent, or changes shape. This page covers the native stream-copy path, playlist renewal and recording. The software host's live admission and its no-DVR loop are in [architecture-software.md, Live sources on the software host](architecture-software.md#live-sources-on-the-software-host).

### Joining after a connect backlog

An initial `.fastZap` join of a source the engine cuts itself holds its first manifest while the source's connect backlog is still landing. Its mount seek then waits for the first playlist the item loads: when that playlist holds the backlog, AVPlayer places the item itself. Host-facing summary: [api.md › A raw stream that opens with a backlog](api.md#a-raw-stream-that-opens-with-a-backlog).

**Why.** AVPlayer places a live item once, against the first playlist it loads. A playlist shallower than the holdback is joined at its first segment. A deeper one is joined at the latest segment that still has a holdback of media after it. Nothing on the loopback route moves the item later. So a window served two segments into a backlog that keeps landing starts the session the backlog minus the holdback behind the live point, for good.

**The hold.** At each exit of `VideoSegmentProvider.waitForFirstLiveSegment` that would serve the first manifest (the outer deadline excepted), the gate asks `LiveEdgePolicy.connectBacklogStillLanding`:

- The rate is the read head's (`LiveReadHead.rateSinceSample`): media read per wall second since the newest reading at least 0.25 s old, the span the software host judges its own burst calm over. A head that read nothing in that time reads 0, so a source that hands over media in chunks reads calm between them. A timestamp jump inside the backlog reads as a burst, or as not yet measurable; the bound ends either.
- Above 1.5 x real time, or not yet measurable, the gate holds. The window it would have served stays admitted: from then on the gate judges only the hold, on the latest window, and never goes back to waiting for a cushion or a grace. A longer GOP that lands during the hold (a higher TARGETDURATION, a window short of the new cushion) cannot extend it.
- The gate looks again every 50 ms, or sooner when less of the bound is left. It serves once the rate is calm, or 1.5 s after the first moment it could have served. That bound is the whole wait the hold adds. The software host bounds its own wait for the same burst the same way (`SoftwareLiveJoinPolicy`).
- A source that stops during a hold ends it: a custom reader's EOF or read error halts production, and the gate serves the window it held. A stop (`cancelWaiters`) ends the hold without serving. Nothing of a hold outlives the wait that ran it.
- It does not wait for a backlog that lands too slowly to matter (`LiveEdgePolicy.connectBacklogCanMoveTheStart`). It says so only once the read head has been reading for a full second (`LiveReadHead.secondsReading`): a connection is still speeding up before that, and one IPTV channel that read 5.8x after half a second had delivered 24 s by 1.7 s. Until then the hold goes on. The gate projects the rate, averaged over the read head's last 1 s, to the bound. AVPlayer sees finalized segments only, so the depth by then is the larger of two counts:
  - **By segments:** at least one cut per longest segment of the window read past the last cut, each at least the shortest segment long. On a steady cadence that count is exact. On an uneven one it is low, because a short first segment sets the length of every segment to come.
  - **By media:** everything read past the last cut, less the one segment that is still open at the bound. That one counts as the longest segment of the window, or as what is open now if that is already more. The playlist prints each entry at most 0.5 ms short, and an ordinary cut comes no sooner than 0.5 s after the last. That makes at least 999 ms for a second of media from ordinary cuts, which is what this count uses, rounded down. A cut forced by a discontinuity can come sooner, so a run of those can print slightly less.

  Both are an estimate, not a guarantee. They assume that no later GOP is longer than the longest so far. If one is, less is finalized at the bound than counted, so a wrong guess can cost up to the 1.5 s bound without moving the start. The gate keeps no headroom for that: a needless wait costs that much once, while a wait skipped by mistake leaves the whole session behind.

  What is already finalized after the window's head counts in full. The cuts are predicted on raw time, which is what the cutter reads. The depth they reach is compared as the playlist prints it, each entry and the holdback in whole milliseconds, which is what the placement below judges: a sum that rounds onto the holdback in print reaches it. The holdback is the one a serve now would take. For an origin remembered as bursting that is the raised one of its unit, though it is set only at the seal. The window is the one a playlist build would list now, from the same calculation (`liveWindowLocked`: the observed cadence, the retention budget, the resident floor). The start moves if those segments hold a holdback after the head, or if the window slides, which moves its head toward the live point. If neither, AVPlayer would start at the same head anyway, only later, so the gate serves now.
- The first-serve line says how long it held and the last rate it read (`held 0.295s for the connect backlog to land (read 0.9x)`). For a slow backlog it says `connect backlog landing too slowly to move the start (read 3.7x)` when the gate never held, and `held <seconds>s, then the connect backlog landed too slowly to move the start` when a hold had begun, each with the rate it projected. A hold a stopped source ended says `held <seconds>s for the connect backlog, then the source stopped`.
- The rate can read calm before the cutter closes the segment that holds the end of the burst, because that segment's closing keyframe arrives in real time. The window then lacks that segment, and AVPlayer starts one segment further back than it could, still at the edge (measured with 2 s segments: a first reading 2.2 s behind, against 0.2 s when calm was judged over 0.5 s).
- Three cases still start later than without the hold, by at most the hold. The rate cannot be read in the first 0.25 s, so a backlog too short to move the start still waits that long. A link too slow to move it waits until the source has been read for a full second, usually less than half a second after the gate could have served. And a backlog that slows or ends during a hold has already been waited for: the gate serves as soon as it sees that, from the head it would have served anyway.

`loadNative` arms the hold before the AE#851 wait, for an initial join with no start position (`LiveReloadPolicy.holdsFirstServeForConnectBacklog`). The provider takes it only for `.fastZap`, a source it cuts itself (no `LiveCadencePolicy`) and no `liveEdgeCushionSeconds` (`armConnectBacklogHold` returns whether it did).

**The placement.** A join the provider took has its mount seek decided by the first playlist the server delivers to the item, not by an earlier look at the window. The window can still grow between the first serve and AVPlayer's request, and a playlist can list fewer segments than the provider holds.

1. After the wait, `loadNative` asks the provider for the placement (`requestFirstLiveWindowPlacement`), and the host makes no seek at mount (`NativeAVPlayerHost.load(defersLiveMountSeek:)`).
2. The next item to attach takes the request (`armLiveItemAxisStatement`, the AE#446 attach hook). An item swapped in before that playlist drops it.
3. Each video media playlist built for that item carries what it lists, as printed: each `EXTINF` and the `HOLD-BACK` in whole milliseconds (`FirstLiveWindowCandidate`). The server publishes it only once a GET has written that response whole (`publishFirstLiveWindow`), because AVPlayer places the item against the playlist it received. A failed write, a HEAD, the audio rendition and a response that lists no segment leave the request for the next response, so an empty live window stays retryable. A response built for an item since replaced, or for a playlist generation since retired, answers nothing. Of two responses written whole, the one whose last byte went out first answers. Its last send and its publish happen together under one server lock (`sendPlacingPlaylist`), so a thread that pauses between its write and its publish cannot be overtaken by a later write. Every send there is nonblocking: a full socket buffer releases the lock and waits for room outside it, so a client that stops reading holds up no other connection. The item's AE#446 axis is committed with the placement, from that same response, or neither is.
4. `LiveReloadPolicy.playerJoinsPastWindowHead` compares the entries after the head with the holdback, at that precision. When they reach it, no seek is made, as for a rejoin, and AVPlayer joins at the edge minus `HOLD-BACK`. Otherwise the host seeks to the window head then (`settleDeferredLiveMountSeek`), which is the cushioned edge. A window served as finite (`ENDLIST`, after the source stopped) counts as shallow and gets that seek.

- A seek to 0 against a playlist that holds a backlog points a backlog behind AVPlayer's own target. That is the shape that never became ready on a tvOS 26 rejoin (see `LiveReloadPolicy`). On macOS AVPlayer overrode it, and once in four runs the item sat 2 s with nothing placed first. Deciding from the window at the first serve could still make it: segments that land before the request turn a shallow window deep.
- An item already ready to play when a shallow first playlist answers has placed itself at that playlist's head, so the late seek is not made (`mount seek not made: the item was ready`).
- A host seek made before the first playlist owns the item's position. The mount seek is retired: no seek to the head after it, and its landing stands (`mount seek retired: a host seek took the item over`).
- One ordering is not closed: a build that took its snapshot before a replacement on the same provider can carry the new item's identity, and so decide the seek from a playlist AVPlayer did not place against. The worst outcome is the seek to the window head, which every initial live join made before the placement existed.
- A load with a start position takes neither the hold nor the placement, so its seek stays at mount.
- The placement is asked whether the gate held or not. A gate that enters after the backlog has landed serves a deep window without a hold.
- The host logs `mount seek waits for the first live playlist`, and the engine the decision: `live join: first playlist 9 segments / 18.000s, holdback 9.000s: AVPlayer places the item (no seek to the window head)`.

Measured: [measurements.md › Live join: a connect backlog on a raw stream](measurements.md#live-join-a-connect-backlog-on-a-raw-stream).

### Catching up after a stall or an outage (live-only)

A live session on the loopback with no DVR window moves back up to the live point after a stall or a source outage (AE#1304). A source that pauses and then hands over its backlog at once would otherwise leave the picture the length of the pause further behind after every interruption. The software route has done the same since #882 ([architecture-software.md › Live audio look-ahead and edge rebuffer](architecture-software.md#live-audio-look-ahead-and-edge-rebuffer)).

The target is `LiveReloadPolicy.catchUpTarget`: the producer's newest complete segment minus the playlist's `HOLD-BACK` (`LiveEdgePolicy.holdBackSeconds`, with `liveEdgeCushionSeconds` or the burst holdback when that is deeper), never below the oldest resident segment.

A target less than one target duration ahead of the playhead means no move. A viewer at the edge sits between `HOLD-BACK` and `HOLD-BACK` plus one segment behind the producer, so a smaller gap is that sawtooth and not a backlog. The same margin keeps an outage swap from replaying: AVPlayer joins at a segment start, at most one segment before the target. The software route holds the same band (`SoftwareLiveHoldback.resumeCatchUpSpanSeconds`).

- **Stall.** The `isBuffering` edge arms one pending catch-up (`pendingLiveCatchUp`: item generation, seek generation, held position), but only after the item has played once, outside a seek, and when the stall began within one target duration of the producer's newest segment (`LiveReloadPolicy.stallStartsAtEdge`). That is where AVPlayer starves. A viewer further back stalled for another reason and keeps their place. Each live window publish asks it again (`catchUpAfterLiveStall`). After 0.5 s of playback (`stallCatchUpLeadSeconds`), so a burst that lands with the resume is not cut in half, it seeks once through `seekToLiveEdge`. It waits while the item can reach no more than one target duration ahead, because its playlist is still the one from before the burst (`LiveReloadPolicy.catchUpReachesTarget`). It retires after one target duration of playback when the segment cache holds no backlog to catch up to (a quiet source), after four target durations in any case (`LiveReloadPolicy.stallCatchUpExpired`), and a pause, a host seek, an item swap or a stop drop it.
- **Why the cache decides.** The checks and AVPlayer's view of the item's edge both run on the main actor, while AVPlayer plays on when main is busy. A late check can find the backlog cached and the edge not yet updated, and the old one-segment rule then retired the catch-up without a move (AE#1328). With the backlog resident it now waits for the edge.
- **Outage.** When a window closed with `ENDLIST` runs out and the source is delivering again (`handleLiveOutageWindowExhausted`), the swap carries no held position if the target is past it. AVPlayer then places the fresh item at its own edge minus `HOLD-BACK`. Otherwise the held position is carried as before (AE#446).
- **Outage, backlog still landing.** The swap is decided on the first segment the source cuts again, and the rest of a burst often lands just after it (measured: the decision at 12:00:20.325, ten segments cut from .360 to .377). So a live-only swap that carried the held position marks the fresh item (`liveCatchUpAfterOutageSwap`). Once that item plays, with its AE#454 fallback seek done, it gets the stall's pending catch-up with `cause` `.outage`, and keeps that cause if it runs dry before it reloads its playlist.
- Both send `liveResumeClamped`, with `cause` `.stall` or `.outage`. For the outage the skipped seconds are those of the target at hand-off.

A session with a DVR window keeps its place: there the held position is rewind the viewer is entitled to. That holds for the window the load asked for (`LoadOptions.dvrWindowSeconds`) even after an expired capacity lease withdraws the effective one. `LoadOptions.rejoinsLiveEdgeAfterStall = false` keeps it for live-only too, for a host that keeps its own rewind. `aetherctl live --live-only` sets that, so its freeze leg still checks the AE#446 hand-off.

### Exact overlap after a live source reconnect

After a reconnect a live source often re-sends media the engine already has. On the single-demuxer path the engine removes that overlap only on proof.

**Proof of replay.**

- A rollback in timestamps alone is never proof. A rollback to a retained packet's DTS/PTS can open a provisional candidate (a run of packets suspected to be a replay), even if the first payload differs.
- Only exact DTS, PTS and compressed-payload SHA-256 matches count as replay evidence.
- Candidate packets are buffered until both tracks pass their previously admitted frontier (the newest packet already accepted on that track). Then the old media is removed, and new media continues on the existing timeline.

**Damaged boundaries.** A reconnect can cut a transport/PES packet in half. Two simple answers fail there: forwarding the whole candidate after one mismatch replays old pictures, and reopening right after that mismatch keeps hitting the same damaged boundary. So:

- A short unmatched run that includes the first packet of either track is quarantined, within a bounded source-time interval and a bounded unmatched-packet count per track.
- Before any exact match on a track, the first unmatched timestamp anchors that bound.
- Untimed packets stay under the producer's overall byte/packet limits and the source watchdog.
- A damaged picture at the end of a program is let go when the next program starts on a lower clock. Held across that step, it gave the next overlap an end in the old program's time, and every packet was held until the clock came by there again.
- Later exact matches, or crossing that track's old frontier, complete the interval. Discarding a candidate with gaps also requires distinct matching timestamps on every participating track.
- Prolonged divergence, EOF, a read failure, or the scan limits still interrupt a confirmed prefix without forwarding it.
- A short unconfirmed programme boundary keeps normal discontinuity handling.
- A source clock reset with different content is never classified as replay on its timestamps alone.

**A new connection that starts before a clock restart.** A connection that is replaced shortly after a clock restart can resume in the program before it, on that program's clock, and then cross the restart a second time. The guard above only looks behind the current clock position and starts over at every restart, so the end of the old program and the start of the new one played again. `LiveProgramReplayFilter` sits in front of it, on both paths:

- It logs `historySeconds` of what was read, per stream and in read order, by timestamps modulo 2^33 and SHA-256. libavformat can present one source time with or without its wrap correction.
- A repeat is that log read a second time. The filter finds the place where the new connection landed and only moves forward from there, so every match lies behind the one before it. The log has an end, and so has a repeat.
- A source that airs the same file again sends the same packets as one that steps back. When the newest keyframe has aired before at the same source time, less than `loopSeconds` ago, the source is looping and nothing is dropped. And an origin sends what is past in one piece: when the repeat runs less than `minimumPace` times faster than live over `paceSeconds`, it is let go.
- It acts only within `reconnectWindowSeconds` of a replaced connection (`AVIOReader.liveConnectionReplacedAt`), and only until that connection has delivered `maximumOutgoingPictures` new pictures. A file that comes again later is left alone. The time counts from the new connection's first byte, not from the request.
- A packet that lands in an earlier program starts a check. Two pictures have to match exactly before anything is dropped. Until then every packet is held, for at most `checkSeconds`, and all of them go on when the proof does not come. A landing in the program being read is the guard's matter, unless another stream has crossed the restart already: the connection can be cut before one whole picture of the new program was read.
- A picture of the repeat that is not in the log is held together with what follows it. The next match proves the first connection had lost it. Without one for `missingSeconds` it is other media, and all of it goes on.
- A producer that takes over from another one gets the log up to the last packet that was used. What comes behind the filter sees one continuous stream and one restart. The log line is `[LiveReplay] the new connection resumed in the program before the last clock restart`.

**Reopen.** A supported source reopens inside the same cache. Its fresh producer receives the bounded history of accepted packets and the source frontiers.

- A seek, channel change or independent load starts without that history.
- The failed socket is retired before the replacement opens.
- Changed track layouts ask for fresh host negotiation.
- Bridged audio takes part. The guard reads the source's packets before the bridge, with the source's timestamps and payload, so the encoder's own clock plays no role. It used to be excluded, and a session with MPEG-1 Layer II or HE-AAC sound showed the overlap again. With bridged audio the guard looks for a replay only behind a new connection, because a short file that airs over and over repeats itself exactly too.
- Separate side-audio sources are excluded from paired replay recognition, because they have a clock of their own.

**Watchdog and host retry.**

- The cutter watchdog tells a bounded overlap scan apart from a stuck cut, while still detecting source starvation. The guard belongs to the producer thread.
- Repeated source loss parks acquisition after the existing bounded reopen budget.
- A host that opted in with `hostRetriesExhaustedLiveReplay` gets `liveSourceReplayExhausted`, which hands it the retry timing. It can call `retryLiveSourceRecovery()` without replacing the cache or the consumer item.
- Stop or replacement cancels the pending retry, duplicate requests are merged, and resumed production restores the provider's blocking-reload capability.
- Application backoff and error display stay with the host.

**Corrupt packets.**

- Corrupt packets with usable timestamps can still match identical, previously accepted bytes. An MPEG-TS continuity flag alone does not invalidate that proof.
- Corrupt packets are held in source order during a candidate. A completed paired verification discards damaged boundary packets, even when their usable timestamps are already past one track's retained frontier.
- Ambiguous candidates keep their packets.
- This does not discard arbitrary damaged packets during normal playback, and does not reset a decoder on a transport warning.

**Diagnostics.** Per-track and per-action diagnostics are rate-limited and include source timestamps or `missing`, never URLs.

- `forwarded` means the packet reached the normal pump path, not that a corrupt picture was shown.
- Native `LagDiag` clock progress follows the AVPlayer clock. `videoFrames=unavailable` records that it is not a rendered-frame counter, and unavailable drop counts show `-` instead of zero.

### Live replay boundary

Live packet admission also protects the outgoing transport boundary: the last packets before a reconnect, which the cut may have damaged. The engine holds a damaged picture there until the replayed media proves a clean copy exists.

- A timed, flagged (marked corrupt) video packet beyond admitted history is held, while earlier intact pictures and audio continue.
- Exact replay on the participating tracks can supply the clean returning frame. The flagged packet is discarded only with that evidence.
- Good pictures that the outgoing parser releases late do not complete a track before its replay is traversed.
- Verified pending video is ordered by decode timestamp, exact returning copies are removed, and the settling frontier covers every retained good packet.
- An ambiguous boundary, EOF or read failure keeps its packets and admitted history. A clean outgoing picture cannot release the boundary on its own.
- Held intact pictures define a provisional replay horizon, while the replacement for the damaged picture stays fresh media until admitted. Only committed packets enter retained source history.

**Limits.** The lookahead covers sparse-video cadence as well as the bounded source interval. The held-video packet count is capped, and it and the source interval bound the lookahead. The transport and no-cut watchdog deadlines handle a source that stops delivering.

**Tests.** Encoded long-GOP H.264/AAC replay tests decode both the admitted software packets and the remuxed fragments, and compare every picture with the original.

### A live MPEG-TS clock that starts again from zero

A live MPEG-TS source can start its clock again near zero on the connection it holds and carry on with new media. It happens at a file boundary on a channel made of files, and in the middle of a program when the origin's encoder or muxer starts again. libavformat reads the step back as a 33-bit wrap and adds 2^33 ticks, so the media after the restart arrives about 26.5 hours ahead. An origin that restarted its stream and sends media again looks the same in the timestamps (#405). The pictures tell the two apart.

- **The check.** The timeline is rebased in place at once, and `LiveClockRestartCheck` compares the next `followedKeyframes` video keyframes with the latest ones the pump accepted, by SHA-256. Three different ones in a row that repeat three played in a row before the restart are a replay: the pump ends with `sourceReplay`, as before. Anything else is new media, and the session carries on without reopening the source. The log line is `live source clock restart on video`.
- **Why three.** One keyframe alone proves nothing, because files often open on the same black picture or station ident. Neither does a still picture. Its keyframes are all the same, or two that alternate, because x264 flips `idr_pic_id` on every IDR. Keyframes behind the restart are never compared with each other. In a real replay the first keyframes can be unknown, when the origin starts before the place where the session joined.
- **Where the sound lands.** One transport stream stamps picture and sound from one clock. So the audio track moves by exactly what the picture moved by (`sharedClockAudioShift`). The first audio packet behind the step used to be snapped onto the step. When the new program's sound starts after its picture, or the producer follows another stream a few seconds in, that pulled the sound ahead of the picture by the wait, for the rest of the session. A stream that first appears behind the restart reads one 33-bit wrap below the streams read before it, and is matched with that taken into account. Sound more than a minute from its picture (`maximumSharedClockSeconds`) has a clock of its own and is snapped onto the step. A source that announces its discontinuities (HLS ingest) can carry ad creatives whose sound has a clock of its own. There the picture's step counts only when it puts the sound within `announcedSharedClockSeconds` of the picture, and any other sound is snapped onto the step.
- **Audio never decides.** Silent frames repeat byte for byte, so an audio packet that crosses the restart is rebased and the picture is waited for.
- **When the correction ends.** libavformat stops adding 2^33 once the source's own time passes the session's wrap reference, which is the first timestamp the demuxer read minus 60 s. That is a second step, backwards, and it is rebased like any other.
- **The no-cut watchdog.** `NoCutStallWatchdog` reads how much video time a window covered from its first and last picture. Across a clock step that difference is the step, and a backward one read as a cutter that is fed and cannot cut. The time is now counted on each side of the step (`noteVideoSeam`).
- **The limit.** A real replay shows two keyframe intervals again before it is recognized. A file that opens on three different keyframes in a row of the file before it is still taken for a replay, and the source is reopened as before.

### A clock that steps a few seconds ahead

A live MPEG-TS clock can step a few seconds ahead in the middle of a program, with no discontinuity flag and nothing missing. A burst of every stream lost on the way looks the same: both streams resume the same distance ahead. The pump rebases a forward step only from `discontinuityThresholdSeconds` on, so a shorter one was written out as it came, and AVPlayer stood still for its length, picture and sound.

- **Both streams, or one.** A gap in one stream alone must stay: the other stream plays on through it, and closing it would leave the two apart for good. `LiveShortJumpCheck` tells the cases apart by what the other stream does next. It makes the same step within its next packets, or it plays on for `playedOnSeconds`. That is counted from where the first stream left, because a broadcast sends its picture a second or more ahead of the sound.
- **Decided before it is written.** The pump cannot take a rebase back once a packet is in a segment. So on a step of `LiveShortJumpCheck.shortestSeconds` or more in one stream it reads ahead, up to `maximumLookaheadPackets`, until the other stream has answered or the one that jumped has run on for `longestWaitSeconds`. The packets it read stay queued and reach the pump in their order.
- **Then the usual rebase.** A step both streams make is rebased like a long one: the timeline carries on, the segment is cut with `EXT-X-DISCONTINUITY`, and the sound moves by what the picture moved by. The log line is `live source clock jumps N s ahead in both streams`.
- **Lost media.** After a burst loss the hole is closed the same way. The pictures between the end of the loss and the next keyframe cannot be decoded, so the picture still waits for that keyframe while the sound plays on.
- **Where it applies.** A live source with one clock, sound, and no announced discontinuities. An HLS ingest announces its own.

### A played audio stream that is absent after a clock step

Behind a clock restart the next program can carry other audio streams than the one before: two tracks first and then only one of them, or the sound on a new PID. The producer used to read only the stream it bound at the open. A session bound to the missing one cut every later segment without sound.

- **Every audio stream stays readable.** On a live source that does not announce its discontinuities the producer no longer discards the audio streams it did not bind, so `considerAudioFollow` (AE#996) sees them. The no-cut watchdog does not count their packets, because they say nothing about how fast the source delivers what is written.
- **Which stream can take over.** One whose packets fit the track as it was written. Stream-copied ADTS AAC is compared frame by frame with the track's AudioSpecificConfig, as before. On a source that does not announce its discontinuities, a bridged track and a stream-copied track in another codec take a stream the demuxer reads the same codec, sample rate, channel count and profile for. Stream copy also needs the same bit rate.
- **Only behind a clock step.** A stream the source had beside the bound one takes over when the picture has crossed a clock step the bound one has not followed, the bound one has been silent for `audioFollowBesideSilenceSeconds` of video, and the other one has delivered `audioFollowBesidePackets` packets in that time. Without a step the bound stream is only pausing, however long that takes. The end of libavformat's 33-bit wrap correction is no step of the source and does not count. A stream the demuxer adds in the middle of the session is followed as before (AE#996).
- **The closest one first.** A stream in another language, an untagged one beside a tagged one, and an audio description wait `audioFollowOtherLanguageSilenceSeconds`, so a plain stream in the bound one's language goes first.
- **Back to the choice.** The stream the producer was opened with is the choice of the viewer or the host, and no move changes it. While another one stands in, the track goes back as soon as the chosen stream has delivered `audioFollowBesidePackets` packets next to the picture without a gap of `audioFollowSilenceSeconds`, or `audioFollowSeamPackets` behind a clock step the stand-in has not followed. That needs no step.
- **No sound twice.** A bridge plays everything it is fed back to back, so a repeated piece would push all later sound behind the picture. After a move, packets of the new stream that overlap what the bridge was already fed, by up to `discontinuityBackwardThresholdSeconds`, are left out. A hole between the two is handed to the bridge as a jump, or all later sound would play early. Behind a clock step nothing is repeated, so the check ends there.
- **Short steps.** Behind a step of a few seconds the old program's last sound is close to the picture too. A packet counts as next to the picture only within half the step, at most 10 s (`nextToThePictureSeconds`). The first packet of the new stream takes over the step the old one never followed (`audioOwesClockStep`), even when its time is close to where the old one ended.
- **A new producer** (a reopen, a rebuilt muxer) starts on the chosen stream again and is told whether that one is behind a clock step (`LiveChosenAudioState`), so it moves again instead of staying silent.
- **No stream fits.** When the picture has crossed a clock step, the bound stream stays silent for `audioLostSilenceSeconds` and another audio stream delivers that the track cannot take, the pump ends with `audioStreamLost` and the engine publishes `liveSourceReset`. A fresh session probes the source as it is by then. Its connection can start before the restart, because an origin sends its backlog first, and then it loses the sound again within seconds. The engine remembers when it last asked (`LiveAudioLossSpacing`), and such a session keeps running until `LiveAudioLossSpacing.seconds` have passed: a host counts a second request that comes sooner as a channel that keeps failing. A source that announces its discontinuities (HLS ingest) is left as it was: an ad on a PID of its own ends by itself.
- **What the host sees.** `activeAudioTrackIndex` names the stream the track carries, a few seconds before it is heard, because the producer runs ahead of the playhead. The engine keeps the choice beside it (`chosenAudioTrackIndex`), and a rebuild of the session opens the choice. A pick of the stand-in makes it the choice. A pick of the track that is already chosen changes nothing: the session goes back to it by itself. The log line is `audio follows the source to stream N`.

### Native video output diagnostics

Video diagnostics keep source packet cadence separate from native decoded-output progress.

- The optional output observer belongs to one item/session and stops on teardown.
- It skips ineligible playback modes, and discards its state on positioning or inactive rendering.
- It emits bounded progress summaries and gap episodes. It keeps no pictures and makes no recovery decisions.
- Hosts decide whether to enable it and where its measurements go.
- The output is detached before a host-announced PiP transition, and reattached only to a ready inline layer after PiP ends.

**Presentation repair is separate.** Native presentation repair uses layer readiness, independent of this optional output.

- Its bounded sequence (nudge, then item replacement) requires advancing playback, a resident buffer and an attached foreground surface.
- It does not reset source history or move a DVR viewer to the live edge.
- In-place item replacement keeps the repair budget, which only rearms after sustained healthy presentation.

### Live playlist renewal after a longer GOP

A live HLS playlist declares a target duration (the longest segment it will carry), and the first live media playlist seals that value: it never changes for that playlist. A later GOP can be longer than that. If a later finalized segment's serialized `EXTINF`, rounded to an integer, is larger than the sealed value, the provider creates a new `live-N/` playlist namespace with a larger seal.

- The old video and subtitle URLs keep their original target, and keep the end index before the oversized segment, even after that segment leaves the live window.
- Relative segment, init and subtitle URLs resolve within either namespace to the same retained cache. Source acquisition is not reopened.

The native consumer swaps to the renewed URL using the existing in-place reload and playlist placement code.

- The viewing position and play/pause intent carry across the swap, including a DVR position behind live.
- A renewal never repeats a startup cushion wait (the buffer the live start waits for) that already finished.
- It never cuts a GOP at a dependent frame or misstates a segment's duration.

Limits: a consumer item replacement can still cause a short interruption, and this policy cannot rebuild missing source frames.

### Live recording

`startRecording(to:)` (AE#560) copies a live source's packets into an MPEG-TS file, fed from the connection the session already holds. Nothing is decoded or re-encoded.

- **Where the tap sits.** The two routes that own a demux loop implement `LiveRecordingHost`: `HLSSegmentProducer` on the loopback route, `SoftwarePlaybackHost` on the software route. Their tap sits before the audio bridge, so the file keeps the source's own codecs. `.remoteBypass` cannot record, because the engine sees no bytes there.
- **Never block the demux thread.** The tap only offers each packet to `LiveRecordingQueue`, a byte-bounded handoff that never waits. When it is full it refuses and counts the drop, and the recording ends as `.writeTooSlow` instead of stalling the picture.
- **The writer.** `LiveRecordingWriter` drains the queue on its own queue, opens the file at the first video keyframe, and muxes. `RecordingState` is what `$recordingState` publishes.

Host contract: [api.md, Recording a live stream](api.md#recording-a-live-stream).
