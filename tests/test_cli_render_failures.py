"""The command line never publishes a movie that silently lacks footage."""
from collections import namedtuple
from contextlib import redirect_stderr, redirect_stdout
import errno
from io import StringIO
import os
from pathlib import Path
from tempfile import TemporaryDirectory as _TemporaryDirectory
from threading import Event
import unittest
from unittest.mock import patch

from tests.test_cli import FakeMediaProbe, FakeRunner
from tescam_cli.cli import main
from tescam_cli.composer import _concurrent_probe, probe_dimensions_for_selection
from tescam_cli.ffmpeg_tools import (
    FfmpegRuntimeError,
    PictureHole,
    ToolResolutionError,
    probe_has_video_stream,
    resolve_tools,
)
from tescam_cli.models import Camera, ClipSet, Dimensions, SelectedSet
from tescam_cli.process_tools import LimitedProcessResult, LimitedProcessTimeout


class TemporaryDirectory(_TemporaryDirectory):
    """Resolved path, so expectations match the paths the CLI reports."""

    def __enter__(self):
        return str(Path(super().__enter__()).resolve())


class PartRunner(FakeRunner):
    def __init__(self, on_part=None):
        super().__init__()
        self.on_part = on_part
        self.parts = 0

    def run(self, args, cwd=None):
        super().run(args, cwd)
        if "concat" not in args:
            self.parts += 1
            if self.on_part is not None:
                self.on_part(self.parts)


def make_source(root: Path):
    source = root / "clips"
    source.mkdir()
    clips = []
    for minute in range(3):
        for camera in ("front", "back"):
            clip = source / f"2026-01-01_00-{minute:02d}-00-{camera}.mp4"
            clip.write_bytes(b"x")
            clips.append(clip)
    return source, clips


def run_main(argv, runner, probe=None):
    out, err = StringIO(), StringIO()
    with patch("tescam_cli.cli.resolve_tools", return_value=(Path("/fake/ffmpeg"), Path("/fake/ffprobe"))), \
         patch("tescam_cli.cli.MediaProbe", return_value=probe or FakeMediaProbe()), \
         patch("tescam_cli.composer.FfmpegRunner", return_value=runner), \
         redirect_stdout(out), redirect_stderr(err):
        code = main(argv)
    return code, out.getvalue(), err.getvalue()


class LostFootageTests(unittest.TestCase):
    def check_loss(self, lost_index, after_part, parts_run):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source, clips = make_source(root)
            lost = clips[lost_index]

            def lose(part):
                if part == after_part:
                    lost.unlink()

            runner = PartRunner(lose)
            code, out, err = run_main([str(source), "-o", str(root / "out.mp4")], runner)
            self.assertEqual(code, 1)
            self.assertIn(str(lost), err)
            self.assertIn("no output was published", err)
            self.assertNotIn("Done", out)
            self.assertEqual(runner.parts, parts_run)
            self.assertFalse((root / "out.mp4").exists())

    def test_clip_deleted_between_two_parts_stops_the_run(self):
        self.check_loss(lost_index=5, after_part=1, parts_run=2)

    def test_clip_deleted_while_its_part_is_rendered_stops_the_run(self):
        self.check_loss(lost_index=4, after_part=3, parts_run=3)

    def test_clip_unreadable_from_the_start_is_black_with_a_warning(self):
        class Probe(FakeMediaProbe):
            def has_video_stream(self, _ffprobe, path):
                return "00-01-00-back" not in path.name

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source, clips = make_source(root)
            runner = PartRunner()
            code, out, err = run_main([str(source), "-o", str(root / "out.mp4")], runner, Probe())
            self.assertEqual(code, 0, err)
            self.assertIn("1 unreadable or missing clip(s)", out)
            self.assertNotIn(str(clips[3]), runner.commands[1][0])
            self.assertIn(str(clips[2]), runner.commands[1][0])

    def test_nothing_is_rendered_when_no_clip_is_readable(self):
        class Probe(FakeMediaProbe):
            def has_video_stream(self, _ffprobe, _path):
                return False

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source, _clips = make_source(root)
            runner = PartRunner()
            code, _out, err = run_main([str(source), "-o", str(root / "out.mp4")], runner, Probe())
            self.assertEqual(code, 1)
            self.assertIn("None of the selected clips can be read", err)
            self.assertEqual(runner.commands, [])


