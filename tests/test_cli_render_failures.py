"""The command line never publishes a movie that silently lacks footage."""
from collections import namedtuple
from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr, redirect_stdout
import errno
import json
from io import StringIO
import os
from pathlib import Path
from tempfile import TemporaryDirectory as _TemporaryDirectory
from threading import Event
import unittest
from unittest.mock import patch

from tests.test_cli import FakeMediaProbe, FakeRunner
from tescam_cli import composer
from tescam_cli.cli import main
from tescam_cli.composer import _concurrent_probe, has_finished_parts, probe_dimensions_for_selection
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

    def render(self, answers, lost):
        """Renders three parts. ``answers`` holds what each FFmpeg call for a part logs or raises.

        Each lost clip has one gap that is only visible when decoded.
        """
        examined = []

        class Probe(FakeMediaProbe):
            def lost_pictures(self, _ffprobe, path):
                return path.name in lost

            def decoded_end(self, _ffprobe, path):
                examined.append(path.name)
                return 60.0

            def decoded_holes(self, _ffprobe, path):
                return (PictureHole(9.0, 9.25, 20.0),) if path.name in lost else ()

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

    def test_errors_of_the_second_render_are_reported(self):
        code, out, err, runner = self.render([[], [self.ERROR]], lost=[self.FRONT])
        self.assertEqual(code, 0, err)
        self.assertEqual(runner.parts, 4)
        self.assertEqual(err.count(self.ERROR), 1)
        self.assertIn("part 1/3", err)
        self.assertIn("2026-01-01_00-00-00", err)
        self.assertIn("rendered again", err)

    def test_a_clean_second_render_adds_no_warning(self):
        code, _out, err, runner = self.render([[], []], lost=[self.FRONT])
        self.assertEqual((code, runner.parts), (0, 4), err)
        self.assertNotIn("logged errors", err)
        # Errors of the first render are still reported, once.
        code, _out, err, runner = self.render([[self.ERROR], []], lost=[self.FRONT])
        self.assertEqual((code, runner.parts), (0, 4), err)
        self.assertEqual(err.count("logged errors"), 1)
        self.assertNotIn("rendered again", err)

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


