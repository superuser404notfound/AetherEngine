# Formats, codecs, and playback detail

This page answers "does my file play, and how". The tables under [At a glance](#at-a-glance) give the quick answer. The sections after them explain the conditions, edge cases and evidence. [features.md](features.md) has the feature overview.

Every file takes one of three routes: the native AVPlayer path, the engine's own software decoder, or (for audio) the audio bridge.

## At a glance

The routes:

- **Native.** AVPlayer and VideoToolbox (Apple's hardware decoder) play a local HLS stream the engine serves on the device (the loopback, fMP4 segments). The default.
- **Software.** `SoftwarePlaybackHost`: the engine decodes the video itself (libavcodec, dav1d, or VideoToolbox where it can) and draws it through `AVSampleBufferDisplayLayer`. See [Software decode](#software-decode).
- **Stream copy.** An audio track goes into the fMP4 untouched, with no re-encode.
- **Bridge.** `AudioBridge` decodes an audio track the fMP4 cannot carry and re-encodes it (E-AC-3 or FLAC). See [Audio bridge modes](#audio-bridge-modes).

The audio columns describe the native path. The software host decodes every track to PCM itself, apart from its object-audio routes ([Atmos on the receiver](#atmos-on-the-receiver-tvos)).

### Containers and sources

| Container or source | Plays? | Notes |
| --- | --- | --- |
| MKV, WebM | Yes | |
| MP4, MOV, 3GP / 3G2 | Yes | Broken timestamp tables are repaired ([Files with broken timestamps or bitstreams](#files-with-broken-timestamps-or-bitstreams)) |
| MP4 and fragmented MP4 with CENC encryption | With the keys | Clear keys only, no DRM ([Encrypted MP4](#encrypted-mp4-clear-key-cenc)) |
| MPEG-TS, M2TS | Yes | |
| MPEG-PS (DVD VOB) | Yes | |
| AVI, OGG / OGV, FLV | Yes | |
| ASF / WMV | Yes | FFmpegBuild 3.1.0 and later |
| RealMedia (.rm / .rmvb) | Yes | FFmpegBuild 3.8.0 and later |
| Audio files: WAV, MP3, FLAC, AAC (ADTS, LATM), AC-3, E-AC-3, DTS, TrueHD | Yes | AVPlayer or the FFmpeg audio host ([Audio-only files](#audio)) |
| Raw H.264, HEVC, MPEG-2, MPEG-4 Part 2 elementary streams | Demuxer in the build | |
| Remote HLS | Yes | AVPlayer plays it from the origin; a few shapes move to the engine's ingest ([Remote HLS](#remote-hls)) |
| Live HLS through the ingest | Yes | MPEG-TS and fMP4 (`EXT-X-MAP`) segments, AES-128 clear key, demuxed audio. SAMPLE-AES is refused ([Live ingest](#live-ingest-aes-128-ssai)) |
| Raw live MPEG-TS over HTTP | Yes | [Raw live MPEG-TS](#raw-live-mpeg-ts-and-the-live-join) |
| MPEG-DASH | On-demand only | Static, one Period, `SegmentBase`, unencrypted ([MPEG-DASH](#mpeg-dash-on-demand)) |
| DVD and Blu-ray ISO images and folders | Decrypted only | No menus, BD-J or multi-angle ([Disc](#disc-dvd--blu-ray-iso)) |
| SMB shares | Yes | With the `AetherEngineSMB` product, SMB 2.0.2 and 2.1 ([Network sources](#network-sources-smb)) |
| Custom byte source (`IOReader`) | Yes | [Custom byte sources](#custom-byte-sources-ioreader) |
| `udp://`, `rtp://`, `rtsp://` (IPTV multicast) | Host-fed only | The engine opens no sockets in FFmpeg. Feed MPEG-TS through an `IOReader`; RTSP is out of scope ([udp, rtp and rtsp](#udp-rtp-and-rtsp-host-fed-only)) |

### Video codecs

| Codec | Plays? | Route | Notes |
| --- | --- | --- | --- |
| H.264, progressive | Yes | Native | Software where VideoToolbox lacks the profile (High 4:2:2 / 4:4:4 / High 10), High 4:2:2 / 4:4:4 on tvOS VOD, High 4:4:4 on iOS VOD ([why](#high-profiles-without-a-hardware-decoder)), and open-GOP VOD on the Apple TV 4K (1st generation) ([why](#open-gop-h264-on-the-apple-tv-4k-1st-generation)) |
| H.264, interlaced | Yes | Software, deinterlaced | On VOD the field order is checked first; progressive content goes back to native ([Interlaced H.264](#interlaced-h264)) |
| H.264 MVC (3D Blu-ray, both views in one track) | Base view, 2D | Software | [3D Blu-ray MVC](#3d-blu-ray-mvc) |
| HEVC Main / Main 10 | Yes | Native | HEVC Rext (4:2:2 / 4:4:4 / 12-bit) goes software where VideoToolbox has no decoder for it, and 8-bit under PQ on tvOS VOD ([why](#high-profiles-without-a-hardware-decoder)) |
| MV-HEVC | Yes | Native | Base layer, or stereo on visionOS ([3D Blu-ray MVC](#3d-blu-ray-mvc)) |
| AV1 Main | Yes | Native on iPhone, iPad, Mac and Vision Pro chips with hardware AV1 (A17 Pro, M3 and later), software elsewhere, every Apple TV included | [AV1](#av1) |
| AV1 High / Professional | Yes | Software | Apple's AV1 hardware decodes Main only |
| VP9 | Yes | Software | VideoToolbox for profiles 0 and 2 (4:2:0), libavcodec otherwise ([VP9 and VP8](#vp9-and-vp8)) |
| VP8, MPEG-2, MPEG-4 Part 2 (XviD / DivX), VC-1 | Yes | Software | |
| VVC (H.266) | Yes | Software | CPU only: Apple has no VVC decoder. 1080p24 needs about four busy threads on a 2019 Intel laptop, 4K has not been tried |
| WMV1 / 2 / 3, MS-MPEG4 v1 / 2 / 3 | Yes | Software | FFmpegBuild 2.4.3 and later |
| FLV1 (Sorenson Spark), VP6 | Yes | Software | FFmpegBuild 3.2.0 and later |
| RealVideo 1 to 4, H.263, Theora | Yes | Software | FFmpegBuild 3.8.0 and later |
| QuickTime RLE | Yes | Software | |
| ProRes, MJPEG, Cinepak, rawvideo, MPEG-1 video, Flash Screen Video | No | | No decoder in the build; the load fails ([Every other video codec](#every-other-video-codec)) |
| Any other video codec | If the build has a decoder | Software | |

### HDR and Dolby Vision

| Format | Plays? | Route | Notes |
| --- | --- | --- | --- |
| HDR10, HLG | Yes | Native or software | An HDR master is served only to a panel ready for HDR ([When an HDR master is served](#when-an-hdr-master-is-served)) |
| Broadcast HLG named only in the SEI | Yes, as HLG | Native or software | AE#839 |
| HDR10+ | Yes | Native or software | Dynamic metadata kept on both routes ([HDR10+](#hdr10-dynamic-metadata)) |
| HDR Vivid | Base layer | Native or software | The dynamic metadata is not applied by any Apple platform |
| Dolby Vision 5 | Yes | Native or software | `dvh1` on every display. The software path needs HEVC hardware decode ([HEVC Dolby Vision on the software host](#hevc-dolby-vision-on-the-software-host)) |
| Dolby Vision 8.1 / 8.4 | Yes | Native or software | Base layer plus Dolby Vision signalling; the software host keeps the Dolby Vision |
| Dolby Vision 7 (UHD Blu-ray) | Yes | Native or software, converted to 8.1 | Curve fold and dual-layer composition are opt-in ([Profile 7](#profile-7)) |
| Dolby Vision 8.2, AV1 10.2, H.264 9 | Base layer only | Native | No Apple decoder for these |
| Other HEVC Dolby Vision profiles with a compatible base layer | Base layer only | Native | The record has to say so: compatibility 1, 2 or 4 |
| AV1 Dolby Vision 10.0 | Yes | Native or software | On an Apple TV on the software host ([AV1 Dolby Vision](#av1-dolby-vision)) |
| AV1 Dolby Vision 10.1 / 10.4 | Yes | Native or software | Both keep their Dolby Vision on the software host too ([AV1 Dolby Vision](#av1-dolby-vision)) |

### Audio codecs

| Codec | Plays? | Route (native path) | Notes |
| --- | --- | --- | --- |
| AAC-LC, HE-AAC / HE-AACv2 | Yes | Stream copy | LATM / LOAS, HE-AAC without an AudioSpecificConfig (live ADTS), and a layout in a PCE bridge |
| AC-3, E-AC-3, E-AC-3 JOC (Atmos) | Yes | Stream copy | JOC reaches HDMI as Dolby MAT 2.0 ([Dolby Atmos](#dolby-atmos)); E-AC-3 with fewer than six blocks per syncframe bridges |
| FLAC, ALAC | Yes | Stream copy | FLAC with `min_blocksize` below 192 bridges; FLAC in a layout FLAC cannot label in fMP4 (7.1(wide) and others) goes out as PCM |
| TrueHD, MLP, DTS, DTS-HD MA | Yes | Bridge | Atmos objects and DTS:X heights only with `objectAudioRendering` and its trait ([TrueHD Atmos](#truehd-atmos-with-heights), [DTS:X](#dtsx-with-heights)) |
| MP3, MP2, MPEG-1 Layer I, Opus, Vorbis | Yes | Bridge | |
| PCM: signed 8, 16, 24 and 32-bit integer and 32 / 64-bit float (either byte order), unsigned 8-bit, G.711, Blu-ray and DVD LPCM | Yes | Bridge | |
| WMA family, Nellymoser, ADPCM-SWF, Speex, RealAudio, AMR-NB / AMR-WB | Yes | Bridge | |
| AC-4, MPEG-H 3D Audio | No | | Track is listed, plays silent ([Audio a build has no decoder for](#audio-a-build-has-no-decoder-for)) |
| A codec FFmpeg cannot identify (`none`) | No | | Track is not listed ([Audio the demuxer cannot name](#audio-the-demuxer-cannot-name)) |

### Subtitle formats

| Format | Plays? | How | Notes |
| --- | --- | --- | --- |
| SubRip, ASS / SSA, WebVTT, mov_text (embedded or sidecar) | Yes | Host overlay (`subtitleCues`) | Native WebVTT renditions for PiP / AirPlay are opt-in. Raw ASS markup with `preserveASSMarkup` ([Authored ASS styling](#authored-ass-styling)) |
| PGS (embedded or `.sup`), DVB, DVD | Yes | Host overlay, as images | OCR-fed renditions for PiP / AirPlay ([Bitmap subtitles through OCR](#bitmap-subtitles-through-ocr)) |
| VobSub sidecar (`.idx` + `.sub`) | Local files only | Host overlay | [External subtitle files](#external-subtitle-files-as-first-class-tracks) |
| DVB teletext | Yes | Host overlay | [DVB teletext](#dvb-teletext) |
| CEA-608 (caption track, or A/53 in the video) | Yes, CC1 | Host overlay (`subtitleCues`) | A caption track also gets a native WebVTT rendition for PiP / AirPlay, opt-in. Field 2 is not decoded ([CEA-608](#in-band-cea-608-closed-captions)) |
| CEA-708 (A/53 in the video) | Yes, every service that carries text | Host overlay only | Text only: colours, fonts and positions are not applied ([CEA-708](#in-band-cea-708-closed-captions)) |
| Live HLS WebVTT renditions | Yes | Host overlay | [Live HLS subtitle renditions](#live-hls-subtitle-renditions-host-overlay) |

Native renditions need a master playlist, so they are not served for HDR on an SDR panel, on the software path or for live sources ([Routing scope](#routing-scope)).

## Contents

- [Containers and codecs](#containers-and-codecs): demux formats, remote HLS, DASH, hardware and software decode, files with broken timestamps
- [HDR routing](#hdr-routing): HDR10, HDR10+, HLG, Dolby Vision, HDR Vivid
- [Audio](#audio): stream copy, the audio bridge, shaping, Atmos, TrueHD Atmos and DTS:X with heights
- [Subtitles](#subtitles): embedded, external, native renditions for PiP / AirPlay, live renditions, ASS styling
- [Frame extraction](#frame-extraction)
- [Disc (DVD / Blu-ray ISO)](#disc-dvd--blu-ray-iso)
- [Custom byte sources (`IOReader`)](#custom-byte-sources-ioreader)
- [udp, rtp and rtsp (host-fed only)](#udp-rtp-and-rtsp-host-fed-only)
- [Network sources (SMB)](#network-sources-smb)
- [Live ingest, AES-128, SSAI](#live-ingest-aes-128-ssai)
- [Known limitations](#known-limitations)

## Containers and codecs

**Containers (demux side):** MKV, MP4 (and 3GP / 3G2), WebM, MPEG-TS, MPEG-PS (DVD VOB), AVI, ASF / WMV, OGG, FLV, RealMedia (.rm / .rmvb).

The build also carries demuxers for audio files (WAV, MP3, FLAC, AAC in ADTS, LATM, AC-3, E-AC-3, DTS, TrueHD), raw H.264, HEVC, MPEG-2 and MPEG-4 Part 2 elementary streams, and subtitle files (SRT, ASS / SSA, WebVTT, PGS `.sup`, VobSub).

That list is the supported set, not the compiled set. Two demuxers need a note:

- **HLS.** The FFmpeg build carries the HLS demuxer, but HLS through it is not a supported source shape. The build ships no network protocols, only `file`, `pipe` and `data`, because the engine fetches bytes itself (its own `AVIOReader` over `URLSession`). So libavformat cannot fetch what a manifest points at. Remote HLS is handled one level up instead: by AVPlayer on the bypass (AVPlayer plays the origin directly, see the next section), or by the live ingest.
- **DASH.** The DASH demuxer is not in the build at all (it needs libxml2, which the build does not link). Remote DASH has its own path, described next.

### Remote HLS

A remote HLS playlist plays on AVPlayer straight from the origin by default (the bypass). The engine moves it elsewhere only where AVPlayer cannot show it:

- **Finite playlist of HEVC in MPEG-TS (AE#268).** AVFoundation builds no video track for HEVC in MPEG-TS. When the playlist and the first segment's PMT (its stream table) prove that shape, the load goes through the seekable MPEG-TS ingest instead. The ingest remuxes to fMP4 for the engine's own loopback. fMP4, live, encrypted, demuxed-audio and other H.264 playlists stay on the bypass.
- **Finite MPEG-TS playlist whose only audio is DTS or TrueHD.** AVPlayer shows the picture of such a stream and plays no sound. The same check finds it in the PMT, and the same ingest plays it, so the audio is handled as in a file. These stay on the bypass: a stream that also carries AAC, AC-3, E-AC-3, MPEG audio or a private stream, a playlist with an `EXT-X-DISCONTINUITY`, a master with several variants or subtitle renditions, DTS-HD Master Audio under its Blu-ray type 0x86, and a load with `nativeRemoteHLS`.
- **Any other finite MPEG-TS playlist, when the host asks for it.** `LoadOptions.prefersHLSIngest` sends it through the ingest too, see [api.md](api.md#remote-hls-through-the-engine).
- **Live master that advertises HEVC, Dolby Vision or AV1 but delivers MPEG-TS (#168).** The session reaches `readyToPlay` with no video track, so a watchdog moves it onto the live ingest. `LoadOptions.nativeRemoteHLSIngestFallback` turns this off.
- **Finite MPEG-TS playlist in software (AE#990).** With `preferredDecodePath = .software`, any finite MPEG-TS playlist plays on the software host from the same seekable ingest, including the start position and seeks. A finite playlist whose media AVPlayer refuses takes that rebuild too (the AE#561 escalation). Other finite playlists mount AVPlayer once more and surface its failure.
- **A recording that is still being written (AE#1249).** An MPEG-TS playlist with `#EXT-X-PLAYLIST-TYPE:EVENT` and no `EXT-X-ENDLIST` yet takes the same software route, by either door. The ingest re-reads the playlist every target duration, `duration` grows with it, a seek reaches anything already recorded, and at the newest segment the session waits for the next one. `EXT-X-ENDLIST` ends it like a finished file. Load it with `isLive: false`. A playlist without the EVENT tag is never taken as a recording, since a live window looks the same on its first read. If the playlist drops or changes a segment, or stays unreachable for five reads, the session plays what was listed and ends there.

**How the HEVC-in-MPEG-TS check runs** (#168). The engine reads the playlist and the head of one segment while AVPlayer starts, so the reroute does not wait for a grace window to run out. A media playlist URL with no master is covered too (#293). Only a codec that the HLS Authoring Spec allows in fMP4 alone triggers that read, so an H.264 channel spends no extra request on it.

**Encrypted segments in that check** (AE#1089). An AES-128 clear-key segment hides its PMT, so the engine first fetches the 16-byte key, then decrypts only the head of the segment and reads the PMT from that. This costs one small extra request. A wrong key gives bytes without TS sync, and that never triggers a reroute. SAMPLE-AES segments and encrypted sub-range segments (`EXT-X-BYTERANGE`) are not read, so this check leaves them alone.

**Refused by the origin** (#363). HTTP 401 and 403 reach the item as `NSURLError` -1013 / -1102. The engine then hands the session to the ingest instead of failing the load. The ingest fetches differently from AVPlayer:

- it sends the configured headers on every request,
- it runs at most four fetches at once,
- it sends no AVFoundation user agent.

So an origin that turned AVPlayer away with a user-agent filter or a per-token connection limit may still serve the ingest. The engine does not remember this refusal for the next load (unlike the carriage verdict), because a token expires and a connection limit frees up.

`LoadOptions.nativeRemoteHLSIngestFallback = false` turns off both recoveries (the live HEVC-in-MPEG-TS reroute and the refusal hand-off).

**A session that never becomes playable** (#334). Some origins answer every request while AVFoundation builds no track from what they serve. AVPlayer then neither fails nor becomes ready. So the engine ends a bypass session after 45 s with no readiness, no failure and no reroute, and publishes `.noPlayableTrackWithinBudget`. Anything that happens before that (readiness, a failure, a reroute) stops the clock.

**Lengthening that wait** (AE#1123). A server transcode can take most of a minute to produce its first segment: a Jellyfin 4K HDR conversion took 45 s during a library scan. A host that wants to give it longer, for example under its own start watchdog and its own message, sets `LoadOptions.nativeRemoteHLSReadinessBudgetSeconds` (85 s, say) for that load and leaves it nil for direct streams. Values under 45 s are raised to 45 s, because the carriage check above needs that long to reroute. Values over an hour are capped at an hour.

**Live `m3u8` on the loopback path** (#363). The raw live path reads bytes, not playlists. So for an `.m3u8` the engine builds the live ingest reader itself, and sends `LoadOptions.httpHeaders` with the playlist, every segment and every AES key. A tokenized IPTV origin checks exactly that on each request. Credential headers go only to the playlist's own origin: a segment or key on another host, or on http:// behind an https:// playlist, gets the other headers but not the token. A custom `IOReader` that hands a playlist to the raw live path gets the typed `hlsPlaylistOnRawLivePath` error, because it has no playlist URL to ingest from.

**Non-live `m3u8` on the loopback path** (#154). The bundled FFmpeg has no network support, so it can never demux the playlist locally, and remote HLS is AVPlayer's job anyway. On the bypass, the engine lists the stream's external WebVTT renditions (the legible `AVMediaSelectionGroup`) as `subtitleTracks`. `selectSubtitleTrack(index:)` and `clearSubtitle()` drive AVPlayer's media selection, and AVPlayer draws the cues.

**Which tracks a bypass session reports.** They are read from the player item at `readyToPlay` and 2.5 s after the first `.playing`. AVPlayer can list them outside those moments, or only some of them at first. So while the video format or the audio tracks are still unknown, they are read again whenever the item's list changes.

**Mis-typed playlists on the reroute** (#154). The reroute is decided by the body (`#EXTM3U`), not by the URL, so the engine tells AVFoundation what it found: the asset declares `application/vnd.apple.mpegurl` (`AVURLAssetOverrideMIMETypeKey`). A playlist behind a URL without `.m3u8` that the origin serves as `video/mp4` or `application/octet-stream` plays instead of failing with AVFoundation -11829 / -11828. A host that sets `nativeRemoteHLS` itself gets no declaration; AVFoundation types that URL as it always has.

[architecture › Effective video route](architecture.md#effective-video-route-videoroute) lists these transitions as `videoRoute` reports them.

### MPEG-DASH (on-demand)

A remote MPD plays when it has the on-demand shape (AE#859):

- `type="static"`, one Period.
- Every selected representation is a single file addressed by `SegmentBase` (an `indexRange` pointing at a `sidx`, plus an `Initialization` range).
- Unencrypted.

The URL needs no extension. An `.mpd` path opens as DASH directly. Any other URL is recognized by its body: an MPD root after an optional BOM, XML declaration and comments, the same way an HLS playlist is recognized by `#EXTM3U`. Every request, the manifest included, carries `LoadOptions.httpHeaders`.

**A manifest the host builds** (AE#1181). Some APIs serve no MPD, only JSON that names one video and one audio file with their `SegmentBase` ranges. The host writes the MPD itself to a local file with the `.mpd` extension and loads that `file://` URL. Everything after the manifest read is the path below.

- Give the MPD element an absolute http(s) `BaseURL`. Relative representation URLs resolve against it. A representation that resolves to anything but http(s) (a relative `BaseURL` with no absolute one above it resolves to a file) fails the open with that reason.
- The MPD-level `BaseURL` stands in for the manifest's origin. Credential headers go only to that origin (see the next list). Without an absolute http(s) `BaseURL` at that level, no request carries credentials, and a `[DASH]` log line says so when the load had any. The other headers, `Referer` and `User-Agent` among them, go to every representation host.
- The file is read under the same byte bound as a fetched manifest. A file that cannot be read fails the open as unreadable. The refusals and limits below apply unchanged.
- Only an `.mpd` extension takes this path. A local file with another name opens as a media file.

**How it works.** The engine does not demux DASH.

1. `DASHSourceOpener` reads the manifest with Foundation's `XMLParser`, picks the representations, and fetches each one's initialization segment and segment index in one range request (which also proves the origin honours `Range`).
2. `DASHVirtualLayout` lays them out as one fragmented MP4: a moov with one track per representation, a synthesized `sidx` per representation, and the representations' own subsegments, byte for byte, interleaved by start time.
3. libavformat's `mov` demuxer reads that file like any other, so everything downstream is unchanged: both playback routes, seeking, audio track switching, scrub previews and `probe`.

The only rewrite happens as the bytes are served: each moof gets the virtual file's track IDs, and an explicit `base_data_offset` moves with its fragment.

- **Selection.** The engine takes the highest-bandwidth playable video representation, plus the highest-bandwidth playable representation of every audio adaptation set, in manifest order. Representations inside one adaptation set are bitrate versions of the same content, so this keeps every language and drops only duplicates.
  - There is no adaptive switching: the session plays the representations it opened with.
  - Every carried audio track is fetched while it plays, selected or not. For the reporting asset that was three AAC tracks totalling about 310 kbit/s next to a 1 Mbit/s video.
  - Text and image (thumbnail) adaptation sets are not carried.
- **Audio cap.** At most 16 audio tracks are carried, the first 16 in manifest order. Each track is its own file, reader, connection and subsegment cache, and a hostile MPD can declare thousands of audio sets. The rest are logged and dropped.
- **Languages.** An adaptation set's `lang` replaces a track's `und`, mapped to ISO 639-2/T (`en` becomes `eng`, `de-DE` becomes `deu`).
- **Credentials and limits.** `LoadOptions.httpHeaders` that carry a credential (`Authorization`, `Cookie`, `X-Emby-Token` and the like) go only to the origin of the manifest URL (for a local `.mpd`, the origin of its MPD-level `BaseURL`), the same rule a redirect follows. A `BaseURL` that names another host, another port or plain http behind an https manifest gets the other headers and no credentials. The manifest is read through the bounded fetch: a body over 8 MB fails the open as too large, and so does a trickle that outlasts 120 s. A declared head (`Initialization` or `indexRange`) wider than 64 MB is refused. Numbers in the MPD or in the boxes that overflow end the open with an error instead of crashing.
- **Network cost.** One request for the manifest and one per representation before the first media byte. After that, every request is one subsegment as the sidx declares it, fetched exactly in one range request (a subsegment over 4 MiB is cut into 4 MiB slices).
- **Fetch ahead.** The open asks for the first subsegment of every file at once. During playback, reading a subsegment, from the cache or not, requests the next one of the same file, so one request per file stays in flight. Nothing is fetched outside the subsegments. Where the manifest's or the file's origin has a ceiling (`LoadOptions.maxConcurrentSourceRequests`, or one learned from a 429, 503 or 509 answer) nothing is fetched ahead and each file is read one request at a time; otherwise a fetch ahead runs only while the origin's request budget has a free slot. A reader that seeks at random (scrub stills) fetches nothing ahead. A read that lands outside the cache with nothing in flight for its block has jumped, so every fetch ahead of that file is stopped except one for the block right after it; the stop cancels the request (AE#1219). A return into a cached block stops nothing.
- **Subsegment cache.** Each file keeps at most two 4 MiB blocks plus the one in flight, so 12 MiB per file where subsegments reach 4 MiB (4K); a 480p subsegment is about 330 KB. libavformat reads an interleaved file in decode order and switches between a video fragment and the audio fragments beside it on every sample, so without the cache each return to the video file would be a fresh request.
- **Whole subsegments only.** A body cut off part-way (a dropped connection still ends in a 206 that starts in the right place) is asked for again from where it stopped, up to 8 times per fetch. A fetch that cannot be completed fails instead of serving the short part as the end of the subsegment.
- **Fetch log.** The first 12 fetches of each reader are logged with their range, size and time (`[DASH] fetch #n`). The numbers behind these rules are in [Measurements](measurements.md#dash-subsegment-fetches-ae1212).
- **No cue prewarm.** A seekable Matroska file gets a seek before the segment plan is built, which is how libavformat loads Cues stored after the clusters (see [Segment plan](architecture-native.md#segment-plan)). The virtual MP4 has none: it is fragmented, and libavformat indexes it one fragment at a time, so a seek would add only the fragment it lands in. The native route skips it for a DASH source (AE#1075). Measured on a 10 minute presentation, when the prewarm still seeked to the middle, behind an origin with 80 ms latency and 4 MB/s, the seek cost about 5.7 MB and 2 s before `readyToPlay`, and the plan came out the same without it.
- **Segment plan from the `sidx`.** The video representation's `sidx` says which subsegments start with a random-access point and when. The native route cuts its HLS segments on those points instead of on an even grid that ignores the GOPs (AE#1075, see [Declared boundaries](architecture-native.md#segment-plan)). Measured on a 5 minute presentation with keyframes 1.5 to 9 s apart: every segment decodes on its own (35 of 35, against 25 of 40 on the grid), and seeks to 15, 150 and 285 s land exactly, where the grid landed 1.8 and 3.3 s late.
- **Software route read-ahead from the interleave.** The software path's read gate normally stops reading once decoded audio is 4 s ahead of the clock or 256 video packets are parked. Interleaved by subsegment, audio can sit a whole audio subsegment ahead of the next video in read order, and video a whole video subsegment ahead of the next audio. So for a DASH source the gate is sized from the `sidx`: the audio lead grows by the longest audio subsegment, and the packet cap covers the 4 s lead plus the longest video subsegment at the stream's frame rate (AE#1079, see `SoftwareReadGateBudget`). Both are clamped at 15 s. Measured at 60 fps: 10 s audio against 4 s video subsegments froze the picture for 3 to 5 s at every audio subsegment while the sound played on, and 10 s video against 2 s audio held the clock at 10 s. Both now play through with the picture on the clock.
- **Refused, with the reason in the error:** live manifests (`type="dynamic"`), more than one Period, `SegmentTemplate` and `SegmentList` addressing, an initialization segment in a separate file, hierarchical `sidx` (`reference_type` 1), and encryption (`ContentProtection`, `pssh`, `encv` / `enca`). An unplayable audio adaptation set is skipped when the video plays. An unplayable video one fails the load.
- **Seeking a fragmented MP4.** libavformat indexes such a file one fragment at a time. Without a guard, a forward seek whose next sync sample starts an unread fragment lands on whatever later fragment an earlier read indexed (a start at 150 s and a seek to 60 s rendered 122 s). So `Demuxer.seek(to:streamIndex:)` checks the samples between the target and the chosen sync sample for a hole in the index. If it finds one, it lands on the sync sample before the target instead. This applies to every fragmented MP4, not only to DASH.

### Fragmented MP4 over HTTP

A fragmented MP4 (a `moov` with an `mvex`, then `moof` + `mdat` pairs) without a complete `sidx` has no up-front index. libavformat builds one while it opens by reading every top-level `moof` to the end of the file, one seek per fragment. Over HTTP each of those seeks is a request, so the open costs one request per fragment before the first packet: a 4 minute file of 96 fragments needs about 95, a 2 hour file of 2.6 s fragments about 2,800.

When the file ends in an `mfra`, the engine avoids that in one of two ways:

- **Lazy index** (FFmpegBuild 3.16.0 or later, which has the `mov-lazy-frag-index` patch). Before the open, `FragmentedMP4RandomAccess` reads the head boxes, the `moov` and the `mfra` (both usually inside the bytes the open fetches anyway). When the `mfra` lists the video track's random-access points, the demuxer opens with movdec's `lazy_frag_index`: it reads the first fragment and the last one (for the durations) and finds the others as seeks need them. Only the first is in its index at that point. The keyframes the segment plan needs come from the `mfra`.

  A `tfra` entry is meant to name a sync sample, but ffmpeg's mp4 muxer writes the first sample of every fragment, sync or not. A file cut at fixed durations (`-frag_duration` without `frag_keyframe`) would then give the plan a keyframe at every fragment start and seeks would land seconds off. So before the open the probe reads up to four of the `moof`s the entries name, spread over the file, and checks that each named sample is a sync sample. If one is not, the file is indexed in full, with the fragment header fetch below. A `tfra` time is the sync sample's presentation time, the index holds decode times, so the first indexed keyframe sets the shift between them, and every `tfra` entry of a fragment the demuxer has read must land on an indexed keyframe. When they agree, the plan is the keyframe-aligned plan a full index builds. When they do not, the `mfra` times are used as declared boundaries ([Segment plan](architecture-native.md#segment-plan)).
- **Fragment header fetch** (any FFmpegBuild). The open walks every fragment as before, but `AVIOReader` fetches the ranges that hold the `moof` headers side by side, up to eight at a time within the origin's request budget, from the offsets the `mfra` lists, and answers the walk from them. Each `moof` it fetched is also offered to the other readers of the same source for 60 s, so the I-frame reader's walk as the session starts does not refetch them; a reader that opens later fetches its own. If the origin allows only one request at a time, the tail is not prefetched and the walk reads as before.

The `mfra` decides where the plan may cut and which bytes are fetched early, never what a seek returns: the demuxer still reads and checks every `moof` it uses. A file without an `mfra`, or with one the engine cannot use (no video `tfra`, more than one video track, times that go backwards), is opened as before.

### Encrypted MP4 (clear-key CENC)

An MP4 or fragmented MP4 whose samples are encrypted with Common Encryption (ISO/IEC 23001-7) plays when the host passes the keys in `LoadOptions.decryption` ([api.md › `decryption`](api.md#decryption)). The tracks have `encv` / `enca` sample entries and a `tenc` box that names the key ID.

- **Where it happens.** movdec decrypts each sample as it reads it (its `decryption_key` and `decryption_keys` options). Both routes therefore get clear samples. The native route remuxes them into fMP4 with ordinary sample entries, so AVPlayer never sees the encryption.
- **Schemes.** movdec decrypts `cenc` (AES-CTR), `cbc1`, `cens` and `cbcs`. The engine's tests cover `cenc`, the scheme FFmpeg's muxer writes.
- **Without keys.** movdec gives no stream-level sign of encryption (`frma` restores the clear `codec_tag`), only per-sample encryption info. The engine reads the first packets of every audio and video track while the source opens, and a sample that carries that info fails the load with `encryptedWithoutKey`. Any later read of such a sample fails the same way, so no decoder and no segment ever gets ciphertext.
- **With a wrong key.** Nothing in CENC says a key is right, and a wrong key of the right length decrypts to noise without any error from movdec. The engine decodes the first samples of every audio and video track from its first sync sample while the source opens. When the video does not decode, or no track does, or a track's key ID has no key, the load fails with `decryptionFailed`.
- **Clear lead.** Both checks read the start of the file. A file whose first seconds are clear passes them. Without keys it fails with `encryptedWithoutKey` once a reader reaches its first encrypted sample, which on the native route is within seconds of the start, since the segment producer reads ahead. A wrong key plays as noise from there. movdec reads no `seig` sample group, so a stretch marked clear only by one counts as encrypted. Details in [api.md › `decryption`](api.md#decryption).
- **Making test files with FFmpeg.** `ffmpeg -i clear.mp4 -c copy -encryption_scheme cenc-aes-ctr -encryption_key <hex> -encryption_kid <hex> enc.mp4` writes a valid file. With `-movflags +frag_keyframe+empty_moov` and more than one track, FFmpeg's muxer (n8.1.3 and 9.0.1) resets the sample encryption info at a fragment boundary only for the track that started the fragment. Every other track's later fragments then carry the wrong IVs and decrypt to noise in any reader. Make a fragmented test file with one track, or with a packager.
- Not covered: encrypted HLS, DASH `ContentProtection`, and DRM (FairPlay, Widevine).

### Hardware decode

Native AVPlayer path, VideoToolbox:

- H.264 (progressive), HEVC, HEVC Main10, on hardware whose VideoToolbox has a decoder for the specific profile.
- AV1 Main profile on devices with hardware AV1 (M3+ Mac, iPhone 15 Pro+). Apple's AV1 hardware decodes Main only (8 or 10 bit, 4:2:0), so High (4:4:4) and Professional (4:2:2, 12 bit) take the software path on these devices too, live included.
- Not on Apple TV, even where the chip has hardware AV1 (AE#1144). See [AV1](#av1).

### Software decode

`SoftwarePlaybackHost`: the engine's own decoder (`SoftwareVideoDecoder`, or VideoToolbox where it can) and `AVSampleBufferDisplayLayer`. This table is the complete list of what takes it; [architecture › Software decoder pipeline](architecture-software.md#software-decoder-pipeline) has the pipeline itself.

| Source | Why it is software | Decoder |
| --- | --- | --- |
| AV1 without hardware AV1, and AV1 on every Apple TV | No hardware decoder (Apple TVs up to the 3rd generation, M1 / M2 Macs, iPhones before the A17 Pro), or tvOS, where the hardware decoder is not used (AE#1144, see [AV1](#av1)). The engine registers the supplemental VideoToolbox AV1 decoder and checks `VTIsHardwareDecodeSupported` (`VTCapabilityProbe`), lazily, only when it routes an AV1 source | libavcodec / dav1d |
| AV1 High / Professional | Apple's AV1 hardware decodes Main profile only, so these go software on hardware-AV1 devices too, live included | libavcodec / dav1d |
| VP9, VP8 | AVPlayer parses the manifest, sees `vp09` / `vp08` in `CODECS`, then silently stops fetching (`item.status` never leaves `.unknown`). VideoToolbox decodes VP9 in hardware fine, only not inside the HLS pipeline | VideoToolbox for some VP9, else libavcodec |
| MPEG-4 Part 2 (XVID / DIVX / SP / ASP), MPEG-2 video, VC-1 | None of `mp4v.20.X` / `mp2v` / `vc-1` is in the `CODECS` list of Apple's HLS Authoring Spec | libavcodec |
| MS-MPEG4 v1 / v2 / v3, WMV1 / WMV2 / WMV3 | Legacy Microsoft tail (FFmpegBuild 2.4.3) | libavcodec |
| FLV1, VP6 / VP6F / VP6A | Flash tail (FFmpegBuild 3.2.0) | libavcodec |
| RealVideo 1 to 4, H.263, Theora | 2000s tail (FFmpegBuild 3.8.0) | libavcodec |
| QuickTime RLE (`qtrle`) | Not on the native allowlist (FFmpegBuild 2.4.1) | libavcodec |
| Every other video codec | The native side is an allowlist (HEVC, H.264, hardware AV1), so everything else comes here (FFmpegBuild#1). Plays only if the build has a decoder | libavcodec |
| Interlaced H.264 | AVPlayer does not deinterlace, so 1080i / 576i broadcast would show combing (#107). Routed on the declared field order, checked against decoded frames on VOD (#232) | libavcodec + `DeinterlaceFilter` |
| H.264 High 4:2:2 / 4:4:4 / High 10, HEVC Rext, where VideoToolbox lacks the profile | The native path reaches `readyToPlay` and renders nothing (`VTCapabilityProbe.canHardwareDecode`, VOD) | libavcodec |
| H.264 High 4:2:2 / 4:4:4 on tvOS and High 4:4:4 on iOS, VOD, without the probe | The native path shows the first picture only after tens of seconds, or none ([High profiles without a hardware decoder](#high-profiles-without-a-hardware-decoder)) | libavcodec |
| H.264 up to 1080p30 whose keyframes are not all IDRs, VOD, on the Apple TV 4K (1st generation) | After a resume or a skip the sound plays and the picture waits for the next IDR ([Open-GOP H.264](#open-gop-h264-on-the-apple-tv-4k-1st-generation)) | libavcodec |
| 8-bit HEVC under PQ on tvOS, VOD, without the probe | The native path shows the picture green ([High profiles without a hardware decoder](#high-profiles-without-a-hardware-decoder)) | VideoToolbox |
| HEVC larger than 4096x2304 on tvOS, except Dolby Vision Profile 5, MPEG-TS and `hev1` with in-band parameter sets | The system's render server runs out of memory on full-size frames and the app ends with it ([8K HEVC on tvOS](#8k-hevc-on-tvos)) | VideoToolbox, decoded to fit 3840x2160 |
| H.264 with both MVC stereo views in one track | VideoToolbox is handed both views in one sample and renders nothing (#435) | libavcodec (base view) |
| Dolby Vision Profile 7 FEL, opt-in | `preferDualLayerDolbyVision` with the `DualLayerDolbyVision` trait composes both layers here ([Profile 7](#profile-7)) | VideoToolbox, both layers, plus the Metal composer |
| Upscaling, opt-in | With `upscalesLowResolutionVideo` or `upscalesFullHDVideo`, a source the route accepts moves here for the Metal scaler, and returns to native when the stage is dropped (#846, [Upscaling](#upscaling)) | The source's usual decoder |
| HDR10 tone map, opt-in | With `videoProcessing`, an HDR10 source brighter than the target moves here for the tone map, and returns to native when the processing is dropped (#957, [Tone map to the display's peak](#tone-map-to-the-displays-peak)) | The source's usual decoder |
| A native session AVPlayer refuses on its media | With `escalatesToSoftwarePath` (default), a CoreMedia refusal or a confirmed H.264 parameter-set change rebuilds the session here at its playhead ([Files with broken timestamps or bitstreams](#files-with-broken-timestamps-or-bitstreams)) | libavcodec, or VideoToolbox for HEVC |
| Anything, by request | `preferredDecodePath = .software` ([api › Overriding the decode path](api.md#overriding-the-decode-path)) | As above |

On the software host, VideoToolbox still decodes where it can: VP9 (see below), HEVC (which reaches the software host through, for example, escalation, the dual-layer route, upscaling, the tone map, the 8-bit PQ rule on tvOS or `preferredDecodePath = .software`), and AV1 Dolby Vision Profile 10.1 on devices with hardware AV1. H.264, and HEVC the hardware session refuses, decode through libavcodec's VideoToolbox hwaccel when the upscaler, the picture processing (the tone map) or the 8-bit PQ rule on tvOS alone moved the session there, or when `softwarePathHardwareDecode` is on ([Hardware decode for H.264 and HEVC](architecture-software.md#hardware-decode-for-h264-and-hevc)). Everything else there decodes in libavcodec.


#### AV1

AV1 runs through libavcodec / dav1d on devices without hardware AV1, and on every Apple TV.

**tvOS does not use the hardware AV1 decoder (AE#1144).** The Apple TV 4K (4th generation, A19) is the first Apple TV with one. On tvOS 27.0 the native route plays sound there, but the picture stays black. AVPlayer reaches `readyToPlay`, `isReadyForDisplay` never turns true, and no error arrives, so nothing falls back. It is not known yet whether VideoToolbox or AVPlayer fails. So tvOS keeps the route the earlier Apple TVs take, dav1d on the software host, Dolby Vision 10.1 included. The log says so once, with an `AE#1144` line after `[VTProbe] codec=av01 hwSupported=true`.

What that costs on that box, compared with a native route that worked:

- E-AC-3 Atmos plays as its 5.1 or 7.1 core, as on every software session.
- AV1 Dolby Vision 10.0 plays on the software host, as on every other Apple TV.

`AetherEngine.usesHardwareAV1OnTVOS` (`@_spi(Diagnostics)`, default off) lifts the hold for the next load, to check whether a later tvOS shows the picture.

- **10-bit.** A 10-bit AV1 frame is converted to P010 (a 10-bit pixel format) on the GPU, and its film grain is applied there too (`GPUFrameConverter`). dav1d exports the grain parameters instead of applying them. One Metal pass then does both the grain and the planar-to-P010 conversion, in place of `sws_scale`, and matches dav1d's picture sample for sample. That takes two per-pixel passes off the CPU, which the decode already keeps busy. On a fanless Apple TV, CPU load means heat. In playback, up to two frames convert while dav1d decodes the next ([architecture-software › 10-bit AV1 conversion](architecture-software.md#10-bit-av1-conversion)).
- **8-bit.** Keeps dav1d's grain and `sws_scale`.
- **Fallback.** A 10-bit frame the GPU pass refuses (no Metal device, a failed command buffer) falls back to `sws_scale` without its grain, since dav1d was told at open not to apply it.
- **Seeking.** A seek lands on the keyframe nearest its target, not exactly on it (`SWKeyframeSnap`). An exact landing would make dav1d decode from the keyframe before the target up to the target. 4K AV1 encodes run long GOPs (long gaps between keyframes), and on an Apple TV 4K (A15) that took 2 to 5 s ([api › Transport](api.md#transport)).

#### VP9 and VP8

VP9 and VP8 always use the software presentation route, because AVPlayer's HLS pipeline rejects the `vp09` / `vp08` CODECS attributes.

- VP9 tries a VideoToolbox hardware session for 8-bit profile 0 or 10-bit profile 2 with 4:2:0 chroma. WebM files lack the `vpcC` record that needs, so the engine synthesizes it from probed parameters.
- Other VP9 profiles, and failed hardware opens, fall back to libavcodec. VP8 always uses libavcodec.
- A key frame that changes the coded size (concatenated clips, adaptive recordings) gets a new decoder session of its own size. VideoToolbox answers every frame after a size change with `kVTVideoDecoderBadDataErr`, so without the new session playback would end silently at the switch.
- `activeVideoDecoder` names the decoder that actually opened.

#### MPEG-4 Part 2, MPEG-2, VC-1

MPEG-4 Part 2 (XVID / DIVX / SP / ASP), MPEG-2 video and VC-1: AVPlayer's HLS-fMP4 pipeline accepts none of them, and libavcodec ships native decoders for all three.

VC-1 and WMV3 decode with frame threads since FFmpegBuild 3.18.0 (AE#1107). Before that, upstream declared no threading capability for either decoder, so the engine asked for frame threads and VC-1 got one thread. The gain shows mostly at a seek, which decodes forward from the last keyframe. On 6 cores a progressive 1080 Blu-ray title gets there about 4 times as fast, a title with field pictures about 2.3 times. A stream whose pictures have slices gains little, because a sliced reference picture lets the next one start only when it is done.

#### Legacy Microsoft codecs (FFmpegBuild 2.4.3, 3.1.0)

- **Video (FFmpegBuild 2.4.3):** MS-MPEG4 v1 / v2 / v3 (the DivX 3.x that pre-2005 AVI rips carry) and WMV1 / WMV2 / WMV3 (WMV9). These always routed to `SoftwareVideoDecoder`. Before that release they failed the load there with `unsupportedCodec`, because no decoder was compiled in.
- **Native `.wmv` / `.asf` files (FFmpegBuild 3.1.0):** play whole. That release added the `asf` demuxer and the entire WMA decoder family (Standard, Pro, Lossless, Voice). The video in such a file is usually WMV3 or VC-1, both already supported in Matroska and MPEG-TS.
- **All or nothing, on purpose.** The demuxer ships only together with the WMA decoders. Without a matching decoder the demuxer would open the file and then have nothing to decode its audio with: `AudioBridge` init fails, the cascade ends in `droppedNoPipeline`, and the session serves video only and plays the file silently. That is worse than an honest failure.
- WMA is not fMP4-legal in any flavour, so it always takes the AudioBridge, like MP2 and Blu-ray LPCM.
- Of the six video codecs only WMV3 decodes with frame threads (FFmpegBuild 3.18.0, see [VC-1](#mpeg-4-part-2-mpeg-2-vc-1)). The other five decode single-threaded, and the content that carries them is SD.
- Reported by cmcpherson274 (FFmpegBuild#3), whose library carries WMV only inside Matroska and MPEG-TS. So native `.wmv` / `.asf` support waited for a second field report.

#### Flash codecs (FFmpegBuild 3.2.0)

- **Video:** FLV1 (Sorenson Spark, the H.263 variant every pre-2008 `.flv` carries) and the On2 VP6 family (`vp6`, `vp6f`, `vp6a`) that Flash 8 brought.
- **Audio:** Nellymoser Asao, ADPCM-SWF, Speex, and FLV's G.711 / big-endian PCM shapes, shipped for the same all-or-nothing reason as the WMA family.
- The `flv` demuxer has shipped from the start, so a modern Flash file (H.264 + AAC) has always played directly. Only the legacy decoders were missing.
- **Flash Screen Video** (`flashsv` / `flashsv2`) is deliberately absent: it needs zlib, which the build does not link, and screen recordings are not what a media library holds.
- Requested in the Sodalite Discord.

**Where the all-or-nothing rule lives.** In the FFmpeg build, not in the routing table. `AudioCodecCompat` only decides whether a codec is offered a stream copy. The bridge cascade below it asks libavcodec for a decoder by id and never reads the table. So a codec the table does not name still plays when the build carries its decoder (measured on Nellymoser-in-FLV before its entry existed). A codec the build lacks is silent whatever the table says.

#### 2000s codecs (FFmpegBuild 3.8.0)

- **RealMedia:** the `rm` demuxer, RealVideo 1 to 4 (`rv10` / `rv20` / `rv30` / `rv40`; an `.rmvb` is almost always RV40), and every RealAudio such a file carries (Cook, ATRAC3, Sipro, RealAudio Lossless, the 14.4 / 28.8 speech codecs), routed as one `realAudio` family.
- **Feature-phone 3GP / 3G2:** H.263 with AMR narrowband or wideband speech (`amr`), in the `mov` demuxer that was already here.
- **Theora**, the video of `.ogv`.
- **DVD LPCM** (`pcm_dvd`), which routes as `.pcm`.

The same all-or-nothing rule as WMA and Flash applies. None of the audio is fMP4-legal, so all of it bridges. Contributed by williamliu0516 (FFmpegBuild#7), checked against samples.ffmpeg.org files.

#### Every other video codec

Every other video codec takes the software path by default. The native path has its own allowlist (HEVC, H.264, hardware-decodable AV1), and `HLSVideoEngine` refuses the rest with `unsupportedCodec`. So a codec that is merely missing from the lists above goes to software, not native (FFmpegBuild#1).

- Whether such a source then plays depends on the FFmpeg build. QuickTime RLE (`qtrle`, FFmpegBuild 2.4.1) has a decoder and plays.
- With no decoder compiled in, the load fails at `SoftwareVideoDecoder` with `Unsupported video codec`, which is at least an honest error. ProRes, MJPEG, Cinepak, rawvideo and MPEG-1 video are not in the build and fail this way.
- `AV_CODEC_ID_NONE` is the one default-native case, since an audio-only source probes as NONE.

#### Interlaced H.264

Interlaced H.264 (declared field order TT / BB / TB / BT) takes the software path so the deinterlacer can run. tvOS AVPlayer does not deinterlace, so 1080i / 576i broadcast shows combing on the native path (#107).

On a seekable VOD source the engine first checks the declared field order against decoded frames (#232). A field order says how pictures are carried, not that any picture is interlaced. Progressive content in interlaced carriage is common: European 25 fps Blu-ray masters are PsF (progressive segmented frames), since Blu-ray has no 1080p25. Without the check, such content would take the software detour and then never deinterlace, because the filter engages on `AV_FRAME_FLAG_INTERLACED` and on nothing else.

`InterlaceProbe` decodes a short sample and asks the deinterlacer's own question (that flag), so it measures what playback would do rather than guessing at content:

- A sample in which the flag never appears sends the stream back to the native path with hardware decode.
- An inconclusive sample keeps the software route.
- A flagged frame ends the sample at once (~29 ms on 1080i, ~100 ms for a full sample).
- Live sources are never probed.

**On an AirPlay receiver that shows video it plays natively (AE#1070).** The software host draws into a layer that stays on the device, so an Apple TV picked from the AirPlay button got the sound alone. While the host reports a video receiver on the wireless route (`setAirPlayReceiverShowsVideo(true)`), interlaced H.264 takes the native route and the receiver gets the stream as it is, without the device's deinterlacer. The engine reloads at the playhead when that changes mid-session, in both directions. See [AirPlay and the software host](api.md#airplay-and-the-software-host).

**On the native route, field pairs become one sample.** Broadcast 1080i often codes each field as a picture of its own (PAFF), so MPEG-TS delivers 50 packets a second for 25 frames. Muxed one field per sample, AVPlayer shows every field as a frame and the picture bounces up and down. `H264FieldPairJoiner` puts both fields of a frame into one sample, the way ISO/IEC 14496-15 wants it. It only runs when the SPS allows field pictures, and a frame picture or a field without its partner passes through unchanged. The receiver still gets the frame woven, so motion can show combing where the device's deinterlacer would have removed it.

#### High profiles without a hardware decoder

H.264 High 4:2:2 / 4:4:4 / High-10 and HEVC Rext (4:2:2 / 4:4:4 / 12-bit), on hardware whose VideoToolbox has no decoder for the profile (Intel Macs, older Apple TV chips). On tvOS, H.264 High 4:2:2 / 4:4:4 VOD goes to software without asking, and on iOS High 4:4:4 (below).

AVPlayer accepts these at the HLS CODECS level and the item reaches `readyToPlay`, but the native path then renders nothing. So at load the engine tries a `VTDecompressionSession` for the exact format (`VTCapabilityProbe.canHardwareDecode`). When that fails, it routes the source to libavcodec, which decodes it (#2). Apple Silicon has hardware decoders for all of these and keeps them native, except H.264 4:2:2 / 4:4:4 on tvOS and 4:4:4 on iOS.

**Ordinary H.264 skips the question.** Baseline, Main and High in 8-bit 4:2:0 up to 1080p and level 4.2 play in hardware on every device the engine runs on. When a session for such a file is refused, the decoder is most likely busy or not answering. The refusal used to put the whole title on the software path. A Simulator has no hardware decoder, so there the probe still decides.

The routing gates remember a format a hardware session was built for, for the life of the process (`VTCapabilityProbe.routingVerdict`, keyed on codec, profile, level, pixel format, size and config record). A refusal is never remembered: it can be passing (the probe taken while the panel switches, AE#348), and the load asks again. Within one load the Dolby Vision dual-layer gate asks once. Before, a Profile 7 load built up to four throwaway sessions on the main actor. The software host still probes for itself, because it opens a decoder with no software fallback.

**H.264 4:2:2 and 4:4:4 VOD on tvOS go to software without the probe.** There VideoToolbox builds a session for the config record, so the probe answers yes, but the item does not show a picture for a long time. Measured on an Apple TV 4K with H.264 High 4:4:4 Predictive at 720x406: `readyToPlay` and playing, and the first picture 33.5 s later. libavcodec decodes the same file in real time. So on tvOS H.264 whose pixel format is 4:2:2 or 4:4:4 routes to libavcodec ahead of the probe. The pixel format decides, not the profile number: x264 writes High 4:4:4 Predictive (244) for lossless 4:2:0 too, and that plays natively. Only when the probe found no pixel format do profiles 122 (High 4:2:2), 244 (High 4:4:4 Predictive) and 44 (CAVLC 4:4:4 Intra) stand in. On iOS the rule covers 4:4:4 alone. Measured on an iPhone SE (A13, iOS 17.5) with the same kind of file: the probe answers yes, the item is `readyToPlay`, no picture came in 13 s, and a decode session given the first pictures refused them with -12909. H.264 4:2:2 plays natively on that phone. macOS, Mac Catalyst and visionOS keep the probe's answer. An unknown profile without a pixel format changes nothing. The rule runs inside the same gate as the probe, which H.264 consults on VOD only (`consultsUndecodableFormatGate`), so a live H.264 4:4:4 channel on tvOS or iOS still takes the native path; a live measurement is needed before the rule covers it. With `softwarePathHardwareDecode` on, these streams still decode on the CPU there, since the hwaccel would hand them back to the same hardware decoder.

**8-bit HEVC under PQ goes to software on tvOS, without the probe.** The probe answers yes and AVPlayer plays the file, but the whole picture is green: the luma is right and the chroma is lost ([measurements](measurements.md#8-bit-hevc-under-pq-on-tvos)). On the software host VideoToolbox still decodes it, and the colours are right. That host asks VideoToolbox for 10-bit buffers under every HDR transfer. That this is what keeps the chroma is inferred from the code: the depth of the delivered buffers was not measured. This is for on-demand sources only, like the rest of the gate. HLG was not measured and stays native, and so do iOS and macOS, where the same file is right (`nativeRendersEightBitPQ`). Dolby Vision Profile 5 stays native. The title loses what only AVPlayer gives, such as Atmos as a copied stream and native subtitle renditions.

The probe only judges a config record that carries its parameter sets out of band (in the record itself). A source with in-band VPS/SPS/PPS only (`hev1`, `numOfArrays = 0`) gives VideoToolbox no SPS to build a session from. A failed session there says nothing about hardware support, so those sources keep the native path (AetherPlayer#2).

#### 8K HEVC on tvOS

VideoToolbox accepts 7680x4320 HEVC on an Apple TV 4K (1st generation), and AVPlayer starts it. A 10-bit frame of that size is about 100 MB. Measured there on tvOS 26.6.1: after about 7 s the system's render server (`backboardd`) passed its 2112 MB limit, and the app went with it. So on tvOS HEVC of more than 4096x2304 samples plays on the software host, where VideoToolbox decodes it into frames that fit 3840x2160 with the aspect kept (`VideoRoutingPolicy.reducedDecodeSize`). No Apple TV puts out more than 2160 lines. The same film then decoded at 23 to 24 fps for a 23.976 fps source, with the HDR10 colours right.

The rule covers live and on-demand sources whose config record VideoToolbox can open. MPEG-TS and `hev1` with in-band parameter sets stay native, because the software host would decode them on the CPU at full size. So does Dolby Vision Profile 5. iOS and macOS keep the full size. Other Apple TV models were not measured.

#### Open-GOP H.264 on the Apple TV 4K (1st generation)

On this Apple TV (A10X) an on-demand H.264 file with open GOPs plays on the software path. Every other device keeps it native.

An IDR is a keyframe that clears everything before it, so any decoder can start there. Blu-ray films have only a few of them, about 12 s apart in the one sample we could count. Between them they use ordinary I pictures with a recovery point message, which containers also list as keyframes. Most Apple hardware starts on those. On the A10X the sound started and the picture stood still or stayed black until a later keyframe, for up to 17 s after a resume ([measurements](measurements.md#h264-resumes-without-a-picture-on-the-a10x)).

- **The check.** At load the engine reads the first keyframes of the file, at most four, and stops after about 12 MB or 2 s (`H264EntryPointProbe`). One that is no IDR sends the film to software. Only IDRs, or a sample that ended too early, keep the native path.
- **Who is asked.** Only `AppleTV6,2`, only seekable VOD up to 1080p and 30 fps, and only when nothing else has already chosen the software path. No other device reads anything extra.
- **Decoding.** libavcodec on the CPU, even with `softwarePathHardwareDecode` on, because the hwaccel would ask the same decoder again.
- **The limits.** A file that opens with four IDRs and has open GOPs later is not recognised and keeps the native path. So does 1080p50, 1080p60 and 2160p, because nobody has measured whether the A10X decodes those on the CPU in time. Switching to another title of a disc opened through a custom reader does not check the new title.

The log says `H.264 entry points: openEntry(atKeyframe: 2)` and names the route it took.

#### 3D Blu-ray MVC

This covers H.264 that carries both stereo views inside one track. That is how a 3D Blu-ray MVC remux is muxed: Matroska StereoMode 13 / 14 (`block_lr` / `block_rl`, both eyes in one block). libavformat reports it as stream-level `AV_PKT_DATA_STEREO3D` of type `AV_STEREO3D_FRAMESEQUENCE`, spelled `stereo_mode` in the stream metadata (#435).

- The second (dependent) view's slices reference a subset SPS that the base decoder never receives, so a plain H.264 decoder can only skip them. libavcodec does that and decodes the base view: the left eye, which is the 2D picture every non-3D player shows.
- VideoToolbox is handed whole samples with both views' NALs inside and renders nothing.
- The decision is the container's declaration, read at load. There is no probe.
- The frame-packed modes (side by side, top / bottom, checkerboard, row or column interleaved, anaglyph) are single self-contained pictures. They keep the native path with hardware decode. Cropping an eye out of one of those is the host's call, not the engine's.
- MV-HEVC keeps the native path too: it is Apple's own spatial-video format and AVPlayer plays its base layer.
- Real MVC 3D output is not offered on any path.
- **Stereo on visionOS.** There, `LoadOptions.stereoPresentation` (default `.automatic`) keeps an MV-HEVC stream's second view. It also presents an HEVC side-by-side or over-under packing as stereo when the container declares it (Matroska `StereoMode`). A host can name the packing per title too (`.sideBySide`, `.overUnder`). Packing is signalled on HEVC only, so packed H.264 plays 2D. Every other platform plays all of these 2D as described above. See [api › `stereoPresentation`](api.md#stereopresentation).
- `$sourceVideoStereoLayout` names the layout the source declares, on every platform and whatever the presentation. When the stream has no declaration, an on-demand H.264 or HEVC title can still name the arrangement of the two views in its first key packet. The engine reports that layout to the host after the first picture, without changing the presentation ([api › Stereo layout](api.md#stereo-layout)).

### Deinterlacing

Interlaced sources (DVD-rip MPEG-2, SD / HD broadcast H.264) are deinterlaced through a persistent filter graph. By default it runs on the GPU at field rate, with CPU bwdif (yadif on older builds) as the fallback. It engages on the first interlaced frame and costs nothing on progressive content.

The GPU filter is `bwdif_videotoolbox`, a Metal port of bwdif from FFmpegBuild, so the GPU path and the CPU fallback deinterlace with the same algorithm (AE#1102). Moving text is the one difference, see below. The two paths still differ in cadence (the GPU runs at field rate by default, the CPU at frame rate) and the GPU path converts to 4:2:0 first.

**Tickers (AE#1413).** bwdif keeps a sample that looks unchanged between the neighboring frames. The inside of a letter looks unchanged too when a news ticker moves by one letter stem per field, and bwdif then tears the text. Above 576 lines the GPU filters run with `strict_still=1`: a sample is still only if the samples beside it in the row are unchanged as well. 480i and 576i run without it. On real and on compressed SD video it gained no more than about 0.1 dB, so they save its GPU time. A still picture stays exact. The CPU fallback has no such option.

When the linked FFmpegBuild has no `bwdif_videotoolbox`, or its graph fails to build, the engine uses FFmpeg's `yadif_videotoolbox` instead. A GPU graph that errors while it runs falls back to the CPU (with the decomb opt-in below, a failed `bwdecomb_videotoolbox` goes to `bwdif_videotoolbox` first). `$sourceVideoStreamFormat`'s `deinterlace.filter` names the one that runs.

#### Decomb (opt-in, AE#1230)

`LoadOptions.deinterlaceDecomb` swaps `bwdif_videotoolbox` for `bwdecomb_videotoolbox`. Much 1080i and 480i broadcast was shot as whole pictures and is only sent as fields: 30p news and studio shows, progressive SD series, film whose field pairs are offset. bwdif treats that as true interlace and halves the vertical detail wherever something moves.

bwdecomb is bwdif plus a check per 16x16 block. Where a block's two fields come from one picture, it weaves the source lines back, so the picture keeps its full detail. Every other block gets bwdif's output, so true interlace (live sports, taped video) looks as it did. A weave that would comb falls back to bwdif sample by sample. The output rate does not change.

- **Where it applies.** Wherever `bwdif_videotoolbox` runs, except under inverse telecine, which keeps `bwdif_videotoolbox` because `fieldmatch` has already put the film frames together.
- **Which devices.** Only a GPU of the Apple7 family (A14 and later, so Apple TV 4K from the 3rd generation) or a Mac (Mac2 family). The filter's kernels sum with a SIMD-group reduction that older GPUs do not have. Elsewhere the option changes nothing.
- **Fallback.** A build without the filter, an older GPU, a graph that fails to build, or one that errors while running all go to `bwdif_videotoolbox`. A missing filter or an older GPU is logged once as `[Deinterlace] decomb asked for, but ...; the usual GPU deinterlacer runs instead`. A decomb error does not count toward the three graph errors after which frames go out as decoded. The CPU fallback stays bwdif.
- **Cost.** On the reporter's Apple TVs (FFmpegBuild 4.1.3), a 1080i frame held the decoder thread for 19.4 ms on an A15 (bwdif 14.4 ms) and 15.5 ms on an A19 (bwdif 12.0 ms), out of 33.4 ms, with no dropped frames. FFmpegBuild 4.2.1 cuts the filter's GPU time per field by 29 to 47% on an M1 Max with the same output, and 4.2.2 takes another 8 to 12% off at 1080i NV12. On an Apple TV neither gain is measured yet. `[Deinterlace] timing` shows it per device.
- **Tickers.** Since FFmpegBuild 4.5.0 (AE#1501) a tile that moves looks two columns further to each side before it takes a sample for still, so repeating letters are not torn. The check for combing after a weave is stricter too. The picture changes with both, in the filter's default settings the engine uses.
- **Gain.** On the reporter's nine broadcast windows of the whole-picture kind, 5.0 dB PSNR over bwdif on average, up to 15.9 dB. On true interlace it is bwdif's output or within 0.001 dB.

It stays off by default in the engine, so a host decides. Sodalite turns it on from 1.2, after the reporter compared it with bwdif on A15 and A19 Apple TVs.

Since FFmpegBuild 4.0.0 (FFmpeg 9.1) a frame that fails on the GPU, for example a Metal command buffer that ends in error, is such an error. With 3.x the GPU filters sent that frame on with whatever pixels its reused buffer held, so the engine never saw the failure and kept the GPU path.

What the graph costs the decoder's thread is logged as `[Deinterlace] timing` every 240 input frames ([architecture › Deinterlace timing log](architecture-software.md#deinterlace-timing-log-ae1112)).

`AetherEngine.load` decides the route (`VideoRoutingPolicy`), per source, from `VTCapabilityProbe`, the codec id, the declared field order, and on VOD the decode sample that verifies it.

#### Inverse telecine

Film put on NTSC video with its 3:2 pulldown baked into the pictures (hard telecine, the usual NTSC DVD of a film-shot series, and some 1080i discs) gets its film frames back instead of being deinterlaced (#853). `fieldmatch` pairs each frame's fields with their matching ones, `decimate` drops the repeated frame of each five, and the display is asked for 23.976 Hz. The deinterlacer still runs, but only on the frames `fieldmatch` could not match: titles and credits made at video rate.

- **Which sources.** `LoadOptions.inverseTelecine = .auto`, the default, samples a VOD, seekable, 29.97 / 30 fps source in MPEG-2, VC-1 or interlaced H.264 (AE#1348) whose frames decode interlaced. Soft telecine (the decoder repeats fields) already decodes to film frames and is left alone. Live, PAL (25 fps, 2:2 pulldown) and other codecs keep the deinterlacer. So does interlaced H.264 that goes to an AirPlay receiver, because that takes the native route.
- **TV recordings.** `.auto` leaves a plain MPEG-TS file to the deinterlacer, as it does live TV (AE#1348). One decision holds for the whole session, and film commercials at the head of a football game made the game play at 24 frames a second. Discs, `.m2ts` files with 192-byte packets and rips in MKV are still sampled.
- **HD.** Above 576 lines only when the GPU runs the cadence filters, which needs `deinterlaceMode = .auto`, a Metal device, 8-bit 4:2:0 and a height that is a multiple of 4. The CPU filters take 11.5 ms of a 1080i frame on an M1.
- **`.force` and `.off`.** `.force` matches fields on any NTSC-rate interlaced source that plays on the software path; on true interlaced video it loses one frame in five. Where the source can be read twice it still runs the sample, only for the log, so it starts no faster than `.auto`. H.264 whose sampled frames are not interlaced after all is left alone. `.off` never matches fields.
- **25p film on 29.97i is not matched yet.** It repeats one frame in six, not in five, so it reads as video and keeps the deinterlacer. The evidence line in the log shows the six-frame cycle (see [cli › Inverse telecine](cli.md#inverse-telecine-853)).
- **The sample.** Before the display criteria are written, the load decodes from its start position through `fieldmatch` and `idet`. It decides film when, over the last 60 decided frames, at least 90% read progressive after matching and the repeated frame of each five keeps one phase in at least 15% of the cycle pairs (four at least). The repeat is judged by the worst 16x16 block, so video made from film by motion interpolation is not mistaken for it. A repeat at one phase in at least 90% of the cycle pairs (nine at least) is film whatever `idet` says, because `idet` reads some HD film as combed. It decides video early after 20 cycles in which every frame moved, with at most one such repeat; fewer than 5 cycles with motion decide nothing. Above 576 lines it judges only the middle quarter of the picture, which takes about half the time. The sample stops at 300 frames, 3000 packets or 2 s, then rewinds. Anything short of film keeps the deinterlacer. Measurements: [measurements › Inverse telecine](measurements.md#inverse-telecine-853).
- **The session keeps it.** Seeks, audio-track switches, `reloadAtCurrentPosition` and the return from background keep the first load's decision and display rate. A changed `inverseTelecine` takes effect at the next load. The exception is interlaced H.264 that went to an AirPlay receiver: it plays native there, and is sampled again when it comes back.
- **A disc title switch decides again.** Another title is another stream, so the new title is sampled like a fresh load, on a URL source and on a custom source (an ISO through a reader) alike. On a custom source the display keeps the rate the first title asked for, so a title that decides differently (a video-shot extra after a film episode) plays on that rate.
- **Only when the graph can run.** The load decides film only when the linked FFmpeg has `fieldmatch` and `decimate` and the stream itself states 29.97 or 30 fps, because the decision also sets the display rate. An `audioOnly` load is never sampled.
- **The output.** 23.976 fps on a 1001/24000 timeline that starts again at every seek or timestamp gap, at frame rate whatever `deinterlaceFieldRate` says. Scrub stills keep the plain deinterlacer.
- **Where it runs.** On the GPU engine (`LoadOptions.deinterlaceMode = .auto`) `fieldmatch` and `decimate` run as Metal kernels after the upload (`fieldmatch_videotoolbox`, `decimate_videotoolbox`, AE#1108). Their output equals the CPU filters frame for frame, so only the cost moves. The CPU filters take over before the upload when the linked FFmpeg lacks the GPU ones (FFmpegBuild before 3.19), when the frames are not 8-bit 4:2:0, when the height is not a multiple of 4, and for the rest of the session once the GPU filters failed to build or errored. The software engine always runs them on the CPU.
- `decodedVideoFormat?.deinterlace?.inverseTelecine` tells a host it runs ([api › Stream and decoded format](api.md#stream-and-decoded-format)).

`$sourceVideoScan` tells a host whether the source is progressive or interlaced, from the same evidence (AE#983, [api › Scan type](api.md#scan-type)).

### Upscaling

SDR video below 1080p can be upscaled to the display's pixel size on the software host. It is opt-in with `LoadOptions.upscalesLowResolutionVideo` (#846). The default scaler is VideoToolbox super resolution, then Lanczos-3, for SD, and Lanczos-3 above SD. `upscaleScaler = .lineArt` runs a network made for drawn content instead (Anime4K mode A, 8 or 10 bit, up to 1080p; AE#1039). HDR, Dolby Vision and AirPlay routes are not upscaled. See [api › `upscalesLowResolutionVideo`](api.md#upscaleslowresolutionvideo).

SDR 1080p has its own opt-in, `LoadOptions.upscalesFullHDVideo`, which scales with Lanczos-3 (8 or 10 bit), or with libplacebo's EWA Lanczos filters when `ewaLanczos` is set. See [api › `upscalesFullHDVideo`](api.md#upscalesfullhdvideo).

### 180° and 360° video

The engine itself maps no 180° or 360° source onto a sphere. It publishes the projection the source declares as `$sourceVideoProjection`, for a host that does ([api › Projection](api.md#projection)).

- The declaration comes from an MP4's `sv3d`, APMP's `vexu { proj }` or Matroska `Projection`.
- It does not change the route. The source plays on the path its codec takes.
- On the native route the served fMP4 keeps the source's spherical side data, so AVKit may read the projection itself ([api › Projection](api.md#projection)).

### Files with broken timestamps or bitstreams

Some files carry timestamps or bitstreams that a player would show wrongly. The engine repairs these shapes at the demuxer or muxer; the host does nothing. Each repair is fail-closed: a file that does not match the shape exactly is delivered as written.

| What is wrong with the file | What the engine does | Cost | Detail |
| --- | --- | --- | --- |
| MP4 with no composition offsets (`ctts`) while the H.264 or HEVC bitstream reorders pictures, so every sample reports `PTS == DTS` (#409, #699) | Rebuilds presentation times from the picture order count in the slice headers (`H264CompositionOffsetRepair`) | None, hardware decode stays | [architecture › MP4 without composition offsets](architecture-native.md#mp4-without-composition-offsets) |
| The same, from a writer that also pushes timestamps to keep them monotonic | The same repair, with the frame step taken from the stream's rate and VUI timing | None | [architecture › Writers that push timestamps](architecture-native.md#writers-that-push-timestamps-to-keep-them-monotonic) |
| The same, when the first sample opens with a unit that only looks like an IDR slice (seen in a recording by VLC 2.0.3, AE#1387) | The same repair: the demuxer drops the unit, and the stated rate is also compared with the unrounded average | None | [architecture › A first sample with a damaged unit](architecture-native.md#a-first-sample-with-a-damaged-unit) |
| The same, on H.264 with a changing decode cadence | Assigns the file's own timestamp slots by display rank | None | [architecture › H.264 with a changing decode cadence](architecture-native.md#h264-with-a-changing-decode-cadence) |
| Matroska whose presentation slots are in coding order (#511) | Moves each slot to the picture whose display rank owns it (`H264MatroskaSlotPermutation`) | None | [architecture › Matroska with presentation slots in coding order](architecture-native.md#matroska-with-presentation-slots-in-coding-order) |
| MP4 whose composition offsets are missing only in later regions (judder after a seek) | Streams the same slot repair per sequence | None | [architecture › MP4 with composition offsets missing only in later regions](architecture-native.md#mp4-with-composition-offsets-missing-only-in-later-regions), [regression and reproduction](notes/partial-composition-regression.md) |
| H.264 VOD whose parameter sets change mid-file (audio, no picture) | Moves the session to the software path | Software decode | [Below](#h264-vod-with-changing-parameter-sets) |
| H.264 in `avcC` framing whose keyframe sample opens with a unit that only looks like an IDR slice, so Apple's decoder drops the keyframe and the picture stays black until the next one (AE#1388) | Drops the unit in the demuxer when the real IDR slice follows it | None | [architecture › A first sample with a damaged unit](architecture-native.md#a-first-sample-with-a-damaged-unit) |
| A video sample whose NAL chain overruns it, or confirmed HEVC with an incomplete two-byte NAL header (AE#561, #960) | Cuts an overlong chain at its last complete NAL; removes incomplete HEVC headers while preserving valid NALs, dropping a sample with no complete header. A CoreMedia refusal that still happens rebuilds the session on the software path, once | None, or software decode | [architecture › A video sample whose NAL chain overruns it](architecture-native.md#a-video-sample-whose-nal-chain-overruns-it) |
| HEVC coded 3840x2176 and cropped to 2160 by a conformance window, on tvOS. An Apple TV (AppleTV18,1, tvOS 27.2.1) restarts when its hardware decoder gets this SPS | On AppleTV18 and later, sets the window's offsets to zero in the init segment and in the in-band SPS of every sample, and crops the 16 padding lines with a `clap` box instead (`HEVCConformanceCrop`). Older models keep the window | None, hardware decode stays | [Below](#hevc-coded-3840x2176-and-cropped-to-2160) |
| HDR (PQ, HLG or Dolby Vision) whose MP4 crops the picture with a `clap` box, such as a 2.40:1 film stored as 3840x2160 with a `clap` of 3840x1600. AVFoundation squeezes the whole frame into the `clap` instead of cropping | Leaves the crop out of the init segment, so the full frame plays with its bars (`MP4SegmentMuxer.dropsSourceCleanAperture`). SDR, and a crop of 16 lines or less, keeps the `clap` | Black bars show that the `clap` would have hidden | [Below](#hdr-with-a-clap-crop) |
| Constant-rate Matroska on the software path (AE#1466). Its whole-millisecond timestamps make a 23.976 fps film step 41 and 42 ms | Shows each frame at its exact time, at most 1 ms earlier than the file says | None | [architecture › Even frame times](architecture-software.md#even-frame-times) |
| 24p film stamped with 2:3 pulldown times, 50 and 33 ms per frame (Sodalite#236) | Puts each frame on its 24p slot on the native route (`PulldownCadenceRetimer`) | None | [architecture › 2:3 pulldown timing on 24p film](architecture-native.md#23-pulldown-timing-on-24p-film) |
| Dolby Vision where some frames carry no RPU (a remux that lost the RPU and enhancement layer on 11 of every 24 frames). Apple's DV decoder drops such a frame and every frame that references it, so the picture moved once a second | Appends the last RPU seen to each frame without one, after the Profile 7 conversion (`DoviRpuGapFiller`). Frames before the first RPU, and from a keyframe without one on, are left alone | None, the stream stays Dolby Vision. A frame right after a cut can carry the previous frame's trims | [Below](#dolby-vision-frames-without-an-rpu) |
| A Dolby Vision Profile 7 or 8 record over a stream that carries no RPU at all (a remux that dropped the RPU and enhancement layer but kept the container's record, AE#1310). Served as Dolby Vision, AVPlayer never presents a frame | Peeks the first video packets at load. When eight go by without an RPU, the session plays the base layer, the same route as `dolbyVisionHandling = .baseLayerOnly` | None, the peeked packets go to playback. A genuine source stops at its first packet | [Below](#a-dolby-vision-record-with-no-rpu-in-the-stream) |
| Matroska cut out of a longer file with its timestamps kept, where ffmpeg wrote the Duration as the end timestamp (a 15.8 s clip starting at 3904.5 s declares 3920.3 s). mkvmerge writes the span for the same cut, and the header cannot tell the two apart (AE#1236) | Reads the end from the Cues: when the last indexed keyframe lies at or just before the declared value and far short of start plus declared, `duration` is the declared value minus the start. The start has to exceed 30 s (or two of the largest Cue gaps), since the two readings differ by exactly the start. The native route decides after its cue prewarm, the software and audio hosts load the Cues first with one seek to the content start. When the Cues cannot decide (a clip of one GOP has one keyframe, a file muxed to a pipe has no Cues), the last Cluster's timestamp does: a last block at most 10 s before the declared value is the end timestamp, one past it is the span. Chapters take their last end from the corrected duration | One seek on the software and audio hosts for a Matroska file that starts past 30 s and declares more than its start, none otherwise. A read of at most 8 MiB from the end of the file only when the Cues left it open | |
| Matroska without Cues, or with Cues that stop early (AE#1320). A resume or seek read the file from its head up to the target | Finds the place by the timestamps of the Clusters, in a few reads | A start in the middle takes a few seconds longer than with Cues. Segments are cut on a fixed grid | [architecture › Segment plan](architecture-native.md#segment-plan) |
| A declared frame rate that is not a standard rate (mkvmerge writes the first frame's duration, so such a file declares 20 fps) | Measures the rate on an MP4's sample table without reading packets, or on the head packets for any other container and for an MP4 with fewer than 48 indexed frames, and uses that (23.976 here) for the display switch, the master's `FRAME-RATE` and the frame grid | None | |

On the pulldown clip, 587 of 606 frame steps came out at exactly 41.7 ms, where every step had been 50 or 33. Content that is not film (true 30p or 60p, constant-rate stretches) is untouched.

#### HEVC coded 3840x2176 and cropped to 2160

**The problem.** Some encoders pad a 2160-line picture to 2176 lines and crop the 16 extra lines with the SPS conformance window. On an Apple TV (AppleTV18,1, tvOS 27.2.1) the hardware decoder takes such a stream and the device restarts within about 160 ms of the first frame. An iPhone plays the same segments. The software path plays them on the Apple TV.

**What was measured.** One variable was changed at a time on the device. The same pictures play once the window's offsets are zero. An ordinary x265 encode restarts the device as soon as it carries this window. The level, the HRD parameters, the timing SEI, the access unit delimiters and the coding tools make no difference.

**What happens.** On tvOS the muxer rewrites the SPS so the window's four offsets are zero. This covers the configuration record in the init segment (an `hvcC` record or Annex-B parameter sets) and the in-band SPS of every sample, Annex-B or length-prefixed (an `hev1` or Matroska source).

Without the window the decoder hands out all 2176 lines. So the sample entry states the coded height, and a `clap` box (clean aperture, the container's own crop) of 3840x2160 hides the 16 padding lines. The device played this combination in the same test series.

The `clap` carries a vertical offset of +8, not the -8 the spec asks for. tvOS applies that offset with the opposite sign to the spec and to macOS. Measured on an Apple TV (AppleTV14,1) with a test pattern, over HLS and from an MP4: -8 shows lines 16 to 2175, so 16 lines of picture go missing at the top and 16 padding lines show at the bottom. +8 shows exactly lines 0 to 2159. The same file would sit 16 lines low on macOS, which is another reason the repair stays on tvOS.

**Only the restarting generation gets it.** The `clap` is not a full stand-in for the window. With PQ HDR, tvOS does not crop the picture at all. It squeezes all 2176 lines into the 2160-line aperture, so the padding shows at the bottom, whatever the sign of the offset. A model that plays the window correctly is better off keeping it.

Measured on an Apple TV (AppleTV14,1, tvOS 27.2) over HLS fMP4, with marker rows at the top, at the bottom and in the 16 padding lines:

| Stream | Conformance window | `clap` -8 | `clap` +8 | Neither |
|---|---|---|---|---|
| SDR | Lines 0 to 2159 | Lines 16 to 2175 | Lines 0 to 2159 | All 2176 lines, scaled, with thin side bars |
| PQ HDR10 (with and without the HDR mode switch) | Lines 0 to 2159 | All 2176 lines squeezed | All 2176 lines squeezed | All 2176 lines, scaled, with thin side bars |

A 10-bit SDR file with +8 shows lines 0 to 2159 as well, so the PQ transfer is what changes it, not the bit depth.

So the muxer clears the window only on AppleTV18 and later (`HEVCConformanceCrop.modelNeedsCropFreeSPS`, read from `uname`). An AppleTV14,1 and older models keep the window, as before 7.69.0. A simulator keeps it too. PQ HDR of this geometry is untested on an AppleTV18,1. There it either restarts with the window or shows the padding with the `clap`, and the engine accepts the padding (AE#1094).

The repair is fail-closed. Only a 4:2:0 base-layer SPS of exactly 3840x2176 with a bottom crop of 16 lines and no other crop is rewritten. Other platforms keep the window, since only the Apple TV failed on it.

#### HDR with a clap crop

**The problem.** Some MP4 files store a wide film at full 16:9 size and crop the black bars with a `clap` box. One such file is a Dolby Vision Profile 20 rip: 3840x2160 coded, PQ, with a `clap` of 3840x1600 that cuts 280 lines at the top and at the bottom. Played through the engine on an iPad Pro it came out squeezed vertically. The Files app played the same file right.

**Why.** FFmpeg reads the `clap` into the stream's crop side data, and the remux used to copy it into the HLS init segment, where it became a `clap` again. For PQ, AVFoundation does not crop to a `clap`. It scales every coded line into the aperture, so 2160 lines landed in 1600. The Apple TV does the same with the 2176-line padding crop (see [above](#hevc-coded-3840x2176-and-cropped-to-2160)).

**What happens.** For a PQ, HLG or Dolby Vision stream the muxer drops the source crop before the init segment is written, and logs `HDR source crop left out of the init segment`. Dolby Vision is read from the source, so a route that serves the base layer without its DV record counts too. The picture then plays at its real shape with the bars the `clap` would have hidden. A host that zooms to the picture area still finds the film inside them. SDR keeps the `clap`, which AVFoundation crops correctly. HLG was not measured and is treated like PQ, since a wrong guess costs visible bars, not a squeezed picture.

A crop of at most 16 lines and 16 columns keeps its `clap`. Such a crop hides padding or a few garbage lines, and squeezing it is invisible while showing those lines is not.

#### Dolby Vision frames without an RPU

**The problem.** Every Dolby Vision frame should carry an RPU (the per-frame Dolby Vision metadata). A UHD Blu-ray remux reported in Discord had none on 11 of every 24 frames, in the same pattern in every GOP, and its enhancement layer was missing on the same frames. On the native route Apple's decoder dropped those frames and every frame that references them. Only each GOP's keyframe got through, once a second. The base layer alone played at full rate.

**What was measured.** `aetherctl play --present-times` on macOS, 30 s from the start of the file. With the gaps: 28 frames, every gap 1.001 s (the GOP length). The same stream converted to Profile 8.1 with every gap filled by the previous RPU: 693 to 696 frames, the full 24 per second.

**What happens.** For an HEVC source with a Dolby Vision record that the output keeps, the producer remembers the last RPU it wrote and appends it to every frame that arrives without one. This runs after the Profile 7 to 8.1 conversion, so the carried RPU is already the converted one. Frames before the first RPU are left as they are, and so is everything from a keyframe that arrives without an RPU. Such a keyframe starts a part that is not Dolby Vision (a spliced HDR10 or SDR part), and a stale RPU would reshape it. A seek starts carrying afresh from the first RPU after the landing, and a source served as its base layer is not touched. A P7 RPU that libdovi refuses is dropped, and that frame then carries the previous RPU too.

The first fill writes one `[HLSSegmentProducer] Dolby Vision frame without an RPU` log line, and the `pump finished` line counts the filled frames (`rpuGapFills=`), so a log tells a stray gap from a systematic one.

**The trade-off.** A filled frame shows its neighbour's metadata. Inside a shot that is the same grade. On the frame right after a cut it can be the previous shot's trims for one frame, which is far less visible than a picture that stands still.

#### A Dolby Vision record with no RPU in the stream

**The problem.** Some remuxes drop the RPU and the enhancement layer from every frame but keep the container's Dolby Vision record. The stream is plain HDR10, while the record still says Profile 7 or 8. Served as Dolby Vision (a Profile 7 converted to 8.1, or an 8.1 as it is), the init segment carries a `dvvC` box and AVPlayer's Dolby Vision decoder shows nothing. The clock runs and no frame ever becomes ready. AE#1310 reported it from an Apple TV 4K (1st generation), and it reproduces on the Mac.

**What was measured.** `aetherctl play --surface --present-times`, 12 s of a Profile 7 excerpt whose NAL types 62 and 63 (the RPU and the enhancement layer) were filtered out with `ffmpeg -bsf:v filter_units=remove_types=62|63`. Before: 0 frames. After: 258 frames. The unfiltered excerpt keeps its Dolby Vision route (`SUPPLEMENTAL-CODECS="dvh1.08.06/db1p"`) and plays at the full rate either way.

**What happens.** At load, for an HEVC source whose record has a base layer to show (Profile 7, 8, or a Profile 5 record over a VUI that names an HDR YCbCr base), the engine peeks the first video packets of its own probe. Peeked packets stay queued, so playback reads the same packets and nothing seeks. The first RPU ends the check. When eight video packets go by without one, the session plays under `.baseLayerOnly`: plain `hvc1`, the record stripped, no SUPPLEMENTAL-CODECS, no Profile 7 conversion, and the display mode of the base layer (HDR10, or HLG for Profile 8.4). `sessionDolbyVisionHandling` reports `.baseLayerOnly`, and the log says:

```
[AetherEngine] AE#1310: DV Profile 7 record, but the first 8 video packets carry no RPU; presenting the base layer
```

Each packet is walked in the framing the config record names and, if that finds nothing, in the other one. A record and its packets can disagree (#365), and a walk in the wrong framing would miss a real RPU. The peek holds at most 4096 packets and 32 MiB, which leaves room for TrueHD: in Matroska it arrives as about 1100 packets a second, some 370 of them around the first eight video packets.

A head that ends before eight video packets (a very short file, a read error, a ceiling) is no evidence, and the record stands. Live sources and sources whose layers the demuxer assembles itself (UHD Blu-ray, dual-track files) are not checked.

**Why eight.** A genuine stream has an RPU on every frame. The remux in the section above, which lost it on 11 of every 24 frames, never missed more than four in a row, and its keyframes always had one.

#### H.264 VOD with changing parameter sets

**The problem.** A length-prefixed H.264 file can keep its original `avcC` (the stream's config record) while later samples carry different SPS/PPS, including a resolution change under the same parameter-set IDs. Native HLS can then play audio without showing video, also after seeking or reopening at that position.

**Detection.** Before the producer writes an IDR (a keyframe) into the native segment, it checks the parameter sets that IDR actually references. Repeated sets, and announcements that no IDR uses, do not change the route. Only the part of the SPS a decoder session is built from counts (`H264SPS.decoderSignature`: profile, chroma format and bit depth, frame numbering and picture order, reference frames, size and cropping). A new PPS, VUI or level keeps the native route, because the native decoder takes those in band. On macOS such a change played through natively in every arm, while a profile or resolution change froze the picture.

**What happens.** In automatic mode, with `escalatesToSoftwarePath` enabled, a confirmed mismatch hands the session to the software path through the existing native-to-software takeover. The software decoder accepts the changing frame size, and the rebuild keeps the requested seek or resume position and the session transport. This can buffer briefly and costs CPU for software decoding. The native-only features described elsewhere on this page are not available on that route.

An explicit decode-path choice and disabled escalation are honored; the load then fails with an error when the native initialization cannot serve the source. Live Annex-B configuration rotation is unchanged.

## HDR routing

| Source | Wrapper signaling |
| --- | --- |
| H.264, HEVC (SDR) | BT.709 |
| HEVC Main10 (HDR10) | BT.2020 / PQ |
| HEVC Main10 (HDR10+) | BT.2020 / PQ + per-frame ST 2094-40 SEI stream-copied |
| HEVC Main10 (DV P5) | `dvh1` track type (DV-only, IPT-PQ base; forced even on SDR panels) |
| HEVC Main10 (DV P8.1 / P8.4 / P7) | `hvc1` primary + `dvvC` box (P7 converted to 8.1 first), DV engaged via `SUPPLEMENTAL-CODECS` on DV panels. Elsewhere the HDR10 / HLG base, with the RPU applied where AVPlayer converts it (a tvOS panel in SDR, a Mac); a tvOS panel without DV that presents HDR shows the base layer (AE#1018) |
| HEVC Main10 (HLG) | BT.2020 / HLG |
| HEVC / H.264 with a BT.2020 SDR VUI and an alternative-transfer SEI naming HLG | BT.2020 / HLG (AE#839) |
| AV1 HDR | BT.2020 / PQ |
| 10-bit stream with no colour description, `untaggedVideoColor = .hdr10` / `.hlg` | BT.2020 / PQ or BT.2020 / HLG (AE#1103). Without the option it is SDR, BT.709 |

Broadcast HLG (BBC iPlayer, UK DVB-T2 UHD) names HLG only in the `alternative_transfer_characteristics` SEI. Its VUI keeps a backward-compatible transfer (BT.709, BT.2020 10 or 12 bit, or unspecified) over BT.2020 primaries, so an SDR set still shows a picture. The demuxer reads the first video packets (at most 8) for that SEI. When it names HLG, the stream is marked HLG for every later reader: format detection, display criteria, `VIDEO-RANGE`, the muxer's `colr` and `probe(url:)` (AE#839).

A stream with no colour description at all cannot be told from SDR, so it plays as BT.709 (AE#654). The one exception is an untagged standard-definition stream, which is read as BT.601 (see below). A host that knows such a stream is HDR sets `LoadOptions.untaggedVideoColor` (AE#1103). The demuxer then marks the stream the same way as the HLG case above, so every later reader agrees. It only touches a stream of at least 10 bit that declares none of primaries, transfer and matrix and is not Dolby Vision. Details: [api › `untaggedVideoColor`](api.md#untaggedvideocolor).

By default AetherEngine does not tone-map (convert HDR to SDR, or to a dimmer display) on the host. It tells the system "this is BT.2020 PQ" (or DV, or HLG) through the HLS-fMP4 sample description. AVPlayer and the system compositor then map HDR to SDR as the connected display needs. tvOS / iOS pick the right path.

**On the software host** there is no HLS sample description, so the same signal travels on each decoded frame. Both decoders (libavcodec and VideoToolbox) attach the colour primaries, transfer (PQ, HLG) and matrix to every pixel buffer. An SDR frame also carries the colour space of its tags, so it draws as on the native route ([VideoToolbox output metadata](architecture-software.md#videotoolbox-output-metadata)). HDR10+ metadata goes out per frame as `kCMSampleAttachmentKey_HDR10PlusPerFrameData`. So an AV1 or VP9 HDR10 or HDR10+ source keeps its HDR and its dynamic metadata off the native route too. `videoFormat` moves to `.hdr10Plus` on the first frame that carries it.

**Untagged standard definition is BT.601.** A stream under 1280 wide and at most 576 high that declares neither primaries nor matrix is marked BT.601 by the demuxer, in `codecpar`, like `untaggedVideoColor` above. That is how broadcast and DVD SD is made, and how mpv, swscale and TV sets read it. Read as BT.709, an untagged 720x576 MPEG-2 film showed a colour cast against its source (Cb -5.6, Cr -7.3).

- The matrix is BT.601. The primaries follow mpv: EBU primaries at 576 lines, SMPTE-C at 480 and 486 lines, and BT.709 primaries at any other size, since a 640x360 web video is not a broadcast picture. The curve is BT.601's, which CoreVideo tags as BT.709.
- The mark is on the stream, so every route that demuxes the file reads the same tags: the native route (the muxer's `colr`), the software host's VideoToolbox and libavcodec decoders, and stills. The probe-free remote-HLS bypass (`nativeRemoteHLS`) never opens a demuxer, so there AVPlayer reads the stream itself and an untagged SD stream stays BT.709.
- Left alone: a stream that declares its primaries or its matrix, one that declares a PQ or HLG transfer, an RGB picture, Dolby Vision (a record, or an RPU in the first packets), and every larger stream.
- A host's `untaggedVideoColor` takes precedence: a 10-bit untagged SD stream with that option set is marked HDR, not BT.601. Side readers (subtitles, attachments) open without stream info and skip the guess.
- The guess is made once, from the size at open. A stream that later switches to an untagged HD picture keeps the BT.601 tags for the rest of the session.
- The still extractor opens without the host's `untaggedVideoColor`. For an untagged SD stream the host marks HDR, stills therefore show BT.601 while playback shows HDR.

**A standard system with no transfer gets that system's curve.** Many x264 Blu-ray encodes declare BT.709 primaries and matrix and leave the transfer out (`--colorprim bt709 --colormatrix bt709`, no `--transfer`). AVPlayer picks its own curve for such a track and draws it brighter: in QuickTime the median luma read 117 against 105 with the transfer tagged, and 19% of the pixels sat at 215 or above against 15% (AE#1263). The demuxer therefore writes the curve into `codecpar`, the same way as the SD guess, so the muxer's `colr` carries it.

- BT.709 primaries or matrix get the BT.709 curve. EBU or SMPTE-C (BT.601) get the BT.601 curve, which CoreVideo tags as BT.709.
- Only the transfer is written. A side the stream left out stays out, because SD tagged with BT.709 primaries alone can still be BT.601-coded, and the player's pick by size is right for it.
- Left alone: a declared transfer, any other system (BT.2020 included, so the HDR checks still see the gap), a stream with no tags at all (the SD guess and AE#654 above cover it), an RGB picture and Dolby Vision. It runs after the HLG check and the host's `untaggedVideoColor`.
- Like the SD guess, it does not reach the remote-HLS bypass, which opens no demuxer.

### Tone map to the display's peak

`LoadOptions.videoProcessing` (#957, opt-in) maps an HDR10 title brighter than the display to the display's peak itself, with BT.2390, instead of leaving it to the television. The title then plays on the software host.

- Taken only for HDR10 (PQ) with a declared mastering display or MaxCLL whose peak is above `targetPeakNits`, on a display that takes HDR10.
- Dolby Vision, HDR10+, HLG and SDR keep their usual route.
- Each frame goes out with HDR10 metadata that says the target, so the television does not tone map it a second time.

Details and costs: [api › `videoProcessing`](api.md#videoprocessing).

### When an HDR master is served

An HDR master playlist is only served when the panel is ready for it. Otherwise the engine serves the bare media playlist (media-direct).

| Platform | Ready means |
| --- | --- |
| tvOS | The external panel is already in HDR mode, or Match Dynamic Range is on. An SDR-parked panel rejects an HDR master with `-11848`. |
| iOS | The built-in panel engages EDR on demand with no display mode switch, so `AVPlayer.eligibleForHDRPlayback` counts as readiness. SDR-only devices read ineligible and stay media-direct. |
| macOS | Same as iOS for readiness. See [the macOS capability table](#macos-capability-table) below. |

`DisplayCriteriaController` sends the HDMI content-frame-rate and dynamic-range hint through `AVDisplayManager` before the first segment is fetched. So the TV's handshake is already under way by the time `AVPlayer` is ready to render. (For why this ordering is mandatory on tvOS, see [guide › tvOS host setup](guide.md#tvos-host-setup).)

**Frame rate is required (#130).** An HDR master also needs a known source frame rate. When AVPlayer parses the master, it drops a `VIDEO-RANGE=PQ`/`HLG` variant that has no `FRAME-RATE` attribute, and fails the item with `-1002` without ever fetching the media playlist. (SDR variants are accepted without it.) The manifest frame rate comes from the probe's `avg_frame_rate`, with `r_frame_rate` as the fallback. A source where both are unset (some live MPEG-TS ingests) goes media-direct instead of serving a master AVPlayer would provably reject.

**48p is asked for as 60 Hz.** An Apple TV has no 48 Hz mode for Match Frame Rate, [Apple lists 24, 25, 30, 50 and 60](https://support.apple.com/102277). A request for 48 Hz is not rounded, tvOS starts no switch at all, and the HDR half of the request is lost with it. So the engine asks for 59.94 Hz for a 47.952 fps title and for 60 Hz for a 48 fps one.

- Measured before the change: an HDR10 film at 47.952 fps stayed on 50 Hz SDR, on an Apple TV 4K (3rd generation, tvOS 27.3.1) that does switch for 23.976 fps titles.
- Every frame is shown, and one in four stays for two refreshes, so motion is slightly less even than at a true 48 Hz.
- The published rates do not change: `SourceProbe.videoFrameRate` reads 48, `sourceVideoFrameRate` the exact rate.
- This covers the criteria the engine writes. With `displayCriteriaOwner = .avKit` or a host as the writer, the engine has no say in the rate.
- Not yet checked on a TV with the new rate.

#### Per-mode capability table

The per-mode capability split (HDR10, HLG, Dolby Vision) still comes from `AVPlayer.availableHDRModes`. The 26 SDKs deprecate it in favour of the eligibility Bool but ship no per-mode replacement. Dolby Vision support needs exactly that split (the AV1 Dolby Vision packaging is gated on it, for one). So the engine keeps the deprecated read until Apple removes it.

- **The table may only ADD a mode, never subtract one (since 6.82.0).** `supportsHDR10` and `supportsHLG` take `eligibleForHDRPlayback` as their floor, because the table under-reports HLG over HDMI. Measured on a Samsung whose EDID advertises Hybrid Log-Gamma and which plays HLG in the TV's own player, connected straight to an Apple TV: the table reported `.hlg` absent. A second Apple TV on a different Samsung agreed. An iPhone 17 Pro on its built-in panel reported it present. So the absence is about the HDMI path, not the panel (AE#459).
- **That floor matters for one source.** `effectiveVideoFormat` guards on Dolby Vision, so `supportsHLG` is consulted only for a DV Profile 8.4. Without the floor, that source resolved to SDR on such a display while the manifest served `VIDEO-RANGE=HLG`. A plain HLG title was never clamped.
- **Dolby Vision is left on the table alone.** There it is measured correct in both directions (`false` on a Samsung without it, `true` on an iPhone 17 Pro the same day).

#### macOS capability table

The per-mode read does not exist on macOS at all (`API_UNAVAILABLE(macos)`). The Mac table is derived from eligibility for HDR10 and HLG, and leaves Dolby Vision unclaimed: eligibility proves EDR, not that AVFoundation will accept a DV variant on this display.

A host that knows the hardware claims Dolby Vision with `LoadOptions.panelPresentsDolbyVision`. For the failures AVPlayer reports as an item failure, a wrong claim costs one in-place fallback to the media playlist, not the item (AE#493).

The claim does not pick the packaging of a Profile 5, 8.1 or 8.4 source. 6.72.0 gave the non-DV branch its `dvcC` back and 6.73.0 its `SUPPLEMENTAL-CODECS`, so those three serve byte-identical manifests and segments with and without the claim. Profile 7 joined the three once it was converted on every display. What the claim changes is the published `videoFormat`, the criteria request and the HDR readiness that rides along. AV1 Dolby Vision is still gated on the claim.

On tvOS that leaves a gap. The `-15628` that an HDR10-only panel showed on the DV packaging in May 2026 (AE#4) is a stall, not an item failure. That packaging now reaches the panel with or without the claim, and the stall did not reproduce on tvOS 26.6. On tvOS, DV composition on a panel without Dolby Vision is what `forceDolbyVisionOnNonDVDisplay` is for (AE#455).

#### Label upgrade from the item (macOS, AE#515)

The label can also be taken back from the item itself, where the platform has no capability table to clamp it against.

A Dolby Vision source on macOS resolves to `.hdr10`, because `supportsDolbyVision` cannot be claimed there without a host assertion. Yet AVFoundation plays the `dvh1` sample entry the engine served anyway. Measured with the assertion off on a 16" XDR: a Profile 5 and a Profile 8.1 grade of Dolby's reference content both strobe. So the RPU (the per-frame Dolby Vision metadata) reaches the pixels with no claim set anywhere, and the clamp changed nothing but the label.

The label is upgraded from `.hdr10` or `.hdr10Plus` to `.dolbyVision` at `readyToPlay` when the probe says the source is Dolby Vision and one of two pieces of evidence is there:

- the item's sample entry reads `dvh1` / `dvhe` (Profile 5), or
- the engine served a Dolby Vision record in `init.mp4`. That covers Profile 8.1 and Profile 7 served as 8.1, whose items report `hvc1`. A source served as its base layer, Profile 8.2 and AV1 carry no such record.

It is an upgrade and not a mirror of what AVFoundation parsed, for two reasons:

- An `.sdr` label is the clamp being right about a display presenting no HDR at all.
- On tvOS and iOS the per-mode table answers the capability question, so the label follows it rather than a sample entry that a Profile 5 master carries on every panel.

Profile 8.1 reports `hvc1` with the DV configuration alongside it, so the item alone never said Dolby Vision. It composes on a Mac all the same (the measurement above), so the served record is the evidence there. Until Sodalite#268 it kept `.hdr10`, and a Mac badged every streaming-grade Dolby Vision title HDR10 while other players on the same Mac said Dolby Vision.

A source can carry HDR10+ next to its Dolby Vision metadata. On a Mac such a session reads Dolby Vision too. The engine finds the HDR10+ while it packages the first segments, so the label may read `.hdr10Plus` for a moment and moves to `.dolbyVision` at `readyToPlay`. An HDR10+ payload found later does not move it back.

### What the display gets: `dynamicRangeState` (AE#1227)

`dynamicRangeState` says which dynamic range the mounted route puts on the display. A host uses it for anything drawn over the picture that has to match it, such as subtitle brightness. `videoFormat` cannot answer that question for two reasons:

- On tvOS it reads `.sdr` until the panel proves HDR. With Match Dynamic Range that can take a while, or never happen, while an HDR master is already playing.
- It is the format clamp, not the route. A Dolby Vision Profile 8.2 reads `.dolbyVision` or `.hdr10` there, but the route strips its record and serves the Rec.709 base as plain `hvc1`.

The value is a `VideoDynamicRangeState` with two cases:

- `.confirmed(format)`: what the display presents.
- `.unconfirmedSent(format)`: an HDR or Dolby Vision master sent to a tvOS panel that has not proven HDR yet. It moves to `.confirmed` once the panel answers.

`videoFormat` on the value reads the format either case carries. Idle, audio-only, stop, the start of a load and any failure read `.confirmed(.sdr)`.

**The format is the route's.**

| Source | Reads |
| --- | --- |
| Dolby Vision Profile 8.2 | `.sdr` on every display |
| Profile 7, 8.1, 8.4 under `.baseLayerOnly`, or on a display without Dolby Vision | the base layer, `.hdr10` or `.hlg` |
| Profile 8.1, 8.4, a converted 7, AV1 10.1 / 10.4 after a fallback off the primary master | the base layer. Only the primary master carries the `SUPPLEMENTAL-CODECS` brand that engages Dolby Vision, and the reduced master, the media playlist and an AirPlay receiver handed `media.m3u8` drop it |
| Genuine Profile 5 | `.dolbyVision` on a display that presents Dolby Vision, `.hdr10` on an HDR10 display without it (AVPlayer tone-maps it) |
| Software route | the decoded transfer (PQ `.hdr10`, HLG `.hlg`), `.dolbyVision` when the host attaches an RPU (HEVC 5, 7, 8.1, 8.4, AV1 10.0, 10.1, 10.4) and the display table has Dolby Vision |
| `.remoteBypass` | the item's own range. On tvOS it stays `.unconfirmedSent` unless the host asserts `panelIsInHDRMode`, since nothing on this route proves the panel took it |

The late HDR10+ upgrade and the macOS label upgrade above move it the same way they move `videoFormat`, except that the label upgrade leaves a route that fell back off the primary master at its base layer. A rebuild that applies a `dolbyVisionHandling` correction, or switches a custom disc to another title, reads the route it rebuilt.

**The panel term differs per platform.**

- iOS and macOS: a loopback session is `.confirmed` as soon as it mounts, since EDR engages on demand. A display not eligible for HDR reads `.confirmed(.sdr)`, because the route serves the media playlist and AVPlayer tone-maps. A refused master there is about the master, not the panel (AE#849), so the media fallback reads the base layer.
- tvOS and visionOS: an unproven panel serving the HDR master reads `.unconfirmedSent`. When the display refuses the master and the session falls back to the media playlist, it reads `.confirmed(.sdr)` while `videoRoute` still says `.loopback`. A panel that proved HDR (the host's `panelIsInHDRMode`, AE#887, or a playback probe that reads HDR after the fallback) reads the base layer instead. An HDR source sent media-direct to an unproven panel reads `.confirmed(.sdr)`, since no HDR was sent. The software route reads `.sdr` while the panel presents SDR.

A session-preserving rebuild (an audio switch, an AirPlay swap, a background return) keeps the published value until the new route mounts, so an overlay does not dim to SDR and back over a held HDR picture. A host `load()` always starts from `.confirmed(.sdr)`.

Two cases are not measured on a device yet. One is the move from `.unconfirmedSent` to `.confirmed` on a Match Dynamic Range panel, the other `.confirmed(.sdr)` after a refused master. The rules are pinned by `RouteDrivenDynamicRangeStateTests`, which drive the route and panel inputs directly.

### Dynamic-range switch in parallel with the start (AE#348)

On a VOD load the dynamic-range switch and the session start run side by side.

- After an HDR or Dolby Vision criteria write, the pre-flight gate starts at the write, as before. Only the master-or-media choice waits for it.
- `HLSVideoEngine.prepare()` opens the source, plans the segments, starts the local server and starts the producer cutting the first segments while the panel is still switching.
- `serve(panelIsInHDRMode:)` picks the playlist once the gate has released and the panel has been read.

AVPlayer sees nothing before that. So the routing read happens no earlier than in the serial order, and a Dolby Vision write is never followed by a decode in the middle of the switch. The cold start becomes roughly the longer of the switch and the segment production, instead of their sum. For comparison: on an Apple TV 4K with a Dolby Vision title whose first two segments took 2.0 s to cut, the serial order started playback 1.5 s after the switch had ended.

`start()` is still `prepare()` followed by `serve` with the panel state given at init. Live loads keep the serial order, since their join is timed against the edge and the overlap has not been measured there.

### HEVC CODECS string and parameter sets

**CODECS string.** For non-DV HEVC, the primary `CODECS` string comes from the source `hvcC` profile_tier_level (profile space, profile, tier, level, constraint bytes). So an 8-bit Main source is not mis-declared as Main10. The compatibility-flags element is the stored `general_profile_compatibility_flags` in REVERSE bit order, per RFC 6381 / ISO 14496-15 Annex E. A real Main10 record stores `0x20000000` and prints `hvc1.2.4...`, matching MP4Box and Dolby's own reference manifests. The device checks the declaration against the init segment, so it has to be exact.

**Out-of-band parameter sets.** Whatever the profile, the `hvcC` shipped in `init.mp4` must carry the parameter sets out of band.

- Sources authored with in-band VPS/SPS/PPS only (`hev1`, `numOfArrays = 0`, which is what `MP4Box ...:xps_inband` and the common Dolby Vision MP4 recipes produce) are normalized at load: the engine scans the head of the stream for the parameter sets and rebuilds the record.
- A record that arrives with extra non-parameter-set arrays (libx265's user-data SEI) is stripped down to VPS/SPS/PPS.
- Shipping the source record verbatim in either case leaves AVPlayer with no usable format description: it buffers the whole forward window and never renders a frame.

H.264 gets the same rebuild (#938). An `avcC` with zero SPS or zero PPS (mkvmerge writes the 7-byte `01 64 00 20 ff e0 00` for such a track) is rebuilt from the first in-band SPS and PPS. movenc does the rebuild, so the High-profile extension comes out right, and the source's NAL length size is kept. Shipped verbatim, it fails differently from HEVC and more quietly: the item reaches `readyToPlay`, the clock runs and audio plays, but no frame is ever ready for display.

### Dolby Vision signaling

For DV streams the demuxer surfaces the source's `AVDOVIDecoderConfigurationRecord` (the Dolby Vision config record). The route depends on the profile's base layer: whether it has one, and which format it is compatible with.

| Profile | Base layer | Served as |
| --- | --- | --- |
| HEVC 5 | None (IPT-PQ) | `dvh1.05.<dvLevel>`, on every display |
| HEVC 8.1 / 8.4 | HDR10 / HLG | `hvc1` + `dvh1.08` in `SUPPLEMENTAL-CODECS`, on every display |
| HEVC 7 | HDR10 + enhancement layer | Converted to 8.1 (default), curve fold, or dual-layer composition |
| HEVC 8.2, AV1 10.2 | SDR Rec.709 | Plain base layer, no Dolby Vision |
| AV1 10.0 | None | `dav1.10.<dvLevel>` |
| AV1 10.1 / 10.4 | HDR10 / HLG | `av01` + `dav1.10` in `SUPPLEMENTAL-CODECS` |
| Other HEVC with a compatible base layer | By its compatibility id | Plain `hvc1`, no Dolby Vision |
| H.264 9 | SDR Rec.709 | Plain `avc1`, the Dolby Vision record stripped (Apple has no H.264 Dolby Vision decoder) |

The AV1 rows apply on a display that takes Dolby Vision. Elsewhere AV1 plays as plain `av01` (see [AV1 Dolby Vision](#av1-dolby-vision)). HEVC Profile 8 with a compatibility id other than 1, 2 or 4 (8.6, for example) is served as 8.1. AV1 Profile 10 with an unknown id is served as 10.0. An AV1 record with any other profile fails the native load with `HLSVideoEngineError.unsupportedDVProfile`.

**Other HEVC profiles.** No Apple decoder takes them, but their base layer can be ordinary HEVC. It plays when the record says that a base layer is present and what it is compatible with.

| Compatibility id | Played as |
| --- | --- |
| 1 | HDR10 |
| 2 | What the video stream itself declares, normally SDR |
| 4 | HLG |
| Anything else, or no base layer | Refused with `unsupportedDVProfile` |

`sourceVideoFormat`, `videoFormat` and the display request all read that base layer and never Dolby Vision. `sourceDVProfile` still names the profile of the record. Where the stream declares another transfer than the record, the init segment's `colr` follows the record. Played so far is one file, Profile 2 with id 4, on an Apple TV 4K and a Mac (PR #1539).

#### Profile 5

Profile 5 (DV-only, IPT-PQ, no base layer) emits a bare `dvh1.05.<dvLevel>` codec tag in the primary `CODECS` attribute, with the `dvcC` box preserved.

`dvh1` is forced even on non-DV panels. AVPlayer's system DV decoder tone-maps IPT-PQ internally; without `dvh1` the IPT chroma is read as YCbCr and shows a green / purple cast. P5 has no routing special case. It follows the normal HDR rule: a master on a panel ready for HDR (where the system's DV decoder tone-maps it, also on an HDR10 panel), and the media playlist on an SDR route.

#### Profiles 8.1 and 8.4

Profiles 8.1 / 8.4 (HDR10- / HLG-compatible base) emit `hvc1.2.4.L<level>` as the primary `CODECS` tag. The muxer writes the `dvvC` box, and the variant carries `dvh1.08.<dvLevel>/db1p` (8.1) or `/db4h` (8.4) in `SUPPLEMENTAL-CODECS`. That is what makes AVKit engage DV on a display that can present it.

Both are emitted on every display, not only a DV-capable one:

- The pairing is what the authoring spec asks for.
- It lets a client that does not know `dvh1` read the base layer instead of failing, and the loopback master reaches AirPlay receivers that are exactly that client.
- It makes AVPlayer put the RPU on the pixels wherever it has to convert the base layer, which on tvOS is every HDR source while the panel is not in HDR mode.

Older releases stripped it, because of an `-11868` measured on tvOS 26.0 that does not reproduce on 26.6. On a panel that is already in HDR, the base layer plays as plain HDR10 / HLG either way (AE#493).

#### Profile 8.1 on a non-DV display: `forceDolbyVisionOnNonDVDisplay`

With `LoadOptions.forceDolbyVisionOnNonDVDisplay` (experimental, default off, AE#455), Profile 8.1 on a non-DV display is served the way Profile 5 is: `dvh1` sample entry, the container `dvcC` rewritten to profile 5 / compatibility 0, `CODECS="dvh1.05.<dvLevel>"`, no supplemental.

- **What it buys.** AVPlayer then runs its own Dolby Vision composition and applies the per-frame RPU to the pixels before they leave the device. The default route gives the panel one static HDR10 grade.
- **Why it works.** The bitstream never changes, only the container's claim about it. A Profile 8.1 RPU already carries the mapping out of its own HDR10 base layer, so the composer does not need the container to describe that layer.
- **Why it is experimental.** This is not what the profile field means. A decoder that read the base layer's colorimetry from the profile rather than from the RPU would decode IPT out of YCbCr: the green / violet cast of #4 and #176.
- **Scope.** Profile 8.1, and Profile 7 once converted to it. Profile 8.4's base layer is HLG, and a profile-5 `dvcC` over an HLG `colr` is a container that contradicts itself.
- **HDR10+ in the same file.** The forced route gives up the HDR10+ a Profile 8.1 base layer may carry, because the panel then receives composed HDR10. With `LoadOptions.preferHDR10PlusOverForcedDolbyVision`, the load checks the head of the video stream first, and a source with HDR10+ keeps the default route, so an HDR10+ panel gets it (Sodalite#245). With `hdr10PlusHandling = .strip` there is no HDR10+ to keep, so the scan is skipped and the forced route stands.

#### Base layer only: `dolbyVisionHandling = .baseLayerOnly`

With `LoadOptions.dolbyVisionHandling = .baseLayerOnly`, any profile with a presentable base layer is served as that base layer alone, on every display: plain `hvc1` / `av01` sample entry, the `dvcC` stripped, no supplemental, no Profile 7 conversion, and HDR10 / HLG display criteria rather than `dvh1`. The RPU NAL units stay in the samples and are ignored.

**Why it is a host option and not a routing decision.** The case it exists for cannot be told from the container. It is a remux whose container record claims Profile 5, over a bitstream:

- whose VUI declares BT.2020 YCbCr PQ,
- whose RPU carries the NLQ and residual fields only Profile 7 has, with the identity as its mapping,
- whose base layer is plain HDR10 with its own static metadata.

Served as `dvh1.05`, the decoder reads YCbCr as IPT and the picture is green / violet. Served as its base layer, it is the HDR10 that every player ignoring the record shows. On the default route the engine logs the contradiction (`DV Profile 5 record over a BT.2020 YCbCr VUI`) so a host knows to offer the option.

**What is admitted:**

- HEVC Profile 7 / 8.1 / 8.4 and AV1 Profile 10.1 / 10.4, whose record names the base.
- A Profile 5 / AV1 10.0 record whose VUI names one (`matrix_coeffs` BT.2020 with a PQ or HLG transfer). A genuine Profile 5 leaves both unspecified, IPT having no VUI code point.

A Profile 5 whose VUI is unspecified has no base layer to present and keeps its route.

**Profile 7 only.** `dolbyVisionHandling = .baseLayerOnlyForProfile7` (AE#1157) serves a Profile 7 source as its base layer and leaves every other profile on the default route. The load resolves it after the open, against the profile the session routes as (a #532-corrected Profile 5 counts as 7, on a VOD URL source where that check runs), so it needs no probe ahead of the load. `AetherEngine.sessionDolbyVisionHandling` reads the outcome.

#### A Profile 5 record its own RPU contradicts (#532)

Such a source is served as what its RPU says, on every display, with no option to set.

**When it applies.** A remux whose container record claims Profile 5 over a bitstream whose VUI declares BT.2020 YCbCr with a PQ or HLG transfer states its own contradiction: IPT-PQ-c2 has no VUI code point, so a genuine Profile 5 leaves `matrix_coeffs` and `transfer_characteristics` unspecified.

**What happens.** For that pairing, and only for it, the engine reads the first `unspec62` RPU and takes libdovi's `guessed_profile` over the record. This is proof rather than a heuristic, because a Profile 5 RPU cannot carry a residual or an NLQ.

- An RPU that reads 7 takes the Profile 7 route below.
- An RPU that reads 8 takes the Profile 8.1 route and its compatibility rewrite, so the served container carries the record the source should have had.
- An RPU that agrees with the record, an RPU that cannot be read, and every source outside that pairing read no packets at all and keep their route. That is what makes the audit free for a genuine Profile 5.

**Details.**

- The read is a second open on the source, because the session's probe demuxer is handed to the software path as it stands.
- `LoadOptions.dolbyVisionHandling = .baseLayerOnly` takes precedence over the correction.
- The Profile 5 software-path refusal (#176) stands down for a corrected record, whose base layer is plain HEVC.
- AV1 Profile 10.0 is not covered: its RPU rides in an ITU-T T.35 metadata OBU rather than an `unspec62` NAL, so the base-layer option remains the answer for that class.

#### A Profile 5 the container never recorded (AE#567)

Such a source is given the record it should have carried. Some Matroska releases are Profile 5 with the `BlockAdditionMapping` dropped and a VUI that says nothing. Without the fix, the source loads as plain SDR and the IPT picture is decoded as YCbCr.

**When it applies.** HEVC 10-bit 4:2:0 with no Dolby Vision record and `color_trc`, `color_space` and `color_primaries` all unspecified. For that pairing only, the demuxer reads the first RPU from a second open at the end of its probe.

**What happens.** If libdovi's `guessed_profile` says 5, the demuxer appends an `AV_PKT_DATA_DOVI_CONF` (profile 5, level 6, rpu 1, el 0, bl 1, compatibility 0) to the stream's `coded_side_data`. Because it lives on the demuxed stream, the load, the HLS producer's own open, display criteria, the segment muxer's `dvcC` and every reload see a genuine Profile 5 record: `dvh1` sample entry, `CODECS="dvh1.05.06"`, `VIDEO-RANGE=PQ`, and the #176 software-path refusal.

It is served the way a recorded Profile 5 is, including the `colr nclx` repair. That repair is gated on an unspecified VUI, which is exactly this shape, and the same bytes cannot have two deliveries depending on what the container wrote down.

**Limits.**

- A failed read, or an RPU that reads anything else, leaves the source as it was.
- `.url` sources only (a custom reader has no second open). Live is skipped.
- `LoadOptions.dolbyVisionHandling = .baseLayerOnly` is unaffected, because a record with compatibility 0 has no base layer to present.

#### AV1 Dolby Vision

AV1+DV follows the same split as HEVC:

- **Profile 10.0** (DV-only, no base layer to fall back to) emits a bare `dav1.10.<dvLevel>` primary.
- **Profile 10.1** (HDR10-compatible base) emits an `av01...` primary plus `dav1.10.<dvLevel>/db1p` in the supplemental entry, with `VIDEO-RANGE=PQ`.
- **Profile 10.4** (HLG-compatible base) emits an `av01...` primary plus `dav1.10.<dvLevel>/db4h`, with `VIDEO-RANGE=HLG`.

On hardware-AV1 hosts the cross-compatible profiles (10.1, 10.4) are signaled this way. The `dav1` sample entry belongs to the profile without a base layer, the way `dvh1` belongs to Profile 5. A cross-compatible profile carries its base layer's own sample entry, so a client that cannot read Dolby Vision still plays it.

**Only on a Dolby Vision display.** Unlike HEVC Profiles 5 and 8, the AV1 packaging above is used only where the display takes Dolby Vision (the per-mode table, `panelPresentsDolbyVision` on a Mac, or `keepDvh1TagWithoutDV`). Everywhere else the record is dropped and the stream is served as plain `av01` with the range its VUI declares, so a 10.1 or 10.4 plays as its HDR10 or HLG base. A genuine Profile 10.0 declares no VUI range, so on such a display its IPT picture goes out as an SDR `av01` stream. That case has not been measured on a device.

#### HEVC Dolby Vision on the software host

A title can land on the software host for reasons that have nothing to do with its picture, bitstream audio for example. Its Dolby Vision stays.

- VideoToolbox decodes the picture there too. When the engine hands it the stream's Dolby Vision record, it puts the RPU (the per-frame Dolby Vision metadata) on every decoded frame, and the system applies it. No undocumented key is set by the engine on this route.
- Profile 7 packets are converted to single-layer 8.1 first. The enhancement layer is not used, for that see [Profile 7](#profile-7).
- Profile 5 is decoded as `dvh1` in full range. It has no base layer, so `dolbyVisionHandling = .baseLayerOnly` leaves it alone.
- The RPU is attached on every display. A television without Dolby Vision needs it as well: without it, 8.1 came out brighter there than on the native route.
- A device that refuses the Dolby Vision session gets the plain base layer for 7, 8.1 and 8.4. For Profile 5 the engine tries the session before the title leaves the native route.
- Picture in Picture shows Profile 5 and AV1 10.0 without the engine's subtitles on this host. Their planes are IPT, and the subtitle compositor works in YCbCr.

Measured against the native route on the same paused frame, with Dolby's "Patterns of Nature": on an Apple TV 4K (3rd generation) into an HDR10 television, screenshots of 5, 8.1 and 8.4 differ by 0.2 to 0.4 of 255 on average. The bare 8.1 base layer differed by 23. In a test window on a Mac (macOS 27) there was no difference at all. The Apple TV never confirmed an HDR output during these runs, so they compare the composed picture and not what the panel shows in HDR. A television with Dolby Vision has not been measured on this route yet.

**AV1 Dolby Vision 10.0, 10.1 and 10.4 on the software host** gets its Dolby Vision from the engine rather than from AVFoundation. AVFoundation ignores the RPU an AV1 stream carries in its ITU-T T.35 metadata OBU and shows the HDR10 base layer.

- The RPU of a 10.1 stream is the RPU of an HEVC 8.1 stream in another wrapper. The decoder reads it out of each temporal unit (one frame's data). libdovi rewraps it into the `unspec62` form that VideoToolbox attaches to an HEVC 8.1 frame. The decoded frame then carries it under the same two keys, on the buffer and on its IOSurface (`DoviDisplayMetadata`), and the system's Dolby Vision display management applies it.
- dav1d attaches it where AV1 has no hardware decode (M1 / M2 Macs, pre-A17-Pro iPhones) and on every Apple TV, which is where AV1 plays on the software host anyway.
- Where VideoToolbox decodes AV1 and the host loads with `LoadOptions.preferredDecodePath = .software`, `HardwareVideoDecoder` decodes it and hands out each frame as a copy in a pool of its own, because on VideoToolbox's own output buffer the attachment never reached the panel.
- Measured with a pulse clip (constant pixels under an RPU that alternates): it pulses on an Apple TV 4K (3rd generation, tvOS 27) into an LG CX, and on macOS 27 (M5 Pro), where it composites to within 0.0001 PQ of the same RPU played as HEVC 8.1 through AVPlayer. A null-RPU clip stays steady.
- Profile 10.0 has no base layer. Its frames go out the way VideoToolbox tags Profile 5: PQ, full range, no primaries and no matrix. It is always decoded by dav1d.
- 10.0, 10.1 and 10.4 encoded from Dolby's "Patterns of Nature" matched the HEVC picture on an Apple TV 4K (3rd generation) into an HDR10 television, apart from the second encode (1.3 of 255 on average).
- 10.2 (SDR base) keeps the plain path.

#### Profile 7

Profile 7 (dual-layer, the common UHD Blu-ray remux profile) is handled according to two options: `LoadOptions.preferDualLayerDolbyVision` (default `false`, so dual-layer composition is opt-in) and `LoadOptions.dolbyVisionHandling`. The dual-layer composer is an optional component, compiled only with the `DualLayerDolbyVision` package trait (off by default, [Installation › Optional components](installation.md#optional-components)). Built without it, `preferDualLayerDolbyVision` changes nothing and every Profile 7 source takes the single-layer conversion.

| Route | When |
| --- | --- |
| Dual-layer composition | `DualLayerDolbyVision` trait, `preferDualLayerDolbyVision = true`, `dolbyVisionHandling` `.automatic`, `el_type` FEL, VideoToolbox HEVC hardware decode, seekable VOD |
| Curve fold | `DolbyVisionFelCurves` trait, FEL, the native route, `foldsDolbyVisionFEL` (default on). Paused on tvOS while a panel without Dolby Vision presents HDR (AE#1018) |
| Single-layer conversion (default) | `preferDualLayerDolbyVision = false`, a build without the `DualLayerDolbyVision` trait, or no VideoToolbox HEVC hardware decode |

**Dual-layer composition.** The software host decodes the base and enhancement layers in VideoToolbox and composes them with the RPU at 12-bit precision on the GPU (`DualLayerVideoDecoder`, `DoviFelComposer`). The composed frame carries the RPU converted to Profile 8.1 for tvOS display management. MEL sources (minimal enhancement layer) keep the native route. The route does not consult the display.

It gives up what the software host gives up: AVPlayer's PiP, I-frame thumbnails, native subtitle renditions, the AirPlay picture, and E-AC-3 Atmos objects unless `objectAudioRendering` is set ([Atmos on the receiver](#atmos-on-the-receiver-tvos)). Every Profile 7 load logs `DV P7 dual-layer route: taken` or `not taken (<reason>)`. Design, gate and trade-offs: [Dolby Vision FEL › 5.2 Routing](dolby-vision-fel.md#52-routing).

**The AVPlayer-output variant.** With `LoadOptions.dualLayerRoute = .avPlayerOutput` (same trait, opt-in), AVPlayer decodes the base layer and plays the audio, and the engine composes onto AVPlayer's own decoded frames instead of running the software host. The item keeps the clock, transport and audio, so the Atmos trade-off above does not apply. A position whose enhancement layer is not at hand shows AVPlayer's base-layer frame. Run on macOS only so far. See [api › `dualLayerRoute`](api.md#duallayerroute) and [Dolby Vision FEL › 5.2.4](dolby-vision-fel.md#524-the-avplayer-output-route).

**Curve fold.** This is the single-layer conversion below with two additions: the FEL RPU's own mapping is kept, and the enhancement layer's luma residual is folded into each scene's luma polynomial, so the platform decoder applies it. Each later keyframe of a scene checks the curve and fits it again where the scene has drifted from it. `LoadOptions.foldsDolbyVisionFEL = false` turns it off for one load. Where the RPU cannot reach the picture (tvOS, a display without Dolby Vision whose panel presents HDR, off the `forceDolbyVisionOnNonDVDisplay` route) it pauses and logs `[FelCurves] fold paused`. This is the recommended way to bring a FEL source's enhancement layer back in a distributed app. See [Dolby Vision FEL › Curve fold](dolby-vision-fel.md#7-curve-fold-on-the-native-route).

**Single-layer conversion (the default).** No Apple platform has a Profile 7 decoder, so the engine converts the stream to single-layer **Profile 8.1** live during muxing:

- The RPU of each video packet is rewritten with [libdovi](https://github.com/superuser404notfound/LibDovi) (`dovi_convert_rpu_with_mode`, mode 2, the same transform as `dovi_tool -m 2`).
- The enhancement-layer NALs are dropped, and the container `dvvC` is set to Profile 8.1.
- The conversion runs on every display, and the result is served exactly as a Profile 8.1 is.
  - On a DV-capable display this means real Dolby Vision (`dvh1.08/db1p` supplemental) instead of the plain HDR10 base.
  - On a display without Dolby Vision, the kept `dvvC` lets AVPlayer apply the RPU wherever it converts the base layer: while a tvOS panel is in SDR, on the `forceDolbyVisionOnNonDVDisplay` route, and on a Mac.
  - A tvOS panel without Dolby Vision that presents HDR shows the HDR10 base layer bit for bit (AE#1018).
- Without the conversion every Mac (no per-mode table) and every HDR10 / SDR panel would lose the RPU, and the enhancement layer would ship in segments nothing decodes.
- The conversion loses nothing that Apple hardware could show anyway, since the enhancement layer was never decodable there. It handles MEL and FEL sources. A Minimal (MEL) source loses nothing. A Full Enhancement Layer (FEL) source is logged, because this route discards its enhancement layer, which a native Profile 7 player would fold in (the dual-layer route above keeps it).
- Any per-packet conversion failure drops that RPU, so the frame degrades to the clean HDR10 base rather than shipping a Profile 7 RPU inside a container already declared 8.1.
- A session that converts publishes `dolbyVisionConversion = .profile7ToProfile81`, so a host label can name the profile actually served next to `sourceDVProfile`.
- `dolbyVisionFoldState` says whether a FEL's enhancement layer is folded into the RPU on top of that (the `DolbyVisionFelCurves` trait), and if not, why.

#### SDR-compatible-base profiles

HEVC **Profile 8.2** and AV1 **Profile 10.2** carry a Rec.709 base layer that no Apple platform has a DV decoder for. The engine strips the `dvcC` / DV config and plays the base as plain `hvc1` / `av01` (logging `not DV-routable, playing Rec.709 base`). There is no Dolby Vision on any display for these, on DV panels and SDR panels alike.

### HDR10+ dynamic metadata

HDR10+ metadata (ST 2094-40) stays in the HEVC bitstream as user-data-registered ITU-T T.35 SEI NALs. The HLS-fMP4 stream copy keeps the SEI all the way to `AVPlayer`, which forwards it to the system compositor. HDR10+-capable TVs apply the per-scene tone-mapping curves. HDR10-only TVs fall back to the static HDR10 base.

**The `videoFormat` label.** The published `videoFormat` starts at `.hdr10` for any BT.2020 / PQ source, and flips to `.hdr10Plus` the first time the producer validates a packet's HDR10+ metadata.

- That includes a Dolby Vision source with an HDR10+ layer next to its RPU (Blu-ray Profile 7 has one, and so does a Profile 8.1 remuxed from one), whenever the label resolved to its HDR10 base. `sourceVideoFormat` keeps saying `.dolbyVision`.
- On macOS a Dolby Vision source served with its record does not stay there: its label moves on to `.dolbyVision` at `readyToPlay` (Sodalite#268).
- The evidence is latched per session, so a label republished later by the panel proof (AE#459) keeps it.
- It is debounced across producer restarts, so a scrub does not re-fire it.
- Hosts can drive an HDR10+ badge or analytics hook off the `$videoFormat` transition.

**Removing HDR10+.** `LoadOptions.hdr10PlusHandling = .strip` presents an HDR10+ source as plain HDR10.

- **Native path.** Before the packet is muxed (and in the keyframes of the I-frame playlist), the producer removes each SEI message that carries a valid ST 2094-40 payload (judged with the same validator the detection uses), and `AV_PKT_DATA_DYNAMIC_HDR10_PLUS` side data. Only those messages go. Mastering display, content light level, A53 captions and any other message in the same SEI unit stay, and a unit left with no message is dropped. This covers H.264 and HEVC, other codecs pass unchanged. A malformed packet passes unchanged.
- **Software host.** No frame carries `kCMSampleAttachmentKey_HDR10PlusPerFrameData`, and the tone mapper treats every frame as plain HDR10.
- The strip runs before the detection, so `videoFormat` stays `.hdr10`.
- Dolby Vision RPUs, the static HDR10 metadata and every other NAL unit stay.
- **With the forced Dolby Vision route.** A stripped session has no HDR10+ to keep, so `preferHDR10PlusOverForcedDolbyVision` never makes `forceDolbyVisionOnNonDVDisplay` yield. The load skips the head scan and takes the forced route as if the source carried none.
- **Not on `nativeRemoteHLS`.** That route hands AVPlayer the origin's own segments, which the engine never touches, so their HDR10+ stays.
- **Switched mid-session.** A correction through `reloadAtCurrentPosition(applying:)` drops the HDR10+ label the old session found. The rebuilt session sets it again only where it keeps HDR10+.
- A host uses it to show the same title with and without the dynamic metadata, or for a panel that handles HDR10+ badly. The default is `.keep`.

**The metadata probe.** The opt-in metadata probe uses the same structural validator.

- Codec metadata framing, registered T.35 identifiers and the complete ST 2094-40 payload must all be valid. A matching byte sequence inside compressed picture data is not metadata.
- FFmpeg's parsed HDR10+ packet side data remains another supported carriage, including VP9/AV1 Matroska.
- No video decoder is opened just to inspect HEVC metadata.
- Probe confirmation sets `SourceProbe.carriesHDR10PlusMetadata` independently of the primary format, so `.dolbyVision` is kept.
- Absence of confirmation is not proof of absence, and says nothing about the connected display.

See [whole-probe limits and cancellation](api.md#whole-probe-limits-and-cancellation) for bounded source reads.

### HDR10+ to Dolby Vision

`LoadOptions.convertsHDR10PlusToDolbyVision` plays an HDR10+ film as Dolby Vision. It is for a TV that has Dolby Vision and no HDR10+ (LG, Sony, most projectors). Such a TV ignores the HDR10+ and shows the film as plain HDR10, with one static grade from start to end. Off by default. Built by @stoleneggplant.

**On a TV.** On an Apple TV 4K (A19, tvOS 27.3.1) with 4K SDR as its format and Match Dynamic Range on, a Philips 65OLED810/12 switches to Dolby Vision for an HDR10+ title. The picture looks right, also across scene changes, and by eye no different from the same title played as HDR10+ by the AIOStreams app for Android TV on the TV itself. This TV supports HDR10+ too. An LG C3, which has Dolby Vision and no HDR10+, switches to Dolby Vision as well ([AE#1537](https://github.com/superuser404notfound/AetherEngine/issues/1537), reported by @maaaaaaanel). The generated metadata is checked against dovi_tool.

**What the engine sends.** Dolby Vision Profile 8.1, on the same route as a film that has it on disc (`hvc1`, `dvvC`, `SUPPLEMENTAL-CODECS="dvh1.08.LL/db1p"`, Dolby Vision display criteria).

- The picture data is unchanged, and the HDR10+ stays in it.
- Each picture gets one RPU, Dolby Vision's metadata unit, as its last NAL unit (before an end of sequence unit). The I-frame playlist carries them too.
- The Dolby Vision level comes from the size and frame rate, by FFmpeg's table (`dv_levels[]` in `libavcodec/dovi_rpuenc.c`).

**What is carried over.** The brightness of each scene, not the creative intent. The HDR10+ tone curves (Bezier) are not translated. The mapping is the one of [`dovi_tool generate --hdr10plus-json`](https://github.com/quietvoid/dovi_tool), and libdovi writes the RPUs.

| Dolby Vision | Taken from |
| --- | --- |
| Level 1 maximum | The HDR10+ peak, the largest value of its distribution |
| Level 1 average | `average_maxrgb` |
| Level 1 minimum | Always 0 |
| Level 6 | The static HDR10 metadata (mastering display, MaxCLL, MaxFALL), from the container or the first pictures. 1000 and 0.0001 cd/m² when the file states none |
| Level 9 | The mastering primaries, when they are one of Dolby's predefined sets |

Level 1 is clamped for CM v4.0 as dovi_tool clamps it.

- **A picture without HDR10+** keeps the values of its scene. Before the first HDR10+ picture the static metadata is used.
- **Scene cuts.** A picture opens a scene when its Level 1 differs from the picture shown just before it. Packets arrive in decode order, so an anchor picture can be marked as well. That is a refresh inside a scene with equal values, and changes nothing.

**When it applies.** The decision falls at load, before the display is asked for a mode, so all of these have to hold:

- The display presents Dolby Vision.
- The source is HEVC with PQ and has no Dolby Vision of its own, neither in the container nor in the first pictures.
- One of the first eight video packets carries HDR10+. They are read on the load's own connection and then played. Sound that starts before the picture is read past, up to 8192 packets or 32 MB (about seven seconds of TrueHD).
- The session is VOD on the native path.
- `dolbyVisionHandling` is not `.baseLayerOnly` and `hdr10PlusHandling` is not `.strip`.

The log says which one failed (`convertsHDR10PlusToDolbyVision: not converting, ...`).

**With bitstream passthrough the conversion does not happen.** Audio sent as a bitstream plays on the software path, and only the native path writes the RPUs. The film then plays as its HDR10+ source, on a display that was already switched to Dolby Vision. The same goes for every other session that ends up on the software path after the display was asked.

**What a host sees.** `videoFormat` reads `.dolbyVision`, `sourceVideoFormat` keeps what the file carries, and `dolbyVisionConversion` reads `.hdr10PlusToProfile81`. `captureDisplayedFrame()` reads the frame the way it does for any Dolby Vision title, so a screenshot leaves the picture alone. In-place rebuilds keep the load's decision, because they do not ask the display again. So `reloadAtCurrentPosition(applying:)` refuses to change the option.

**How it was checked.** On hdr10plus_tool's test stream, a reference model of these steps and dovi_tool itself gave the same Level 1 on all 259 pictures. `HDR10PlusDolbyVisionTests` pins the Swift side to that model and reads the RPUs back with libdovi.

### HDR Vivid (CUVA) dynamic metadata

HDR Vivid (CUVA T/UWA 005.1) is built to be backward compatible: the base layer is plain HLG or PQ in BT.2020, and its dynamic metadata is an optional registered T.35 SEI on top (country 0x26, provider 0x0004, oriented code 0x0005).

- The engine plays that base exactly like any HLG or HDR10 source, and the SEI is stream-copied with the rest of the bitstream.
- No Apple platform applies it. A display without Vivid support shows the static base, which is the format's intended fallback.
- There is no host-side tone mapping: the native route has no pixel stage, tvOS gives an app no EDR or panel-peak reading to map against, and the TV maps the HDR signal itself (#699).

**Probing.** `probe(url:detecting: .hdrVivid)` reports carriage as `SourceProbe.carriesHDRVividMetadata`, in the same packet pass and budget as `.hdr10Plus`. libavcodec's CUVA parser is internal, so `HDRVividMetadataScan` walks the message body itself, with the same field widths. It counts a message only when its `system_start_code` is one of the defined 1 to 7, all its fields are present, and the bits after its last field are zero. HEVC only, as in libavcodec. `videoFormat` stays `.hlg` / `.hdr10`.

## Audio

| | |
| --- | --- |
| Stream-copy (lossless into fMP4) | AAC-LC, AC3, EAC3, FLAC, ALAC. See the exceptions below. |
| Bridged (`AudioBridge`) | TrueHD, MLP, DTS, DTS-HD MA, MP3, MP2, Opus, Vorbis, PCM (raw shapes plus G.711 A-law / mu-law and DVD LPCM), WMA (Standard, Pro, Lossless, Voice), the Flash tail Nellymoser Asao / ADPCM-SWF / Speex, RealAudio (Cook, ATRAC3, Sipro, Lossless, 14.4 / 28.8) and AMR-NB / AMR-WB: decoded to PCM and re-encoded |
| Surround | 5.1 / 7.1 with correct `AudioChannelLayout` preserved through the wrapper, and 7.1.4 / 9.1.6 PCM ([PCM wider than 7.1](#pcm-wider-than-71)) |

Stream-copy exceptions:

- **HE-AAC / HE-AACv2** stream-copy when the source carries an AudioSpecificConfig (any movie container), and bridge only without one (live ADTS / MPEG-TS, where a synthesized ASC would mis-signal SBR).
- **LATM/LOAS-framed AAC** (DVB broadcast framing) always bridges.
- **AAC whose AudioSpecificConfig says `channelConfiguration` 0** bridges (AE#1047). That value means the channel layout sits in a Program Config Element (PCE), which FFmpeg's AAC encoder writes for any layout without a standard number, such as 6.0. CoreMedia refuses the record and the item fails with `-11829` / `-12848`. Relabelling it with a standard number opens the item but plays silence, because the PCE's element order no longer matches. libavcodec reads the PCE, so the bridge plays it.
- **E-AC-3 with short syncframes** bridges (AE#1465). A normal syncframe holds six audio blocks (1,536 samples), a short one holds one, two or three. fMP4 puts six blocks into one sample, so a short-frame track gets several syncframes per sample, and in an HLS stream Apple's decoder refuses that: the item fails with `-11855`. (AVPlayer plays the same track from an audio-only MP4, so that route is unchanged.) A track above 1,024 kbps at 48 kHz is always built this way, unless it is split into a core and a dependent substream as on Blu-ray. The engine reads the first syncframe to find out. The bridge decodes the track, so Atmos objects in it are lost.
- **FLAC whose `STREAMINFO` `min_blocksize` is below 192** bridges too (AE#764). CoreMedia drops a track that declares less, and hangs on frames smaller than the field claims, so such a stream cannot be copied. The bridge is bit-perfect for FLAC.
- **FLAC in a layout CoreMedia would misplace** goes out as 24-bit PCM in its own layout, in either bridge mode (AE#1120). See [Layouts FLAC cannot label](#layouts-flac-cannot-label).
- **Audio-only FLAC.** The same `min_blocksize` field sends an audio-only FLAC to the FFmpeg host instead of AVPlayer. So does any audio-only FLAC in the raw `flac` container, whose seeks CoreMedia misplaces (AE#946).
- **Audio-only AAC with a PCE.** The same `channelConfiguration` 0 sends an audio-only AAC to the FFmpeg host. On AVPlayer it opens and ends at 0 s (AE#1047).

**A copied AAC track whose source states its priming carries an edit list that trims nothing** (Sodalite#267). Priming is the silence an AAC encoder puts in front of the audio. CoreMedia reads an AAC track without an edit list as primed by 2112 samples, counted at the core rate: 44 ms for AAC-LC at 48 kHz, 88 ms for HE-AAC (24 kHz core under 48 kHz output). It does the same with the source file, so a source that states nothing (MPEG-TS, an MP4 whose audio has no edit list) keeps that guess and plays as the file would.

A source that states its priming (an MP4 edit list, a Matroska `CodecDelay`) has it folded into the packet timestamps by the demuxer, so the guess came on top and the audio played that much early. Such a track now gets one `elst` entry (media time 0, rate 1), the entry ffmpeg's own HLS fMP4 writes. It carries no position, so a restarted muxer writes the same init. Other audio codecs and the video track get no edit list. FFmpeg 8.1 reports an MP4 edit list only as a stream duration shorter than its coded frames, which is the test the engine uses there. Measurements: [measurements › AAC priming over the relay](measurements.md#aac-priming-over-the-relay-sodalite267).

**Audio-only files** take one of two hosts:

- From a URL, AVPlayer plays AAC, MP3, MP2, MPEG-1 Layer I, ALAC, FLAC, AC-3, E-AC-3 and PCM (16-bit little and big endian, 24-bit little and big endian, 32-bit float).
- Everything else, every custom `IOReader` source and `preferredDecodePath = .software` go to the FFmpeg host.
- FLAC also leaves AVPlayer in the two cases above, and when its frames carry fewer samples than `STREAMINFO`'s `max_blocksize` (AVPlayer mistimes those, AE#946).

**Atmos in an audio-only file (AE#781).** TrueHD and DTS always take the FFmpeg host. With `objectAudioRendering` on, a TrueHD Atmos or DTS:X track there is rendered into the speaker bed as under a picture ([TrueHD Atmos with heights](#truehd-atmos-with-heights)), and E-AC-3 JOC in a container AVPlayer cannot open (Matroska) reaches the system's Atmos decoder, unless a loudness gain (`normalizationGainDB`) keeps it on the PCM decode. Before, the FFmpeg host decoded TrueHD Atmos to its 7.1 presentation and the heights were lost, so a Blu-ray audio rip in an `.mka` played as 7.1 or 5.1. A file with several tracks prefers the Atmos one, as a video load does.

See [architecture › Audio-only pipeline](architecture.md#audio-only-pipeline-music-podcasts-audiobooks).

**PCM shapes the bridge decodes.** Signed 8, 16, 24 and 32-bit integer and 32 / 64-bit float PCM, each little and big endian where the shape has an order, plus unsigned 8-bit, G.711 A-law / mu-law, Blu-ray LPCM and DVD LPCM. That covers the 24-bit big-endian PCM camera MOVs record (QuickTime `in24`) and 32-bit WAV. MPEG-1 Layer I (`mp1`) bridges like MP2. All of these need FFmpegBuild 3.15.0; with an older build a track in one of the newer shapes plays silent inside a video file (`audioDelivery` reads `.droppedNoPipeline`).

### Gapless joins between audio-only tracks (AE#1288)

With `preloadNext(_:)` the engine moves from one audio-only track to the next without a fresh load ([api › Handing over the next audio track](api.md#handing-over-the-next-audio-track)). On both audio hosts the join adds nothing to what the format itself leaves at the seam.

**On the FFmpeg audio host every measured format joins sample-exact.** No silence and no jump in the signal is added at the join. What is left is the format's own seam, such as padding the file cannot describe, or a codec that needs a few milliseconds to settle on a new stream. A decoder that knows the file can do no better.

**On the AVPlayer audio host the joins match the offline reference.** `AVQueuePlayer` moves on to the queued item by itself. ALAC and AAC join without a silent sample, MP3 with a LAME header keeps only its encoder seam, and MP3 without one keeps the 29 ms of padding the file cannot describe.

These are local files on a Mac. Network items, iOS and tvOS were not measured.

Measured with `aetherctl gapless`, which plays the last 3 s of track 1 with track 2 preloaded and records what the process sends to the speakers. Each pair is one 441 Hz sine cut in two, so a clean join is invisible in the recording. Silent samples are counted at the output's 48 kHz (48 samples are 1 ms). The reference column is the same check on both halves decoded by ffmpeg and laid end to end.

| Format | Host the engine picked | Join | Silent samples at the join | Signal at the join | Reference (offline) |
| --- | --- | --- | --- | --- | --- |
| FLAC (raw `.flac`) | FFmpeg | gapless | 0 | Clean | Clean |
| ALAC (`.m4a`) | AVPlayer | gapless | 0 in three runs | Clean | Clean |
| AAC (`.m4a` from `afconvert`, priming in the file) | AVPlayer | gapless | 0 in three runs | Clean | Clean |
| MP3 with LAME header | AVPlayer | gapless | 0 in three runs | The reference's encoder seam, no lost samples | Small encoder seam, no lost samples |
| MP3 without LAME header | AVPlayer | gapless | 1397, 1380, 1403 | The reference's 29 ms of padding | 29 ms of padding the file cannot describe |
| Opus (`.opus`) | FFmpeg | gapless | 0 | Small seam, as in the reference | Small codec seam (Opus restarts its decoder) |

The same pairs forced onto the FFmpeg host (`preferredDecodePath = .software`):

| Format | Silent samples at the join | Signal at the join |
| --- | --- | --- |
| ALAC | 0 | Clean |
| AAC | 0 | Clean |
| MP3 with LAME header | 0 | The reference's encoder seam, no lost samples |
| MP3 without LAME header | 1384 | The reference's 29 ms of padding |

Per-run numbers and the method: [measurements › Gapless joins](measurements.md#gapless-joins-aetherctl-gapless-ae1288). To repeat them, write the pairs with `Scripts/gapless-fixtures.sh <dir>` and run [`aetherctl gapless`](cli.md#gapless) on each.

### Audio bridge modes

Non-streamable codecs route through `AudioBridge` in one of two modes (`LoadOptions.audioBridgeMode`):

| Mode | Encoder | Needs | Notes |
| --- | --- | --- | --- |
| `.surroundCompat` (default) | Chosen per source: EAC3 above two channels, FLAC for two or fewer | Any AVR or soundbar, including legacy ARC | Caps 7.1 to 5.1 |
| `.lossless` (opt-in) | FLAC up to 7.1, 24-bit PCM for a layout FLAC cannot label, or 24-bit PCM for a 7.1.4 / 9.1.6 PCM bed ([PCM wider than 7.1](#pcm-wider-than-71)) | A sink that takes multichannel LPCM | Bit-perfect, also at 96 and 192 kHz |

- **`.surroundCompat`** (default): the encoder is chosen per source, not per mode.
  - A source with more than two channels is re-encoded to lossy EAC3 at 128 kbps per channel (768 kbps 5.1). AVPlayer hands the encoded bitstream to HDMI and the sink decodes its own 5.1 mix, so surround works on essentially every AVR and soundbar, including one behind legacy ARC.
  - Two channels or fewer have no surround to carry and take the FLAC encoder instead. That is lossless where EAC3 would have been 256 kbps lossy, and the route decodes it to LPCM on routes that can only pass a Dolby bitstream through.
  - Why stereo avoids EAC3 (AE#395): an AirPlay 2 optical adapter played one MPEG-TS program's stream-copied AC3 5.1 but was silent on the bridged EAC3 stereo of the same program. So whichever track `av_find_best_stream` happened to pick decided whether the viewer heard anything.
- **`.lossless`** (opt-in): FLAC up to 7.1 lossless, which AVPlayer decodes to LPCM. It needs a sink that takes multichannel LPCM: an AVR over HDMI, or an AVR or soundbar on eARC. A Sonos Arc on eARC takes 6-channel LPCM, so a 7.1 source arrives there as lossless 5.1, folded by tvOS. Behind legacy ARC, which carries stereo LPCM or a Dolby bitstream only, the LPCM is downmixed to stereo, and `.surroundCompat` is the right mode.

#### Layouts FLAC cannot label

A FLAC track in fMP4 cannot tell CoreMedia its channel layout (AE#1120). CoreMedia ignores a `chnl` box, a QuickTime `chan` box and a `WAVEFORMATEXTENSIBLE_CHANNEL_MASK` comment next to or inside `dfLa` (measured on macOS 27), and Apple's own `afconvert` loses the layout the same way. It assumes the FLAC default for the channel count instead:

| Channels | Layout CoreMedia assumes |
| --- | --- |
| 1 | C |
| 2 | L R |
| 3 | L R C |
| 4 | L R Rls Rrs |
| 5, 6 | L R C Ls Rs, plus LFE at 6 |
| 7 | L R C LFE Cs Ls Rs |
| 8 | L R C LFE Rls Rrs Ls Rs |

Any other layout plays some channels on the wrong speakers. 7.1(wide) plays its front-of-centre pair on the side surrounds, 2.1 plays its LFE as a centre. `FLACChannelLabels` holds the rule.

Such a track leaves the engine as 24-bit PCM in its own layout instead (`ipcm`, `CODECS="…,ipcm"`). movenc writes the layout as a `chnl` box, and CoreMedia reads that one. It costs 1.15 Mbit/s per channel at 48 kHz on the loopback, 9.2 Mbit/s for 7.1. PCM keeps the source rate, so a 192 kHz 7.1 takes 36.9 Mbit/s.

- **A FLAC source** in such a layout leaves stream copy and goes out as PCM in either mode. Its stream copy already needed a sink that takes multichannel PCM, so nothing changes for the sink.
- **A bridged source** (DTS-HD MA, PCM and the rest) goes out as PCM under `.lossless`. The FLAC encoder would have folded it into the default layout first, which mixed the front-of-centre pair of a 7.1(wide) into the fronts and left the sides silent. `.surroundCompat` keeps E-AC-3 above two channels, folded to 5.1 with every channel on a speaker that exists.
- **A lone back pair counts as the side pair.** FFmpeg's 5.1 (what an AAC 5.1 decodes to) keeps stream copy. With one surround pair there is nothing for the two labels to tell apart.
- **One or two channels stay FLAC.** A label there (a mono track tagged front left) would move the sound off the centre rather than fix anything.
- **Channels PCM cannot name stay FLAC.** An ambisonic order, or a channel movenc's `chnl` table has no position for (Lt/Rt), would fail the PCM header write and cost the session its audio.
- **If the PCM track cannot be built,** the bridge falls back to FLAC in the default layout. swr folds the source into it, so every channel still plays on a speaker that exists.

#### PCM wider than 7.1

A linear PCM track that is a 7.1.4 or 9.1.6 Atmos bed plays at full width under `audioBridgeMode = .lossless`. It is what a server writes when it renders TrueHD Atmos or DTS:X to a bed itself. It needs none of the object-audio traits. Before, the bridge counted anything above 8 channels as unresolved and played it as stereo. `WidePCMLayout` holds the rule.

| The track | Needs |
| --- | --- |
| Codec | `pcm_s16le/be`, `pcm_s24le/be`, `pcm_s32le/be`, `pcm_f32le/be` or `pcm_f64le/be` |
| Layout | Exactly the speakers of the 7.1.4 bed (12) or of the 9.1.6 bed with wides (16), each once, in any order |
| Bridge mode | `.lossless`, on every path (AVPlayer, software host, audio-only). The mode is the host saying its sink takes multichannel PCM; under `.surroundCompat` the track plays as stereo, as before |
| Container | One whose demuxer reports the layout: MP4 with a `chnl` box carries both beds, MOV or WAV 7.1.4. Matroska stores only a count for PCM, so a 12-channel `A_PCM` track does not qualify |

What the engine does with it:

- **AVPlayer route.** The bridge packs it as 24-bit PCM (`ipcm`, `CODECS="…,ipcm"`). FLAC stops at 8 channels, so it would fold the heights away. It costs 1.15 Mbit/s per channel, so 13.8 Mbit/s for 7.1.4 and 18.4 Mbit/s for 9.1.6.
- **Rate.** The bed leaves at 48 kHz on both paths, whatever the source's rate. That is the rate of the engine's own rendered bed, and the only one measured reaching a receiver as Atmos. A 96 kHz render is resampled, and the bridge's lossless warning says so.
- **Software host.** `AudioDecoder` keeps the width and stamps the sample buffers with the same layout.
- **Order.** The track leaves in CoreAudio's order for its bed, the order `PCMBedPacker` writes the engine's own rendered bed in, so it reads back as `Atmos_7_1_4` / `Atmos_9_1_6`, the format that bed was measured in ([PCM or APAC](#pcm-or-apac)).
- **tvOS.** On an all-HDMI route the AVPlayer route and the software host run `AtmosOutputActivator`, as for a rendered bed. Without it some sinks stay on stereo PCM.
- **Audio-only playback** keeps the width too, and since AE#781 runs the activator on the FFmpeg host like the software host does, for this bed and for a rendered one. Not measured on a sink yet.
- **Shaping.** Dialogue lift, night mode and loudness run on the bed itself, so it keeps its width, its heights and the activator. The compressor is linked across all 12 or 16 channels, and the dialogue lift raises the front centre as in any layout.
- **A channel cap folds it.** A cap of 7 or fewer folds the bed to 7.1 first, then to the cap (FLAC). The fold keeps every speaker: libswresample folds the heights, and the wides fold into front and side as in any [channel cap](#audio-shaping). A cap of 8 is no cap, so the bed keeps its width.
- **Binaural** renders from the source's own layout, as for any source, so a bed reaches the binaural renderer at full width.
- **Anything else above 8 channels** plays as stereo, as before, and the log says why (`cannot keep its width: …`). That includes any bed under `.surroundCompat`, 5.1.4, 7.1.2 and FFmpeg's own `9.1.6`, which names its extra front pair FLC/FRC (CoreAudio's Lc/Rc) where the Atmos 9.1.6 bed has wides (WL/WR).
- **If the PCM track cannot be built,** the FLAC fallback carries 7.1, everything else folded in, wides included.

**The host picks the mode (AE#794).** The engine does not pick between the two from the route, because it cannot tell them apart. With tvOS's Continuous Audio Connection on, every HDMI route reports 32 unlabelled channels, whatever the sink takes. An eARC soundbar and a legacy-ARC one look the same, and a wrong FLAC pick on the second plays stereo.

`.surroundCompat` is the default because the soundbar / basic-AVR install base is the majority.

**Sample rates (AE#548).** Either encoder opens at a sample rate it actually supports, which is not always the source's.

- E-AC-3 exists at 32 / 44.1 / 48 kHz only, so a 96 kHz TrueHD or DTS-HD master is resampled to 48 kHz on the `.surroundCompat` arm. Opening the encoder at the source rate would make `avcodec_open2` refuse the context and drop the whole session to silent video-only.
- The rates come from `avcodec_get_supported_config`, so an FFmpeg bump that widens them needs no change here.
- An encoder that advertises no list (FLAC) keeps the source rate untouched. That is what keeps `.lossless` bit-perfect at 96 and 192 kHz.
- The resampler is in the path on every bridged packet either way, so the conversion costs nothing that was not already being paid.

**Object metadata.** Object metadata (TrueHD Atmos objects, DTS:X heights) is lost in either mode: FFmpeg's EAC3 encoder does not produce JOC, and FLAC has no object-channel concept. `objectAudioRendering` is the route that keeps it. It needs a build with the `TrueHDObjectAudio` / `DTSXObjectAudio` package traits (off by default, [Installation › Optional components](installation.md#optional-components)), and renders the objects into a speaker bed delivered as APAC ([TrueHD Atmos with heights](#truehd-atmos-with-heights)). If a JOC source ever falls through to the bridge, the engine logs a loud `WARNING: Atmos downgrade, ...`.

### Bridge lifecycle (#99, AE#1265)

Two invariants:

- **Shared timeline.** On every session start and producer restart, the encoder's PTS counter re-bases onto the (gate-shifted) source PTS of the first packet fed. So bridged audio always shares the video's output timeline, including a `load(startPosition:)` resume that starts mid-file. (A bridge timeline starting at 0 would put the audio a full resume offset away from the video inside the same fragments, and AVPlayer silently discards that.)
- **A fresh encoder on every restart.** Each VOD producer restart (a seek outside the buffer, a revive) reopens the encoder with the same settings. After an EOF tail flush the old one sits in FFmpeg's terminal draining state. Even without EOF, FFmpeg's AC-3 and E-AC-3 encoders cannot be flushed and still hold the old position: the first packet after a backward seek came out stamped with the pre-seek time, the producer routed it to a segment far ahead and parked there on backpressure (AE#1265). A VOD pump that still dies with `muxerFailed` gets a bounded producer rebuild instead of stranding the session.

### Audio that ends before the picture (AE#847)

AVPlayer ends a muxed HLS item the moment its audio runs out, however much video is left. Seeking again in place does not get past it. Measured on a 60 s HEVC track over 35 s of AC-3, both from the engine's loopback and from a plain ffmpeg fMP4 playlist. A gap in the audio is harmless: with audio at 0-35 s and 59-60 s the same item plays to 59.99 s, also when started inside the gap.

**The fix (`AudioTailPadding`).** When the producer reaches the end of the file and the audio it wrote stops more than half a second short of the video, the final segment gets silence up to the end of the picture. The silence starts where the audio stopped, or at the segment's own start if the audio stopped earlier, and is written in whole frames of the delivered codec.

- **Padded:** AC-3, E-AC-3 and FLAC always; AAC-LC and ALAC since FFmpegBuild 3.10.0 (the encoders come from the FFmpeg build).
- **Not padded:** HE-AAC, MP3, Opus and a stand-in sample entry (the APAC bed). These log `AE#847 audio tail not padded` with the reason.
- **Cap.** The fill is at most 10 minutes (`AudioTailPadding.maxFillSeconds`), written packet by packet as the encoder produces it. A final segment is seconds long, so only a corrupt last timestamp ever reaches the cap, and the log says `capped`.
- **Limit.** The fill exists only in the segment written at end of file. On a source that arrives barely faster than its bitrate, with a silent tail longer than the producer's lead, AVPlayer waits at the end of the audio until that segment exists, and then plays on.

### Damaged stretches in a file

A file can hold stretches of bytes that read as zeros: a broken download, a failing disk. The demuxer skips them, and both tracks lose that stretch. Three things keep the sound with the picture across one.

- **The audio hole is filled.** The fMP4 muxer takes each sample's duration from the next sample's decode time, so the last frame before a hole was written as lasting the whole hole. An AAC frame still decodes to 21 ms, so the sound ran ahead of the picture by the hole's length from then on. When stream-copied audio jumps by more than a quarter of a second, the producer now fills the gap with silence in the track's own codec (`AudioTailPadding`), and logs `audio hole … filled`.
- **Bridged audio is filled too (AE#1208).** TrueHD, DTS-HD MA and the other tracks re-encoded to E-AC-3, FLAC or PCM stamp their output from their own sample count, which follows the source only when a run starts. A gap in the source (damage, or packets the decoder rejected) therefore put the sound ahead of the picture by the gap's length until the next seek. Outside live, the bridge now fills a gap of a quarter second or more with silence in its own codec and logs `AE#1208 source gap … filled`. It fills only where the packets themselves jump, so timestamps that drift slowly against the sample count never turn into silence. A gap longer than 30 s is left unfilled (`AudioBridge.maxGapFillSeconds`), because the whole fill passes through one call.
- **Rendered object audio is filled too (AE#1414).** The object decoder counts what it is fed, so packets that never arrive move nothing there. `SpatialAudioBridge` compares each packet's time with the frames fed since the last timed one. It goes by the same quarter second and logs `AE#1414 source gap`. Up to 5 s are filled with silence. After a longer gap the encoder starts again at the new position. The software and audio-only hosts use the same bridge, so they are covered as well.
- **Made-up times never count as a gap (AE#1366).** Some Matroska files pack many TrueHD units into one block, and only the first unit gets a time. The segment producer gives the others a time in whole ticks, which is only a guess (1 ms a step for units of 0.833 ms). It marks those packets (`SynthesizedAudioTime`), and both bridges measure gaps between the times the source gave. Before that, the guesses added up to a gap that was not there, and its silence put the sound 0.25 to 0.46 s behind the picture.
- **Short decoder skips are filled to the sample (AE#1268).** A decoder can skip audio while its packets carry on without a gap. TrueHD does this with "Stream parameters not seen; skipping frame", and one Blu-ray remux skipped 16 stretches of 11 to 103 ms, 1.06 s in all. None reaches the quarter second above, so the bridge used to let them add up. It now fills a jump of 5 ms or more (`AudioBridge.decoderSkipMinimumSeconds`) when at least one packet since the last decoded one went in and gave no audio, and logs `AE#1268 decoder skipped`. Without such a packet a short jump is timestamp jitter (Matroska stores TrueHD times to the millisecond) and is left alone. These fills are not handed to the damaged-stretch check, because no packet was lost. The object-audio path already filled them (`SpatialAudioBridge`).
- **Playback skips the stretch.** The producer finds the hole seconds to minutes before the playhead. When AVPlayer's clock comes within a quarter second before it, the engine seeks to the first keyframe from where the picture is back. That is the keyframe written across the gap, or, when the damage took it, the next one in the source's index. A source without a keyframe index resumes at the start of the next plan segment, which opens on a random-access point. The plan start alone is not enough: the plan merges keyframes that lie closer together than a segment, so it could be a whole segment further on, past film that is there. A filled hole alone kept the segments on their timestamps, but played through, the frames after it refer to pictures the damage took, and the sound and subtitles still drifted slightly from the picture.
- **A folded segment is skipped too.** When the damage takes the keyframe at a plan boundary, the cutter folds that index ([Cutting segments at runtime](architecture-native.md#cutting-segments-at-runtime)). This skip is taken as soon as AVPlayer asks for the folded segment, because its request waits on it until then.

**Only a stretch both tracks lost counts as damage.** Some intact files have gaps in the audio alone: Opus with DTX leaves out packets during silence, and joined files can have less audio than video at a seam. Such a gap is filled like any other hole, because left open it put the sound ahead of the picture for the rest of the segment, but playback never skips it.

A hole counts as damage when a gap in the video overlaps at least half of it. The video's gaps are measured between the decode times of two samples in a row, moved onto the presentation axis by the reorder delay. Where the written samples end does not work for this: the frame before a gap is written as lasting the whole gap, since a fragment cannot leave one, so every video gap shorter than 10 s used to stay hidden, and a stretch both tracks lost read as one the video played through.

A frame whose own container duration covers the step to the next one is held on purpose, not lost: a still in a file with a variable frame rate. It never counts as a gap. MP4 always states that duration; Matroska only with BlockDuration or DefaultDuration, which then cover one frame. A held still without a stated duration that lines up with a gap in the audio is the one case still read as damage.

A hole is judged once the video has passed it by a second. Without a video gap over it, the producer logs `the video played through it, no skip`.

A skipped stretch arms again once the playhead is back more than a second before it, so going back over it skips it again.

The viewer sees a short jump at each stretch, then picture, sound and subtitles together. Measured on an Apple TV 4K (2nd generation) and an iPhone with a Matroska file (H.264, AAC) with 28 zeroed stretches.

### Audio timestamps that step ahead

**Stream-copied AAC-LC and AC-3 stay within one frame of their timestamps, even when the timestamps step ahead in small amounts (AE#1262).** Some files carry audio whose timestamps jump a few milliseconds forward now and then, with no samples to fill the step. Usually the video carries the same steps, so by timestamps the two tracks stay together.

AVPlayer does not follow those steps. It plays the decoded samples back to back from the first one it gets, and only a start or a seek lines it up again. Measured on macOS with a CoreAudio process tap, on the issue's synthetic file: 49 steps of 12 ms put the sound 588 ms ahead of the picture after 317 s. Direct AVPlayer on the MP4 and the engine's loopback behaved the same.

The producer now counts the samples it has written (`AudioCadenceLedger`). Once the timestamps run a whole frame or more ahead of the decoded sound, it writes that many silent frames in the track's own codec before the next packet. On the same file the offset then stays between -22 and -45 ms for the whole run, and after a seek.

Limits:

- Timestamps that run behind the sound are left alone, since catching up would mean dropping sound.
- Small steps may add at most 0.5 % of the time played, plus a quarter second. A track whose timestamps run ahead faster than that (a header that names the wrong sample rate) would get a gap every few frames, so the producer stops filling and logs `AE#1262 audio timestamps run ahead`.
- Only codecs whose frames all decode to the same length and whose silence the engine can encode: AAC-LC and AC-3. Bridged tracks fill their own gaps (AE#1208). Live sources are not filled.
- A step of a quarter second or more is a hole. In an MP4 the frame before it already lasts the whole step, so the hole fill above never saw it. That frame is now written one frame long (see below), so the hole fill above sees the hole and fills it, and logs `audio hole … filled with …`. The ledger only fills such a hole itself when the frame before it could not be shortened.

The real frame before a fill is written one frame long, ending where the silence starts (only when the track's silence encodes at all, checked once), instead of with the step in its duration. movenc starts each fragment where the last sample of the previous one ended, so a fragment that closed after that frame put the silent frame on the next packet's timestamp with duration 0 (21 of 27 fills on the synthetic file). The decoded sound was the same, but a sample of length 0 is one a strict parser may drop.

Each fill logs `AE#1262 … silent … frame(s) before …s` (the first three, then every hundredth).

### Audio shaping

`LoadOptions.audioShaping` / `setAudioShaping(_:)` (AE#923) shape the decoded PCM before it is re-encoded (loopback) or rendered (software host, FFmpeg audio-only host). Six settings, in any combination:

| Setting | Field | What it does |
| --- | --- | --- |
| Channel cap | `maxChannels` | Folds the source to at most that many channels |
| Dialogue lift | `dialogueGainDB` | Raises dialogue, up to 12 dB |
| Night mode | `compressor` | Compresses dynamics |
| Loudness target | `loudnessTargetLUFS` | Raises a quiet source to a programme loudness (AE#1036) |
| LFE in the fold | `lfeMixDB` | Keeps the LFE when the cap folds it away (AE#1044) |
| Binaural | `binaural` | Renders surround and heights to stereo for headphones |

**Channel cap (`maxChannels`).** The source is folded to at most that many channels with libswresample's own downmix (centre and surrounds at -3 dB, LFE dropped), the same fold the route would otherwise make. A cap decides the bridge encoder as a source with that many channels would, so a 5.1 source capped to stereo is FLAC, not stereo E-AC-3. A source is never upmixed.

**Wide speakers in a fold (AE#1197).** libswresample has no downmix rule for a wide pair (WL/WR) and leaves both channels silent. So whenever a layout with wides is folded into one without them, the engine folds each wide into the front and the side (or back) speaker on its side, at -3 dB each, and scales that to the front speaker's power. Where front and side reach different speakers (a 5.1 or 7.1 fold) the wide splits 0.707 / 0.707. Where they land on one speaker (stereo, mono) the wide comes out at the front's own level there, never louder. A side without a side or back channel gets the front's column as it is.

This covers every fold in the engine: the `maxChannels` cap, the bridge's E-AC-3 and FLAC folds without shaping, the software decode and the audio tap's mono downmix. A 9.1.6 bed always has wides, so it matters most there. A layout without wides keeps libswresample's fold exactly.

On an integer output (the FLAC bridge) libswresample scales its fold so no output channel sums past full scale. The wides add to those sums, so after a fold with wides the other channels play lower than libswresample's fold without the wides did. That is 3 dB in a stereo fold and 4.6 dB in a 5.1 fold.

**LFE in the fold (`lfeMixDB`, -20 to +10 dB).** By default a fold that leaves the output without an LFE drops it. With a level set, the LFE is mixed into the fold instead (AE#1044).

- **Who needs it.** A 2.1 system behind a stereo link, for example a TV that sends 2.0 PCM over optical to a stereo streamer with a subwoofer. That subwoofer only hears what is low in left and right, so whatever lives only in the `.1` of a film never reaches it.
- **What the number means.** It is libswresample's `lfe_mix_level`. On stereo out each side gets the LFE 3 dB below the value, on mono out the one channel gets it at the value. Measured on a 5.1 fixture capped to stereo: at 0 dB the LFE arrives at 0.707 of its level on each side, at -6 dB it is 6.0 dB lower, without a level it is gone.
- **When it does nothing.** Only a cap that folds the LFE away uses it. A cap that keeps an LFE (7.1 capped to 6 channels is 5.1) leaves it discrete. Without a cap the value is stored but nothing is active, so it does not move a stream-copied track onto the bridge.
- **Headroom.** The fold stays unnormalized. A loud LFE summed into loud fronts is caught by the limiter below.
- A second LFE (`LOW_FREQUENCY_2`) is not folded.

**Dialogue lift (`dialogueGainDB`, up to 12 dB).**

- **Source with a front centre.** The centre is raised wherever it lands, discrete or folded, in the remix matrix (no cost per sample). Measured on a 5.1 fixture with a tone on the centre only and another tone on every other channel, folded to stereo: 3, 6 and 9 dB asked move the centre tone 3.0, 6.0 and 9.0 dB against the other, on the bridge and on the software decoder alike.
- **Source without a centre that plays as stereo.** The dialogue is extracted by libavfilter's `dialoguenhance` and folded back onto both sides with `pan`. On a stereo fixture of a centred, gated 1 kHz tone over noise that differs between the sides, 3, 6 and 9 dB asked raise the tone 3.9, 7.4 and 10.6 dB against the noise.
- **Why `dialoguenhance`.** It beat a mid/side lift, measured on a mix of centred speech and wide music: at +6 dB the mid/side lift gained 2.0 dB against the wide music, `dialoguenhance` 5.1 to 7.2 dB. Neither separates speech from music mixed to the centre itself (0 to 1.2 dB); no stereo method can.
- A mono source is left alone.

**The decoder does not compress.** AC-3 and E-AC-3 reach this graph with their full dynamics. The engine opens FFmpeg's Dolby decoders with `drc_scale` 0, as Apple's decoder plays them on the native path. Night mode below is the one place dynamics get compressed. See [architecture-software.md › Audio on the software host](architecture-software.md#audio-on-the-software-host).

**Night mode (`compressor`).** libavfilter's `acompressor`, peak detection, one gain for all channels so the image does not move. The `night` preset compresses everything above -30 dBFS 4:1 and adds 10 dB. Measured on a steady 1 kHz tone: 0 dBFS in comes out at -12.2 dBFS, -20 at -17.2, -40 at -30.0.

**Plain gain.** A compressor with `ratio: 1` compresses nothing, so `AudioShaping(compressor: .init(thresholdDB: 0, ratio: 1, makeupGainDB: g))` is a plain gain of `g` dB (up to 24) into the limiter. This is a supported use. Measured on a steady 997 Hz tone: -20 dBFS at +6 dB comes out at -14.0 dBFS, 0 dBFS at +12 dB stays at the -1 dBFS ceiling. A fixed gain is the same for every film; the loudness target below adapts it per film.

**Loudness target (`loudnessTargetLUFS`, -36 to -12 LUFS).** Raises a quietly mastered source to a programme loudness, for example -24 (broadcast loudness) or -16 (louder).

- **What is measured.** The integrated loudness of ITU-R BS.1770 / EBU R128 (K-weighting, 400 ms blocks every 100 ms, absolute gate -70 LUFS, relative gate -10 LU) over everything the source has played so far, after the channel cap and the dialogue lift. The LFE does not count, surrounds count 1.41 times a front. Measured against the standard's reference: a 0 dBFS 997 Hz tone reads 0.0 LUFS on both fronts and -3.01 on one, at 44.1, 48 and 96 kHz alike.
- **What is applied.** The difference to the target, never below 0 dB and never above 18 dB, in front of the compressor and the limiter. A source already at or above the target plays as it was. Measured on a steady -36 dBFS tone with a -24 target: it settles at -24.0; at -50 dBFS it stops at the 18 dB cap.
- **How fast.** The gain rises at most 2 dB per second and falls at most 6 dB per second, so the start of a quiet film fades up over a few seconds instead of stepping. Because the measurement covers the whole film so far, one loud or quiet scene barely moves it, and silence (below the gates) does not move it at all.
- **Seeks.** A seek keeps the measurement and the gain: the source is still the same programme. A new track or a new session measures from scratch.
- **No latency.** Each chunk plays at the gain the audio before it asked for, and is measured afterwards. libavfilter's `loudnorm` was not used because its dynamic mode only takes 192 kHz input and holds back 3 s of audio before its first output, which every start, seek and live tune would pay.
- The limiter keeps the lifted audio under -1 dBFS. A loud scene in a film lifted by 18 dB is limited hard, so the target is best kept moderate.

**Limiter.** Whenever shaping is active, libavfilter's `alimiter` runs last, at -1 dBFS with a 5 ms lookahead and its own latency compensation.

- It is what lets the fold stay unnormalized. Normalizing a 5.1 fold costs 7.6 dB of level, the opposite of what someone who cannot hear the dialogue asked for.
- It is what lets the makeup gain be generous.
- It is used instead of an instant-attack limiter because it measured far cleaner. On a steady overload its THD was -155 dB against -48.6. On two tones under limiting bass hits, its splatter above 3 kHz was -67 dB against -42 (relative to the tones), at the input's own floor.

**Timing.** `dialoguenhance` delays its content by three quarters of its FFT window (1536 samples at 48 kHz, 3072 at 96 kHz) and stamps its output with its input's timestamps regardless. So the engine runs the graph on a sample counter of its own: it drops the delay's priming, pushes the same number of silent samples at the end of the stream, and carries the timestamps itself. Output sample k is then input sample k. Measured: an impulse at sample 60000 of a stereo source comes out of the bridge at sample 60000 with 96000 samples in and out, and the software decoder presents it at 1.25000 s, its source time.

**A source that changes layout mid-stream.** A live programme can switch between stereo and 5.1. The remix matrix follows the new layout and lifts the front centre when there is one. The graph's `dialoguenhance` runs only when there is none, so the engine rebuilds the graph when that answer changes (`AudioShapingStage`). The loudness measurement and the graph's held tail carry over, so the gain does not restart at 0 dB and the last milliseconds before the change are not dropped. A mono source gets no matrix lift, only the graph's.

**Requirements.** The graph (`AudioShapingGraph`) needs FFmpegBuild 3.11.0 or later, which adds `abuffer`, `abuffersink`, `aformat`, `aresample`, `pan`, `dialoguenhance`, `acompressor` and `alimiter`. The loudness target needs no filter of its own (it is Swift, `LoudnessNormalizer`). Where the graph cannot be built, the remix still applies and the log says the dynamics do not; the loudness target is then off as well, because without the limiter its gain could clip.

**What it costs.** Shaping needs PCM. While it is active, a stream-copied track is decoded and bridged. Turning shaping off goes back to stream copy.

**Atmos keeps its heights under shaping** when the shaping has no channel cap and no binaural, which are the two things that fold a bed (`shapesBedInPlace`). Night mode, a dialogue lift and a loudness target then run on the speaker bed itself (`BedShaper`), every channel of it: the compressor is linked across the bed, the dialogue lift raises its centre.

| Source | Under such shaping |
|---|---|
| TrueHD Atmos, DTS:X | Rendered into the bed as without shaping (`objectAudioRendering` on), the bed shaped before it is packed or encoded (`ShapedBedSink`). Both routes. |
| E-AC-3 JOC, software host | The system decoder renders the bed (`SoftwareEAC3AtmosDecoder`), shaped as it leaves. On iOS and macOS this replaces the compressed hand-off, which has no PCM to shape, after the Atmos decoder is registered (once per process). |
| E-AC-3 JOC, AVPlayer route | Not stream-copied, since AVPlayer would decode it unshaped. The system decoder renders the bed instead (`EAC3JOCBedBridge`), shaped and delivered as 24-bit PCM (`ipcm`), with the Atmos output activator. Needs `objectAudioRendering` on and a PCM route; over AirPlay (APAC) it takes the channel bridge. A gap in the source is filled with silence, as on the channel bridge. |
| Registering the decoder | iOS and macOS open the system's `ec+3` decoder only once the Atmos decoder is registered in the process (`AtmosDecoderPrimer`, which holds a player for 1 s). A native load with such a shaping, object rendering on, a PCM route and an E-AC-3 track that plays starts it after the probe and waits for the rest right before the session starts, once per process. A cancelled load leaves it running for the next one. On the AVPlayer route a session built without it keeps the channel bridge. tvOS needs no registration. A converter that still refuses keeps the channel bridge (the 5.1 core). |
| 7.1.4 / 9.1.6 PCM | Shaped at its width (see [Wide PCM](#pcm-wider-than-71)). |

A cap of 8 counts as no cap here, as everywhere in shaping. A channel cap below 8 or binaural folds the bed as before: the stream's 7.1 or 5.1 presentation through the channel bridge (binaural on its own keeps the object render, see below). Live sessions always take the channel bridge. If the filter graph cannot be built for the bed, the bed route is not taken either: the channel bridge or PCM decode then applies the shaping, so night mode never plays unshaped.
- Where AVPlayer owns the audio (`.remoteBypass`, the native audio-only host) there is no PCM to shape, and `$audioShapingState` reads `.unavailable`.

### Binaural for headphones

`AudioShaping(binaural: true)` turns a surround source into stereo you hear around you on headphones. A plain fold puts the surrounds and heights inside your head between left and right. The binaural render puts them beside, behind and above you. The output is ordinary two-channel PCM, so it plays on any headphones, wired or Bluetooth, and needs nothing from the output device.

**How it works.** Every channel of the source becomes a virtual speaker at the direction its channel label names. Apple's `AUSpatialMixer` (the renderer behind Spatial Audio) then renders all of them to two ears with a head-related transfer function (HRTF), the filters that model how a sound from one direction reaches each ear. The mixer runs in its headphone mode, without head tracking (iOS and tvOS 17 have no switch for it, and what the mixer does there is not measured). Where the system has the listener's personalized HRTF (the Spatial Audio ear scan) and lets the process use it, the mixer takes it; otherwise it uses a generic one. The engine drives the mixer offline on its own audio thread (`BinauralRenderer`), so no audio device is involved.

**Which sources.**

- Above two channels: 5.1, 7.1 and any other layout whose channels name speakers (FFmpeg's 5.1 with a back pair counts its back pair as the surrounds). A layout the mixer cannot place (ambisonics, unlabelled discrete channels) is folded to 7.1 first.
- Mono and stereo stay as they are. Binaural on its own does not count as shaping for them, so a stereo track keeps its stream copy.
- TrueHD Atmos and DTS:X with `objectAudioRendering` on. The rendered bed, heights included, goes binaural (see [TrueHD Atmos with heights](#truehd-atmos-with-heights)). It leaves as 24-bit stereo PCM on every route, AirPlay included. Nothing treats it as Atmos. The master playlist says `CHANNELS="2"`, and the tvOS Atmos activator stays off.
- With `objectAudioRendering` off, or with any other shaping field active next to it, TrueHD and DTS-HD play their 7.1 presentation binaurally, without heights.
- E-AC-3 JOC (streaming Atmos) is decoded to its 5.1 core and rendered from that. The objects are not carried.

**Measured** (macOS 27, noise bursts per channel of a 7.1.4 bed):

| Speaker | Far ear | Far ear later by |
| --- | --- | --- |
| Front left / right | 11 dB down | 11 samples (0.23 ms) |
| Side surround | 17 dB down | 28 samples (0.58 ms) |
| Rear surround | 10 dB down | 12 samples |
| Top front | 12 dB down | 12 samples |
| Top rear | 8 dB down | 14 samples |
| Centre | even | 0 |

**The LFE is kept.** The plain fold drops it unless `lfeMixDB` asks for it. The mixer keeps it, low-passed and even on both ears, the way a subwoofer would play it. Broadband noise on the LFE lands about 10 dB under the same noise on the centre. On Dolby's "Unfold" demo that gives about 5 dB more below 120 Hz than the fold, and within 1.5 dB of it above.

The render delays the audio by 5 samples (0.1 ms), far below anything lip sync shows, so nothing compensates it. At low frequencies the head shadows little. A 500 Hz tone on the left surround reaches the right ear only 5 dB down.

**Level.** The mixer renders each virtual speaker at about the level that speaker had, so a full bed comes out louder than a fold of it. A fixed -3 dB brings it near the shaping fold, about 1 dB under on decorrelated 5.1 noise and 2.4 LU over on Dolby's "Unfold" Atmos demo (-12.1 against -14.5 LUFS), part of that the LFE the fold drops. Unfold is a loud demo mix, and its peaks reach the limiter. The shaping limiter (-1 dBFS) runs behind it on the PCM paths, and the object bed has a peak limiter of its own after the render.

**Together with the other settings.** Binaural takes the channel cap's place. The source is not folded, it is rendered. The dialogue lift raises the centre in the bed before the render, night mode and the loudness target act on the stereo result. A `maxChannels` of 1 wins and gives mono.

**Bluetooth.** Apple platforms send Bluetooth audio as AAC (or SBC), whatever the headphones support. Binaural is stereo, so that costs it nothing a plain fold would not lose too.

### Audio a build has no decoder for

AC-4 (ATSC 3.0 / NextGen TV) and MPEG-H 3D Audio have no decoder in the bundled FFmpeg, and there is nothing to switch on.

- FFmpeg carries codec ids for both so a container can be demuxed, but `libavcodec/allcodecs.c` names neither.
- The AC-4 decoder patches have sat out of tree for years, and the format is Dolby patent-encumbered.
- MPEG-H has an upstream wrapper around Fraunhofer's `mpeghdec`, whose licence is not LGPL-redistributable.
- Apple's own stack does not fill the gap either: there is no AC-4 format constant in CoreAudio.

**Such a track is expensive, not just silent.** `has_codec_parameters` fails an audio stream with no sample rate, and that value can only come from the container or from opening a decoder. So `find_stream_info` reads the full probe budget, then gives up and opens with the track missing anyway. On a live source that budget is spent at the wire rate. That is where Sodalite#100's minute-long tuning indicator came from.

**What the engine does.** The demuxer hides such a stream from the probe (one whose codec has no decoder AND whose parameters the container left unset), and restores it right after. The open then costs what it would without the track, and the caller still sees the track in `audioTracks`. A host with its own metadata can do better still and refuse the channel with a real sentence (Jellyfin names a live channel's audio codec in PlaybackInfo without opening a tuner).

An ATSC 3.0 channel often also carries an STPP caption track, which had a probe cost of its own. See [Raw live MPEG-TS and the live join](#raw-live-mpeg-ts-and-the-live-join) (AE#1087).

### Audio the demuxer cannot name

Some audio streams reach the engine with no codec at all (`AV_CODEC_ID_NONE`). A Matroska track with a CodecID FFmpeg does not know is the usual case. Nothing can decode such a stream, and before AE#1301 it showed up in `audioTracks` as "Track 1 (none)".

**The engine now leaves it out.** It is missing from `audioTracks`, the automatic track pick skips it, and so does the live fallback that takes the first audio stream. This holds even when the container flags it as the default track. Then the engine picks among the other tracks the way FFmpeg would (accessibility tracks last, then the default flag, then bitrate).

A host cannot ask for it by index either. An `audioSourceStreamIndex` that names such a stream is ignored, and the load takes the automatic pick instead.

The stream stays in the container, so stream indices and every other track's `TrackInfo.id` do not change.

This is different from the AC-4 case above. There FFmpeg knows the codec and only lacks a decoder, so the track is still listed by name.

### Track language on the native path

AVFoundation reads a track's language from the master playlist, not from the media. So the engine also declares there the audio it muxes into its single variant:

- one URI-less `EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",LANGUAGE="<iso 639-2/T>",DEFAULT=YES,AUTOSELECT=YES`,
- plus `AUDIO="aud"` on the variant.

(RFC 8216 4.3.4.2.1; the URI is absent precisely because the audio is inside the variant.) AVPlayer then exposes it as a one-option audible `AVMediaSelection` group and labels it from `LANGUAGE`, which is what a system audio menu shows.

Measured on macOS 26: when the master does not declare the rendition, an fMP4 whose audio `mdhd` reads `deu` reports `AVAssetTrack.languageCode == nil` and no audible group at all. The identical `mdhd` read from a progressive `.mp4` reports `deu`. The engine writes the `mdhd` too (the track is that language whoever reads it), but that is not where the label comes from.

The rendition is advertised only when the audio actually reached the variant, so an audio cascade that fell through to video-only never names a group its segments do not carry (AE#458).

**Resolving source labels.** Source labels are resolved to ISO 639-2/T in these steps:

1. **ICU.** Covers every language ICU knows plus BCP-47 subtags (`pt-BR` becomes `por`), and rejects free text such as `English` or a track title.
2. **A twenty-row table** in front of ICU, for the ISO 639-2/B bibliographic codes ICU does not resolve and Matroska routinely writes (`ger`, `fre`, `cze`).
3. **ISO 639-3 members CLDR aliases to a macrolanguage** (`cmn`, `arb`, `pes`, `swh`, `uzn`, `kmr`) have no alpha3 entry at all. The tag is canonicalized where the direct route came back empty, which resolves the alias without moving any tag that already resolved (`no` stays `nor`, not `nob`).
4. **ISO 639-3 members CLDR does NOT alias** (`cnr`, `prs`, `npi`, `ory`, `quz`, `crs` and 50 more, 56 measured on macOS 26) have neither an alpha3 entry nor a canonical form. There is nothing to convert: the tag already IS the ISO 639 code, so it passes through as itself. This step requires ICU to have a display NAME for the tag in a fixed reference locale. That is the validity signal canonicalization cannot give (`canonicalLanguageIdentifier` echoes `dub` and `xyz` back unchanged exactly as it echoes `cnr`). The locale is fixed rather than the device's, or a file would resolve on an English Apple TV and not on a German one.

A label that resolves to nothing writes nothing, so an untagged source's master stays as it is. The one exception is a stream-copied E-AC-3 JOC track (AE#726, next section), which gets a rendition without `LANGUAGE` because its `CHANNELS` has nowhere else to go.

### Every audio track in AVKit's audio menu

With `LoadOptions.nativeAudioTrackMenu` on, a stock `AVPlayerViewController` lists every audio track of the source in its audio menu, and a pick there switches the track (AE#1049). It is off by default. A host with its own track picker gains nothing from it.

**How it works.** The variant still carries one muxed audio track. The master lists the others in the same `aud` group as entries without a URI, with `DEFAULT=NO,AUTOSELECT=NO`. When the viewer picks one, the engine sees the item's audible selection change and calls `selectAudioTrack(index:)`. That is the usual audio switch, a reload that holds the last frame for about 120 to 140 ms on an Apple TV.

**Names in the menu.** Each entry is named like a subtitle rendition: the track's title if it has one, otherwise the language. AVFoundation labels the entry that is playing by its language only and ignores its `NAME` (measured on tvOS 26 and macOS 27), while the other entries show their `NAME`. So when a language appears more than once, a track that would be named by the bare language becomes "English (Track 2)", and the playing track cannot be confused with it. Names are fixed for the session and do not change when the track does.

**Why the extra entries need `AUTOSELECT=NO`.** With `AUTOSELECT=YES` on every entry, AVFoundation passed over `DEFAULT=YES` and picked the entry in the system language (macOS 27).

**What a pick does before the reload.** Picking an entry that is not in the variant keeps the muxed track playing on tvOS 26. On macOS 27 the clock stops with `rate` 1.0 and no error. The reload replaces the item either way.

**After the reload.** AVKit carries the viewer's pick over to the new item as a language preference. With two tracks in one language it can land on the wrong one, so the engine selects the served entry on the new item before it watches for picks again.

**Where it does not apply.** Only the loopback route, and only where `selectAudioTrack` can switch: not on a forward-only custom source, not on a sequential origin, not for companion-demuxed live audio. The served track also needs a master audio rendition, which means a language (or untagged E-AC-3 JOC, see above).

### Dolby Atmos

EAC3+JOC packets are stream-copied through the muxer untouched, on every output route. The one exception is a track with [short syncframes](#audio), which Apple's decoder refuses as a copy.

AVPlayer reads the segment and recognises JOC (Joint Object Coding, the Atmos layer of E-AC-3) from the `dec3` box's ETSI TS 103 420 extension: `flag_ec3_extension_type_a = 1` followed by `complexity_index_type_a`, the object count. The height channels that a dependent substream adds are named by that substream's `chan_loc` bits. AVPlayer then lets the downstream renderer decide:

| Output | Result |
| --- | --- |
| HDMI | Tunnels out as Dolby MAT 2.0, the AVR lights up the Atmos indicator |
| AirPods | Renders spatially |
| Plain Bluetooth A2DP / LE | Downmixes the bed channels to stereo natively |

The route never changes the engine's decision. A JOC track is signaled in the playlist as `ec-3`, the same CODECS string as a non-JOC EAC3 5.1 track, so AVPlayer accepts it everywhere and the bitstream is never re-encoded for a route reason. The engine emits an explicit `[HLSVideoEngine] EAC3+JOC Atmos: stream-copy engaged; ...` diagnostic on every Atmos session.

**`CHANNELS` on the audio rendition.** `CODECS` cannot carry the distinction. A JOC track is signaled `ec-3`, the same string a non-JOC E-AC-3 5.1 track gets (#34: never `ec+3`, which tvOS 26.5 refuses). So that attribute says nothing about objects either way, and the `dec3` box sits a layer below the playlist. The master's `EXT-X-MEDIA:TYPE=AUDIO` tag therefore carries `CHANNELS`. Apple's HLS Authoring Specification requires it on every audio rendition. Dolby's DD+ Online Delivery Kit defines it for object audio as the count of decodable objects, a slash, then `JOC`.

- The engine writes `CHANNELS="16/JOC"` for a stream-copied E-AC-3 JOC rendition, and the plain served channel count otherwise (`CHANNELS="6"` for a 5.1 bed).
- A source whose audio never reached the variant advertises no rendition, and so gets no attribute.
- **Untagged JOC (AE#726).** An untagged JOC stream copy still gets a rendition: `NAME="Dolby Atmos"`, no `LANGUAGE`, `CHANNELS="16/JOC"`. That rendition forces the master on an SDR source the same way a language does. AVFoundation lists it as one audible option named "Unknown" (measured on macOS against Dolby's untagged JOC test signal). A master without that rendition builds no audible group at all. An untagged track that is not object audio still gets no rendition, so no other untagged source changes route.

Two things decide the value:

- **Stream copy.** The JOC form is gated on the delivery being a stream copy as well as on the source probe. A JOC source whose stream-copy probe was rejected and which fell back to the audio bridge has no objects left in its segments and must claim none.
- **Muxer parameters.** The count is read from the codec parameters the muxer was configured with, not the source's, so a bridged track reports the encoder's layout.

The literal `16` is the object count that Dolby's delivery kit and Apple's own Atmos masters carry. Strictly, it is `complexity_index_type_a` from the `EC3SpecificBox`, which is not available at the playlist layer.

**Objects that decode to silence.** Some E-AC-3 JOC tracks play silent through Apple's object decoder while their 5.1 core is fine. AVPlayer picks the decoder from the `dec3` box. With the JOC extension it opens the object decoder (`ec+3`), without it the plain E-AC-3 decoder (`ec-3`), which plays the core. This was measured on a user report (Dune: Part Two, 768 kbit/s DD+ JOC, iOS 27.3 and macOS 27). The engine's segments played silent in AVPlayer and Safari, an `ec+3` AudioConverter returned exact zeros on every channel in every output layout, and another JOC title through the same path played. The same segments behind an init without the extension played with sound, from the first segment and after a discontinuity.

So a stream-copied JOC session decodes its first muxed frames both ways on a side queue (`EAC3JOCObjectsProbe`):

- One object sample that is not zero decides for the objects. A healthy track decides on its first audible frame and its init stays as muxed.
- About 1.5 s of audible core (peak at -60 dBFS or more) with every object sample at zero decides that the objects are silent. The init then goes out without `flag_ec3_extension_type_a` and `complexity_index_type_a`, and the track plays as its 5.1 core without Atmos.
- Both decodes write 8 channels (7.1). In stereo the converter can leave out centre dialogue, so the probe can mistake audible objects for silence.
- Anything else, a quiet opening that lasts 20 s of frames, no `ec+3` decoder, a decode error, keeps the extension, as every session did before.

The first request for the init waits up to 1.5 s for that decision, and only a track that has not decided by then pays it. The form served first holds for the whole session, versioned inits included. When a probe had frames and its `ec+3` decoder still did not open by then, it stops, and later sessions in the process wait only 0.3 s until a probe opens the decoder again. Up to eight frames that fail to decode are skipped. On macOS the object decoder exists only once the process registered it, so the probe starts `AtmosDecoderPrimer`. The decoders are released as soon as the probe has decided.

When the init went out without the extension, `activeAudioDecoder` reads `Stream-copy (EAC3 5.1 core; Atmos objects decode silent)` instead of `Stream-copy (EAC3+JOC Atmos)`. `audioTracks` keeps `isAtmos`, since the track does carry Atmos. One `[JOCProbe]` line names the decision. A verdict that arrives after the init went out with the extension is logged as a warning and changes nothing. The master keeps `CHANNELS="16/JOC"`, which measured as making no difference to the decoder choice.

Two gaps remain. A verdict that lands after the init went out (a quiet opening or resume point that lasts past the wait) cannot change a VOD session, whose playlist is fixed. And the software host's compressed JOC route (`SoftwareEAC3Passthrough`, `objectAudioRendering` or the Profile 7 FEL route) hands the renderer the same object decoder without this check.

With the 7.1 check, a healthy track kept Atmos on tvOS 26.6.1. A track with truly silent objects has yet to be tested there. It is still unclear whether a receiver using its own decoder over HDMI passthrough could play objects that tvOS decodes as silence.

**`dec3` / `dac3` from Matroska.** Matroska CodecPrivate does not usually carry the pre-parsed `dec3` / `dac3` box content the mov muxer needs at `avformat_write_header` time. So the muxer is configured with `+delay_moov` (alongside `+empty_moov+default_base_moof+frag_custom`):

- The moov atom is deferred until the first fragment-cut flush. By then packets have flowed through `mov_write_packet`, and libavformat's `handle_eac3` / `handle_ac3` have populated the sample-entry boxes from the actual packet bitstream.
- The first cut emits the deferred ftyp+moov (routed by `FragmentSplitter` to init.mp4). Later cuts emit normal moof+mdat.

Net effect: EAC3 / AC3 from Matroska direct-play stream-copies cleanly with valid sample entries, and the host does no manual bitstream parsing.

**A dependent substream needs FFmpegBuild 3.7.0 or later.** A Blu-ray style DD+ track is an AC-3 core syncframe (`bsid 6`) followed by an E-AC-3 dependent syncframe that carries the height channels and the objects. Stock `handle_eac3()` gets two `dec3` fields wrong for that shape:

- `chan_loc` is taken from the dependent `chanmap` with a shift and mask that do not match ETSI TS 102 366 F.6.2.3 (fixed upstream as `f10fdd6310`, master only).
- `complexity_index_type_a` is read from the independent substream alone, so the TS 103 420 extension is dropped.

The box then describes a bare 5.1 bed, and an Atmos receiver reports multichannel PCM (AE#728). FFmpegBuild's `patch_ffmpeg_eac3_dec3` fixes both in the muxer. Measured on a 5.1.2 source with `chanmap = 0xA010`, the payload goes from `14 00 0C 0F 02 00` to `14 00 0C 0F 02 40 01 10` (`chan_loc` `0x040` is Lvh/Rvh; `01 10` states the extension and 16 objects). A track whose objects sit in the independent substream already gets a correct box and is unchanged.

### TrueHD Atmos with heights

**The problem.** Apple TV cannot bitstream TrueHD, and no Apple platform hands a third-party app a compressed bitstream output. So the audio bridge decodes a TrueHD track and re-encodes its 7.1 channel presentation (`audioBridgeMode`). For TrueHD Atmos that loses every height and every object position before the audio leaves the engine.

**The option.** `LoadOptions.objectAudioRendering = .render(layout)` keeps them (AetherEngine#731). The engine builds the `SpatialSpeakerLayout` bed the host names (5.1.2, 5.1.4, 7.1.2, 7.1.4 or 9.1.6, as `SpatialSpeaker` positions in CoreAudio's channel order) out of the stream's own lossless 7.1 (or 5.1) presentation, steered by its Atmos object presentation (see [How the bed is built](#how-the-bed-is-built)), and hands that bed to the system as PCM, or as APAC over AirPlay ([PCM or APAC](#pcm-or-apac)). tvOS sends it to an Atmos receiver or soundbar as Dolby MAT, the same way it delivers its own spatial content. iOS plays it as Spatial Audio.

**Why it is opt-in.** It is a trade: the rendered bed, PCM or lossy APAC at several Mbit/s, in place of the lossless 7.1 the channel bridge delivers.

- It applies only to TrueHD that FFmpeg marks as Atmos, at 48 kHz, on OS 26 or later. Anything else, and any failure to start, keeps `audioBridgeMode` with the audio intact.
- It runs on every on-demand path: the AVPlayer route, the software host, and audio-only files on the FFmpeg host (AE#781). Live keeps the channel bridge.
- To learn before playback whether a TrueHD track carries Atmos, `probe(url:detecting: .atmos)` reads its major sync and answers in `TrackInfo.trueHDAtmos` (`.atmos`, `.noAtmos` or `.unsettled`; #1035).
- The decoder and the bed regression are an optional component, compiled only with the `TrueHDObjectAudio` package trait, off by default. Built without it, TrueHD Atmos keeps the channel bridge whatever the option asks, and the session log says so ([Installation › Optional components](installation.md#optional-components)).
- Silo built the first implementation in its fork: an exact object render, since replaced by this path.

#### PCM or APAC

The bed leaves the engine as 24-bit PCM or as Apple Positional Audio (`SpatialBedFormat`).

| Option | Format |
| --- | --- |
| `.render(layout)` | Chosen at load: PCM, unless the route plays over AirPlay (an AirPlay port in the session's route, or on macOS an AirPlay default output device), then APAC. visionOS follows iOS without a measurement of its own. |
| `.lpcm(layout)` | Always PCM |
| `.apac(layout)` | Always APAC |

**PCM.** Muxed as `ipcm` with a custom channel layout in the bed's own order. movenc writes it as a `chnl` box that AVFoundation reads back as exactly `Atmos_7_1_4` / `Atmos_9_1_6` (measured on macOS 27 with FFmpeg 8.1), so nothing is reordered. The master reads `CODECS="…,ipcm"`. It costs 1.15 Mbit/s per bed channel (18.4 Mbit/s for 9.1.6) on the loopback, and no encode at all. FLAC and ALAC stop at 8 channels, which is why the lossless form for a bed with heights is PCM.

**Measured 2026-10-28**, with one noise burst per channel:

- Apple TV 4K (tvOS 27) into a Sonos: 12 and 16 channels of PCM over HLS reached the receiver as Dolby Atmos with every channel on its own speaker, with Continuous Audio Connection off. Through the software host's sample-buffer renderer the same held with `AtmosOutputActivator` running, as it does there.
- iPhone with AirPods and spatial audio: every channel played in place.
- MacBook Air (macOS 27): every channel in place through its own speakers and through AirPods, over HLS and through the renderer.
- Over AirPlay to that Sonos, neither form arrived as more than stereo. APAC is the one that has played as Atmos to a HomePod pair (#834), so AirPlay keeps APAC.

#### How the bed is built

**Decoding.** [LibTrueHD](https://github.com/superuser404notfound/LibTrueHD) decodes two presentations from every access unit:

- the stream's highest channel-based presentation, Dolby's own lossless 7.1 (or 5.1) rendering of the mix;
- the object presentation: the bed elements and up to 15 dynamic objects with their object audio metadata.

The object presentation is decoded without matrix interpolation. LibTrueHD 3.2.0 leaves the interpolating decode out of its binary, and the engine's handle discards the values too. So on a stream that interpolates (a mix with moving objects; static mixes do not) the element signals are approximate. They never reach an output.

**The regression.** `BedRegression` builds every output as a linear combination of the channel presentation, per frequency band (a 2048-point STFT with a 512-frame hop, 64 log-spaced bands, `W · bed` with `W = R · A`):

- `A` is the least-squares regression of the elements on the bed, from their cross-spectra with it and the bed's own covariance, smoothed over about 20 ms.
- `R` is the elements' gains into the layout.

So each output takes from the bed exactly the part of it that belongs to the elements the layout places there. No element is reconstructed from the bed or mixed into an output.

**Cost.** Each hop runs through Accelerate. Per band, the statistics are one matrix product of the spectra with the conjugated bed, and the weights are interpolated across the bins with `vDSP_vlint`. On an M1, 16 elements into 9.1.6 take about 53 ms of CPU per second of audio, and about 90 ms in a host's Debug build, which compiles the package without optimisation. With the earlier per-bin Swift loops a Debug build took 5.8 s per second of audio and stalled playback (AE#1106). Numbers: [measurements.md › Bed regression in a Debug build](measurements.md#bed-regression-in-a-debug-build-ae1106).

**Energy bound.** Per band the output carries 0.9 to 1.6 times the bed's energy (a constant-power layout over Dolby's 7.1, whose objects measure 0.7 to 1.0 in power, lands inside). An element the decode got wrong can misplace energy but not add or remove it, and the output cannot click. The LFE is the bed's own.

**Accuracy.** Compared against the exact decode and mix of earlier releases, on 30 windows of ten films plus Dolby's Unfold demo:

- On mixes without interpolation the two agree to 40 to 45 dB.
- On mixes with it, the heights stayed within 0.15 dB at a correlation of 0.997 and above, except in two extremes (Unfold, 0.987; a window of *The Matrix* with a loud overhead effect, 0.81).
- In an A/B on an Apple TV into a Sonos Arc the difference was not audible.

**Latency.** The regression adds a latency of 2048 frames, which the bridge keeps off the timeline (the first packet still sits at its source position) and runs out at a segment cut, a restart and the end of input.

**Panning.** The layout gains are allocentric, the model Atmos metadata is authored in. The room is a unit cube, and a position is balanced constant-power between the two speaker planes that bracket its height, the two rows that bracket its depth and the two speakers that bracket its width, so moving an object never changes its loudness.

- Ceiling speakers sit where ETSI TS 103 448 puts them, a quarter of the room in from each wall rather than in its corners. An object on the ceiling a third of the way back plays mostly from the front tops, as Apple's own Atmos render places it.
- A 5.1 bed's surrounds sit halfway down the side walls, also as TS 103 448 places them, so on 5.1.2 and 5.1.4 an object at the back wall stays on them.
- Every element is a point source at its position with its gain. Object size, snap, zone masks, screen anchoring and the elevation switch are not read, and a metadata update applies as it stands, without a ramp.
- After a seek, decoding resumes at the next major sync, and the stream's first object metadata follows it up to 32 ms later. The decoder holds the audio in between and plays it at that metadata's positions, rather than leaving every object silent until it arrives (it waits at most 100 ms).
- The same panner routes DTS:X's channels (see [DTS:X with heights](#dtsx-with-heights)).

#### Track choice

With the option on, the automatic audio pick prefers a TrueHD Atmos track over the other tracks of the same language: of the `preferredAudioLanguages` match, or of the session's default track when no preference decides it. In a file whose audio tracks carry no language tag at all, it replaces the default with the first one.

- It never crosses a language or a dub (a region or script both tags state and disagree on).
- It never picks a commentary or an audio description for it.
- It applies only where the bed can be rendered: a VOD video session, on the loopback route or the software host, on OS 26 or later.
- An explicit `audioSourceStreamIndex` passed to `load` still wins.

Without this, a film carrying DTS-HD and TrueHD Atmos in one language usually opened on whichever the container listed first.

#### Atmos on the receiver (tvOS)

tvOS sends APAC over HDMI as Dolby MAT, and some sinks show Dolby Atmos for it on their own, but not all. A Samsung HW-Q990C soundbar fed by an Apple TV 4K (tvOS 27.2) played APAC without ever showing Atmos, although `AVAudioSession` reported a MAT format throughout.

**`AtmosOutputActivator`.** While a rendered session plays (TrueHD Atmos or DTS:X, as APAC or as PCM), the engine loops a silent E-AC-3 stream signalled as Dolby Atmos on a second, unmuted player. On the same setup, this brought the soundbar to Atmos before the first frame and kept it there across a seek. Nothing the app can read (`AVAudioSession`'s output format or channel count) tracked the indicator, so only the sink can confirm it.

- The stream is 2 s of digital silence written bit by bit from the E-AC-3 and object audio specifications (`Scripts/make-silent-atmos.swift`).
- It plays only while the engine's player plays or waits to play a rendered item on a route whose every output is HDMI, and is released otherwise.
- **Its player goes with the stream.** The second player is built when the stream starts and thrown away when it is released, at `stop()` too. Kept around paused and empty, it held an Apple TV 4K's HDMI route (tvOS 27.3) in its 32-channel layout, and on an engine reused across titles the next title's 5.1 PCM reached the receiver as Dolby Atmos (#1081).
- **Pause grace.** A pause does not stop it at once. It keeps playing for 60 s and pauses only if the engine's player is still paused then, because stopping it let the output leave Atmos, and a Samsung HW-Q990H re-locked on every resume and scrub (#848). The grace is bounded so a long pause does not keep the receiver busy, and it ends before tvOS's shortest screen saver delay.
- **Play/Pause during the grace.** tvOS picks what the Siri Remote's Play/Pause button sends from whether the app plays audio, and the stream counts. So during the grace a press meant to resume arrives as a `pause` command. Where the engine answers the remote commands, it treats a `pause` that arrives while it is paused and the stream still plays as `play` and resumes (AE#1284). Before that, the button could not resume for up to 60 s. A title that goes out as [bitstream](#bitstream-passthrough-to-the-receiver-tvos-experimental) gets the same treatment for the whole pause, because Remote IO plays idle frames through it.
- **DTS:X.** A rendered DTS:X programme runs it too. tvOS carries a bed with heights over HDMI only as Dolby MAT, so the receiver shows Dolby Atmos for an intact DTS:X bed either way. Without the stream, the Sonos above, with Continuous Audio off, kept a DTS:X bed rendered to PCM on stereo.
- **AirPlay.** Not run. There is no sink indicator to light, and the second player restarting beside the programme on resume left a HomePod pair silent after a pause (#834).
- iOS and macOS do not run it.

**On the software host** (the Dolby Vision FEL route), the activator runs the same way while its renderer receives a rendered bed (TrueHD Atmos or DTS:X, APAC or PCM, and on tvOS E-AC-3 JOC decoded by the system into a PCM bed) or compressed E-AC-3 JOC.

- On tvOS the renderer plays compressed E-AC-3 JOC silent (Apple TV 4K, tvOS 27, HDMI). So there `SoftwareEAC3AtmosDecoder` decodes it with the system's Atmos decoder into the bed whenever the bed is PCM. Over AirPlay the compressed route stays.
- Only the PCM decode of the source never runs the activator, on this host and on the audio-only one.
- With a PCM bed the renderer needed it: the Sonos above stayed on stereo PCM without it.

**On the audio-only FFmpeg host** (AE#781) the activator runs under the same rule as on the software host, following that host's transport.

#### Peak limiter

A linked peak limiter sits between the renderer and the encoder. The APAC encoder carries samples over full scale through unchanged (a tone at amplitude 4.0 decodes back at 4.001), and a rendered bed can get there, since object gains reach +15 dB and up to sixteen elements sum into one speaker.

- One gain for every channel, so no object moves.
- Instant attack, so nothing leaves above −0.18 dBFS without a lookahead delay that would shift the audio against the picture.
- It has a 250 ms release.
- A bed under the threshold passes bit for bit.

#### Cost

Decoding the object presentation and encoding APAC each take about one core (a PCM bed has no encode). On Dolby's Unfold demo (27 s, M1, release build):

| Stage | Time |
| --- | --- |
| TrueHD decode | 1.36 s (0.92 s since LibTrueHD 2.2.0, 0.60 s through its C API since 2.3.0) |
| APAC encode | 1.26 s |
| Rendering plus limiting | 0.06 s |

**Pipelined encode (`APACEncodePipeline`).** Apple's encoder runs on one thread, so the bridge hands each rendered 2048-frame chunk to a serial encode queue and decodes the next chunk meanwhile. On the whole sample that cuts 2.73 s to 1.75 s, and to 1.40 s with LibTrueHD 2.2.0's faster decode: 19x real time, against 10x in series. The encoder is the slower half, so the decoder does not set the pace. That time is what a seek past the produced range waits for before its first segment, so a seek is the one place the trade shows.

- The queue inherits the producer's QoS.
- A pool of three chunk buffers holds the producer at most two chunks ahead of the encoder.
- The producer waits for the queue (`settle()`) before a keyframe advances its segment cutter or a write cuts the open segment. So every packet is routed as the encode in series routed it, and every segment carries the same audio, byte for byte. Those waits cost about 0.1 s of the sample's overlap.
- `APACEncodePipelineTests` checks that against a second encoder fed in series. It compares decoded audio (signal to error ratio above 60 dB), not bytes: two encoder instances do not always write the same packets for the same PCM. On an M6 under macOS 27.0.1 they never did, and on an M1 they always did (#1063).

#### What the session log says

- `[SpatialAudioBridge] object configuration` names the presentation (`LFE + 15 objects` for Dolby's Unfold demo).
- A `bed levels` line gives each bed channel's RMS and peak with its CoreAudio name, how many objects were active and how many elevated, the LFE element's level and gain, and the limiter's work over the same window when it had any. It comes after the first 5 s of audio (and again after every seek), then every 30 s.
- The decoder waits for a major sync after a start or seek, so a decoder that returns nothing for 1200 packets in a row, a second of TrueHD, is reported as one that produces nothing, the same failure the channel bridge reports.

The object counts reach a host too, once a second, as `LiveTelemetry.objectAudio`, so a stats panel can say how many objects play and how many overhead without reading the log.

### DTS\:X with heights

**The problem.** DTS:X reaches the bridge the same way TrueHD Atmos does. Apple TV cannot bitstream DTS-HD, so `audioBridgeMode` decodes the lossless 7.1, and on a DTS:X track that 7.1 is a compatible downmix into which the encoder folded the four height channels.

**The option.** `objectAudioRendering = .render(layout)` keeps them, in a build with the `DTSXObjectAudio` package trait (off by default; without it DTS-HD keeps the channel bridge whatever the option asks, [Installation › Optional components](installation.md#optional-components)). A DTS-HD Master Audio track is decoded by FFmpeg's own `dca` decoder into the same bed regression and limiter as TrueHD Atmos, and leaves as PCM or APAC the same way ([PCM or APAC](#pcm-or-apac)). The engine side is a channel mapping (`DTSXObjectAudioDecoder`). No library comes in for it: FFmpegBuild patches the decoder (#798).

#### The standard presentation

DTS:X's standard presentation is a 7.1 bed and four fixed heights (the top front and top back pairs). Each height is folded at -3 dB into the bed speaker under it (top front left into L, top back left into the left rear, and so on), so that a 7.1 decoder plays the whole soundtrack.

**Decoding the heights.** The heights travel in a regular XLL channel set at the end of every lossless frame, behind their own syncword. Upstream FFmpeg recognises that syncword (it is what makes it label a track "DTS-HD MA + DTS:X") but then skips the channel set. FFmpegBuild's patch decodes it with FFmpeg's own XLL code. With the decoder option `x_heights`, which `DTSXObjectAudioDecoder` sets, it outputs 7.1.4: the bed exactly as coded (heights still folded in), next to the four heights. Without the option the decoder's output is unchanged.

**Rendering.** Nothing is subtracted from the bed. Every output is built from that bed alone by `BedRegression` in its fold mode: `W = D + (R − D · F) · A`.

- The bed plays on its own speakers.
- Each height moves the part of the bed the regression attributes to it (its cross-spectra with the bed over the bed's covariance, per band, about 20 ms of memory) from the speaker it is folded into to its own.
- The heights are statistics only and never play themselves.
- The fold `F` is the format's, not read from the stream's private metadata. Every frame of twelve DTS:X tracks measured (eight *Harry Potter* films, two *Shrek* films in two languages, *Mary and the Witch's Flower*) stated the same one.

**Accuracy.** Against the exact separation on 21 windows of seven of those films, the heights stayed within 0.14 dB at a correlation of 0.994 to 1.000 wherever they carry 0.3 % of the energy or more, 29 to 49 dB overall. The weakest seconds are nearly silent heights, 37 to 74 dB under the programme.

**Energy bound.** A height alone legitimately carries twice its folded energy, so the energy bound here is 0.5 to 2.5 times the bed (TrueHD's 0.9 to 1.6 would cost up to 14 dB).

**Latency.** The regression's 2048 frames, kept off the timeline.

**Layouts.** Each of the twelve channels has its own speaker, so DTS:X is rendered into the two layouts that carry all twelve one to one, 7.1.4 and 9.1.6.

A smaller layout (5.1.2, 5.1.4, 7.1.2) renders DTS:X as 7.1.4 instead. The host can set the layout to match the room, and the receiver maps the 7.1.4 bed onto its own speakers, the same as it does with tvOS's own Atmos. Nothing is panned, and a chain that cannot take twelve channels gets the 7.1 it would have had from the channel bridge, since tvOS folds the bed itself.

A host that wants TrueHD Atmos in the small layout but DTS:X on the 7.1 channel bridge sets `LoadOptions.rendersDTSXObjectAudio = false` (#1060). That holds for every DTS track of the load, so a file with both tracks plays either one without a reload.

#### The alternate presentations

Some streams use an alternate presentation (FFmpeg labels some "DTS-HD MA + DTS:X IMAX"; Trinnov's "Experience" trailer is another). They carry the same four fixed heights after one to five object channels, behind their own syncwords (`0xF14000D0`, `D1`, `D3`, `D4`).

- The same `x_heights` option finds their height channel set behind a CRC-protected prefix and two control blocks and outputs it like the standard one.
- The object channels are never decoded and stay in the bed, where the encoder folded them.
- They render the same way, with one difference: the profiles fold their heights at different gains. The decoder exports which presentation the heights came from (`x_presentation`), and `DTSXObjectAudioDecoder.foldGain(presentation:)` maps it to the profile's fold, never to the stream's metadata.

| Presentation | Height fold |
| --- | --- |
| Standard | -3 dB |
| D0 | Unity (measured to the LSB) |
| D1, D3 | -3 dB |
| D4 | Not measured: refused, plays as its 7.1 bed |

The D0 / D1 / D3 folds are as harletty-bridge's dca analysis measured them. On *Bad Boys for Life* (D0, 7.1.4 plus one object) every frame of a 60 s excerpt decoded its heights, and the bed stayed bit-identical to the plain 7.1 decode. The heights' coupling into L / rear left and R / rear right summed to 1.07, 1.03, 1.01 and 1.01 there, against 0.62 and 0.74 for the rear pair of the -3 dB standard presentation measured the same way.

An alternate stream whose frames carry no heights (the object-only variant on a 5.1 bed) also plays as its 7.1 bed.

#### Which tracks

The probe labels DTS:X from the frames it read, and some DTS:X it does not label at all (Trinnov's "Experience" trailer, whose extension FFmpeg does not recognise). So every 48 kHz DTS-HD MA track is offered to the decoder, and its decoded frames decide:

- The track renders on the first frame that comes out as 7.1.4.
- It is refused after eight that do not (a stream entered inside a peak-bit-rate smoothing period decodes its first frames from the lossy core alone).
- A stream that turns out not to be 48 kHz is refused on its first frame.
- A refused track, or one without a verdict, keeps `audioBridgeMode` with its lossless 7.1 as before.
- Lossy DTS (core, ES, 96/24, High Resolution) is never offered.

**The peek.** The engine shows the frames to the decoder through the demuxer's peek (`peekPackets`), which holds what it reads for the producer, so deciding costs no extra read and no seek. On a resume the demuxer is put where the first producer starts before the peek, not after it, and the frames there decide. The peek holds at most 512 packets or 24 MiB, every stream's included, and gives up without a verdict past either.

**Automatic pick.** The automatic audio pick prefers a track FFmpeg labels DTS:X the way it prefers TrueHD Atmos. A plain-labelled DTS:X track is rendered when it is the track that plays, but cannot be ranked before playback.

#### Seeks

A DTS-HD Master Audio frame is lossless only against the core decoder's filter and predictor history, which a stream entered mid-way does not have. The first frame after a seek decodes distorted (over 120 seeks into five DTS:X streams, its error was a median 2.7 dB below the signal), and the next can still err by -16 dBFS.

The decoder therefore decodes the first two frames after a start or seek without output, and counts them on its input timeline. The bridge's first encoded frame sits 21 ms after the segment's start, where those frames end, and nothing fills the gap. The first block then differs from a continuous decode by at most -33 dBFS, and the output is bit-identical again within about ten frames.

#### On the receiver

Over Jellyfin on an Apple TV 4K (tvOS 27.2), *8 Mile* and *The Bourne Identity* played as APAC with the soundbar showing Atmos, from the middle of the film and across seeks (back to playing in 0.7 to 2.2 s), with the same `AtmosOutputActivator` TrueHD Atmos uses. *Arrival*, plain DTS-HD MA, was refused on its first frame and showed PCM.

Those runs predate the decoder in FFmpeg. The activator still runs for a rendered DTS:X bed, like for every rendered bed (7.56.0), see [Atmos on the receiver](#atmos-on-the-receiver-tvos).

#### What the session log says (DTS:X)

- `[HLSVideoEngine] DTS-HD MA track is DTS:X 7.1.4 (first frame, 3 ms)` names the layout the verdict found.
- A refusal names its reason:
  - `no DTS:X extension in the standard presentation, 8 channels`
  - `DTS:X in an alternate presentation without heights, which plays as its 7.1 bed` (a stream FFmpeg labels IMAX whose frames carry none)
  - `DTS:X in alternate presentation 0xd4, whose height fold is not known, which plays as its 7.1 bed`
- A frame whose height channel set does not decode keeps the 7.1.4 layout with silent heights and the bed as coded, and libavcodec logs `DTS:X height channels not decoded, output silent heights`.
- A layout other than 7.1.4 or 9.1.6 logs `DTS:X is rendered into 7.1.4 instead of 5.1.2, the smallest bed that carries its channels one to one`.
- The `object configuration` and `bed levels` lines are the same as for TrueHD Atmos. So is the 1200-packet silence report: at 512 samples a DTS frame, that is 12.8 s of DTS, against a second of TrueHD.

### Bitstream passthrough to the receiver (tvOS, experimental)

`LoadOptions.audioBitstreamPassthroughCodecs` names the codecs that go to the receiver undecoded, so the receiver decodes the original track and shows its format. Empty by default, which decodes everything. `BitstreamCodec.compressed` is Dolby Digital, Dolby Digital Plus and the DTS core. `BitstreamCodec.lossless` adds TrueHD and DTS-HD whole, built for an AV receiver on the Apple TV's own HDMI output.

Each codec is its own choice, because sinks differ per format. A Sonos decodes TrueHD but not DTS-HD, so it takes `[.ac3, .eac3, .dts, .trueHD]`: TrueHD goes whole, and a DTS-HD track goes as its core (AE#1327). A DTS-HD track goes whole only with `.dtsHD`, as its core with `.dts`, and decodes with neither. With both, it also goes as its core where the session refuses 192 kHz. With `.dtsHD` alone it decodes there. A plain DTS track needs `.dts`.

**What needs an extra switch.** Dolby Digital, Dolby Digital Plus, DTS and DTS-HD go out in stereo and work with public APIs alone. TrueHD goes over eight channels, and tvOS runs those on a clock that turns the bursts into noise. The only known way around it is a property Apple does not document. It is compiled only with the `BitstreamMediaClock` package trait and set only with `LoadOptions.audioBitstreamMediaClock`. Without both, TrueHD decodes. See "The output clock" below.

The older switches still work and map onto the set. `audioBitstreamPassthrough = true` adds `BitstreamCodec.compressed`, `false` empties it. `audioBitstreamPassthroughLossless = true` adds `BitstreamCodec.lossless`, `false` takes it out. As before, the lossless switch only counts while passthrough is on, in whichever order the two are set. Both are deprecated.

**How it works.** tvOS has no API for a compressed HDMI stream, but it passes PCM to HDMI unchanged. FFmpeg's `spdif` muxer (FFmpegBuild 4.2.0) wraps each frame into an IEC 61937 burst, which is the compressed stream disguised as PCM. The receiver finds the burst's sync words and decodes what is inside. The bursts go to the sample-buffer renderer as 16-bit PCM:

| Codec | Sent as (`BitstreamCodec.compressed`) | With `.dtsHD` / `.trueHD` |
| --- | --- | --- |
| AC-3 | stereo at the source rate | same |
| E-AC-3, with or without Atmos (JOC) | stereo at four times the source rate (192 kHz) | same |
| DTS core | stereo at the source rate | same |
| DTS-HD MA / HRA, DTS:X | its DTS core, so the receiver shows DTS 5.1 | whole, as type IV at 192 kHz stereo. Each frame too large for that goes as its core. With `audioBitstreamDTSHDHighBitRate`, over eight channels at 192 kHz instead (below). Where the session refuses 192 kHz, its core, if `.dts` is in the set too |
| DTS Express | not sent: it has no core, and the muxer refuses its frames | same |
| TrueHD, with or without Atmos | not sent: the engine decodes it, its object renderer takes Atmos | whole, in Dolby MAT frames over eight channels at 192 kHz, if tvOS grants eight channels |

Source rates other than 48 and 44.1 kHz (DTS 96/24, 32 kHz AC-3) have no transport and decode. TrueHD also goes at 96 kHz.

**Why `.dts` sends DTS-HD as its core.** The muxer packs DTS-HD (type IV, stereo at 192 kHz), but neither Sonos decodes it, and the core is what every DTS receiver understands. The peaks of a lossless DTS:X stream are often larger than the 192 kHz stereo transport (about 6 Mbit/s), so some of its frames go as the core.

With `.dtsHD`, only the frame that does not fit goes as its core, and the next one is whole again (`dtshd_fallback_time` 0, AE#1302). FFmpeg's default sends the core alone for 60 s after one such frame. A DTS:X track overflows several times a second, so the core never let go, which most likely is why a Samsung HW-Q990F showed plain "DTS" (not retested yet). With the per-frame fallback a Denon AVR-X1700H showed DTS-HD, with short drops to the DTS core on the frames that did not fit (about 8% on a DTS:X clip, measured by a tester with the same muxer settings in a test app).

On whole films the share was higher: 16 to 57 % of the frames of two DTS:X tracks did not fit, and the Denon then kept switching and dropped out (JordanDelorme). A DTS-HD MA 7.1 film without X went to plain DTS only in loud songs and back on its own on an AVR-X1800H (mikhoeg-stack). `AETHER_BITSTREAM_DTSHD_FALLBACK_S` (whole seconds, 0 to 60) holds the core that long after a frame that does not fit, to hear whether fewer switches drop out less. A seek starts a fresh muxer and so ends a hold early. A value outside 0 to 60 is logged and ignored. The default stays 0, because two Denons want opposite values:

| Receiver | 0 s | 10 s |
| --- | --- | --- |
| AVR-X1800H (mikhoeg-stack, read off the receiver's status) | A DTS:X film never left DTS-HD, a DTS-HD MA 7.1 film switched 5 times in 70 s | 3 switches on the DTS:X film, 1 on the other, which then stayed DTS |
| AVR-X1700H (JordanDelorme, by ear, a DTS:X demo) | A clearly audible dropout at every switch | One dropout, then DTS to the end of the clip |

A track that overflows often never leaves the core at 10 s, most likely because each frame that does not fit starts the hold again. The X1700H shows "DTS-HD MSTR" and never "DTS:X" over the stereo transport, also with FFmpeg's own `-f spdif` output.

**Decoding DTS:X instead (`LoadOptions.audioBitstreamDecodesDTSX`).** For a receiver that drops out at these switches. A DTS:X track then decodes, so it stays lossless and keeps its heights with `objectAudioRendering`. It does not go as its DTS core either. DTS-HD without X and plain DTS still go to the receiver. On a Denon AVR-X1700H this ended the dropouts of a DTS:X demo, and with `objectAudioRendering` the receiver showed Dolby Atmos (JordanDelorme, AE#1302). With `audioBitstreamDTSHDHighBitRate` on, DTS:X goes whole over eight channels, where every frame fits, and decodes where tvOS refuses them. Off by default.

The choice goes by the profile FFmpeg reads while probing. FFmpeg knows only two of DTS:X's markers, so a DTS:X track it calls plain DTS-HD MA still goes to the receiver. A DTS-HD MA track without X that overflows in loud scenes does too.

#### Dialogue level (dialnorm) of Dolby bitstreams

`LoadOptions.audioBitstreamIgnoresDialnorm` (off by default) stops the receiver from turning Dolby Digital and Dolby Digital Plus tracks down.

Each frame of such a track names the level its dialogue was mixed at, from -1 to -31 dB. A decoder that follows it lowers the track until dialogue sits at -31, so a track marked -27 plays 4 dB quieter. With the option the engine writes -31 into every frame before it wraps it, and corrects the frame's checksum. The sound itself is not touched (`DolbyDialnorm`).

- **Bitstream only.** Decoded tracks need no option. Neither FFmpeg's decoder as the engine opens it nor Apple's applied the level in a measurement with AC-3 (-20 and -31 came out equally loud).
- **AC-3 and E-AC-3 only.** TrueHD and DTS go out unchanged.
- **Atmos may get lost.** The object data of a DD+ Atmos track can carry a check of its own that covers the old level, and that one cannot be redone. A receiver that tests it may play the track without Atmos. Nobody has tried it on a receiver with this engine yet.
- **Loudness differs more between tracks.** Evening that out is what the level is for.
- The log names the level of the first frame: `[Passthrough] E-AC-3 dialnorm -27 goes out as -31`.

The idea came from [CroqueMr's Kodi change](https://github.com/CroqueMr/xbmc/pull/246), which FunnyBoy pointed out. The code follows ATSC A/52.

#### TrueHD, DTS-HD and what receivers do

**Why TrueHD is not in `BitstreamCodec.compressed`.** Its transport is a Dolby MAT frame of fixed size, 24.5 Mbit/s whatever the track's own rate, which needs eight PCM channels at 192 kHz reaching the receiver bit for bit. tvOS grants as many PCM channels as the HDMI sink reports. Behind a TV on eARC that was 6 (Sonos Arc), and on the Beam the 8 granted channels arrived as "Multichannel PCM 5.1, no audio", although the Beam itself decodes TrueHD from other sources. Plain eight-channel PCM (a tone on each channel) arrived at the Beam as "Multichannel PCM 5.1" too, and at 192 kHz as "5.1, no audio", so the mixdown happens behind the Apple TV, in the TV or the soundbar. Many TVs do that whatever their passthrough setting, since the setting applies to a stream the source marks as compressed and an app can only send PCM. Some TVs pass the eight channels untouched, though (see "TVs between the Apple TV and the sink" below).

**TrueHD and DTS-HD whole (`.trueHD`, `.dtsHD`).** Built for an AV receiver connected to the Apple TV directly. Two testers measured it there (AE#1302). Before the engine used Remote IO, TrueHD did not get through (what sinks do now is in the table under "What testers reported so far"):

| Sink, connected directly | TrueHD over eight channels | Same file through Remote IO (Zappy, or a test app with its recipe) |
| --- | --- | --- |
| Samsung HW-Q990F (the engine) | "Multichannel PCM" | Dolby Atmos |
| Denon AVR-X1700H (a test app with the engine's recipe) | "Multi Ch In", no sound | "M In", white noise (a test app with that player's recipe) |

On the Samsung the HDMI side was the same for both players (eight channels, 192 kHz, "Passthrough" in the system log). The difference sits before it. The engine's `AVSampleBufferAudioRenderer` plays through an audio queue that tvOS runs through a time-stretcher even at speed 1, and two channels survive that bit for bit while eight do not. A 7.1 label was refused (-10851), and `audioTimePitchAlgorithm = .varispeed` did not help. Zappy, a tvOS player that had TrueHD and DTS-HD passthrough working first, writes the eight channels through Remote IO (`AURemoteIO`, unlabelled Int16 at 192 kHz), as the tvOS system log showed while it played, and got them through. So the engine does that too.

**Where this route comes from.** Zappy was the reference. On mickey2266's Apple TV and Samsung soundbar it passed TrueHD and DTS-HD through while the engine did not. Most of this route was rebuilt by comparing the two in the tvOS system log. That gave the Remote IO output, its format (Int16, no channel layout) and the start, stop and media clock order. That log is written by Apple's own audio stack (`AURemoteIO`, audiomxd) for every app, and anyone can read it off their own Apple TV. Nothing from Zappy's app went into the engine. The comparisons were done by mickey2266, JordanDelorme and mikhoeg-stack in AE#1302.

**What testers reported so far** (AE#1302). Whether the bursts play depends on the sink and on anything between it and the Apple TV. An app on tvOS can only send PCM, so the sink has to find the IEC 61937 sync words in it by itself, and a TV in between can mix eight channels down first. In these reports, most Samsung soundbars connected directly recognised eight channels, the HW-Q990C and one of three HW-Q990D did not, and the Denon AVR-X1700H took only stereo. The Onkyo TX-NR7100 is the first AV receiver in these reports that played TrueHD, but the report does not say whether a TV sat in between. Not every Samsung soundbar connected directly locks on, though. In Zappy's community list an HW-Q990F and an HW-Q990H played TrueHD, while two HW-Q990 setups and an HW-Q990D gave static or silence on lossless ([passthrough-chains](https://veranuvw.github.io/passthrough-chains/)).

| Sink | Setup | Stereo transport (DD, DD+, DTS, DTS-HD in stereo) | Eight channels (TrueHD, DTS-HD over 8) |
| --- | --- | --- | --- |
| Samsung HW-Q990F | Connected directly | DD+ plays on the HDMI clock and is static on the time-sync clock ("The output clock" below). Tested with the property, not yet with the Atmos clip. DTS:X shows plain DTS, since nearly every frame goes as its core | Needs `audioBitstreamMediaClock`. With it TrueHD and DTS-HD play, even on the first play after a restart. Without it both are static and show as multichannel PCM (mickey2266) |
| Samsung HW-Q995GF | Connected directly, Sodalite 1.2.0 build 18 (7.85.0) | DD, DD+ and DTS play. DTS-HD in stereo stays silent. On 8.0.0 (build 19) a DTS-HD and a DTS:X movie were silent again, although the soundbar showed the right format. The log shows the HDMI clock, 192 kHz in two channels and no gaps in the running stream, so the output is not the cause. Why the soundbar stays silent is not known | TrueHD plays. DTS-HD over eight channels made the picture flicker, then played decoded: the output fell back to two channels once the preference was cleared, see below (FunnyBoy, Discord). A fix is not tested on it yet. In NativePlayer's DTS:X test clips, its full bandwidth types 61, 65, 66 and 210 and the almost full type 205 played. Most limited bandwidth types he tried were silent, though some made the bar show DTS:X. A few played with all of the sound from the front. Limited type 32 played with the right channels, and the bar showed DTS:X. On Apollo 13 with type 32, the German DTS:X track (about half the bit rate of the English one) showed DTS:X and ran clean. The English one (7.2 Mbit/s on average) showed plain DTS. That fits a stereo transport of about 6 Mbit/s, but no log confirms it. What the type numbers stand for is not known |
| Samsung HW-Q990C | Connected directly, two setups in NuvioTVOS (tvOS 27.3 and 27.4 beta) | AC-3 and DD+ Atmos play. DTS-HD failed for one tester, without a log | "Multichannel PCM" and static, TrueHD and DTS-HD alike (bobsupra) |
| Samsung HW-Q990D | Connected directly, two setups in NuvioTVOS before AE#1343 | Not reported | TrueHD Atmos plays. DTS-HD does too, the report does not say over which transport. TrueHD had short dropouts in loud passages, see "TrueHD bursts stay back to back" below. With that fix a tester played the scene that always dropped out before (Dune: Part Two, around 55:00) without a dropout (bobsupra) |
| Samsung HW-Q990D, another one | Connected directly, and behind a Samsung S90F on eARC (Pass-through), in Sodalite | Static with every format when connected directly. Behind the TV, DD+ gave static too. Decoded sound was clean. No log yet (Mozart, Discord) | Static when connected directly |
| Samsung HW-Q990D, a third one | Behind a Sony Bravia 8 II on eARC, 7.85.0 and 7.86.0 (psykix, AE#1321) | The distortion at the start was there on 7.84.0 and gone on 7.85.0. For DTS:X in stereo the soundbar shows nothing | TrueHD Atmos and DTS:X play and show as such. DTS-HD MA 5.1 plays, the soundbar shows nothing for it |
| Samsung HW-Q930B | Connected directly, `main` at f25cb441 (Savahd, AE#1321) | DD, DD+ and DTS-HD play from the start, after a track switch and after a seek. On 7.84.0 each of these began with loud noise | DTS-HD over eight channels is continuous noise (7.85.0). TrueHD not tested |
| LG S80TR | Behind a stock LG G6 on eARC (Pass Through), in NuvioTVOS | DD+ 5.1 plays | TrueHD Atmos plays, with the same dropouts as the HW-Q990D (bobsupra) |
| Samsung HW-Q935GH | Connected directly, a fork before AE#1337 that already used Remote IO | DD and DD+ Atmos play. DTS stays silent, most likely because the soundbar has no DTS decoder | TrueHD Atmos plays (antazidumhalte0j) |
| Sonos Beam | Behind a TV on eARC | DD, DD+ and DTS play on the HDMI clock ("The output clock" below). On the time-sync clock the Beam shows "PCM 2.0". DTS-HD does not play | Arrives as "Multichannel PCM 5.1, no audio" |
| Denon AVR-X1700H | Connected directly | DTS-HD and DD+ play on the HDMI clock ("The output clock" below) from the first second, and after a pause or a seek, once the host left the session alone. On the time-sync clock both are white noise. The engine's 0.3 s Atmos clip gets it the HDMI clock without the property | Noise, TrueHD and DTS:X alike, measured with a standalone probe that never touched the session between plays (JordanDelorme) |
| Denon AVR-X1800H | Connected directly | DD, DD+ Atmos and DTS-HD 7.1 play, DTS-HD drops to its core in loud parts | Open: TrueHD was noise in another player, and eight channels crash the tvOS audio service before any TrueHD goes out (mikhoeg-stack on the 27.4 beta, Tchet on 27.3.1) |
| Onkyo TX-NR7100 | Apple TV 4K on tvOS 27.3, NuvioTVOS 3.6.0. The report does not say whether a TV sits in between | DTS-HD and DTS:X play at 192 kHz, shown as "DTS-HD" | TrueHD Atmos plays, shown as "Atmos". DTS-HD over eight channels is not reported yet (bobsupra) |
| Sony STR-DH790 | Through another app on an older engine release, not known to have used Remote IO | DTS:X plays | TrueHD plays as noise (vZone71) |

**Navigation clicks break the bursts.** tvOS mixes its menu sounds into the same output. A Samsung HW-Q990F user in NuvioTVOS heard loud static with TrueHD and DTS:X on every seek and whenever the playback menu opened, until they turned off Navigation Clicks in the Apple TV's Settings, Video and Audio (reported by bobsupra, AE#1302). An app cannot read or change that setting, so tell users about it.

**TrueHD bursts stay back to back.** The muxer places TrueHD access units in a MAT frame by the bitstream's own input timing. That timing swings against the container's stamps with the bitrate: up to 12 ms in the loud passages of two film clips, 75 ms on a Dolby test clip. So a TrueHD burst always starts where the last one ended. Behind a cut in the container it moves by the length of the cut, unless the muxer filled the missing units with padding itself. A drift over 100 ms moves it too. Up to 7.85.0 every burst more than 5 ms off was moved. That left a hole in the MAT stream or overwrote the end of the last frame, which fits the dropouts testers heard at the same spot on every play (AE#1302, found by bobsupra). The other codecs fill a fixed time per burst and keep the 5 ms.

A sink that has no decoder for a format stays silent for it, so a host should let users turn single formats off. A sink that does not recognise eight-channel bursts plays them as noise or silence, and the app cannot tell beforehand.

**Every transport goes out through Remote IO** (`RemoteIOBurstOutput`), the eight-channel one and stereo alike. The renderer stays in the session and keeps being the master clock, so video, seek, pause and the end work as on every other route. Once Remote IO plays the bursts, the renderer gets none of them and the clock runs with its queue empty. For that the synchronizer stops waiting for enough media before a rate change (`delaysRateChangeUntilHasSufficientMediaData` off), since an empty renderer never has enough. A feeder that paces on the renderer (background audio) paces on the ring instead and stays at most 4 s ahead. Every buffer the renderer gets is also kept in a ring by its frame on the renderer axis. Each Remote IO cycle plays the frames the synchronizer says are due at that cycle's output time. Both outputs write to the same HDMI device and so run on one hardware clock. The cycle only follows the clock after a jump of more than 40 ms (the start, a seek), so the bursts stay contiguous. A stopped clock, a mute or a speed other than 1 plays idle frames instead (zeros), and the next cycle that plays starts exactly where the clock says.

Remote IO is built off the output's lock, on the first burst. The bursts that arrive while it is built wait for it, not in the renderer. If it does not start, the renderer gets those waiting bursts and every later one, muted. With Remote IO attached the renderer is muted for good, and a mute reaches Remote IO instead. If the session takes Remote IO away (an interruption, a media services reset), the renderer gets the bursts back, muted, from 300 ms past the clock on, and the log says `[RemoteIOBurst] lost`.

**A failure is silent, and the engine rebuilds.** The muted renderer only keeps its queue and the clock, because receivers have turned bursts from it into noise. When Remote IO does not start or goes away, the engine rebuilds at the playhead (`AudioOutput.onBurstOutputFailed`), and the new session builds a fresh Remote IO. If that fails too within five minutes, the source decodes until another source loads. A later failure counts as a first one again. An interruption (Siri, a call on a paired device) counts as neither: the session waits for its end and rebuilds then. A media services reset rebuilds right away without counting. The log says `Remote IO did not start, trying Remote IO again` and then `... again, decoding this source`.

**A host leaves the audio session alone while bursts play.** The engine sets the session's mode and sample rate for the transport. A host that sets its category, mode or preferred sample rate during a bitstream title breaks the bursts. One host's Now Playing code put the session back into movie playback and asked for 48 kHz on every play and seek, and every 192 kHz stream turned into white noise on a Denon AVR-X1700H (AE#1302, JordanDelorme). Remote IO checks the session twice a second. When the rate or the mode moved, it logs `[Passthrough] the session's sample rate went from 192000 to 48000 Hz while bursts play: something outside the engine changed the audio session`, and the session takes the failure path above: one rebuild, then decoding. It checks the mode only where tvOS took the switch to `.default`, and it stays quiet once the route leaves HDMI, which the route change handles without counting.

**Why stereo goes through Remote IO too.** Through the renderer, stereo bursts made a Sonos Beam (behind a TV on eARC) play seconds of white noise at the start of a run, after a pause and after a seek, heard with DTS and seen as "PCM 2.0" with AC-3. Leaving out the 300 ms lead-in did not fix it. Through Remote IO with zeros in front, the same DTS episode played clean at all three points (2026-12-20). mickey2266 heard the same noise with DD+ on a Samsung HW-Q990F, which Remote IO turned into a click and the zeros removed (AE#1302). `AETHER_BITSTREAM_RENDERER` puts stereo back on the renderer, with pause bursts in front, to compare on a receiver.

**Why the renderer is left out.** On a directly connected Samsung HW-Q990F, mickey2266 got TrueHD and DTS-HD through only with the renderer getting nothing, the MAT detour skipped, and no channel preference left while Remote IO played (AE#1302). With the renderer playing a muted copy, tvOS keeps a playback mixer on the same output. The engine does all three for the eight-channel transport. Stereo leaves the renderer out too, but keeps the MAT detour and the channel preference. `AETHER_BITSTREAM_REMOTEIO_RENDERER_COPY` gives the renderer the muted copy again, to compare the two on a receiver.

**The first lock after a restart.** On that soundbar the first lock after an Apple TV restart or a soundbar power cycle used to need one play in Zappy. mickey2266 found two causes. The engine always handles the first while Remote IO plays, and the second when the host asks for it:

- **The session mode.** In movie playback mode, tvOS adds its Enhance Dialogue processor to the mix as soon as Remote IO connects. The processed bursts arrive as static, then silence. So the session runs in the default mode from before Remote IO starts until it stops, and then gets its old mode back (unless something else changed it meanwhile). The switch is counted per process, so a title that follows keeps the default mode while the previous one is still shutting down. The log says `[RemoteIOBurst] session mode AVAudioSessionModeMoviePlayback -> default while Remote IO plays`.
- **The output clock.** The mix has to run on the HDMI device's clock. The engine checks that before the first burst, see "The output clock" below.

`AETHER_BITSTREAM_REMOTEIO_KEEP_MODE` leaves the session mode alone, to compare on a receiver.

**The output clock.** tvOS can run the output on two clocks. On the HDMI device's own clock the bursts reach the receiver unchanged. On Apple's time-sync clock they do not: a Samsung HW-Q990F and a Denon AVR-X1700H played them as noise, a Sonos Beam behind a TV showed "PCM 2.0" (AE#1302, 2026-12-22).

- **How tvOS picks.** At every change of the output's channel count it picks again, and takes the time-sync clock. The one exception is the step out of Dolby MAT, the format Atmos goes out in: there it keeps the HDMI clock. Later changes of the sample rate alone keep it as well. Read in the system log of an Apple TV 4K (3rd generation, tvOS 27.3): 41 of 41 changes from one PCM format to another took the time-sync clock, and 34 of 34 exits from MAT kept the HDMI clock.
- **How to tell the clocks apart.** The render callback's `AudioTimeStamp.mRateScalar` is exactly 1.0 in every callback on the time-sync clock. On the HDMI clock it moves a few millionths around 1, from the first callbacks on.
- **How long it holds.** The HDMI clock survives further starts, a relaunch and a change between 48 and 192 kHz. Sleep and wake lose it, and so does a change to more channels and back.

**Stereo: the engine gets the clock itself.** Before the first burst it runs a silent Remote IO for a moment and reads `mRateScalar` (`HDMIClockCheck`). On the HDMI clock it goes on. On the time-sync clock it plays 0.3 s of the silent Atmos clip through `AVPlayer`, waits until the output is back in stereo and checks again. If the clock is still wrong, it tries once more with 1 s of the clip and a 2 s pause. After that the track decodes instead of going out as noise. The log says `[Passthrough] output clock after 0.3 s of silent Atmos: hdmi`.

**Bursts stay silent on the wrong clock.** The check above runs on a unit of its own, and tvOS can pick again after it. So the Remote IO that plays the bursts reads `mRateScalar` in every cycle too (`BurstClockGuard`). It plays zeros until it has seen the HDMI clock, and again as soon as the clock is gone for about 0.15 s. After 2 s without the clock, or after a loss, the session rebuilds at the playhead. The second time the source decodes. The log says `never ran on the HDMI clock` or `left the HDMI clock while bursts played`. The guard only sees the clock. MAT runs on the HDMI clock too, so bursts sent into a MAT link would pass it. No receiver test of the guard yet.

Three details matter around the clip:

- The clip plays at 48 kHz. At a 192 kHz preference E-AC-3 ended in "No audio".
- tvOS stays in MAT for as long as the player that played the clip exists, so the engine lets go of it at once.
- At 48 kHz the session does not show when tvOS has left MAT. The engine asks for 192 kHz first, sees that rate arrive, and then goes to 48 kHz. Right after that the clock check reads "time-sync" for a few hundred milliseconds, so it waits up to 1.5 s before it believes it.

A title stopped or switched during its clip leaves the output on its way out of Atmos. The next title goes to 192 kHz first and only then reads the clock, because MAT itself runs on the HDMI clock and would pass the check.

**What it costs.** Measured on an Apple TV 4K (3rd generation, tvOS 27.3) with a Sonos Beam behind a TV on eARC (2026-12-22), in a small test app. With the right clock a title is ready in about 0.7 s, with the clip in 2.5 to 2.9 s. The first version (1 s of the clip, a fixed 2 s pause) took 4.0 to 4.3 s. The Beam then needs a few seconds more to switch formats, however long the clip was: it showed DTS or DD+ 5 to 10 s after the load. Its display only updates about every five seconds, so these times are rough. With 0.1 s of the clip it often showed the old format first.

**Checked there:** DD+, DTS and AC-3 at the start, DD+ after a pause and a seek, a title after a TrueHD track that decoded to 5.1 PCM (which loses the clock), and switching or stopping a title during the clip.

**Checked on a receiver connected directly:** JordanDelorme ran main `14cde3c` on a Denon AVR-X1700H, without the trait and right after an Apple TV restart ([AE#1302](https://github.com/superuser404notfound/AetherEngine/issues/1302#issuecomment-7959861502)). DD+ started on the time-sync clock, the 0.3 s clip fixed it, and sound came after about 2 s without noise. The DTS-HD MA title after it still had the HDMI clock and needed no clip. Pause, resume and seeks stayed clean in both. Without a clip, the same receiver had played noise.

Other ways to get the clock in stereo changed nothing: silent stereo or 5.1 through `AVPlayer`, `AVAudioPlayer`, `AVAudioEngine`, an audio queue, `CMAudioClockCreate` and a quick restart of Remote IO.

**Eight channels: only with the undocumented property.** The clip cannot help here. tvOS always leaves MAT into stereo at 44.1 kHz first, also when the session asks for eight channels, and the second step to eight picks the time-sync clock again. So a load without the property never sends eight channels: TrueHD decodes, and DTS-HD goes in stereo.

Remote IO property 2024 names the device that times the mix. It takes the UID of an output as a `CFString` (the public `kAudioOutputUnitProperty_*` values stop at 2016). mickey2266 saw it set in the system log of Zappy's cold start and found the value by trying what Remote IO accepts. The engine follows Zappy's order: start Remote IO, stop it about 60 ms later, pass the UID of the route's first output, start again. The log says `[RemoteIOBurst] media clock device set to the route's output`, or `refused` with the status. With it, TrueHD and DTS-HD locked on the first play on the HW-Q990F.

[App Store Review Guideline 2.5.1](https://developer.apple.com/app-store/review/guidelines/#software-requirements) lets apps use public APIs only. So the code sits behind the `BitstreamMediaClock` trait, off by default, and is not in the binary without it. With the trait it still needs `LoadOptions.audioBitstreamMediaClock`, or `AETHER_BITSTREAM_REMOTEIO_MEDIA_CLOCK` in a receiver test. Up to 7.85.0 the engine set the property on every bitstream title.

**What did not help at eight channels.** Tried in a test app on the same Apple TV, judged by `mRateScalar`, because the Beam cannot show an eight-channel lock:

| Tried | Result |
| --- | --- |
| Audio queue with `kAudioQueueProperty_CurrentDevice` set to the HDMI output | The queue takes the UID, then refuses to start (-66680). Set while it runs, the property is refused (-66678). |
| `AVPlayer.sourceClock` with an audio clock, two players on one `AVPlaybackCoordinationMedium` | time-sync clock |
| `AVPlayer` with silent 7.1 at 48 and 192 kHz, alone or queued behind the Atmos clip | time-sync clock |
| Session modes measurement, movie, spoken audio and voice prompt, long-form audio, mixing, ambient and solo ambient, multichannel content off, IO buffers of 1 and 5 ms, the voice processing unit | time-sync clock |
| Recording and multi-route categories | tvOS refuses to activate them (561145203, "resource not available") |
| An HDMI mode change through `AVDisplayManager` (24 and 50 Hz) | time-sync clock |
| Audio mode set to 16 bit, AirPlay off in the tvOS settings | time-sync clock |
| A 7.1 item at 48 or 192 kHz queued right behind the Atmos clip, or eight channels asked for without a pause while MAT ends | tvOS still goes through stereo at 44.1 kHz, then time-sync clock |
| Remote IO at eight channels kept running while the clip plays | HDMI clock, but the output stays in MAT, which re-encodes the samples |

In the tvOS 26.5 simulator's frameworks the clock device has internal setters for Remote IO, the audio queue, the player and the session. None of them is in the SDK headers, and no public call that reaches them was found.

The log shows what Remote IO got: `[RemoteIOBurst] AE#1302 started: 8 ch 192000 Hz Int16 in, hardware 8 ch 192000 Hz`. A hardware side with another count or rate is marked `MISMATCH`. CoreAudio would convert there, which the receiver cannot lock onto, so the bursts stay on the renderer. A second line shows what the cycles did, every second for the first 15 s, every 30 s after, on every resync and once more at the stop:

```
[RemoteIOBurst] cycles=812 played=3110400 missing=2304 aligned=1536 resyncs=1 | idle cycles: noClock=0 rate=0 silenced=0 noData=0 | due=16.215 ring=[6.200, 24.180) clockRate=1.0000
```

- `played` counts the frames that came from the ring, `missing` the frames played idle because they were not stored yet, `aligned` the frames played idle after a resync (below), `resyncs` the jumps.
- The idle cycles are cycles that played no stored frame at all, by reason: `noClock` (no clock read yet), `rate` (the clock not at speed 1, a pause included), `silenced` (a mute, or a speed the engine has not rebuilt the session for yet), `noData` (an empty ring, as after a seek).
- `due` is the frame the last cycle asked for and `ring` the range stored, both in seconds on the renderer axis.

A resync that lands inside a burst would hand the receiver half of one. The cycle plays idle frames up to the next burst preamble instead (Pa 0xF872, Pb 0x4E1F in the first two channels), on the same timing, so the stream after it stays where the clock says. With no preamble within 16384 frames it plays from the frame due. The idea and a first measurement came from mikhoeg-stack: on two-channel DTS-HD, waiting for the next complete burst cut the broken frames over a run of seeks from 156,450 to 24,886.

`AETHER_BITSTREAM_REMOTEIO_SILENT_RENDERER`, together with `AETHER_BITSTREAM_REMOTEIO_RENDERER_COPY`, is a diagnostic: the renderer gets zeros of the same length instead of the bursts Remote IO takes, so Remote IO alone carries them into the mix. It tells whether the muted renderer still changes them on the way. If Remote IO does not start or is lost during the session, the session is silent.

Measured with two channels, because no test setup here takes eight: AC-3 through Remote IO showed "Dolby 5.1" on a Sonos Arc through a whole video, a seek without a dropout, and a pause like the renderer's (about 5 s back to "Dolby 5.1" after the resume). Whether the eight-channel transport reaches a receiver this way is for testers with one on the Apple TV's own port (AE#1302). `AETHER_BITSTREAM_REMOTEIO_OFFSET_MS` moves the bursts later (plus) or earlier (minus) against the picture, for a lip-sync check. Without it they are timed with the session's output latency.

Behind a TV the eight-channel transport did not get through on either setup measured here, in a test app:

| Setup | What tvOS gives an app | What arrived |
| --- | --- | --- |
| Apple TV 4K into a TV, eARC into a Sonos Arc | at most six PCM channels, through the renderer and through Remote IO alike | nothing to send, six channels are too few |
| Apple TV 4K into a TV, eARC into a Sonos Beam | eight channels at 192 kHz, through both | "Multichannel PCM 5.1" for an eight-channel tone, "Multichannel PCM 5.1, no audio" for TrueHD |

Zappy's developer reports chains behind a TV that do work, in [an FAQ on r/ZappyApp](https://www.reddit.com/r/ZappyApp/comments/1yoshwl/direct_hdmi_passthrough_on_apple_tv_honest_faq/). None of them is measured with the engine yet:

- Apple TV 4K (3rd gen) into a Sony Bravia 8, eARC into a Samsung HW-Q930F: TrueHD Atmos and DTS:X.
- Apple TV 4K (3rd gen) into a projector, eARC into a Sonos: TrueHD Atmos, Dolby Digital Plus 7.1, DTS 5.1, Dolby Digital 5.1.
- Apple TV 4K (3rd gen) into an LG C3, eARC into a Sonos Arc: TrueHD Atmos. A Reddit user with this chain offered to test it with the engine (AE#1327).

The conditions it names: the TV has to tell the Apple TV it takes 192 kHz, and pass the samples through without volume scaling, DSP or resampling. A stock LG advertises only 48 kHz when a Sonos is on its eARC port (it copies the soundbar's limit), so tvOS never opens the 192 kHz output. The LG chain above lifted that cap with a homebrew webOS tool or an EDID adapter. On the LG: Pass Through and Bitstream. On a Sony: digital audio out volume at maximum. The same kind of limit may be why tvOS granted only six channels on the Arc setup here (not checked).

**TVs between the Apple TV and the sink.** Beyond the FAQ, a Zappy tester keeps the community list [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) (39 setups on 2026-12-21). Zappy sends the eight channels the same way as the engine (Remote IO, unlabelled Int16 at 192 kHz, see above), so the TV in the chain sees the same signal. None of these were tested with the engine yet.

Leon, Zappy's developer, sorts a TV in between into three kinds (Discord, 2026-12-21):

- **Transparent.** It passes the samples as they are and does not look inside.
- **Sniffing, and breaking it.** It notices bursts marked as PCM and routes them through its own PCM path, so even a sink that would find the sync words gets a broken stream.
- **Sniffing, and fixing it.** It notices the bursts and sets the missing flag itself, the bit in the audio's channel status (IEC 60958) that marks the samples as not linear PCM, which an app on tvOS cannot set. He names rooted LGs and some Sony and TCL TVs, and warns that not every model of these brands does it.

A sink that plays noise when connected directly stays a dead end, he adds, unless a TV of the third kind sits in the chain. For a rooted LG the list below has only soundbar results so far, so whether one helps a receiver is not confirmed.

Every row of the table comes from the list:

| TV | Eight channels to the sink behind it | Source |
| --- | --- | --- |
| Sony A90J, Bravia 8 II | Pass. A Marantz Cinema 40 and a Cinema 70s play TrueHD and DTS:X behind them, which they do not when connected directly. The list says the Sony "adds the missing flag" | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| Sony A95L | Passes. A Sony STR-AN1000 that gave static on everything when connected directly plays every codec behind it | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| Sony Bravia 8 | Passes TrueHD Atmos, DTS-HD and DTS:X to a Samsung HW-Q930F, which also plays them when connected directly | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| Sony XH9505 | Does not pass. No TrueHD or DTS-HD to a Denon AVR-X1600H | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| LG C3, G4, C6 | Pass TrueHD only when rooted with the [lg-earc-192k](https://github.com/qooode/lg-earc-192k) unlock, all three to soundbars. Unrooted, only the lossy formats. A rooted LG in front of a receiver is not confirmed yet | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| LG C6 | No DTS at all, rooted or not. The list says the same of every LG from 2025 on. An LG C2 passed no DTS over eARC either | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| Hisense U7N | Passes TrueHD Atmos and TrueHD 5.1 to a Sonos Beam (Gen 2) | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| AetherionMax projector | Passes TrueHD Atmos and DD+ Atmos to a Sonos Arc Ultra | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| Samsung S90D | Changes the stream. At a Sonos Arc, TrueHD 5.1 arrives as PCM 5.1 and TrueHD Atmos as stereo PCM. DD+ Atmos passes | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| Philips OLED951 | Does not pass TrueHD. The list says Philips Pentonic TVs block TrueHD and DTS-HD in firmware | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |
| Panasonic HZ1000 | Changes the stream. Even DD and DD+ fail, while a Kodi box passes through the same TV | [passthrough-chains](https://veranuvw.github.io/passthrough-chains/) |

An HDMI audio extractor with an eARC output takes the TV out of the audio path. In the list the results are mixed. An ezcoo EZ-EX11HA21-EO got TrueHD Atmos onto a Sonos Beam (Gen 2), with lip sync off. Another ezcoo to a Sonos Arc Ultra fell back to PCM, still being debugged. A FeinTech AX310 gave static on a Sonos Beam (Gen 2). A FeinTech AX340 used as a TV bypass in front of Philips TVs did not help, because its automatic EDID kept the Sonos at 48 kHz. So the EDID adapter route the FAQ names is not confirmed by the list yet (all [passthrough-chains](https://veranuvw.github.io/passthrough-chains/)).

Before the producer is built, the engine asks tvOS for eight output channels (`BitstreamOutput.grants(channels:)`) and clears the preference again. It asks on every load that could send TrueHD (or DTS-HD over eight channels), on the software host too, and again when an audio switch lands on a TrueHD track. Fewer than eight (6 behind the Arc's TV) proves the transport cannot get through, and TrueHD decodes as without the option. Eight does not prove it can: on the Beam they were granted and mixed down after. Some routes give eight only while they are asked for: a HW-Q995GF read 8 and, with the preference cleared, 2 (`asked for 8: 8, preference cleared: 2`). There the preference stays while the bursts play (`keeping 8 asked for`, not confirmed on the soundbar yet). A session that still does not take eight rebuilds on the next transport, DTS-HD in stereo. A sink that stays silent for that one needs `.dtsHD` left out, since the engine cannot hear the silence. So the option stays a user's choice, and the log names the grant (`8-channel check: tvOS grants N`). DTS-HD needs no extra channels. Neither Sonos decodes its bursts: a Sonos Arc behind a TV on eARC showed `Unknown audio input format: 38` for a whole DTS-HD MA + DTS:X clip sent this way through the engine, where the same clip as its core showed `DTS 5.1` (AE#1327). That is why a Sonos setup leaves `.dtsHD` out. TrueHD's eight-channel transport gets no pause bursts in holes.

**DTS-HD over eight channels.** `LoadOptions.audioBitstreamDTSHDHighBitRate` sends DTS-HD under `.dtsHD` as type IV at 768 kHz in the muxer's stereo count (`dtshd_rate` 768000), which is eight channels at 192 kHz, HDMI's high bit rate. It takes the same path as TrueHD: the eight-channel check, Remote IO, no MAT detour. Four times the room of the stereo transport fits the DTS:X peaks that go as core there. On a 3 s DTS:X clip, every frame that overflowed in stereo went whole.

It is off by default because receivers differ. A Samsung HW-Q990F locked on TrueHD and DTS-HD this way on the first play after a restart, with the media clock set (`audioBitstreamMediaClock`). A Denon AVR-X1700H played every eight-channel burst as noise, TrueHD or DTS-HD, and an AVR-X1800H played TrueHD as noise in another player (AE#1302). Where tvOS grants fewer than eight channels, or the session does not take them, DTS-HD goes in stereo as without the option. When that happens after the packer was built (at the end of a load, or when the session comes back from an interruption without its eight channels), the engine rebuilds at the playhead onto the stereo transport. `AETHER_BITSTREAM_DTSHD_HBR` turns it on for a receiver test in a build that does not set it.

**After a media services reset, eight channels stay off.** On tvOS 27.4 beta (24K5531f) the audio server crashed in its resampler as soon as a session reached eight channels at 192 kHz, with nothing played and no Remote IO started (mikhoeg-stack, AE#1302). In a later run on the same beta the session held eight channels for 10 s, and the server crashed at the first `AudioOutputUnitStart` instead, which returned -308, before any TrueHD had gone out. tvOS restarts the server and posts a media services reset. When that happens while bursts go out over eight channels, or within 10 s of the engine asking tvOS for eight channels or preparing them, the engine bars those transports until the app restarts: TrueHD decodes, DTS-HD goes in stereo, and the log says `eight channels are barred`. Stereo bursts are not affected.

The same crash happened on the released tvOS 27.3.1, on an Apple TV 4K (4th generation) with a Denon AVR-X1800H connected directly (Tchet, Discord). The server was back after three seconds. The rebuild that decodes the title waits for that, up to 10 s, because a player built before the reset notification fails at once.

**Preparing the session.** `BitstreamOutput.prepare` runs before the first burst, in this order:

1. The channel count. A stereo transport asks for two and clears the preference again, but only when the output runs another count. A preference of 0 keeps what the link carries, and after a 5.1 PCM movie that was six. On a Denon AVR-X1800H the six stayed through the MAT detour and the receiver stayed on Atmos. Asked for two first, ten starts in a row locked on DTS-HD, two of them right after PCM (mikhoeg-stack, AE#1302). The eight-channel transport always asks for eight and clears the preference again (step 5 may set it once more).
2. The MAT detour, only for stereo on the renderer (`AETHER_BITSTREAM_RENDERER`). Through Remote IO there is none (below).
3. The output clock, only for stereo through Remote IO without the media clock property. When it is wrong, the silent Atmos clip plays here (0.3 s and a 0.1 s pause, then 1 s and 2 s if that did not help).
4. The sample rate, then a settle: 0.5 s for stereo through Remote IO, 2 s after a detour and for eight channels. After the silent Atmos clip stereo skips it, because the engine already saw the output arrive.
5. Eight channels only: if the output fell below eight once the preference was gone, the engine asks for eight again and waits another 2 s. If eight hold, the preference stays. If not, it is cleared and the transport counts as refused.

**The start of a run.** The first 300 ms of a start and of a seek go out as silence in place of the bursts. On the renderer a resume after a pause does too. Remote IO plays its idle frames while paused and the bursts right after, which played clean on the Beam and the Arc. The renderer fades in the first samples it plays, and a faded burst reads as PCM, which is where the silence came from. The producer writes that silence as pause bursts and marks it. Remote IO plays the marked part as zeros, the renderer plays the pause bursts. So a session whose Remote IO does not start, or is lost, keeps pause bursts in front of its runs on the renderer. Two variables change it for receiver tests:

| Variable | Default | What it does |
| --- | --- | --- |
| `AETHER_BITSTREAM_START_MS` | 300 | Length of the silence, 0 to 2000 ms |
| `AETHER_BITSTREAM_START_FILL` | zeros (Remote IO), pause bursts (renderer) | `zeros` or `pause` forces one on both outputs |

Through the renderer a Sonos Beam fell to "PCM 2.0" after zeros and held Dolby Digital Plus behind pause bursts. In mikhoeg-stack's own player, a Denon AVR-X1800H locked on DTS-HD behind zeros with the first burst 150 ms late, and fell to PCM behind pause bursts. Through Remote IO both the Beam and the HW-Q990F stayed clean behind zeros.

The eight channels are labelled as discrete, in order (`kAudioChannelLayoutTag_DiscreteInOrder`), not as 7.1. A 7.1 label would let CoreAudio move channels into the HDMI slot order (centre and LFE trade places), and that scrambles the MAT words spread across them. Whether tvOS keeps a discrete layout in order at HDMI is not measured, and the time-stretcher above refuses any eight-channel label anyway. The Remote IO output sets no layout at all.

**Route.** A load with the option and one of these codecs on an HDMI-only route takes the FFmpeg host: the audio-only host without a picture, the software host under one. A picture that only the native route can show (Dolby Vision Profile 20, or a Profile 5 that VideoToolbox cannot open on the software host, see [Known limitations](#known-limitations)) keeps the native route and decodes its audio. Any other route (AirPlay, Bluetooth, the TV's speakers) decodes as before, because there the bursts would play as noise.

**An audio switch decides again.** A title that started on a decoded track plays native, for example TrueHD that the host left out. A switch to a track the host lets through (DTS-HD, E-AC-3) then moves the session to the software host at the playhead, the same way a load would decide (AE#1338). Before, the switch stayed native and decoded the new track. The native item pauses while tvOS is asked about the route, so the check does not touch a session that is still playing. An audio-only session keeps its own host. A switch from bursts to a decoded track stays on the software host, which decodes too.

**Only on a VOD session at speed 1.** A live session always decodes. Any speed other than 1 decodes too, because the renderer reaches it by rewriting samples. A speed change during playback rebuilds at the playhead (`setRate`), and back at 1 the bursts return. Until the rebuild lands, the renderer plays stretched bursts silent, never as noise. A speed chosen while paused or during a load rebuilds as soon as nothing else is rebuilding.

**A route change mid-session.** When the output leaves HDMI during playback (AirPods, a HomePod, Continuous Audio turned on), the session rebuilds at the playhead and decodes. So does a session whose reactivation after an interruption no longer gets the transport's rate. Back on HDMI it keeps decoding until the next load or audio switch. Preparing the session changes the route itself (the sample rate, and on the renderer the MAT detour), and those changes must not read as a return.

**Volume.** On the passthrough route the renderer stays at full volume, because any gain scales the burst words and the receiver plays noise. A host's `volume` of 0 still mutes; any other value has no effect there. At a speed other than 1 the route is silent until the rebuild that decodes it. The receiver's own volume is the one that works.

With the bursts on Remote IO the renderer is muted throughout, also when Remote IO does not start or goes away, and Remote IO plays at full scale. A session that cannot rebuild then stays silent. A `volume` of 0 and a speed other than 1 make Remote IO play its idle frames instead (zeros).

**Shaping wins.** A load that asks for audio shaping (night mode, dialogue boost, a speaker downmix) decodes as without the option, since a burst cannot be shaped. Shaping changed during playback rebuilds the session at the playhead (`setAudioShaping`), and the rebuild follows the same rule: on, the track decodes; off again, it goes back to the receiver, about a second later through Remote IO (6 s with the renderer's MAT detour).

**What the user has to set.** Continuous Audio Connection off (Settings > Video and Audio > Audio Format). With it on, tvOS wraps every output in Dolby MAT and no burst reaches the receiver. The setting itself is not readable, but with it on the session reports 32 output channels whatever the channel preference, and with it off at most 8.

One exception made the count alone wrong. For a few seconds after Atmos played (a trailer, a backdrop video), tvOS holds that MAT link and reports 32 with the setting off too. A load in the living room right after a trailer decoded for that reason. So when the session reports more than 8, the engine asks for two channels and reads again (`BitstreamOutput.continuousAudioIsOn`). A held MAT link gives way, Continuous Audio does not. The link can take seconds to go, so a load whose track could go as bursts asks up to eight times, half a second apart, before it decodes. With the setting on, each such start therefore takes about 3.5 s longer. A native player kept from the title before holds the link for as long as it exists, so the load lets go of it first, and AVKit gets a new player. The preference goes back to what it was, and the check never runs during the MAT detour, which holds a link of its own. A session that sends bursts checks again on every route change, so turning the setting on mid-title rebuilds and decodes.

**What the session has to do.** Measured on an Apple TV 4K (tvOS 27.3) into a Sonos Beam and a Sonos Arc, both behind a TV on eARC:

- No channel preference, except where eight channels only hold with one (step 5 above). `setPreferredOutputNumberOfChannels(2)`, the bursts' own count, turned them into plain "PCM 2.0" at the receiver; with the preference cleared to 0 the same bursts arrived as Dolby 5.1. TrueHD's transport asks for eight, after the sample rate.
- A few seconds of Dolby MAT first. After the HDMI link renegotiated over PCM (a wake from sleep, a channel change) the bursts arrived as PCM. The audio session looks the same in both states, only the render callback's clock tells them apart ("The output clock" above). The engine plays the silent Atmos stream for 4 s, then waits 2 s: bursts that started right after it left the receiver on "No audio" for the whole stream.
- The sample rate last, after the MAT detour. 192 kHz set before it gave "No audio" for E-AC-3.
- A check at the end. If the session does not run at the transport's rate and channel count (a TV that only lists 48 kHz PCM refuses 192 kHz), the renderer would resample the bursts into noise. The track decodes instead, and the log says `output NOT ready`.
- One exception before decoding. DTS-HD steps down to its next transport first: from eight channels to stereo at 192 kHz, then to its DTS core at the source rate (48 kHz for almost every film), if `.dts` is in the codec set. A sink capped at 48 kHz (the LG above) still gets a DTS bitstream that way. The log names each step (`DTS-HD goes as DTS: the session did not take 2ch at 192000 Hz`).
- A stop or a new load during the detour ends it there, and nothing after the detour is written, so the teardown's restored sample rate stands.

**Through Remote IO there is no MAT detour.** All of the above was measured on the renderer. With the bursts on Remote IO, zeros at the start of a run and zeros while idle, the Beam locked without it (2026-12-20): DTS, AC-3 and E-AC-3 at the start, after a pause and after a seek, also on the first play after the Apple TV slept, the case the detour was added for. Heard clean in the room at every step. Those runs had the media clock property set, because the engine set it on every title at that time. Now the engine plays a short Atmos clip when the output clock is wrong ("The output clock" above). The first burst went out 0.6 to 0.8 s after the session was active instead of 6.2 s. The clock check adds a moment, and the clip about two seconds when it is needed. Eight channels keep their 2 s settle, since 0.5 s was only measured on stereo. The choice is made before Remote IO is built. A session whose Remote IO then does not start plays its stereo bursts on the renderer without the detour, which the renderer was measured to need after a wake. That fallback is rare (a hardware format other than the transport's), and the log says `MISMATCH` or `FAILED` when it happens. `AETHER_BITSTREAM_MAT_DETOUR=<detour ms>,<settle ms>` sets both for stereo in a receiver test (`4000,2000` is the renderer's pair).

**Idle frames are zeros.** With pause bursts during a pause and up to the next preamble after a seek, a Samsung HW-Q990F clicked on every DD+ seek (mickey2266), and a Denon AVR-X1800H once stayed on "PCM ZERO" after a resume (mikhoeg-stack). A Denon AVR-X1700H went to white noise after every E-AC-3 pause (JordanDelorme). The testers' own players idle on zeros, and so does the engine now. `AETHER_BITSTREAM_IDLE=pause` brings the pause bursts back for a comparison. Holes the producer sees between two frames still go out as pause bursts (below). A gap Remote IO itself fills between two writes is zeros.

**Gapless albums.** A preloaded next track never joins a passthrough track in-stream (`preloadNext(_:)`, [Gapless joins](#gapless-joins-between-audio-only-tracks-ae1288)). When either track goes to the receiver as bursts, the engine loads the next one at the end, so the receiver gets a fresh passthrough session and locks onto it again.

**Holes in the stream.** A gap between two frames (up to 1 s) goes out as IEC 61937 pause bursts instead of PCM silence. A pause burst tells the receiver to hold its decoder, so it does not fall back to PCM and search for the format again.

**Seeks and pauses.** The sample-buffer renderer fades its output in and out: over about 25 ms when the clock stops, over more than 100 ms when it starts, and over about 1 ms where a flush cuts. Measured through a loopback device (BlackHole) on a Mac. A fade over a burst destroys it. So the passthrough route does three things:

- After every flush (a seek, a start) the first 300 ms go out as pause bursts, and the fade-in lands on those. Zeros there sent a Sonos Beam to "PCM 2.0" for several seconds. Behind pause bursts it stayed on Dolby Digital Plus through a seek.
- A pause cuts the renderer's queue 300 ms ahead at a burst boundary and stops the clock once that point has played. On tvOS the renderer had already pulled further than that and refused the cut, so the fade-out still lands on a burst there. The Beam then shows "No audio", not PCM.
- When the cut worked, the bursts it removed go back in after the stop, behind 300 ms of pause bursts. When the renderer refused it, it still holds them, and only the clock stops. Whatever the reader delivers between the cut and the stop waits and follows them, so nothing plays twice or out of order. A second pause in that window joins the first and takes over its clock stop. A cut whose answer comes after the stop is finished by that answer, and one with no answer 500 ms after the stop counts as refused.

A pause costs about 350 ms of sound. On the Beam, Dolby Digital Plus came back about 4 s after a resume, without "PCM 2.0" in between. Pause bursts played through the whole pause on a second renderer did not shorten that: the Beam showed "No audio" for them as well. On the Beam, AC-3 at 48 kHz still showed "PCM 2.0" for a few seconds after a start or a seek before "Dolby 5.1". The Arc stayed on Dolby 5.1 through a skip (see Measured).

On the renderer the first sound comes about 6 s after the load, through Remote IO about 1 s, or about 2 to 3 s when the clock has to be brought back first.

The session's sample rate preference is handed back when the last engine leaves the renderer paths, and when a title that decodes takes over from a bitstream title. While another engine still uses the output, the rate stays.

**Measured.** AC-3 showed as Dolby 5.1 on both Sonos, E-AC-3 (7.1 and JOC) as Dolby Digital Plus 5.1, the DTS core as DTS 5.1 on the Arc (that one from a test app, not yet through the engine). A Sonos does not show Atmos for E-AC-3 JOC sent this way.

The whole path was checked in a host app (Sodalite, release build) on an Apple TV 4K behind a TV on eARC into a Sonos Arc, with an AC-3 5.1 episode. This was the renderer path with the MAT detour, before Remote IO:

| Step | What the Arc showed |
| --- | --- |
| Start | Dolby Atmos (MAT 2.0) during the detour, then Dolby 5.1 about 11 s after pressing play |
| Pause, then resume | "No audio" from the pause until about 7 s after the resume, then Dolby 5.1 |
| A 10 s skip | Dolby 5.1 throughout (read twice a second) |
| Speed 1.5x | Multichannel PCM 5.1 (decoded, after the rebuild) |
| Back to 1x | Dolby 5.1 again, about 20 s after the speed change (rebuild, then the MAT detour) |
| Start right after an Atmos trailer or title | Dolby 5.1 (the held MAT link gave way, see above) |

No noise at any step. The engine sends bursts about 6 s after the load, and the Arc took a few seconds more to lock on and show Dolby 5.1.

## Subtitles

Subtitle cues come from one read of the source. Every cue, whatever its codec, ends up in a single published `[SubtitleCue]` list (`subtitleCues`) that the host renders as an overlay. Each packet decodes through `avcodec_decode_subtitle2`, except in-band closed captions, which have in-house decoders: [CEA-608](#in-band-cea-608-closed-captions) and [CEA-708](#in-band-cea-708-closed-captions).

Some SubRip tracks store each line of a two- or three-line subtitle as its own entry with the same timing, top line first. So the list is sorted by start time, and cues that start together keep the order they were decoded in, which is the source's. A host can stack them top to bottom as they come.

This section covers:

- how embedded cues are collected and how far ahead they reach,
- what each codec produces,
- external subtitle files, language preferences, a second simultaneous track,
- how the cue list stays correct across seeks,
- native WebVTT renditions for PiP / AirPlay / external display, live HLS renditions, and authored ASS styling.

**Render against `engine.sourceTime`.** Subtitle cues are stamped in raw source PTS (the file's own timestamps). On the native path, AVPlayer's HLS clock sits at `source_pts - producer.videoShiftPts`. The producer applies a per-session shift to align the first segment's tfdt with the playlist origin, and that shift can change on every restart. Rendering the overlay against `engine.sourceTime` keeps cues matched to the spoken audio, whichever producer session is active.

### How embedded cues are collected

What a host sees:

- **Instant selection.** Every embedded subtitle stream (text and bitmap) is harvested from the session's own source read, whether it is selected or not. Enabling any embedded track is therefore instant: the selection fills from what is already stored, with no positioning seek, even on remote disc images.
- **Cues ahead of the playhead.** On VOD, `subtitleCues` holds cues up to a 60 s lead window ahead of the playhead, text and bitmap alike, so a host can apply an ADVANCE sync offset. A forward prefetcher reads ahead of the video to fill it, with a 15 s margin past the window so a cue at its edge still gets its authored end. While a bitmap track's OCR rendition is armed, the lead is raised to 270 s, which clears the OCR worker's own 240 s window by 30 s.
- **The prefetch costs a second read.** On an interleaved container (Matroska, MP4) it downloads the video a second time. It runs only while the advance reach is above 0 (`maximumSubtitleAdvanceSeconds`, default 60), `softwareSubtitleDelaySeconds` is negative, or the OCR worker is armed (AE#1015). A host without an advance control sets the reach to 0; see [api › Cue retention](api.md#cue-retention). With a reach of 0, a bitmap track still reads a short window around each seek landing (AE#1022).
- **The video has priority on the link.** On a link with little headroom the prefetch yields to the video pump (#240).
- **Live sessions** have no prefetch: content past the edge does not exist.
- **Seeks and restarts** keep the cue list correct ([How the cue list stays correct across seeks](#how-the-cue-list-stays-correct-across-seeks)).

How the harvest, the packet store, the drain and the prefetcher work: [architecture › Subtitle cue pipeline](architecture-native.md#subtitle-cue-pipeline).

#### ASS events stored in the track header (AE#1127)

Some Matroska muxers write every event of an ASS track into its CodecPrivate (the `[Events]` section with all its `Dialogue:` lines) and no subtitle blocks at all. libass reads events from the header, so mpv shows them. libavformat only turns blocks into packets, so the track used to deliver nothing (`packets=0` on the `#357 subtitle-delivery` line).

The engine now lifts those lines out of the header when the track is opened:

- Each line becomes a packet in Matroska block form and joins the session's packet store, so the overlay drains it like any harvested packet. On the native route the same events also fill the WebVTT rendition.
- A sidecar container with such a track (an `.mks`, or a container URL with `sourceStreamIndex`) decodes them the same way.
- The lines are removed from `TrackInfo.assHeader` and `sidecarASSHeader`, so a host rendering the header with libass does not draw each one twice.
- Only lines inside `[Events]` are lifted. Their fields are found through the section's `Format:` line and rewritten into the fixed Matroska block order.
- At most 4 MB of event text per track is lifted. A full film is around 150 KB, a heavily typeset episode a few MB. Lines past the ceiling stay in the header, so a libass host still draws them.
- A track that carries the same events as blocks too does not show them twice. The lifted packets are numbered like mkvmerge numbers its blocks, so the two copies are byte-identical and the packet store keeps one.

`aetherctl play --subs ass <file>` shows the `CUE` lines arriving.

#### Zero-length ASS events (AE#1254)

An ASS or SSA event lasts exactly as long as its packet. A packet with a duration of 0 therefore yields no cue. Matroska writes such a packet as `BlockDuration` 0 (mkvmerge, for an event whose Start equals its End) or as a block without a duration (FFmpeg's muxer, for the same event).

libass never draws such an event, and neither does VLC. Karaoke templates leave hundreds of them as hidden copies of each line. Before, the engine gave each one the 5 s fallback that other codecs get for an event with no end, so the copies covered the following lines.

The rule applies with and without `preserveASSMarkup`, embedded and in a Matroska sidecar. Bitmap subtitles and the other text codecs keep the 5 s fallback. The first dropped event of a decoder writes one `AE#1254` log line, so a file whose blocks all lost their duration does not lose its subtitles without a trace.

#### Sidecar fetch (AE#984)

Sidecars are fetched once. A text sidecar over HTTP (SRT, WebVTT, ASS/SSA, by extension or `formatHint`) is one plain GET for the whole body. The engine waits up to 120 s without a byte for it, then decodes it locally. So a server that extracts the stream before it answers still delivers. Container and `.sup` sidecars stay on the source reader.

### What each codec produces

| Source | `SubtitleCue.body` |
| --- | --- |
| Text codecs (SubRip / ASS / SSA / WebVTT / mov_text) | `.text(String)`, or `.richText([SubtitleTextRun])` with styling |
| DVB teletext | `.text(String)`, or `.richText` when the page carries colour |
| Bitmap codecs (PGS / HDMV PGS / DVB / DVD) | `.image(SubtitleImage)` |
| In-band CEA-608 | `.text(String)` |
| In-band CEA-708 | `.text(String)` |

#### Text codecs

SubRip / ASS / SSA / WebVTT / mov_text produce `SubtitleCue.body = .text(String)`, or `.richText([SubtitleTextRun])` when the cue asks for styling (#233).

- **One parser.** libavcodec converts every text format into an ASS event line before the engine sees it, so one override parser serves all of them.
- **Text that is not UTF-8.** libavcodec drops every event whose text is not valid UTF-8. Old SubRip, muxed into Matroska or downloaded as an `.srt` sidecar, is often in a Windows code page, so such a track showed no cue. The embedded and the sidecar decoder both re-encode such a packet to UTF-8 first (`SubtitleTextCharset`), a compressed Matroska payload after it is inflated. Valid UTF-8 is never touched.
  - **Which formats.** SubRip, ASS/SSA, MicroDVD, SubViewer, MPL2, VPlayer, PJS, RealText, SAMI, JACOsub, STL and plain text. Not mov_text (its packet has a binary header) and not WebVTT (UTF-8 by definition).
  - **Which page.** The track's language picks it: Turkish and Azerbaijani 1254, Czech, Slovak, Polish, Hungarian, Croatian, Slovenian, Romanian, Bosnian, Serbian and Albanian 1250, Russian, Ukrainian, Belarusian, Bulgarian and Macedonian 1251, Greek 1253, Hebrew 1255, Arabic, Persian and Urdu 1256, Estonian, Latvian and Lithuanian 1257, Vietnamese 1258, Thai 874. Any other track reads 1254 when the text has a byte only Turkish uses in that page (Ğ İ Ş ğ ı ş) and the track is not Icelandic or Faroese, and 1252 otherwise.
  - **Where the language comes from.** An embedded track's own tag. A sidecar `.srt` declares none, so it takes `ExternalSubtitleTrack.language`.
  - **What is left alone.** Japanese, Chinese and Korean, which use multi-byte encodings. Text in which more than two thirds of the letters are above 0x7F (Cyrillic, Greek, Arabic) without a language that names its page: a Latin page would only show other letters. Once one cue of a track looks like that, the rest of the track is left alone too. Left alone means libavcodec drops it, as before.
- **Run attributes.** Inline `\b` / `\i` / `\u` / `\s` / `\c` / `\1c` / `\fn` / `\fs` / `\r` become attributes on the runs (`isBold`, `isItalic`, `isUnderlined`, `isStruckThrough`, `color`, `fontName`, `fontSize`).
- **Plain cues stay plain.** A cue that asks for nothing stays plain `.text` with the exact string it produced before.
- **Newlines.** `\N` becomes a real newline either way, and `cue.text` flattens both forms.
- **Drawings are left out.** In ASS drawing mode (`\p1` or any higher scale) an event holds vector commands such as `m 10 20 l 30 40`, not words. Anime typesetting draws boxes and masks this way, and they used to show as rows of numbers. The text is dropped, from the native WebVTT renditions and mov_text samples too.
- **Drawing tags are read as libass reads them.** Drawing lasts until `\p0` or a bare `\p`, or to the end of the event. `\p 1` draws, and a `\p` inside `\t(...)` counts. A `\r` reset does not end drawing, because libass clears the drawing scale only when an event starts.
- **Placement.** Cue-level `\an` and `\pos` lift out into `SubtitleCue.placement` (ASS numpad alignment plus an optional `[0..1]`-normalised anchor, y from the top) instead of splitting a run.
- **WebVTT cue settings** reach the same field from packet side data (`AV_PKT_DATA_WEBVTT_SETTINGS`). The WebVTT decoder drops `line` / `position` / `align`, but the demuxer keeps them, so `line:10% align:start` arrives as an alignment and an anchor. `size` and `vertical` have no equivalent in the placement model and are ignored. A `position` without a `line` keeps only the alignment column, since an anchor point needs both axes.

#### DVB teletext

DVB teletext subtitles (live broadcast) decode through libzvbi (`libzvbi_teletextdec`) with page-state semantics (#107). libzvbi is configured to emit ASS, so the per-character colour broadcasters use to distinguish speakers survives rather than being flattened.

- **Colour.** A page carrying colour publishes as `SubtitleCue.body = .richText([SubtitleTextRun])`, each run with an optional RGB `SubtitleColor` (nil meaning the host default). A page with no colour stays plain `.text`. `cue.text` flattens either form for consumers that do not render colour.
- **Placement** arrives two ways, because libzvbi writes it two ways:
  - On a page flagged as a subtitle page, libzvbi derives the vertical anchor from the grid row and emits `{\anN}`, which lands in `SubtitleCue.placement` like any other alignment.
  - On a page it does not flag (the broadcaster leaves NEWSFLASH / SUBTITLE / SUPPRESS_HEADER unset, or the row-0 header has not been seen yet), it writes the whole page instead, one row per line. Then the ordinal of the first non-blank row is the only carrier of the position. The engine applies libzvbi's own third-of-the-page formula to that ordinal, so a caption the broadcaster moved to the top of frame stays there either way. It never overrides an `\an` that did arrive.
- **Whitespace** follows the same split. The unflagged page is the raw grid: every row at full column width, with a hard space per cell. So the engine trims the padding off both ends of each row and folds the empty rows it also emits. A page the decoder curates itself arrives untouched. There the remaining padding is the relative indentation carrying the alignment it chose, and the blank lines are its vertical fine-positioning inside the block.
- **Page choice (#364).** The decoded page defaults to libzvbi's auto-detected subtitle page. It can be overridden per channel via `LoadOptions.teletextPage` (for example AU page 801, which libzvbi does not always flag as a subtitle page), and changed while the channel plays via `setTeletextPage(_:)`. That call rebuilds the drain decoder of every channel currently showing a teletext track and leaves the others alone.
- **Cue lifetimes.** libzvbi emits page content open-ended ("valid until replaced") and page erases as empty events, so every teletext event trims earlier open cues at its start. Roll-up captions build and replace cleanly, an erase clears the line, and a 120 s cap bounds a ghost line if transmission stops without either.
- **Validated** end to end against Australian FTA broadcasts (1080i25 H.264, captions on page 801), where the interlaced video deinterlaces through the software path's bwdif filter.

#### Bitmap codecs

PGS / HDMV PGS / DVB / DVD produce `.image(SubtitleImage)`. The indexed pixel plane is walked through its palette, premultiplied against alpha, and wrapped as a `CGImage`.

- **Colour (#1006).** The image is always sRGB. On a PQ source (HDR10, Dolby Vision with a PQ base) a PGS palette is PQ-coded per the UHD Blu-ray spec, so each entry is converted first: to BT.2020, through the PQ EOTF against the BT.2408 graphics white of 203 nits, to BT.709, and clipped to SDR. The disc's ~294-nit text white lands on 255.
- **Position (#112).** Position is normalised in `[0..1]` against the composition canvas. The canvas's coded pixel size rides along as `SubtitleImage.canvasSize`. A cropped-video rip can author a canvas taller than the coded video. So hosts map the canvas width-aligned and center-anchored onto the coded video frame, which lands cues where the disc authored them, then scale onto the displayed picture rect per axis (the axes only differ on anamorphic video). `.zero` means treat canvas == video.
- **DVB (#971) and DVD on a rescaled encode (#993)** report the video frame instead of their 720x576 / 720x480 plane, since that display covers the whole picture with non-square pixels. A DVD on video wider than 16:9 reports the 16:9 frame at the video's width, as the picture was cropped out of it.
- **Several objects (#146).** A display set carrying multiple composition objects (a forced sign plus dialogue is a common real-disc shape) fans into one cue per object, all sharing the set's start PTS, and every object is kept and rendered.
- **Forced flag.** Each object's `AV_SUBTITLE_FLAG_FORCED` rides along as `SubtitleImage.isForced`, surfaced per cue via `SubtitleCue.isForced`. Track-level forcedness stays on `TrackInfo.isForced`.
- **Size cap.** A bitmap canvas or object larger than 4096x4096 pixels is refused and produces no cue. A UHD Blu-ray canvas is 3840x2160. A hostile display set of about 100 KB could otherwise make the decoder allocate around 1 GB.
- **Text of the picture (AE#1114).** Opt-in with `LoadOptions.recognizesBitmapSubtitleText`: each cue is republished with what Vision read in it, as `SubtitleImage.recognizedText`. See [Bitmap cues as text](#bitmap-cues-as-text-ae1114).

#### Bitmap cues as text (AE#1114)

A host that draws every cue in the viewer's caption style (font, size, colour, edge, background) can get bitmap cues as text too. Set `LoadOptions.recognizesBitmapSubtitleText = true`, and the engine reads each picture on the overlay path with on-device Vision text recognition.

**How the text arrives.** The cue is published as before, with no text. Once read, the same cue (same id, same times) is republished with `SubtitleImage.recognizedText` set, so draw the picture until then. `SubtitleCue` equality includes the text, so a SwiftUI view sees the change.

**What it holds.**

- `lines`: top line first, blank lines dropped. Pieces Vision reads separately on one baseline (a two-speaker line like "- Yes.   - No.") are joined into one line, left to right. Each line has its `text`, Vision's `confidence` (0 to 1) and a `boundingBox` normalized to the cue's picture with a top-left origin, the same convention as `SubtitleImage.position`.
- `language`: the recognition language the engine pinned, from the track's language tag (`ger` goes to Vision as `de`). nil when it ran unpinned.
- `level`: `.accurate`, or `.fast` once the accurate model failed in this process (#552). Both readers misread glyphs at the edge of a tight crop, so each is given a copy of the picture with an opaque black border. The fast reader's copy is also enlarged up to 4x while the picture is small. `boundingBox` is still normalized to the cue's own picture.
- `lines` is empty when the picture held nothing readable. Keep the picture then.

**Confidence is coarse.** Vision's text recognizer tends to answer a few fixed values (0.3, 0.5, 1.0 are common) rather than a smooth scale. Pick a threshold below which you keep the picture, and treat the value as a grade, not a probability.

**What gets read.** Every bitmap cue on the primary and the secondary channel, embedded and `.sup` sidecar, forced cues included (`isForced` stays on the picture, the choice is yours). Cues are read earliest first, from the one on screen forward. Behind the playhead, cues are read only inside `maximumSubtitleDelaySeconds`, since a host that delays its subtitles still draws them; further back nothing is read, and after a backward seek those cues are due again. Readings are written back in batches of up to 0.25 s, so the burst at selection costs a few publications of `subtitleCues`, not one per cue; a cue due within a second goes out at once.

**What it costs.** No extra reads: the engine only reads cues the overlay has already decoded, which is its 60 s lead. Vision runs one picture at a time on the engine's recognition thread, the same slot the native OCR worker uses, so the two never run at once. A picture decoded again after a seek keeps its text instead of being read again. On a Mac with a warm Vision cache one picture takes about 20 ms, so the whole 60 s window is read within half a second of selecting the track. The first reading after Vision lost its cached model can take about a minute; the log line `[SubtitleOCR] overlay text: first cue read in ...` shows what it took. Apple TV timing is not measured yet.

**Not shared with the native rendition yet.** When PiP, AirPlay or an external display arms the native OCR worker, it reads the same compositions again for its own text. The two do not run in parallel, but the work is done twice.

#### External files

A separate `.srt` / `.ass` / `.vtt` URL either registers as a first-class track ([next section](#external-subtitle-files-as-first-class-tracks)) or is loaded one-shot via `selectSidecarSubtitle(url:httpHeaders:)`.

- **Text sidecar.** `selectSidecarSubtitle` opens its own short-lived `AVFormatContext`, decodes the whole file once, and atomically swaps the result into `subtitleCues`.
- **Bitmap sidecar (#921).** A PGS `.sup` (reported as `pgssub`) is read whole too, but not decoded. Its packets go into a packet store of its own, and the overlay drainer decodes the window around the playhead from them, exactly as for an embedded bitmap track. It shares that track's bitmap byte budget and backward-seek backscan, and shows its first picture without waiting for the rest of the file. Decoding it whole would keep every picture for the session: 12 times the size of the file on a film-length track.
- **Headers.** The fetch forwards the session's `LoadOptions.httpHeaders` by default (WebDAV auth and friends). Pass the call's own `httpHeaders` to override per fetch.

#### In-band CEA-608 closed captions

In-band CEA-608 (`eia_608` / QuickTime `c608`, a demuxable caption track) produces `.text(String)` (#77).

- FFmpegBuild ships no `ccaption` decoder, so these never reach `avcodec_decode_subtitle2`.
- Instead, a read-only tap on the segment producer's existing source connection reads the caption track's `cc_data`. Its packets are kept in the demuxer's keep-set, observed, then dropped. They are never muxed, so the loopback-HLS output stays byte-identical.
- An in-house line-21 decoder (validated against FFmpeg's `ccaption_dec.c`) turns it into cues, and they publish on the same `subtitleCues` overlay path as every other codec.
- Field 1 / channel CC1 only. Field 2 is not decoded. CEA-708 has a decoder of its own ([below](#in-band-cea-708-closed-captions)).
- Only CC1 caption characters reach the screen. Field 1 also carries three other services, and the decoder keeps their characters out:
  - CC2, the second caption channel. Its control codes start with 0x18-0x1F instead of CC1's 0x10-0x17.
  - XDS (Extended Data Services), packets of programme data such as the network name. A packet starts with a byte from 0x01-0x0F.
  - The text service T1, a scrolling text page that shares CC1's control codes. TR (Text Restart) and RTD (Resume Text Display) switch to it.
- A character belongs to the service of the last control code before it. After TR or RTD, CC1 stays in the text service until a caption mode command comes back: RCL (pop-on), RU2-RU4 (roll-up with 2 to 4 rows) or RDC (paint-on).

**Captions inside the video bitstream (#131).** Captions carried only inside the video (ATSC A/53 `cc_data`, the US broadcast/cable case) are extracted too:

- On the native remux path, the segment producer scans H.264/HEVC video packets for `user_data_registered_itu_t_t35` SEI (GA94), reorders the decode-order groups to presentation order by the packet DTS watermark, and feeds the same line-21 decoder.
- On the software-decode path (MPEG-2 and friends), the triplets come from `AV_FRAME_DATA_A53_CC` decoded-frame side data.
- No caption AVStream exists, so a synthetic `eia_608` track (id 99608) appears lazily on the first real (non-padding) caption pair. Uncaptioned channels never show a dead menu entry.

**How long captions are kept (AE#1380).** The tap keeps every cue it decoded until the session ends, up to 10,000 per caption track, CEA-608 and CEA-708 alike. No other reader could bring one back: a segment served from the cache is not read again. So a seek, or a picture that moves to an AirPlay receiver and back, finds its captions still there. Reading a stretch a second time does not double them.

- A producer restart resets only the decoder, before its first packet. A caption whose text was sent before the restart point and shown after it can be missing.
- When the source's own timestamps restart (a live reopen, a chunk seam), the cues go, because their times no longer say when they belong.
- A session kept with `retainsSessionCacheAfterStop` hands its captions on with its segments. A session under another `embeddedClosedCaptionPreference` starts over, segments included, because the captions it needs may never have been read.

**PiP and AirPlay.** A demuxable caption track is also served as a native WebVTT rendition when the host sets `LoadOptions.prepareNativeSubtitles` (#98). Captions inside the video bitstream are host overlay only.

#### In-band CEA-708 closed captions

CEA-708 (DTVCC) captions carried inside the video produce `.text(String)` cues, like 608. They ride the same A/53 `cc_data` as 608, in H.264 / HEVC SEI on the native path and in MPEG-2 user data on the software path. US broadcasts carry both formats, usually with the same words. Some streams, Korean broadcasts for one, carry only 708.

**Which format is read.** `LoadOptions.embeddedClosedCaptionPreference` (an `EmbeddedClosedCaptionPreference`) decides, at load:

| Value | Stream with 608 and 708 | 708 only | 608 only |
| --- | --- | --- | --- |
| `.prefer708` (default) | One track, id 99608: 708 service 1, with 608 as fallback | Id 99608, fed by 708 | Id 99608, fed by 608 |
| `.prefer608` | One track, id 99608: 608. 708 is not decoded | No track | Id 99608 |
| `.both` | Two tracks: 99608 (608) and 99701 (708 service 1) | 99701 | 99608 |

- **Track ids.** The main caption track is `a53ClosedCaptionTrackID` (99608), codec `eia_608`. A 708 service with a track of its own has the id `cea708ClosedCaptionTrackIDBase` (99700) plus its service number (1 to 63) and the codec `eia_708`.
- **`.prefer708` keeps one entry.** The main track keeps its id and its codec string whichever format feeds it, so a host that remembers the caption track by id sees no change. A log line (`closed captions: main track fed by ...`) says which format feeds it.
- **Fallback to 608.** The main track takes a 608 caption only when 708 service 1 has written or shown no text for 5 s. After a seek on a track that 708 fed, the 5 s start again. That covers a stream whose 708 packets are only padding, and a stretch without 708 (an advert break) in a stream that has it otherwise. When 708 writes text again it takes the track back. While a 608 caption is still on screen, a 608 erase takes it down even after 708 has started to load its next caption.
- **Which services become tracks.** A service appears at its first non-space character. A service that only sends commands, or nothing, never becomes a menu entry. Under `.prefer708` and `.both`, a second or third service with text gets its own track.
- **Changing the option with a reload.** `reloadAtCurrentPosition(applying:)` can change the preference, and the selected text can change track that way. The selection follows it, whether the session plays a URL or a custom source:
  - **A selected 708 service loses its own track** (`.both` to another value). Service 1 moves to the main caption track: under `.prefer708` the same service feeds it, under `.prefer608` the 608 copy does. Another service has no 608 copy, so under `.prefer608` subtitles go off.
  - **The selected main track was fed by 708, and the reload goes to `.both`.** The selection moves to service 1's own track, where that text is now. On a stream without 608 the main track would stay empty. A main track that 608 fed stays selected.
  - **To `.prefer608` the main track stays selected** and shows 608 only. A stream without 608 then shows no captions, which is what the value asks for.
- **Not affected.** A caption track of its own in the container (QuickTime `c608`) carries 608 only.

**How it decodes.**

- `A53ReorderBuffer` puts the caption data in presentation order, for 608 and 708 together. A 708 packet is split over several pictures, so decode order would scramble it.
- `DTVCCPacketAssembler` builds packets from the `cc_data` triplets of type 3 (packet start) and 2 (packet data). A packet is complete when its announced size has arrived. A gap in the packet sequence numbers clears every window, because commands were lost. So does a packet whose end never arrived: it is dropped, and the next packet counts as following a gap.
- `CEA708Decoder` reads the service blocks (extended service numbers included), the C0, C1, G0, G1, G2 and G3 code sets, 16-bit characters (P16), and the eight windows of each service: define, show, hide, toggle, clear, delete, pen location, carriage return, form feed, backspace, reset.
- The visible windows become one text: windows from top to bottom by their place on screen, each window's rows from top to bottom, joined with a newline.
- Cue timing is the 608 tap's: a caption starts at the frame that showed it and ends when the next one replaces or clears it.

**When text is shown.** A receiver paints each character as it arrives. A cue per character would be noise, so text is shown at three kinds of moment:

- A window command or a carriage return changed what is visible: at once. This covers pop-on captions (a hidden window is filled, then shown) and roll-up lines that end with a carriage return.
- Characters went into a visible window and nothing followed for 0.5 s: then, with the time of the last character. Pictures without caption data count as time passing. Some broadcasts send the carriage return first and the line after it. Without this rule their captions would run one line behind.
- A command is about to remove text that still waits for those 0.5 s (a clear, a hide, a delete, or the carriage return of a one-row window): the text first, with the time of its last character, then the command's result. Live captions typed without a pause would otherwise lose that text.

**The first erase after a seek counts.** The decoder starts empty there, but a caption from before the seek can still be up. So the first clear, hide, delete or reset ends it, even when it names a window the decoder has not seen defined.

**16-bit characters.** The standard does not say which character set a P16 code uses, and the descriptor that does is not visible to the decoder, so the bytes decide, per service:

- A code with a zero high byte is Unicode (Korean broadcasts send ASCII this way).
- A code whose two bytes are both in 0xA1 to 0xFE is read as EUC-KR.
- Any other code counts as evidence for Unicode. When 2 of the service's last 16 codes are such codes, every 16-bit code of that service is read as Unicode, text already in its windows included. One damaged code in a Korean stream is then one wrong character and nothing more. A gap in the packet sequence drops the evidence.

**What is not decoded.**

- Colours, fonts, pen attributes and window positions. Positions only order the windows.
- The delay command: text is shown when it arrives.
- Print and scroll directions other than left to right and bottom to top.
- The declared width of a window. A row holds up to 42 characters whatever the window declares, so a line a broadcaster filled past its window keeps its last words.
- Text still waiting for its 0.5 s when the file ends.

CEA-708 is host-overlay only (no PiP / AirPlay), like CEA-608 inside the video.

### External subtitle files as first-class tracks

External subtitle files register with the engine and appear in `subtitleTracks` next to the embedded streams, so a host keeps one track list and one selection call (#88).

- **Registration.** `LoadOptions.externalSubtitles: [ExternalSubtitleTrack]` declares files at load. `addExternalSubtitleTrack(_:)` registers one at any time mid-session and returns the created `TrackInfo`. The descriptor carries `url`, optional `name` / `language` / disposition flags, per-track `httpHeaders` (nil inherits the session's only for a same-origin URL), and a `formatHint` for URLs whose path hides the extension.
- **Containers with several subtitle streams.** An external URL can be a container rather than a sidecar (an MKV holding English, English SDH and Spanish).
  - `ExternalSubtitleTrack.sourceStreamIndex` names which stream to decode, as an ABSOLUTE `AVStream` index inside that container, so a host registers one track per stream against the same URL. nil decodes the container's first subtitle stream.
  - An index that is out of range or names a non-subtitle stream fails the decode rather than falling back, which would be indistinguishable from leaving it nil.
  - Tracks sharing a URL and headers are filled from a SINGLE pass over the container, so N tracks cost one fetch, not N (#266).
  - `TrackInfo.codec` is still derived from the URL extension, so a container URL reports `subrip`. Set `formatHint: "ass"` when the streams are ASS and the host drives a styled renderer.
- **VobSub (`.idx` + `.sub`).** Only from a local file URL, since FFmpegBuild 3.8.0. The `vobsub` demuxer reads the `.idx` it is handed and opens the `.sub` itself, by the `.idx`'s own name through the file protocol. So the two files have to sit side by side on disk. Over HTTP the engine opens a sidecar through its own `AVIOReader` without a path, so the demuxer has no name to derive the `.sub` from, and the open fails. A host that serves VobSub remotely downloads both files first.
- **Identity.** External `TrackInfo.id`s are synthetic: `AetherEngine.externalSubtitleTrackIDBase` (100 000) + registration ordinal, monotonic per load. Load-declared tracks get `base + array index`, in order. `TrackInfo.isExternal` distinguishes them from AVStream-indexed embedded tracks.
- **Selection.** `selectSubtitleTrack(index:)` and `selectSecondarySubtitleTrack(index:)` accept external ids and route onto the whole-file decode internally. `activeSubtitleTrackIndex` publishes the external id like any other selection. `removeExternalSubtitleTrack(id:)` unregisters (an active selection is cleared).
- **Renditions.** Load-declared external tracks join the native WebVTT renditions ([below](#native-subtitle-renditions-webvtt-for-pip-airplay-and-external-display)).
  - Their store is filled by one whole-file decode at load (one pass per container, covering every track pointing at it) and marked finished.
  - The decodes run one at a time, and a pick moves its own to the front (AE#984).
  - A select waits for that decode before it hands AVPlayer the rendition, however long the server takes. It used to give up after 15 s and never select the track. A sidecar that could not be read leaves it unselected, and picking it again fetches it once more.
  - A segment of a failed sidecar is served empty at once. A segment of one still decoding keeps the short readiness wait: a 404 on a selected rendition before `readyToPlay` fails the item, as measured on the bypass below. The request also moves that sidecar to the front, as on the bypass.
  - A finished store also backfills the fullscreen overlay instantly on select (no re-download; styled-ASS selections re-decode to keep raw markup).
  - A store that could not be filled stays unfinished rather than serving a complete but blank `.vtt`.
  - Tracks added after load are host-overlay only until the next load, because the rendition set is fixed in the master playlist at item creation.
- **Preferences.** `preferredSubtitleLanguages` ranks external tracks together with embedded ones. A track added mid-session re-runs the preference and auto-activates on a match, but only while the host has made no explicit subtitle call (select / sidecar / clear) in the session, so a deliberate subtitles-off stays off.

#### Renditions on the `nativeRemoteHLS` bypass (#316)

That path plays the origin playlist directly, so there is no loopback master to declare a sidecar in. For a VOD source the engine therefore:

1. fetches the origin master,
2. makes every variant / audio / key URI absolute against the origin,
3. adds one `EXT-X-MEDIA:TYPE=SUBTITLES` per text sidecar, joining the origin's own subtitles group when it has one so a variant's group choice cannot lose them,
4. serves that master from the loopback origin.

The media never moves: AVPlayer still fetches A/V straight from the origin, which is what the bypass exists for (E-AC-3 / Atmos passthrough).

- Renditions are declared `DEFAULT=NO,AUTOSELECT=NO` and without `FORCED`, the same discipline as the loopback master, so nothing self-engages.
- The track keeps its external id, and selecting it drives `AVMediaSelection` rather than the overlay, so it survives PiP / AirPlay / an external display.
- These keep the origin URL and overlay-only subtitles: live playlists (no `EXT-X-ENDLIST`), bitmap sidecars (`.sup`), an unparseable or unrewritable playlist, and an origin slower than the 5 s budget.
- **AVPlayer only sees a rendition whose sidecar is in (AE#984).** `selectSubtitleTrack` publishes the pick at once (`activeSubtitleTrackIndex`, `isLoadingSubtitles` while it waits), but selects the rendition on the item only once its sidecar is decoded. Measured with a bare AVPlayer, a selected rendition that is not ready yet is costly:
  - picked before `readyToPlay`, it delays readiness by the whole wait and fails the item after about 30 s (`-12938`, HTTP 404);
  - picked mid-play with a long wait, AVPlayer stops loading media at the point where it needs the subtitle segment;
  - held instead of answered, it freezes the picture of a healthy stream.

  A sidecar that cannot be read leaves the rendition unselected, and picking the track again fetches it once more. The pick stays published either way, as on the overlay path when a sidecar decode fails.
- **The picked sidecar is fetched first.** Fills run one at a time, because each one can be an extraction the server runs from the file it is transcoding. Only the picked track's fill starts at load; the others wait until the item is ready to play. A pick takes over from a running fill of another track, which resumes right after it.
- **A `.vtt` that is asked for early is answered 404, never held.** That only happens when something else selects the rendition (AVKit's own menu, for one), so the request also moves that sidecar to the front, unless the host's own pick is still on its way. AVPlayer retries every few seconds and gets the complete file on the first retry after the decode. A long wait still costs what is measured above, which is why the engine's own select never takes this route. After such 404s AVPlayer can stop asking, so a later pick of that track deselects and reselects it to make AVPlayer fetch it again. A sidecar that could not be read is served empty at once.

#### Timing of the bypass renditions

The engine writes the origin's timestamp offset into the subtitle file, so each line shows with its picture (AE#1463).

**Why it is needed.** AVPlayer places a WebVTT cue by the timestamps inside the media segments. Many MPEG-TS transcodes do not start those at 0: ffmpeg with `-copyts -max_delay 5000000` starts them at 10 s. Jellyfin, Plex and Silo transcodes were all measured there. Without a note about that in the file, every line shows 10 s early.

**What the engine does.**

- When AVPlayer asks for the master and it names one variant, the engine reads the first 128 KB of the segment playback opens on. AVPlayer needs that segment first anyway, and the request carries AVPlayer's own User-Agent, because Jellyfin starts a second transcode for a different one.
- It takes the first video timestamp (the PES PTS in MPEG-TS, `tfdt` in fMP4) and subtracts the segment's place in the playlist.
- The result goes into the file as `X-TIMESTAMP-MAP`. The cue times stay as they are.
- A picked rendition waits for this as it waits for its sidecar, for 20 s at most.

**When the file stays without the note.** The offset is under 0.1 s or negative, the master names several variants, the playlist is encrypted or uses byte ranges, the server sets a cookie with its playlist, or the segment cannot be read. With several variants the engine cannot know which one AVPlayer picks, and asking a transcoder for the wrong one would start a job nobody watches. A negative offset usually means the server restarted its transcode at the keyframe before the segment's slot. The lines are then right already, and the engine measures how far the clock leads instead ([`sourceTime` on `nativeRemoteHLS`](api.md#sourcetime-on-nativeremotehls)).

**Known limit (AE#763).** An MPEG-TS origin that has both, an offset and a restart at an earlier keyframe, still shows its lines early: by the length of the restart gap, or by the offset where the gap is longer.

### Track selection by language preference

`LoadOptions` can seed the initial audio and subtitle tracks from an ordered language preference. It is resolved from the engine's single probe, so a host honors a saved preference without a separate pre-probe or a post-load reload.

- **`preferredAudioLanguages`** (ordered BCP-47 tags, ISO 639-1 / 639-2 / 639-3 codes or English names, e.g. `["en-GB", "de"]`) picks the first-frame audio track:
  - An explicit `audioSourceStreamIndex` wins.
  - Otherwise the best track for the first preference that matches at all.
  - Otherwise the container default.
  - Within a language, the programme mix ranks ahead of an audio description (`TrackInfo.isVisualImpaired`) and a commentary, so a file that lists either first still opens on the film. A host that follows the system's Audio Descriptions setting picks the described track itself through `audioSourceStreamIndex` (AE#919).
  - Under `audioBridgeMode = .lossless`, a lossy track then ranks behind a lossless one of the same language (TrueHD, DTS-HD MA, FLAC, ALAC, PCM), so a remux that lists its AAC before its TrueHD still opens on the TrueHD (AE#1303). Three limits:
    - The lossless track needs at least as many channels. A TrueHD 2.0 never replaces an AAC 5.1.
    - E-AC-3 never yields. A JOC track keeps its Atmos heights on the stream copy, which the channel bridge would drop, and the probe cannot tell JOC from plain E-AC-3 before a frame is decoded.
    - Only a language match uses this rank. With no preference, the container default stays, lossy or not.
  - The pick is muxed into the loopback HLS, so it is correct on the first frame with no `selectAudioTrack` reload.
- **`preferredSubtitleLanguages`** activates a subtitle at the end of load:
  - Within the first preference that has a match, it picks the *best* track by language specificity and then by container disposition: full subtitles rank over SDH (`HEARING_IMPAIRED`), forced, and commentary (`COMMENT`), and text over bitmap.
  - No match leaves subtitles off.
  - It drives the host-overlay path, so unlike audio it never needs a reload. It only spares a host from language-matching `subtitleTracks` itself.
  - The native menu ([below](#native-subtitle-renditions-webvtt-for-pip-airplay-and-external-display)) keeps its own host-driven default selection via `setNativeSubtitleSelected(track:)`.

**Matching (#590).** Two labels name the same language when their canonical ISO 639-2/T identity agrees. Case, ISO 639-1 / 639-2/B / 639-2/T / 639-3 and English names all fold together (`en` == `eng` == `english` == `en-US`, `de` == `deu` == `ger`).

- A 639-3 member CLDR aliases onto its macrolanguage folds with it (`cmn` == `zh`).
- One it does not alias stays its own language: `yue` and `nan` never answer a `zh` preference, because wrong audio is worse than the container default.
- An empty or missing label, `und`, and free-form text such as a track title are never a match.

**Ranking.**

- Preference order dominates: an earlier preference on a worse-ranked track still beats a later preference on a perfect one.
- Within one preference the more specific tag wins, scored on script first and region second. Agreement (including both silent) beats one side stating it, which beats both stating it differently. So an `en-GB` preference takes `en-GB` over `eng` over `en-US`, and a `zh-Hant` preference takes `zh-TW` over a bare `zho`.
- For **subtitles**, an explicitly opposite script is not a weak answer but no answer at all: `zh-Hant` never resolves to a `zh-CN` track, and subtitles stay off instead. Audio has no such reading failure, so there a script mismatch only ranks last.
- `zh-CN` / `zh-SG` count as Simplified and `zh-TW` / `zh-HK` / `zh-MO` as Traditional, because that is the only field a media server has to make the distinction with. Bare `zh` / `chi` / `zho` states no script and is a fallback for either.
- Matching reads the tag's own subtags and never `Locale.Language`'s inferred ones. Those claim a script for every language they know (`zh` -> Hans, `en` -> Latn, `nan` -> Hans) and would turn an unspecified track into an explicit and sometimes wrong one.

**Shared with the native renditions.** The same resolution picks the `DEFAULT=YES` native rendition from `nativeSubtitlePreferredLanguages`, so the inline overlay and the PiP / AirPlay rendition cannot disagree about which track was meant.

**Inputs and outputs.** Nothing is inferred from `TrackInfo.name`, `ExternalSubtitleTrack.name` or a sidecar filename: the structured `language` field is the whole input. The resolved tracks are published on `engine.activeAudioTrackIndex` / `engine.activeSubtitleTrackIndex` (both match `TrackInfo.id`). Every `TrackInfo` carries `isDefault` / `isForced` / `isHearingImpaired` / `isCommentary` / `isVisualImpaired` (from container dispositions), so a host can rank or filter the track lists the same way.

### Second simultaneous subtitle track (bilingual)

A second subtitle channel can run alongside the primary, for bilingual playback or language learning. The API mirrors the primary one:

| Member | Purpose |
| --- | --- |
| `selectSecondarySubtitleTrack(index:)` | Select an embedded track |
| `selectSecondarySidecarSubtitle(url:httpHeaders:)` | Select a sidecar file |
| `@Published secondarySubtitleCues` | The secondary cue list, separate from the primary |
| `isSecondarySubtitleActive`, `isLoadingSecondarySubtitles` | UI state |
| `clearSecondarySubtitle()` | Tear the secondary channel down |

- The separate cue list lets the host render the two channels independently (for example top vs bottom).
- Embedded text and supported bitmap tracks (PGS, DVB and DVD) use the shared packet store, with independent per-channel decoders, cursors and PGS admission state.
- XSUB classification alone does not imply decoder availability in the shipped FFmpeg build.
- Clearing or rebuilding the secondary channel does not clear the primary.
- The host owns rendering both cue lists, including separate bitmap layers and any placement or delay policy.

### How the cue list stays correct across seeks

**Multiple rects and dedupe.** A single packet can carry several rects (subtitle regions; PGS often puts signs/songs at the top and dialogue at the bottom). It becomes several cues with the same time range, and the host renders all of them. Cues are inserted in sorted order. Events re-emitted after a seek dedupe by time range plus content, so the list does not grow on rewind. Two simultaneous speaker lines with identical timing differ in content, so both survive. Placement counts too, so the two copies of a stereo 3D ASS line (same text at two `\pos` anchors, one per eye) both survive.

**Ending a PGS cue.** A PGS composition carries no end of its own. It is published with FFmpeg's open-ended placeholder end (`end_display_time = UINT32_MAX`) and closed at its successor composition or clear, which the packet store normally holds before the drain reaches it (#362). A seek past a still-open cue closes it at the start of the seek's reconstruction window (#357), so it never covers the new playhead. An authored duration is never touched.

**Holes and landings.** After a seek, the store can hold packets from several reads with an unread stretch between them. The drain waits at such a hole instead of decoding across it (#362, #941, #1021), and a cue claims the landing after a seek only when the ground between it and the playhead was actually read (#416). A tick that waited logs `outcome=harvestHole gapAt=`, and a withheld landing shows `landingWithheld=` on the delivery line.

How the store ends cues, finds holes and proves a landing: [architecture › Subtitle cue pipeline](architecture-native.md#subtitle-cue-pipeline).

### Native subtitle renditions (WebVTT for PiP, AirPlay, and external display)

**Why.** Host-rendered subtitle overlays are invisible in Picture-in-Picture, AirPlay and external-display sessions, because those paths render the `AVPlayerLayer` content only. The SwiftUI / UIKit view tree is not composited.

**What the engine does.** It serves every text subtitle track as a real HLS `SUBTITLES` rendition over the loopback:

- The master playlist carries one language-tagged `EXT-X-MEDIA:TYPE=SUBTITLES` entry per track (`DEFAULT=NO,AUTOSELECT=NO`) plus `SUBTITLES="subs"` on the variant.
- Each track is backed by a media playlist (`subs_N.m3u8`) whose WebVTT segments mirror the video segments 1:1.
- AVFoundation exposes the renditions as a standard legible `AVMediaSelection` group that travels with the stream everywhere `AVPlayer` goes, including PiP.

(Muxing `mov_text`/tx3g traks into the fMP4 itself does not work: in-band timed text is not HLS-conformant, and AVPlayer rejects the stream.)

**Opt-in.** Off by default (`LoadOptions.prepareNativeSubtitles = false`): no renditions in the master, no legible menu, and the output is the same as without the feature.

**Cue source: the producer pump tap.** The segment producer already reads the source's full interleave, so the text subtitle streams stay in its keep-set, and every packet is handed to a session-level tap that decodes into per-track cue stores (the same pattern as the CEA-608 tap).

- Zero side-channel bandwidth. Coverage is by construction the produced region, across seeks and producer restarts.
- The host overlay is fed separately, by the packet-store drainer (#112 rework, see [Subtitles](#subtitles) above).
- A lazy per-selection reader still covers AVKit's ~240 s forward `.vtt` prefetch beyond the produced region.
- Load-declared external tracks (#88) have no demuxable stream to tap. Their store is filled by one whole-file decode at load and marked finished, so their rendition only ever serves complete `.vtt` files (the order of those decodes and how a select waits for them are under [External subtitle files as first-class tracks](#external-subtitle-files-as-first-class-tracks)).
- The renditions strip ASS markup at serve time, so PiP shows plain text in the system caption style. The host overlay keeps full styling with `preserveASSMarkup` ([Authored ASS styling](#authored-ass-styling)).
- A line placed at two `\pos` anchors at once (stereo 3D ASS, one copy per eye) is served once, since a rendition carries no placement. The store keeps both copies, so an external track's overlay backfill gets both.

#### Routing scope

A `SUBTITLES` rendition can only live in a master playlist, so native subtitles follow the master-routing rules:

| Source and panel | Native subtitles |
| --- | --- |
| SDR source, any panel | Yes |
| HDR / DV source on an HDR-ready panel | Yes |
| HDR on an SDR panel | No (media-direct, no master) |
| Live sources | No: their own `SUBTITLES` renditions reach the host through the overlay ([below](#live-hls-subtitle-renditions-host-overlay)) |
| Software decode path (AV1 without hardware decode, VP9) | No: there is no `AVPlayerItem` for a legible group to live on, so `prepareNativeSubtitles` is inert and the host overlay owns subtitles on every surface |

Where there are no native subtitles, the host overlay still covers fullscreen.

#### Bitmap subtitles through OCR

Bitmap subtitles (PGS / DVB / DVD) join as OCR-fed renditions.

**When the worker runs.** Only while a bitmap track is selected AND its rendition is what is displayed (the host called `setNativeSubtitleRendering(true)` for PiP, AirPlay or an external display). It is not armed for fullscreen viewing, where nothing shows the rendition, because arming it is costly. Armed, it raises the forward prefetch to 270 s, and on Matroska that reader pulls every cluster. On a 4K remux that measured ten times the prefetch bytes of the overlay-only lead (434 against 17 MB in 90 s).

**What it does.** The worker decodes the track's harvested packets ahead of the playhead (composition ends resolved at the next composition/clear event, the 5.14.1 sidecar semantics). It recognizes them on-device (Vision, hinted with the track language) into plain-text cues for the track's rendition. Recognition is lossy by design. A failed or empty read drops that line from the rendition, while fullscreen keeps the pixel-accurate bitmap overlay.

**Selecting waits for recognition.** The worker is armed on demand, so the rendition's window starts empty. AVKit takes the whole forward window in one burst at selection and caches what it gets. So the native select waits until the worker has recognized every stored composition through `subtitleOCRLeadSeconds`, and only then selects. "Every stored composition" means read by the harvest and decoded, not merely cue ends reaching a target, which a sparse forced track never does.

- Near the end of a program, that window ends at the duration, and a harvest read that reached end of file covers it (AE#955; without that, a select in the last four minutes of a film waited forever).
- Re-selecting the track the worker already serves keeps the worker, so a host that re-asserts its pick next to `setNativeSubtitleRendering(true)` does not restart recognition.
- The wait has no deadline. It ends when the request changes, and reports its state after 60 s.

**External `.sup` sidecars** fill their store from the packets the selection already read (no second fetch), decoded a batch at a time so each picture lives only as long as its recognition (#921).

**A bitmap rendition nothing fills answers at once.** A text rendition's segment request waits up to 3 s for its reader to reach that window, because AVKit caches whatever it gets. A bitmap rendition has no reader: only the OCR worker or a sidecar fill puts text in. While neither runs on it, its segments are served empty right away, and the whole-program file skips its 30 s wait the same way. Before, every such request held the loopback connection AVPlayer also loads video on for the full 3 s, and on tvOS a seek after it never landed (AE#1052). This happens when the user picks a bitmap track in AVKit's menu before the host reacts, or when a select names a bitmap track that is not the overlay's, since the worker only runs for the track the overlay shows. The log says it once per rendition: `AE#1052 subtitle rendition ord=N is a bitmap track no OCR worker fills`.

**Those empty answers are not the empty-segment warning.** `served an EMPTY subtitle .vtt` is kept for a rendition that should have had text and lost the race with its reader (Sodalite#156). A marker and a bitmap rendition nothing fills are empty on purpose, so they never print it. That AVKit keeps such a segment does no harm: a select that later gives the rendition text (PiP, AirPlay, `setNativeSubtitleRendering(true)`) waits for OCR coverage, then deselects and reselects, and AVKit fetches the segments under the playhead again.

#### Wireless AirPlay (#86, #227)

While an iOS or macOS session plays to a wireless AirPlay receiver, the engine reloads its loopback over the device's LAN IP: the receiver fetches the stream for itself and cannot reach `127.0.0.1`. It keeps the master there, so the `SUBTITLES` renditions travel and `setNativeSubtitleSelected(track:)` has a legible group to select against. The `EXT-X-MEDIA` URIs are relative, so they resolve against the LAN base with no further work.

On macOS:

- The route is not read from an audio session, which the Mac does not have. AirPlay there belongs to one player: the host's route picker routes the player it is given ([`AVRoutePickerView.player`](https://developer.apple.com/documentation/avkit/avroutepickerview/player), macOS only).
- A Mac `AVPlayer` has no external-screen mode ([`usesExternalPlaybackWhileExternalScreenIsActive`](https://developer.apple.com/documentation/avfoundation/avplayer/usesexternalplaybackwhileexternalscreenisactive) is not on macOS), so external playback there is a wireless receiver.
- The player's `isExternalPlaybackActive` drops while its item is torn down, as on iOS. So while a swap or rebuild is under way (the teardown edge and the load that serves the next item), the route counts as held for as long as AirPlay is active and the host still plays through the player that was routed. That player is kept across swaps and the rebuilds that keep the host. A host built anew is a player no picker has routed, so it serves the loopback.
- Once the hold is over (the reconcile after a swap or rebuild, the settle before a fresh load), the Mac reads the player's own flag. The route belongs to the player, not the item, so a cast that ended inside the hold is caught there.
- A receiver that takes longer than the 2 s hold to take the new item back reads as ended at that point. The session then goes back to the loopback and returns to the LAN address on the player's next true edge.
- The receiver memory (which receivers refused or took an HDR master) is iOS-only: the Mac has no receiver identity to key it on. An HDR master offered to an SDR receiver is refused and falls back by the progress watchdog on each load.
- The load-time route choices that read the receiver (the transcode route, the interlace and FEL routes, `airPlayPictureStaysLocal`) stay iOS-only: a software session has no player for a picker to route.
- A sandboxed host needs the incoming-connections entitlement ([`com.apple.security.network.server`](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.network.server)) for the receiver to connect to the loopback server.
- Not yet measured on a Mac with a receiver.

How the session moves onto the LAN address depends on whether it can be reopened where it is:

- An on-demand session going onto a receiver swaps the player's item onto the LAN address and carries on serving. The server already listens on every interface and keeps its segments, so only the address changes (AE#1150). A rebuild reopened the source for nothing, 2.3 s on a cloud MKV.
- A sequential origin (which could only be read again from byte 0) and a live session on the engine's own HLS ingest (a forward-only source that cannot be rebuilt at all, #526) swap both ways. The live one rejoins its playlist at the player's join point, as a live reload does.
- The way back to the device swaps too, onto the item the device played before, when the session went onto the receiver by a swap (AE#1213). Its playlist and display criteria are still the local panel's. A rebuild reopened the source again, 6 to 16 s for a DASH title read from a CDN, and a receiver left with nothing to play dropped the route and started the next edge.
- Every other hop is a rebuild at the playhead. That covers a live URL session, which rejoins at the edge, and three ways back that need the local panel's playlist and display criteria picked again:
  - a session that was loaded while the receiver already held the route, so it has no local item to return to;
  - a session whose receiver refused the master, so the engine fell back to the media playlist and dropped the I-frame rendition;
  - a dual-layer Dolby Vision session whose AVPlayer-output route was handed back to the 8.1 base layer on the way out.

A rebuild that ends with no backend (superseded by the next load, or failed) does not settle a held edge (AE#1213). Without a player the engine cannot tell where the picture is, and reading that as "AirPlay ended" moved a session onto the loopback while the receiver still held the route. The edge stays held for the next rebuild, item swap or host load.

A host load settles a held edge before anything of it is served, by reading the receiver route. That includes a host load that supersedes a rebuild still in flight, which is the usual way an edge ends up held. So a cast that ended meanwhile does not leave the next title on the LAN address with the receiver's playlist. A rebuild that comes back on the software path settles the edge as "AirPlay ended", since no picture leaves that backend.

A swap replays the subtitle pick onto the new item, as the rebuild carried it over. It also holds external-playback edges for 2 s: replacing the item reads as a passing "AirPlay ended", and acting on it would swap back and forth the way #227 once rebuilt in a loop. After the hold, the engine reads the audio route once and acts on that.

**HDR and Dolby Vision over AirPlay.** Whether an HDR or Dolby Vision master is accepted is the receiver's decision, and it turns on the receiver's own output mode (measured 2026-07-27, iPhone 17 Pro to an Apple TV 4K, DV P8.1 4K source):

- With the Apple TV's video format fixed to 4K Dolby Vision, it takes the DV master and plays it with subtitles.
- With the format at 4K SDR, it refuses every HDR master, and Match Dynamic Range does not help: that setting switches only when tvOS decides the content warrants it, which it evidently never does for AirPlay content.

This is the same rule the engine already applies locally: an HDR source on a panel that is not in HDR mode is served the media playlist. DrHurt described it in #86. Changing the manifest does not help either. Against a parked receiver, dropping the DV `SUPPLEMENTAL-CODECS`, clamping the declared `BANDWIDTH`, omitting `RESOLUTION` and declaring `HDCP-LEVEL=TYPE-1` each changed nothing. Declaring the range as SDR was already disproven in #98.

**A handover AVPlayer does not report (iOS, AE#1547).** A receiver can take the picture while `isExternalPlaybackActive` stays false. The session would stay on `127.0.0.1`, which the receiver cannot reach. The player then waits with `AVPlayerWaitingWithNoItemToPlayReason` although it has a ready item. If that lasts a second while the host reports a receiver that shows video (`setAirPlayReceiverShowsVideo(true)`), the engine takes it as the handover. The state has been seen after a relaunch of the app, also when the title before it had stopped normally. A host that learns of the receiver late can call the setter when the player reports that wait. Reported from logs, whether the receiver takes the new item is not verified on a device yet.

**Catching the silent refusal.** An Apple TV usually refuses silently, so the engine catches it by watching progress. There is no `-11868` and no failed item. The rate flickers to `playing` for a single tick, so even `hasEverPlayed` latches. The picture never starts, while AVKit shows its "not playable on this display" sign.

- On a master handed to a receiver, the engine looks four times a second. The receiver counts as started once it fetches a segment or the clock moves 0.5 s.
- It counts as refused when the player has sat paused against the viewer's play intent for 2.5 s with the receiver fetching nothing, or after 5 s in any case. A refusal drops the sender's player to paused within about 0.14 s. Either way the LAN media playlist goes in, which asks the least of a receiver (AE#1150).
- A session that is paused gets no verdict until it plays, and the count starts at that `play()`. This covers a host that loads with `autoplay = false` and plays once the item is ready (AE#1541). A paused session's receiver fetches nothing and its clock stands still just like a refusal, and the fallback would resume it against the pause.
- A phone call or Siri right after `play()` is such a pause too. The count starts again when playback resumes.
- Only fetches from the receiver count: a peer that is neither loopback nor one of the device's own addresses. The sender's own player fetches from the same server over the LAN address, which used to read as the receiver starting.
- That receiver is remembered by route UID for the rest of the process, so it goes straight to media from then on.
- Some receivers refuse out loud. An LG OLED from 2024 fetches the master and fails the sender's item with `-11870` (`AVError.externalPlaybackNotSupportedForAsset`). The engine takes that as a refusal at once and hands over the media playlist, without a second master (AE#1356).
- An Apple TV in SDR can also fail the sender's item with the display refusal `-11868` (seen on iOS and tvOS 27.3.1, AE#1541). While the receiver holds the master and the item has not played for half a second, the engine takes `-11868` and `-11848` as that receiver's refusal too. That Apple TV plays the media playlist, without subtitles.
- After a refusal that named itself the media playlist is watched too. If the receiver fetches no segment and the clock stands still for 15 s, or it fails that item with `-11870` (or with `-11868` or `-11848` before it played), the session ends with `errorInfo.kind == .airPlayReceiverRefused`. A pause or the background starts the 15 s again. A silent refusal gets no such verdict, since a slow source looks the same.
- A second master attempt, to exploit the output switch the first one triggers, was tried on device and only doubled the wait.

**AirPlay to an LG TV does not work yet (AE#1356).** The reported 2024 OLED takes neither playlist, for HEVC Dolby Vision and for H.264 SDR, and why is not known. To help find out, the engine log marks every request a receiver makes with `receiver=<address>` and prints the headers of its first one.

For subtitles on HDR content over AirPlay, the answer is the receiver's setting: fix its video format to HDR or Dolby Vision. `$nativeSubtitleRenditionsServed` reports which playlist is actually in use, so a host can tell the user their subtitles will not travel to this route rather than dropping them silently. A wired HDMI external display is a different route, and keeps the loopback plus its master.

#### Master-rejection fallback (#98, #130)

When AVPlayer rejects the served master, the engine reloads the bare media playlist in place. Rejections:

- `-11868` AVErrorNoCompatibleAlternatesForExternalDisplay,
- `-11848` for an SDR-parked panel,
- `-1002` when every variant was filtered at master parse time.

On the `nativeRemoteHLS` bypass the engine mounts the variant behind the origin's master instead, for the first two codes only: `-1002` can mean a bad address there. See [guide.md › Which route a remote HLS source takes](guide.md#which-route-a-remote-hls-source-takes).

A VOD session comes back where the refused item was placed (after a stage-2 recovery reload, that is the recovered position, not the session's first start). A live session rejoins at the edge instead of replaying its stale start position.

So HDR / DV on an SDR external display plays from the media playlist, and the `SUBTITLES` renditions do not travel there. This is an AVKit limitation: forcing `VIDEO-RANGE=SDR` does not fool the external-display compatibility gate, which checks the real `colr` / codec, not the manifest string.

The separate `#35` cold-DV-start readiness gate (its scenario is an HDR TV) tries one step in between. Before the bare media playlist, it serves a reduced master that keeps HDR: `SUPPLEMENTAL-CODECS` dropped so it is plain HDR10, the source range and the `SUBTITLES` group kept. So a cold DV start keeps HDR10 plus subtitles instead of dropping straight to subtitle-less media.

**A refusal is remembered for the process (#459, #588).** On tvOS, a display refusal of an HDR master while the display reads eligible for HDR means this panel will not take HDR masters in its current output setup. Later HDR titles then go media-direct at once instead of paying for the refusal again. The latch is cleared on a real return from the background, because the user may have changed the output format in Settings, and withdrawn when the panel reports HDR headroom during playback (#887). These never latch: a refused SDR master, the `-1002` parse failure, a refusal during a display mode switch, a refusal while the host sets `panelIsInHDRMode` (#887), and any refusal on a panel that engages HDR on demand (iOS, macOS).

**The gate learns a refusal too (#1143).** A display refusal inside the `#35` gate (`-11868`, `-11848`, or the 404 of a withheld I-frame playlist, which stands in for `-11848`) skips the master reload. The gate then tries the reduced master only when it differs from the refused one (the master carried Dolby Vision in `SUPPLEMENTAL-CODECS`), and otherwise goes straight to the media playlist. That fallback latches like the reactive one, judged on the display state at the moment of the refusal. Before, the gate fell back without latching, so behind a cable that could not carry the HDR link every HDR start took 14 to 26 s. A cold start that only failed (`-11819`) or parked without tracks still gets its master reload and latches nothing, so the next title keeps Dolby Vision once the link is warm. The reduced master's own outcome latches nothing: one that starts is an HDR master the panel took, and one refused after a cold master failure may be the link still warming.

**A media playlist that dies in the gate ends the load (AE#1151).** The media playlist is the gate's last fallback, and the gate used to return whatever came of it. A slow start or a park still returns and plays on. A dead item now throws the failure the gate held, because the host held that item's `.failed` for the gate and the status does not change again afterwards, so nothing else would ever have reported it.

**On tvOS H.264 HDR on the media playlist moves to the software path.** On an Apple TV 4K (A10X) AVPlayer showed an H.264 Main PQ film in wrong colours on the media playlist after the display refused its HDR master (`-11848`), and the software path shows it right ([measurements › H.264 HDR on the media playlist on tvOS](measurements.md#h264-hdr-on-the-media-playlist-on-tvos)). The engine decides on that state, not on the refusal: an H.264 HDR source on the media playlist to a panel known to be in SDR. The panel counts as SDR only when a refusal latched for the process (#1143), this session's or an earlier title's, or when the display is not eligible for HDR. A refusal the latch distrusts (a host asserting `panelIsInHDRMode`, a display switch in progress, a display ineligible at the refusal) and a playlist parse failure (`-1002`) are not evidence of SDR, so those sessions stay native. It is asked once the route has settled at load and again after a master fallback. The media item is mounted first and the rebuild replaces it at once, on the software path at its playhead. That rebuild is the one per session described in [api › The engine moves a refused session onto the software path](api.md#the-engine-moves-a-refused-session-onto-the-software-path), under the same host rules (`escalatesToSoftwarePath`). HEVC and AV1 HDR, and every other platform, keep the media playlist, since only H.264 on tvOS was measured wrong.

#### Timing

Served cues are on the AVPlayer clock axis, and producer restarts are timeline-exact (see [architecture](architecture.md)), so cues stay in sync with the picture across seeks and restarts.

#### Selection: deliberately not automatic

The renditions ship `DEFAULT=NO,AUTOSELECT=NO`, so AVKit never engages one on its own and a host overlay never double-renders in fullscreen. A host that shows AVKit's stock chrome can still let the user pick from the native legible menu. Sodalite-style hosts select programmatically per surface instead.

#### Selection: host-driven API

These members on `AetherEngine` drive the native renditions programmatically:

```swift
// true once cues from at least one text track are decoded into the native stores
engine.$nativeSubtitleRenditionAvailable   // @Published var Bool

// true while the served playlist carries the SUBTITLES group; goes false on a
// media-playlist fallback, on the wireless-AirPlay hop for an HDR / DV source, and
// when the receiver refuses the master it was handed (#227). Hosts use it to decide
// whether to draw their own subtitle window on a wired external display instead
// (#98), or to tell the user that subtitles will not travel to this route
engine.$nativeSubtitleRenditionsServed     // @Published var Bool

// ordered list of all native subtitle renditions (ordinal, language tag, display name)
engine.$nativeSubtitleTracks               // @Published var [NativeSubtitleTrack]

// select a rendition by ordinal (nil deselects); language-tag match, positional fallback.
// Re-asserts automatically if AVFoundation drops the selection during a stall recovery.
engine.setNativeSubtitleSelected(track ordinal: Int?, markerOnly: Bool = false)

// convenience for the enter/leave pattern below: true resolves the rendition matching the
// currently-active overlay track and selects it, false deselects
engine.setNativeSubtitleRendering(_ active: Bool)

// where the last select stands: idle, preparing, selected or refused (AE#1141)
engine.$nativeSubtitleSelectionState       // @Published var NativeSubtitleSelectionState
```

`NativeSubtitleTrack` carries `.ordinal` (position in the rendition declaration), `.language` (ISO 639-2 tag), and `.displayName` (the label AVKit's menu shows for it, suitable for a picker).

#### Rendition names and SDH

The rendition's `NAME`, which AVKit shows in its subtitle menu and which `.displayName` repeats, comes from the track's own title when it has one (AE#1050). That is the container's `title` tag, or `ExternalSubtitleTrack.name` for a host-declared track. A track titled "CC" reads "English (CC)". A title that already names the language ("English Signs") is used as it is, and a title that is only the language code ("eng") is ignored. Without a title the name is the language, as before.

An SDH track drops "SDH" from its title, because AVFoundation appends "SDH" to an option with the SDH characteristic by itself. Measured on tvOS 26, `NAME="English (SDH)"` read "English (SDH) SDH" in AVKit's menu. So an English track titled "SDH" with the hearing-impaired disposition is named "English", and AVKit shows "English SDH".

Names stay unique within the group, because AVFoundation folds renditions with the same `NAME` into one option. Two tracks that would read the same in the menu get a number on the second ("English 2").

Repeats are counted by the name AVKit shows, "SDH" included (AE#1252). A plain and an SDH English track therefore read "English" and "English SDH", not "English" and "English 2 SDH". Their `NAME`s are still both "English" before AVKit adds anything, and AVFoundation folds two equal `NAME`s into one option even when only one carries the SDH characteristics (measured on macOS 27). So the second one gets a zero-width space (U+200B) at the end of its `NAME`, which keeps the options apart and draws nothing. `.displayName` leaves that character out and adds the "SDH", so it matches the menu.

#### Script and region in `LANGUAGE`

AVKit names an option in a language other than the device's after its `LANGUAGE`, not its `NAME`. A "Chinese (Simplified)" and a "Chinese (Traditional)" track both tagged `chi` read "Chinese" twice on an English Apple TV. When the file's tag names no script or region and the track title does, the master's `LANGUAGE` gets it (AE#1252):

| Title names | `LANGUAGE` | AVKit shows (English device) |
|---|---|---|
| Simplified, 简体 | `zh-Hans` | Chinese, Simplified |
| Traditional, 繁體 | `zh-Hant` | Chinese, Traditional |
| Cantonese, 粵語 | `zh-yue` | Cantonese |
| Latin America(n), Latino | `es-419` | Spanish (Latin America) |
| Castilian, European, Spain | `es-ES` | Spanish (Spain) |
| Brazil(ian) | `pt-BR` | Portuguese (Brazil) |
| European, Portugal | `pt-PT` | Portuguese (Portugal) |
| Canadian, Québec | `fr-CA` | French (Canada) |

The display names were read back through `AVMediaSelectionOption.displayName` on macOS 27. The primary language never changes, which is why Cantonese is `zh-yue` and not `yue`: a menu pick maps back to its track by comparing the option's tag with the file's, and that comparison ignores script and region but not the language. `NativeSubtitleTrack.language` and `subtitleTracks` keep the file's own tag, so host-side matching does not change.

A track whose container marks it hearing impaired gets `CHARACTERISTICS="public.accessibility.transcribes-spoken-dialog,public.accessibility.describes-music-and-sound"`, the value Apple's HLS authoring spec uses for SDH. AVKit can label and rank the option from it. The remote HLS master rewrite writes the same value.

The recommended host pattern for PiP / AirPlay:

1. Observe `$nativeSubtitleRenditionAvailable` (wait for the first cues to be ready before activating).
2. On entering PiP / AirPlay / external display: call `setNativeSubtitleRendering(true)` (or resolve the ordinal yourself via `setNativeSubtitleSelected(track:)`), and hide the host overlay. A wireless AirPlay receiver (AE#955) and the window of a `PictureInPictureSession` (AE#1485) are covered even without that call, since the overlay cannot reach them. The engine raises a request of its own for each and withdraws it when that display ends.
3. On leaving: call `setNativeSubtitleRendering(false)` and re-enable the host overlay. This withdraws only the host's request. A receiver that still shows the picture keeps its subtitles.

This avoids double subtitles during inline playback (where the host overlay is already painting them), and makes sure the user sees subtitles the moment the stream is mirrored or sent to PiP.

#### Showing the host's pick in AVKit's menu (`markerOnly`)

A host that draws a bitmap track itself inside a stock `AVPlayerViewController` would normally see AVKit's subtitle menu say "Off", because the engine keeps the legible group deselected while the overlay paints. `setNativeSubtitleSelected(track: n, markerOnly: true)` selects rendition `n` in that menu without drawing anything (AE#1052). The user sees their track ticked and can pick Off or another track from the menu.

- The marker rendition is served as empty WebVTT segments, so AVKit shows no text and no caption box over the host's overlay. The host's text style rules are left alone.
- No OCR runs for a marker. Bitmap recognition starts only when the rendition has to carry text.
- `setNativeSubtitleRendering(true)` (PiP, AirPlay, external display) turns the marker into a full rendition: OCR arms, and the engine deselects and reselects so AVKit refetches the segments under the playhead with text. Measured on an iPhone with iOS 27, the first OCR cue showed up right after the reselect.
- `setNativeSubtitleRendering(false)` goes back to the marker instead of deselecting.
- Any plain `setNativeSubtitleSelected(track:)` call, nil included, replaces the marker. The marker survives the engine's own reloads (audio switch, recovery, AirPlay).
- `clearSubtitle()` leaves the renditions' stores in place, so a marker set after subtitles-off still lands on the rendition AVKit fetches.
- When the marker moves to another track or to Off, its rendition stays empty until AVKit's select of the new choice has landed. AVKit keeps asking for the old rendition until then, and an empty answer costs nothing, while a rendition waiting for text that never comes holds each request for 3 s. Only a marker that becomes the display itself (`setNativeSubtitleRendering(true)`, or a plain select of the same track) gets its text at once.
- Scope is the VOD loopback, the same as bitmap renditions in general.

#### Following AVKit's menu: the selection state

A select takes a while to land, and the item's legible selection reads empty for most of it. `nativeSubtitleSelectionState` says why it is empty (AE#1141).

A host that lets the viewer pick tracks in AVKit's own menu and follows it through `AVPlayerItem.mediaSelectionDidChangeNotification` sees the same empty selection in two cases. One is the viewer picking Off. The other is the engine on its way to a select: it fills the rendition before AVKit may see it, then deselects and reselects to make AVKit attach its renderer. Measured on an Apple TV 4K with tvOS 27.2.1 and one SubRip track, the selection was empty from 51 ms to 2,485 ms after the pick. Waiting until the track has been seen selected does not help either, because one notification inside that window still read the pick for an instant.

| State | Means | An empty selection is Off |
| --- | --- | --- |
| `idle` | Nothing selected or asked for, or no session item. | yes |
| `preparing(ordinal:)` | From the call until AVKit holds the selection. The engine's own replays (recovery, audio-switch and AirPlay reloads, the PiP re-anchor) pass through here too. | no |
| `selected(ordinal:)` | AVKit holds the selection. A `markerOnly` select reads this as well. | yes |
| `refused(ordinal:)` | The engine left the rendition deselected: empty at the playhead, no matching option in the legible group, or no item to select on. | no |

`emptySelectionMeansOff` holds that rule, so the check is one line:

```swift
if item.currentMediaSelection.selectedMediaOption(in: group) == nil,
   engine.nativeSubtitleSelectionState.emptySelectionMeansOff {
    // the viewer picked Off
}
```

- `preparing` starts inside the host's call, so a notification handled after it already reads it.
- `clearSubtitle()` while the rendition is the display reads `idle` at once and drops a select still waiting on its pre-fill, so the rendition does not come back on a second after Off.
- A reload that carries a pick (audio switch, AirPlay LAN swap, background return) reads `preparing` across its own teardown until the pick is back on the new item. It does not drop to `idle` in between.
- A refusal is not final. When a later select lands (the host's next call, a reload, or the re-anchor after a seek), the state moves through `preparing` to `selected`. The engine refuses because AVKit keeps whatever it is handed, so an empty rendition selected now would show nothing for the rest of the session ([Sodalite#156 above](#native-subtitle-renditions-webvtt-for-pip-airplay-and-external-display)).
- The Sodalite#65 pin deselects a pick the system or the viewer made before the host asked for any track. That clear happens while the state is still `idle`, and `systemCaptionRequest` names the pick right after it.
- Every change writes one `AE#1141 native subtitle selection state:` line to the engine log.

### Live HLS subtitle renditions (host overlay)

A live channel carries its subtitles the same way a VOD stream does: as an `EXT-X-MEDIA:TYPE=SUBTITLES` group in the upstream master. The live ingest demuxes only the picked video variant, so that group never reaches the demuxer. Without the handling below, a channel offering three subtitle languages would produce no subtitle track at all (#359).

**What the engine does.** It surfaces the master's renditions as tracks (synthetic ids from `liveSubtitleRenditionTrackIDBase`, 300000). When the host selects one, it fetches its WebVTT segments and publishes the cues on the same host-overlay surface the CEA-608 tap uses. This is the overlay path, not a legible `AVMediaSelection`: the live loopback serves a media playlist, which cannot declare a rendition (see [Routing scope](#routing-scope)).

**Lazy by design.** The tracks come from the master's declaration alone, and nothing is fetched until a track is selected, so a channel watched without subtitles pays no second HTTP loop. Selection starts a poll of the rendition playlist at its `EXT-X-TARGETDURATION`, and only unseen segment URIs are fetched, so a poll that arrives before the window moved costs one small request.

Three properties to know when reading `[LiveSubs]` log lines:

- **Placement comes from the playlist geometry, not from `X-TIMESTAMP-MAP`.** The spec's own anchor is unusable in the field. Measured against a public broadcaster, every segment carries the same constant map, whose MPEGTS value sits two hours away from the video PTS. What renditions of one program do share, byte for byte, is `EXT-X-MEDIA-SEQUENCE` and `EXT-X-PROGRAM-DATE-TIME`. So a cue is placed at its segment's broadcast time plus its offset inside that segment. An upstream without `EXT-X-PROGRAM-DATE-TIME` therefore has no placement at all. The loop says so in the log and stops, rather than publishing something plausible and wrong.
- **The fetch is anchored at the playhead, not at the head of the playlist.** A rendition playlist is not a handful of segments (a two-hour DVR window is 3600 entries), so everything older than 120 s behind the playhead is marked seen without being fetched. Enabling subtitles and jumping back a little still lands in covered ground.
- **A producer seam republishes the source-axis shift.** Cues already placed then refer to an axis that no longer exists. The loop watches its own pairing and re-anchors, so a long session does not drift further out the longer it runs (6.21.1).

`aetherctl play --live-ingest --subs <lang>` exercises this against a real channel. It is the only CLI route that does; without it, #359 stayed invisible for a long time.

### Authored ASS styling

Hosts that render authored ASS styling themselves (positioning, speaker colours, karaoke) opt out of the stripping with `LoadOptions(preserveASSMarkup: true)`. Then:

- Cues carry the raw event line (override tags, style references, escapes intact).
- The script header (`[Script Info]` + `[V4+ Styles]`) is surfaced.
- `engine.fontAttachments` carries the container's embedded fonts (TTF / OTF) for the renderer's font directory. They arrive after the first frame (AE#1129), so observe `$fontAttachments` and rebuild the renderer's font set when it changes. `$attachmentReadState` says when the read is over, also for a file without fonts (AE#1226). A host that does not use them sets `LoadOptions.skipsContainerAttachments` and nothing reads them (AE#956).

**Fonts under a modern MIME type no longer stretch the open (AE#1129).** MKVToolNix labels fonts `font/ttf`, `font/otf` or `font/sfnt` by default (on Windows since v58), and since v99 it rewrites the older names to these whenever it remuxes. libavformat's Matroska demuxer only knows the older names (`application/x-truetype-font`, `application/vnd.ms-opentype`), so it leaves such an attachment without a codec id. `find_stream_info` counts that as a stream it has not identified yet, and an attachment never sends a packet, so the analysis read on to its full 60 s window before the first frame. The demuxer now gives these attachments a placeholder codec id for the analysis and takes it away again afterwards. The fonts and `fontAttachments` are unchanged, and the `open timings` line counts the skipped attachments as `attachmentsParked`.

Measured on a 970 MB MKV with 14 fonts and about 5 Mbit/s of video and audio, over a 68 Mbit/s link: the analysis went from 4.5 s and 36.7 MB to 0.22 s and 256 KB.

**The fonts themselves are read after the first frame (AE#1129).** libavformat reads the whole Attachments element inside `avformat_open_input`, so before this the fonts' full transfer sat in front of the first frame: on the file above, 11.2 s of its 12.1 s start. Now the session's open skips them and a second reader fetches them once the first frame is up, which took that start to 1.0 s, with the fonts arriving at 16.4 s. Details and the cases that still read at open: [api › `readsContainerAttachmentsAtOpen`](api.md#readscontainerattachmentsatopen).

`ASSScriptBuilder` reassembles raw event cues + header into a complete script for whole-file renderers such as swift-ass-renderer's `loadTrack(content:)`. It is hardened against real-world Matroska tracks: it synthesizes an `[Events]` section, strips NULs, and dedupes by content, since real files hardcode `ReadOrder: 0`.

**ASS and SSA only (AE#587).** The flag reaches ASS and SSA tracks only, on the embedded and the sidecar path alike. libavcodec normalises SubRip, WebVTT and mov_text into event lines of the same shape (through `ff_ass_add_rect`). So those rects carry an ASS payload the engine could emit, and it deliberately never does. No header is surfaced for them (`TrackInfo.assHeader` is ASS/SSA-only), which would leave a host stripping the nine leading fields by hand. A session that mixes an ASS track with a SubRip one therefore needs no reload to switch between them, and `aetherctl play --preserve-ass-markup --subs <track>` shows which of the two a given track is.

**Where the header arrives (AetherEngine#48).**

- Embedded tracks carry it on `TrackInfo.assHeader`. `Dialogue:` lines a muxer left in it are taken out and arrive as cues instead ([ASS events stored in the track header](#ass-events-stored-in-the-track-header-ae1127)).
- External `.ass` / `.ssa` sidecars loaded through `selectSidecarSubtitle(url:)` under the same `preserveASSMarkup` flag carry it on `engine.sidecarASSHeader` (extracted from the file's subtitle-stream extradata; nil for SRT / VTT and when preservation is off).

Both pair with the raw event-line cues the same way.

The native WebVTT renditions strip the markup at serve time, so PiP, AirPlay and an external display show plain text in the system caption style while the host overlay keeps the styling ([Native subtitle renditions](#native-subtitle-renditions-webvtt-for-pip-airplay-and-external-display)).

The host stays in charge of the actual paint: text styling, overlay layout, fade transitions, position scaling against the on-screen video rect.

## Frame extraction

`FrameExtractor` produces still `CGImage`s from a media URL. It uses an FFmpeg decode context isolated from playback, so a scrub-preview decode cannot disturb the frame on screen.

- `thumbnail(at:maxWidth:)` seeks to the nearest keyframe, for scrub previews.
- `snapshot(at:maxSize:)` decodes forward to the exact time, for user-triggered stills.

The API, its lifecycle and the cache-backed stills of the active session are in [api › Stills and thumbnails](api.md#stills-and-thumbnails). What depends on the format:

**HDR stills.** PQ / HLG BT.2020 frames are tone-mapped to SDR BT.709 through a zscale + tonemap libavfilter graph before the `CGImage` is built, so HDR10 / HLG / DV P8.x stills match what the user sees instead of washed-out grey.

**Dolby Vision Profile 5 and AV1 Profile 10.0** (IPT-PQ base layers with no HDR10 fallback) route through `DolbyVisionStillConverter`, an optional component compiled only with the `DolbyVisionStillReshaping` package trait (on by default, [Installation › Optional components](installation.md#optional-components)).

- With the trait, the converter applies the full reconstruction from the RPU in `AV_FRAME_DATA_DOVI_METADATA`: the reshaping curves first, then `ycc_to_rgb` + the IPT-PQ LMS matrices, then a BT.2390 tone curve. Their stills come out with correct colour instead of the green / magenta cast a plain YCbCr read produces.
- `captureDisplayedFrame()` also gets the reshaped frame as a 10-bit BT.2020 PQ buffer, before the tone curve ([api › The frame on screen](api.md#the-frame-on-screen)).
- Built without it, such a source yields no still at all (nil, `supportsCacheBackedStills` false, no I-frame rendition) rather than the planes read as YCbCr. A held picture plays the frame through the system compositor instead ([api › Held pictures across an audio switch](api.md#held-pictures-across-an-audio-switch)). [api › Scrub previews for Dolby Vision Profile 5](api.md#scrub-previews-for-dolby-vision-profile-5) is the preview for that case.

## Disc (DVD / Blu-ray ISO)

Decrypted disc images play through the normal decode path via a synthetic seekable byte source. `DiscReader` detects and routes both local `.iso` URLs and `MediaSource.custom` ISO readers.

**Not supported, for both formats:** decryption (CSS / AACS retail discs must be ripped decrypted first), GPL nav libraries, menus, BD-J, multi-angle.

**Telling an image from a file.** A local media file is checked for a disc image by its content, not its name, and so is a custom reader unless it turns the check off (`discImageProbeEnabled`). With the ISO 9660 signature or a UDF anchor it goes to the disc readers. Without either it opens as ordinary media.

The anchor is the descriptor that leads to a UDF volume's structure. It counts only when three fields of its descriptor tag hold: the tag id, the tag's checksum and the sector number the tag records (ECMA-167). The id alone is two bytes, which an ordinary file can hold at the anchor's offset. An MP4 that did was refused as a malformed disc (AE#1389).

### DVD-Video ISO

1. `ISO9660Reader` reads the ISO9660 bridge filesystem. An image without a bridge volume (UDF only) has `VIDEO_TS` listed by `UDFReader` instead, once no `BDMV` is found there.
2. `DVDIFOParser` reads the VMGI (VIDEO_TS.IFO) TT_SRPT to enumerate the disc's titles, and each title set's VTS IFO (VTS_NN_0.IFO) program chain for the title duration and chapters.
3. `DVDTitleSelector` groups each title set's content VOBs (whole-VTS, largest first).
4. `ConcatIOReader` presents the selected title's concatenated VOBs as one seekable source, demuxed as MPEG-PS.

- **Fallbacks.** On an unreadable VMGI it falls back to the VOB-size grouping. An unreadable VTS IFO leaves the title's duration and chapters empty but still plays.
- **Timeline.** The main program chain's cells are folded onto one title timeline with the Blu-ray clip fold, each cell's timestamp base read from its navigation packs, since many discs restart the timestamps at a cell. Only a chain whose cells follow each other from the first title sector, with no angle block, is folded.
- **Seeking.** A seek goes to the VOBU's byte through the VTS time map (VTS_TMAPT).

### Blu-ray ISO

1. A read-only `UDFReader` (UDF 2.50, including the metadata partition and fragmented-file allocation descriptors) resolves BDMV.
2. `MPLSParser` + `BDTitleSelector` enumerate every `.mpls` playlist as a selectable title (longest first, so id 0 is the main feature; trivially short menu / FBI-warning playlists are filtered).
3. The selected title's `.m2ts` clips are concatenated and demuxed as MPEG-TS (H.264 / HEVC / VC-1, AC3 / EAC3 / DTS / TrueHD / LPCM, PGS subtitles).

**Play items that use part of a clip (AE#1169).** Each play item plays only its clip's `in_time` to `out_time`, not the whole file. TV discs need this: several episodes share one `.m2ts`, each with its own playlist. The cut comes from the clip's EP map (`BDMV/CLIPINF/*.clpi`, the keyframe index), because bytes can only be cut where a keyframe starts:

- the part starts at the first keyframe at or after `in_time` and ends where the last keyframe at or before `out_time` starts. Rounding inward means a title never shows a frame of the neighbouring episode. When a time is not on a keyframe, the title loses up to one GOP (a group of pictures, usually under a second) at that end;
- two cases round outward, so the part plays at all: a part shorter than one GOP ends at the keyframe after it, and an `in_time` inside the clip's last GOP starts at that GOP's keyframe;
- a clip whose clock restarts (an STC sequence change, from the CLPI's SequenceInfo) is searched only in the sequence the play item names, since the same time occurs once per sequence. A part never reaches past its sequence: where no keyframe bounds it, the sequence's first or last byte does;
- a clip split over consecutive play items is cut at one byte, so nothing plays twice or drops out at the seam;
- the title's duration, chapters, timeline and seek table follow the parts as they play.

A clip without a readable EP map, or a title with more than 256 distinct clips, plays its clips whole as before.

**Seeking.** A seek goes by the clips' EP maps (`BDMV/CLIPINF/*.clpi`, the keyframe index): the folded title time names the clip, its `in_time` turns that into the clip's own clock, and the map gives the keyframe's byte. The seek is one byte reposition. It also holds on titles whose clips run their clocks over the same range, where a timestamp search lands in the wrong clip. A title with a clip that has no readable EP map seeks by timestamp.

**UHD Dolby Vision (AE#805).** A UHD clip's Dolby Vision lives in a second HEVC stream, the enhancement layer on PID `0x1015`, whose access units carry the RPUs. The base layer on `0x1011` carries none, and neither has a DOVI record.

- `BluRayDolbyVisionLayers` (in the demuxer) appends each RPU to the base picture with the same PTS, declares the base layer Profile 7 and keeps the enhancement packets to itself. So the clip takes the Profile 7 to 8.1 conversion like a remux, instead of playing as HDR10. On the 8.1 path the enhancement layer's pictures are not folded in.
- When the dual-layer route is wanted, the demuxer joins the two PIDs into one unit per picture instead (`DolbyVisionLayerJoin`, see [Dolby Vision FEL](dolby-vision-fel.md)), so a FEL clip takes the dual-layer route. A clip whose layers cannot be joined (a transport stream with no parameter sets in its record) still logs `not taken (enhancement layer on its own PID ...)`.
- A Matroska or MP4 file that carries the enhancement layer as a second video track is treated the same way. That means a `dvcC` record on the enhancement track declaring the enhancement layer only, and on the other track either a Profile 7 base-layer record or (as in Dolby's own `dby1` MP4 layout) a plain HDR10 base track with no record at all.
- This applies to folders as well.

### Remote disc images (AE#860)

A remote disc image is recognized by:

- its `.iso` / `.img` / `.udf` extension, or
- on an extensionless URL, the `Content-Type` of the opening response: `application/x-iso9660-image`, `application/x-cd-image`, `application/vnd.efi.iso`, `application/x-udf-image`, `application/x-raw-disk-image`, or
- an `application/octet-stream` answer whose body has a volume descriptor identifier (`CD001`, `BEA01`, `NSR02`, `NSR03`) in sector 16, which is already in the opening buffer. No extra request is made for it.

The type or signature only routes the open to the disc adapter. The ISO 9660 / UDF structure decides, and a body without one plays as ordinary media.

It needs an origin that honours HTTP `Range`, because a disc image is a filesystem that only random access can walk. The range probe is judged at the response head. An origin that answers it with a 200 fails the load with an error naming the cause (the body is never downloaded). A range answered wider than asked is cut where the range ends.

### Blu-ray folders

A disc ripped as a `BDMV` folder rather than an image plays the same way, through `MediaSource.custom` with a `DiscDirectoryReader`: the host lists the folder's files (path relative to the disc root, and size) and opens any one of them on request. `HTTPDiscDirectoryReader` is the ready-made one, with one URL per file, so an origin serves the disc as plain files over `Range` and never remuxes it.

The engine recognizes a folder by its reader's conformance (to `DiscDirectoryReader`), so `discImageProbeEnabled` does not matter for it. That flag gates signature reads on a byte source, and a folder has none. A controlled probe (`limits` or `cancellation`) reads a folder too. The playlists, IFOs and clip infos that recognition opens, and the clips' bytes, all count against `maxInputBytes`. A cancellation or a spent budget stops the scan before the next file opens.

Recognition is the image path with files in place of UDF extents:

- the same bounded playlist scan and title selection,
- the selected title's `.m2ts` files concatenated in playlist order as one MPEG-TS,
- the same multi-clip timeline, chapters and STN track languages,
- the same cut of each play item to its part of the clip when the folder carries `BDMV/CLIPINF`,
- the same seek by the clips' EP maps when the folder carries `BDMV/CLIPINF`.

A host that already knows the main playlist names it in `preferredPlaylist`, and only that playlist is read and published as the title. The name to pass is `TitleInfo.playlist` from an earlier open, so a host can store it at the first open and skip the scan of every `.mpls` from then on. The concatenating reader opens a clip's file when the read reaches it, and keeps at most three open.

`preferredPlaylist` makes the title list one title long. A host that wants the named title AND the rest of the disc passes the name as `discPlaylist` to `load` or `probe` instead: the engine then reads every playlist and keeps reading the folder that way on every open of the session, so `selectTitle(id:)` reaches every title (AE#1171). That costs what a folder without a preference costs. A `discPlaylist` equal to the preference keeps the one-playlist read.

### DVD-Video folders

A listing that holds `VIDEO_TS/` files and no playable Blu-ray title is read as DVD-Video instead, by the same title-set code as an image. The selected title set's VOBs are concatenated in part order, which is the same run of bytes as their sectors on a disc, so the cell timeline and the VTS time map apply unchanged. `preferredPlaylist` does not apply.

### Title selection

- `engine.discTitles` (`@Published [TitleInfo]`) lists the disc's titles (id, name, duration, chapter count, and what the title is on the disc: `playlist` on Blu-ray, `titleSet` on DVD).
- On Blu-ray every title also carries its PlayItems (`clips`: clip, `IN_time`, `OUT_time`, STC id, connection condition) and its STN streams (`streams`: kind, PID, coding type, codec, language), read from the `.mpls` alone (AE#1172).
- `AetherEngine.probe(..., discTitleID:)` opens a chosen title without a session, so a host can read each title's tracks and chapters before playback (AE#1172).
- `load(..., discPlaylist:)` and `probe(..., discPlaylist:)` open a Blu-ray title by its playlist file (`00800.mpls`; case and the `.mpls` suffix do not matter), on an image, an image over HTTP or a folder, without a probe first to learn its id. The name wins over `discTitleID`. It has to be one of `discTitles`: a name the disc lacks, a playlist the selector leaves out (under 10 s, a repeated-clip decoy), or any name on a DVD opens the main title and writes a `[disc]` line (AE#1171). On an image, a pick by name after an earlier open of the same source finds its id in the cached title list and reads nothing again.
- `discPlaylistInventory` (on the session and on `SourceProbe`) names every Blu-ray `.mpls` that is not a title, with the reason, so every playlist in `BDMV/PLAYLIST` is either a title or listed there (AE#1255). The reasons are `tooShort` (under 10 s), `repeatedClipDecoy`, `unreadable` (bytes missing or none), `unparsable`, `tooLarge` (declares more than 8 MB) and `notScanned`. Nil on a DVD.
- `isComplete` is true when the scan looked at every playlist. Otherwise `scanStop` says why it ended early: one of the recognition bounds (4,000 files, 32 MB of playlists, 500,000 PlayItems, 16 unreadable playlists in a row), `directoryIncomplete` when the image's PLAYLIST directory could be read only in part, or `preferredPlaylistOnly` for a folder that read only its `preferredPlaylist`. The playlists past the stop are listed as `notScanned`, at most 4,000 of them. A host that removes titles from an earlier scan should wait for a complete inventory.
- A folder with a `preferredPlaylist` is never complete, because it reads one playlist. To get a complete inventory from it, probe or load with `discPlaylist`, which reads every playlist (AE#1171).
- When the rules would leave no title at all, every playlist becomes one and nothing is excluded.
- `id` is the title's position in this scan, longest first, and can name another title after the disc was replaced. `playlist` and `titleSet` come from the disc itself, so a host stores those to recognize a title at a later open.
- `engine.selectedDiscTitle` is the active one.
- `engine.selectTitle(id:)` switches title, rebuilding the pipeline from the new title's head.
- `engine.selectTitle(playlist:)` switches to the title that plays a playlist file. A title in `discTitles` switches by its id. A folder opened with `preferredPlaylist` lists only one title, so there the engine reads the new playlist alone and opens it, and `discTitles` again holds the one title playing (AE#1171).

The selection survives audio-track switches and background-resume reloads. A fresh `load` defaults to the main title (an out-of-range id clamps to it). Blu-ray enumerates all playlists. A DVD enumerates its title sets (the VMGI TT_SRPT title list, resolved whole-VTS, with the duration read from each VTS's main program chain; per-cell / episodic splitting is deferred).

### Chapters

`engine.discChapters` (`@Published [ChapterInfo]`) carries the selected title's chapters. `engine.selectChapter(id:)` seeks to one (a thin `seek` wrapper, no pipeline rebuild).

- **Blu-ray:** from the playlist's PlayListMark entries (entry marks only; link points dropped), each mark's timestamp on its clip's STC offset by the clip's in_time and the cumulative duration of preceding play items.
- **DVD:** from the main program chain's program map plus the cumulative cell playback times.

Chapter starts are title-relative (0-based). `selectChapter` adds the title's content-start base (the native playlist shift, or the software path's container start PTS), so the seek lands on the source-PTS playback axis.

### Track languages

Neither disc format carries a track language in the stream. A title demuxed on its own reports every audio and subtitle track as undetermined, and `preferredAudioLanguages` / `preferredSubtitleLanguages` have nothing to match on. So the languages are read out of the disc's own navigation data and backfilled onto the tracks by stream id:

- **Blu-ray:** from every PlayItem's STN table (the ISO 639-2 codes beside each stream's PID, first declaration winning).
- **DVD:** from the VTS IFO audio and subpicture attribute tables, with the title's main program chain naming the substream each attribute is actually carried as. A stream the chain marks absent is dropped. Without a readable chain the attribute's position is used, which is how the great majority of discs are authored.

Only an undetermined track is filled in: a language the container really declares stays authoritative. `aetherctl disc-inspect` prints what a disc declares per title, so a disc whose tracks stay undetermined can be told apart from a disc that declares nothing (#527).

### Subpicture streams and the probe

An MPEG-PS demuxer can meet a new stream at any packet, so libavformat never lets `find_stream_info` stop early on a DVD. With the playback budget, that would mean 50 MB read on every open, and a subtitle whose first packet came later would not be a track at all.

So for a title whose VTS IFO is readable, the engine creates every subpicture stream the IFO declares before the probe. `mpegps` routes packets to an existing stream by id. The engine joins each subpicture's PES fragments itself, because libavformat's `dvdsub` parser only attaches to streams the demuxer created. Such a title then probes 8 MB / 5 s (#651).

- Stream indices on such a title start with those subpicture streams.
- A disc without a readable VTS IFO keeps the full budget.

### Container chapters

`engine.mediaChapters` (`@Published [ChapterInfo]`) carries the chapters a Matroska or MP4 container declares, read off the probe demuxer at load. It is empty for disc sources, which publish `discChapters` instead, so exactly one of the two is populated.

**Axis (#815).** `startSeconds` and `durationSeconds` are on the 0-based axis that `currentTime` and `seek(to:)` use, so a host hands `startSeconds` straight to `seek(to:)`. The engine gets there by moving each container time back by the origin the playback clock begins at:

- the container start, on the native path,
- the software clock's session zero, on the software path (0 within its 2 s tolerance),
- 0 for live.

Raw container times are on the `sourceTime` axis instead.

**Details.**

- A chapter that ends at or before that origin (a pre-roll ahead of a container start of 5 s) is left out. One that straddles it starts at 0.
- The list is empty until the backend is chosen, because the origin is not known before. It is rebuilt from a probe-time snapshot when the software clock anchors, so it follows the seek axis when that zero moves.
- `selectChapter(id:)` resolves against `discChapters` only, and no-ops for a container chapter id.
- Ids are assigned sequentially in start order, so they stay usable as list indices. Untitled entries are numbered "Chapter N".
- A chapter's duration runs to the next chapter's start rather than to its declared end, because muxers routinely write `end == start`. The last entry falls back to its declared end, then to the container duration.

## Custom byte sources (`IOReader`)

`MediaSource.custom(reader, formatHint:)` plays from a host-owned byte source (a memory buffer, an encrypted container, a tuner spool) through the same decode paths as a URL. Its contract (`cancel()`, in-place rebuilds, where a reopen starts, the position axis) is in [api › Custom byte sources](api.md#custom-byte-sources-ioreader). An endless fragmented-MP4 live stream, a go2rtc `/live/mse` WebSocket say, conforms to `FragmentedSegmentBoundarySource` ([api › Endless fragmented MP4](api.md#endless-fragmented-mp4-fragmentedsegmentboundarysource)).

## udp, rtp and rtsp (host-fed only)

A `MediaSource.url` with a `udp://`, `rtp://` or `rtsp://` scheme does not open, and that is on purpose (AE#1184). The FFmpeg build ships no network protocols, only `file`, `pipe` and `data`. Every byte the engine plays goes through its own reader, which is where cancellation, timeouts, header rules and log redaction live. FFmpeg's socket code would bypass all of that and add attack surface to every app that links the engine.

IPTV channels that an ISP lists as multicast addresses (`udp://@239.x.x.x:port`, `rtp://239.x.x.x:port`) play when the host reads the socket itself and hands the bytes over:

- Pass a forward-only `IOReader` with `formatHint: "mpegts"` and load with `isLive: true` ([Custom byte sources](#custom-byte-sources-ioreader)). `HLSLiveIngestReader` is a public example of a forward-only reader.
- Plain UDP carries the MPEG-TS packets as they are.
- RTP puts a header in front of each datagram: 12 bytes, plus 4 per CSRC and the extension block when its flag is set. The reader strips it and puts the datagrams back in sequence-number order.
- On iOS and tvOS, joining a multicast group needs Apple's `com.apple.developer.networking.multicast` entitlement, which Apple grants per app on request.

The same channels relayed as HTTP (for example by udpxy) need none of this. They play as [raw live MPEG-TS](#raw-live-mpeg-ts-and-the-live-join).

RTSP (catch-up on many ISP lists) is out of scope. The host would have to implement the RTSP session itself. The `udp`, `rtp` and `rtsp` entries in `SourceProbe`'s live heuristic only mark a source as live and do not mean the schemes open.

## Network sources (SMB)

The optional `AetherEngineSMB` product plays media off an SMB share (SMB 2.0.2 and 2.1, read-only, NTLMv2 or guest) as a seekable `IOReader`, so track switching, subtitles and scrub previews work as on a URL. No SMB3 encryption or signing, so an SMB3-only server does not connect. Setup and limits: [guide › SMB shares](guide.md#smb-shares).

## Live ingest, AES-128, SSAI

### HLS live ingest

A live HLS upstream can be ingested directly via `HLSLiveIngestReader` (a public forward-only `IOReader`), with no media server in the data path. A video segment need not start at a keyframe, so the ingest uses the same probe budget as raw live video before choosing the playback path. Audio rendition URIs must name media playlists, not another master playlist.

- **Cookies.** Each tune has a private in-memory cookie store. Its audio rendition and live reopen reuse that store; a different tune starts empty. A CDN on another host gets the stored cookies scoped to it, such as its own session cookie; another port on the playlist's host gets none.
- **Prefetch (#177).** Segments are fetched through a bounded prefetch pipeline: up to 4 in flight, committed to the byte stream strictly in playlist order. Requests count against both the destination and a capped playlist origin, including when companion audio uses a different host. So the connection and TTFB (time to first byte) latency of each segment overlaps with the others, and high-bitrate channels buffer ahead of real time.
- **Supported:**
  - MPEG-TS segments, whole or as `EXT-X-BYTERANGE` sub-ranges of one resource (fetched with a `Range` request; an origin that answers 200 has the sub-range cut from the whole body),
  - fMP4 / CMAF segments (`EXT-X-MAP`), below,
  - demuxed-audio variants (`EXT-X-MEDIA` audio groups, fetched by a companion reader and merged by DTS), on the native path only. The rendition is the session's audio even when the variant's segments carry audio of their own, as RFC 8216 asks and AVPlayer does. The software path has no side-audio merge and keeps the variant's muxed audio,
  - packed-audio renditions (raw AAC, AC-3 or E-AC-3 frames without a container, each segment opening with an ID3 timestamp). Only the first timestamp is read, and the clock counts samples from there. After a lost audio segment or a jump in the video's timestamps, sound and picture are therefore out of step,
  - AES-128 clear-key segments (below).
- **AES-128.** Clear-key segments (`EXT-X-KEY:METHOD=AES-128`, the standard FAST-channel scheme) are decrypted in-line by `HLSSegmentDecryptor`. The key is fetched once per clip and memoised, and each segment is decrypted (AES-128-CBC / PKCS7) before demux. When the segment or key origin has a request cap, each segment fetch finishes before its key request starts. This is standard HLS clear-key, not FairPlay / Widevine.
- **Refused** with a typed `HLSIngestError`, so the host can fall back to a server-mediated URL: SAMPLE-AES, keyless AES-128 (no `URI`), and a key-fetch / decrypt failure.
- **Retries.** A playlist refresh, segment or key request that fails is retried within a budget that depends on the failure, counted from the first failure:

  | Failure | Budget |
  | --- | --- |
  | A refusal (429, 503, 509) | 60 s (`refreshRetryBudget`) |
  | Any other 5xx, an origin-side transport error (such as `cannotConnectToHost` or TLS failure), or any link outage before the first segment was delivered | 12 s (`unreachableRetryBudget`) |
  | A link-outage transport error (`timedOut`, `networkConnectionLost`, `notConnectedToInternet`, `cannotFindHost`, `dnsLookupFailed`, `dataNotAllowed`, `internationalRoamingOff`) after the first segment was delivered | 28 s (`midStreamNetworkLossRetryBudget`) |

  The last row is the viewer's own network more often than not. A satellite link handing over (airplane Wi-Fi) goes silent for 10 to 15 s and then carries on, and the 12 s budget used to end such a channel just before it resumed. A tune, any 5xx, and origin-side transport errors (such as `cannotConnectToHost` or TLS failures) keep 12 s, so a channel that is dead at tune still fails over fast. The cost sits mid-stream: an origin that stops answering without refusing (it times out) or a CDN host that stops resolving looks like a lost link, so it takes the 28 s too before the host's fallback gets a turn. A reader the live reopen builds starts over at 12 s. On the native path the stall ladder can retune before the 28 s run out ([Architecture › A stall while AVPlayer waits on the loopback](architecture-native.md#a-stall-while-avplayer-waits-on-the-loopback)).

- **A playlist that stops growing.** The ingest ends with `ingestStalled` when several refreshes in a row bring no new segment. The refreshes are paced by the last segment, and the limit lasts as long as it would behind the longest listed one, so a short last segment does not end a feed whose next segment is long. It also follows how much the playlist listed at a time in its last three growths, at least 6 s until it knows three and never more than 10 s. So 2 s segments that a packager cuts out of 6 s ones, and lists three together, do not end the feed between two batches.

#### fMP4 segments (`EXT-X-MAP`)

A playlist with `EXT-X-MAP` carries fMP4 (CMAF) segments. The ingest hands the demuxer one byte stream: the init section (`ftyp` + `moov`), then every segment (`moof` + `mdat`). FFmpeg's `mp4` demuxer reads it.

- **The reader picks the demuxer.** It classifies the first segment and answers `"mp4"`. `Demuxer` asks the reader before it opens, so the `"mpegts"` hint that hosts and the engine's own reroutes pass needs no change. The log line is `live ingest names its own demuxer: mp4`.
- **The init section** is fetched alongside the first segments, with the same headers and request budget, and written once in front of the first segment. A `BYTERANGE` on the map is honoured (an origin that ignores `Range` has it cut from the whole body). Under an AES-128 key the map needs the key's `IV`, as RFC 8216 asks; an init section that arrives as fMP4 anyway is used as it is.
- **A map that repeats** (after a discontinuity, or under a new URI) with the same bytes continues the stream.
- **A map whose bytes change** ends the stream in front of that segment. FFmpeg's `mp4` demuxer reads one `moov` and skips any later one, so the new init cannot simply follow. The log line is `init section changed at segment`. What happens next depends on the route:
  - **Native, muxed audio:** the live reopen (#199) opens a fresh demuxer on that segment. With the same video configuration (codec, size, time base and `avcC` / `hvcC` record) and the same audio configuration (codec, rate, channels and the AAC `AudioSpecificConfig`) playback continues. Otherwise the session asks the host to retune (`liveSourceReset`), as for any other layout change.
  - **Native, demuxed fMP4 audio rendition:** such a session has no in-session reopen, so every init change asks the host to retune (`liveSourceReset`), even with the same configuration.
  - **Software route** (all AV1 on tvOS, VP9, `preferredDecodePath = .software`): it has no reopen either, so it asks the host to retune (`liveSourceReset`). The session does not end; `.ended` is kept for a source that really ended.
- **A later init section that fails** (a 404 because the packager listed the ad's map before its init reached the CDN, a timeout) is handled like a changed one: the stream ends in front of its segment and the fresh reader fetches it again. Only the init the stream starts with fails the ingest.
- **A reader that ended at a changed init and then failed before its first segment** hands its successor the same segment, never the session's own join point, so nothing from before the change plays twice.
- **Demuxed audio** in fMP4 works the same way: the companion reader delivers its own init and segments, and the side demuxer reads them as `mp4`.
- **The demuxer's index stays bounded.** The `mp4` demuxer keeps an index entry for every sample it reads and frees none on a forward-only source (about 21 MB an hour on a 50 fps channel with AAC). The reader stops each read at a segment end, and at that point the demuxer drops its index (`FragmentedLiveIndexTrim`). Measured in [measurements.md](measurements.md#live-fmp4-demux-index-growth).
- **Still refused:** an init section that is not fMP4, segments under a map that are not fMP4 (`unsupportedSegmentFormat`), a missing first init section (its HTTP status), and SAMPLE-AES (`encryptedNotSupported`).
- **A malformed map** (no `URI`, a bad `BYTERANGE`) fails only the live ingest, as `playlistInvalid`. The playlist parser notes it instead of throwing, so the carriage probe still sees `EXT-X-MAP` and hands such a stream to AVPlayer, as before maps were parsed.

### Server-side ad insertion (SSAI)

SSAI (ads spliced into the stream by the server) plays through the direct path instead of bouncing to a server transcode at the ad break. FAST channels (Pluto and similar) splice ad creatives that restart the source clock and often carry a different video PID, resolution and SPS than the program.

- The producer detects the program switch, parses the ad's SPS/PPS by hand (`H264SPS`) to build a fresh codec config, rotates the fMP4 muxer, and emits a versioned `#EXT-X-MAP` per discontinuity, so AVPlayer resyncs cleanly across the init and resolution change.
- Audio is re-anchored to the video timeline at every creative boundary (including amux creatives that mux audio on a separate source clock).
- With a demuxed audio rendition (Pluto TV: muxed programme segments, video-only ad segments, the sound of both in the rendition), the video PID switch works the same way. The merge orders the two readers by clock run before timestamp. Both clocks restart at the seam and each reader reaches it on its own schedule, so ordering by timestamp alone would hand out the ad before the end of the programme. Inside one run, two clocks more than 60 s apart (FFmpeg lifts the rendition's restart to 2^33 + x while the video stays at x) are compared by their distance from the run's first packets. A restart only one reader ever shows stops holding the other back after 10 s of its media. Every run change logs `merge clock run:`.
- **A rendition that opens on a bumper (AE#1221).** A demuxed audio rendition can start on a segment whose PMT names only video. The TS demuxer counts its streams as complete after one PMT, so the side demuxer would open on that segment alone and find no audio. The companion reader steps over up to four such leading segments and starts on the first one that may carry audio (`leading segment ... declares no audio stream`). A PMT with a stream type it does not know counts as audio, so only a positive "no audio here" skips.
- An `OutputTimestampSanitizer` keeps the stream monotonic across the splice.
- **Audio on a new PID.** When an ad carries its audio on a PID of its own, the producer follows it only for stream-copied ADTS AAC whose frames match the track's configuration (`audio follows the source to stream N`). A bridged track or another codec logs `not followed`, and those segments are cut without sound.
- **Software path.** It has no side-audio merge, so ads that carry their sound only in a demuxed rendition (Pluto) play silent there. A live source that depends on a demuxed rendition and has no muxed audio of its own fails fast on the software path (`demuxedAudioLiveUnsupported`, `HLSIngestError.demuxedAudioNotSupported`), so the host can fall back.

**Stall watchdog.** A no-cut stall watchdog sits underneath as a safety net. It tells a genuinely wedged pod (reading at full rate but unable to cut) from a slow source (a trickle) by read rate. A stall classed as a wedge whose video PTS is still advancing (a source delivering just below real time, #177) is held instead of retuned, with the watchdog re-armed. The number of holds in a row is bounded. Only a genuine wedge or an exhausted hold budget escalates to a host retune.

### Validation

The live path's sliding-window eviction (which bounds resident memory) and DVR rewind are confirmed on Apple TV against a real broadcast feed: `behindLiveSeconds` holds at real-time pacing, and the resident footprint stays bounded within the tvOS jetsam budget. The same behavior is exercised off-device through the `aetherctl live` / `hlsfixture` harnesses (sliding-window retention, real-time pacing, mid-stream reconnect, program-boundary discontinuities, DVR timeshift).

### Raw live MPEG-TS and the live join

Raw live MPEG-TS over HTTP (a tuner, a tuner proxy, or an IPTV panel's continuous form of a channel) is routed like any live source: the native loopback path, unless the codec, declared interlace or a host override sends it to the software path. When the initial live HTTP bytes already received carry aligned 188-byte TS or 192-byte M2TS sync bytes (`0x47`), `Demuxer` passes an explicit `mpegts` input format to `avformat_open_input` and skips FFmpeg's multi-kilobyte format probe while keeping `#EXTM3U`, MPD, JSON and MP4 classification intact.

**Software join on raw MPEG-TS.** Such a stream opens with whatever the origin holds of the channel, sent at link speed (8 to 18 s on one IPTV panel). A software session that started on the first packet of that burst would run the whole burst behind the broadcast for as long as it played. So once the burst has landed, the live feeder places the start `SoftwareLiveJoinPolicy.leadSeconds` (4 s) behind the newest media, on a keyframe, and the burst stays in the rewind ring. (The native path's AVPlayer already sits a holdback behind the newest segment.) After the join places the cursor, a source that keeps arriving faster than playback consumes is held before the ring evicts unplayed media ahead of the cursor (`LiveReadPacer`); a large DVR ring (such as a recording still in progress) continues reading at link speed until it nears its own window or byte cap.

**When the burst counts as landed.** The join watches the ring for at least 0.3 s, then until a quarter-second window grows no faster than playback, at most 1.5 s. A live HLS ingest that has handed over its whole join batch while the demuxer waits on an empty reader (`LiveIngestSourceInfo.joinIsSpent`) does not wait for the burst. Nothing more arrives before the next segment, so the start is the one the wait would reach. With `liveEdgeCushionSeconds` the join still waits until the ring holds the cushion.

Numbers: [measurements](measurements.md#live-join-the-burst-wait-on-an-hls-ingest).

**Raw MPEG-TS that arrives in bursts.** Some panels keep sending in bursts after the connect, for example 10 s of media every 10 s. A start 4 s behind the newest media (software) or a 9 s HOLD-BACK (loopback, 3 x TARGETDURATION 3) runs dry before a burst. Three things keep such a channel from stalling without making the zap slower:

- **The join looks once the connect burst has landed.** That is the moment it decided anyway, so the check adds no time. A source whose newest media still grows at least half as fast as the clock (`SoftwareLiveJoinPolicy.flowingGrowthRatio`, 0.5) is continuous and joins as before. One that has stopped is taken as bursting with a 10 s unit (`SoftwareLiveHoldback.assumedBurstUnitSeconds`). The software path then starts 16 s back, and the loopback serves a 16 s HOLD-BACK (`LiveEdgePolicy.burstHoldBackSeconds`: `1.5 x unit + 1 s`, at least one unit plus one TARGETDURATION plus 2 s, since AVPlayer only sees a burst at its next playlist reload). Both come out of the connect burst already in hand. On the loopback with a cushion set, the first serve waits for the backlog to land first (at most 1.5 s, the connect-backlog hold), because only a landed backlog says whether the source still flows.
- **The rhythm is measured.** The ring reader (software) and the cutter's read head (loopback) time how long the source goes without new media (`LiveBurstCadenceMeter`). The longest recent gap of 2 s or more becomes the source's delivery unit, replacing the assumed one. On the software path the session then holds the same holdback as a live HLS ingest with segments that long (next paragraph). On 10 s bursts that is a 16 s join lead, a rebuffer that resumes at 12 s ahead, and no catch-up unless the picture falls more than 28 s behind.
- **The rhythm is remembered per origin and folder** (`LiveSourceCadenceMemory`), in the caches directory, so it survives a relaunch. The folder is the URL's path without its last part. On an Xtream panel that is the account, so every channel there shares what one showed, and the next join starts at that depth on both routes, a rejoin after a stall included. A media server's Live TV puts a stream id in the folder, so one tuner never decides for another. The key is stored as a hash, since those folders carry credentials.
- **Only a rhythm that repeats is remembered.** A source has to show two gaps before its origin is stored as bursting. A silence over 30 s (`LiveBurstCadenceMeter.maximumGapSeconds`) is an outage, not a rhythm, and closes no gap at all. A source that delivers 12 s without a gap, at about real time, is remembered as continuous. A connect backlog still landing over a slow link does not count toward those 12 s.

A guess costs depth, never a stall. A continuous panel that hands over a second at a time can sit between two chunks at the moment of the join. That one session then starts 16 s back instead of 4 s. The origin is remembered as continuous after 12 s, and every later join there starts at the usual depth.

A ring that only holds the cushion is deep enough for the deep start from the beginning (see [`liveEdgeCushionSeconds`](api.md#liveedgecushionseconds)).

Measured with `aetherctl play --live --live-cushion 2.5` (loopback) and `--sw` (software) against a local origin that sends 49 s at connect and 10 s every 10 s:

| | Before | After, first join | After, origin remembered |
|---|---|---|---|
| Software | a stall every 10 s, each followed by a move back to 4 s; first picture 0.79 s | no stall, 16 s back; first picture 0.75 to 0.94 s | no stall, 15.8 s back; first picture 0.76 s |
| Loopback | two stalls in 75 s at a 9 s HOLD-BACK; first picture 2.05 s | no stall, 16 s HOLD-BACK; first picture 0.57 to 0.70 s | no stall; first picture 0.57 to 0.61 s |

Against the same origin sending a second at a time, nothing stalls either. The first join there was taken as bursting (it sat between two chunks), and the next one, origin remembered as continuous, started at the usual depth with its first picture after 0.76 s (software) and 0.17 s (loopback).

**Software join on live HLS (AE#813).** A live HLS ingest on the software path delivers a whole segment at a time instead, so its holdback follows the segment length (`SoftwareLiveHoldback`):

- The join starts `1.5 x segment + 1 s` behind the newest media (4 s on 2 s segments, 16 s on 10 s segments, at most 45 s).
- A rebuffer resumes only once one segment plus 2 s stands ahead of the clock.
- Return to Live lands as far back as a join.
- The live-edge verdict counts that distance plus one segment as the edge (the next segment can land right after a placement).

With a fixed 4 s lead instead, the buffer runs dry before every 10 s segment and the session stalls once per segment.

**Loading a live source.**

- Load it with `isLive: true` plus a `dvrWindowSeconds` for live semantics and the fastest open. An explicitly live load skips the open-time size probes entirely.
- `SourceProbe.isLive` flags no-duration network streams, so hosts can detect and reload.
- **Mid-stream joins (#107).** Sources joined mid-stream deliver their first samples at arbitrary PTS hours past zero. They anchor the clock at the first decoded sample on every session shape (live, live+DVR, and a plain VOD open of the same URL or of a mid-broadcast capture file), publishing session-relative positions while `sourceTime` stays on the source axis for subtitles.

**Reads on a live source return what has arrived (AE#1076).** FFmpeg reads a network source through a 256 KB buffer. On a live source the reader hands back whatever bytes are there instead of waiting until that buffer is full, the way a socket read does. Waiting for the full 256 KB cost 4 s per read on a 0.5 Mbit/s tuner sub-channel. That showed up as a 1.7 to 2.9 s `open_input` and as a live edge that moved in 3 s steps. A VOD read still fills its request.

Measured with `aetherctl play --live` against an origin that sends MPEG-2 + AC-3 in real time, PAT and PMT in the first packets: `open_input` went from 3.07 s to 20 ms at 0.68 Mbit/s and from 0.44 s to 2 ms at 4.8 Mbit/s.

**A PAT program that never sends its PMT.** The TS demuxer only knows its stream list is complete once every program its PAT lists has sent a PMT. Until then `avformat_find_stream_info` cannot take its "all info found" exit. Some IPTV panels and restreamers pass on a multiplex fragment whose PAT still lists a program they do not carry. Without a release, such a channel reads the whole playback budget (50 MiB / 15 s on live, 50 MiB / 60 s on VOD) after every stream it has is resolved.

- The engine releases that wait once the stream analysis has received data for 2.5 s while one program still has no PMT and another has its PMT and an audio or video stream. 2.5 s is five missed repetitions of the 0.5 s PMT interval ETSI TR 101 290 expects.
- A program whose PMT declares only data, SCTE-35 or teletext streams does not count. Those pass the analysis at once, so a release next to one would end it on the audio and video the demuxer guessed from their packets, before the TV program's PMT has declared its streams, their languages and its subtitle tracks.
- A stall counts as at most 0.5 s of that window, since no PMT can arrive while no data does. A source that stops delivering mid-analysis therefore does not run the window down.
- The release is what the demuxer does itself when the last PMT arrives, and it interrupts nothing. The analysis still stops only once every stream has its parameters, so late audio and a late keyframe are still waited for under the same budget, and no stream is dropped.
- A TS whose programs all send their PMT, and every other format, are untouched.
- A PMT that first arrives after the release adds its streams during playback, as a PMT version change does.

Measured through `aetherctl play --live` on a live-paced synthetic channel, median of 5: the stream analysis went from 58.7 s (32 MB, three requests, because the reader reconnects at the end of the 30 s fixture and the pass runs on to its 60 s cap) to 2.5 s (1.6 MB, one request), with both tracks. With audio that starts 5 s late it takes 4.9 s, and with a join 3 s into a 10 s GOP 7.6 s, the same as those channels without the silent program.

**A data track the PMT does not name (AE#1087).** The engine keeps such a track out of the stream analysis, so it no longer holds the video back. ATSC 3.0 channels from an HDHomeRun carry their STPP captions this way, as a private stream (stream_type 0x06) with no descriptor.

- The TS demuxer can only call such a track `bin_data`, and libavformat then tries to identify it from its content. Until that ends, every later packet of every stream waits in a queue behind the track's first packet, the video included.
- The content check ends after 2500 packets of that track, or once the queue holds the probe size (50 MiB). A caption track sends a packet every few seconds, so it is always the 50 MiB, read at the wire rate on a live source. The reported channel spent 13 to 17 s there before the host's watchdog gave up.
- Whether it happens depends on which comes first after the tune, a caption packet or the first picture. That is why the same channel sometimes opened at once.
- The engine sets such a track to `AVDISCARD_ALL` during the analysis. Live and recorded MPEG-TS keep that setting so a later packet cannot hold up software playback. Other containers restore the previous discard setting after the analysis.
- A track that a later PMT version adds mid-broadcast (captions that start after the tune) is set to `AVDISCARD_ALL` on the read that creates it, before its first packet arrives.
- This skips content identification for the discarded track. Tracks missing the descriptor FFmpeg needs stay `bin_data`. Tracks FFmpeg identifies from their descriptors, such as DTS, AC-3, teletext and DVB subtitles, keep their usual handling.

Measured with `aetherctl play --live` on a synthetic channel shaped like the report (HEVC Main 10 720p59.94, two AC-4 tracks, one caption track whose first packet comes before the first picture), paced at 7.3 Mbit/s. Before, the analysis had not finished after 40 s and 36 MB. After, it took 366 ms and 329 KB, and the session played.

### Discontinuities in a live MPEG-TS source

A live MPEG-TS source is one long connection, and what it carries can break off and start again inside it: the clock restarts or steps, an audio stream stops or disappears, packets are lost, or the connection is replaced by one that resumes in the past. It happens at a file boundary on a channel made of files, and in the middle of a program on an ordinary linear channel. What the engine does:

- **The clock restarts near zero.** The native path keeps one continuous timeline and reopens the source only when the source really repeats itself. See [the native path](architecture-native.md#a-live-mpeg-ts-clock-that-starts-again-from-zero). The software path folds the step ([the fold](architecture-software.md#timestamp-jumps-the-discontinuity-fold)).
- **The played audio stream is absent after the restart.** The next program can carry fewer audio streams than the one before, or its sound on another one. The native path moves its audio track to a stream of the same format that carries on. The software path switches to another track it keeps, in place, also to a stream that first appears behind the restart. Both go back to the chosen track once it delivers steadily again. Both ask the host for a fresh session (`liveSourceReset`) when the sound is on a stream they cannot take. See [the native path](architecture-native.md#a-played-audio-stream-that-is-absent-after-a-clock-step) and [the software path](architecture-software.md#a-played-audio-stream-that-is-absent-after-a-clock-step).
- **Sound and picture cross the step apart.** The old program's sound can end a second before its picture, and the new program's sound can begin seconds after its picture. Each stream keeps its place against the other: the native path moves the audio track by what the picture moved by, and the software fold puts a stream that reads next to the other one on that stream's offset.
- **libavformat takes its correction back.** libavformat reads the restart as a 33-bit wrap and adds 2^33 ticks. Minutes later, once the source's own time passes the session's wrap reference, it stops, and every timestamp steps back by exactly 2^33 ticks (95443.7 s) with nothing in the stream to cause it. Both paths treat that as one more step. On the software path each stored audio track finds the step by itself, so none of them lands a step away in the DVR ring.
- **The clock steps a few seconds ahead in the middle of a program.** No flag announces it and nothing is missing, or a burst of every stream was lost. Written out as it is, the step is a hole: picture and sound stand still for its length. The native path closes it when both streams make the step ([the native path](architecture-native.md#a-clock-that-steps-a-few-seconds-ahead)). The software path folds it ([the fold](architecture-software.md#timestamp-jumps-the-discontinuity-fold)).
- **The clock steps a few seconds back while the program carries on.** The native path rebases from 1.5 s. The software path folds the step by the same threshold, instead of dropping pictures until the timestamps have caught up. It does not for 30 s after a new connection, where a step back can be a repeat.
- **The sound behind a backward step equals the sound before it.** Silence and a steady tone repeat bit for bit, and a step by a whole number of audio frames puts them on the same timestamps. The replay guard no longer takes that for the source sending itself again when the pictures are new.
- **The connection resumes in the past.** The new connection sends packets again that were already played. Both paths remove exact repeats ([the native path](architecture-native.md#exact-overlap-after-a-live-source-reconnect)), on the native path also when the sound is bridged. That includes a connection that is replaced just after a clock restart and resumes in the program before it.
- **A live HLS channel airs one recording over and over.** Every round is an exact repeat with the same timestamps, behind an `EXT-X-DISCONTINUITY`. On the software path that announcement clears what the replay guard remembers, so the round plays. Each announcement holds for one step back. It expires after 60 s of source clock and 32 MiB of packets without one. The seam the reader marks itself after it lost its place in the playlist does not count, because media can really arrive twice there.

**Reproducing them.** [`Probes/LiveTSDiscontinuities`](../Probes/LiveTSDiscontinuities/README.md) holds a loopback channel server and a generator for small synthetic clips, with one `aetherctl` command per case and the log lines to look for.

### Live AC-3 that changes layout

Some channels carry AC-3 2.0 during ads and 5.1 during the programme on the same PID. The fMP4 `dac3` / `dec3` box (the audio track's configuration) is written once per init segment, from one parsed frame.

- On a live source the producer compares each stream-copied AC-3 / E-AC-3 frame with the layout of the current init: sample rate, bsid, `acmod`, LFE, and the E-AC-3 substreams.
- A new layout counts only after three frames in a row, and a frame flagged corrupt is skipped, so one damaged packet does not cost a discontinuity.
- On a change it cuts at the next keyframe, marks the segment with `#EXT-X-DISCONTINUITY` and gives it a versioned `#EXT-X-MAP` primed with a frame in the new layout, the same rotation as the SSAI program switch. The log line is `audio layout change`.
- Until that keyframe, the frames in the new layout stay in the segment on the old init.
- A bridged track is untouched: its encoder output keeps one layout.

### Live feeds that change video codec

Some IPTV channels switch to another feed behind the same connection, and the video codec changes on the same PID (HEVC 1080p50 to H.264 720p25, for example). The fMP4 sample entry (`hvc1` or `avc1`, with its parameter sets) is written once per init segment, so the new slices cannot be decoded against the old one. Before AE#1269 the audio played on and the picture froze on the last frame of the old feed.

- On a live MPEG-TS source the producer looks at each keyframe for the in-band parameter sets of the other codec: an H.264 SPS, PPS and IDR on an HEVC track, or an HEVC VPS, SPS, PPS and IRAP picture on an H.264 track.
- On a match it cuts there, marks the segment with `#EXT-X-DISCONTINUITY` and gives it a versioned `#EXT-X-MAP` built from those parameter sets, with the new codec's sample entry and picture size. It is the same rotation as the SSAI program switch. The log line is `same-PID codec change`.
- Only H.264 and HEVC switch into each other. Another codec (MPEG-2 among them) is never checked, because its start codes can read as an H.264 SPS, PPS and IDR.
- The switch is found through the keyframe flag the demuxer sets, which needs the channel's PMT to announce the new stream type, as it does when the source changes. A channel that changes codec without a new PMT is not covered.
- What the old codec carried (a Dolby Vision record and its `dvh1` tag, colour or extradata overrides) does not carry over to the new init, and does not come back when the feed returns to the codec it started in.
- A reconnect that lands on the other codec probes the source again. A changed codec there is a new track layout, so the engine hands the session to the app through [`liveSourceReset`](api.md#live-the-retune-request) instead of reopening it. A producer rebuilt on the same connection (after a muxer failure) joins on the new codec and gives its first segment a versioned init of its own, behind `#EXT-X-DISCONTINUITY`.
- The master playlist keeps the `CODECS` it was opened with. AVPlayer on macOS plays across the switch in both directions (measured with `aetherctl play --live` against a real-time origin). On tvOS this is not yet confirmed on a device.

## Known limitations

Things that work today but have a documented edge case, or are deferred behind an upstream dependency.

- **The channel bridge drops TrueHD Atmos objects and DTS:X heights.** TrueHD / MLP and DTS-HD sources route through the AudioBridge. FFmpeg's EAC3 encoder does not produce JOC, and FLAC has no object channels, so bed channels and surround layout survive but objects and heights do not. `LoadOptions.objectAudioRendering = .render(layout)` keeps them, in a build with the `TrueHDObjectAudio` / `DTSXObjectAudio` package traits (off by default, [Installation › Optional components](installation.md#optional-components)). They are built into a speaker bed from the stream's own lossless 7.1 and delivered as 24-bit PCM, or APAC over AirPlay, which tvOS sends to an Atmos receiver as Dolby MAT ([TrueHD Atmos with heights](#truehd-atmos-with-heights), [DTS:X with heights](#dtsx-with-heights)). EAC3+JOC stream copy from MKV / MP4 sources is intact either way.
- **`.surroundCompat` audio bridge caps 7.1 sources to 5.1.** FFmpeg's EAC3 encoder currently caps at 6 channels. Once [FFmpeg PR 21668](https://code.ffmpeg.org/FFmpeg/FFmpeg/pulls/21668) lands, the cap and the dynamic bitrate auto-scale to 1024 kbps engage without a code change here. Use `.lossless` (FLAC) today if 7.1 matters.
- **Now Playing and the audio session.** On the HLS-loopback path of tvOS 26, manual `MPNowPlayingInfoCenter` writes race the player; a host with a custom transport lets the engine own the card instead (`ownsVideoNowPlayingSession`). The engine activates the audio session per playback, not at launch, so tvOS can negotiate the HDMI channel count (AetherEngine#24). Both are host contracts: [api › Now Playing and the audio session](api.md#now-playing-and-the-audio-session).
- **AV1 on Apple TV is software-decoded.** Apple TVs up to the 3rd generation have no hardware AV1. The 4th generation has it, but tvOS does not use it, because the native route shows a black picture there ([AV1](#av1), AE#1144). The `SoftwarePlaybackHost` + dav1d path handles it, but CPU use is clearly higher than with hardware HEVC. For 10-bit AV1, film grain and the P010 conversion run on the GPU, so what stays on the CPU is dav1d's decode. A Profile 10.1 source keeps its Dolby Vision there ([Dolby Vision signaling](#dolby-vision-signaling)). Where an iPhone, iPad, Mac or Vision Pro chip decodes AV1 (A17 Pro, M3 and later), Main profile AV1 takes the native route; High and Professional stay on software.
- **Dolby Vision Profile 5 needs HEVC hardware decode on the software path.** Profile 5 has no base layer, and libavcodec drops the metadata that turns its IPT colours into a picture, which would come out green and purple. The load fails with `AetherEngineError.dolbyVisionUnplayableOnSoftwarePath` and the error kind `.dolbyVisionRequiresHardware` (#176) on a simulator, for a transport stream, for parameter sets that are only in-band, for a stream that names a YCbCr matrix without being an HDR10 or HLG base, and for one whose VUI does not declare full range. With bitstream audio on, such a title stays on the native route and its audio is decoded. Profile 20 (3D) is refused there too.
- **Software decode stops at 8192x8192 pixels.** The software host and frame extraction refuse a picture larger than that, which still covers 8K UHD (7680x4320) and DCI 8K (8192x4320). The cap keeps a hostile stream from making the decoder allocate gigabytes.
- **Dolby Vision Profile 5 / AV1 Profile 10.0 thumbnails need the `DolbyVisionStillReshaping` trait.** It is on by default, but a host that lists traits has to name it. Without it such a source yields no still ([Frame extraction](#frame-extraction)). A frame that carries no DV metadata falls back to the standard path.

## Moved sections

Older links to these sections still land here.

### MP4 without composition offsets

Moved to [MP4 without composition offsets](architecture-native.md#mp4-without-composition-offsets).

### H.264 with a changing decode cadence

Moved to [H.264 with a changing decode cadence](architecture-native.md#h264-with-a-changing-decode-cadence).

### Writers that push timestamps to keep them monotonic

Moved to [Writers that push timestamps to keep them monotonic](architecture-native.md#writers-that-push-timestamps-to-keep-them-monotonic).

### Matroska with presentation slots in coding order

Moved to [Matroska with presentation slots in coding order](architecture-native.md#matroska-with-presentation-slots-in-coding-order).

### MP4 with composition offsets missing only in later regions

Moved to [MP4 with composition offsets missing only in later regions](architecture-native.md#mp4-with-composition-offsets-missing-only-in-later-regions).

### A video sample whose NAL chain overruns it

Moved to [A video sample whose NAL chain overruns it](architecture-native.md#a-video-sample-whose-nal-chain-overruns-it).

### 24p film with 2:3 pulldown timestamps

Moved to [24p film with 2:3 pulldown timestamps](#files-with-broken-timestamps-or-bitstreams).

### A Profile 5 the container never recorded (`AE#recordless`)

Moved to [A Profile 5 the container never recorded (AE#recordless)](#a-profile-5-the-container-never-recorded-ae567).

### Forward prefetcher (#151)

Moved to [Forward prefetcher (#151)](architecture-native.md#forward-prefetcher-151).

### Sharing the link with video (#240)

Moved to [Sharing the link with video (#240)](architecture-native.md#sharing-the-link-with-video-240).

### Ending a PGS cue

Moved to [Ending a PGS cue](architecture-native.md#ending-a-pgs-cue).

### Holes in the packet store (#362, #941, #1021)

Moved to [Holes in the packet store (#362, #941, #1021)](architecture-native.md#holes-in-the-packet-store-362-941-1021).

### The landing after a seek (#416)

Moved to [The landing after a seek (#416)](architecture-native.md#the-landing-after-a-seek-416).

### Rich ASS styling

Moved to [Rich ASS styling](#authored-ass-styling).

### Device-verification checklist

Moved to [Device-verification checklist](../CONTRIBUTING.md#device-check-for-native-subtitle-renditions).

### `cancel()` unblocks, it does not invalidate

Moved to [cancel() unblocks, it does not invalidate](api.md#cancel-unblocks-it-does-not-invalidate).

### In-place rebuilds reuse the reader

Moved to [In-place rebuilds reuse the reader](api.md#in-place-rebuilds-reuse-the-reader).

### Where the reopen starts

Moved to [Where the reopen starts](api.md#where-the-reopen-starts).

### The axis a reader reports on is the axis it is asked on

Moved to [The axis a reader reports on is the axis it is asked on](api.md#the-axis-a-reader-reports-on-is-the-axis-it-is-asked-on).

### Host position arithmetic keyed to vending a stream

Moved to [Host position arithmetic keyed to vending a stream](api.md#host-position-arithmetic-keyed-to-vending-a-stream).
