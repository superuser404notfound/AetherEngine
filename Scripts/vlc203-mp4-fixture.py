#!/usr/bin/env python3
"""Rewrite an x264 MP4 into the shape of a video track VLC 2.0.3's stream output wrote (AE#1387).

The shape comes from a reporter's 58-minute recording from 2012, so the fixture is made by rewriting.
That recording played in decode order, because three things about it meet in the #409 repair:

- there is no `ctts`, so every sample reports PTS == DTS while the bitstream reorders pictures;
- the first sample opens with x264's version SEI minus its one-byte NAL header, so the SEI's payload
  type, 5, reads as an IDR slice unit with nal_ref_idc 0, and libavcodec's parser reports picture
  order -1 for a picture whose real IDR slice says 0;
- the time base is 1/1001, and the decode time of sample i is the frame clock in microseconds cut
  down to whole ticks: floor(floor(i * 1001000 / 30) * 1001 / 1000000). A 29.97 fps picture is 33.4
  ticks there, the ladder has no period the 12-picture probe accepts, and the average rate rounds
  to 33 ticks.

The picture data is copied byte for byte, so the source is a true control arm rather than a second
encode. The source has to be 29.97 fps H.264 from x264 with four-byte NAL lengths.

    ffmpeg -f lavfi -i 'testsrc=s=64x64:r=30000/1001:d=3' -frames:v 30 -c:v libx264 \\
      -preset ultrafast -crf 42 -pix_fmt yuv420p -bf 3 \\
      -x264-params 'b-pyramid=normal:b-adapt=0:keyint=15:min-keyint=15:scenecut=0' \\
      -video_track_timescale 1001 -movflags +faststart healthy.mp4
    python3 Scripts/vlc203-mp4-fixture.py healthy.mp4 damaged.mp4

    aetherctl pktdump healthy.mp4    # control: PTS and DTS as the muxer wrote them
    aetherctl pktdump damaged.mp4    # before the fix: "#409 ... left the stream untouched: sample
                                     # does not start on a picture-order origin", and PTS == DTS

The reporting file also carries an MPEG-1 Layer II track ahead of the video, and its decode times
sit one more tick early now and then. Neither plays a part, so neither is written here.
"""
import struct
import sys

X264_UUID = bytes.fromhex("dc45e9bde6d948b7962cd820d923eeef")
TIMESCALE = 1001
MATRIX = struct.pack(">9I", 0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x40000000)


def boxes(buf, start, end):
    pos = start
    while pos + 8 <= end:
        size, kind = struct.unpack_from(">I4s", buf, pos)
        header = 8
        if size == 1:
            size, header = struct.unpack_from(">Q", buf, pos + 8)[0], 16
        elif size == 0:
            size = end - pos
        if size < header:
            raise SystemExit("bad box size at byte %d" % pos)
        yield kind, pos + header, pos + size
        pos += size


def find(buf, start, end, path):
    for kind, body, stop in boxes(buf, start, end):
        if kind == path[0]:
            return (body, stop) if len(path) == 1 else find(buf, body, stop, path[1:])
    return None


def read_video(path):
    """The video track's avcC record, coded size, samples and sync sample numbers."""
    buf = open(path, "rb").read()
    moov = find(buf, 0, len(buf), [b"moov"])
    if moov is None:
        raise SystemExit("no moov box in " + path)
    for kind, body, stop in boxes(buf, *moov):
        if kind != b"trak":
            continue
        handler = find(buf, body, stop, [b"mdia", b"hdlr"])
        if handler is None or buf[handler[0] + 8:handler[0] + 12] != b"vide":
            continue
        table = dict((k, (b, e)) for k, b, e in boxes(buf, *find(buf, body, stop, [b"mdia", b"minf", b"stbl"])))
        stsd, stsd_end = table[b"stsd"]
        entry = buf.find(b"avc1", stsd, stsd_end)
        mark = buf.find(b"avcC", stsd, stsd_end)
        if entry < 0 or mark < 0:
            raise SystemExit("the video track is not H.264 with an avcC record")
        width, height = struct.unpack_from(">HH", buf, entry + 28)
        avcc = buf[mark + 4:mark - 4 + struct.unpack_from(">I", buf, mark - 4)[0]]
        at = table[b"stsz"][0]
        fixed, count = struct.unpack_from(">II", buf, at + 4)
        sizes = [fixed] * count if fixed else list(struct.unpack_from(">%dI" % count, buf, at + 12))
        if b"stco" in table:
            at = table[b"stco"][0]
            chunks = list(struct.unpack_from(">%dI" % struct.unpack_from(">I", buf, at + 4)[0], buf, at + 8))
        else:
            at = table[b"co64"][0]
            chunks = list(struct.unpack_from(">%dQ" % struct.unpack_from(">I", buf, at + 4)[0], buf, at + 8))
        at = table[b"stsc"][0]
        runs = [struct.unpack_from(">III", buf, at + 8 + 12 * k) for k in range(struct.unpack_from(">I", buf, at + 4)[0])]
        sync = None
        if b"stss" in table:
            at = table[b"stss"][0]
            sync = list(struct.unpack_from(">%dI" % struct.unpack_from(">I", buf, at + 4)[0], buf, at + 8))
        samples, taken = [], 0
        for number, offset in enumerate(chunks, start=1):
            for _ in range([run[1] for run in runs if run[0] <= number][-1]):
                samples.append(buf[offset:offset + sizes[taken]])
                offset += sizes[taken]
                taken += 1
        if taken != count:
            raise SystemExit("the sample tables do not agree on the sample count")
        return avcc, width, height, samples, sync
    raise SystemExit("no video track in " + path)


