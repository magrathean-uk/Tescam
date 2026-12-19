#!/usr/bin/env python3
"""Measure orientation, pixel aspect and colour of the CLI and native exports (#36).

    python3 script/measure_orientation.py <new folder outside Git> [--harness PATH]

Makes the synthetic clips (script/make_orientation_samples.py), renders them through
the CLI and, with --harness (built by script/measure_export.sh), through the native
exporter on both the Metal and the CPU composite path, then prints where every corner
mark landed and the black/white/mid values against the declared output policy.
Every path is measured on its own; none is compared with another's output.
"""
from __future__ import annotations

import argparse
import contextlib
import io
import json
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Dict, List, Sequence, Tuple

import make_orientation_samples as samples
import orientation_measure as measure

REPO = Path(__file__).resolve().parent.parent
SIX = {
    "front": "marks-rot90", "back": "marks-rot180", "left": "marks-mirror",
    "right": "marks-rot90-mirror", "left_pillar": "marks-anamorphic", "right_pillar": "marks-rot270",
}
PATCH = {"front": "patch-709-tv", "back": "patch-601-tv", "left": "patch-709-pc", "right": "patch-untagged"}
POLICY_Y = [16, 30, 43, 71, 126, 181, 204, 218, 235]  # limited-range BT.709 luma of grey 0,16,32,64,128,192,219,235,255


def render_cli(clips: Path, mapping: Dict[str, str], dest: Path, profile: str, mode: str = "evidence-hevc") -> None:
    source = dest.parent / (dest.stem + "-src")
    source.mkdir()
    for camera, name in mapping.items():
        shutil.copy(clips / f"{name}.mp4", source / f"2026-01-01_00-00-00-{camera}.mp4")
    subprocess.run(
        [sys.executable, str(REPO / "tescam.py"), str(source), "--output", str(dest), "--start", "2026-01-01 00:00:00",
         "--end", "2026-01-01 00:00:01", "--mode", mode, "--profile", profile, "--loglevel", "error"],
        check=True, stdout=subprocess.DEVNULL,
    )


def run_harness(harness: Path, clips: Path, mapping: Dict[str, str], dest: Path, composite: str, preset: str) -> Dict[str, Tuple[float, ...]]:
    args = [str(harness), "export", str(dest), composite, preset, "1"] + [f"{c}={clips / (n + '.mp4')}" for c, n in mapping.items()]
    out = subprocess.run(args, check=True, capture_output=True, text=True, cwd=harness.parent, env={"LLVM_PROFILE_FILE": "/dev/null", "PATH": "/usr/bin:/bin"}).stdout
    plan = json.loads(re.search(r"PLAN (.*)", out).group(1))
    return {camera: tuple(rect) for camera, rect in plan["cells"].items()}


def marks_report(label: str, movie: Path, cells: Dict[str, Tuple[float, ...]]) -> None:
    frame = measure.decode_frame(movie, 0.5)
    print(f"\n{label}: {frame.width}x{frame.height}")
    for camera, name in SIX.items():
        picture = measure.fit_rect(cells[camera], samples.DISPLAY_WIDTH, samples.DISPLAY_HEIGHT)
        results = measure.measure_marks(frame, picture)
        flag = "ok " if all(r.ok(4) for r in results) else "BAD"
        found = " ".join("{}={}".format(r.name.split("-")[0][0] + r.name.split("-")[1][0], "-" if r.found is None else "{:.0f}x{:.0f}@{:.0f},{:.0f}".format(r.found[2], r.found[3], r.found[0] - picture[0], r.found[1] - picture[1])) for r in results)
        print(f"  {flag} {camera:12s} {name:20s} {found}")


def patch_report(label: str, movie: Path, cells: Dict[str, Tuple[float, ...]]) -> None:
    frame = measure.decode_frame(movie, 0.5)
    width, height, planes = measure.decode_yuv_planes(movie, 0.5)
    print(f"\n{label}: {frame.width}x{frame.height}")
    for camera, name in PATCH.items():
        x, y, w, h = cells[camera]
        grey = measure.patch_values(frame, (x, y, w, h))
        colour = measure.patch_values(frame, (x, y, w, h), True)
        luma = [row[1] for row in measure.yuv_patch_values(width, height, planes, (x, y, w / 2, h))]
        worst = lambda rows: max(max(abs(a - b) for a, b in zip(e, m)) for e, m in rows)
        print(f"  {camera:6s} {name:14s} Y@grey {luma} (policy {POLICY_Y})  grey RGB max err {worst(grey)}  colour RGB max err {worst(colour)}")


def main(argv: Sequence[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--harness", type=Path)
    options = parser.parse_args(argv)
    folder = options.folder.expanduser().resolve()
    with contextlib.redirect_stdout(io.StringIO()):
        status = samples.main(["make", str(folder / "clips")]) if not folder.exists() else 2
    if status != 0:
        print("folder must not exist yet", file=sys.stderr)
        return 2
    clips = folder / "clips"
    out = folder / "out"
    out.mkdir()

    cli_six = out / "cli-six.mp4"
    render_cli(clips, SIX, cli_six, "sixcam")
    width, height = measure.probe_size(cli_six)
    marks_report("CLI six cameras", cli_six, {c: ((i % 3) * 480, (i // 3) * 270, 480, 270) for i, c in enumerate(SIX)})
    cli_patch = out / "cli-patch.mp4"
    render_cli(clips, PATCH, cli_patch, "sixcam")
    patch_cells = {c: ((i % 3) * 160, (i // 3) * 180, 160, 180) for i, c in enumerate(PATCH)}
    patch_report("CLI patches", cli_patch, patch_cells)

    if options.harness:
        for composite in ("metal", "cpu"):
            movie = out / f"native-six-{composite}.mov"
            cells = run_harness(options.harness, clips, SIX, movie, composite, "editFriendlyProRes")
            marks_report(f"native {composite} six cameras", movie, cells)
            for preset in ("maxQualityHEVC", "editFriendlyProRes"):
                movie = out / f"native-patch-{preset}-{composite}.mov"
                cells = run_harness(options.harness, clips, PATCH, movie, composite, preset)
                patch_report(f"native {composite} {preset} patches", movie, cells)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
