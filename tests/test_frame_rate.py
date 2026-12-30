"""Frame-rate rule (#39): shared fixture, CLI plan exposure, real timestamps."""
from __future__ import annotations

import math
import json
import shutil
import subprocess
import unittest
from datetime import datetime
from pathlib import Path
from tempfile import TemporaryDirectory

from tescam_cli.composer import compose, part_frame_counts, resolve_selection_fps
from tescam_cli.ffmpeg_tools import MediaProbe
from tescam_cli.frame_rate import DEFAULT_EXPORT_FPS, resolve_export_fps
from tescam_cli.layouts import build_camera_layout_plan
from tescam_cli.models import Camera, ClipSet, ComposePlan, Dimensions, EncoderPlan, SelectedSet

FIXTURE = Path(__file__).resolve().parent.parent / "fixtures" / "domain" / "frame_rate.json"
HAVE_FFMPEG = bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))
ENCODER = EncoderPlan("test", ["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p"], "mp4", "x264 test")


class FrameRateRuleTests(unittest.TestCase):
    def test_shared_fixture_cases(self):
        fixture = json.loads(FIXTURE.read_text())
        self.assertEqual(fixture["default_fps"], DEFAULT_EXPORT_FPS)
        self.assertGreaterEqual(len(fixture["cases"]), 8)
        for case in fixture["cases"]:
            with self.subTest(case["name"]):
                resolved = resolve_export_fps(case["rates"])
                expected = case["expected"]
                self.assertEqual(resolved.fps, expected["fps"])
                self.assertEqual(resolved.source, expected["source"])
                self.assertEqual(resolved.mixed, expected["mixed"])
                self.assertEqual(resolved.accepted_rates, expected["accepted_rates"])
                self.assertEqual(resolved.ignored_sources, expected["ignored_sources"])

    def test_non_finite_rates_are_ignored(self):
        self.assertEqual(resolve_export_fps([float("nan"), float("inf")]).source, "default")

    def test_manifest_block_is_additive_and_names_the_policy(self):
        block = resolve_export_fps([24, 36.027]).manifest()
        self.assertEqual(block["fps"], 36.027)
        self.assertTrue(block["mixed"])
        self.assertEqual(block["policy"], "highest-accepted-metadata-rate-else-36.027")


class PartFrameCountTests(unittest.TestCase):
    def test_cumulative_rounding_tracks_the_selected_total(self):
        for fps in (36.027, 29.97, 24.0, 60.0):
            for part in (0.5, 1.0, 2.0, 59.9):
                with self.subTest(fps=fps, part=part):
                    counts = part_frame_counts([part] * 500, fps)
                    total = part * 500
                    self.assertLessEqual(abs(sum(counts) - total * fps), 0.5 + 1e-6)
                    for count in counts:
                        self.assertGreaterEqual(count, 1)
                        self.assertLessEqual(abs(count - part * fps), 1.0 + 1e-6)

    def test_rounding_noise_never_asks_a_clip_for_a_frame_it_lacks(self):
        # 0.58 s at 25 fps end on half a frame, so noise in the sum decided about the next part.
        self.assertEqual(part_frame_counts([0.58, 60.0, 60.0], 25.0), [15, 1500, 1500])
        for fps in (24.0, 25.0, 30.0, 60.0):
            for hundredths in range(1, 1000):
                durations = [hundredths / 100, 60.0, 60.0, 59.9]
                for duration, count in zip(durations, part_frame_counts(durations, fps)):
                    # A source of this length has a frame at 0, 1/fps, 2/fps ... before its end.
                    self.assertLessEqual(count, math.ceil(round(duration * fps, 6)), (fps, durations))

    def test_uneven_parts_never_drift_and_tiny_parts_keep_one_frame(self):
        durations = [0.004, 1.3, 7.77, 0.2, 60.0]
        counts = part_frame_counts(durations, 36.027)
        self.assertEqual(counts[0], 1)
        self.assertLessEqual(abs(sum(counts) - sum(durations) * 36.027), 1.5)

    def test_short_parts_get_the_frames_of_the_shared_cases(self):
        cases = json.loads((FIXTURE.parent / "part_frames.json").read_text(encoding="utf-8"))["cases"]
        self.assertTrue(cases)
        for case in cases:
            with self.subTest(case["name"]):
                counts = part_frame_counts(case["seconds"], case["fps"])
                self.assertEqual(counts, case["cli_parts"])
                self.assertEqual(sum(counts), case["cli_frames"])
                # What the contract promises: never more than half a frame short, and
                # longer by at most a frame for each part shorter than one.
                excess = sum(counts) - sum(case["seconds"]) * case["fps"]
                short = sum(seconds * case["fps"] < 1 for seconds in case["seconds"])
                self.assertGreaterEqual(excess, -0.5)
                self.assertLessEqual(excess, 0.5 + short)


class FakeProbe:
    def __init__(self, rates):
        self.rates = rates

    def has_video_stream(self, _ffprobe, path):
        return True

    def fps_metadata(self, _ffprobe, path):
        return self.rates.get(path.name)


