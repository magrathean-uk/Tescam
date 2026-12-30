#!/usr/bin/env python3
"""Writes the synthetic seed corpus and the readings it must give (no real dashcam footage, no real telemetry).

Every file is a tiny MP4 built here from the layout TescamTelemetry reads (see Packages/TescamTelemetry): top-level
boxes, moov/trak/mdia/{mdhd, minf/stbl/{stsd/avc1/avcC, stts}}, and an mdat that holds length-prefixed H.264
NAL units, where an SEI NAL (type 6) carries the Tesla protobuf after `06 05 <len> 42.. 69`. The H.265 clips have an
hvc1 or hev1 entry with hvcC, and the same message in a prefix SEI (type 39) after a two-byte header. Values are made up
(fictional coordinates, a simple speed ramp). The output is deterministic.

    python3 fuzz/seedgen.py
        replaces fuzz/seeds/mp4_telemetry/, fuzz/regressions/mp4_telemetry/ and fuzz/expected/mp4_telemetry.json
    python3 fuzz/seedgen.py --seeds DIR | --regressions DIR | --expected FILE
        writes only what is named

Files with the names of the seeds are replaced. Nothing is ever deleted: a folder that holds anything else, such as a
corpus that a campaign has grown, is refused before the first file is written.

The expected readings come from the values and durations the clips are built from, not from a parser. A clip whose
meaning the format leaves open is not in that file.
"""
import argparse
import json
import struct
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
NOMINAL_FRAME_MS = 1000 / 36.027


# ---------------------------------------------------------------- MP4 boxes
def box(kind: bytes, payload: bytes = b"") -> bytes:
    return struct.pack(">I", 8 + len(payload)) + kind + payload


def big_box(kind: bytes, payload: bytes = b"") -> bytes:
    """64-bit size form (size32 == 1)."""
    return struct.pack(">I", 1) + kind + struct.pack(">Q", 16 + len(payload)) + payload


def rest_box(kind: bytes, payload: bytes = b"") -> bytes:
    """size32 == 0: the box runs to the end of its parent."""
    return struct.pack(">I", 0) + kind + payload


def avcc(sps: bytes = b"\x67\x42\xc0\x1f\xda\x01", pps: bytes = b"\x68\xce\x3c\x80", length_size: int = 4) -> bytes:
    return (
        bytes([1, 0x42, 0xC0, 0x1F, 0xFC | (length_size - 1), 0xE1]) + struct.pack(">H", len(sps)) + sps
        + b"\x01" + struct.pack(">H", len(pps)) + pps
    )


def avc1(inner: bytes) -> bytes:
    # 6 reserved + data_ref_index + 16 + width/height + resolutions + 4 + frame_count + compressor(32) + depth + -1 = 78
    header = bytearray(78)
    header[7] = 1
    struct.pack_into(">HH", header, 24, 1280, 960)
    struct.pack_into(">I", header, 26, 0x00480000)
    struct.pack_into(">I", header, 30, 0x00480000)
    struct.pack_into(">H", header, 40, 1)
    struct.pack_into(">H", header, 74, 0x0018)
    struct.pack_into(">h", header, 76, -1)
    return box(b"avc1", bytes(header) + inner)


def stsd(entry: bytes) -> bytes:
    return box(b"stsd", struct.pack(">II", 0, 1) + entry)


def mdhd(timescale: int, duration: int = 0, version: int = 0) -> bytes:
    if version == 1:
        return box(b"mdhd", struct.pack(">I", 1 << 24) + struct.pack(">QQ", 0, 0) + struct.pack(">IQ", timescale, duration) + b"\x55\xc4\x00\x00")
    return box(b"mdhd", struct.pack(">IIIII", 0, 0, 0, timescale, duration) + b"\x55\xc4\x00\x00")


def stts(entries) -> bytes:
    return box(b"stts", struct.pack(">II", 0, len(entries)) + b"".join(struct.pack(">II", c, d) for c, d in entries))


