# Features

What AetherEngine plays and what it does for your app (the host), one section per area. Each section gives the short answer first and the detail after it. The full depth per format is in [formats.md](formats.md), the API for each feature in [api.md](api.md).

- [Containers and streaming formats](#containers-and-streaming-formats)
- [Video](#video)
- [HDR and Dolby Vision](#hdr-and-dolby-vision)
- [Audio](#audio)
- [Dolby Atmos](#dolby-atmos)
- [Height channels from TrueHD and DTS:X](#height-channels-from-truehd-and-dtsx)
- [Subtitles](#subtitles)
- [Live TV and DVR](#live-tv-and-dvr)
- [Inputs: custom readers, SMB, certificates](#inputs-custom-readers-smb-certificates)
- [Seeking, streaming and prewarm](#seeking-streaming-and-prewarm)
- [Picture in Picture](#picture-in-picture)
- [Background audio](#background-audio)
- [Frames, metadata and the audio tap](#frames-metadata-and-the-audio-tap)
- [What the engine does not do](#what-the-engine-does-not-do)

## Containers and streaming formats

| Kind | Supported |
| --- | --- |
| Files | MKV, MP4, WebM, MPEG-TS, AVI, ASF / WMV, OGG, FLV, RealMedia (.rm / .rmvb), 3GP / 3G2 |
| Discs | DVD-Video and Blu-ray (decrypted), as an ISO image or as a `BDMV` / `VIDEO_TS` folder (`DiscDirectoryReader`), with selectable titles and chapters, demuxed through the normal path. See [formats.md › Disc](formats.md#disc-dvd--blu-ray-iso) |
| Encrypted MP4 | MP4 and fragmented MP4 with clear-key CENC encryption, when the host passes the keys (`LoadOptions.decryption`). No DRM. See [formats.md › Encrypted MP4](formats.md#encrypted-mp4-clear-key-cenc) |
| MPEG-DASH | Remote on-demand manifests: static, one Period, `SegmentBase`, unencrypted |
| HLS | Remote HLS through AVPlayer, live HLS through the engine's own ingest (see [Live TV and DVR](#live-tv-and-dvr)) |

**MPEG-DASH.** The engine turns the video and every audio language into one fragmented MP4. Seeks, audio switching and both playback paths then work as they do for any other file. Live manifests and `SegmentTemplate` manifests are refused with a reason.

## Video

The engine sends a format to hardware when the platform can decode it, and to its own software decoder otherwise. The hardware route is called the native path (VideoToolbox decodes, AVPlayer presents); the other one is the software path.

| Path | Codecs |
| --- | --- |
| Hardware (VideoToolbox) | H.264, HEVC, HEVC Main10; AV1 Main profile where the device has AV1 hardware, except Apple TV |
| Software | AV1 (dav1d) without hardware and on every Apple TV, and AV1 High / Professional (4:4:4, 4:2:2, 12-bit) everywhere; VP9 (VideoToolbox hardware when supported, otherwise libavcodec); VP8; VVC (H.266), CPU only; MPEG-4 Part 2; MPEG-2; VC-1; QuickTime RLE; the Flash tail (Sorenson Spark, On2 VP6); RealVideo 1-4; H.263; Theora; anything else the FFmpeg build has a decoder for |

- Software is the default route. Only HEVC, H.264 and hardware-decodable AV1 go native.
- H.264 High 4:2:2 / 4:4:4 / 10 and HEVC Rext go to software where VideoToolbox has no hardware decoder for them (Intel Macs, older chips). On tvOS, H.264 High 4:2:2 / 4:4:4 VOD goes to software, and on iOS High 4:4:4 ([why](formats.md#high-profiles-without-a-hardware-decoder)).
- **Interlaced H.264** goes to software, because AVPlayer does not deinterlace. On VOD (on-demand files, not live) the engine checks the declared field order against decoded frames. Progressive video that is only packed as interlaced therefore keeps hardware decode. While the host reports an AirPlay receiver that shows video, it plays natively instead, so the TV gets the picture (AE#1070).
- **Deinterlacing** runs on the GPU (bwdif_videotoolbox, Metal, field rate by default; yadif_videotoolbox on older FFmpegBuilds), with a CPU bwdif fallback that runs the same algorithm. An opt-in decomb (`deinterlaceDecomb`, AE#1230) weaves the fields of 30p shows and progressive series sent as interlace back into whole pictures.
- **Inverse telecine** for hard-telecined NTSC film (the usual DVD of a film-shot series): a load-time sample finds the 3:2 pulldown, the fields are matched back into 23.976 fps film frames and the display is asked for 23.976 Hz, instead of deinterlacing (#853). See [formats › Inverse telecine](formats.md#inverse-telecine).
- **Upscaling (opt-in):** `LoadOptions.upscalesLowResolutionVideo` scales SDR video below 1080p up to the display. SD runs VideoToolbox super resolution, then Lanczos-3; 720p runs Lanczos-3. It needs OS 26. HDR, Dolby Vision and AirPlay keep their usual route, and the upscaling stage never stops playback. For animation, `upscaleScaler = .lineArt` runs a line-art network instead, which also takes 1080p; `LoadOptions.lineArt` picks one of Anime4K's modes and network sizes, and a size the device cannot keep up with steps down by itself. `LoadOptions.upscalesFullHDVideo` scales SDR 1080p with Lanczos-3, where an Apple TV would scale bilinearly. See [api.md › upscalesLowResolutionVideo](api.md#upscaleslowresolutionvideo) and [upscalesFullHDVideo](api.md#upscalesfullhdvideo).
- **Tone mapping (opt-in):** `LoadOptions.videoProcessing` maps an HDR10 title whose declared peak is above `targetPeakNits` down to that peak (BT.2390), and the frame tells the display the target, so it does not map a second time. It plays the title on the software path and needs OS 26. Dolby Vision, HDR10+, HLG and SDR keep their usual route. See [api.md › videoProcessing](api.md#videoprocessing).
- **3D on visionOS:** an MV-HEVC second view and side-by-side or over-under frame packing (HEVC) play in stereo (`LoadOptions.stereoPresentation`). Other platforms play 2D. See [api.md › stereoPresentation](api.md#stereopresentation).
- **Dolby Vision Profile 20** (Dolby Vision on MV-HEVC, Apple's 3D format) is offered in stereo on visionOS, which is not yet confirmed on a Vision Pro. Every other system plays its base view in 2D as Profile 5, with correct colour.
- **A 3D session the system refuses** at startup falls back to 2D at the same position instead of failing. See [api.md › stereoPresentation](api.md#stereopresentation).
- **The declared 3D layout** is published on every platform (`sourceVideoStereoLayout`), so a host can badge a 3D title or draw its views itself. See [api.md › Stereo layout](api.md#stereo-layout).
- **The declared 180° / 360° projection** is published on every platform (`sourceVideoProjection`), so a host can map the picture onto a sphere. The engine itself maps nothing onto one. See [api.md › Projection](api.md#projection).

## HDR and Dolby Vision

| Format | Support |
| --- | --- |
| HDR10 | Yes |
| HDR10+ | Yes, per-frame ST 2094-40 |
| HLG | Yes, declared or named by an alternative transfer SEI (as broadcast HLG is) |
| HDR Vivid | Played on its HLG / PQ base; CUVA metadata reported by `probe` |
| Dolby Vision | P5, P7, P8.1, P8.4, P20 (MV-HEVC 3D), AV1 P10.x |

**Dolby Vision Profile 7** is the Blu-ray format: an HDR10 base layer plus an enhancement layer. With a FEL (full enhancement layer) the second layer carries real picture detail. Profile 7 plays in one of three ways:

1. **Default:** on the native route as single-layer Profile 8.1. A display without Dolby Vision gets the HDR10 base layer.
2. **With the `DolbyVisionFelCurves` trait:** a FEL source keeps its mapping, and its enhancement layer is folded into the luma (brightness) curve, scene by scene.
3. **With `preferDualLayerDolbyVision`:** both layers are composed on the GPU (Metal), with per-frame Dolby Vision metadata for FEL. Needs the `DualLayerDolbyVision` trait and hardware HEVC decode in VideoToolbox.

Which one to pick, and why the curve fold is the recommended one, is in [Optional components](installation.md#optional-components) and [dolby-vision-fel.md](dolby-vision-fel.md).

On tvOS the engine drives the display switch itself (Match Content: the TV changes into the source's HDR mode and frame rate). A host has to set this up once, see [guide.md › tvOS host setup](guide.md#tvos-host-setup).

## Audio

Stream-copied audio is passed on untouched. Bridged audio is decoded and re-encoded into a format Apple's audio stack plays.

| Handling | Codecs |
| --- | --- |
| Stream-copied, lossless | AAC, AC3, EAC3, FLAC, ALAC |
| Bridged (decoded, then re-encoded: by default surround to EAC3 5.1 and stereo to lossless FLAC; with `audioBridgeMode = .lossless`, FLAC up to 7.1, or 24-bit PCM for a layout FLAC cannot label) | TrueHD, MLP, DTS, DTS-HD MA, MP3, MP2, Opus, Vorbis, LPCM (including Blu-ray and G.711), WMA (Standard, Pro, Lossless, Voice), Nellymoser, ADPCM-SWF, Speex, RealAudio (Cook, ATRAC3, Sipro, Lossless, 14.4 / 28.8), AMR-NB, AMR-WB, DVD LPCM |

- **Surround:** 5.1 and 7.1 with the correct `AudioChannelLayout`.
- **Audio-only:** `LoadOptions.audioOnly` runs a lean pipeline with no video machinery.
- **Audio shaping (opt-in):** `LoadOptions.audioShaping` / `setAudioShaping(_:)` add a channel cap, a dialogue lift, a night mode (compressor plus limiter), a loudness target that lifts quiet sources (-36 to -12 LUFS) and an LFE level for stereo downmixes on 2.1 systems. See [formats.md › Audio shaping](formats.md#audio-shaping).
- **Binaural for headphones (opt-in):** `AudioShaping.binaural` renders 5.1, 7.1 and Atmos heights to plain stereo with a head-related transfer function (HRTF), so surrounds sound beside and behind you on any headphones, Bluetooth included. See [formats.md › Binaural for headphones](formats.md#binaural-for-headphones).
- **Track loudness on audio-only sessions (opt-in):** `LoadOptions.normalizationGainDB` / `setNormalizationGain(_:)` apply a track's ReplayGain or server normalization gain, lifts included, behind a -1 dBFS limiter, on both the AVPlayer and the FFmpeg audio host. See [api.md › Track loudness on audio-only sessions](api.md#track-loudness-on-audio-only-sessions).
- **Gapless albums on audio-only sessions:** `preloadNext(_:)` hands the engine the next track while one plays. At the end the engine moves on by itself, with no `.ended` and no new load, and `didAdvanceToPreloaded` tells the host. The FFmpeg audio host joins the tracks sample-exact on one renderer. The AVPlayer audio host queues the next track on an `AVQueuePlayer` and keeps its Now Playing session. A pair split across the two hosts, or a change of sample rate or channel layout on the FFmpeg host, is loaded at the end instead. See [api.md › Handing over the next audio track](api.md#handing-over-the-next-audio-track) and the [measured joins](formats.md#gapless-joins-between-audio-only-tracks-ae1288).
- **Audio delay:** `setAudioDelay(_:)` corrects lip sync while playing, up to 2 s either way. See [api.md › Audio delay](api.md#audio-delay).
- **Audio description:** `TrackInfo.isVisualImpaired` marks audio-description tracks.
- **AVKit's audio menu (opt-in):** `LoadOptions.nativeAudioTrackMenu` lists every audio track there, and a pick switches the track. See [formats.md › Every audio track in AVKit's audio menu](formats.md#every-audio-track-in-avkits-audio-menu).

## Dolby Atmos

**E-AC-3 + JOC (Dolby Atmos) is stream-copied on every route.** JOC is the Atmos object data inside an E-AC-3 track. It reaches HDMI as MAT 2.0 (the format Atmos receivers expect), AirPods with spatial audio, and Bluetooth as a downmix.

A JOC track whose objects Apple's decoder turns into silence while its 5.1 core is audible plays as that core instead. The engine checks the first frames of every stream-copied JOC track and, only for such a track, serves the init without the JOC flag ([Dolby Atmos](formats.md#dolby-atmos)).

The one exception is the opt-in Profile 7 FEL dual-layer route (`preferDualLayerDolbyVision` with the `DualLayerDolbyVision` trait). It runs on the software host. There an E-AC-3 JOC track plays as its 5.1 / 7.1 bed (the plain speaker channels) without the objects.

Setting `LoadOptions.objectAudioRendering` keeps the objects on that route: compressed JOC goes to the renderer, and TrueHD and DTS:X object audio arrive as a rendered bed (in a build with the object-audio traits).

**Detecting Atmos honestly.** No container reliably says whether a track carries JOC before it is decoded. So an honest `TrackInfo.isAtmos` needs a short, bounded decode. There are two opt-in ways, and neither delays playback start:

- `AetherEngine.probeDetectingAtmos(url:/source:)` answers for a details screen without starting playback.
- `LoadOptions.confirmAtmos` lets the running session confirm its own tracks in the background and republish `audioTracks`.

## Height channels from TrueHD and DTS\:X

TrueHD Atmos and DTS:X can keep their height channels. This is opt-in through `LoadOptions.objectAudioRendering`, in a build with the `TrueHDObjectAudio` or `DTSXObjectAudio` trait ([Optional components](installation.md#optional-components)).

- The engine builds a speaker bed (a fixed set of speaker channels, heights included) from the stream's own lossless 7.1, steered by its objects (TrueHD) or heights (DTS:X).
- Layouts: TrueHD from 5.1.2 up to 9.1.6; DTS:X 7.1.4 and 9.1.6 (its four heights unfolded from the compatible 7.1); a smaller layout renders DTS:X as 7.1.4.
- Output: the bed as lossless 24-bit linear PCM. tvOS wraps it in Dolby MAT for an Atmos receiver, and iOS spatialises it on AirPods.
- With `AudioShaping.binaural` on (and nothing else shaped) the same bed, heights included, leaves as binaural stereo for headphones instead.
- Night mode, a dialogue lift or a loudness target run on the bed itself, heights included, as long as no channel cap is set. E-AC-3 JOC gets the same: the system decoder renders its bed and the bed is shaped.
- Over AirPlay it goes as Apple Positional Audio (APAC, a lossy encode). That holds on the loopback route (the engine's local server feeding AVPlayer) and on the software host alike. Needs OS 26.

Details: [formats.md › TrueHD Atmos with heights](formats.md#truehd-atmos-with-heights) and [formats.md › DTS:X with heights](formats.md#dtsx-with-heights).

## Subtitles

| Kind | How it arrives |
| --- | --- |
| Text: SRT, ASS, SSA, VTT, mov_text | Inline text cues |
| Bitmap: PGS, DVB, DVD, plus local VobSub `.idx` + `.sub` sidecars | `CGImage` cues |
| CEA-608 closed captions (field 1) | Text cues. From an `eia_608` / `c608` demuxable track, or extracted from A53 `cc_data` in the video bitstream: H.264 / HEVC SEI on the native path, decoded-frame side data (such as MPEG-2) on the software path. The caption track appears lazily on the first real caption data. |
| CEA-708 closed captions | Text cues, from A53 `cc_data` in the video bitstream, on both paths. `LoadOptions.embeddedClosedCaptionPreference` picks between 708 and 608; by default 708 feeds the caption track and 608 is the fallback. See [formats.md](formats.md#in-band-cea-708-closed-captions). |
| DVB teletext | Decoded to text cues with the broadcaster's colours (libzvbi). Pick the caption page with `LoadOptions.teletextPage` at load, or `setTeletextPage(_:)` while the channel plays. |
| External files | First-class tracks: registered, listed and selected like embedded streams |
| A live channel's HLS `SUBTITLES` renditions | Listed as tracks, fetched only once one is selected |

More:

- **Embedded text cues** come from the data the engine already reads for playback, so enabling a track is instant and costs no extra bandwidth.
- **Raw ASS** markup and fonts are available opt-in, for hosts that render ASS themselves.
- **Native WebVTT renditions** (opt-in, `LoadOptions.prepareNativeSubtitles`): the engine hands AVPlayer one language-tagged rendition per text track, including external files declared at load. Subtitles then survive PiP, AirPlay and an external display.
- **Two tracks at once:** `selectSecondarySubtitleTrack(index:)` adds an independent second track (embedded or external) for bilingual viewing. Its cues arrive in `secondarySubtitleCues`. See [guide.md › A second subtitle track](guide.md#a-second-subtitle-track-at-the-same-time).
- **Subtitle offset reach:** `maximumSubtitleDelaySeconds` / `maximumSubtitleAdvanceSeconds` (or `maximumSubtitleOffsetSeconds` for both) keep enough bitmap history and lead for the offset range a host offers.
- **Bitmap cues as text** (opt-in, `LoadOptions.recognizesBitmapSubtitleText`): each PGS / DVB / DVD cue comes back with the text Vision read in it, line by line with confidence and position, so a host can draw picture subtitles in its own caption style.
- **Bitmap tracks in PiP / AirPlay.** Bitmap tracks (PGS, DVB, DVD, embedded and external .sup) join as OCR-fed renditions. OCR here is on-device Vision text recognition: it runs while the track is selected and fills a language-tagged text rendition. This is lossy by design; fullscreen keeps the pixel-accurate overlay.

The host draws the overlay itself. See [formats.md › Subtitles](formats.md#subtitles).

## Live TV and DVR

- Unbounded live, with optional timeshift (DVR).
- Direct HLS ingest (the engine reads the live stream itself), with AES-128 clear-key encryption and SSAI ad-pod handling (ad breaks the server splices into the stream).
- Recording a channel over the connection the session already holds.

How to use all of this: [guide.md › Live TV and DVR](guide.md#live-tv-and-dvr). Format detail: [formats.md › Live ingest](formats.md#live-ingest-aes-128-ssai).

## Inputs: custom readers, SMB, certificates

- **Custom input:** play any byte source through the `IOReader` protocol (`load(source:)`). See [guide.md › Custom input](guide.md#custom-input).
- **SMB:** SMB shares (SMB 2.0.2 and 2.1) through the optional `AetherEngineSMB` product (NTLMv2, guest or anonymous, read-only). See [guide.md › SMB shares](guide.md#smb-shares).
- **Certificate trust:** a media server behind a self-signed or private-CA certificate plays once the host vouches for it.
  - `EngineTLS.serverTrustEvaluator` is asked per challenge, about the origin that challenge came from. A LAN address with a private certificate and a WAN address with a real one are decided separately.
  - It covers every session the engine owns, and the native remote-HLS route too. AVPlayer asks no delegate of its own there, so the engine puts a loopback relay in front of the origin, where the handshake can be checked.
  - The relay is mounted only for an origin the system actually refuses, and media is relayed as it arrives rather than read whole.
- **Network service type:** `EngineNetwork.networkServiceType = .avStreaming` marks the engine's media traffic as streaming and leaves the host's own sessions alone. It is a hint to the network layers and off by default. See [api.md › Network service type](api.md#network-service-type).
- **Proxy configurations:** a host that routes a source through a SOCKS5 or HTTP CONNECT endpoint (a tunnel inside the app, say) hands the engine the same list it sets on its own sessions.
  - `EngineNetwork.proxyConfigurations` is put on every session the engine builds. `matchDomains` scopes it to one source; a change applies from the next load.
  - AVPlayer takes no proxy configuration, so while the list holds anything, native remote HLS goes through the loopback relay (a playlist can lead to a covered host) and never falls back to the origin URL. See [api.md › Proxy configurations](api.md#proxy-configurations).

## Seeking, streaming and prewarm

**Seeking.** A seek back into content already watched is served from the cache, with no restart. The cache is budgeted in bytes (2 GiB cap). Short forward scrubs use the cached window too. Only a target the engine has never produced restarts the producer (the reader that feeds playback). `seek(to:exact: true)` lands exactly on its target, for a chapter mark or the end of an intro.

**Streaming.**

- One long-lived forward-streaming connection, reconnected when it drops. It rides out CDN stutter.
- A reconnect that brings back only a few bytes is not counted as progress. A live source that answers every request with a short notice ("Channel starting.") gets five requests over about 15 s, then the open fails, instead of being asked again hundreds of times a second.
- A live connection that the source closes after real data (more than 64 KB) is replaced at once and costs no retry, also when the reader is still working through what that connection delivered.
- A live connection that breaks after real data (a transport error, or the reader's own watchdog) is also replaced at once, but logged and stamped as an unplanned reconnect. That stamp is how a Jellyfin transcode respawn is recognised.
- Optional open-time probe budget (`LoadOptions.probesize` / `maxAnalyzeDuration`): how much the engine reads to analyse a file before playing. A smaller budget cuts first-frame latency on sparse remote remuxes.
- Configurable forward buffer (`LoadOptions.forwardBufferSegments`): from the 40 s default up to an opt-in whole-source pre-buffer. That pre-buffer is bounded in bytes by the session's disk budget, not in segments.

**Prewarm.** `AetherEngine.prewarm(url:httpHeaders:byteBudget:startPosition:vodSegmentDuration:)` fetches a source's opening bytes before anything asks to play it, for a host whose UI knows what comes next. With a `startPosition` it also fetches the place a resumed film begins at.

- The next `load()` of that URL reads its parse bytes from RAM, gets the size with the bytes instead of probing for it, and opens its data connection where the warm bytes end instead of at byte zero. Nothing waits on a first byte.
- Static and off the main actor: no engine instance, no audio session, no layer.
- It never queues for the origin. The bytes live only in memory until they are adopted and are dropped under memory pressure. The HTTP headers are part of the cache key.

**Resume after a stop.** With `LoadOptions.retainsSessionCacheAfterStop` a stopped session's segments stay on disk, and the next load of the same source plays them from there instead of fetching them again. One kept session per process, deleted by any other load. See [api.md › Keeping the segment cache across a stop](api.md#keeping-the-segment-cache-across-a-stop).

## Picture in Picture

PiP works on both playback paths. The engine keeps the pipeline alive and gets subtitles into the window.

- **One window across items:** `PictureInPictureSession` owns the controller and gives the open window the next picture, whichever path the next item takes, and also when it plays on another engine.

A host can also build the controller itself:

- **Native path:** an `AVPictureInPictureController` around `currentAVPlayer` or the engine's `nativePlayerLayer`. When one native load follows another, the engine swaps the `AVPlayerItem` in place, so the window survives the move to the next episode. Subtitles reach the window as native renditions, bitmap tracks through OCR.
- **Software path:** `softwarePiPSource` builds a sample-buffer controller (`makePictureInPictureController()`, with a `SoftwarePiPPlaybackDelegate`). While PiP is active the engine draws the subtitle cues (text and PGS / DVB bitmaps) into the frames. A load ends PiP for that controller. A host that builds its own can keep the window open for the next episode ([api.md](api.md#picture-in-picture-on-the-software-path)).
- **Platforms:** iOS and macOS. tvOS AVKit does not show sample-buffer content (Apple FB9751461, checked through tvOS 26), so on tvOS only the native path has PiP. On macOS the system draws an opaque bar over the top of the window (Apple FB22411168).

How to wire it: [guide.md › Picture in Picture](guide.md#picture-in-picture). Layer geometry, lifecycle and the macOS window: [api.md › Picture in Picture on the software path](api.md#picture-in-picture-on-the-software-path).

## Background audio

- **iOS:** audio keeps playing when the app goes to the background. The native AVPlayer stays alive; the software path drops video and keeps decoding audio (`backgroundPlaybackEnabled` / `pictureInPictureActive`).
- **What the app has to provide:** the `audio` entry in `UIBackgroundModes` and a playback audio session. The engine only asks AVFoundation to keep going (the native player's `audiovisualBackgroundPlaybackPolicy` is `.continuesIfPossible` while `backgroundPlaybackEnabled` is on, `.automatic` when it is off). Without the background mode, iOS still suspends the app and the audio stops.
- A paused session survives quick app switches for a grace window (`backgroundTeardownGraceSeconds`, default 15 s) before the wedge-safe teardown runs.
- **tvOS:** tears down immediately (wedge-safe), unless a PiP window is active. PiP keeps the pipeline and the loopback server alive, and on the software path it keeps decoding video too, because the window needs frames.
- A host waits for the published `isSessionReady` before any corrective action.
- **Now Playing (opt-in):** the engine can own the system Now Playing card and the remote commands on every platform and route (`ownsAudioNowPlaying`, `ownsVideoNowPlayingSession` with `ownsVideoNowPlayingCommands`, `ownsSoftwareNowPlaying`). `setNowPlayingInfo(_:)` sets the title and artwork, `setNowPlayingTrackCommands(next:previous:)` adds playlist buttons. See [guide.md › Now Playing](guide.md#now-playing).

## Frames, metadata and the audio tap

- **Frames:** the off-playback `FrameExtractor` has `thumbnail` (keyframe, cheap), `preview` (frame-accurate, scaled) and `snapshot` (frame-accurate, full size). A preview a little ahead of the last one keeps decoding from there, so a slow scrub through a long GOP stays fast.
- **Screenshots:** `captureDisplayedFrame()` returns the frame on screen at source resolution, as an sRGB `CGImage` and as the decoded `CVPixelBuffer`, which keeps HDR (Dolby Vision as HDR10 or HLG). `.imageOnly` skips the buffer. Pause first for the exact frame. See [API › The frame on screen](api.md#the-frame-on-screen).
- **Video frame tap:** opt-in `installVideoFrameTap()` delivers small sRGB pictures at up to 60 fps while the title plays, on the native and the software path, for ambient light such as Philips Hue. Native Dolby Vision titles deliver none. See [API › The video frame tap](api.md#the-video-frame-tap).
- **Bars painted into the picture:** `PictureAreaScanner` finds where the picture sits inside a letterboxed or pillarboxed frame, and `setFillPictureArea(_:scaling:animated:)` zooms it to cover the view, or with `.fit` as far as it goes without cutting any of it off. With a Lanczos upscaler running, only the part on screen is scaled, in one Lanczos-3 pass. Line art and the SD ML pass keep the whole frame. See [api.md › Filling past bars in the picture](api.md#filling-past-bars-in-the-picture).
- **Bars handed to AVKit:** with `LoadOptions.declaredPictureArea` the native route writes the picture area into the init segment as a clean aperture, on SDR. AVPlayer then presents the film at its real size, and AVKit's own zoom, the tvOS double-tap and `.resizeAspectFill` work on it. See [api.md › Declaring the picture area to AVKit](api.md#declaring-the-picture-area-to-avkit).
- **Bars measured during the load:** with `LoadOptions.declaresDetectedPictureArea` the engine samples keyframes before the first init and declares the area only when they clearly agree, within a time budget. See [api.md › Measuring the area during the load](api.md#measuring-the-area-during-the-load).
- **Probing without playing:** `AetherEngine.probe(url:)` / `probe(source:)` read tracks, HDR and Dolby Vision format, container and disc titles without starting a session, with optional byte and time limits and cancellation. Opt-in passes settle Atmos, HDR10+ and the Dolby Vision enhancement layer. See [api.md › Probing without playing](api.md#probing-without-playing).
- **Scan type:** `sourceVideoScan` tells a host 1080i from 1080p. See [api.md › Scan type](api.md#scan-type).
- **Metadata:** `MediaMetadata` (title, artist, album, cover) is parsed on load. A container's album artist fills `artist` when there is no artist.
- **Audio tap:** opt-in `installAudioTap()` delivers decoded playback audio as mono Float32 48 kHz PCM, off the render path. Each buffer carries its source-PTS timestamp (its position in the media). Use it for live transcription or ShazamKit.
  - It works on the loopback, remote-HLS (VOD and live) and software paths.
  - The stream belongs to its session. A session-preserving reload (audio, subtitle or disc-title switch, `reloadAtCurrentPosition`) finishes it, and the host installs it again when the stream ends.

## What the engine does not do

These are deliberate:

- **No built-in UI.** No controls, transport bar or HUD.
- **No analytics or session reporting.** A 1 Hz `engine.diagnostics.liveTelemetry` surface exists for host UIs that show runtime stats locally. Nothing leaves the device.
- **No playlist or queue.** Call `load(url:)` for the next item.
- **No subtitle overlay.** The engine emits `SubtitleCue` (text or `CGImage`); your UI draws it.
- **No custom renderer.** The picture goes through Apple's display stack (AVPlayerLayer or AVSampleBufferDisplayLayer). Metal runs only in opt-in stages (upscaling, tone mapping, the FEL composer) and in GPU deinterlacing.
- **No DRM.** FairPlay, Widevine and PlayReady are out. Clear-key CENC MP4 plays when the host has the keys.
- **No third-party networking.** `URLSession` moves the bytes, so TLS, HTTP/3, proxies and MDM rules work for free.
