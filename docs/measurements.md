# Measurements

This page keeps the dated measurements behind the rules in the other docs. Read it to learn why a rule is what it is, or to repeat a measurement.

- Each rule lives on its own page, in the present tense. This page keeps the numbers, the engine versions and the rounds that led to it.
- Each entry opens with what was measured and what it decided, then links the current rule.
- Nothing here is a contract: a later engine may read differently.

**Contents**

- [aetherctl and harness measurements](#aetherctl-and-harness-measurements): readings taken with the CLI and its fixtures
- [Engine architecture](#engine-architecture): the evidence behind the architecture pages
- [Host API](#host-api): live join, subtitle reach and API history behind api.md

## aetherctl and harness measurements

Measured with [`aetherctl`](cli.md) and its fixtures. Each entry names the command it was taken with.

### Cold opens, resumes and seeks (2026-12-13)

Measured on macOS arm64 in Release. Interrupting the previous read and the early Matroska index lookup shortened startup and seek waits. See [source connections](architecture-native.md#source-connections).

- `aetherctl play` reached the first frame in 0.20 s, down from 0.33 s, and playing in 0.23 s, down from 0.45 s. No frames dropped (`drop=0`). `open_input` took 1 ms and `find_stream_info` took 11 ms.
- With `slowrange.py`, a far seek waited 1 ms for the old producer (`stopWait`), down from 77 ms. A prewarmed open took 14 ms, down from 22 ms.
- `aetherctl bench --compare` measured 8.7 us per renderer sample buffer, down from 13.3 us.

### play: fastZap against an own origin (AE#374)

Measured: behind an origin of its own, a fastZap join serves on the upstream's TARGETDURATION, not on the engine's finer re-cut. Driving that shape is why `play` got the profile switch (`--standard-join`).

Current rule: [cli.md › Live join and cushion](cli.md#live-join-and-cushion).

`live` has carried the profile switch for its own raw-TS fixture since AE#195, but that fixture has no upstream playlist. The served `#EXT-X-TARGETDURATION` is floored by the UPSTREAM's observed arrival cadence (`LiveCadencePolicy`), and that floor sizes the holdback the first serve waits for. So fastZap against an origin of one's own, the shape a downstream player actually ships, could not be driven from here at all. Measured on the same 1 s-GOP seed, `--preroll 0 --realtime`:

- Raw TS with no playlist serves at 1.325 s on TARGETDURATION 1 (holdback 3 s, full cushion). Since AE#670 the engine's own GOP-bound cut carries 1.5x headroom, so that row now seals at 2.
- The same content behind an `hlsfixture` origin cutting 2 s segments serves on TARGETDURATION **2** (holdback 6 s), although the engine re-cut it at 1 s.

### play: the decode-path lever (#461)

No measurement, a change of lever: `play --sw` now sets `LoadOptions.preferredDecodePath = .software`, the shipping per-session lever.

Current rule: [cli.md › Software path](cli.md#software-path---sw).

Before #461, `play --sw` drove the process-global `setForceSoftwarePathForTesting` hook, which `live --sw` and `dvr` still use.

### play: the live-start hold (AE#440)

Measured: the live-start hold (a still first picture before playback rolls) does not reproduce on this harness, and that is itself the finding. `--live-start-immediately` therefore only drives the engine end of a device A/B.

Current rule: `--live-start-immediately` in [cli.md › Live loads](cli.md#live-loads).

Measured on 6 window geometries against the raw-TS fixture at `--realtime --preroll 0` (a shallow window under the holdback, a window exactly at it, and a deep window from `--preroll 6/12/30`): the gap between `layer.isReadyForDisplay=true` and `timeControlStatus=playing` stayed between 10 and 60 ms every time, against 1.5 to 2.8 s reported on an Apple TV 4K over the same shape. Loopback answers at memory speed, so AVPlayer's buffering-rate evaluation concludes at once. So the flag proves nothing from a Mac. The device A/B has since run (AE#440, on 6.53.0), and it is what turned the default on. See the live-join section of `api.md` for its numbers.

### play: audio delay rounds (AE#464)

Measured: `play` reproduces the AE#464 audio-delay defects without hardware. Each round below shows the log before and after its fix.

Current rule and the healthy readings: [cli.md › Audio delay](cli.md#audio-delay---audio-delay---switch-audio-delay).

**Round 2 (`--paused`, three presses in one turn).** `--switch-audio-delay` is repeatable and `--paused` mounts with `autoplay = false`; together they reproduce the round-2 pair of AE#464 without hardware.

- `--paused --host-calls play` is a host that owns transport (mounts paused, plays next to its own load). The rebuild the engine raises for a nudge has no such caller. Before the fix, item #2 settled `timeControlStatus=paused reason=- t+0.00s`, never reached `playing`, and the producer parked on `#65 backpressure PARK (advance) ... (consumer paused)`, while the run still ended `VERDICT: OK`. After it: `#2 timeControlStatus=playing t+0.06s`.
- Three presses inside one runloop turn (`--switch-audio-delay 50@15000 --switch-audio-delay 100@15003 --switch-audio-delay 150@15006`) stack three reloads, two superseded by generation. Before the fix the survivor loaded `startPos=nil` and cut `seg0+` on a session 14.90 s in. After it: `startPos=14.90s`, `initial producer anchored at idx=3` and `seg3+`.

**Round 3 (three presses at the SAME delay).** `--switch-audio-delay 50@15000 --switch-audio-delay 100@15000 --switch-audio-delay 150@15000` is the in-flight latch's arm.

- Before: four loads dispatched, two `load superseded`, and two `AE#464: the re-cut at the playhead failed (CancellationError())` lines naming values (+50 ms, +100 ms) that were already superseded. The session then sat at `state=paused cur=14.90` from t=15 to t=19 and still ended `VERDICT: OK`.
- After: two loads, zero superseded, two `folded into the re-anchor already in flight` lines, the same `cutting seg3+ with audio delay +150 ms`, and the session playing through.
- The paused half was the transport park: a rebuild stacked behind one in flight read `.loading` and had no host to ask, so it wrote `autoplay = false` onto a session that was playing.

**`--reload-applying autoplay=false`** drives the third answer a correction can give: neither applied nor refused. Before round 3 the field was named inside `#460: reload applying httpHeaders, autoplay` and then overwritten. Now it gets `#460: autoplay not applied, the session owns it`. The run prints the returned partition next to it (`#460 outcome applied=[] sessionOwned=[autoplay] rebuilt=false`). Since round 4 no rebuild follows: the session plays on without a `#361 startup` line, where it used to pay a full one for a field it decides itself.

**Pressing into a rebuild window.** `--reload-applying-at 14990 --switch-audio-delay 150@15000` aims a press squarely into a rebuild window, where `videoRoute` is `.none` because there is no route to ask. That used to answer `this session's audio timestamps are not the engine's to move (route=none)` one line above the muxer cutting with the value. Now it answers `set while the session is being rebuilt; the load in flight reads it from the options and delivers it`.

**Round 5 (two presses a re-anchor apart).** `--switch-audio-delay 50@15000 --switch-audio-delay 100@15060`; the band is 50 to 90 ms on an M1 against a 300 s H.264 + AAC fixture. The second press arrives after the first rebuild has returned and written `.playing`, but before the new host has published a position.

- Before the fix it read the zero `load()` had written and rebuilt at the head: `#3 mount seek: item axis 0.00s`, `cutting seg0+`, on every run from 15050 to 15090.
- After it: `#3 mount seek: item axis 14.90s` and `cutting seg3+` on every run.
- Control: `--start-position 100 --seek-every 12 --seek-count 1 --seek-pattern 0 --switch-audio-delay 50@12450`. A seek retires the parked position, so the rebuild after a genuine seek to 0 still mounts at `0.00s`, not at the 100 s the load was handed.

**Live-only sessions.** `play --live` without `--dvr-window` is the live-only shape, and it shows the re-anchor gate: `AE#464: audio delay = +150 ms stands, but this session cannot re-anchor at the playhead (state=playing, live=true); it arrives at the next seam`. With `--dvr-window 1800` the same run takes the re-anchor and re-cuts. Before round 2 the gate read `liveWindow != nil`, which is true for both, so the live-only session took a rebuild that rejoins at the edge.

### Picture probe and segment placement (AE#418, AE#481)

Measured: AVPlayer places a segment where the playlist puts it, and how far a placement sits below its axis is a distance read in seconds, not a property of the source. This is the history of segment placement on the native path; each round lists what it found and the log lines it added.

Current rule: [cli.md › Picture probe](cli.md#picture-probe---picture-probe).

**The first finding.** AVPlayer presents a segment at the position the PLAYLIST gives it, not at the tfdt it carries, and then plays continuously from there. So a gate that opened below its boundary shifts the whole run by the re-aim (`axisErr=-13.583` on a 13.583 s re-aim, constant for the run).

**Round 3: a second oracle that works on a device with no capture card.** `AVPlayerItem.loadedTimeRanges`: the range holding the playhead begins where AVPlayer PLACED that run, so `advertised - rangeStart` is the axis it composed onto, measured instead of assumed. The engine reads it after every VOD seam and says what it found: `#418 segN placement confirmed`, or `#418 segN placed on base Xs, not Ys`. The second is a placement this side counted that AVPlayer discarded (a fetch during a seek burst, which is a fetch and not a placement). Against the picture probe the two oracles agree exactly: a resume predicting a seam at `52.000` reads `loaded [52.000-64.958]`, and a far seek predicting `21.000` reads `[21.000-38.622]`.

**Round 4: the reading WINS.** Round 3 collapsed the measured base onto the nearest axis the session had already published. That made the prediction the yardstick for the measurement meant to check it:

- a base matching no prediction was refused (a reporter's session composed to `-26.152` while two readings 400 s of media apart both said `-10.93`, and ended 42.6 s out);
- a base a frame or two off was called a confirmation, so that difference stayed in the axis and the next placement composed on top of it.

What decides now is where the reading came from: a run that overlaps nothing the item held when the placement was recorded, or one that opened ABOVE it. A start that walked DOWNWARD is the same run backfilling, which AVPlayer does after a run opens, and is never read. The lines are:

- `#418 segN placement confirmed` (residual under a millisecond)
- `#418 segN placed on base Xs, not Ys (... residual Zs)`
- `#418 segN opened no run of its own to measure`
- `#418 segN superseded before it was measured`

**AE#1211: the range starts where BOTH tracks have samples.** A segment's first audio packet usually presents a little after its first video frame, up to one audio packet, because audio is routed to a segment by its own timestamp. AVPlayer then reports a run as held from the audio start while the picture sits exactly on the seam, and the reading took the gap for a displacement. Measured on `tc-bframes.mkv` (44.1 kHz) resumed at 33 s, gate at 30.500: FLAC in 4096-sample frames opens its audio at 30.557 and AAC at 30.511, and the reading published -0.057 and -0.011 against a picture that had not moved. The fix takes that gap off before the reading. The muxer measures each segment's lead-in when it cuts it, and the segment cache keeps it on the segment's `SegmentLineage`, so it is re-adopted, parked for a Resume and evicted with the bytes. The local server hands the value on with every segment it serves, and the placement reading, its run search and the #481 landing reading use the value of the bytes AVPlayer got. It is kept for every segment, not only an epoch's first, because a landing can open a run on a segment cut inside an epoch.

Both placement lines name it: `AVPlayer holds it from item 30.557s (0.057s after its keyframe)`. `axisErr` stays at its value through this defect, because it compares the picture with AVPlayer's own item time and AVPlayer placed the segment correctly. Only `capErr`, which compares the picture with the engine's `sourceTime`, moves by the logged amount. On the FLAC clip at 20.5 s the `capErr` tail went from `+0.064`..`+0.164` to `+0.017`/`-0.025` (three runs each). A resume at 55 with seeks to 37, 24, 120, 15 and 95 now confirms every placement, where before it composed up to `+0.136`.

**AE#1319: an open GOP's range starts before its keyframe.** In an open GOP, some B-frames follow the keyframe in the file but are shown before it (leading pictures). A segment cut inside a running epoch contains them, and AVPlayer reports the run from the first of them, while the playlist advertises the keyframe. Only an epoch's first segment has them dropped, so this shows where a run opens on a segment cut mid-epoch: a Resume into segments kept by `retainsSessionCacheAfterStop`. Measured with `stopreopen` at 7, 11 and 14 s on a 24 fps HEVC clip (four B-frames, 100-frame GOP, FLAC): held from 4.000 against an advertised 4.167, published as an axis of +0.167 with `axisErr` at 0.000 and `capErr` up to -0.175, three runs of three. The same clip with closed GOPs read 0.000. The segment's offset is now measured from its keyframe and can be negative. After the change all three runs confirm the placement and `capErr` stays between -0.025 and +0.100.

The same clip in MP4 needs a second term. Only a Matroska plan is cut on presentation times; every other container advertises the keyframe's decode time, 0.25 s before it presents on this clip. AVPlayer still puts the keyframe at the advertised start (held from 3.833 against 4.000, keyframe written at 4.250), so the run shows 0.25 s more source than its bytes say. An epoch's gate has that distance in its shift, an adopted start did not: `capErr` read +0.224 to +0.324, and +0.071 to +0.175 with closed GOPs. With the distance added to the item's first placement, both read between -0.034 and +0.091 (stops at 7 and 11 s).

**AE#1319: AVPlayer puts a segment's first video sample on the advertised start, keyframe or not.** An MKV whose audio blocks sit 0.6 s ahead of the picture opened its segments on the last pictures of the previous GOP. Measured with `stopreopen` and `--picture-probe` on a 24 fps open-GOP HEVC clip. The advertised start of seg3 is 12.375 s, its first sample presents at 11.875 s, and the whole run showed 0.500 s less source than its item time.

| Stop at | `axisErr` before | Engine's own reading before | `capErr` before | `capErr` after |
| --- | --- | --- | --- | --- |
| 14 s (seg3) | -0.500 | 0.000, "confirmed" | -0.417 to -0.517 | +0.025 |
| 19 s (seg4) | -0.167 | +0.167 | -0.292 | +0.066 |

The reading could confirm a wrong axis, because it measured from the earliest picture and not from the first sample. DTS and Opus, which go through the FLAC bridge, read `axisErr` -0.417 before and 0.000 after. With the audio 5 s ahead, past the holding limit, the segment still opens early: `axisErr` is -4.875, and the axis now says so (`capErr` +0.058).

**A seek out of the buffer on open-GOP MP4.** The same distance matters in an ordinary session. The axis carries the distance of the segment that opened the session (0.083 s on this clip), while a segment that opens on an open GOP's keyframe has 0.25 s. A seek to a position AVPlayer does not hold rebuilds its timeline there, with that keyframe on the advertised start, and the picture then read 0.167 s ahead of the item clock for the rest of the stretch (`axisErr` +0.167, `capErr` +0.183). The #481 landing reading stayed silent, because it tells its two answers apart by half a second. It now also publishes when the landing left the buffer and the run opens on the segment's own position to within 20 ms, or when the target lies at most half a second into that segment and AVPlayer only reports the run from the target (a seek to 50.0 into the segment at 49.833). After the change a seek to 60 reads +0.016 to +0.058, and the closed-GOP MP4 and the MKV publish nothing, as before.

**AE#1247: after an exact seek the first range opens at the seek target.** AVPlayer reports the run as held from where it was asked to go, and fills it in down to the segment's start later, on some landings never. On `tc-bframes.mkv` (seg24 at 99.500) a seek to 100.3 waited and read `99.521` (the segment plus its audio lead-in), while seeks to 99.7 and 100.0 read their first range at `99.700` and `100.000`. Those lay within `placementSeamToleranceSeconds` of the seam, so the reading published bases of -0.179 and -0.479 s, and `capErr` stayed at +0.204 and +0.496 for the stretch. A resume at 99.7 did the same. `NativeAVPlayerHost.lastSeekItemSeconds` records every seek target: the host's own seeks, the mount seek, and the jumps AVPlayer reports itself (`timeJumpedNotification`, for AVKit, Control Center and the lock screen). A target at item 0 is not recorded, since nothing lies below it to fill in. The placement sampler takes the value that stood when its placement was published, so a later seek does not change what it filters. A run that opens there (within 2 ms, the CMTime rounding) is left out of the placement reading and the #481 landing reading. The one exception is a target on the seam this session's axis predicts, where the target and the segment's start are the same number; on the playlist position of a timeline that carries an axis they are not, so the raw pass never makes it. A placement whose only run is that one counts as held, so it ends on `opened no run of its own to measure, but AVPlayer holds those bytes` and keeps the composed axis. After the change all five arms read `capErr` within one frame, and a clip whose video starts 83 ms after its audio keeps its 0.083 s axis.

The host's audio delay (AE#464) is part of the lead-in, because it moves the audio inside the segment. Measured on the same clip at 33 s with `--audio-delay 300`: before, the map ran `+0.36` s behind the picture (`capErr`); with the delay counted, it stays inside one frame. At `--audio-delay -300` the audio starts before the picture, the lead-in is zero, and nothing changes.

Round 4 also needs a fixture with B-FRAMES, and `Scripts/timecode-fixture.sh` now writes one (`tc-bframes.mkv`). `-preset ultrafast` disables them, so on `tc-drought.mkv` a segment's dts and pts are one number and the gate's offset is the same either way. On real content they are not: the gate opens on a random-access point in DECODE order, and taking the offset there put the axis `video_delay` frames under the truth on every epoch. The pair isolates exactly that.

**Round 8: how far a placement sits below its axis is MEASURED, in seconds.** Rounds 5, 6 and 7 read that distance as a multiple of the epoch's presentation lead: round 5 shipped the multiple as arithmetic, round 6 measured it per source, round 7 held the median of its readings. The premise was that the distance is a geometry of the source. It is not. `Scripts/timecode-fixture.sh` writes three clips identical except for their reorder depth. Same burst arm over a throttled origin (`Scripts/slowrange.py`, 3200 kbps + 100 ms), `--picture-probe` reading the axis off AVPlayer's own video output, 2 runs each, every run identical:

| clip | gate lead | placement 2 sits | placement 3 sits |
|---|---|---|---|
| `tc-cues-lie.mkv` | 0.000 (no reordering) | 0.000 below its axis | **0.042 below its axis** |
| `tc-bf1-cues-lie.mkv` | 0.042 (one frame) | 0.000 | 0.083 |
| `tc-bf-cues-lie.mkv` | 0.083 (two frames) | 0.083 | 0.125 |

The bold cell retires the model. That clip has `has_b_frames=0` and every gate opens with `lead=0`, yet its third placement still sits a frame below its axis. A quantity that is nonzero where the lead is exactly zero is not a multiple of the lead, and no coefficient can express it. The middle row retires the source-law premise separately: one source, two placements, 0.000 then 0.083.

So the session now carries the distance in the units it corrects, reads it off the same placement reading that already measures the base, and every reading teaches it, a confirmation included. That also fixes the starvation round 7 shipped: only a placement carrying a lead could teach, and on a source without reordering, or on any session whose placements are AE#412 re-cuts (worth 0 and lead 0 by construction), there never is one. Measured on `tc-wide-cues-lie.mkv`: 13 of 13 placements across two runs carried `lead 0.000s`, so the parameter could not move at all.

Each `placed` line names what it composed with (`sitting 0.083s below its axis`), and a reading that moves it says so: `#418 segN sat Xs below the axis it composed on, not Ys; the next composition starts there`. An item's FIRST placement is no longer a special case: with nothing measured yet the distance is zero, which is what AVPlayer does there (measured base 0.000 on every arm of every fixture). The gate-open line still prints `lead=`, now purely as a source fact.

**Round 9: the lesson on the reading's own line.** Round 8 printed only the MOVES, and two different things were silent under that. Every verdict line now ends in one of three clauses:

- `taught the distance Xs`: an own-run reading that moved it, with the `sat` line under it.
- `taught the standing distance Xs again`: an own-run reading that agreed with it.
- `taught nothing, read off a rebuilt timeline; the distance stays Xs`. This is the useful one. A rebuilt-timeline reading corrects the axis like any other (by 28.000 s on `tc-wide-cues-lie.mkv`), and round 7 refuses it the parameter on purpose, so its correction line was otherwise indistinguishable from one that had just taught a 28 s lesson.

**AE#481: the axis belongs to the RUN.** A seek burst heals this case inside a second, so those ten rounds could not see it. The axis belongs to the RUN a re-aimed segment opened, not to the timeline from its advertised start on. Run the same chain with the re-anchoring seek LAST (`--seek-count 5 --seek-pattern 65,60,70,58,75`, served through `Scripts/slowrange.py` at 600 kbps / 300 ms): the picture reads `pic - picItem` of -9.000 at item 53.000 and 0.000 everywhere the landing goes, while the session keeps mapping with -9.000 and `capErr` sits at +9.017 to the end of the run.

A seek landing now reads what its run carries, and says so: `#481 the run holding the landing at item Xs (AVPlayer holds it from Ys) opens with segN at its own playlist position, so it carries Zs and not the Ws this session was mapping with`.

- The discriminator is that opening, asked of ONE segment: the first one the local server answered after the seek, whose content opens that run. It goes into a timeline carrying an axis at the seam that axis predicts, and into a timeline carrying nothing at its own position. Those are round 7's two admissible answers.
- Asked of the whole plan, the same rule publishes on a coincidence (31 boundaries over 120 s against a half-second tolerance: measured, a 0.000 axis written into a timeline carrying -27.875 s).
- Measured on the arm above, `capErr` goes from +9.037 to +0.037: 216 frames, and the only unambiguous number in the set. The 24-seek arms it must not touch are unchanged (10 placements, axis -34.376, no reading fired in 2 of 2 runs).
- On the two slow arms the `capErr` tail moves onto the same one-frame lattice pair the fast arm sits on (`+0.009` / `-0.033`). That is a sub-frame move and carries no accuracy claim either way. An earlier revision of this paragraph read it as an improvement from 0.0230 and 0.0411 to 0.0162, which is the mistake AE#418 round 11 documents on both sides of that thread.

### hlsfixture: TARGETDURATION and window depth (AE#374, AE#447)

Measured: neither padding the advertised TARGETDURATION nor deepening the upstream window changes a fastZap join. Since 6.56.0 the engine does not read the advertised value at all.

Current rule: [cli.md › TARGETDURATION and window depth](cli.md#targetduration-and-window-depth---target-duration---window).

`--target-duration N` advertises a `#EXT-X-TARGETDURATION` independent of the real cut size. `--window N` sets how many segments the sliding window keeps visible. Packagers commonly pad the target duration (`segment + 1`) to widen a client's patience for an unchanged playlist. A downstream host asked whether that padding was what its live joins were paying for. Neither shape could be expressed here before, so the question could not be answered by measurement.

Measured against pre-cut GOP-aligned segments, `play --live --fast-zap` entering on a saturated window, three passes per row, engine 6.34.1:

| origin cut | advertised TD | window | served TD | first serve held |
|---|---|---|---|---|
| 2 s | 3 (padded) | 3 | 3 | 2.004 / 2.010 / 2.010 s |
| 2 s | 2 (`ceil(max EXTINF)`) | 3 | **3** | 2.010 s, three times |
| 2 s | 3 | 5 | 3 | 2.001 / 2.007 / 2.010 s |
| 2 s | 5 (over-padded) | 3 | **5** | 2.010 s, three times |
| 1 s | 2 (padded) | 3 | 2 | 1.001 / 1.010 / 1.010 s |
| 1 s | 1 (`ceil(max EXTINF)`) | 3 | **2** | 1.005 / 1.007 / 1.010 s |
| 1 s | 2 | 7 | 2 | 1.003 / 1.005 / 1.010 s |
| 0.5 s GOP inside 1 s segments | 2 | 3 | 2 | **0.510 s, three times** |

**At 6.34.1, removing the padding changed nothing.** That finding is the defect AE#447 later fixed. The served TARGETDURATION was `max(advertised, ceil(observed arrival cadence), ceil(max own EXTINF), ceil(1.5 x cut target))`. A strict-realtime origin's real inter-arrival gap is always a hair above the nominal cut, so the `ceil` landed on `cut + 1` whether or not the origin advertised it. "The padding is not what you pay for" was right; "there is nothing to pay" was not. Both terms were wrong for the same reason: an arrival interval is a cadence, and `ceil` treats it as a segment duration.

**From 6.56.0** the advertised value is not read at all (it is printed in the seal line and nowhere else). A measured cadence enters as the TARGETDURATION its patience actually needs, `ceil(gap / 1.5)`, because `1.5 x TD` is the unchanged-playlist tolerance the floor exists to satisfy. On the same 2 s origin advertising 3, measured on this harness:

- before: served TD **3, then 4, then 4** across three joins, holdback 9 s then 12 s twice. It escalated because the gate's own wait was being measured as the source's cadence.
- after: served TD **2** on every join, holdback 6 s, measured floor 2.019 to 2.141 s.

Deepening the window changes nothing either. The ingest joins exactly three segments behind the edge at window 3, 5 and 7, so a deeper upstream window never becomes a deeper cushion. What moves is the cut, because the fastZap grace is `min(2.0, max(0.5, own cut duration))` and the engine re-cuts at the source GOP.

**Over-padding costs elsewhere.** TD 5 on 2 s cuts still serves in 2.010 s, because the bounded fastZap exit fires on the grace either way. But the served playlist then carries a 15 s holdback, so AVPlayer targets that far behind the live edge for the rest of the session. Since 6.56.0 an over-padded advert cannot produce that: only the source's own segments and its closed inter-arrival gaps can.

**The seal line** shows the whole derivation, once per session:

```
[HLSVideoEngine] live TARGETDURATION sealed at 2s (holdback 6.000s): max EXTINF 2.000s,
  1.5 x cut target 0.750s, measured floor 2.069s needs 2s of patience;
  upstream advertises 3.000s (reported, not used)
```

**This harness cannot reproduce the last term (AE#447 round 2).** After the four fixes above, the reporter's device still sealed at 3 while that same line printed `max EXTINF 2.000s`. A live EXTINF is `nextStart - startSeconds`, a difference of two accumulated item-axis doubles. So a strictly 2.000 s GOP whose first segment starts at 0.060 s yields the odd `2.0000000000000004`. `ceil` charges a whole second for it, and the seal takes the max over the window, so one such segment is enough (6 of his 80 were). The fixture here starts its first segment at exactly 0 and cuts at a binary-exact duration, so its differences are exactly 2.0, and five joins in a row sealed at 2. The case lives in `Issue447TargetDurationEvidenceTests` instead, built by accumulating the way the producer accumulates. Since **6.56.0** every term is taken at the resolution the playlist serves (`#EXTINF` is written with `%.3f`), so the seal line can be checked against itself: what it prints is what decided it.

### hlsfixture: pricing the bounded start (AE#594)

Measured: flooring fastZap's bounded start at the full holdback costs one more segment minus the grace, which matters only at coarse cadences. The stall risk of the shallower window could not be priced on this harness.

Current rule: `AETHER_BOUNDED_START_FLOOR` in [cli.md › TARGETDURATION and window depth](cli.md#targetduration-and-window-depth---target-duration---window).

`fastZap`'s bounded start serves once two segments exist plus a clamped grace. That window can be shallower than the holdback the same manifest advertises. `AETHER_BOUNDED_START_FLOOR=1` is a measurement arm, not a policy: it skips the bounded branch, so the wait ends at the full cushion or at the 30 s outer deadline.

Both arms against an `hlsfixture` origin of pre-cut GOP-aligned segments, `play --live --fast-zap --seconds 45`, two passes per row (three for 6 s / A):

| origin cut | arm | gate held | first manifest | first picture | `-16832` |
|---|---|---|---|---|---|
| 1 s | A (bounded) | 3.028 s | 2 segs / 2.000 s **<** 3 s holdback | 3.47 s | 0 |
| 1 s | B (floored) | 3.068 s | 3 segs / 3.000 s >= 3 s holdback | 3.26 s | 0 |
| 3 s | A | 8.252 s | 2 segs / 6.000 s **<** 9 s holdback | 9.64 s | 0 |
| 3 s | B | 9.458 s | 3 segs / 9.000 s >= 9 s holdback | 9.65 s | 0 |
| 6 s | A | 14.342 s | 2 segs / 12.000 s **<** 18 s holdback | 16.72 s | 0 |
| 6 s | B | 18.597 s | 3 segs / 18.000 s >= 18 s holdback | 18.79 s | 0 |

**The floor costs exactly one more segment minus the grace.** The gate deltas: +0.04 s at a 1 s cut (the 1.0 s grace covers the whole wait), +1.21 s at 3 s and +4.26 s at 6 s, where the grace clamps to 2.0 s. At the picture: +0.00, +0.01 and +2.07 s. So the trade is real only at coarse cadences, and free at fine ones.

**This harness cannot price the other half.** `-16832` never appeared, in any cadence, in either arm, across thirteen runs. Do not read that as "the shallow window is safe". The session here joins at the HEAD of the served window (`cur` starts at the window's first sample and advances 1x) instead of seeking to edge-minus-holdback, so the state the issue is about is never entered. The per-tick `edge=` and `behind=` cannot check that either: `edge` stays pinned at its first value for the whole run and `behind` is derived from it, with or without `--dvr-window`. The stall half needs a field capture or an origin that reproduces the seek, not this table.

### hlsfixture: an origin that delivers late (AE#684, AE#686)

Measured against an origin that delivers late: the live seal now asks for the whole upstream segment, a join is equalised over the phases of mixed segment lengths, and the first-serve latch (AE#686) is on by default since 7.28.2. The entry also records what a Mac cannot observe about sound against picture.

Current rule: [cli.md › A late-delivering origin](cli.md#a-late-delivering-origin-scriptshls-burst-originpy).

`hlsfixture` publishes on a metronome, and a metronome is the one thing an IPTV origin is not. The defect AE#684 reported only exists when a delivery arrives later than the segment is long, so it could be read off a device log and reproduced nowhere.

`Scripts/hls-burst-origin.py` serves a sliding playlist over pre-cut segments and publishes segment k at `end of k - prefill + delays[k % n]`. The MEAN cadence stays the segment duration (the origin never falls behind real time), while the gap between two deliveries follows the cycle. Its options, the fixture command and the run used here are in [cli.md › A late-delivering origin](cli.md#a-late-delivering-origin-scriptshls-burst-originpy); the runs below used `play --live --live-ingest --fast-zap --seconds 180`.

That cycle makes the origin's own gaps run 3.6 to 8.3 s. On the loopback they arrive 3.0 to 9.3 s apart, because the ingest reloads the upstream playlist every half segment, and a delivery that just missed a reload waits for the next. **The served window changes once per UPSTREAM segment, up to one and a half of them apart, however finely the engine re-cuts it.**

Under `.fastZap` the cut is the 2 s GOP and `max EXTINF` reads 2.000 s. Through 7.25.1 the upstream's 6 s entered only through the cadence floor, as `ceil(6 / 1.5)` = 4. That division is right for a MEASURED gap, which is a robust maximum. A segment duration is the other end of the distribution: the period the source delivers at when nothing is late. So the client's patience (`1.5 x 4` = 6.0 s) was exactly one period, and the 12 s holdback left 2.7 s at the low point of the sawtooth.

The cost is not the `-12888` itself, but what AVPlayer does next: it skips a reload. Measured here and on an Apple TV alike: polls every 2.00 s, then 4.00 s (macOS) or 5.03 s (tvOS) of nothing after the error. The stall lands inside that hole, with the next delivery already listed 1.9 to 2.6 s earlier.

**The seal now asks for the upstream segment whole** and takes as much of it as the join pays for. On an upstream of uniform segment length the join itself is not deepened: one more upstream segment would be one more download before the first picture on every zap, which AE#678 measured and declined. So three 6 s segments are 18 s joined, 16 s cut, and a seal of 5:

```
[HLSVideoEngine] live TARGETDURATION sealed at 5s (holdback 15.000s): max EXTINF 2.000s,
  1.5 x cut target 0.750s, measured floor 6.000s needs 4s of patience,
  upstream segment 6.000s (one delivery, however finely it is cut here), of which the join
  pays 5s of 6s (16.000s cut of the 18.000s it listed); upstream advertises 6.000s (reported, not used)
```

One 180 s run per arm on that origin, same deliveries (four gaps above 9.0 s in each):

| | sealed | join | `-12888` | `playbackStalled` | `#524` running thin |
|---|---|---|---|---|---|
| 7.25.1 | TD 4, holdback 12 s | 3 segments | 5 | 1 | 4 |
| join-bound seal | TD 5, holdback 15 s | 3 segments | 3 | 0 | 0 |

That is fewer, not none, and it is the honest size of what a seal one second higher buys. 7.5 s of patience still loses to a 9 s gap, but the 15 s holdback leaves 5.7 s at the low point where 12 s left 2.7 s. That is the difference between surviving AVPlayer's skipped reload and not. A join one segment deeper (TD 6, holdback 18 s) drew none of either in three such runs and was not shipped: it cost 3.81 s against 4.98 s to the first picture behind an 8 Mbit/s link. The device capture this came from had 10 of its 110 gaps above 9 s and 5 above 12 s. So the field expectation is fewer `-12888` and far fewer stalls, not zero.

**Mixed segment lengths (`--durs 6,4`): both phases must read alike.** The join counts seconds back from the newest segment. So `--prefill 8` (a 4 s segment newest) joined four segments and sealed 6, while `--prefill 7` (a 6 s one newest) met the 16 s coverage at three, cut 14 s and sealed 4 (7.25.1's value), on about four tunes in ten.

The join is now equalised over the phases of one listing: a tune never loads more than the deepest tune of the same channel already did. That is the deepest the coverage rule takes over this tune and the tunes one, two, ... segments earlier that its own join still reaches, at most one above its own depth. `--window 8`, mild jitter (`--delays 0.2,0.5,0.3,0.8,0.25,0.6`), three 60 s runs per arm and phase:

| `--durs` | phase | | sealed | join | `-12888` | first picture behind 8 Mbit/s (median) |
|---|---|---|---|---|---|---|
| 6,4 | `--prefill 7` | 7.25.1 | TD 4, holdback 12 s | 3 segments, 16 s | 1 / 0 / 1 | 3.47 s |
| 6,4 | `--prefill 7` | now | TD 6, holdback 18 s | 4 segments, 20 s | 0 / 0 / 0 | 4.23 s |
| 6,4 | `--prefill 8` | 7.25.1 | TD 4, holdback 12 s | 4 segments, 20 s | 1 / 1 / 0 | 4.27 s |
| 6,4 | `--prefill 8` | now | TD 6, holdback 18 s | 4 segments, 20 s | 0 / 0 / 0 | 4.26 s |
| 10,8 | both | 7.25.1 | TD 7, holdback 21 s | 3 segments, 28 or 26 s | 0 / 0 / 0, 1 / 1 / 1 | 5.86 s, 5.52 s |
| 10,8 | both | now | TD 8, holdback 24 s | 3 segments, 28 or 26 s | 0 / 0 / 0, 1 / 1 / 1 | 5.88 s, 5.59 s |
| 6,6,4 | all three | 7.25.1 | TD 4, holdback 12 s | 3 segments, 16 s | 0 to 2 per run | 3.45 s, 3.43 s, 3.46 s |
| 6,6,4 | all three | now | TD 4, holdback 12 s | 3 segments, 16 s | 0 to 1 per run | 3.47 s, 3.47 s, 3.48 s |

No run stalled in either arm. The extra segment on 6,4 is the short one, and the other phase already loads it. The equalising stops there on purpose:

- 10,8 and 6,6,4 join three in every phase, so nothing is added and their first picture is main's.
- 10,8 seals what its three segments pay (8). 6,6,4 cuts 14 s in every phase and keeps 4, so it is not helped.
- A first version took one segment more on any mixed-length join that could not pay its seal. That cost those two shapes a segment on every tune (6.19 s to 8.12 s, and 3.81 s to 4.98 s).
- Uniform upstreams keep their three segments (`--dur 6`: TD 5, `--dur 10`: TD 9).
- A demuxed audio rendition is joined by the same rule (6,4 behind a master: 4 + 4 in both phases).

One start does get slower. A host that fetches fewer segments at a time than the join has (`play --max-concurrent-requests 1 ... --rate-kbps 14000`) used to be served at 12 s of cut content, and now waits for the join to be handed over or for the grace: 2.79 to 3.08 s before and 3.27 to 3.28 s after with `--prefill 8`, 2.80 to 2.83 s and 3.44 to 3.49 s with `--prefill 7`.

**Whether a join is spent is a fact, not arithmetic.** The seal may only be taken short once the join has nothing more to give. "Cut content plus one segment reaches the summed EXTINF" is not that fact: `--dur 6.3` over 6 s of media never adds up, and a first version built on the sum sealed the full value there and took the bounded start (2.23 s to first picture against 0.20 s). The reader states the fact instead: the whole join batch is committed, its FIFO is empty, and the cutter is parked waiting for the next delivery. Three runs per arm on each inflated shape with three segments listed: served at once in all six (0.000 to 0.034 s of hold), TD 5 on 6 s media and TD 9 on 10 s.

Two more shapes belong to the same fact:

- **Demuxed audio.** Run the origin twice, video-only and audio-only segments behind a master. The cutter parks on the AUDIO reader when the audio ends a little before the video, so the fact is stated for the cutter, not the video reader: both join batches committed and either reader dry. Read off the video reader alone it never became true: 2.2 s to first picture under `.fastZap` and 10.4 s under `.standard`. Now 0.18 to 0.21 s in all six cells (6 s and 10 s `.fastZap`, 10 s `.standard`, audio aligned and 0.2 s short, three runs each), as on 7.25.1.
- **A join slower than the `.fastZap` grace** (`play --max-concurrent-requests 1` behind `--rate-kbps 4000`). It is served by the bounded start before it is spent, seals the full 6 or 10 over a window under its holdback, and draws a `-16832` warning at the start. First picture 5.05 to 6.08 s against 7.05 to 8.26 s on 7.25.1 (which still pays the second grace there), and no `-12888` against 1 to 3.

**The gate held the second playlist request too.** AVPlayer opens with two `/media.m3u8` requests. Each re-enters `waitForFirstLiveSegment`, and on a bounded start each waited its own grace (`GET /media.m3u8` at 2.81 s, `GET /init.mp4` at 4.83 s). On an ingest the gate now opens for good once a manifest has gone out. On a source the engine cuts itself it did not until 7.28.2 (next paragraph). That second grace is the "+2.07 s at the picture" of the AE#594 table above; removing it there also leaves the session up to 2 s closer to the producing edge, which is that issue's open question. The raw-TS control (`live --fast-zap --realtime --preroll 0`, two seeds, two runs per arm) reads the same in both arms: first manifest at 3.84 to 3.96 s, `init.mp4` at 6.11 to 6.33 s, first picture at 6.20 to 6.58 s, playhead 6.3 to 6.8 s behind the wall clock. The AE#594 table stands as printed.

**AE#686 applies the same latch to a source the engine cuts itself, by default since 7.28.2.** It started as a measurement arm (`AETHER_FIRST_SERVE_LATCH_ALL=1`, 7.26.3), because what it may cost (a session closer to the producing edge for its whole life) needs a device that seeks to edge-minus-holdback, which this harness does not. The reporter's Apple TV A/B answered that. On 1080p59.94 raw TS with 1.001 s segments, every bounded start reached its picture 1.003 to 1.039 s sooner with the latch, the session sat 0.5 to 1.5 s nearer the edge after 60 s, and 18 latched launches logged no stall, `-16832` or `-12888`. A rebuild from a backlog served a full cushion in both arms, so the latch had nothing to skip there. `AETHER_FIRST_SERVE_LATCH_ALL=0` restores the old gate, read once per process. Both arms print how long AVPlayer's second plain request waited, once per session:

```
[HLSVideoEngine] repeat live manifest request held 2.003s, fastZap bounded start after 2.000s grace
[HLSVideoEngine] repeat live manifest request held 0.000s, first-serve latch
```

`live --fast-zap --realtime --preroll 0 --seconds 40`, two runs per arm, interleaved:

| seed | arm | first manifest | second request held | `GET /init.mp4` | sustained advance | `item=` at the end | stalls |
|---|---|---|---|---|---|---|---|
| `h264-ts-sample.ts` (2 s cuts) | off | 3.76 to 3.94 s, 2 segments | 2.003 s | 6.10 to 6.14 s | 7.4 to 7.7 s | 34.78 to 34.95 s | 0 |
| `h264-ts-sample.ts` | on | 3.94 s, 2 segments | 0.000 s | 4.08 s | 5.2 to 5.3 s | 36.57 to 37.20 s | 0 |
| 1080p59.94, 1 s GOP | off | 1.22 to 1.23 s, 3 segments | 1.011 s | 2.43 s | 3.2 s | 38.30 to 38.40 s | 0 |
| 1080p59.94, 1 s GOP | on | 1.24 s, 3 segments | 0.000 s | 1.41 to 1.44 s | 1.1 s | 39.19 to 39.30 s | 0 |

The latch removes exactly the grace, and the session ends that much closer to the edge. On the device that cost no stall.

The full matrix (6 s and 10 s segments, 3, 4 and 8 listed, both profiles, three runs per arm) is in `api.md` under the live join. `.standard` adds `--standard-join` to the `play` line.

**Sound against picture, in the bytes.** `play --served-url` hands over the init segment, the cache holds the rest, and decoding their concatenation gives the presentation time of every flash and every beep onset. 147 of 148 seconds of a served session read **-0.3 ms** (the very first beep reads +19.7 ms, the decoder starting), across a 12 s outage, with no audio frame of any duration but 1024 samples and no gap at any segment seam. A fresh item re-fetches the same cached segments, so a rebuild cannot change that.

What a rebuild does change is which segment the item starts on and where in it. A segment's sound does not begin where its picture does: the cut is taken on the video keyframe, and a transport stream interleaves audio behind video. On this fixture the sound opens between 11 ms after and 208 ms before the picture, segment by segment. Each item now says what it started on:

```
[AetherEngine] #684 item #1 starts at its own 4.000s: segment 2 + 0.000s, whose picture
  opens at 4.000s and whose sound runs 3.979..5.963s (it opens 21 ms before the picture)
```

Each `live seg-N finalized` line carries `sound=first..last`.

The PICTURE half is measurable here: the same origin over a 24 fps twin that carries `Scripts/timecode-fixture.sh`'s block row, `play --picture-probe`, and an outage long enough to close the window (`--freeze-at 14 --freeze-seconds 14`). Four runs, each rebuilt with `#EXT-X-START:TIME-OFFSET=41.95,PRECISE=YES` at `segment 34 + 1.95s`, each fetching seg31 first, whose sound opens 208 ms before its picture. `axisErr` reads +12.000 on all 70 ticks of the first item, and +40.000 on all 38 of the rebuilt one, whose playlist begins 28 s later. The picture sits on the item clock to the frame on both. So AVPlayer does not anchor an item on the earliest sample of the first segment it loads, and a mid-segment placement moves nothing on the video side.

**What AVPlayer's audio renderer makes of it is not observable from a Mac.** An `MTAudioProcessingTap` on an HLS item is created without error and never called (0 callbacks in 12 s), and capturing the output needs a grant no headless run has. A report of sound and picture drifting apart after a rebuild therefore needs:

- a device,
- this fixture (a beep that should land on a flash is the one sync test a viewer can read without instruments),
- the three log lines: the `#454 placing` line, the `#684 item` line, and the AE#440 line that says whether the start was forced.

### play: resume landing (AE#724)

Measured: a resume on a long-GOP source moved the software host's clock back to the keyframe's first audio sample, up to a GOP before the target. The clock now stays on the resume target.

Current rule: [cli.md › Resume landing](cli.md#resume-landing-ae724). Fixture and commands are there (`gop240.mp4`, `play --sw --start-position 17.3`).

The plain clock-advances check could not see AE#724, because the broken session kept advancing, only from the wrong place. A resume on a long-GOP source repositions to the keyframe before its target, so its first decoded audio sample arrives up to a GOP early, and the software host used to move its clock back onto that sample. Ten-second GOPs reproduce it; two-second ones never do.

Before the fix both read `clock re-anchored to first sample: anchor=9.984s (load anchor 17.300s ...)` and `cur=10.8` at the first tick. After it: `cur=18.2` and no re-anchor.

`--paused` alone (no `play`) is not judged, but its ticks are the observable for the second half of the same report. A paused resume read `cur=0.00` until play, because the host published its still unarmed synchronizer over the anchor. It now reads `cur=17.30`.

### play: VOD start and seek levers

Measured: what `vodSegmentDuration`, `vodStartsPromptly`, `sourceTailPrefetchBytes` and `boundsResumedHeadFetch` each buy, and where they buy nothing. It is why all four are off by default.

Current rule: [api.md › Buffering and caching](api.md#buffering-and-caching) and [api.md › Source and network](api.md#source-and-network).

Taken 2026-12-13 with `aetherctl play` (release build) on a Mac with macOS 27.2.1, against a local HTTP/1.1 origin that shares one rate between its connections, adds 45 ms per request and 150 ms per new connection. That was before 7.85.0 (AE#1312), so the prompt start could not yet read a first segment that arrives whole. Apple TV numbers from after that fix are at the end of this section. Source: H.264 1080p24 at 35 Mbit/s with a keyframe every second, in Matroska. Times are medians in seconds until the `playing` phase.

A start resumed at 40 s, video only, 3 runs per arm:

| Link | Default | `--vod-segment-duration 1` | `--vod-starts-promptly` | `--bound-resumed-head` |
| --- | --- | --- | --- | --- |
| 50 Mbit/s | 4.83 | 3.45 | 4.84 | 4.87 |
| 120 Mbit/s | 2.30 | 1.72 | 2.30 | 2.35 |
| 300 Mbit/s | 1.47 | 1.13 | 1.49 | 1.47 |

Seeks outside the buffer (to 60, 20 and 85 s), with an AAC track, 9 seeks per arm, 6 for the default at 120 and 300 Mbit/s:

| Link | Default | `--vod-segment-duration 1` | `--vod-starts-promptly` | Both |
| --- | --- | --- | --- | --- |
| 50 Mbit/s | 3.96 | 2.90 | 3.18 | 2.80 |
| 120 Mbit/s | 0.90 | 0.72 | 0.89 | 0.72 |
| 300 Mbit/s | 0.11 | 0.10 | 0.11 | 0.10 |

- The shorter cut helps every start, and seeks as long as the link is the wait.
- The prompt start acts where AVPlayer does not trust the link: at 50 Mbit/s, 1.4 times the source's rate on average and more while the landing fills. On the faster links AVPlayer rolled first. With an AAC track, at 50 Mbit/s and a 1 s cut, it also took a resumed start from 4.16 to 3.46 (4 runs per arm), but only when it did not wait for the item to be ready. That is why `VODPromptStart` does not ask for readiness.
- No arm rebuffered after it had started.

The two fetch options, on a source whose Cues start 184 KB before the end (H.264 360p60 all-intra, 12 Mbit/s, 150 s), resumed at 80 s, 4 runs per arm:

| Link | Default | `--tail-prefetch-kb 512` | `--bound-resumed-head` | Both |
| --- | --- | --- | --- | --- |
| 50 Mbit/s | 1.87 | 1.85 | 1.85 | 1.85 |
| 120 Mbit/s | 1.13 | 1.07 | 1.13 | 1.07 |
| 300 Mbit/s | 0.83 | 0.77 | 0.66 | 0.61 |

The bounded head opened one connection less at 300 Mbit/s and as many as before on the slower links, where 4 MB had not arrived by the time of the seek.

**The prompt start on an Apple TV (AE#1312).** Measured by the reporter on 7.85.0, on an Apple TV 4K (3rd generation) over a wired LAN ([their numbers](https://github.com/superuser404notfound/AetherEngine/issues/1312#issuecomment-7922366959)). Source: H.264 1080p25 in Matroska over HTTP, started from the beginning, with the panel already at 50 Hz so no display switch was needed.

| `vodStartsPromptly` | Starts | First frame ready to playing | `load` to playing |
| --- | --- | --- | --- |
| off | 3 | 2.45 to 2.48 s | 2.58 to 2.63 s |
| on | 4 | 0.34 to 0.35 s | 0.47 to 0.50 s |

- On a link limited to 20 Mbit/s, a 25 fps file resumed at 600 s went from 3.48 and 3.45 s to 2.23 and 2.29 s, `load` to playing.
- A 23.976 fps film that switched the display mode gained nothing (3.55 s off, 3.63 s on). The switch takes about 2.9 s and hides the hold.
- A far seek in that film took 0.31 s either way.
- No stall followed the LAN starts or the 20 Mbit/s starts with the option on.

**The hold behind a write that changes nothing (AE#1523).** Measured by the reporter on 7.83.1, on an Apple TV 4K (3rd generation) over the LAN. Source: H.264 1080p at 29.97 fps, resumed at 20:00, with the panel at 59.94 Hz before and after. tvOS posts a mode switch start for the engine's request and an end 2.50 s later, and AVPlayer holds the first frame until that end. Three starts per row, mixed order.

| Start | Playing, after the switch start | Playing, after `play()` |
| --- | --- | --- |
| as it is | 0.55, 2.54, 2.56 s | 0.16, 1.91, 2.17 s |
| `play()` 1 s later | 2.54, 2.56, 2.54 s | 1.12, 1.18, 1.16 s |
| no criteria written | no switch | 0.04, 0.04, 0.05 s |

- What decides is how soon `play()` follows the item's readiness. Within 0.17 s AVPlayer rolled at once in 32 of 32 starts, after more than 0.20 s it held in 14 of 14.
- The play gate's 300 ms of watching a multiple put `play()` right at that border.

### `customio --live` spool (AE#445, AE#460, AE#461, AE#1117)

Measured: the custom-source live harness found that host reader callbacks ran on the pump's undrained thread (AE#445), and its reload arms showed two reloads that ignored what they were asked (AE#460, AE#461). Its VOD arm showed that a closed recording read through a custom reader keeps nothing in the engine (AE#1117).

Current rule: [cli.md › The `--live` spool](cli.md#the---live-spool-ae445).

**Why the harness exists (AE#445).** Before AE#445 the custom-source live shape had no harness at all. The defect it found (host reader callbacks ran on the pump's undrained thread) was reachable by every custom reader and visible to none of the engine's own buckets.

**The reader arms.** AE#445 round 1 shipped only the Foundation arm and measured ratio 1.00 before the bridge pool and 0.00 after, which looked like the reporter's defect reproduced and fixed. It was not: his adapter `pread`s and allocates nothing, so the run had reproduced the harness's own retention with his signature. A harness that brings the cause with it matches the shape and answers a different question. Only a second arm that allocates nothing can tell those apart.

**`--reload-at` before the AE#460 follow-up.** Before that follow-up, the `--reload-at` run reported 15.0 MB (61 s of source) and a playhead of 1.90 s: the reopen rewound the host's spool to its base and re-read the whole delivered window.

**`--reload-decode-path` before the AE#461 follow-up.** Before that follow-up, the `--reload-decode-path` run logged `#460: reload applying preferredDecodePath` and then `backend native -> native, decoder=VideoToolbox H264 (HW)`: accepted, named in the log, ignored.

**`--host-carry` (AE#445 round 3).** Round 3's census on the reporter's device pinned his footprint to ONE `REALLOC`-tagged block, growing on an exact x1.25 ladder and holding every byte the session had consumed. That factor is Foundation's: `Data` grows a large buffer by `newLength >> 2`, while `av_fast_realloc` adds a sixteenth and FFmpeg's AVIO dynamic buffer a half. So the block is a Swift `Data`. The one `Data` shape that grows like that while its `count` stays tiny is a parse carry consumed from the front with `removeFirst`. That only advances the slice's lower bound and leaves the backing store holding everything below it.

**`--vod-sequential` (AE#1117).** Measured on 2026-11-23 on a MacBook Pro (M1 Pro, macOS) with a debug `aetherctl` on 7.73.0+ (`87e30b4d`). The report was a 4 GB Apple TV killed near 2 GB after about 15 minutes of an IPTV catch-up that the host read itself and loaded as `.custom(reader, formatHint: "mpegts")` with `sequentialOrigin`. Its `memprobe` grew `mallocMB` about 2 MB/s, roughly twice the bytes muxed. The fixture had the reported stream's profile: 18 minutes of H.264 Main 1920x1080 at 50 fps plus AAC-LC stereo in MPEG-TS, 7.4 Mbit/s. The run took the reported path line for line (`uniform stride fallback ... sequential origin`, retention budget 2048 MiB, `effective video route = loopback`).

| `memprobe` at t | Report: mallocMB | Report: physFP | Harness: mallocMB | Harness: physFP | Harness: cacheMB |
|---|---|---|---|---|---|
| 30 s | 233 | 361 MB | 13 | 66 MB | 51 |
| about 600 s | 1327 | 1523 MB | 14 | 63 MB | 571 |
| 931 s | 1917 | 2024 MB | 14 | 64 MB | 826 |

876 MB went through the reader in 963 s and `physFP` stayed flat (ratio -0.01 against the bytes read). The segment cache lives on disk and is read back through `mmap`, so its `cacheMB` never shows up in `mallocMB`. On this path the engine retains nothing that grows with the stream, which puts a climb like the report's in the host's reader.

### `audiotap --software` (#400)

`audiotap --software` exists because the software audio path had no harness, and that gap was real: a multichannel trap shipped (#400).

Current rule: [cli.md › audiotap](cli.md#audiotap).

With no harness here, a force unwrap that trapped on the FIRST buffer of any multichannel track shipped in 6.1.3 and survived to main (#400). The silent-downmix defect under it only showed once the trap was gone.

### Inverse telecine (#853)

Measured on 2026-11-21 on a MacBook Pro (M1 Pro, macOS) with a release `aetherctl play`, FFmpegBuild 3.17.0. Film: the Friends S1 NTSC DVD remuxes (MPEG-2 720x480, 29.97i, top field first, every frame `interlaced_frame=1`, `repeat_pict=0`). True interlaced video: clips made from the same discs, either motion-interpolated from the film to 59.94 fields (`minterpolate`), or a camera pan, a zoom and a still shot with one moving box over a frame of it at a true 60 Hz, all interleaved to 29.97i (`tinterlace`) and coded as MPEG-2 again.

Current rule: [formats.md › Inverse telecine](formats.md#inverse-telecine).

**Detection, final thresholds.**

Samples were taken at the start position and, for the comparison below, at the middle of the file.

| Material | Sample | Runs | Verdict |
|---|---|---|---|
| Friends S1, 24 episodes from their first frame | start | 24 | film in 24 |
| Same | middle | 24 | film in 24 |
| Six episodes from 2, 5, 10, 15 and 20 min | start | 30 | film in 30 |
| Season 2 trailer (film cut with titles made at video rate) | both | 3 | film in 3 |
| Three Friends scenes motion-interpolated to 59.94 fields | both | 13 | video in 13 |
| Pan, zoom and still shot with one moving box over a Friends frame | both | 12 | video in 12 |
| Synthetic 59.94 fields (`testsrc2`) | both | 2 | video in 2 |
| Synthetic PAL 25i | | 1 | not sampled (25 fps) |

**Why two signals.** `idet` after `fieldmatch` alone does not separate them: an episode's first 120 frames read 67-71% progressive (one second of black, then a fade-in made at field rate), while true video reads anywhere from 18% to 100% progressive, because its still stretches match trivially. The repeated frame of each five, at a steady phase, does separate them, but only judged by the worst 16x16 block. Judged by the frame mean, the interpolated scenes kept a five-frame rhythm and read as film in 10 of 13 samples. By the worst block the cadence share is 27-100% per film window and 0% on every true video sample.

**The early video exit.** A cycle in which even the lowest difference is motion (worst block 8 or more) is 0-22% of film cycles, where the repeat sits near still, and 66-95% of true video cycles. Twenty such cycles with at most one repeat end a sample as video. Counting every cycle with any motion instead stopped one quiet, grainy film stretch (S01E12 from 5:00) as video after 155 frames.

**What a sample reads.** From an episode's first frame film decides after 60-206 frames (the opening black and fade come first), from inside an episode after about 60. True video stops after 60-230 frames. The window was 120 decided frames in the first rounds; 60 halved what a start inside an episode downloads and changed no verdict above.

**What it costs to the first frame, and where to take the sample.** Over a network the sample costs the video it downloads before the first frame, not its decoding. S01E05 served by `Scripts/slowrange.py` (a delay on every response, one rate shared by every connection), `FIRSTFRAME` of `aetherctl play`, median of 3 runs, sample time with its rewind in brackets:

| Link | Start | Inverse telecine off | Sample at the start position | One window at the middle |
|---|---|---|---|---|
| 80 Mbit/s, 10 ms | 0:00 | 0.39 s | 0.72 s (0.31 s, film) | 2.17 s (0.90 s, film) |
| 80 Mbit/s, 10 ms | 10:00 | 1.02 s | 1.22 s (0.82 s, film) | 2.26 s (0.95 s, film) |
| 20 Mbit/s, 40 ms | 0:00 | 0.54 s | 1.84 s (1.13 s, film) | 2.96 s (2.25 s, budget spent) |
| 20 Mbit/s, 40 ms | 10:00 | 2.96 s | 3.04 s (2.24 s, budget spent) | 3.04 s (2.23 s, budget spent) |
| 8 Mbit/s, 100 ms | 0:00 | 0.84 s | 3.67 s (2.43 s, budget spent) | 9.95 s (4.65 s, budget spent) |
| 8 Mbit/s, 100 ms | 10:00 | 5.71 s | 5.50 s (4.61 s, budget spent) | 10.14 s (4.61 s, budget spent) |

- The middle window is never cheaper. Its two seeks and the reader's 4 MB blocks around them cost about a second more on the fast link, and on the slow one its rewind runs into its own timeout.
- From a resume point the start-position sample costs little: the playback seeks there and buffers the same bytes anyway.
- At 20 Mbit/s from a resume point, and at 8 Mbit/s always, the sample spends its 2 s and keeps the deinterlacer. A local file decides in 0.12-0.5 s on the M1 Pro.
- So the sample is taken at the start position, and the middle window was dropped after this comparison.

**Playback, seeks and scrub stills.**

- The output runs at 24 frames a second (`--frame-times` reads `ft=24`, the `[SWDiag]` lines `dpts=41.7/41.7`), with no frame lost in a CLI run.
- CPU per SD frame on one M1 Pro core (FFmpeg CLI, decode included): 4.5 ms for `fieldmatch` with comb scores, `bwdif` on the flagged frames and `decimate`, against 0.46 ms for `bwdif` alone. `fieldmatch` with comb scores is 2.9 ms of it, `decimate` 1.15 ms. At 29.97 frames in, that is about 14% of one core.
- Seek to first frame, eight seeks per run on S01E05, two runs each: the clock hold after a seek (`[AudioOutput] preroll ready after N ms`) took 69-77 ms median with inverse telecine and 43-45 ms without. The graph rebuilt in about 1 ms either way; `decimate` needs about five frames before its first picture.
- Scrub stills (`scrubpreview --stills`, five positions): 2-10 ms each, the same with and without, because stills keep the plain deinterlacer.

**The cadence filters on the GPU (AE#1108).** The GPU engine's chain with CPU `fieldmatch` and `decimate` before the upload, against `fieldmatch_videotoolbox` and `decimate_videotoolbox` after it. FFmpeg CLI on an M1, raw input (no decoder threads in the count), one filter thread, user plus system time per input frame, median of runs 2 to 5:

| Source | CPU stages | GPU stages |
|---|---|---|
| 480i 3:2 film, clean | 1.8 ms CPU, 1.7 ms wall | 1.5 ms CPU, 2.6 ms wall |
| 480i 3:2 film, noisy | 6.1 ms CPU, 6.3 ms wall | 1.8 ms CPU, 3.7 ms wall |
| 576i 3:2 film | 2.3 ms CPU, 2.5 ms wall | 1.8 ms CPU, 3.2 ms wall |
| 1080i 3:2 film | 11.5 ms CPU, 12.6 ms wall | 3.5 ms CPU, 7.3 ms wall |

- The CPU time drops everywhere, most where `fieldmatch`'s comb test is expensive (grain, HD). The wall time grows on clean SD, because the filter thread waits for the GPU.
- Counting user time alone, as the issue did on an M1 Max, understates the GPU chain's cost: the Metal submissions show up as system time (1.5 s against 0.4 s over 3000 frames of 576i).
- With an MPEG-2 decode in the same process, the totals move by up to 0.6 ms from run to run, because the decoder's threads are counted too. The raw-input runs above repeat within 0.1 ms after the first.
- Not measured on an Apple TV yet.

**HD and interlaced H.264 (AE#1348).** Measured on 2026-12-24 on an M1 with a release `aetherctl play`. The 1080i clips were made from 2160p film and from 1080p50 video shot at 50 Hz, with light noise added, put on 29.97i and coded as interlaced H.264 at up to 30 Mbit/s. No real 1080i film disc has been tested, and nothing in VC-1.

| Clip | Verdict | Sample, whole picture | Sample, middle quarter |
|---|---|---|---|
| 3:2 film, daylight scene | film | 575 ms | 255 ms |
| 3:2 film, quiet scene | film | 1511 ms | 471 ms |
| Same daylight clip in MPEG-2 | film | | 230 ms |
| 1080i video, two stretches | video in both | 427-454 ms | 217-220 ms |
| Film motion-interpolated to 59.94 fields, two scenes | video in both | | 184-244 ms |
| 25p film on 29.97i, two scenes | video in both | 366-2076 ms | 212-1397 ms |
| 30p in interlaced coding | video | 829 ms | 439 ms |

- **Why the steady repeat decides alone.** `idet` read the quiet scene 0% progressive over the 138 decided frames of its sample, while the repeated frame sat at one phase in nearly every cycle. The progressive share alone delayed that verdict to frame 210 in the whole picture. None of the seven clips that are not 3:2 film had a single cadence hit.
- **Why the middle quarter.** `idet` takes about 10 ms of a 1080 frame, `fieldmatch` about 3, the decode 3.5. On the quarter the two filters take under 2 ms together.
- **Why a still opening decides nothing.** A dark film opening read as video after one moving cycle. Now the sample reads on to its ceiling (0.9 s here) and ends inconclusive, which keeps the deinterlacer.
- **What it costs over a network**, `FIRSTFRAME` with a shared rate and a delay per response (`Scripts/slowrange.py`), two runs each: 1080i video at 80 Mbit/s and 10 ms 0.19-0.30 s without the sample and 0.51-0.52 s with it, at 30 Mbit/s and 40 ms 0.30 s and 1.07 s. The 3:2 clip: 0.22 s and 0.77 s, then 0.38 s and 1.67 s. The film clip runs at 14 Mbit/s, the video at 10.
- **Playback.** The GPU chain held the decoder thread 6.2 ms per 1080i frame, the deinterlacer alone at field rate 5.7 ms.

### DASH subsegment fetches (AE#1212)

Measured with `aetherctl play` on a Mac (M3, macOS 27) against a synthetic DASH title (300 s, 852x480 H.264 at about 540 kb/s with 5 s subsegments, plus AAC, one sidx per file) behind a range origin with a per-request first-byte delay and a per-connection rate limit, 3 runs each. It decided the subsegment cache and the fetch ahead in [formats.md](formats.md#mpeg-dash-on-demand).

| Origin | Before: open / first frame | After: open / first frame |
|---|---|---|
| 150 ms first byte, 8 Mb/s | 4744 to 4767 ms / 4.94 to 4.99 s | 638 to 649 ms / 1.33 to 1.66 s |
| 400 ms first byte, 3 Mb/s | 12580 to 12620 ms / 12.9 to 13.4 s | 1650 to 1658 ms / 3.17 to 3.20 s |

- Before, the cache held eight 1 MiB blocks per file counted from byte 0, filled through the ranged reader's window that starts at 256 KiB. The open fetched each file's head again and then 256 KiB, 512 KiB and 1 MiB in series: about 3.5 MB in six requests before the first frame, where the first subsegment of each file is about 400 KB together.
- After, the open asks for both heads and then the first subsegment of each file in parallel.
- Over 60 s of the 480p title: 50 requests and 10.0 MB after, 12 requests and 21.5 MB before (the old path fetched far ahead in long ranges).
- Without any block cache, one video file took 1,042 requests for 45 s; the 1 MiB block cache brought that to 65.

### play: shared source bytes

Measured: what [`sharesSourceBytes`](api.md#sharessourcebytes) buys when side readers read the same source as the pump, on ranged and one-request origins, and that it costs nothing without subtitles. It is why the option exists, why a side reader shares the link as it does (see [Sharing the link with video](architecture-native.md#sharing-the-link-with-video)), and why the store stays on for one-request origins (see [the spec › One-request origins](notes/shared-source-bytes-spec.md#one-request-origins)).

Current rule: [api.md › sharesSourceBytes](api.md#sharessourcebytes).

Setup for both tables: `aetherctl play --seconds 150 --start-position 30` (debug build) on a Mac, against `Scripts/slowrange.py` (one rate shared by every connection, 100 ms per request). Source: a 180 s 1080p H.264 Matroska with AAC and an English SRT track (`motion`, keyframes every 10 s; `motion2s`, every 2 s). Subtitle cells select English (`--subs eng`) at the default forward reach (60 s) or at reach 0 (`--subtitle-advance-reach 0`); seek cells seek to 90, 60 and 120 s, 25 s apart. Two runs per cell; the tables give their mean. "Off" is the option off, "on" the option on. Compare rows within one table: the two were taken on different days.

**Ranged origins, pump and subtitle prefetcher (2026-12-15).** Taken on an earlier commit of this change, where the store served the pump and the subtitle forward prefetcher. Origin bytes are what `slowrange.py` sent; the ratio is origin over distinct bytes.

| Cell | Option | Origin MB | Origin / distinct | Position s | Rebuffer s | Seek wait s | First playing s |
| --- | --- | --- | --- | --- | --- | --- | --- |
| motion 18 Mbit/s no subs | off | 218 | 1.00 | 179.0 | 0.0 | 0.0 | 5.1 |
| motion 18 Mbit/s no subs | on | 218 | 1.00 | 178.9 | 0.0 | 0.0 | 5.1 |
| motion 18 Mbit/s no subs seeks | off | 212 | 1.00 | 180.0 | 9.2 | 12.3 | 5.0 |
| motion 18 Mbit/s no subs seeks | on | 212 | 1.00 | 180.0 | 9.2 | 12.4 | 4.9 |
| motion 18 Mbit/s subs reach 0 | off | 218 | 1.00 | 179.5 | 0.0 | 0.0 | 5.0 |
| motion 18 Mbit/s subs reach 0 | on | 218 | 1.00 | 179.0 | 0.0 | 0.0 | 5.1 |
| motion 18 Mbit/s subs reach 0 seeks | off | 210 | 1.00 | 180.0 | 9.5 | 12.6 | 5.0 |
| motion 18 Mbit/s subs reach 0 seeks | on | 212 | 1.00 | 180.0 | 9.2 | 12.3 | 5.0 |
| motion 18 Mbit/s subs | off | 272 | 1.11 | 171.3 | 8.2 | 0.0 | 5.0 |
| motion 18 Mbit/s subs | on | 247 | 1.00 | 179.3 | 0.0 | 0.0 | 5.0 |
| motion 18 Mbit/s subs seeks | off | 293 | 1.31 | 180.0 | 27.3 | 16.5 | 5.0 |
| motion 18 Mbit/s subs seeks | on | 227 | 1.00 | 180.0 | 10.8 | 15.6 | 4.9 |
| motion 3 Mbit/s no subs | off | 54 | 1.01 | 64.8 | 96.7 | 0.0 | 22.8 |
| motion 3 Mbit/s no subs | on | 54 | 1.01 | 64.8 | 97.2 | 0.0 | 22.8 |
| motion 3 Mbit/s no subs seeks | off | 66 | 1.01 | 134.8 | 124.6 | 84.0 | 22.9 |
| motion 3 Mbit/s no subs seeks | on | 65 | 1.01 | 134.8 | 126.0 | 85.1 | 23.2 |
| motion 3 Mbit/s subs reach 0 | off | 52 | 1.01 | 63.9 | 98.6 | 0.0 | 23.5 |
| motion 3 Mbit/s subs reach 0 | on | 52 | 1.01 | 63.9 | 98.6 | 0.0 | 23.4 |
| motion 3 Mbit/s subs reach 0 seeks | off | 64 | 1.01 | 134.8 | 128.7 | 85.9 | 23.5 |
| motion 3 Mbit/s subs reach 0 seeks | on | 64 | 1.01 | 134.8 | 129.1 | 86.3 | 23.5 |
| motion 3 Mbit/s subs | off | 56 | 1.01 | 46.9 | 92.6 | 0.0 | 36.9 |
| motion 3 Mbit/s subs | on | 54 | 1.01 | 62.6 | 96.8 | 0.0 | 27.4 |
| motion 3 Mbit/s subs seeks | off | 69 | 1.01 | 123.9 | 116.4 | 99.2 | 63.2 |
| motion 3 Mbit/s subs seeks | on | 63 | 1.01 | 134.9 | 105.0 | 88.9 | 76.4 |
| motion2s 3 Mbit/s no subs | off | 52 | 1.01 | 58.8 | 80.5 | 0.0 | 35.3 |
| motion2s 3 Mbit/s no subs | on | 52 | 1.01 | 58.8 | 80.5 | 0.0 | 35.3 |
| motion2s 3 Mbit/s subs | off | 56 | 1.02 | 42.8 | 58.5 | 0.0 | 58.5 |
| motion2s 3 Mbit/s subs | on | 52 | 1.01 | 58.8 | 80.5 | 0.0 | 39.7 |

- **Subtitles at the default reach** are where it pays. The forward prefetcher's copy of the pump's bytes is gone (18 Mbit/s with seeks: 293 MB to 227 MB, ratio 1.31 to 1.00; without seeks 272 MB to 247 MB), and the link it took goes to video: rebuffering at 18 Mbit/s falls from 27.3 s to 10.8 s with seeks and from 8.2 s to none without; at 3 Mbit/s playback gets 15.7 s further with keyframes every 10 s (62.6 s against 46.9 s; 64.8 s without subtitles) and 16 s further with keyframes every 2 s (58.8 s, as far as without subtitles).
- **The first frame at 3 Mbit/s with subtitles** comes at 27.4 s against 36.9 s off, still behind 22.8 s without subtitles. Two fixes for the rest were measured and rejected (see [the spec › Measured and rejected](notes/shared-source-bytes-spec.md#measured-and-rejected)).
- **Without subtitles or at reach 0** the option changes nothing: on and off agree within run-to-run noise in every such cell.
- **Baseline drift.** Some option-off cells moved between the baseline runs (the build before the store, early 2026-12-15) and these, by the same amount with the option on and off: reach 0 at 3 Mbit/s (first frame 22.8 s to 23.5 s) and 18 Mbit/s seeks without subtitles (seek wait 10.3 s to 12.3 s) and the 2 s keyframe fixture without subtitles (position 61.7 s to 58.8 s). That build itself, rerun after the matrix, reproduces the new numbers exactly, so the drift is the machine, not the code. The table therefore compares off and on from the same day's runs.
- **"First playing" in seek cells** is the first `playing` phase, which comes after the first seek (about 27.7 s in) when the first frame has not beaten it: 63.2 s and 76.4 s at 3 Mbit/s with subtitles are that, not slow starts.

**Every reader and one-request origins (2026-12-16).** Taken once the attachment reader, the open's tail prefetches and the one-request side readers read the store too. One-request cells add `--held-connection` or `--sequential-origin` against the same ranged origin. In these runs the native session still rebuilt its open profile without the store, so they measure the playback reader and subtitle sharing, not disk savings, restart reuse or I-frame reuse. The native session now carries the store (`SessionSharesSourceBytesOnlyWhenAskedTests.nativePlaybackStore`); the native disk-tier entry below measures it.

- **Network MB** is what `aetherctl` counted on the network for every reader (`network=` in its `bytes:` line). The origin's log records only requests that finished, so it misses a request still open at the end, such as the one GET of a sequential origin.
- **Seek wait** is the time in the `seeking` phase only. A seek that lands into a stall is counted as rebuffering, so these seek waits are shorter than the ranged table's.

| Cell | Option | Network MB | Position s | Rebuffer s | Seek wait s | First playing s | Cues | Store peak MB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 18 Mbit/s no subs seeks | off | 212 | 180.0 | 9.2 | 3.2 | 5.1 | 0 | 0 |
| 18 Mbit/s no subs seeks | on | 212 | 180.0 | 9.2 | 3.2 | 5.0 | 0 | 224 |
| 3 Mbit/s no subs | off | 52 | 63.3 | 100.7 | 0.0 | 23.5 | 0 | 0 |
| 3 Mbit/s no subs | on | 52 | 63.3 | 101.3 | 0.0 | 22.7 | 0 | 60 |
| 3 Mbit/s subs reach 0 | off | 52 | 63.3 | 100.3 | 0.0 | 23.6 | 7 | 0 |
| 3 Mbit/s subs reach 0 | on | 52 | 63.3 | 101.1 | 0.0 | 22.7 | 8 | 60 |
| 3 Mbit/s subs | off | 56 | 46.9 | 103.7 | 0.0 | 36.9 | 4 | 0 |
| 3 Mbit/s subs | on | 52 | 63.0 | 97.8 | 0.0 | 26.6 | 7 | 60 |
| 3 Mbit/s subs seeks | off | 69 | 123.9 | 91.8 | 71.6 | 63.8 | 7 | 0 |
| 3 Mbit/s subs seeks | on | 65 | 134.8 | 106.3 | 41.8 | 26.8 | 10 | 88 |
| 3 Mbit/s subs seeks, 16 MiB store | on | 65 | 134.8 | 106.4 | 41.7 | 26.8 | 10 | 16 |
| 3 Mbit/s subs, held connection | off | 56 | 46.9 | 105.0 | 0.0 | 35.8 | 4 | 0 |
| 3 Mbit/s subs, held connection | on | 52 | 63.9 | 100.3 | 0.0 | 22.6 | 8 | 60 |
| 18 Mbit/s subs seeks, held connection | off | 290 | 180.0 | 27.0 | 3.5 | 5.1 | 25 | 0 |
| 18 Mbit/s subs seeks, held connection | on | 210 | 180.0 | 9.2 | 3.2 | 5.0 | 25 | 224 |
| 18 Mbit/s subs seeks, sequential origin | off | 275 | 136.1 | 5.1 | 0.0 | 13.7 | 31 | 0 |
| 18 Mbit/s subs seeks, sequential origin | on | 246 | 143.2 | 0.1 | 0.0 | 11.9 | 34 | 240 |

- **One-request origins are where the store pays most.** On a held connection the subtitle side readers used to send their own requests beside the pump's; with the store they read only what the pump's one connection brought. At 18 Mbit/s with seeks the session fetches 210 MB against 290 MB, and rebuffering falls from 27.0 s to 9.2 s. At 3 Mbit/s the first frame comes at 22.6 s against 35.8 s, playback gets 17 s further (63.9 s against 46.9 s, as far as without subtitles) and twice the cues are published. On a sequential origin the session fetches 246 MB against 275 MB, starts 1.8 s sooner, plays 7 s further and publishes 3 more cues.
- **Ranged origins without subtitles or at reach 0** change nothing but the start, which comes about 1 s sooner at 3 Mbit/s (22.7 s against 23.5 s), most likely because the attachment reader and the side readers' tail prefetches read the store instead of the link. With subtitles at the default reach the first frame comes at 26.6 s against 36.9 s.
- **The 3 Mbit/s seek cells race the first seek.** With the option on, the first frame (26.8 s) beats the first seek (about 27.8 s) in every run, so playback shows the start position for a second, then seeks and rebuffers. With it off the first frame loses the race, so its "first playing" (63.8 s) is the end of the first seek, not a slow start. The race, not the store, decides those cells' rebuffering and "first playing".
- **A 16 MiB store costs nothing here**: the 16 MiB row matches its default row (64 MiB on iOS and tvOS, 256 MiB on macOS, where this bench ran). Every cell stays at or under its budget.
- **A sequential origin on a link slower than the video does not start, with or without the store.** At 3 Mbit/s, both `--sequential-origin` cells failed every run: AVPlayer's playlist load gives up after about 42 s with `resource unavailable` before the first segment exists. So this is not a store regression, and the table leaves those cells out.
- **Live backing buffers stay inside the budget (2026-12-16).** A test probe counts at the store's allocate and free sites, apart from its counters. Before the fix, one 16 MiB write into an 8 MiB store with the disk tier on peaked at 16 MiB live while `peakAllocatedBytes` said 8 MiB, and a spill's commit or cancel let the next block in at 12 MiB live: a dropped or spilled buffer gave up its share of the budget before it was freed. Each buffer is now freed in the critical section that gives up its share (`SourceByteStoreConcurrencyAndBoundsTests`). Freeing a touched 4 MiB buffer took under 1 us at p50 and 3 us at worst (300 runs on an Apple silicon Mac), so the free stays under the lock.
- **Disk eviction keeps its `unlink` under the store lock.** Unlinking a 4 MiB block file took 60 to 85 us at p50 and under 150 us at worst (300 runs, same Mac). It happens once per 4 MiB of disk-tier churn, about every 2 s at 18 Mbit/s. Moving it out of the lock would need a unique file per spill generation, which this cost does not justify. Apple TV storage is not measured.
- **Native sessions and the disk tier (2026-12-16).** These runs have the store on native sessions, with disk reads, spill writes and feed drains off the store lock and the playback threads. A 12-cell matrix on the 12 Mbit/s fixture (45 s runs at 18 Mbit/s with seeks, 55 s runs at 3 Mbit/s):

  | Cell | Off | On |
  | --- | --- | --- |
  | No subtitles: network, first play, rebuffering | 88.2 MB, 4.48 s, 8.05 s | 88.1 MB, 4.39 s, 8.09 s |
  | Held connection, subtitles, 18 Mbit/s with seeks: network | 102.5 MB | 86.9 MB (-15%) |
  | Same: rebuffering | 15.33 s | 8.09 s (-47%) |
  | Subtitles, 3 Mbit/s: first play, ranged | 36.38 s | 26.45 s |
  | Subtitles, 3 Mbit/s: first play, held connection | 35.65 s | 22.42 s |
  | 16 MiB store: process peak RSS | 132.8 MB | 136.2 MB (store peak 16 MB) |

  At 3 Mbit/s with subtitles playback also gets 5 to 6 s further.
- **The disk tier serves native seeks back.** A native run (`--source-store-mb 16`, `--subs eng`) seeking from 10 s to 130 s and back to 20 s served 38 MB from the store, **35 MB of it from the disk tier** (`diskHit 35MB`, `peakDisk 48MB`, `peak 16MB`). Process peak RSS was 161.3 MB, and the return seek took 79 ms.

Smoke test (2026-12-16). A synthetic 14 s H.264/AAC Matroska file (7,879,646 bytes, three English SRT cues) ran to the end on loopback at 20 Mbit/s and 50 ms per request. With `aetherctl play --subs eng --subtitle-advance-reach 0`, the readers received 8,272,862 network bytes with sharing off and 8,207,326 with `--shares-source-bytes --source-store-mb 4`. The attachment reader reused the 65,536-byte suffix. With `--host-calls subsatload` and sharing on, the cues appeared at 0.50, 4.00 and 9.00 s and cleared at 3.00, 7.00 and 12.00 s. This short run checks cue delivery and tail reuse. It does not measure long-session disk savings.

### Gapless joins (`aetherctl gapless`, AE#1288)

Measured on 2026-12-17 on an M1 Mac (macOS 27.2.1) with a debug `aetherctl` on the AE#1288 branch (`4a5cb5fc4`). It showed every format joining sample-exact on the FFmpeg host. On the AVPlayer host it first found a gap of 64 to 108 ms, caused by the host's own end-of-item path, and after the fix (`6cceb375e`) joins that match the offline reference. The summary is in [formats › Gapless joins](formats.md#gapless-joins-between-audio-only-tracks-ae1288).

**The signal.** `Scripts/gapless-fixtures.sh` writes one 441 Hz sine, 44.1 kHz stereo, 12 s, and cuts it at sample 264637 into two tracks. One period is exactly 100 samples, and the cut is not a multiple of any codec's frame (AAC 1024, MP3 1152, Opus 960), so every encoder pads the end of track 1. Each half is encoded as FLAC (`flac`), ALAC and AAC in `.m4a` (`afconvert`), MP3 with and without the LAME header (`lame`, `lame -t`) and Opus (ffmpeg `libopus`).

**The capture.** `aetherctl gapless` loads track 1 audio-only, preloads track 2, seeks to 3 s before the end and plays. A CoreAudio process tap on its own process records the mixed output (48 kHz here) and mutes the speakers while it runs. The same tap covers both hosts, because the AVPlayer host renders inside AVFoundation where the engine's audio tap cannot see.

**The check**, on the recording without its first and last 100 ms:

- `silent_samples`: samples in runs of at least four below 1% of the sine's level. The sine never stays that low for two samples in a row.
- `dip_ms`: time the level stays below half.
- `phase_jump_samples`: the largest jump of the sine's phase between 20 ms windows, in source samples. Lost or doubled samples show here, modulo one period.
- `step_ratio`: the largest step between two samples against the sine's own largest step. A click is well above 1.

`aetherctl gapless --analyze ref-<format>.wav` runs the same check on the offline reference the script writes.

Offline reference (ffmpeg decode, both halves end to end, 44.1 kHz except Opus at 48 kHz):

| Format | silent | dip ms | phase jump | step ratio |
| --- | --- | --- | --- | --- |
| FLAC, ALAC | 0 | 0 | 0.00 | 1.00 |
| AAC | 0 | 0 | -0.08 | 1.03 |
| MP3 with LAME header | 0 | 0 | 0.00 | 3.59 |
| MP3 without LAME header | 1269 | 31.7 | 27.79 | 10.43 |
| Opus | 0 | 0 | -0.73 | 2.78 |

Through the engine, routing left to the engine (`--path auto`):

| Format | Host | silent | dip ms | phase jump | step ratio |
| --- | --- | --- | --- | --- | --- |
| FLAC | FFmpeg | 0 | 0 | 0.04 | 1.00 |
| Opus | FFmpeg | 0 | 0 | -0.39 | 2.31 |
| ALAC, run 1 / 2 / 3 | AVPlayer | 0 / 0 / 0 | 0 / 0 / 0 | -0.01 / -0.02 / -0.02 | 1.00 / 1.00 / 1.00 |
| AAC, run 1 / 2 / 3 | AVPlayer | 0 / 0 / 0 | 0 / 0 / 0 | -0.09 / -0.10 / -0.08 | 1.03 / 1.03 / 1.02 |
| MP3 with LAME header, run 1 / 2 / 3 | AVPlayer | 0 / 0 / 0 | 0 / 0 / 0 | -0.02 / -0.02 / -0.02 | 2.50 / 3.14 / 2.47 |
| MP3 without LAME header, run 1 / 2 / 3 | AVPlayer | 1397 / 1380 / 1403 | 29.5 / 31.8 / 31.8 | 25.03 / 24.53 / 24.45 | 9.86 / 10.08 / 10.43 |

The AVPlayer rows were measured on `6cceb375e`. Every run logged one crossing into the queued item and no queue rebuild. The MP3 without a header loses about 1400 samples at 48 kHz, the reference's 1269 at 44.1 kHz.

Forced onto the FFmpeg host (`--path software`):

| Format | silent | dip ms | phase jump | step ratio |
| --- | --- | --- | --- | --- |
| FLAC | 0 | 0 | 0.04 | 1.00 |
| ALAC | 0 | 0 | 0.04 | 1.00 |
| AAC | 0 | 0 | 0.12 | 1.02 |
| MP3 with LAME header | 0 | 0 | 0.05 | 3.10 |
| MP3 without LAME header | 1384 | 31.8 | 23.83 | 10.46 |
| Opus | 0 | 0 | -0.69 | 2.09 |

**Before the fix the AVPlayer joins left 64 to 108 ms of silence** (on `4a5cb5fc4`, 3000 to 5200 silent samples in 10 of 12 runs). Every run with a gap logged `moved on to an item queued after the end`. When the end notification reached the host, the queue player still named the old item at rate 1, about to move on by itself, and the host removed both items and inserted the next one alone, which started it cold. `6cceb375e` rebuilds the queue only when the player has really stopped at the end.

**MP3 on the FFmpeg host played from the start** (`--lead 60 --capture 9`). At the time a seek in a raw `.mp3` on that host ended the item at once, on `main` too. MP3 in Matroska seeked there normally.

The cause was in the demuxer, not the join. After `avformat_seek_file` it called `avformat_flush` once more. Raw MP3, AAC, AC-3, E-AC-3, DTS and WAV sit on libavformat's generic index: their packets carry no timestamps, and the demuxer numbers them from the timestamp the seek leaves on the stream. The second flush reset that, so the first packet after a seek to 30 s read 0 s while its byte position was right. Measured on 60 s files from `ffmpeg -f lavfi -i sine`: MP3 with and without a Xing header, AAC (ADTS) and AC-3 all read pts 0 after a seek to 30 s, and 29.97 to 29.99 s with the fix. FLAC, whose parser stamps every frame itself, read 29.98 s either way. A time seek that landed now skips the second flush on generic-index formats (`Demuxer.keepsLandingTimestamps`). A seek that failed or that the read deadline cut short keeps it, because a scan cut in the middle can leave packets and parser state behind. Every other reposition keeps it too.

The generic index also covers raw TrueHD/MLP and the raw video elementary streams (H.264, HEVC, VC-1, MPEG-1/2, MPEG-4 Part 2, AV1 OBU). Measured on 20 s files from `ffmpeg -f lavfi -i testsrc2` and `sine`, a seek to 10 s, old flush against new:

| File | Demuxer, first packet after the seek | Engine |
| --- | --- | --- |
| Raw H.264 (`.h264`) | Seek does not land either way (no duration, no timestamps to search), so the flush still runs | Native remux refuses the file (zero duration), software path ends at once. Same old and new |
| Raw HEVC (`.hevc`) | Same as H.264 | Same as H.264 |
| MPEG-2 ES (`.m2v`) | Old pts 0.04 s, new 10.04 s, same byte position | Plays on the software path. Duration reads 0, so the engine clamps the seek. Same old and new |
| Raw TrueHD (`.thd`) | Old pts 0.00 s, new 10.00 s, same byte position | Audio host, duration 0, seek clamped. Same old and new |

So no path got worse, and the demuxer's timestamps after a seek are right where they were wrong before. The MLP file ffmpeg wrote did not open, so MLP is not measured.

## Engine architecture

Measurements behind [architecture.md](architecture.md), [architecture-native.md](architecture-native.md) and [architecture-software.md](architecture-software.md).

### Deinterlace graph cost (AE#1112)

Measured on 2026-11-23 on a MacBook Air (M1, macOS) with a release `aetherctl play`, FFmpegBuild 3.19.0, the default GPU engine. The figures are the steady `[Deinterlace] timing` windows of two runs per chain (the first window of a run includes the graph's start and reads a higher `max`). Per input frame, in ms.

Current rule: [architecture-software.md › Deinterlace timing log](architecture-software.md#deinterlace-timing-log-ae1112).

| Source | Chain | Out per 240 in | pull | transfer | decode | held | Input / output interval |
|---|---|---|---|---|---|---|---|
| 1080i MPEG-2, 29.97 (`testsrc2`, 15 Mbit/s) | `bwdif_videotoolbox`, field rate | 480 | 6.1-6.2 | 3.8-3.9 | 1.4-1.7 | 11.3-11.8 | 33.4 / 16.7 |
| 480i MPEG-2, 3:2 telecined 23.976 film | GPU inverse telecine + `bwdif_videotoolbox` | 192 | 2.7-2.8 | 0.6-0.7 | 0.5 | 3.9 | 33.4 / 41.7 |
| Same file, `--inverse-telecine off` | `bwdif_videotoolbox`, field rate | 480 | 2.6-2.7 | 1.7-1.8 | 0.7 | 5.0-5.2 | 33.4 / 16.7 |

- `push` read 0.00-0.01 ms on every chain: the buffer source only queues, the graph runs in `pull`.
- The copy out of FFmpeg's pool costs about a third of the graph at 1080i (3.9 ms for two output frames).
- `decode` is this thread's wait in libavcodec, not the decode itself: MPEG-2 decodes on frame threads.
- None of this is an Apple TV figure. The decoder thread's share of a 16.7 ms field interval is what an Apple TV log should be read against.
- The table predates FFmpegBuild 4.0.1 (AE#1193), whose `bwdif_videotoolbox` reads integer texture views and runs one lane for luma. Run through the FFmpeg CLI on an M1, that took 1080i NV12 at field rate from about 6.1 to 3.7 ms per input frame, with the same frames. FFmpegBuild 4.2.2 (AE#1193 round two) runs two luma samples per thread and cut the GPU time per 1080i NV12 field from 0.189 to 0.131 ms on an M1 Max; through the FFmpeg CLI on an M1, upload and download included, 1080i NV12 got 22% faster. The `pull` column above has not been measured again.
- tvOS accepts the half-width luma views that FFmpegBuild 4.2.2 reads through. The reporter of AE#1193 [ran a 1080i MPEG-2 channel](https://github.com/superuser404notfound/AetherEngine/issues/1193) for about three minutes on 2026-12-21 (Apple TV 4K with A15, tvOS 27.3, AetherEngine 7.85.0): the GPU filter stayed on to the end, with no graph error and no dropped frame.
- That run does not show whether 4.2.2 is faster on an Apple TV. `pull` had a median of 12.42 ms per input frame and the decoder thread was held for 15.59 ms, against 11.10 ms (one window) and 14.4 ms (median) on the same box with AetherEngine 7.83.1, [measured for AE#1230](https://github.com/superuser404notfound/AetherEngine/issues/1230). The upscaler had changed from Lanczos to EWA Lanczos in between, and `pull` includes the wait for the GPU they share. A clean comparison needs the upscaler off on both builds.
- AetherEngine 8.0.0 is faster there (FFmpegBuild 4.5.0, one GPU wait per frame). The same reporter [measured two live 1080i channels](https://github.com/superuser404notfound/AetherEngine/issues/1493) on 2026-12-31 (tvOS 27.3, upscaler on EWA Lanczos, medians of four windows per box, in ms per input frame). On the A15 `pull` was 8.22 and the decoder thread was held for 12.09, against 12.42 and 15.59 with 7.85.0. The EWA stage got lighter in 8.0.0 too, so part of the gain may come from there. On an A19 it was 5.62 and 8.37.

### Segment cutting by decode time

Observed: comparing a packet's DTS against PTS-valued boundaries split GOPs across segments and showed blocky corruption after a rebuffer. That is why every segment now opens on its own random-access point.

Current rule: [architecture-native.md › Cutting segments at runtime](architecture-native.md#cutting-segments-at-runtime).

The earlier code assigned each packet to a segment by its DTS against PTS-valued boundaries. With B-frame reorder, a keyframe whose DTS trailed its PTS fell into the previous segment, so the next segment started mid-GOP and depended on its predecessor. A fresh decode at that boundary (rebuffer recovery) showed brief blocky corruption (#92).

### HDR still tone-map graph

Measured on 2026-12-08 on a MacBook Pro (M3 Max, macOS) with a debug test build, FFmpegBuild 4.0.1. A 1920x1080 10-bit BT.2020 PQ frame was mapped 20 times, each time with a new `HDRToneMapper` and then with one kept mapper. Per still, in ms:

| Output width | New graph | Kept graph |
|---|---|---|
| 320 (scrub still) | 4.1 | 0.5 |
| 640 (I-frame JPEG) | 4.5 | 0.9 |

Building the graph is most of the cost. Every cache-backed scrub extractor shares one graph, so a drag across segments of one source pays it once, not once per segment.

Current rule: [architecture-native.md › Trick play and scrub stills](architecture-native.md#trick-play-and-scrub-stills).

### Native scrub picture latency

Measured: on a native AVKit scrub the picture arrives a fetch and a decode after the producer restart drains, 1.4 s on a WAN source in the reporting host's capture. So a scrub's window ends when the picture reaches the restarted region, not when the restart drains.

Current rule: [architecture-native.md › Seek events](architecture-native.md#seek-events).

### Lost subtitle selection after a background teardown

Observed: a background teardown lost an explicitly picked subtitle track, because the reload took its snapshot after the teardown had wiped the state. The same split broke the native host shell (Sodalite#149). That is why a teardown now hands its state to the reload that follows it.

Current rule: [architecture-native.md › What a teardown hands the reload that follows it](architecture-native.md#what-a-teardown-hands-the-reload-that-follows-it).

Every reload path snapshots the state it restores (the #170 subtitle carryover, the audio pick, the disc title) right before its own `stopInternal`. That only works while teardown and reload are the same call. The background path splits them: it tears down when the app sleeps and reloads on return. So the reload's snapshot ran long after the state was wiped, and restored nothing.

For subtitles that left the rebuilt session without a drain target: no cue was delivered and every delivery log stayed silent, which looked like a delivery bug rather than a lost selection. Only an explicitly picked track was lost; an auto-picked one came back through the reload's re-run of preferred-language selection.

The native host shell had the same split (Sodalite#149): checking `playbackBackend` alone threw away the `NativeAVPlayerHost` the teardown had kept, and the viewer came back from a tvOS screensaver to playing video with a dead system Now-Playing card.

### Main-actor time of a software seek

Current rule: [architecture-software.md › Clock and transport](architecture-software.md#clock-and-transport).

**Mac (M5 Pro),** measured on 2026-12-30 in a Release build with `aetherctl play --sw`, 20 seeks per run, one second apart, while playing. The value is the longest time the main thread did not answer a ping from a second thread, per seek.

| Source | Seeks per version | Flushes on the main actor (shortest / median / longest) | Flushes off it |
| --- | --- | --- | --- |
| AV1 10-bit, 3840x2160 at 60 fps, AAC | 80 | 39.5 / 52.6 / 59.4 ms | under 4 ms, every seek |
| MPEG-2, 1920x1080 at 30 fps, AC-3 | 20 | 39.7 / 50.5 / 54.0 ms | under 4 ms, every seek |

- Nearly all of it is `AVSampleBufferAudioRenderer.flush()`: 46 to 58 ms over eight AV1 seeks. The video decoder's flush took about 1 ms, once 9 ms.
- Not measured on an Apple TV.

### Dual-layer in-place output metadata

Measured on the Mac only: writing output metadata in place changes no pixel, so the dual-layer base-layer decoder does it (`allowsInPlaceOutputMetadata`).

Current rule: [architecture-software.md › VideoToolbox output metadata](architecture-software.md#videotoolbox-output-metadata).

The check: 240 frames of two real FEL clips were bit-identical with and without the copy. A long-GOP picture comparison on the Apple TV decoder is still open.

### HDR10 metadata on the software path reaches the television (AE#957)

Measured on an Apple TV 4K (A12, tvOS 27.2) into an LG OLED77G4 on 2026-11-13: mastering display and content light level attached to the buffers given to `AVSampleBufferDisplayLayer` reach the television, on VideoToolbox's buffers and on buffers the engine rendered itself.

Current rule: [architecture-software.md › VideoToolbox output metadata](architecture-software.md#videotoolbox-output-metadata).

The check: the metadata on an unchanged picture switched every 3 s between a 1000 and a 4000 nit set. Filmed with the exposure locked, the ratio of the 4000 to the 1500 nit patch followed each switch about 2 s later, as it does when AVPlayer switches between a 1000 and a 4000 nit clip. Numbers and method: [`Probes/HDR10PassThrough`](../Probes/HDR10PassThrough/README.md), with the probe described in [architecture-software.md › HDR10 pass-through probe](architecture-software.md#hdr10-pass-through-probe). Also found: VideoToolbox attaches no HDR10 metadata to the frames it decodes, so the software path sent none.

### Colour space on SDR software frames

Measured on 2026-12-18 on a MacBook Air (M4, built-in P3 display, macOS 27.2.1): H.264 test clips of 24 grey steps and 16 colours, BT.709 video range unless noted, played on the software route with and without the colour space on the frame, and by AVPlayer. It decided that an SDR frame of the software decoder carries the space.

Current rule: [architecture-software.md › VideoToolbox output metadata](architecture-software.md#videotoolbox-output-metadata).

Values read off a window capture, sRGB, 0 to 255:

| Source value | Tags only | Tags and space | AVPlayer |
|---|---|---|---|
| 11.6 | 1.6 | 8.8 | 8.8 |
| 25.6 | 12.6 | 27.0 | 27.0 |
| 48.9 | 37.9 | 56.0 | 56.0 |
| 90.8 | 82.1 | 102.0 | 102.0 |
| 167.7 | 163.0 | 177.0 | 177.0 |
| 140/92/69 | 133/83/59 | 150/103/78 | 150/103/78 |

- An untagged HD clip, a full-range clip, an SDR BT.2020 clip and an interlaced HD clip with no colour tags change the same way. The interlaced one does so from either deinterlacer. An interlaced HD clip that names only its matrix does too.
- Interlaced clips tagged BT.709, and an interlaced SD clip with no tags, read the same before and after from the GPU deinterlacer. The space it writes on those draws like the decoder's.
- Clips with BT.470 tags did not, because the GPU deinterlacer makes their space from a gamma level (2.8 for PAL, 2.2 for NTSC). The decoder now replaces it. A source grey of 48.9:

  | Clip | Deinterlacer's space | Tags' space | AVPlayer |
  |---|---|---|---|
  | PAL, interlaced | 25.1 | 56.0 | 64.0 |
  | NTSC, interlaced | 44.9 | 56.0 | 64.0 |
  | PAL or NTSC, progressive | none written | 56.0 | 64.0 |

- A clip with BT.470 tags that starts progressive and turns interlaced stopped on one picture while the gamma level was on the frames. It plays on without it.
- A clip tagged SMPTE 170M in all three drew like AVPlayer without the space too, so there it changes nothing.
- The luma codes that reach the layer are the file's own in every case. Only the drawing differs.
- The space CoreVideo makes from BT.709 tags is close to a 1.96 power curve, so AVPlayer itself draws the middle greys lighter than their sRGB value. `CGColorSpace.itur_709` draws the same as no space.
- macOS only. tvOS and iOS have not been measured.

### Per-frame cost of the software path (AE#957)

Measured on an Apple TV 4K (A12, tvOS 27.2) on 2026-11-13 with `AetherEngine.runPerFrameBenchmarks`, 4K P010, 300 runs per case.

Current rule: [architecture-software.md › VideoToolbox output metadata](architecture-software.md#videotoolbox-output-metadata).

| Case | Median (us) | p99 (us) |
|---|---|---|
| Normalizer, frame already tagged | 30 | 32 |
| Normalizer, tag in place | 18 | 30 |
| Normalizer, owned copy | 7193 | 7778 |
| Renderer, sample buffer | 25 | 41 |
| Frame chain, one pass-through stage, two passes through RGB | 11647 (GPU 10087) | 11908 |
| HDR10 SEI scan, 250 KB key frame | 12 | 13 |

**The owned copy is the cost that matters.** A frame lasts 41708 us at 23.976 fps and 16683 us at 59.94. Before the fix below, an HDR10 HEVC clip on the software path took the copy on every frame (489 of 489).

**Why it copied.** VideoToolbox tagged its output BT.709 (`ColorInfoGuessedBy`) for a PQ BT.2020 HEVC clip whose VUI said otherwise, and carried no HDR10 static metadata. Both mismatched what the normalizer attaches, and the output buffers are not modifiable.

**The fix.** The format description VideoToolbox decodes with now carries the stream's colour (as AV1 and VP9 already did) and its HDR10 values when they are known at open. VideoToolbox then attaches both to its own output: 486 of 486 frames matched as decoded, none copied.

**The frame chain's RGB texture.** The two passes write a 66 MB half-float RGB texture per 4K frame and read it back. A chain of pass-through stages now runs as one kernel without it. A separate run on the same device and day, so the two-pass row differs a little from the table above:

| Chain, 4K P010 | Wall median (us) | GPU median (us) |
|---|---|---|
| Two passes through RGB | 11426 | 9871 |
| One kernel | 5341 | 3987 |
| One kernel, wide texels, folded arithmetic | 3973 | 2675 |

Luma is identical between all three, and chroma is within one code value.

**What set the one kernel's time on the A12.** Variants of it, same frame and day (GPU median, us):

| Variant | GPU |
|---|---|
| Copy only, one sample per access | 3456 |
| Copy only, four luma samples per access | 1936 |
| Four per access, chroma sampler but no arithmetic | 1956 |
| Four per access, full arithmetic | 3970 |
| The same, coefficients folded per thread | 2583 |
| The same, chroma read by hand (9 texels) instead of sampled | 4587 |

So the sampler is free, wide accesses halve the memory cost, and the arithmetic set the rest. Half precision arithmetic took 2606 but moved luma by up to 2 codes, so it is not used.

**The time outside the GPU** (about 1.3 ms) is mostly the CPU slowing down while it waits for the command buffer. Spinning on the status instead of `waitUntilCompleted` cut the wall time by 0.8 ms, but holds a core busy for the whole GPU time, so the chain still waits.

### Tone map at 4K60 on the A12 (AE#957)

Measured on an Apple TV 4K (A12, tvOS 27.2) on 2026-11-14. The answer first: **the BT.2390 tone map fits 4K at 60 fps on the A12, inside the one round-trip kernel.** No frame-rate gate is needed for a chain of the tone map alone. As its own pass between the two passes through RGB it does not fit.

Current rule: [architecture-software.md › HDR10 tone map](architecture-software.md#hdr10-tone-map).

**Benchmark.** `AetherEngine.runPerFrameBenchmarks`, 4K P010, 300 runs per case, a 1000 nit master to a 600 nit target:

| Chain, 4K P010 | Wall median (us) | GPU median (us) |
|---|---|---|
| Pass-through, one kernel | 3950 | 2674 |
| Tone map, one kernel | 5297 | 3976 |
| Tone map, two passes | 16869 | 15209 |

- A 60 fps frame lasts 16683 us, so the one-kernel tone map takes about a third of it.
- The first version wrote the spline out term by term: 8531 wall, 7150 GPU. As one cubic per component (coefficients worked out once on the CPU) it is the 5297 / 3976 above, with the same output to within a quarter of a 10-bit code. The arithmetic sets the time on the A12, as for the round trip.
- The two-pass tone map costs what the extra trip through the RGB texture costs, not the curve.

**Playback.** The Jellyfin test clip "4K HEVC HDR10 40M" (3840x2160, HEVC Main 10, PQ BT.2020, 60 fps, 30 s), on the software path through the HDR10 probe. The clip carries no HDR10 metadata, so the probe's values stood in (`maxcll=1000,maxfall=400,peak=1000`), mapped to 600 nit. Each run played 28.9 s.

| Run | Dropped frames | Chain GPU per frame, mean of 48-frame windows | Worst frame |
|---|---|---|---|
| Software path, no chain | 1 | - | - |
| Chain, pass-through | 1 | 4.16 ms | 8.71 ms |
| Tone map, six runs in a row (173 s) | 0 in every run | 4.95 to 5.04 ms | 13.68 ms |

- The first ten windows of each run are logged (480 frames). The six tone-map runs show no drift, so the A12 did not slow down as it warmed.
- The output frames and the format description carried the stage's metadata: mastering peak 600, MaxCLL / MaxFALL 600 / 400.
- In playback the chain's GPU time is about 1.5 ms above the benchmark's, with the decoder and the display on the same GPU.

### Upscale stage on the A12 (AE#957)

Measured on an Apple TV 4K (A12, tvOS 27.2.1) on 2026-11-15 with `AetherEngine.runPerFrameBenchmarks`, 300 runs per case, each to a 3840x2160 display. The answer first: **on the A12 only MetalFX alone and the line-art upscale rung fit a 23.976 fps frame, and nothing fits 59.94.** VT super resolution does not run there at all.

| Case | Plan | Wall median (us) | GPU median (us) |
|---|---|---|---|
| `upscale: 720p to 2160p, MetalFX only` | 1280x720 -> MetalFX 3840x2160 | 19593 | 17154 |
| `upscale: 1080p to 2160p, line art` | 1920x1080 -> line art 3840x2160 | 18920 | 16697 |
| `upscale: 1080p to 2160p, line art with restore` | the same, with restore and clamp | 25239 | 22799 |
| `upscale: 480p` and `720p to 2160p, automatic` | ML first | skipped | skipped |

- The stage's budget is 90% of the frame interval: 37.5 ms at 23.976, 15.0 ms at 59.94. All three cases that ran fit 23.976; none fits 59.94.
- VT super resolution reports support on the A12 (it offers 1.5x and 2x at 720p), then fails every pass with `VCPFrameSuperResolutionProcessor failed`, also after 10 s of retries. GitHub's macOS runner VMs behave the same way (`FrameUpscalerTests` gates its ML tests on a real pass).
- Before the fix, playback of a 720p SDR clip with `upscalesLowResolutionVideo` failed three frames, switched the stage off and reloaded on the native path: no upscaling at all. The stage then dropped the ML pass and carried on with MetalFX alone, the scaler the automatic stage ran at the time; since 2026-12-12 it carries on with Lanczos-3 alone ([architecture-software.md › Low-resolution upscaling](architecture-software.md#low-resolution-upscaling)). The same 20 s clip at 23.976 fps then played upscaled to the end, 0 dropped frames, at 28.9 to 30.3 ms per frame (26.2 to 27.6 ms GPU) over 48-frame windows.
- Playback costs half again what the bench measures (29.5 against 19.6 ms): the GPU lowers its clock under a regular load that leaves it idle part of each frame, as `FrameUpscaler.budgetFraction` describes.
- The frame chain cases in the same run matched the earlier A12 numbers within 3%.

### Line-art rungs on an M1 (AE#1317)

Measured on a MacBook Air (M1, 8-core GPU, 8 GB, macOS 27.2.1) on 2026-12-21 with `aetherctl bench --iterations 60`, release build, each to a 3840x2160 display. **The medium rungs fit film rates there, mode A large does not reliably: 36.1 ms against a 37.5 ms budget at 23.976.**

| Case | Rung | Wall median (us) | GPU median (us) |
|---|---|---|---|
| `upscale: 1080p to 2160p, line art` | upscale only, small | 5599 | 5034 |
| `upscale: 1080p to 2160p, line art with restore` | restore, small (the default) | 10792 | 10083 |
| `upscale: 1080p to 2160p, line art M` | upscale only, medium | 11437 | 10731 |
| `upscale: 1080p to 2160p, line art M with restore` | restore, medium | 22746 | 21876 |
| `upscale: 1080p to 2160p, line art L` | upscale only, large | 19135 | 18473 |
| `upscale: 1080p to 2160p, line art L with restore` | restore, large | 36900 | 36105 |
| `upscale: 720p to 2160p, line art L with restore` | restore, large, then bilinear | 18846 | 18117 |

- The times follow the networks' multiply-adds per pixel (`LineArtNetwork.multiplyAdds`): the small upscale is 972, mode A large 8352, and the GPU time grows by 7.2x for 8.6x the work.
- The base M1 is 1.5 to 1.7 times as fast as an A15 Apple TV on the small rungs (5.0 against 8.6 ms, 10.1 against 15.6 ms).
- The Lanczos case in the same run took 0.74 ms GPU, so line art costs 7 to 50 times as much.
- These readings are from before AE#1363. The same Mac with the faster kernels is under [Line-art kernels on a base M1](#line-art-kernels-on-a-base-m1).

### Line-art kernels fused

AE#1363. Measured on an M1 Max (macOS 27.3) on 2026-12-21: GPU time per frame (`gpuEndTime - gpuStartTime`), median of 200 runs, three runs of each build alternated, the median of the three quoted. Before is `b8fd5115`. **The L rungs are 12 to 15% faster at 1080p and 15 to 22% at 720p, the S rungs 4 to 8%, the M rungs 2 to 3%, with the same output bit for bit.**

What changed: an upscale network's residual passes run inside the output kernel instead of writing one (S, M) or three (L) source-size textures; the L networks' pairs of passes with the same inputs run as one kernel; and where the stage writes a 2x texture (720p to 2160p), the highlight clamp runs in the depth-to-space kernel instead of a pass over the 2x picture.

| Rung | 1080p to 2160p, before | after | change | 720p to 2160p, before | after | change |
|---|---|---|---|---|---|---|
| restore, small (the default) | 2.033 ms | 1.943 ms | -4.4% | 1.483 ms | 0.993 ms | -33% (before was noisy: 1.24 to 1.49 ms) |
| restore, medium | 4.325 | 4.225 | -2.3% | 2.234 | 2.072 | -7.3% |
| restore, large | 7.599 | 6.644 | -12.6% | 3.782 | 3.089 | -18.3% |
| denoise, small | 1.239 | 1.137 | -8.2% | 0.803 | 0.626 | -22.0% |
| denoise, large | 4.072 | 3.578 | -12.1% | 2.143 | 1.681 | -21.6% |
| upscale only, small | 0.994 | 0.929 | -6.5% | 0.570 | 0.543 | -4.7% |
| upscale only, medium | 2.108 | 2.037 | -3.4% | 1.080 | 1.084 | 0% |
| upscale only, large | 3.858 | 3.285 | -14.9% | 1.872 | 1.597 | -14.7% |

- Soft restore matches restore within a point; denoise medium is -3.0% and -11.3%.
- Byte check: 4,032 cases (every mode and size, 7 source sizes, 8 and 10-bit, both ranges, 4 synthetic pictures, direct 2x, 2x through a texture and 1.5x) give the same output as before.
- `LineArtFusedKernelTests` keeps this in the suite: every network's kernels against one kernel per pass, built at test time from the same pass functions, at 61x37 and 128x72, both output kernels, with and without the clamp. Each pass function must have one caller in the library it is compiled in: with a second caller the compiler kept it out of line on the M1 Max, and that alone moved bits in 7 of the 12 networks.
- Folding an M network's last 3x3 pass into the 1x1 pass after it was tried and not kept: it moved up to 1 code in 0.1 to 1.3% of samples.
- Mode A large at 1080p holds 4 source-size feature textures instead of 5; mode A medium 7 instead of 8.
- Not measured on an Apple TV. The changes remove whole-texture writes and reads, which should weigh more on an A15's narrower memory.

### Line-art statistics in one channel

AE#1363. Measured on an M1 Max (macOS 27.3) on 2026-12-21, on top of the fused kernels: GPU time per frame, median of 200 runs, six runs of each build alternated, the median of the six quoted. **The two highlight-clamp statistics textures (`statsRows`, `stats`) are `r16Float` instead of `rgba16Float`: 4.1 instead of 16.6 MB each at 1080p, the same output bit for bit, 1 to 5% less GPU time in the modes that clamp.** The kernels write one value per sample and read only `.r`, so three of the four channels were never read.

| Rung | 1080p to 2160p, before | after | change | 720p to 2160p, before | after | change |
|---|---|---|---|---|---|---|
| restore, small (the default) | 1.942 ms | 1.871 ms | -3.7% | 0.994 ms | 0.959 ms | -3.6% |
| restore, medium | 4.236 | 4.141 | -2.2% | 2.087 | 2.032 | -2.6% |
| restore, large | 6.670 | 6.578 | -1.4% | 3.087 | 3.053 | -1.1% |
| denoise, small | 1.139 | 1.061 | -6.9% (-2.5% by the fastest run) | 0.632 | 0.597 | -5.5% |
| denoise, medium | 2.236 | 2.136 | -4.4% | 1.182 | 1.129 | -4.4% |
| denoise, large | 3.583 | 3.510 | -2.0% | 1.681 | 1.646 | -2.1% |
| upscale only, any size | | | within 0.3% | | | within 0.1% |

- The saving is the same 0.03 to 0.1 ms in every clamping rung, so it is a larger share of the small ones.
- Soft restore matches restore within 0.3 points.
- Byte check: the same 4,032 cases as above, all identical. Quantizing the statistics to 8 bits (`r8Unorm`) changed all 144 cases of restore small and denoise large and none of upscale only small, so the check can fail.
- Not timed on an Apple TV.

### Line-art blocks of samples per thread

AE#1363. Measured on an M1 Max (macOS 27.3) on 2026-12-22, on top of the two sections above: GPU time per frame, median of 60 frames, three runs of each build alternated, the median of the three quoted. "Before" is the fused kernels with the one-channel statistics; `main` is `ab7e2e47`, without either. **The S and M rungs take 9 to 14% less GPU time at 1080p and 5 to 9% less at 720p, with the same output bit for bit. The L rungs are unchanged.**

What changed: a thread of a 3x3 pass writes a block of neighbouring samples instead of one. A 2x2 block reads 16 samples for 4 outputs instead of 36, and takes the positive and negative half of each once.

| Rung | 1080p to 2160p, before | after | change | against `main` | 720p to 2160p, before | after | change | against `main` |
|---|---|---|---|---|---|---|---|---|
| restore, small (the default) | 1.865 ms | 1.662 ms | -10.9% | -18.1% | 0.951 ms | 0.884 ms | -7.0% | -28.8% |
| restore, medium | 4.129 | 3.645 | -11.7% | -15.7% | 2.015 | 1.825 | -9.4% | -18.7% |
| restore, large | 6.578 | 6.543 | -0.5% | -13.3% | 3.041 | 3.038 | -0.1% | -18.7% |
| denoise, small | 1.048 | 0.936 | -10.7% | -23.5% | 0.582 | 0.544 | -6.5% | -38.5% |
| denoise, medium | 2.126 | 1.838 | -13.5% | -19.5% | 1.111 | 1.014 | -8.7% | -25.1% |
| denoise, large | 3.502 | 3.489 | -0.4% | -13.7% | 1.628 | 1.624 | -0.2% | -26.0% |
| upscale only, small | 0.922 | 0.844 | -8.5% | -13.0% | 0.528 | 0.501 | -5.1% | -14.7% |
| upscale only, medium | 2.033 | 1.759 | -13.5% | -16.4% | 1.063 | 0.975 | -8.3% | -10.5% |
| upscale only, large | 3.284 | 3.269 | -0.5% | -14.9% | 1.574 | 1.569 | -0.3% | -17.6% |

- Soft restore matches restore within 1.6 points.
- **The order of the reads decides the bits.** The compiler groups a sum by the order its inputs appear. Reading in the order the pass adds its taps up keeps the grouping of one sample per thread; the other orders tried moved 13 to 80% of the feature samples.
- Even so, 2x2 is not exact for every pass. Those run as 2x1 or 1x2 (`BLOCKS` in `Scripts/generate-line-art-shader.py`).
- **The writes must not sit under a condition.** Guarding the samples past the edge of an odd-sized picture with an `if` lost a third to a half of the gain on S and M and made the L rungs 2 to 7% slower than before. The edge code is therefore compiled only for odd sizes (`LineArtKernels`, function constant 1).
- The L networks' pairs of 16-channel passes stay at one sample per thread: a 2x1 block was 4% slower and a 2x2 block more than three times as slow (registers). The small restore networks' last pass was 12 to 23% faster in blocks but had no exact form.
- Byte check: the same 4,032 cases as above, 576 of them at an odd size, all identical to `main`.
- Compiling the restore small kernels takes 0.63 instead of 0.53 s, restore medium 0.79 instead of 0.62 s, the median of five.
- Not timed on an Apple TV. Blocks need more registers, so another GPU may gain less, or more where memory is tighter.

### Line-art kernels on a base M1

AE#1363. Measured on a MacBook Air (M1, 8-core GPU, 8 GB, macOS 27.2.1) on 2026-12-25: GPU time per frame, median of 30 frames, three runs of each build alternated, the median of the three quoted. Before is `main` at `76fd68e6d`, after is all three changes above together. **Every rung takes 17 to 27% less GPU time at 1080p and 13 to 42% less at 720p. Mode A large goes from 36.7 to 30.4 ms, which leaves 7 ms of the 37.5 ms budget at 23.976 instead of 1.**

| Rung | 1080p to 2160p, before | after | change | 720p to 2160p, before | after | change |
|---|---|---|---|---|---|---|
| restore, small (the default) | 10.21 ms | 8.03 ms | -21% | 6.66 ms | 4.40 ms | -34% |
| restore, medium | 22.11 | 18.19 | -18% | 11.92 | 9.37 | -21% |
| restore, large | 36.67 | 30.36 | -17% | 18.16 | 13.83 | -24% |
| denoise, small | 6.51 | 4.77 | -27% | 5.01 | 2.93 | -42% |
| denoise, medium | 12.18 | 9.35 | -23% | 7.53 | 5.36 | -29% |
| denoise, large | 19.98 | 16.34 | -18% | 10.92 | 7.63 | -30% |
| upscale only, small | 5.05 | 4.22 | -17% | 3.39 | 2.71 | -20% |
| upscale only, medium | 10.77 | 8.82 | -18% | 5.86 | 5.09 | -13% |
| upscale only, large | 18.57 | 15.16 | -18% | 9.32 | 7.39 | -21% |

- Soft restore matches restore within 1.3 points.
- The gain is larger than on the M1 Max, most of all in the large networks (17 to 18% against 13 to 15% at 1080p). The base M1 has less memory bandwidth, which fits, but it was not tested as the cause.
- Byte check: the same 4,032 cases are identical to `main` here too.
- These are back-to-back frames at full clock. Playback reads higher, because the GPU lowers its clock under a load that leaves it idle part of each frame.

### Hardware decode under the upscaler (Sodalite#276)

Measured on an Apple TV 4K (A15, tvOS 27.2.1) on 2026-12-12 with Sodalite's Release build: a 1080p25 H.264 High film (12 Mbit/s, Matroska over the LAN) upscaled to 3840x2160 with Lanczos, 3.5 minutes per run, the engine's `cpuprobe` every 30 s. **Through VideoToolbox the app used 16 to 17% of one core, on libavcodec 69 to 73%.**

| | libavcodec (5 threads) | VideoToolbox hwaccel |
|---|---|---|
| Whole app, share of one core | 69 to 73% | 16 to 17% |
| H.264 decoder threads | 60 to 65% | none |
| Upscale stage on the decoder's thread, per frame | 3.0 ms | 0.5 ms |
| Upscale stage GPU time, per frame | 7.8 ms | 5.1 ms |

- Both runs played without a dropped frame or a disabled stage. The budget at 25 fps is 36 ms, so on the A15 the CPU decode costs heat and power, not frames.
- The upscaler's budget does not count the decode itself: `PipelinedFrameStage` starts its clock when the decoder hands the frame over. The decode still shares the decoder's thread with the stage, so it is the margin left for both together that grows.
- Not measured: an A10X or A12, 50 or 60 fps, 2160p H.264. Those are where the CPU decode would run out first.

### Pool copy under the upscaler

Measured on a Mac (M1 Max, macOS 27.2.1) on 2026-12-13 with a local harness: H.264 High clips decoded with the VideoToolbox hwaccel and upscaled to 3840x2160 through `PipelinedFrameStage`, as fast as the decoder runs. The clips are the 13 public xiph.org 4K scenes, scaled to 1080p (10 Mbit/s) and 720p (5 Mbit/s), 312 frames at 24 fps. **Skipping the copy saved 1.1 ms per 720p frame and 1.6 to 1.7 ms per 1080p frame on the decoder's thread, and every delivered frame was byte-identical.**

Current rule: [architecture-software.md › Hardware decode for H.264 and HEVC](architecture-software.md#hardware-decode-for-h264-and-hevc).

| | The copy alone | Decoder thread per frame, copy | No copy |
|---|---|---|---|
| 720p, Lanczos | 1.15 ms | 5.22 ms | 4.14 ms (-21%) |
| 720p, EWA Lanczos | 1.15 ms | 5.19 ms | 4.11 ms (-21%) |
| 1080p, Lanczos | 1.82 ms | 6.92 ms | 5.34 ms (-23%) |
| 1080p, EWA Lanczos | 1.82 ms | 6.98 ms | 5.28 ms (-24%) |

- Per frame is the median of seven runs: the decode, the copy and the stage's encode, all on one thread. The copy alone is the median of 1000 `VTPixelTransferSession` calls on one NV12 buffer.
- The copy is synchronous on that thread, so its whole time comes off it. AE#1112 measured the same copy at about 1.9 ms per 1080i output field on an M1, which suggests a fixed cost per call rather than one that scales with the GPU.
- Every frame hashed the same with and without the copy (312 of 312 upscaled, Lanczos and EWA, both sizes). With the stage forced to pass every frame through, all 312 went out copied, none from FFmpeg's pool.
- Heavier clips (testsrc2 with noise, 47 and 111 Mbit/s) saved the same 1.1 to 2.3 ms in absolute terms, a smaller share of a slower decode.
- A 1080i H.264 clip (200 fields through bwdif, upscaled) gave a different digest when the deinterlace graph's frames were handed over without a reference to them, because FFmpeg's pool reuses a field's buffer for the next one. Deinterlaced frames now go over with a held reference (below).
- On an Apple TV 4K (A15, tvOS 27.2.1) on 2026-12-13, a 1080p H.264 episode played 22 minutes upscaled to 2160p (Lanczos) with seeks, no frozen picture and no lost frames. The copy's own time on the device was not measured, since no log line times it for progressive frames.

**Deinterlaced frames, with a held reference.** Measured on a Mac (M1 Max, macOS 27.2.1) on 2026-12-13 with the same harness, the GPU graph (`bwdif_videotoolbox` at field rate) and Lanczos to 3840x2160, back to back (not paced). **Holding the graph's frame instead of copying it took the decoder's thread from 9.6 to 2.1 ms per 1080i input frame and from 6.3 to 0.9 ms per 480i input frame, and every delivered frame was byte-identical.**

| Source (MPEG-2, 29.97i) | pull | transfer | decode | Decoder thread held, copy | Held reference |
|---|---|---|---|---|---|
| 1080i broadcast, 18 s | 2.66 to 1.57 | 4.91 to 0.01 | 1.84 to 0.47 | 9.58 ms | 2.05 ms |
| 480i DVD, 20 s | 2.15 to 0.80 | 3.47 to 0.00 | 0.92 to 0.13 | 6.55 ms | 0.93 ms |
| 480i broadcast (704x480), 20 s | 2.18 to 0.80 | 3.60 to 0.00 | 0.57 to 0.09 | 6.32 ms | 0.89 ms |

- Columns are the `[Deinterlace] timing` line, ms per input frame, median of three runs (two windows each, the first window of a run left out), copy and held runs interleaved.
- The copy cost about the same per call at 480i as at 1080i (1.7 to 1.8 ms against 2.3 to 2.5 ms per field), so most of it is a fixed cost per call.
- `pull` and `decode` fell too. Not explained by a measurement; the likely reading is that the graph's command buffers and libavcodec's threads no longer wait behind the transfer's GPU work.
- Byte checks, each against the copy run: 1080i H.264 (200 fields), 1080i MPEG-2 synthetic (600), 1080i broadcast (1066, Lanczos and EWA Lanczos), 480i DVD (1210), 480i broadcast (1182), and hard-telecined 480i through the GPU inverse telecine (320 frames out of 400). Every one matched. With the stage forced to pass every frame through (1080i broadcast, 1066 fields), the copies on the way out matched too. Without the held reference, every Lanczos case differed while still upscaling every frame.
- Peak memory footprint rose about 8 to 12 MB at 1080i (three or four more buffers in FFmpeg's pool while two frames are in flight).
- No Apple TV figure yet.

### Pool copy without the upscaler

**Moving the copy off the decoder's thread takes 5.3 ms off each 1080i input frame at playback pace on an M1 Max.** Measured on 2026-12-23 (macOS 27.3) with a local harness, `main` at `2b228391` with the change against the same commit without it, interleaved, three runs per case. The values are the median time one input frame holds the decoder's thread, as the median of three runs with the range:

| Clip | Pace | Copy on the decoder's thread | Copy on its own queue |
|---|---|---|---|
| MPEG-2 1080i, 29.97 | playback | 12.45 ms (12.29 to 12.52) | 7.13 ms (6.83 to 7.56) |
| MPEG-2 1080i, 29.97 | as fast as it runs | 9.37 ms (9.20 to 9.41) | 3.67 ms (3.65 to 3.68) |
| MPEG-2 480i, 29.97 | playback | 9.33 ms (8.69 to 9.94) | 5.65 ms (5.38 to 5.76) |
| MPEG-2 480i, 29.97 | as fast as it runs | 4.30 ms (4.29 to 4.32) | 2.04 ms (2.03 to 2.05) |
| H.264 1080p, 24 | playback | 10.24 ms (10.18 to 10.31) | 7.53 ms (6.86 to 7.69) |
| H.264 1080p, 24 | as fast as it runs | 7.95 ms (7.77 to 7.99) | 5.17 ms (4.55 to 5.17) |

- The copy itself is not faster: 2.3 ms per 1080i field at playback pace, two fields per input frame. It is the wait that moved.
- That wait is for the hardware scaler, not the GPU: 492 of 496 samples of the copying thread sat in `IOSurfaceAcceleratorTransformSurface`.
- Memory rose by up to 12 MB at 1080i (87 against 75 MB for the harness). At 4K in playback pace the peak rose by 2 MB for H.264 and HDR10 HEVC at 24 fps (143 against 141 MB, 262 against 260 MB) and by 25 MB for HDR10 HEVC at 59.94 fps (297 against 272 MB). As fast as it runs, it rose by 6 to 28 MB.
- At 4K and playback pace the decoder's thread was held 12.7 instead of 17.1 ms for H.264 at 24 fps, 5.6 instead of 10.6 ms for HDR10 HEVC at 24 fps, and 5.0 instead of 9.6 ms at 59.94 fps.
- The output was byte-identical, attachments included: 9,467 frames in 15 runs, with seeks, flushes and end of stream.
- An Apple TV has not been measured with the change. There the copy took 7.2 to 7.4 ms per 1080i input frame on an A15 (AE#1112).

### Two frames in flight on the A12 (AE#957)

Measured on an Apple TV 4K (A12, tvOS 27.2.1) on 2026-11-15, in playback through the HDR10 probe host. The answer first: **with two frames in flight, the upscaler holds the decoder's thread a third as long, and the GPU time per frame does not change.**

Current rule: [architecture-software.md › Two frames in flight on the GPU](architecture-software.md#two-frames-in-flight-on-the-gpu).

**Why two.** An experiment on the same device timed MetalFX 720p to 2160p back to back: 17.7 ms per frame one at a time, 9.9 ms with two command buffers in flight. A third gave nothing more.

**Playback.** The 20 s 720p SDR clip at 23.976 fps with `upscalesLowResolutionVideo`, MetalFX alone (the device refuses VT super resolution), means of 48-frame windows:

| Build | Decoder's thread per frame | GPU per frame | Dropped frames |
|---|---|---|---|
| One frame at a time | 28.9 to 30.3 ms | 26.2 to 27.6 ms | 0 |
| Two in flight | 9.0 to 10.8 ms | 23.8 to 28.1 ms | 0 |

- Encoding takes about 1 ms. The rest of the 9 to 10 ms is waiting for a free slot, when the decoder runs ahead.
- The GPU time is the same, so the frames do not get cheaper. The decoder's thread is free sooner, and the budget, which counts that time, is a quarter used instead of three quarters.
- A seek to 3 s while playing and a seek to 12 s while paused both landed on their target, the paused one with its frame on screen. The clip played to the end with 0 dropped frames and no `settle` timeout.
- The picture processing tone map (1000 to 600 nit) on the 4K 23.976 fps pattern held the decoder's thread 1.3 to 1.5 ms per frame, 0 dropped frames. 4K60 is not measured through the pipeline: the 4K60 test clip declares no HDR10 metadata, so the route is not taken.

### 10-bit AV1 conversion on the A15

Measured on an Apple TV 4K (A15, tvOS 27.2.1) on 2026-11-18, in playback in a host app's Debug build (the package compiled unoptimised, as in every run in this section): a 1080p 23.976 fps 10-bit AV1 episode with film grain, Opus stereo, MKV, 2.8 Mbit/s over the home network. The answer first: **waiting for the GPU on every frame held the decode below real time, and the clock paused to rebuffer every few seconds.**

Current rule: [architecture-software.md › 10-bit AV1 conversion](architecture-software.md#10-bit-av1-conversion).

| Route | Frames to the renderer per second | Audio lead | CPU (one core = 100%) |
|---|---|---|---|
| GPU conversion, waiting for each frame (7.54) | 22 to 23 | fell 1 s per second, clock paused every 4.5 s | dav1d 9%, other threads 63% |
| GPU conversion, waiting for each frame (7.70) | 22 to 23 | same, clock paused every 8 s | dav1d 10%, other threads 62% |
| CPU (`convertsAV1FramesOnGPU` off) | 23 to 26, mean 24 | steady at 4.0 s, no pause | dav1d 55%, other threads 11% |

- Per-second counts from `[SWDiag]` (`enq=`), CPU from the 30 s `cpuprobe`. The network was not the cause: the reader stopped at its 16 MB window and every pause resumed within 0.3 s.
- With the GPU route the dav1d workers were mostly idle. The decoder's thread was the limit: it encoded each frame, then waited for the GPU before it took the next.
- The audio lead could only grow as far as the file was read, and the file was read only as fast as video was decoded, so the lead drained at the shortfall.

**With the conversion overlapped** (two frames on the GPU), the same episode in the host's Debug build: the GPU took 1.7 ms per frame, but encoding a frame held the decoder's thread 40 to 44 ms, at 100% of a core. The clock paused about once a minute, then every few seconds once the encode crept past the 41.7 ms frame interval. The film grain tables were that cost, not the GPU.

**The film grain tables**, timed on an M1 on 2026-11-19 (lag 3, 1080p):

| Code | Unoptimised (debug build) | Optimised |
|---|---|---|
| Luma and both chroma templates, `Array` and `for ... in` | 37.9 ms per frame | 0.61 ms |
| The same, `while` over raw pointers | 1.3 ms | 0.22 ms |
| Whole table build, before | 40.8 ms | |
| Whole table build, template loops written out | 3.05 ms | |
| Whole table build, every loop written out | 1.45 ms | |

- An unoptimised build makes every `Array` subscript and every `for ... in` step a call, which dav1d's C never pays, so the CPU route kept up in the same debug build.
- On the A15 the whole encode (the tables, mapping the picture and encoding the passes) took 40 to 44 ms with the old loops, against 40.8 ms for the tables alone on the M1: the tables were nearly all of it.
- The output is unchanged: `AV1FilmGrainTablesMatchTheReferenceArithmeticTests` holds the new loops to the plain version, and the GPU digest tests hold both to dav1d.

**With both changes**, the same episode on the same Apple TV, in the host's Debug build (four minutes, then two after the last loop change):

| Route | Frames to the renderer per second | Encode per frame | GPU per frame | Clock paused | CPU (one core = 100%) |
|---|---|---|---|---|---|
| GPU conversion, overlapped, template loops written out | 24 in 213 of 249 one-second samples, 22 to 26 in all but 3 (the first second, and two resumes from a pause, each only partly playing) | 8.4 to 11.7 ms | 1.7 ms | only for the first fill at the start | 50% to 78% in all |
| GPU conversion, overlapped, every loop written out (2026-11-19, two minutes) | 24 in 75 of 112, 22 to 26 in all but the first second | 6.2 to 8.9 ms | 1.7 ms | only for the first fill at the start | 68% to 74% in all |

- The encode is the decoder's thread per frame: the grain tables, mapping the picture for the GPU and encoding the two passes. It uses a quarter of the 41.7 ms frame interval or less.
- Writing out the narrowing and scaling loops too (1.45 ms against 3.05 ms for the whole table build on the M1) took about 2 ms off the A15's encode per frame.
- The audio lead stayed at 4.0 s throughout both runs, in the first through two pauses by the viewer.
- Every session pauses once as it starts, while the audio lead fills for the first time (`audio lead exhausted (-2.48s)` 50 ms after the open). The earlier runs did too.

### Upscale edge band in a Debug build (AE#1097)

Measured on 2026-11-19. The answer first: **in a host's Debug build, the CPU step that rewrites the upscaled frame's outer band (`edge` in the timing line) cost 20 to 22 ms per 720p frame on an A15, and that alone put a 720p60 upscale over its 15 ms budget.** The same arithmetic in raw-pointer `while` loops costs about 5 ms there and writes the same bytes.

The band is the outer 8 output samples on every side (4 in chroma), rewritten as a bilinear scale of the source since AE#846. It is about 72,000 samples per 1080p frame, which takes a fraction of a millisecond optimised. Unoptimised, every `Array` subscript, tuple copy and `for ... in` step is a call.

| Build | Code | 720p to 1080p `edge` per frame |
|---|---|---|
| M1, `aetherctl bench`, debug | tuple arrays, range loops (7.70.0) | 21.5 ms |
| M1, `aetherctl bench`, debug | raw pointers, `while` | 5.7 ms |
| M1, `aetherctl bench`, release | raw pointers, `while` | 0.52 ms |
| Apple TV 4K (A15, tvOS 27.2), host Debug build | tuple arrays, range loops (7.70.0, reporter's log) | 20.3 to 22.4 ms |
| Apple TV 4K (A15, tvOS 27.2.1), Sodalite Debug build | raw pointers, `while` | 4.7 to 6.1 ms |

- The reporter's stage (1280x720 59.94 fps MPEG-2) went over budget in the first 48-frame window, dropped MetalFX, and the VideoToolbox-only step then read 43 to 49 ms and switched off. That step's `total` is a frame's whole latency, and with a 20 ms `edge` at a 16.7 ms frame interval each frame waited behind the one before. The MetalFX step's `total` is the time the decoder's thread is held, so the two steps are not directly comparable.
- On the A15 run (720p 25 fps, a Debug build with the fix), the full chain read 11.2 to 13.1 ms per window: `copy` 0.5 to 0.8, `ml` 6.2 to 7.2, `edge` 4.7 to 6.1, MetalFX 17 to 19 ms on the GPU. From these steps, the VideoToolbox-only step at 59.94 fps comes to about 13 ms against 15.01 ms, and MetalFX at 17 to 19 ms of GPU per frame still does not fit, as before.
- The micro benchmark of the loop alone (M1, same sizes) read 18.8 ms unoptimised and 0.18 ms optimised before, 1.9 ms and 0.14 ms after, with identical output. `edgeBandIsABilinearScaleOfTheSource` holds the band to a plain bilinear reference in both planes.
- Not measured: a 59.94 fps source on the device with the fix. The test server has no such title, and its "720p" NDR channel turned out to be 1080p.

### Lanczos for 1080p

Measured on 2026-11-23. The answer first: **an Apple TV 4K scales 1080p to a 4K display bilinearly, and Lanczos-3 scores 8.5 VMAF NEG above that over 13 test scenes, ahead of MetalFX spatial scaling.** That decided `upscalesFullHDVideo` and its scaler.

Current rule: [api.md › upscalesFullHDVideo](api.md#upscalesfullhdvideo).

**What the box does.** Wohnzimmer (A15, tvOS 27.2.1) showed a gray 1080p frame through `AVSampleBufferDisplayLayer` and the same frame as an x264 file through `AVPlayerLayer`. A 4K screenshot (`devicectl device capture screenshot`) was compared with each scaler's own output, after a lookup table from an unscaled 4K calibration shot (measurement floor about 44 dB). The screenshot matched a bilinear 2x at 43 to 51 dB PSNR and Lanczos at only 38 to 42 dB, on both paths.

**Quality.** 13 clips from xiph.org (8 Netflix Chimera and El Fuente scenes, 5 SVT scenes), one 4K frame each, brought to 1080p and back to 4K. Luma, VMAF 4K NEG model (`vmaf_4k_v0.6.1neg`, which does not reward plain sharpening) and PSNR-Y, means:

| Downscale to 1080p | Bilinear (the box) | Bicubic | MetalFX spatial | Lanczos-3 |
|---|---|---|---|---|
| Lanczos, VMAF NEG | 85.5 | 92.7 | 92.1 | 94.0 |
| Bicubic, VMAF NEG | 83.8 | 90.9 | 92.1 | 92.8 |
| Lanczos, PSNR-Y | 37.4 dB | 38.4 dB | 36.9 dB | 38.8 dB |

- Lanczos was ahead of bilinear in every scene, by 4.0 (Dancers) to 12.9 VMAF (Aerial).
- The clips are clean camera originals. Compressed Blu-ray or streaming sources have not been measured.

**Cost on the A15.** A Metal kernel for 2x Lanczos-3 luma plus bilinear chroma, 1080p to 2160p, in a measurement app: 6.9 ms back to back, 5.9 ms paced at 24 fps and at 60 fps. MetalFX spatial took 8.6 ms back to back and 18 ms paced at 24 fps, without the Y'CbCr to RGB conversion it also needs. The engine's stage (two passes per plane, Lanczos chroma too) read 2.9 ms of GPU per frame on an M1 (`LanczosUpscalerTests`).

**The stage on the A15**, Sodalite Release build on Wohnzimmer (tvOS 27.2.1), `[Upscale] timing` lines over 48-frame windows:

| Title | Rate | GPU per frame | Thread held | Lost frames |
|---|---|---|---|---|
| 1920x1080 H.264, AC-3 | 25 fps | 7.7 to 8.2 ms | 3.0 to 3.2 ms | 0 |
| 1920x1080 H.264, TrueHD Atmos rendered to a 5.1.2 PCM bed, Atmos activator on | 23.976 fps | 7.5 to 7.8 ms | 2.8 to 3.1 ms | 0 |

Line art on the same box and source size reads 20 to 22 ms of GPU at 24 fps. The GPU times are paced readings, so the governor's lower clock is in them.

**One kernel per plane.** Measured on 2026-12-06, M1 Max, macOS 27.2.1. The stage first ran two kernels per plane (a row pass into a float32 texture, then a column pass), with `float4` arithmetic on every plane. Fusing the two passes per plane, with one lane for luma and two for CbCr, gives the same output bit for bit and takes 43% off the GPU time. A standalone harness ran the shipped and the new kernels on the same IOSurface frames (one frame from each of three xiph.org scenes, 300 timed runs each), and compared every output sample:

| 1920x1080 to 3840x2160 | Two passes, `float4` | Fused | Change |
|---|---|---|---|
| GPU per frame, 10-bit, back to back | 0.43 ms | 0.24 ms | -43% |
| GPU per frame, 8-bit, back to back | 0.40 ms | 0.24 ms | -39% |
| GPU per frame, 10-bit, paced at 24 fps | 0.88 ms | 0.55 ms | -38% |

| Step on the way | GPU, 10-bit | Exact |
|---|---|---|
| One lane for luma, two for CbCr, still two passes | 0.37 ms | yes |
| Plus two outputs per thread | 0.32 ms | yes |
| Fused, 32 x 64 tile (AE#1225, 7.79.1) | 0.24 ms | yes |
| Luma and chroma dispatched concurrently | no gain | yes |

- On an M1 (2026-12-07, `aetherctl bench`), the GPU median went from 1.90 to 1.05 ms per frame and the wall time from 2.38 to 1.43 ms.
- Exact at 1916x1036, 1920x800, 1440x1080, 1919x1079 and 1281x721 sources, and a 2560x1440 target, 8 and 10-bit. Not one sample differs. `LanczosFusedKernelTests` keeps that check in the suite (since AE#1264 for the two-samples-per-thread kernels, below, which replaced the per-device tile height).
- The saving is mostly memory traffic. The temp textures were 25 MB per frame written and read back at 3840 wide. An Apple TV has far less bandwidth than an M1 Max, so its gain may differ either way. The A15 reading for this step and the next one together is below, under "Two samples per thread".

**Two samples per thread.** Measured on 2026-12-12, M1 Max, macOS 27.2.1. Each thread of the fused kernels now computes two neighbouring output samples and writes them as one texel of a two-sample view of the output plane (`rg16Unorm` for luma, `rgba16Unorm` for CbCr, 8-bit alike). The output is the same bit for bit, and the GPU time falls by 25 to 31% on every geometry.

| Source to target | Before, 10-bit | After, 10-bit | Before, 8-bit | After, 8-bit |
|---|---|---|---|---|
| 1920x1080 to 3840x2160 | 0.241 ms | 0.171 ms | 0.240 ms | 0.176 ms |
| 1920x800 to 3840x1600 | 0.178 ms | 0.128 ms | 0.184 ms | 0.136 ms |
| 1440x1080 to 2880x2160 | 0.185 ms | 0.131 ms | 0.188 ms | 0.139 ms |
| 1280x720 to 1920x1080 | 0.080 ms | 0.058 ms | 0.081 ms | 0.061 ms |
| 1920x1080 to 2560x1440 | 0.134 ms | 0.093 ms | 0.139 ms | 0.102 ms |
| 2560x1440 to 3840x2160 | 0.273 ms | 0.190 ms | 0.500 ms (low clock) | 0.359 ms (low clock) |

GPU median per frame, one frame per command buffer, 300 frames, both versions run in turns so a clock change hits both alike. A standalone harness compiled the engine's own shader source with the same options and ran it on IOSurface frames through a texture cache.

- **Why it is faster.** A kernel that only writes the output took 0.102 ms at 1080p to 2160p, 42% of the whole. Luma wrote 16-bit texels at about 205 GB/s, CbCr 32-bit texels at about 330 GB/s. Writing two luma samples per texel cut the write-only floor to 0.065 ms. Two neighbours of an upscale start at the same source sample or the next one, so the row pass reads seven samples for two outputs instead of twelve.
- **What did not help.** Sharing source samples through `simd_shuffle` doubled the time. Four samples per thread was slower than two (registers). Dropping the edge clamps in the tile interior, a reciprocal for the final division and other thread shapes saved 6% at most. Dispatching luma and CbCr concurrently saved 3%.
- **Shape.** 16 x 16 threads for luma and 8 x 32 for CbCr, both tiles 8,960 bytes at 64 rows. A CbCr plane of odd width (a target width of 4n + 2) keeps one sample per thread.
- **Tile heights.** The pair kernels take 64-row tiles. The one-sample CbCr kernel takes 32 rows on every GPU: at 64 rows it was 5 to 13% slower over five odd-width targets, 8 and 10-bit, and needed 17,920 bytes. Every tile now fits the 16 KB of A8 and A10X GPUs (8,960, 8,960 and 9,728 bytes), so they run the same kernels as every other GPU. Before, they took a 32-row tile for both kernels (0.248 ms at 1080p to 2160p on the M1 Max with that tile forced, against 0.172 now). Not timed on an A8 or A10X.
- **Exact** against the previous kernels in the contributor's harness: 16 geometries (cropped and odd sizes included), three chroma sitings, 8 and 10-bit, noise with hard edges at codes 0 and 1023 and a real frame, on the M1 Max. In the suite, `LanczosFusedKernelTests` checks 8 geometries against the two-pass reference and covers both CbCr kernels.
- **The output planes are bound as wider texels at half or a quarter of the width** (the same bytes per row). An A15 and an A19 Apple TV accept it on tvOS 27.3 ([reporter's logs](https://github.com/superuser404notfound/AetherEngine/issues/1264)). iOS and older GPUs are not checked. If a device refused it, the stage would fail its first frames and switch itself off (`[Upscale] disabled`), so frames would go out unscaled.
- **On an Apple TV 4K (A15, tvOS 27.3)** the GPU median fell from 7.75 ms (engine 7.75.0) to 3.70 ms (7.83.1), 52% less, on the same 1080p23.976 H.264 file to 3840x2160 ([reporter's numbers](https://github.com/superuser404notfound/AetherEngine/issues/1264), 2026-12-17). That covers this change and the fused kernel of AE#1225 together. It was two boxes of the same model, one per version.

### EWA Lanczos (`ewaLanczos`)

Measured on 2026-12-06 (quality) and 2026-12-07 (cost, against the fused Lanczos-3 of AE#1225), Apple M1 Max, macOS 27.2.1. The answer first: **On the M1 Max EWA Lanczos costs the same GPU time as the separable Lanczos-3 at 2x and 3x, more at 4/3 and a cropped rip; on an Apple TV 4K (A15) about twice as much (below), and scores 0.2 to 1.3 VMAF NEG lower on every scene.** That made it an option beside `.lanczos`, not its replacement.

Current rule: [api.md › ewaLanczos](api.md#ewalanczos).

**Quality.** The 13 clips and method of [Lanczos for 1080p](#lanczos-for-1080p), one 4K frame each, brought to 1080p three ways and back to 4K. Luma, VMAF 4K NEG and PSNR-Y, means over the 13 scenes. The fused Lanczos-3 gives the same bytes as the two-pass one measured here (`LanczosFusedKernelTests`), so its column still holds.

| Downscale to 1080p | Lanczos-3 | `ewa_lanczos` | `ewa_lanczossharp` | `ewa_lanczos4sharpest` | `ewa_lanczos`, sigmoid |
|---|---|---|---|---|---|
| Lanczos, VMAF NEG | 94.99 | 94.57 | 94.66 | 94.08 | 94.71 |
| Bicubic, VMAF NEG | 94.26 | 93.88 | 93.98 | 93.12 | 94.01 |
| Area, VMAF NEG | 92.61 | 92.35 | 92.41 | 90.81 | 92.46 |
| Lanczos, PSNR-Y | 40.74 dB | 40.36 dB | 40.43 dB | 40.60 dB | 40.40 dB |

- No EWA filter was ahead of Lanczos-3 in any of the 39 scene and downscale pairs, except sigmoid once (by 0.02).
- The sigmoid raised `ewa_lanczos` in 38 of 39 pairs, by 0.12 on average.
- VMAF does not score how evenly a scaler treats edge directions, which is what EWA changes. Nobody has compared the two on a TV.

**Correctness.** The GPU planes match a double-precision reference of the same math within 1 code (at most 0.06% of samples off by one, 1080p frames of the same scenes, every filter, 8 and 10-bit), with the border of a snapped target exact. On luma they match libplacebo's own polar sampler (7.387.0) within 0.58 codes, the same code on 99.7% of samples.

**Cost.** GPU time per frame, 10-bit, one frame per command buffer, median of 300, back to back, two runs that agreed within 0.01 ms. Lanczos-3 is the fused kernel of AE#1225 (32 x 64 tile):

| Source to target | Kernel | Lanczos-3 | `ewa_lanczos` | `ewa_lanczos4sharpest` |
|---|---|---|---|---|
| 1920x1080 to 3840x2160 | repeating | 0.24 ms | 0.24 ms | 0.50 ms |
| 1920x800 to 3840x1600 | repeating | 0.18 ms | 0.18 ms | 0.37 ms |
| 1280x720 to 3840x2160 | repeating | 0.22 ms | 0.22 ms | 1.02 ms |
| 1916x1036 to 3840x2076 | repeating, snapped | 0.23 ms | 0.25 ms | 0.49 ms |
| 1920x1080 to 2560x1440 | repeating | 0.14 ms | 0.20 ms | 0.57 ms |
| 1904x800 to 3840x1612 | any ratio | 0.18 ms | 2.22 ms | 4.13 ms |

- Paced at 24 fps, where the GPU clocks down, Lanczos-3 and `ewa_lanczos` both read 0.50 ms and `ewa_lanczos4sharpest` 1.01 ms.
- `aetherctl bench` (the whole stage) agrees. GPU median 243 us for Lanczos, 239 us for EWA at 1080p, 249 us for 1916x1036 and 2224 us for 1904x800.
- `ewa_lanczossharp` and the sigmoid cost the same as `ewa_lanczos`. Anti-ringing (0.5) takes it to 0.41 ms at 2x.
- 8-bit reads the same within 0.01 ms.
- The repeating kernel is compiled per plan. That takes a few ms when Metal has it cached, and up to 250 ms the first time.
- The any-ratio kernel spends its time in arithmetic. A threadgroup copy of the table, unrolled loops and row spans each left it at 2.75 to 2.9 ms. That is why the snap exists. 1916x1036 took 2.75 ms on that kernel and 0.24 ms snapped.
- Every repeating plan in this table fits 16 KB of threadgroup memory (A8, A10X), on both planes and for every filter (`EWAKernelLimitsTests`).

**Cheaper per frame, same bytes (AE#1272).** Measured on 2026-12-12, M1 Max, macOS 27.2.1, against a43ce427. GPU median per frame, 300 frames, the old and new stage run in turns so a clock change hits both alike, 10-bit (8-bit within 0.005 ms).

| Source to target | Filter | Before | Now |
|---|---|---|---|
| 1920x1080 to 3840x2160 | `ewa_lanczos` | 0.237 ms | 0.210 ms |
| 1920x1080 to 3840x2160 | `ewa_lanczos4sharpest` | 0.488 ms | 0.463 ms |
| 1920x1080 to 3840x2160 | anti-ringing 0.5 | 0.408 ms | 0.387 ms |
| 1920x800 to 3840x1600 | `ewa_lanczos` | 0.181 ms | 0.159 ms |
| 1916x1036 to 3840x2076 | `ewa_lanczos` | 0.243 ms | 0.203 ms |
| 1280x720 to 3840x2160 | `ewa_lanczos` | 0.216 ms | 0.193 ms |
| 1280x720 to 3840x2160 | `ewa_lanczos4sharpest` | 1.064 ms | 1.043 ms |
| 1920x1080 to 2560x1440 | `ewa_lanczos` | 0.200 ms | 0.183 ms |

- **Two samples per texel.** Where a repeat is two outputs wide (2x), each thread keeps the first sample of a row and writes it with the second as one texel of a two-sample view of the plane (`rg16Unorm` for luma, `rgba16Unorm` for CbCr, 8-bit alike). A kernel that only wrote the output took 0.106 ms of the 0.238 at 1080p to 2160p; paired, 0.065 ms. A plane whose picture starts on an odd column (CbCr of a snapped picture at an odd offset) keeps one sample per texel.
- **32 x 8 repeats per threadgroup at 2x**, instead of 16 x 16. With paired writes it saved another 4% at 1080p; without them it did not help.
- **16 x 8 repeats per threadgroup at 3x**, instead of 8 x 8. 6% at 720p to 2160p, 1 to 3% for `ewa_lanczos4sharpest` and anti-ringing. 16 x 16 cost those two 15 to 24% more.
- **One concurrent encoder.** Luma, CbCr and the border write disjoint samples and read only the input, so they need no order. 4 to 5% at 2x and 3x, 8% for a snapped picture, whose border fill then overlaps the planes, and 9% at 4/3.
- **Exact.** Every byte of both planes matches a43ce427 over 7,904 runs: 16 geometries (2x, 3x, 4/3, 2x by 3x, snapped, cropped, odd and tiny sizes, the any-ratio kernel), every filter, anti-ringing and sigmoid, 8 and 10-bit, video and full range, two chroma sitings, noise, hard edges and a real frame, at the device's threadgroup memory and at 16 KB. `EWAUpscalerTests` compares paired and single writes on every test size.
- **Why not more.** The shader is compiled with fast math, so the compiler may factor equal weights out of a sum, and how it groups them depends on the whole function. Restructuring the tap sums (splitting a repeat's phases over several threads, loading the taps once into registers, a pair at 4/3) changed the last bit of some samples, so none of that is here. Splitting a 3x repeat over three threads measured 34 to 52% faster for `ewa_lanczos4sharpest` and anti-ringing at 720p to 2160p, with some samples one code off.

**On an Apple TV, in playback.** An Apple TV 4K (A15, tvOS 27.3) ran `ewa_lanczos` to 3840x2160 on 2026-12-21 without falling back to Lanczos-3 or losing a frame on the live channels ([reporter's numbers](https://github.com/superuser404notfound/AetherEngine/issues/1272)). Sodalite 1.2.0 (18), engine 7.85.0, medians of the `gpu` value in the `[Upscale] timing` lines, 48 frames per window:

| Source | `ewa_lanczos` | Windows | Lanczos-3, engine 7.83.1 |
|---|---|---|---|
| 1080i29.97 MPEG-2 live, deinterlaced to 59.94p | 7.45 ms | 10 | 4.2 ms |
| 720p59.94 MPEG-2 live | 6.9 ms | 10 | not measured |
| 1080p23.976 H.264 file | 5.3 ms | 2 | 3.70 ms |

- A frame at 59.94 fps has 16.7 ms, so the slowest case uses less than half of it.
- `gpu` runs from the start to the end of the command buffer and includes other GPU work in between, such as the deinterlacer on the 1080i channel. Compare it with other runs on the same box, not with the M1 Max table.
- This is EWA against Lanczos-3, not before and after AE#1272.

**Fewer source reads, same bytes.** Measured on 2026-12-22, M1 Max, macOS 27.3, against 14cde3c5, the same way. 8-bit saves the same share.

| Source to target | Filter | Before | Now |
|---|---|---|---|
| 1920x1080 to 3840x2160 | `ewa_lanczos` | 0.208 ms | 0.171 ms |
| 1920x1080 to 3840x2160 | `ewa_lanczos4sharpest` | 0.459 ms | 0.377 ms |
| 1920x1080 to 3840x2160 | anti-ringing 0.5 | 0.384 ms | 0.330 ms |
| 1920x800 to 3840x1600 | `ewa_lanczos` | 0.156 ms | 0.129 ms |
| 1916x1036 to 3840x2076 | `ewa_lanczos` | 0.204 ms | 0.168 ms |
| 1280x720 to 3840x2160 | `ewa_lanczos` | 0.190 ms | 0.168 ms |
| 1280x720 to 3840x2160 | `ewa_lanczos4sharpest` | 1.043 ms | 1.038 ms |
| 1920x1080 to 2560x1440 | `ewa_lanczos` | 0.179 ms | 0.129 ms |
| 1280x720 to 1920x1080 | `ewa_lanczos` | 0.092 ms | 0.069 ms |

- **Several source samples per texel.** The threadgroup's tile is filled from a view of the plane with four luma or two CbCr samples per texel. Texture reads were the cost: a kernel without them ran 21% faster at 1080p to 2160p. A width that does not divide by four uses two luma samples, and an odd one uses one. A crop that starts inside a texel uses one.
- **A tile without a rim.** It held the filter's whole window. Now it holds the samples the taps reach, 38x14 before the rounding to whole texels instead of 40x16 for luma at 2x.
- **16 x 8 repeats per threadgroup at 2x** for `ewa_lanczos4sharpest` and anti-ringing, and **32 x 4 for CbCr at 3x** without them.
- **Paced**, where the GPU clocks down, it saves more: 20 to 22% at 1080p and 13 to 14% at 720p, at 24 and 60 fps.
- **Exact.** Both planes hash the same as 14cde3c5 in 32,256 outputs: 28 geometries, every filter, anti-ringing and sigmoid, 8 and 10-bit, video and full range, cropped regions, at the device's threadgroup memory and at 16 KB. `EWAUpscalerTests` compares wide and single reads.
- **Two ratios keep single reads:** 4x, and 4/3 with `ewa_lanczos4sharpest`. There the other fill changed how the compiler groups some weights, which moved some samples by a code.
- Not timed on an Apple TV.

### EWA Lanczos on an A10X

Read from a user's log on 2027-01-01: Apple TV 4K 1st gen (A10X), tvOS 26.6.1, AetherEngine 8.0.0, 1080p to 4K in `ewa_lanczos`. **The kernel hangs the GPU there, so GPUs older than A11 run the separable Lanczos-3.**

- Three starts of two films, and each one stood still for about 5.5 s at a time. On the third, the stage switched itself off after three frames with `MTLCommandBufferErrorDomain` code 1, "victim of GPU error/recovery".
- Three frames did get through on that start, with a mean of 8.1 ms on the GPU. So it is a hang, not a kernel that is too slow.
- The same box ran line art from 1080p to 4K at 27 to 36 ms per frame on the GPU and the separable Lanczos from 576p to 4K at about 8 ms, without a failure.
- Not known: what in the kernel hangs the GPU, whether A8 does the same, and how long the separable Lanczos takes from 1080p on an A10X. The budget check covers the last one.

### Which scaler below 1080p (AE#1229)

Measured on 2026-12-10, Apple M1 (7 GPU cores), macOS 27.2. **The answer first: at 720p Lanczos-3 and EWA Lanczos beat the super-resolution chain by 9 to 20 VMAF points and cost a tenth. At SD the super-resolution chain wins on compressed frames, by its ML pass alone.** That is why the automatic route splits at 1024x576 ([api.md › upscalesLowResolutionVideo](api.md#upscaleslowresolutionvideo)).

**Method.** The 13 xiph.org scenes of [Lanczos for 1080p](#lanczos-for-1080p), frame 0 each, cropped to 3840x2160 and taken to 8-bit. Each was brought down with swscale's Lanczos to 1280x720 and to 720x480 (the anamorphic 16:9 DVD frame). Compressed variants: x264 CRF 20 (preset slow) for 720p, MPEG-2 intra at `-q:v 4` for SD (about 48 KB a frame, a DVD I-frame). Each input then ran through the engine's own stages to 3840x2160 (`UpscaleBenchmarkStage`, the stage playback builds), and VMAF NEG (`vmaf_v0.6.1neg`, luma) was taken against the 4K frame. Bilinear is what the Apple TV does without the stage.

| Source | Bilinear | MetalFX alone | ML, then MetalFX (automatic) | ML, then Lanczos-3 | Lanczos-3 | `ewa_lanczos` | `ewa_lanczossharp` |
|---|---|---|---|---|---|---|---|
| 720p, clean | 71.04 | 82.28 | 63.66 | 66.07 | **83.62** | 82.47 | 82.77 |
| 720p, CRF 20 | 59.24 | **68.08** | 57.97 | 59.25 | 67.32 | 66.83 | 67.00 |
| 480p, clean | 43.91 | 61.54 | 55.97 | 56.97 | **64.06** | 61.40 | 62.12 |
| 480p, MPEG-2 | 32.42 | 46.06 | **49.23** | 49.26 | 45.96 | 44.76 | 45.18 |

- 720p: Lanczos-3 is ahead of the automatic chain in 13 of 13 scenes clean and 11 of 13 at CRF 20. The ML pass (1.5x) is what costs it: with ML first, the scaler after it hardly matters.
- 480p MPEG-2: the automatic chain is ahead of Lanczos-3 in 12 of 13 scenes. ML then Lanczos-3 scores the same as ML then MetalFX (49.26 against 49.23), so after the ML pass MetalFX buys nothing but cost.
- Clean SD frames favour Lanczos-3. Real SD is compressed, so the route follows the MPEG-2 row.
- VT super resolution on macOS may not be the model tvOS ships. An Apple TV run would settle it.

**On an Apple TV.** The same 52 inputs ran through the automatic stage on an Apple TV 4K (A15, tvOS 27.2.1). Its VMAF matched the Mac's to 0.01 in every row, so tvOS ships the same super-resolution model and the table holds there.

**Cost**, `aetherctl bench` on the M1 and `runPerFrameBenchmarks` on the A15, wall time per frame back to back. M1 medians of two runs (GPU in brackets), then the A15:

| Source to 3840x2160 | Automatic (ML, MetalFX) | MetalFX alone | Lanczos-3 | `ewa_lanczos` |
|---|---|---|---|---|
| 720x480 | 15.2 ms (8.1 ms) | | 1.3 ms (0.9 ms) | 14.3 ms (13.6 ms), any-ratio kernel |
| 1280x720 | 19.9 ms (9.4 ms) | 5.0 ms (4.3 ms) | 1.3 ms (0.9 ms) | 1.6 ms (1.1 ms) |
| 1920x1080 | | | 1.5 ms (1.0 ms) | 1.7 ms (1.2 ms) |
| A15: 720x480 | 29.5 ms | | 5.1 ms | 20.3 ms, any-ratio kernel |
| A15: 1280x720 | 33.9 ms | 16.7 ms | 2.5 ms | 5.3 ms |
| A15: 1920x1080 | | | 2.8 ms | 6.0 ms |

**Cost on an A19.** Savahd ran `runPerFrameBenchmarks` on an Apple TV 4K (4th generation, tvOS 27.3) with a Release build of `b738f9c7a` ([AE#1473](https://github.com/superuser404notfound/AetherEngine/issues/1473), 2026-12-27). Median of three runs, wall time per frame back to back:

| Source to 3840x2160 | Automatic | Lanczos-3 | `ewa_lanczos` |
|---|---|---|---|
| 720x480 | 2.0 ms (ML 2x, then Lanczos-3) | 0.7 ms | 11.4 ms, any-ratio kernel |
| 1280x720 | 4.8 ms (ML 1.5x, then Lanczos-3) | 0.8 ms | 0.8 ms |
| 1920x1080 | | 0.9 ms | 0.8 ms |

- The automatic column is not comparable with the A15 row above, which still had MetalFX after the ML pass. The 720p case is there for comparison only: playback takes a 720p source straight to Lanczos-3 (AE#1229).
- Paced by a clock the same work reads higher. The stage's median for 1080p with Lanczos-3 was about 3.5 ms at 24 to 60 fps, and 14.5 to 15.3 ms for 720p with ML 1.5x then Lanczos-3. That test kept one frame in flight at a time.
- VideoToolbox offers no ML factor for 1920x1080 on the A19 either (`supportedScaleFactors` is empty). It lists 1.5x for 1280x720, and 1.5x and 2x for 720x480.

**Lanczos finishes the SD plan since 2026-12-12.** The table above already holds the answer, so no new run was made:

- After the ML pass the final scaler does not matter: on the 480p MPEG-2 frames ML then Lanczos-3 scored 49.26 and ML then MetalFX 49.23.
- Without the ML pass Lanczos-3 matches MetalFX: 45.96 against 46.06 on MPEG-2, and 64.06 against 61.54 on clean 480p.
- Lanczos-3 costs a fraction of MetalFX: 1.3 ms against 5.0 ms at 720p on the M1, 2.5 ms against 16.7 ms on the A15.

So the automatic stage runs the ML pass, then Lanczos-3, and Lanczos-3 alone where the device offers no ML factor. It no longer needs MetalFX or tvOS 27.2. The A15 wall times of the automatic column were taken with MetalFX after the ML pass; the ML pass is most of them.

### One pass under a zoom (Sodalite#118)

Measured on 2026-12-18. The answer first: **under a fill zoom, one Lanczos-3 pass from the visible part of the frame straight to the screen pixels it covers scores 1.8 to 2.6 VMAF NEG above the old path, in 13 of 13 scenes at every ratio.** The old path ran Lanczos-3 on the whole frame to the fit size, and the compositor zoomed that up. classicjazz proposed the one pass in Sodalite#118.

Current rule: [api.md › Filling past bars in the picture](api.md#filling-past-bars-in-the-picture).

**Method.** A simulation in Python, luma only. The 13 xiph.org scenes of [Lanczos for 1080p](#lanczos-for-1080p), frame 0 each, are the 3840x2160 references. Each reference was taken down with Lanczos into a 1920x1080 file with the bars painted in, for four pictures: 1920x800 (2.39), 1920x960 (2.00), 1920x1038 (1.85) and 1440x1080 (4:3, pillarboxed). Then three ways back to the 3840x2160 screen, each quantized to 8 bit:

- **Old path:** Lanczos-3 on the whole frame to 3840x2160, then a bilinear zoom of the visible part to the screen. Bilinear is how the Apple TV scales a layer ([Lanczos for 1080p](#lanczos-for-1080p)).
- **One pass:** Lanczos-3 from the visible part of the file (fractional start and size) straight to 3840x2160. Taps at the window's edge read the real neighbours in the file.
- **No upscaler:** one bilinear pass from the visible part, which is what the compositor does with upscaling off.

VMAF NEG (`vmaf_v0.6.1neg`) against the reference, means over the 13 scenes:

| Picture | Old path | One pass | No upscaler | One pass minus old path, per scene |
|---|---|---|---|---|
| 2.39 | 83.14 | 85.74 | 72.36 | +1.09 to +3.94 |
| 2.00 | 86.99 | 89.05 | 78.02 | +1.01 to +3.28 |
| 1.85 | 88.30 | 90.11 | 80.19 | +0.98 to +2.85 |
| 4:3 | 83.37 | 85.92 | 72.53 | +1.02 to +3.84 |

- PSNR-Y moves the same way, about 0.2 dB.
- The scenes are clean camera originals, as in the 1080p measurement. Compressed sources were not measured.
- Only Lanczos was compared. Line art and the SD ML pass were not measured under a zoom, so they keep the whole frame.
- The compositor being bilinear is the 1080p measurement's finding, taken over for the zoom. The simulation does not run on a device.

**Getting the window onto the screen.** Measured on 2026-12-18 on an M1 Max Mac (macOS 27.2), AetherPlayer playing a 1280x720 test picture with painted bars, the picture size cycled every 3 s through 2.39, Original, 2.00, 2.39, 4:3 and Original. The screen was recorded at 60 fps, and every frame unlike both its neighbours, while the two were alike, counted as a wrong frame.

- **The layer refits a frame of another shape when it is enqueued**, about 250 ms before it shows. With the aspect gravity, the windowed frames still on screen were squeezed into the incoming frame's shape for that long. Under a zoom the layer now lies exactly on its rectangle with `.resize`, so the frame's shape decides nothing.
- **A frame's first refresh on screen comes a refresh before a layout made when the layer reads it back.** Going by the layer's clock was no closer. Most switches showed one frame in the wrong layout, and a frame of the other shape could flash once unzoomed.
- **Covering the switch fixes it.** From 50 ms before the switch until 35 ms after the layer reads back the new frame, a plain layer with the frame on screen lies over the video. A held still was too slow for this: a new sample buffer layer showed its frame a refresh or more after it went up. With 25 ms of lead the cover still missed the first switch of a session now and then.
- **Result:** 8 recordings, about 100 switches, no wrong frame. The picture stands still for about six refreshes at each switch. Without the upscaler, the same cycle showed no wrong frame either.

### Bed regression in a Debug build (AE#1106)

Measured on an M1 on 2026-11-21. **With per-bin Swift loops the bed regression ran at 0.2x real time in an unoptimised build, so a host's Debug build stalled TrueHD Atmos on every segment. Through Accelerate it runs at 11x there, and twice as fast optimised.** An Apple TV has not been measured since the change.

The benchmark feeds `BedRegression` a 7.1 bed and 16 placed elements (noise) into 9.1.6, in 40-frame blocks as TrueHD delivers them. CPU per second of audio:

| Stage | Per-bin loops, debug | Per-bin loops, optimised | Accelerate, debug | Accelerate, optimised |
|---|---|---|---|---|
| Statistics (covariance, cross-spectra) | 1987 ms | 30 ms | 17 ms | 16 ms |
| Solve (Cholesky, `W = R · A`, energy bound) | 2176 ms | 40 ms | 35 ms | 20 ms |
| Apply (`W · bed` per bin) | 1623 ms | 38 ms | 11 ms | 9 ms |
| Whole hop, FFTs included | 5816 ms | 112 ms | 91 ms | 53 ms |

- The output is the same within float rounding: 118 dB signal to difference against the old code for 1, 12 and 16 elements, and 130 dB in the DTS:X fold mode.
- End to end, `aetherctl play --atmos-bed 9.1.6` in a debug build played The Matrix (UHD remux, TrueHD Atmos with 11 objects) for 60 s from 10:00, switching to the Atmos track 2 s in. The clock reached 10:56.85, the buffer ran 60 s ahead, and the 30 s `cpuprobe` put the pump at 69% of a core. Before, a debug build rendered Unfold at about a fifth of real time and ended in `VERDICT: clock did not advance`.
- The reporter's Time Profiler run on an Apple TV 4K (A15) put `BedRegression.processHop` at 74% of the segment pump's samples, with `applyWeights`, `accumulateStatistics` and `solveWeights` the three largest parts. Those are the three stages above.

### Software channel layout mismatch

Measured per channel: a channel layout tag that disagreed with the resampler's order misplaced every layout except 5.0 and 5.1. The tag and the resampler layout now come from functions held against each other by a test.

Current rule: [architecture-software.md › Audio channel layout and timestamps](architecture-software.md#audio-channel-layout-and-timestamps).

**The channel layout on the format description must name the order the resampler wrote** (#401). `AudioDecoder` resamples into the layout from `makeResamplerOutputLayout` and stamps the tag from `audioChannelLayoutTag`. If the two disagree, the renderer places audio where the decoder never put it. Measured per channel, the earlier pairing:

- moved every channel of a 7.1 track and put the LFE hard left at full gain,
- put a 4.0 centre hard left,
- mixed a 2.1 LFE into both channels instead of dropping it.

Only 5.0 and 5.1 lined up, which is why nobody noticed. The two functions now live side by side, and a test holds them against each other twice: once structurally, and once by rendering each channel through a real downmix. 6.1 is the one channel count CoreAudio has no matching tag for, so the resampler is pointed at 6.1(back) rather than leaving the common tags for a `UseChannelDescriptions` layout.

**7.1's side and back pairs were still swapped (2026-12-20, AE#1313).** That fix stamped 7.1 as `MPEG_7_1_C` (L R C LFE Ls Rs Rls Rrs) on FFmpeg's FL FR FC LFE BL BR SL SR, so CoreAudio took the back pair for the surrounds and the side pair for the rear surrounds. The downmix check passed because a stereo downmix places both pairs alike. Heard by jwinhd-tech with a 7.1 channel-ID clip on a Dolby Vision Profile 7 FEL picture (software host), Apple TV into a Sonos Beam Ultra with two rear speakers:

| Channel | Native route | Software host, `MPEG_7_1_C` |
| --- | --- | --- |
| Side left, side right | the bar and that side's rear | that side's rear only |
| Back left, back right | that side's rear only | the bar and that side's rear |
| Front left, centre, front right | in place | in place |

With `WAVE_7_1` (L R C LFE Rls Rrs Ls Rs) every channel played where it does on the native route. The test pins the two pairs by label.

### Parked video read wait

Observed on sources slower than real time (AE#1025): the on-demand loop paused at the wrong times, starved the renderer while it waited, and resumed 2 s late. Three rules came out of it: a pause arm, a 20 ms cap on the parked read wait, and a full layer counting as ready on resume.

Current rule: [architecture-software.md › Rebuffering on the on-demand loop](architecture-software.md#rebuffering-on-the-on-demand-loop).

- The on-demand loop pauses only once its pause arm is open: the source has either built `AudioLookaheadPolicy.rebufferResumeLeadSeconds` of lead once, or let the clock run `starvedLeadSeconds` (one second) past the last audio fed (AE#1025). The first keeps an exactly-realtime origin, whose lead sits at its start offset, from pausing at every start. The second catches a source slower than real time from the first byte, which never builds that lead and used to run the clock on over a starved read-ahead with the phase at `.playing`. A seek closes the arm again.
- While video is parked, the on-demand loop's read waits at most `parkedVideoReadWaitSeconds` (20 ms) for the source before it hands parked video to the renderer again. The loop is the only thread that does that, so an unbounded wait on a slow source let the renderer run dry and fed it a third of the frame rate (AE#1025).
- The resume after such a pause starts the clock through the video preroll, and a full layer counts as ready there (`SampleBufferRenderer.prerollSatisfied`): the frames handed over sit at or behind the stopped clock and nothing more fits until it runs, so the gate used to wait out `AudioOutput.prerollTimeout` and the clock stood 2 s longer with the phase already back at `.playing`. A start or a seek begins with a flushed layer and still waits for `videoPrerollSeconds`.

### Live pause read as playing

Observed: before the current `playbackPhase` rule, a live source that merely paused read as `.playing` over a still picture for the whole reader stall timeout. Only the reader's reconnect promoted it to `.stalled`.

Current rule: [architecture.md › Playback status (`playbackPhase`)](architecture.md#playback-status-playbackphase).

By then a host app watching the clock had already reloaded the session, and the fresh join behind the same frozen burst replayed what it had just shown.

### Audio host buffering axis

Observed: up to and including 6.30.1 the audio host fed no buffering axis at all. A dead progressive stream (an internet-radio origin dropping the connection) stayed `.playing` with a frozen clock, and a host had nothing but the clock to watch.

Current rule: [architecture.md › Playback status (`playbackPhase`)](architecture.md#playback-status-playbackphase).

### Reader stall hidden behind seeking

Measured on a killed LAN origin: the engine's own recovery seeks hid the outage for 29 s and 41 s. So the reader axis now outranks `isSeeking`.

Current rule: [architecture.md › Playback status (`playbackPhase`)](architecture.md#playback-status-playbackphase).

**The reader axis outranks `isSeeking` (#410).** A seek cannot land on a source that stopped delivering, so the seek level stays up as long as the seek stays alive, and that seek is not always the host's. The producer's restart coalescer issues its own `nativeScrub` seeks while recovering, so the engine's own recovery used to hide the outage it was recovering from (measured at 29 s and 41 s on a killed LAN origin). A seek stays visible through `isSeeking` and `seekEvents`; the reader axis is visible nowhere else. On a delivering source nothing changes: the reader is `flowing` and a seek reads `.seeking` as before.

- The flag is `true` while the reader retries, and `false` once it has used up its retry ladder (#410). Then the reader is out of the read, the producer's reopen owns the recovery, and the source is still down. Before, the dying reader reported `flowing` on its way out (only so the next reader's dedupe gate could not strand the phase), and the whole reopen window looked like a healthy source.

- A metered detour fetch (429 / 503 / 509 on the arm that carries a throttling origin, #69/#71) now reports `reconnecting`, and its give-up reports `exhausted`. Before, it charged the ladder but told the axis nothing.

### tvOS packet cache disk appends

Measured on an Apple TV 4K: the disk store's appends took 100 to 600 ms while a download ran. That is why the rule below keeps the tvOS packet cache off disk.

Current rule: [architecture-software.md › Storage](architecture-software.md#storage).

The demux thread stalled behind those appends, and video it had already parked reached the decoder late. AVPlayer also keeps its progressive-download cache in memory on tvOS.

### Packet cache producer QoS

Measured on an idle M1: a producer kept in the efficiency class drains about a third of what a responsive one does. So the producer's priority adapts to its reserve instead of staying demoted.

Current rule: [architecture-software.md › Producer thread priority](architecture-software.md#producer-thread-priority).

**Why not stay demoted.** A permanently demoted producer is a priority inversion the scheduler cannot see: the consumer waits on an `NSCondition`, and a condition donates no priority to the thread it waits for. It costs throughput, not only fairness. On an idle 8-core M1 with negligible consumer decode cost, the efficiency-class producer drained 147 MB of an 80 Mbit/s source in 60 s, where the responsive one drained 438 MB, with seven cores free the whole time. Lifting only the thread's disk-I/O policy on the same class brought it to 528 MB. So the cause is the class throttling the spool writes the producer makes for every packet, and it needs no CPU contention.

**What the adaptive choice keeps.** Over a 100 s steady state it keeps 2165 ms of efficiency-class CPU, against 2145 ms for a permanently demoted producer and 1 ms for a permanently responsive one, at identical total CPU.

### Cooperative pool exhaustion on CI

Observed on CI: blocking work parked every thread of Swift's cooperative pool (the shared thread pool async tasks run on) for half a minute at a time. So the full suite has to pass with the pool narrowed to one thread.

Current rule: [architecture.md › Blocking work and the cooperative pool](architecture.md#blocking-work-and-the-cooperative-pool).

**Background.** On a 3-core runner the suite parked all three pool threads for half a minute at a time, until a 120 s time limit fired at 151 s: the time limit's watchdog is a task on the same pool. `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` narrows the pool to one thread and reproduces this on any Mac. The full suite has to pass under it.

### MP4 without composition offsets

Measured through AVFoundation's own decoder: an MP4 without composition offsets, on a stream that reorders pictures, shows 45 of 66 pictures at another picture's time. That is why the native route repairs these files.

Current rule: [architecture-native.md › MP4 without composition offsets](architecture-native.md#mp4-without-composition-offsets).

**The problem.** Some writers emit a sample table with no `ctts` while the H.264 or HEVC bitstream still reorders pictures. Every sample then reports `PTS == DTS`. The native route stream-copies those timestamps into fMP4, so AVPlayer is handed decode order as presentation order: each future reference picture is shown before the B pictures that come before it. Measured through AVFoundation's own decoder on a twin pair (one encode muxed twice, composition offsets removed from one): 45 of 66 pictures landed at a time belonging to a different picture, and the content order stepped backwards 30 times (#409).

Reported by @orut34iop; the HEVC case (#699) by @ijuniorfu.

### Live fMP4 demux index growth

FFmpeg's `mp4` demuxer keeps an index entry for every sample it reads, and on a forward-only source it frees none of them. MPEG-TS keeps no such index, so a live TS channel never showed it.

Measured 2026-12-06:

| Run | What grew |
| --- | --- |
| `ffprobe` 9.0.2 on a piped fMP4, 1,000 vs 30,000 fragments of 8 samples | RSS 16.3 MB to 30.9 MB: about 61 bytes per packet |
| `FragmentedMP4LiveDemuxIndexTests`, 400 two-second segments through `Demuxer` (FFmpeg n8.1.3) | index of the video stream: 3,200 entries without the trim, at most 24 with it, the same 3,200 packets either way |

At 61 bytes a packet, a 50 fps channel with 48 kHz AAC (about 97 packets a second) grows by about 21 MB an hour. The demuxer drops its whole index when its byte position reads 0 at a packet read, and the live ingest gives it a point to do that at every segment end ([formats.md › fMP4 segments](formats.md#fmp4-segments-ext-x-map)).

The forward-only declaration is part of it: with the AVIO context left seekable, the demuxer skips each `mdat` to look for the next `moof` and read the 400-segment test stream to its end (95,256 bytes) before the first packet. On a live stream that end never comes.

### Writers that push timestamps

Measured on three reporting files: writers that push decode-order timestamps to keep them monotonic leave B pictures out of order in every player. These readings set the repair's limits: how late a keyframe may be pushed, how far the cutter reaches back, how many pictures a head is sampled for, and the shift clamp.

Current rule: [architecture-native.md › Writers that push timestamps to keep them monotonic](architecture-native.md#writers-that-push-timestamps-to-keep-them-monotonic).

**The problem.** Some writers go one step further: after dropping `ctts` they force the decode-order presentation times to be monotonic. Each B picture (and on some files each anchor too) decoded after another picture is pushed 1001 ticks (at 90 kHz, a third of a 29.97 fps frame) past the picture before it. There is then no ladder to read a step from. The reporting file (H.264 High, 720p, GOP 90) stepped 3003 on 87% of its samples and 1001, 2252, 9009 or 12012 on the rest. The probe skipped it as non-uniform, and QuickTime, the Files app and both engine routes showed the B pictures out of order.

The VUI (the frame-rate field in the stream's own parameter sets) is what tells 24 from 23.976 on a short clip whose pushed tail drags the average. On all three reporting files it named the exact rate (23, 29.97 and 29.0002 fps).

**Pushed keyframes.** The writer pushes keyframes as well, and only ever later. On both reporting files they sat 0 to 4 pictures after the end of the GOP before them, which left a gap or put the next GOP in front of the last pictures of the previous one. So a later IDR continues the sequence before it. The exception is an IDR later than the reorder delay plus two and a half pictures, which is a real discontinuity. A third reporting file at 29 fps kept its keyframes four pictures late for a hundred seconds.

**Clock drift.** Counting alone follows the stated rate, and the writer's clock is not quite that (the third file states 29.0002 fps and writes 29.003). The chain drifted 61 ms behind the writer over 19 minutes and overlapped 3 times where an earlier keyframe pulled it back. A continued sequence therefore also leans toward the earliest origin the pictures before it point to, by at most an eighth of a picture per GOP, which removed both. (The writer only ever pushes a picture later, so the earliest origin is the nearest the truth.) A seek landing holds its first **8 pictures** and takes the earliest origin they point to in the same way.

**Segment boundaries.** A keyframe placed back like this sits before its index entry, by at most the reorder delay plus two and a half pictures, while the HLS segment plan is built from the index. The VOD cutter and the restart gate therefore reach that far back for the keyframe each boundary names, never as far as the keyframe before it. Without the reach, the keyframe stayed in the previous segment and the next one opened on audio, mid-GOP: `aetherctl segverify` counted that on 25 of 40 segments of the 23 fps file and 22 of the 29.97 fps one. All 40 are independent now, and so are segments a restart produced.

**Long P runs.** The second reporting file opens every GOP on twelve P pictures before its first B. So a head that has not reordered after twelve pictures, with `PTS == DTS` throughout, is sampled on to its first regression plus a mini-GOP, up to
**48 pictures**. The sampled span is checked against the rounded step with a tick per picture to spare, which is what the third file's head needed.

**Shift clamp.** The shift is what puts the first keyframe on the stream's start time. It is clamped to **16 pictures** because this writer left the keyframe four pictures ahead.

### Clamped timestamp ladders

Measured: the repair for clamped timestamp ladders takes every generated twin from up to 169 backward steps to 0.

Current rule: [architecture-native.md › Writers that push timestamps to keep them monotonic](architecture-native.md#writers-that-push-timestamps-to-keep-them-monotonic).

**Measured** on generated twins from `Scripts/make-clamped-ladder-fixture.sh` (900 pictures at 29.97 fps):

| Fixture | Before | After |
| --- | --- | --- |
| Base twin, AVPlayer route | 169 backward steps | 0 |
| Base twin, software route | 44 backward steps | 0 |
| `pushed-anchors.mp4` (pushes the anchors too) | left untouched ("anchors do not agree on a step"), 44 backward steps on the software route | repaired, 0 |
| `p-run-clamped.mp4` (x264 CLI only, twelve P pictures opening every GOP) | 99 of 239 backward steps | 0 |

The repaired fixtures now demux to the healthy twin's timestamps, including the GOP whose keyframe the clamp pushed.

### H.264 MP4 with a damaged first sample

Measured 2026-12-21 on a 58-minute recording written by VLC 2.0.3's stream output in 2012, and on a generated 60-second clip of the same shape: the #409 repair stayed off, and every video packet kept `PTS == DTS`. These readings are why the demuxer drops a unit that cannot be a slice, and why the stated rate is also compared with the unrounded average (AE#1387).

Current rule: [architecture-native.md › A first sample with a damaged unit](architecture-native.md#a-first-sample-with-a-damaged-unit).

**The file.** H.264 High at 720x480, 29.97 fps, x264 with three B pictures in a pyramid, no `ctts`, time base `1/1001`. The first sample holds two units: x264's version SEI without its NAL header byte (it starts `05 ff ff`), then the real IDR slice.

| Reading | Value |
| --- | --- |
| Picture order of the first packet, as libavcodec's parser reports it | -1 (every later IDR reads 0) |
| The engine's line | `left the stream untouched: sample does not start on a picture-order origin (samples=12)` |
| The verdict on the same head with the first packet at 0 | `anchors do not agree on a step` |
| A picture at the stated rate, 30000/1001 | 33.40003 ticks |
| A picture at the clip's average rate, 257114/8579 | 33.39989 ticks, rounded to 33 |
| A picture at the recording's average rate, 105252147/3511913 | 33.40003 ticks, rounded to 33 |
| Stated rate against the rounded average | 1.2% apart, over the 1% it is allowed |
| Stated rate against the unrounded average | 0.0004% apart on the clip, 0.00001% on the recording |

**Before and after.** The packets were read through `Demuxer` on macOS 26.7 (Apple M5 Pro).

| File | Video packets | With `PTS == DTS` before | With the repair's timestamps after |
| --- | --- | --- | --- |
| The recording | 105,147 | 105,147 | 105,147 |
| The clip | 1,798 | 1,798 | 1,798 |

The timestamps after the change were compared, packet by packet, with ones worked out from the picture order counts outside the engine. The engine logs `repair step=33 lead=67 shift=0 pocStep=2 ladder=nominal-rate` for both files. After a seek, tried at three positions in each file, the packets carry the timestamps they have when played up to.

**A seek onto an open-GOP keyframe.** Measured on a generated 45-picture clip of the same shape with `open-gop=1`. Its second keyframe is decoded at tick 434 and shown at 501, behind two leading pictures. Read as a pushed ladder, a seek put it at 400, 100 ms early. Read from its decode slot, it lands within a tick of the healthy twin.

**The picture at the start (AE#1388).** The same clip, played for 13 s with `aetherctl play` on an M1 on 2026-12-25. The clip's second keyframe is at 8.342 s.

| Route | Before | With the unit dropped |
| --- | --- | --- |
| Native, pictures AVPlayer presented (`--present-times`) | 129, none in seconds 1 to 8 | 357, none in second 1 only |
| Software with VideoToolbox (`--upscale`), first frame | 8.342 s, after six packets failed with -12909 | 0.000 s, decoded by VideoToolbox |
| Software with libavcodec (`--sw`), first frame | 0.000 s | 0.000 s |

A native run from 20 s that seeks back to 0 presents 29 pictures in the first second after the seek.

### Matroska slots in coding order

Measured on a generated twin: a Matroska writer that hands out presentation slots in coding order makes 15 of 30 frame times step backwards. The repair moves each slot to the picture displayed there, which takes that to 0.

Current rule: [architecture-native.md › Matroska with presentation slots in coding order](architecture-native.md#matroska-with-presentation-slots-in-coding-order).

**The problem.** Matroska block timestamps are presentation timestamps by specification, and the format has no composition-offset table to lose. A writer that fills them packet by packet while the bitstream reorders pictures has therefore not lost anything: every presentation slot is still in the file. Each one just arrived attached to the picture that was *decoded* at that position rather than the one that is *displayed* there. On the reporting asset the first slots are 0, 40, 73, 107, 140, and the decoder emitted them as 0, 73, 107, 140, 40: one stepped-back presentation clock per mini-GOP for the length of the file. Measured through the engine's own software decoder on a generated twin, 15 of 30 frame times stepped backwards before the repair and 0 after (#511).

- Nothing fits a cadence. A ladder quantized from a fractional frame rate is reproduced exactly rather than to within a tick, and a slot the writer clamped onto its cluster origin survives as written (the reporting asset has one, 7 ticks below the 1001/30 lattice its other 59 slots sit on).

**Latency.** The slot a picture needs is a packet away, not a plan away. A picture coded ahead of the slot it owns waits for the packet carrying that slot, which is the mini-GOP reorder: three video packets on the reporting asset, in a 60-picture sequence. Nothing waits for the end of a sequence.

### Subtitle side reader link sharing

Current rule: [architecture-native.md › Sharing the link with video](architecture-native.md#sharing-the-link-with-video).

Measured on a bench with 1.4x link headroom: giving video priority over the subtitle side reader improved far-seek landings about 45% at the median and halved the side reader's share of the link.

### Subtitle cue pipeline reports

Field reports behind the subtitle cue pipeline: each paragraph below names the rule a report set and what the viewer saw before it (the "report:" figures).

Current rule: [architecture-native.md › Subtitle cue pipeline](architecture-native.md#subtitle-cue-pipeline).

**Reading from 15 s behind the landing (AE#1022).** Every session reads from 15 s behind its landing, in either role. Before, it read from 2 s behind and claimed its coverage only from the landing itself, so a set that began just before a start position or a far seek stayed unproven at any reach.

**Ending a PGS cue at the next stored packet.** Without that close, the drain window's forward edge decides the end whenever it falls between a set and its clear: the set publishes open, the cursor moves past it, and the next thing to touch it is a composition at the next landing, tens or hundreds of seconds later (report: 3.55 s authored, 76.7 s delivered, and 817 s in the same session).

Where the store genuinely has nothing after a set (its harvest frontier, a stream cut short), the cue stays open and #357's boundary close still owns it. Inventing an end there is the laundering this replaced.

**The last resort: the seek boundary (#357).** A seek can outrun the successor, and the retention prune cannot help (it filters on `endTime`, which a placeholder end never ages out of). So a jump past an open cue used to leave it in the published window, covering the new playhead until the next composition displaced it. On a seek, the drain now closes every still-open cue that began before its reconstruction window (playhead minus the 15 s backscan) at that window's start: past that line nothing is re-decoded, so nothing there can be confirmed as still open.

**Holes in the packet store.** After a seek, the pump restarts behind the landing and fills forward, while the store still holds an island the previous run harvested further ahead. The drain window then reads as "packets, hole, packets". Decoding across that hole carries the drain cursor to its far side, and the cursor only moves forward: the hole's packets land a second later and are never read. A stretch of the film then carries no subtitles at all until some later seek resets the window behind it, and the set before the hole is closed at the island rather than at its own clear (report: eleven authored sets delivered as two).

There is no other tick budget (#941 round 3). Ticks once ran on wall time and expired during seeks and rebuffers while the playhead stood still, which decoded the island over the sets the refill was about to harvest.

**Three runs meeting (#941).** Harvest order (the drain stops where the store's packet sequence runs backwards, the sign of two runs meeting) still sees only half of it. Seek past the producer's front and straight back into the stretch that jump skipped, and three runs meet: the original one up to just past the landing, the forward one's island further on, and the restart behind the landing that has not written anything yet. The island was harvested after the near side, so the sequence ASCENDS across the hole, no pair descends, and the first tick decoded straight across, losing every set the restart then harvested in between (report: seven consecutive sets on a 1x link). A re-harvest of the island does the same to a wait that did fire, because it stamps the island newer than the held position.

**The ledger decides alone (#1021).** Order also sees holes that are not there. A track selected at load starts the forward prefetch with the session, so the prefetch stores the next 75 s first. The main reader then reads each of those packets again a few seconds ahead of the playhead, and a re-harvest takes the fresh sequence. Every pair at the main reader's front descends, and the drain stopped at each one: it never got more than about 4 s ahead of the playhead, so a host's advance offset showed nothing until the first seek.

**Release on the far side.** A wait now ends when the playhead closes on the FAR side of the hole (within `subtitleDrainHarvestGapReleaseLeadSeconds`), not on the near one. A refill at about 1x keeps the playhead just behind the filling run, so it passes the last packet before the hole while the hole is still ahead, and releasing there decoded the island over the sets the refill was a second from harvesting.

**The landing after a seek.** A hole behind the playhead has a third face: the landing itself. The gate that reconstructs the active line at a seek target seeds it from the newest set decoded behind the playhead, and that set is the active line only if nothing on its stream happened in between. The store's silence is read as that proof, and over a stretch nobody read, it proves nothing. A run re-aimed just after it harvested a set leaves that set's own clear on the far side of the skipped ground. The set then decodes at the landing looking unclosed and publishes over the new scene, ending at the next stored packet, which is the far side of the authored silence rather than its own successor (report: a two-second sound-effect caption standing ten seconds over the wrong scene, on both an Apple TV 4K and a Mac).

### AAC priming over the relay (Sodalite#267)

Measured 2026-12-04 on macOS 27 with AVPlayer, the click of a 1 kHz burst against a white frame every 2 s, the audio captured through ScreenCaptureKit and mapped to item time. A negative number is audio ahead of the picture; the run-to-run noise is about 10 ms. Rule: [formats › Audio](formats.md#audio).

| Fixture | Source played directly | Relay before | Relay after |
| --- | --- | --- | --- |
| MP4, HE-AAC v1 (afconvert), audio edit list | -8 ms | -96 to -111 ms | -4 to -22 ms |
| MP4, AAC-LC (ffmpeg `aac`), audio edit list | -9 ms | -67 ms | -22 ms |
| MP4, AAC-LC (afconvert), audio edit list | -23 ms | -67 ms | -22 ms |
| MKV, HE-AAC with `CodecDelay` | (AVPlayer does not open it) | not measured | -22 ms |
| MP4, AAC-LC, no audio edit list | -10 ms | -23 ms | -22 ms (unchanged) |
| ffmpeg's own HLS fMP4 of the HE-AAC MP4 | | 0 to -18 ms | |

- Patching only the init of a "before" session with the one `elst` entry moved it from -96 to -10 / -23 ms. An `elst` on the video track as well changed nothing.
- `AVAssetReader` on the relay's segments showed why: without an edit list it reports an implicit edit starting at 0.088 s, which is 2112 samples at the 24 kHz the HE-AAC track decodes at.
- An end-of-item still read (`holdOutgoingPicture(on:)`) depends on this too. With the audio no longer cut 44 ms short, the item in `Issue1113OutgoingPictureTests` ended at 4.008 to 4.012 s against a last frame at 4.000 s, and a seek 1 ms back from the item end rendered nothing. The seekable range ended at 4.000 s.

### 8-bit HEVC under PQ on tvOS

Measured between 2026-12-17 and 2026-12-21 on an Apple TV 4K (A10X, tvOS 26.6.1), engine 7.66.0 with host patches: a 3840x1602 HEVC Main (8-bit) film tagged BT.2020 PQ played on AVPlayer with the whole picture green in every run, luma intact. The log read `source-format=hdr10`, `canHardwareDecode -> true` and `codec=172 → native`. The same file had the right colours on an iPhone 15 Pro (iOS 27.2.1) and on a MacBook Pro (M5 Pro) on 2026-12-19. It decided that tvOS sends such a file to the software host.

On 2026-12-21 the same Apple TV played the file on the software host, still on 7.66.0 with a host patch that routed it there. VideoToolbox decoded it (`VideoToolbox HEVC (HW)`) and the colours were right. The depth of the decoded buffers was not read.

Measured again on 2026-12-25 on the same Apple TV (tvOS 26.6.1), with a stand-alone app and no host patch, after 7.85.0: upstream main showed the paused picture at 14 s green, the same main with this rule showed it in its own colours. On the software host the 24 fps film then ran at the clock's rate with no decoder drop and took about 8% of a core.

Current rule: [formats.md › High profiles without a hardware decoder](formats.md#high-profiles-without-a-hardware-decoder).

### H.264 resumes without a picture on the A10X

Read from a tester's log of 2026-12-29: Apple TV 4K (A10X, tvOS 26.6.1), Sodalite on engine 7.85.0, a 1080p H.264 High L4.1 film with DTS-HD in an MKV. Four native starts in the same few minutes of film:

| First segment opens at | First picture (`isReadyForDisplay`) |
| --- | --- |
| 2904.57 s | 6.1 s after the sound, at the keyframe at 2912.58 s |
| 2916.58 s | before the sound |
| 2920.50 s | none in the 15 s until the viewer stopped |
| 2936.52 s | 16.9 s after the sound, at the keyframe at 2956.54 s |

AVPlayer reported `playing` throughout, and segments arrived in time. Five skips each landed within 0.4 s. The tester saw the picture stand for 5 to 10 s after a skip while the sound went on. The log does not show that part, because the layer stays ready.

Inferred, not measured: the keyframes that brought a picture were IDRs and the others were not. The film itself was not at hand. A 30 s sample of another Blu-ray that froze on the same device has IDRs at 0, 12.6 and 25.1 s and an ordinary I picture about every second between them.

The device can decode such films on the CPU. The same log holds two software sessions of 2026-12-19 with H.264 1080p24 on libavcodec, 30 and 78 minutes long. The whole app mostly took 18 to 30% CPU (`cpuprobe`), and the layer dropped 2 and 5 pictures. The new rule itself has not run on an A10X yet.

Current rule: [formats.md › Open-GOP H.264](formats.md#open-gop-h264-on-the-apple-tv-4k-1st-generation).

### H.264 HDR on the media playlist on tvOS

Measured: on an Apple TV 4K (A10X, tvOS 26.6.1) an H.264 Main PQ 2160p film whose HDR master was refused with `-11848` showed wrong colours on the media playlist, and the right colours on the software path. That decided that tvOS moves such a session to the software path.

Current rule: [formats.md › HDR routing](formats.md#hdr-routing).

All figures are SSIM of the shown picture against the source, read by one host's picture judge (Playova's round tool):

- 2026-11-29, engine 7.66.0 with host patches: the media playlist read 0.54; a build that reloads on the software path after the refusal read 0.87 the same morning, the colour judged right (that run kept no log of the path).
- 2026-12-01, this rule on main with five other open fixes: 0.873, then 0.868 and 0.871 for two more opens in the same process, the second of them routed media-direct by the latch and moved at load (`code=0`). An HEVC HDR10 film in the same state stayed native, the colour right.
- The box was locked to HDR output (Format 4K HDR, Match Content off). In the same process it had just accepted an HEVC HDR master, and the H.264 HDR master was still refused, so on the A10X the refusal comes from the H.264 PQ master, not from a panel in SDR.
- An earlier judge, on 2026-11-22, read the media playlist at 0.82 against the source and the same film on a Mac at 0.95. Those two are not comparable with the figures above.

## Host API

Measurements and API history behind [api.md](api.md).

### The clock after `.ended`

Measured: two paths kept their clock running past the end of media, so a session left standing after `.ended` published a growing position. Both park now.

Current rule: [api.md › `.ended` is terminal](api.md#ended-is-terminal).

- Through 6.28.0 the software path's master clock kept its rate past end of media, so a session left standing published a position that grew without bound (20.13 s on a 12.0 s source after 20 s, against 11.97 s from a native session on the same file). A host reading the clock after `.ended` on those builds sees that, not a drifting session (AE#374).
- The audio-only path (a source without a video track, decoded through FFmpeg) had the same defect through 7.27.0 and parks the same way since (AE#694).

### A resumed title at its end (AE#1177)

Through 7.78.0 a native session that started mid-title could take 20 s to report `.ended`. Both end checks read AVPlayer's raw clock against the display-axis `duration`.

Current rule: [architecture-native.md › End-of-item recovery](architecture-native.md#end-of-item-recovery).

- Fixture: 60 s HEVC TS over HTTP, keyframes every 2 s up to 49.49 s, none after. Resumed at 40 s, the gate opened on the keyframe at 43.48 s (shift 3.484 s against an origin of 1.478 s), so AVPlayer's clock ran 2.006 s behind the display axis.
- The video ran out at AVPlayer 58.006 s, which is 60.012 s of the 60.024 s title. The #287 check took that for an early end and re-seeked into the empty playlist tail. The end came after the 20 s deadline, with the state on paused meanwhile. Same result after a seek to 58.5 s and when playing through.
- With the fold, the item ends at the `didPlayToEndTime`, 2 of 2 seek runs and the play-through run. A title started from 0 (no offset) ended at once before and after. A 20 s video with 40 s of audio still gets its #287 recovery and ends at 40.0 s.

### Live resume clamp

Measured: a live resume whose position had slid out of the window moved silently. That is why `liveResumeClamped` exists.

Current rule: [api.md › Live: a resume that had to move](api.md#live-a-resume-that-had-to-move).

On the harness, with a 30 s window and a 70 s pause, the playhead sat at 93881.2, the window slid to 93890.0...93920.0 underneath it, and the resume landed at 93895.0 without a word. A viewer who paused a match came back to it continuing somewhere else, with nothing on screen to say why.

### Live join: the first-serve grace

Measured: the automatic `.fastZap` grace (one observed segment, clamped to 0.5 to 2 s) delayed every raw MPEG-TS start by 1 to 2 s and prevented no rebuffer. Since 7.71 the default is no grace.

Current rule: [api.md › Live](api.md) note 2 on `liveStartupGraceSeconds`.

`aetherctl live --realtime --seconds 20`, release build, 1080p25 H.264 + AAC raw TS at 6 Mbit/s, three runs per cell, median time from load start to `playbackPhase == .playing`. `--preroll 0` is a strict-realtime origin, `--preroll 3` one that bursts 3 s on connect (with the fixture's 2 s lead, 5 s), which is the shape of most IPTV providers.

| GOP | origin | old auto grace | grace 0 | grace 0 + one segment (`--single-segment-min 0.4`) |
|---|---|---|---|---|
| 0.48 s | strict | 1.27 s | 0.27 s | 0.22 s |
| 0.48 s | burst | 1.15 s | 0.23 s | 0.22 s |
| 1 s | strict | 1.40 s | 0.36 s | 0.25 s |
| 1 s | burst | 1.26 s | 0.22 s | 0.22 s |
| 2 s | strict | 4.39 s | 2.38 s | 0.37 s |
| 2 s | burst | 1.39 s | 0.21 s | 0.22 s |

- **Rebuffers:** none in the first two columns. The one-segment start rebuffered in 3 of 3 runs on the 2 s strict cell, so it stays opt-in. A host saw a 4.5 s stall from it on real channels.
- **`-16832`:** grace 0 on a strict origin logs one or two `restarting ... from end of live playlist` warnings per start. On macOS they delay nothing (`playing` still comes at 0.27 to 0.37 s). On a bursting origin there were none, because the burst deepens the window before AVPlayer looks.
- **Why the grace bought nothing:** on a burst origin the window stops just short of the holdback (5.76 of 6 s on the 0.48 s cell), and the grace waited a full segment for the next keyframe at 1x. The AE#936 early exit keeps 0.5 s of slack, so it rarely fires at these lengths.

### Live join: a connect backlog on a raw stream

Measured: since 7.71.0, a `.fastZap` join of a raw stream that opens with a backlog could start the backlog minus the holdback behind the live point, and stay there. Waiting for the backlog to land, then leaving the placement to AVPlayer, put every fast, unthrottled run below at the edge from its first 1 Hz reading, at most 2.2 s behind with 2 s segments. The first frame comes about 0.35 s later on the fixture and about 1.2 s later on two IPTV channels.

Current rule: [api.md › A raw stream that opens with a backlog](api.md#a-raw-stream-that-opens-with-a-backlog).

`aetherctl live --realtime --dvr-window 1800 --seconds 40`, debug build, MacBook Air M4, macOS 27.2.1, 2026-12-16. Seed: 1080p25 H.264 High + AAC, 2 s GOP, 5 Mbit/s MPEG-TS. `--preroll N` sends N s at link speed on connect, on top of the fixture's 2 s lead. Each cell gives the first 1 Hz reading behind the published live point, about a second into playback (where the session runs, not where the first frame was placed), the live-edge verdict standing at that reading, and the first frame. One run per cell unless noted.

| backlog | 7.70.0 | main before the fix | with the fix |
|---|---|---|---|
| none (`--preroll 0`) | 0.0 s, at edge | 0.0 s, at edge, 2.82 s | 0.0 s, at edge, 2.83 to 2.85 s (2 runs) |
| 8 s | not run | 0.2 s, at edge, 0.12 s | 0.2 s, at edge, 0.49 s |
| 18 s | 6.2 s, at edge | 10.2 s, `BEHIND`, 0.13 s | 2.2 s, at edge, 0.46 to 0.49 s (4 runs) |
| 30 s | not run | 22.2 s, `BEHIND`, 0.16 s | 2.2 s, at edge, 0.51 s |
| 18 s, `.standard` | not run | 1.2 s, at edge, 0.71 s | 1.2 s, at edge, 0.72 s |

- **The hold** lasted 0.31 to 0.36 s on the unthrottled `.fastZap` runs with a backlog (8, 18 and 30 s here, and the unthrottled `play` run below). The backlog lands in about 50 ms, and the rate over 0.25 s reads calm about a quarter second later. The `.standard` row and the source without a backlog were not held and kept their first-serve lines.
- **The placement.** Every `.fastZap` row left its mount seek to the first playlist. With an 18 s or 30 s backlog that playlist listed 9 or 15 segments, and AVPlayer placed the item. With 8 s it listed 4, short of a holdback past the head, so the host sought to the head, which was then 0.2 s behind the live point. Without a backlog it listed 2, and the seek came as before.
- **One segment further back.** The 18 s and 30 s cells read 2.2 s behind, one 2 s segment more than the 0.2 s the 8 s cell reads. The hold ends before the cutter closes the segment that holds the end of the burst, because that segment's closing keyframe arrives in real time. A build that judged calm over 0.5 s also served that segment: it read 0.2 s behind, with the first frame at 0.69 to 0.72 s.
- **The session.** Before, the 18 s and 30 s cells read `BEHIND` at their first reading and stayed there. On main this depends on timing: a separate 3 min run with an 18 s backlog served its first manifest at 8 segments, because the backlog had landed before AVPlayer asked, and read 2.3 s behind, at the edge. After, every unthrottled run read at the edge from its first reading and stayed there. Over 3 min with an 18 s backlog and with none, no run logged `-16832`, `-12888` or a rebuffer.
- **Rewind.** The backlog stays in the window. A seek to item time 4.0 s, inside it, landed in 74 ms and played on, and `--rewind-test` passed (normal-play spread 1.03 s, 1.30 s before).
- **Freeze and reload.** Same verdicts as before. The rejoin after `--reload-test` still serves at two segments, with no hold.
- **Drop, what both builds shared.** One run each. The reconnect about 25 s in began with a damaged packet, and the cutter held it until the replay resolved about 50 s in. The playlist stopped growing, AVPlayer logged `-12888`, and playback rebuffered. Both runs exited 0. The reconnect code is not part of this change.
- **Drop, what only the fix showed.** It rebuffered earlier, at 36.47 s against 44.13 s on main, and it published a source reset at 48.65 s. Main reached its recovery nudge at 50.32 s and published no reset. Starting near the live point leaves less received media to play through a freeze: the same runway a host's Jump to Live (`seekToLiveEdge()`) leaves today. The logs show that difference in runway. They do not show whether the reset came from it or from where the stream broke, and an earlier run with the fix reconnected with no rebuffer.
- **A link slower than the backlog** starts as before. `aetherctl play --live --throttle-kbps N`, 18 s backlog, one run per cell:

  | link | the gate | first frame, before / with the fix |
  |---|---|---|
  | 10 Mbit/s (about 2x) | no hold | 3.05 s / 2.99 s |
  | 15 Mbit/s (about 3x) | no hold | 2.05 s / 2.12 s |
  | 25 Mbit/s (about 5x) | `connect backlog landing too slowly to move the start (read 3.9x)` | 1.41 s / 1.32 s |

  Every cell served two segments and sought to their head, as before, and sat 11 to 12 s behind 20 s in on both builds. A build without the slow-link check held 1.5 s through the 15 Mbit/s link and started 2 s further behind.

- **A link the slow-link check misjudged.** Up to 7.85.0 the check trusted the read rate after 0.25 s and counted every segment to come at the length of the shortest one listed. The fixture above has 2 s segments throughout and could not show it. A second seed does: 1080p25 H.264 + AAC, 5 Mbit/s, keyframes 0.8, 2.5, 1.5, 1.0, 2.1, 2.5, 2.9, 2.5, 2.5, 2.5 and 1.6 s apart, repeating. `aetherctl play --live --dvr-window 1800 --throttle-kbps 65000`, 18 s backlog, same Mac, 2026-12-23, one run per cell:

  | | 7.85.0's check (main before) | a full second of reads, and the media count |
  |---|---|---|
  | first serve | 2 segments / 3.3 s after 0.27 s, "landing too slowly" (read 12.0x) | 9 segments / 18.3 s after 1.78 s, at the 1.5 s bound |
  | placement | seek to the head | AVPlayer places |
  | first frame | 0.51 s | 2.01 s |
  | behind the live point, from the third 1 Hz reading | 6.4 to 8.0 s, `BEHIND` | 1.6 to 3.7 s, at edge |

  The 2 s seed at 25 Mbit/s, which is too slow, still serves two segments after 1.01 s with its first frame at 1.33 s (1.32 s in the table above): its second segment is in only after a full second of reads, so nothing waits.

  Two IPTV channels, four opens with the corrected check on top of 7.85.0, 2026-12-23. Each was scheduled for 40 s, and the first stopped after 16 s of playback. "Old check" is worked out from the log, taking the reads to begin when the gate was entered. In opens 1 and 4 it is a close call.

  | | channel 1 | channel 1 | channel 1 | channel 2 |
  |---|---|---|---|---|
  | first two segments | 0.80 + 1.50 s | 1.79 + 1.27 s | 2.04 + 0.75 s | 1.20 + 0.80 s |
  | old check | too slow (5.4x) | too slow (6.6x) | too slow (4.9x) | too slow (5.3x) |
  | hold, all ended on calm | 0.92 s | 0.98 s | 1.01 s | 1.14 s |
  | first playlist | 25 segments / 24.6 s | 24 segments / 29.3 s | 15 segments / 22.5 s | 18 segments / 28.0 s |
  | first frame | 2.85 s | 4.10 s | 3.22 s | 3.32 s |
  | behind the live point, first reading | 0.0 s | 0.0 s | 2.1 s | 0.3 s |
  | behind at 30 s | not reached (stopped at 16 s) | 0.0 s | 2.0 s | 0.0 s |

  AVPlayer placed every one of them, every reading was at the edge, and none rebuffered. On 7.85.0 itself, the night before, channel 1 served two segments (3.07 s, read 5.8x) and played 10.6 to 14.3 s behind.

Two raw MPEG-TS H.264 IPTV channels, same Mac, 2026-12-16, `aetherctl play --live --dvr-window 1800`, 5 min per run, one run per build. The runs on main came about 8.5 hours before the runs with the fix. "Off the edge" counts the 1 Hz readings with `isAtLiveEdge` false. "Landed" is when the last segment of the burst was cut, counted from the second cut, the first moment the gate could serve.

| | channel 1, main | channel 1, fix | channel 2, main | channel 2, fix |
|---|---|---|---|---|
| connect backlog | 21.5 s | 15.7 s | 19.4 s | 24.8 s |
| landed | 1.16 s | 1.51 s | 1.12 s | 0.64 s |
| hold | none | 1.16 s, ended on calm | none | 0.92 s, ended on calm |
| first playlist | 2 segments, seek to head | 11 segments, AVPlayer places | 2 segments, seek to head | 11 segments, AVPlayer places |
| first frame | 3.35 s | 4.54 s | 1.96 s | 3.16 s |
| behind the live point, first reading | 18.3 s | 0.5 s | 5.5 s | 0.0 s |
| behind, median over 5 min | 19.2 s | 0.1 s | 9.1 s | 0.0 s |
| off the edge, first 180 readings | 180 | 0 | 170 | 0 |
| rebuffers | 0 | 0 | 0 | 0 |
| `-16832` | 1 | 0 | 1 | 0 |

- **Both channels hand the backlog over in chunks.** The rate over 0.25 s read calm once a chunk had landed (channel 1, read 1.5x) or in a gap between two chunks (channel 2, read 0.0x), which ended both holds.
- **Both first playlists listed 11 segments.** Channel 2's held its whole burst. Channel 1's hold ended 0.35 s before the last cut of its burst, so its first playlist stopped one segment short of it. Both read at the edge from their first reading, 0.5 s and 0.0 s behind.
- **The first frame came 1.2 s later on both channels**, against holds of 1.16 s and 0.92 s.
- **"Behind" swings on both builds**, because the second channel sends in bunches every few seconds. The `-12888` warnings mid-run on both builds come from the same bunches, not from the join.

### Live join: the burst wait on an HLS ingest

Measured between 2026-12-12 and 2026-12-14 on an Apple TV 4K (A10X, tvOS 26.6.1), engine 7.66.0 with host patches, on a software live session with a DVR ring that a host opened again for another audio stream. It decided that an HLS ingest whose join batch is in does not wait for the burst.

Current rule: [formats.md › Raw live MPEG-TS and the live join](formats.md#raw-live-mpeg-ts-and-the-live-join).

- A live HLS ingest: the join came 0.6 to 0.9 s after `ready` on every reopen.
- This is the wait before the change, with host patches.

Measured on 2026-12-25 with upstream main after 7.85.0 and the same main with this rule, no host patches: a live HLS ingest of 2 s MPEG-TS segments (H.264, 25 fps), six listed, DVR window 120 s, on the software path. The value is the time from `DVR ring armed` to `live join placed`.

| Device | Opens per build | Before | After |
| --- | --- | --- | --- |
| iPhone SE (2nd generation, iOS 17.5.1) | 4 | 0.62 to 0.69 s | 0.03 to 0.05 s |
| MacBook Pro (M1 Pro, macOS 26.2) | 3 | 0.65 to 0.68 s | 0.09 to 0.10 s |

- Every join took the same place: 4.0 s behind the newest media, 3.0 s of the burst skipped.
- With `liveEdgeCushionSeconds` 6 the join came after 0.20 s instead of 0.70 s, at the same place (6.0 s behind). With 14, more than the playlist lists, both builds waited about 5 s for the ring to hold it. One run each on a MacBook Pro (M5 Pro, macOS 27.2.1).
- No open rebuffered in the 9 to 11 s watched. On the iPhone the clock moved 0.80 s after the load began before the change and 0.30 s after it (the first open of each build: 0.93 and 0.32 s).

### Live join: sealing over the upstream segment

Measured against late-delivering origins: sealing a live join over the whole upstream segment cuts `-12888` errors and stalls, at the cost of a deeper holdback. The seal (the TARGETDURATION the engine serves, which sets the holdback AVPlayer keeps behind the live edge) is bounded by what the join pays for.

Current rule: [api.md › Where a live start's seconds go](api.md#where-a-live-starts-seconds-go).

`.fastZap` carries 1.5 x GOP headroom because a broadcast whose GOPs ran 1.0 to 2.4 s sealed TARGETDURATION 1 on its first three GOPs and then broke `EXTINF <= TD` on every longer one (AE#670).

#### An ingested HLS upstream: sealing over the whole upstream segment (AE#684)

**An ingested HLS upstream seals over the segment it is delivered in, as far as its join pays for it, under either profile.**

The engine re-cuts an upstream segment (at its GOPs under `.fastZap`, at about 4 s under `.standard`). But the window still changes only once per UPSTREAM segment. So what the seal asks for is the longest segment the upstream has served, whole. (`ceil(segment / 1.5)` used to leave the client a patience of exactly one delivery.) The upstream's advertised target duration is still not read.

The seal is bounded three ways:

1. **By the join, which is not deepened for it on an upstream of uniform segment length.** A seal is a holdback of `3 x` itself, and the join there is the three upstream segments it was before. (One more would be one more download before the first picture on every zap, which AE#678 measured and declined.) Their last GOP stays open until the next delivery, so three 6 s segments are 18 s joined and 16 s cut: the seal is 5, the largest value whose holdback that window holds, not 6. Three 10 s segments cut 28 s and seal 9.
2. **By a ceiling.** Segments longer than 10 s (`LiveEdgePolicy.upstreamSegmentSealCeilingSeconds`) are not asked for whole: a 20 s one seals 14, as it did before, because the live-only window is 60 s.
3. **Never under what it was.** Where the old value already covered the segment nothing moves: 2 s segments keep 2 and a 6 s holdback, and `.standard` keeps its 6 on anything up to 6 s.

**Alternating segment lengths.** The one addition to the join is that it is equalised over the PHASES of an upstream whose segment lengths alternate: a tune never loads more than the deepest tune of the same channel already did.

- Before: alternating 6 s and 4 s segments joined four (20 s listed, 18 s cut, seal 6) with a 4 s one newest, and three (16 s listed, 14 s cut, seal 4, as in 7.25.1) with a 6 s one newest. So the same channel behaved differently from one tune to the next.
- Now: the depth is the deepest the coverage rule takes over the tune itself and the tunes one, two, ... segments earlier that its own join still reaches, at most one segment above its own. Both phases join four and seal 6.
- Cost: the three-segment phase (about four tunes in ten on that shape) loads one additional short segment at the join, which the other six already load. 3.47 s to 4.23 s to first picture behind an 8 Mbit/s link, median of five, against 4.27 s in the other phase on either build.
- Shapes whose phases already joined alike keep their join and what it pays: 10 s / 8 s stays at three segments and seals 8 (7 before); 6 s / 6 s / 4 s stays at three and seals 4, unchanged; a shape like 6 s / 5 s keeps a seal that follows the phase (5 in one, 4 in the other), because equalising is about how much a tune loads, not about what it seals.

**What the log says.** The seal line says what was paid (`of which the join pays 5s of 6s (16.000s cut of the 18.000s it listed)`). "The join has no more to give" is a fact the reader states (its join batch is handed over and its consumer is waiting), not arithmetic on EXTINF, which a playlist that rounds its durations up would fail.

**Demuxed audio.** With a demuxed audio rendition the fact is the cutter's rather than one reader's: both join batches handed over and the cutter waiting on either of them. An audio rendition whose segments end a little before the video's runs dry first, and the video reader is then never the one being waited on. Measured with three runs per arm on three listed segments, audio aligned and audio 0.2 s short: first picture 0.18 to 0.21 s against 0.17 to 0.36 s on 7.25.1, TD 5 on 6 s and 9 on 10 s under both profiles.

**A slow join.** A join that is SLOWER than the `.fastZap` grace (a single-connection provider or a slow link) takes the bounded start before the grace is spent, and then seals the full value (6 or 10, not 5 or 9) over a window shorter than its holdback. AVPlayer notes that with a `-16832` warning at the start. Measured one request at a time behind a 4 to 5 Mbit/s link, that start is not worse than 7.25.1's: first picture 5.05 to 6.08 s against 7.05 to 8.26 s, no `-12888` where 7.25.1 drew 1 to 3.

**Net effect on the seal and holdback:**

| Upstream | Before | Now |
| --- | --- | --- |
| uniform 6 s, `.fastZap` | seal 4 (holdback 12 s) | seal 5 (holdback 15 s) |
| uniform 10 s, either profile | seal 7 (21 s) | seal 9 (27 s) |
| alternating 6 s / 4 s, both phases | seal 4 (12 s) | seal 6 (18 s) |
| 3 s segments with 1 s GOPs | seal 2 | unchanged at 2: three joined segments cut 8 s, which pays for no more, so the patience of one delivery this issue is about stays as it is there |

**Costs.**

- **Time to first picture on uniform upstreams** (the join, and with a host that fetches in parallel the time to the first picture) is what it was. Behind an 8 Mbit/s link, three runs per arm: 3.81 to 4.04 s before and 3.80 to 3.85 s after on 6 s segments; 6.15 to 6.36 s and 6.18 to 6.28 s on 10 s ones.
- **A host that allows fewer parallel requests than the join has segments** (`maxConcurrentSourceRequests` of 3 or less) sees its first picture later than before. The gate now waits for the join to be handed over, where it used to serve at 12 s of cut content. One request at a time behind 14 Mbit/s on the mixed shape, three runs per arm: 2.79 to 3.08 s before and 3.27 to 3.28 s after in the four-segment phase; 2.80 to 2.83 s and 3.44 to 3.49 s in the phase that now also loads the extra segment.
- **Standing latency** behind the upstream's edge: 3 s more on uniform 6 s segments, 6 s on alternating 6 s / 4 s and on 10 s ones, 3 s on 10 s / 8 s.

**Measurements.** On loopback against `Scripts/hls-burst-origin.py` (deliveries 3 to 9.3 s apart on 6 s segments), 60 s per run, three runs per arm and row, 7.25.1 against this. First picture is 0.17 to 0.51 s in both arms wherever a row does not say otherwise:

| upstream, profile, segments listed | 7.25.1 | now |
|---|---|---|
| 6 s, `.fastZap`, 3 | TD 4, 1 x `-12888` per run, 2 stalls in 3 runs | TD 5, none |
| 6 s, `.fastZap`, 4 | TD 4, 2 x `-12888` per run, 2 stalls in 3 runs | TD 5, 1 to 2 x `-12888`, no stall |
| 6 s, `.fastZap`, 8 | TD 4, 1 to 3 x `-12888`, 3 stalls in 3 runs | TD 5, 0 to 2 x `-12888`, no stall |
| 10 s, `.fastZap`, 3 / 4 / 8 | TD 7, 1 x `-12888` in 7 of 9 runs, window closed and item rebuilt in 4 of 9 | TD 9, none in 9 of 9 |
| 10 s, `.standard`, 3 / 8 | TD 7, item rebuilt in 6 of 6 runs | TD 9, none in 6 of 6 |
| 6 s, `.standard`, 3 / 8 | TD 6, first picture 6.18 to 6.53 s | unchanged: TD 6, 6.28 to 6.46 s |

**What it does not do:**

- On a 6 s provider `-12888` still comes. Over one 180 s run: 5 of them and a stall before, 3 and no stall after. 7.5 s of patience still loses to a 9 s gap; what changed is the holdback under it. (A join one segment deeper seals 6 and drew none in three such runs; it was measured and not shipped, for the download it costs.)
- `.standard` on 6 s segments still takes about 6.3 s to its first picture, waiting for the next upstream segment, exactly as before. Its seal there is its own `1.5 x cut target` floor, which three joined segments never covered.
- A real outage longer than the holdback's low point stalls under any of these. The capture that started this had 10 of its 110 delivery gaps above 9 s.

### Live join: filling the cushion from the origin's window

Measured: joining deeper into an origin's own window takes the first picture from 2.22 s to 0.20 s on 2 s segments, so the join fills its cushion from that window (6.77.0).

Current rule: [api.md › An HLS source with its own window fills the cushion at the join](api.md#an-hls-source-with-its-own-window-fills-the-cushion-at-the-join).

#### An HLS source with its own window fills the cushion at the join (6.77.0)

**An HLS source with a window of its own fills that cushion at the join rather than in wall clock.**

The ingest used to enter a live playlist three segments behind the edge. Three joined segments finalize only two downstream, because the last one stays open until the next arrives. The cushion wants three, so the gate then waited one upstream segment duration for content the origin was already holding in its window. The join now takes the coverage its own policy always targeted, which on short segments is several times three.

Measured against `hlsfixture --window 8` with `play --live --fast-zap`, three runs per row:

| Channel | First picture before | After |
| --- | --- | --- |
| 2 s segments | **2.22 s** | **0.20 s** |
| 1 s segments | **0.41 to 1.22 s** | **0.18 to 0.20 s** |

The spread is the second half of the finding: before the change, the number depended on where in the upstream segment cycle the tune landed.

- A window at the three-segment floor has nothing deeper to offer and is unchanged. So is a long-segment provider, whose coverage target was already met inside the old bound.
- The deeper entry is not paid back later. Both arms fetch up to the same upstream segment number at the same wall clock, so it is caught up at I/O speed instead of becoming a standing lag behind the live edge.
- It does not touch a source with no playlist at all (raw MPEG-TS over HTTP). There is no window to enter further back into, and the content does not exist yet.

### Live join: the hold after the first serve

Measured on an Apple TV 4K: after a live serve, AVPlayer can hold the first picture still for 1.5 to 2.8 s. `liveJoinStartsImmediately`, on by default since 6.55.0, cuts that tail short.

Current rule: [api.md › The tail after the first serve, and which signal survives it](api.md#the-tail-after-the-first-serve-and-which-signal-survives-it).

#### The tail after the first serve, and which signal survives it

A serve is not motion. After it, AVPlayer can present the first frame, publish `waitingToPlayAtSpecifiedRate` with `AVPlayerWaitingToMinimizeStallsReason`, and hold that frame perfectly still while it decides whether its cushion will sustain playback.

- A host measured 1.5 to 2.8 s of bit-static picture there on 9 of 11 consecutive tunes on an Apple TV 4K, confirmed against an HDMI capture, with the engine's clock advancing throughout (AE#440).
- Nothing on the item shortens it: `preferredForwardBufferDuration` measured inert, because the wait is a rate evaluation and not a buffer target.
- It does not reproduce on a macOS loopback harness in any window geometry. Treat it as a policy of the player on the device, not as something the served playlist can be shaped out of.

Two consequences for a host:

**Key chrome on `$playbackPhase`, not on `state` or `$hasFirstFrameReadyForDisplay`.** Both of those fire before the rate rolls, and honestly so: one is intent and the other is a picture. `playbackPhase` is `.loading` for the whole hold and turns `.playing` on the roll.

**`liveJoinStartsImmediately` cuts the hold short**, once per load, on a live session, over a buffer AVPlayer reports as non-empty and that carries at least 1.5 s ahead of the playhead. It is the other half of the trade `.fastZap` already prices: playback begins on a thinner cushion, so a source that hiccups just after the join rebuffers where it would otherwise have started later and played through. Every later hold in the session keeps AVPlayer's own policy, so a mid-stream rebuffer is untouched.

**It is on by default since 6.55.0**, based on a device A/B. Two runs of ten channel changes on the reported stack, control then lever:

| | control | lever |
|---|---|---|
| press to moving picture, warm | 6.4 / 6.5 / 7.2 s | 4.3 / 4.8 / 5.1 / 5.6 s |
| press to first PICTURE | 3.4-3.9 s | 3.4-3.9 s |
| stalls / dropped frames | 0 / 0 | 0 / 0 |
| cold joins | ~6.5 s | ~6.5 s |

First picture is unchanged, so the lever removes exactly the frozen tail and nothing else. The cold case is untouched, because the guards keep it out of a starved join. Set it `false` to keep AVPlayer's own policy for the join.

**Why a depth and not just the empty flag.** `isPlaybackBufferEmpty` is the precondition `AVPlayer.h` documents, not a measure of safety: one served fragment reads `false` exactly as a four-second cushion does. Sampling the buffer across every hold in the control run above read non-empty with **3.7 to 4.9 s** ahead of the playhead for the hold's whole duration. So the hold on that stack is always AVPlayer waiting on its own rate estimate, never starvation at the edge. That is why cutting it short cost nothing there. It is also why the guard reads the depth: behind the same `false`, a starved join holds a fraction of a second, and starting there would trade a still picture for an immediate stall.

- The depth is the contiguous span ahead of the playhead, so an island past a gap does not count.
- When the floor is not met the engine says so once per load (`leaving the stall-avoidance wait alone (buffer ahead ...s, ...)`), which separates the two mechanisms in a report after the fact.

**And the item has to be able to play (AE#684).** The depth is measured from the item's own `currentTime()`, and before `readyToPlay` that is where the loader began fetching, not where playback will begin. Under an `EXT-X-START` placement (how a rejoin lands a fresh item at the place the session held), AVPlayer fetches from about 6 s below the target first, so the reading is the lookback itself. One device capture shows `buffer ahead 4.00s` from a playhead of 48.00 s on an item placed at 53.908 s, every second of it behind the start, and `playImmediately` 36 ms before the item was ready. It was the one item of five in that capture to be forced, and the one its viewer reported out of sync; that is a correlation, not yet a mechanism.

A hold on an item that cannot play yet is now left alone (`leaving the stall-avoidance wait alone on an item that cannot play yet ...; asked again at readiness`) and decided again when the item becomes ready, from the playhead it really starts on.

### `seekableLiveRange` before it asked the cache

Measured on the loopback harness: a `seekableLiveRange` computed by arithmetic alone over-promised the rewind depth. It now asks the cache.

Current rule: [api.md › The rewind depth a live session really has](api.md#the-rewind-depth-a-live-session-really-has).

`seekableLiveRange` used to be `max(0, edgeTime - dvrWindowSeconds) ... edgeTime`, pure arithmetic that never asked the cache. It over-promised in two regimes:

- **The session's own start.** A session that joined a source already 181 s into its timeline advertised a floor of 0.00 for its whole run; a seek to 0.20 landed at 181.66, the first position ever written. The over-promise is exactly the join offset, so it is small on a source whose timeline starts with the session and large on one that does not.
- **Retention shallower than the window.** With `dvrWindowSeconds: 30` on 1 s segments, the cache kept 24 s, and the advertised bound claimed 30.

### Subtitle offset reach and prefetch cost

Measured with `aetherctl` over HTTP: what a subtitle offset reach and the subtitle prefetch cost in reads from the source.

Current rule: [api.md › Cue retention](api.md#cue-retention).

- **Later-only reach** (`maximumSubtitleAdvanceSeconds = 0`, later range in `maximumSubtitleDelaySeconds`). Measured with `aetherctl` over HTTP on a 70 s, 20 Mbit/s MKV with a PGS set every 3 s, at 48 s: later 60 / earlier 0 kept 16 decoded sets behind the playhead against 6 at a reach of 0, and its prefetch stayed in the landing role (parked after 5 packets), where a reach of 60 read the file to its end a second time (375 MB requested against 215 MB).
- **The forward prefetch (AE#1015).** On a remote MKV or MP4 it downloads the video a second time: a minute of 1080p read 243.6 MB with an embedded SRT selected against 104.5 MB without.
- **The bitmap landing role (AE#1022).** Measured on a 2.7 Mbit/s 1080p MKV over HTTP, four seeks: 168 MB against 87 MB without it, and 299 MB at the default reach.

### A sidecar rendition picked before its file is in (AE#984)

Measured with `aetherctl play --native-hls --sidecar en=<url> --subs en` on macOS against a local VOD origin: fMP4 HLS, 6 s segments, 300 s, the first segment 3 s late (a transcode spinning up), and the sidecar held by the origin.

| Case | Before (`main` at dcbaa3b2) | After |
| --- | --- | --- |
| Picked at load, sidecar 40 s | Nine 404 retries, then the item fails at ~30 s (`-1100` / `-12938`) | Ready at ~3 s, the same as with an instant sidecar; rendition selected at 40.3 s, first cue presented at 41 s |
| Picked at load, sidecar at once | Ready at ~3 s | Ready at ~3 s; selected 0.3 s after the pick |
| Picked at 5 s, sidecar 100 s | Nine 404s; media buffer stops at 198 s; no cue is ever presented in the 150 s run | No 404; buffer fills to 288 s; rendition selected at 99 s, first cue at 101 s |
| Loopback (`--host-calls nativesubs,nativerender@8` on a 60 s MP4), sidecar 25 s | Pre-fill gives up after 15 s with 0 cues; select refused and never retried | Pre-fill waits 16.8 s for the sidecar (59 cues); rendition selected |

golfista's bare-AVPlayer runs on tvOS 27 and macOS 27 match the first and third rows (item failed at 30.3 s; stall at media 114 s with no resume).

A sidecar that takes exactly 120 s sits on `SidecarTextFetch`'s 120 s idle budget. In one run it was cut off, the rendition stayed unselected, and playback carried on with the buffer filling to 300 s.

### What the network service type changes on a socket

Measured 2026-12-24 on macOS 27.2 for AE#1352: one process per row reads a slow response from a server on the same Mac, and `nettop` prints the traffic class of its TCP connection. It decided that `EngineNetwork.networkServiceType` is set on the session configuration only; the current rule is [api.md › Network service type](api.md#network-service-type).

| Set on | Task | Traffic class |
| --- | --- | --- |
| nothing | data task | `BE` |
| session, `.avStreaming` | data task, request left at `.default` | `AV` |
| session, `.avStreaming` | stream task | `AV` |
| request, `.avStreaming` | data task, session left at `.default` | `AV` |
| session, `.background` | data task | `BK` |

So a session's type holds for requests that name none, and for stream tasks, which have no request. The engine itself showed the same: two `aetherctl play` runs of one H.264 MKV over HTTP, side by side, had every source connection at `BE` without the setting and at `AV` with it. This shows the marking of the local socket only. It says nothing about buffering on a busy network.

### Which hosts a proxy configuration takes

Measured 2026-12-05 on macOS 27.2 for AE#1196: a `URLSession` whose configuration carries one `ProxyConfiguration(socksv5Proxy:)` pointing at a SOCKS5 listener on loopback, asked for `http://<host>:<port>/` where the listener connects every request to a local origin. A host name that exists nowhere can then only be answered through the proxy. It decided `EngineNetwork.proxies(host:configurations:)`, which the native remote HLS route reads; the current rule is [api.md › Proxy configurations](api.md#proxy-configurations).

| List | Host asked | Result |
| --- | --- | --- |
| no `matchDomains` | `media.aether-proxy.test` | `CONNECT` with a domain address, name resolved by the proxy |
| no `matchDomains` | `127.0.0.1`, `localhost` | answered directly, nothing at the proxy |
| `matchDomains` `aether-proxy.test` | `aether-proxy.test`, `media.…`, `a.b.…`, `AETHER-PROXY.TEST` | through the proxy |
| same | `xaether-proxy.test`, `other.test` | not sent to the proxy (`NSURLErrorCannotFindHost`, the name does not exist) |
| `matchDomains` `*.aether-proxy.test` or `.aether-proxy.test` | `aether-proxy.test`, `media.aether-proxy.test` | through the proxy, both spellings |
| `matchDomains` `10.9.8.7` | `10.9.8.7` | `CONNECT` with an IPv4 address |
| `excludedDomains` `cdn.aether-proxy.test` | `cdn.…`, `a.cdn.…` | not sent to the proxy |
| same | `media.aether-proxy.test`, `xcdn.aether-proxy.test` | through the proxy |
| `matchDomains` and `excludedDomains` together | `cdn.aether-proxy.test` | not sent to the proxy: the exclusion wins |

The getter of `excludedDomains` does not return what was set, which is why the engine's own check reads `matchDomains` only (same date and system, Xcode 27.1):

| Set | `matchDomains` reads | `excludedDomains` reads |
| --- | --- | --- |
| `matchDomains = ["m.test"]` | `["m.test"]` | `["m.test"]` |
| `excludedDomains = ["x.m.test"]` | `[]` | `[]` |
| both, in either order | `["m.test"]` | `["m.test"]` |

The system still honours the exclusion that was set, as the table above shows.

A `ProxyConfiguration` is a struct, but a copy shares its state with the original:

- `var copy = original; copy.matchDomains = ["copy.test"]` leaves `original.matchDomains` at `["copy.test"]` too, and the same for `allowFailover`.
- A `URLSessionConfiguration` that was given `[original]` reads `["later.test"]` after `copy.matchDomains = ["later.test"]`.

So a host builds a new configuration for a change and sets the list again, rather than editing one it has handed over.

Two more readings from the same listener, taken on 2026-12-04 before the request was filed:

- A stream task (`streamTask(withHostName:port:)`, a hand-written HTTP/1.1 exchange) arrives as the same `CONNECT`, so `HeldSourceConnection` and `PersistentHTTP1Transport` need no case of their own.
- With the proxy's port closed and `allowFailover` left at its default (false), the request fails with `NSURLErrorCannotConnectToHost` and nothing reaches the origin.

### What replaces a slow source connection

Measured 2026-12-31 on macOS 27.3.1 for AE#1504. It decided that the reader moves to a new `URLSession` to get off a slow connection; the current rule is [Source connections](architecture-native.md#source-connections).

**`URLSession.flush` keeps the connection.** Its documentation says later requests use a new one. Two requests one after the other, a `flush` that was waited for, then a third request, with the local port read from the task metrics:

| Protocol | Third request |
| --- | --- |
| HTTP/1.1, loopback server | Same connection, 3 of 3 runs |
| HTTP/2, public server | Same connection, 3 of 3 runs |

**Playback with one slow connection.** `aetherctl play` (debug build) on a 130 s 1080p HEVC MP4 at 72.7 Mbit/s without audio, 90 s per run, one run per cell. A loopback HTTP/1.1 server with keep-alive gives every connection 18 MB/s. The connection that carries the first 32 MB range after 15 s is slow from then on.

| Slow connection | Before | With the rule |
| --- | --- | --- |
| 0.24 MB/s, as in the report | Stalled after 31 s, for the rest of the run | Ended after 20.1 s at 1.9 Mbit/s. Stalled after 31 s, playing again about 4 s later |
| 4 MB/s, a range every 8.4 s | Four stalls, every range on the same connection | No stall. Left behind after one range |

The first row still stalls because this clip had 16 s in hand and the verdict takes 20 s.

**Playback on a link that is simply slow.** Same clip and server, but every range from 268 MB on arrives at 4 MB/s, whichever connection carries it. A replacement cannot help here. One run each:

| | Before | With the rule |
| --- | --- | --- |
| Stalls in 90 s | 4 | 4 |
| Film position after 90 s | 60.87 s | 60.87 s |
| Connections opened | 2 | 3 |

Loopback has no round trip and no TLS, so the extra connection cannot cost anything in this table. The next one has both.

**The same on a real CDN.** `aetherctl play --socks5` on two 4K H.264 films from NASA's public video library (CloudFront over HTTPS, HTTP/2 according to the task metrics). A SOCKS5 relay on loopback slows single connections or all of them. Before and after ran side by side, 70 to 75 s, one run each:

| Case | Before | With the rule |
| --- | --- | --- |
| 42 Mbit/s film, its connection drops to 0.24 MB/s after 15 s | Stalled after 47 s, for the rest of the run | No stall. Left behind 20 s later |
| 42 Mbit/s film, every connection held to 4 MB/s | Three stalls, film at 54.3 s after 70 s | The same three stalls, film at 54.3 s, one connection more |
| 74 Mbit/s film, nothing slowed | No stall | No stall, nothing left behind |

Not measured: an iPhone or Apple TV, and a CDN that limits connections.

### API history notes

Short notes on how an API behaved before its current rule. Each note starts with the API it belongs to; the current rule is that API's section in [api.md](api.md).

- **Software-path escalation.** Before 7.9.0 a native item AVPlayer refused on its merits always ended as `.error`; `escalatesToSoftwarePath = false` restores that.
- **Lapsed credentials.** Before the 401/403 ladder, twelve unproductive reconnects took about 80 s with the same refused header.
- **`autoplay` corrections.** Before AE#464 round 4, a correction of `autoplay` spent a teardown: a visible restart bought for a field the rebuild decides for itself.
- **`preferredDecodePath` on a custom source.** It was briefly in neither group: the reopen picked its host from the backend the session was already on, so a decode-path correction on a custom source was accepted, logged and then ignored.
- **Failed corrections on a custom source.** The custom-source branch used to publish its error and return as if the session had come back, so a correction could report success while the session sat in `.error`. It now throws what the rebuild threw, as the URL branch always has.
- **Before `preferredDecodePath` (#461)** the only levers were:
  - `setForceSoftwarePathForTesting`, which is process-global and so drags every concurrent session on a shared engine
  - presenting a custom `IOReader` whose seek fails, which reaches the software host by costing the source its seeks, its mid-session audio switch, its title switch and `reloadAtCurrentPosition` itself
- **FLAC bridge with no output.** Before AE#641 the FLAC route played silently while reporting `.bridged`.
- **`$activeAudioDecoder` before AE#462** was wrong on the software path, where it was built from the probe's track list and so named a decoder that had refused to open.
- **Cancelling a load.** Before cancellation reached the load's budgets, an unreachable live origin held a cancelled load for about 19 s.
- **`.sourceRefused`.** Before it existed, a refusal and a corrupt file both arrived as "Invalid data found when processing input".
- **`.audioBridgeProducedNoOutput`** used to arrive as `.vodSourceFailed`, which reads as a dead source and ends a fallback ladder.
- **`.storageExhausted`** used to arrive as `.vodSourceFailed` or `.audioBridgeProducedNoOutput`.
- **`.sourceFabricatesRanges`.** Such an origin used to play repeated or shifted audio and video, or arrive as `.vodSourceFailed` / `.softwarePipelineFailed`.
- **`.sourceCertificateRejected` on the native path.** The URL error sits under AVFoundation's own error, where nothing used to look.
- **`supportsCacheBackedStills`.** Before AE#605 it was false on every software session, live included.
- **`panelPresentsDolbyVision` and packaging.** 6.72.0 gave the non-DV branch its `dvcC` back and 6.73.0 its `SUPPLEMENTAL-CODECS`, which is why Profile 5, 8.1 and 8.4 serve byte-identical manifests and segments with or without the assertion.
- **The `-15628` stall.** The `-15628` an HDR10-only panel showed on the DV packaging in May 2026 (AE#4) is a stall rather than an item failure, and it is no longer `panelPresentsDolbyVision`'s to own either: the same packaging reaches such a panel with or without it since 6.72.0 / 6.73.0, and it did not reproduce on tvOS 26.6.
