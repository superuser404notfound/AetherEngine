#!/usr/bin/env python3
"""Two episodes of a looped channel as live HLS with long segments, played on the native path.

Every segment is 10.7 s with one keyframe. The second episode starts its clock again near zero behind an
EXT-X-DISCONTINUITY. Some 48 s later libavformat takes its 33-bit wrap correction back, in the middle of a
segment and with no tag. A run fails when the session ends there, or when the sound does not keep its place next
to the picture across the two steps. `own-clock` is an ad creative whose sound is stamped 5 s ahead of the picture
it plays with. That sound has to be placed on the seam, so it moves by those 5 s.

    python3 hls-episodes.py --aetherctl .build/debug/aetherctl
    python3 hls-episodes.py --aetherctl main=PATH --aetherctl tip=PATH --runs 3

Needs an ffmpeg with libx264 for the clips, which go to clips/hls. A run takes two and a half minutes
and plays out loud. All runs go at once.
"""
import argparse
import os
import re
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
CLIPS = os.path.join(HERE, "clips", "hls")
SEGMENT_SECONDS = 10.7
# name: (seconds, first timestamp, how much later the sound starts than the picture)
EPISODES = {"old": (32.1, 107.9, 0.0), "new": (96.4, 0.0, 0.0), "new-late": (96.4, 0.0, 0.3), "new-later": (96.4, 0.0, 3.0)}
EPISODES["own-clock"] = (96.4, 0.0, 0.0)
# name: how far the sound moves against the picture at a step, in ms
VARIANTS = {"new": 0, "new-late": 0, "new-later": 0, "own-clock": 5000}
AUDIO_PID = 257
MAXIMUM_OFFSET_MS = 5
# Snapped onto the seam, sound is off by where its first packet lies.
MAXIMUM_SNAP_MS = 150
MINIMUM_SEGMENTS = 12
REBASE = re.compile(r"(video|audio) timeline rebase \(live\):.*?newShift=(-?\d+)")
CORRECTED = re.compile(r"audio rebase corrected to video-derived shift: old=-?\d+ new=(-?\d+)")


def segments(name):
    return sorted(os.path.join(CLIPS, f) for f in os.listdir(CLIPS) if re.fullmatch(re.escape(name) + r"_\d+\.ts", f))


def stamp_sound_ahead(path, seconds):
    """Adds `seconds` to every timestamp of the sound and leaves the packets where they are."""
    data = bytearray(open(path, "rb").read())
    for i in range(0, len(data), 188):
        if not data[i + 1] & 0x40 or (data[i + 1] & 0x1F) << 8 | data[i + 2] != AUDIO_PID:
            continue
        p = i + 4 + (1 + data[i + 4] if data[i + 3] & 0x20 else 0) + 9
        pts = (data[p] >> 1 & 7) << 30 | data[p + 1] << 22 | (data[p + 2] >> 1) << 15 | data[p + 3] << 7 | data[p + 4] >> 1
        pts += int(seconds * 90000)
        data[p:p + 5] = bytes([data[p] & 0xF1 | pts >> 29 & 0x0E, pts >> 22 & 0xFF, pts >> 14 & 0xFE | 1, pts >> 7 & 0xFF, pts << 1 & 0xFE | 1])
    open(path, "wb").write(data)


def make_clips(ffmpeg):
    os.makedirs(CLIPS, exist_ok=True)
    for name, (seconds, start, delay) in EPISODES.items():
        if segments(name):
            continue
        subprocess.run([ffmpeg, "-v", "error", "-f", "lavfi", "-i", "testsrc2=s=320x180:r=24000/1001",
                        "-itsoffset", str(delay), "-f", "lavfi", "-i", "sine=f=440:r=48000", "-t", str(seconds),
                        "-map", "0:v", "-map", "1:a", "-c:v", "libx264", "-preset", "veryfast", "-bf", "2",
                        "-g", "257", "-keyint_min", "257", "-sc_threshold", "0", "-c:a", "aac", "-b:a", "64k",
                        "-f", "segment", "-segment_time", str(SEGMENT_SECONDS), "-segment_format", "mpegts",
                        "-initial_offset", str(start), os.path.join(CLIPS, name + "_%03d.ts")], check=True)
        if name == "own-clock":
            for path in segments(name):
                stamp_sound_ahead(path, 5)


def measure(log):
    """The segments cut, why the pump ended, and how far the sound moved against the picture at each step."""
    cut, reason, video, offsets = 0, "", None, []
    with open(log, errors="replace") as lines:
        for line in lines:
            cut += bool(re.search(r"live seg-\d+ finalized", line))
            ended = re.search(r"pump finished: reason=(\w+)", line)
            reason = ended.group(1) if ended and not reason else reason
            found = REBASE.search(line)
            if found and found.group(1) == "video":
                video = int(found.group(2))
            elif found and video is not None:
                offsets.append((int(found.group(2)) - video) / 90)
            corrected = CORRECTED.search(line)
            if corrected and video is not None and offsets:
                offsets[-1] = (int(corrected.group(1)) - video) / 90
    # The last picture and the first sound of a stream can be lifted by the 33-bit wrap or not.
    wrap = (1 << 33) / 90
    return cut, reason, [min(o % wrap, o % wrap - wrap, key=abs) for o in offsets]


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--aetherctl", action="append", required=True, metavar="[NAME=]PATH")
    parser.add_argument("--runs", type=int, default=1)
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--logs", default=os.path.join(CLIPS, "logs"))
    options = parser.parse_args()
    make_clips(options.ffmpeg)
    os.makedirs(options.logs, exist_ok=True)
    builds = [b.split("=", 1) if "=" in b else ["build", b] for b in options.aetherctl]
    failed = {}
    print("%-10s %-8s %-4s %-6s %-9s %-15s %s" % ("episode", "build", "run", "result", "segments", "ended by", "sound early by, ms"))
    for run in range(options.runs):
        playing = []
        for variant in VARIANTS:
            for name, path in builds:
                log = os.path.join(options.logs, "%s_%s_%d.log" % (name, variant, run))
                with open(log, "w") as out:
                    playing.append((variant, name, log, subprocess.Popen(
                        [path, "hlslive", "--segments", ",".join(segments("old") + segments(variant)),
                         "--disc", str(len(segments("old"))), "--segment-seconds", "11", "--seconds", "125"],
                        stdout=out, stderr=subprocess.STDOUT)))
        for variant, name, log, process in playing:
            process.wait()
            cut, reason, offsets = measure(log)
            passed = (process.returncode == 0 and cut >= MINIMUM_SEGMENTS and reason in ("", "stopRequested")
                      and len(offsets) >= 2 and all(abs(o - VARIANTS[variant]) <= (MAXIMUM_SNAP_MS if VARIANTS[variant] else MAXIMUM_OFFSET_MS)
                                                for o in offsets[:1 if VARIANTS[variant] else None]))
            failed[name] = failed.get(name, 0) + (not passed)
            print("%-10s %-8s %-4d %-6s %-9d %-15s %s" % (variant, name, run, "PASS" if passed else "FAIL", cut, reason,
                                                         " ".join("%.0f" % o for o in offsets)), flush=True)
    return 1 if failed[builds[-1][0]] else 0


if __name__ == "__main__":
    sys.exit(main())
