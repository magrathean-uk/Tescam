#!/usr/bin/env python3
"""Independent Python reading of the Tesla dashcam MP4 telemetry layout, for fuzz/differential.py.

Why this exists: tescam.py and tescam_cli have no MP4 or SEI parser (the CLI never inspects SEI telemetry), so there
is nothing in the Python product to replay a Swift corpus through. This file is the stand-in: it reads the same
format from the format's own description (ISO BMFF boxes, H.264 length-prefixed NAL units, the Tesla SEI protobuf
with emulation-prevention bytes, `stts` sample durations) using Python integers, which cannot overflow or trap.
It is NOT the product and not authoritative; a disagreement with Swift is a lead to read, in either side.

Python ints never wrap, so where Swift traps on overflow this reader just carries on: a Swift crash on an input the
reference accepts shows up in the differential as `swift-crash`.

parse(data) returns a list of frame dicts (same keys and hex encoding as mp4_dump prints) or None for "rejected".
"""
import math
import struct

MAX_DURATION_SAMPLES = 1_000_000
INT64_MAX = (1 << 63) - 1
DEFAULT_FRAME_MS = 33.333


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


def find_box(data: bytes, start: int, end: int, name: bytes):
    if start < 0 or end < start or end > len(data):
        raise Reject("bad range")
    off = start
    while True:
        header = read_box_header(data, off, end)
        if header is None:
            raise Reject("box not found: " + name.decode())
        kind, content, box_end = header
        if kind == name:
            return content, box_end
        off = box_end


def ieee_div(a: float, b: float) -> float:
    if b == 0.0:
        if a == 0.0 or math.isnan(a):
            return math.nan
        return math.inf if a > 0 else -math.inf
    return a / b


def get_durations(data: bytes):
    moov = find_box(data, 0, len(data), b"moov")
    trak = find_box(data, moov[0], moov[1], b"trak")
    mdia = find_box(data, trak[0], trak[1], b"mdia")
    minf = find_box(data, mdia[0], mdia[1], b"minf")
    stbl = find_box(data, minf[0], minf[1], b"stbl")
    stsd = find_box(data, stbl[0], stbl[1], b"stsd")
    avc1 = find_box(data, stsd[0] + 8, stsd[1], b"avc1")
    avcc = find_box(data, avc1[0] + 78, avc1[1], b"avcC")
    o = avcc[0]
    be(data, o + 1, 1)
    p = o + 6
    sps_len = be(data, p, 2)
    p += 2 + sps_len + 1
    be(data, p, 2)
    mdhd = find_box(data, mdia[0], mdia[1], b"mdhd")
    version = be(data, mdhd[0], 1)
    timescale = be(data, mdhd[0] + (20 if version == 1 else 12), 4)
    stts = find_box(data, stbl[0], stbl[1], b"stts")
    entry_count = be(data, stts[0] + 4, 4)
    durations = []
    pos = stts[0] + 8
    for _ in range(entry_count):
        count = be(data, pos, 4)
        delta = be(data, pos + 4, 4)
        ms = ieee_div(float(delta), float(timescale)) * 1000.0
        if count > 0:
            allowed = min(count, MAX_DURATION_SAMPLES - len(durations))
            durations.extend([ms] * max(0, allowed))
            if len(durations) >= MAX_DURATION_SAMPLES:
                break
        pos += 8
    return durations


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
    """Tesla SeiMetadata: returns the dict of fields (hex strings) or None when the message is rejected."""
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
        if field in varint_fields:
            r = read_varint(buf, off)
            if r is None:
                return None
            v, off = r
            name = varint_fields[field]
            if name == "version":
                v &= 0xFFFFFFFF
            elif name == "gear":
                v = v if v <= 3 else 0
            elif name == "ap":
                v = v if v <= 3 else 0
            elif name in ("blinkL", "blinkR", "brake"):
                v = 1 if v != 0 else 0
            msg[name] = v
        elif field in fixed32_fields:
            if off + 4 > len(buf):
                return None
            msg[fixed32_fields[field]] = int.from_bytes(buf[off:off + 4], "little")
            off += 4
        elif field in fixed64_fields:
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


def decode_sei(nal: bytes):
    if len(nal) < 4:
        return None
    i = 3
    while i < len(nal) and nal[i] == 0x42:
        i += 1
    if i <= 3 or i + 1 >= len(nal):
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


def parse(data: bytes):
    try:
        mdat_start, mdat_end = find_box(data, 0, len(data), b"mdat")
    except Reject:
        return None
    try:
        durations = get_durations(data)
    except Reject:
        durations = None
    frames = []
    cursor = mdat_start
    if durations is None:
        while cursor + 4 <= mdat_end:
            length = be(data, cursor, 4)
            cursor += 4
            if length < 2 or cursor + length > mdat_end:
                break
            sei = decode_sei(data[cursor:cursor + length])
            if sei is not None:
                frames.append(frame(len(frames) * DEFAULT_FRAME_MS, True, sei))
            cursor += length
        return frames
    pending = None
    current = 0.0
    index = 0
    while cursor + 4 <= mdat_end:
        length = be(data, cursor, 4)
        cursor += 4
        if length < 1 or cursor + length > mdat_end:
            break
        nal_type = data[cursor] & 0x1F
        nal = data[cursor:cursor + length]
        if nal_type == 6:
            pending = decode_sei(nal)
        elif nal_type in (5, 1):
            duration = durations[index] if index < len(durations) else DEFAULT_FRAME_MS
            if pending is not None:
                frames.append(frame(current, False, pending))
            current += duration
            index += 1
            pending = None
        cursor += length
    return frames


if __name__ == "__main__":
    import json
    import sys
    for path in sys.argv[1:]:
        with open(path, "rb") as handle:
            print(path, json.dumps(parse(handle.read())))