class RepeatedRenderTests(unittest.TestCase):
    """A part that showed a still picture for a while is rendered again, and that render counts."""

    ERROR = "[error] Error while decoding: invalid data"

    def render(self, answers, lost, broken=()):
        """Renders three parts. ``answers`` holds what each FFmpeg call for a part logs or raises.

        ``lost`` are clips that ffprobe finds incomplete, ``broken`` clips whose hole shows
        only when their pictures are decoded; a lost clip has such a hole as well.
        """
        examined = []

        class Probe(FakeMediaProbe):
            def lost_pictures(self, _ffprobe, path):
                return path.name in lost

            def decoded_end(self, _ffprobe, path):
                examined.append(path.name)
                return 60.0

            def decoded_holes(self, _ffprobe, path):
                return (PictureHole(9.0, 9.25, 20.0),) if path.name in (*lost, *broken) else ()

        class Runner(PartRunner):
            def run(self, args, cwd=None):
                super().run(args, cwd)
                if "concat" in args:
                    return []
                answer = answers[self.parts - 1] if self.parts <= len(answers) else []
                if isinstance(answer, Exception):
                    raise answer
                return answer

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source, clips = make_source(root)
            before = [clip.read_bytes() for clip in clips]
            runner = Runner()
            code, out, err = run_main([str(source), "-o", str(root / "out.mp4")], runner, Probe())
            self.assertEqual([clip.read_bytes() for clip in clips], before)
            self.assertEqual((root / "out.mp4").exists(), code == 0)
        # No clip is decoded twice for one part, so the renders cannot go on for ever.
        self.assertEqual(len(examined), len(set(examined)))
        return code, out, err, runner

    FRONT, BACK = "2026-01-01_00-00-00-front.mp4", "2026-01-01_00-00-00-back.mp4"
    AGAIN = "part 1/3 (clip 2026-01-01_00-00-00), rendered again without the lost pictures"

    def test_errors_of_the_second_render_are_reported(self):
        code, out, err, runner = self.render([[], [self.ERROR]], lost=[self.FRONT])
        self.assertEqual(code, 0, err)
        self.assertEqual(runner.parts, 4)
        self.assertEqual(err.count(self.ERROR), 1)
        self.assertIn(f"Warning: FFmpeg finished {self.AGAIN} but logged errors", err)

    def test_a_clean_second_render_adds_no_warning(self):
        code, _out, err, runner = self.render([[], []], lost=[self.FRONT])
        self.assertEqual((code, runner.parts), (0, 4), err)
        self.assertNotIn("logged errors", err)
        # Errors of the first render are still reported, once.
        code, _out, err, runner = self.render([[self.ERROR], []], lost=[self.FRONT])
        self.assertEqual((code, runner.parts), (0, 4), err)
        self.assertEqual(err.count("logged errors"), 1)
        self.assertNotIn("rendered again", err)

    def test_a_loss_that_only_the_second_render_shows_is_rendered_black_as_well(self):
        code, out, err, runner = self.render(
            [[], [self.ERROR], [self.ERROR]], lost=[self.FRONT], broken=[self.BACK]
        )
        self.assertEqual((code, runner.parts), (0, 5), err)
        self.assertEqual(err.count(self.AGAIN), 2)
        for camera in ("front", "back"):
            self.assertEqual(out.count(f"  - {camera} camera has no pictures for a while"), 1, out)
        first, second, third = ([str(item) for item in command] for command, _cwd in runner.commands[:3])
        self.assertNotEqual(first, second)
        self.assertNotEqual(second, third)

    def test_a_second_render_that_fails_stops_the_run(self):
        code, out, err, runner = self.render(
            [[], FfmpegRuntimeError("ffmpeg/ffprobe exited with code 1", exit_code=1)], lost=[self.FRONT]
        )
        self.assertEqual((code, runner.parts), (1, 2))
        self.assertIn("exited with code 1", err)
        self.assertNotIn("Done", out)