def without_sei_header(sample):
    """The first sample with the NAL header byte of its leading x264 SEI removed."""
    units, at = [], 0
    while at + 4 <= len(sample):
        length = int.from_bytes(sample[at:at + 4], "big")
        units.append(sample[at + 4:at + 4 + length])
        at += 4 + length
    if not units or units[0][0] & 31 != 6 or X264_UUID not in units[0][:24]:
        raise SystemExit("the first sample does not open with x264's version SEI")
    units[0] = units[0][1:]
    return b"".join(struct.pack(">I", len(unit)) + unit for unit in units)


def decode_time(index):
    return ((index * 1001000) // 30) * TIMESCALE // 1000000


def box(kind, *parts):
    data = b"".join(parts)
    return struct.pack(">I4s", 8 + len(data), kind) + data


def full_box(kind, version, flags, *parts):
    return box(kind, struct.pack(">I", (version << 24) | flags), *parts)


def run_lengths(values):
    out = []
    for value in values:
        if out and out[-1][1] == value:
            out[-1][0] += 1
        else:
            out.append([1, value])
    return out


def main(source, target):
    avcc, width, height, samples, sync = read_video(source)
    if len(avcc) < 7 or avcc[0] != 1 or (avcc[4] & 3) != 3:
        raise SystemExit("expected an avcC record with four-byte NAL lengths")
    if sync is None or sync[0] != 1:
        raise SystemExit("the first video sample is not a sync sample")
    samples[0] = without_sei_header(samples[0])
    count = len(samples)
    ladder = [decode_time(index) for index in range(count + 1)]
    media = ladder[count]
    track = (media * 90000 + 500) // TIMESCALE

    entry = box(b"avc1", b"\0" * 6, struct.pack(">H", 1), b"\0" * 16, struct.pack(">HHII", width, height, 0x480000, 0x480000),
                b"\0" * 4, struct.pack(">H", 1), b"\0" * 32, struct.pack(">Hh", 0x18, -1), box(b"avcC", avcc))
    durations = run_lengths([ladder[index + 1] - ladder[index] for index in range(count)])

    def moov(first_byte):
        # One chunk, and no ctts: a sample's presentation time is its decode time.
        table = box(
            b"stbl",
            full_box(b"stsd", 0, 0, struct.pack(">I", 1), entry),
            full_box(b"stts", 0, 0, struct.pack(">I", len(durations)), b"".join(struct.pack(">II", n, d) for n, d in durations)),
            full_box(b"stss", 0, 0, struct.pack(">I", len(sync)), struct.pack(">%dI" % len(sync), *sync)),
            full_box(b"stsc", 0, 0, struct.pack(">I", 1), struct.pack(">III", 1, count, 1)),
            full_box(b"stsz", 0, 0, struct.pack(">II", 0, count), struct.pack(">%dI" % count, *[len(s) for s in samples])),
            full_box(b"stco", 0, 0, struct.pack(">I", 1), struct.pack(">I", first_byte)))
        media_box = box(
            b"mdia",
            full_box(b"mdhd", 0, 0, struct.pack(">IIIIHH", 0, 0, TIMESCALE, media, 0x55C4, 0)),
            full_box(b"hdlr", 0, 0, b"\0" * 4, b"vide", b"\0" * 12, b"VideoHandler\0"),
            box(b"minf", full_box(b"vmhd", 0, 1, b"\0" * 8),
                box(b"dinf", full_box(b"dref", 0, 0, struct.pack(">I", 1), full_box(b"url ", 0, 1))), table))
        # The identity edit, as the reporting file has it.
        edits = box(b"edts", full_box(b"elst", 0, 0, struct.pack(">I", 1), struct.pack(">IiHH", track, 0, 1, 0)))
        header = full_box(b"tkhd", 0, 1, struct.pack(">IIIII", 0, 0, 1, 0, track), b"\0" * 8, struct.pack(">hhHH", 0, 0, 0, 0),
                          MATRIX, struct.pack(">II", width << 16, height << 16))
        movie = full_box(b"mvhd", 0, 0, struct.pack(">IIII", 0, 0, 90000, track), struct.pack(">IH", 0x10000, 0x100),
                         b"\0" * 10, MATRIX, b"\0" * 24, struct.pack(">I", 2))
        return box(b"moov", movie, box(b"trak", header, edits, media_box))

    head = box(b"ftyp", b"isom", struct.pack(">I", 0), b"mp41avc1")
    payload = b"".join(samples)
    first_byte = len(head) + len(moov(0)) + 8
    with open(target, "wb") as out:
        out.write(head)
        out.write(moov(first_byte))
        out.write(struct.pack(">I4s", 8 + len(payload), b"mdat"))
        out.write(payload)
    print("%s: %d samples, %dx%d, no ctts, time base 1/%d, first sample without its SEI header byte"
          % (target, count, width, height, TIMESCALE))


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("usage: vlc203-mp4-fixture.py HEALTHY.mp4 DAMAGED.mp4")
    main(sys.argv[1], sys.argv[2])
