#!/usr/bin/env python3
"""A second reading of the dashcam MP4 telemetry layout, for fuzz/differential.py.

What it is for: finding crashes and slips in arithmetic. tescam.py and tescam_cli have no MP4 or SEI parser, so there is
nothing in the Python product to replay a corpus through. This file reads the same format with Python integers, which
cannot overflow or trap: a Swift crash on an input that it accepts shows up in the differential as `swift-crash`.

What it is not: independent evidence that a value is right. It was written by the same author and shares these choices
with the Swift parser: the SEI payload length is not checked and its type only tells unknown H.265 user data apart, the
message is found by its 0x42 run and 0x69 marker, and pictures without a duration are spaced at the nominal rate (in a clip
without any picture the readings are). Values and times are checked against
fuzz/expected/mp4_telemetry.json instead, which holds what the seeds were built from.

One thing it does differently on purpose: where a clip has the tables for the size and place of its samples, it reads the
samples through them. The Swift parser walks the media data unit by unit and counts pictures, so the two disagree on a
clip where that shortcut fails.

parse(data) returns a list of frame dicts (same keys and hex encoding as mp4_dump prints) or None for "rejected".
read(data) also says whether the reading reached the end of the video.
"""
import struct

MAX_DURATION_SAMPLES = 1_000_000
INT64_MAX = (1 << 63) - 1
DEFAULT_FRAME_MS = 1000 / 36.027
MAX_BOXES = 100_000
MAX_TELEMETRY_UNIT = 64 * 1024


class Reject(Exception):
    pass


def be(data: bytes, off: int, n: int, limit: int = None) -> int:
    limit = len(data) if limit is None else limit
    if off < 0 or off + n > limit:
        raise Reject("out of bounds")
    return int.from_bytes(data[off:off + n], "big")


def read_box_header(data: bytes, off: int, parent_end: int):
    """Returns (type, content_start, box_end) or None when fewer than 8 bytes are left in the parent."""
    if off + 8 > parent_end:
        return None
    size32 = be(data, off, 4, parent_end)
    kind = data[off + 4:off + 8]
    header = 8
    if size32 == 1:
        size = be(data, off + 8, 8, parent_end)
        header = 16
    elif size32 == 0:
        size = parent_end - off
    else:
        size = size32
    if size < header or size > INT64_MAX:
        raise Reject("bad box size")
    end = off + size
    if end <= off or end > parent_end:
        raise Reject("box leaves its parent")
    return kind, off + header, end


def find_boxes(data: bytes, start: int, end: int, name: bytes, limit: int = None):
    return walk_boxes(data, start, end, name, limit)[0]


def walk_boxes(data: bytes, start: int, end: int, name: bytes, limit: int = None):
    """(boxes of one name, whether every box could be read). Those before a damaged box still count; a damaged box
    before the first one is an error."""
    if start < 0 or end < start or end > len(data):
        raise Reject("bad range")
    found = []
    off = start
    walked = 0
    while limit is None or len(found) < limit:
        try:
            header = read_box_header(data, off, end)
        except Reject:
            if not found:
                raise
            return found, False
        if header is None:
            return found, off == end
        walked += 1
        if walked > MAX_BOXES:
            raise Reject("too many boxes")
        kind, content, box_end = header
        if kind == name:
            found.append((content, box_end))
        off = box_end
    return found, True


def find_box(data: bytes, start: int, end: int, name: bytes):
    found = find_boxes(data, start, end, name, limit=1)
    if not found:
        raise Reject("box not found: " + name.decode())
    return found[0]


def has_box(data: bytes, start: int, end: int, name: bytes) -> bool:
    try:
        find_box(data, start, end, name)
        return True
    except Reject:
        return False


