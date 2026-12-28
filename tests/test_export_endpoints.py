"""Short-stream tail policy of the CLI renderer (#13).

Real FFmpeg on tiny synthetic clips: a camera that ends early renders black
from its end, a missing camera is black throughout, healthy cameras keep
playing, and the output keeps the full part duration.
"""
from __future__ import annotations

import itertools
import json
import math
import re
import shutil
import subprocess
from datetime import datetime
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Dict, List
import unittest

from tescam_cli.composer import (
    CoverageGap,
    RenderCoverageGaps,
    NORMAL_END_GRACE_SECONDS,
    coverage_gaps,
    compose,
)
from tescam_cli.ffmpeg_tools import FALLBACK_PICTURE_SECONDS, MediaProbe, find_holes
from tescam_cli.layouts import build_camera_layout_plan
from tescam_cli.models import (
    Camera,
    ClipSet,
    ComposePlan,
    Dimensions,
    EncoderPlan,
    SelectedSet,
)

HAVE_FFMPEG = bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))
ENCODER = EncoderPlan(
    mode="test",
    args=["-c:v", "libx264", "-preset", "ultrafast", "-pix_fmt", "yuv420p", "-movflags", "+faststart"],
    output_extension="mp4",
    label="x264 test",
)


def make_clip(path: Path, seconds: float, rate: str) -> None:
    subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
            "-i", f"testsrc2=size=64x48:rate={rate}:duration={seconds}",
            "-c:v", "libx264", "-pix_fmt", "yuv420p", str(path),
        ],
        check=True,
    )


def make_numbered_clip(path: Path, frames_kept: str = "1") -> None:
    """5 s at 10 fps whose brightness is 36 + 4 x frame number; frames can be left out."""
    subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
            "-i", "color=size=64x48:rate=10:duration=5",
            "-vf", f"format=yuv420p,geq=lum='36+4*N':cb=128:cr=128,select='{frames_kept}'",
            "-fps_mode", "vfr", "-c:v", "libx264", "-qp", "4", "-pix_fmt", "yuv420p", str(path),
        ],
        check=True,
    )


def tile_brightness(movie: Path, at: float, cell) -> float:
    result = subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-ss", f"{at:.3f}", "-i", str(movie),
            "-frames:v", "1",
            "-vf", f"crop={cell.width}:{cell.height}:{cell.x}:{cell.y},signalstats,metadata=print:file=-",
            "-f", "null", "-",
        ],
        check=True, capture_output=True, text=True,
    )
    match = re.search(r"YAVG=([0-9.]+)", result.stdout)
    assert match, result.stdout
    return float(match.group(1))


def probe_stream(movie: Path) -> Dict[str, float]:
    out = subprocess.run(
        ["ffprobe", "-v", "error", "-count_frames", "-select_streams", "v:0",
         "-show_entries", "stream=nb_read_frames,duration", "-of", "csv=p=0", str(movie)],
        check=True, capture_output=True, text=True,
    ).stdout.strip()
    duration, frames = out.split(",")
    return {"duration": float(duration), "frames": float(frames)}


class Collector:
    def __init__(self) -> None:
        self.events: List[object] = []

    def handle_render_event(self, event) -> None:
        self.events.append(event)