def moov(timescale=30000, entries=((10, 1001),), version=0, avc_inner=None, extra_trak=b"", stts_box=None,
         sample_tables=b"", entry_kind=b"avc1") -> bytes:
    inner = avcc() if avc_inner is None else avc_inner
    entry = avc1(box(b"avcC", inner))
    entry = entry[:4] + entry_kind + entry[8:]
    stbl = box(b"stbl", stsd(entry) + (stts(entries) if stts_box is None else stts_box) + sample_tables)
    minf = box(b"minf", box(b"vmhd", b"\x00\x00\x00\x01" + bytes(8)) + stbl)
    mdia = box(b"mdia", mdhd(timescale, version=version) + minf)
    trak = box(b"trak", box(b"tkhd", bytes(84)) + mdia + extra_trak)
    return box(b"moov", box(b"mvhd", bytes(100)) + trak)


def hevc_moov(entry_kind: bytes, length_size: int, entries) -> bytes:
    """moov of an H.265 clip. Of hvcC only the version and the length size are filled in."""
    hvcc = box(b"hvcC", b"\x01" + bytes(20) + bytes([0x0C | (length_size - 1), 0]))
    entry = avc1(hvcc)
    entry = entry[:4] + entry_kind + entry[8:]
    stbl = box(b"stbl", stsd(entry) + stts(entries))
    minf = box(b"minf", box(b"vmhd", b"\x00\x00\x00\x01" + bytes(8)) + stbl)
    mdia = box(b"mdia", mdhd(30000) + minf)
    return box(b"moov", box(b"mvhd", bytes(100)) + box(b"trak", box(b"tkhd", bytes(84)) + mdia))


FTYP = box(b"ftyp", b"isom" + struct.pack(">I", 512) + b"isomiso2avc1mp41")


# ---------------------------------------------------------------- protobuf and SEI NAL
def varint(value: int) -> bytes:
    out = bytearray()
    while value >= 0x80:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value)
    return bytes(out)


def pb_varint(field: int, value: int) -> bytes:
    return varint(field << 3) + varint(value)


def pb_f32(field: int, bits: int) -> bytes:
    return varint((field << 3) | 5) + struct.pack("<I", bits)


def pb_f64(field: int, bits: int) -> bytes:
    return varint((field << 3) | 1) + struct.pack("<Q", bits)


def f32(x: float) -> int:
    return struct.unpack("<I", struct.pack("<f", x))[0]


def f64(x: float) -> int:
    return struct.unpack("<Q", struct.pack("<d", x))[0]


def sei_values(i: int = 0, gear: int = 1, ap: int = 0, **over) -> dict:
    v = dict(
        version=1, gear=gear, seq=100 + i, speed=8.0 + 0.5 * i, accel=12.5 + i, steer=-1.5 * i,
        left=i % 4 == 1, right=i % 4 == 2, brake=i % 5 == 4, ap=ap,
        lat=12.3456 + 0.00001 * i, lon=45.6789 + 0.00002 * i, head=90.0 + i, ax=0.1 * i, ay=-0.05 * i, az=9.81,
    )
    v.update(over)
    return v


def sei_proto(i: int = 0, **over) -> bytes:
    v = sei_values(i, **over)
    return (
        pb_varint(1, v["version"]) + pb_varint(2, v["gear"]) + pb_varint(3, v["seq"])
        + pb_f32(4, f32(v["speed"])) + pb_f32(5, f32(v["accel"])) + pb_f32(6, f32(v["steer"]))
        + pb_varint(7, int(v["left"])) + pb_varint(8, int(v["right"])) + pb_varint(9, int(v["brake"]))
        + pb_varint(10, v["ap"])
        + pb_f64(11, f64(v["lat"])) + pb_f64(12, f64(v["lon"])) + pb_f64(13, f64(v["head"]))
        + pb_f64(14, f64(v["ax"])) + pb_f64(15, f64(v["ay"])) + pb_f64(16, f64(v["az"]))
    )


def emulation_prevent(payload: bytes) -> bytes:
    out = bytearray()
    zeros = 0
    for b in payload:
        if zeros >= 2 and b <= 3:
            out.append(3)
            zeros = 0
        out.append(b)
        zeros = zeros + 1 if b == 0 else 0
    return bytes(out)