def find_video_track(data: bytes):
    """(mdia, stbl, entry, is_h265) of the first H.264 track, without one of the first H.265 track, or None."""
    try:
        moov = find_box(data, 0, len(data), b"moov")
        tracks = find_boxes(data, moov[0], moov[1], b"trak")
    except Reject:
        return None
    h265 = None
    for trak in tracks:
        try:
            mdia = find_box(data, trak[0], trak[1], b"mdia")
            minf = find_box(data, mdia[0], mdia[1], b"minf")
            stbl = find_box(data, minf[0], minf[1], b"stbl")
            stsd = find_box(data, stbl[0], stbl[1], b"stsd")
        except Reject:
            continue
        if stsd[1] - stsd[0] < 8:
            continue
        if has_box(data, stsd[0] + 8, stsd[1], b"avc1"):
            return mdia, stbl, find_box(data, stsd[0] + 8, stsd[1], b"avc1"), False
        for name in (b"hvc1", b"hev1"):
            if h265 is None and has_box(data, stsd[0] + 8, stsd[1], name):
                h265 = mdia, stbl, find_box(data, stsd[0] + 8, stsd[1], name), True
    return h265


def get_length_size(data: bytes, entry, is_h265: bool) -> int:
    """The width of the unit lengths; four when the configuration box is missing or too short."""
    name, place = (b"hvcC", 21) if is_h265 else (b"avcC", 4)
    try:
        configuration = find_box(data, entry[0] + 78, entry[1], name)
        return (be(data, configuration[0] + place, 1, configuration[1]) & 3) + 1
    except Reject:
        return 4


