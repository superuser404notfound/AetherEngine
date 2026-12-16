# Shared source bytes: code map and bench guide

Companion to [shared-source-bytes-spec.md](shared-source-bytes-spec.md). It lists where every piece the spec touches lives today, the constants it depends on, the tests that guard it, and how to reproduce the measurements. Line numbers are against upstream `main` `66aaed03` (release 7.83.1) and will drift; search for the symbol when a number is off.

## Read first

In this order, about an hour:

1. `CLAUDE.md` and `CONTRIBUTING.md`: house rules (docs in the same commit, CHANGELOG entry, no em-dashes, tests with `waitFor` and no sleeps, Conventional Commits).
2. [architecture.md, Threads and owners](../architecture.md#threads-and-owners) and [Byte-reader callback scheduling](../architecture.md#byte-reader-callback-scheduling): which thread reads, which queue delivers.
3. [architecture-native.md, Source connections](../architecture-native.md#source-connections): the six origin mechanisms the store must respect.
4. [architecture-native.md, Subtitle cue pipeline](../architecture-native.md#subtitle-cue-pipeline): harvest, store, drain, the forward prefetcher and link sharing.
5. [architecture-native.md, Seeks and the segment cache](../architecture-native.md#seeks-and-the-segment-cache) and [Restarts keep the same timeline](../architecture-native.md#restarts-keep-the-same-timeline): what a restart does to the pump.
6. [api.md, Cue retention](../api.md#cue-retention) and the `LoadOptions` reference for `forwardBufferSegments`, `sessionCacheByteBudget`, `retainsSessionCacheAfterStop`, `heldSourceConnection`, `sequentialOrigin`.

## Readers that open the source

Every one of these builds a `Demuxer`, whose `open(url:...)` creates its own `AVIOReader` in `Demuxer.openHTTPStream`. The profile decides the reader's mode and label (the label is what `[AVIOReader] <label> conn start` log lines show).

| Reader | Opened in | Profile | Label |
|---|---|---|---|
| Producer pump (native) | `HLSVideoEngine` session open; profile from `AetherEngine.basePlaybackOpenProfile` (`AetherEngine+Loading.swift:16`) | `playback` (`Demuxer.swift:210`) | `pump` via `withReaderLabel` |
| Producer reopen | `HLSVideoEngine.registerRestartReopenDemuxer` (`HLSVideoEngine.swift:6234`) | `restartReopen` (`Demuxer.swift:322`) | |
| Software host demux | `AetherEngine+Loading.swift` (`Demuxer()` near 2711, 2833) | `playback` | |
| Subtitle forward prefetcher and landing reader | `AetherEngine.runSubtitleForwardPrefetchSession` (`AetherEngine+Subtitles.swift:1098`), started by `startSubtitleForwardPrefetcher` (`:886`) | `subtitleSideDemuxer` (`Demuxer.swift:359`) | `prefetch` |
| Native WebVTT subtitle readers | `AetherEngine.runNativeSubtitleReaders` (`AetherEngine+Subtitles.swift:2448`) | `subtitleSideDemuxer` | |
| I-frame side reader | `IFrameSideReader.readyDemuxer` (`Video/IFrameSideReader.swift:94`), profile set at `HLSVideoEngine.swift:4567` | `iFrameSideDemuxer` (`stillExtraction` relabelled) | `iframe` |
| Keyframe still ladder | `Video/KeyframeStillLadder.swift` (`enum KeyframeStillLadder`), ticked by `LiveTelemetrySampler` (`Diagnostics/LiveTelemetrySampler.swift:469`) | `stillExtraction` | `extract` |
| Host frame extractor | `AetherEngine.makeFrameExtractor()` (`FrameExtractor/AetherEngine+FrameExtractor.swift:112`) | `stillExtraction` | `extract` |
| Attachment side reader | `AetherEngine+DeferredAttachments.swift:142` | `attachmentSideReader` (`Demuxer.swift:338`) | |
| Atmos confirmation | `AtmosConfirmationWorker.confirmAtmosForOneTrack` (`Audio/AtmosConfirmationWorker.swift:184`) | its own | |
| Probe | `AetherEngine+Probe.swift` (`probeOpenProfile` at `:360`) | `playback` with a probe budget | |
| Dolby Vision audits and probes | `Video/DolbyVisionRecordAudit.swift`, `Video/AetherEngine+FelProbe.swift`, `AetherEngine+EnhancementLayerProbe.swift`, `Video/DoviResidualSurvey.swift`, `Video/CompositorPreviewBuilder.swift` | `dolbyVisionRecordAuditDemuxer` and others | |

## Byte paths inside `AVIOReader`

File: `Sources/AetherEngine/Demuxer/AVIOReader.swift` (about 7,250 lines; the type starts at `:41`).

| Piece | Where | What to know |
|---|---|---|
| Modes | Header comment `:6` | Persistent (playback), seekable chunked (stills), streaming (no length) |
| `init` | `:1611` | Takes every tuning knob the profile carries. The store reference goes here |
| `read(into:size:)` | `:2713` | Dispatches to the mode |
| `readPersistent` | `:2823` | The pump's path: window, detour, re-anchor, far-forward seek handling (`:3150`, `:3332`) |
| `readSeekable` | `:2731` | Still and I-frame reads in discrete ranges |
| `readStreaming`, `startStreamingDownload` | `AVIOReader+ForwardOnly.swift:10`, `:100` | Sequential: one GET, written into the store once its length is known |
| Detour serve | `:3767` | Serves from `DetourBlockCache` or fetches one 4 MiB block |
| Detour fetch | `:3830` | One ranged GET over the pooled session, with the interactive budget |
| `DetourBlockCache` | `:6413` | Fixed 4 MiB block LRU, spill on seek (`insertSpilled`, `:6487`), idle sweep, growth on cyclic misses (#909). The natural seam for the store |
| `detourCache` instance | `:1256` | One per reader today |

Constants the spec depends on:

| Constant | Where | Value |
|---|---|---|
| `persistentRangeBytes` | `:685` | 32 MiB per ranged persistent request |
| `winHighWaterDefault` | `:676` | 16 MiB window before the connection parks |
| `detourBlockSize` | `:846` | 4 MiB (the store's block size) |
| `detourMaxBlocks` | `:847` | 8 blocks resting |
| `headSpanMaxBytes` | `:810` | 4 MiB bounded resumed head |
| `tailPrefetchBytes` | `:821` | 64 KiB tail beside the head (range 64 KiB to 4 MiB) |
| `boundedConnectionsPerHost` | `:57` | 2 (detour, probes, tail) |
| `longLivedConnectionsPerHost` | `:62` | 64 |

Other byte holders:

| Type | File | Role |
|---|---|---|
| `ChunkedByteWindow` | `Demuxer/ChunkedByteWindow.swift:12` | The persistent window as delivered chunks (AE#619) |
| `ResidentSpan` | `Demuxer/ResidentSpan.swift:19` | Bytes in memory a read can be served from (open window across a parse seek, the tail) |
| `SourcePrewarmStore`, `InFlightPrewarm`, `PrewarmedSource` | `Demuxer/SourcePrewarmStore.swift:122`, `:42`, top | Cross-load handoff of head and tail (#551) |
| `SourceContentLengthCache` | `Demuxer/SourceContentLengthCache.swift:16` | Length shared across opens (#112), 8-entry LRU |
| `OriginRequestBudget` | `Demuxer/OriginRequestBudget.swift:42` | Per-origin request slots, learned limits, pacing (#377) |
| `SegmentCache` | `Video/SegmentCache.swift:19` | The producer's OUTPUT (fMP4 segments), on disk. Not source bytes |
| `SoftwarePacketReadAhead` | `Native/SoftwarePacketReadAhead.swift` | The software host's compressed packet cache, above the reader |

## Opening a reader: the plumbing seam

- `struct DemuxerOpenProfile` (`Demuxer/Demuxer.swift:26`) carries every per-open setting. Chainable modifiers already exist: `withReaderLabel`, `asSideReader(label:)`, `withProbeBudget`, `withSequentialOrigin`, `withHeldSourceConnection`, `skippingAttachments`, `withRequestHeaders` (`:191`), `withDecryption`. Add `withSourceByteStore(_:)` the same way. `sourceStorePriority` says how the profile's reader ranks in the store: only `playback` (and the pump profiles made from it) is `.playback`, and `asSideReader(label:)` is the one way to make a side reader from it. `openHTTPStream` passes it to `AVIOReader(storePriority:)`; the label is only for the log.
- `Demuxer.open(url:extraHeaders:profile:isLive:...)` (`:914`) leads to `openHTTPStream` (`:1170`), which builds the `AVIOReader` from the profile. Pass the store there.
- The session builds the pump's profile in `AetherEngine.basePlaybackOpenProfile` (`AetherEngine+Loading.swift:16`), and `HLSVideoEngine` keeps it for reopens. Create the store where the session is created and chain it on there.

## Subtitle side readers and link sharing

| Piece | File |
|---|---|
| Harvest tap on the pump | `HLSSegmentProducer.subtitleTapStreamIndices`, `subtitleTapObserver` (`Video/HLSSegmentProducer.swift:1587`) |
| Packet store | `Subtitles/SubtitlePacketStore.swift` |
| Forward prefetcher loop and positioning | `Subtitles/SubtitleForwardPrefetcher.swift:18` (`reposition`, `LandingWindow`) |
| Session runner | `AetherEngine.runSubtitleForwardPrefetchSession` (`AetherEngine+Subtitles.swift:1098`) |
| Read step and link yield | `Subtitles/SideReaderLoop.swift:8` (`readNext` `:18`, `yieldLink` `:41`) |
| Policy, gate, arbiter | `Subtitles/SideReaderLinkPolicy.swift` (`SideReaderLinkPolicy` `:23`, `SideReaderLinkGate` `:69`, `SideReaderLinkArbiter` `:108`) |
| When the prefetch runs | `AetherEngine.maximumSubtitleAdvanceSeconds` (`AetherEngine.swift:5157`), `syncSubtitleForwardPrefetchWithAdvanceReach` (AE#1015) |

Policy constants: `SideReaderLinkPolicy.maxYieldSeconds` 60 (the valve, `:40`), `SideReaderLinkPolicy.anchorGraceSeconds` 8 (`:35`), `SideReaderLinkArbiter.valveGrantSeconds` 10 (`:117`). Lead: `AetherEngine.subtitleDrainLeadSeconds` 60 (`AetherEngine.swift:2004`) plus `subtitleForwardPrefetchLeadMarginSeconds` 15 (`:2015`); 270 s while the OCR worker is armed. `syncSubtitleForwardPrefetchWithAdvanceReach` is at `AetherEngine+Subtitles.swift:861`. Prefetch telemetry: `Diagnostics/SubtitlePrefetchTelemetry.swift`.

## Session lifecycle hooks

| Hook | Where | Use for the store |
|---|---|---|
| `stopInternal` | `AetherEngine.swift:10683` | End the store: release claims, wake waiters, free memory, delete disk blocks |
| 1 Hz tick | `LiveTelemetrySampler` (`Diagnostics/LiveTelemetrySampler.swift:469` calls `tickKeyframeStillLadder`) | Update the `playhead` and `pumpAhead` pins |
| Video lead | `HLSVideoEngine.contiguousForwardReadAheadSeconds(playlistSeconds:)` (`Video/HLSVideoEngine.swift:3752`; used by `KeyframeStillLadder.minimumForwardBufferSeconds`, `KeyframeStillLadder.swift:93`) | The 30 s floor for the valve rule |
| Disk budget | `HLSVideoEngine.sessionRetentionBudgetBytes` (`Video/HLSVideoEngine.swift:1450`) | The store's disk tier shares it |
| Cache status | `SessionCacheStatus` (`SessionCacheStatus.swift:47`) | New store fields |
| Parking | `LoadOptions.retainsSessionCacheAfterStop` (`PlayerState.swift:1443`), `normalizedForSessionParking` (`:1451`) | Retained sessions; normalize the new options out of the key |

## Tests to read before writing code

| Area | Files in `Tests/AetherEngineTests` |
|---|---|
| Detour cache, window, spans | `DetourBlockCacheTests`, `DetourBlockBudgetTests`, `DetourOriginTicketTests`, `Issue619ChunkedByteWindowTests`, `ResidentSpanTests`, `FragmentHeaderFetchTests` |
| Prewarm | `SourcePrewarmStoreTests`, `Issue551RedirectHandoffTests`, `Issue550CuePrewarmPolicyTests` |
| Origins | `Issue377HeldConnectionTests` and the other `Issue377*`, `Issue732PersistentHTTP1Tests`, `ForwardOnlyHeadIsKeptTests`, `DemuxerProfileTests` |
| Subtitle side readers | `Issue151SubtitleForwardPrefetchTests`, `Issue1022LandingWindowTests`, `Issue220PrefetchTimeBaseTests`, `Issue230PrefetchReadPositionParkTests`, `Issue240SideReaderLinkPriorityTests`, `Issue1031SplitOffsetReachTests` |
| I-frames | `IFrameSideReaderTests`, `IFrameRenditionTests`, `IFrameSessionTests`, `IFrameRenditionEligibilityTests` |
| Restarts and parking | `Issue169*`, `Issue1095ParkedSessionCacheTests`, `Issue276RetainedCoverageTests` |
| Encryption | `ClearKeyCENCDecryptionTests` |

Test support in `Tests/AetherEngineTests/Support`:

| Helper | Use |
|---|---|
| `RangeFilesOrigin.swift` | Loopback origin with `Range` support that records every request and its headers. Extend with served byte counts for the dedupe assertions |
| `KeepAliveRangeOrigin.swift` | Keep-alive range origin that counts open connections |
| `HeldHTTPOrigin.swift`, `CannedHTTPOrigin.swift`, `ProbeHTTPTestOrigin.swift`, `PythonOrigin.swift` | Other origin shapes |
| `TestWaiting.swift` | `waitFor`: the only way to wait in a test |
| `OffCooperativePool.swift`, `OwnThread.swift` | Running blocking work off the cooperative pool |
| `EngineLogCapture.swift` | Asserting on `EngineLog` lines |
| `OneSecondGOPFixture.swift`, `LongGOPTransportStreamFixture.swift` | Generated fixtures |

## Bench: reproducing the numbers

### Fixtures

Synthetic, generated locally, never committed (large). The subtitle fixture used for the 15 December 2026 numbers:

```bash
mkdir -p /tmp/ssb && cd /tmp/ssb
python3 - <<'EOF'
with open('subs.srt', 'w') as f:
    for i in range(36):
        a = i * 5; b = a + 3
        f.write(f"{i+1}\n00:{a//60:02d}:{a%60:02d},000 --> 00:{b//60:02d}:{b%60:02d},000\nLine {i+1}\n\n")
EOF
ffmpeg -hide_banner -loglevel error -y \
  -f lavfi -i "testsrc2=size=1920x1080:rate=24,noise=alls=12:allf=t" \
  -f lavfi -i "sine=frequency=440:sample_rate=48000" -i subs.srt -t 180 \
  -map 0:v -map 1:a -map 2:s \
  -c:v libx264 -preset veryfast -b:v 12M -minrate 12M -maxrate 12M -bufsize 12M \
  -x264-params "keyint=240:min-keyint=240:scenecut=0:nal-hrd=cbr" -pix_fmt yuv420p \
  -c:a aac -b:a 128k -ac 1 -c:s srt -metadata:s:s:0 language=eng motion.mkv
```

The noise filter keeps the encoder at its rate; without it a test pattern compresses to almost nothing. For a 2 s GOP variant use `keyint=48:min-keyint=48`. For PGS, the existing PGS fixtures in the tests are the starting point.

### Origin

```bash
python3 Scripts/slowrange.py /tmp/ssb/motion.mkv 48954 3000 0.1 > /tmp/ssb/origin.log 2>&1 &
```

The rate is shared across all connections (a real link), and every response pays the delay (a real round trip). The log has one `SERVED a-b (n bytes)` or `CLOSED after n of ...` line per response: sum them for origin bytes, and union the ranges for unique bytes.

### Runs

```bash
swift build --product aetherctl
.build/debug/aetherctl play http://127.0.0.1:48954/motion.mkv --seconds 150 --start-position 30 \
  --subs eng                                   # default advance reach 60: the second reader runs
.build/debug/aetherctl play http://127.0.0.1:48954/motion.mkv --seconds 150 --start-position 30 \
  --subs eng --subtitle-advance-reach 0        # no forward prefetcher
.build/debug/aetherctl play http://127.0.0.1:48954/motion.mkv --seconds 150 --start-position 30 \
  --subs eng --seek-after 20 --seek-every 25 --seek-pattern 90,60,120 --seek-count 3
```

Read per run:

- `final t=` on the last lines: the position reached.
- `PHASE` lines: start time, rebuffers, seek waits (`seeking` to the next `playing`).
- `[AVIOReader] <label> conn start gen=` lines (`AVIOReader.swift:4881`): connections per reader label (`pump`, `prefetch`, `iframe`, `extract`).
- `#151 forward prefetch yielded the link` lines: valve take-backs.
- The tick lines' `origin=` field: bytes the engine pulled from the origin so far.

### Baseline (15 December 2026, upstream `7927455b`, progressive delivery on)

| Run | Position reached | Valve take-backs | Prefetch connections |
|---|---|---|---|
| No subtitles | 63.3 s | none | 0 |
| SRT, reach 60 | 46.3 s | 2 | 2 |
| SRT, reach 0 | 63.3 s | none | 0 |
| SRT, reach 60, three seeks | 124.4 s | 1 | 4 |
| SRT, reach 0, three seeks | 134.9 s, 137.8 s | none | 0 |

Each run was made twice with the same result unless two values are shown.

## Pitfalls seen while reading the code

- **The pump's park (#102).** The pump stops reading a few seconds past what the segment window needs; the harvest tap sees only what the pump reads. Do not change the park to make the store work; the store works with it.
- **Matroska reads every block.** A "subtitle only" demuxer with every other stream discarded still pulls each block off the wire (`matroska_parse_cluster`); only `matroska_parse_block` honours the discard. That is why the side reader costs a full second download, and why sharing has to happen below the demuxer.
- **Matroska cues are not sync points** (`AVINDEX_KEYFRAME` lies for MKV). The store is byte-level, so it is not affected, but any "jump the pump to the next resident run" logic must leave keyframe verification to the producer.
- **Request slots.** `OriginRequestBudget` is shared by every reader and partitions across live pipelines. A store hit must not take a slot; a network fetch must, as today. Learned limits (429, 503, 509) must keep working.
- **Header rotation (AE#792).** Readers re-read headers per request from `RequestHeaderStore`. The store's key must not include the rotating header values.
- **Redirect pinning (#12).** The pinned target and its expiry ladder decide which URL serves the bytes; the store keys by source offset, not by URL.
- **Teardown.** Stale state between loads almost always traces back to `stopInternal`. End the store there, and test a reload while readers are waiting on claims.
- **No timing tricks.** Waits end on events (resident, claim released, parked, aborted) or on the reader's existing deadlines. Never add a sleep, a debounce or an "ignore for N ms" window, in code or tests.
- **Logs never carry tokens.** Host and port only, as the redirect-hop logging does.

## House rules checklist for each pull request

- Conventional Commit subject (`feat(io): ...`, `fix(demuxer): ...`, `docs: ...`, `test: ...`).
- No em-dashes anywhere.
- Docs updated in the same commit, in the page that owns the topic; a CHANGELOG entry under `[Unreleased]` for user-visible changes.
- New public API named in `docs/api.md` (`PublicAPIDocumentationTests`); numbers quoted in docs pinned in `DocumentedConstantsTests`.
- `python3 Scripts/check-doc-links.py`, `python3 Scripts/check-source-map.py`, `python3 Scripts/check-test-hygiene.py` pass; every new source file named in `docs/source-map.md`.
- `swift test` and `swift test --enable-all-traits --scratch-path .build-alltraits` green, read by exit code (not through a pipe).
- Code behind a package trait compiles both ways.