def sei_nal(proto: bytes, pad: int = 1, prevent: bool = True) -> bytes:
    body = emulation_prevent(proto) if prevent else proto
    return b"\x06\x05" + bytes([min(255, len(body) + pad + 2)]) + b"\x42" * pad + b"\x69" + body + b"\x80"


def lp(nal: bytes, length_size: int = 4) -> bytes:
    return len(nal).to_bytes(length_size, "big") + nal


IDR = b"\x65\x88\x84\x00\x33\xff"
SLICE = b"\x41\x9a\x24\x6c\x42\x13"
SPS = b"\x67\x42\xc0\x1f\xda\x01"
PPS = b"\x68\xce\x3c\x80"


def hevc_sei_nal(proto: bytes) -> bytes:
    # The H.264 unit without its one-byte header, behind the two bytes of a prefix SEI.
    return bytes([39 << 1, 1]) + sei_nal(proto)[1:]


def hevc_user_data(kind: int = 39) -> bytes:
    """User data without the car's framing: a made-up identifier and a few bytes."""
    return bytes([kind << 1, 1, 5, 20]) + b"\xa7" * 16 + b"\x01\x02\x03\x04\x80"


def hevc_slice(kind: int = 1, first: bool = True) -> bytes:
    return bytes([kind << 1, 1, 0xAF if first else 0x2F]) + b"\x9a\x24\x6c"


def hevc_mp4(count: int, entry_kind: bytes = b"hvc1", length_size: int = 4, slices: int = 1, other: bool = False,
             telemetry: bool = True) -> bytes:
    def prefixed(nal: bytes) -> bytes:
        return len(nal).to_bytes(length_size, "big") + nal

    media = b""
    for i in range(count):
        kind = 19 if i == 0 else 1
        if telemetry:
            media += prefixed(hevc_sei_nal(sei_proto(i)))
        if other:
            media += prefixed(hevc_user_data()) + prefixed(hevc_user_data(40))
        media += prefixed(hevc_slice(kind)) + b"".join(prefixed(hevc_slice(kind, False)) for _ in range(slices - 1))
    return FTYP + hevc_moov(entry_kind, length_size, ((count, 1001),)) + box(b"mdat", media)


def mdat_frames(count: int, with_sei: bool = True, first: int = 0, length_size: int = 4, **sei_kw) -> bytes:
    out = lp(SPS, length_size) + lp(PPS, length_size)
    for i in range(first, first + count):
        if with_sei:
            out += lp(sei_nal(sei_proto(i, **sei_kw)), length_size)
        out += lp(IDR if i == 0 else SLICE, length_size)
    return out


def mp4(count=10, timescale=30000, entries=None, mdhd_version=0, **kw) -> bytes:
    entries = entries if entries is not None else ((count, 1001),)
    return FTYP + moov(timescale, entries, mdhd_version) + box(b"mdat", mdat_frames(count, **kw))


def sample_tables(sizes, chunk_offsets) -> bytes:
    """Size, place and chunk of every sample, one sample in each chunk."""
    return (
        box(b"stsz", struct.pack(">III", 0, 0, len(sizes)) + b"".join(struct.pack(">I", s) for s in sizes))
        + box(b"stsc", struct.pack(">IIIII", 0, 1, 1, 1, 1))
        + box(b"stco", struct.pack(">II", 0, len(chunk_offsets)) + b"".join(struct.pack(">I", o) for o in chunk_offsets))
    )


def mp4_with_sample_tables(count: int) -> bytes:
    head = FTYP + struct.pack(">I", 0) + b"mdat"
    media, sizes, offsets = b"", [], []
    for i in range(count):
        sample = lp(sei_nal(sei_proto(i))) + lp(IDR if i == 0 else SLICE)
        offsets.append(len(head) + len(media))
        sizes.append(len(sample))
        media += sample
    return FTYP + box(b"mdat", media) + moov(entries=((count, 1001),), sample_tables=sample_tables(sizes, offsets))


# ---------------------------------------------------------------- the readings a clip must give
COLUMNS = ["t", "est", "version", "gear", "seq", "speed", "accel", "steer", "blinkL", "blinkR", "brake", "ap",
           "lat", "lon", "head", "ax", "ay", "az"]
