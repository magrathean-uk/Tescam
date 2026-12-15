#!/usr/bin/env python3
"""Writes the synthetic seed corpus fuzz/seeds/mp4_telemetry/ (no real dashcam footage, no real telemetry).

Every file is a tiny MP4 built here from the layout TescamTelemetry reads (see Packages/TescamTelemetry): top-level
boxes, moov/trak/mdia/{mdhd, minf/stbl/{stsd/avc1/avcC, stts}}, and an mdat that holds 4-byte length-prefixed H.264
NAL units, where an SEI NAL (type 6) carries the Tesla protobuf after `06 05 <len> 42.. 69`. Values are made up
(fictional coordinates, a simple speed ramp). Usage: python3 fuzz/seedgen.py [OUTDIR]  (deterministic output).
"""
import struct
import sys
from pathlib import Path

OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).resolve().parent / "seeds" / "mp4_telemetry"


# ---------------------------------------------------------------- MP4 boxes
def box(kind: bytes, payload: bytes = b"") -> bytes:
    return struct.pack(">I", 8 + len(payload)) + kind + payload


def big_box(kind: bytes, payload: bytes = b"") -> bytes:
    """64-bit size form (size32 == 1)."""
    return struct.pack(">I", 1) + kind + struct.pack(">Q", 16 + len(payload)) + payload


def rest_box(kind: bytes, payload: bytes = b"") -> bytes:
    """size32 == 0: the box runs to the end of its parent."""
    return struct.pack(">I", 0) + kind + payload


