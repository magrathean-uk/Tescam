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
from datetime import datetime, timedelta
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
from typing import Dict, List
import unittest
from unittest.mock import patch

from tescam_cli.cli import main
from tescam_cli.composer import (
    CoverageGap,
    RenderCoverageGaps,
    NORMAL_END_GRACE_SECONDS,
    coverage_gaps,
    compose,
    select_clip_sets,
)
from tescam_cli.ffmpeg_tools import (
    MAX_INLINE_GRAPH_CHARACTERS,
    FfmpegRunner,
    MediaProbe,
    _end_with_late_picture,
    find_holes,
    graph_file_option,
    with_graph_in_file,
)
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
            self.assertEqual(probe_stream(back)["frames"], 99)  # one less than the movie
            output, layout, collector = self.render(
                root, {Camera.FRONT: front, Camera.BACK: back, Camera.RIGHT_REPEATER: right},
                fps=25.0, trim_start=0.0, trim_end=4.0, set_duration=4.0,
            )
            cells = layout.cell_by_camera
            stream = probe_stream(output)
            self.assertAlmostEqual(stream["duration"], 4.0, delta=0.05)
            self.assertEqual(stream["frames"], 100)
            # The last back frame, number 99 at 3.96 s, is the only held one.
            back_levels = frame_brightness(output, cells[Camera.BACK])
            right_levels = frame_brightness(output, cells[Camera.RIGHT_REPEATER])
            self.assertEqual((len(back_levels), len(right_levels)), (100, 100))
            self.assertGreater(min(back_levels), 40)
            # Frame 81 is at 3.24 s and frame 82 at 3.28 s.
            self.assertGreater(min(right_levels[:82]), 40)
            self.assertLess(max(right_levels[82:]), 25)
            gaps, = [event.gaps for event in collector.events if isinstance(event, RenderCoverageGaps)]
            self.assertCountEqual(
                [(gap.camera, gap.reason, gap.start, gap.end) for gap in gaps],
                [(Camera.LEFT_REPEATER, "absent", 0.0, 4.0), (Camera.RIGHT_REPEATER, "ended", 3.25, 4.0)],
            )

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
        """A 4 s set from 2 s on: a trim cannot extend or discard the last picture’s hold."""
        cases = {
            # name: length and rate of the back camera, where its black starts in the movie
            "before the end": (2.2, "25", 0.45),
            "at the last picture": (2.04, "25", 0.29),
            "between the last picture and the end": (2.002, "24000/1001", 0.252),
            "at the end": (2.0, "25", 0.25),
            "grace ends exactly on an output frame": (1.95, "20", 0.20),
            "inside the grace": (1.9, "20", 0.15),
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
                self.assertEqual(shown, [i / 25 < black_from - 1e-6 for i in range(50)])
                self.assertTrue(all(
                    value > 40 for value in frame_brightness(output, layout.cell_by_camera[Camera.FRONT])
                ))

    def test_sound_without_pictures_does_not_lengthen_the_movie(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back = root / "front.mp4", root / "back.mp4"
            make_clip(front, 1, "25")
            subprocess.run(
                ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                 "-i", "anullsrc=d=4", "-c:a", "aac", str(back)],
                check=True,
            )
            ffprobe, start = Path(shutil.which("ffprobe")), datetime(2026, 1, 1)

            def select(files: Dict[Camera, Path]) -> SelectedSet:
                chosen, = select_clip_sets(
                    [ClipSet("2026-01-01_00-00-00", start, files)], start, start + timedelta(minutes=5), ffprobe
                )
                return chosen

            alone = select({Camera.BACK: back})
            self.assertEqual((alone.duration, alone.duration_assumed), (60.0, True))
            both = select({Camera.FRONT: front, Camera.BACK: back})
            self.assertFalse(both.duration_assumed)
            self.assertAlmostEqual(both.duration, 1.0, delta=0.05)

            output, layout, _ = self.render(
                root, {Camera.FRONT: front, Camera.BACK: back}, fps=25.0,
                trim_start=both.trim_start, trim_end=both.trim_end, set_duration=both.duration,
            )
            stream = probe_stream(output)
            self.assertEqual(stream["frames"], 25)
            self.assertAlmostEqual(stream["duration"], 1.0, delta=0.05)
            self.assertGreater(tile_brightness(output, 0.9, layout.cell_by_camera[Camera.FRONT]), 40)
            self.assertLess(tile_brightness(output, 0.9, layout.cell_by_camera[Camera.BACK]), 20)

    def test_trim_into_a_hole_keeps_the_camera_in_step(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back = root / "front.mp4", root / "back.mp4"
            make_numbered_clip(front)
            make_numbered_clip(back, "lt(t,1)+gte(t,3)")
            self.assertEqual(probe_stream(back)["frames"], 30)
            for trim in (1.1, 2.0, 2.995):
                output, layout, collector = self.render(
                    root, {Camera.FRONT: front, Camera.BACK: back},
                    fps=10.0, trim_start=trim, trim_end=5.0, set_duration=5.0,
                )
                stream = probe_stream(output)
                self.assertAlmostEqual(stream["duration"], 5.0 - trim, delta=0.05)
                start = round(trim * 10)
                self.assertEqual(stream["frames"], 50 - start)
                gaps = [
                    gap for event in collector.events if isinstance(event, RenderCoverageGaps)
                    for gap in event.gaps if gap.camera == Camera.BACK
                ]
                self.assertEqual(len(gaps), 1)
                self.assertAlmostEqual(gaps[0].start, max(0, 1.25 - trim))
                self.assertAlmostEqual(gaps[0].end, 3 - trim)
                for camera in (Camera.FRONT, Camera.BACK):
                    values = frame_brightness(output, layout.cell_by_camera[camera])
                    self.assertEqual(len(values), 50 - start)
                    for frame, level in enumerate(values, start):
                        at = trim + (frame - start) / 10
                        if camera == Camera.BACK and 1.25 <= at < 3:
                            self.assertLess(level, 25, f"hole at frame {frame}")
                        else:
                            picture = 9 if camera == Camera.BACK and frame < 13 else frame
                            self.assertAlmostEqual(level, 36 + 4 * picture, delta=1.5, msg=f"{camera} at {frame}")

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

                values = {camera: frame_brightness(output, cells[camera]) for camera in (Camera.FRONT, Camera.BACK)}

                def brightness(camera, second):
                    return values[camera][round(second * 10)]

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
                for second in shown:
                    self.assertFalse(any(gap.start <= second < gap.end for gap in reported), f"{name}: {second}")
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
            # At 2.03 the 2.0 s picture is still on screen. Frame 21 comes at 2.1.
            self.assertAlmostEqual(tile_brightness(output, 0.0, cell), 36 + 4 * 20, delta=1.5)
            # 1.02 s into the movie is 3.05 s in the clip: frame 30.
            self.assertAlmostEqual(tile_brightness(output, 1.02, cell), 36 + 4 * 30, delta=1.5)


def make_white_clip(path: Path, seconds: int, frames_kept: str = "1", group: int = 250) -> None:
    """White at 10 fps; frames can be left out. A new group of ``group`` frames decodes by itself."""
    subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
            "-i", f"color=white:size=64x48:rate=10:duration={seconds}", "-vf", f"select='{frames_kept}'",
            "-fps_mode", "vfr", "-c:v", "libx264", "-preset", "ultrafast", "-bf", "0", "-g", str(group),
            "-pix_fmt", "yuv420p", str(path),
        ],
        check=True,
    )


