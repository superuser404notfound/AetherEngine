#!/usr/bin/env python3
"""A live MPEG-TS channel on the loopback interface, built from the clips of this folder.

    python3 channel.py [--port 9340] [--clips clips ...] [--scenarios scenarios.json]

    GET /<scenario>.ts?run=<id>[&start=S][&back=S][&burst=S]

The channel runs on the wall clock, like a real one. The first request of a (scenario, run) pair starts
its timeline at `start` seconds, and every later connection of that run joins where the channel is by
then. A server that started the clip over on each connection would manufacture a replay no channel sends.

A scenario lists what the channel sends, in order:

    ["clip", NAME]                    NAME.ts at the pace of its own clock (PCR)
    ["clip", NAME, {"lost": true}]    the same, and a hole in the clip's clock takes its time: the media
                                      was lost on the way, so nothing arrived meanwhile
    ["pause", SECONDS]                nothing is sent and the connection stays open

A step of a clip's clock takes no time, forward or back, and neither does its 33-bit wrap: the program
carries on. The program does not stop for a pause either: what follows it started when the pause did, so
its first SECONDS arrive in one piece when the pause ends, the way an origin catches up.

`cuts` closes the connection at those seconds of the timeline, and `backs` says how many seconds of
program before "now" the first, second, ... reconnect gets at once (default 0): a connection that is
replaced and resumes in the past. `back` in the URL is the backlog an origin sends every new client,
used where the scenario names no `backs`. `burst` delivers the bytes in bursts that many seconds apart.

It listens on 127.0.0.1 only. The response has no length and stays open after the last item.
"""
import argparse
import bisect
import json
import os
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, urlsplit

PKT = 188
TICK = 0.1
# The longest step between two PCRs that is still the clock running. Anything else is a step of the clock.
LONGEST_RUNNING_STEP = 1.0


def pid_of(buf, i):
    return ((buf[i + 1] & 0x1F) << 8) | buf[i + 2]


def is_keyframe_start(buf, i):
    """A packet that starts a PES and has the random access indicator set."""
    return (buf[i] == 0x47 and buf[i + 1] & 0x40 and buf[i + 3] & 0x20
            and buf[i + 4] > 0 and buf[i + 5] & 0x40)


def last_keyframe_before(buf, limit):
    """Offset of the last keyframe start at or before `limit`, moved back to the PAT in front of it when
    one is near. 0 when there is none."""
    i = min(limit, len(buf) - PKT) // PKT * PKT
    while i >= 0:
        if is_keyframe_start(buf, i):
            j = i
            while j >= max(0, i - 400 * PKT):
                if buf[j] == 0x47 and pid_of(buf, j) == 0:
                    return j
                j -= PKT
            return i
        i -= PKT
    return 0


class Clip:
    """A clip held in memory, with the time each byte is due by its PCR."""

    def __init__(self, path, lost_media_takes_time=False):
        self.name = os.path.basename(path)
        self.data = open(path, "rb").read()
        self.times = []
        self.offsets = []
        pcr_pid = last = None
        due = 0.0
        b = self.data
        for i in range(0, len(b) - PKT + 1, PKT):
            if b[i] != 0x47 or not (b[i + 3] & 0x20) or b[i + 4] < 7 or not (b[i + 5] & 0x10):
                continue
            pid = pid_of(b, i)
            if pcr_pid is None:
                pcr_pid = pid
            if pid != pcr_pid:
                continue
            seconds = ((b[i + 6] << 25) | (b[i + 7] << 17) | (b[i + 8] << 9) | (b[i + 9] << 1) | (b[i + 10] >> 7)) / 90000.0
            if last is not None:
                step = seconds - last
                if 0 <= step < LONGEST_RUNNING_STEP or (step > 0 and lost_media_takes_time):
                    due += step
            last = seconds
            self.times.append(due)
            self.offsets.append(i)
        self.duration = (self.times[-1] if self.times else 0.0) + 0.05

    def due(self, seconds):
        """Bytes of this clip that are due `seconds` into it."""
        if seconds >= self.duration:
            return len(self.data)
        return self.offsets[bisect.bisect_right(self.times, seconds) - 1] if self.times else 0

    def join(self, seconds):
        return last_keyframe_before(self.data, self.due(seconds))


