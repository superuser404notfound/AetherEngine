# Live MPEG-TS discontinuities

A loopback channel and a set of small synthetic clips that put a live MPEG-TS source through the
discontinuities described in [formats.md](../../docs/formats.md#discontinuities-in-a-live-mpeg-ts-source):
the clock restarts or steps, an audio stream is absent from the next program, sound and picture cross a
step apart, media is lost, a connection resumes in the past, the clock wraps. Each one is a scenario with one command, and `run-all.py`
plays them all through `aetherctl` and prints what passed.

Everything here is synthetic: FFmpeg's `testsrc2` pattern, a flat colour and sine tones. Nothing comes
from a real channel.

| File | What it is |
|---|---|
| `run-all.py` | Plays every scenario on both paths, with and without a DVR window, and prints a pass/fail table. |
| `channel.py` | The channel: serves a scenario on `127.0.0.1` at the pace of the clips' own clock. |
| `scenarios.json` | What each scenario sends, how it is played, and the limits a run has to stay within. |
| `make-clips.py` | Generates every clip into `clips/`, which git ignores. `run-all.py` calls it for the ones that are missing. |
| `hls-episodes.py` | A looped channel as live HLS with 10.7 s segments: see [below](#the-same-over-hls). |

## Run everything

```bash
swift build --product aetherctl
python3 Probes/LiveTSDiscontinuities/run-all.py --aetherctl .build/debug/aetherctl
```

One fault is one command:

```bash
python3 Probes/LiveTSDiscontinuities/run-all.py --aetherctl .build/debug/aetherctl --scenario reconnect-replay
```

The first run makes the clips, about 7 MB. That needs an ffmpeg with libx264 and the native AAC encoder
(`brew install ffmpeg`), and `--ffmpeg PATH` names another one.

aetherctl plays out loud, so mute the Mac first. All 24 scenarios take about 35 minutes with the
default two players at a time, and `--parallel 6` about 12. Useful options:

| Option | Meaning |
|---|---|
| `--scenario NAME` | Only that scenario. Repeatable. |
| `--config native` | Only that configuration: `native`, `native-dvr`, `software`, `software-dvr`. Repeatable. |
| `--runs 3` | Runs per cell. The table shows the median and the spread. |
| `--aetherctl main=PATH --aetherctl tip=PATH` | Two builds side by side. The exit code follows the last one. |
| `--markdown` | The table as Markdown. |
| `--evaluate-only` | Reads the logs of an earlier run again, for example after changing a limit. |

The `-dvr` configurations add `--dvr-window 1800 --live-cushion 15`. Every run passes
`--host-calls retune`, so a session that asks for a retune gets one. A build without that host call
prints `HOSTCALL unknown 'retune'` and carries on.

The columns are explained at the top of `run-all.py`. Two of them come from the picture: its background
colour changes once a second and spells the second of the clip, which `run-all.py` reads back from the
frame tap. The inset shows a timestamp and a frame number for the eye.

## One scenario by hand

```bash
python3 Probes/LiveTSDiscontinuities/make-clips.py --missing
python3 Probes/LiveTSDiscontinuities/channel.py --port 9340 &
swift run aetherctl play --live --seconds 46 --audio-stats --frame-tap --sw --dvr-window 1800 --live-cushion 15 \
    'http://127.0.0.1:9340/restart-other-stream-first.ts?run=1&start=18&back=17'
```

A new `run=` value starts the scenario again. The same value joins it where it is by now. `start` is
where the channel is when the run begins, `back` the backlog a new connection gets at once, and
`&burst=10` delivers in bursts 10 s apart.

## The scenarios

Each restart scenario plays the end of program A, sends nothing for 15 s, and then starts program B with
its clock near zero. Play them with `?run=1&start=18&back=17`, the step scenarios with
`?run=1&start=2&back=2`. "Before" is the engine without the fix, "after" with it.

| Scenario | The source | Before: what to look for | After |
|---|---|---|---|
| `restart` | The clock restarts for a new program. Both audio streams carry on. | Native: `live source AXIS RESET detected` and `live pump exited (reason=sourceReplay); starting reopen`. | `live source clock restart on video ... the timeline is rebased in place`, no reopen. |
| `restart-audio-stream-gone` (`--switch-audio 2`) | The new program carries only stream 257, the session plays 258. | Native: the reopen above. Software: no line at all, `alead` falls below zero and stays there. With a DVR window the clock stops for good (`phase=rebuffering`). | Native: `audio follows the source to stream 1`. Software: `live audio stream 2 is absent while others carry on; moving to stream 1 in place`. |
| `restart-first-audio-stream-gone` | The new program carries only stream 258, the session plays 257, the one it opened with. | Software with a DVR window: `DVR eviction recovery` and `live source underrun`, again and again. | `moving to stream 2 in place`, no eviction. |
| `restart-audio-stream-returns` (`--switch-audio 2`) | An ad with its own clock carries only stream 257, and the program behind it has both streams again. The session plays 258. | As above, and with a DVR window the clock stops for good. | The session moves to stream 257 for the ad and goes back: `the chosen stream delivers again`, or `the chosen live audio stream delivers again`. |
| `audio-stream-pauses` (`--switch-audio 2`) | Stream 258 pauses for 8 s with no step of the clock. | A control: the session stays on its track. | The same. |
| `restart-new-audio-stream` | The new program's sound is on stream 259, which was not there at the open. | Native: the reopen, and no sound after it. Software: `alead` falls below zero and stays there. | Native: `audio follows the source to stream 3`. Software: `the live source added audio stream 3 after the open` and `moving to stream 3 in place`. |
| `restart-new-audio-format` | The same, and that sound is AC-3 where the old one was AAC. Play it with `?run=1&start=26&back=17`. | Native: the picture stands from the restart to the end of the run. Software: as above. | Native: `requesting host retune`. The first fresh connection still starts in the old program, so the sound is back after the second request, 25 s later. Software: `moving to stream 3 in place`. |
| `restart-sound-ends-early` | The old program's sound ends 1.3 s before its picture. | Software: the two `PTS discontinuity` lines end on offsets 1.3 s apart, and the audio line has no `(adopted from the other stream)`. | Both lines end on the same offset. |
| `restart-sound-starts-2s-late`, `-10s-late` | The new program's sound starts after its picture. | Software: the offsets are 2.8 s and 10.8 s apart. Native: the reopen. | The same offset, and on the native path one `newShift` in the `video timeline rebase` and `audio timeline rebase` lines. |
| `restart-other-stream-first` | Stream 258, which the session only stores, arrives first in the new program. | Software with a DVR window: `DVR eviction recovery`, `live source underrun`. | None, and a `PTS discontinuity #n (reader, stored audio 2)` line. |
| `restart-take-back` | libavformat lifts the restart by one 33-bit wrap and takes that back 5 s into the new program: a step of -95443.7 s. | Software with a DVR window: `DVR eviction recovery` after the second pair of `PTS discontinuity` lines. | None. |
| `restart-take-back-in-bursts` | The same from a source that delivers in bursts 10 s apart. Play it with `&burst=10`. | Software with a DVR window: buffers until the run ends. Native: the reopen. | Plays through. |
| `restart-replay` | The source restarts its clock and sends program A again, from a little before the place where the session joined. | `live source AXIS RESET detected`, reopen. | The same, two or three keyframes later. This one has to keep failing over: the source really repeats itself. |
| `reconnect-replay` | The connection ends and the next one starts 11 s in the past with the same packets. The sound is MPEG-1 Layer II. | Native: `video timeline rebase (live): jumpTicks=-`, and those seconds are shown twice. | `live source overlap resolved: removed`. |
| `step-forward-5s` | The clock steps 5 s ahead in the middle of a program, no flag, nothing missing. | Native: five `FRAMETAP n=0` lines, picture and sound stand still for 5 s. | `live source clock jumps 5.04s ahead in both streams`. |
| `step-back-5s` | The clock steps 5 s back, the program carries on. | Software: `[Renderer] frame at ... arrived after ... dropped`, 5 s of program skipped. | A pair of `PTS discontinuity` lines with `delta=-5`. |
| `step-back-8s-same-sound` | The clock steps back by 376 audio frames under a steady tone. | Software: the session stops (`phase=rebuffering`) until the run ends. | Plays through. |
| `loss-3s` | Three seconds of every stream are lost. | Native: the hole is played as 3 s of standstill, then the picture waits for the next keyframe. | The hole is closed. The wait for the keyframe stays: those pictures cannot be decoded. |
| `reconnect-into-old-program` | The connection ends 8 s after the clock restarted, and the next one starts 17 s in the past, in the old program. | The end of program A and the start of program B play again. Software: a second pair of `PTS discontinuity` lines each way. Native: the reopen. | `[LiveReplay] the new connection resumed in the program before the last clock restart: dropped`. |
| `loss-one-packet`, `loss-half-second`, `pmt-version` | One packet of the picture lost, half a second of everything lost, a new PMT version with the same content. | Controls: plays on. | The same. |
| `wrap` | The session opens about 14 s before the 33-bit wrap, on negative timestamps. | Software without a DVR window: `[AudioOutput] seekClock to=0.000`, `audio lead exhausted`, the picture races. | `clock re-anchored to first sample: anchor=-` and normal speed. |

## The same over HLS

```bash
python3 Probes/LiveTSDiscontinuities/hls-episodes.py --aetherctl .build/debug/aetherctl
```

An HLS source announces the restart with `EXT-X-DISCONTINUITY`, so it was never taken for a replay. But libavformat
takes its wrap correction back in the middle of a segment, and with one keyframe every 10.7 s that ended the session:
`no-cut stall`, `pump finished: reason=segmentStall`. The sound was also placed on each step instead of where it belongs,
62 ms to 3 s ahead of the picture in these clips. After: the run ends by `stopRequested`, and `newShift` is the same in
the `video timeline rebase` and the `audio timeline rebase` line of each step.

## Longer runs

On a real channel libavformat takes its wrap correction back minutes after the restart, not seconds.
`make-clips.py --long` adds a 40 s program A and a 124 s program B for that. Put them into a scenario of
your own in `scenarios.json`: with a session that opens at a clock near 1345 s the correction ends about
21 minutes into the new program, so that one needs a program B that long (`PROGRAMS` in `make-clips.py`).

## Regenerating the clips

```bash
python3 Probes/LiveTSDiscontinuities/make-clips.py --ffmpeg /opt/homebrew/bin/ffmpeg
```

Makes all of them again. Another ffmpeg build writes other bytes with the same structure.
