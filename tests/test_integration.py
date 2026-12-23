from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest


REAL_FOOTAGE_ENV = "TESCAM_REAL_FOOTAGE_SOURCE"
REAL_FOOTAGE_RENDER_ENV = "TESCAM_REAL_FOOTAGE_RENDER"


def _real_footage_render_opted_in() -> bool:
    """The render test is heavier than the planner test (~3 s wall +
    ~10 MB output for a 2-second window). Require an explicit opt-in
    via ``TESCAM_REAL_FOOTAGE_RENDER`` so routine
    ``unittest discover`` runs are not slowed even when the source
    folder happens to be present.
    """
    raw = os.environ.get(REAL_FOOTAGE_RENDER_ENV, "")
    return raw.strip().lower() in {"1", "true", "yes", "y", "on"}


def _real_footage_source() -> Path | None:
    """Return the folder named in ``TESCAM_REAL_FOOTAGE_SOURCE``, or ``None``.

    There is no default folder: recordings are private, so a run reads them
    only when somebody names them.
    """
    explicit = os.environ.get(REAL_FOOTAGE_ENV)
    if explicit:
        candidate = Path(explicit).expanduser()
        if candidate.is_dir():
            return candidate
    return None


def _probe_movie(movie: Path) -> dict:
    """Codec, width, height and seconds of the movie."""
    payload = json.loads(subprocess.run(
        ["ffprobe", "-v", "error", "-select_streams", "v:0",
         "-show_entries", "stream=codec_name,width,height:format=duration", "-of", "json", str(movie)],
        capture_output=True, text=True, check=True,
    ).stdout)
    return {**payload["streams"][0], "duration": float(payload["format"]["duration"])}


def _brightest(movie: Path, at: float, x: int, y: int, width: int, height: int) -> float:
    """The brightest point of one cell; black is 16."""
    text = subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-ss", f"{at:.3f}", "-i", str(movie), "-frames:v", "1",
         "-vf", f"crop={width}:{height}:{x}:{y},signalstats,metadata=print:key=lavfi.signalstats.YMAX:file=-",
         "-f", "null", "-"],
        capture_output=True, text=True, check=True,
    ).stdout
    return float(text.rsplit("YMAX=", 1)[1])


@unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "ffmpeg/ffprobe required")
class IntegrationTests(unittest.TestCase):
    def test_incident_sample_discovery_motion_and_existing_destination(self):
        repo_root = Path(__file__).resolve().parent.parent
        with TemporaryDirectory() as temp_dir:
            sample = Path(temp_dir) / "sample"
            command = [sys.executable, str(repo_root / "script/make_incident_sample.py"), str(sample)]
            subprocess.run(command, check=True)
            for case, counts in [("four-camera", [4, 3]), ("six-camera", [6, 5])]:
                source = sample / case
                events = subprocess.run(
                    [sys.executable, str(repo_root / "tescam.py"), str(source), "--list-events"],
                    check=True, capture_output=True, text=True,
                ).stdout
                self.assertIn("2 event(s)", events)
                self.assertIn("2026-01-01 00:00:06", events)
                self.assertIn("2026-01-01 00:00:26", events)
                plan = subprocess.run(
                    [sys.executable, str(repo_root / "tescam.py"), str(source),
                     "--event", "1", "--pre", "5", "--post", "5", "--dry-run-json"],
                    check=True, capture_output=True, text=True,
                )
                selection = json.loads(plan.stdout)["selection"]
                self.assertEqual(selection["rendered_duration"], 10.0)
                folders = sorted((source / "SavedClips").iterdir())
                self.assertEqual([len(list(folder.glob("*.mp4"))) for folder in folders], counts)
                for clip in source.rglob("*.mp4"):
                    subprocess.run(["ffmpeg", "-v", "error", "-i", str(clip), "-f", "null", "-"],
                                   check=True)
                clip = next(folders[0].glob("*front.mp4"))
                frames = subprocess.run(
                    ["ffmpeg", "-v", "error", "-i", str(clip), "-frames:v", "2", "-f", "framemd5", "-"],
                    check=True, capture_output=True, text=True,
                ).stdout
                hashes = [line.rsplit(",", 1)[-1].strip() for line in frames.splitlines() if not line.startswith("#")]
                self.assertEqual(len(hashes), 2)
                self.assertNotEqual(hashes[0], hashes[1])
            marker = sample / "keep.txt"
            marker.write_bytes(b"preserve")
            original = clip.read_bytes()
            self.assertNotEqual(subprocess.run(command, capture_output=True).returncode, 0)
            self.assertEqual(marker.read_bytes(), b"preserve")
            self.assertEqual(clip.read_bytes(), original)

    def test_cli_dry_run_json_writes_manifest_without_render(self):
        repo_root = Path(__file__).resolve().parent.parent
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir(parents=True)
            for camera in ["front", "rear", "left_repeater", "right_repeater"]:
                file_path = source / f"2026-01-01_00-00-00-{camera}.mp4"
                subprocess.run(
                    [
                        "ffmpeg",
                        "-y",
                        "-hide_banner",
                        "-loglevel",
                        "error",
                        "-f",
                        "lavfi",
                        "-i",
                        "testsrc=size=160x90:rate=10",
                        "-t",
                        "1",
                        "-c:v",
                        "libx264",
                        str(file_path),
                    ],
                    check=True,
                )
            manifest_path = root / "manifest.json"

            subprocess.run(
                [
                    sys.executable,
                    str(repo_root / "tescam.py"),
                    str(source),
                    "--dry-run-json",
                    str(manifest_path),
                    "--start",
                    "2026-01-01 00:00:00",
                    "--end",
                    "2026-01-01 00:00:01",
                    "--profile",
                    "legacy4",
                ],
                check=True,
            )

            self.assertTrue(manifest_path.exists())
            payload = json.loads(manifest_path.read_text(encoding="utf-8"))
            self.assertEqual(payload["type"], "tescam.dry-run")
            self.assertEqual(payload["scan"]["clip_set_count"], 1)
            self.assertEqual(payload["selection"]["clip_set_count"], 1)

    def test_lossless_movie_is_exact_to_the_grid(self):
        repo_root = Path(__file__).resolve().parent.parent
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            clips = []
            # The colours of the grid. A clip in others is converted, which changes its values.
            bt709 = (
                "scale=out_color_matrix=bt709:out_range=tv,format=yuv420p,"
                "setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv"
            )
            for camera, pattern in [
                ("front", "testsrc"), ("rear", "testsrc2"), ("left_repeater", "rgbtestsrc"), ("right_repeater", "mandelbrot"),
            ]:
                clips.append(source / f"2026-01-01_00-00-00-{camera}.mp4")
                subprocess.run(
                    ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
                     "-i", f"{pattern}=size=160x90:rate=25", "-t", "1", "-vf", bt709, "-c:v", "libx264", str(clips[-1])],
                    check=True,
                )
            output = root / "out.mp4"
            subprocess.run(
                [sys.executable, str(repo_root / "tescam.py"), str(source), "--output", str(output),
                 "--mode", "lossless", "--profile", "legacy4", "--loglevel", "error"],
                check=True, stdout=subprocess.DEVNULL,
            )
            movie = _probe_movie(output)
            self.assertEqual((movie["codec_name"], movie["width"], movie["height"]), ("hevc", 320, 180))
            self.assertAlmostEqual(movie["duration"], 1.0, delta=0.05)

            def pictures(paths, *options):
                inputs = [item for path in paths for item in ("-i", str(path))]
                return subprocess.run(
                    ["ffmpeg", "-hide_banner", "-loglevel", "error", *inputs, *options,
                     "-f", "rawvideo", "-pix_fmt", "yuv420p", "pipe:1"],
                    check=True, capture_output=True,
                ).stdout

            # The clips fill their cells, so the grid holds their pictures unchanged.
            grid = pictures(clips, "-filter_complex", "[0][1]hstack[top];[2][3]hstack[bottom];[top][bottom]vstack")
            self.assertEqual(len(grid), 25 * 320 * 180 * 3 // 2)
            self.assertTrue(pictures([output]) == grid, "the movie differs from the grid of its clips")

    def test_cli_substitutes_black_tile_for_corrupt_camera(self):
        repo_root = Path(__file__).resolve().parent.parent
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir(parents=True)
            for camera in ["front", "rear", "left_repeater"]:
                file_path = source / f"2026-01-01_00-00-00-{camera}.mp4"
                subprocess.run(
                    [
                        "ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi",
                        "-i", "testsrc=size=160x90:rate=25:duration=1", "-c:v", "libx264", str(file_path),
                    ],
                    check=True,
                )
            corrupt = source / "2026-01-01_00-00-00-right_repeater.mp4"
            corrupt.write_bytes(b"not-a-valid-mp4")
            # Without an end time the readable cameras decide the length.
            for name, end in [("given end", ["--end", "2026-01-01 00:00:01"]), ("no end", [])]:
                with self.subTest(name):
                    output = root / f"{name}.mp4"
                    run = subprocess.run(
                        [
                            sys.executable, str(repo_root / "tescam.py"), str(source), "--output", str(output),
                            "--start", "2026-01-01 00:00:00", *end, "--mode", "lossless", "--profile", "legacy4",
                            "--loglevel", "error",
                        ],
                        check=True, capture_output=True, text=True,
                    )
                    movie = _probe_movie(output)
                    self.assertEqual((movie["codec_name"], movie["width"], movie["height"]), ("hevc", 320, 180))
                    self.assertAlmostEqual(movie["duration"], 1.0, delta=0.05)
                    for at in (0.0, 0.5, 0.9):
                        for camera, x, y in [("front", 0, 0), ("rear", 160, 0), ("left_repeater", 0, 90)]:
                            self.assertGreater(_brightest(output, at, x, y, 160, 90), 100, f"{camera} at {at}")
                        self.assertLess(_brightest(output, at, 160, 90, 160, 90), 20, f"corrupt camera at {at}")
                    warning = run.stdout.split("Warning: 1 unreadable or missing clip(s)", 1)[1]
                    self.assertIn(corrupt.name, warning.splitlines()[1])
                    self.assertIn("right_repeater camera could not be read", warning)
                    self.assertIn("black from 0:00.0 to 0:01.0.", warning)
                    self.assertEqual(corrupt.read_bytes(), b"not-a-valid-mp4")


@unittest.skipUnless(_real_footage_source() is not None, f"real-footage source not configured (set {REAL_FOOTAGE_ENV})")
class RealFootageIntegrationTests(unittest.TestCase):
    """Opt-in tests that run against real Tesla recording data.

    Skipped on CI and on any machine where the configured source
    folder is missing. When fired, they exercise the planner end-to-
    end against real bytes — that's a different surface from the
    synthetic IntegrationTests above, which run on tiny 160×90
    lavfi clips wherever FFmpeg is available.

    These do NOT trigger an actual render — wall-clock + GB output
    would be too heavy for an autonomous loop. Render-side coverage
    stays in IntegrationTests on synthetic input.
    """

    def test_cli_dry_run_json_against_real_footage(self):
        repo_root = Path(__file__).resolve().parent.parent
        source = _real_footage_source()
        assert source is not None  # guarded by the skipUnless decorator

        with TemporaryDirectory() as temp_dir:
            manifest_path = Path(temp_dir) / "manifest.json"
            subprocess.run(
                [
                    sys.executable,
                    str(repo_root / "tescam.py"),
                    str(source),
                    "--dry-run-json",
                    str(manifest_path),
                ],
                check=True,
            )
            self.assertTrue(manifest_path.exists())
            payload = json.loads(manifest_path.read_text(encoding="utf-8"))

        # Manifest envelope.
        self.assertEqual(payload.get("type"), "tescam.dry-run")
        self.assertEqual(payload.get("schema_version"), 1)

        # Scan should find at least one clip set in real footage.
        scan = payload.get("scan", {})
        self.assertGreater(scan.get("clip_set_count", 0), 0, "real footage must produce at least one clip set")
        self.assertIn("cameras", scan)
        self.assertGreater(len(scan["cameras"]), 0, "real footage must surface at least one camera")

        # Selection block lines up with scan when no explicit time range
        # is passed; the CLI defaults to the dataset's natural range.
        selection = payload.get("selection", {})
        self.assertGreaterEqual(
            selection.get("clip_set_count", 0),
            1,
            "selection must include at least one clip set under default range",
        )
        self.assertGreater(
            selection.get("rendered_duration", 0.0),
            0.0,
            "rendered_duration must be positive on real footage",
        )

        # Layout invariants — fixture-pinned profile must surface and
        # canvas dimensions must be positive integers.
        layout = payload.get("layout", {})
        self.assertIn(layout.get("kind"), {"4up", "6up"})
        self.assertIn(layout.get("profile"), {"auto", "legacy4", "sixcam"})
        canvas = layout.get("canvas", {})
        self.assertGreater(canvas.get("width", 0), 0)
        self.assertGreater(canvas.get("height", 0), 0)

        # Probed FPS must be a sensible Tescam-ish value (the contract
        # has historically seen ~24 and ~36 from different firmware).
        # 1 < fps < 120 is the conservative envelope.
        fps = payload.get("fps")
        self.assertIsInstance(fps, (int, float))
        self.assertGreater(fps, 1.0)
        self.assertLess(fps, 120.0)


@unittest.skipUnless(
    _real_footage_source() is not None and _real_footage_render_opted_in(),
    f"real-footage render test requires a configured source AND {REAL_FOOTAGE_RENDER_ENV}=1 (heavier than planner test; ~3s wall + 10 MB output)",
)
class RealFootageRenderIntegrationTests(unittest.TestCase):
    """Opt-in real-footage render. Skipped by default — both
    `_real_footage_source()` and `TESCAM_REAL_FOOTAGE_RENDER=1`
    must hold for it to fire. CI never has either; local
    developers turn it on when validating the end-to-end ffmpeg
    pipeline against real bytes (e.g. before shipping a release
    candidate).

    The test takes the first two seconds of the first clip set, whatever
    the recording is, and uses the fastest encoder preset so the wall-clock
    stays small and the output fits comfortably in a TemporaryDirectory.
    """

    def test_cli_renders_brief_window_from_real_footage(self):
        repo_root = Path(__file__).resolve().parent.parent
        source = _real_footage_source()
        assert source is not None  # guarded by skipUnless

        def dry_run(*options: str) -> dict:
            run = subprocess.run(
                [sys.executable, str(repo_root / "tescam.py"), str(source), *options, "--dry-run-json"],
                check=True, stdout=subprocess.PIPE, text=True,
            )
            return json.loads(run.stdout)

        start = datetime.fromisoformat(dry_run()["selection"]["clip_sets"][0]["start_time"])
        window = [
            "--start", start.isoformat(timespec="seconds"),
            "--end", (start + timedelta(seconds=2)).isoformat(timespec="seconds"),
        ]
        plan = dry_run(*window)
        layout, seconds = plan["layout"], plan["selection"]["rendered_duration"]
        black = {item["camera"] for item in plan["coverage"]["black_intervals"]}
        recorded = {camera for item in plan["selection"]["clip_sets"] for camera in item["cameras"]}
        shown = [camera for camera in layout["render_order"] if camera in recorded - black]
        self.assertTrue(shown, "the first two seconds hold no complete camera")

        with TemporaryDirectory() as temp_dir:
            output = Path(temp_dir) / "render.mp4"
            subprocess.run(
                [
                    sys.executable, str(repo_root / "tescam.py"), str(source), *window, "--output", str(output),
                    "--mode", "quality", "--x265-preset", "ultrafast", "--loglevel", "error",
                ],
                check=True,
            )
            movie = _probe_movie(output)
            self.assertEqual(movie["codec_name"], "hevc", "real-footage render must produce HEVC output")
            self.assertEqual({"width": movie["width"], "height": movie["height"]}, layout["canvas"])
            self.assertAlmostEqual(movie["duration"], seconds, delta=0.1)
            for camera in shown:
                # A camera at night is dark, but never as even as a black cell.
                self.assertGreater(
                    _brightest(output, seconds / 2, **layout["cells"][camera]), 24, f"{camera} has no picture"
                )


if __name__ == "__main__":
    unittest.main()
