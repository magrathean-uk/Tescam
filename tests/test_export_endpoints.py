"""Short-stream tail policy of the CLI renderer (#13).

Real FFmpeg on tiny synthetic clips: a camera that ends early renders black
from its end, a missing camera is black throughout, healthy cameras keep
playing, and the output keeps the full part duration.
"""
from __future__ import annotations

import json
import re
import shutil
import subprocess
from contextlib import redirect_stdout
from datetime import datetime
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Dict, List
import unittest

from tescam_cli.cli import main
from tescam_cli.composer import (
    CoverageGap,
    RenderCoverageGaps,
    NORMAL_END_GRACE_SECONDS,
    clips_without_retained_picture,
    coverage_gaps,
    compose,
)
from tescam_cli.ffmpeg_tools import MediaProbe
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


def frame_brightness(movie: Path, cell) -> List[float]:
    """Mean brightness of one cell in every frame of the movie."""
    result = subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(movie),
            "-vf", f"crop={cell.width}:{cell.height}:{cell.x}:{cell.y},signalstats,metadata=print:file=-",
            "-f", "null", "-",
        ],
        check=True, capture_output=True, text=True,
    )
    return [float(value) for value in re.findall(r"YAVG=([0-9.]+)", result.stdout)]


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

    def test_plan_and_movie_agree_when_the_trim_starts_near_the_end_of_a_camera(self):
        """A 4 s set from 2 s on: the picture is held only when one is left behind the trim start."""
        cases = {
            # name: length and rate of the back camera, where its black starts in the movie
            "before the end": (2.2, "25", 0.45),
            "at the last picture": (2.04, "25", 0.29),
            "between the last picture and the end": (2.002, "24000/1001", 0.0),
            "at the end": (2.0, "25", 0.0),
            "inside the grace": (1.9, "25", 0.0),
            "at the end of the grace": (1.75, "20", 0.0),
            "beyond the grace": (1.5, "25", 0.0),
        }
        stamp = "2026-01-01_00-00-00"
        for name, (length, rate, black_from) in cases.items():
            with self.subTest(name), TemporaryDirectory() as temp:
                root = Path(temp)
                source = root / "clips"
                source.mkdir()
                front, back = source / f"{stamp}-front.mp4", source / f"{stamp}-back.mp4"
                make_clip(front, 4, "25")
                make_clip(back, length, rate)

                printed = StringIO()
                with redirect_stdout(printed):
                    self.assertEqual(main([str(source), "--start", "2026-01-01 00:00:02", "--dry-run-json"]), 0)
                manifest = json.loads(printed.getvalue())
                planned = [gap for gap in manifest["coverage"]["black_intervals"] if gap["camera"] == "back"]
                self.assertEqual([gap["reason"] for gap in planned], ["ended"])
                self.assertAlmostEqual(planned[0]["start"], black_from, delta=0.002)
                self.assertAlmostEqual(planned[0]["end"], 2.0, delta=0.002)

                output, layout, collector = self.render(
                    root, {Camera.FRONT: front, Camera.BACK: back},
                    fps=25.0, trim_start=2.0, trim_end=4.0, set_duration=4.0,
                )
                warned = [
                    gap for event in collector.events if isinstance(event, RenderCoverageGaps)
                    for gap in event.gaps if gap.camera == Camera.BACK
                ]
                self.assertEqual(len(warned), 1)
                self.assertAlmostEqual(warned[0].start, planned[0]["start"], places=5)
                self.assertAlmostEqual(warned[0].end, planned[0]["end"], places=5)
                self.assertEqual(manifest["selection"]["rendered_duration"], 2.0)
                stream = probe_stream(output)
                self.assertEqual(stream["frames"], 50)
                self.assertAlmostEqual(stream["duration"], 2.0, delta=0.01)

                shown = [value > 40 for value in frame_brightness(output, layout.cell_by_camera[Camera.BACK])]
                self.assertEqual(shown[0], black_from > 0.0, "first frame")
                self.assertEqual(shown, sorted(shown, reverse=True), "black to the end once it is black")
                # A frame lasts 0.04 s, and pictures land on whole frames.
                self.assertAlmostEqual(sum(shown) / 25.0, black_from, delta=0.041 if black_from else 0.0)
                self.assertTrue(all(
                    value > 40 for value in frame_brightness(output, layout.cell_by_camera[Camera.FRONT])
                ))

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
                    # The command line has no picture to hold when the trim starts behind the last one.
                    black_from = case.get("cli_black_from", case["black_from"])
                    if black_from is None:
                        self.assertEqual(gaps, [])
                    else:
                        self.assertEqual(len(gaps), 1)
                        self.assertAlmostEqual(gaps[0].start, black_from - case["trim_start"], places=6)
                        self.assertAlmostEqual(gaps[0].end, case["trim_end"] - case["trim_start"], places=6)

    def test_the_last_picture_decides_whether_one_is_left_to_hold(self):
        back = Path("back.mp4")
        selected = self.selected(Path("."), {Camera.BACK: back}, trim_start=2.0)
        cases = {
            "a picture exactly at the trim start": (1.5, 2.0, set()),
            "pictures behind the stated end": (1.5, 2.4, set()),
            "the last one is just before the trim start": (2.02, 1.98, {back}),
            "unknown, and the clip ends at the trim start": (2.0, None, {back}),
            "unknown, and the clip goes on": (2.02, None, set()),
            "nothing is known": (None, None, set()),
        }
        for name, (duration, last_picture, expected) in cases.items():
            with self.subTest(name):
                last_pictures = {} if last_picture is None else {back: last_picture}
                self.assertEqual(
                    clips_without_retained_picture(selected, [Camera.FRONT, Camera.BACK], {back: duration}, last_pictures),
                    expected,
                )

    def test_a_short_rest_without_a_picture_is_reported_although_the_camera_ends_within_the_grace(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            back = root / "back.mp4"
            back.write_bytes(b"x")
            selected = self.selected(root, {Camera.BACK: back}, trim_start=9.95)
            gaps = coverage_gaps([selected], [Camera.BACK], {back: True}, {back: 9.9})
            self.assertEqual([gap.reason for gap in gaps], ["ended"])
            self.assertAlmostEqual(gaps[0].start, 0.0)
            self.assertAlmostEqual(gaps[0].end, 0.05)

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