@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg/ffprobe required")
class ShortStreamTailTests(unittest.TestCase):
    def render(self, root: Path, clips: Dict[Camera, Path], fps: float, trim_start: float, trim_end: float, set_duration: float):
        dims = {camera: Dimensions(64, 48) for camera in clips}
        layout = build_camera_layout_plan("legacy4", [Camera.FRONT, Camera.BACK, Camera.LEFT_REPEATER, Camera.RIGHT_REPEATER], dims)
        clip_set = ClipSet("2026-01-01_00-00-00", datetime(2026, 1, 1), clips)
        selected = [SelectedSet(clip_set, set_duration, trim_start, trim_end)]
        collector = Collector()
        output = root / "out.mp4"
        plan = ComposePlan(
            source_dir=root, output_file=output, ffmpeg=Path(shutil.which("ffmpeg")),
            ffprobe=Path(shutil.which("ffprobe")), layout=layout, fps=fps, encoder=ENCODER,
            selected_sets=selected, workdir=root / "work", keep_workdir=False,
            loglevel="error", media_probe=MediaProbe(), render_reporter=collector,
        )
        compose(plan)
        return output, layout, collector

    def test_ended_and_absent_cameras_are_black_and_duration_is_kept(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back, right = root / "front.mp4", root / "back.mp4", root / "right.mp4"
            make_clip(front, 4, "25")
            make_clip(back, 2, "25")   # ends at 2 s of a 4 s part
            make_clip(right, 4, "24")  # mixed source rate
            output, layout, collector = self.render(
                root, {Camera.FRONT: front, Camera.BACK: back, Camera.RIGHT_REPEATER: right},
                fps=25.0, trim_start=0.0, trim_end=4.0, set_duration=4.0,
            )
            stream = probe_stream(output)
            self.assertAlmostEqual(stream["duration"], 4.0, delta=0.05)
            self.assertAlmostEqual(stream["frames"], 100, delta=1)
            cells = layout.cell_by_camera
            for at in (0.5, 1.5):
                self.assertGreater(tile_brightness(output, at, cells[Camera.BACK]), 40, f"back at {at}")
            self.assertGreater(tile_brightness(output, 2.15, cells[Camera.BACK]), 40, "held inside the grace")
            for at in (2.5, 3.0, 3.9):
                self.assertLess(tile_brightness(output, at, cells[Camera.BACK]), 25, f"back stale at {at}")
            for at in (0.5, 2.5, 3.9):
                self.assertGreater(tile_brightness(output, at, cells[Camera.FRONT]), 40, f"front at {at}")
                self.assertGreater(tile_brightness(output, at, cells[Camera.RIGHT_REPEATER]), 40, f"right at {at}")
                self.assertLess(tile_brightness(output, at, cells[Camera.LEFT_REPEATER]), 25, f"absent camera at {at}")
            gaps = [event for event in collector.events if isinstance(event, RenderCoverageGaps)]
            self.assertEqual(len(gaps), 1)
            described = [gap.describe() for gap in gaps[0].gaps]
            self.assertIn("back camera ended early (clip 2026-01-01_00-00-00): black from 0:02.3 to 0:04.0.", described)
            self.assertTrue(any(text.startswith("left_repeater camera has no clip") for text in described))

    def test_camera_slightly_short_is_held_and_one_second_short_is_black_after_the_grace(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back, right = root / "front.mp4", root / "back.mp4", root / "right.mp4"
            make_clip(front, 4, "25")
            make_clip(back, 3.95, "25")   # 0.05 s short: held to the end
            make_clip(right, 3, "25")     # 1.0 s short: black after 3.25 s
            output, layout, collector = self.render(
                root, {Camera.FRONT: front, Camera.BACK: back, Camera.RIGHT_REPEATER: right},
                fps=25.0, trim_start=0.0, trim_end=4.0, set_duration=4.0,
            )
            cells = layout.cell_by_camera
            self.assertAlmostEqual(probe_stream(output)["duration"], 4.0, delta=0.05)
            for at in (3.5, 3.9):
                self.assertGreater(tile_brightness(output, at, cells[Camera.BACK]), 40, f"back held at {at}")
            self.assertGreater(tile_brightness(output, 3.15, cells[Camera.RIGHT_REPEATER]), 40, "right held inside grace")
            for at in (3.5, 3.9):
                self.assertLess(tile_brightness(output, at, cells[Camera.RIGHT_REPEATER]), 25, f"right at {at}")
            gaps = [event for event in collector.events if isinstance(event, RenderCoverageGaps)]
            described = [gap.describe() for gap in gaps[0].gaps]
            self.assertFalse(any(text.startswith("back camera") for text in described))
            self.assertIn("right_repeater camera ended early (clip 2026-01-01_00-00-00): black from 0:03.3 to 0:04.0.", described)

    def test_camera_that_ended_before_the_trim_start_is_black_for_the_whole_part(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back = root / "front.mp4", root / "back.mp4"
            make_clip(front, 4, "25")
            make_clip(back, 2, "25")
            output, layout, _ = self.render(
                root, {Camera.FRONT: front, Camera.BACK: back},
                fps=25.0, trim_start=3.0, trim_end=4.0, set_duration=4.0,
            )
            stream = probe_stream(output)
            self.assertAlmostEqual(stream["duration"], 1.0, delta=0.05)
            self.assertLess(tile_brightness(output, 0.5, layout.cell_by_camera[Camera.BACK]), 25)
            self.assertGreater(tile_brightness(output, 0.5, layout.cell_by_camera[Camera.FRONT]), 40)

    def test_trim_into_a_hole_keeps_the_camera_in_step(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back = root / "front.mp4", root / "back.mp4"
            make_numbered_clip(front)
            make_numbered_clip(back, "lt(t,1)+gte(t,3)")
            self.assertEqual(probe_stream(back)["frames"], 30)
            output, layout, _ = self.render(
                root, {Camera.FRONT: front, Camera.BACK: back},
                fps=10.0, trim_start=2.0, trim_end=5.0, set_duration=5.0,
            )
            stream = probe_stream(output)
            self.assertAlmostEqual(stream["duration"], 3.0, delta=0.05)
            self.assertEqual(stream["frames"], 30)
            cells = layout.cell_by_camera
            for at in (0.0, 0.45, 0.85):
                self.assertLess(tile_brightness(output, at, cells[Camera.BACK]), 25, f"hole at {at}")
            # Seeking to 1.95 s gives the frame at 2.0 s: frame 40 of the source.
            for at, frame in ((0.95, 30), (1.95, 40), (2.85, 49)):
                for camera in (Camera.FRONT, Camera.BACK):
                    self.assertAlmostEqual(
                        tile_brightness(output, at, cells[camera]), 36 + 4 * frame, delta=1.5, msg=f"{camera} at {at}"
                    )

    def test_sparse_pictures_do_not_hold_a_stale_one(self):
        # (pictures kept of 50 at 10 fps, seconds that show frame n, black seconds)
        cases = {
            "two": ("eq(n,0)+eq(n,40)", {0.0: 0, 0.2: 0, 4.0: 40, 4.2: 40}, (0.5, 2.0, 3.8, 4.6)),
            "three": ("lt(n,2)+eq(n,40)", {0.0: 0, 0.1: 1, 0.4: 1, 4.0: 40, 4.3: 40}, (0.6, 2.0, 3.8, 4.6)),
            "even": ("eq(n,0)+eq(n,20)+eq(n,40)", {0.0: 0, 0.2: 0, 2.0: 20, 4.0: 40}, (0.6, 1.8, 2.6, 3.8, 4.6)),
            "four": ("lt(n,2)+eq(n,20)+eq(n,40)", {0.1: 1, 2.0: 20, 2.3: 20, 4.0: 40}, (0.6, 1.8, 2.6, 3.8, 4.6)),
            "hole first": ("eq(n,0)+eq(n,30)+eq(n,31)", {0.0: 0, 0.3: 0, 3.0: 30, 3.4: 31}, (0.6, 2.0, 2.8, 3.7)),
        }
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back = root / "front.mp4", root / "back.mp4"
            make_numbered_clip(front)
            for name, (kept, shown, black) in cases.items():
                make_numbered_clip(back, kept)
                output, layout, collector = self.render(
                    root, {Camera.FRONT: front, Camera.BACK: back},
                    fps=10.0, trim_start=0.0, trim_end=5.0, set_duration=5.0,
                )
                stream, cells = probe_stream(output), layout.cell_by_camera
                self.assertEqual((stream["frames"], round(stream["duration"], 1)), (50, 5.0), name)

                def brightness(camera, second):
                    return tile_brightness(output, max(0.0, second - 0.05), cells[camera])

                for second, frame in shown.items():
                    with self.subTest(name, shown=second):
                        self.assertAlmostEqual(brightness(Camera.BACK, second), 36 + 4 * frame, delta=1.5)
                for second in black:
                    with self.subTest(name, black=second):
                        self.assertLess(brightness(Camera.BACK, second), 25)
                        self.assertAlmostEqual(
                            brightness(Camera.FRONT, second), 36 + 4 * round(second * 10), delta=1.5
                        )
                reported = [
                    gap for event in collector.events if isinstance(event, RenderCoverageGaps)
                    for gap in event.gaps if gap.camera == Camera.BACK
                ]
                for second in black:
                    self.assertTrue(any(gap.start < second < gap.end for gap in reported), f"{name}: {second}")
                output.unlink()

    def test_trim_between_two_frames_does_not_start_black(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front = root / "front.mp4"
            make_numbered_clip(front)
            output, layout, _ = self.render(
                root, {Camera.FRONT: front}, fps=30.0, trim_start=2.03, trim_end=4.03, set_duration=5.0,
            )
            stream = probe_stream(output)
            self.assertEqual(stream["frames"], 60)
            cell = layout.cell_by_camera[Camera.FRONT]
            self.assertAlmostEqual(tile_brightness(output, 0.0, cell), 36 + 4 * 21, delta=1.5)
            # 1.02 s into the movie is 3.05 s in the clip: frame 30.
            self.assertAlmostEqual(tile_brightness(output, 1.02, cell), 36 + 4 * 30, delta=1.5)


class FindHolesTests(unittest.TestCase):
    def holes(self, *shown: float, end: float = 0.0):
        return [
            (hole.last_picture, round(hole.black_from, 3), hole.resumes) for hole in find_holes(shown, end)
        ]

    def test_few_pictures_between_long_holes(self):
        alone = round(FALLBACK_PICTURE_SECONDS + NORMAL_END_GRACE_SECONDS, 3)
        self.assertEqual(self.holes(0, 3.96), [(0, alone, 3.96)])
        self.assertEqual(self.holes(0, 0.04, 3.96), [(0.04, 0.33, 3.96)])
        self.assertEqual(self.holes(0, 3.92, 3.96), [(0, 0.29, 3.92)])
        self.assertEqual(self.holes(0, 0.04, 2, 3.96), [(0.04, 0.33, 2), (2, 2.29, 3.96)])
        self.assertEqual(self.holes(0, 2, 2.04, 3.96), [(0, 0.29, 2), (2.04, 2.33, 3.96)])
        self.assertEqual(self.holes(0, 2, 4), [(0, alone, 2), (2, round(2 + alone, 3), 4)])
        self.assertEqual(self.holes(0, 30, 59.9), [(0, alone, 30), (30, round(30 + alone, 3), 59.9)])
        self.assertEqual(self.holes(0, 0.04, 0.94), [(0.04, 0.33, 0.94)])
        pair = [0, 0.04] + [6 * count for count in range(1, 10)]
        self.assertEqual([hole[0] for hole in self.holes(*pair)], pair[1:-1])
        self.assertEqual(self.holes(0, 0.04, 3.96, end=8), [(0.04, 0.33, 3.96), (3.96, 4.25, math.inf)])

    def test_continuous_and_uneven_pictures_leave_no_hole(self):
        for name, steps in {
            "two pictures": [0.04],
            "25 fps": [0.04] * 50,
            "uneven": [0.03, 0.05, 0.04, 0.1, 0.02, 0.2, 0.04],
            "same time twice": [0.0, 0.04, 0.04],
            "slow": [1.0] * 3,
            "slow and uneven": [1.0, 0.8, 1.0, 1.1],
            "slow with one early picture": [1.0] * 3 + [0.04] + [1.0] * 3,
        }.items():
            with self.subTest(name):
                self.assertEqual(self.holes(*itertools.accumulate(steps, initial=0.0)), [])

    def test_two_pictures_of_a_slow_clip_last_to_its_end(self):
        self.assertEqual(self.holes(0, 0.5, end=1.0), [])

    def test_a_hole_in_a_slow_clip_is_found(self):
        self.assertEqual(self.holes(0, 1, 2, 3, 6, 7), [(3, 4.25, 6)])


class CoverageGapTests(unittest.TestCase):
    def selected(self, root: Path, files: Dict[Camera, Path], duration=10.0, trim_start=0.0, trim_end=10.0, stamp="a", minute=0):
        clip_set = ClipSet(stamp, datetime(2026, 1, 1, 0, minute), files)
        return SelectedSet(clip_set, duration, trim_start, trim_end)

    def test_gaps_are_placed_on_the_output_clock_and_merge_across_parts(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            paths = {name: root / f"{name}.mp4" for name in ("f1", "b1", "f2")}
            for path in paths.values():
                path.write_bytes(b"x")
            first = self.selected(root, {Camera.FRONT: paths["f1"], Camera.BACK: paths["b1"]}, stamp="a")
            second = self.selected(root, {Camera.FRONT: paths["f2"]}, stamp="b", minute=1)
            readable = {path: True for path in paths.values()}
            durations = {paths["f1"]: 10.0, paths["b1"]: 6.0, paths["f2"]: 10.0}
            gaps = coverage_gaps([first, second], [Camera.FRONT, Camera.BACK], readable, durations)
            self.assertEqual(
                gaps,
                [
                    CoverageGap(Camera.BACK, "a", 6.25, 10.0, "ended"),
                    CoverageGap(Camera.BACK, "b", 10.0, 20.0, "absent"),
                ],
            )

    def test_trim_window_clips_the_gap_and_container_rounding_is_ignored(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            back, front = root / "back.mp4", root / "front.mp4"
            back.write_bytes(b"x")
            front.write_bytes(b"x")
            selected = self.selected(root, {Camera.FRONT: front, Camera.BACK: back}, trim_start=4.0, trim_end=9.0)
            readable = {back: True, front: True}
            gaps = coverage_gaps([selected], [Camera.FRONT, Camera.BACK], readable, {front: 9.9, back: 6.0})
            self.assertEqual(gaps, [CoverageGap(Camera.BACK, "a", 2.25, 5.0, "ended")])

    def test_shared_end_grace_fixture(self):
        fixture = json.loads((Path(__file__).resolve().parent.parent / "fixtures" / "domain" / "end_grace.json").read_text())
        self.assertEqual(fixture["grace_seconds"], NORMAL_END_GRACE_SECONDS)
        with TemporaryDirectory() as temp:
            root = Path(temp)
            back = root / "back.mp4"
            back.write_bytes(b"x")
            for case in fixture["cases"]:
                with self.subTest(case["name"]):
                    selected = self.selected(
                        root, {Camera.BACK: back}, duration=case["set_duration"],
                        trim_start=case["trim_start"], trim_end=case["trim_end"],
                    )
                    gaps = coverage_gaps([selected], [Camera.BACK], {back: True}, {back: case["camera_duration"]})
                    if case["black_from"] is None:
                        self.assertEqual(gaps, [])
                    else:
                        self.assertEqual(len(gaps), 1)
                        self.assertAlmostEqual(gaps[0].start, case["black_from"] - case["trim_start"], places=6)
                        self.assertAlmostEqual(gaps[0].end, case["trim_end"] - case["trim_start"], places=6)

    def test_unreadable_clip_is_black_for_the_whole_part(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            back = root / "back.mp4"
            back.write_bytes(b"x")
            selected = self.selected(root, {Camera.BACK: back})
            gaps = coverage_gaps([selected], [Camera.BACK], {back: False}, {})
            self.assertEqual(gaps, [CoverageGap(Camera.BACK, "a", 0.0, 10.0, "unreadable")])


if __name__ == "__main__":
    unittest.main()