class SelectionRateTests(unittest.TestCase):
    def selection(self, root: Path, names):
        files = {}
        for camera, name in names.items():
            path = root / name
            path.write_bytes(b"x")
            files[camera] = path
        clip_set = ClipSet("2026-01-01_00-00-00", datetime(2026, 1, 1), files)
        return [SelectedSet(clip_set, 60.0, 0.0, 60.0)]

    def test_highest_rate_wins_regardless_of_camera_order(self):
        with TemporaryDirectory() as temp:
            selected = self.selection(Path(temp), {Camera.FRONT: "f.mp4", Camera.BACK: "b.mp4"})
            for rates in ({"f.mp4": 24.0, "b.mp4": 36.027}, {"f.mp4": 36.027, "b.mp4": 24.0}):
                resolved = resolve_selection_fps(Path("/x"), selected, media_probe=FakeProbe(rates))
                self.assertEqual(resolved.fps, 36.027)
                self.assertTrue(resolved.mixed)

    def test_missing_metadata_uses_default_and_unrendered_cameras_do_not_count(self):
        with TemporaryDirectory() as temp:
            selected = self.selection(Path(temp), {Camera.FRONT: "f.mp4", Camera.LEFT: "l.mp4"})
            probe = FakeProbe({"l.mp4": 59.0})
            only_front = resolve_selection_fps(Path("/x"), selected, cameras=[Camera.FRONT], media_probe=probe)
            self.assertEqual((only_front.fps, only_front.source), (36.027, "default"))
            both = resolve_selection_fps(Path("/x"), selected, media_probe=probe)
            self.assertEqual(both.fps, 59.0)