class JoiningRunner(PartWritingRunner):
    """Gives every part its own content and joins what the list for FFmpeg names."""

    PARTS = [bytes([number]) * 100 for number in (1, 2, 3)]

    def __init__(self, join_works=True):
        super().__init__(join_works)
        self.joins = 0

    def run(self, args, cwd=None):
        if "concat" in args:
            self.joins += 1
        super().run(args, cwd)
        if "concat" not in args:
            Path(args[-1]).write_bytes(self.PARTS[self.parts - 1])
            return
        listed = Path(args[args.index("-i") + 1]).read_text(encoding="utf-8").splitlines()
        parts = [Path(line[len("file '"):-1]) for line in listed]
        Path(args[-1]).write_bytes(b"".join(part.read_bytes() for part in parts))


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

    def test_finished_parts_are_not_joined_after_a_clip_changed(self):
        self.assertEqual(self.run_with(PartWritingRunner(join_works=False))[0], 1)
        workdir, = self.temporary.iterdir()
        self.assertTrue(has_finished_parts(workdir))
        self.clips[0].write_bytes(b"another recording")
        runner = PartWritingRunner()
        code, _out, err = self.run_with(runner, "--workdir", str(workdir))
        self.assertEqual((code, runner.parts), (0, 3), err)

    def test_a_failed_join_keeps_the_parts_and_a_repeated_run_only_joins(self):
        movie = self.root / "out.mp4"
        runner = JoiningRunner(join_works=False)
        code, _out, err = self.run_with(runner)
        self.assertEqual((code, runner.parts, runner.joins), (1, 3, 1), err)
        self.assertIn("no space for the movie", err)
        workdir, = self.temporary.iterdir()
        self.assertIn(f"Work directory kept: {workdir}", err)
        self.assertIn("--workdir", err)

        for join_works in (False, True):
            with self.subTest(join_works=join_works):
                self.assertTrue(has_finished_parts(workdir))
                self.assertFalse(movie.exists())
                runner = JoiningRunner(join_works)
                code, out, err = self.run_with(runner, "--workdir", str(workdir))
                self.assertEqual((code, runner.parts, runner.joins), (0 if join_works else 1, 0, 1), err)
                self.assertEqual("no space for the movie" in err, not join_works, err)
                self.assertIn("Using the finished parts", out)
        self.assertEqual(movie.read_bytes(), b"".join(JoiningRunner.PARTS))
        self.assertFalse(has_finished_parts(workdir))

        runner = PartWritingRunner()
        self.run_with(runner, "--workdir", str(workdir))
        self.assertEqual(runner.parts, 3)  # the published movie ended the reuse

    def count_frames(self, part=None, movie=None, runner=None, extra=()):
        """Run with these answers to how many frames a part and the joined movie hold. The plan is 1500 a part."""
        class Probe(FakeMediaProbe):
            def frame_count(self, _ffprobe, path):
                if path.parent.name != "parts":
                    return movie
                return next(part) if hasattr(part, "__next__") else part

            def decoded_end(self, _ffprobe, _path):
                return 60.0

        runner = runner or PartWritingRunner()
        code, _out, err = run_main([str(self.source), "-o", str(self.root / "out.mp4"), *extra], runner, Probe())
        return code, runner.parts, err

    def test_the_plan_decides_whether_the_movie_is_complete(self):
        class LogsErrors(PartWritingRunner):
            def run(self, args, cwd=None):
                super().run(args, cwd)
                return ["something is wrong"]

        for part, movie, runner, code, parts, text in (
            (1500, 4500, None, 0, 3, ""),
            (1499, 4497, None, 1, 1, "it has 1499 of 1500 frames"),  # the join only repeats what the parts lack
            (None, 4497, None, 1, 3, "it has 4497 of 4500 frames"),
            (None, 4500, LogsErrors(), 0, 3, "logged errors"),
            (None, None, None, 0, 3, ""),
            (None, None, LogsErrors(), 1, 3, "the result could not be checked"),
        ):
            with self.subTest(part=part, movie=movie, logs=runner is not None):
                result = self.count_frames(part, movie, runner)
                self.assertEqual(result[:2], (code, parts), result[2])
                if text:
                    self.assertIn(text, result[2])

        previous = set(self.temporary.iterdir())
        code, parts, err = self.count_frames(iter([1500, 1499]))
        self.assertEqual((code, parts), (1, 2), err)
        folder, = set(self.temporary.iterdir()) - previous
        first, = folder.glob("run_*/parts/000001_*")
        self.assertEqual(first.read_bytes(), b"p" * 100)
        self.assertIn(str(first.parents[2]), err)
        self.assertFalse((first.parents[1] / "finished.json").exists())

    def test_a_short_movie_with_an_uncounted_part_is_rendered_again(self):
        folder = self.root / "work"
        extra = ("--workdir", str(folder))
        self.assertEqual(self.count_frames(None, 4499, extra=extra)[:2], (1, 3))
        self.assertEqual(self.count_frames(1500, 4500, extra=extra)[:2], (0, 3))

    def test_a_short_part_of_an_earlier_run_is_not_reused(self):
        self.assertEqual(self.count_frames(1500, 4400)[0], 1)
        workdir, = self.temporary.iterdir()
        record, = workdir.glob("run_*/finished.json")
        kept = json.loads(record.read_text(encoding="ascii"))
        extra = ("--workdir", str(workdir))
        self.assertEqual(self.count_frames(1500, 4400, extra=extra)[:2], (1, 0))
        kept["parts"][0]["frames"] = 1499
        record.write_text(json.dumps(kept), encoding="ascii")
        self.assertEqual(self.count_frames(1500, 4500, extra=extra)[:2], (0, 3))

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

    def space_checks(self, runner, free=10_000_000, size_of=None):
        """Runs an export and notes each size that is read and each check of the space."""
        read, checked = [], []
        usage = namedtuple("usage", "total used free")

        def noted_size(path):
            read.append((runner.parts, int(path.name[:6])))
            return size_of(path, len(read)) if size_of else (path.stat().st_size if path.exists() else 0)

        check = composer._lacks_space

        def noted_check(workdir, output, rendered, done, left):
            checked.append((rendered, done, left))
            return check(workdir, output, rendered, done, left)

        with patch("tescam_cli.composer._size_of", noted_size), \
             patch("tescam_cli.composer._lacks_space", noted_check), \
             patch("tescam_cli.composer.shutil.disk_usage", return_value=usage(free, 0, free)):
            code, _out, err = self.run_with(runner)
        return code, err, read, checked

    def test_the_space_check_reads_the_size_of_every_finished_part_once(self):
        class Growing(PartWritingRunner):
            def run(self, args, cwd=None):
                super().run(args, cwd)
                if "concat" not in args:
                    Path(args[-1]).write_bytes(b"p" * 100 * self.parts)

        code, err, read, checked = self.space_checks(Growing())
        self.assertEqual(code, 0, err)
        # The numbers of the earlier parts are kept, and the free space is checked after each one.
        self.assertEqual(checked, [(100, 60, 120), (300, 120, 60), (600, 1.0, 0.0)])
        # Once while rendering, then all of them for the record and for the check before the join.
        self.assertEqual(read, [(1, 1), (2, 2), (3, 3), *[(3, part) for part in (1, 2, 3)] * 2])

    def test_a_size_that_could_not_be_read_is_read_again(self):
        code, err, read, checked = self.space_checks(
            PartWritingRunner(), size_of=lambda path, reads: 0 if reads == 1 else 100
        )
        self.assertEqual(code, 0, err)
        self.assertEqual([size for size, _done, _left in checked], [100, 200, 300])

    def test_a_part_that_vanished_is_not_reported_as_a_lack_of_space(self):
        class Vanishing(PartWritingRunner):
            def run(self, args, cwd=None):
                super().run(args, cwd)
                if "concat" not in args:
                    Path(args[-1]).write_bytes(b"p" * {1: 100, 2: 200, 3: 50}[self.parts])
                if self.parts == 2 and "concat" not in args:
                    for part in Path(args[-1]).parent.glob("000001*"):
                        part.unlink()

        # Room for the rest and the movie without the lost part, but not with it.
        code, err, read, checked = self.space_checks(Vanishing(), free=450)
        self.assertEqual(code, 1, err)
        self.assertNotIn("not enough free space", err)
        self.assertFalse((self.root / "out.mp4").exists())
        self.assertEqual([size for size, _done, _left in checked[:3]], [100, 300, 200])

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
        started, timed_out, pools, futures = [], [], [], []
        running = Event()

        class ObservedPool(ThreadPoolExecutor):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                pools.append(self)

            def submit(self, *args, **kwargs):
                futures.append(super().submit(*args, **kwargs))
                return futures[-1]

        def interrupted():
            if not running.wait(5):
                self.fail("no probe started")
            raise KeyboardInterrupt

        def blocked(index):
            started.append(index)
            running.set()
            if not release.wait(5):
                timed_out.append(index)
                release.set()  # the others need not wait as well

        jobs = [(-1, interrupted)] + [(index, (lambda i=index: blocked(i))) for index in range(20)]
        with patch("tescam_cli.composer.ThreadPoolExecutor", ObservedPool), self.assertRaises(KeyboardInterrupt):
            _concurrent_probe(jobs, max_workers=2)
        # The workers are still blocked here, so whatever is not cancelled now would run later.
        kept = [index for index, future in enumerate(futures[1:]) if not future.cancelled()]
        self.assertEqual(timed_out, [], "the interrupt waited for a running probe")
        self.assertEqual(len(futures), len(jobs))
        self.assertLessEqual(len(kept), 2)
        release.set()
        pool, = pools
        pool.shutdown()  # returns when nothing is left to run
        # An already running future can meet the process group's cancellation
        # check just before it would have called the probe.
        self.assertIn(0, started)
        self.assertTrue(set(started) <= set(kept))
        self.assertTrue(all(future.done() for future in futures))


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