EMPTY = dict(version=0, gear=0, seq=0, speed=0.0, accel=0.0, steer=0.0, left=0, right=0, brake=0, ap=0,
             lat=0.0, lon=0.0, head=0.0, ax=0.0, ay=0.0, az=0.0)


def reading(t: float, estimated: bool, v: dict) -> list:
    """Milliseconds, then every other column as mp4_dump prints it: the raw bits in hex."""
    bits = [int(estimated), v["version"], v["gear"], v["seq"], f32(v["speed"]), f32(v["accel"]), f32(v["steer"]),
            int(v["left"]), int(v["right"]), int(v["brake"]), v["ap"], f64(v["lat"]), f64(v["lon"]), f64(v["head"]),
            f64(v["ax"]), f64(v["ay"]), f64(v["az"])]
    return [t] + [format(b, "x") for b in bits]


def timed(count: int, entries=None, timescale: int = 30000, **sei_kw) -> list:
    """Readings of `count` pictures whose durations are `entries`; a picture without an entry is an estimate."""
    entries = ((count, 1001),) if entries is None else entries
    durations = []
    for repeat, delta in entries:
        durations += [delta / timescale * 1000] * min(repeat, count - len(durations))
    out, t = [], 0.0
    for i in range(count):
        out.append(reading(t, i >= len(durations), sei_values(i, **sei_kw)))
        t += durations[i] if i < len(durations) else NOMINAL_FRAME_MS
    return out


def untimed(count: int, **sei_kw) -> list:
    return timed(count, entries=(), **sei_kw)


def only(**fields) -> list:
    """One untimed reading in which every field that is not named was left out."""
    return [reading(0.0, True, {**EMPTY, **fields})]


# ---------------------------------------------------------------- the seed set
seeds: dict[str, bytes] = {}
# Inputs that once crashed the product (fuzz/README.md, Known findings). Kept apart from the seeds, so that a build of an
# older parser does not die while it loads its corpus.
regressions: dict[str, bytes] = {}
# Name of a seed or regression: its readings, or None for a file that must be refused.
expected: dict = {}
# Those of them that hold less than they should: fewer pictures than their table lists, or a part that cannot be read.
incomplete: set = set()

# Plain well-formed clips.
seeds["timed-10-frames"] = mp4(10)
seeds["timed-1-frame"] = mp4(1)
seeds["timed-30-frames"] = mp4(30, entries=((30, 1001),))
seeds["timed-mdhd-v1"] = mp4(8, mdhd_version=1)
seeds["timed-two-stts-entries"] = mp4(12, entries=((4, 1001), (8, 2002)))
seeds["timed-stts-short"] = mp4(10, entries=((3, 1001),))  # fewer durations than frames: the rest is estimated
seeds["timed-no-sei"] = mp4(6, with_sei=False)
seeds["timed-moov-after-mdat"] = FTYP + box(b"mdat", mdat_frames(5)) + moov()
seeds["timed-free-before-moov"] = FTYP + box(b"free", bytes(40)) + moov() + box(b"mdat", mdat_frames(4))
seeds["timed-mdat-size-zero"] = FTYP + moov() + rest_box(b"mdat", mdat_frames(4))
seeds["timed-mdat-64bit-size"] = FTYP + moov() + big_box(b"mdat", mdat_frames(4))
seeds["timed-no-ftyp"] = moov() + box(b"mdat", mdat_frames(3))
seeds["timed-sample-tables"] = mp4_with_sample_tables(6)
seeds["timed-fragments"] = FTYP + moov(entries=()) + box(b"mdat", mdat_frames(2)) + box(b"mdat", mdat_frames(2, first=2))
expected["timed-10-frames"] = timed(10)
expected["timed-1-frame"] = timed(1)
expected["timed-30-frames"] = timed(30)
expected["timed-mdhd-v1"] = timed(8)
expected["timed-two-stts-entries"] = timed(12, ((4, 1001), (8, 2002)))
expected["timed-stts-short"] = timed(10, ((3, 1001),))
expected["timed-no-sei"] = []
expected["timed-moov-after-mdat"] = timed(5)
expected["timed-free-before-moov"] = timed(4)
expected["timed-mdat-size-zero"] = timed(4)
expected["timed-mdat-64bit-size"] = timed(4)
expected["timed-no-ftyp"] = timed(3)
expected["timed-sample-tables"] = timed(6)
expected["timed-fragments"] = untimed(4)