def damage_frames(path: Path, first: int, count: int) -> None:
    """Make stored frames undecodable; the file still lists them with their times."""
    listed = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "packet=pos,size", "-of", "csv=p=0", str(path)],
        check=True, capture_output=True, text=True,
    ).stdout.split()
    data = bytearray(path.read_bytes())
    for line in listed[first:first + count]:
        size, position = (int(value) for value in line.strip(",").split(","))
        data[position + 4:position + size] = b"\xff" * (size - 4)
    path.write_bytes(data)


def frame_brightness(movie: Path, cell) -> List[float]:
    """Mean brightness of one cell in every frame of the movie."""
    out = subprocess.run(
        [
            "ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(movie),
            "-vf", f"crop={cell.width}:{cell.height}:{cell.x}:{cell.y},signalstats,metadata=print:file=-",
            "-f", "null", "-",
        ],
        check=True, capture_output=True, text=True,
    ).stdout
    return [float(value) for value in re.findall(r"YAVG=([0-9.]+)", out)]


class RecordingRunner(FfmpegRunner):
    def __init__(self) -> None:
        super().__init__()
        self.commands: List[List[str]] = []

    def run(self, args, cwd=None):
        self.commands.append(list(args))
        return super().run(args, cwd)


# Three pictures at the start of every second. The last of them is held for 0.1 s and the
# grace of 0.25 s, so each second is black from 0.55 s on.
BURSTS = "lt(mod(n,10),3)"