def get_durations(data: bytes, mdia, stbl, entry, is_h265):
    if not is_h265:
        avcc = find_box(data, entry[0] + 78, entry[1], b"avcC")
        o = avcc[0]
        be(data, o + 1, 1, avcc[1])
        p = o + 6
        sps_len = be(data, p, 2, avcc[1])
        p += 2 + sps_len + 1
        be(data, p, 2, avcc[1])
    mdhd = find_box(data, mdia[0], mdia[1], b"mdhd")
    version = be(data, mdhd[0], 1, mdhd[1])
    timescale = be(data, mdhd[0] + (20 if version == 1 else 12), 4, mdhd[1])
    if timescale == 0:
        raise Reject("no time scale")
    stts = find_box(data, stbl[0], stbl[1], b"stts")
    be(data, stts[0], 8, stts[1])
    entry_count = min(be(data, stts[0] + 4, 4), (stts[1] - stts[0] - 8) // 8)
    durations = []
    for index in range(entry_count):
        pos = stts[0] + 8 + 8 * index
        count = be(data, pos, 4)
        delta = be(data, pos + 4, 4)
        durations.extend([delta / timescale * 1000.0] * min(count, MAX_DURATION_SAMPLES - len(durations)))
        if len(durations) >= MAX_DURATION_SAMPLES:
            break
    return durations


def get_samples(data: bytes, stbl):
    """(offset, end) of every sample from the size, chunk and place tables, or None when a table is missing or wrong."""
    try:
        stsz = find_box(data, stbl[0], stbl[1], b"stsz")
        stsc = find_box(data, stbl[0], stbl[1], b"stsc")
        wide = has_box(data, stbl[0], stbl[1], b"co64")
        places = find_box(data, stbl[0], stbl[1], b"co64" if wide else b"stco")
        width = 8 if wide else 4
        chunk_count = be(data, places[0] + 4, 4, places[1])
        chunks = [be(data, places[0] + 8 + width * i, width, places[1]) for i in range(chunk_count)]
        run_count = be(data, stsc[0] + 4, 4, stsc[1])
        runs = [(be(data, stsc[0] + 8 + 12 * i, 4, stsc[1]), be(data, stsc[0] + 12 + 12 * i, 4, stsc[1]))
                for i in range(run_count)]
        fixed_size = be(data, stsz[0] + 4, 4, stsz[1])
        sample_count = be(data, stsz[0] + 8, 4, stsz[1])
        samples = []
        run = 0
        for chunk_index, place in enumerate(chunks):
            while run + 1 < len(runs) and runs[run + 1][0] <= chunk_index + 1:
                run += 1
            if not runs or len(samples) >= sample_count:
                break
            for _ in range(min(runs[run][1], sample_count - len(samples))):
                size = fixed_size or be(data, stsz[0] + 12 + 4 * len(samples), 4, stsz[1])
                if size == 0 or place + size > len(data):
                    return None
                samples.append((place, place + size))
                place += size
        return samples if samples and len(samples) == sample_count else None
    except Reject:
        return None


def strip_emulation(payload: bytes) -> bytes:
    out = bytearray()
    zeros = 0
    for b in payload:
        if zeros >= 2 and b == 3:
            zeros = 0
            continue
        out.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return bytes(out)


def read_varint(buf: bytes, off: int):
    """(value, new_offset) or None. Ten-byte limit like the product: a continuation after bit 63 gives up."""
    result = 0
    shift = 0
    while off < len(buf):
        byte = buf[off]
        off += 1
        result |= (byte & 0x7F) << shift
        if byte & 0x80 == 0:
            return result & ((1 << 64) - 1), off
        shift += 7
        if shift > 63:
            return None
    return None


def decode_proto(buf: bytes):
    """Tesla SeiMetadata: returns the dict of fields as integers or None when the message is rejected."""
    msg = dict(version=0, gear=0, seq=0, speed=0, accel=0, steer=0, blinkL=0, blinkR=0, brake=0, ap=0,
               lat=0, lon=0, head=0, ax=0, ay=0, az=0)
    varint_fields = {1: "version", 2: "gear", 3: "seq", 7: "blinkL", 8: "blinkR", 9: "brake", 10: "ap"}
    fixed32_fields = {4: "speed", 5: "accel", 6: "steer"}
    fixed64_fields = {11: "lat", 12: "lon", 13: "head", 14: "ax", 15: "ay", 16: "az"}
    off = 0
    while off < len(buf):
        key = read_varint(buf, off)
        if key is None:
            break
        k, off = key
        field, wire = k >> 3, k & 7
        # A known field in another wire type is skipped like an unknown field.
        if field in varint_fields and wire == 0:
            r = read_varint(buf, off)
            if r is None:
                return None
            v, off = r
            name = varint_fields[field]
            if name == "version":
                v &= 0xFFFFFFFF
            elif name in ("blinkL", "blinkR", "brake"):
                v = 1 if v != 0 else 0
            msg[name] = v
        elif field in fixed32_fields and wire == 5:
            if off + 4 > len(buf):
                return None
            msg[fixed32_fields[field]] = int.from_bytes(buf[off:off + 4], "little")
            off += 4
        elif field in fixed64_fields and wire == 1:
            if off + 8 > len(buf):
                return None
            msg[fixed64_fields[field]] = int.from_bytes(buf[off:off + 8], "little")
            off += 8
        else:
            if wire == 0:
                r = read_varint(buf, off)
                if r is None:
                    return None
                off = r[1]
            elif wire == 1:
                if off + 8 > len(buf):
                    return None
                off += 8
            elif wire == 2:
                r = read_varint(buf, off)
                if r is None:
                    return None
                length, off = r
                if off + length > len(buf):
                    return None
                off += length
            elif wire == 5:
                if off + 4 > len(buf):
                    return None
                off += 4
            else:
                return None
    return msg


def decode_sei(nal: bytes, framing_start: int = 3):
    if len(nal) <= framing_start or len(nal) > MAX_TELEMETRY_UNIT:
        return None
    i = framing_start
    while i < len(nal) and nal[i] == 0x42:
        i += 1
    if i <= framing_start or i + 1 >= len(nal):
        return None
    if nal[i] != 0x69:
        return None
    return decode_proto(strip_emulation(nal[i + 1:len(nal) - 1]))


def double_bits(x: float) -> int:
    return struct.unpack(">Q", struct.pack(">d", x))[0]


def frame(t: float, estimated: bool, sei: dict) -> dict:
    out = {"t": format(double_bits(t), "x"), "est": format(1 if estimated else 0, "x")}
    for key in ("version", "gear", "seq", "speed", "accel", "steer", "blinkL", "blinkR", "brake", "ap",
                "lat", "lon", "head", "ax", "ay", "az"):
        out[key] = format(sei[key], "x")
    return out


def units(data: bytes, start: int, end: int, length_size: int):
    """The bytes of each length-prefixed unit, then None if a length was wrong."""
    cursor = start
    while cursor + length_size <= end:
        length = be(data, cursor, length_size)
        cursor += length_size
        if length < 1 or cursor + length > end:
            yield None
            return
        yield data[cursor:cursor + length]
        cursor += length
    if cursor != end:
        yield None


def units_of(data: bytes, ranges, length_size: int):
    """The units of every range up to the first wrong length, which gives a last None."""
    for start, end in ranges:
        for nal in units(data, start, end, length_size):
            yield nal
            if nal is None:
                return


def holds_user_data(nal: bytes) -> bool:
    """Whether an H.265 SEI unit has a message of type 5. A type or size goes on while its bytes are 0xFF."""
    messages = strip_emulation(nal[2:2 + MAX_TELEMETRY_UNIT])
    place = 0
    while place + 1 < len(messages):
        numbers = []
        for _ in range(2):
            value = 0
            while True:
                if place >= len(messages):
                    return numbers == [5]
                value += messages[place]
                place += 1
                if messages[place - 1] != 0xFF:
                    break
            numbers.append(value)
        if numbers[0] == 5:
            return True
        if numbers[1] > len(messages) - place:
            return False
        place += numbers[1]
    return False


def classify(nal: bytes, is_h265: bool):
    """("sei", reading or None), ("picture", None), ("unknown", None) for user data without a reading, or other."""
    if not is_h265:
        kind = nal[0] & 0x1F
        if kind == 6:
            return "sei", decode_sei(nal)
        # The first slice starts at macroblock zero, which is written as a single set bit.
        return ("picture" if kind in (5, 1) and len(nal) >= 2 and nal[1] & 0x80 else "other"), None
    if len(nal) < 3:
        return "other", None
    kind = (nal[0] >> 1) & 0x3F
    if kind <= 31:
        return ("picture" if nal[2] & 0x80 else "other"), None
    if kind in (39, 40):
        sei = decode_sei(nal, 4) if kind == 39 else None
        if sei is not None:
            return "sei", sei
        if holds_user_data(nal):
            return "unknown", None
    return "other", None


def parse(data: bytes):
    result = read(data)
    return None if result is None else result[0]


def read(data: bytes):
    """(frames, whether nothing can be missing after the last of them), or None for a refused file."""
    try:
        media, whole = walk_boxes(data, 0, len(data), b"mdat")
        if not media:
            return None
        track = find_video_track(data)
    except Reject:
        return None
    durations = None
    is_h265 = False
    length_size = 4
    if track is not None:
        is_h265 = track[3]
        length_size = get_length_size(data, track[2], is_h265)
        try:
            durations = get_durations(data, *track) or None
        except Reject:
            pass
    frames = []
    unknown = False
    pending = None
    current = 0.0
    index = 0

    alone = []  # the readings of a clip without durations, in case it holds no picture

    def add_reading():
        if pending is not None:
            frames.append(frame(index * DEFAULT_FRAME_MS, True, pending) if durations is None
                          else frame(current, index >= len(durations), pending))

    def picture():
        nonlocal current, index, pending
        add_reading()
        current += durations[index] if durations and index < len(durations) else DEFAULT_FRAME_MS
        index += 1
        pending = None

    def take(nal):
        """Keeps what a telemetry unit says and returns whether the unit starts a picture."""
        nonlocal pending, unknown
        kind, sei = classify(nal, is_h265)
        if kind == "sei":
            pending = sei
            if durations is None and index == 0 and sei is not None:
                alone.append(sei)
        elif kind == "unknown":
            unknown = True
        return kind == "picture"

    samples = None if durations is None else get_samples(data, track[1])
    if samples is not None:
        for sample in samples:
            for nal in units_of(data, [sample], length_size):
                if nal is None:
                    whole = False
                else:
                    take(nal)
            picture()
    else:
        for nal in units_of(data, media, length_size):
            if nal is None:
                whole = False
            elif take(nal):
                picture()
    if durations is None:
        if index == 0:
            frames = [frame(place * DEFAULT_FRAME_MS, True, sei) for place, sei in enumerate(alone)]
        else:
            add_reading()  # its picture can be cut off
        complete = whole
    else:
        complete = index >= len(durations) if whole else bool(durations) and index == len(durations)
    # H.265 user data in a form that is not known: refused, not reported as a clip without readings.
    return None if unknown and not frames else (frames, complete)


if __name__ == "__main__":
    import json
    import sys
    for path in sys.argv[1:]:
        with open(path, "rb") as handle:
            print(path, json.dumps(parse(handle.read())))
