#!/usr/bin/env python3
"""Play every discontinuity scenario through aetherctl and say which ones pass.

    python3 run-all.py --aetherctl .build/debug/aetherctl
    python3 run-all.py --aetherctl main=/path/to/main/aetherctl --aetherctl tip=.build/debug/aetherctl \\
                       --runs 3 --markdown > evidence.md

It starts `channel.py` on a loopback port, plays each scenario on both playback paths, with and without a
DVR window, reads the numbers below out of aetherctl's log and holds them against the scenario's limits in
`scenarios.json`. The exit code is 0 when every run of the LAST build named passes.

aetherctl plays out loud. Mute the Mac first.

What is measured, per run:

    reopen    times the native pump ended and the source was opened again (`starting reopen`, `AXIS RESET`)
    retune    times the engine asked the host for a fresh session (`liveSourceReset`)
    evict     `DVR eviction recovery` lines
    underrun  `live source underrun` lines
    stalled   seconds the session was not playing, after it first played
    frozen    seconds without a new picture, from the frame tap (20 samples a second)
    skipped   seconds of program jumped over, from the picture's colour code against the run's clock
    twice     seconds of program shown a second time, the same way
    silent    seconds without sound. Native: segments cut without sound, and holes between the sound of
              one segment and the next. Software: seconds in which nothing was queued ahead of the clock.
    av_ms     how far sound and picture were moved apart at the last clock step, in ms (software: the
              fold offsets; native: the rebase shifts, and the jumps of a bridge, which moves its own
              timeline). Sound a bridge is fed twice does not show here; the unit tests cover that.
    track     the audio stream the session's sound comes from at the end
"""
import argparse
import json
import os
import re
import socket
import statistics
import subprocess
import sys
import threading
import time

HERE = os.path.dirname(os.path.abspath(__file__))
WRAP_TICKS = 1 << 33
CONFIGS = {
    "native": [],
    "native-dvr": ["--dvr-window", "1800", "--live-cushion", "15"],
    "software": ["--sw"],
    "software-dvr": ["--sw", "--dvr-window", "1800", "--live-cushion", "15"],
}
NUMBERS = ["reopen", "retune", "evict", "underrun", "stalled", "frozen", "skipped", "twice", "silent", "av_ms"]

TICK = re.compile(r"^\s*t=(\d+) state=(\S+) phase=(\S+) cur=(-?[\d.]+)")
ALEAD = re.compile(r"alead=(-?[\d.]+)")
ABUFS = re.compile(r"abufs=(\d+)")
AGAP = re.compile(r"AGAP #\d+ .*gap=\+([\d.]+)ms")
TAP = re.compile(r"FRAMETAP n=(\d+) total=\d+(?: \S+ rgb=(\d+)/(\d+)/(\d+))?")
SEGMENT = re.compile(r"live seg-\d+ finalized: start=([\d.]+)s dur=([\d.]+)s sound=(none|(-?[\d.]+)\.\.(-?[\d.]+)s)")
FOLD = re.compile(r"PTS discontinuity #\d+ \(\w+, ([^)]+)\): .*offset=(-?[\d.]+)s")
VIDEO_REBASE = re.compile(r"video timeline rebase.*newShift=(-?\d+)")
AUDIO_REBASE = re.compile(r"audio timeline rebase.*newShift=(-?\d+)|audio rebase corrected to video-derived shift: old=-?\d+ new=(-?\d+)")
BRIDGE_JUMP = re.compile(r"\[AudioBridge\] live timeline jump: \+([\d.]+)s")
FOLLOW = re.compile(r"audio follows the source to stream (\d+)|moving to stream (\d+) in place")
ACTIVE = re.compile(r"^audio tracks: .* active=(\d+)")


def colour_code(red, green, blue):
    """The second a picture of `make-clips.py` shows: three base-5 digits, read through the counter inset,
    which covers 16% of the frame and pulls every level towards its own mean."""
    def digit(value):
        return max(0, min(4, round((value - 40) / 42.0)))
    return digit(red) + 5 * digit(green) + 25 * digit(blue)


