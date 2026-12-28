#!/usr/bin/env python3
"""Generate the MPEG-TS clips of the live discontinuity scenarios.

    python3 make-clips.py [--out clips] [--ffmpeg ffmpeg] [--only NAME ...] [--missing] [--long]

Everything is synthetic: FFmpeg's `testsrc2` pattern, a flat colour and sine tones. Needs an ffmpeg with
libx264 and the native AAC encoder (`brew install ffmpeg`). `run-all.py` calls this script and makes what
is missing in `clips/`, which git ignores. Another ffmpeg build writes other bytes with the same structure.

The picture. The background colour changes once a second and spells the second of the clip in base 5
(red, then green, then blue; levels 25, 75, 125, 175, 225), which `run-all.py` reads back from aetherctl's
frame tap to tell which second of which program is on screen. Program B counts from 50, so the two never
share a colour. The inset in the corner is `testsrc2`, which burns in a timestamp and a frame number, so a
picture shown twice or a frozen one is visible to the eye too.

The sound. One sine tone per audio stream, 375 Hz on PID 257 and 562.5 Hz on PID 258. Both are a whole
number of cycles per AAC frame, so a steady stretch encodes to the same bytes frame after frame, which is
what digital silence does on a real channel.

The clocks. A clip is one program as a live MPEG-TS source carries it. `programA*` is the end of a long
program (its clock ends near 1344 s, its sound 0.9 s before its picture), `programB*` a program whose clock
starts again near zero (at 1.4 s, the muxer's own lead). `linear*` is the middle of a program.
"""
import argparse
import os
import subprocess
import sys

PKT = 188
VIDEO_PID, FIRST_AUDIO_PID = 256, 257
WRAP_SECONDS = (1 << 33) / 90000.0
FPS = 24
TONES = {257: 375.0, 258: 562.5, 259: 375.0}
PMT_PID = 0x1000

# name: seconds, clock offset, audio PIDs, first colour code, seconds the sound starts late, seconds it ends
# early, one audio frame per PES, and the sound's encoder and bit rate where it is not AAC
PROGRAMS = {
    # The tail of a long program: two audio streams, the sound ends 0.9 s before the picture.
    "programA": (22, 1322.0, [257, 258], 0, 0.0, 0.9, False),
    # The same with the sound ending 1.3 s early, more than the software fold's 1 s tolerance.
    "programA-sound-ends-early": (22, 1322.0, [257, 258], 0, 0.0, 1.3, False),
    # A program that starts its clock again, with both audio streams, with one of them, with late sound.
    "programB": (32, 0.0, [257, 258], 50, 0.0, 0.9, False),
    "programB-only-stream-257": (32, 0.0, [257], 50, 0.0, 0.9, False),
    "programB-only-stream-258": (32, 0.0, [258], 50, 0.0, 0.9, False),
    # An ad break between two programs. Its pictures count from 90.
    "ad-only-stream-257": (12, 0.0, [257], 90, 0.0, 0.0, False),
    "programB-sound-starts-2s-late": (32, 0.0, [257, 258], 50, 2.0, 0.9, False),
    "programB-sound-starts-10s-late": (32, 0.0, [257, 258], 50, 10.0, 0.9, False),
    # The middle of a program on a linear channel, one audio frame per PES so a step can be a whole
    # number of them.
    "linear": (40, 5000.0, [257], 0, 0.0, 0.0, True),
    # The same with MPEG-1 Layer II sound, which the native path has to decode and encode again.
    "linear-mp2": (40, 5000.0, [257], 0, 0.0, 0.0, False, "mp2", "32k"),
    # A new program whose sound is in another format, on a stream the source did not have before.
    "programB-ac3-stream-259": (32, 0.0, [259], 50, 0.0, 0.9, False, "ac3", "64k"),
    # A program whose clock passes the 33-bit wrap 20 s in.
    "wrap": (40, WRAP_SECONDS - 21.4, [257], 0, 0.0, 0.0, False),
}