@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg/ffprobe required")
class ManyHolesTests(unittest.TestCase):
    """However many holes a clip has, the movie shows every picture between them."""

    render = ShortStreamTailTests.render

    def assert_bursts(self, shown: List[float], first_second: int, full_seconds: int = 0) -> None:
        for frame, value in enumerate(shown):
            second, rest = first_second + frame // 10, frame % 10
            # Rounding decides about the frames at both ends of a hole.
            if rest in (5, 9) and second >= full_seconds:
                continue
            is_shown = second < full_seconds or rest < 5
            self.assertTrue(value > 200 if is_shown else value < 25, f"frame {frame}: {value}")

    def test_pictures_between_holes_stay_in_the_movie(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front = root / "front.mp4"
            make_white_clip(front, 102)
            for gaps, full in ((99, 2), (100, 1), (101, 0)):
                back = root / f"back{gaps}.mp4"
                make_white_clip(back, 102, f"lt(n,{full * 10})+{BURSTS}")
                for trim_start in (0, 99):
                    with self.subTest(gaps=gaps, trim_start=trim_start):
                        output, layout, collector = self.render(
                            root, {Camera.FRONT: front, Camera.BACK: back}, fps=10.0,
                            trim_start=trim_start, trim_end=102, set_duration=102.0,
                        )
                        shown = frame_brightness(output, layout.cell_by_camera[Camera.BACK])
                        self.assertEqual(len(shown), (102 - trim_start) * 10)
                        self.assert_bursts(shown, trim_start, full)
                        self.assertGreater(min(frame_brightness(output, layout.cell_by_camera[Camera.FRONT])), 200)
                        reported = [
                            gap for event in collector.events if isinstance(event, RenderCoverageGaps)
                            for gap in event.gaps if gap.camera == Camera.BACK
                        ]
                        # The clip ends after its last burst, which is one gap more.
                        self.assertEqual(len(reported), gaps + 1 if trim_start == 0 else 3)
                        self.assertLess(max(gap.end - gap.start for gap in reported), 0.75)
                        output.unlink()

    def test_pictures_that_do_not_decode_leave_the_others_between_the_holes(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            front, back = root / "front.mp4", root / "back.mp4"
            make_white_clip(front, 102)
            make_white_clip(back, 102, BURSTS, group=3)
            damage_frames(back, first=100 * 3, count=3)  # the pictures of second 100
            runner = RecordingRunner()
            with patch("tescam_cli.composer.FfmpegRunner", return_value=runner):
                output, layout, collector = self.render(
                    root, {Camera.FRONT: front, Camera.BACK: back}, fps=10.0,
                    trim_start=0, trim_end=102, set_duration=102.0,
                )
            self.assertEqual(sum("concat" not in command for command in runner.commands), 2)  # rendered once more
            shown = frame_brightness(output, layout.cell_by_camera[Camera.BACK])
            self.assertEqual(len(shown), 1020)
            self.assert_bursts(shown[:1000], 0)
            self.assertLess(max(shown[1000:1009]), 25)
            self.assert_bursts(shown[1010:], 101)
            last = [event for event in collector.events if isinstance(event, RenderCoverageGaps)][-1]
            self.assertEqual(
                [(gap.camera, round(gap.start, 2), round(gap.end, 2)) for gap in last.gaps], [(Camera.BACK, 99.55, 101.0)]
            )

    def test_a_graph_too_long_for_a_command_line_goes_into_a_file(self):
        with TemporaryDirectory() as temp:
            root = Path(temp)
            clips = {
                camera: root / f"{camera.value}.mp4"
                for camera in (Camera.FRONT, Camera.BACK, Camera.LEFT_REPEATER, Camera.RIGHT_REPEATER)
            }
            make_white_clip(clips[Camera.FRONT], 200, BURSTS)
            for path in list(clips.values())[1:]:
                shutil.copy(clips[Camera.FRONT], path)
            runner = RecordingRunner()
            with patch("tescam_cli.composer.FfmpegRunner", return_value=runner):
                output, layout, _ = self.render(root, clips, fps=10.0, trim_start=0, trim_end=200, set_duration=200.0)
            self.assertNotIn("-filter_complex", runner.commands[0])
            self.assertLess(sum(len(part) + 3 for part in runner.commands[0]), 32_767)
            for camera in clips:
                values = frame_brightness(output, layout.cell_by_camera[camera])
                self.assertEqual(len(values), 2000)
                self.assert_bursts(values, 0)


class HoleListTests(unittest.TestCase):
    def test_every_hole_is_kept_by_itself(self):
        for count in (99, 100, 101, 1500):
            shown = [second + frame / 25 for second in range(count + 1) for frame in range(5)]
            holes = find_holes(shown)
            self.assertEqual(len(holes), count)
            self.assertEqual([hole.resumes for hole in holes], [float(second) for second in range(1, count + 1)])

    def test_the_option_follows_the_release(self):
        for version, option in (
            ("6.1.1-3ubuntu5", "-filter_complex_script"), ("n6.1", "-filter_complex_script"),
            ("7.0", "-/filter_complex"), ("n7.1.5", "-/filter_complex"), ("8.0.1-full_build", "-/filter_complex"),
            ("N-118193-g5f38c82536", "-/filter_complex"), ("2026-01-05-git-1", "-/filter_complex"), (None, "-/filter_complex"),
        ):
            self.assertEqual(graph_file_option(version), option, version)

    def test_a_version_that_comes_late_still_counts(self):
        command = ["ffmpeg", "-filter_complex", "x" * (MAX_INLINE_GRAPH_CHARACTERS + 1), "out.mp4"]
        with TemporaryDirectory() as temp, patch("tescam_cli.ffmpeg_tools.ffmpeg_version", side_effect=[None, "6.1"]):
            moved = with_graph_in_file(command, Path(temp))
            file, = Path(temp).iterdir()
            self.assertEqual(moved, ["ffmpeg", "-filter_complex_script", str(file), "out.mp4"])
            self.assertEqual(file.read_text(encoding="utf-8"), command[2])

    def test_sparse_and_uneven_picture_holds_match_the_app(self):
        fixture = Path(__file__).resolve().parents[1] / "fixtures" / "domain" / "picture_coverage.json"
        cases = json.loads(fixture.read_text())
        for case in cases["reordered"]:
            self.assertAlmostEqual(_end_with_late_picture(case["declared"], case["last"], case["usual"]), case["end"])
        for case in cases["spacing"]:
            with self.subTest(case["name"]):
                holes = find_holes(case["pictures"], case["end"])
                spans = [[round(hole.black_from, 3), min(hole.resumes, case["end"])] for hole in holes]
                self.assertEqual(spans, case["black"])


class CoverageGapTests(unittest.TestCase):
    def selected(self, root: Path, files: Dict[Camera, Path], duration=10.0, trim_start=0.0, trim_end=10.0, stamp="a", minute=0):
        clip_set = ClipSet(stamp, datetime(2026, 1, 1, 0, minute), files)
        return SelectedSet(clip_set, duration, trim_start, trim_end)

    def test_gaps_are_placed_on_the_output_clock_and_merge_across_parts(self):
        both = [Camera.FRONT, Camera.BACK]
        with TemporaryDirectory() as temp:
            root = Path(temp)
            readable, durations, sets = {}, {}, []

            def part(stamp, *, back, back_ends=10.0, back_reads=True, front_reads=True):
                files = {Camera.FRONT: root / f"{stamp}-front.mp4"}
                if back:
                    files[Camera.BACK] = root / f"{stamp}-back.mp4"
                for camera, path in files.items():
                    path.write_bytes(b"x")
                    readable[path] = front_reads if camera == Camera.FRONT else back_reads
                    durations[path] = 10.0 if camera == Camera.FRONT else back_ends
                sets.append(self.selected(root, files, stamp=stamp, minute=len(sets)))

            part("a", back=False)
            part("b", back=False, front_reads=False)  # another camera in between
            part("c", back=True, back_ends=6.0)
            part("d", back=False)
            part("e", back=True, back_reads=False)
            part("f", back=True)
            part("g", back=False)
            gaps = coverage_gaps(sets, both, readable, durations)
        self.assertEqual(gaps, [
            CoverageGap(Camera.BACK, "a", 0.0, 20.0, "absent"),
            CoverageGap(Camera.FRONT, "b", 10.0, 20.0, "unreadable"),
            CoverageGap(Camera.BACK, "c", 26.25, 30.0, "ended"),
            CoverageGap(Camera.BACK, "d", 30.0, 40.0, "absent"),
            CoverageGap(Camera.BACK, "e", 40.0, 50.0, "unreadable"),
            CoverageGap(Camera.BACK, "g", 60.0, 70.0, "absent"),
        ])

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

    def test_a_trim_never_fills_a_known_late_start(self):
        fixture = Path(__file__).resolve().parents[1] / "fixtures" / "domain" / "picture_coverage.json"
        with TemporaryDirectory() as temp:
            clip = Path(temp) / "back.mp4"
            clip.touch()
            for case in json.loads(fixture.read_text())["starts"]:
                with self.subTest(case):
                    selected = self.selected(Path(temp), {Camera.BACK: clip}, trim_start=case["trim"])
                    gaps = coverage_gaps(
                        [selected], [Camera.BACK], {clip: True}, {clip: 10.0}, first_pictures={clip: case["first"]}
                    )
                    expected = [CoverageGap(Camera.BACK, "a", 0.0, case["first"] - case["trim"], "late")]
                    self.assertEqual(gaps, expected if case["black"] else [])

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
