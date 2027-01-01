# CLAUDE.md

Guidance for Claude Code (local sessions and the GitHub review/triage bot) working in this repository.

## What this is

AetherEngine is a Swift package that plays video and audio on Apple platforms (iOS 17.4+, tvOS 17.4+,
macOS 14.4+, visionOS 1+, Mac Catalyst). FFmpeg demuxes and, where needed, decodes; Apple's native stack displays.
Two first-party hosts consume it, [Sodalite](https://github.com/superuser404notfound/Sodalite)
(Jellyfin client, tvOS + iOS) and [AetherPlayer](https://github.com/superuser404notfound/AetherPlayer)
(macOS), plus third-party apps listed in the README. Hosts pin releases by commit SHA.

Read before changing anything non-trivial:

- `docs/guide.md` and `docs/installation.md`: how a host uses the engine (the README is only an overview).
- `docs/architecture.md`: the playback pipelines in overview; `docs/architecture-native.md` and
  `docs/architecture-software.md` go deep on each path.
- `docs/source-map.md`: which source file owns what.
- `docs/measurements.md`: the dated measurements and history behind the rules in the other docs.
- `docs/api.md`: the public surface and the host contracts.
- `docs/formats.md`: per-format behaviour, Dolby Vision / HDR, audio routes.
- `docs/cli.md`: `aetherctl`, the headless harness that runs the real engine on macOS.
- `CONTRIBUTING.md`: test conventions and the doc-coverage tests.

## Build and test

```bash
swift build
swift test > /tmp/t.log 2>&1; echo "EXIT=$?"
grep -E "Executed .* with [0-9]+ failures|Test run with" /tmp/t.log | tail -3
swift test --enable-all-traits --scratch-path .build-alltraits
swift test --disable-default-traits --scratch-path .build-notraits
```

`swift test` runs **two** runners, XCTest and swift-testing. The green swift-testing summary line
says nothing about the XCTest half, and an XCTest failure still ends the process with 1. Never judge
a run through a pipe (`| tail` returns tail's exit code); read the real exit code.

Six package traits (`TrueHDObjectAudio`, `DTSXObjectAudio`, `DualLayerDolbyVision`,
`DolbyVisionStillReshaping`, `DolbyVisionFelCurves`, `BitstreamMediaClock`) are off by default, except `DolbyVisionStillReshaping`, which is on. Code behind a trait must compile both ways; CI
tests without any trait and with all of them, and builds the default for the tvOS + visionOS
simulators. The simulator has no hardware video decoders, so a `-12906` there is not a device finding.

To verify a playback change against real media, use `aetherctl` (`swift run aetherctl`, commands in
`docs/cli.md`), not only unit tests.

## Architecture in one paragraph

Native AVPlayer is the default route: the engine demuxes with FFmpeg and serves HLS (fMP4) from a
local loopback server, so HEVC / H.264 / hardware AV1 keep Dolby Vision, HDR and Atmos signalling.
AV1 without hardware decode (and all AV1 on tvOS, AE#1144), interlaced or MVC-carrying H.264, Dolby Vision Profile 7 FEL (when
requested and built in) and every codec the native route does not carry (VP9, VP8, MPEG-2, VC-1, ...)
go to the software host (dav1d / libavcodec into `AVSampleBufferDisplayLayer`).
Audio is stream-copied where Apple can play it and otherwise bridged (FLAC, or APAC for rendered
object audio). Audio-only sources have their own pipeline. Subtitles are emitted as cues; the host
draws them. The engine draws no UI.

## Rules that are load-bearing

- **Playback bugs are fixed in the engine, never by asking hosts to compensate.** A change that adds
  host-side compensation is the wrong direction.
- **Every change updates the docs in the same commit, and every merge checks it.** Behaviour, API,
  format, CLI and file changes each go to the page that owns the topic (see the list at the top); a
  topic nobody describes yet gets a section where a reader would look. The CHANGELOG entry is not the
  documentation. An external PR's doc text is checked at merge time for the right file (the docs may
  have been restructured since the branch started) and for the house style below.
- **Public API needs documentation in the same commit.** `PublicAPIDocumentationTests` fails for any
  public member not named in `README.md` or `docs/`; a symbol public only for the CLI or tests goes
  in its `notHostAPI` list with a reason. Numbers quoted in docs are pinned by
  `DocumentedConstantsTests`. Relative links are checked by `Scripts/check-doc-links.py`, and
  `Scripts/check-source-map.py` fails for a source file `docs/source-map.md` does not name.
- **`CHANGELOG.md` gets an entry under `[Unreleased]`** for every user-visible change, in the style
  of the existing entries (bold one-line summary, then what was broken and what happens now).
- **Codec routing is "software unless native really carries it".** Two lists that do not cover each
  other are a hole, not a fallback. `AV_CODEC_ID_NONE` (an audio-only source) stays native.
- **`.ended` is terminal.** Seek and play are no-ops there by contract; replay is a reload. Do not
  soften this in the engine. The one exception: a seek made on the AVPlayer itself (AVKit, native PiP,
  `currentAVPlayer`) that moves the item off its end puts the state back on the transport (AE#1353),
  because AVPlayer really is playable again there.
- **The engine is one instance per host session and gets reused.** Stale state between two loads
  almost always traces back to teardown (`stopInternal`).
- **Text subtitles arrive as ASS** (libavcodec converts SRT, WebVTT and teletext). Never write a
  per-format parser.
- **Matroska cues are not sync points**: `AVINDEX_KEYFRAME` lies for MKV; verify keyframes.
- **AVPlayer places segments by playlist**, not by fetch. Without `EXT-X-INDEPENDENT-SEGMENTS` a cold
  exact seek starts 1 to 3 segments early, more for a longer GOP; a VOD media playlist on a
  keyframe-aligned plan declares it, so its seeks start at the target segment (AE#1128).
- Every Dolby Vision RPU passes `DoviRpuGuard` before libdovi parses it.

## Conventions

- Conventional Commits (`feat(audio):`, `fix(demuxer):`, `chore(deps):`, `docs:`, `test:`, `ci:`).
- No em-dashes anywhere (code, comments, commits, docs). Use commas, periods or parentheses.
- Write for humans, in docs, comments, commits and changelog alike: the answer first, short sentences,
  everyday words, one idea per paragraph, tables and lists over run-on paragraphs, no storytelling
  (an incident becomes one clause plus its issue ref). The README stays a short overview; depth goes
  into the right file under `docs/`. New facts are added in the same plain style, not appended as a
  long paragraph.
- Comments explain WHY, sparingly. Long comments exist where a measurement backs a decision; keep
  the measurement when touching such code.
- `internal` is not public contract and can change in any release.
- Tests: file named after the BEHAVIOUR, not the issue (the issue number goes in the test name);
  wait with `waitFor` from `Tests/AetherEngineTests/Support/TestWaiting.swift`, never with a sleep;
  blocking syscalls never on the test's own thread. Details in `CONTRIBUTING.md`.
- Releases (tag + GitHub Release + host pin bumps) are cut by the maintainer only.