# name: (source clip, operation, arguments). All of them rewrite packets of an existing clip.
DERIVED = {
    # Program A under a clock near 66 s. A session that opens in it has its 33-bit wrap reference near 6 s, so
    # libavformat takes its wrap correction back 5 s into the next program instead of minutes in.
    "programA-low-clock": ("programA", "clock_step", {"at": 0.0, "seconds": 65.0 - 1322.0}),
    # Program A once more under a clock that starts again: an origin that restarted and sends it again.
    "programA-sent-again": ("programA", "clock_step", {"at": 0.0, "seconds": -1322.0}),
    # The other audio stream is the first to arrive in the new program: PID 257's first packets come
    # behind the first two PES of PID 258, about 0.7 s.
    "programB-stream-258-first": ("programB", "hold_back", {"pid": 257, "pes_of_others": 2}),
    # A wider interleave: every packet of PID 258 comes 400 TS packets later, so it crosses a clock
    # step behind PID 257.
    "programB-stream-258-late": ("programB", "delay_pid", {"pid": 258, "packets": 400}),
    # The new program's sound is on a stream the source did not have before.
    "programB-stream-259": ("programB-only-stream-257", "renumber_pid", {"pid": 257, "to": 259}),
    # One of two audio streams pauses for 8 s, with no step of the clock.
    "programB-stream-258-pauses": ("programB", "drop_pid", {"pid": 258, "at": 10.0, "seconds": 8.0}),
    # Clock steps in the middle of a program, no discontinuity flag, nothing missing.
    "linear-forward-5s": ("linear", "clock_step", {"at": 10.0, "seconds": 5.0}),
    "linear-back-5s": ("linear", "clock_step", {"at": 10.0, "seconds": -5.0}),
    # Exactly 376 audio frames back (8.0213 s), which is no whole number of pictures: under a steady tone the
    # sound after the step is bit for bit the sound before it, at the same timestamps, and the picture is not.
    "linear-back-8s": ("linear", "clock_step", {"at": 10.0, "seconds": -376 * 1024 / 48000.0}),
    # Three seconds of every stream lost.
    "linear-loss-3s": ("linear", "drop", {"at": 10.0, "seconds": 3.0}),
    # Damage a decoder gets over by itself: one packet of the picture lost, half a second of every stream
    # lost, and a PMT that comes with a new version number and says the same as before.
    "linear-loss-one-packet": ("linear", "drop_one", {"at": 11.0}),
    "linear-loss-half-second": ("linear", "drop", {"at": 10.0, "seconds": 0.5}),
    "linear-pmt-version": ("linear", "pmt_version", {"at": 10.0}),
}


def picture(first_code):
    second = "floor(T)+%d" % first_code
    levels = ("50*mod({0}\\,5)+25", "50*mod(floor(({0})/5)\\,5)+25", "50*mod(floor(({0})/25)\\,5)+25")
    r, g, b = (level.format(second) for level in levels)
    return ("color=c=black:s=320x180:r=%d,format=rgb24,geq=r=%s:g=%s:b=%s[bg];"
            "testsrc2=s=128x72:r=%d[counter];[bg][counter]overlay=x=8:y=8,format=yuv420p" % (FPS, r, g, b, FPS))


def make_program(ffmpeg, path, seconds, offset, pids, first_code, starts_late, ends_early, frame_per_pes,
                 codec="aac", bit_rate="24k"):
    cmd = [ffmpeg, "-nostdin", "-hide_banner", "-loglevel", "error", "-y",
           "-f", "lavfi", "-t", str(seconds), "-i", picture(first_code)]
    sound_seconds = seconds - starts_late - ends_early
    for pid in pids:
        cmd += ["-itsoffset", "%.3f" % starts_late, "-f", "lavfi", "-t", "%.3f" % sound_seconds,
                "-i", "sine=f=%s:r=48000" % TONES[pid]]
    cmd += ["-map", "0:v", "-c:v", "libx264", "-preset", "veryfast", "-bf", "2",
            "-g", str(2 * FPS), "-keyint_min", str(2 * FPS), "-sc_threshold", "0", "-crf", "35",
            "-pix_fmt", "yuv420p", "-streamid", "0:%d" % VIDEO_PID]
    for index, pid in enumerate(pids):
        cmd += ["-map", "%d:a" % (index + 1), "-c:a:%d" % index, codec, "-ac:a:%d" % index, "1",
                "-b:a:%d" % index, bit_rate, "-metadata:s:a:%d" % index, "language=eng",
                "-streamid", "%d:%d" % (index + 1, pid)]
    if frame_per_pes:
        cmd += ["-pes_payload_size", "0"]
    cmd += ["-mpegts_flags", "+initial_discontinuity", "-output_ts_offset", "%.4f" % offset, "-f", "mpegts", path + ".part"]
    subprocess.run(cmd, check=True)
    os.replace(path + ".part", path)


# --- packet-level edits -------------------------------------------------------------------------------

def pid_of(packet):
    return ((packet[1] & 0x1F) << 8) | packet[2]


def payload_offset(packet):
    control = (packet[3] >> 4) & 3
    if not control & 1:
        return None
    offset = 4 + (1 + packet[4] if control & 2 else 0)
    return offset if offset < PKT else None


def read33(b):
    return ((b[0] >> 1) & 7) << 30 | b[1] << 22 | (b[2] >> 1) << 15 | b[3] << 7 | b[4] >> 1