class Channel:
    def __init__(self, spec, clip):
        self.spans = []   # (start, end, clip or None, nothing of it is sent before)
        t = hold = 0.0
        for item in spec["items"]:
            if item[0] == "pause":
                self.spans.append((t, t, None, t))
                hold = t + float(item[1])
            else:
                source = clip(item[1], bool(item[2].get("lost")) if len(item) > 2 else False)
                self.spans.append((t, t + source.duration, source, hold))
                t += source.duration
        self.end = t
        self.cuts = [float(c) for c in spec.get("cuts", [])]
        self.backs = [float(b) for b in spec.get("backs", [])]

    def back(self, t, seconds):
        """The timeline position `seconds` of program before `t`. Pauses hold no program."""
        for start, end, source, _ in reversed(self.spans):
            if start >= t:
                continue
            if source is None:
                t = min(t, start)
                continue
            take = min(seconds, min(t, end) - start)
            t = min(t, end) - take
            seconds -= take
            if seconds <= 0:
                break
        return max(0.0, t)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    server_version = "channel"

    def log_message(self, *args):
        pass

    def say(self, text):
        print("%s %s" % (time.strftime("%H:%M:%S"), text), flush=True)

    def do_GET(self):
        url = urlsplit(self.path)
        name = url.path.strip("/").rsplit(".", 1)[0]
        query = {k: v[0] for k, v in parse_qs(url.query).items()}
        try:
            channel = self.server.channel(name)
        except (KeyError, OSError) as error:
            self.send_error(404, str(error))
            return
        run = (name, query.get("run", "0"))
        now = time.monotonic()
        with self.server.lock:
            first = run not in self.server.epochs
            if first:
                self.server.epochs[run] = now - float(query.get("start", 0))
                self.server.connections[run] = 0
            self.server.connections[run] += 1
            number = self.server.connections[run]
            epoch = self.server.epochs[run]
        if first:
            back = float(query.get("back", 0.0))
        else:
            back = (channel.backs[min(number - 2, len(channel.backs) - 1)] if channel.backs
                    else float(query.get("back", 0.0)))
        burst = float(query.get("burst", 0))
        opened = now - epoch
        tag = "%s run=%s #%d" % (name, run[1], number)
        self.send_response(200)
        self.send_header("Content-Type", "video/mp2t")
        self.end_headers()

        position = channel.back(opened, back) if back > 0 else opened
        index = next((k for k, s in enumerate(channel.spans) if s[1] > position), len(channel.spans))
        sent = None   # byte offset inside the current clip, None until it is joined
        self.say("OPEN %s at %.1f s, sending from %.1f s" % (tag, opened, position))
        last_burst = -1e9
        try:
            while True:
                t = time.monotonic() - epoch
                cut = next((c for c in channel.cuts if opened < c <= t), None)
                horizon = min(t, cut) if cut is not None else t
                if burst <= 0 or t - last_burst >= burst or cut is not None:
                    last_burst = t
                    while index < len(channel.spans):
                        start, end, source, hold = channel.spans[index]
                        if source is not None and horizon < hold:
                            break
                        if source is not None:
                            if sent is None:
                                sent = source.join(position - start) if position > start else 0
                                self.say("CLIP %s %s from byte %d" % (tag, source.name, sent))
                            due = source.due(horizon - start)
                            if due > sent:
                                self.wfile.write(source.data[sent:due])
                                self.wfile.flush()
                                sent = due
                        if horizon < end:
                            break
                        index += 1
                        sent = None
                        position = end
                if cut is not None:
                    self.say("CUT %s at %.1f s" % (tag, cut))
                    return
                if t > channel.end + 600:
                    self.say("END %s" % tag)
                    return
                time.sleep(TICK)
        except OSError:
            self.say("CLOSED by the player %s at %.1f s" % (tag, time.monotonic() - epoch))


class Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, port, clip_dirs, scenarios):
        super().__init__(("127.0.0.1", port), Handler)
        self.clip_dirs = clip_dirs
        self.scenarios = scenarios
        self.lock = threading.Lock()
        self.epochs = {}
        self.connections = {}
        self.clips = {}
        self.channels = {}

    def clip(self, name, lost_media_takes_time):
        with self.lock:
            key = (name, lost_media_takes_time)
            if key not in self.clips:
                path = next((p for p in (os.path.join(d, name + ".ts") for d in self.clip_dirs) if os.path.exists(p)), None)
                if path is None:
                    raise OSError("no clip %s.ts in %s" % (name, ", ".join(self.clip_dirs)))
                self.clips[key] = Clip(path, lost_media_takes_time)
            return self.clips[key]

    def channel(self, name):
        if name not in self.channels:
            self.channels[name] = Channel(self.scenarios[name], self.clip)
        return self.channels[name]


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--port", type=int, default=9340)
    parser.add_argument("--clips", nargs="+", default=[os.path.join(here, "clips")])
    parser.add_argument("--scenarios", default=os.path.join(here, "scenarios.json"))
    args = parser.parse_args()
    scenarios = json.load(open(args.scenarios))["scenarios"]
    server = Server(args.port, args.clips, scenarios)
    print("channel on http://127.0.0.1:%d, %d scenarios" % (args.port, len(scenarios)), flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