class WorkDirectoryTests(unittest.TestCase):
    def test_runs_that_share_a_work_directory_use_separate_folders(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source, _clips = make_source(root)
            work = root / "work"
            work.mkdir()
            (work / "concat.txt").write_text("unrelated")
            part_folders = []
            for name in ("one.mp4", "two.mp4"):
                runner = PartRunner()
                code, out, err = run_main([str(source), "-o", str(root / name), "--workdir", str(work)], runner)
                self.assertEqual(code, 0, err)
                self.assertIn(f"Workdir kept: {work}\n", out)
                part_folders.append(Path(runner.commands[0][0][-1]).parent)
            self.assertNotEqual(part_folders[0], part_folders[1])
            for folder in part_folders:
                self.assertEqual(folder.parent.parent, work)
            self.assertEqual((work / "concat.txt").read_text(), "unrelated")


class PartWritingRunner(PartRunner):
    """Leaves a file for every part, and can fail when the parts are joined."""

    def __init__(self, join_works=True):
        super().__init__()
        self.join_works = join_works

    def run(self, args, cwd=None):
        if "concat" in args and not self.join_works:
            raise RuntimeError("no space for the movie")
        super().run(args, cwd)
        if "concat" not in args:
            Path(args[-1]).write_bytes(b"p" * 100)


class LastStepTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.root = Path(temp.__enter__())
        self.addCleanup(temp.cleanup)
        self.source, self.clips = make_source(self.root)
        self.temporary = self.root / "temporary"
        self.temporary.mkdir()
        patcher = patch("tempfile.tempdir", str(self.temporary))
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_with(self, runner, *extra):
        return run_main([str(self.source), "-o", str(self.root / "out.mp4"), *extra], runner)

    def test_a_failed_join_keeps_the_parts_and_a_repeated_run_only_joins(self):
        code, _out, err = self.run_with(PartWritingRunner(join_works=False))
        self.assertEqual(code, 1)
        workdir, = self.temporary.iterdir()
        self.assertIn(f"Work directory kept: {workdir}", err)
        self.assertIn("--workdir", err)

        runner = PartWritingRunner(join_works=False)
        code, out, _err = self.run_with(runner, "--workdir", str(workdir))
        self.assertEqual((code, runner.parts), (1, 0))
        self.assertIn("Using the finished parts", out)

        self.clips[0].write_bytes(b"another recording")
        runner = PartWritingRunner()
        code, _out, err = self.run_with(runner, "--workdir", str(workdir))
        self.assertEqual((code, runner.parts), (0, 3), err)

        runner = PartWritingRunner()
        self.run_with(runner, "--workdir", str(workdir))
        self.assertEqual(runner.parts, 3)  # the published movie ended the reuse

    def test_an_interrupted_render_still_removes_its_parts(self):
        def stop(part):
            if part == 2:
                raise KeyboardInterrupt

        code, _out, _err = self.run_with(PartRunner(stop))
        self.assertEqual(code, 130)
        self.assertEqual(list(self.temporary.iterdir()), [])

    def test_a_render_that_cannot_fit_stops_after_the_first_part(self):
        usage = namedtuple("usage", "total used free")
        for free, parts in ((150, 1), (10_000, 3)):
            with self.subTest(free=free):
                runner = PartWritingRunner()
                with patch("tescam_cli.composer.shutil.disk_usage", return_value=usage(10_000, 0, free)):
                    code, _out, err = self.run_with(runner)
                self.assertEqual(runner.parts, parts)
                self.assertEqual(code, 0 if parts == 3 else 1)
                self.assertEqual("not enough free space" in err, parts == 1)

    def test_a_destination_that_cannot_take_a_file_stops_the_run_before_the_first_part(self):
        runner = PartWritingRunner()
        refused = OSError(errno.EROFS, "Read-only file system")
        with patch("tescam_cli.safe_output._publish_without_replacing", side_effect=refused):
            code, _out, err = self.run_with(runner)
        self.assertEqual((code, runner.parts), (1, 0))
        self.assertIn("Read-only file system", err)
        self.assertIn("Nothing was rendered", err)
        self.assertEqual({path.name for path in self.root.iterdir()}, {"clips", "temporary"})


class ProbeFailureTests(unittest.TestCase):
    def ask(self, *outcomes):
        """Outcomes are exceptions or (exit code, stdout) pairs, one per ffprobe call."""
        steps = [
            item if isinstance(item, Exception)
            else LimitedProcessResult(("ffprobe",), item[0], item[1], "ffprobe says why", False, False)
            for item in outcomes
        ]
        with patch("tescam_cli.ffmpeg_tools.run_limited_process", side_effect=steps) as run:
            try:
                return probe_has_video_stream(Path("ffprobe"), Path("clip.mp4"))
            finally:
                self.assertEqual(run.call_count, len(outcomes))

    VIDEO = (0, '{"streams": [{"codec_type": "video", "width": 64, "height": 48}]}')

    def test_a_timeout_is_retried_once(self):
        timeout = LimitedProcessTimeout("Timed out")
        with self.assertRaisesRegex(FfmpegRuntimeError, "clip.mp4"):
            self.ask(timeout, timeout)
        self.assertTrue(self.ask(timeout, self.VIDEO))

    def test_a_crash_is_an_error_and_not_a_clip_without_video(self):
        for code in (-11, 127, 0xC0000135):
            with self.subTest(code=code), self.assertRaisesRegex(FfmpegRuntimeError, "ffprobe says why"):
                self.ask((code, ""))
        self.assertTrue(self.ask(self.VIDEO))

    def test_a_clip_that_ffprobe_rejects_is_unreadable(self):
        self.assertFalse(self.ask((1, "{}")))


class DimensionTests(unittest.TestCase):
    def test_a_damaged_first_clip_does_not_decide_the_camera_size(self):
        class Probe:
            def dimensions(self, _ffprobe, path):
                if path.name == "front0.mp4":
                    return None
                return Dimensions(2896, 1876) if path.name.startswith("front") else Dimensions(1448, 938)

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            selected = []
            for index in range(2):
                files = {Camera.FRONT: root / f"front{index}.mp4", Camera.BACK: root / f"back{index}.mp4"}
                for path in files.values():
                    path.write_bytes(b"x")
                selected.append(SelectedSet(ClipSet(str(index), None, files), 60.0, 0.0, 60.0))
            sizes = probe_dimensions_for_selection(Path("ffprobe"), selected, media_probe=Probe())
        self.assertEqual(sizes, {Camera.FRONT: Dimensions(2896, 1876), Camera.BACK: Dimensions(1448, 938)})


class InterruptedPlanningTests(unittest.TestCase):
    def test_queued_probes_never_start_after_an_interrupt(self):
        release = Event()
        self.addCleanup(release.set)
        started = []

        def interrupted():
            raise KeyboardInterrupt

        def blocked(index):
            started.append(index)
            release.wait(10)

        jobs = [(-1, interrupted)] + [(index, (lambda i=index: blocked(i))) for index in range(20)]
        with self.assertRaises(KeyboardInterrupt):
            _concurrent_probe(jobs, max_workers=2)
        self.assertFalse(release.is_set())
        release.set()
        self.assertLessEqual(len(started), 2)


class ToolSearchTests(unittest.TestCase):
    def test_windows_search_ignores_the_current_folder(self):
        def program(folder: Path, name: str) -> Path:
            folder.mkdir(exist_ok=True)
            path = folder / name
            path.write_bytes(b"x")
            path.chmod(0o755)
            return path

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for name in ("ffmpeg.EXE", "ffprobe.EXE"):
                program(root / "footage", name)
            previous = os.getcwd()
            self.addCleanup(os.chdir, previous)
            os.chdir(root / "footage")
            untrusted = ["", ".", os.path.join("..", "footage"), str(root / "footage")]
            environment = {"PATH": os.pathsep.join(untrusted), "PATHEXT": ".COM;.EXE"}
            with patch("tescam_cli.ffmpeg_tools.platform.system", return_value="Windows"), \
                 patch.dict(os.environ, environment):
                os.environ.pop("TESCAM_FFMPEG", None)
                os.environ.pop("TESCAM_FFPROBE", None)
                with self.assertRaises(ToolResolutionError):
                    resolve_tools(None, None)
                expected = tuple(program(root / "tools", name) for name in ("ffmpeg.EXE", "ffprobe.EXE"))
                os.environ["PATH"] += os.pathsep + str(root / "tools")
                self.assertEqual(resolve_tools(None, None), expected)
                named = root / "footage" / "ffmpeg.EXE"
                self.assertEqual(resolve_tools(str(named), None)[0], named)
            os.chdir(previous)


if __name__ == "__main__":
    unittest.main()
