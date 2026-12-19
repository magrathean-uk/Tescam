#!/usr/bin/env python3
"""Synthetic orientation and colour fixtures for #36 (FFmpeg only, no real footage).

    python3 script/make_orientation_samples.py ~/dev/cache/tescam-footage-b/orient

The destination must not exist yet and must be outside a Git checkout.

Orientation clips (``marks-*.mp4``) all DISPLAY the same upright 480x270 picture
once their rotation/mirror metadata is applied exactly once: a grey field with an
asymmetric mark in each corner (top-left red 60x40, top-right green 20x20,
bottom-left blue 30x20, bottom-right white 40x10). Their stored pixels are the
inverse transform of that picture, so a reader that ignores the metadata shows a
turned or mirrored image of a different size. ``marks-anamorphic`` is stored 240x270 with a 2:1 sample aspect ratio and
displays the same picture. ``marks-portrait-*`` display the
same picture turned a quarter, so the upright size is 270x480.

Colour clips (``patch-*.mp4``) show nine horizontal bands; the left half is grey at
0, 16, 32, 64, 128, 192, 219, 235, 255 and the right half a saturated or skin-tone
colour (PATCH_COLOURS) stored as limited or
full range YUV with BT.709, BT.601 or no colour tags.
"""
from __future__ import annotations

import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

DISPLAY_WIDTH = 480
DISPLAY_HEIGHT = 270
FIELD_GREY = 0x80
# (x, y, w, h, colour name, RGB) in the upright picture.
MARKS: Tuple[Tuple[str, int, int, int, int, Tuple[int, int, int]], ...] = (
    ("top-left", 0, 0, 60, 40, (255, 0, 0)),
    ("top-right", DISPLAY_WIDTH - 20, 0, 20, 20, (0, 255, 0)),
    ("bottom-left", 0, DISPLAY_HEIGHT - 20, 30, 20, (0, 0, 255)),
    ("bottom-right", DISPLAY_WIDTH - 40, DISPLAY_HEIGHT - 10, 40, 10, (255, 255, 255)),
)
COLOUR_NAMES = {(255, 0, 0): "red", (0, 255, 0): "lime", (0, 0, 255): "blue", (255, 255, 255): "white"}

# name -> (filter that turns the upright picture into the stored pixels, ffmpeg input
# options that write the display matrix). Applying the matrix to the stored pixels
# must give the upright picture back.
ORIENTATIONS: Dict[str, Tuple[str, List[str]]] = {
    "upright": ("null", []),
    "rot90": ("transpose=1", ["-display_rotation:v:0", "90"]),
    "rot180": ("hflip,vflip", ["-display_rotation:v:0", "180"]),
    "rot270": ("transpose=2", ["-display_rotation:v:0", "270"]),
    "mirror": ("hflip", ["-display_hflip:v:0"]),
    "rot90-mirror": ("hflip,transpose=1", ["-display_rotation:v:0", "90", "-display_hflip:v:0"]),
}
# Portrait display: the upright picture turned a quarter on top of the metadata.
PORTRAIT: Dict[str, Tuple[str, List[str]]] = {
    "portrait-rot90": ("null", ["-display_rotation:v:0", "90"]),
    "portrait-rot270": ("null", ["-display_rotation:v:0", "270"]),
}

PATCH_LEVELS = (0, 16, 32, 64, 128, 192, 219, 235, 255)
# Colour patches share the bands (right half), one per band: a matrix or primaries
# mix-up shows here but never on the neutral greys.
PATCH_COLOURS = (
    (255, 0, 0), (0, 255, 0), (0, 0, 255), (255, 255, 0), (0, 255, 255),
    (255, 0, 255), (200, 40, 40), (224, 172, 105), (40, 120, 200),
)


def marks_source(duration: int) -> str:
    chain = [f"color=c=0x{FIELD_GREY:02x}{FIELD_GREY:02x}{FIELD_GREY:02x}:s={DISPLAY_WIDTH}x{DISPLAY_HEIGHT}:r=30:d={duration}"]
    for _name, x, y, w, h, rgb in MARKS:
        chain.append(f"drawbox=x={x}:y={y}:w={w}:h={h}:color=0x{rgb[0]:02x}{rgb[1]:02x}{rgb[2]:02x}:t=fill")
    return ",".join(chain)


