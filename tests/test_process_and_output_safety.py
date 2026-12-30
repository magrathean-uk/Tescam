from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stderr, redirect_stdout
from io import StringIO
import errno
import os
import signal
import subprocess
import tempfile
import time
from pathlib import Path, PureWindowsPath
from threading import Barrier, Event, Thread
from unittest.mock import patch
from tempfile import TemporaryDirectory as _TemporaryDirectory
import sys
import unittest

from tests.test_cli import FakeMediaProbe, FakeRunner
from tescam_cli import ffmpeg_tools
from tescam_cli.cli import RunOptions, RunPlanBuilder, prompt_run_options
from tescam_cli.cli import main
from tescam_cli.composer import _concurrent_probe
from tescam_cli.concat_safety import UnsafeConcatPath, ffconcat_path, validate_ffconcat_path
from tescam_cli.models import DuplicatePolicy, OutputConflictPolicy
from tescam_cli.process_tools import LimitedProcessTimeout, ProcessCancelled, run_limited_process
from tescam_cli.safe_output import atomic_output_target, check_destination, find_leftovers


class TemporaryDirectory(_TemporaryDirectory):
    """A temp dir under its resolved path.

    The CLI reports and publishes resolved paths. Where the temp root is a
    symlink (macOS /tmp -> /private/tmp) the unresolved name would never equal
    what the code under test returns.
    """

    def __enter__(self):
        return str(Path(super().__enter__()).resolve())


class CancelledProbeTests(unittest.TestCase):
    """One check of a pool is interrupted while another one is about to run a program."""

    SLEEPER = "import time; time.sleep(60)"

    def setUp(self):
        self.children = children = []
        self.waiting = waiting = Event()

        class NotedPopen(subprocess.Popen):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                children.append(self)

            def wait(self, timeout=None):
                waiting.set()
                return super().wait(timeout=timeout)

        self.popen = NotedPopen
        patcher = patch("tescam_cli.process_tools.subprocess.Popen", NotedPopen)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.ended = Event()
        self.outcomes = []

    def sleep(self, script=SLEEPER):
        """A check that runs a long program, and notes how it ended."""
        try:
            self.outcomes.append(run_limited_process([sys.executable, "-c", script], timeout_seconds=50))
        except BaseException as exc:
            self.outcomes.append(type(exc))
            raise
        finally:
            self.ended.set()

    def interrupt_after(self, ready, other):
        """Interrupts the first of two running checks once ``ready`` is set."""
        def first():
            self.assertTrue(ready.wait(20))
            raise KeyboardInterrupt

        started = time.monotonic()
        with self.assertRaises(KeyboardInterrupt):
            _concurrent_probe([("first", first), ("other", other)], max_workers=2)
        return started

    def assert_ended(self, started, children):
        self.assertTrue(self.ended.wait(20))
        self.assertLess(time.monotonic() - started, 20)
        self.assertEqual(self.outcomes, [ProcessCancelled])
        self.assertEqual(len(self.children), children)
        for child in self.children:
            self.assertIsNotNone(child.returncode)  # waited for, so no zombie stays

    def test_an_interrupt_while_the_output_files_are_made_starts_nothing(self):
        begun, cancelled = Event(), Event()
        make, files = tempfile.TemporaryFile, []

        def slow_file(*args, **kwargs):
            begun.set()
            self.assertTrue(cancelled.wait(20))
            file = make(*args, **kwargs)
            files.append(file)
            return file

        with patch("tescam_cli.process_tools.tempfile.TemporaryFile", slow_file):
            started = self.interrupt_after(begun, self.sleep)
            cancelled.set()
            self.assert_ended(started, children=0)
            self.assertTrue(files and all(file.closed for file in files))

    def test_a_program_that_starts_during_the_interrupt_is_ended(self):
        begun, cancelled = Event(), Event()
        noted = self.popen

        class SlowPopen(noted):
            def __init__(popen, *args, **kwargs):
                super().__init__(*args, **kwargs)
                begun.set()
                cancelled.wait(20)

        with patch("tescam_cli.process_tools.subprocess.Popen", SlowPopen):
            started = self.interrupt_after(begun, self.sleep)
            cancelled.set()
            self.assert_ended(started, children=1)

    def test_a_running_program_is_ended_and_the_next_run_is_not_affected(self):
        self.assert_ended(self.interrupt_after(self.waiting, self.sleep), children=1)
        script = [sys.executable, "-c", "print('fine', end='')"]
        jobs = [(number, lambda: run_limited_process(script, timeout_seconds=20).stdout.strip()) for number in range(3)]
        self.assertEqual(_concurrent_probe(jobs, max_workers=2), {0: "fine", 1: "fine", 2: "fine"})

    @unittest.skipIf(os.name == "nt", "Windows has no signal that a program can ignore")
    def test_a_program_that_does_not_end_when_asked_is_killed(self):
        with TemporaryDirectory() as temp_dir:
            note = Path(temp_dir) / "ready"
            script = (
                "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); "
                f"open({str(note)!r}, 'w').close(); time.sleep(60)"
            )
            ready = Event()

            def watch():
                deadline = time.monotonic() + 20
                while not note.exists() and time.monotonic() < deadline:
                    time.sleep(0.02)
                ready.set()

            Thread(target=watch, daemon=True).start()
            with patch("tescam_cli.process_tools.TERMINATE_WAIT_SECONDS", 0.3):
                self.assert_ended(self.interrupt_after(ready, lambda: self.sleep(script)), children=1)
            self.assertEqual(self.children[0].returncode, -signal.SIGKILL)

    def test_a_program_of_other_work_goes_on(self):
        with TemporaryDirectory() as folder:
            release = Path(folder) / "release"
            script = (
                "from pathlib import Path\nimport time\n"
                f"while not Path({str(release)!r}).exists(): time.sleep(0.01)\n"
                "print('done', end='')"
            )
            results = []
            other = Thread(target=lambda: results.append(
                run_limited_process([sys.executable, "-c", script], timeout_seconds=30)
            ))
            other.start()
            try:
                self.assertTrue(self.waiting.wait(20))
                self.waiting.clear()
                self.interrupt_after(self.waiting, self.sleep)
                self.assertTrue(self.ended.wait(20))
            finally:
                release.touch()
                other.join(30)
            self.assertEqual([(item.returncode, item.stdout.strip()) for item in results], [(0, "done")])


