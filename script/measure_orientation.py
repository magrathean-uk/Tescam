#!/usr/bin/env python3
"""Measure orientation, pixel aspect and colour of the CLI and native exports (#36).

    python3 script/measure_orientation.py <new folder outside Git> [--harness PATH]

Makes the synthetic clips (script/make_orientation_samples.py), renders them through
the CLI and, with --harness (built by script/measure_export.sh), through the native
exporter on both the Metal and the CPU composite path, then prints where every corner
mark landed and the black/white/mid values against the declared output policy.
Every path is measured on its own; none is compared with another's output.

Stops when the native exporter did not draw on the path that was asked for. Returns 1
when a picture has another size than the grid, a mark is misplaced or a value is further
from the policy than the limits below.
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
import tempfile
from pathlib import Path
from typing import Dict, Sequence, Tuple

import make_orientation_samples as samples
import orientation_measure as measure

REPO = Path(__file__).resolve().parent.parent
SIX = {
    "front": "marks-rot90", "back": "marks-rot180", "left": "marks-mirror",
    "right": "marks-rot90-mirror", "left_pillar": "marks-anamorphic", "right_pillar": "marks-rot270",
}
PATCH = {"front": "patch-709-tv", "back": "patch-601-tv", "left": "patch-709-pc", "right": "patch-untagged"}
POLICY_Y = [16, 30, 43, 71, 126, 181, 204, 218, 235]  # limited-range BT.709 luma of grey 0,16,32,64,128,192,219,235,255
# Three columns and two rows of the displayed size of the clips.
CLI_SIX_CANVAS = (3 * 480, 2 * 270)
CLI_PATCH_CANVAS = (3 * 160, 2 * 180)
# The largest differences recorded in docs/architecture/orientation-colour-measurements.md.
LUMA_LIMIT = 1
GREY_LIMIT = 2
COLOUR_LIMIT = 4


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


def run_harness(
    harness: Path, clips: Path, mapping: Dict[str, str], dest: Path, composite: str, preset: str,
) -> Tuple[Tuple[float, ...], Dict[str, Tuple[float, ...]]]:
    """Export through the native exporter; the canvas and the cells it planned."""
    # Each driver runs beside its shaders, even when given a relative path.
    harness = harness.expanduser().absolute()
    args = [str(harness), "export", str(dest), composite, preset, "1"] + [f"{c}={clips / (n + '.mp4')}" for c, n in mapping.items()]
    inputs = [clips / (name + ".mp4") for name in mapping.values()]
    before = [source.read_bytes() for source in inputs]
    with tempfile.TemporaryDirectory(prefix="tescam-measure-") as scratch:
        env = {"LLVM_PROFILE_FILE": "/dev/null", "PATH": "/usr/bin:/bin", "TMPDIR": scratch}
        out = subprocess.run(args, check=True, capture_output=True, text=True, cwd=harness.parent, env=env).stdout
        if mapping == SIX:
            # Exercise the refusal on the actual driver, including a request that could not render.
            previous = dest.read_bytes()
            for request in (args, args[:6] + [f"front={clips / 'missing.mp4'}"]):
                retry = subprocess.run(request, capture_output=True, text=True, cwd=harness.parent, env=env)
                if retry.returncode != 2 or dest.name not in retry.stderr or dest.read_bytes() != previous:
                    raise SystemExit(f"{dest.name}: the driver did not preserve an earlier measurement")
    if before != [source.read_bytes() for source in inputs]:
        raise SystemExit(f"{dest.name}: a source clip changed")
    # The exporter draws on the CPU by itself when it cannot use Metal, for example
    # without the shader file beside the harness.
    counts = re.search(r"metal_frames=(\d+) cpu_frames=(\d+)", out)
    if counts is None:
        raise SystemExit(f"{dest.name}: the harness did not say which path drew the frames")
    metal, cpu = int(counts.group(1)), int(counts.group(2))
    print(f"\n{dest.name}: {metal} frames drawn with Metal, {cpu} on the CPU")
    wanted, other = (metal, cpu) if composite == "metal" else (cpu, metal)
    if wanted == 0 or other != 0:
        raise SystemExit(f"{dest.name}: asked for the {composite} path, which did not draw every frame")
    plan = json.loads(re.search(r"PLAN (.*)", out).group(1))
    return tuple(plan["canvas"]), {camera: tuple(rect) for camera, rect in plan["cells"].items()}


def canvas_report(actual: Tuple[int, int], expected: Tuple[float, ...]) -> bool:
    """Print a size that is not the grid's. The cells alone do not show padding beside them."""
    if actual == expected:
        return True
    print("  BAD canvas {}x{}, expected {:g}x{:g}".format(*actual, *expected))
    return False