# Untimed: mdat only (the sei_only fixture shape) and moov without a usable video config.
seeds["untimed-1-sei"] = box(b"mdat", lp(sei_nal(sei_proto(0))))
seeds["untimed-5-sei"] = box(b"mdat", b"".join(lp(sei_nal(sei_proto(i))) for i in range(5)))
seeds["untimed-with-slices"] = box(b"mdat", mdat_frames(4))
seeds["untimed-moov-without-avc1"] = FTYP + box(b"moov", box(b"trak", box(b"mdia", mdhd(30000)))) + box(b"mdat", mdat_frames(3))
seeds["untimed-empty-moov"] = FTYP + box(b"moov") + box(b"mdat", mdat_frames(3))
expected["untimed-1-sei"] = untimed(1)
expected["untimed-5-sei"] = untimed(5)
expected["untimed-with-slices"] = untimed(4)
expected["untimed-moov-without-avc1"] = untimed(3)
expected["untimed-empty-moov"] = untimed(3)

# H.264 pictures of three slices each. Only the first slice starts at macroblock zero, a single set bit.
seeds["video-h264-slices"] = FTYP + moov(entries=((4, 1001),)) + box(b"mdat", b"".join(
    lp(sei_nal(sei_proto(i))) + lp(IDR if i == 0 else SLICE) + 2 * lp(b"\x65\x08\x84\x00\x33\xff" if i == 0 else b"\x41\x1a\x24\x6c\x42\x13")
    for i in range(4)))
expected["video-h264-slices"] = timed(4)

# H.265: both sample entries, a short length size, and several slices with other user data between reading and picture.
seeds["video-h265"] = hevc_mp4(5)
seeds["video-h265-hev1"] = hevc_mp4(4, entry_kind=b"hev1", length_size=2)
seeds["video-h265-slices"] = hevc_mp4(4, slices=3, other=True)
expected["video-h265"] = timed(5)
expected["video-h265-hev1"] = expected["video-h265-slices"] = timed(4)
# Only user data in an unknown form: refused rather than reported as a clip without readings.
seeds["video-h265-unframed"] = hevc_mp4(3, other=True, telemetry=False)
expected["video-h265-unframed"] = None

# Telemetry values at the edges.
for name, count, values in (
    ("sei-gear-park", 3, dict(gear=0)),
    ("sei-gear-reverse-neutral", 3, dict(gear=2)),
    ("sei-gear-unknown-7", 3, dict(gear=7)),
    ("sei-autopilot-selfdriving", 3, dict(ap=1)),
    ("sei-autopilot-autosteer", 3, dict(ap=2)),
    ("sei-autopilot-tacc", 3, dict(ap=3)),
    ("sei-autopilot-unknown-9", 3, dict(ap=9)),
    ("sei-floats-nan-inf", 2, dict(speed=float("nan"), accel=float("inf"), steer=float("-inf"), lat=float("nan"))),
    ("sei-floats-denormal", 2, dict(speed=1e-45, lat=5e-324, lon=-5e-324)),
    ("sei-floats-huge", 2, dict(speed=3.4e38, lat=1.7e308, lon=-1.7e308, head=1e300)),
    ("sei-seq-max", 2, dict(seq=(1 << 64) - 1)),
    ("sei-version-max", 2, dict(version=(1 << 32) - 1)),
):
    seeds[name] = mp4(count, **values)
    expected[name] = timed(count, **values)