class ProcessAndOutputSafetyTests(unittest.TestCase):
    def test_limited_process_times_out(self):
        with self.assertRaises(LimitedProcessTimeout):
            run_limited_process(
                [sys.executable, "-c", "import time; time.sleep(3)"],
                timeout_seconds=0.25,
            )

    def test_limited_process_ends_its_child_on_an_interrupt(self):
        children = []

        class InterruptedPopen(subprocess.Popen):
            def __init__(self, *args, **kwargs):
                super().__init__(*args, **kwargs)
                children.append(self)

            def wait(self, timeout=None):
                if timeout is None and self.poll() is None:
                    raise KeyboardInterrupt
                return super().wait(timeout=timeout)

        with patch("tescam_cli.process_tools.subprocess.Popen", InterruptedPopen):
            with self.assertRaises(KeyboardInterrupt):
                run_limited_process([sys.executable, "-c", "import time; time.sleep(60)"], timeout_seconds=None)
        self.assertEqual(len(children), 1)
        self.assertIsNotNone(children[0].returncode)

    @unittest.skipIf(os.name == "nt", "Windows has no termination signals")
    def test_termination_ends_the_child_and_takes_the_way_of_an_interrupt(self):
        script = (
            "import sys\n"
            "from tescam_cli.process_tools import run_limited_process, termination_as_interrupt\n"
            "with termination_as_interrupt():\n"
            "    try:\n"
            "        run_limited_process([sys.executable, '-c', sys.argv[1], sys.argv[2]], timeout_seconds=None)\n"
            "    except KeyboardInterrupt:\n"
            "        print('cleaned up')\n"
        )
        sleeper = "import os, sys, time; open(sys.argv[1], 'w').write(f'{os.getpid()}\\n'); time.sleep(60)"
        for number in (signal.SIGTERM, signal.SIGHUP):
            if signal.getsignal(number) is signal.SIG_IGN:
                continue  # started with nohup, which the program respects
            with self.subTest(number), TemporaryDirectory() as temp_dir:
                note = Path(temp_dir) / "pid"
                run = subprocess.Popen(
                    [sys.executable, "-c", script, sleeper, str(note)], stdout=subprocess.PIPE, text=True,
                    cwd=str(Path(__file__).resolve().parent.parent),
                )
                try:
                    deadline = time.monotonic() + 20
                    while not (note.exists() and note.read_text().endswith("\n")) and time.monotonic() < deadline:
                        time.sleep(0.05)
                    child = int(note.read_text())
                    run.send_signal(number)
                    output, _ = run.communicate(timeout=20)
                finally:
                    run.kill()
                self.assertEqual((run.returncode, output), (0, "cleaned up\n"))
                with self.assertRaises(ProcessLookupError):
                    os.kill(child, 0)

    def test_limited_process_hands_over_lines_while_the_program_runs(self):
        script = "import time; print('frame=1', flush=True); time.sleep(60)"

        def stop(line):
            raise RuntimeError(line)

        started = time.monotonic()
        with self.assertRaisesRegex(RuntimeError, "^frame=1$"):
            run_limited_process([sys.executable, "-c", script], timeout_seconds=None, on_stdout_line=stop)
        self.assertLess(time.monotonic() - started, 30)
        with self.assertRaises(LimitedProcessTimeout):
            run_limited_process([sys.executable, "-c", script], timeout_seconds=1, on_stdout_line=lambda _line: None)

    def test_limited_process_truncates_stdout_in_memory(self):
        result = run_limited_process(
            [sys.executable, "-c", "import sys; sys.stdout.write('x' * 200000)"],
            timeout_seconds=2,
            stdout_limit_bytes=1024,
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(len(result.stdout), 1024)
        self.assertTrue(result.stdout_truncated)

    def test_atomic_output_target_does_not_clobber_existing_final_on_failure(self):
        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            final.write_bytes(b"original")
            with self.assertRaises(RuntimeError):
                with atomic_output_target(final) as temp:
                    temp.write_bytes(b"partial")
                    raise RuntimeError("render failed")
            self.assertEqual(final.read_bytes(), b"original")
            self.assertEqual([p.name for p in Path(temp_dir).iterdir()], ["out.mp4"])

    def test_a_movie_that_did_not_reach_the_disk_is_not_published(self):
        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            final.write_bytes(b"original")
            with patch("tescam_cli.safe_output._sync_file", side_effect=OSError(errno.EIO, "failed")):
                with self.assertRaises(OSError):
                    with atomic_output_target(final) as temp:
                        temp.write_bytes(b"new")
            self.assertEqual(final.read_bytes(), b"original")
            self.assertEqual([p.name for p in Path(temp_dir).iterdir()], ["out.mp4"])

    def test_destination_check_leaves_only_the_folder(self):
        for policy in OutputConflictPolicy:
            with self.subTest(policy), TemporaryDirectory() as temp_dir:
                final = Path(temp_dir) / "new" / "out.mp4"
                check_destination(final, policy)
                self.assertEqual(list(final.parent.iterdir()), [])
                final.write_bytes(b"original")
                check_destination(final, policy)
                self.assertEqual(list(final.parent.iterdir()), [final])
                self.assertEqual(final.read_bytes(), b"original")

    def test_files_of_a_killed_run_are_found(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            temporary = root / "temporary"
            work = temporary / "tescam_cli_abc"
            work.mkdir(parents=True)
            (temporary / "something else").mkdir()
            (root / ".out.mp4.hidden").write_bytes(b"x")
            with atomic_output_target(root / "out.mp4", suffix=".mp4") as temp, \
                 patch("tempfile.tempdir", str(temporary)):
                temp.write_bytes(b"partial")
                self.assertEqual(find_leftovers(root / "out.mp4"), sorted([temp, work]))

    def test_late_collision_is_not_overwritten(self):
        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            with self.assertRaises(RuntimeError):
                with atomic_output_target(final, policy=OutputConflictPolicy.ERROR) as temp:
                    temp.write_bytes(b"new")
                    final.write_bytes(b"late arrival")
            self.assertEqual(final.read_bytes(), b"late arrival")
            self.assertEqual([p.name for p in Path(temp_dir).iterdir()], ["out.mp4"])

    def test_simultaneous_unique_writers_publish_both(self):
        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            barrier = Barrier(2)
            def writer(data):
                published = []
                with atomic_output_target(final, policy=OutputConflictPolicy.UNIQUE, published=published) as temp:
                    temp.write_bytes(data)
                    barrier.wait(timeout=5)
                return published[0]
            with ThreadPoolExecutor(max_workers=2) as pool:
                results = list(pool.map(writer, (b"one", b"two")))
            self.assertEqual({path.name for path in results}, {"out.mp4", "out-2.mp4"})
            # In the order of the writers: each one is told the name of its own movie.
            self.assertEqual([path.read_bytes() for path in results], [b"one", b"two"])
            self.assertEqual(set(Path(temp_dir).iterdir()), set(results))

    def test_late_unique_collision_continues_original_numbering(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            (source / "2026-01-01_00-00-00-front.mp4").write_bytes(b"clip")
            final = root / "out.mp4"
            final.write_bytes(b"existing")
            options = RunOptions(
                source_dir=source, output_arg=str(final), start_arg=None, end_arg=None,
                profile="legacy4", mode="lossless", ffmpeg=Path("ffmpeg"), ffprobe=Path("ffprobe"),
                workdir_arg=None, keep_workdir=False, x265_preset="medium", loglevel="info",
                duplicate_policy=DuplicatePolicy.MERGE_BY_TIME, output_conflict=OutputConflictPolicy.UNIQUE,
            )
            plan = RunPlanBuilder(FakeMediaProbe()).build(options)
            self.assertEqual(plan.output_file.name, "out-2.mp4")
            self.assertEqual(plan.output_base, final)
            plan.output_file.write_bytes(b"late")
            published = []
            with atomic_output_target(plan.output_base, policy=plan.output_conflict, published=published) as temp:
                temp.write_bytes(b"new")
            self.assertEqual(published[0].name, "out-3.mp4")
            self.assertEqual(final.read_bytes(), b"existing")
            self.assertEqual(plan.output_file.read_bytes(), b"late")
            self.assertEqual(published[0].read_bytes(), b"new")

    def test_unique_publication_without_hard_links(self):
        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            final.write_bytes(b"existing")
            published = []
            with patch("tescam_cli.safe_output.os.link", side_effect=OSError(errno.EOPNOTSUPP, "unsupported")):
                with atomic_output_target(final, policy=OutputConflictPolicy.UNIQUE, published=published) as temp:
                    temp.write_bytes(b"new")
            self.assertEqual(final.read_bytes(), b"existing")
            self.assertEqual(published[0].name, "out-2.mp4")
            self.assertEqual(published[0].read_bytes(), b"new")
            self.assertEqual(set(Path(temp_dir).iterdir()), {final, published[0]})

    @unittest.skipIf(os.name == "nt", "Windows renames without replacing on every file system")
    def test_publication_without_hard_links_and_exclusive_rename(self):
        class RefusingLibrary:
            @staticmethod
            def renamex_np(*_args):
                return -1

            renameat2 = renamex_np

        def publish(final, policy, published):
            with patch("tescam_cli.safe_output.os.link", side_effect=OSError(errno.ENOTSUP, "unsupported")), \
                 patch("tescam_cli.safe_output.ctypes.CDLL", return_value=RefusingLibrary), \
                 patch("tescam_cli.safe_output.ctypes.get_errno", return_value=errno.ENOTSUP):
                with atomic_output_target(final, policy=policy, published=published) as temp:
                    temp.write_bytes(b"new")

        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            final.write_bytes(b"existing")
            published = []
            publish(final, OutputConflictPolicy.UNIQUE, published)
            self.assertEqual([path.name for path in published], ["out-2.mp4"])
            self.assertEqual(published[0].read_bytes(), b"new")
            with self.assertRaisesRegex(RuntimeError, "already exists"):
                publish(final, OutputConflictPolicy.ERROR, [])
            self.assertEqual(final.read_bytes(), b"existing")
            with patch("tescam_cli.safe_output.os.replace", side_effect=OSError(errno.EIO, "failed")):
                with self.assertRaises(OSError):
                    publish(final, OutputConflictPolicy.UNIQUE, [])
            self.assertEqual({path.name for path in Path(temp_dir).iterdir()}, {"out.mp4", "out-2.mp4"})

    def test_dangling_link_is_a_collision(self):
        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            try:
                final.symlink_to(Path(temp_dir) / "missing.mp4")
            except (OSError, NotImplementedError):
                self.skipTest("symlinks unavailable")
            with self.assertRaises(RuntimeError):
                with atomic_output_target(final, policy=OutputConflictPolicy.ERROR) as temp:
                    temp.write_bytes(b"new")
            self.assertTrue(final.is_symlink())
            self.assertFalse((Path(temp_dir) / "missing.mp4").exists())

    def test_cli_refuses_source_aliases_even_for_unselected_duplicates(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            (source / "a").mkdir(parents=True)
            (source / "b").mkdir()
            selected = source / "a" / "2026-01-01_00-00-00-front.mp4"
            duplicate = source / "b" / selected.name
            later = source / "2026-01-01_00-02-00-front.mp4"
            for path in (selected, duplicate, later):
                path.write_bytes(b"original")
            aliases = [selected, duplicate, later, source / "b" / ".." / "b" / selected.name]
            hardlink = root / "hardlink.mp4"
            os.link(duplicate, hardlink)
            aliases.append(hardlink)
            symlink = root / "alias.mp4"
            try:
                symlink.symlink_to(duplicate)
                aliases.append(symlink)
            except (OSError, NotImplementedError):
                pass
            with patch("tescam_cli.cli.resolve_tools", return_value=(Path("ffmpeg"), Path("ffprobe"))), \
                 patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()):
                for alias in aliases:
                    for policy in ("unique", "error", "overwrite"):
                        with self.subTest(alias=alias, policy=policy), redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                            result = main([str(source), "-o", str(alias), "--output-conflict", policy,
                                           "--start", "2026-01-01_00-00-00", "--end", "2026-01-01_00-01-00"])
                        self.assertEqual(result, 1)
                        self.assertEqual(duplicate.read_bytes(), b"original")
                        self.assertEqual(later.read_bytes(), b"original")
                        self.assertEqual(selected.read_bytes(), b"original")

    def test_raw_symlink_alias_without_extension_is_refused(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            clip = source / "2026-01-01_00-00-00-front.mp4"
            clip.write_bytes(b"clip")
            alias = root / "alias"
            try:
                alias.symlink_to(clip)
            except (OSError, NotImplementedError):
                self.skipTest("symlinks unavailable")
            unrelated = root / "alias.mp4"
            unrelated.write_bytes(b"unrelated")
            with patch("tescam_cli.cli.resolve_tools", return_value=(Path("ffmpeg"), Path("ffprobe"))), \
                 patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()), \
                 redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                for policy in ("unique", "error", "overwrite"):
                    result = main([str(source), "-o", str(alias), "--output-conflict", policy, "--dry-run"])
                    self.assertEqual(result, 1)
            self.assertEqual(clip.read_bytes(), b"clip")
            self.assertEqual(unrelated.read_bytes(), b"unrelated")
            self.assertTrue(alias.is_symlink())

    def test_overwrite_unrelated_symlink_keeps_link_and_replaces_referent(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            (source / "2026-01-01_00-00-00-front.mp4").write_bytes(b"clip")
            target = root / "target.mp4"
            target.write_bytes(b"old")
            alias = root / "out.mp4"
            try:
                alias.symlink_to(target)
            except (OSError, NotImplementedError):
                self.skipTest("symlinks unavailable")
            with patch("tescam_cli.cli.resolve_tools", return_value=(Path("ffmpeg"), Path("ffprobe"))), \
                 patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()), \
                 patch("tescam_cli.composer.FfmpegRunner", return_value=FakeRunner()), \
                 redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                for requested_path in (alias, alias.with_suffix(""), root):
                    with self.subTest(requested_path=requested_path):
                        target.write_bytes(b"old")
                        if requested_path == root:
                            directory_alias = root / "tescam_evidence-hevc_2026-01-01_00-00-00_to_2026-01-01_00-01-00.mp4"
                            directory_alias.symlink_to(target)
                            checked_alias = directory_alias
                        else:
                            checked_alias = alias
                        result = main([str(source), "-o", str(requested_path), "--output-conflict", "overwrite"])
                        self.assertEqual(result, 0)
                        self.assertTrue(checked_alias.is_symlink())
                        self.assertEqual(target.read_bytes(), b"fake")

    def test_overwrite_symlink_to_mov_normalises_referent_extension(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            (source / "2026-01-01_00-00-00-front.mp4").write_bytes(b"clip")
            target = root / "saved.mov"
            target.write_bytes(b"old movie")
            alias = root / "alias.mp4"
            try:
                alias.symlink_to(target)
            except (OSError, NotImplementedError):
                self.skipTest("symlinks unavailable")
            with patch("tescam_cli.cli.resolve_tools", return_value=(Path("ffmpeg"), Path("ffprobe"))), \
                 patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()), \
                 patch("tescam_cli.composer.FfmpegRunner", return_value=FakeRunner()), \
                 redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                result = main([str(source), "-o", str(alias), "--output-conflict", "overwrite"])
            self.assertEqual(result, 0)
            self.assertTrue(alias.is_symlink())
            self.assertEqual(alias.resolve(), target.resolve())
            self.assertEqual(target.read_bytes(), b"old movie")
            self.assertEqual((root / "saved.mp4").read_bytes(), b"fake")

    def test_unique_skips_numbered_source_alias(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "source.mp4"
            source.write_bytes(b"clip")
            final = root / "out.mp4"
            final.write_bytes(b"old")
            alias = root / "out-2.mp4"
            try:
                alias.symlink_to(source)
            except (OSError, NotImplementedError):
                self.skipTest("symlinks unavailable")
            published = []
            with atomic_output_target(final, policy=OutputConflictPolicy.UNIQUE,
                                      protected_sources=[source], published=published) as temp:
                temp.write_bytes(b"new")
            self.assertEqual(published[0].name, "out-3.mp4")
            self.assertEqual(source.read_bytes(), b"clip")
            self.assertTrue(alias.is_symlink())

    def test_interactive_explicit_source_is_refused(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            clip = root / "2026-01-01_00-00-00-front.mp4"
            clip.write_bytes(b"clip")
            inputs = [str(root), "", "", "", "", str(clip), "", "", ""]
            with patch("builtins.input", side_effect=inputs), \
                 patch("tescam_cli.cli.resolve_tools", return_value=(Path("ffmpeg"), Path("ffprobe"))), \
                 patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()), \
                 redirect_stdout(StringIO()), redirect_stderr(StringIO()):
                result = main(["--interactive", "--dry-run"])
            self.assertEqual(result, 1)
            self.assertEqual(clip.read_bytes(), b"clip")

    def test_interactive_preserves_original_basename_for_unique_retry(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            (root / "2026-01-01_00-00-00-front.mp4").write_bytes(b"clip")
            final = root / "out.mp4"
            final.write_bytes(b"old")
            inputs = [str(root), "", "", "", "", str(final), "", "", ""]
            with patch("builtins.input", side_effect=inputs), redirect_stdout(StringIO()):
                options = prompt_run_options(Path("ffmpeg"), Path("ffprobe"), DuplicatePolicy.MERGE_BY_TIME,
                                             OutputConflictPolicy.UNIQUE, FakeMediaProbe())
            plan = RunPlanBuilder(FakeMediaProbe()).build(options)
            self.assertEqual(plan.output_base, final)
            self.assertEqual(plan.output_file.name, "out-2.mp4")
            plan.output_file.write_bytes(b"late")
            published = []
            with atomic_output_target(plan.output_base, policy=plan.output_conflict, published=published) as temp:
                temp.write_bytes(b"new")
            self.assertEqual(published[0].name, "out-3.mp4")
            self.assertEqual(plan.output_file.read_bytes(), b"late")

    def test_atomic_output_target_replaces_on_success(self):
        with TemporaryDirectory() as temp_dir:
            final = Path(temp_dir) / "out.mp4"
            final.write_bytes(b"old")
            with atomic_output_target(final) as temp:
                temp.write_bytes(b"new")
            self.assertEqual(final.read_bytes(), b"new")

    def test_ffconcat_path_escapes_quotes_and_rejects_newlines(self):
        with TemporaryDirectory() as temp_dir:
            name = "clip with 'quote'.mp4" if os.name == "nt" else r"clip with 'quote' and one\two.mp4"
            path = Path(temp_dir) / name
            path.write_bytes(b"x")
            escaped = ffconcat_path(path)
            # A literal single quote must be emitted as the 4-char ffmpeg
            # sequence '\'' (close, escaped-quote, reopen) — NOT the
            # doubled-backslash form '\\'' which ffmpeg mis-parses.
            self.assertIn("'\\''", escaped)
            self.assertNotIn("'\\\\''", escaped)
            # Round-trip: wrap in single quotes as the concat writer does and
            # decode the escape; it must reproduce the original resolved path.
            wrapped = f"'{escaped}'"
            decoded = wrapped[1:-1].replace("'\\''", "'")
            self.assertEqual(decoded, path.resolve().as_posix())
            bad = Path(temp_dir) / "bad\nname.mp4"
            with self.assertRaises(UnsafeConcatPath):
                validate_ffconcat_path(bad)

            if os.name != "nt":
                link = Path(temp_dir) / "link"
                link.symlink_to(bad)
                with self.assertRaises(UnsafeConcatPath):
                    ffconcat_path(link)

        class WindowsPath(PureWindowsPath):
            def resolve(self):
                return self

        for convert in (ffconcat_path, ffmpeg_tools.ffconcat_path):
            self.assertEqual(
                convert(WindowsPath(r"C:\Users\O'Brien\my clips\part.mp4")), r"C:/Users/O'\''Brien/my clips/part.mp4"
            )
            self.assertEqual(convert(WindowsPath(r"\\server\share\part.mp4")), "//server/share/part.mp4")


if __name__ == "__main__":
    unittest.main()