def avcc(sps: bytes = b"\x67\x42\xc0\x1f\xda\x01", pps: bytes = b"\x68\xce\x3c\x80") -> bytes:
    return (
        bytes([1, 0x42, 0xC0, 0x1F, 0xFF, 0xE1]) + struct.pack(">H", len(sps)) + sps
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


def moov(timescale=30000, entries=((10, 1001),), version=0, avc_inner=None, extra_trak=b"", stts_box=None) -> bytes:
    inner = avcc() if avc_inner is None else avc_inner
    stbl = box(b"stbl", stsd(avc1(box(b"avcC", inner))) + (stts(entries) if stts_box is None else stts_box))
    minf = box(b"minf", box(b"vmhd", b"\x00\x00\x00\x01" + bytes(8)) + stbl)
    mdia = box(b"mdia", mdhd(timescale, version=version) + minf)
    trak = box(b"trak", box(b"tkhd", bytes(84)) + mdia + extra_trak)
    return box(b"moov", box(b"mvhd", bytes(100)) + trak)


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


def sei_proto(i: int = 0, gear: int = 1, ap: int = 0, **over) -> bytes:
    v = dict(
        version=1, gear=gear, seq=100 + i, speed=8.0 + 0.5 * i, accel=12.5 + i, steer=-1.5 * i,
        left=i % 4 == 1, right=i % 4 == 2, brake=i % 5 == 4, ap=ap,
        lat=12.3456 + 0.00001 * i, lon=45.6789 + 0.00002 * i, head=90.0 + i, ax=0.1 * i, ay=-0.05 * i, az=9.81,
    )
    v.update(over)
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


def lp(nal: bytes) -> bytes:
    return struct.pack(">I", len(nal)) + nal


IDR = b"\x65\x88\x84\x00\x33\xff"
SLICE = b"\x41\x9a\x24\x6c\x42\x13"
SPS = b"\x67\x42\xc0\x1f\xda\x01"
PPS = b"\x68\xce\x3c\x80"


def mdat_frames(count: int, with_sei: bool = True, **sei_kw) -> bytes:
    out = lp(SPS) + lp(PPS)
    for i in range(count):
        if with_sei:
            out += lp(sei_nal(sei_proto(i, **sei_kw)))
        out += lp(IDR if i == 0 else SLICE)
    return out


def mp4(count=10, timescale=30000, entries=None, mdhd_version=0, **kw) -> bytes:
    entries = entries if entries is not None else ((count, 1001),)
    return FTYP + moov(timescale, entries, mdhd_version) + box(b"mdat", mdat_frames(count, **kw))


# ---------------------------------------------------------------- the seed set
seeds: dict[str, bytes] = {}
# Inputs that crash the product today (fuzz/README.md, Known findings). Kept out of the seed corpus so an unpatched build
# does not die while loading it; they become unit-test fixtures when the product is fixed.
regressions: dict[str, bytes] = {}

# Plain well-formed clips.
seeds["timed-10-frames"] = mp4(10)
seeds["timed-1-frame"] = mp4(1)
seeds["timed-30-frames"] = mp4(30, entries=((30, 1001),))
seeds["timed-mdhd-v1"] = mp4(8, mdhd_version=1)
seeds["timed-two-stts-entries"] = mp4(12, entries=((4, 1001), (8, 2002)))
seeds["timed-stts-short"] = mp4(10, entries=((3, 1001),))  # fewer durations than frames: 33.333 ms fallback
seeds["timed-no-sei"] = mp4(6, with_sei=False)
seeds["timed-moov-after-mdat"] = FTYP + box(b"mdat", mdat_frames(5)) + moov()
seeds["timed-free-before-moov"] = FTYP + box(b"free", bytes(40)) + moov() + box(b"mdat", mdat_frames(4))
seeds["timed-mdat-size-zero"] = FTYP + moov() + rest_box(b"mdat", mdat_frames(4))
seeds["timed-mdat-64bit-size"] = FTYP + moov() + big_box(b"mdat", mdat_frames(4))
seeds["timed-no-ftyp"] = moov() + box(b"mdat", mdat_frames(3))

# Untimed: mdat only (the sei_only fixture shape) and moov without a usable video config.
seeds["untimed-1-sei"] = box(b"mdat", lp(sei_nal(sei_proto(0))))
seeds["untimed-5-sei"] = box(b"mdat", b"".join(lp(sei_nal(sei_proto(i))) for i in range(5)))
seeds["untimed-with-slices"] = box(b"mdat", mdat_frames(4))
seeds["untimed-moov-without-avc1"] = FTYP + box(b"moov", box(b"trak", box(b"mdia", mdhd(30000)))) + box(b"mdat", mdat_frames(3))
seeds["untimed-empty-moov"] = FTYP + box(b"moov") + box(b"mdat", mdat_frames(3))

# Telemetry values at the edges.
seeds["sei-gear-park"] = mp4(3, gear=0)
seeds["sei-gear-reverse-neutral"] = mp4(3, gear=2)
seeds["sei-gear-unknown-7"] = mp4(3, gear=7)
seeds["sei-autopilot-selfdriving"] = mp4(3, ap=1)
seeds["sei-autopilot-autosteer"] = mp4(3, ap=2)
seeds["sei-autopilot-tacc"] = mp4(3, ap=3)
seeds["sei-autopilot-unknown-9"] = mp4(3, ap=9)
seeds["sei-floats-nan-inf"] = mp4(2, speed=float("nan"), accel=float("inf"), steer=float("-inf"), lat=float("nan"))
seeds["sei-floats-denormal"] = mp4(2, speed=1e-45, lat=5e-324, lon=-5e-324)
seeds["sei-floats-huge"] = mp4(2, speed=3.4e38, lat=1.7e308, lon=-1.7e308, head=1e300)
seeds["sei-seq-max"] = mp4(2, seq=(1 << 64) - 1)
seeds["sei-version-max"] = mp4(2, version=(1 << 32) - 1)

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

# Bigger: many frames, to give the mutator long NAL runs and a long stts table.
seeds["timed-300-frames"] = mp4(300, entries=tuple((1, 1001 + (i % 3)) for i in range(300)))

REG = OUT.parent.parent / "regressions" / OUT.name
for directory, group in ((OUT, seeds), (REG, regressions)):
    directory.mkdir(parents=True, exist_ok=True)
    for old in directory.glob("*"):
        old.unlink()
    for name, data in group.items():
        assert len(data) < 64 * 1024, name
        (directory / name).write_bytes(data)
    print(f"wrote {len(group)} files to {directory} ({sum(len(d) for d in group.values())} bytes)")
