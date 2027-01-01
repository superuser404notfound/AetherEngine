# Architecture: the software host

The software host (`SoftwarePlaybackHost`) is the pipeline in which the engine decodes video itself and presents it through sample-buffer layers (`AVSampleBufferDisplayLayer` and `AVSampleBufferAudioRenderer`) instead of AVPlayer. It plays everything AVPlayer's HLS pipeline does not accept, and it runs two opt-in stages. This page covers it in depth: decoders, clock and renderer, the optional upscaling and Dolby Vision FEL stages, the audio tap, live playback on this host, and the compressed packet cache.

Start with the overview in [architecture.md](architecture.md). The native AVPlayer route has its own page, [architecture-native.md](architecture-native.md).

**Words this page uses.**

- **Host app**: the app that embeds the engine. **Host** alone, in a type name, means a playback host: the engine object that runs one pipeline for one session.
- **Synchronizer**: the `AVSampleBufferRenderSynchronizer` that both renderers are attached to. Its clock is the master clock of the session: "the clock" on this page means this one.
- **Producer** and **consumer**: a producer thread reads ahead from the source and stores packets; a consumer takes them out to decode. The two run at different speeds on purpose.
- **Lead**: how far the audio or video already handed to a renderer runs ahead of the clock, in seconds.
- **Frontier**: the newest point in the source the reader has reached.

Contents:

