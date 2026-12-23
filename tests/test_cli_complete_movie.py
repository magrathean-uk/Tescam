"""What a damaged clip or a lost part does to the finished movie."""
from contextlib import redirect_stderr
from datetime import datetime, timedelta
from io import StringIO
import os
from pathlib import Path
import shutil
import subprocess
import unittest
from unittest.mock import patch

from tests.test_cli import FakeMediaProbe
from tests.test_cli_render_failures import PartRunner, TemporaryDirectory, make_source, run_main
from tests.test_domain_contract import _EventCollector, _front_and_back_plan
from tescam_cli.cli import RunPlanBuilder, dataset_range, prompt_run_options
from tescam_cli.composer import (
    RenderCoverageGaps,
    RenderUnreadableClips,
    clip_set_duration,
    compose,
    select_clip_sets,
)
from tescam_cli.ffmpeg_tools import FfmpegRunner, FfmpegRuntimeError, MediaProbe, resolve_tools, run_command
from tescam_cli.models import Camera, ClipSet, DuplicatePolicy, OutputConflictPolicy
from tescam_cli.safe_output import _publish_by_reservation

FFMPEG = shutil.which("ffmpeg")
FFPROBE = shutil.which("ffprobe")


def write_clip(path: Path, seconds: int = 4) -> bytes:
    """A clip with its index in front of the pictures."""
    subprocess.run(
        [FFMPEG, "-loglevel", "error", "-y", "-f", "lavfi", "-i", f"testsrc2=size=64x48:rate=25:duration={seconds}",
         "-c:v", "libx264", "-g", "25", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(path)],
        check=True,
    )
    return path.read_bytes()


def packet_starts(path: Path) -> list:
    listed = subprocess.run(
        [FFPROBE, "-v", "error", "-show_entries", "packet=pos", "-of", "csv=p=0", str(path)],
        check=True, capture_output=True, text=True,
    )
    return sorted(int(line.strip(",")) for line in listed.stdout.split())


@unittest.skipUnless(FFMPEG and FFPROBE, "ffmpeg/ffprobe required")
class RealMovieTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.root = Path(temp.__enter__())
        self.addCleanup(temp.cleanup)
        self.good = self.root / "good.mp4"
        self.data = write_clip(self.good)
        self.starts = packet_starts(self.good)

    def render(self, clips, runner=None, **options):
        collector, stderr = _EventCollector(), StringIO()
        plan = _front_and_back_plan(
            self.root, clips, 4.0, ffmpeg=Path(FFMPEG), ffprobe=Path(FFPROBE), media_probe=MediaProbe(),
            render_reporter=collector, ffmpeg_runner=runner,
        )
        try:
            with redirect_stderr(stderr):
                compose(plan, **options)
        finally:
            self.gaps = [
                (gap.camera, gap.reason, round(gap.start, 2), round(gap.end, 2))
                for event in collector.events if isinstance(event, RenderCoverageGaps) for gap in event.gaps
            ]
            self.unreadable = [
                path for event in collector.events if isinstance(event, RenderUnreadableClips) for path in event.paths
            ]
        return MediaProbe().frame_count(Path(FFPROBE), self.root / "out.mp4")

    def test_a_part_lost_before_the_join_keeps_the_previous_movie(self):
        class LosesAPart(FfmpegRunner):
            def run(self, args, cwd=None):
                if "concat" in args:
                    parts = Path(args[args.index("-i") + 1]).parent / "parts"
                    sorted(parts.iterdir())[1].unlink()
                return super().run(args, cwd)

        previous = self.root / "out.mp4"
        previous.write_bytes(b"the previous movie")
        with self.assertRaisesRegex(RuntimeError, "has 100 of 300 frames"):
            self.render([(self.good, self.good)] * 3, LosesAPart(), output_conflict=OutputConflictPolicy.OVERWRITE)
        self.assertEqual(previous.read_bytes(), b"the previous movie")
        self.assertEqual(list(self.root.glob(".*")), [])

    def test_a_clip_cut_between_two_pictures_is_reported(self):
        back = self.root / "back.mp4"
        back.write_bytes(self.data[: self.starts[50]])  # FFmpeg logs nothing about this one
        self.assertEqual(self.render([(self.good, back)]), 100)
        (camera, reason, start, end), = self.gaps
        self.assertEqual((camera, reason, end), (Camera.BACK, "ended", 4.0))
        self.assertAlmostEqual(start, 2.25, delta=0.2)

    def test_a_clip_without_any_picture_is_black_and_the_rest_plays(self):
        back = self.root / "back.mp4"
        for name, data in {
            "cut after its index": self.data[: self.starts[0]],
            "pictures zeroed": self.data[: self.starts[0]] + bytes(len(self.data) - self.starts[0]),
        }.items():
            with self.subTest(name):
                back.write_bytes(data)
                (self.root / "out.mp4").unlink(missing_ok=True)
                self.assertEqual(self.render([(self.good, self.good), (self.good, back)]), 200)
                self.assertEqual(self.unreadable, [back])
                self.assertEqual(self.gaps, [(Camera.BACK, "unreadable", 4.0, 8.0)])

    def test_other_failures_still_stop_the_run(self):
        class NoEncoder(FfmpegRunner):
            def run(self, args, cwd=None):
                return super().run(["nothing" if item == "libx264" else item for item in args], cwd)

        with self.assertRaises(FfmpegRuntimeError):
            self.render([(self.good, self.good)], NoEncoder())
        self.assertEqual(self.unreadable, [])
        self.assertFalse((self.root / "out.mp4").exists())