def measure(path, picked_track):
    m = dict.fromkeys(NUMBERS, 0.0)
    ticks, taps, sound, alead, abufs = [], [], [], [], []
    offsets, shifts = {}, {}
    track = str(picked_track)
    software = False
    finished = False
    chopped = 0.0
    jumped = 0.0
    for line in open(path, errors="replace"):
        found = AGAP.search(line)
        if found and 50 < float(found.group(1)) < 1000:
            chopped += float(found.group(1)) / 1000
        if "dispatch: codec=" in line:
            software = "native" not in line
        if "DVR eviction recovery" in line:
            m["evict"] += 1
        elif "starting reopen" in line or "AXIS RESET detected" in line:
            m["reopen"] += 1
        elif "publishing liveSourceReset" in line:
            m["retune"] += 1
        elif "live source underrun" in line:
            m["underrun"] += 1
        elif line.startswith("VERDICT:"):
            finished = True
        found = FOLLOW.search(line)
        if found:
            track = found.group(1) or found.group(2)
        # The native path reports the stream its track follows and leaves the host's pick as it is.
        found = ACTIVE.match(line) if software else None
        if found:
            track = found.group(1)
        found = FOLD.search(line)
        if found:
            offsets[found.group(1)] = float(found.group(2))
            continue
        found = VIDEO_REBASE.search(line)
        if found:
            shifts["video"] = int(found.group(1))
            continue
        found = AUDIO_REBASE.search(line)
        if found:
            shifts["audio"] = int(found.group(1) or found.group(2))
            continue
        if "[AudioBridge] init:" in line:
            # A new session with a bridge of its own.
            shifts, jumped = {}, 0.0
        found = BRIDGE_JUMP.search(line)
        if found:
            jumped += float(found.group(1))
            continue
        found = SEGMENT.search(line)
        if found:
            sound.append((float(found.group(2)), None if found.group(3) == "none" else (float(found.group(4)), float(found.group(5)))))
            continue
        found = TAP.search(line)
        if found:
            code = colour_code(*(int(found.group(k)) for k in (2, 3, 4))) if found.group(2) else None
            taps.append((int(found.group(1)), code))
            continue
        found = TICK.match(line)
        if found:
            ticks.append(found.group(3))
            lead = ALEAD.search(line)
            alead.append(float(lead.group(1)) if lead else None)
            queued = ABUFS.search(line)
            abufs.append(int(queued.group(1)) if queued else None)
    if not finished:
        return None
    started = next((i for i, phase in enumerate(ticks) if phase == "playing"), None)
    if started is not None:
        m["stalled"] = sum(1 for phase in ticks[started:] if phase != "playing")
        if software:
            m["silent"] = sum(1 for phase, lead in zip(ticks[started:], alead[started:])
                              if phase == "playing" and lead is not None and lead <= 0)
            # Sound queued seconds further ahead with next to no buffers in between is a hole that plays as silence,
            # unless the queue is thrown away before the clock gets there (a switch of the track).
            for k in range(started + 2, len(ticks)):
                before, after = alead[k - 1], alead[k]
                if None in (before, after, abufs[k], abufs[k - 1]) or before <= 0:
                    continue
                grown = after - before
                if grown <= 2 or abufs[k] - abufs[k - 1] >= 15 * grown:
                    continue
                queue = [lead for lead in alead[k:k + int(before) + 2] if lead is not None]
                if not any(earlier - later > 3 for earlier, later in zip(queue, queue[1:])):
                    m["silent"] += grown
    if software:
        # Many short holes: frames of the track are dropped.
        m["silent"] = max(m["silent"], chopped)
    if not software:
        previous_end = None
        for duration, span in sound:
            if span is None:
                m["silent"] += duration
                continue
            if previous_end is not None and span[0] - previous_end > 0.2:
                m["silent"] += span[0] - previous_end
            previous_end = span[1]
    first = next((i for i, tap in enumerate(taps) if tap[0] > 0), None)
    if first is not None:
        body = taps[first:-1]
        m["frozen"] = sum(max(0, 20 - n) for n, _ in body) / 20.0
        last_index = last_code = None
        for index, (n, code) in enumerate(body):
            if n == 0 or code is None:
                continue
            # A damaged picture shows a colour of its own. The pictures around it still count on with the clock.
            following = next((c for _, c in body[index + 1:index + 2] if c is not None), None)
            if last_code is not None and following is not None and index - last_index == 1 \
                    and 0 <= following - last_code <= 8 and not last_code <= code <= following:
                continue
            # Inside one program the picture's second runs with the clock. Programs count from 0 and from 50.
            if last_code is not None and (code >= 50) == (last_code >= 50):
                ahead = (code - last_code) - (index - last_index)
                if ahead >= 2:
                    m["skipped"] += ahead
            # Program B counts from 50, so a step back into program A is a repeat too, as long as A was.
            if last_code is not None and code < last_code:
                m["twice"] += last_code - code if (code >= 50) == (last_code >= 50) else 22
            last_index, last_code = index, code
    if software:
        audio = offsets.get("audio", next((v for k, v in reversed(list(offsets.items())) if k.startswith("stored audio")), None))
        if "video" in offsets and audio is not None:
            # A stream that first appears behind the restart is not lifted by the 33-bit wrap.
            apart = abs(offsets["video"] - audio) % (WRAP_TICKS / 90000.0)
            m["av_ms"] = min(apart, WRAP_TICKS / 90000.0 - apart) * 1000
    elif "video" in shifts and "audio" in shifts:
        apart = abs(shifts["audio"] - shifts["video"] - round(jumped * 90000)) % WRAP_TICKS
        m["av_ms"] = min(apart, WRAP_TICKS - apart) / 90.0
    m["track"] = track
    return m