# SEI payload shapes: emulation prevention bytes, unknown fields, partial messages, bad varints.
zero_run = sei_proto(0, seq=0) + pb_varint(20, 0) + pb_varint(21, 0)
seeds["sei-emulation-bytes"] = FTYP + moov() + box(b"mdat", lp(sei_nal(zero_run)) + lp(IDR))
seeds["sei-unknown-varint-field"] = box(b"mdat", lp(sei_nal(sei_proto(0) + pb_varint(40, 12345))))
seeds["sei-unknown-fixed32-field"] = box(b"mdat", lp(sei_nal(sei_proto(0) + pb_f32(41, 7))))
seeds["sei-unknown-fixed64-field"] = box(b"mdat", lp(sei_nal(sei_proto(0) + pb_f64(42, 7))))
seeds["sei-unknown-bytes-field"] = box(b"mdat", lp(sei_nal(sei_proto(0) + varint((43 << 3) | 2) + varint(5) + b"hello")))
seeds["sei-unknown-wire-type-3"] = box(b"mdat", lp(sei_nal(sei_proto(0) + varint((44 << 3) | 3))))
seeds["sei-bytes-field-too-long"] = box(b"mdat", lp(sei_nal(sei_proto(0) + varint((43 << 3) | 2) + varint(500) + b"x")))
seeds["sei-varint-10-bytes"] = box(b"mdat", lp(sei_nal(varint(1 << 3) + b"\xff" * 9 + b"\x01")))
seeds["sei-varint-11-bytes"] = box(b"mdat", lp(sei_nal(varint(1 << 3) + b"\xff" * 10 + b"\x01")))
seeds["sei-varint-truncated"] = box(b"mdat", lp(sei_nal(varint(3 << 3) + b"\xff\xff")))
HUGE = b"\x80" * 9 + b"\x01"  # varint 2^63: does not fit in Int
MAX64 = b"\xff" * 9 + b"\x01"  # varint 2^64 - 1
regressions["sei-gear-varint-2pow63"] = box(b"mdat", lp(sei_nal(varint(2 << 3) + HUGE)))
regressions["sei-autopilot-varint-max"] = box(b"mdat", lp(sei_nal(varint(10 << 3) + MAX64)))
regressions["sei-skip-bytes-len-2pow63"] = box(b"mdat", lp(sei_nal(varint((43 << 3) | 2) + HUGE)))
regressions["sei-skip-bytes-len-intmax"] = box(b"mdat", lp(sei_nal(varint((43 << 3) | 2) + b"\xff" * 8 + b"\x7f")))
seeds["sei-only-speed"] = box(b"mdat", lp(sei_nal(pb_f32(4, f32(20.0)))))
seeds["sei-empty-payload"] = box(b"mdat", lp(sei_nal(b"")))
seeds["sei-long-0x42-run"] = box(b"mdat", lp(sei_nal(sei_proto(0), pad=40)))
seeds["sei-no-0x42"] = box(b"mdat", lp(b"\x06\x05\x10\x69" + sei_proto(0) + b"\x80"))
seeds["sei-wrong-marker"] = box(b"mdat", lp(b"\x06\x05\x10\x42\x70" + sei_proto(0) + b"\x80"))
seeds["sei-no-trailer"] = box(b"mdat", lp(sei_nal(sei_proto(0)))[:-1])
# Gear (field 2) as three bytes instead of a number: skipped like an unknown field.
seeds["sei-known-field-wrong-type"] = box(b"mdat", lp(sei_nal(varint((2 << 3) | 2) + b"\x03\x18\x07\x18" + pb_f32(4, f32(20.0)))))
expected["sei-emulation-bytes"] = timed(1, seq=0)
for name in ("varint", "fixed32", "fixed64", "bytes"):
    expected[f"sei-unknown-{name}-field"] = untimed(1)
expected["sei-varint-10-bytes"] = only(version=(1 << 32) - 1)
expected["sei-only-speed"] = expected["sei-known-field-wrong-type"] = only(speed=20.0)
expected["sei-empty-payload"] = only()
expected["sei-long-0x42-run"] = untimed(1)
for name in ("unknown-wire-type-3", "bytes-field-too-long", "varint-11-bytes", "varint-truncated", "no-0x42",
             "wrong-marker", "no-trailer"):
    expected[f"sei-{name}"] = []
expected["sei-gear-varint-2pow63"] = only(gear=1 << 63)
expected["sei-autopilot-varint-max"] = only(ap=(1 << 64) - 1)
expected["sei-skip-bytes-len-2pow63"] = expected["sei-skip-bytes-len-intmax"] = []