class SetLengthTests(unittest.TestCase):
    """Domain contract: a clip without a length does not lengthen its set."""

    START = datetime(2026, 1, 1, 12)

    def sets(self, root: Path, count: int):
        result = []
        for index in range(count):
            files = {camera: root / f"{index}-{camera.value}.mp4" for camera in (Camera.FRONT, Camera.BACK)}
            for path in files.values():
                path.write_bytes(b"x")
            result.append(ClipSet(str(index), self.START + timedelta(minutes=10 * index), files))
        return result

    def test_the_readable_cameras_decide(self):
        class Probe:
            lengths = {"0-front.mp4": 20.0, "0-back.mp4": None, "1-front.mp4": None, "1-back.mp4": None}

            def duration(self, _ffprobe, path):
                return self.lengths[path.name]

        with TemporaryDirectory() as temp_dir:
            sets = self.sets(Path(temp_dir), 2)
            lengths = [clip_set_duration(item, Path("ffprobe"), media_probe=Probe()) for item in sets]
        self.assertEqual(lengths, [20.0, 60.0])

    def test_a_clip_without_an_answer_stops_only_a_run_that_needs_it(self):
        class Probe:
            def duration(self, _ffprobe, path):
                if path.name == "1-back.mp4":
                    raise FfmpegRuntimeError(f"ffprobe failed for {path}")
                return 60.0

        ffprobe = Path("ffprobe")
        with TemporaryDirectory() as temp_dir:
            sets = self.sets(Path(temp_dir), 3)
            self.assertEqual(dataset_range(sets, ffprobe, Probe())[1], self.START + timedelta(minutes=21))
            for index in (0, 2):
                start = sets[index].start_time
                chosen = select_clip_sets(sets, start, start + timedelta(seconds=30), ffprobe, Probe())
                self.assertEqual([item.clip_set for item in chosen], [sets[index]])
            start = sets[1].start_time
            with self.assertRaisesRegex(FfmpegRuntimeError, "1-back.mp4"):
                select_clip_sets(sets, start, start + timedelta(seconds=30), ffprobe, Probe())


class SmallerRepairsTests(unittest.TestCase):
    @unittest.skipIf(os.name == "nt", "Windows never searches the current folder")
    def test_tools_are_found_from_inside_their_own_folder(self):
        with TemporaryDirectory() as temp_dir:
            tools = [Path(temp_dir) / name for name in ("ffmpeg", "ffprobe")]
            for tool in tools:
                tool.write_bytes(b"x")
                tool.chmod(0o755)
            self.addCleanup(os.chdir, os.getcwd())
            os.chdir(temp_dir)
            with patch.dict(os.environ, {"PATH": temp_dir}), patch("platform.system", return_value="Linux"):
                os.environ.pop("TESCAM_FFMPEG", None)
                os.environ.pop("TESCAM_FFPROBE", None)
                self.assertEqual(resolve_tools(None, None), tuple(tools))

    @unittest.skipUnless(FFMPEG, "ffmpeg required")
    def test_forced_colours_do_not_hide_logged_errors(self):
        with TemporaryDirectory() as temp_dir, patch.dict(os.environ, {"AV_LOG_FORCE_COLOR": "1"}):
            listing = Path(temp_dir) / "list.txt"
            clip = Path(temp_dir) / "clip.mp4"
            write_clip(clip, 1)
            listing.write_text(f"file '{clip}'\nfile 'missing.mp4'\n")
            errors = run_command([
                FFMPEG, "-loglevel", "+level", "-f", "concat", "-safe", "0", "-i", str(listing),
                "-c", "copy", str(Path(temp_dir) / "out.mp4"),
            ])
        self.assertTrue(any("missing.mp4" in line for line in errors), errors)

    def test_an_interrupt_right_after_the_reservation_leaves_nothing_behind(self):
        with TemporaryDirectory() as temp_dir:
            staged, final = Path(temp_dir) / "staged.mp4", Path(temp_dir) / "out.mp4"
            staged.write_bytes(b"movie")
            with patch("tescam_cli.safe_output.os.close", side_effect=KeyboardInterrupt), \
                 self.assertRaises(KeyboardInterrupt):
                _publish_by_reservation(staged, final)
            self.assertFalse(final.exists())
            self.assertEqual(staged.read_bytes(), b"movie")
            final.write_bytes(b"")  # an empty file of somebody else stays
            with self.assertRaises(FileExistsError):
                _publish_by_reservation(staged, final)
            self.assertTrue(final.exists())

    def test_prompts_ask_for_a_destination_when_the_default_folder_is_a_link(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source, _clips = make_source(root)
            (root / "elsewhere").mkdir()
            try:
                (source / "output").symlink_to(root / "elsewhere", target_is_directory=True)
            except OSError:
                self.skipTest("symlinks unavailable")
            answers = iter([str(source), "", "", "", "", "", str(root / "out.mp4"), "", "", ""])
            with patch("builtins.input", side_effect=lambda _prompt="": next(answers)), patch("builtins.print"):
                options = prompt_run_options(
                    Path("ffmpeg"), Path("ffprobe"), DuplicatePolicy.MERGE_BY_TIME, OutputConflictPolicy.UNIQUE,
                    FakeMediaProbe(),
                )
            plan = RunPlanBuilder(FakeMediaProbe(), folders_reported=True).build(options)
        self.assertEqual(plan.output_file, root / "out.mp4")

    def test_a_clip_whose_end_is_no_date_does_not_stop_the_others(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source, _clips = make_source(root)
            (source / "9999-12-31_23-59-59-front.mp4").write_bytes(b"x")
            runner = PartRunner()
            code, _out, err = run_main([str(source), "-o", str(root / "out.mp4")], runner)
        self.assertEqual(code, 0, err)
        self.assertEqual(runner.parts, 3)


if __name__ == "__main__":
    unittest.main()