def patch_source(duration: int, width: int = 160, height: int = 180) -> str:
    band = height // len(PATCH_LEVELS)
    chain = [f"color=c=black:s={width}x{band * len(PATCH_LEVELS)}:r=30:d={duration}"]
    for index, level in enumerate(PATCH_LEVELS):
        chain.append(f"drawbox=x=0:y={index * band}:w={width // 2}:h={band}:color=0x{level:02x}{level:02x}{level:02x}:t=fill")
        r, g, b = PATCH_COLOURS[index]
        chain.append(f"drawbox=x={width // 2}:y={index * band}:w={width // 2}:h={band}:color=0x{r:02x}{g:02x}{b:02x}:t=fill")
    return ",".join(chain)


def band_centres(width: int = 160, height: int = 180) -> List[Tuple[int, int, int]]:
    band = height // len(PATCH_LEVELS)
    return [(width // 2, index * band + band // 2, level) for index, level in enumerate(PATCH_LEVELS)]


def _run(args: Sequence[str]) -> None:
    subprocess.run(["ffmpeg", "-v", "error", "-y", "-nostdin", *args], check=True)


def _encode_flags(matrix: Optional[str], full_range: bool) -> List[str]:
    flags = ["-c:v", "libx264", "-preset", "ultrafast", "-g", "30", "-bf", "0"]
    if matrix is not None:
        trc = "bt709" if matrix == "bt709" else "smpte170m"
        prim = "bt709" if matrix == "bt709" else "smpte170m"
        flags += ["-colorspace", matrix, "-color_primaries", prim, "-color_trc", trc]
    flags += ["-color_range", "pc" if full_range else "tv"] if matrix is not None else []
    return flags


def make_marks(dest: Path, name: str, stored_filter: str, display_args: Sequence[str]) -> Path:
    plain = dest / f"_stored-{name}.mp4"
    final = dest / f"marks-{name}.mp4"
    vf = f"{stored_filter},scale=out_color_matrix=bt709:out_range=tv,format=yuv420p"
    _run(["-f", "lavfi", "-i", marks_source(2), "-vf", vf, "-pix_fmt", "yuv420p", *_encode_flags("bt709", False), str(plain)])
    _run([*display_args, "-i", str(plain), "-c", "copy", str(final)])
    plain.unlink()
    return final


def make_anamorphic(dest: Path) -> Path:
    """Stored 240x270 with a 2:1 sample aspect ratio: displays as the 480x270 picture."""
    final = dest / "marks-anamorphic.mp4"
    vf = "scale=240:270,setsar=2,scale=out_color_matrix=bt709:out_range=tv,format=yuv420p"
    _run(["-f", "lavfi", "-i", marks_source(2), "-vf", vf, "-pix_fmt", "yuv420p", *_encode_flags("bt709", False), str(final)])
    return final


def make_patch(dest: Path, name: str, matrix: Optional[str], full_range: bool) -> Path:
    final = dest / f"patch-{name}.mp4"
    out_matrix = matrix or "bt709"
    out_range = "pc" if full_range else "tv"
    vf = f"format=rgb24,scale=out_color_matrix={out_matrix}:out_range={out_range},format=yuv420p"
    _run(["-f", "lavfi", "-i", patch_source(2), "-vf", vf, "-pix_fmt", "yuv420p", *_encode_flags(matrix, full_range), str(final)])
    return final


def main(argv: Sequence[str]) -> int:
    if len(argv) != 2:
        print(__doc__)
        return 2
    dest = Path(argv[1]).expanduser().resolve()
    if dest.exists():
        print(f"{dest} already exists; choose a new folder", file=sys.stderr)
        return 2
    repo = Path(__file__).resolve().parent.parent
    if repo in dest.parents or dest == repo:
        print("destination must be outside the Git checkout", file=sys.stderr)
        return 2
    dest.mkdir(parents=True)
    for name, (stored_filter, display_args) in {**ORIENTATIONS, **PORTRAIT}.items():
        print(make_marks(dest, name, stored_filter, display_args))
    print(make_anamorphic(dest))
    for name, matrix, full in (("709-tv", "bt709", False), ("601-tv", "smpte170m", False), ("709-pc", "bt709", True), ("untagged", None, False)):
        print(make_patch(dest, name, matrix, full))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