# Broken structure: truncations and lying sizes.
good = mp4(6)
seeds["bad-truncated-in-moov"] = good[: len(FTYP) + 60]
seeds["bad-truncated-in-mdat"] = good[:-9]
seeds["bad-truncated-mid-nal-length"] = good[:-2]
seeds["bad-box-size-too-big"] = FTYP + struct.pack(">I", 0x7FFFFFFF) + b"moov" + bytes(32)
seeds["bad-box-size-below-header"] = FTYP + struct.pack(">I", 4) + b"moov" + bytes(32)
seeds["bad-box-size-64bit-huge"] = FTYP + struct.pack(">I", 1) + b"mdat" + struct.pack(">Q", (1 << 62)) + bytes(16)
seeds["bad-box-size-64bit-small"] = FTYP + struct.pack(">I", 1) + b"mdat" + struct.pack(">Q", 4) + bytes(16)
regressions["bad-box-size-64bit-overflow"] = FTYP + struct.pack(">I", 1) + b"mdat" + struct.pack(">Q", (1 << 63) - 8) + bytes(16)
regressions["bad-nested-size-overflow"] = FTYP + box(b"moov", struct.pack(">I", 1) + b"trak" + struct.pack(">Q", (1 << 63) - 1) + bytes(16)) + box(b"mdat", mdat_frames(2))
seeds["bad-nal-length-too-big"] = FTYP + moov() + box(b"mdat", struct.pack(">I", 0xFFFFFFF0) + SLICE)
seeds["bad-nal-length-zero"] = FTYP + moov() + box(b"mdat", struct.pack(">I", 0) + lp(SLICE))
seeds["bad-stts-count-huge"] = FTYP + moov(entries=((0xFFFFFFFF, 1001),) * 3) + box(b"mdat", mdat_frames(4))
seeds["bad-stts-entries-huge"] = FTYP + moov(stts_box=box(b"stts", struct.pack(">II", 0, 0xFFFFFFFF) + struct.pack(">II", 1, 1001))) + box(b"mdat", mdat_frames(4))
seeds["bad-stts-delta-huge"] = mp4(5, entries=((5, 0xFFFFFFFF),))
seeds["bad-timescale-zero"] = mp4(5, timescale=0)
seeds["bad-timescale-one"] = mp4(5, timescale=1, entries=((5, 0xFFFFFFFF),))
seeds["bad-avcc-sps-len-huge"] = FTYP + moov(avc_inner=bytes([1, 0x42, 0xC0, 0x1F, 0xFF, 0xE1, 0xFF, 0xFF])) + box(b"mdat", mdat_frames(3))
seeds["bad-avcc-too-short"] = FTYP + moov(avc_inner=b"\x01") + box(b"mdat", mdat_frames(3))
seeds["bad-no-mdat"] = FTYP + moov()
seeds["bad-garbage-4-bytes"] = b"\x00\x01\x02\x03"
seeds["bad-empty-mdat"] = FTYP + moov() + box(b"mdat")
seeds["bad-nested-big-box"] = FTYP + box(b"moov", big_box(b"trak", box(b"mdia", mdhd(30000)))) + box(b"mdat", mdat_frames(2))
expected["bad-box-size-64bit-overflow"] = expected["bad-no-mdat"] = expected["bad-garbage-4-bytes"] = expected["bad-truncated-in-moov"] = None
expected["bad-empty-mdat"] = []
expected["bad-stts-count-huge"] = timed(4)
expected["bad-stts-entries-huge"] = timed(4, ((1, 1001),))
expected["bad-stts-delta-huge"] = timed(5, ((5, 0xFFFFFFFF),))
expected["bad-timescale-zero"] = untimed(5)
expected["bad-timescale-one"] = timed(5, ((5, 0xFFFFFFFF),), timescale=1)

# Bigger: many frames, to give the mutator long NAL runs and a long stts table.
per_frame = tuple((1, 1001 + (i % 3)) for i in range(300))
seeds["timed-300-frames"] = mp4(300, entries=per_frame)
expected["timed-300-frames"] = timed(300, per_frame)