def holds_grid(frame: measure.Frame, canvas: Tuple[float, ...]) -> bool:
    """Whether every cell is in the picture. In a smaller one there is nothing to measure at some places."""
    if frame.width >= canvas[0] and frame.height >= canvas[1]:
        return True
    print("  not measured: some cells are outside the picture")
    return False


def marks_report(label: str, movie: Path, canvas: Tuple[float, ...], cells: Dict[str, Tuple[float, ...]]) -> bool:
    """Print where the marks are; False when one is misplaced or the picture is not as large as the grid."""
    frame = measure.decode_frame(movie, 0.5)
    print(f"\n{label}: {frame.width}x{frame.height}")
    passed = canvas_report((frame.width, frame.height), canvas)
    if not holds_grid(frame, canvas):
        return False
    for camera, name in SIX.items():
        picture = measure.fit_rect(cells[camera], samples.DISPLAY_WIDTH, samples.DISPLAY_HEIGHT)
        results = measure.measure_marks(frame, picture)
        placed = all(r.ok(4) for r in results)
        passed = passed and placed
        flag = "ok " if placed else "BAD"
        found = " ".join("{}={}".format(r.name.split("-")[0][0] + r.name.split("-")[1][0], "-" if r.found is None else "{:.0f}x{:.0f}@{:.0f},{:.0f}".format(r.found[2], r.found[3], r.found[0] - picture[0], r.found[1] - picture[1])) for r in results)
        print(f"  {flag} {camera:12s} {name:20s} {found}")
    return passed


def patch_report(label: str, movie: Path, canvas: Tuple[float, ...], cells: Dict[str, Tuple[float, ...]]) -> bool:
    """Print the measured values; False when one is outside its limit or the picture is not as large as the grid."""
    frame = measure.decode_frame(movie, 0.5)
    width, height, planes = measure.decode_yuv_planes(movie, 0.5)
    print(f"\n{label}: {frame.width}x{frame.height}")
    passed = canvas_report((frame.width, frame.height), canvas)
    if not holds_grid(frame, canvas):
        return False
    for camera, name in PATCH.items():
        x, y, w, h = cells[camera]
        grey = measure.patch_values(frame, (x, y, w, h))
        colour = measure.patch_values(frame, (x, y, w, h), True)
        luma = [row[1] for row in measure.yuv_patch_values(width, height, planes, (x, y, w / 2, h))]
        worst = lambda rows: max(max(abs(a - b) for a, b in zip(e, m)) for e, m in rows)
        within = (
            max(abs(a - b) for a, b in zip(luma, POLICY_Y)) <= LUMA_LIMIT
            and worst(grey) <= GREY_LIMIT and worst(colour) <= COLOUR_LIMIT
        )
        passed = passed and within
        flag = "ok " if within else "BAD"
        print(f"  {flag} {camera:6s} {name:14s} Y@grey {luma} (policy {POLICY_Y})  grey RGB max err {worst(grey)}  colour RGB max err {worst(colour)}")
    return passed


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

    passed = []
    cli_six = out / "cli-six.mp4"
    render_cli(clips, SIX, cli_six, "sixcam")
    six_cells = {c: ((i % 3) * 480, (i // 3) * 270, 480, 270) for i, c in enumerate(SIX)}
    passed.append(marks_report("CLI six cameras", cli_six, CLI_SIX_CANVAS, six_cells))
    cli_patch = out / "cli-patch.mp4"
    render_cli(clips, PATCH, cli_patch, "sixcam")
    patch_cells = {c: ((i % 3) * 160, (i // 3) * 180, 160, 180) for i, c in enumerate(PATCH)}
    passed.append(patch_report("CLI patches", cli_patch, CLI_PATCH_CANVAS, patch_cells))

    if options.harness:
        for composite in ("metal", "cpu"):
            movie = out / f"native-six-{composite}.mp4"
            canvas, cells = run_harness(options.harness, clips, SIX, movie, composite, "maxQualityHEVC")
            passed.append(marks_report(f"native {composite} six cameras", movie, canvas, cells))
            for preset in ("maxQualityHEVC", "maxQualityH264"):
                movie = out / f"native-patch-{preset}-{composite}.mp4"
                canvas, cells = run_harness(options.harness, clips, PATCH, movie, composite, preset)
                passed.append(patch_report(f"native {composite} {preset} patches", movie, canvas, cells))
    if not all(passed):
        print("\nAt least one measurement is outside its limit (BAD above).", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