def write33(packet, offset, value):
    value &= (1 << 33) - 1
    packet[offset] = (packet[offset] & 0xF1) | ((value >> 30) & 7) << 1
    packet[offset + 1] = (value >> 22) & 0xFF
    packet[offset + 2] = (packet[offset + 2] & 1) | ((value >> 15) & 0x7F) << 1
    packet[offset + 3] = (value >> 7) & 0xFF
    packet[offset + 4] = (packet[offset + 4] & 1) | (value & 0x7F) << 1


def pes_pts(packet):
    """The PTS of the PES this packet starts, in 90 kHz ticks, or None."""
    if not packet[1] & 0x40:
        return None
    offset = payload_offset(packet)
    if offset is None or offset + 14 > PKT or packet[offset:offset + 3] != b"\0\0\1" or not packet[offset + 7] & 0x80:
        return None
    return read33(packet[offset + 9:offset + 14])


def split(data):
    return [bytearray(data[i:i + PKT]) for i in range(0, len(data) - PKT + 1, PKT)]


def first_packet_at(packets, seconds):
    """Index of the first video PES start whose PTS lies `seconds` or more behind the clip's first one."""
    first = None
    for index, packet in enumerate(packets):
        if pid_of(packet) != VIDEO_PID:
            continue
        pts = pes_pts(packet)
        if pts is None:
            continue
        first = pts if first is None else first
        if ((pts - first) & ((1 << 33) - 1)) / 90000.0 >= seconds:
            return index
    raise SystemExit("the clip is shorter than %.1f s" % seconds)


def hold_back(packets, pid, pes_of_others):
    """Moves the first packets of `pid` behind the first `pes_of_others` PES of the other audio streams."""
    seen = 0
    cut = len(packets)
    for index, packet in enumerate(packets):
        p = pid_of(packet)
        if p >= FIRST_AUDIO_PID and p != pid and p < 0x1000 and packet[1] & 0x40:
            seen += 1
            if seen > pes_of_others:
                cut = index
                break
    head = packets[:cut]
    return [p for p in head if pid_of(p) != pid] + [p for p in head if pid_of(p) == pid] + packets[cut:]


def delay_pid(packets, pid, packets_later):
    """Writes every packet of `pid` that many TS packets later."""
    out, held = [], []
    for index, packet in enumerate(packets):
        while held and held[0][0] <= index:
            out.append(held.pop(0)[1])
        if pid_of(packet) == pid:
            held.append((index + packets_later, packet))
        else:
            out.append(packet)
    return out + [packet for _, packet in held]


def clock_step(packets, at, seconds):
    """Adds `seconds` to every PCR, PTS and DTS from `at` seconds into the clip on. No discontinuity flag."""
    add = int(round(seconds * 90000))
    for packet in packets[first_packet_at(packets, at):]:
        control = (packet[3] >> 4) & 3
        if control & 2 and packet[4] >= 7 and packet[5] & 0x10:
            base = packet[6] << 25 | packet[7] << 17 | packet[8] << 9 | packet[9] << 1 | packet[10] >> 7
            base = (base + add) & ((1 << 33) - 1)
            packet[6], packet[7], packet[8], packet[9] = (base >> 25) & 0xFF, (base >> 17) & 0xFF, (base >> 9) & 0xFF, (base >> 1) & 0xFF
            packet[10] = (packet[10] & 0x7F) | ((base & 1) << 7)
        offset = payload_offset(packet)
        if (offset is not None and packet[1] & 0x40 and offset + 19 <= PKT
                and packet[offset:offset + 3] == b"\0\0\1" and packet[offset + 3] >= 0xC0):
            flags = packet[offset + 7]
            if flags & 0x80:
                write33(packet, offset + 9, read33(packet[offset + 9:offset + 14]) + add)
            if flags & 0x40:
                write33(packet, offset + 14, read33(packet[offset + 14:offset + 19]) + add)
    return packets


def drop(packets, at, seconds):
    """Removes every packet of every PID from `at` for `seconds`. The clocks carry on behind the hole."""
    return packets[:first_packet_at(packets, at)] + packets[first_packet_at(packets, at + seconds):]


def drop_one(packets, at):
    """Removes the second TS packet of the first picture from `at` on."""
    index = first_packet_at(packets, at) + 1
    while pid_of(packets[index]) != VIDEO_PID:
        index += 1
    return packets[:index] + packets[index + 1:]


def section_crc(section):
    crc = 0xFFFFFFFF
    for byte in section:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ 0x04C11DB7 if crc & 0x80000000 else crc << 1) & 0xFFFFFFFF
    return crc


