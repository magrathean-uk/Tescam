"""Measure the synthetic corner-mark and patch clips of ``make_orientation_samples.py``.

Pure standard library; frames come from FFmpeg as raw RGB24. Used by
``tests/test_orientation_colour.py`` and for the measurements recorded in
``docs/architecture/orientation-colour-measurements.md``.
"""
from __future__ import annotations

import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Dict, List, Optional, Sequence, Tuple

from make_orientation_samples import DISPLAY_HEIGHT, DISPLAY_WIDTH, MARKS, PATCH_COLOURS, PATCH_LEVELS, band_centres  # type: ignore[import-not-found]

Rect = Tuple[float, float, float, float]  # x, y, w, h


@dataclass(frozen=True)
class Frame:
    width: int
    height: int
    data: bytes

    def pixel(self, x: int, y: int) -> Tuple[int, int, int]:
        offset = (y * self.width + x) * 3
        return self.data[offset], self.data[offset + 1], self.data[offset + 2]


def probe_size(path: Path, ffprobe: str = "ffprobe") -> Tuple[int, int]:
    out = subprocess.run(
        [ffprobe, "-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", str(path)],
        check=True, capture_output=True, text=True,
    ).stdout.strip()
    width, height = out.split(",")[:2]
    return int(width), int(height)


def decode_frame(path: Path, seconds: float = 0.5, ffmpeg: str = "ffmpeg", extra_vf: str = "") -> Frame:
    """One RGB24 frame, decoded by FFmpeg (which applies the display matrix once)."""
    # FFmpeg autorotates on decode, so the frame has the displayed size.
    probe = subprocess.run(
        [ffmpeg, "-v", "error", "-nostdin", "-ss", f"{seconds}", "-i", str(path), "-frames:v", "1",
         *(["-vf", extra_vf] if extra_vf else []), "-pix_fmt", "rgb24", "-f", "image2pipe", "-vcodec", "ppm", "-"],
        check=True, capture_output=True,
    ).stdout
    return parse_ppm(probe)


def parse_ppm(blob: bytes) -> Frame:
    # P6\n<w> <h>\n255\n<data>
    parts = blob.split(b"\n", 3)
    if parts[0] != b"P6":
        raise ValueError("not a P6 image")
    width, height = (int(v) for v in parts[1].split())
    return Frame(width, height, parts[3][: width * height * 3])


def decode_yuv_planes(path: Path, seconds: float = 0.5, ffmpeg: str = "ffmpeg") -> Tuple[int, int, bytes]:
    """Raw yuv420p planes without any colour conversion (Y, then U, then V)."""
    width, height = probe_size(path)
    blob = subprocess.run(
        [ffmpeg, "-v", "error", "-nostdin", "-noautorotate", "-ss", f"{seconds}", "-i", str(path), "-frames:v", "1",
         "-pix_fmt", "yuv420p", "-f", "rawvideo", "-"],
        check=True, capture_output=True,
    ).stdout
    return width, height, blob


def fit_rect(cell: Rect, source_w: float, source_h: float) -> Rect:
    """Aspect fit without cropping, centred (the rule both renderers use)."""
    x, y, w, h = cell
    scale = min(w / source_w, h / source_h)
    fw, fh = source_w * scale, source_h * scale
    return (x + (w - fw) / 2, y + (h - fh) / 2, fw, fh)


def expected_mark_rects(display: Rect) -> Dict[str, Rect]:
    """Where each mark must be in a frame whose upright picture occupies ``display``."""
    x0, y0, w, h = display
    sx, sy = w / DISPLAY_WIDTH, h / DISPLAY_HEIGHT
    return {name: (x0 + x * sx, y0 + y * sy, mw * sx, mh * sy) for name, x, y, mw, mh, _rgb in MARKS}


def _near(pixel: Tuple[int, int, int], target: Tuple[int, int, int], tolerance: int) -> bool:
    return all(abs(a - b) <= tolerance for a, b in zip(pixel, target))