@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg/ffprobe required")
class RealTimestampTests(unittest.TestCase):
    """Render synthetic clips and inspect the real output frame timestamps."""

    def make(self, path: Path, rate: str, seconds: float, set_rate_metadata: bool = True) -> None:
        command = [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
            "-i", f"testsrc2=size=64x48:rate={rate}:duration={seconds}",
            "-c:v", "libx264", "-pix_fmt", "yuv420p",
        ]
        subprocess.run([*command, str(path)], check=True)

    def frame_times(self, movie: Path):
        out = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries", "frame=pts_time",
             "-of", "csv=p=0", str(movie)],
            check=True, capture_output=True, text=True,
        ).stdout.split()
        # Some ffprobe versions end an item with a comma.
        items = (item.rstrip(",") for item in out)
        return [float(item) for item in items if item]

    def render(self, root: Path, clips, parts, starts=None):
        dims = {camera: Dimensions(64, 48) for camera in clips[0]}
        layout = build_camera_layout_plan("legacy4", list(dims), dims)
        selected = []
        for index, (files, duration, start) in enumerate(zip(clips, parts, starts or [0.0] * len(parts))):
            clip_set = ClipSet(f"2026-01-01_00-0{index}-00", datetime(2026, 1, 1, 0, index), files)
            selected.append(SelectedSet(clip_set, start + duration, start, start + duration))
        probe = MediaProbe()
        resolved = resolve_selection_fps(Path(shutil.which("ffprobe")), selected, cameras=layout.cameras, media_probe=probe)
        output = root / "out.mp4"
        plan = ComposePlan(
            source_dir=root, output_file=output, ffmpeg=Path(shutil.which("ffmpeg")),
            ffprobe=Path(shutil.which("ffprobe")), layout=layout, fps=resolved.fps, encoder=ENCODER,
            selected_sets=selected, workdir=root / "work", keep_workdir=False,
            loglevel="error", media_probe=probe,
        )
        compose(plan)
        return resolved, self.frame_times(output)

    def test_fractional_rate_many_short_parts_do_not_drift(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            clips, parts = [], []
            for index in range(12):
                front = root / f"f{index}.mp4"
                if index == 0:
                    self.make(front, "30000/1001", 1.0)
                else:
                    shutil.copyfile(clips[0][Camera.FRONT], front)
                clips.append({Camera.FRONT: front})
                parts.append(0.99)
            resolved, times = self.render(root, clips, parts)
            self.assertEqual(resolved.fps, 29.97)
            self.assertAlmostEqual(times[0], 0.0, places=3)
            self.assertTrue(all(earlier < later for earlier, later in zip(times, times[1:])), times)
            # A part of 0.99 s is 29.67 frames long. The movie follows the selected
            # total of 11.88 s; rounding every part up would give 360 frames.
            total = times[-1] + 1 / resolved.fps
            self.assertLessEqual(abs(total - 11.88), 1.0 / resolved.fps)
            self.assertEqual(len(times), 356)

    def test_a_part_shorter_than_a_frame_shows_its_own_pictures_in_every_cell(self):
        """Every clip has a grey of its own, so each cell says which clip it shows."""
        def grey(part, camera):
            return 60 + 40 * part + (20 if camera == Camera.BACK else 0)

        cameras = (Camera.FRONT, Camera.BACK)
        for parts, starts, frames in (
            ([1.0, 0.004], [0.0, 0.0], [25, 1]),
            ([0.004, 1.0], [0.0, 0.0], [1, 24]),
            # Starts between two pictures, which are 0.04 s apart.
            ([0.004, 1.0], [0.505, 0.0], [1, 24]),
            ([1.0, 0.004, 1.0], [0.0, 0.0, 0.0], [25, 1, 24]),
        ):
            with self.subTest(parts=parts, starts=starts), TemporaryDirectory() as temp:
                root = Path(temp)
                clips = []
                for part in range(len(parts)):
                    files = {camera: root / f"{part}-{camera.value}.mp4" for camera in cameras}
                    for camera, path in files.items():
                        shade = "0x" + f"{grey(part, camera):02x}" * 3
                        subprocess.run(
                            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                             "-i", f"color=c={shade}:size=64x48:rate=25:duration=1", "-pix_fmt", "yuv420p",
                             "-c:v", "libx264", str(path)], check=True,
                        )
                    clips.append(files)
                _resolved, times = self.render(root, clips, parts, starts)
                for index, time in enumerate(times):
                    self.assertAlmostEqual(time, index / 25, places=3)
                shown = []
                for left in (0, 64):  # front, then back
                    cell = subprocess.run(
                        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(root / "out.mp4"), "-vf",
                         f"crop=64:48:{left}:0,scale=1:1,format=rgb24", "-f", "rawvideo", "pipe:1"],
                        check=True, capture_output=True,
                    ).stdout
                    shown.append(cell[::3])
                wanted = [part for part, count in enumerate(frames) for _ in range(count)]
                for camera, cell in zip(cameras, shown):
                    self.assertEqual(len(cell), len(wanted))
                    for index, part in enumerate(wanted):
                        self.assertAlmostEqual(cell[index], grey(part, camera), delta=5, msg=f"{camera} frame {index}")

    def test_a_part_shorter_than_a_frame_shows_the_picture_on_screen_at_its_start(self):
        """Also of a camera slower than the movie, and during the last picture of a clip."""
        with TemporaryDirectory() as temp:
            root = Path(temp)
            fast = root / "fast.mp4"
            self.make(fast, "36", 2.0)
            for rate, start in ((12, 0.51), (24, 0.529), (25, 0.529), (24, 1.98), (12, 1.95), (12, 0.0)):
                with self.subTest(rate=rate, start=start):
                    slow = root / f"slow-{rate}.mp4"
                    # The brightness is 40 + 3 x picture number.
                    if not slow.exists():
                        subprocess.run(
                            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                             "-i", f"color=size=64x48:rate={rate}:duration=2", "-vf",
                             "format=yuv420p,geq=lum='40+3*N':cb=128:cr=128", "-c:v", "libx264", "-qp", "1", str(slow)],
                            check=True,
                        )
                    (root / "out.mp4").unlink(missing_ok=True)
                    self.render(root, [{Camera.FRONT: fast, Camera.BACK: slow}], [0.004], [start])
                    planes = subprocess.run(
                        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(root / "out.mp4"),
                         "-vf", "crop=64:48:64:0", "-pix_fmt", "yuv420p", "-f", "rawvideo", "pipe:1"],
                        check=True, capture_output=True,
                    ).stdout
                    self.assertEqual(len(planes), 64 * 48 * 3 // 2)
                    self.assertAlmostEqual(planes[64 * 24 + 32], 40 + 3 * int(start * rate + 1e-6), delta=1)

    def test_a_part_shorter_than_a_frame_inside_a_hole_is_black(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            clip = root / "f.mp4"
            # No pictures from 0.5 s to 1.52 s; the part ends just before they go on.
            subprocess.run(
                ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                 "-i", "color=c=white:size=64x48:rate=25:duration=2", "-vf", "select='lt(t,0.5)+gte(t,1.519)'",
                 "-fps_mode", "passthrough", "-c:v", "libx264", "-bf", "0", "-pix_fmt", "yuv420p", str(clip)],
                check=True,
            )
            self.render(root, [{Camera.FRONT: clip}], [0.004], [1.5])
            pictures = subprocess.run(
                ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(root / "out.mp4"),
                 "-vf", "scale=1:1,format=gray", "-f", "rawvideo", "pipe:1"], check=True, capture_output=True,
            ).stdout
            self.assertEqual(len(pictures), 1)
            self.assertLess(pictures[0], 5)

    def test_mixed_rates_use_the_highest_and_keep_duration(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back = root / "f.mp4", root / "b.mp4"
            self.make(front, "24", 3.0)
            self.make(back, "36", 3.0)
            resolved, times = self.render(root, [{Camera.FRONT: front, Camera.BACK: back}], [3.0])
            self.assertEqual((resolved.fps, resolved.mixed), (36.0, True))
            self.assertAlmostEqual(times[0], 0.0, places=3)
            self.assertAlmostEqual(times[-1] + 1 / 36.0, 3.0, delta=0.06)
            self.assertAlmostEqual(len(times), 108, delta=2)


if __name__ == "__main__":
    unittest.main()