# Pictures without a reading keep their time: readings on pictures 0 and 37 of 40, each picture in two slices.
OTHER_SLICE = b"\x41\x1a\x24\x6c\x42\x13"
seeds["untimed-gap"] = box(b"mdat", b"".join(
    (lp(sei_nal(sei_proto(i))) if i in (0, 37) else b"") + lp(IDR if i == 0 else SLICE) + lp(OTHER_SLICE) for i in range(40)))
expected["untimed-gap"] = [untimed(38)[i] for i in (0, 37)]
# The unit lengths are as wide as avcC says, with and without times.
for width in (1, 2):
    seeds[f"timed-length-size-{width}"] = (
        FTYP + moov(entries=((4, 1001),), avc_inner=avcc(length_size=width)) + box(b"mdat", mdat_frames(4, length_size=width)))
    expected[f"timed-length-size-{width}"] = timed(4)
seeds["untimed-length-size-2"] = (
    FTYP + moov(timescale=0, avc_inner=avcc(length_size=2)) + box(b"mdat", mdat_frames(4, length_size=2)))
expected["untimed-length-size-2"] = untimed(4)
# A whole fragment, then one whose box claims more than the file holds.
seeds["bad-fragment-after-good"] = (
    FTYP + moov(entries=()) + box(b"mdat", mdat_frames(2)) + box(b"mdat", mdat_frames(2, first=2))[:-9])
expected["bad-fragment-after-good"] = untimed(2)
incomplete.add("bad-fragment-after-good")

# The table of these lists more pictures than the clip has: moov() lists ten, and an stts count can be a lie.
incomplete |= {
    "timed-moov-after-mdat", "timed-free-before-moov", "timed-mdat-size-zero", "timed-mdat-64bit-size", "timed-no-ftyp",
    "sei-emulation-bytes", "bad-empty-mdat", "bad-stts-count-huge",
}
incomplete.add("sei-no-trailer")  # its only unit is one byte short


def refusal(directory: Path, names) -> str:
    """Why `directory` must not be written to, or an empty string."""
    if not directory.exists():
        return ""
    if not directory.is_dir():
        return f"{directory} is not a folder"
    other = sorted(p.name for p in directory.iterdir() if p.name not in names or not p.is_file())
    if not other:
        return ""
    return f"{directory} holds {len(other)} other file(s) or folder(s), such as {other[0]}: choose a new folder"


def expected_text() -> str:
    rows = ",\n".join(f"  {json.dumps(name)}: {json.dumps(expected[name], separators=(',', ':'))}" for name in sorted(expected))
    return f'{{"columns": {json.dumps(COLUMNS)},\n "incomplete": {json.dumps(sorted(incomplete))},\n "clips": {{\n{rows}\n}}}}\n'


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="Writes the synthetic seed clips and the readings they must give.")
    ap.add_argument("--seeds", type=Path, metavar="DIR", help="write the seeds to this new or generated folder")
    ap.add_argument("--regressions", type=Path, metavar="DIR", help="write the inputs that once crashed the parser")
    ap.add_argument("--expected", type=Path, metavar="FILE", help="write the expected readings; an existing file is replaced")
    args = ap.parse_args(argv)
    if not (args.seeds or args.regressions or args.expected):
        args.seeds = HERE / "seeds" / "mp4_telemetry"
        args.regressions = HERE / "regressions" / "mp4_telemetry"
        args.expected = HERE / "expected" / "mp4_telemetry.json"

    groups = [(directory, group) for directory, group in ((args.seeds, seeds), (args.regressions, regressions)) if directory]
    for directory, group in groups:
        reason = refusal(directory, group)
        if reason:
            print(f"seedgen: {reason}. Nothing was written.", file=sys.stderr)
            return 2
    for directory, group in groups:
        directory.mkdir(parents=True, exist_ok=True)
        for name, data in group.items():
            assert len(data) < 64 * 1024, name
            (directory / name).write_bytes(data)
        print(f"wrote {len(group)} files to {directory} ({sum(len(d) for d in group.values())} bytes)")
    if args.expected:
        args.expected.parent.mkdir(parents=True, exist_ok=True)
        args.expected.write_text(expected_text(), encoding="utf-8")
        print(f"wrote the expected readings of {len(expected)} clips to {args.expected}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