def find_mark(frame: Frame, rgb: Tuple[int, int, int], search: Rect, tolerance: int = 70) -> Optional[Rect]:
    """Bounding box (x, y, w, h) of pixels near ``rgb`` inside ``search``; None if absent."""
    sx, sy, sw, sh = search
    x0, y0 = max(0, int(sx)), max(0, int(sy))
    x1, y1 = min(frame.width, int(sx + sw) + 1), min(frame.height, int(sy + sh) + 1)
    min_x = min_y = 10 ** 9
    max_x = max_y = -1
    count = 0
    for y in range(y0, y1):
        row = frame.data[(y * frame.width + x0) * 3:(y * frame.width + x1) * 3]
        for i in range(0, len(row), 3):
            if abs(row[i] - rgb[0]) <= tolerance and abs(row[i + 1] - rgb[1]) <= tolerance and abs(row[i + 2] - rgb[2]) <= tolerance:
                x = x0 + i // 3
                min_x, max_x = min(min_x, x), max(max_x, x)
                min_y, max_y = min(min_y, y), max(max_y, y)
                count += 1
    if count == 0:
        return None
    return (float(min_x), float(min_y), float(max_x - min_x + 1), float(max_y - min_y + 1))


@dataclass(frozen=True)
class MarkResult:
    name: str
    expected: Rect
    found: Optional[Rect]

    def ok(self, tolerance: float) -> bool:
        if self.found is None:
            return False
        ex, ey, ew, eh = self.expected
        fx, fy, fw, fh = self.found
        # Centre within tolerance and each side within tolerance (scaling and codec blur).
        return (
            abs((fx + fw / 2) - (ex + ew / 2)) <= tolerance
            and abs((fy + fh / 2) - (ey + eh / 2)) <= tolerance
            and abs(fw - ew) <= tolerance
            and abs(fh - eh) <= tolerance
        )


def measure_marks(frame: Frame, display: Rect, margin: float = 6.0) -> List[MarkResult]:
    """Find every mark where the upright picture (``display``) says it must be.

    Each colour is searched in its own quadrant of the display rect, padded by
    ``margin`` pixels, so a mark in the wrong corner is reported absent rather than
    found elsewhere.
    """
    x0, y0, w, h = display
    results = []
    for name, _x, _y, _w, _h, rgb in MARKS:
        expected = expected_mark_rects(display)[name]
        right = "right" in name
        bottom = "bottom" in name
        qx = x0 + (w / 2 if right else 0) - (margin if not right else 0)
        qy = y0 + (h / 2 if bottom else 0) - (margin if not bottom else 0)
        search = (qx, qy, w / 2 + margin, h / 2 + margin)
        results.append(MarkResult(name, expected, find_mark(frame, rgb, search)))
    return results


def report(results: Sequence[MarkResult]) -> str:
    lines = []
    for r in results:
        found = "missing" if r.found is None else "x={:.0f} y={:.0f} {:.0f}x{:.0f}".format(*r.found)
        lines.append("{:13s} expected x={:.0f} y={:.0f} {:.0f}x{:.0f}  found {}".format(r.name, *r.expected, found))
    return "\n".join(lines)


def patch_values(frame: Frame, region: Rect, colours: bool = False) -> List[Tuple[Tuple[int, ...], Tuple[int, int, int]]]:
    """(expected RGB, measured RGB) at each band centre of the picture rect ``region``:
    the grey half by default, the colour half with ``colours``."""
    x0, y0, w, h = region
    out = []
    for index, level in enumerate(PATCH_LEVELS):
        expected = PATCH_COLOURS[index] if colours else (level, level, level)
        cx = int(x0 + w * (0.75 if colours else 0.25))
        cy = int(y0 + (index + 0.5) * h / len(PATCH_LEVELS))
        out.append((expected, frame.pixel(cx, cy)))
    return out


def yuv_patch_values(width: int, height: int, blob: bytes, region: Rect, levels: Sequence[int] = PATCH_LEVELS) -> List[Tuple[int, int, int, int]]:
    """(level, Y, U, V) at each band centre of raw yuv420p planes."""
    x0, y0, w, h = region
    luma = blob[: width * height]
    cw, ch = (width + 1) // 2, (height + 1) // 2
    u_plane = blob[width * height: width * height + cw * ch]
    v_plane = blob[width * height + cw * ch: width * height + 2 * cw * ch]
    out = []
    for index, level in enumerate(levels):
        cx = int(x0 + w / 2)
        cy = int(y0 + (index + 0.5) * h / len(levels))
        out.append((level, luma[cy * width + cx], u_plane[(cy // 2) * cw + cx // 2], v_plane[(cy // 2) * cw + cx // 2]))
    return out


__all__ = [name for name in dir() if not name.startswith("_")]
_ = band_centres