def edit_pmt(packet, edit):
    """Applies `edit` to the PMT section this packet holds and writes its checksum again."""
    start = payload_offset(packet)
    start += 1 + packet[start]
    end = start + 3 + ((packet[start + 1] & 0x0F) << 8 | packet[start + 2])
    section = packet[start:end - 4]
    edit(section)
    packet[start:end] = section + section_crc(section).to_bytes(4, "big")


def renumber_pid(packets, pid, to):
    """Moves the stream `pid` to the PID `to`, in the PMT as well."""
    def edit(section):
        position = 12 + ((section[10] & 0x0F) << 8 | section[11])
        while position < len(section):
            if (section[position + 1] & 0x1F) << 8 | section[position + 2] == pid:
                section[position + 1] = (section[position + 1] & 0xE0) | to >> 8
                section[position + 2] = to & 0xFF
            position += 5 + ((section[position + 3] & 0x0F) << 8 | section[position + 4])
    for packet in packets:
        if pid_of(packet) == PMT_PID:
            edit_pmt(packet, edit)
        elif pid_of(packet) == pid:
            packet[1] = (packet[1] & 0xE0) | to >> 8
            packet[2] = to & 0xFF
    return packets


def drop_pid(packets, pid, at, seconds):
    """Removes every packet of the stream `pid` from `at` for `seconds`."""
    start, end = first_packet_at(packets, at), first_packet_at(packets, at + seconds)
    return [p for k, p in enumerate(packets) if not (start <= k < end and pid_of(p) == pid)]


def pmt_version(packets, at):
    """Every PMT from `at` on carries the next version number and nothing else that is new."""
    def edit(section):
        section[5] = (section[5] & 0xC1) | (((section[5] >> 1) + 1) & 0x1F) << 1
    for packet in packets[first_packet_at(packets, at):]:
        if pid_of(packet) == PMT_PID:
            edit_pmt(packet, edit)
    return packets


OPERATIONS = {"hold_back": lambda p, a: hold_back(p, a["pid"], a["pes_of_others"]),
              "delay_pid": lambda p, a: delay_pid(p, a["pid"], a["packets"]),
              "clock_step": lambda p, a: clock_step(p, a["at"], a["seconds"]),
              "drop": lambda p, a: drop(p, a["at"], a["seconds"]),
              "drop_pid": lambda p, a: drop_pid(p, a["pid"], a["at"], a["seconds"]),
              "drop_one": lambda p, a: drop_one(p, a["at"]),
              "renumber_pid": lambda p, a: renumber_pid(p, a["pid"], a["to"]),
              "pmt_version": lambda p, a: pmt_version(p, a["at"])}


def main():
    here = os.path.dirname(os.path.abspath(__file__))
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--out", default=os.path.join(here, "clips"))
    parser.add_argument("--ffmpeg", default="ffmpeg")
    parser.add_argument("--only", nargs="*", help="make only these clips (and the ones they derive from)")
    parser.add_argument("--missing", action="store_true", help="skip the clips FFmpeg already made")
    parser.add_argument("--long", action="store_true",
                        help="also make the long variants: 150 s of program B, for a take-back minutes in")
    args = parser.parse_args()
    os.makedirs(args.out, exist_ok=True)
    programs = dict(PROGRAMS)
    derived = dict(DERIVED)
    if args.long:
        programs["programA-long"] = (40, 1304.0, [257, 258], 0, 0.0, 0.9, False)
        programs["programB-long"] = (124, 0.0, [257, 258], 0, 0.0, 0.9, False)
        derived["programB-long-stream-258-late"] = ("programB-long", "delay_pid", {"pid": 258, "packets": 400})
    wanted = set(args.only) if args.only else set(programs) | set(derived)
    wanted |= {derived[name][0] for name in wanted if name in derived}
    for name, spec in programs.items():
        exists = os.path.exists(os.path.join(args.out, name + ".ts"))
        if name in wanted and not (args.missing and exists):
            make_program(args.ffmpeg, os.path.join(args.out, name + ".ts"), *spec)
            print("made %-34s %7d bytes" % (name, os.path.getsize(os.path.join(args.out, name + ".ts"))))
    for name, (source, operation, arguments) in derived.items():
        if name in wanted:
            packets = OPERATIONS[operation](split(open(os.path.join(args.out, source + ".ts"), "rb").read()), arguments)
            with open(os.path.join(args.out, name + ".ts"), "wb") as f:
                f.write(b"".join(bytes(p) for p in packets))
            print("made %-34s %7d bytes (%s of %s)" % (name, len(packets) * PKT, operation, source))


if __name__ == "__main__":
    sys.exit(main())