def failures(m, limits):
    out = []
    for key, limit in limits.items():
        if key == "track":
            if m["track"] != str(limit):
                out.append("track %s, wanted %s" % (m["track"], limit))
        elif isinstance(limit, dict):
            if m[key] < limit.get("min", m[key]):
                out.append("%s %g < %g" % (key, m[key], limit["min"]))
            if m[key] > limit.get("max", m[key]):
                out.append("%s %g > %g" % (key, m[key], limit["max"]))
        elif m[key] > limit:
            out.append("%s %g > %g" % (key, m[key], limit))
    return out


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def spread(values):
    values = sorted(values)
    middle = statistics.median(values)
    text = "%g" % round(middle, 1)
    return text if values[0] == values[-1] else "%s (%g..%g)" % (text, round(values[0], 1), round(values[-1], 1))


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--aetherctl", action="append", required=True, metavar="[LABEL=]PATH",
                        help="an aetherctl binary; give it twice to compare two builds")
    parser.add_argument("--scenario", action="append", help="only these scenarios (default: all)")
    parser.add_argument("--config", action="append", choices=list(CONFIGS), help="only these configurations")
    parser.add_argument("--runs", type=int, default=1, help="runs per cell")
    parser.add_argument("--parallel", type=int, default=2, choices=range(1, 7), metavar="1..6", help="players at a time")
    parser.add_argument("--port", type=int, default=0, help="loopback port of the channel (default: a free one)")
    parser.add_argument("--logs", default=os.path.join(HERE, "logs"), help="where the aetherctl logs go")
    parser.add_argument("--ffmpeg", default="ffmpeg", help="makes the clips on the first run; needs libx264")
    parser.add_argument("--markdown", action="store_true", help="print a Markdown table")
    parser.add_argument("--evaluate-only", action="store_true",
                        help="play nothing: read the logs of an earlier run with the same arguments again")
    args = parser.parse_args()

    builds = []
    for value in args.aetherctl:
        label, _, path = value.rpartition("=")
        builds.append((label or os.path.basename(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(path))))) or "build",
                       os.path.abspath(os.path.expanduser(path))))
    spec = json.load(open(os.path.join(HERE, "scenarios.json")))
    scenarios = {name: s for name, s in spec["scenarios"].items() if not args.scenario or name in args.scenario}
    if args.scenario and len(scenarios) != len(set(args.scenario)):
        sys.exit("unknown scenario; have: " + ", ".join(spec["scenarios"]))
    configs = args.config or list(CONFIGS)

    if args.evaluate_only:
        args.parallel = 0
    if not args.evaluate_only:
        make = subprocess.run([sys.executable, os.path.join(HERE, "make-clips.py"), "--missing", "--ffmpeg", args.ffmpeg],
                              stdout=subprocess.DEVNULL)
        if make.returncode:
            sys.exit("the clips could not be made: this needs an ffmpeg with libx264, see --ffmpeg")
    port = args.port or free_port()
    os.makedirs(args.logs, exist_ok=True)
    channel = subprocess.Popen([sys.executable, "-u", os.path.join(HERE, "channel.py"), "--port", str(port)],
                               stdout=open(os.path.join(args.logs, "channel.log"), "w"), stderr=subprocess.STDOUT)
    for _ in range(50):
        try:
            socket.create_connection(("127.0.0.1", port), timeout=0.2).close()
            break
        except OSError:
            time.sleep(0.1)
    else:
        sys.exit("the channel did not start, see %s" % os.path.join(args.logs, "channel.log"))

    jobs = []
    stamp = "%x" % int(time.time())
    for name, scenario in scenarios.items():
        play = scenario["play"]
        for config in configs:
            if config in scenario.get("skip", []):
                continue
            for label, binary in builds:
                for run in range(args.runs):
                    run_id = "%s-%s-%s-%s-%d" % (stamp, label, name, config, run)
                    url = "http://127.0.0.1:%d/%s.ts?run=%s%s" % (port, name, run_id, "&" + play["query"] if play.get("query") else "")
                    seconds = play["seconds"][config] if isinstance(play["seconds"], dict) else play["seconds"]
                    cmd = [binary, "play", "--live", "--seconds", str(seconds), "--audio-stats", "--frame-tap"]
                    cmd += CONFIGS[config]
                    if play.get("track", 1) != 1:
                        cmd += ["--switch-audio", str(play["track"])]
                    cmd += ["--host-calls", "retune", url]
                    log = os.path.join(args.logs, "%s_%s_%s_%d.log" % (label, name, config, run))
                    jobs.append(dict(scenario=name, config=config, label=label, run=run, cmd=cmd, log=log,
                                     track=play.get("track", 1)))

    lock = threading.Lock()
    pending = list(jobs)

    def worker():
        while True:
            with lock:
                if not pending:
                    return
                job = pending.pop(0)
            with open(job["log"], "w") as out:
                out.write("# %s\n" % " ".join(["aetherctl"] + job["cmd"][1:]))
                out.flush()
                subprocess.run(job["cmd"], stdout=out, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
            time.sleep(0.3)

    threads = [threading.Thread(target=worker) for _ in range(args.parallel)]
    try:
        for thread in threads:
            thread.start()
            time.sleep(0.4)
        for thread in threads:
            thread.join()
    finally:
        channel.terminate()

    cells = {}
    for job in jobs:
        m = measure(job["log"], job["track"])
        limits = dict(scenarios[job["scenario"]]["limits"].get("all", {}))
        limits.update(scenarios[job["scenario"]]["limits"].get(job["config"], {}))
        cells.setdefault((job["scenario"], job["config"], job["label"]), []).append(
            (m, ["did not finish"] if m is None else failures(m, limits)))

    failed_last = False
    separator = " | " if args.markdown else "  "
    header = ["scenario", "configuration", "build", "result"] + NUMBERS + ["track", "over the limit"]
    rows = []
    for (name, config, label), runs in cells.items():
        measured = [m for m, _ in runs if m is not None]
        passed = sum(1 for _, why in runs if not why)
        result = "PASS" if passed == len(runs) else "FAIL" if passed == 0 else "FAIL %d of %d" % (len(runs) - passed, len(runs))
        if label == builds[-1][0] and passed != len(runs):
            failed_last = True
        numbers = [spread([m[key] for m in measured]) if measured else "-" for key in NUMBERS]
        tracks = "/".join(sorted({m["track"] for m in measured})) if measured else "-"
        why = "; ".join(sorted({w for _, reasons in runs for w in reasons}))
        rows.append([name, config, label, result] + numbers + [tracks, why])
    if args.markdown:
        print("Runs per cell: %d. A number is the median, with the lowest and highest in brackets when they differ.\n" % args.runs)
        print("| " + " | ".join(header) + " |")
        print("|" + "---|" * len(header))
        for row in rows:
            print("| " + " | ".join(row) + " |")
    else:
        widths = [max(len(str(r[i])) for r in rows + [header]) for i in range(len(header))]
        for row in [header] + rows:
            print(separator.join(str(v).ljust(w) for v, w in zip(row, widths)).rstrip())
    return 1 if failed_last else 0


if __name__ == "__main__":
    sys.exit(main())
