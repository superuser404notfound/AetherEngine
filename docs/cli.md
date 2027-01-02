# aetherctl

`aetherctl` is a macOS command-line tool that ships with the library. It runs the real engine headless, so you can reproduce a playback problem on a Mac instead of going through TestFlight and an Apple TV. This page lists every subcommand, its flags and defaults, and what its output means. The dated measurements behind some of the rules here are in [measurements.md](measurements.md#aetherctl-and-harness-measurements).

**Contents**

- [Building with optional components](#building-with-optional-components)
- [Which command for which task](#which-command-for-which-task)
- [Subcommands at a glance](#subcommands-at-a-glance)
- [Shared flags](#shared-flags)
- Inspect a source: [probe](#probe), [pktdump](#pktdump), [disc-inspect](#disc-inspect)
- Serve over loopback HLS: [serve](#serve), [validate](#validate), [segverify](#segverify)
- Play and measure: [play](#play), [swdecode](#swdecode), [seektest](#seektest), [extract](#extract), [scrubpreview](#scrubpreview), [dualsubs](#dualsubs), [audio](#audio), [audiotap](#audiotap), [gapless](#gapless), [bgaudio](#bgaudio)
- Custom byte sources: [customio](#customio), [smbtest](#smbtest)
- Live: [live](#live), [dvr](#dvr), [hlsfixture](#hlsfixture), [hlslive](#hlslive)
- Dolby Vision: [dovitest](#dovitest), [feltest](#feltest), [dvsurvey](#dvsurvey), [eltype](#eltype), [elsurvey](#elsurvey), [elframe](#elframe), [felcurves](#felcurves), [felcheck](#felcheck), [dmpass](#dmpass)
- Performance: [bench](#bench)
- [Fixtures](#fixtures)

## Building with optional components

`aetherctl` builds with the package's traits. A plain `swift run aetherctl` has the default one, `DolbyVisionStillReshaping`. The other optional components ([Installation › Optional components](installation.md#optional-components)) are in it only when you build it with them, and a `--traits` list replaces the default:

```bash
swift run --traits TrueHDObjectAudio,DTSXObjectAudio,DualLayerDolbyVision,DolbyVisionStillReshaping aetherctl …
swift run --enable-all-traits aetherctl …     # every trait, DolbyVisionFelCurves included
swift run --disable-default-traits aetherctl …  # none, for the default scrubpreview mode
```

| Trait | Needed for |
|---|---|
| `TrueHDObjectAudio`, `DTSXObjectAudio` | `--atmos-bed` |
| `DualLayerDolbyVision` | `play --fel`, `--cycle-el`, `--dv-pin`, `feltest`, `elsurvey`, `elframe`, `dmpass` |
| `DolbyVisionStillReshaping` | Profile 5 / 10.0 stills in `extract` and `play --host-calls` (without it those stills print as nil). On by default. The default `scrubpreview` mode fails with it, so build that one with `--disable-default-traits`. |
| `DolbyVisionFelCurves` | `felcurves`; `felcheck` with `DualLayerDolbyVision` as well |

Some drills (`bgaudio`, `play --host-calls stallclock`, `play --dv-pin`) use DEBUG-only engine hooks. Build a debug binary for them with `swift build --product aetherctl`.

Most subcommands take a media source URL (`file://` or `http(s)://`). A local `.mpd` path plays as a DASH manifest the host built ([formats.md, MPEG-DASH](formats.md#mpeg-dash-on-demand)). `live`, `dvr`, `hlsfixture` and `hlslive` run against built-in synthetic fixtures.

**Exit codes.** Every subcommand section has an **Exit codes** table. One rule holds for all of them and is not repeated: every subcommand exits 64 on a bad flag value or a missing required argument, and every subcommand except `hlsfixture` also on an unknown flag.

## Which command for which task

| Task | Command | What it gives you |
|---|---|---|
| See what a file contains | [`probe`](#probe) | Container, tracks, HDR and Dolby Vision fields. Add `--detect-*` for HDR10+, HDR Vivid, the DV enhancement layer and TrueHD Atmos. |
| Check a file plays as it would in an app | [`play <url>`](#play) | A real session with 1 Hz telemetry and a verdict. |
| Reproduce a seek bug | [`seektest`](#seektest), or [`play --seek-every N --seek-pattern ...`](#seek-bursts---seek-every) | A serial seek burst with a seek ledger, or seeks on top of a playing session. |
| Look at what the engine serves over HLS | [`serve`](#serve), [`validate`](#validate), [`segverify`](#segverify) | The loopback playlists and segments, Apple's validator report, and per-segment independence. |
| Look at raw demuxer timing | [`pktdump`](#pktdump) | dts / pts / keyframe per packet, per open profile. |
| Debug subtitles | [`play --subs <lang>`](#flags), [`dualsubs`](#dualsubs), [`play --host-calls nativesubs,...`](#native-subtitle-rendition-drills) | The cue log, two tracks at once, and the native rendition path. |
| Debug audio | [`play --audio-stats`](#audio-stats---audio-stats), [`audiotap`](#audiotap), [`audio`](#audio), [`gapless`](#gapless) | PCM continuity and lead, the decoded tap as a WAV, the audio-only pipeline, and the join into a preloaded track. |
| Debug a live channel | [`play --live <url>`](#live-loads) against your origin, [`live`](#live) on the built-in fixture, [`hlsfixture`](#hlsfixture) to build an origin | A live session, a scripted live run with failure knobs, or a local HLS origin with fault knobs. |
| Test DVR rewind | [`dvr`](#dvr) | The rewind matrix on the native and software paths. |
| Test a custom `IOReader` or SMB | [`customio`](#customio), [`smbtest`](#smbtest) | A file played through a custom reader, or read off an SMB share. |
| Test the software decoder alone | [`swdecode`](#swdecode) | Decoder open, frame count and first-frame format, no render layer. |
| Inspect a disc image | [`disc-inspect`](#disc-inspect), then `probe` | Recognition stages, titles and chapters. |
| Pull stills or scrub previews | [`extract`](#extract), [`scrubpreview`](#scrubpreview) | `FrameExtractor` stills, and compositor or keyframe scrub previews. |
| Check a change did not make frames slower | [`bench`](#bench) | Per-frame time of the software path's frame work, and a verdict against a saved baseline. |
| Dolby Vision Profile 7 / FEL | [`eltype`](#eltype), [`dvsurvey`](#dvsurvey), [`feltest`](#feltest), [`dmpass`](#dmpass), [`play --fel`](#dolby-vision---fel---assert-dv) | FEL or MEL, metadata survey, the composer audit, metadata pass-through, and the live route. |

## Subcommands at a glance

Thirty-two subcommands plus the bare-URL `serve` alias.

| Subcommand | Purpose |
|---|---|
| [`probe <url>`](#probe) | Print container, tracks and duration, then exit. |
| [`pktdump <url>`](#pktdump) | Print raw demuxer packet timing (dts / pts / keyframe) per open profile. |
| [`disc-inspect <path>`](#disc-inspect) | Walk a local DVD / Blu-ray ISO: titles, chapters, recognition stages. |
| [`serve <url>`](#serve) | Start the engine's loopback HLS server and keep it running. |
| [`validate <url>`](#validate) | Serve, run Apple's `mediastreamvalidator`, exit. |
| [`segverify <url>`](#segverify) | Decode each served segment on its own and report which ones depend on a predecessor. |
| [`play <url>`](#play) | Run a full load and play session like a host app: 1 Hz telemetry, cue log, replayed host calls. |
| [`swdecode <url>`](#swdecode) | Open the software video decoder, decode N packets, report. |
| [`seektest <url>`](#seektest) | Fire a burst of rapid seeks and report wedges and clock bounces. |
| [`extract <url>`](#extract) | Pull still images with `FrameExtractor`, optionally in a leak loop. |
| [`scrubpreview <url>`](#scrubpreview) | Ask for scrub previews, resident and from the source. |
| [`dualsubs <file>`](#dualsubs) | Render two subtitle tracks at once and print both cue lists. |
| [`audio <url>`](#audio) | Play through the audio-only pipeline. |
| [`audiotap <url>`](#audiotap) | Decode the PCM audio tap headless and write a mono 48 kHz WAV. |
| [`gapless <url1> <url2>`](#gapless) | Play into a preloaded audio-only track and measure the join from the rendered output. |
| [`bgaudio <url>`](#bgaudio) | Check the software path's background-audio mode (the iOS keepalive). |
| [`customio <path>`](#customio) | Play a file through a custom `IOReader`, including a live-spool shape. |
| [`smbtest <smb-url>`](#smbtest) | Read a file off an SMB share (SMB 2.0.2 / 2.1) through the `AetherEngineSMB` reader. |
| [`live`](#live) | Run a live MPEG-TS session against the built-in fixture. |
| [`dvr`](#dvr) | Run the DVR rewind matrix on the native and software paths. |
| [`hlsfixture <ts>`](#hlsfixture) | Serve a local live HLS origin with fault knobs. |
| [`hlslive`](#hlslive) | Replay a synthetic server-side ad insertion feed (ad pods inside the stream) through the live path. |
| [`dovitest <url>`](#dovitest) | Convert a DV Profile 7 stream to 8.1 and write it for `dovi_tool`. |
| [`feltest <url>`](#feltest) | Run and audit the Profile 7 FEL dual-layer composer. |
| [`dvsurvey <url>`](#dvsurvey) | Survey per-frame Dolby Vision metadata and pick a `--dv-pin` frame. |
| [`eltype`](#eltype) | Tell FEL from MEL for a list of Profile 7 sources on stdin. |
| [`elsurvey`](#elsurvey) | Measure what each title's enhancement layer does to the picture. |
| [`elframe <url>`](#elframe) | Write one FEL keyframe composed with and without its residual. |
| [`felcurves <url> <out.rpu>`](#felcurves) | Fold a FEL source into per-scene Profile 8.1 curves. |
| [`felcheck <url>`](#felcheck) | Measure the curve fold frame by frame against the composed FEL picture. |
| [`dmpass <url>`](#dmpass) | Check that the FEL route keeps the display-management metadata. |
| [`bench`](#bench) | Time the software path's per-frame work and compare it with a baseline. |
| `<url>` | Alias for `serve`. The alias takes no flags. |

```bash
swift run aetherctl probe <url>
swift run aetherctl play <url>
swift run aetherctl <url>                # same as serve
```

## Shared flags

These flags mean the same on every subcommand that takes them. The per-command tables link here instead of explaining them again.

| Flag | Works on | Meaning | Default |
|---|---|---|---|
| `--throttle-kbps N` | `play`, `seektest`, `scrubpreview`, and every subcommand of the shared parser: `probe`, `serve`, `validate`, `swdecode`, `extract`, `audio`, `customio` (not on `customio`'s own reader) | TEST-ONLY slow-CDN simulation, see [Throttle and start position](#throttle-and-start-position). | no cap |
| `--start-position S` | `serve`, `play`, `live` (plain run only); accepted and ignored by the rest of the shared parser | Resume anchor in seconds, see [Throttle and start position](#throttle-and-start-position). | none |
| `--audio-delay <ms>` | `serve`, `play` | `LoadOptions.audioDelaySeconds` at load, see [Audio delay](#audio-delay---audio-delay). | 0 |
| `--atmos-bed <layout>` | `serve`, `play` | Renders TrueHD Atmos or DTS:X into a speaker bed, see [Object audio](#object-audio---atmos-bed). | off |
| `--bed-format apac\|lpcm\|auto` | `serve`, `play` | How that bed is delivered. | `apac` |
| `--no-dv` | `serve`, `validate`, `segverify` | Forces the SDR / HDR10 route, see [Dolby Vision routes](#dolby-vision-routes). | off |
| `--force-dv` | `serve`, `validate`, `segverify` | `LoadOptions.forceDolbyVisionOnNonDVDisplay`: serves Profile 8.1 as Profile 5 (AE#455). Only with `--no-dv`. | off |
| `--dv-base-layer` | `serve`, `validate`, `segverify`, `play` | `LoadOptions.dolbyVisionHandling = .baseLayerOnly`. | off |
| `--hdr10plus-dv` | `serve`, `validate`, `segverify`, `play` | `LoadOptions.convertsHDR10PlusToDolbyVision`: serves an HDR10+ source as Dolby Vision Profile 8.1, see [formats](formats.md#hdr10-to-dolby-vision). `play` also needs a display with Dolby Vision or `--assert-dv`. The other three convert without looking for HDR10+ first. | off |
| `--untagged-color hdr10\|hlg` | `probe`, `serve` | `LoadOptions.untaggedVideoColor` (AE#1103): a 10-bit stream with no colour description is shown as HDR10 or HLG. A stream that declares anything keeps it. | off |
| `--audio-index <n>` | `serve`, `customio` | Names the source audio stream at load. | engine choice |
| `--standard-join` | `play`, `live` | `LoadOptions.liveJoinProfile = .standard`, see [Live join and cushion](#live-join-and-cushion). | `.fastZap` |
| `--fast-zap` | `play`, `live` | Accepted and ignored, kept for older scripts. | |
| `--live-cushion SECONDS` | `play`, `live` (plain run only) | `LoadOptions.liveEdgeCushionSeconds`, see [Live join and cushion](#live-join-and-cushion). | engine default |
| `--sw` | `play`, `live` | Forces the software decode path, see [Software path](#software-path---sw). | off |
| `--dvr-window N` | `play`, `live`, `dvr`, `customio --live` | DVR window (timeshift) in seconds, `LoadOptions.dvrWindowSeconds`. | per command, see its table |
| `--max-concurrent-requests N` | `play`, `scrubpreview --stills` | `LoadOptions.maxConcurrentSourceRequests` (#377). | engine default |
| `--malloc-census` | `play`, `customio --live` | Large-allocation census for the run, see [Memory census](#memory-census---malloc-census). | off |
| `--seconds N` | `play` (30), `live` (20), `audio` (10), `dvr` (120), `hlslive` (40), `customio --live` (720) | Run length in seconds. | in brackets |
| `--parallel N` | `eltype`, `elsurvey` | Most sources open at once, also capped by the core count. | 8 |

The bare `serve` alias, `aetherctl <url>`, takes none of them.

### Dolby Vision routes

**`--no-dv`** forces the SDR / HDR10 route. Serve the same file with and without it and compare the two playlists.

**`--force-dv`** serves a Profile 8.1 source as Profile 5 (AE#455). The master then reads `CODECS="dvh1.05.LL"`, and `init.mp4` carries a `dvh1` sample entry with a `dvcC` claiming profile 5. It only has an effect together with `--no-dv`. To see the sample entry and the record move, serve the same file twice and diff `mp4dump --verbosity 1 init.mp4`.

**`--dv-base-layer`** serves a Dolby Vision source that has a presentable base layer as that base layer alone. The master then reads a plain `hvc1` / `av01` `CODECS` with no `SUPPLEMENTAL-CODECS`, and `init.mp4` carries no `dvcC`. It is independent of `--no-dv`, and it wins over `--force-dv`.

It is the harness for a Profile 5 record that the bitstream contradicts (a relabelled Profile 7 remux):

- `probe` shows the record and the VUI (the colour tags inside the video bitstream) side by side.
- `serve` logs `DV Profile 5 record over a BT.2020 YCbCr VUI` on the default route, and `presenting the ... base layer only` with the flag.
- `play --reload-applying dolby-vision=baseLayerOnly` applies it to a playing session through #460.

**The AE#532 record audit.** `serve`, `validate` and `segverify` run this audit before they build the engine, the same way a session runs it off its own probe.

- A Profile 5 record over a BT.2020 YCbCr PQ or HLG VUI has its first RPU (the per-frame Dolby Vision metadata) read. The route then follows the RPU, not the record (`AE#532: DV Profile 5 record contradicted by its own RPU`).
- Every other source is opened, found uncontradicted and left alone.

To see it on one file, serve it twice and diff. The default route reads `CODECS="hvc1.2.4.LXX"` with a DV `SUPPLEMENTAL-CODECS` (a build before AE#532 read `dvh1.05.LL`). `--dv-base-layer` still overrides both.

### Throttle and start position

**`--throttle-kbps N`** is a TEST-ONLY slow-CDN simulation. It caps source-IO delivery to N kbit/s for the whole process.

- It acts only on sources the engine reads itself (`AVIOReader`), not on `customio`'s custom reader.
- Set it below the stream bitrate to starve the producer below real time. That provokes AVPlayer rebuffers, for example the #92 open-GOP repro (a GOP is the run of frames from one keyframe to the next).
- On `scrubpreview` it keeps the producer close to the playhead, so one run covers resident and non-resident positions.

The [Works on](#shared-flags) column lists where it is accepted.

**`--start-position S`** starts the session at S seconds. This is the resume anchor a host passes to `load(url:startPosition:)`. On `play` the landing is also judged, see [Resume landing](#resume-landing-ae724). On `live` it acts only on the plain run, see [live](#live). `probe`, `validate`, `swdecode`, `extract`, `audio` and `customio` accept the flag silently and ignore it.

**The shared parser.** `probe`, `serve`, `validate`, `swdecode`, `extract`, `audio` and `customio` parse one common flag set. A subcommand silently ignores a flag of that set it does not use (`validate --start-position`, `probe --frames`). A flag outside the set still exits 64.

### Object audio (`--atmos-bed`)

`--atmos-bed <layout>` sets `LoadOptions.objectAudioRendering = .apac(layout)`. A TrueHD Atmos or DTS:X track is rendered into that bed and served as APAC. Layouts: `5.1.2`, `5.1.4`, `7.1.2`, `7.1.4` or `9.1.6` (#731, #744). DTS:X with a layout below 7.1.4 is rendered as 7.1.4. It renders only in a build with the `TrueHDObjectAudio` / `DTSXObjectAudio` traits.

`play --no-dtsx-objects` sets `LoadOptions.rendersDTSXObjectAudio = false`: TrueHD Atmos still renders into the `--atmos-bed` layout, and DTS keeps the channel bridge (#1060). The log then says `DTS:X rendering is off for this load`.

- The master reads `CODECS="…,apac.31.03"` (up to 12 channels) or `apac.31.04` (16).
- The log carries `TrueHD Atmos: objects rendered into …` (or `DTS:X: bed and heights routed one to one into …`) and the `[SpatialAudioBridge] bed levels` lines.
- A DTS-HD MA track whose frames do not decode as DTS:X logs `DTS-HD MA track is not DTS:X this engine renders (…); keeping the channel bridge` instead.
- On `play` the 1 Hz line adds `obj=<active>/<declared> up=<overhead> bed=<layout>`, and `hch=<n>` for height channels.

On an M1 a debug build plays the bed in real time too. Before AE#1106 the regression ran at about a fifth of real time there, and `play` ended in `VERDICT: clock did not advance`. Judge CPU from a release build (`swift build -c release`), because in a debug build the rest of the pipeline still costs more. A debug build on an Apple TV has not been measured since the change.

With `--bed-format lpcm` it sets `.lpcm(layout)` instead, which serves the bed as 24-bit PCM (`CODECS="…,ipcm"`, log `delivered as ipcm (lossless 24-bit PCM)`). With `--bed-format auto` it sets `.render(layout)`, the form a host should use: PCM, or APAC when the route plays over AirPlay.

`--audio-index <n>` serves source stream `n`, the way a host's audio picker would. Example with Dolby's Unfold demo, whose TrueHD Atmos track is stream 1:

```bash
aetherctl serve --no-dv --atmos-bed 7.1.4 --audio-index 1 unfold.m2ts
```

### Audio delay (`--audio-delay`)

`--audio-delay <ms>` sets the AE#464 audio offset at load (`LoadOptions.audioDelaySeconds`). On `play` it is a load option of the session; changing it mid-session is [`--switch-audio-delay`](#audio-delay---audio-delay---switch-audio-delay). On `serve` it parks the server with the offset already in its muxer, so you can measure the offset actually DELIVERED:

1. Fetch the media playlist and walk its segments.
2. Read the first audio and video packet timestamps out of `init.mp4` plus a segment with `ffprobe -show_entries packet=stream_index,pts_time`.

On a 30 fps H.264 + AAC fixture the source's own alignment is +21.8 ms. `--audio-delay 200` reads +221.8 ms and `--audio-delay -150` reads -128.2 ms, exactly the offset asked for. The video timestamp is unchanged in every arm.

### Live join and cushion

**`--standard-join`** loads with `LoadOptions.liveJoinProfile = .standard`. Without it the load takes the engine default, `.fastZap`. `--fast-zap` is still accepted (and does nothing) so older scripts keep running. To judge a join, read the first-serve line (AE#374), not a first-frame stopwatch.

The default `.fastZap` first serve goes out once the window holds the full holdback (how far behind the live edge the first manifest starts) or two finalized segments, whichever comes first.

**A source that opens with a backlog** (`live --preroll`, or a real IPTV channel through `play --live`). An initial `.fastZap` join with no start position and no `--live-cushion` first waits for the backlog to land ([api.md › A raw stream that opens with a backlog](api.md#a-raw-stream-that-opens-with-a-backlog)). Read:

- the first-serve line (AE#374), which says how long it held (`held 0.295s for the connect backlog to land (read 0.9x)`), or that it did not wait, or stopped waiting, for a backlog landing too slowly to move the start, or that the source stopped during the hold,
- the `live join: first playlist` line, which says whether AVPlayer places the item or the engine seeks to the playlist's head, decided from the first playlist the server delivered to the item. A host seek made before that playlist retires the mount seek instead: the host logs `mount seek retired`, and this line is not written.

**`--startup-grace SECONDS`** sets `LoadOptions.liveStartupGraceSeconds`, an extra wait for a deeper first window. It ends early once the source reads at 1x and the open segment cannot reach its next keyframe inside it (AE#936). **`--single-segment-min SECONDS`** sets `LoadOptions.liveStartupSingleSegmentMinimumSeconds`.

**Reading a start.** `live` prints every startup checkpoint and every `playbackPhase` change to the millisecond from load start (`STARTUP +0.193s routed`, `PHASE +0.221s playing`). The 1 Hz `JOIN` line is quantized to a second; use these to compare against a stopwatch.

To try fastZap against an origin of your own (the shape a downstream player ships), put [`hlsfixture`](#hlsfixture) in front. The served `#EXT-X-TARGETDURATION` is then floored by the upstream's observed arrival cadence (`LiveCadencePolicy`). `live`'s raw-TS fixture has no playlist, so it cannot show this. The numbers are in [Measurements › fastZap against an own origin](measurements.md#play-fastzap-against-an-own-origin-ae374).

**`--live-cushion SECONDS`** sets `LoadOptions.liveEdgeCushionSeconds`, how far behind the live edge the session plays. Read:

- the first-serve line (AE#374), which names the holdback the first manifest waited for,
- the `AE#851 first live window ready after` line that follows it (the wait ends before the item is attached, so `repeat live manifest request held 0.000s` is the healthy reading),
- on the software path, the `live join placed` line.

### Software path (`--sw`)

**`play --sw`** sets `LoadOptions.preferredDecodePath = .software` (#461), the per-session lever a shipping host uses. It forces the software path for a source that would route native, so a native-only fixture can exercise the software pipeline.

**`live --sw`** (and `dvr`'s software leg) use the process-global `setForceSoftwarePathForTesting` hook instead. Those harnesses run several sessions and want every one on the software host.

### Same name, different meaning

These flags share a name across subcommands but not a meaning. Each subcommand's table is the reference.

| Flag | Meanings |
|---|---|
| `--at` | `pktdump`, `extract`, `elframe`: one position in seconds. `scrubpreview`: a comma list of positions. |
| `--frames N` | `swdecode`, `feltest`, `dvsurvey`, `dmpass`: how many packets or frames to process (defaults differ). |
| `--out` | `audiotap`, `dovitest`, `dmpass`: an output file. `elframe`: an output directory. |
| `--dump` | `segverify`: a directory to write segments to. `disc-inspect`: a switch for the verbose UDF dump. |
| `--window` | `play`: the same as `--surface`. `hlsfixture`: segments in the sliding window. |
| `--discontinuity-at N` | `live`: a PTS / PCR jump after N seconds. `hlsfixture`: `#EXT-X-DISCONTINUITY` before segment N. |
| `--segment-seconds N` | `hlsfixture` (default 4), `hlslive` (default 5): segment length. |
| `--switch-audio` | `play`: takes `<index>[@ms]`. `customio`: a switch that moves to the first other audio track. |
| `--live` | `play`: loads on the live path. `customio`: the live-spool reader. |
| `--count N` | `segverify`: segments to test (12). `pktdump`: packets to dump (200). |

## probe

Opens the demuxer, prints what it finds, then exits. No HLS server is started. It prints:

- the container format and the duration,
- the video track: codec, resolution, frame rate, pixel format, bit depth and profile (`pixels:`), primaries, transfer, matrix and range (`colour:`), and for Dolby Vision the profile and `blCompatID` (#1032),
- for a disc image, the titles with chapter count, `playlist=` and `titleSet=` (#1032, #1034), the title the probe opened marked `(probed)`, and under each Blu-ray title its play items (`clip`, `in=`, `out=`, `stc=`, `cc=`) and STN streams (`stream`, `pid=`, `coding=`, `codec=`, `lang=`), then the probed title's chapters (AE#1172), and for a Blu-ray the `playlist scan:` line (complete, or where it stopped) with the playlists that are not titles, grouped by reason (AE#1255),
- the audio track list: codec, channels, language, Atmos flag, `(default)`, `(audio description)`, `(commentary)`, then sample rate, bit depth, sample format, channel layout, profile and the track title,
- the subtitle track list with language, `(default)` and title,
- the parsed container metadata (`MediaMetadata`): title, artist, album, and the size of embedded cover art (`artwork: N bytes`).

**Usage:** `aetherctl probe [--title N | --playlist NAME] [--untagged-color hdr10|hlg] [--detect-hdr10plus] [--detect-hdr-vivid] [--detect-dv-el] [--detect-atmos] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--title N` | Probes disc title N (`discTitleID`, AE#1172): the tracks, duration and chapters printed are that title's. | main title |
| `--playlist NAME` | Probes the Blu-ray title that plays `NAME` (`00800.mpls`, `discPlaylist`, AE#1171). Wins over `--title`; a name the disc lacks probes the main title and says so in a `[disc]` line. | main title |
| `--detect-hdr10plus` | Adds the HDR10+ detail pass of `AetherEngine.probe(url:detecting:)`. | off |
| `--detect-atmos` | Adds the Atmos detail pass: E-AC-3 JOC, and for TrueHD the major sync, printed as `truehd-atmos=atmos|noAtmos|unsettled` (#1035). | off |
| `--detect-hdr-vivid` | Adds the HDR Vivid (CUVA) check to the same packet pass. Prints `HDR Vivid: CUVA metadata seen`. | off |
| `--untagged-color hdr10\|hlg` | Probes with `LoadOptions.untaggedVideoColor` (AE#1103). The `colour:` line and `format:` then read what the session would play, and a `[Demuxer] AE#1103` line says whether it applied and why not. | off |
| `--detect-dv-el` | Adds the Dolby Vision enhancement-layer check to the same packet pass (#1030). Prints `DV EL: FEL` or `DV EL: MEL`; `not Profile 7` when the container declares no Profile 7, `no RPU seen` when none turned up in the budget. | off |

```bash
swift run aetherctl probe --detect-hdr10plus /path/to/hdr10plus.mkv
```

Notes:

- The detail flags can be combined. They share one open and one connection.
- HDR10+ is the one to watch. The bare `probe` reads only what the container declares, and ST 2094-40 is declared nowhere. So a source that carries it prints `format: hdr10` without the flag, and `format: hdr10Plus` plus `HDR10+: ST 2094-40 metadata seen` with it.
- `not seen` means "not inside the scan budget", not "proven absent".
- With `--detect-hdr-vivid`, `format:` stays `hlg` / `hdr10`, because Vivid rides on that base (#699).

**Fixtures.** `Scripts/make-hdr10plus-fixture.py <dir>` builds a ~1 KB HEVC/PQ fixture that carries a real ST 2094-40 T.35 SEI, and prints it as base64. The two fixtures embedded in `HDR10PlusProbeIntegrationTests` were made this way.

The script checks itself: it only writes the file when `ffprobe -show_frames` reports `HDR Dynamic Metadata SMPTE2094-40` on it. So the payload is one FFmpeg's own parser accepts, not a byte pattern that merely looks like one.

With `--vivid` it builds an HEVC/HLG fixture carrying a CUVA HDR Vivid SEI instead, checked the same way against ffprobe's `CUVA` side data (the fixture in `HDRVividProbeTests`).

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Probed. |
| 1 | The probe failed. |

## pktdump

Opens the demuxer under a chosen open profile, optionally seeks, and dumps raw video packet timing exactly as the demuxer delivers it. That is before any producer-side dts repair and before muxing. It prints:

- per-packet samples of dts / pts / duration / keyframe flag,
- counts of NOPTS and non-monotonic dts,
- dts-delta and duration histograms,
- the stream fields that `find_stream_info` fills (`avg_frame_rate`, `codecpar.video_delay`).

**Usage:** `aetherctl pktdump [--at S] [--count N] [--profile playback|restartReopen|stillExtraction] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--at S` | Seek to S seconds first. | 0 |
| `--count N` | Packets to dump. | 200 |
| `--profile P` | Open profile: `playback`, `restartReopen` or `stillExtraction`. `stillExtraction` is the one `FrameExtractor` uses (a short-range AVIO with its own thread count). | `playback` |

```bash
swift run aetherctl pktdump --at 660 --count 300 --profile playback        <url>
swift run aetherctl pktdump --at 660 --count 300 --profile restartReopen   <url>
swift run aetherctl pktdump --at 660 --count 300 --profile stillExtraction <url>
```

**Reading it.** Compare profiles. If one profile shows `video_delay=0` plus NOPTS or non-monotonic dts while another is clean, that profile's open path cannot rebuild decode-order dts for B-frame content. That was the root cause of the #93 post-recovery judder. Use `stillExtraction` to compare what a still-extraction open resolves against what playback resolves.

Backed by the public `PacketTimingProbe.run(url:seekSeconds:packetCount:profileName:)`.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Dumped. |
| 1 | The probe failed. |

## disc-inspect

Walks a local DVD-Video or Blu-ray ISO at the filesystem layer (no FFmpeg) and reports what `DiscReader.wrap` makes of it. A disc that fails to play becomes debuggable instead of surfacing a bare `INVALIDDATA`.

It prints:

- the recognition verdict and the stages it went through (ISO9660 / UDF signatures, BDMV / VIDEO_TS contents, resolved extents),
- the full selectable-title list with each title's duration and chapter offsets (the same titles and chapters the engine exposes through `discTitles` / `discChapters`),
- on a Blu-ray whose main title plays only part of a clip, how many play items are cut to their `in_time`..`out_time` and how many bytes the title then plays (AE#1169),
- the track languages the disc's navigation data declares per title, keyed by stream id (MPEG-TS PID on Blu-ray, MPEG-PS stream / substream id on DVD). A title with no `languages:` line declares none, which is why its tracks stay undetermined.

**Usage:** `aetherctl disc-inspect [--dump] <disc.iso>`

| Flag | Meaning | Default |
|---|---|---|
| `--dump` | Adds the verbose UDF volume structure under the `.demux` log. | off |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | The image is recognized as playable. |
| 1 | It is not. |

## serve

Starts the engine and parks the loopback HLS server until Ctrl-C. This is the tool's original behavior, and the bare `aetherctl <url>` alias runs it.

**Usage:** `aetherctl serve [flags] <url>` (or just `aetherctl <url>`)

The CLI prints the loopback URL under `=== PLAYBACK URL ===`.

- The server listens on all interfaces, so an AirPlay receiver can reach it.
- It answers only paths that start with a per-session token; anything else is a 404. So the printed URL carries the token: `http://127.0.0.1:<port>/<token>/...`.

Copy the `<port>/<token>` prefix from that line, then from another terminal:

```bash
curl -i  http://127.0.0.1:<port>/<token>/master.m3u8
curl -o  /tmp/init.mp4   http://127.0.0.1:<port>/<token>/init.mp4
mediastreamvalidator http://127.0.0.1:<port>/<token>/master.m3u8
mp4dump --verbosity 1 /tmp/init.mp4
curl -o  /tmp/seg0.mp4   http://127.0.0.1:<port>/<token>/seg0.mp4
ffprobe -v debug /tmp/seg0.mp4
open 'http://127.0.0.1:<port>/<token>/master.m3u8'   # macOS QuickTime
```

| Flag | Meaning | Default |
|---|---|---|
| `--native-subs <index>` | Turns on the native WebVTT subtitle renditions. `<index>` is ignored. | off |
| `--iframes` | Lists an I-frame rendition in the master (AE#682). | off |
| `--stereo auto\|mono\|sbs\|ou` | `LoadOptions.stereoPresentation` for a 3D source. Any other value means `auto`. | what this system gets |
| `--picture-area x,y,w,h` | `LoadOptions.declaredPictureArea`, normalized to the frame with the origin top-left. On SDR the init declares it as a centred `clap`. | no `clap` |
| `--detect-picture-area` | Runs the `PictureAreaSurvey` a load runs for `LoadOptions.declaresDetectedPictureArea`, prints it, and serves with the area it would declare. `--picture-area` wins. | off |
| `--picture-area-budget S` | The survey's budget in seconds (`pictureAreaDetectionBudgetSeconds`). | 3 |
| `--no-dv`, `--force-dv`, `--dv-base-layer`, `--hdr10plus-dv` | Dolby Vision route. See [Shared flags](#shared-flags). | off |
| `--start-position S`, `--throttle-kbps N` | See [Shared flags](#shared-flags). | none, no cap |
| `--atmos-bed <layout>`, `--bed-format apac\|lpcm\|auto`, `--audio-index <n>` | Object-audio bed and audio stream. See [Shared flags](#shared-flags). | off, `apac`, engine choice |
| `--audio-delay <ms>` | Parks the server with the audio offset in its muxer. See [Shared flags](#shared-flags). | 0 |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Stopped with Ctrl-C. |
| 1 | The engine could not start. |

### Native subtitle renditions (`--native-subs`)

`--native-subs <index>` turns on the native WebVTT subtitle renditions. This is the `LoadOptions.prepareNativeSubtitles` path a full session uses: the engine calls `requestNativeSubtitleTrack()` before `start()`, then `attachAllNativeSubtitleStores()` after start.

What you get:

- Every non-bitmap text track is served as a language-tagged `EXT-X-MEDIA:TYPE=SUBTITLES` rendition (`DEFAULT=NO,AUTOSELECT=NO`) in the master playlist.
- Each rendition is backed by a per-track `subs_N.m3u8` WebVTT media playlist.

The `<index>` value is legacy and ignored. It stays only for CLI compatibility. Every non-bitmap track is always declared, and real track selection happens through the host API in a full session, not through this flag.

To check: `curl` the `master.m3u8` (or open it in QuickTime) and confirm the `SUBTITLES` group and the `subs_N.m3u8` endpoints list every language as a legible `AVMediaSelection` group. Without the flag you get the default behavior: no renditions, output identical to before.

**Why WebVTT.** In-band timed text (`mov_text`/tx3g traks muxed into the fMP4, an earlier design) is not HLS-conformant, and AVPlayer rejects it. The WebVTT rendition replaces it. See [formats.md › Native subtitle renditions](formats.md#native-subtitle-renditions-webvtt-for-pip-airplay-and-external-display).

### I-frame rendition (`--iframes`)

`--iframes` lists an I-frame rendition in the master. This is the `LoadOptions.serveIFramePlaylist` path a full session uses (AE#682): the engine calls `requestIFramePlaylist()` before `start()`.

The master then carries `#EXT-X-I-FRAME-STREAM-INF`, and the server answers `iframe.m3u8`, `iframe_init.mp4` and `iframe<N>.mp4`, one still per segment:

- SDR: the source's keyframe.
- HDR and Dolby Vision: a tone-mapped Motion JPEG (`CODECS="mjpg"`).

The log line says which it was: `[HLSVideoEngine] i-frame rendition: served segments=<n> format=keyframes|jpeg`, or `absent reason=<reason>`. `curl` the playlist and a fragment next to the printed playback URL to look at them.

### Picture area (`--picture-area`)

`--picture-area x,y,w,h` serves the session with `LoadOptions.declaredPictureArea` set (AE#1260). For a 2.39:1 film painted into 1920x1080 with 132 lines of bars top and bottom that is `--picture-area 0,0.1222,1,0.7556`. The log's `AE#1260 clap declares 1920x816 of 1920x1080` line names the box, or `picture area not declared` says it was refused (HDR, Dolby Vision, a source crop, bars under 1%). Open the printed URL in QuickTime Player or Safari and the window takes the aperture's shape.

### Stereo 3D (`--stereo`)

`--stereo auto|mono|sbs|ou` serves a 3D source the way visionOS gets it, from any system (`LoadOptions.stereoPresentation`):

- `auto` keeps an MV-HEVC stream's second view (`lhvC` in the init), or presents the frame packing a Matroska `StereoMode` declares.
- `sbs` / `ou` say what a file's name says.
- `mono` plays it 2D.

The log's `[HLSVideoEngine] stereo:` line names what was chosen and why.

- A stereo master carries `REQ-VIDEO-LAYOUT="CH-STEREO"` at `EXT-X-VERSION:12`.
- A Dolby Vision Profile 20 source is served as `CODECS="dvh1.20.LL"` under `auto` and as `dvh1.05.LL` under `mono`. A Mac's AVPlayer refuses the `dvh1.20` master (`-12927`), so only the `mono` form plays there. The `serve` harness has no 2D fallback, unlike a full session.
- A packed HEVC init carries a `vexu` with `eyes` and `pack`.
- H.264 stays 2D, because AVPlayer refuses it packed over HLS.

Without the flag the session is what this system gets: 2D everywhere except visionOS.

## validate

Runs `serve`, then runs `xcrun mediastreamvalidator` against the loopback manifest, prints the report, and tears the engine down. Needs Xcode (`xcrun`) on the PATH.

**Usage:** `aetherctl validate [--no-dv] [--force-dv] [--dv-base-layer] [--hdr10plus-dv] <url>`

The flags mean the same as on [serve](#dolby-vision-routes). `validate` also runs the AE#532 record audit first.

**Exit codes**

| Exit | Meaning |
|---|---|
| `mediastreamvalidator`'s own | The validator ran. |
| 1 | The engine or `xcrun` could not start. |

## segverify

Checks that every loopback segment can be decoded on its own. It fetches `init.mp4`, then each media segment in turn, and SW-decodes each segment **in isolation**: a fresh decoder per segment, no carried reference frames. It reports how many are independently decodable.

A segment that yields `framesDecoded == 0` is not self-contained. Its first sample is not an IRAP (a random-access picture), so it depends on a predecessor. That is the open-GOP / B-frame boundary defect (#92).

This check is the ground truth the #92 fix was validated against. For comparison, ffmpeg's `hls` muxer scores every segment independent.

**Usage:** `aetherctl segverify [--from N] [--count K] [--no-dv] [--force-dv] [--dv-base-layer] [--hdr10plus-dv] [--dump <dir>] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--from N` | First segment to test. | 0 |
| `--count K` | Number of segments to test. | 12 |
| `--no-dv`, `--force-dv`, `--dv-base-layer`, `--hdr10plus-dv` | Dolby Vision route. See [Shared flags](#shared-flags). | off |
| `--dump <dir>` | Writes `segverify_seg<N>.mp4` (`init.mp4` plus segment N) for each tested segment. | off |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Every tested segment is independent. |
| 1 | The engine or `init.mp4` failed, or no segment was tested. |
| 2 | At least one segment is not independent. |

**Checking contiguity.** Each dumped file carries its own `init.mp4`, so `--dump` also feeds `Scripts/segment-spans.py`. That script answers the neighbouring question: not whether each segment stands alone, but whether the run of them is contiguous. For every `moof` it prints `[tfdt, tfdt + sum(sample_duration)]` per track, and flags any gap or overlap against the previous segment of the same track.

```bash
swift run aetherctl segverify --from 0 --count 12 --dump /tmp/segs <url>
python3 Scripts/segment-spans.py /tmp/segs/segverify_seg{0..11}.mp4
```

A healthy run prints `contiguous` on every line. The case it exists for is AE#561: a reported session where seg7's video ran to 34.034 s while seg8 opened at 33.492 s, half a second of overlap.

Segments grabbed bare with curl carry no `moov` (the header box), so prepend `init.mp4` before passing them in.

## play

Runs a full `load()` + `play()` session exactly like a host app and prints 1 Hz transport telemetry. Where `swdecode` proves the decoder, `play` proves the transport. It fails loudly when a session "loads fine" but never actually plays (#107).

**Usage:** `aetherctl play [flags] <url>`

```bash
swift run aetherctl play <url>                                  # VOD load, 30 s telemetry
swift run aetherctl play --seconds 60 <url>                     # longer window
swift run aetherctl play --live --dvr-window 1800 <url>         # live path with a DVR ring
swift run aetherctl play --subs teletext <url>                  # activate the first matching subtitle track, log every cue + trim
swift run aetherctl play --host-calls reloadlive,play,extractor,setrate <url>   # mimic a host's post-load call sequence
swift run aetherctl play --live --dvr-window 1800 --audio-stats <url>           # decoded-PCM continuity + per-second audio lead
swift run aetherctl play --live --native-hls <master.m3u8>      # nativeRemoteHLS bypass (carriage watchdog + #293 probe)
swift run aetherctl play --sidecar de=/tmp/de.srt --subs de <master.m3u8>   # declare a sidecar at load (#316)
swift run aetherctl play --native-hls --trust-any-certificate <https master.m3u8>  # the AE#495 origin relay
swift run aetherctl play --native-hls --socks5 127.0.0.1:1080 <master.m3u8>     # every request through a SOCKS5 proxy (AE#1196)
swift run aetherctl play --atmos-bed 7.1.4 <truehd-atmos.mkv>  # render TrueHD Atmos or DTS:X into a bed as APAC (LoadOptions.objectAudioRendering); the 1 Hz line adds obj=<active>/<declared> up=<overhead> bed=<layout>, and hch=<n> for height channels
swift run aetherctl play --fel <p7-file.mkv>                    # opt in to the Profile 7 FEL dual-layer route (off by default, like LoadOptions.preferDualLayerDolbyVision)
swift run aetherctl play --fel --fel-output <p7-file.mkv>      # compose it on AVPlayer's frames instead (LoadOptions.dualLayerRoute = .avPlayerOutput)
swift run aetherctl play --fel --surface --cycle-el 10 <p7-file.mkv>   # flip the residual off and on every 10 s over a visible window (--window is the same flag)
swift run aetherctl play --fel --surface --dv-pin 'darkest:240,period:2' <url>   # DEBUG: pulse a pinned frame's DV metadata (from dvsurvey)
swift run aetherctl play --upscale <sd-or-720p-url>           # opt in to upscaling sub-1080p SDR video to the display (LoadOptions.upscalesLowResolutionVideo, #846); logs one [Upscale] line and an UPSCALE line once the first frame is upscaled
swift run aetherctl play --tone-map 600 <hdr10-url>           # opt in to tone mapping HDR10 brighter than 600 nit to 600 nit (LoadOptions.videoProcessing, #957); logs one [VideoProcessing] line and a PROCESSING line once the first frame is processed
```

### Telemetry

Each 1 Hz line shows the transport state, then the network half of the same `liveTelemetry` snapshot a host reads. A software VOD line looks like this:

```
  t=12 state=playing phase=playing cur=11.84 src=11.84 buf=24.00 dur=600.0 rfd=y net=38.20Mbps rx=41.3MB origin=41.3MB ahead=6.2MB cushion=0.48s drop=3
```

When `activeAudioDecoder` changes after load, a line `  audio pipeline now: <label>` goes out before the next tick. The E-AC-3 JOC check does that: it decides when AVPlayer first asks for the init, after the load printed its `audio delivery=` line ([Dolby Atmos](formats.md#dolby-atmos)).

| Field | Meaning |
|---|---|
| `t` | Tick, one per second. |
| `state`, `phase` | `engine.state` and `engine.playbackPhase`. |
| `cur` | `currentTime`, the playhead on the item axis. |
| `src` | `sourceTime`, the playhead on the source's own axis. |
| `buf` | `bufferedPosition`, the buffered frontier. |
| `dur` | `duration`. |
| `rfd` | `hasFirstFrameReadyForDisplay` (`y`/`n`). The black-picture verdict (#938) reads it. |
| `bmp` | `<count>/<MB>`: decoded bitmap subtitle cues the engine retains (AE#929). Only while there are any. |
| `pres` | Distinct frames presented this tick. Only with `--present-times`. |
| `edge`, `behind`, `atEdge`, `range` | `liveEdgeTime`, `behindLiveSeconds`, `isAtLiveEdge` and `seekableLiveRange`. Live sessions only. |
| `alead`, `abufs` | Decoded-audio lead over the clock and the buffer count. Only with `--audio-stats`. |
| `inst`, `avg` | Instant and average bitrate of the source, in Mbps. |
| `net` | Throughput. |
| `rx` | What the playback consumer pulled over its own link. |
| `origin` | What the session pulled from the SOURCE. |
| `bytes` | `[<label>=<MB> ...]`: network MB each source reader pulled, by reader label (`pump`, `prefetch`, `subs`, `extract`, `iframe`, `attachments`, ...), for the whole process. With shared source bytes on, the MB the session source byte store served that reader follow a slash (`pump=40.2/12.0`). |
| `ahead` | Fetched but not yet consumed. |
| `cushion` | Decoded video past the clock (software path). |
| `fwd` | Native forward buffer (native path). |
| `obj`, `up`, `bed`, `hch` | Object audio: active/declared objects, how many are overhead, the bed layout, height channels. Only with `--atmos-bed`. |
| `drop` / `delay` | Dropped and delayed frames. |
| `pic`, `picItem`, `axisErr`, `capErr`, `capFr` | Picture probe readings. Only with `--picture-probe`, see [Picture probe](#picture-probe---picture-probe). |
| `nft`, `nftHit` | Native frame times. Only with `--frame-times`, see [Frame times](#frame-times---frame-times---present-times). |
| `ft`, `ftLast`, `ftGen`, `ooo`, `tb`, `disp` | Software frame times, the presentation timebase and the display rectangle. Only with `--frame-times`, see [Frame times](#frame-times---frame-times---present-times). |

Things to know when reading them:

- Fields absent on the running path are omitted. A software session shows `cushion` where a native one shows `fwd`.
- `drop` climbs steadily in a CLI run. Nothing binds a render surface, so the renderer drops what it cannot present.
- `rx` and `origin` are two different links and often disagree. On the native path `rx` counts what AVPlayer fetched from the engine's own loopback server. A live session whose source has gone quiet can keep raising `rx` out of the segment cache while `origin` stays flat. So answer origin questions from `origin` (AE#443 is a case where a fall in `rx` was misread as an origin socket event).
- Both `rx` and `origin` are session totals. They are summed across AVFoundation's access-log entries and across the subsystems a live reopen replaces, so neither falls back mid-session.

Other lines `play` prints:

- **`PHASE <phase> t+Ns`** on every `playbackPhase` edge, stamped from the load call on the same clock as `FIRSTFRAME`. The 1 Hz tick only samples the phase. That is far too coarse to tell a start signal from the moment the rate rolls. A healthy native join is exactly two edges: `loading` at the load and `playing` at the roll (AE#440).
- **`ESCALATION at <s> duringStartup=<bool> absorbed=<domain>/<code> <kind>`** whenever the AE#561 rebuild onto the software path is taken.
- **`subtitle tracks`** at the end of the run: the settled list a host's picker would show, with `*` marking external ids.
- **`bytes: <label>=<n> ... network=<n> store=<n>`** at the end of the run: the network bytes of every reader label, the store-served bytes per label (`<label>.store=<n>`) when any, and both totals. A second reader on the same source shows up here by name, which `origin` (the pump only) cannot show.

### Exit codes and verdicts

| Exit | Meaning |
|---|---|
| 0 | `VERDICT: OK`. |
| 1 | The engine could not be created, or the load failed (`LOAD FAILED`). |
| 2 | The clock does not advance. |
| 2 | A native session with a video track runs its clock but never has a frame ready for display (black picture with audio, #938). |
| 2 | A resume lands more than a second behind its anchor: `VERDICT: resume clock fell behind its anchor` (AE#724, see [Resume landing](#resume-landing-ae724)). |
| 2 | The session goes to `.error` (for example the declining arm of `--no-sw-escalation`). |
| 3 | The `--subs` track was never found, or a selected subtitle track produces no cues. |
| 3 | A requested `--record` was refused, produced no bytes, or ended `.failed`. |
| 4 | An `overlapseek` drill failed, the `rescrub` drill never played on from its second target, a reload drill (`pausereload`, `playreload`, `extplayreload`) moved the clock when it should not or stood still when it should not, `ratehold` lost the rate at the resume or later, or `stallclock` reproduced AE#549. |
| 5 | An `overlapseek`, `ratehold` or `stallclock` drill was inconclusive, the `rescrub` drill did not run, a reload drill ran shorter than about 20 s, or the `still` drill's session ended before its first aim. |
| 6 | The `still` drill: nothing hit. |
| 64 | A flag the build cannot honour: `--cycle-el` without the `DualLayerDolbyVision` trait, `--dv-pin` in a release build or without the trait, or a `--dv-pin` spec with no capture rule. |

"Does not advance" is measured as how far the clock RAN over the run (each tick counts at most 2 s), not where it ended. Example: a session resumed with `--start-position 120` that never left loading ends at 120.00. A check against the final time passes it; this one fails it (AE#909). A `--paused` mount with no `play` host call is meant to stand still and is not judged.

### Flags

**Session and transport**

| Flag | Meaning | Default |
|---|---|---|
| `--seconds N` | Run length. See [Shared flags](#shared-flags). | 30 |
| `--start-position S` | Resume anchor, see [Shared flags](#shared-flags). Also judged, see [Resume landing](#resume-landing-ae724). | none |
| `--paused` | Mounts with `autoplay = false`. | off |
| `--timeline-origin S` | `LoadOptions.timelineOrigin` with `nativeRemoteHLS`: the HLS URL shows the item from S seconds on. Each `timelineGapSeek` prints a `TIMELINEGAP` line. | off |
| `--host-calls <list>` | Replays host calls against the session. See [Host calls](#host-calls). | none |
| `--seek-every N` | Seeks once every N ticks past tick 10 (or past `--seek-after`). | off |
| `--seek-after N` | The tick the seeks start after. | 10 |
| `--seek-pattern <abs,...>` | Absolute targets `--seek-every` walks through. | a short backward hop |
| `--seek-count K` | Stops after K seeks. | unlimited |
| `--throttle-kbps N` | See [Shared flags](#shared-flags). | no cap |
| `--prewarm` | Warms the source before the load (AE#551) with the engine's default budget (8 MB). | off |
| `--prewarm-bytes N` | Warms N bytes instead. | none |
| `--prewarm-start` | Also warms the bytes at `--start-position`. | off |

**Live**

| Flag | Meaning | Default |
|---|---|---|
| `--live` | Loads on the live path. | off |
| `--dvr-window N` | DVR ring size in seconds. See [Shared flags](#shared-flags). | none (live-only) |
| `--live-ingest` | Loads through `HLSLiveIngestReader` as a custom source. | off |
| `--native-hls` | `LoadOptions.nativeRemoteHLS`. | off |
| `--readiness-budget SECONDS` | `LoadOptions.nativeRemoteHLSReadinessBudgetSeconds` (AE#1123): how long the bypass waits with nothing happening before `.noPlayableTrackWithinBudget`. Pair with `--native-hls`. | engine default (45 s) |
| `--standard-join`, `--fast-zap`, `--live-cushion SECONDS` | Live join profile and cushion. See [Shared flags](#shared-flags). | `.fastZap`, engine default |
| `--live-start-immediately` / `--no-live-start-immediately` | `LoadOptions.liveJoinStartsImmediately` (AE#440). | on |
| `--live-rebuffer-resume SECONDS` | `LoadOptions.liveRebufferResumeSeconds` (AE#1168): the engine ends a mid-stream live rebuffer at this depth. | off (AVPlayer decides) |
| `--live-join-at-start` | `LoadOptions.liveJoinsAtPlaylistStart` (AE#1090): joins at the oldest listed segment. Pair with [`hlsfixture --recording-backlog`](#a-recording-in-progress---recording-backlog). | off |
| `--header "Name: Value"` | `LoadOptions.httpHeaders`, repeatable. | none |
| `--decryption-key [KID:]KEY` | `LoadOptions.decryption` (AE#1180), repeatable. 32 hex digits each; without a key ID it is the default key. | none |
| `--trust-any-certificate` | Answers `EngineTLS.serverTrustEvaluator` for every origin (AE#495). | off |
| `--socks5 HOST:PORT` | Sets `EngineNetwork.proxyConfigurations` to one SOCKS5 proxy for every origin (AE#1196). | off |
| `--record <path>` | Records the live source to a file (AE#560). | off |
| `--record-behind N` | With `--record`: plays `N + 5` s, then records from `N` s behind the playhead through `startRecording(to:from:)`, with `recordingLookbackSeconds` at `max(60, 2N)` (AE#1257). | off |

**Subtitles**

| Flag | Meaning | Default |
|---|---|---|
| `--subs <codec-or-lang-or-id>` | From t=5 (at load with `subsatload`), activates the first track whose libavcodec name or language contains the value (case-insensitive), or the track with that id when the value is a number. Logs every overlay cue and cue trim. | off |
| `--sidecar [<lang>=]<path-or-url>[,...]` | Fills `LoadOptions.externalSubtitles`. An entry without `<lang>=` is named after its file and has no language. | none |
| `--teletext-page N` | `LoadOptions.teletextPage`. | none |
| `--cc 608\|708\|both` | `LoadOptions.embeddedClosedCaptionPreference`: `608` is `.prefer608`, `708` is `.prefer708`, `both` is `.both`. Any other value exits 64. | engine default (`708`) |
| `--switch-teletext-page <page\|auto>[@ms]` | Changes the teletext page on a playing channel. | +20 s |
| `--subtitle-offset-reach SECONDS` | Sets `maximumSubtitleOffsetSeconds` before the load (0 to 600). | engine default |
| `--subtitle-delay-reach SECONDS`, `--subtitle-advance-reach SECONDS` | Set `maximumSubtitleDelaySeconds` / `maximumSubtitleAdvanceSeconds` before the load (0 to 600), after `--subtitle-offset-reach` (AE#1031). | engine default |
| `--preserve-ass-markup` | `LoadOptions.preserveASSMarkup`. | off |
| `--bitmap-text` | `LoadOptions.recognizesBitmapSubtitleText` (AE#1114). The cue log prints a `TEXT` line per bitmap cue read. | off |
| `--skip-attachments` | `LoadOptions.skipsContainerAttachments` (AE#956). | off |
| `--attachments-at-open` | `LoadOptions.readsContainerAttachmentsAtOpen` (AE#1129). | off |
| `--attachments-at-first-frame` | `LoadOptions.readsContainerAttachmentsAtFirstFrame` (AE#1202). | off |
| `--iframes` | `LoadOptions.serveIFramePlaylist` (AE#682) on a full session, where the still ladder prefetches into the rendition. | off |

**Audio**

| Flag | Meaning | Default |
|---|---|---|
| `--switch-audio <index>[@ms]` | Switches the audio stream just after playback starts (#337). | +20 ms |
| `--live-reopen-param NAME` | Answers `liveReopenURL` by giving the query parameter `NAME` a new value on every reopen, the way a host mints a fresh HDHomeRun `SessionID` (AE#1100). Each answer prints a `LIVEREOPEN` line. | off |
| `--audio-delay <ms>` | `LoadOptions.audioDelaySeconds` at load. See [Shared flags](#shared-flags). | 0 |
| `--switch-audio-delay <ms>[@ms]` | Calls `setAudioDelay(_:)` mid-session. Repeatable. | +20 s |
| `--audio-shaping <spec>` | `LoadOptions.audioShaping` at load. | off |
| `--switch-audio-shaping <spec>[@ms]` | Calls `setAudioShaping(_:)` mid-session. Repeatable. | +20 s |
| `--atmos-bed <layout>`, `--bed-format apac\|lpcm\|auto` | Object-audio bed. See [Shared flags](#shared-flags). | off, `apac` |
| `--drop-audio` | Forces every audio pipeline to fail (AE#462). | off |
| `--audio-stats` | Installs the audio tap and reports PCM continuity and audio lead. | off |
| `--frame-tap` | Installs the video frame tap and prints a `FRAMETAP` line per second. | off |

**Decode path and video**

| Flag | Meaning | Default |
|---|---|---|
| `--sw` | `LoadOptions.preferredDecodePath = .software` (#461). See [Shared flags](#shared-flags). | off |
| `--no-sw-escalation` | `LoadOptions.escalatesToSoftwarePath = false` (AE#629). | escalation on |
| `--assert-dv` | `LoadOptions.panelPresentsDolbyVision` (AE#493). | off |
| `--dv-base-layer` | `LoadOptions.dolbyVisionHandling = .baseLayerOnly`. See [Shared flags](#shared-flags). | off |
| `--hdr10plus-dv` | `LoadOptions.convertsHDR10PlusToDolbyVision`. See [Shared flags](#shared-flags). | off |
| `--dv-base-layer-p7` | `LoadOptions.dolbyVisionHandling = .baseLayerOnlyForProfile7` (AE#1157): the base layer for a Profile 7 source only. The `[AetherEngine] dolbyVisionHandling=` line says which way it resolved. `play` only, and not together with `--dv-base-layer`. | off |
| `--fel` | `LoadOptions.preferDualLayerDolbyVision = true`. | off |
| `--fel-output` | `LoadOptions.dualLayerRoute = .avPlayerOutput`. Needs `--fel`. | off |
| `--surface` / `--window` | Presents into a 1280x720 window (macOS only). Same flag. | off |
| `--cycle-el <seconds>` | Flips the FEL residual off and on every period (at least 0.1). | off |
| `--dv-pin <spec>` | DEBUG: pulses a pinned frame's DV metadata. | off |
| `--upscale` | `LoadOptions.upscalesLowResolutionVideo` (#846). | off |
| `--line-art` | `LoadOptions.upscaleScaler = .lineArt` (AE#1039); implies `--upscale`. | off |
| `--line-art-preset MODE[,SIZE]` | `LoadOptions.lineArt` (AE#1317): `restore`, `restoreSoft`, `denoise` or `upscaleOnly`, then `small`, `medium` or `large`; implies `--line-art`. | `restore,small` |
| `--upscale-fullhd` | `LoadOptions.upscalesFullHDVideo`: Lanczos-3 for SDR 1080p sources. | off |
| `--ewa-lanczos SPEC` | Sets `LoadOptions.ewaLanczos`, EWA Lanczos for every Lanczos plan whose ratio repeats: 1080p under `--upscale-fullhd`, and 720p under `--upscale` (AE#1229). `SPEC` is libplacebo's filter name (`ewa_lanczos`, `ewa_lanczossharp`, `ewa_lanczos4sharpest`), then optionally `,antiring=X` (0 to 1) and `,sigmoid`. | off |
| `--tone-map <nits>` | `LoadOptions.videoProcessing` with this `targetPeakNits` (#957). | off |
| `--deinterlace-field-rate field\|frame` | `LoadOptions.deinterlaceFieldRate` (AE#492). | `field` |
| `--deinterlace-decomb` | `LoadOptions.deinterlaceDecomb` (AE#1230): `bwdecomb_videotoolbox` in `bwdif_videotoolbox`'s place. | off |
| `--inverse-telecine auto\|off\|force` | `LoadOptions.inverseTelecine` (#853). | `auto` |
| `--native-video-frame-diagnostics` | `LoadOptions.nativeVideoFrameDiagnostics`. | off |
| `--native-video-frame-recovery` | Bounded SDR native decoded-output repair. | off |

**Source shape**

| Flag | Meaning | Default |
|---|---|---|
| `--sequential-origin` | `LoadOptions.sequentialOrigin` (#346, AE#958). | off |
| `--declared-duration S` | `LoadOptions.declaredDurationSeconds`. Needed with `--sequential-origin` on VOD. | none |
| `--held-connection` | `LoadOptions.heldSourceConnection` (#377). | off |
| `--hls-ingest` | `LoadOptions.prefersHLSIngest`: a finished MPEG-TS playlist plays through the engine, not AVPlayer. | off |
| `--hls-ingest-origin S` | `LoadOptions.hlsIngestTimestampOrigin`: the timestamp the segments start at (10 on Jellyfin, Emby and Plex), so a resume opens at its own segment. | none |
| `--no-progressive-segments` | Sets `LoadOptions.progressiveSegmentDelivery` to false. `--progressive-segments` is still accepted, changes nothing and prints a note saying so. | on |
| `--forward-buffer-segments N` | `LoadOptions.forwardBufferSegments`. `2700` is the opt-in whole-source prefetch. | engine default |
| `--session-cache-mb N` | `LoadOptions.sessionCacheByteBudget`, in MiB. | engine default |
| `--vod-segment-duration S` | `LoadOptions.vodSegmentDuration`. | engine default |
| `--vod-starts-promptly` | `LoadOptions.vodStartsPromptly`. Logs `VOD prompt start: ending the stall-avoidance wait` each time it acts. | off |
| `--tail-prefetch-kb N` | `LoadOptions.sourceTailPrefetchBytes`, in KiB. | engine default |
| `--bound-resumed-head` | `LoadOptions.boundsResumedHeadFetch`. Pair with `--start-position`. | off |
| `--shares-source-bytes` | `LoadOptions.sharesSourceBytes`: readers share the session's fetched bytes. Read `bytes=` on the tick, the `bytes:` summary line and `store=` on the memprobe. | off |
| `--source-store-mb N` | `LoadOptions.sourceByteStoreMemoryBytes`, in MiB (4 to 4096). | platform budget |
| `--max-concurrent-requests N` | `LoadOptions.maxConcurrentSourceRequests` (#377). See [Shared flags](#shared-flags). | engine default |

**Corrections and reloads**

| Flag | Meaning | Default |
|---|---|---|
| `--reload-applying <key>=<value>` | Corrects a `LoadOption` on the playing session through `reloadAtCurrentPosition(applying:)` (#460). Repeatable. | none |
| `--reload-applying-at <ms>` | When the corrections fire. One value shared by all of them. | +20 s |

**Measurement**

| Flag | Meaning | Default |
|---|---|---|
| `--served-url` | Prints `SERVED <url>` with the loopback token in clear. | off |
| `--frame-times` | Installs the software (#311) and native (#260) frame-time observers. | off |
| `--present-times` | Counts distinct frames presented on the native path. | off |
| `--picture-probe` | Decodes the source time out of the picture itself. | off |
| `--picture-origin S` | Where the source's timeline starts, for `--picture-probe` (AE#534). | 0 |
| `--malloc-census` | Large-allocation census for the run. See [Shared flags](#shared-flags). | off |
| `--census-hz N` | Poll rate of the census jump trigger. Needs `--malloc-census`. | 8 |
| `--census-threshold-mb N` | Jump size above the running high-water that triggers a zone walk. Needs `--malloc-census`. | 32 |

### Host calls

`--host-calls <a,b,...>` replays host behavior against the fresh session. Several calls can be combined. Calls that take `@N` fire at tick N. Replaying a host's call sequence isolates bugs that depend on call order, such as the pre-arming `setRate` wedge.

A misspelt call is not an error: it prints `HOSTCALL unknown '<call>'` and the run goes on, and can still end `VERDICT: OK`. Check for that line.

| Call | What it does |
|---|---|
| `play` | Calls `play()`. With `--paused`, this is a host that owns transport. |
| `extractor` | Calls `makeFrameExtractor`. |
| `setrate` | Calls `setRate(1.0)`. |
| `pausestart` | `pause()` the instant load returns, before any frame exists, then `play()` at t=8 (Sodalite#104 round 4). See below. |
| `ratehold` | Sets rate 1.5, pauses at tick 3, resumes at tick 5, then reads the rate back off the transport. Fails the run if the resume came back at 1.0 (#436). |
| `retune` | Answers `liveSourceReset` the way a live host does ([the retune request](api.md#live-the-retune-request)): waits half a second, calls `retryLiveSourceRecovery()`, and loads the URL again when that returns `false`. One retune runs at a time, with 20 s between two of them. Each step prints a `HOSTCALL retune` line, and `--audio-stats` moves its tap to the new session. Without it a session that asks for a retune stays parked for the rest of the run. |
| `reloadlive` | Reloads the URL on the live path when the probe flags it live (the AetherPlayer Open URL flow). |
| `reloadnext` | A host's episode seam. See below. |
| `seekback` | Rewinds 20 s into the DVR window at t=15, returns to the live edge at t=30. |
| `seekfar` / `seekfar@N` | Seeks past the produced window at t=15 (or t=N), so the landing needs a producer restart (#433). |
| `overlapseek` | Three transport calls inside a seek's reposition window (#292). See [overlapseek](#overlapping-seeks---host-calls-overlapseek). |
| `rescrub` | A second seek while the first is still loading. See [rescrub](#a-second-seek-while-the-first-loads---host-calls-rescrub). |
| `pausehold` | Pause at t=10 and hold. See below. |
| `pauseseek` | Pause at t=12, seek at t=15 while paused, resume at t=20. The seek goes to the first `--seek-pattern` value, else 20 s ahead of the playhead (at most 90% of the duration). |
| `still` | Asks for scrub stills at three aims (#544, AE#605). See below. |
| `stallclock` | Stops the master clock behind the host's back (AE#549). See below. |
| `pausereload`, `playreload`, `extplayreload` | Force the stage-2 item reload (#623). See below. |
| `nativesubs` | Sets `LoadOptions.prepareNativeSubtitles`. |
| `nativerender@N` | The host call a player makes when the picture leaves its own layer (PiP, AirPlay, a wired display). Default t=8. |
| `subsoff@N`, `subson@N` | The viewer turning subtitles off and back on while the picture is away. Defaults t=12 and t=18. `subson` re-picks the `--subs` track; `subson@N:<lang>` picks a different one (the track-switch case). |
| `subsatload` | Picks the `--subs` track the moment `load` returns, before the first frame, like a host restoring a remembered track. The default pick at t=5 is a mid-session start, which the prefetch and the drain handle differently (#1021). `CUE` lines end in `at=<clock>`, so the lead a cue arrived with is readable. |
| `lanreload@N` | Fires `reloadAtCurrentPosition()` (AE#955). Default t=10. |
| `stopreopen@N`, `stopreopen@N:off` | Stop at t=N (default 20), then load the same URL at the stopped position, with `retainsSessionCacheAfterStop` on, or off for the control arm (AE#1095). See below. |

**`pausestart`.** This is the shape of a host that holds a fresh load paused. On a software session the healthy reading is: the `[SWHost] #104` lines show the first frame presented at a stopped clock, and `startup 8/8 presenting` arrives while paused. A film whose picture begins more than a second after its sound is the exception: the line ends in `the picture begins later, clock kept`, and the picture comes when playback reaches it. The defect reading is eight ticks of `enq=+0 status=unknown r4d=n`: a black picture under a paused clock.

**`stopreopen`.** The viewer who leaves to the detail page and presses Resume. The first session plays N seconds without telemetry, then `stop()`, two seconds of nothing, and a `load()` of the same URL at the stopped position. The telemetry after that describes the reopened session. Three lines carry the result: `stopped at <s>, retained <n> MiB`, `load returned after <ms>` and `clock moving after <ms>`, the last one being the wait a viewer feels. Run both arms against an origin with a delay and a rate limit, or loopback hides the difference:

```bash
aetherctl play --seconds 20 --host-calls stopreopen@25     http://127.0.0.1:8871/movie.mkv
aetherctl play --seconds 20 --host-calls stopreopen@25:off http://127.0.0.1:8871/movie.mkv
```

Also run it on a source whose timestamps do not start at zero (`-output_ts_offset 600`): `cur=` has to continue from the stopped position there, not jump by the offset.

**`reloadnext`.** The same URL is loaded again at t=4 on the still-playing engine, with no `stop()` in between, so the native host is reused. Every published `state` prints as `STATE <state> t=<s>`. The second load must go `loading`, `playing` with no `paused` between them. The defect behind this drill: the reused host still carried the outgoing item's `.playing` status, and every host raised its transport over the next episode.

**`pausehold`** (Sodalite#104). Pauses at t=10 and HOLDS until ten seconds before the end, printing the playhead, the edge and the resident depth every second. This measures a session paused longer than its own DVR window without waiting out a real one. Pair it with `--dvr-window 30` and `--seconds 90`, and the ninety-minute question becomes a ninety-second run.

**`pauseseek`.** With `--sw`, the paused ticks between landing and resume show the landed frame being decoded at the stopped clock (AE#1023): `[SWHost] AE#1023 paused landing` at the seek, then `#104 first frame in under the pause` with the frame's timestamp, and `enq=+N r4d=y` on the next `[SWDiag]` line while `cur=` stays on the target. Where the target lies in front of a video that begins more than a second later, that line ends in `the picture begins later, clock kept`, and no frame shows until playback reaches it. The defect reading (before AE#1023) is `enq=+0 r4d=n` until `play()`. Once the frame is in, the pump parks again, so the remaining ticks still show the AE#479 shape of a pump that reads nothing.

**`still`** (#544). On a live session it asks for a scrub still at three aims: 20 s behind the playhead at t=15, 5 s behind at t=20, and at the edge at t=25. Each is written to `aetherctl-still-<tick>.png` in aetherctl's private per-user temporary directory (the path is printed), with hit or MISS and the decode time.

- Pair it with `--sw --dvr-window N`. The picture then comes out of the DVR packet ring, not a segment cache.
- Read the FILE as well as the count. The bundled seed burns its own second into the frame, so a still asked for at 14.85 s that shows `14` proves it decoded the right moment, not merely an image.
- Exit 6 when nothing hit, 5 when the session ended before the first aim.
- On a VOD session (AE#605) the three aims go through `scrubThumbnail`: 10.5 s behind the playhead, 4.5 s ahead of it, and 600 s past it. The third is EXPECTED to miss, because a frame the cache does not hold yet must not be answered with the one before it. `--sw` against an HTTP source is the software packet-cache case. The testsrc fixture's counter in the PNG proves the still decoded to the target instead of snapping to its keyframe.

**`stallclock`** (AE#549). Stops the master clock at t=4 behind the host's back, the way an interrupted audio session does. It then calls a plain `play()` at t=7 and reads whether the playhead moves again. The interruption itself cannot be staged on macOS, but its outcome can. Without the `RendererClockResume` branch the run ends with the clock standing exactly where the stall left it, which is the field log's shape. The drill drives DEBUG-only engine hooks, so a Release `aetherctl` prints a notice and ends inconclusive (exit 5). Build it with `swift build --product aetherctl`.

**`pausereload`, `playreload`, `extplayreload`** (#623). Each forces the #93/#65 stage-2 item reload at t=10:

- `pausereload`: on a session paused at t=6.
- `playreload`: on a session left playing.
- `extplayreload`: on a session paused through the engine at t=6 and resumed at t=8 straight on the `AVPlayer`, the way AVKit's transport does. That leaves the engine's intent reading paused while the player runs.

The run fails with exit 4 if the clock moves after the paused reload, or stands still after either playing one. The defect reading (before #623): `pausereload` ended `+7.20 s, state=playing`.

### Native subtitle rendition drills

`--host-calls nativesubs,nativerender@N,subsoff@N,subson@N,lanreload@N` drives the NATIVE SUBTITLE RENDITION path for VOD (Sodalite#156). `serve --native-subs` stands the renditions up and `live --force-master` routes a channel behind them. Only these drills load a VOD session with `prepareNativeSubtitles`, so only they test the part that matters: whether AVPlayer actually HOLDS a legible selection, and whether the engine keeps feeding the one it holds.

**The observable is a `LEGIBLE` line**, printed one tick AFTER each transition, never inside it. Both calls finish on a detached task, and the select first waits on a cue pre-fill, so an immediate read would report what the host ASKED for, not what the item ended up with. The line shows the selection AVPlayer holds next to the track the engine thinks is active. Those two coming apart is the defect class.

```bash
aetherctl play --subs ger --seconds 30 \
  --host-calls nativesubs,nativerender@8,subsoff@14,subson@20 file://$PWD/subs.mkv
```

| Reading | Meaning |
|---|---|
| `selected=German engineActive=2`, then `selected=none engineActive=nil` after the off, then `selected=German engineActive=2` after the on | Healthy. |
| `selected=German engineActive=nil` | A rendition nobody fills any more. On an AirPlay receiver that is an empty caption box. |
| `selected=none engineActive=2` | Subtitles that never came back. |

`subsoff` on the same tick as `nativerender` turns subtitles off while the select still waits on its pre-fill. Healthy is `selected=none` after both. `selected=<track> engineActive=nil` means the pending select landed after the off (AE#1141). Each `AE#1141 native subtitle selection state:` line in the run shows the published state on the way.

**`lanreload@N`** fires `reloadAtCurrentPosition()` at tick N. That is the session-preserving rebuild a wireless AirPlay receiver starts (AE#955). It prints `activeSubtitleTrackIndex` on both sides of it, plus a `LEGIBLE` and `VTT` readout four ticks later. A Mac has no receiver to flip the route, so this is the reload without the route. With a bitmap track it also drives the OCR-fed rendition through the rebuild:

```bash
aetherctl play --subs eng --seconds 30 \
  --host-calls nativesubs,lanreload@8,nativerender@14,subson@15 file://$PWD/pgs.mkv
```

A healthy run arms `[SubtitleOCR] worker armed` once, logs `OCR pre-fill done ... exit=covered`, and reads `selected=English engineActive=4` after the on. A `pre-fill done ... exit=superseded` right before it is expected: `subson` re-picks the track a tick after `nativerender` and replaces that select.

Two things make this drill read empty without any engine defect:

- **The PGS pictures need readable text.** A fixture with stripes or blank boxes gives OCR nothing, so the rendition stays empty and the engine correctly refuses to select it (`native subtitle select refused: rendition ordinal=0 is empty at the playhead`).
- **Vision has to compile its model first.** The first text recognition after a fresh `aetherctl` build, or after macOS dropped the cached model, takes about a minute on a Mac (53 s measured, 0.05 s after). Every drill with `nativerender` therefore runs one recognition before the load and prints `OCR warm-up: Vision text recognition ready after N s`. Without it, the readouts at +2 and +4 ticks came long before the pre-fill could finish (AE#1052). The `VTT` readout fetches the first rendition when none is selected, so its empty segments before the select are the harness asking, not a receiver.

### Sidecar subtitles (`--sidecar`)

`--sidecar <lang>=<path-or-url>[,<lang>=<path>...]` fills `LoadOptions.externalSubtitles`, the load-time declaration a host makes. On a remote `m3u8` this makes the engine stand up its rewritten master (#316), so it shows the whole chain from the CLI:

- the served `master.m3u8` body is logged,
- the engine reports how many renditions it injected,
- selecting the track (`--subs <lang>` matches the external track by language) shows the `subs_N.m3u8` and `subs_N_0.vtt` fetches arriving.

In the end-of-run `subtitle tracks` line, `cues=0` and "no cues arrived" are CORRECT here. AVPlayer renders a rendition itself, so the overlay pipeline stays empty (same as AE#154).

### Served URL (`--served-url`)

`--served-url` prints `SERVED <url>` whenever the session mounts a native item, with the loopback path token in clear. Every other line redacts it, which is right for a log but leaves no way to look at what was actually served.

With the URL, `init.mp4` is one `curl` away. The fMP4 segments are already on disk under `$TMPDIR/aether-segments/<session>/seg-N-M.m4s`. `cat init.mp4 seg-26-27.m4s > s.mp4` gives a file `ffprobe -show_packets` reads. AE#684 used this to measure sound against picture in the bytes instead of in the log.

Fetch the init segment only. A second client asking for the playlist or for segments is a consumer the session then accounts for.

### Seek bursts (`--seek-every`)

`--seek-every N` seeks once every N ticks past tick 10. It walks `--seek-pattern <abs,abs,...>` if given, otherwise it makes a short backward hop. `--seek-count K` stops after K seeks, so a run can be a BURST and then play.

`--seek-after N` moves the first seek earlier (or later) than tick 10. Tick 10 is late enough that the producer has always measured its march rate by then, so a seek in the first seconds of playback, which decides on no measurement, needs an earlier tick. This is the AE#1128 shape, with the playing check one tick after `readyToPlay` so AVPlayer is not still holding a deferred seek:

```bash
python3 Scripts/slowrange.py dts30.mkv 8829 48000 0.3 &   # 30 Mbit/s source, 48 Mbit/s link
aetherctl play --seconds 25 --seek-after 4 --seek-every 1 --seek-count 1 --seek-pattern 30 \
  http://127.0.0.1:8829/dts30.mkv
```

The log shows `march-rate wait reason=no-measurement` for the seek, then `march-rate restart (...) branch=c-revisit` once the march has two completions.

You need both halves to study what a seek sequence leaves behind. The burst puts the store in the state under test, and only the playing half shows what the overlay carries through it. This pairing reproduces AE#362's second mechanism: a hole between a restarted pump and the island the previous run left ahead of it, decoded across and then never re-read.

### Overlapping seeks (`--host-calls overlapseek`)

Pair it with `--sw`. It runs three drills at t=8. Each makes a transport call while a seek's demuxer reposition is still in flight. #254 opened that window by moving the reposition off the main actor.

- **A**: a second seek to the same target (the #292 report: a scrub arriving as two seeks, the second superseding the first).
- **B**: a `pause()`.
- **C**: a `play()` from paused.

`seektest` cannot reach this, because it awaits every seek, so its bursts are strictly serial.

Each drill first heals the session with pause + play, so a defect one drill provokes is not inherited by the next. Each reports its own PASS / FAIL / INCONCLUSIVE. `inWindow=NO` means the call arrived after the landing and the run proves nothing. Exit 4 when any drill fails, 5 when any is inconclusive. The defect reading (before #292): A and C landed the clock at `rate=0.0` while the engine reported `.playing`, and B silently kept playing through the pause.

### A second seek while the first loads (`--host-calls rescrub`)

A viewer's second scrub. At t=8 it seeks to the first `--seek-pattern` target, then one second later, while that seek still loads, to the second. Without a pattern the targets are 30% and 60% of the duration.

- It prints how long the second `seek(to:)` took and how long until the clock ran 0.5 s past its target. The second number is the one a viewer feels.
- Pair it with an origin that holds every new range a few seconds, so the first seek is still loading.
- `inWindow=NO` means the first seek had already landed when the second was made.
- It cannot be combined with `overlapseek`, which also seeks at t=8; aetherctl refuses the pair (exit 64).

### Live loads

**`--live-ingest`** loads the URL through `HLSLiveIngestReader` as a custom source. That is the shape a host uses for a live channel it ingests and re-serves itself (Sodalite's direct live path). Pair it with `--live`.

- It reaches the reader DIRECTLY, which a repro of the reader itself needs.
- Plain `--live` also ends up at the reader (since AE#363), but through the engine's own route: the raw live path detects the playlist and hands it to the ingest. So use `--live-ingest` when the reader is the subject, and plain `--live` when the routing is.
- `hlslive` only serves local `.ts` files.
- `--live-ingest --subs <lang>` reproduces and verifies AE#359 (the master's SUBTITLES renditions were parsed away) in 40 s against a public broadcaster URL.

**`--native-hls`** sets `LoadOptions.nativeRemoteHLS`, the path a host uses for a live channel AVPlayer can play itself. Pair it with `--live`.

- It is the only way to exercise the #168 carriage watchdog, the #293 carriage probe and the AE#363 origin-refusal reroute from the CLI. `hlslive` loads the ingest reader directly and never mounts natively.
- Without `--live` the m3u8 takes the raw live path. Since AE#363 that routes it onto the ingest instead of mounting AVPlayer at all.

**`--standard-join`, `--fast-zap` and `--live-cushion`** are explained under [Live join and cushion](#live-join-and-cushion). Pair them with `--live`.

**`--live-start-immediately` / `--no-live-start-immediately`** set `LoadOptions.liveJoinStartsImmediately`, which cuts AVPlayer's stall-avoidance hold short once at the live join (AE#440). It is **on by default** since 6.55.0, so `--no-live-start-immediately` drives the control arm. The positive one is still accepted.

**`--live-rebuffer-resume SECONDS`** sets `LoadOptions.liveRebufferResumeSeconds` (AE#1168). Every `play` run prints `REBUFFER buffered=… target=… fraction=…` while the phase is `.rebuffering` and `REBUFFER end` when it leaves it, on every path. To provoke mid-stream stalls on a Mac, serve a live origin below the stream's bitrate:

```bash
Scripts/hls-burst-origin.py --dir seg6 --rate-kbps 1450 &
aetherctl play --live --live-ingest --seconds 100 --live-rebuffer-resume 2 http://127.0.0.1:8684/live.m3u8
```

With the flag, each stall ends on an `AE#1168 live rebuffer: resuming at rate 1.0 (buffer ahead 2.09s, target 2.00s)` line and the last `REBUFFER` reads `fraction=1.00`. Without it, the lines carry `target=-` and AVPlayer resumes on its own. Add `--sw` to watch the software host's own target (2 s of audio lead).

The hold it addresses does not reproduce on a Mac: loopback answers at memory speed, so AVPlayer starts at once either way. The flag drives the engine end of a device A/B and proves nothing from a Mac ([Measurements › the live-start hold](measurements.md#play-the-live-start-hold-ae440)). The device numbers are in the live-join section of `api.md`.

**`--header "Name: Value"`** (repeatable) fills `LoadOptions.httpHeaders` and, with `--live-ingest`, the reader's own fetches. It is how the CLI drives origins that enforce a per-request `User-Agent` / `Referer` / `Authorization` (tokenized IPTV, STB profiles), which it could not before AE#363. Pair it with [`hlsfixture --require-header`](#the-header-enforcing-origin-ae363) to have both ends of the contract in one run.

**`--decryption-key [KID:]KEY`** (repeatable) fills `LoadOptions.decryption` for a clear-key CENC MP4 or fragmented MP4 ([formats.md › Encrypted MP4](formats.md#encrypted-mp4-clear-key-cenc)). `KEY` alone is the default key, `KID:KEY` adds a key by its key ID. Without it, such a file fails with `LOAD FAILED: encryptedWithoutKey`. With `--sw` it exercises the software path.

**`--trust-any-certificate`** answers `EngineTLS.serverTrustEvaluator` for every origin. That is what a host does for a media server behind a self-signed or private-CA certificate (AE#495).

It is one of two ways to reach the loopback ORIGIN RELAY from the CLI (`--socks5` is the other). The relay stands up when the system refuses the origin's certificate and a host has answered for it. It exists because `AVURLAsset` asks no delegate and cannot be told about that certificate. Every other run here reaches an origin the system already trusts, which is the one case the relay deliberately does not handle.

Serve an HLS master over https with a self-signed certificate, and the two arms read:

- without the flag: `The system does not trust the origin's certificate`
- with it: `AE#495: routing <host> through the relay so the handshake runs where the evaluator is asked`

**`--socks5 HOST:PORT`** sets `EngineNetwork.proxyConfigurations` to one SOCKS5 proxy with no `matchDomains`, so every origin of the run goes through it (AE#1196). That is what a host does for a source it reaches through a tunnel of its own.

- Any SOCKS5 proxy will do, `ssh -D 1080 <host>` for one.
- With `--native-hls` the engine mounts the origin relay, because AVPlayer takes no proxy configuration. The log reads `AE#1196: routing <host> through the relay so the requests carry the host's proxy configurations`.
- With the proxy stopped, the load fails with the usual network error. No request reaches the origin.

### Audio stream switch (`--switch-audio`)

`--switch-audio <index>[@ms]` replays a host applying a viewer's language preference just after playback starts (default +20 ms, the #337 field case). The engine rebuilds the session with the new stream at `resumeAt = 0`. That is the only shape where the rebuilt session's video renderer can fill before the newly selected stream's first packet arrives.

- Pick a stream whose first packet sits late in the mux. The defect reading (before the fix) is `state=playing cur=0.00` for the whole run with a first frame on screen. The end-of-run verdict names it.
- `--audio-stats` with it re-installs the tap after the switch. The tap is bound to the software host the switch replaces, and would otherwise report silence for a session that is playing fine.
- On a software live session the switch happens in place: no rebuild. The log shows `AE#1100 live audio switched in place` with a ring and `live audio switched in place without a ring` without one. The tap re-install is then harmless.

**A replaying live origin (AE#1100).** To see whether a live session opens its source twice, put an origin in front that behaves like an HDHomeRun tuner: a `SessionID` opened again replays from where that session began. Then read the origin's request log. Measured on a 720p MPEG-2 fixture with two AC-3 tracks (`-ac:a:0 2 -ac:a:1 6`):

```bash
aetherctl play --live --dvr-window 600 --switch-audio 2@25000 --seconds 45 "http://127.0.0.1:8912/auto/v4.1?ClientID=1&SessionID=101"
aetherctl play --live --live-reopen-param SessionID --switch-audio 2@15000 --seconds 30 "<same URL>"
```

- With the ring, the switch opens nothing: one request in the origin log, `cur` runs on (23.42 to 24.36 s) and `range=` keeps its start.
- Without a ring the switch reloaded when this was measured; it now happens in place too. Without the flag the reload replayed the session (the source PTS fell from 31.05 to 18.04 s); with `--live-reopen-param SessionID` it opened `SessionID=9r1` at live (31.29 to 32.96 s).

Build a fixture with a late track by offsetting one input:

```bash
ffmpeg -f lavfi -i testsrc2=size=1280x720:rate=30:duration=40 -f lavfi -i sine=frequency=440:duration=40 -itsoffset 12 -f lavfi -i sine=frequency=660:duration=28 -map 0:v -map 1:a -map 2:a -c:v libx264 -c:a libopus late-audio.mkv
```

### Closed captions in the video

`--cc` picks the format read from captions embedded in the video, and `--subs` picks the track to show:

| Run | What it shows |
| --- | --- |
| `--cc 708 --subs eia_608` | The main caption track (id 99608): CEA-708 service 1, or CEA-608 where 708 carries no text. |
| `--cc 608 --subs eia_608` | The same track, fed by CEA-608 only. |
| `--cc both --subs eia_708` | The first CEA-708 service as its own track (id 99701). `--subs 99702` picks the second service by id. |
| `--cc both --subs eia_608` | The CEA-608 track, with the 708 tracks listed next to it. |

The main track keeps the codec name `eia_608` whichever format feeds it, so `--subs eia_608` selects it in every mode. The line `closed captions: main track fed by ...` says which format feeds it, and is logged again each time that changes. A caption track appears at its first caption text, so on a clip whose captions start late, `--subs` at t=5 can come too early: play from a point where captions are running.

### Teletext pages

`--teletext-page N` sets `LoadOptions.teletextPage` for the load. `--switch-teletext-page <page|auto>[@ms]` changes it on a channel that is already playing. The default is +20 s, deliberately long: the switch has to land after `--subs` has a teletext track showing, or the run only measures the load option it could already measure.

The engine states what the change reached: `re-decoding N channel(s)` or `no active teletext track to re-decode`. So a page that does nothing can be told apart from a page that never arrived. Real teletext needs a broadcast transport stream, and ffmpeg cannot synthesise one. The CLI check covers the wiring and the gate; the decode itself is confirmed against a live DVB channel (#364).

### Subtitle offset reach

`--subtitle-offset-reach SECONDS` sets `maximumSubtitleOffsetSeconds` before the load. `--subtitle-delay-reach` and `--subtitle-advance-reach` then override one direction each (AE#1031). The run prints `SUBTITLE offset reach later=… earlier=…`.

Every tick line then carries `bmp=<count>/<MB>`: the decoded bitmap cues `$subtitleCues` retains. Together with `--malloc-census` or the memprobe line, this is the A/B for AE#929. On a 300 s fixture with an opaque 1120x900 PGS image every 3 s:

- the default retains 41 images (165 MB),
- a declared reach of 0 or 10 keeps only the 15 s on each side, 11 images (44 MB), with the landing cue of a seek back still in the next tick.

`play` with `--subs` also prints `ONSCREEN <starts> at=<playhead>` whenever the set of cues covering the playhead changes, sampled four times a second (`-` for none). That is what a host overlay draws, and it is the observable for a landing. A `CUE` line only says a cue arrived; a cue kept across a seek, or one that arrives after its own end, never shows up as one. AE#1022 was measured this way, at reach 0 on a 150 s MKV with a 3 s PGS set every 5 s:

```bash
aetherctl play --sw --subs pgssub --subtitle-offset-reach 0 --seconds 40 \
  --seek-every 6 --seek-count 4 --seek-pattern 63,79.4,93.2,33.9 file://$PWD/film.mkv
```

Healthy reading: `ONSCREEN` names the landing set within 0.0 to 0.4 s of each landing, the same as the default reach. The defect reading (before AE#1022): no landing line, and the set from before the seek drawn over two landings.

### Bitmap cues as text (`--bitmap-text`)

`--bitmap-text` sets `LoadOptions.recognizesBitmapSubtitleText` (AE#1114). A bitmap cue first logs as `CUE #N ... [bitmap]`; once Vision has read it, the republish adds a line with the text, each line's confidence, the model and the language pin:

```
  TEXT #22 'Subtitle line 25' 1.00 level=accurate language=en at=12.40
```

Fixture: `gen_fullframe_pgs.py out.sup --text` writes readable PGS sets (the default stripes read as nothing), muxed with `-c copy` and tagged `language=eng`.

```bash
aetherctl play --subs pgssub --bitmap-text --seconds 40 file://$PWD/pgs-text.mkv
```

Healthy reading, measured with a warm Vision cache: `[SubtitleOCR] overlay text: first cue read in 0.12s`, the other 20 cues of the 60 s window read within 0.4 s, and each later cue read about 0.1 s after its `CUE` line. The first run after a fresh build waits for Vision's model (54 s here). The loop then reads the cues still due first and the ones it missed after them, as far back as `maximumSubtitleDelaySeconds` (60 s by default).

### ASS markup (`--preserve-ass-markup`)

`--preserve-ass-markup` sets `LoadOptions.preserveASSMarkup` for the load, so the cue log shows which codecs the flag reaches. An ASS track prints the raw nine-field event line (`0,0,Default,,0,0,0,,{\i1}line{\i0}`); every other text codec prints extracted text, in the same session.

Why it matters: libavcodec normalises SubRip, WebVTT and mov_text through `ff_ass_add_rect`, so all of them carry an ASS payload the engine could emit. The codec gate is the only thing between a host and nine stray header fields. This flag is the harness for AE#587, which reported the gate missing on the embedded path.

Fixture: mux an SRT and an ASS file into one container and select each in turn.

```bash
aetherctl play --preserve-ass-markup --subs eng --seconds 7 file://$PWD/ass-srt.mkv   # subrip: plain text
aetherctl play --preserve-ass-markup --subs ger --seconds 7 file://$PWD/ass-srt.mkv   # ass: raw event lines
```

### Audio shaping (`--audio-shaping`)

`--audio-shaping <spec>` sets `LoadOptions.audioShaping` for the load. `--switch-audio-shaping <spec>[@ms]` calls `setAudioShaping(_:)` mid-session (repeatable, default +20 s). A spec is `off`, or a comma list of `ch=N`, `dialogue=DB`, `night`, `gain=DB` (a plain gain: a 1:1 compressor with that makeup) `loudness=LUFS` (the loudness target, AE#1036), `lfe=DB` (the LFE level in a fold that drops it, AE#1044) and `binaural` (render surround and Atmos heights to binaural stereo for headphones).

The run prints `shaping=` next to the audio delivery, and the log names the pipeline each rebuild chose (AE#923). On an E-AC-3 5.1 source:

- `--switch-audio-shaping ch=2,dialogue=6,night@4000` moves a `streamCopy` session to `[AudioBridge] init: ... encoder=flac ... encoderChannels=2 ... AE#923 shaping ...` and `audio shaping applied`.
- `--switch-audio-shaping off@9000` takes it back to `streamCopy`.

### Audio delay (`--audio-delay`, `--switch-audio-delay`)

`--audio-delay <ms>` sets `LoadOptions.audioDelaySeconds` for the load. `--switch-audio-delay <ms>[@ms]` calls `setAudioDelay(_:)` on a session that is already playing (default +20 s, same reason as the teletext switch).

The mid-session switch is the harder case. At load the offset is just a number handed to a muxer or a renderer. Mid-session it has to reach media the session already committed under the previous value. The two routes pay for that differently: a seek on `.software`, the session-preserving reload on `.loopback`. The engine states the delivered offset, not the requested one (AE#464):

- software path: `[AudioOutput] AE#464 audio delay in effect: +200 ms (sample at 3.994s delivered at 4.194s)`
- loopback path: `[MP4SegmentMuxer] AE#464 cutting seg1+ with audio delay -150 ms`

**Ordering of presses.** `--switch-audio-delay` presses that share a delay are delivered by ONE task in argument order, with no await between them. That is what "inside one runloop turn" means below. One task per press would reorder them: a 50/100/150 series went on the wire as 100, 150, 50 (measured), so the engine delivered 50 and the harness looked like an engine defect. Presses at different delays stay ordered by time.

**What a healthy run reads.** Each drill below once exposed a defect (AE#464 rounds 2 to 5). The history, with the before readings, is in [Measurements › audio delay rounds](measurements.md#play-audio-delay-rounds-ae464).

| Drill | Healthy reading |
|---|---|
| `--paused --host-calls play` with a delay press (a host that owns transport; the rebuild a nudge raises has no such caller) | The rebuilt item reaches `#2 timeControlStatus=playing`. |
| Three presses in one runloop turn: `--switch-audio-delay 50@15000 --switch-audio-delay 100@15003 --switch-audio-delay 150@15006` | The surviving reload loads `startPos=14.90s`, `initial producer anchored at idx=3`, and cuts `seg3+`. |
| Three presses at the same delay: `--switch-audio-delay 50@15000 --switch-audio-delay 100@15000 --switch-audio-delay 150@15000` | Two loads, none superseded, two `folded into the re-anchor already in flight` lines, `cutting seg3+ with audio delay +150 ms`, and the session keeps playing. |
| `--reload-applying autoplay=false` | `#460: autoplay not applied, the session owns it` and `#460 outcome applied=[] sessionOwned=[autoplay] rebuilt=false`. No rebuild follows (no `#361 startup` line). |
| A press into a rebuild window: `--reload-applying-at 14990 --switch-audio-delay 150@15000` (`videoRoute` is `.none` there) | `set while the session is being rebuilt; the load in flight reads it from the options and delivers it`. |
| Two presses a re-anchor apart: `--switch-audio-delay 50@15000 --switch-audio-delay 100@15060` (the band is 50 to 90 ms on an M1, 300 s H.264 + AAC) | `#3 mount seek: item axis 14.90s` and `cutting seg3+`. |
| Control for the row above: `--start-position 100 --seek-every 12 --seek-count 1 --seek-pattern 0 --switch-audio-delay 50@12450` | A seek retires the parked position, so the rebuild after a real seek to 0 mounts at `0.00s`, not at 100 s. |
| `play --live` without `--dvr-window` (live-only) | `AE#464: audio delay = +150 ms stands, but this session cannot re-anchor at the playhead (state=playing, live=true); it arrives at the next seam`. With `--dvr-window 1800` the same run re-anchors and re-cuts. |

### Load-option corrections (`--reload-applying`)

`--reload-applying <key>=<value>` (repeatable, with one shared `--reload-applying-at <ms>`, default +20 s) corrects a `LoadOption` on the playing session through `reloadAtCurrentPosition(applying:)` (#460).

| Key | Value | Field |
|---|---|---|
| `header.<Name>` | header value | `httpHeaders` |
| `audio-bridge` | an `AudioBridgeMode` raw value | audio bridge mode |
| `preferred-audio` | comma list of languages | preferred audio languages |
| `decode-path` | a `DecodePath` raw value, for example `software` | `preferredDecodePath` |
| `dolby-vision` | a `DolbyVisionHandling` raw value, for example `baseLayerOnly` | `dolbyVisionHandling` |
| `untagged-color` | `standard\|hdr10\|hlg` | `untaggedVideoColor` (AE#1103), the per-title "Force HDR" switch a host offers |
| `prefer-dual-layer-dv` (alias `fel-mode`) | `true\|false` | `LoadOptions.preferDualLayerDolbyVision`, so a running session can move on or off the Profile 7 FEL route |
| `cc` | `608\|708\|both` | `embeddedClosedCaptionPreference`. With a CEA-708 track selected by `--subs eia_708`, the run shows where the selection goes once that track has no id of its own. |
| `is-live` | `true\|false` | Drives the refusal: a field that names the session must be observably refused, not observably ignored. |
| `autoplay` | `true\|false` | Drives the third answer: a field the session owns, neither refused nor applied. |

Both outcomes print, which is the pair a host's recovery ladder has to tell apart.

Pair it with a header-logging origin to read the correction from the other end. With `--header "X-Auth: stale"` at load and `--reload-applying header.X-Auth=fresh`, the origin log shows three requests carrying the stale value, then three carrying the fresh one, and the transport telemetry carries straight through the rebuild (`resumed at 10.90s from 9.90s`).

### Decode path (`--sw`, `--no-sw-escalation`)

**`play --sw`** is explained under [Software path](#software-path---sw).

`--reload-applying decode-path=software` is the same lever applied to a session that is already playing. On the 300 s H.264 fixture the run dispatches `codec=27 → native`, takes the correction at t=9.90 s, and comes back `codec=27 → software` at 10.81 s, playing. On a live load the override reaches the same routing decision. There it is the only lever: the #2 capability gate is VOD-only for H.264 / HEVC, so such a live session is never classified at all.

**Finite MPEG-TS HLS (AE#990).** On a finite MPEG-TS HLS playlist, `play --sw` takes the AE#990 route:

- the AE#154 reroute logs `AE#990: finite MPEG-TS HLS with preferredDecodePath=.software`,
- the session dispatches `codec=27 → software` off the seekable TS ingest,
- `--start-position` and `--seek-pattern` land (30.00 s and 41.29 s on a 60 s 1080i H.264 fixture with 5 reference frames, MP2 plus AC-3).

**Growing EVENT recording (AE#1249).** Serve a single-file TS (`ffmpeg ... -f hls -hls_flags single_file`) as an `EVENT` playlist that lists one more `BYTERANGE` segment every target duration and adds `EXT-X-ENDLIST` at the end. Measured on a 60 s H.264 fixture with 4 s segments and 12 s recorded at start:

- `play --sw` logs `AE#1249: growing EVENT MPEG-TS HLS`, then `[HLSVODIngest] EVENT grew` per new segment. `dur=` on the telemetry follows it (12.0, 16.0, ... 60.0), a seek to 45 s with 52 s recorded lands at 45.00, and `EVENT playlist complete` ends the session as `ended`.
- With 8 s recorded and `--start-position 5`, the playhead runs at the newest segment for 40 s, `state=playing` throughout, no failure.
- MP2 audio, with the segments scrambled for AVPlayer as described below. Plain `play` prints `#561 AVPlayer refused the media`, `ESCALATION`, the AE#1249 line and `VERDICT: OK`. A build before AE#1249 logs `#461: preferredDecodePath=.software ignored on the nativeRemoteHLS bypass` and ends in `.error` with exit 2.

The refusal half needs a native mount that fails on its media, and macOS AVPlayer plays that fixture. To get one, use an origin that serves AVFoundation (`User-Agent` containing `AppleCoreMedia`) the segments with every PES payload byte scrambled, and serves the engine's own fetcher the real ones. Plain `play` then prints `#561 AVPlayer refused the media (CoreMediaErrorDomain/-12976)`, `ESCALATION at 0.00s`, the AE#990 line and `VERDICT: OK`. A build without AE#990 (main at the time) ends in `.error` with exit 2.

**`play --no-sw-escalation`** sets `LoadOptions.escalatesToSoftwarePath = false` (AE#629). Together with the `ESCALATION` line, this is the A/B for a host's own fallback ladder. On a 40 s HEVC fixture from `Scripts/nal-overrun-fixture.py --after 20`, played with `AETHER_DISABLE_NAL_SANITIZER=1`:

- the default arm prints `ESCALATION at 12.00s duringStartup=false absorbed=CoreMediaErrorDomain/-19602 nativeItemFailed`, rebuilds on the software path and plays to the end (`VERDICT: OK`);
- the declining arm prints no escalation, goes to `.error` with `-19602` at 12.00 s and exits 2.

### Dolby Vision (`--fel`, `--assert-dv`)

**`play --fel`** sets `LoadOptions.preferDualLayerDolbyVision = true`, the opt-in to the Profile 7 FEL dual-layer route. A build without the `DualLayerDolbyVision` trait accepts and ignores it. It is off by default, as in the engine, so a plain `play` runs the route a host gets.

**`play --fel --fel-output`** also sets `LoadOptions.dualLayerRoute = .avPlayerOutput`: AVPlayer plays the base layer and the audio, and the engine composes the enhancement layer onto its frames (see [dolby-vision-fel.md](dolby-vision-fel.md#524-the-avplayer-output-route)). It needs `--fel`, and is ignored where the route is not available (a build without the trait, a MEL source).

**`--surface`** (or `--window`, the same flag) presents into a 1280x720 window, macOS only, so you can look at the picture.

**`--cycle-el <seconds>`** (at least 0.1) flips the FEL residual off and on every period, starting with the full result. The window is then an A/B of the residual on the same frames.

- It posts the current mode as a label over the picture and in the window title.
- The off phase is what a minimal enhancement layer decodes to.
- It changes only a session on the dual-layer route, so it wants `--fel` (without it `play` prints a note) and a surface to be seen on.
- It exits 64 in a build without the `DualLayerDolbyVision` trait.

**`--dv-pin <spec>`** arms the on-device consumption test in a DEBUG build of `aetherctl` with the `DualLayerDolbyVision` trait. After composition it substitutes a captured frame's Dolby Vision metadata on a duty cycle and leaves the pixels untouched. So a visible pulse can only come from the metadata.

- The spec is the grammar `dvsurvey` prints, such as `darkest:240,period:2`.
- A release build, or one without the trait, refuses the flag with exit 64.
- A spec with no capture rule is refused with exit 64.

See [dolby-vision-fel.md](dolby-vision-fel.md).

**`--assert-dv`** sets `LoadOptions.panelPresentsDolbyVision` (AE#493), the host's claim that its display presents Dolby Vision. macOS has no per-mode display capability API, so a Mac run reports a Dolby Vision source as `effective-format=hdr10` at load, even though AVFoundation applies its RPU. At `readyToPlay` the published `videoFormat` moves to `dolbyVision` for any Profile 5, 8.1 or 7 the engine served with its record (AE#515, Sodalite#268). The flag sets that label from the start and moves the tvOS criteria request.

- It does not change the packaging of a Profile 5 / 8.1 / 8.4 source. Those carry their `dvcC` and `SUPPLEMENTAL-CODECS` on every display since 6.72.0 / 6.73.0.
- Profile 7 and AV1 Dolby Vision are still gated on it.
- A wrong claim costs one in-place media-playlist fallback, not the item.

### Upscaling (`--upscale`)

`--upscale` opts in to upscaling sub-1080p SDR video to the display (`LoadOptions.upscalesLowResolutionVideo`, #846). It logs one `[Upscale]` line, and an `UPSCALE` line once the first frame is upscaled.

`--line-art` runs the line-art scaler instead (`LoadOptions.upscaleScaler = .lineArt`, AE#1039) and implies `--upscale`. It also takes 1080p and 10-bit SDR. The `UPSCALE` line then ends in `scaler=lineArt lineArt=<mode>,<size>`, and the `[Upscale] timing` lines show the chain's GPU time under `metal`.

`--line-art-preset MODE[,SIZE]` picks the Anime4K mode and network size (`LoadOptions.lineArt`, AE#1317) and implies `--line-art`. A rung that overruns steps down, which the `UPSCALE` line shows with the new rung and `degraded`.

`--upscale-fullhd` opts in to Lanczos-3 for SDR 1080p sources (`LoadOptions.upscalesFullHDVideo`). It combines with `--upscale`; the source's size picks the scaler. The `UPSCALE` line then ends in `scaler=lanczos`.

`--ewa-lanczos ewa_lanczos` runs those Lanczos plans as EWA Lanczos (`LoadOptions.ewaLanczos`); `--ewa-lanczos ewa_lanczos4sharpest,antiring=0.5,sigmoid` sets all three settings. The `UPSCALE` line then ends in `scaler=lanczos ewa=ewa_lanczos`.

### Tone map (`--tone-map`)

`--tone-map <nits>` opts in to the picture processing with that target peak (`LoadOptions.videoProcessing`, #957). It logs one `[VideoProcessing]` line, and a `PROCESSING toneMap <source> nit (<mastering|maxCLL>) -> <target> nit` line once the first frame is processed, again with `disabled: <reason>` if it switches itself off. The stage needs macOS 26; before that the line says `not taken (needs OS 26)`.

### Dropped audio (`--drop-audio`)

`--drop-audio` forces every audio pipeline to fail, so the AE#462 video-only drop can be observed without a source this build has no decoder for. The loopback cascade skips both the stream-copy probe and the bridge, and `SoftwarePlaybackHost` refuses its decoder open.

The run then prints `audio delivery=droppedNoPipeline pipeline=none`, the pair a host reads (the typed fact plus the human label). Without the flag the same source prints `delivery=streamCopy` / `bridged` / `decoded`. The flag is loud in the log on purpose, in both the CLI line and the engine's own, because a forced classification read as a real one would be worse than no harness.

### Deinterlace field rate

`--deinterlace-field-rate field|frame` sets `LoadOptions.deinterlaceFieldRate` (AE#492). `send_field`, the default, emits one output frame per FIELD, so a 29.97i source hands the layer 59.94 frames per second against 23.976 for a progressive one. That factor skews every per-seek counter taken across the two. This flag is the only way to remove it: same file, same seeks, half the output rate, nothing else changed.

Measured on a 480i fixture through the hardware chain, four runs per arm: 59.9 fps and 17.47 drops/s at `field`, against 30.0 fps and 7.49 at `frame`. That is 0.291 against 0.250 per frame delivered, with the progressive arm at 0.254.

Nothing binds a render surface in a CLI run, so the absolute drop level belongs to the harness. Only the ratio between arms is a measurement.

### Inverse telecine (#853)

`--inverse-telecine auto|off|force` sets `LoadOptions.inverseTelecine`. On a hard-telecined NTSC source the load logs its decision before the `[AetherEngine] load` line, and that line's `rate=` is the rate asked of the display:

```
[Deinterlace] inverse telecine on: film, progressive 100% of 60 decided frames, cadence 100%, 61 frames in 155 ms, 155 ms with the rewind (#853)
[AetherEngine] load url=... rate=23.976
[Deinterlace] engaged [hardware]: 720x480 pixFmt=0 (format=nv12,hwupload,fieldmatch_videotoolbox=order=auto:combmatch=full,decimate_videotoolbox,bwdif_videotoolbox=mode=send_frame:parity=auto:deint=interlaced) outTB=1001/48000 built in 5.8ms
```

A second line carries the numbers behind the verdict (AE#1348), under `force` too, where the first one reads `inverse telecine forced, the sample says ...`:

```
[Deinterlace] inverse telecine evidence: 60/60 progressive, 10 cadence hits in 11 moving cycles, every frame moved in 0; cycles of 5 [- 2:0.01 2:0.02 2:0.01 ...]; cycles of 6 [- 1:0.01 5:0.32 4:0.00 ...] (AE#1348)
```

- Each entry is one cycle: the position of its lowest frame-to-frame difference, then that difference divided by the next lowest. `-` is a cycle without motion, or the first one, which has no frame before it.
- 3:2 film shows one position and ratios near 0 in the cycles of 5. 25p film on 29.97i shows that in the cycles of 6, while its cycles of 5 count upwards. Interlaced video shows changing positions and ratios near 1 in both.

That is the GPU cadence (#1108). When it cannot run (see [formats › Inverse telecine](formats.md#inverse-telecine)), `fieldmatch` and `decimate` sit before `format=nv12,hwupload` on the CPU instead, and a build failure logs a line saying so.

Every 240 source frames a `[Deinterlace] timing` line follows (AE#1112). Under inverse telecine it reads `240 frames in, 192 out` and an output interval of 41.7 ms; the fields are explained in [architecture-software › Deinterlace timing log](architecture-software.md#deinterlace-timing-log-ae1112).

With `--frame-times` the output reads `ft=24` a second and the `[SWDiag]` lines `dpts=41.7/41.7`; the deinterlacer alone reads `ft=60` at field rate. The sample's cost to the first frame over a throttled origin is in [measurements › Inverse telecine](measurements.md#inverse-telecine-853).

### Frame times (`--frame-times`, `--present-times`)

**`--frame-times`** installs the #311 software frame-time observer BEFORE `load()` (the documented usage: the engine re-arms each new host with it) and reads `softwarePresentationTimebase`. Each tick appends:

| Field | Meaning |
|---|---|
| `ft` | Frames reported since the last tick. |
| `ftLast` | Newest reported presentation time. |
| `ftGen` | Renderer flush generation (a seek moves it). |
| `ooo` | Reports that arrived out of presentation order. These are reported after the reorder buffer, so it must stay 0. This is the API's own claim under test. |
| `tb` | The timebase read at the same instant. Its closeness to `ftLast` is the point: both are on the source axis with nothing to convert between them. |

On the native path the same flag installs `setNativeVideoFrameTimeObserver` and appends `nft`, the frames reported since the last tick, and `nftHit`, whether a table that keeps only the newest epoch holds the frame at the item clock. The run ends with `native frame times: held=<n> clockReadsWithAFrame=<hits>/<reads>`. With `--host-calls stopreopen@N` that shows whether reused segments report their frames (AE#1319).

**`--present-times`** counts what actually reached the screen on the NATIVE path. `--frame-times` reads the software renderer's own reports; the native path has no frame observable of its own. Without this flag, a judder report on the AVPlayer route can only be argued from `AVPlayerItemTrack.currentVideoFrameRate`. AVFoundation documents that as an estimate, not a frame count, and it reads 0 in a CLI run, where nothing binds a render surface.

- It attaches an `AVPlayerItemVideoOutput` to the engine's own item and counts DISTINCT presentation times.
- Each tick appends `pres` (frames presented since the last tick).
- The run closes with `presented frames: total=N perSecond min/median/max=.. largestGap=Ss at Ts`.
- `largestGap` is the field that earns the flag. It separates "the picture is late" from "only the random access points survive": a 29.97 fps session presenting nothing but its container keys shows a gap of one GOP, not one frame.
- Seeks are bracketed out of the gap accounting. That has to happen around the call, not after it: the landing frame arrives before `seek(to:)` returns, and otherwise the seek jump shows as the session's largest gap on every run.
- Attaching an output gives AVPlayer a pixel-buffer consumer it would not otherwise have, so a run with the flag is not byte-for-byte the run without it. It is the same decode path either way. `--picture-probe` attaches a second one if both are on.

### Source shapes

**`--sequential-origin`** declares `LoadOptions.sequentialOrigin`: the IPTV timeshift / catch-up shape whose `206` answers are fabricated (#346).

- The reader makes one long-lived unranged GET, no ranged probes and no tail read.
- A seek lands only inside the resident span that reaches the producer's frontier; every other target is rejected (AE#958).
- On VOD it needs `--declared-duration S`, which fills `LoadOptions.declaredDurationSeconds`. The duration estimate normally comes from the tail read, which this shape skips.

**`--iframes`** sets `LoadOptions.serveIFramePlaylist` (AE#682). `serve --iframes` only lists the rendition; `play` also runs the 1 Hz still ladder that reads into it. The log says `[StillLadder] reading through the I-frame rendition`. To see the effect, add `--served-url`, wait about 25 s, and `curl` `iframe<N>.mp4` next to the printed URL. An index near the playhead is answered from the cache in about a millisecond, one far from it pays the read (and for HDR the tone map). The window reads back to back once the ladder starts at 15 s, so 30 segments either way take a few seconds, not two minutes.

**`--skip-attachments`** sets `LoadOptions.skipsContainerAttachments` (AE#956). A Matroska source then opens without reading its attached files (the fonts of its ASS subtitles). The observable is the open itself. Against a throttled origin and an MKV that carries fonts, the time to the first `[AetherEngine]` load line drops by the fonts' transfer time, and the `[AVIOReader]` byte counts drop by their size.

**`--attachments-at-open`** sets `LoadOptions.readsContainerAttachmentsAtOpen` (AE#1129), the read of the Matroska attachments at open that the default moved behind the first frame. `play` prints `FONTS count=<n> bytes=<b> t+<s>` when `fontAttachments` fills, on the same load clock as `FIRSTFRAME`, so one run each way shows both sides of the trade: the first frame moves earlier by the fonts' transfer time, and the fonts land later by about the same amount.

**`--attachments-at-first-frame`** sets `LoadOptions.readsContainerAttachmentsAtFirstFrame` (AE#1202): the side read starts right after the first frame instead of waiting for 15 s of buffer. Compare the `FONTS ... t+` line against `FIRSTFRAME` with and without it.

`play` also prints `ATTACHMENTS <state> t+<s>` on every change of `$attachmentReadState` (AE#1226), on the same clock, so a file without fonts shows `finished(fonts: 0, bytes: 0)` where no `FONTS` line comes.

**`--held-connection`** declares `LoadOptions.heldSourceConnection` (#377). The reader asks the origin once and pulls the whole file over that connection, instead of ending at the window high water and asking again every drain cycle.

- The observable is the range count, in the origin's own log or in the `[AVIOReader] pump conn start ... held` lines. Against an origin that refuses in windows, the point is that there is no second ask to refuse.
- Run two shapes deliberately, because the flag has to survive both: a long uninterrupted read, and a PAUSE. A pause must end the connection after five seconds and cost exactly one re-request at the frontier when playback resumes.
- On a finite HEVC-in-MPEG-TS HLS VOD (the AE#268 ingest) the same flag puts the playlist and every segment on one persistent HTTP/1.1 connection (AE#732). The observable is the `[HLSVODIngest] AE#732 connection ... open` and `... closed after N requests reason=...` lines, one pair per connection.
- A seek mid-body logs `draining abandoned body, <received>/<expected> bytes` and then `drained, kept for the next request`, or closes with `abandoned mid-body`.
- A stalled body ends the session with `body stalled, no bytes for 30 s after ...`.
- The engine's own repositions onto segment 0 right after the open still cost one connection each.
- Slow-origin case: serve 11 MB HEVC-in-TS segments from a keep-alive origin at 200 KB/s shared across its connections. Each segment then takes about 58 s, longer than the 45 s cap a whole exchange had before #732.

**`--no-progressive-segments`** turns off `LoadOptions.progressiveSegmentDelivery`, which is on by default since AE#1129. Each VOD segment is then served only once it is cut. Run both arms against a throttled origin and compare the `FIRSTFRAME` and first `PHASE playing` times. The session log shows `serving while it is written` for every segment that went out progressively. On a local or fast source the segments are cut before AVPlayer asks, and the two runs look the same.

Measured for AE#1129 on a Mac: HEVC Main 10 1440x1080 with FLAC at 8 Mbit/s, first keyframes at 0 and 10.677 s, behind a 25 Mbit/s origin with 150 ms per request. Off, the first frame came at 5.8 s and playback at 5.8 s. On, they came at 1.9 s and 2.8 s. Three runs per arm, all within 0.2 s.

**`--forward-buffer-segments 2700 --session-cache-mb N`** turns on the whole-source prefetch, which is what leaves a resident band behind a resume. Rewinding before the resume point is the AE#1109 repro: serve the file over HTTP, then

```bash
aetherctl play --seconds 70 --start-position 300 --forward-buffer-segments 2700 --session-cache-mb 8192 \
  --seek-every 30 --seek-count 1 --seek-pattern 0 http://127.0.0.1:8899/film.mkv
```

The file has to be much larger than the reader's 32 MB range window, or the window pulls the tail behind the park anyway and both arms read the same (a 48 MB fixture did). Read `origin=` on the tick lines after the seek. It has to stop climbing once the stretch below the resume point is in, and the log has to show `AE#1109 seg-N...seg-M are resident`. Add `--picture-probe` on the timecode fixtures to check the seam where the new run meets the kept one.

**`--max-concurrent-requests N`** sets `LoadOptions.maxConcurrentSourceRequests` (#377): the most requests the reader may have open against the origin at once, across every path it fetches on. `1` also switches off the speculative parallel paths, which is the shape of a connection-metered CDN. Count the requests in the origin's own log, or read the `[AVIOReader]` connection lines, with and without the flag.

**`--prewarm` / `--prewarm-bytes N`** (AE#551) warm the source before the load, the way a host warms the next episode. They print what was retained and how long it took. Bare `--prewarm` takes the engine's default budget (8 MB).

**`--prewarm-start`** also warms the bytes at `--start-position`, the way a host warms a film the viewer will resume. Compare it with `--prewarm` on the same position to see what the resumed start saves.

The load that follows adopts those bytes: its reads inside the warm head cost no request, and its data connection starts at the warm frontier instead of byte zero.

Measure it against a REAL origin. On loopback the round trip it removes costs nothing to begin with; the #281 tail prefetch was built on exactly that trap.

### Native decoded-output diagnostics

`--native-video-frame-diagnostics` enables the opt-in SDR native-loopback decoded-output observer from `LoadOptions.nativeVideoFrameDiagnostics`. It logs progress, output gaps and observation delays. It does not suppress the player layer, and it does not claim physical display proof.

`play --native-video-frame-recovery` separately enables bounded SDR native decoded-output repair. It is off by default and is not turned on by enabling diagnostics. See [diagnostics](api.md#diagnostics).

### Picture probe (`--picture-probe`)

`--picture-probe` attaches an `AVPlayerItemVideoOutput` to the running item and decodes the source time out of the picture itself. It is the only check of where AVPlayer actually PUT a frame. Every other observable (`#260` frame times, `prodShift` / `hostShift`) describes what the engine WROTE. Each tick appends:

| Field | Meaning |
|---|---|
| `pic` | Source seconds decoded from the frame. |
| `picItem` | AVPlayer's own `itemTimeForDisplay` for that frame. |
| `axisErr` | Their difference. 0 on an honest axis. |
| `capErr` | The error a host placing a cue at `sourceTime` would make. |
| `capFr` | `capErr` in frames. |

**Fixtures.** It needs a fixture whose picture states its own frame number, which `Scripts/timecode-fixture.sh` writes. Against anything else it prints `pic=none` or nonsense. `pic=none` is also the normal reading before the first frame and during a stall, so it is not reported as a zero.

**`--picture-origin S`** (AE#534) tells it where the SOURCE's timeline starts, for a container whose timeline does not start at zero.

The picture states a frame index, which an `-output_ts_offset` remux does not move. `sourceTime`, though, is on the container's own axis. So on a 600 s twin, `capErr` reads about `-599.942` while everything works correctly; the honest value is `+0.017`. `axisErr` needs no such lift, since both of its terms are on the item axis.

Measured on the pair `tc-cues-lie.mkv` and `tc-cues-lie-600.mkv` at `--start-position 53`: both read `capErr +0.017` and `axisErr -9.000` once the origin is given, and the twin reads `-599.942` without it.

Build the twin with `Scripts/timecode-fixture.sh <dir> 600`, which writes an offset copy of each fixture. When the run also needs a lying Cues table (the Matroska seek index), ORDER matters: offset first, inject after. A matroska remux regenerates Cues from the real keyframes and would undo the lie.

**Resolution.** The two errors do NOT have the same resolution, which is why `capFr` is printed.

- `axisErr` differences two frame-grid values read out of one `copyPixelBuffer` call. It is a whole number of frames, and every digit of it is a reading.
- `capErr` differences that same grid value against the engine's continuous clock. Below one frame it carries the sub-frame phase of the sampling instant: `capFr=+0.40` is the same frame, `capFr=+1.80` is not.
- Two runs whose `capErr` differs by less than a frame have not been shown to differ.
- Read the verdict per axis in `capFr`, whole frames. A single tick carries up to two frames of the probe's own quantisation. A mean of `|capErr|` over ticks does NOT buy resolution below that quantum; it averages the sampling phase (AE#418 round 11).

**Lines the engine prints about placement** (native path, AE#418 and AE#481). Read them next to `axisErr`:

| Line | Meaning |
|---|---|
| `#418 segN placement confirmed` | The measured base matches the axis (residual under a millisecond). `(Xs after its keyframe)` after the held start means the run's audio starts that much late (AE#1211), `(Xs before its keyframe)` that it opens on an open GOP's leading pictures (AE#1319). The reading took either off. |
| `#418 segN placed on base Xs, not Ys (... residual Zs)` | AVPlayer placed the segment elsewhere; the session now maps with the measured base. |
| `#418 segN opened no run of its own to measure` | No reading was possible for this segment. `but AVPlayer holds those bytes` means the only run it found opens at the seek target, which says nothing about the placement (AE#1247), so the composed axis stays. |
| `#418 segN superseded before it was measured` | A later placement replaced it first. |
| `#418 segN sat Xs below the axis it composed on, not Ys; the next composition starts there` | The measured distance below the axis moved. |
| `#481 the run holding the landing at item Xs (AVPlayer holds it from Ys) opens with segN ...` | A seek landing reads the axis its run carries. |

Every `#418` verdict line ends in one of three clauses: `taught the distance Xs` (the reading moved it), `taught the standing distance Xs again` (it agreed), or `taught nothing, read off a rebuilt timeline; the distance stays Xs` (an axis correction that leaves the distance alone).

A placement test needs a fixture with B-frames: `Scripts/timecode-fixture.sh` writes `tc-bframes.mkv` for that, because `-preset ultrafast` clips have none. How these rules were found, round by round, is in [Measurements › Picture probe and segment placement](measurements.md#picture-probe-and-segment-placement-ae418-ae481).

### Resume landing (AE#724)

A run with `--start-position` and nothing else that repositions (no `--seek-every`, no host calls besides `play`, no audio switch) is also judged on where the resume LANDS. A clock that reads more than a second behind the anchor in the first three ticks exits 2 with `VERDICT: resume clock fell behind its anchor`.

The plain clock-advances check cannot see this case, because the session keeps advancing, only from the wrong place. A resume on a long-GOP source repositions to the keyframe before its target. Its first decoded audio sample therefore arrives up to a GOP early, and the clock must not move back onto that sample (AE#724). Ten-second GOPs exercise it; two-second ones do not:

```bash
ffmpeg -f lavfi -i testsrc2=size=320x180:rate=24 -f lavfi -i sine=frequency=440:sample_rate=48000 \
  -t 30 -c:v libx264 -preset ultrafast -g 240 -keyint_min 240 -sc_threshold 0 -c:a aac gop240.mp4
aetherctl play --sw --start-position 17.3 --seconds 5 file://$PWD/gop240.mp4
aetherctl play --sw --paused --host-calls play --start-position 17.3 --seconds 5 file://$PWD/gop240.mp4
```

A healthy run reads `cur=18.2` at the first tick and prints no `clock re-anchored to first sample` line.

`--paused` alone (no `play`) is not judged, but its ticks are the observable for the second half of the same report: a paused resume reads `cur=17.30`, the anchor, until play. The before readings are in [Measurements › resume landing](measurements.md#play-resume-landing-ae724).

### Memory census (`--malloc-census`)

`--malloc-census` turns on the large-allocation census (`AetherEngine.setLargeAllocationCensusEnabled`) for the run. Use it to trace a footprint that grows where the segment budget says it should not.

Besides the 30 s sample it arms a jump trigger, because the 30 s memprobe cannot catch a failure that completes inside one sample (every kill on #220 had that shape). A counter polled at `--census-hz N` runs the zone walk once it climbs `--census-threshold-mb N` above its running high-water. Both flags do nothing without `--malloc-census`.

### Audio stats (`--audio-stats`)

`--audio-stats` installs the engine audio tap and watches the decoded PCM itself:

- an `AGAP` line for every source-PTS discontinuity > 2 ms between consecutive buffers;
- per second, appended to the telemetry: `alead` (last decoded audio PTS minus the synchronizer clock) and `abufs` (buffers delivered).

`alead` is the audio renderer's safety margin. On the SW live path the look-ahead pump holds it near `AudioLookaheadPolicy.targetLeadSeconds`. A collapse toward zero means the source or the feeder cannot keep real time. This is how the #107 audio-chopping report was diagnosed.

### Video frame tap (`--frame-tap`)

`--frame-tap` installs the video frame tap (AE#1383) after the load and prints one line per second:

```
FRAMETAP n=20 total=54 64x36 rgb=33/27/17 pts=2.625 lag=-0.017 state=active
```

- `n` is the number of frames in the last second, `rgb` the mean colour of the newest one.
- `lag` is `sourceTime` minus the frame's time when it arrived. `sourceTime` is published about ten times a second, less often on the software path, so a few hundredths to a quarter second below zero is that step and not an early frame.
- `state` is `videoFrameTapState`. A native Dolby Vision title reads `suspended(...dolbyVision)` with `n=0`.

### Recording (`--record`)

`--record <path>` records the live source to a file (AE#560). It uses the connection the session already holds and calls the same `AetherEngine.startRecording(to:)` a host calls.

The output is MPEG-TS, a stream copy of the SOURCE packets taken before any audio bridging. So a bridged channel plays as FLAC and records as its original TrueHD or DTS. This arm proves the tap sits on the right side of the bridge:

```bash
aetherctl play --live --live-ingest --seconds 60 --record /tmp/rec.ts <master.m3u8>
ffprobe -v error -show_streams -select_streams a /tmp/rec.ts | grep codec_name   # NOT flac
```

Only `.loopback` and `.software` can record. On the remote-HLS bypass AVFoundation holds the source connection and the engine never sees a byte. The run then prints `RECORD refused: unsupportedRoute(remoteBypass)` and exits 3 instead of producing an empty file.

**Recording from behind the playhead (`--record-behind N`, AE#1257).** The run plays `N + 5` seconds, then calls `startRecording(to:from: currentTime - N)` and prints `RECORD started from=<s> (currentTime <s>)`. Against a `testsrc` fixture the counter in the first frame says where the file starts, and the video dts must rise in one step per frame across the seam between the replayed and the live part:

```bash
ffmpeg -f lavfi -i testsrc=size=1280x720:rate=25 -f lavfi -i sine=frequency=440 -t 600 \
  -c:v libx264 -preset ultrafast -g 50 -sc_threshold 0 -pix_fmt yuv420p -c:a aac -f mpegts in.ts
ffmpeg -i in.ts -c copy -f hls -hls_time 4 -hls_list_size 0 -hls_flags independent_segments \
  -hls_segment_filename segs/seg%d.ts out.m3u8
aetherctl hlsfixture --segments-dir segs --port 8131 &
sleep 30
aetherctl play --live --seconds 30 --record /tmp/rec.ts --record-behind 20 http://127.0.0.1:8131/media.m3u8
ffmpeg -i /tmp/rec.ts -frames:v 1 first.png        # the counter shows the keyframe at or before `from`
ffprobe -v error -select_streams v -show_entries packet=dts -of csv=p=0 /tmp/rec.ts \
  | awk 'NR>1 && $1-p!=3600 {bad++} {p=$1} END {print bad+0, "steps off"}'
```

Measured on both routes (add `--sw` for the software one). The first frame showed the keyframe right before `from`, and 0 steps were off.

A requested recording that produces no bytes, or that ends `.failed`, is also exit 3. So a capability the flag asked for and did not get fails the run, instead of hiding in a green run's log.

A truncated MPEG-TS stays playable, so the kill case is a real arm:

```bash
aetherctl play --live --live-ingest --seconds 120 --record /tmp/killed.ts <master.m3u8> &
sleep 30; kill -9 %1
ffprobe -v error -show_format /tmp/killed.ts    # readable, duration near 30 s
```

## swdecode

Opens `SoftwareVideoDecoder` for the source's video stream, feeds it packets, and reports counters plus first-frame metadata: pixel format, dimensions, and `firstFrameColor` (the colour tags the picture reaches the display layer with, AE#654).

It tests the SW decode path end to end without a render layer. Useful for legacy codecs (MPEG-4 Part 2, MPEG-2, VC-1), and for AV1 / VP9 on platforms where the native AVPlayer path does not accept them.

**Usage:** `aetherctl swdecode [--frames N] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--frames N` | Most packets to read / frames to wait for. | 100 |

The verdict tells three outcomes apart:

| Verdict | Likely cause |
|---|---|
| Decoder open failed | FFmpegBuild gate, or malformed extradata. |
| Decoder opened but no frames produced | Pixel-format conversion, or no IDR in the window. |
| SW decode end-to-end healthy | If real playback still hangs, the failure is downstream: `SoftwarePlaybackHost` frame enqueue, display-layer attach, or audio-clock sync. |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | SW decode end-to-end healthy. |
| 1 | Probe error. |
| 2 | Decoder open failed. |
| 3 | Decoder opened but no frames produced. |

Backed by the public static API `AetherEngine.swDecodeProbe(url:maxPackets:options:)`, which returns `SoftwareDecodeProbeResult`. Hosts can use the same probe in their own diagnostic overlays.

## seektest

Drives a real AVPlayer (native loopback-HLS path) through a burst of rapid seeks (AetherEngine#35). It reports the producer-restart coalescing behavior, the longest "wedge" (state `.playing` but the clock frozen), and the final settle accuracy. Needs `> 30 s` of seekable VOD.

**Usage:** `aetherctl seektest [--seeks N] [--gap-ms N] [--settle N] [--throttle-kbps N] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--seeks N` | Seeks in the burst. | 40 |
| `--gap-ms N` | Gap between seeks. | 60 |
| `--settle N` | Seconds to settle after the burst. | 5.0 |
| `--throttle-kbps N` | Forces rebuffers during the burst. See [Shared flags](#shared-flags). | no cap |

**Clock bounce and `isSeeking`.** A concurrent sampler checks the seek clock-bounce / `isSeeking` signal (AetherEngine#37 / #38). A single backward seek must not bounce the clock back through the pre-seek position, and `isSeeking` must span the real landing.

**The seek event ledger.** The run ends with a `#38 SEEK EVENT LEDGER`:

- every `.began` must reach a terminal event (an unpaired one is a stranded in-flight window);
- `.stalled` seeks are listed with any late `.landed` that followed them;
- **seek latency** is printed per seek (`.began` to its first terminal event) with min / median / max. Read an A/B about the cost of work ON the seek path off this. Quote the median and the max, never a mean, because the tail belongs to the source, not to the change under test.

The burst is serialised, so every seek here ends before the next is issued. To put a seek on top of an unsettled one, use `play --seek-every 1 --seek-count N` against an origin below media rate: `phase=seeking` then holds across the run and the ledger shows supersedes.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | No check failed. The restart tallies are informational (for comparing two builds) and never fail a run. |
| 1 | The load failed, or the source is 30 s or shorter. Also any `<-- FAIL` line from the `#37` bounce, the `#38` `isSeeking` window, the `#38` event pair or the unpaired-`began` ledger, and a `#65` block ending in `PRODUCER WEDGE (UNRECOVERED)`. The final `VERDICT` line names them. |

**Parks versus wedges (the `#65` block).** It separates two parks that look alike in a log and mean opposite things (AE#528):

- A park whose `PARK` line reads `stuck=0s` is backpressure behind a consumer that is still declaring fetch targets. That is what a viewer scrubbing backwards through resident content looks like, and the wedge breaker correctly stays quiet.
- `stuck=` counts seconds since the consumer last declared a target. `idle=` counts only those in which it did not render either. The breaker trips on `idle=` (AE#649).
- A park that reads `(consumer quiet, still playing)` with `stuck=` climbing and `idle=0s` is AVPlayer playing out a deep forward buffer between fetch bursts. A cellular iPhone does that for up to a minute at a time, and it does not trip the breaker either.
- When every park of the run logged `idle=0s`, the run says `PARKED BEHIND A LIVE CONSUMER (not a wedge)`.
- A wedge is a park whose `idle=` climbs. That one still breaks and re-anchors.

## extract

Opens a `FrameExtractor` against the source and pulls a still frame. The first frame is written to `aetherctl-extract-<mode>.png` in aetherctl's private per-user temporary directory (the path is printed).

**Usage:** `aetherctl extract [--at <sec>] [--preview|--snapshot] [--width <px>] [--loops <n>] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--at <sec>` | Seek position. | 60.0 |
| `--width <px>` | Max output width in thumbnail and preview mode. | 320 |
| `--preview` | Frame-accurate decode, downscaled to `--width`. | off |
| `--snapshot` | Frame-accurate decode at full resolution. | off |
| `--loops <n>` | Repeats the extraction, cycling through eight positions. | 1 |

Thumbnail mode (the default) snaps to the nearest keyframe and downscales to `--width`. `--preview` and `--snapshot` are mutually exclusive. `--loops` pairs with `leaks --atExit` to check that the decode-context teardown is clean:

```bash
swift run aetherctl extract --at 612 --snapshot <url>          # frame-accurate still
swift run aetherctl extract --at 612 --preview --width 480 <url> # accurate downscaled preview
swift run aetherctl extract --width 480 <url>                  # keyframe thumbnail
leaks --atExit -- .build/debug/aetherctl extract --loops 8 <url>   # leak sweep
```

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | At least one still was produced. |
| 1 | None was. |

## scrubpreview

Tests scrub previews. By default it covers Dolby Vision Profile 5 / 10.0 sources, whose previews the compositor draws in a view. With `--stills` it covers any source.

The default mode needs a build WITHOUT the `DolbyVisionStillReshaping` trait, which is on by default: `swift run --disable-default-traits aetherctl scrubpreview …`. With the trait such a source serves reshaped stills instead of drawing in a view, so the default mode fails with exit 1; use `--stills` there.

**Usage:** `aetherctl scrubpreview [--warm S] [--at s1,s2,...] [--keep DIR] [--throttle-kbps N] [--stills [--max-concurrent-requests N] [--forward-buffer-segments N] [--inverse-telecine auto|off|force]] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--warm S` | Seconds to play before asking. | 4 |
| `--at s1,s2,...` | Positions to ask for. | `2,5,30,50,65` |
| `--keep DIR` | Copies the session's preview files out before teardown. | off |
| `--throttle-kbps N` | Keeps the producer close to the playhead. See [Shared flags](#shared-flags). | no cap |
| `--stills` | Asks `scrubPreviewFrame` instead, for any source. | off |
| `--max-concurrent-requests N` | Only with `--stills`. See [Shared flags](#shared-flags). | engine default |
| `--forward-buffer-segments N` | Passes through to `LoadOptions`. Only with `--stills`. | engine default |
| `--inverse-telecine auto\|off\|force` | `LoadOptions.inverseTelecine` for the playing session, only with `--stills`. The stills themselves always come off the plain deinterlacer (#853). | `auto` |

**Default mode.** Loads the source on the native path, plays it for `--warm` seconds, then asks `showScrubPreview(atSeconds:in:)` for each position. For each it prints whether a picture came, how long it took, the span it stands for, and whether the position was resident.

- A position inside the resident window is cut from the segment cache.
- A position outside it is read off the source as the keyframe that opens its plan segment.
- So `--throttle-kbps N` lets one run cover both.
- With `--keep DIR`, `seg<N>-*.mp4` came from the cache and `plan<N>-*.mp4` from the source. Compare them with `ffprobe -show_data_hash` against the source's own keyframes for a byte-for-byte check.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Every position showed a picture. |
| 1 | The load failed, or the source does not draw its previews in a view (`FAIL: this source does not draw its previews in a view`). |
| 2 | At least one position showed none. |

```bash
swift run --disable-default-traits aetherctl scrubpreview --throttle-kbps 20000 --at 2,30,50,65 --keep /tmp/previews <p5-source>
```

**`--stills` mode.** Asks `scrubPreviewFrame` and prints, for each position, whether it was resident, the `actualSeconds` of the still, and the span it names. A position outside the resident window is answered by the keyframe still ladder, so warm long enough for it: 15 s grace, then one rung every 2 s while the origin is idle. `--max-concurrent-requests 1` is the one-connection plan the ladder exists for. Put a Range-logging origin in front and read it alongside: every rung must arrive with nothing else in flight.

```bash
swift run aetherctl scrubpreview --stills --max-concurrent-requests 1 --warm 75 --at 20,300,610,1150 http://127.0.0.1:8931/movie.mkv
```

## dualsubs

Activates two subtitle tracks at once on one source (primary + secondary) and prints both cue lists. It exercises the dual / bilingual subtitle path.

**Usage:** `aetherctl dualsubs <file> --primary <streamIndex> --secondary <streamIndex> [--seek <seconds>]`

| Flag | Meaning | Default |
|---|---|---|
| `--primary <streamIndex>` | Primary subtitle track. | required |
| `--secondary <streamIndex>` | Secondary subtitle track. | required |
| `--seek <seconds>` | Jumps first, so you can confirm both channels re-resolve after a seek. | no seek |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | `VERDICT: dualsubs PASS`: both channels emitted cues. |
| 1 | The engine or the load failed, the session did not reach `.playing` within 15 s, or a channel emitted no cues. |

## audio

Plays a source through the audio-only pipeline (`LoadOptions.audioOnly`) and reports which host took it: bare AVPlayer, or the FFmpeg renderer path. It exercises the same dispatch a music host sees.

**Usage:** `aetherctl audio [--seconds N] [--gain DB] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--seconds N` | Run length. See [Shared flags](#shared-flags). | 10 |
| `--gain DB` | Sets `LoadOptions.normalizationGainDB` and prints `normalizationGainReport` before stopping, e.g. `requested=+8.0 applied=+8.0 host=AVPlayer stage=tap limiter=3.3 dB 97.2%`. | off |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | The clock advanced on the audio host. |
| 1 | The load failed, the wrong backend took it, the clock stayed silent, or the engine left `.playing` early. |

## audiotap

Verifies the PCM audio tap (#95) across the stream-copy, bridge and software audio paths.

**Usage:** `aetherctl audiotap [--duration S] [--out PATH.wav] [--remote | --software] [--dialogue] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--duration S` | Seconds of audio to decode. | 30 |
| `--out PATH.wav` | Output path. | `audiotap.wav` in aetherctl's private per-user temporary directory |
| `--remote` | Drives the remote-HLS delivery path. | off (loopback) |
| `--software` | Drives the SW sink through a real session. | off |
| `--dialogue` | Installs the tap with `channels: .dialogue` (#908). | off |

**Default (loopback).** Brings up the loopback session headless and decodes the audio tap as fast as segments are produced. It writes mono Float32 48 kHz WAV and prints buffer count, PCM seconds, discontinuity count, and the covered `sourceTime` span. A clean run reports exactly one discontinuity (the install itself).

**`--remote`** drives the remote-HLS delivery path instead: direct AVPlayer ingest of an HLS URL, no loopback. That covers rendition / variant resolution, segment fetch + decrypt, and playhead-follow decode.

**`--software`** drives the third delivery path, the SW sink (`AudioTapPCMConverter`). The other two modes cannot reach it: they drive their readers directly, while the sink only exists inside a real session. So this mode:

1. loads the source through the whole engine,
2. fails if it did not route to the software host,
3. installs the tap through the public `installAudioTap()`, and plays.

The sink then runs exactly as it does in a host.

- It is bound to the wall clock (the SW host decodes in real time).
- It reports `peak` next to the buffer count, because the two ways this path fails otherwise look identical in a report. **Exit 3 covers both no buffers at all and buffers of digital silence**, which a consumer cannot tell from a muted source.
- Why it matters: [Measurements › audiotap --software](measurements.md#audiotap---software-400).

Software routing needs a source the native path declines:

```bash
ffmpeg -f lavfi -i testsrc2 -f lavfi -i sine -c:v libvpx-vp9 -c:a aac -shortest clip.mkv
```

Add `-af "pan=5.1|c0=c0|c1=c0|c2=c0|c3=c0|c4=c0|c5=c0"` for the multichannel case, and `-af "pan=quad|c0=c0|c1=c0|c2=c0|c3=c0"` for the layout AVAudioConverter refuses to mix.

**`--dialogue`** works on any of the three paths and adds `dialogue=N/M` to the report: how many buffers carried the centre channel alone, not the downmix fallback. A fixture that tells the two apart puts one tone in the centre and another everywhere else:

```bash
ffmpeg -f lavfi -i testsrc2=duration=20 -f lavfi -i sine=frequency=440:duration=20 -f lavfi -i sine=frequency=220:duration=20 -filter_complex "[1:a][2:a]amerge=inputs=2,pan=5.1|FL=c1|FR=c1|FC=0.5*c0|LFE=c1|BL=c1|BR=c1[a]" -map 0:v -map "[a]" -c:v libx264 -pix_fmt yuv420p -c:a aac fc51.mp4
```

The dialogue WAV must carry the 440 Hz tone and none of the 220 Hz one.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | The tap was decoded and the WAV written. |
| 1 | An error (load, reader, or routing in `--software` mode). |
| 3 | `--software` only: no buffers at all, or buffers of digital silence. |

## gapless

Measures the join between an audio-only track and the one preloaded behind it (AE#1288).

**Usage:** `aetherctl gapless [--path auto|software] [--lead S] [--capture S] [--out PATH.wav] <url1> <url2>`, or `aetherctl gapless --analyze <file.wav>`

| Flag | Meaning | Default |
|---|---|---|
| `--path auto\|software` | `auto` lets the engine route, `software` sets `preferredDecodePath = .software` (the FFmpeg audio host). | `auto` |
| `--lead S` | Seconds of `url1` played before the join. A lead at least as long as `url1` plays it from the start, with no seek. | 3 |
| `--capture S` | Seconds recorded. | 6 |
| `--out PATH.wav` | Writes the recording as mono Float32. | none |
| `--analyze <file.wav>` | Runs only the check, on a WAV file. | |

It loads `url1` audio-only, calls `preloadNext` with `url2`, seeks to `--lead` seconds before the end and plays. A CoreAudio process tap on aetherctl's own process records what goes to the speakers, so one capture covers the AVPlayer host and the FFmpeg host alike, and the speakers stay muted while it runs. It needs macOS 14.2 or later and asked for no permission on macOS 27.

The last line is the result:

```
join=gapless host=ffmpeg silent_samples=0 boundary_ms=2905 dip_ms=0.0 phase_jump_samples=0.04 step_ratio=1.00 worst_at_ms=5973 verdict=clean
```

- `join`: what the engine did (`gapless`, `fallback`, or `none` when no advance came, exit 2). `host`: the host that played `url1`.
- `boundary_ms`: when `didAdvanceToPreloaded` fired, counted from the start of the recording.
- `silent_samples`, `dip_ms`, `phase_jump_samples`, `step_ratio`: the check, which assumes the pair is one 441 Hz sine cut in two. `verdict` is `clean`, `click` or `gap`.

`Scripts/gapless-fixtures.sh <dir>` writes such pairs in FLAC, ALAC, AAC, MP3 with and without the LAME header and Opus, plus an offline reference join per format for `--analyze`. What each number means and the measured results: [measurements › Gapless joins](measurements.md#gapless-joins-aetherctl-gapless-ae1288).

## bgaudio

Verifies SW-path background audio (the iOS keepalive) headless on macOS, where the `UIApplication` background lifecycle that normally drives it does not exist. The flag and counters are exposed through DEBUG-only engine hooks, so this command is not available in a Release build.

**Usage:** `aetherctl bgaudio [--fg N] [--bg N] [--lose-session] <url>`

| Flag | Meaning | Default |
|---|---|---|
| `--fg N` | Foreground seconds. | 3 |
| `--bg N` | Background seconds. | 6 |
| `--lose-session` | Invalidates the VideoToolbox session as an iOS screen lock does (AE#739). | off |

**What it does.** Loads a software-routed source through the full engine, plays a foreground baseline, switches the SW host into background-audio-only, then returns to foreground. Each tick reports the audio clock, the SW video-frame count and the process memory footprint, and the run ends with a verdict. A healthy run shows:

- the clock advancing through the background phase (audio alive),
- the video-frame count flat (video dropped),
- the footprint roughly flat (the loop paces on the audio renderer instead of buffering the rest of the file),
- the video-frame count rising again on foreground return (resync at the next keyframe).

Make a quick software-path clip with:

```bash
ffmpeg -f lavfi -i testsrc2 -f lavfi -i sine -c:v libvpx-vp9 -c:a aac -shortest clip.mkv
```

**`--lose-session`** (AE#739) reproduces what an iOS screen lock does to the SW host's VideoToolbox session. Halfway through the foreground phase, and again right after entering background-audio-only, it invalidates the session in place. The next decode then returns `kVTInvalidSessionErr` (-12903), exactly as in a field log.

- It forces the software path and needs an HEVC source, since only HEVC reaches the hardware decoder there: `ffmpeg -f lavfi -i testsrc2=size=1920x1080:rate=24 -f lavfi -i sine -t 30 -c:v libx265 -x265-params keyint=48 -tag:v hvc1 -c:a aac clip.mp4`.
- It prints the engine log, so the loss, rebuild and reposition lines are visible.
- It fails unless video frames rise again after the foreground loss (the host rebuilds the session and repositions to the playhead) and after the foreground return (rebuilt unconditionally, resumes at the next keyframe). The defect reading (before the fix): both counts stay at +0.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Healthy run. |
| 1 | Any failure. |
| 2 | A Release build: it prints a notice and does not run. |

## customio

Wraps a local file in a custom `IOReader` and plays it through `load(source:)`.

**Usage:**

- `aetherctl customio [--memory] [--forward-only] [--audio-only] [--reload] [--switch-audio] [--select-subs] [--extract] [--audio-index N] [--reload-decode-path automatic|software] <file>`
- `aetherctl customio --live [live flags] <file.ts>` (see [The `--live` spool](#the---live-spool-ae445))

| Flag | Meaning | Default |
|---|---|---|
| `--memory` | Reads through `DataIOReader`. | off |
| `--forward-only` | Drops the seek capability. | off |
| `--audio-only` | Routes through the audio-only pipeline. | off |
| `--reload` | Exercises background reload. | off |
| `--switch-audio` | A switch (no value, unlike `play`): moves to the first other audio track. | off |
| `--select-subs` | Selects the first subtitle track and waits for cues. | off |
| `--extract` | Pulls a 320 px `FrameExtractor` thumbnail at 1 s. | off |
| `--audio-index N` | Names the audio stream at LOAD, and prints what it asked for next to what it got. See [Shared flags](#shared-flags). | none |
| `--reload-decode-path automatic\|software` | Makes the reload's correction the decode path (AE#461). Works with `--reload`, and with `--live --reload-at`. | none |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | The custom source plays and every requested exercise passed (a refused `--reload-decode-path` correction that left the session playing counts as passed). |
| 1 | Load failed or timed out. With `--live`: the spool run failed. |
| 5 | `--reload` failed. |
| 6 | `--switch-audio` failed. |
| 7 | `--select-subs` found no track or no cues. |
| 8 | `--extract` got no thumbnail. |

**`--audio-index` with `--forward-only`.** This pair answers the one question a live host has: `selectAudioTrack` refuses such a source (it would mean rebuilding a drained FIFO), so naming the stream at load is the only way onto another track. This pair measures that instead of assuming it (Sodalite#64).

### The `--live` spool (AE#445)

`customio --live <file.ts>` puts the same file behind a reader shaped like a live host's. It measures the memory a host-owned live spool costs.

The reader:

- is paced at `--rate-kbps` against the wall clock,
- blocks at the edge instead of ever returning EOF,
- answers `AVSEEK_SIZE` negative,
- is seekable by logical offset.

| Flag | Meaning | Default |
|---|---|---|
| `--rate-kbps N` | Pacing rate. | 8000 |
| `--seconds N` | Run length. See [Shared flags](#shared-flags). | 720 |
| `--dvr-window N` | Timeshift. See [Shared flags](#shared-flags). | none |
| `--report-size` | Makes the size known. | off |
| `--no-wrap` | Stops it looping the file. | off (loops) |
| `--malloc-census` | Large-allocation census. See [Shared flags](#shared-flags). | off |
| `--foundation-reader` | Swaps in a `FileHandle.readData` reader arm. | off (POSIX `pread`) |
| `--host-carry none\|removeFirst\|subdata` | Adds a host parse carry on the delivery path. | `none` |
| `--reload-at S` | Rebuilds the live session in place S seconds in. | off |
| `--cancel-latches` | A reader that treats `cancel()` as terminal. | off |
| `--reload-decode-path automatic\|software` | Makes the rebuild's correction the decode path. | none |
| `--reader-axis absolute\|join\|mismatched` | Which byte axis the reader speaks (AE#460 round 3). | `absolute` |
| `--join-offset-mb N` | Where the join sits, for `join` and `mismatched`. | 4 |
| `--vod-sequential SECONDS` | Loads the spool as a closed recording instead of live (AE#1117). See below. | off (live) |
| `--seek-during-load S` | Seeks to S while the engine reads `.loading`, so it stashes the seek and replays it (AE#1117). Prints a skip line if the load never got there. | off |
| `--play-during-load` | Presses `play()` every 20 ms while the engine reads `.loading`, and samples clock, duration and state for 8 s (AE#1117). See below. | off |

**The measurement.** Every ten seconds it prints `physFP` and its slope. It closes with that slope stated against the source's own mux rate:

```
VERDICT: physFP 105 -> 402 MB over 240s = 1.24 MB/s (source mux rate 0.95 MB/s, retention ratio 1.30)
```

- A ratio near 1 means the session keeps one byte for every byte it plays. On a source that never ends, that grows without bound.
- A ratio near 0 means the footprint is the session's, not the stream's.

Results from this harness are in [Measurements › customio --live](measurements.md#customio---live-spool-ae445-ae460-ae461-ae1117).

**Which reader arm runs decides what the ratio is about.**

- The default arm reads with `pread` straight into the engine's buffer and allocates nothing. Whatever it retains is the ENGINE's.
- `--foundation-reader` uses `FileHandle.readData`, which strands one autoreleased `Data` per read on any thread that never drains a pool. Whatever it retains is the HOST's.

Run both. The Foundation arm is the control that proves the pool drains; the POSIX arm measures the engine. An arm that allocates brings a cause of its own, so only an arm that allocates nothing can tell an engine defect from the harness's own retention.

**`--vod-sequential SECONDS` (AE#1117).** This is the shape of a host that reads a finished HLS recording itself and hands the bytes over as one MPEG-TS stream. The load goes out with `isLive = false`, `sequentialOrigin = true` and the value as `declaredDurationSeconds`. Use it with `--no-wrap`, since a looped file would restart the timeline, and pace it above the file's bitrate (`--rate-kbps` about twice the mux rate). The producer then runs ahead to its forward window and parks, the way a host that fetches a few segments ahead keeps it. Because the pacer is not what the engine consumed, the verdict's ratio is taken against the bytes actually read (`read ... MB/s`), not against `--rate-kbps`.

```
aetherctl customio --live --no-wrap --rate-kbps 15000 --seconds 960 --vod-sequential 1080 fixture.ts
VERDICT: physFP 72 -> 64 MB over 903s = -0.01 MB/s (source mux rate 1.79 MB/s, read 0.88 MB/s, retention ratio -0.01)
```

**`--seek-during-load S` (AE#1117).** Some hosts seek right after they call `load()`, at every start and every resume. The engine stashes that seek and replays it once the session settles (#178). On a sequential origin the replay is either rejected as `.sourceNotSeekable` or lands from the segment cache, depending on what the cache holds by then. The `[AetherEngine] seek` lines say which.

A replay line also shows up without the flag. A sequential origin queues its own seek to 0 for the moment the item is ready, and it prints the same `replaying seek stashed during load` line (see [api.md › `sequentialOrigin`](api.md#sequentialorigin)).

**`--play-during-load` (AE#1117).** Some hosts call `play()` again while the load is still running. The arm does that every 20 ms and prints a `CLOCK` line whenever the state changes, or the playhead reads at the end (`AT-END`, the condition of the #164 rewind). The engine holds the press, so the first `CLOCK` line after the load starts should read `state=playing` only once the load itself starts it, with one `play() during the load ... held until the load returns` line before it.

```
aetherctl customio --live --no-wrap --rate-kbps 20000 --seconds 12 --vod-sequential 35 --play-during-load late-key.ts
  CLOCK t=0.00s currentTime=0.000s duration=0.000s state=loading
[AetherEngine] play() during the load (state=loading): held until the load returns (AE#1117)
  CLOCK t=0.74s currentTime=0.000s duration=35.000s state=playing
```

Before the fix the second line was `state=playing` at `t=0.03s`. The fixture is a TS that starts mid-GOP on a far-off timestamp, like the reporter's archive: encode with a 3 s GOP and `-output_ts_offset 25338`, then cut it with `ffmpeg -i src.ts -ss 0.9 -map 0 -c copy -copyinkf -output_ts_offset 25340 -f mpegts late-key.ts`.

**Read the retention ratio over a long run, not a short one.** The slope anchors at 60 s to skip the load step. That is exactly where `--reload-at 60` puts a SECOND step: the software pipeline's own baseline. A 100 s run reads ratio 1.31, which means nothing. A 260 s run shows `physFP` stepping 25 to 66 MB across the switch and then flat at 67 for 140 s: ratio 0.18 and still falling, which is a step being amortized, not a session retaining anything.

#### `--reload-at` and `--cancel-latches`

`--reload-at S` rebuilds the live session in place S seconds in. The correction it applies (`httpHeaders`) is inert on a custom source on purpose: the arm measures the REBUILD, not the field. It reports the playhead and the reader's cursor on both sides of it, and the closing `LOOKBACK` line states how far back the rebuild reached:

```
  RELOAD at t=60s: playhead=41.52s cursor=15.0MB edge=15.0MB
  RELOAD done: playhead 41.52s -> 0.00s, reader cursor 15.0 -> 15.8 MB, edge 15.0 -> 15.8 MB
LOOKBACK: 7 seeks, deepest reach-back 0.0 MB behind the live edge (0 s of source at this rate)
```

A reach-back of 0 MB is the rebuild rejoining at the edge. A reach-back near the whole delivered window means the reopen rewound the host's spool to its base.

`--cancel-latches` is a control, not a defect. A reader that treats `cancel()` as terminal cannot serve the rebuild that reuses it, so the reopen dies on stream info and the correction throws. How it fails depends on the reader's own convention: this arm returns a negative value and gets libavformat's `Operation not permitted`, while a reader that answers a closed stream with 0 is mapped to `AVERROR_EOF` and ends the session instead of failing it.

#### `--reader-axis` (AE#460 round 3)

`--reader-axis absolute|join|mismatched` decides which byte axis the harness reader speaks. `--join-offset-mb N` (default 4) places the join.

- **`absolute`** (default) is the harness's own shape: every offset is a position in the file.
- **`join`** is the shape of a host spool that joined a running stream. The reader reports and takes offsets counted from that join, so the cursor the alignment reads and the `SEEK_SET` it hands back compose to the identity. This arm turns that claim from a code read into a measurement:

```
  RELOAD at t=45s: playhead=38.82s cursor=11.5MB edge=11.5MB backend=native
[Demuxer] live reopen aligned to the reader's cursor at 9994240 bytes
LOOKBACK: 8 seeks, deepest reach-back 0.0 MB behind the live edge (0 s of source at this rate)
```

The aligned offset is 9.5 MB, not the 11.5 MB cursor the run prints: it is bytes since the join. Reading it as a file position is the mistake this arm makes visible.

- **`mismatched`** is the non-conforming control, in the spirit of `--cancel-latches`. It reports absolute positions while taking `SEEK_SET` from the join. Each half is defensible alone, but together they move the source by the join offset every time the engine asks where it is:

```
[Demuxer] custom source: the reader reported byte 2097152 and answered a seek back to it with 4194304,
so its position report and its SEEK_SET argument are not on the same axis; the source has been
repositioned by the seekability probe
[Demuxer] live reopen aligned the axis to 4194304 bytes, but the reader then reported 6291456: ...
```

On that arm: 2 MB at load and 2 MB more at the reload, after which the session sat 20 s in `loading` reading a stretch the host had not delivered yet.

#### `--reload-decode-path` (AE#461 follow-up)

`--reload-decode-path automatic|software` makes the correction the decode path itself, on `customio` with `--reload` and on `customio --live` with `--reload-at`.

The header probe those arms apply by default is inert on a custom source on purpose. It measures the rebuild and can never measure this field, and this field is what a host actually corrects. Both arms print the backend on each side of the rebuild, which is the whole observable:

```
  RELOAD applying preferredDecodePath=software: playhead=0.00s backend=native
[AetherEngine] #461: reload re-routing this session native -> software on the host's preference (custom source: true)
  RELOAD done: playhead 0.00s -> 0.33s, backend native -> software, decoder=libavcodec H264 (SW)
```

`backend native -> native` after `#460: reload applying preferredDecodePath` would be a correction accepted, named in the log and ignored.

On a source the software path cannot represent, the arm measures the OTHER half: that a refusal costs nothing. It reports the state the refusal left behind instead of exiting on the throw. A Profile 5 whose full-range flag is cleared is such a source. An untouched Profile 5 or 8.1 is the control. All three on a Mac:

```
# Profile 5 without the full-range flag: refused, and the session is untouched
  REFUSED state=playing backend=native playhead=0.00s (was 0.00s) decoder=VideoToolbox HEVC (HW)
VERDICT: correction refused, session untouched and still playing
# Profile 5 and Profile 8.1: honoured, with their Dolby Vision
[HardwareVideoDecoder] opened HEVC 3840x2160 Dolby Vision 8.1 10-bit transfer=16
  RELOAD done: playhead 0.00s -> 0.17s, backend native -> software, decoder=VideoToolbox HEVC (HW)
```

The flag comes off with `ffmpeg -i p5.mp4 -map 0:v:0 -c copy -bsf:v hevc_mp4toannexb,hevc_metadata=video_full_range_flag=0 -strict unofficial -tag:v dvh1 out.mp4`.

#### `--host-carry` (a host-side cause)

`--host-carry removeFirst|subdata` is the third arm. It names a cause instead of measuring the engine.

A `Data` parse carry consumed from the front with `removeFirst` only advances the slice's lower bound, so its backing store keeps every byte below it. A footprint that grows on an exact x1.25 ladder (Foundation's growth factor, not FFmpeg's) points at that carry. The AE#445 round 3 measurement is in [Measurements › customio --live](measurements.md#customio---live-spool-ae445-ae460-ae461-ae1117).

- `--host-carry removeFirst` puts exactly that carry on the harness's delivery path, so the tool that measures the engine at ratio 0.00 can also produce ratio 1.00 on demand.
- `--host-carry subdata` is the same carry re-based, which is the fix.

Both arms print the tell every ten seconds:

```
  t=240s ... physFP=447MB srcMB=417.2 growthMBps=1.67 carryCount=112B carryStart=417.1MB
```

A carry whose `count` is under one TS packet while its slice's lower bound tracks the consumed stream is riding a backing allocation that large. `startIndex` is the cheapest probe there is for this defect, in any host, without Instruments.

## smbtest

Connects to an SMB share (SMB 2.0.2 / 2.1) with `SMBConnection` (SMBClient backend), wraps the file in `SMBIOReader`, and runs a sequential-throughput pass plus a random-seek check. It validates the SMB byte source without a device. macOS only. `AetherEngineSMB` is always linked into `aetherctl`, so no extra build step is needed.

**Usage:** `aetherctl smbtest [--reads N] <smb-url>`

| Flag | Meaning | Default |
|---|---|---|
| `--reads N` | Number of random seeks. | 64 |

```bash
swift run aetherctl smbtest "smb://user:pass@host/share/path/to/file.mkv" --reads 128
```

How the seek check works: the offsets are drawn first, the sequential pass records the 16 bytes at each, and every seeked read must come back whole and equal to those bytes. A failed or short read fails the run.

Credentials default to guest when they are not in the URL. URL-encode special characters in the password.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Both passes succeeded. |
| 1 | The connection, a read, or the seek check failed. |

## live

Runs a live MPEG-TS session against a built-in fixture. The fixture serves an endless broadcast by looping a seed `.ts` with rewritten timestamps. Flags simulate the failure modes the live path hardens against.

**Usage:** `aetherctl live [flags]`

| Flag | Meaning | Default |
|---|---|---|
| `--seconds N` | Run length. See [Shared flags](#shared-flags). | 20 |
| `--seed <ts>` | Overrides the seed clip. | `Fixtures/user/h264-ts-sample.ts` |
| `--sw` | Forces the software live path. See [Shared flags](#shared-flags). | off |
| `--dvr-window N` | Timeshift. See [Shared flags](#shared-flags). | per mode: none on the plain run (live-only, bounded by the 60 s floor), 60 with `--rewind-test` or `--rewind-hold`, 600 with `--reload-test`, 1800 with `--freeze-after` |
| `--live-only` | Loads with no DVR window at all. | off |
| `--start-position S` | Loads with a resume anchor. See [Shared flags](#shared-flags). | none |
| `--standard-join`, `--fast-zap`, `--live-cushion N` | Live join profile and cushion. See [Shared flags](#shared-flags). | `.fastZap`, engine default |
| `--no-blocking-reload` | `LoadOptions.liveBlockingReload = false` (AE#446). | off |
| `--force-master` | Routes the session behind its master playlist with `LoadOptions.prepareNativeSubtitles` (AE#454). | off |
| `--sliding` | Accepted and ignored. | |
| **Origin shape** | | |
| `--realtime` | 1x wall-clock pacing. | off |
| `--realtime-rate X` | Holds the origin at X times wall clock. Implies `--realtime`. | |
| `--preroll N` | Backlog seconds the paced fixture bursts before 1x pacing. | 30 |
| `--origin-lead N` | How far ahead of the wall clock the paced origin may run. | 2 |
| `--drop-after N` | Mid-stream connection drop + reconnect. | off |
| `--discontinuity-at N` | Program-boundary PTS / PCR jump. | off |
| `--freeze-after N` | Freezes the upstream with the connection still open. | off |
| `--unfreeze-after N` | Lets the frozen upstream deliver again after N seconds. | off |
| `--rewind-before-freeze N` | Parks the playhead N seconds inside the DVR window first, at `max(5, freeze - 12)` s. Only with `--freeze-after`; `--live-only` skips the rewind. | 300 |
| **Tests and measurement** | | |
| `--reload-test` | Live rejoin end to end, including the full-backlog replay shape some origins serve on reconnect. | off |
| `--rewind-test` | The DVR rewind-and-return matrix variant. | off |
| `--rewind-hold N` | Parks the playhead N seconds behind the edge and HOLDS it there. | off |
| `--force-recovery-reload-at N` | Drives the stage-2 recovery reload without waiting for a real item death. | off |
| `--measure-rss` | Sliding-window retention: prints phys_footprint + resident_size every 30 s. | off |
| `--report-cache-bytes` | Tracks the on-disk DVR footprint every 60 s. | off |
| `--serve-only` | Parks the fixture without attaching an engine (for raw `curl` / `ffprobe` inspection). | off |
| `--gen-highbitrate-seed` | Generates a ~22 Mbps 1080p H.264 MPEG-TS seed (for RSS-retention measurement) at `--seed`, or `Fixtures/user/highbitrate-1080p.ts`, then exits 0 (1 on failure). | off |

When several test flags are given, the first of `--rewind-test`, `--reload-test`, `--rewind-hold`, `--freeze-after` runs and the others are ignored. Without `--serve-only` and the test flags, the run reports whether `isLive` is true, state is `.playing`, and currentTime advanced past ~15 s.

Some flags act in one mode only, and are silently ignored in the others:

| Mode | Flags that only act there |
|---|---|
| Plain run (no test flag) | `--start-position`, `--standard-join`, `--live-cushion`, `--measure-rss`, `--report-cache-bytes`, and the monotonic-clock check behind `--discontinuity-at` (the fixture injects the jump in every mode). |
| Freeze leg (`--freeze-after`) | `--unfreeze-after`, `--rewind-before-freeze`, `--force-recovery-reload-at`, `--no-blocking-reload`, `--live-only`. |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | The run passed. With `--serve-only` or `--gen-highbitrate-seed`: stopped with Ctrl-C, or the seed was written. |
| 1 | The run failed, the seed clip is missing, or the seed could not be generated. |

### Origin pacing

- **`--preroll N`**: `0` models a strict-realtime origin with no backlog.
- **`--origin-lead N`** is the standing distance a raw live client ends up reading behind the origin. The built-in 2 s sits exactly on the old live-edge tolerance and hides both sides of it. `--origin-lead 6` joins a session six seconds behind the reader's frontier, and its post-rejoin distance then sawtooths 1.4 to 2.6 s (the Sodalite#104 round 2 measurement).
- **`--realtime-rate X`** covers the shape that `--realtime` at 1x and an unpaced fixture bracket without covering. A restreamer serving from a standing buffer keeps handing over faster than the content happens, so the live edge outruns the client tracking it for the whole session, not just for the length of one burst.
- **`--no-blocking-reload`**: the live playlist never advertises `CAN-BLOCK-RELOAD`. That separates "AVPlayer stopped fetching because the playlist stopped changing" from "AVPlayer stopped fetching because it is in low-latency mode".
- **`--sliding`** is still accepted and does nothing. The sliding window is always on for live sessions; the flag stays only so an older script does not fail.

### Rewind hold

`--rewind-hold N` is the regime that separates a resident floor doing its job from a window outrunning the reader. It reports the floor-minus-playhead inversion, stalled ticks, and any `live window slid past the consumer` line.

### Resume anchor

`--start-position S` loads the live session with a resume anchor, the same one `load(url:startPosition:)` takes. Live callers normally pass nil; this flag drives the anchor on a live join anyway. Measured on a seed offset to 95173 s:

- The mount seek is spent on the ITEM axis, while a host only ever sees the published clock (item + shift).
- AVPlayer CLAMPS an anchor past the end of a 15 s item and joins normally (`item=0.74s`, playing). So an anchor on the wrong axis is not by itself a wedge.

### Tick line

The 1 Hz tick prints `item=<s> ranges=<n> status=<n>` beside `t=` and `edge=` (AE#509).

- `t=` is the PUBLISHED clock, which includes `playlistShiftSeconds`.
- `item=` is `AVPlayerItem.currentTime()` on the item axis, the field a host's own diagnostic dumps. On a live source whose axis is hours into an encoder clock, the two differ by the whole shift in a perfectly healthy session (`t=95173.70s item=0.75s ranges=1 status=1`). So a report quoting one cannot be read against a harness printing the other.
- `ranges=0` is the deciding fact behind a live join that fetches a whole window and presents none of it. It says nothing has been PLACED, which `isPlaybackBufferEmpty` cannot say (AE#418: a fetch is not a placement).

With the freeze leg the tick also carries:

- `item=`: the item's own playhead, which is the session clock less the session's shift. The two disagree by a constant, and only `item=` is the consumer's place.
- `buf=`: how long that consumer can keep playing out of what it already holds.

### The freeze leg

`--freeze-after N` freezes the upstream with the connection still open. `--rewind-before-freeze N` parks the playhead inside the DVR window first. `--unfreeze-after N` lets the frozen upstream deliver again after N seconds. That is the only way to drive the recovery half: a window closed with ENDLIST re-opening, and where the rejoin puts a timeshifted viewer.

**Two healthy outcomes** (since AE#446 round 7):

- `VERDICT: live-freeze position held`: a window that was closed and rejoined.
- `VERDICT: live-freeze gap absorbed`: a gap short enough that the window was never closed. No item was swapped and the viewer saw nothing.

**Close or absorb.** `item=` and `buf=` make an outage decision readable. Closing the window spends a DEPTH, and the segments the window lists above the consumer's fetch point are only half of one.

The CONTENT decides (since AE#523 round 2). A freeze is absorbed for as long as the consumer still holds more than one target duration of runway ahead of its own fetch point, whatever the clock says. The clock sets only the ceiling at which the producer gives a silent source up: `35 s` less a patience, so 26.0 s at the fixture's TARGETDURATION 6. Examples with the built-in fixture:

- `--freeze-after 60 --unfreeze-after 22 --rewind-before-freeze 30`: 24.0 s of runway carries a 20.1 s silence and is absorbed. (Before AE#523 round 2 it closed and swapped the item.)
- Drop the rewind to 0 and the same 12 s freeze is absorbed too, since AE#520 round 2, because the edge viewer's own buffer is counted: 8.0 s listed plus 3.9 s in hand against a 6.0 s reserve. The listed half alone would close the window 1.84 s before the source delivered again.
- A 30 s freeze at the same depth still closes, at 16.07 s of silence with 6.0 s of depth left and nothing still to fetch. (The gate before AE#523 round 2 could not close that case at all.)

**`--live-only`** models a client that keeps its rewind outside the engine (AE#446 round 4). The freeze leg loads without a DVR window and sets `rejoinsLiveEdgeAfterStall = false` so the verdict can check that the replacement item preserves the viewer's place across an outage. The sliding 60 s live-only retention makes the fresh item's own axis observable.

**The verdict counts SEGMENTS, not seconds.** A forward step in seconds cannot tell a lost position from a source discontinuity the session correctly folded.

Here is why the source jumps. A client that reconnects during the freeze is served from a fresh loop of the seed. A connection always starts at a loop boundary, so the rest of the loop the parked connection had not reached is skipped. That is a real jump in the source (28.8 s on the bundled seed, 49.1 s reported on a 93 s capture), and it shows up as a legitimate step in the playhead.

So the verdict reads which segments the consumer fetched before and after the rejoin: any the window listed, that it had not reached, and that the rejoin then jumped over. It also fails:

- a rejoin that re-enters further below the place it held than the landing's own backward buffering explains (a re-fetch is not a re-watch; the allowance is computed from the cut size, because AVPlayer's lookback is a fixed 6 to 8 s of content);
- a run where the source delivered again and the session never went live at all. Every seconds-based number reads that as healthy (the playhead had not moved, so it had not moved wrong).

## dvr

Runs the DVR rewind matrix across the native and SW paths.

**Usage:** `aetherctl dvr [--path native|sw|both] [--seconds N] [--dvr-window N]`

| Flag | Meaning | Default |
|---|---|---|
| `--path native\|sw\|both` | Which paths to run. | `both` |
| `--seconds N` | Run length. See [Shared flags](#shared-flags). | 120 |
| `--dvr-window N` | DVR window size. See [Shared flags](#shared-flags). | 60 |

The seeds it needs are under [Fixtures](#fixtures).

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Every leg passed. |
| 1 | A leg failed, or a seed clip is missing. |

## hlsfixture

Slices a local `.ts` into a sliding live HLS playlist and serves it over loopback, with fault knobs. `--self-test` runs `HLSLiveIngestReader` against it end to end. Every request is logged as one `[HLSFixture] REQ <path>` line, so what a load actually costs the origin can be counted.

**Usage:** `aetherctl hlsfixture (<input.ts> | --segments-dir <dir>) [flags]`

It prints the entry URL: `/media.m3u8`, `/master.m3u8` with `--master`, or `/entry.m3u8` with `--redirect-entry`. Unlike every other subcommand, an unknown argument only prints a warning. A bad value (`--segment-seconds` below 1, `--target-duration` below `--segment-seconds`, `--window` below 3, a `--require-header` without a colon) exits 64.

| Flag | Meaning | Default |
|---|---|---|
| `--port N` | Listening port. | 8090 |
| `--segment-seconds N` | Slice length. | 4 |
| `--target-duration N` | Advertised `#EXT-X-TARGETDURATION`, independent of the real cut size. Must be at least `--segment-seconds`. | from the cut |
| `--window N` | Segments the sliding window keeps visible (minimum 3). | 6 |
| `--segments-dir <dir>` | Serves pre-cut segments instead of byte slices. Replaces `<input.ts>`. | off |
| `--master` | Adds a master playlist with two variants: low (404) and high (the media playlist). | off |
| `--codecs <list>` | Writes `CODECS=` onto both `EXT-X-STREAM-INF` lines. | none |
| `--resolution WxH` | Writes `RESOLUTION=` onto both `EXT-X-STREAM-INF` lines. | none |
| `--discontinuity-at N` | Inserts `#EXT-X-DISCONTINUITY` before segment N whenever N is in the window. | off |
| `--slow-refresh` | Holds every `/media.m3u8` response for 8 s (stall exercise). | off |
| `--drop-segment N` | Answers 404 for segment N. | off |
| `--encrypted` | Adds `EXT-X-KEY:METHOD=AES-128` to the media playlist. | off |
| `--fmp4` | Adds `EXT-X-MAP:URI="init.mp4"` to the media playlist. The fixture serves no `init.mp4` and its segments stay MPEG-TS, so the ingest fails on the init's 404. | off |
| `--self-test` | Runs `HLSLiveIngestReader` against the fixture end to end. | off |
| **Header-enforcing origin** | See [below](#the-header-enforcing-origin-ae363). | |
| `--require-header "Name: Value"` | Refuses requests without this header. | off |
| `--deny-status N` | Status for a refused request. | 403 |
| `--deny-segments-only` | Refuses after readyToPlay instead of at the master. | off |
| `--deny-user-agent S` | Refuses requests whose User-Agent contains S. | off |
| `--redirect-entry` | The entry URL becomes `/entry.m3u8` and answers with a 302. | off |
| `--redirect-host H` | Host name for the redirect target. | `localhost` |
| `--redirect-port N` | Port for the redirect target. | the fixture's bound port |
| `--media-origin H:P` | Master's variants point at a second origin absolutely. | off |
| `--recording-backlog N` | A recording in progress: the playlist lists every segment from 0 and grows, N segments deep at start. `--window` is ignored. See [below](#a-recording-in-progress---recording-backlog). | off |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Stopped with Ctrl-C, or `--self-test` passed. |
| 1 | The server could not start, or `--self-test` failed. |
| 64 | A bad value (see above). An unknown argument only warns. |

**Pre-cut segments.** `--segments-dir <dir>` serves pre-cut segments instead of byte slices, sorted numerically. Make them with:

```bash
ffmpeg -i in.ts -c copy -f hls -hls_time 4 -hls_flags independent_segments -hls_segment_filename seg%d.ts out.m3u8
```

Byte slicing is not keyframe-aligned, so segments start mid-GOP and the decoder logs parameter-set errors on the rerouted ingest. That is fine for routing and plumbing questions ("did it route"), but useless for "did it play": the run rebuffers forever because nothing decodes. Use the directory whenever the question is playthrough.

**`--codecs` / `--resolution`.** Without them AVFoundation reports no `videoAttributes` for the variants. Everything that reads master evidence (the #168 watchdog, the #293 probe gate) then sees a master advertising no video at all, and the fixture quietly stops carrying the case under test.

### A recording in progress (`--recording-backlog`)

`--recording-backlog N` serves the shape a DVR gives for a recording that is still running: `#EXT-X-MEDIA-SEQUENCE:0`, every segment since the start, no `#EXT-X-ENDLIST`, and one more segment per `--segment-seconds`. It is the origin for `play --live-join-at-start` (AE#1090):

```bash
aetherctl hlsfixture --segments-dir ./segs --segment-seconds 2 --recording-backlog 150 --port 8091
aetherctl play --live --live-ingest --live-join-at-start --dvr-window 3600 --seconds 50 \
  --seek-every 30 --seek-count 1 --seek-pattern 1 http://127.0.0.1:8091/media.m3u8
```

What to read off the run: the `[HLSIngest] AE#1090: joined at the playlist start` line says how much was delivered at once, the fixture's `REQ /segN.ts` lines start at `seg0` and then come one per segment duration, and `src=` starts near 0. Measured on 2 s H.264 and MPEG-2 segments with a 5 minute backlog: first picture within a second on both routes, 27 segments fetched in 46 s, and a seek back to 1 s landing in 105 ms with the edge still moving at 1x.

### TARGETDURATION and window depth (`--target-duration`, `--window`)

`--target-duration N` advertises a `#EXT-X-TARGETDURATION` independent of the real cut size, the way packagers pad it (`segment + 1`). `--window N` sets how many segments the sliding window lists. Current engine behaviour against such an origin:

- The engine does not read the advertised value. It prints it in the seal line and nowhere else.
- The served TARGETDURATION comes from the source: the longest `#EXTINF`, 1.5 times the cut target, and the measured arrival cadence as `ceil(gap / 1.5)`, each at the `%.3f` resolution the playlist serves.
- A deeper upstream window is not a deeper cushion. The ingest joins three segments behind the edge at window 3, 5 or 7.
- The upstream segment length enters whole: the seal takes as much of one upstream segment as the join pays for (AE#684).

The seal line shows the whole derivation once per session, so it can be checked against itself:

```
[HLSVideoEngine] live TARGETDURATION sealed at 2s (holdback 6.000s): max EXTINF 2.000s,
  1.5 x cut target 0.750s, measured floor 2.069s needs 2s of patience;
  upstream advertises 3.000s (reported, not used)
```

This fixture starts its first segment at exactly 0 and cuts at binary-exact durations, so it cannot reproduce the floating-point EXTINF case of AE#447 round 2. `Issue447TargetDurationEvidenceTests` covers that one.

`AETHER_BOUNDED_START_FLOOR=1` is a measurement arm, not a policy: it skips fastZap's bounded start, so the first serve waits for the full cushion or the 30 s outer deadline. This harness joins at the head of the served window, so it cannot show the `-16832` stall the bounded start may risk on a device.

`AETHER_FIRST_SERVE_LATCH_ALL=0` restores the old first-serve gate on a source the engine cuts itself (the latch is on by default since 7.28.2, AE#686). It is read once per process. Both arms print how long AVPlayer's second playlist request waited:

```
[HLSVideoEngine] repeat live manifest request held 2.003s, fastZap bounded start after 2.000s grace
[HLSVideoEngine] repeat live manifest request held 0.000s, first-serve latch
```

The tables behind these rules (engine 6.34.1 to 7.28.2) are in [Measurements](measurements.md#aetherctl-and-harness-measurements): [TARGETDURATION and window depth](measurements.md#hlsfixture-targetduration-and-window-depth-ae374-ae447), [the bounded start](measurements.md#hlsfixture-pricing-the-bounded-start-ae594) and [an origin that delivers late](measurements.md#hlsfixture-an-origin-that-delivers-late-ae684-ae686).

### A late-delivering origin (`Scripts/hls-burst-origin.py`)

`hlsfixture` publishes on a metronome, which an IPTV origin is not. `Scripts/hls-burst-origin.py` serves a sliding playlist over pre-cut segments and publishes segment k at `end of k - prefill + delays[k % n]`. The mean cadence stays the segment duration, while the gap between two deliveries follows the cycle. Use it for any defect that only exists when a delivery arrives later than the segment is long (AE#684).

| Option | Meaning |
|---|---|
| `--delays a,b,...` | The delivery delay cycle. |
| `--freeze-at K --freeze-seconds F` | An outage, with the backlog landing at once. |
| `--durs 6,4` | Alternating segment lengths. |
| `--dur 6.3` | Over 6 s of media: a playlist that rounds its EXTINF up. |
| `--window` / `--prefill` | How many segments the upstream lists. |
| `--rate-kbps` / `--latency-ms` | A link shared by every in-flight response. |

Its docstring carries the fixture command: 720x576 at 25 fps, 2 s GOPs, 6 s segments, and a white frame plus a 40 ms beep on every whole second. That makes the sound measurable against the picture afterwards.

```bash
Scripts/hls-burst-origin.py --dir seg6 --delays 0,0.3,2.6,0.2,0.6,2.4,0.1,0.5 &
aetherctl play --live --live-ingest --seconds 180 http://127.0.0.1:8684/live.m3u8
```

What to read:

- The seal line (above): on a 6 s upstream it names `upstream segment 6.000s (one delivery, however finely it is cut here)` and how much of it the join pays for.
- `-12888` and `playbackStalled` counts per run. Fewer, not none, is the expected result against long gaps.
- Each item's `#684 item #N starts at its own Xs: segment K + Ys, whose picture opens at ... and whose sound runs a..bs` line, and `sound=first..last` on every `live seg-N finalized` line. A segment's sound does not begin where its picture does, because the cut is taken on the video keyframe.
- For sound against picture in the bytes: `play --served-url` hands over the init segment, the cache holds the rest, and decoding their concatenation gives the time of every flash and beep.

AVPlayer's audio renderer is not observable from a Mac (an `MTAudioProcessingTap` on an HLS item is never called). A report of sound and picture drifting apart after a rebuild needs a device, this fixture, and three log lines: the `#454 placing` line, the `#684 item` line, and the AE#440 line that says whether the start was forced.

### The header-enforcing origin (AE#363)

A tokenized IPTV origin refuses anything that arrives without its per-request header. These knobs give `hlsfixture` that shape, so both live clients can be driven against one.

```bash
# portal on 8099 answers /entry.m3u8 with a 302 to the "CDN edge" on 8100, both enforcing the header
aetherctl hlsfixture --segments-dir ./segs --master --codecs "avc1.4d401f,mp4a.40.2" \
  --resolution 1280x720 --require-header "User-Agent: Mozilla/5.0 (QtEmbedded; TestSTB)" \
  --redirect-entry --redirect-port 8100 --port 8099
aetherctl play --live --header "User-Agent: Mozilla/5.0 (QtEmbedded; TestSTB)" \
  --seconds 60 http://127.0.0.1:8099/entry.m3u8
```

The REQ log then carries the verdict per request (`auth=ok` / `auth=MISSING -> 403`). That makes "who lost the header, and on which hop" a measurement.

| Knob | Meaning |
|---|---|
| `--require-header "Name: Value"` | The header every request must carry. |
| `--deny-status N` | Status for a refusal. 401 and 403 reach the engine as different `NSURLError` codes. |
| `--deny-segments-only` | Refuses after readyToPlay instead of at the master. |
| `--deny-user-agent S` | Refuses `AppleCoreMedia` (for example) and serves everyone else. This is the one origin shape that tells the AVPlayer bypass and the engine's own ingest fetcher apart. |
| `--redirect-entry` / `--redirect-host` / `--redirect-port` | Portal-to-edge 302, cross-origin by host name and port while staying on loopback. Without `--redirect-port`, a redirect uses the fixture's bound port, read under the same lifecycle lock that updates it on start and stop. |
| `--media-origin H:P` | The master's variants point at a second origin absolutely. |

Worth knowing before you suspect the engine (measured before AE#363 was written): `LoadOptions.httpHeaders` survive BOTH shapes on the AVPlayer bypass on macOS, the cross-origin 302 and the absolutely referenced second origin. Every request arrived with the header and the session played through.

## hlslive

Replays a synthetic SSAI ad-pod feed through the live-direct-play path to reproduce FAST-channel ad-break handling: program-switch detection, muxer rotation with versioned `#EXT-X-MAP`, audio re-anchor, and the no-cut watchdog.

**Usage:** `aetherctl hlslive --segments a.ts,b.ts,c.ts [--seconds N] [--segment-seconds N] [--disc i,j]`

| Flag | Meaning | Default |
|---|---|---|
| `--segments a.ts,b.ts,c.ts` | Required. Real `.ts` segment files served in order (content / ad / content), without timestamp rewriting. | |
| `--seconds N` | Run length. See [Shared flags](#shared-flags). | 40 |
| `--segment-seconds N` | Segment length. | 5 |
| `--disc i,j` | Segment indices that carry a leading `#EXT-X-DISCONTINUITY`. | auto-detected on every file change |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | The run completed. |
| 1 | A segment cannot be read, the server or the load failed, or the engine errored. |
| 64 | `--segments` is missing. |

## dovitest

Runs the Dolby Vision Profile 7 to 8.1 converter over every video packet of the source and writes the converted elementary stream (Annex B). It reports packets processed, conversions and failures. Use it to confirm offline, without a DV panel, that the in-engine `DoviRpuConverter` (libdovi) output matches the `dovi_tool -m 2` ground truth.

**Usage:** `aetherctl dovitest [--out PATH.hevc] <p7-source>`

| Flag | Meaning | Default |
|---|---|---|
| `--out PATH.hevc` | Output path. | `aetherctl-dovitest.hevc` in aetherctl's private per-user temporary directory |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Converted. |
| 1 | An error. |
| 2 | The source has no video stream. |
| 3 | Converter failures. |

The temporary directory is `$TMPDIR/aetherctl-<uid>`, mode 0700, the same on every run. The next run overwrites the file instead of leaving a second copy of the film. The path is printed.

```bash
swift run aetherctl dovitest [--out PATH.hevc] <p7-source>
dovi_tool extract-rpu -i <printed output path> -o out.rpu
dovi_tool info -i out.rpu -f 0   # expect dovi_profile 8, disable_residual_flag true
```

## feltest

Runs the Dolby Vision Profile 7 FEL dual-layer pipeline over a real clip and audits the output. Needs the `DualLayerDolbyVision` trait; without it the subcommand exits 64 and says so.

**Usage:** `aetherctl feltest [--frames N] <p7-source>`

| Flag | Meaning | Default |
|---|---|---|
| `--frames N` | Packets to feed. | 100 |

```bash
swift run aetherctl feltest [--frames N] <p7-source>
```

**What it does.** Demuxes, splits each packet into the base layer, the enhancement layer (typically 1080p) and the RPU, decodes both layers in hardware `VTDecompressionSession`s, and composes each frame with `DoviFelComposer` on Metal. Then it audits the output twice:

- **Pixel audit:** mean and standard deviation of Y / Cb / Cr, so a black picture or collapsed chroma fails.
- **Metadata audit:** every delivered frame must carry a `DolbyVisionRPUData` attachment. It warns (without failing) when the payload never changes, since a static-metadata clip is valid.

The verdict also requires at least one frame the composer actually reconstructed. A bypassed frame comes out as its base layer and counts as output, but not as composed.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Verified, or the source is not FEL (the `VERDICT: NOT FEL` line says so). |
| 1 | Probe error. |
| 2 | No frames output. |
| 3 | Chroma collapsed to a flat 64. |
| 4 | Frames emitted without per-frame Dolby Vision metadata. |
| 5 | No frame was composed. |

See [dolby-vision-fel.md](dolby-vision-fel.md).

## dvsurvey

Walks a title's RPUs with no decoders and no GPU, and converts each to Profile 8.1 exactly as the FEL path attaches it. It reports:

- the L1 distribution (`min_pq`, `max_pq`, `avg_pq`),
- the scene cuts,
- the frame whose L1 sits furthest from the title's median, with the `aetherctl play --dv-pin` spec that pins it for the on-device consumption test. A host app passes the same spec to `armDolbyVisionPinTest`.

Candidates rank on distance from the median across all three L1 fields, not `max_pq` alone. Pinning changes only the attached metadata, never the decoded pixels, so a visible pulse on the TV proves the attachment is being consumed.

**Usage:** `aetherctl dvsurvey [--frames N] [--list K] <p7-source>`

| Flag | Meaning | Default |
|---|---|---|
| `--frames N` | Bounds the scan. | 2000 |
| `--list K` | Also dumps the first K frames. | 0 |

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | OK. |
| 1 | Probe error. |
| 2 | No RPUs. |
| 3 | No pin candidate. |
| 4 | The title's L1 range is too flat for a pinned frame to be visible on a panel. |

```bash
swift run aetherctl dvsurvey --frames 6000 <p7-source>
```

## eltype

Reads `label<TAB>url` lines from stdin and prints, for each source, whether its Dolby Vision Profile 7 enhancement layer is FEL or MEL (`AetherEngine.probeDolbyVisionEnhancementLayer`, no decode). Does not need the `DualLayerDolbyVision` trait.

It prints one `label<TAB>answer` line per source, in input order, once all sources are done. The answer is `FEL`, `MEL`, `none` (not Profile 7, or no RPU within the probe budget) or `error: <reason>`. Input lines without a tab are skipped; a value without `://` is read as a file path.

**Usage:** `aetherctl eltype [--parallel N] < titles.tsv`

| Flag | Meaning | Default |
|---|---|---|
| `--parallel N` | Most sources open at once. The work runs on `concurrentPerform`, so the effective width is also capped by the core count. See [Shared flags](#shared-flags). | 8 |

```bash
printf 'title\t/path/to/p7.mkv\n' | swift run aetherctl eltype --parallel 4
```

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Always, once every line is answered. A per-source failure is an `error:` answer, not an exit code. |

## elsurvey

Reads `label<TAB>url` lines from stdin and measures what each title's enhancement layer does to its picture at sampled keyframes (`AetherEngine.doviResidualSurvey`). Per title it reports, taken before the composer's range clamp:

- the mean and p99 residual in 12-bit codes,
- the share of pixels moved by a 10-bit step or more,
- the nits change at the average and peak levels.

A header prints first, then one TSV row as each title finishes, so rows come in completion order, not input order. A title that fails prints `label<TAB>error: <reason>`. Needs the `DualLayerDolbyVision` trait; without it the subcommand exits 64 and says so.

| Column | Meaning |
|---|---|
| `label` | The input label. |
| `frames`, `off`, `fail` | Keyframes measured, sampled keyframes whose RPU switches the residual off, keyframes that failed. |
| `mean_abs`, `mean_signed` | Mean absolute and mean signed residual, 12-bit codes. Positive brightens on average. |
| `p99_med`, `p99_max` | The p99 absolute residual per frame: median and maximum over the frames. |
| `visible` | Share of pixels moved by at least one 10-bit step (4 codes). |
| `avg_nits` | Mean residual as a brightness change at the frame's average level (L1 avg), in nits. |
| `hi_nits_med`, `hi_nits_max` | The p99 residual as a brightness change at the frame's peak (L1 max), in nits: median and maximum. |
| `peak_s` | Time of the frame with the largest highlight change, in seconds. |
| `secs` | How long the title took. |

**Usage:** `aetherctl elsurvey [--points N] [--parallel N] < titles.tsv`

| Flag | Meaning | Default |
|---|---|---|
| `--points N` | Keyframes sampled per title. | 48 |
| `--parallel N` | Most titles measured at once, capped by the core count like `eltype`. | 8 |

```bash
swift run aetherctl elsurvey --points 24 --parallel 4 < titles.tsv
```

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Always, once every title is done. A failed title is an `error:` row. |
| 64 | Built without the `DualLayerDolbyVision` trait. |

## elframe

Composes one Profile 7 FEL keyframe twice on the dual-layer composer, with and without its residual. It writes `frame.json` and the full-precision P010 planes to a directory: `fel_y.bin`, `fel_uv.bin`, `mel_y.bin`, `mel_uv.bin` (little-endian 16-bit words, the 10-bit code in the top bits and the finer bits below). Needs the `DualLayerDolbyVision` trait; without it the subcommand exits 64 and says so.

**Usage:** `aetherctl elframe --at SECONDS --out DIR <p7-source>`

| Flag | Meaning | Default |
|---|---|---|
| `--at SECONDS` | Picks the keyframe at or before that time. | 0 |
| `--out DIR` | Destination directory. | required |

`frame.json` holds `seconds` (the keyframe actually used), `width`, `height`, `l1_avg_pq` and `l1_max_pq` (the frame's L1 statistics, 12-bit PQ codes) and `residual_disabled_by_rpu`. When the RPU itself switches the residual off for the frame, it prints a note and sets `residual_disabled_by_rpu` (FEL and MEL are then identical).

```bash
swift run aetherctl elframe --at 600 --out /tmp/elframe <p7-source>
```

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Both compositions written. |
| 1 | An error. |
| 64 | Built without the `DualLayerDolbyVision` trait, or `--out` is missing. |

## felcurves

Runs a whole Profile 7 FEL source through the curve fold the segment producer uses (`AetherEngine.felCurveFold`, [Dolby Vision FEL › Curve fold](dolby-vision-fel.md#7-curve-fold-on-the-native-route)).

- It writes the Profile 8.1 RPUs it produced (stream mapping kept, luma residual folded in), in presentation order, as a dovi_tool RPU file.
- `dovi_tool inject-rpu` puts them into the base layer for playback through the platform decoder.
- It prints how many scenes were fitted, had no residual or failed, and the time taken.
- It prints the engine's log lines as they come, the `[FelCurves]` ones included.

Needs the `DolbyVisionFelCurves` trait; without it the subcommand exits 64 and says so.

**Usage:** `aetherctl felcurves <p7-fel-source> <out.rpu>`

```bash
swift run --traits DolbyVisionFelCurves aetherctl felcurves <p7-fel-source> /tmp/folded.rpu
```

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | The RPU file was written. |
| 1 | An error. |
| 64 | Built without the `DolbyVisionFelCurves` trait, or not exactly two arguments. |

## felcheck

Measures how close the curve fold gets to the real FEL picture, frame by frame (`AetherEngine.felCheck`). Use it on a whole film to see whether the fold helps a title or hurts it.

It runs the source through the fold exactly as playback does, then decodes it again and compares three pictures with the picture composed from both layers:

- **base layer**: what an HDR10 display shows.
- **mapping, no fold**: the stream's own mapping without the residual. This is the Profile 8.1 conversion with the fold off (`foldsDolbyVisionFEL = false`).
- **mapping + fold**: what the fold hands the platform decoder.

The distance is Delta E ITP (ITU-R BT.2124). About 1 is the smallest difference a viewer can see side by side.

It prints:

- the median, 95th and 99th percentile and maximum of the per-frame means, over the picture between letterbox bars and over the whole picture;
- the same for each frame's 99th-percentile pixel and for each scene's mean;
- the share of frames and scenes where the fold is worse than the mapping without it (by more than 0, 0.5 and 1), and the frame where it loses most;
- the fold's scene counts: fitted, without residual, failed, refits at keyframes, and failed scenes recovered at a later keyframe;
- how many frames show the base layer under the fold because its conversion refused the RPU. They are measured whatever `--every` says and count with the base layer's error.

The reference picture is composed on the GPU by the dual-layer composer, so it needs both the `DolbyVisionFelCurves` and the `DualLayerDolbyVision` trait. Without them the subcommand exits 64 and says so. It is a measuring tool only; playback never composes that picture.

**Usage:** `aetherctl felcheck [--every N] [--step N] [--json FILE] <p7-fel-source>`

| Flag | Meaning | Default |
|---|---|---|
| `--every N` | Measure one frame in N. Every frame is still decoded, so scenes and the fold are exactly as in playback. | 1 |
| `--step N` | Compare every Nth pixel in both directions. | 2 |
| `--json FILE` | Writes every measured frame (time, scene, the three errors) as JSON. | off |

Build it in release mode. A debug build measures about one frame per three seconds. On an M1, release, `--every 2 --step 4` takes a little over two minutes per minute of UHD video.

For a whole film, `--every 23 --step 4` measures about one frame per second and takes about 30 s per minute of video. Pick a step that does not divide the GOP length. UHD Blu-rays often have a fixed 24-frame GOP, so `--every 24` measures only keyframes, and those came out worse than the frames between them (fold median 2.05 at keyframes against 1.31 over all frames on one sample).

```bash
swift build -c release --product aetherctl --traits DolbyVisionFelCurves,DualLayerDolbyVision
.build/release/aetherctl felcheck --every 23 --step 4 --json film.json <p7-fel-source>
```

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | At least one frame was measured. |
| 1 | An error, or no frame could be measured (not a FEL source). |
| 64 | Built without both traits. |

## dmpass

Checks whether the Dolby Vision Profile 7 FEL route keeps the source's display-management metadata when it converts the RPU to Profile 8.1 and attaches it to the composed frame. Needs the `DualLayerDolbyVision` trait; without it the subcommand exits 64 and says so.

**Usage:** `aetherctl dmpass [--frames N] [--out PATH.jsonl] <p7-source>`

| Flag | Meaning | Default |
|---|---|---|
| `--frames N` | Packets to feed. | 300 |
| `--out PATH.jsonl` | Writes one JSON object per frame with both readings and both RPU byte strings in hex, for an independent cross-check with `dovi_tool`. | off |

```bash
swift run --traits DualLayerDolbyVision aetherctl dmpass --frames 120 --out /tmp/dm.jsonl /path/to/p7.mkv
```

**How it compares.** For every composed frame it reads the source RPU (as the demuxer delivered it) with libdovi, reads the RPU back from the pixel buffer attachment at the hand-off point, and compares the two field by field:

- the header,
- a summary of the mapping,
- the display-management scalars,
- every level (L1 to L6, L8 to L11, L254, L255),
- the Content Mapping version (v4.0 when an L254 block is present, else v2.9).

**Verdict.**

- Fields the profile conversion is defined to change (the profile and enhancement-layer labels, the two residual flags, the mapping) are listed as expected.
- Mode 2 also resets the YCC to RGB matrix and offsets, the RGB to LMS matrix and the signal colour space to the Profile 8.1 values. That is reported as a separate "normalised" category: the frame still passes, and the field names and counts are printed. It shows nothing when the source already carries those values.
- Any other difference fails the run.

**Exit codes**

| Exit | Meaning |
|---|---|
| 0 | Every frame passes. |
| 1 | Any frame fails. |
| 2 | Probe error. |
| 64 | Built without the `DualLayerDolbyVision` trait. |

**Environment variables.** All of these exist only with the `DualLayerDolbyVision` trait. They are off by default and cost nothing then.

| Variable | Effect |
|---|---|
| `AETHER_DM_PRINT=1` (or `hex`) | Echoes the per-frame `[dm-digest]` lines in `dmpass`. |
| `AETHER_DM_DIGEST` = `1`, `log` or `hex` | Runs the same digest inside any host. `hex` adds both RPU byte strings to each line. |
| `AETHER_DM_DIGEST_FILE` | Appends the JSON form to a file. |

## bench

Times the work the software path does around each decoded frame, and fails when a case got slower than a saved baseline. It calls `AetherEngine.runPerFrameBenchmarks`, which returns a `PerFrameBenchmarkReport` with one `PerFrameBenchmarkResult` per case. No source is needed: it builds its frames itself, a 4K P010 frame and 8-bit NV12 frames for the upscale sources.

**Usage:** `aetherctl bench [--iterations N] [--json out.json] [--baseline base.json] [--tolerance PCT]`, or `aetherctl bench --compare <base.json> <new.json> [--tolerance PCT]`

| Flag | Meaning | Default |
|---|---|---|
| `--iterations N` | Timed runs per case (10 to 100000), after 20 untimed ones. | 300 |
| `--json PATH` | Writes the report as JSON, to keep as a baseline. | off |
| `--baseline PATH` | Compares this run with a saved report. | off |
| `--tolerance PCT` | How much slower a case's median may get before it counts as a regression. | 20 |
| `--compare BASE NEW` | Compares two saved reports and runs nothing. This is how a report saved on an Apple TV is checked. | off |

```bash
swift run -c release aetherctl bench --json /tmp/base.json
swift run -c release aetherctl bench --baseline /tmp/base.json
```

**Cases.** All times are microseconds of wall time per frame.

| Case | What it times |
|---|---|
| `normalizer: frame already tagged` | The output metadata check on a frame that already carries everything. The usual case. |
| `normalizer: tag in place` | Writing the attachments on a frame the decoder lets us change. |
| `normalizer: owned copy` | Copying a frame the decoder still owns into a pool of our own, then tagging it. |
| `renderer: sample buffer` | Wrapping a frame for the display layer, format description cache hit. |
| `chain: pass-through, wall time` | The frame chain with one pass-through stage, which runs as one kernel. Its GPU time is in the note. Needs OS 26 and real hardware. |
| `chain: two passes through RGB, wall time` | The same frame through the RGB texture, as every chain with a real stage runs. |
| `chain: tone map, one kernel, wall time` | The frame chain with the BT.2390 tone-map stage, a 1000 nit master to a 600 nit target, run inside the one round-trip kernel. The real kernel, which costs the same on any picture. |
| `chain: tone map, two passes, wall time` | The same tone map as its own pass between the two passes through RGB, as when it shares a chain with a stage that needs the texture. |
| `sei: HDR10 scan of a 250 KB key frame` | The in-band scan for the HDR10 SEI. |
| `upscale: 480p to 2160p, automatic, wall time` | The `upscalesLowResolutionVideo` stage on a 16:9 DVD frame (720x480) for a 3840x2160 display: VT super resolution at the largest factor the device offers, then Lanczos-3. Without a factor, Lanczos-3 alone. |
| `upscale: 720p to 2160p, automatic, wall time` | The same stage on a 1280x720 frame. Playback runs Lanczos-3 alone at 720p (AE#1229); the case shows what the ML pass would cost there. |
| `upscale: 480p to 2160p, Lanczos, wall time` | The separable Lanczos-3 (`upscaleScaler = .lanczos`) on the DVD frame. |
| `upscale: 480p to 2160p, EWA Lanczos, wall time` | The same with `ewaLanczos`, forced onto the any-ratio kernel. Playback never runs EWA at this ratio (16/3 across); the case shows why. |
| `upscale: 720p to 2160p, Lanczos, wall time` | The separable Lanczos-3 on the 720p frame. |
| `upscale: 720p to 2160p, EWA Lanczos, wall time` | The same with `ewaLanczos`, on the kernel generated for 3x. |
| `upscale: 1080p to 2160p, line art, wall time` | `upscaleScaler = .lineArt` on a 1920x1080 frame, upscale network only (its lower rung). |
| `upscale: 1080p to 2160p, line art with restore, wall time` | The same with the restore pass and the highlight clamp, the default rung (mode A, small). |
| `upscale: 1080p to 2160p, line art M, wall time` | The bare upscale network in the medium size (`LoadOptions.lineArt`, AE#1317). |
| `upscale: 1080p to 2160p, line art M with restore, wall time` | Mode A in the medium size. |
| `upscale: 1080p to 2160p, line art L, wall time` | The bare upscale network in the large size. |
| `upscale: 1080p to 2160p, line art L with restore, wall time` | Mode A in the large size, the heaviest rung. |
| `upscale: 720p to 2160p, line art L with restore, wall time` | Mode A large on a 1280x720 frame: 2x to 2560x1440, then bilinear. |
| `upscale: 1080p to 2160p, Lanczos, wall time` | `upscalesFullHDVideo` (`.lanczos`) on a 1920x1080 frame. |
| `upscale: 1080p to 2160p, EWA Lanczos, wall time` | The same with `ewaLanczos` (libplacebo's `ewa_lanczos`), on the kernel generated for 2x. |
| `upscale: 1916x1036 to 2160p, EWA Lanczos, wall time` | A cropped rip a few samples off 2x, on the 2x kernel, centered in 3840x2076 with a border. |
| `upscale: 1904x800 to 2160p, EWA Lanczos, wall time` | A crop 32 samples off 2x, on the any-ratio kernel. |

The upscale cases build the stage playback builds for that plan, with its VT session and Lanczos scaler, and wait for each frame's ML pass. Their note names the plan's steps (for example `1280x720 -> ML 2x 2560x1440 -> Lanczos 3840x2160`) and the median ML and GPU time. A case is skipped with the reason when the device cannot build it: every upscale case needs OS 26 and real hardware. The display size is fixed, so `--iterations` is the only flag that changes them.

**Verdict.** A case regresses when:

- its median grows by more than the tolerance and by more than 50 us. Below that the same build moves between runs: in-place tagging measured 18 us, then 48 us, on the A12 Apple TV;
- or it ran in the baseline and is skipped or missing now. A broken frame chain reports its cases as skipped, and that must not pass.

Each regression is printed with its reason. Compare reports from the same device only; the tool prints a note when the device or picture size differ. The rule is `PerFrameBenchmarkReport.regressions(against:tolerance:)`.

| Exit | Meaning |
|---|---|
| 0 | No regression, or no baseline given. |
| 1 | At least one regression, or a report could not be read or written. |
| 64 | Bad arguments. |

On an Apple TV, a host calls `AetherEngine.runPerFrameBenchmarks` and saves the report as JSON (`PerFrameBenchmarkReport` is `Codable`), and `--compare` checks it on the Mac. Measured numbers are in [measurements.md](measurements.md#per-frame-cost-of-the-software-path-ae957).

## Fixtures

For repeatable runs, `Scripts/fetch-fixtures.sh` generates synthetic FFmpeg test clips in `./Fixtures/`: the four codec paths (H.264 SDR, HEVC HDR10, AV1, VP9) plus clips for specific tests (restart witnesses, A/53 captions, in-band parameter sets, B-frame cue axis, long first GOP, EAC3 bridge, audio tail). The script's header lists each file. Real-world DV / Atmos / multichannel sources go in `./Fixtures/user/` (gitignored).

**Seeds for `live` and `dvr`.** Nothing generates these. `live` and the native leg of `dvr` read an H.264 MPEG-TS clip at `Fixtures/user/h264-ts-sample.ts` (`live --seed` overrides it), and exit 1 without it. The software leg of `dvr` also needs `Fixtures/user/h264-aac-ts-sample.ts`; when it is missing, `dvr` prints the ffmpeg command that derives it from the first.

## Moved sections

### What the picture probe settled (AE#418, AE#481)

Moved to [Measurements › Picture probe and segment placement](measurements.md#picture-probe-and-segment-placement-ae418-ae481).

### The advertised TARGETDURATION and the window depth (AE#374)

Moved to [TARGETDURATION and window depth](#targetduration-and-window-depth---target-duration---window), with the tables in [Measurements](measurements.md#hlsfixture-targetduration-and-window-depth-ae374-ae447).

### Pricing the bounded start (AE#594)

Moved to [Measurements › pricing the bounded start](measurements.md#hlsfixture-pricing-the-bounded-start-ae594).

### An origin that delivers late (AE#684)

Moved to [A late-delivering origin](#a-late-delivering-origin-scriptshls-burst-originpy), with the tables in [Measurements](measurements.md#hlsfixture-an-origin-that-delivers-late-ae684-ae686).
