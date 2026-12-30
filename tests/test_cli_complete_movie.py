"""What a damaged clip or a lost part does to the finished movie."""
from contextlib import redirect_stderr
from dataclasses import replace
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
from tests.test_export_endpoints import frame_brightness, tile_brightness
from tescam_cli.cli import RunPlanBuilder, dataset_range, prompt_run_options
from tescam_cli.composer import (
    RenderCoverageGaps,
    RenderPartsReused,
    RenderProgress,
    RenderProgressEnded,
    RenderUnreadableClips,
    assumed_length_lines,
    clip_set_duration,
    compose,
    select_clip_sets,
)
from tescam_cli.ffmpeg_tools import FfmpegRunner, FfmpegRuntimeError, MediaProbe, resolve_tools, run_command
from tescam_cli.models import Camera, CellSpec, ClipSet, Dimensions, DuplicatePolicy, OutputConflictPolicy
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
    @classmethod
    def setUpClass(cls):
        with TemporaryDirectory() as directory:
            good = Path(directory) / "good.mp4"
            cls.data = write_clip(good)
            cls.starts = tuple(packet_starts(good))

    def setUp(self):
        temp = TemporaryDirectory()
        self.root = Path(temp.__enter__())
        self.addCleanup(temp.cleanup)
        self.good = self.root / "good.mp4"
        self.good.write_bytes(self.data)

    def render(self, clips, runner=None, workdir=None, **options):
        collector, stderr = _EventCollector(), StringIO()
        plan = _front_and_back_plan(
            self.root, clips, 4.0, ffmpeg=Path(FFMPEG), ffprobe=Path(FFPROBE), media_probe=MediaProbe(),
            render_reporter=collector, ffmpeg_runner=runner, workdir=workdir or self.root / "work",
        )
        try:
            with redirect_stderr(stderr):
                compose(plan, **options)
        finally:
            self.events = collector.events
            self.render_stderr = stderr.getvalue()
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

    def test_a_part_with_only_black_cells_has_every_planned_frame(self):
        # 1.5 s to 4 s at 25 fps begin on half a frame: 63 frames are planned for the first part.
        missing = self.root / "missing.mp4"
        plan = _front_and_back_plan(
            self.root, [(missing, missing), (self.good, self.good)], 4.0,
            ffmpeg=Path(FFMPEG), ffprobe=Path(FFPROBE), media_probe=MediaProbe(),
        )
        plan.selected_sets[0] = replace(plan.selected_sets[0], trim_start=1.5)
        with redirect_stderr(StringIO()):
            compose(plan)
        self.assertEqual(MediaProbe().frame_count(Path(FFPROBE), self.root / "out.mp4"), 163)

    def test_a_black_part_has_the_frame_that_begins_just_before_its_end(self):
        # 14.4 and 50.2 frames make 65 in all, so the second part gets 51 of them.
        missing = self.root / "missing.mp4"
        plan = _front_and_back_plan(
            self.root, [(self.good, self.good), (missing, missing)], 4.0,
            ffmpeg=Path(FFMPEG), ffprobe=Path(FFPROBE), media_probe=MediaProbe(),
        )
        plan.selected_sets[0] = replace(plan.selected_sets[0], trim_end=0.576)
        plan.selected_sets[1] = replace(plan.selected_sets[1], trim_end=2.008)
        with redirect_stderr(StringIO()):
            compose(plan)
        self.assertEqual(MediaProbe().frame_count(Path(FFPROBE), self.root / "out.mp4"), 65)

    def test_a_part_one_frame_short_stops_the_run_and_keeps_the_previous_movie(self):
        class LosesAFrame(FfmpegRunner):
            parts = 0

            def run(self, args, cwd=None):
                args = list(args)
                if "concat" not in args:
                    self.parts += 1
                    if self.parts == 2:
                        args[args.index("-frames:v") + 1] = "99"
                return super().run(args, cwd)

        previous = self.root / "out.mp4"
        previous.write_bytes(b"the previous movie")
        runner = LosesAFrame()
        with self.assertRaisesRegex(RuntimeError, r"Part 2/3 \(clip .*\) is incomplete: it has 99 of 100 frames"):
            self.render([(self.good, self.good)] * 3, runner, output_conflict=OutputConflictPolicy.OVERWRITE)
        self.assertEqual(runner.parts, 2)
        self.assertEqual(previous.read_bytes(), b"the previous movie")
        self.assertEqual(list(self.root.glob(".*")), [])

    def test_parts_in_a_folder_with_special_characters_are_joined_and_reused(self):
        class NoJoin(FfmpegRunner):
            def run(self, args, cwd=None):
                if "concat" in args:
                    raise RuntimeError("the join failed")
                return super().run(args, cwd)

        clips = [(self.good, self.good), (self.good, self.good)]
        # A name cannot hold a backslash on Windows.
        name = "it's my work" if os.name == "nt" else "it's my\\work \\'folder"
        workdir = self.root / name
        self.assertEqual(self.render(clips, workdir=workdir), 200)

        with self.assertRaisesRegex(RuntimeError, "the join failed"):
            self.render(clips, NoJoin(), workdir=workdir, output_conflict=OutputConflictPolicy.OVERWRITE)
        saved, = workdir.glob("run_*/finished.json")
        earlier = saved.parent / "concat.txt"
        earlier.write_bytes(b"previous run")
        frames = self.render(clips, workdir=workdir, output_conflict=OutputConflictPolicy.OVERWRITE)
        self.assertEqual(earlier.read_bytes(), b"previous run")
        self.assertEqual(frames, 200)
        self.assertTrue(any(isinstance(event, RenderPartsReused) for event in self.events))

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

    def test_a_hole_inside_a_clip_is_black_and_reported(self):
        back = self.root / "back.mp4"
        subprocess.run(
            [FFMPEG, "-loglevel", "error", "-y", "-i", str(self.good), "-vf", "select='lt(t,1)+gte(t,3)'",
             "-fps_mode", "vfr", "-c:v", "libx264", "-pix_fmt", "yuv420p", str(self.root / "missing.mp4")],
            check=True,
        )
        damaged = self.data[: self.starts[25]] + bytes(self.starts[75] - self.starts[25]) + self.data[self.starts[75]:]
        cases = {"pictures missing": (self.root / "missing.mp4").read_bytes(), "pictures damaged": damaged}
        for name, data in cases.items():
            with self.subTest(name):
                back.write_bytes(data)
                (self.root / "out.mp4").unlink(missing_ok=True)
                self.assertEqual(self.render([(self.good, self.good), (self.good, back)]), 200)
                self.assertEqual(self.gaps, [(Camera.BACK, "hole", 5.25, 7.0)])
                cells = CellSpec(64, 48, 0, 0), CellSpec(64, 48, 64, 0)
                for at, shown in ((5.1, True), (5.4, False), (6.8, False), (7.1, True)):
                    levels = [tile_brightness(self.root / "out.mp4", at, cell) > 40 for cell in cells]
                    self.assertEqual(levels, [True, shown], at)

    def test_a_loss_found_by_the_second_render_is_black_in_the_movie(self):
        """FFmpeg logs nothing in the first render, and only the front clip looks incomplete."""
        front, back = self.root / "front.mp4", self.root / "back.mp4"
        for path, first, last in ((front, 25, 50), (back, 50, 75)):
            path.write_bytes(self.data[: self.starts[first]] + bytes(self.starts[last] - self.starts[first])
                             + self.data[self.starts[last]:])
        before = front.read_bytes(), back.read_bytes()
        logged = []

        class QuietAtFirst(FfmpegRunner):
            def run(self, args, cwd=None):
                errors = super().run(args, cwd)
                if "concat" in args:
                    return errors
                logged.append(errors)
                return errors if len(logged) > 1 else []

        with patch.object(MediaProbe, "lost_pictures", lambda _self, _ffprobe, path: path == front):
            self.assertEqual(self.render([(front, back)], QuietAtFirst()), 100)
        self.assertEqual(len(logged), 3)
        self.assertTrue(logged[1])
        self.assertEqual(self.render_stderr.count("part 1/1"), sum(bool(errors) for errors in logged[1:]))
        self.assertIn("rendered again", self.render_stderr)
        self.assertEqual(self.gaps, [(Camera.FRONT, "hole", 1.25, 2.0), (Camera.BACK, "hole", 2.25, 3.0)])
        cells = CellSpec(64, 48, 0, 0), CellSpec(64, 48, 64, 0)
        for camera, cell in enumerate(cells):
            levels = frame_brightness(self.root / "out.mp4", cell)
            self.assertEqual(len(levels), 100)
            for index, value in enumerate(levels):
                black = 1.25 + camera <= index / 25 < 2 + camera
                self.assertEqual(value < 40, black, (camera, index))
        self.assertEqual(list(self.root.glob(".*")), [])
        self.assertEqual((front.read_bytes(), back.read_bytes()), before)

    def test_a_list_of_files_under_a_clip_name_is_not_followed(self):
        back = self.root / "back.mp4"
        back.write_text("ffconcat version 1.0\nfile good.mp4\n")
        self.assertEqual(self.render([(self.good, back)]), 100)
        self.assertEqual(self.unreadable, [back])

    def test_a_clip_with_sound_in_front_keeps_its_size_and_rate(self):
        clip = self.root / "sound.mp4"
        subprocess.run(
            [FFMPEG, "-loglevel", "error", "-y", "-i", str(self.good), "-f", "lavfi", "-i", "sine=duration=4",
             "-map", "1:a", "-map", "0:v", "-c:v", "copy", "-c:a", "aac", str(clip)],
            check=True,
        )
        probe = MediaProbe()
        self.assertEqual(probe.dimensions(Path(FFPROBE), clip), Dimensions(64, 48))
        self.assertEqual(probe.fps_metadata(Path(FFPROBE), clip), 25.0)

    def test_progress_covers_all_parts(self):
        self.render([(self.good, self.good)] * 2)
        progress = [event for event in self.events if isinstance(event, RenderProgress)]
        self.assertEqual([item.fraction for item in progress], sorted(item.fraction for item in progress))
        self.assertEqual((progress[-1].index, progress[-1].fraction, progress[-1].remaining_seconds), (2, 1.0, 0.0))
        self.assertEqual(sum(isinstance(event, RenderProgressEnded) for event in self.events), 2)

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

    def test_an_assumed_length_is_marked(self):
        class Probe:
            def duration(self, _ffprobe, path):
                return 20.0 if path.name == "0-front.mp4" else None

        with TemporaryDirectory() as temp_dir:
            sets = self.sets(Path(temp_dir), 2)
            chosen = select_clip_sets(sets, self.START, self.START + timedelta(hours=1), Path("ffprobe"), Probe())
        self.assertEqual([(item.duration, item.duration_assumed) for item in chosen], [(20.0, False), (60.0, True)])
        line, = assumed_length_lines(chosen)
        self.assertIn("60 s is assumed: 1", line)

    def test_a_short_range_does_not_read_the_whole_folder(self):
        class Probe:
            asked = 0

            def duration(self, _ffprobe, _path):
                Probe.asked += 1
                return 60.0

        with TemporaryDirectory() as temp_dir:
            sets = [
                ClipSet(str(index), self.START + timedelta(minutes=index), item.files)
                for index, item in enumerate(self.sets(Path(temp_dir), 100))
            ]
            start = self.START + timedelta(minutes=80)
            chosen = select_clip_sets(sets, start, start + timedelta(seconds=60), Path("ffprobe"), Probe())
            self.assertEqual([item.clip_set.timestamp for item in chosen], ["80"])
            self.assertLessEqual(Probe.asked, 2 * 10)
            Probe.asked = 0
            self.assertEqual(dataset_range(sets, Path("ffprobe"), Probe())[1], self.START + timedelta(minutes=100))
            self.assertLessEqual(Probe.asked, 2 * 10)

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
            close, closed = os.close, []

            def interrupted_close(descriptor):
                close(descriptor)
                closed.append(descriptor)
                raise KeyboardInterrupt

            for _ in range(3):
                with patch("tescam_cli.safe_output.os.close", interrupted_close), \
                     self.assertRaises(KeyboardInterrupt):
                    _publish_by_reservation(staged, final)
                self.assertFalse(final.exists())
                self.assertEqual(staged.read_bytes(), b"movie")
                final.write_bytes(b"")  # an empty file of somebody else stays
                with self.assertRaises(FileExistsError):
                    _publish_by_reservation(staged, final)
                self.assertEqual(final.read_bytes(), b"")
                self.assertEqual(staged.read_bytes(), b"movie")
                final.unlink()
                with self.assertRaises(OSError):
                    os.fstat(closed[-1])
            self.assertEqual(len(closed), 3)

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