- [Software decoder pipeline](#software-decoder-pipeline)
  - [How a session reaches this host](#how-a-session-reaches-this-host)
  - [Deinterlace timing log](#deinterlace-timing-log-ae1112)
  - [VP9 hardware decode](#vp9-hardware-decode) and [VideoToolbox output metadata](#videotoolbox-output-metadata)
  - [Clock and transport](#clock-and-transport), [even frame times](#even-frame-times) and [rebuffering on the on-demand loop](#rebuffering-on-the-on-demand-loop)
  - [Audio channel layout and timestamps](#audio-channel-layout-and-timestamps)
  - [Live audio look-ahead and edge rebuffer](#live-audio-look-ahead-and-edge-rebuffer)
  - [Software renderer retirement](#software-renderer-retirement)
  - [Software PiP subtitle compositing](#software-pip-subtitle-compositing)
- [Optional video stages](#optional-video-stages): upscaling, Dolby Vision FEL
- [Audio on the software host](#audio-on-the-software-host)
- [Audio tap](#audio-tap)
- [Live sources on the software host](#live-sources-on-the-software-host)
- [Software VOD compressed packet cache](#software-vod-compressed-packet-cache)

## Software decoder pipeline

The software path decodes in the engine and renders through sample-buffer layers:

- **Video:** decoders that output `CVPixelBuffer`s.
  - dav1d for AV1.
  - VideoToolbox with a libavcodec fallback for VP9.
  - `HardwareVideoDecoder` (VideoToolbox) for HEVC and AV1 Dolby Vision.
  - `DualLayerVideoDecoder` for Dolby Vision FEL.
  - FFmpeg's native decoder for VP8 / MPEG-4 Part 2 / MPEG-2 / VC-1 and the rest.
- **Audio:** an audio producer (`SoftwareAudioProducing`, the component that turns the audio track into `CMSampleBuffer`s). It does one of three things: libavcodec PCM decode, pass E-AC-3 JOC through compressed, or render an APAC / PCM object-audio bed for TrueHD Atmos and DTS:X (`SoftwareAtmosRoute`).
- **Rendering:** `AVSampleBufferDisplayLayer` + `AVSampleBufferAudioRenderer`, with `AVSampleBufferRenderSynchronizer` as the master clock.

```
Source URL ──► Demuxer ──┬─► video decoder ──► [UpscalingFrameHandler] ──► SampleBufferRenderer
                          │   (SoftwareVideoDecoder,   (opt-in)                     │
                          │    HardwareVideoDecoder,                                ▼
                          │    DualLayerVideoDecoder)                   AVSampleBufferDisplayLayer
                          │                                                         ▲
                          └─► audio producer ──► AudioOutput ───────────────────────┘
                              (PCM decode, E-AC-3     │          (synchronizer drives the layer's
                               JOC, object-audio bed) ▼           control timebase → A/V sync)
                                                AVR / speakers
```

### How a session reaches this host

**At load.** `VideoRoutingPolicy` sends a source here when AVPlayer's HLS-fMP4 pipeline cannot take its video. The per-codec list, with the reason for each row, is in [formats.md, Software decode](formats.md#software-decode).

- Three opt-in stages also move a session here: [upscaling](#low-resolution-upscaling), [picture processing](#picture-processing) and [Dolby Vision FEL composition](#dolby-vision-profile-7-fel).
- A host app can ask for this host directly with `LoadOptions.preferredDecodePath = .software`.

**Mid-session (escalation).** A running native session can also move here. Escalation means `SoftwarePathEscalation` rebuilds the session on this host after CoreMedia refuses the media.

- It runs under its normal route and host app opt-in constraints (`escalatesToSoftwarePath`).
- The rebuild starts from the pending user seek or the actual playhead.
- One trigger is described in [AVC configuration changes](architecture-native.md#avc-configuration-changes).
- `videoRoute` reports the move ([Effective video route](architecture.md#effective-video-route-videoroute)).

**The demux loop reads every stream the demuxer delivers.** Unlike the native route, this host does not call `discardAllStreamsExcept`, so streams it does not play still come through `av_read_frame` and are dropped there. One kind would hold the whole read: an MPEG-TS data track FFmpeg could only call `bin_data`, whose first packet starts a content check that queues every later packet. The demuxer therefore keeps such tracks at `AVDISCARD_ALL` for the whole MPEG-TS session, including tracks a later PMT version adds. See [formats › Raw live MPEG-TS and the live join](formats.md#raw-live-mpeg-ts-and-the-live-join) (AE#1087).

**Inverse telecine on VOD.** Interlaced NTSC-rate MPEG-2, VC-1 and H.264 is sampled for hard-telecined film before the display criteria are written (`TelecineCadenceProbe`, #853, HD and H.264 since AE#1348). A sample that saw interlaced frames also settles the route of declared-interlaced H.264, so `InterlaceProbe` does not run after it. On film the deinterlace graph becomes `fieldmatch`, the deinterlacer for frames left combed, then `decimate`, and the session runs at 23.976 fps. On the GPU engine the two run after the upload as `fieldmatch_videotoolbox` and `decimate_videotoolbox` (AE#1108), with the CPU filters before the upload as the fallback. See [formats › Inverse telecine](formats.md#inverse-telecine).

**Interlace check on VOD.** Interlaced H.264 comes here to be deinterlaced. On seekable VOD (#232) the declared field order is first checked against decoded frames (`InterlaceProbe`). The deinterlace filter engages on `AV_FRAME_FLAG_INTERLACED` alone. So if that flag never appears in a sample, the detour would do nothing, and the stream goes back to the native path.

**AV1 capability registration is lazy.** The engine registers the supplemental VideoToolbox AV1 decoder and checks `VTIsHardwareDecodeSupported` (`VTCapabilityProbe`) only when routing an AV1 source, so devices with hardware AV1 take the native path. tvOS is the exception: it keeps AV1 on dav1d even where the chip has hardware AV1 (AE#1144). Loading H.264, HEVC or audio-only content does not consult it.

- AV1 decode details and AV1 Dolby Vision: [formats.md, AV1](formats.md#av1) and [AV1 Dolby Vision](formats.md#av1-dolby-vision).
- Atmos on this host: [Audio on the software host](#audio-on-the-software-host).

### Deinterlace timing log (AE#1112)

Every 240 input frames the decoder logs what the deinterlace graph cost its thread, inverse telecine included, since `fieldmatch` and `decimate` sit in the same graph:

```
[Deinterlace] timing: last 240 frames in, 192 out (bwdif_videotoolbox, inverse telecine GPU): push 0.00 ms, pull 2.74 ms, transfer 0.66 ms per input frame, max 13.48 ms; decode 0.54 ms; decoder thread held 3.95 ms per input frame against a 33.4 ms input / 41.7 ms output interval
```

- `builds` appears only when a graph was built in the window: the first frame, after a seek, at an inverse telecine cadence break. It gives the count and their total time, which also counts into `max` and `held`.
- `push` is `av_buffersrc_add_frame_flags` (plus the check that the standing graph still fits the frame). It only queues the frame (no `AV_BUFFERSRC_FLAG_PUSH`), so it reads near zero.
- `pull` is every `av_buffersink_get_frame` after it. The whole graph runs here: the upload, the GPU filters with their waits, and the CPU cadence filters.
- `transfer` is the `VTPixelTransferSession` copy of each output frame out of FFmpeg's pool, when it runs on this thread. On the GPU engine it normally reads near zero: under the upscaler there is no copy, and without it the copy runs on its own queue and has its own line, `[PoolCopy] timing` ([The pool copy without the upscaler](#the-pool-copy-without-the-upscaler)). It still counts a frame whose range or depth has to be converted, and every frame with `AETHER_POOL_COPY=sync`. The CPU engine shows `convert` instead, the `sws_scale` into a pixel buffer.
- `max` is the worst single input frame's build, push, pulls and copies.
- `out` counts every frame the graph returned, including second fields dropped for a missing timestamp on live TS, so the output interval reflects the graph's own rate.
- `decode` is the time this thread spent in `avcodec_send_packet` and `avcodec_receive_frame`. Under frame threading most decoding happens on libavcodec's worker threads, so this is the wait, not the whole decode.
- `held` is the sum. The input interval is the mean PTS step between pushed frames (a seek starts the measurement again, and a step over 1 s counts as a gap). The output interval scales it by frames in over frames out, so it reads half at field rate and 5/4 after `decimate`.
- A frame that never reaches the graph (a failed push) and the last frames an end-of-stream drain pulls do not count.
- The label names the filter and where inverse telecine runs (`GPU`, `CPU` or `off`), so a line reads without the `engaged` line a log ring may have dropped. A new chain starts a new window.

Numbers from a Mac: [measurements.md › Deinterlace graph cost](measurements.md#deinterlace-graph-cost-ae1112).

**In the background the graph is built in software (AE#1217).** iOS refuses GPU command buffers from an app in the background (`kIOGPUCommandBufferCallbackErrorBackgroundExecutionNotPermitted`). The Metal graph built there cost about 300 ms on the decode thread and failed on its first frame, at every producer restart. `DeinterlaceFilter.appInBackground`, set by the engine's lifecycle observers, makes `.auto` build the software graph straight away. A GPU graph that the background stops anyway is dropped without counting toward `maxGraphErrors`, and the next graph built in the foreground tries the GPU again.

### The pool copy without the upscaler

With no GPU stage after the decoder, every VideoToolbox frame (deinterlaced on the GPU, or decoded there) is copied out of FFmpeg's pool before the display layer gets it (#107). **The copy runs on its own queue (`AsyncPoolCopy`), not on the decoder's thread.** `VTPixelTransferSession` is synchronous and its caller mostly waits: 7.2 to 7.4 ms per 1080i input frame on an A15 (AE#1112).

- It runs in a `PipelinedFrameStage`, the one the upscaler uses, so order, back-pressure, seeks and end of stream follow [the same rules](#two-frames-in-flight-on-the-gpu). Up to two frames are undelivered at once.
- The decoder hands the frame over as it does under the upscaler. A deinterlaced frame comes with a hold, so FFmpeg's pool cannot write the next field into it before it was copied. Without the hold that write lands during the copy: the pixels are wrong, and on an M1 Max the scaler and the GPU also blocked each other for good.
- A frame that needs a range or depth conversion is still copied on the decoder's thread, and one the CPU converted is not copied at all. Both pass through in order.
- A frame whose copy fails is dropped, never shown from FFmpeg's pool. After three failures in a row the decoder copies on its own thread again and logs `[PoolCopy] 3 copies failed in a row`.
- The tone mapper's frames, the still extractor and the transcode stage keep the copy on the decoder's thread.
- `AETHER_POOL_COPY=sync` puts the copy back on the decoder's thread for a comparison.

`[SWDecoder] VideoToolbox frames are copied off the decoder's thread` says it is in use, once per decoder. Every 240 copied frames it logs the cost:

```
[PoolCopy] timing: last 240 frames: copy 2.30 ms per frame, max 4.63 ms, off the decoder's thread; hand-over held the decoder's thread 0.03 ms per frame
```

At field rate a frame here is one field. `hand-over` includes a wait for a free slot, so it grows when the copy cannot keep up. Numbers from a Mac: [measurements.md › Pool copy without the upscaler](measurements.md#pool-copy-without-the-upscaler).

### VP9 hardware decode

The software host first tries a hardware-only VideoToolbox session for VP9 profile 0 (8-bit 4:2:0) and profile 2 (10-bit 4:2:0).

- `VideoToolboxVideoFormat` builds the `vpcC` record that WebM omits, using the [VP codec configuration box](https://www.webmproject.org/vp9/mp4/#vp-codec-configuration-box) layout.
- Registering the supplemental decoder is gated by OS availability.
- `VideoDecoderOpener` closes a failed candidate and opens libavcodec before the host publishes its decoder or starts reading packets. A failed fallback is also closed and its error is passed on.
- `HardwareVideoDecoder` reads the coded size from each VP9 key frame header and rebuilds its session when the size changes.
- Before that replacement it checks the feed epoch (a counter that every decoder flush advances, and every seek flushes) under the session lock. So a packet from before a seek cannot discard the current reference pictures.

Playback stays on the software presentation route, because AVPlayer's HLS path does not accept VP9. HEVC hardware probing, Dolby Vision selection and HDR10+ delivery work as before.

### Hardware decode for H.264 and HEVC

H.264, and HEVC whose `hvcC` does not open a `HardwareVideoDecoder` session (in-band parameter sets, Annex-B extradata, so every live MPEG-TS), decode in `SoftwareVideoDecoder`. By default that is libavcodec on the CPU. With `LoadOptions.softwarePathHardwareDecode` on, the same decoder attaches a VideoToolbox device (`hw_device_ctx`) and its `get_format` picks `AV_PIX_FMT_VIDEOTOOLBOX`.

- libavcodec still parses the stream, so A53 captions, timestamp repair, SAR and the colour backfill work as on the CPU.
- A progressive frame is copied into a pool of the engine's own (`VTPixelTransferSession`), the same copy the hardware deinterlacer's frames take. A buffer from FFmpeg's pool must never reach the display layer: on tvOS the direct video plane wedges on the first one (#107). Without the upscaler that copy runs off the decoder's thread ([below](#the-pool-copy-without-the-upscaler)).
- Under the upscaler that copy is skipped (`handsPoolFramesToStage`). The upscaler only reads its input and writes its own pool, so the decoder hands each frame over as decoded, marked for `PoolFrameCopier`. A frame the upscaler passes through (the stage still building, a format it does not take, a failure, the stage switched off) is copied on its way to the renderer instead, and dropped if that copy fails. Only a frame already in the decoder's own format is handed over. The `[SWDecoder] VideoToolbox frames go to the stage without the pool copy` line says it is in use, once per decoder. Skipping it saved 1.1 ms per 720p frame and 1.6 to 1.7 ms per 1080p frame on an M1 Max ([measurements.md](measurements.md#pool-copy-under-the-upscaler)).
- A frame from the deinterlace graph is handed over too, with a reference to it that the stage keeps until the frame is delivered. Its buffer comes from FFmpeg's hwframes pool, an `AVBufferPool` that hands the same buffer to the next field as soon as the last reference to the frame goes, whatever retains the `CVPixelBuffer`. So the decoder parks a clone of the frame with `PoolFrameCopier.hold(_:for:)`, the stage takes it in `submit` and lets it go in `hand`, after the pass-through copy, and the pool allocates a new buffer for the next field meanwhile. A hold no stage took is dropped when delivery returns. Without the reference the upscaler would read the next field's pixels (AE#1266 review). The decoder's own output wraps a buffer that is reused only once nothing holds it, so it needs no hold.
- An interlaced frame is read back to memory (`av_hwframe_transfer_data`) and goes through the deinterlacer like a CPU-decoded one.
- When VideoToolbox refuses the stream at `get_format`, libavcodec decodes it in software in the same session. When it accepts the stream but fails `SoftwareVideoDecoder.videoToolboxFailuresBeforeSoftware` packets before its first frame, the decoder reopens in software and continues from the next keyframe.
- `[SWDecoder] VideoToolbox decodes` or `[SWDecoder] VideoToolbox refused` says which happened, once per session.
- On tvOS, H.264 High 4:2:2 / 4:4:4 stays on the CPU, and on iOS High 4:4:4. The routing sends it to this path because the hardware decoder took 33.5 s to show it on an Apple TV and showed nothing on an iPhone, and the hwaccel would hand it back to that decoder.
- HEVC whose config record VideoToolbox refused a hardware session for stays on the CPU (HEVC Rext on an A10X or an Intel Mac). libavcodec only enables hardware for HEVC instead of requiring it, so the hwaccel would open Apple's software HEVC decoder, which is slower than libavcodec and never fails, so the fallback never fires. A record the probe cannot judge (Annex-B, in-band parameter sets) still tries the hwaccel.
- The hardware context decodes on one thread. The VideoToolbox hwaccel is not thread-safe, so libavcodec's frame threading would run it one frame at a time anyway, and each extra thread only adds a frame of delay and one more hardware surface in flight.
- `[SWDecoder] VideoToolbox hwaccel did not open` says when the hardware context failed to open and the session runs on the CPU.
- `activeVideoDecoder` says `VideoToolbox H264 (HW)` (or `HEVC`) while the hwaccel decodes. It reads that from the open on, and switches to `libavcodec ... (SW)` when VideoToolbox refuses the stream or the decoder falls back (`SoftwareVideoDecoder.onVideoToolboxDecodeChange`). Before Sodalite#276 it said `(SW)` for every hwaccel session.

The option is off by default: it trades a CPU decode the device can keep up with for one more session on the hardware decoder. A 2160p50 HEVC live channel on an A10X Apple TV is the case it is for: libavcodec reaches 35 to 38 fps there.

**A session only a stage moved here decodes in VideoToolbox anyway** (Sodalite#276). When the upscaler or the picture processing took a source that would otherwise have played natively (`sourceSoftwareOnlyForUpscale`, `sourceSoftwareOnlyForVideoProcessing`), the host takes the hwaccel without the option (`softwarePathPrefersVideoToolbox`). The 8-bit PQ rule on tvOS does the same (`sourceSoftwareOnlyForEightBitPQ`). Natively VideoToolbox would have decoded that stream, so the trade above does not apply, and the CPU it saves is headroom for the stage. On an A15 Apple TV, 1080p25 H.264 under Lanczos took 72% of a core decoded on the CPU and 17% through VideoToolbox ([measurements.md](measurements.md#hardware-decode-under-the-upscaler-sodalite276)). A source that was on the software path for its own reasons (interlaced H.264, live MPEG-TS, a format AVPlayer refuses) still follows the option.

### x264 4:4:4 opened mid-file

x264 before build 151 wrote the 8x8 transform of 4:4:4 pictures differently from the standard. libavcodec
decodes such a stream right only once it knows the build, which it reads from the "x264 - core N" SEI in the
first picture. A session that opens past that picture never sees it, and every picture smears.

For H.264 High 4:4:4 Predictive and CAVLC 4:4:4 Intra on demand, the host peeks the first video packet before
the decoder opens (up to `X264BuildTag.packetsLookedAt` packets, none consumed) and opens the decoder with
`x264_build` set to the build it names. The look runs off the main actor, and each load clears the build the
previous one assumed. Live sessions, every other profile and a stream whose profile the probe did not find read
nothing. Stills out of the session's own packets (`SoftwareStillExtractor`) take the build the player's decoder
assumes. Stills that open the source (`FrameDecodeContext`) and the transcode route
(`VideoTranscoder.sourceX264Build`) read it the same way when they open. A still taken from a cached segment does
not have it.

### VideoToolbox output metadata

A VideoToolbox decode callback can keep its output image buffer as a reference picture for later frames. So the engine must not change that buffer carelessly when it fixes colour or pixel-aspect attachments. The hardware video decoder passes the callback's `imageBufferModifiable` flag into `VideoToolboxOutputMetadataNormalizer`, which decides:

- Matching colour and pixel-aspect attachments leave the buffer untouched.
- A modifiable buffer is updated in place.
- Otherwise the update goes into an owned pixel buffer from a pool keyed by format.
- If the copy fails, the original output is kept rather than changing storage the decoder still owns.
- The same policy removes a stale pixel-aspect attachment when the current stream uses square pixels.

**Exception: the dual-layer base-layer decoder** (`allowsInPlaceOutputMetadata`). The composer writes the composed pixels into that decoded buffer anyway, so an owned copy would only cost a second pool.

The risk this accepts: later frames could decode from composed pixels, which would show as drift until the next IDR (the next full keyframe). It is verified on the Mac only. A long-GOP picture comparison on the Apple TV decoder is still open ([measurements.md](measurements.md#dual-layer-in-place-output-metadata)).

**HDR10 static metadata (AE#957).** VideoToolbox attaches no mastering display colour volume or content light level to the frames it decodes, though the stream carries both. The hardware decoder finds the stream's values at `open()` and the normalizer adds them with the colour attachments, under the same policy. `HDR10StaticMetadataSEI` reads them for a PQ stream:

- from the container first (`mdcv` / `clli` boxes, Matroska colour metadata, both arrive as `codecpar` side data);
- then from the SEI in the `hvcC` (x265 writes it there), or the metadata OBUs in the `av1C`;
- then from the first 3 key frames: the SEI for HEVC, the metadata OBUs (`HDR_MDCV`, `HDR_CLL`) for hardware AV1. This decoder opens no H.264, and VP9 has no in-band HDR10 metadata. Frames before the values are found go out without them.

AV1's content light level has Core Video's layout. Its mastering display does not (red first, 0.16 fixed point chromaticity, 24.8 and 18.14 fixed point luminance), so it is converted.

A key the frame already carries stays as it is. Only a missing key is filled, so a decoder that does attach its own values wins, and anything downstream of the decoder (a frame handler) can still set its own. The decoder clears its values at `close()`, and `open(parameterSets:)` (no stream to read them from) adds none.

The SEI payloads are byte for byte what Core Video's attachments hold, so they are copied as they are. The television does read these attachments, see [measurements.md](measurements.md#hdr10-metadata-on-the-software-path-reaches-the-television-ae957).

**The libavcodec decoder attaches the same keys (AE#957).** `SoftwareVideoDecoder` (dav1d AV1 without hardware decode, VP9 where VideoToolbox has none, H.264 High 10 / 4:2:2 / 4:4:4, interlaced H.264, HEVC Rext) builds its own buffers. On a PQ frame it attaches:

- the values the latest decoded frame carried as side data (libavcodec exports them from the SEI, libdav1d from the metadata OBUs). They stay until a frame brings new ones, since HEVC carries them only on some frames;
- otherwise the container's.

Frames that are not PQ, or have no values, get both keys removed, because a pool buffer keeps what its last use left on it.

**The decoder's format description carries the same values (AE#957).** The owned copy costs about 7 ms per 4K frame on an A12 Apple TV, so the normalizer should only ever need it as a fallback. For HEVC, AV1 and VP9 the description VideoToolbox decodes with names the stream's colour, and the HDR10 values known at `open()`. VideoToolbox then attaches both itself and the frames match as decoded. Without the colour keys it tagged a PQ BT.2020 HEVC clip as BT.709, and every frame was copied.

Values found later, in a key frame, go into a new description and session at that key frame, before it decodes, the way a VP9 size change does. Many AV1 HDR10 encodes carry them in-band only.

- Usually that is the stream's first key frame, with nothing decoded before it, so nothing is lost.
- On a later key frame (the values were only in its SEI), its leading pictures can be lost once, as after a seek.
- If VideoToolbox refuses the new session, the old one stays and those frames go on by copy.

At `close()` the decoder logs how each frame went: `output metadata over N frames: A as decoded, B in place, C copied, D copy failed`. Copies on every frame mean the description and the normalizer disagree. Numbers: [measurements.md](measurements.md#per-frame-cost-of-the-software-path-ae957); to time it on a device, [`aetherctl bench`](cli.md#bench).

**The renderer's format description follows the HDR10 values.** `SampleBufferRenderer` reuses one format description while the frames look the same. Its cache key includes the frame's mastering display and content light level bytes, so a change of those values at the same size and colour gets a new description (`FormatDescriptionFollowsHDR10MetadataTests`).

**The libavcodec decoder attaches a colour space to SDR frames.** VideoToolbox's frames carry `kCVImageBufferCGColorSpaceKey` beside their colour tags. Without it macOS draws a BT.709 frame with a darker curve, though its pixels and tags are the same. So `SoftwareVideoDecoder` attaches `ColorAttachments.colorSpace(for:)` of the frame's tags, and a title looks the same on this host as on the native route. Numbers: [measurements.md](measurements.md#colour-space-on-sdr-software-frames).

- **Deinterlaced frames:** they get it too, from either deinterlacer. It replaces what the GPU deinterlacer wrote.
- **BT.470 tags (old PAL and NTSC):** for these the GPU deinterlacer also writes `kCVImageBufferGammaLevelKey` (2.8 or 2.2) and makes its space from it, which draws PAL far too dark. The decoder removes the key. A stream that started progressive has a format description without it, and CoreMedia refuses to build a sample from that description and a frame that has the key.
- **HDR:** the decoder attaches none to a PQ or HLG frame, nor to any frame of a stream with a Dolby Vision record.

**AV1 Dolby Vision RPU path.** (The RPU is the per-frame Dolby Vision metadata.) This path reuses that owned output, or makes its own copy, before changing buffer and IOSurface metadata. If copying fails, it delivers the original without setting or clearing RPU keys, including when RPU attachment is disabled.

### Clock and transport

**Clock arming.** The feeder (the loop that hands decoded media to the renderers) starts the clock once it has media; this is "arming". It publishes the arm latch (a flag that says the clock now exists) synchronously, so `play()` and `pause()` can see it.

After arming, a rate correction runs on the main actor next to those transport calls, so it cannot restart the synchronizer halfway through a pause. Before applying the correction it:

- rechecks the output identity and the seek generation,
- ignores a stopped or seeking session,
- leaves end-of-media tail playback to its owner, unless the host app explicitly paused.

**A live join can start below zero.** When the first timestamp of an MPEG-TS lies within 60 s below the 33-bit wrap, FFmpeg lowers every timestamp by 2^33 ticks. If that puts the first sample more than 2 s below zero, the clock starts on that sample (`SWClockAnchorPolicy`). At zero it would stand still until the broadcast got there. The live position counts from the first packet either way.

The renderers never see those negative times. With a negative clock, a display layer on a screen reports that it is ready for more long after its queue is full, and drops many of the frames it took. So a live session whose first stamp is below zero moves its renderer axis (`RendererTimeline`), the way a session on a high broadcast clock does. The sound, the picture and the clock they share move by the same amount, once, for the whole session. The wrap itself and a rewind to before it are then ordinary positive times. Everything above the renderers stays on the source's own times.

**A source read by playlist time starts at its origin.** This is an HLS playlist of MPEG-TS segments that is not live, finite or still growing (`TimeSeekableIOReader`). Its first segment is zero whatever its timestamps say, and ffmpeg starts an MPEG-TS at 1.4 s. So the 2 s tolerance that keeps the lead-in of an ordinary file does not apply. The source's origin is the session zero, and a start from the beginning anchors the clock there (`SWClockAnchorPolicy.loadZero`). A first sample far past the origin is a hole at the head: the clock starts on that sample, but the zero stays, so the position says how far into the playlist it is (`zeroAfterAnchoring`).

**Late audio at a live join.** A live session without a DVR window drops the audio in front of its first video keyframe, so that sound and picture start together (AE#844). The demuxer hands over a packet only when the next one of its stream begins, so after a hole in the audio the last packet from before the hole arrives behind the keyframe. While the clock is unarmed, audio that lies more than `maximumLateAudioSeconds` (1 s) in front of the keyframe is dropped as well. A distance over `maximumAlignmentSkipSeconds` (6 s) is taken for another time axis and kept. At the keyframe the timeline fold forgets the dropped audio (`startAudioAgain`). Otherwise it takes the hole for a jump of the time axis, and folds the good audio behind it back in front of the keyframe. When only one of the two streams has crossed a jump of the source by then, the fold keeps the audio's own offset, because the next audio packet can still come from the other side of the jump.

**Command revision.** The correction also carries the output's clock-command revision, a counter that every clock command advances. `AudioOutput` compares that revision and applies the rate under its existing lock. So a later rebuffer pause, seek or rate command wins over the queued correction.

- A preroll completion (the start that waits until enough media is queued) belongs to its original command and keeps the revision.
- A paused intent cancels a pending preroll start, even while the synchronizer still reports rate zero.

**Explicit pause.** The software host's `pause()` also calls `AudioOutput.setPlaybackEnabled(false)`, which owns every clock write under the output lock. Stale feeder arms, rebuffer releases and preroll completions then cannot start the clock, even without a command revision.

- A paused seek still moves its anchor, at zero rate.
- A pause or a play right after a seek continues from the seek's anchor. The synchronizer takes an anchor over asynchronously, and read a millisecond later it can still name the old position. So a stopped clock counts as standing on its anchor, and for the first second (`AudioOutput.anchorSettles`) a running one is not taken at a place its rate cannot have reached.
- A seek that lands paused shows its frame at the stopped clock, which moves onto that frame when the frame lies ahead. The exception is a landing in front of the film's first picture, on demand: where that picture comes more than a second later (`PausedFirstFrame.lateVideoStartSeconds`), the clock stays at the target, so the sound before the picture plays. The second counts from where the source itself begins, so an MPEG-TS that starts at 1.4 s is not such a film, and neither is one without sound. A load that is paused before its first frame follows the same rule: with a late first picture it shows none until playback reaches it.
- Internal buffering pauses leave this transport intent alone.
- Only `play()` re-enables it. Enabling alone neither starts a clock with no anchor nor advances the command revision. So when play arrived before the feeder published its arm latch, a pending arm correction can still supply the first start.

**Seeks keep the last frame on screen.** `SampleBufferRenderer.flush()` takes a `removingDisplayedImage` flag and passes it to `AVSampleBufferVideoRenderer.flush(removingDisplayedImage:)`.

- Stop and teardown clear the visible frame (the default).
- `SoftwarePlaybackHost.seek()` passes `false`. The previous frame stays up until the keyframe after the seek decodes, instead of flashing black on slow sources like MPEG-2.
- This matches the native path, which also holds the frame through a seek (#90).

**A seek's flushes run off the main actor.** Emptying the decoders waits for the decode in progress, and emptying the audio renderer waits for the system's audio queue, about 50 ms on a Mac ([measured](measurements.md#main-actor-time-of-a-software-seek)). `SoftwarePlaybackHost.seek()` awaits both on the serial queue `engine.sw.seek-flush`, before it moves the demuxer (#254).

- The target is published and the seek window is open before the wait, so the demux loop reads nothing until the seek is done.
- A replaced seek returns after the wait. Its flush is skipped if it had not started, and never runs after the newer seek's.
- `stop()` and the video recoveries wait for a flush that is still running before they touch the decoder.
- A DVR rewind still flushes on the main actor, because the DVR feeder does not stop for the seek window.
- The log line `[SWHost] seek: main actor held N ms, flushes took N ms off it` gives both times.

### Even frame times

Matroska stores timestamps in whole milliseconds. A 23.976 fps film therefore steps 41 and 42 ms from frame to frame, and near a refresh boundary that rounding decides which refresh shows the frame. The native path solves this with its [frame grid](architecture-native.md#constant-rate-frame-grid). On this host `SoftwareFrameCadence` does it when the renderer builds the sample buffer (AE#1466).

- It counts half frames of the stream's rate from an anchor frame, because the deinterlacer can turn one frame into two. A declared rate that is no standard one is replaced by the measured rate, as on the native path. A frame up to one tick (1 ms) behind that rhythm is shown on it.
- Any other frame keeps its own time and becomes the new anchor. So in a section at another rate a frame moves by 1 ms at most, and a track that drifts against the rate takes a few steps of up to 1 ms now and then.
- A frame only ever moves earlier. A paused clock stands on the source's timestamp, and a frame stamped after it would not be shown.
- It runs under the grid's conditions: a time base of 0.1 ms or coarser and a standard frame rate the ticks cannot hold. MP4, MPEG-TS and progressive 25 fps need nothing. An AVI ticks in whole frames, so it is left alone.
- Live and the dual-layer Dolby Vision route are left out. The latter promises the layer the lowest timestamp still to come, and a frame moved earlier would break that.

Subtitles, seeks and the reported times keep the source's timestamps.

### Decoding during the play gate (AE#800)

A fresh software VOD load starts its loops before the play gate, the wait for the panel's mode switch, and holds what they decode until the gate is over.

- **Why.** The decode from the keyframe before the start position up to it can take seconds (2.6 to 2.8 s for 4K AV1 in libdav1d on an Apple TV 4K). Started only after the gate, it came on top of the switch (2.4 to 2.9 s there), and the first picture was about 2 s later than on engines before the gate (7.44.0).
- **What is held.** Frames that would go to the layer wait in `SampleBufferRenderer` (`holdHandover`). The cap is enough frames to cover the clock's preroll (`videoPrerollSeconds`) at the stream's rate: 4 at 24 fps, 9 at 60 fps, 3 without a rate (`playGateHeldFrameCap(frameRate:)`). A full hold reads as `isReadyForMoreMediaData == false`, so the loops park on their usual back-pressure and the rest stays compressed. The cap is checked before a packet is decoded, so a frame already in the decoder can still land on top. Audio waits in `AudioOutput` (`holdEnqueue`) instead of the renderer. A flush or stop drops both.
- **The arrival-order floor.** On the FEL route the renderer promises the layer a minimum upcoming time as frames go out. A frame that is held has not gone out, so its promise waits too and is made at the release. Made earlier, the layer would read every released frame as late.
- **The release.** `releasePlayGateHold()` runs after the audio session is activated and the Atmos activator has started, right before `play()` or the paused mount. It hands the frames over off the main actor, where the frame-time observer and the handover hook expect to run. So the layer gets nothing during the switch, and the audio renderer gets nothing before the activation (AE#1099, AE#549), as before. The synchronizer is set up earlier now: the layer is attached and the clock anchored at rate 0 during the gate. Neither sends anything to the audio route.
- **The clock.** The loops run as under a pause before the first frame (Sodalite#104), so the clock arms at rate 0. `play()` then starts it through the video preroll, which finds the frames it needs already in the layer.
- **Only VOD with video.** A live join keeps starting after the gate, at the edge, and an audio-only source has no picture to wait for. A track reload has no gate and is unchanged.

The log names both ends: `[SWHost] AE#800: decoding during the play gate` and `AE#800: play gate open; released N held frame(s) and M audio buffer(s)`.

### Rebuffering on the on-demand loop

The software host publishes a pump's hold as `isRebuffering` (a pump is a read and feed loop), which `playbackPhase` reads as `.rebuffering` ([Playback status](architecture.md#playback-status-playbackphase)). On the on-demand (VOD) loop:

**The pause arm.** The loop may pause only once its pause arm is open. The arm opens when either:

- the source has built `AudioLookaheadPolicy.rebufferResumeLeadSeconds` of lead once, or
- the clock has run `starvedLeadSeconds` (one second) past the last audio fed (AE#1025).

A seek closes the arm again. Why both conditions:

- The first keeps an origin that delivers at exactly real time from pausing at every start. Its lead sits at its start offset.
- The second catches a source slower than real time from the first byte. Such a source never builds that lead. Without this rule the clock would run on over a starved read-ahead with the phase at `.playing`.

**A source that stops.** When the read-ahead is empty, the loop waits for the source only until the clock would reach the pause point (AE#1401). Then it stops the clock, reports the hold, and waits on. Before, it slept in the read, the clock ran on without sound or picture, and the film had moved on by the length of the outage. A `play()` during the hold does not start the clock early: the loop looks up every quarter of a second (`heldSourceWaitSeconds`) and stops it again.

This needs the read-ahead, so it covers seekable network and custom sources. A local file, or a source that can only be read front to back, still reads in the loop itself.

#### A source that comes back

The reader gives up after its reconnect ladder (84 s), and the read-ahead can hold more film than that. So a failed source read does not end the producer while packets are stored (AE#1497). It waits 5, 10, 20, then 30 s between tries, or 2 s once less than 10 s are stored, and asks again.

`SoftwareSourceResume` holds how a try continues: the demuxer seeks to a keyframe before both the last stored one and the last stored sound, and packets the store already has are dropped. They are compared by their position in the file. Several sound packets can share one position, and there the timestamp decides. If the source comes back behind the last stored picture, the try counts as failed, since storing it would leave a hole, and the next one aims two seconds further back.

Each try also clears the reader's spent count (`startNewReadLineage`), so the reads after it get a new ladder. The seek alone does not: its target is usually still in the reader's memory. An origin that refuses (401, 403, 429) keeps its count and gets a single request per try. After 60 tries without a new packet the source is left alone. A viewer who runs out of film during that ladder waits as in any other outage. Once nothing is stored and the read has failed, the session ends with `.softwarePipelineFailed`.

There is no such try on a file whose pictures carry no timestamps (AVI with MPEG-4), on a disc, on a source that seeks by time itself (`TimeSeekableIOReader`), on a live source, or after a missing decryption key.

**Parked video keeps flowing.** Parked video is decoded video that waits until the renderer has room. While video is parked, the loop's read waits at most `parkedVideoReadWaitSeconds` (20 ms) for the source, then hands parked video to the renderer again. The loop is the only thread that does that, so an unbounded wait on a slow source would let the renderer run dry ([measured](measurements.md#parked-video-read-wait)).

**The read gate follows the source's interleave.** The gate assumes a source that interleaves audio and video tightly, within the 4 s lead and the 256-packet cap. A source that interleaves in larger pieces gets a gate sized from that geometry (`SoftwareReadGateBudget`, AE#1079). Otherwise the next piece of the other track sits behind a held read. Then the picture freezes while the sound plays on, or the clock stalls on a full queue. Only DASH reports its interleave today (the subsegment durations from its `sidx`, see [MPEG-DASH](formats.md#mpeg-dash-on-demand)). Every other source keeps 4 s and 256 packets.

**On VOD, missing audio reads past the packet cap (AE#1152).** The 256-packet cap holds only while audio has its lead or the clock is not armed yet. When audio is short of its lead, the next audio packet lies further on in the file, so the loop keeps reading and parks more video.

- Why: a Matroska file held 501 video packets (20.9 s at 23.976 fps) between two audio packets, and up to 829 an hour in. The cap stopped the read at 256 with the last audio at 0.05 s. The clock then crawled at about a third of real time behind rebuffer pauses that never ended.
- Three bounds stop the read past the cap. Then the cap holds again, and such a file falls back to the old crawl.

| Bound | Value | What it guards |
|---|---|---|
| Parked bytes | 192 MB (`starvedAudioParkedByteCeiling`) | Memory. The reporting file needs about 150 MB (35 s of 36 Mbit/s video). A UHD remux at 80 Mbit/s with the same interleave would need more and still crawls. |
| Last video read ahead of the clock | 60 s (`starvedAudioVideoLeadCeilingSeconds`) | A low-bitrate file whose audio never comes. At 2 Mbit/s the byte bound alone would allow 13 minutes. |
| Clock time without the decoder taking a parked packet | 1 s (`pastCapDrainStallSeconds`) | A renderer that takes no video while audio runs the clock. The read sits about 4 s ahead of the clock there, so the other two never trip, and the queue grew for as long as the sound played. It is measured on the clock, not on timestamps: a rebuffer pause adds nothing, and a slow decoder, a seek's preroll from an earlier keyframe or packets without a PTS still drain. |

- An unreadable value counts as past its bound. The video lead reads the packet's PTS, or its DTS when it has none.
- Live keeps the absolute cap under its own 4 MiB budget.
- `[SWHost] AE#1152 read passes the 256-packet cap to reach audio` marks each stretch, `parked video back under the packet cap` its end, and `read past the cap held by its <bytes|video lead|renderer> bound` a bound that holds the read at the cap while audio is short, with all three readings.

**The resume.** After such a pause the clock restarts through the video preroll, and a full layer counts as ready there (`SampleBufferRenderer.prerollSatisfied`).

- Why: the frames already handed over sit at or behind the stopped clock, and nothing more fits until it runs. Without this rule the gate would wait out `AudioOutput.prerollTimeout`, and the clock would stand 2 s longer with the phase already back at `.playing`.
- A start or a seek begins with a flushed layer and still waits for `videoPrerollSeconds`.

### Decode threads and the last frames

libavcodec decodes software video on several frame threads, one per core and at most 16. Each thread past the first holds one frame back until more packets arrive.

- **Low frame rates get fewer threads (AE#1418).** Below 8 fps the count is twice the frame rate, so the held frames stay within two seconds. At 1 fps, 16 threads held 15 s of picture. The loop reads only 4 s ahead, so the picture came late and stayed behind the sound.
- **The end waits for the last frames (AE#1420).** At the end of an on-demand source the decoder hands over what its threads still hold. The end is reported once the clock has reached the last of those frames. A clock that does not move for 2 s ends the wait, and so do 5 s of media, in case a timestamp is broken.
- **The position is published once more at the end.** `currentTime` otherwise follows a 0.25 s timer, and a host reading it at `.ended` would get a time from before the last frame.

### Audio channel layout and timestamps

**The channel layout on the format description must name the order the resampler wrote** (#401). `AudioDecoder` resamples into the layout from `makeResamplerOutputLayout` and stamps the tag from `audioChannelLayoutTag`. If the two disagree, the renderer places audio where the decoder never put it ([what a mismatch did](measurements.md#software-channel-layout-mismatch)). Above 8 channels only a wide PCM source gets there. The resampler writes the bed's own order (`WidePCMLayout.outputLayout`), and the description carries the bed's `Atmos_*` tag.

- The two functions live side by side. A test holds them against each other twice: once structurally, and once by rendering each channel through a real downmix.
- **7.1 is `WAVE_7_1`** (L R C LFE Rls Rrs Ls Rs, AE#1313). CoreAudio calls FFmpeg's back pair the rear surrounds and its side pair the surrounds. A stereo downmix places both pairs alike, so the test also pins the two pairs by label.
- 6.1 is the one channel count CoreAudio has no matching tag for. So the resampler is pointed at 6.1(back), rather than leaving the common tags for a `UseChannelDescriptions` layout.

**Audio timestamps come from a sample count.** `AudioDecoder` stamps each `CMSampleBuffer` from a running sample count anchored to the first frame (`AudioClockAnchor`), not from the container's rounded per-packet PTS.

- Why: container time bases are coarse (1 ms in MKV). When a frame's duration is not a whole number of ticks (a 1536-sample AC-3 frame is 34.83 ms at 44.1 kHz but exactly 32 ms at 48 kHz), the rounded PTS leave a sub-millisecond gap or overlap at every buffer boundary. `AVSampleBufferAudioRenderer` then reconciles a discontinuity at each one: ~29 clicks per second, a continuous crackle.
- With the sample clock, consecutive buffers line up exactly.
- A real source discontinuity (> 100 ms off the predicted clock, such as a seek or an edit) re-anchors, so genuine gaps are not hidden. `flush()` drops the anchor.
- The clock advances only on a buffer that was actually emitted, so a dropped buffer adds no phantom samples.

### Live audio look-ahead and edge rebuffer

**The problem.** On live sources with DVR (a rewindable window of the live stream), the DVR feeder loop reads packets from a ring buffer and interleaves audio behind the video renderer's back-pressure gate. On its own, the audio renderer can then hold no more than the video queue allows (under 1 s measured). On devices where software 1080i decode plus deinterlace runs near real time, that margin is zero, and every feeder stall is an audible dropout (#107).

**The look-ahead pump.** The feeder runs an audio look-ahead pump (`AudioLookaheadPolicy` + `AudioLookaheadState`). It is an independent cursor into the ring. It decodes and enqueues audio packets ahead of the combined cursor (the one that feeds audio and video together) until the renderer holds `targetLeadSeconds` (4 s) over the synchronizer clock.

- Audio delivery does not depend on video decode speed. A chronically slow video decode shows as late video frames under smooth audio, which is the right priority.
- DVR seeks reset the pump cursor together with `setFeedCursor` (compare-and-set, the seek wins).

**Edge rebuffer.** The same pump pass handles a live source that delivers below real time. When the pump drains the ring at the live edge, the free-running clock would otherwise outrun the stream for good: every later sample lands in the clock's past, a continuous chopping that never recovers.

So `AudioLookaheadPolicy.clockAction` pauses the clock at `underrunPauseLeadSeconds`, refills, and resumes at `rebufferResumeLeadSeconds`. This mirrors AVPlayer's stall handling on the native path.

**Progress of the hold (AE#1168).** While the clock is held, the pump publishes `AudioLookaheadPolicy.rebufferProgress`: the audio lead against `rebufferResumeLeadSeconds`, or the buffered media against the resume cushion when that is further from its threshold. Its fraction is 1 exactly when `clockAction` resumes. The first reading goes out ahead of the flag and the granting one just before the flag clears, so the engine's `rebufferProgress` runs from the stall to a full bar. Readings are throttled to 0.1 s of change.

**Seek landings near the frontier.** A host app seek does not trigger that rebuffer on purpose. A software live landing closer to the reader's frontier than `rebufferResumeLeadSeconds` is held that far back (`AetherEngine.softwareLiveLanding`, Sodalite#104).

Why: on a real-time source the lead arrives exactly as slowly as it is deep. A landing at the frontier would park the clock for that long, then resume at the same distance behind as the held-back landing starts from.

**Segmented live sources.** A source that delivers whole segments (a live HLS ingest) gets a holdback (a fixed distance kept behind the newest media) sized from the segment length (`SoftwareLiveHoldback`, AE#813).

These all follow that holdback:

- the join lead (how far behind the newest media playback starts),
- the landing,
- the live-edge tolerance,
- a rebuffer's resume cushion (`newest source PTS - clock`, on top of the audio lead, since the pump caps that lead at `targetLeadSeconds`).

A continuous source keeps the values above. A raw source that turns out to send in bursts gets the same holdback, sized from the longest recent gap the ring reader saw without new media (`LiveBurstCadenceMeter`, gaps under 2 s do not count). The reader runs ahead of playback whatever the transport does, so its gaps are the source's. The waits the engine puts on it (a DVR recovery, a seek window, or a ring-headroom hold before evicting unplayed media) close no gap.

Before the first gap is measured, the unit comes from one of two places. An origin seen before brings its remembered unit (`LiveSourceCadenceMemory`, kept in the caches directory). A join on an unknown origin whose source no longer flows once the connect burst has landed assumes a 10 s unit (`SoftwareLiveHoldback.assumedBurstUnitSeconds`) and starts that holdback back. The check runs at the moment the join decides anyway, so it adds no time. A measured gap always replaces either, and 12 s of steady delivery drops an assumed unit and records the origin as continuous. See [formats.md › Raw MPEG-TS that arrives in bursts](formats.md#raw-live-mpeg-ts-and-the-live-join).

**Resume after a source pause.** A paused source comes back in one of two ways:

- it skips what it missed and continues near real time, or
- it hands over the whole backlog at once. That leaves the picture the length of the pause behind the newest media, on a path that never catches up by itself.

So the feeder watches a resume with the join's rule (`SoftwareLiveJoinPolicy`, measured from the clock instead of the ring's first packet):

- Once the backlog has landed, the engine checks the span to the newest media. If it is past the band that the edge verdict already counts as the edge (`SoftwareLiveHoldback.resumeCatchUpSpanSeconds`), the engine moves the picture up to the join lead behind the newest media, through its own live seek (`SeekOrigin.liveRejoin`).
- An ordinary resume on a segmented source, up to its cushion plus one unit behind, is inside that band and is never followed by a seek.
- A source that skipped is left where it resumed.

**Ring-headroom hold (`LiveReadPacer`).** Once the live join has placed the cursor and playback is running, the ring reader holds whenever advancing would push the cursor near the ring's own effective eviction bound:

- its effective time window (minus up to 4 s of headroom), or
- its effective byte cap (minus up to 2 chunks, 8 MB at the default 4 MB chunk target, excluding played chunks strictly behind the active GOP's keyframe chunk), once at least `AudioLookaheadPolicy.targetLeadSeconds` (4 s) of unplayed media stands ahead of the cursor (2 s on a strict-retention ring, matching `rebufferResumeLeadSeconds`, or half a shorter window) so a single oversized GOP cannot starve the audio pump to one packet or suppress underrun pauses.

Because the hold tracks what the ring would actually evict rather than a fixed wall-clock lead, a large DVR ring holding a recording still in progress keeps reading at link speed, while short DVR rings, cushion-only rings, strict startup/playback-cushion rings, and byte-capped rings hold before evicting the active picture. A connect burst drains freely before join finishes, a paused session keeps advancing its live edge for timeshift, and `backgroundAudioOnly` disables the hold (shared with `ringAtHeadroom`) so the video gate does not stall audio when the display layer stops draining in the background. The hold also waits until the clock runs, because an audio track that starts late has to be read first, and it is off while a recording runs, so the file gets no hole from it.

For a looping source delivered at download speed, `AVIOReader` stops at its 64 MB `liveWinHighWaterDefault` backstop and reconnects once drained. Three real-time channel edge cases also apply:

- **Timeshift at the oldest end of a full ring:** a viewer playing at the oldest position of a full byte-capped or time-capped ring sits at the hold threshold, pausing the reader as chunks free. The first hold on a full ring can last up to 4 s plus one GOP (waiting for the active GOP's keyframe chunk to pass before chunks free), or up to 2 chunks (8 MB at the default 4 MB chunk target, well below the 64 MB HTTP window).
- **Playback below 1x:** on a real-time source played slower than 1x, the cursor falls behind until the reader reaches the hold and stays there, so an HTTP source fills its 64 MB `liveWinHighWaterDefault` window and drops off/reconnects.
- **Large connect burst under a tight strict cushion:** if a join settles after `maximumSettleSeconds` (1.5 s) while a long connect burst (for example 49 s) is still landing under a small strict cushion (for example 12 s), the remainder buffers in `AVIOReader`'s 64 MB window; reaching 64 MB ends the connection and reconnects once drained, losing media broadcast during the disconnect.

Diagnose with `aetherctl play --audio-stats` (see [cli.md](cli.md)).

### Software renderer retirement

Retirement is how a stopped host lets go of its renderers safely. Each software playback host owns a fresh display layer. On stop, `AudioOutput` asks for immediate synchronizer removal with an invalid time, and returns without blocking the main actor.

- A shared retirement task keeps the output, synchronizer and display layer alive until AVFoundation calls the completion handler. Cancellation does not release them early.
- Repeated detach requests share that task.
- A caller that reuses the same layer must await retirement before attaching it again.

### Software PiP subtitle compositing

While `pictureInPictureActive` is true, `SampleBufferRenderer` passes each decoded frame through `SubtitleFrameCompositor` so subtitles appear inside the system PiP window, which displays only the sample-buffer layer.

- By default the compositor renders active cues with CoreText using `SubtitleCaptionStyle` and caches the resulting overlay across frames. A host can replace that drawing with its own renderer via `subtitleFrameOverlayProvider`.
- Every failure path and IPT frame (Dolby Vision Profile 5 and AV1 10.0) passes the input buffer through untouched, and composited frames carry the source pixel aspect ratio, colour tags, and Dolby Vision metadata.
- On iOS (excluding Mac Catalyst), `SubtitleFrameCompositor.appInBackground` is updated by the engine's lifecycle observers so compositing switches to a CPU `CIContext` while backgrounded instead of submitting Metal work, for the same reason as the deinterlace graph ([Deinterlace timing log](#deinterlace-timing-log-ae1112)).

## Optional video stages

### Low-resolution upscaling

With `LoadOptions.upscalesLowResolutionVideo` (#846, AE#1039), `load()` asks `UpscaleRouteDecision` once, from the probe, the display size and the device (`AetherEngine+Upscale.swift`). The decision is a pure function and logs one line.

**When the route is taken.** All of these must hold:

- SDR, non-Dolby-Vision, 8-bit 4:2:0 video below 1080p,
- OS 26 or later,
- the display is larger than the source,
- not a wireless AirPlay route, and not a live session with demuxed audio.

`upscaleScaler = .lineArt` also takes 10-bit and 1080p. `upscalesFullHDVideo` takes sources larger than 1280x720 up to 1920x1080 (8 or 10-bit) for `.lanczos`; with both options on, the source's size picks the scaler (`UpscaleSizePolicy`), at load and on a mid-stream size change. A plan whose stage gave up earlier in this process (`UpscaleFailureMemory`) is not taken again at that rate or a faster one.

**Where it runs.** A taken route moves the session to the software host, also when it would otherwise have played natively (`sourceSoftwareOnlyForUpscale`). Such a session decodes H.264 and HEVC in VideoToolbox, as it would have natively ([Hardware decode for H.264 and HEVC](#hardware-decode-for-h264-and-hevc)). The host wraps its decoder's frame handler (`UpscalingFrameHandler`), and `FrameUpscaler` runs on every decoded frame:

- `.automatic`: for SD (at most 1024x576), VideoToolbox low-latency super resolution on the Neural Engine, then Lanczos-3 from the ML output to the target size (`LanczosPlaneScaler`). Where the device offers no scale factor (an A12 Apple TV, or VT refused here before), the plan is `.lanczos` straight to the target (`UpscaleRouteDecision.makePlan`). Above SD the size policy hands the source to `.lanczos` too (`UpscaleRouteDecision.isAboveSD`, AE#1229).
- Lanczos took MetalFX's place after the ML pass because the two score the same there, 49.26 against 49.23 VMAF NEG on MPEG-2 DVD frames, and without an ML pass Lanczos matches MetalFX (45.96 against 46.06) at a quarter of its cost ([measurements](measurements.md#which-scaler-below-1080p-ae1229)). The stage needs no MetalFX and no tvOS 27.2.
- VT can round its output past the plan's estimate. Lanczos only scales up, so an ML output larger than the target on an axis builds the plan without its ML pass instead of failing the stage (`UpscalePlan.fitsTarget`, logged as `[Upscale] ML output ... exceeds the target`).
- VT can hand back another 8-bit format than the decoder's (420f against 420v). The planes hold the same codes, so Lanczos reads them as they are and writes the decoder's format (`LanczosPlaneScaler.encode(outputFormat:)`), with no copy. Only an ML output that is the target already is copied, to change its format.
- SD stays on the separable Lanczos-3 even where its ratio repeats (`UpscalePlan.ewaAboveSD`): it runs Lanczos only as the automatic route's fallback.
- The simulator builds no stage, so the load refuses the automatic route there (`stageNotBuilt`).
- `.lineArt`: Anime4K's networks as Metal compute kernels, the mode and size `LoadOptions.lineArt` asks for (`LineArtStage` runs any network's kernel graph, `LineArtNetwork` and the generated `LineArtNetwork+*.swift` hold them), then a bilinear resample. Each network compiles on first use (`LineArtKernels`), so a session never compiles the large networks it does not run.
  - **Shared kernels.** Passes that read the same textures share one kernel (the L networks' pairs). An upscale network's residual passes run inside its output kernel, which also applies the highlight clamp, so neither the residuals nor a separately clamped 2x picture are stored.
  - **Blocks per thread.** Most 3x3 passes of the S and M networks write a block of 2x2, 2x1 or 1x2 samples per thread and share the reads between them (`LineArtNetwork.Pass.block`).
  - **Odd sizes.** A picture with an odd width or height runs pipelines of its own, whose last blocks handle the edge. A mid-stream change to a size whose pipelines are not compiled builds the stage on the build queue, and frames pass through until it is in, as for EWA.
  - **Same output.** The picture is the same, bit for bit, as with one kernel per pass and one sample per thread, shown on an M1 and an M1 Max. `LineArtFusedKernelTests` checks it for all 12 networks and both output kernels, on whatever GPU runs the suite.
  - **When that test fails on a GPU.** The block shapes are measured, since a compiler may group a sum differently in a block. Give the failing kernel a smaller block in `BLOCKS` in `Scripts/generate-line-art-shader.py` and run the generator again.
- `.lanczos`: Lanczos-3 on the Y'CbCr planes, rows then columns in one kernel per plane, straight to the target (`LanczosPlaneScaler`, taps from `LanczosTaps`). No RGB texture and no colour arithmetic.
- `.lanczos` with `LoadOptions.ewaLanczos`: libplacebo's EWA Lanczos on the same planes, one radial pass per plane (`EWAPlaneScaler`, weights from `EWATaps`). Only where the ratio repeats every 4 outputs or fewer (`EWATaps.repeats`), with a kernel generated for the plan and its weights compiled in; a target within 8 samples of such a ratio takes it, centered with a black border. Every other ratio runs the separable Lanczos-3, since EWA there costs ten times as much. See [api.md, `ewaLanczos`](api.md#ewalanczos).
- The stage returns nil whenever the original frame should go out instead. Its VideoToolbox session is built off the decode thread (about 4 s cold on Apple TV), and frames pass through unchanged until it is ready.

**Budget.** Over a 48-frame window the stage's mean time must stay under 90% of the frame interval. The time counted is how long each frame holds the decoder's thread ([two frames in flight](#two-frames-in-flight-on-the-gpu)).

- An overrun first drops one rung: the ML pass of an automatic stage (Lanczos alone to the same target, `MLCostMemory` remembers it for the process by ML output size and frame interval, so a later stage at least as heavy and as fast starts without it; a size change in the session still follows the options, and the memory decides per size, so a lighter size runs its ML pass again and is no longer degraded), or a line-art rung (`LineArtSettings.cheaper`: a size smaller in the same mode, then the bare upscale; `LineArtCostMemory` remembers each rung's overrun by its multiply-adds, so it covers every rung at least as heavy) and then line art itself, for the automatic scaler (8-bit below 1080p with a VT pass) or Lanczos (everything else, `lineArtFallback`), or EWA Lanczos for the separable Lanczos-3 (`EWACostMemory` remembers it for the process, by output samples times the filter footprint, and the session's plan drops EWA so a rebuilt host starts separable).
- Three ML failures in a row drop the VideoToolbox pass: Lanczos alone to the same target, and at every later size of the session (AE#957).
- One GPU hang under EWA Lanczos (a faulted command buffer, or a frame over a second on the GPU) drops to the separable Lanczos-3 at once, and `EWAFaultMemory` keeps EWA off for the process. GPUs older than A11 never run it (`FrameUpscaler.runsEWA`): on an A10X the kernel [hung for 5.5 s at a time](measurements.md#ewa-lanczos-on-an-a10x).
- After a line-art fallback, every later size picks by the fallback's own rule (`UpscaleRouteDecision.lineArtFallbackScaler`): the automatic route for 8-bit SD, Lanczos for anything else, 720p included.
- A fallback built off the decoder's thread publishes the plan it asked for. If the stage builds another one (an ML output past the target runs Lanczos alone), the install publishes that plan instead. If the pass never delivered a frame, `MLRefusalMemory` stops offering ML factors for the process. An A12 Apple TV on tvOS 27.2 reports VT super resolution and fails every pass ([measurements](measurements.md#upscale-stage-on-the-a12-ae957)).
- A further overrun, or three failures in a row of anything else, disables the stage for the session.
- If only the stage had put a URL VOD session on the software path, the session is then rebuilt on the native path (`upscaleDisableReturnsToNative`).

**Under a fill zoom the stage scales only what is on screen** (Sodalite#118). `setFillPictureArea` sends the stage the zoom and the view's size in pixels (`UpscaleWindowRequest`). `UpscaleRouteDecision.windowPlan` turns that into one separable Lanczos-3 pass from the visible part of the frame (fractional start and size, held in `LanczosTaps`) to the screen pixels it covers. The kernel is the same; taps at the window's edge read the real neighbours. The stage builds that plan next to the whole-frame one and parks the latter until the zoom ends. A switch is not a rung: no degraded flag and no cost memory, but an overrun or a failed build hands the zoom back to the compositor for the session.

Only a Lanczos stage does this (EWA included, which runs the separable kernel for the window). Line art and the ML pass for SD stay on the whole frame, and the compositor zooms their picture: a window would replace the scaler. `FrameUpscaler.windowsUnderZoom` says which case it is, so a zoom out does not wait for wider frames that never come.

- Each windowed frame carries an `UpscaleWindowTag` (the window and the whole picture's size). The renderer reports the whole picture's size for it, so `softwareDisplaySize` and the zoom do not move, and records where the window changes.
- `AetherPlayerView` lays the layer out to the window's part of the unzoomed plane, and the unchanged zoom carries it onto the screen pixels it was scaled for. Under a zoom the layer lies on its exact rectangle with `.resize`: the layer refits a frame of another shape when it is enqueued, not when it shows.
- The engine switches the layout when the layer reads back a frame of the new window (`displayedPixelBuffer()`, mapped back to its tag by IOSurface, since the readback drops attachments). A plain layer with the frame on screen covers the switch from 50 ms before until the layout is there. Measured: [One pass under a zoom](measurements.md#one-pass-under-a-zoom-sodalite118).
- A zoom that shows more of the picture is held until a window that covers it shows (at most 0.6 s, a paused live session until it plays), and a paused frame is decoded again for it.
- The layout follows the transitions due by the shown frame's own time, which the renderer records per IOSurface, so a window that comes back after a quick off and on is not mistaken for the one still on screen.

`$activeUpscale` publishes what runs. See [api.md, `upscalesLowResolutionVideo`](api.md#upscaleslowresolutionvideo). To time each plan on a device, [`aetherctl bench`](cli.md#bench) runs the real stage (`UpscaleBenchmarkStage`) for 480p and 720p automatic (ML, then Lanczos), Lanczos and EWA Lanczos at 480p and 720p, both line-art rungs at 1080p, Lanczos at 1080p, and EWA Lanczos at 1080p, 1916x1036 and 1904x800 (one case per kernel).

**The frame chain** (`FrameChain`, AE#957) is what the line-art scaler runs on. It turns the 4:2:0 frame into a half-float RGB texture, runs its stages, and turns the result back into the input's format at the target size, all in one command buffer.

- A chain whose stages all leave the picture alone (`FrameChainStage.isIdentity`, today `PassThroughStage`) at its own size runs as one kernel with no RGB texture. One per-pixel stage may join them (`FrameChainStage.fusedToneMap`, today [`ToneMapStage`](#hdr10-tone-map)): the kernel then runs that stage's arithmetic on each sample, rounded to half as the two passes store it. On an A12 Apple TV the RGB texture cost most of the 10 ms the two passes took per 4K frame. Line art changes the picture and the size, so it keeps the two passes. The one kernel is the fast path for chains that only convert or tone map, and the benchmark times both.
- That kernel is `frameChainRoundTripWide` when the width and the picture's x origin are multiples of 4: it reads and writes four luma samples per texel and folds the colour arithmetic, 2.7 ms per 4K frame on the A12. Otherwise `frameChainRoundTrip`, one sample per access, 4.0 ms.
- Every other chain keeps the two passes: a stage reads its neighbours from that texture.
- Both paths give the same picture: luma unchanged, chroma within one code value.
- Working textures are `rgba16Float`, except line art's two highlight-clamp statistics textures, which hold one luma maximum per sample and are `r16Float`: a quarter of the bytes, the same values ([Measurements › Line-art statistics in one channel](measurements.md#line-art-statistics-in-one-channel)).

**Chroma siting.** Every scaler reads the 4:2:0 chroma where the frame's tag puts it and writes it back at the same spot (`ChromaSiting`, from `kCVImageBufferChromaLocationTopFieldKey`, else the bottom-field key). The output buffer keeps the input's tag, so the two have to agree.

- The software decoder tags each 4:2:0 frame with the stream's `chroma_location`, as VideoToolbox does. An untagged frame counts as left-sited, the default of MPEG-2, H.264, HEVC and VC-1. DV 4:2:0 counts as left too, since its Cb and Cr sit on different rows.
- The frame chain samples the chroma bilinearly at each luma sample's own position.
- After the ML pass, Lanczos reads the siting from the source frame's tag, which the stage copies onto the ML output, since VideoToolbox's buffer may carry none. VT keeps the chroma where that tag puts it, so the copy is right. Measured on an M1 (2026-12-12) with a 720x480 frame whose luma and left-sited chroma both step at one column: the chroma edge should sit 1.0 output sample before the luma edge at 2x. Lanczos alone put it at 0.97, VT's 2x at 0.75 read as left-sited and 0.25 read as centred. Through ML 2x then Lanczos to 3240x2160 it lands 1.54 before the luma edge against 2.25 expected, so VT's own quarter-sample shift survives the Lanczos pass. Retagging could not remove it: centred would land 0.5 further off.
- On the way back, a 2x2 block's chroma is the block's RGB taken at the chroma sample's position. That is the mean of the block for centred chroma and the mean of its left column for left-sited chroma, with no samples from outside the block.
- On an axis where chroma sits on a luma sample, that is a point sample without a prefilter. In a same-size round trip it is the exact inverse of the read. A [1, 2, 1] prefilter would need the neighbouring block, which the line-art output kernel does not have, and at 2x the chroma in the scaled picture comes from the source's chroma plane, a quarter of the target width, so there is little for it to remove.
- Lanczos scales the chroma plane on its own, so its chroma taps move each output sample's source position by the siting (`LanczosTaps`, `offset`). EWA Lanczos places its chroma samples the same way (`EWATaps.position`); a frame with a siting not seen before compiles its chroma kernel on the encoding thread, once.
- Before this, every scaler treated chroma as centred. Left-sited chroma came out half a target pixel to the right at 2x, a colour edge beside its luma edge. A same-size round trip blurred each chroma sample with its neighbours, by up to 72 codes (10-bit) on hard chroma edges in `ChromaSitingTests`.

**Colour volume.** Each stage declares the colour volume of its output (`FrameChainStage.outputColorVolume`), and the chain writes the frames' HDR10 metadata from it. Without that, a stage that tone maps to the display's peak would still go out with the source's metadata, and the display would tone map a second time.

| A stage declares | The output frame carries |
|---|---|
| `.unchanged` (the default) | the source's own mastering display and content light level, or none when the source has none |
| `.hdr10(values)` | those values in both keys, over the source's |

- The last stage that declares a volume sets the chain's. A dither or LUT stage after a tone mapper declares nothing and keeps the tone mapper's volume.
- `FrameChain.attach(from:to:)` gives every output buffer its attachments: the source's, minus the geometry keys (the output is the picture region alone, so a clean aperture would crop it again), then the declared HDR10 metadata. The HDR10 probe calls it. `FrameUpscaler` runs the same step on every rung, with `.unchanged` when it built no chain.
- `PassThroughStage` and `LineArtStage` declare nothing. `ToneMapStage` declares the mapped metadata ([HDR10 tone map](#hdr10-tone-map)).

### HDR10 tone map

`ToneMapStage` and `BT2390ToneCurve` (AE#957) are a [frame chain](#low-resolution-upscaling) stage: the BT.2390 EETF (ITU-R BT.2390, section 5.4.1) from the source's peak to a lower target peak, on the PQ-coded RGB of an HDR10 frame. The [picture processing](#picture-processing) runs it in playback; the HDR10 probe's `chain+tonemap` mode and the benchmark build it too.

- Below the knee the picture is unchanged to the code value. From the knee, a Hermite spline rolls the rest of the source range off into the target's top. Values above the source peak land on the target peak.
- The knee is at 1.5 times the target minus 0.5 on the curve's scale (PQ of the target over PQ of the source peak). A 1000 nit source to a 600 nit target starts rolling off at 464 nit.
- No curve is built for a target below a third of the source peak on that scale (about 5 nit for a 1000 nit source): the knee would fall below 0 and the spline would turn back down.
- It maps each R'G'B' component, as BT.2390 does: highlights above the target move toward white instead of clipping one channel.
- Black is not mapped (source and target black are 0, as on an OLED).
- The source peak is MaxCLL when it is known and below the mastering peak, else the mastering peak (`ToneMapSourcePeak`). No curve is built when the target is at or above it.
- The stage declares the mapped metadata: the target as the mastering peak, the source's mastering black, and MaxCLL and MaxFALL through the same curve.
- The shader computes both sides of the knee and picks one, so its cost does not depend on the picture. The spline is one cubic per component, its coefficients worked out once on the CPU (`FrameChainToneMapParams`). On a GPU it matches the CPU curve to within a quarter of a 10-bit code, and the one kernel matches the two passes to within one code.
- On the A12 Apple TV at 4K the one-kernel tone map takes 5.3 ms per frame (GPU 4.0 ms), and 4K60 played with no dropped frame. As its own pass between the two passes it takes 16.9 ms, more than a 60 fps frame. Numbers: [measurements.md › Tone map at 4K60 on the A12](measurements.md#tone-map-at-4k60-on-the-a12-ae957).

### Picture processing

With `LoadOptions.videoProcessing` (#957), `load()` asks `VideoProcessingRouteDecision` once, from the probe and the display (`AetherEngine+VideoProcessing.swift`). The decision is a pure function and logs one `[VideoProcessing]` line. Its one stage today is the [HDR10 tone map](#hdr10-tone-map) above.

**When the route is taken.** All of these must hold:

- HDR10: PQ, not Dolby Vision, no HDR10+ known at load, 8 or 10-bit 4:2:0,
- the stream declares a mastering display or MaxCLL before its first packet (container, `hvcC` or `av1C`, read by `HDR10StaticMetadataSEI.declared(by:)`, the same values the decoder starts from),
- a curve exists: the source peak is above the target, and the target is not below a third of it on the PQ scale,
- the display takes HDR10, and the panel routes as HDR once the load has settled it. A load with the option on and an HDR10 format waits for the panel switch before it decides, so it gives up AE#348's overlap of the switch with the first segments. An unsettled panel never counts as HDR,
- OS 26 or later, not a wireless AirPlay route, and not a live session with demuxed audio.

A title whose processing gave up earlier in this process (`VideoProcessingFailureMemory`) is not taken again: at that frame rate or a faster one after an overrun or failures, at any rate after HDR10+.

**Where it runs.** A taken route moves the session to the software host, also when it would otherwise have played natively (`sourceSoftwareOnlyForVideoProcessing`). The host wraps its decoder's frame handler, and `FrameToneMapper` runs on every decoded frame:

- It builds a `FrameChain` with one `ToneMapStage`, which the chain fuses into its one kernel, and `FrameChain.attach(from:to:)` writes the mapped metadata on every output frame.
- The curve starts from the frame's own HDR10 metadata, and from the stream's declaration for a frame without any. Other values rebuild the chain.
- A frame it does not apply to (not PQ, not 4:2:0, a peak at or below the target) goes out as decoded.
- Upscaling and processing never both take a source: one wants SDR, the other HDR10.

**Budget.** The upscaler's: over a 48-frame window the mean time a frame holds the decoder's thread must stay under 90% of the frame interval. There is no lighter rung, so an overrun, three failures in a row, or a frame carrying HDR10+ disables it for the session. A display applies HDR10+ to the picture it receives, so a mapped picture would be mapped twice.

- If only the processing had put a URL VOD session on the software path, the session is then rebuilt on the native path, by the upscaler's rule (`upscaleDisableReturnsToNative`).

### Dolby Vision Profile 7 FEL

Profile 7 Dolby Vision (UHD Blu-ray) carries two video layers: a base layer, and an enhancement layer whose residual refines the picture. A FEL (full enhancement layer) carries real picture data in that residual.

By default a Profile 7 source plays its base layer on the native route, with each RPU (the per-frame Dolby Vision metadata) rewritten to Profile 8.1. That drops the residual. Two optional stages keep it, each behind a package trait that is off by default. Which to ship, and why: [dolby-vision-fel.md](dolby-vision-fel.md).

**Curve fold** (trait `DolbyVisionFelCurves`, `Video/FelCurves/`). It stays on the native route.

- `FelCurveLookahead` sits between the demuxer and `HLSSegmentProducer` on a VOD source. It holds back one GOP (group of pictures, from one keyframe to the next) of packets, video and audio, then releases them in read order.
- Each scene that starts in the GOP is measured on its first picture: both layers decoded with VideoToolbox, sampled by `FelCurveSampler`, fitted by `FelCurveFit`.
- That luma residual is folded into the 8.1 RPU's luma curve, and the platform's Dolby Vision decoder applies it.
- It is not armed on live sources, with `foldsDolbyVisionFEL` off, or while the AVPlayer-output route below needs the enhancement layer intact. It pauses while the RPU cannot reach the picture (AE#1018).

See [dolby-vision-fel.md, section 7](dolby-vision-fel.md#7-curve-fold-on-the-native-route).

**Dual-layer composition** (trait `DualLayerDolbyVision`, opt-in with `preferDualLayerDolbyVision`). `DualLayerRouteDecision` decides once per Profile 7 source whether the stream is FEL and the device can decode both layers in real time. If so, the session takes one of two routes:

- **Software host** (`dualLayerRoute = .softwareHost`, the default). `DualLayerVideoDecoder` decodes both layers and composes them on the GPU (`DoviFelComposer`).
- **AVPlayer output** (`dualLayerRoute = .avPlayerOutput`). The session stays native. AVPlayer plays the 8.1 base layer and the audio from the loopback (the engine's local HLS server) and owns the clock.
  - `DualLayerOutputRoute` takes its decoded frames from an `AVPlayerItemVideoOutput` and pairs them with the enhancement-layer packets the producer's read hands to `VideoPacketTap`.
  - It composes them with the same decoder and shows the result in a display layer above the hidden player layer.
  - The forward window is capped at 10 segments so the enhancement-layer ring still covers the playhead.
  - The route stands down when AirPlay or an external display takes the picture.

See [dolby-vision-fel.md, 5.2 Routing](dolby-vision-fel.md#52-routing) and [5.2.4 The AVPlayer-output route](dolby-vision-fel.md#524-the-avplayer-output-route).

### Two frames in flight on the GPU

`PipelinedFrameStage` (AE#957) runs the per-frame GPU stages: the upscaler and the picture processing. Without either it runs the pool copy ([above](#the-pool-copy-without-the-upscaler)). It keeps up to two frames on the GPU at once, so the GPU does not sit idle between one frame and the next.

- The decoder's frame handler encodes the frame's GPU work, commits it and returns. The frame goes to the renderer when its work has completed.
- Frames leave in the order they were decoded. A frame that needs no GPU waits for the frames ahead of it. With nothing ahead, it goes out on the decoder's thread, as before.
- The handler waits while two frames are undelivered. That is the back-pressure: the decoder never runs more than two frames ahead of the renderer.
- After every decoder flush or drain (seek, error recovery, end of stream, a live seam) and in `stop()`, the host calls `settle()`. The frames still on the GPU reach the renderer before it flushes. `settle()` gives up after 0.5 s and logs `[FramePipeline] settle: ...`, because stop, a DVR rewind and the video recoveries call it on the main actor.
- Each frame carries the generation its packet was read under, taken when the decoder hands it over, and goes out only while that generation is live (the AE#491 check). At delivery the demux loop may already read packets of the new position, so a check made only then would let a frame from before the seek through. A frame stale at hand-over never reaches the GPU.
- A frame whose GPU work failed goes out as decoded.
- A stage can answer `.drop` (from `begin` or a `.later` step's `resume`) when it has no picture for the frame: the frame frees its slot and nothing is delivered for it.
- A command buffer iOS refuses because the app is in the background (`notPermitted`) also delivers the frame as decoded, and neither stage counts it as a failure. Before, three refused frames switched the stage off for the title.
- A frame's work holds its plane textures and the texture cache they came from (`MetalTextureLease`). A `CVMetalTexture` calls back into its cache when it is freed and does not retain it, so a stage can now drop or rebuild its chain while frames are still on the GPU.
- The budget counts the time a frame holds the decoder's thread: waiting for a free slot, then encoding. In steady state that is the stage's cost per frame.
- A frame that was in flight when its stage was rebuilt (an overrun rung, the ML fallback) is still delivered, but does not count against the new stage.
- A completion only queues the frame's times, and the frame goes out at once. The stage counts them at its next frame, on the decoder's thread, so a completion never waits for the stage's lock.
- The VideoToolbox super resolution pass runs off the decoder's thread too. The decoder's thread starts the pass and moves on. When VT answers, Lanczos is encoded and committed from VT's callback, so the next frame's ML pass (on the Neural Engine) overlaps this frame's Lanczos work (on the GPU).
  - One ML pass at a time. The low-latency scaler numbers its frames, and the next frame's Lanczos work must be committed after this one's. So the decoder's thread waits for the pass before, and that wait counts in the budget: with ML slower than Lanczos, the budget measures the ML pass.
  - The ML timeout (three frame intervals, at least 50 ms) is a timer. A pass that answers late keeps its buffers out of the pools until it does, as before.
  - A stage replaced while its pass ran (the Lanczos fallback, a rebuild) delivers that frame as decoded.
- `FrameChain.encode` and the upscaler's `encode` return the work uncommitted, because Metal takes a completion handler only before the commit. The synchronous `process` and `upscale` (tests, the probe) commit and wait; `upscale` also waits for an off-thread ML pass. The benchmark still runs the ML pass in line, so its wall time is one frame start to finish.

**Shared Metal plumbing.** The frame chain, the upscaler's Lanczos and EWA scalers, the FEL composer and `GPUFrameConverter` make their plane textures, dispatch their kernels and hold their textures through one helper, `MetalFrameIO`. Their pipelines are compiled once per device and process (`MetalPipelineCache`).

A failed build of the frame chain or upscaler kernels is kept for 60 s, so it is not compiled again for every stage, and is then retried (review R-P4-1). Metal reports a compiler-service interruption under memory pressure with the same error a broken shader gets, and a failure kept for good left tone mapping and upscaling off until the app relaunched. The FEL composer keeps its failure for the process, because it asks for its pipelines on every frame and a retry would put a compile on the decode thread.

A GPU without non-uniform threadgroups (the A10X in the first Apple TV 4K) cannot run `dispatchThreads`. There every kernel is dispatched in whole threadgroups, and each kernel's bounds guard drops the threads past the picture's edge.

On the A12, 720p to 2160p through MetalFX (the scaler the automatic stage ran then) held the decoder's thread about 9.5 ms per frame instead of 29.5 ms. Numbers: [measurements.md › Two frames in flight on the A12](measurements.md#two-frames-in-flight-on-the-a12-ae957).

#### 10-bit AV1 conversion

The P010 conversion and film grain of 10-bit AV1 (`GPUFrameConverter`, [formats › AV1](formats.md#av1)) run in a pipeline of the same kind, inside `SoftwareVideoDecoder`. While one frame converts, dav1d decodes the next.

- **Who.** Only the playback host, which sets `overlapsGPUConversion` before it opens the decoder. The probe, the still extractor and the tests read a frame as soon as `decode` returns, so they keep the conversion that waits for each frame.
- **Order.** Every frame of that decoder goes through the pipeline, one converted on the CPU included, so frames leave in decode order. The frame handler then runs on the pipeline's delivery queue.
- **Buffers.** The converter has one set of per-frame buffers (uniforms, grain templates, scaling, offsets, staging) for each frame that can be on the GPU. A frame's work is encoded in the pipeline's `begin`, after the wait for a free slot, so the set it writes belongs to a frame already delivered.
- **The picture.** The GPU reads dav1d's picture in place. The frame's work holds a reference to it until the work completes, because the decoder reuses its frame as soon as `submit` returns.
- **Simulators copy.** On a simulator the picture always goes through the staging buffer (`GPUFrameConverter.readsInPlace`). The simulator's Metal driver shares a no-copy buffer through `xpc_shmem_create`, which traps on memory from `malloc`, and dav1d's pictures come from `av_malloc` (AE#1280). It traps instead of returning nil, so there is no failure to catch.
- **Seeks.** Each frame carries the feed epoch it was emitted under (AE#492) and goes out only while that epoch is live. `flush()` moves the epoch on, so the frames still on the GPU are retired with the undecoded packets, and it waits for them before it returns. `drainForEndOfStream()` waits for the last frames, and `close()` for any left, so the host's own flush and drain order is unchanged.
- **Failure.** A frame whose GPU work fails is converted with `sws_scale` when the work completes, without its grain, as when the waiting conversion fails. A frame that never reaches the GPU is converted on the decoder's thread. A frame neither converts is dropped, as the waiting conversion drops it, because its pixel buffer was never written. So the decoder commits the work in a `.later` step, whose `resume` can answer `.drop` once the work completed.
- **Grain tables.** The frame's film grain tables (`AV1FilmGrainTables`) are built on the decoder's thread when its work is encoded. Their loops run with `while` over raw pointers, so a host's Debug build, which compiles the package unoptimised, keeps up too: written with `Array` and `for ... in` they took the whole frame interval there.
- **Log.** Every 240 frames the converter logs `[GPUFrameConverter] last 240 frames: encode ... ms, GPU ... ms, decoder thread held ... ms per frame`, ending in `(overlapped)` on this route and `(waited for each)` on the other.

Waiting for each frame held a 1080p 10-bit episode below its 24 frames a second on an Apple TV 4K (A15) in a host's Debug build, so the clock paused to rebuffer every few seconds; most of each frame's time there was the grain tables. Numbers: [measurements.md › 10-bit AV1 conversion on the A15](measurements.md#10-bit-av1-conversion-on-the-a15).

### HDR10 pass-through probe

A measurement switch for AE#957, not a feature. It checks whether HDR10 metadata the engine attaches to a frame of its own reaches the television. tvOS has no `CAEDRMetadata`, so the attachments on the buffer given to `AVSampleBufferDisplayLayer` are the only lever. Tone mapping to a panel's peak depends on the answer.

It is off unless `AETHER_HDR10_PROBE` is set (`HDR10PassThroughProbe.swift`). The variable is read at every software-path load, so a test host can switch it between loads. It never runs with an upscale plan or on the dual-layer decoder.

| `AETHER_HDR10_PROBE` | each decoded frame |
|---|---|
| `log` | unchanged; the first frame's colour tags and HDR10 metadata are logged |
| `meta` | the decoder's buffer gets the probe's mastering display and content light level values |
| `chain` | goes through the frame chain (`PassThroughStage`) into a buffer of the engine's own, attachments copied |
| `chain+meta` | both: the engine's own buffer, with the probe's values |
| `pulse` | as `meta`, but every 72 frames the values switch to a 4000 nit set (MaxCLL 4000, MaxFALL 1000) and back |
| `chain+pulse` | as `chain+meta`, switching the same way |
| `chain+tonemap` | through the frame chain with the tone-map stage, from the frame's own HDR10 peak to `AETHER_HDR10_PROBE_TARGET` nit (600 by default), with the metadata the stage declares |

- `AETHER_HDR10_PROBE_META` sets the values, as `maxcll=345,maxfall=123,peak=777,min=0.005` (the default). They share no number with a real master, so an analyser shows whose metadata a television got, and a MaxCLL of 345 changes the television's tone mapping visibly (`Probes/HDR10PassThrough`). A value out of range turns the probe off with one `[HDR10Probe] ignored:` line.
- `meta` changes the attachments of VideoToolbox's buffer in place. Attachments are not pixels, so reference frames decode the same, but it is a probe, not the output-metadata policy above.
- The chain runs on OS 26 and later on a device. Elsewhere, and on a frame the chain cannot take, the chain modes deliver the frame unchanged, without the probe's values.
- `chain+tonemap` is for timing the real tone-map kernel in playback (the 59.94 fps pacing number). A frame that is not PQ, carries no HDR10 metadata, or whose peak is not above the target passes through unchanged. When `AETHER_HDR10_PROBE_META` is set, a frame with no metadata of its own is mapped as if it carried those values, so a test clip without any still times the kernel (its cost does not depend on the values). The chain's log line names the curve: source peak and where it came from, target, knee, the output metadata, and whether it runs as one kernel.
- The pulse modes need no instrument. The pixels stay the same and only the metadata changes, so a television that reads it tone-maps the bright parts brighter and dimmer every 3 s at 23.976 fps. The first four switches are logged. The renderer makes a new format description for each switch ([VideoToolbox output metadata](#videotoolbox-output-metadata)).
- The log lines start with `[HDR10Probe]`: the first frame before and after, the format description built from the output, and the GPU time over each 48-frame window (the first ten). Three chain failures in a row turn the probe off for the session.

The device harness that plays every mode on an Apple TV is [`Probes/HDR10PassThrough`](../Probes/HDR10PassThrough/README.md).

The 2:3 pulldown retimer is not an optional stage. It is part of the native route's frame grid, see [2:3 pulldown timing on 24p film](architecture-native.md#23-pulldown-timing-on-24p-film).

## Audio on the software host

One table, kept with the native side, shows how each audio route sits on this host next to the native one: stream copy of E-AC-3 JOC, PCM decode, the object-audio render through `SoftwareAPACProducer`, and how `SoftwareAtmosRoute` picks per track. See [architecture-native.md, Audio routes and object audio](architecture-native.md#audio-routes-and-object-audio).

The channel layout and timestamp rules of the PCM decode are under [Audio channel layout and timestamps](#audio-channel-layout-and-timestamps).

**AC-3 and E-AC-3 play with their full dynamics.** FFmpeg's Dolby decoders apply the stream's dynamic range compression unless told otherwise. Apple's decoder on the native path does not (unless the viewer turns on Reduce Loud Sounds). So every FFmpeg decoder whose output is heard opens through `AudioDecoderOptions` with `drc_scale` 0. That covers `AudioDecoder` (this host, the audio-only host and the lazy tap use it), the `AudioBridge` decode and `AudioTapDecoder`. Apple's decoder ignores dialnorm just like FFmpeg's, measured on AC-3 encoded at dialnorm -31 and -20. Both decoders put out the same level for both.

- Before, a session that moved here (for example for upscaling) played quieter than the same title on the native path. On an E-AC-3 5.1 film it was -18.6 LUFS against Apple's -16.8, with peaks 1.5 dB lower, and -16.6 LUFS once the compression was off.
- A host that wants a compressed sound sets it with `AudioShaping`, the same on both paths.
- E-AC-3 JOC on this host goes through Apple's converter (`SoftwareEAC3AtmosDecoder`) or stays compressed, so it was never affected.

## Video frame tap

`installVideoFrameTap()` (AE#1383) gives the host small pictures of the running title. On this path `SampleBufferRenderer` offers every frame the display queue accepted to `VideoFrameTapWorker`, before subtitles are drawn on it.

- The worker takes at most one frame per `1/maxFPS` of source time and shrinks it at once on its own queue, so the decoder gets its buffer back. It holds two decoder buffers at most and drops frames beyond that.
- Frames are handed over before they are due. The small copies wait until the master clock reaches them. A flush (a seek) drops the waiting ones by its generation number.
- The colour conversion is done with tables in `VideoFrameTapColour`. Going through a `CGImage` cost about 20 ms of CPU per frame on an M1, because its colour pipeline is set up again for every image.

The native path pulls from an `AVPlayerItemVideoOutput` that stays on the item while the tap may read. What the host sees is in [API › The video frame tap](api.md#the-video-frame-tap).

## Audio tap

The audio tap gives the host app a copy of the audio that is playing. `installAudioTap()` (#95) returns an `AsyncStream<AudioTapBuffer>` of decoded playback audio:

- Format: mono Float32 48 kHz (`AetherEngine.audioTapFormat`).
- Timestamps: source-PTS seconds (`sourceTime`, same axis as `engine.sourceTime`).
- A `discontinuity` flag on any gap (seek, eviction, track switch, drops under pressure).

It is meant for host-side speech features (live transcription with SpeechAnalyzer) and audio recognition (ShazamKit signatures).

```
native ──► SegmentCache (init + seg N) ──► mov demux ──► libavcodec ──► swr (mono 48k) ──► AsyncStream
software ──► AudioDecoder CMSampleBuffers ──► AVAudioConverter (mono 48k) ──► AsyncStream
                       (.dialogue: swr matrix / channel copy takes the centre alone)
```

### Where the audio comes from

| Path | Reader | How |
| --- | --- | --- |
| Native | `LoopbackAudioReader` | Pulls the engine's own muxed fMP4 segments from the segment cache near the playhead and decodes their audio track out-of-band (libavcodec + libswresample). Each segment gets a fresh demux context that reads the init and fragment in place and discards every stream but the audio one (#910). Because it reads the mux, it follows the active audio track for free (the mux holds exactly the selected track, after the bridge), adds zero network load, and cannot stall playback. |
| Remote HLS (direct AVPlayer ingest, no loopback, VOD and live) | `AudioTapHLSReader` | `AudioTapHLSVariantResolver` picks the active audio rendition or muxed variant. `AudioTapHLSFetcher` fetches and decrypts (AES-128 clear-key) self-contained TS / fMP4 segments, sending `LoadOptions.httpHeaders` like the player's asset (#119). On VOD the reader follows the playhead and decodes near it. On a live playlist it starts at the segment under the playhead, so `sourceTime` is the time AVPlayer plays that audio. It places the playlist against AVPlayer's seekable end, which on a live item is the holdback point, not the end of the playlist: three target durations before it (measured on macOS 27.2, seekable end 18 s with 36 s loaded on a 6 x 6 s window). The segments between the playhead and the playlist end are the tap's read-ahead. The tap can see a new segment before AVPlayer reloads, and that fetch measures a segment early, so a later measurement can only move the placement forward. After a seek, Jump to Live, or falling behind, it re-anchors at the playhead and marks a discontinuity, and keeps the placement, since the item's timeline did not move. |
| Software | `AVAudioConverter` sink on `SoftwarePlaybackHost` | Mirrors the host's PCM output. A track passed through compressed (E-AC-3 JOC) is side-decoded for the tap. |

`AudioTapReaderSelection` picks the reader per session. `audioTapHasDeliverySource` tells the host app whether the current session can deliver at all, so a missing source fails loudly.

**Software path downmix.** The decoder emits the source channel layout up to 7.1 without downmixing, and a 7.1.4 or 9.1.6 PCM source at full width ([formats › PCM wider than 7.1](formats.md#pcm-wider-than-71)). The tap's sink mixes it down to mono:

- The sink takes its input format from the sample buffer's own channel layout. The channel-count-only `AVAudioFormat` initializer returns nil for every count above 2.
- It checks once per format that the converter really mixes down. Any discrete layout converts to digital silence without an error, so those are folded to mono inside the tap instead (#400).
- The converter runs with `downmix` on. Without it, AVAudioConverter maps by channel label instead of mixing: a stereo track arrives as its left channel, 2.1 as silence, and 4.0 to 7.1 as the centre alone (#908).

**Dialogue mode.** A `.dialogue` install (`installAudioTap(channels:)`) takes the front-centre channel alone instead of the downmix.

- The native and remote-HLS decoders set a one-row swresample matrix with the centre at unity.
- The software sink copies that channel out before the converter.
- Without a centre channel it falls back to the downmix. Each buffer's `channels` says which one it carries.

### Lifecycle

- One tap per engine. Installing again replaces the previous stream.
- `load()` and `stop()` finish the stream. Opt-in is per load. With no session, or a video-only source, the stream finishes immediately.
- The audio-only pipeline has no tap reader (`AudioTapReaderSelection` maps every backend but native and software to none). There too the stream finishes at once, and `audioTapHasDeliverySource` is false.
- A session-preserving reload finishes it too (audio / subtitle / disc-title switch, `reloadAtCurrentPosition`).
- Every delivery path is bound to the session it was installed on, and each install gets a fresh `AudioTapMonotonicFilter`. So a host app re-installs when the stream ends, and the new session starts on a clean timeline. It is not stitched across a reload that resumes slightly behind the old position (#356).

### Release window and memory

Both readers decode whole segments but release the decoded buffers along the playhead:

- A buffer goes out once it starts before playhead + lead (10 s).
- The head of the segment an anchor lands in is dropped if it already ended behind the playhead.
- So the stream is handed at most tolerance + lead (12 s), however long a segment runs.

That bounds the release window, not memory. The decoded rest of the current segment is held on top of it, so the held tail grows with the segment length. For example, a reader parked at 95 s on 15 s segments has released 12.1 s and still holds 14.9 s. Whatever the consumer keeps is its own.

A backward seek is detected from the playhead's own movement, never from how far the decode runs ahead of it (#864).

**Delivery and overflow.** Delivery is best-effort, and lossy only for a consumer that falls behind:

- The stream queues 256 buffers (`bufferingOldest`, about twice the release window at the 100 ms chunk floor).
- A buffer that arrives while the queue is full is dropped, and the first buffer taken after that carries `discontinuity`. A host app never reads contiguous PCM across an overflow.
- There is no non-evicting mode, because a stalled consumer would turn it into unbounded memory.

Live sources are best-effort.

Each path's tap reader belongs to that path (native, remote HLS, software). The tap is documented on this page because its sink and downmix rules are shared.

## Live sources on the software host

The native stream-copy path's live recovery (reconnect overlap, the replay boundary, playlist renewal) is in [architecture-native.md, Live sources](architecture-native.md#live-sources). The software host reuses the same replay guard and adds the rules below.

### Pictures before the first keyframe

A live source is joined wherever it is. In an open group of pictures, the pictures displayed just before the first keyframe refer to the group in front of it, which a late joiner never received. libavcodec leaves them out by itself, except for MPEG-2 coded as single fields: there it draws them as grey blocks and does not mark them as damaged. A live MPEG-2 session therefore shows nothing older than the first keyframe the decoder is fed, after each open and each flush (`skipsPicturesBeforeFirstKeyframe`). The rule goes by time alone, so a closed group loses its leading pictures too, a few frames at most. A seek target behind that keyframe still decides. Files start at their own first picture and are not affected.

### Timestamp jumps (the discontinuity fold)

Live sources, and VOD sources that cannot seek, jump their timestamps at programme boundaries, ad breaks and recording chunks. The software host folds each jump away, so decoders, renderers, the DVR ring and the live edge all see one continuous timeline. Both the DVR reader and the combined demux loop do this through `LiveTimelineFold`.

- A jump is a step of 10 s or more between two packets of the same stream. The stream's offset moves by the jump, minus one packet's spacing.
- On a live source a forward jump of 2 s or more folds too, when both streams make it. A provider that reconnects upstream resumes several seconds later, and unfolded the clock runs that gap over a frozen picture.
- So does a backward step of 1.5 s or more, the native path's own threshold. The source's clock can step back a few seconds while the program carries on. Unfolded, the renderer dropped every picture older than the one on screen until the timestamps had caught up, so that many seconds of program were skipped. For 30 s after a new connection (`LiveReplayContext.recentSeconds`) a step back is not folded: it can be the source sending again what was played, and those late pictures are meant to be dropped. The threshold stays clear of B-frames, which step back by their reorder depth in decode order (0.67 s for 16 frames at 24 fps).
- Such a short fold is provisional until the second stream makes the jump as well. If that stream instead plays on for 1 s past the point the jump left from (2 s when the two clocks started apart, because lining them up hides how far ahead one stream is read), the gap was loss in the first stream alone and its fold is taken back. The packets of that stream read in between were timed the length of the gap too early.
- **Streams whose clocks start apart are lined up at open.** When the second stream's first packet lies 10 s or more outside the first stream's raw range since its last seam (from its first raw timestamp since that seam to its newest one), it is lined up with the first stream's newest timestamp so both run on one clock. Keeping that range stops coarsely interleaved media (such as an fMP4 segment longer than 10 s whose video samples all precede its audio) from pulling the two streams apart. When shifting by one 33-bit wrap brings the packet within 10 s of that range, only the wrap is removed and the real offset is kept. Audio that a live join drops before its first keyframe keeps the distance found for it, as long as it goes on within 10 s of where it was dropped and the picture has not crossed a seam since. The alignment logs one `PTS discontinuity` line without treating it as a new program clock step (`LiveAudioPresence`) or flushing the decoders.
- A short jump that returns within 10 s, a run of packets stamped a few seconds ahead, undoes its fold. A stream whose packets lie 1 s or more apart, a radio channel's still picture, opens no short fold of its own; it takes over the other stream's.
- **Video and audio each find their own jumps** (AE#1053). An MPEG-TS splice does not move both streams at the same byte, so a fold keyed on video alone put the audio packets read between the two seams a whole jump off the clock. On a +347 s spike that left AC-3 queued 347 s ahead of the clock and the session silent until a retune.
- When the second stream reaches a jump the first one already crossed, it takes over that stream's offset exactly, so a splice keeps the two in sync to the tick. There are two tests. Its own estimate lies within 1 s of the other stream's offset. Or its packet behind the jump reads within 3 s of the other stream's newest timestamp (`sharedClockSeconds`): one program stamps sound and picture from one clock, so the two are on the same clock again.
- The second test is for streams that cross a jump apart. When a live MPEG-TS source restarts its clock, the old program's sound can end a second before its picture, and the new program's sound can start seconds after its picture. The estimate is then off by that distance, and sound and picture used to stay that far apart until the next jump. It is only read against a stream whose packets lie less than 1 s apart, because a still picture's newest timestamp is old.
- **Audio tracks that are kept but not played find their own jumps** (`LiveAlternateFolds`), in the DVR reader as well as in the loop without a ring. A kept packet that reads next to the picture or the playing track on the source's clock takes that stream's offset. One that is across a jump the others have not reached keeps the track's own fold. The DVR reader used to give its stored tracks the offset of the track it watches. A stored packet that crossed a clock step before or after that track then landed a whole step away: 26.5 hours ahead after a restart. It became the ring's newest time, and everything real was evicted again and again (`DVR eviction recovery`, `live source underrun`). The same happened minutes later, when libavformat took its wrap correction back, and whenever the watched track was absent after the restart. A jump of a stored track logs `PTS discontinuity #n (reader, stored audio N)`.
- The recording lookback keeps source packets as they came. `LiveFoldAxis` maps a session position to them, with its own offset for each side of a short jump. A jump that clears the lookback starts the axis over.
- Each jump logs one `[SWHost] PTS discontinuity #n (reader|demux, video|audio)` line, capped at 40 per session. `(adopted from the other stream)` marks the second stream of a splice, and `fold taken back` a short fold that turned out to be loss.
- The live read-ahead measures its reservoir on raw timestamps, upstream of the fold. A distance past any fill it could have built (forward window + 10 s) counts as a jump, not as a full reservoir, so a spike no longer parks the producer. The VOD cache keeps the old reading, because a cached seek back legitimately leaves more stored than the window.

**Where the video decoder is flushed.** A video jump needs the decoder drained and flushed, after the pre-jump packets and before the first post-jump one. On the combined loop's parked route that first packet carries a mark, and the flush runs when it reaches the head of the parked queue. The loop keeps reading audio meanwhile. It used to wait on the spot for the whole parked queue (~3.5 s of video), read no audio, and lose most of a 4 s audio lead at every jump (down to 0.33 s, measured). With the mark, a spike and a +5000 s splice both keep the lead at its no-jump level (3.30 s and 3.09 s minimum against 3.37 s). The audio decoder is still flushed when the video jump is read.

**A short step back over an intact stream flushes nothing** (`Seam.flushesDecoders`). The program carries on there, and a flush would cost the pictures up to the next keyframe. The decoders are flushed at such a step only when a damaged video packet was read within 1 s before it.

A short jump ahead is flushed like a long one, because media may be missing. A provider that lost its upstream for a few seconds and remuxes sends whole packets around the hole, so no packet carries a mark. Decoded without a flush, the pictures behind it would build on the wrong references. Where only the clock stepped, the picture waits for the next keyframe.

### A played audio stream that is absent after a clock step

Behind a clock restart the next program can leave out the audio stream the viewer or the host chose while another one carries the sound, an ad block for example. Before, the session played on without sound. With a ring, its clock also stopped where the old stream ended and never started again.

**What the source sent is kept, not acted on.** `LiveAudioPresence` notes in both read loops which audio streams each program delivered and where. A new program begins where the picture's clock steps by `LiveTimelineFold.thresholdSeconds` or more, except by a whole 33-bit wrap, which is libavformat's own. The read loops run ahead of the playhead, with a DVR window by minutes, and the viewer can seek both ways. So `SoftwarePlaybackHost` asks several times a second which stream belongs where the playhead is, and the engine moves the session when another one plays.

- **Absent.** The chosen stream did not begin to deliver steadily within `silenceSeconds` of the program's start, and another one did. Without a clock step a stream that goes silent is only pausing, and the session stays on it.
- **Back.** The chosen stream belongs again from the place where it delivers steadily: for `steadySeconds` without a gap of `steadyGapSeconds`. That needs no step.
- **When it leaves.** Where the sound of the chosen stream ends. With a ring it leaves `ringLeadSeconds` before that, because the clock stops as soon as the queue runs low. When the clock hardly moves for a second it waits for sound that does not come, and the session leaves from up to `standingClockSeconds` before the end.
- **Old sound behind the step.** Packets of the old program can trail the picture across the step. They count for the program whose clock they carry.
- **Which one stands in.** The same language goes first, then a track that is no audio description, then the same codec and channel count.
- **How it moves.** In place (`moveLiveAudio`), to a track the DVR ring stores or one in the backlog of the loop without a ring. `activeAudioTrackIndex` moves with it. The choice (`chosenAudioTrackIndex`) stays as it is. A stream that cannot be taken is left out for the rest of the program, and the next one gets its turn after `liveAudioMoveRetrySeconds`. A pick by the viewer goes first.
- **A stream the source adds** behind the restart is kept from its first packet on (`lateAudioTimeBase`), in both loops, and taken in place like any other. It joins `audioTracks` when the session moves to it. A fresh load would be no answer: its connection can start before the restart, bind the old stream and lose it again.
- **Its frames.** libavformat stamps only the first frame of each PES packet of such a stream, one in about 17 for AAC at a low bit rate. `LateAudioTimestamps` gives the others theirs. Without it the loops keep only the stamped ones, and the track plays chopped.
- **Its times.** libavformat corrects the 33-bit wrap per stream, so such a stream reads one wrap below the picture. The fold of the kept tracks takes that into account (`sharedClockSeat`), and a track that starts to play brings its own fold along (`LiveAlternateFolds.swap`).
- **None fits.** The engine publishes `liveSourceReset` for a fresh load, once per program, and at least `LiveAudioLossSpacing.seconds` after the last request, as on the native path. The picture goes on meanwhile.
- **Not for an HLS ingest.** It announces its discontinuities, and an ad there ends by itself.

### Software live replay admission and recovery

After a reconnect, a live source can send packets again that the engine already has (a replay). The replay guard catches them. `LiveReplayPacketReader` runs the same `LivePacketReplayGuard` before recording, clock-discontinuity folding and the ring append. Both the DVR reader and the live combined loop use it.

- The guard holds suspect packets in quarantine until it knows whether they are new. Quarantine is bounded to 96 MiB and 10,000 packets. EOF, a read failure, cancellation and explicit positioning release the packets it owns.
- A verified partial replay is never forwarded as fresh media.
- Sound alone never keeps a scan open. Silence and a steady tone repeat bit for bit, and after a backward clock step by a whole number of audio frames they do so at the same timestamps. The guard took that for a replay and waited for the picture to match. New pictures never do, so every packet was held until the quarantine was full: minutes without picture or sound. A scan that sound opened now ends as a mismatch once the picture has run on past its frontier for longer than an outgoing connection's tail can.
- A restart that the HLS playlist announces (`EXT-X-DISCONTINUITY`) clears the guard's history at the step back behind it. Otherwise a channel that airs one recording over and over loses every round after the first. The ingest counts announcements when it queues the segments, so several can be known before the first step is read. Each step back spends one, counted separately for picture and sound. An announcement expires when no step has followed after 60 s of source clock and more than 32 MiB of packets, twice the ingest queue, because a full queue still takes one whole segment more, so an ad break whose clock goes on does not excuse a later replay. The seam of a rejoin does not count: the reader marks that one itself, and media can really arrive twice behind it.
- An interrupted source surfaces as `liveSourceUnavailable`. Retry timing is left to the app, and transport loss is not treated as a codec incompatibility.

**Settling tail.** After paired verification, exact matching packets that the demuxer releases late stay suppressed until each track has advanced past the backward-discontinuity threshold. This tail never discards different compressed bytes just because their timestamps repeat.

**DVR cursor recovery.** During a DVR cursor recovery, acquisition waits before appending another packet, so it cannot evict the target while decoders and clocks are being repositioned. Memory and disk retention caps stay in force.

### Software Live without DVR

Ordinary live software playback with audio uses `DirectLiveAudioReadAhead` on the existing Demuxer connection.

**How it works.**

- A forward-only memory FIFO lets audio move ahead of a full video renderer.
- Bounded parking of compressed video, plus short consumer waits, keep already-read video ready to run when source I/O waits.
- The short waits apply only while video is parked (no wait when the parked head may decode, 10 ms otherwise). Without parked video the consumer sleeps until source data, EOF, a failure or cancellation wakes it, or until the running clock would reach the underrun point (see below).
- Video decoding yields between packets, so it cannot drain a whole parked batch before available audio gets a turn. While the read gate holds, nothing is read in between, so the renderer takes every parked packet it will until the gate opens (AE#1145). One packet per 20 ms wait fed bwdif about 17 packets a second against 25, and 1080i25 played as 34 fields a second instead of 50.
- The audio lead target is a ceiling, not a prefill required before start.

**Rebuffer on a dry source (AE#1121).** When the forward FIFO is empty and the audio lead falls under `underrunPauseLeadSeconds` (0.15 s), the loop pauses the clock and publishes `isRebuffering`. It resumes at `rebufferResumeLeadSeconds` (2 s). This is the DVR feeder's [edge rebuffer](#live-audio-look-ahead-and-edge-rebuffer) rule, with the empty FIFO standing in for the dry ring (`AudioLookaheadPolicy.directLiveClockAction`).

- Without it, a source slower than real time let the clock run past every sample it had. Sound stopped, every late frame was dropped, and the phase stayed `.playing` until the host reloaded. Measured with `aetherctl play --live --sw` on a paced 1080p25 TS origin, a 6 s stall left audio and video 3.5 s behind the clock for the rest of the session, and an origin at 80 % speed lost 0.2 s per second without end. With the rule the stall costs one rebuffer, the 80 % origin one rebuffer every 10 s, and neither drops a frame.
- Unlike the VOD loop there is no pause arm. A queue to read dryness off already separates a dry source from decode lag, and the live join starts with about 2.5 s of lead, so a source that delivers in exactly real time never comes near 0.15 s.
- The consumer is the only thread that can pause the clock. While the clock runs, its wait on an empty source ends where the clock would reach the underrun point (`sourceWaitSeconds`), so a full stall is caught too. While the clock stands (paused, held for the rebuffer, not armed yet) the wait has no limit, so an empty source still does not poll. Background audio never takes the pause (it paces on its own renderer), so it sleeps the same way.
- A host `play()` or `setRate` during the hold starts the clock while the hold is still on. Such a clock is judged by the underrun rule again. If the source is still dry and the lead is under 0.15 s, the clock pauses once more. Otherwise the hold ends as soon as the lead is back at the underrun point (0.15 s), because a real-time source never builds 2 s of lead under a running clock. The next underrun is a normal hold and waits for 2 s again, unless the host restarts the clock once more. With `liveStartAudioLeadSeconds` set, the start hold and the length of a later one differ (see below). The rule reads the rate the engine last commanded (`AudioOutput.isCommandedToRun`), because the synchronizer can still report the old rate just after the pause.
- A resume can come before 2 s of lead. A paused clock takes no video, so parked video fills its 4 MiB budget, and the loop lifts the hold rather than wait on a renderer that only a running clock drains. At high bitrates (around 20 Mbit/s) that budget holds about 1.5 s.
- At the end of a finite source the loop lifts the hold and waits for the parked video to drain. While playing it stops waiting once the whole tail lies behind the clock, frees it and ends (`SoftwareEndOfMediaClock.parkedTailIsBehindClock`). Such a tail is late to the last frame, and a clock that did not start again (seen on a CI runner) never takes a late frame. A tail still partly ahead of the clock is waited for, and so is a paused session. The VOD loop keeps waiting, so a slow decoder still hands its late tail over.
- A clock that armed off video because the audio never produced a buffer (#337) has no lead to lose and never pauses.
- There is no catch-up after the resume. A session that stalled plays behind the edge by the length of the stall, until a source reconnect lands at the edge again through the timeline fold.

**A start lead for sources that deliver in real time.** Such a source never adds to the lead it starts with. A session that opens quickly plays with a few tenths of a second ahead for as long as it runs, and every delivery that is late by that much costs a pause of about 2 s. `LoadOptions.liveStartAudioLeadSeconds` holds the start instead, once per load.

- The clock shows the first picture (`startPictureSeconds`, 0.04 s of clock), then stands until that much audio is ahead. The first picture is the one of the keyframe the join starts on. A join that gives up on finding a keyframe takes the next video packet instead.
- Sound can start before that picture on a join between two keyframes. If the source runs dry down to the underrun point there, the clock stands before the picture shows. It waits for the start lead, and there is no second hold on the picture.
- A session that goes to background audio during its start is not held when it comes back.
- A start that has the lead already is not held. If the source still had packets waiting `startHoldWindowSeconds` (1 s) after the first picture, it is ahead of real time and there is no hold either.
- A host `play()` during the start hold does not cut it short. The start lead takes the place of the underrun point in the rule above.
- A later underrun waits for the same lead. When it comes within `steadyAfterHoldSeconds` (30 s) of the end of the one before it, it waits for 2 s. The start hold does not count as the one before it.
- The lead is capped at 2 s, and values up to the underrun point ask for nothing.

**A hole in the audio is not a dry source.** Some broadcasts send no audio for a few seconds while the video goes on. Waiting brings nothing, since the audio does not exist. When at least `missingAudioSeconds` (1 s) of video has been read since audio was last fed, the clock keeps running for as long as there is video ahead of it, and a rebuffer that began before the hole showed ends once 1 s of video stands ahead. When the video runs out too, the clock pauses as above. A source that always sends its audio behind its video is not in a hole: audio keeps coming, so it waits for its lead as usual. Nor does a single step of 1 s or more in the video count, such as a radio channel's still pictures.

This covers holes shorter than 10 s. A longer one still stops the picture, only after the hole and no longer inside it. The timeline fold takes a step of `LiveTimelineFold.thresholdSeconds` (10 s) for a jump of the source and moves the audio behind the hole back by its length, so the clock has to wait for that audio.

**Starved video keeps the read open (AE#1145).** The read gate normally holds once decoded audio leads the clock by 4 s. On this route it stays open while the last video packet read lies less than 1 s ahead of the clock (`starvedVideoLeadSeconds`), until the audio lead reaches 12 s (`starvedVideoAudioCeilingSeconds`). The parked-video cap and the 4 MiB budget still hold.

- A source back from a stall can deliver seconds of audio before its video. Held on the audio alone, the loop stopped reading with 10 s of audio ahead and the parked video ran out. The picture fell 3 s behind the clock, then jumped ahead once the audio lead was back at 4 s.
- `[SWHost] AE#1145 read gate stays open for starved video` marks each stretch with both leads.
- Only this route passes a video lead. The VOD loop and the DVR feeder keep the audio rule.

**Every audio track is kept for a switch.** The loop reads all audio tracks and decodes one. `LiveSoundBacklog` keeps the last 16 s of each, longer than the 12 s ceiling above, because a switch has to start the new track at the clock and not at the read position. That costs 768 KB for a 384 kbit/s track. The loop looks for a new pick at the top of each pass, and a pick ends a wait at the read gate or on an empty source. It then flushes the queued audio and feeds the new track's kept packets from 0.25 s past the clock. A timestamp jump is found in each kept track on its own (`LiveAlternateFolds`), so the packets around it stay usable. The host side is in [Switching audio tracks](api.md#switching-audio-tracks).

**Memory budgets.** The forward store and the parked-video queue use fixed in-memory pacing budgets, independent of `sessionCacheByteBudget`, free disk space and disk-retention claims.

- These are queue thresholds, not total allocation ceilings: one indivisible packet may exceed a threshold. The forward producer then waits for consumption, and parked video drains before an oversized packet is admitted alone.
- Packet cost includes referenced buffer capacity and side data.
- Consumed records create no seek history and no public DVR window.

**Other rules.**

- If read-ahead setup is unavailable, playback keeps the direct loop.
- Replay filtering runs before recording and decode, with its existing admission and quarantine limits.
- Per-packet generation checks, first-keyframe audio admission and the unarmed-video clock fallback still apply.
- Sessions with a DVR or cushion feeder keep their separate route.
- Standard `[SWDiag]` audio-lead and parked-depth reporting covers this path (AE#934).
- For both live and VOD, entering background audio-only mode retires parked video before evaluating the read gate (including a queue that was already full), and uses audio-renderer backpressure.

## Software VOD compressed packet cache

**What it is.** Seekable software VOD that is read through one of the engine's byte readers gets a compressed packet cache: a producer reads packets ahead of playback and stores them, and the decode consumer, paced by the renderer, takes them out. The store is a session-owned FIFO (also called the spool) of lossless packet envelopes.

**What a record holds.** Payload, PTS/DTS, packet duration, position, flags, stream index, time base and every side-data entry. Neither decoded pictures nor source URLs are kept in metadata.

**Two payload copies per packet.** Between the demuxer and the decoder a packet's payload is copied twice, once into the store and once out of it:

- The intake keeps a reference to the demuxer's buffer (`av_buffer_ref`) instead of copying it.
- The memory store writes the record straight into its chunk (`append(encoding:)`). The disk store still encodes it into `Data` for the file write.
- On the memory store the consumer reads the record in place (`popRecord`) and copies the payload once into a padded buffer (`decodeForDecoder`). The disk store's `popRecord` reads the record into a `Data` first, then does the same. The decoder's `AVPacket` shares that buffer instead of copying it again.

Before, the memory store made five payload copies per packet and four allocations, and the disk store three copies. The record layout on disk and in memory is unchanged.

**What is not cached.** A source libavformat opens itself (a local path) stays on the direct loop. The spool exists to avoid a second trip to a source, and re-reading a local file is a page-cache hit.

### Storage

**Disk (default).** A session-owned temporary disk FIFO.

Each session gets its own directory under `$TMPDIR/aether-software-packets/`, a folder only the spool uses (AE#1203). The stale sweep lists that folder on every session start. A non-sandboxed process shares the bare temporary directory with every other process of the user, and a walk of one holding 83k entries took 8 s before the first frame. Directories an older build left in the bare temporary directory are not swept.

- Metadata reads and seek intent are main-thread safe. Disk operations and source reads stay on worker threads.
- Stop releases the session's directory. Bounded stale cleanup uses session leases, without following symlinks or deleting live stores.
- If the disk has no room, or creating the store fails, the session keeps its packets in memory, with the bounds tvOS uses below. Free space that other sessions have already claimed counts as taken.
- With `.disk` forced by the host there is no switch to memory. Playback then reads the source inside the decode loop, and a source that stops answering no longer pauses the film.
- Cache corruption at runtime is a reported playback failure, not silently skipped data.

**tvOS: memory.** On tvOS the same records live in purgeable memory instead (`SoftwarePacketMemoryFIFO`, bounds in `SoftwarePlaybackHost.memoryPacketStoreBudget`):

- a 96 MB forward window,
- up to 128 MB of played history kept volatile, so the kernel may reclaim it under pressure. A seek into reclaimed history is then a normal cache miss.
- No session files and no disk retention claim. The sweep of abandoned session directories still runs, at engine creation and at `load()` (AE#1148).

Why: on Apple TV the disk store's appends stall the demux thread while a download runs, and video it has already parked reaches the decoder late ([measured](measurements.md#tvos-packet-cache-disk-appends)). AVPlayer also keeps its progressive-download cache in memory on tvOS.

**Host override.** `LoadOptions.softwarePacketCacheStorage` (`SoftwarePacketCacheStorage`) forces either store on any platform: `.disk`, `.memory`, or `.automatic` for the defaults above.

### Limits

The host uses the existing `forwardBufferSegments` clamp and the native session retention and volume-safety policy.

- **The forward-second limit is measured on the reservoir**: the packets from the one the consumer last took to the newest one stored. That is what the producer is building, and two timestamps always describe it.
- The coverage frontier (below) answers a stricter question. It reports nothing once a hole or a single late presentation timestamp invalidates it, so it cannot be the only thing enforcing the limit.
- Byte and forward-time thresholds stop prefetch, with bounded slack for protected chunks and a single record.
- Old consumed chunks can be reclaimed exactly at the budget boundary, so refilling cannot deadlock.

### Coverage frontier

The cache frontier is how far ahead of the playhead the cache provably holds playable media. It is the intersection of the selected audio and video presentation coverage that contains the playhead.

- Unknown intervals stay unknown. Byte counts are never turned into guessed seconds.
- H.264 and HEVC use a bounded presentation reorder queue and confirmed successor timestamps. Why: a VFR packet's decode duration can be shorter than the picture's real display time, and a container that rounds durations down (41 ms against 41/42 ms deltas at 23.976 fps) would otherwise split the coverage at every frame (#613). VP9 and AV1 confirm each picture with the next one: their packets come in presentation order, a hidden reference inside the packet of the picture shown with it. As for the other codecs on this model, a picture held longer than a second leaves a gap.
- Larger discontinuities, and invalid or unexpectedly late timestamps, invalidate or split coverage.
- Other codecs keep strict packet-duration coverage.
- Coverage keeps its history behind the playhead for cached backward seeks, up to 4096 ranges per stream. When full, it forgets the ranges entirely behind the playhead rather than stop describing new packets.
- Without a proven compressed frontier, the existing decoded-cushion fallback still applies.

**Quantized audio packet coverage.** `SoftwareAudioPacketCoverage` tracks the possible integer sample-clock phases across admitted audio packets, instead of bridging every small gap with an epsilon.

- Codec geometry is limited to: fixed MPEG audio/AC-3 frames, declared AAC/E-AC-3 frame sizes, complete non-reservoir WMA v1/v2 blocks, and exact PCM sample frames.
- Unknown, packed or conflicting layouts keep strict positive-duration intervals.
- Missing timestamps, backwards transitions and arithmetic overflow break the clock evidence. A real missing packet or an accumulated extra tick stays a hole.
- This changes packet-cache coverage and seek admission, not the decoded audio output clock.
- Audio without durations keeps the bounded successor-PTS contract, including repeated TrueHD millisecond timestamps.

### Seeks

- A cached seek restores a retained keyframe cursor, including an earlier keyframe for available preroll, and keeps the producer at its existing source frontier.
- AV1 through dav1d restores to the last keyframe at or before the target instead (`anchorsOnLastKeyframe`). An AV1 keyframe opens on its own, and the earlier one only cost dav1d a whole GOP of decode before the picture came back.
- A cached seek also needs audio for the target, and a keyframe's record does not always lead to it. With audio muxed in long blocks (DASH `SegmentBase` with 10 s audio fragments against 5 s video ones), the audio for a keyframe is stored before that keyframe, and a restore at the keyframe played up to a whole block silent (AE#1093).
- So the read-ahead keeps audio restart points as well: one key-flagged audio packet every 0.25 s, pruned with the history. A hit picks the latest point at least 0.2 s before the target (decoder warm-up) and no more than 5 s before it.
- When that point comes before the video keyframe in the spool, the restore starts there and the consumer drops the video records in between, so the decoder does not run a GOP it would throw away. Otherwise the restore is the keyframe's, as before.
- No usable audio point means a cache miss and a source seek, never a silent hit. libavformat flags every packet of an intra-only audio codec as a key packet, TrueHD only on a major sync, so this only turns away audio that really cannot restart there.
- A cache miss clears coverage and repositions the demuxer. Discarding the spool is the worker's job, not the seek's: removing every retained chunk costs more the longer the session has kept them, and no seek waits on it.
- A cache miss first ends the packet read in flight with `interruptParkedPacketRead()`. That read is for a position the seek replaced, and it holds the demuxer's lock for all of `av_read_frame`. Without the interrupt, a second seek made while the first was still loading waited until the first position's bytes arrived before it could reposition.
- Only a packet read is interrupted. When the lock holder is a reposition or a Matroska Cues load, the seek waits for it: matroska keeps a Cues parse cut short as a partial index for the rest of the session.
- The interrupt ends with the read it was aimed at. The read lifts it as it returns, under the demuxer's lock, so the reposition and the new position's reads run normally. Lifted any earlier, the parked read sleeps on through the wake.
- A queued reposition checks once more, after it takes the demuxer's lock, whether a newer seek replaced it. Otherwise a seek that was already waiting for the lock would use the newer seek's wake to reposition to a stale target.
- Consumer generations and source epochs are separate counters. A cached seek must not discard a producer packet in flight, and a superseded consumer must not steal the first packet of a new source epoch.
- Admission applies equally to packet, EOF, error and delayed end-of-media callbacks.
- At EOF the VOD consumer parks until a new seek or stop.

### What hosts see

This changes engine cache semantics, not host app UI.

- Software `bufferedPosition` and `LiveTelemetry.cachedBytes` describe compressed coverage and residency.
- `bufferedPosition` joins an audio gap shorter than half a frame (AE#1202). The audio coverage keeps a second, published copy of its ranges where each packet may join the range that ends just before it. Matroska millisecond timestamps jump by a tick or two, and the strict coverage splits there. A cached seek still uses the strict coverage, so it never trusts such a gap; only the published position does. Without that walk, a 43 s read-ahead was reported as 10 s and stopped moving at the first jump.
- That needs the codec's sample geometry: AC-3, MPEG audio, AAC and E-AC-3 with a frame size, the WMA layouts, PCM, and since AE#1246 FLAC whose STREAMINFO declares one block size (min equal to max). FLAC 4096 at 48 kHz is 85.33 ms per block, so its millisecond timestamps leave a 1 ms gap every few packets; without the geometry `bufferedPosition` stopped at the first one. A codec without geometry (Opus, Vorbis, DTS, TrueHD, variable-block FLAC) stays strict in both copies.
- `forwardBufferSeconds` stays the native player's loaded-range metric.
- `displayCushionSeconds` still describes the small decoded queue.
- Native HLS `residentRanges` and live DVR are not repurposed.

### Producer thread priority

The producer runs on its own thread rather than a dispatch queue. A queue's QoS is fixed at creation, and this producer's urgency changes inside one long-running loop.

- It starts latency-critical.
- It drops to the efficiency class once the reserve reaches half the forward window.
- It goes back to latency-critical at a quarter of the window, the moment a consumer parks in a read, or whenever the reserve cannot be expressed in seconds at all (the state of both a cold start and a seek landing).
- The two thresholds differ so a source sitting on one threshold does not switch on every packet.

**Why not stay demoted.** A permanently demoted producer is a priority inversion the scheduler cannot see: the consumer waits on an `NSCondition`, and a condition donates no priority to the thread it waits for.

- It costs throughput, not only fairness, even with idle cores. The efficiency class throttles the spool writes the producer makes for every packet, and that needs no CPU contention.
- The adaptive choice keeps almost all of the efficiency-class CPU time a permanently demoted producer would have, at identical total CPU.

The benchmark behind both statements: [measurements.md, Packet cache producer QoS](measurements.md#packet-cache-producer-qos).

Consumer starvation is reported as its own rate-limited line, so a source that cannot keep up is visible directly instead of guessed from a stalled clock.

### Tests

The CI packet-cache step runs the standalone regressions for coverage, VFR successors, the disk FIFO, read-ahead concurrency, host admission and the AVPacket envelope. They use generated numeric data and temporary records, not private video fixtures.
