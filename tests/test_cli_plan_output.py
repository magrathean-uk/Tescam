"""Human-readable plan and run-outcome output (#38)."""
from collections.abc import Sequence
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory as _TemporaryDirectory
import unittest
from unittest.mock import patch

from tescam_cli.cli import main, print_events_table
from tescam_cli.events import CamEvent
from tescam_cli.plan_report import clock_gaps, clock_text, frame_rate_text
from tescam_cli.frame_rate import resolve_export_fps
from tests.test_cli import FakeMediaProbe, FakeRunner


class TemporaryDirectory(_TemporaryDirectory):
    """Resolved path, so expectations match the paths the CLI reports."""

    def __enter__(self):
        return str(Path(super().__enter__()).resolve())


class NoRateProbe(FakeMediaProbe):
    def fps_metadata(self, _ffprobe, _media_path):
        return None


def make_clip(root: Path, stamp: str, camera: str) -> None:
    (root / f"{stamp}-{camera}.mp4").write_bytes(b"x")


def run_cli(argv, probe=None, runner_factory=None):
    out, err = StringIO(), StringIO()
    patches = [
        patch("tescam_cli.cli.resolve_tools", return_value=(Path("/fake/ffmpeg"), Path("/fake/ffprobe"))),
        patch("tescam_cli.cli.MediaProbe", return_value=probe or FakeMediaProbe()),
    ]
    if runner_factory is not None:
        patches.append(patch("tescam_cli.composer.FfmpegRunner", runner_factory))
    for item in patches:
        item.start()
    try:
        with redirect_stdout(out), redirect_stderr(err):
            code = main(argv)
    finally:
        for item in reversed(patches):
            item.stop()
    return code, out.getvalue(), err.getvalue()


class MixedSourceDryRunTests(unittest.TestCase):
    def build_source(self, root: Path) -> Path:
        source = root / "clips"
        source.mkdir()
        # 00:00 has front, back, right_repeater and a pillar-era "left" camera;
        # 00:03 has front, back only. Minutes 1-3 have no footage at all.
        for camera in ["front", "back", "right_repeater", "left"]:
            make_clip(source, "2026-01-01_00-00-00", camera)
        for camera in ["front", "back"]:
            make_clip(source, "2026-01-01_00-03-00", camera)
        return source

    def test_dry_run_predicts_duration_gaps_cells_omissions_rate_and_overlays(self):
        with TemporaryDirectory() as root:
            source = self.build_source(Path(root))
            code, out, err = run_cli([str(source), "--dry-run", "--profile", "legacy4", "--mode", "lossless"])

        self.assertEqual(code, 0, err)
        self.assertIn("Length: 2:00.0 of footage will play (clock range 4:00.0)", out)
        self.assertIn("Gaps:   1 gap(s), 2:00.0 of the clock range has no footage", out)
        self.assertIn("2026-01-01 00:01:00 -> 00:03:00 (2:00.0)", out)
        self.assertIn("Canvas: 320x180 (4up)", out)
        self.assertIn("Cells:  back=160x90, front=160x90, left_repeater=160x90, right_repeater=160x90", out)
        self.assertIn("Rate:   25.000 (metadata)", out)
        self.assertIn("included front, back, right_repeater (1 of 2 clips)", out)
        self.assertIn("missing left_repeater (their cells render black)", out)
        self.assertIn("hidden left (in the sources but outside the 4up layout, not exported)", out)
        self.assertIn("Overlays: none.", out)
        self.assertIn("native-app features", out)
        self.assertIn("Dry run: nothing was rendered or written.", out)

    def test_lossless_is_described_as_the_composed_grid_not_the_source_streams(self):
        with TemporaryDirectory() as root:
            source = self.build_source(Path(root))
            _, lossless, _ = run_cli([str(source), "--dry-run", "--profile", "legacy4", "--mode", "lossless"])
            _, evidence, _ = run_cli([str(source), "--dry-run", "--profile", "legacy4"])

        self.assertIn("lossless HEVC of the composed grid", lossless)
        self.assertIn("scaled, tiled and converted to 8-bit 4:2:0", lossless)
        self.assertIn("not to the original streams", lossless)
        self.assertIn("Original video tracks, audio and SEI telemetry are not preserved", lossless)
        self.assertNotIn("lossless HEVC of the composed grid", evidence)
        self.assertIn("original video tracks, audio and SEI telemetry are not preserved", evidence)

    def test_frame_rate_fallback_is_named(self):
        with TemporaryDirectory() as root:
            source = self.build_source(Path(root))
            _, out, _ = run_cli([str(source), "--dry-run", "--profile", "legacy4"], probe=NoRateProbe())

        self.assertIn("Rate:   36.027 (fallback: 5 source rate(s) unusable, using the Tesla nominal 36.027)", out)

    def test_frame_rate_text_variants(self):
        self.assertEqual(frame_rate_text(25.0, None), "25.000")
        self.assertEqual(
            frame_rate_text(36.027, resolve_export_fps([])),
            "36.027 (fallback: no source rate found, using the Tesla nominal 36.027)",
        )
        mixed = resolve_export_fps([24.0, 36.0, 120.0])
        text = frame_rate_text(mixed.fps, mixed)
        self.assertIn("mixed source rates 24/36", text)
        self.assertIn("1 unusable source rate(s) ignored", text)

    def test_json_dry_run_is_pure_json_and_schema_compatible(self):
        with TemporaryDirectory() as root:
            source = self.build_source(Path(root))
            code, out, err = run_cli([str(source), "--dry-run-json", "--profile", "legacy4"])

        self.assertEqual(code, 0, err)
        manifest = json.loads(out)  # nothing but the manifest on stdout
        self.assertEqual(manifest["schema_version"], 1)
        self.assertEqual(manifest["type"], "tescam.dry-run")
        required = {
            "schema_version", "type", "source_dir", "output_file", "range", "profile", "mode", "encoder",
            "fps", "duplicate_policy", "output_conflict", "telemetry", "scan", "selection", "layout",
            "dimensions", "frame_rate",
        }
        self.assertTrue(required <= set(manifest), required - set(manifest))
        self.assertEqual(manifest["selection"]["rendered_duration"], 120.0)
        self.assertEqual(manifest["layout"]["hidden_cameras"], ["left"])
        self.assertFalse(manifest["telemetry"]["cli_render_overlay"])


class UnreadableAndShortClipTests(unittest.TestCase):
    class Probe(FakeMediaProbe):
        def has_video_stream(self, _ffprobe, path):
            return "back" not in path.name

        def duration(self, _ffprobe, path):
            return 20.0 if "left_repeater" in path.name else 60.0

    def test_dry_run_names_cameras_that_will_be_black(self):
        with TemporaryDirectory() as root:
            for camera in ["front", "back", "left_repeater"]:
                make_clip(Path(root), "2026-01-01_00-00-00", camera)
            code, out, err = run_cli([root, "--dry-run", "--profile", "legacy4"], probe=self.Probe())
            json_code, manifest, json_err = run_cli(
                [root, "--dry-run-json", "--profile", "legacy4"], probe=self.Probe()
            )
        self.assertEqual(code, 0, err)
        self.assertEqual(json_code, 0, json_err)
        self.assertIn("Cameras: included front, left_repeater\n", out)
        self.assertIn("missing right_repeater (their cells render black)", out)
        self.assertIn("unreadable back (1 clip(s)) (their cells render black)", out)
        self.assertIn("back camera could not be read (clip 2026-01-01_00-00-00): black from 0:00.0 to 1:00.0.", out)
        self.assertIn("left_repeater camera ended early", out)
        self.assertIn("black from 0:20.3 to 1:00.0.", out)
        coverage = json.loads(manifest)["coverage"]
        self.assertEqual(coverage["unreadable_clips"], ["2026-01-01_00-00-00-back.mp4"])
        clip = "2026-01-01_00-00-00"
        self.assertEqual(coverage["black_intervals"], [
            {"camera": "back", "reason": "unreadable", "start": 0.0, "end": 60.0, "clip": clip},
            {"camera": "right_repeater", "reason": "absent", "start": 0.0, "end": 60.0, "clip": clip},
            {"camera": "left_repeater", "reason": "ended", "start": 20.25, "end": 60.0, "clip": clip},
        ])


class EventReasonTests(unittest.TestCase):
    LONG = "sentry_aware_object_detection_then_user_interaction_dashcam_panic"

    def events(self):
        return [
            CamEvent(
                folder=Path("SentryClips/2026-01-01_00-00-00"), category="SentryClips",
                timestamp=datetime(2026, 1, 1, 0, 0, 30), reason=self.LONG, city="Somewhere", street=None,
                latitude=None, longitude=None,
            ),
            CamEvent(
                folder=Path("SavedClips/2026-01-01_01-00-00"), category="SavedClips",
                timestamp=datetime(2026, 1, 1, 1, 0, 30), reason="user_interaction_honk", city="Elsewhere", street=None,
                latitude=None, longitude=None,
            ),
        ]

    def table(self, **kwargs):
        out = StringIO()
        with redirect_stdout(out):
            print_events_table(self.events(), **kwargs)
        return out.getvalue()

    def test_default_table_marks_truncation_and_points_to_the_flag(self):
        text = self.table()
        self.assertNotIn(self.LONG, text)
        self.assertIn(self.LONG[:31] + "…", text)
        self.assertIn("--full-reasons", text)
        self.assertIn("user_interaction_honk", text)

    def test_full_reasons_shows_the_whole_reason(self):
        text = self.table(full_reasons=True)
        self.assertIn(f"Reason: {self.LONG}", text)
        self.assertNotIn("Add --full-reasons", text)

    def test_selected_event_is_described_in_full(self):
        from tescam_cli.cli import describe_event

        text = describe_event(1, self.events()[0])
        self.assertIn(self.LONG, text)
        self.assertTrue(text.startswith("Event 1: 2026-01-01 00:00:30 sentry"))

    def test_untruncated_table_has_no_hint(self):
        out = StringIO()
        with redirect_stdout(out):
            print_events_table(self.events()[1:])
        self.assertNotIn("--full-reasons", out.getvalue())


class CountedArguments(Sequence):
    """Command arguments that count how often they are read from start to end."""

    def __init__(self, *values):
        self.values = values
        self.reads = 0

    def __getitem__(self, index):
        return self.values[index]

    def __len__(self):
        return len(self.values)

    def __iter__(self):
        self.reads += 1
        return iter(self.values)


class FakeRunnerTests(unittest.TestCase):
    """The runner that stands in for FFmpeg in these tests."""

    def test_each_command_is_read_once(self):
        with TemporaryDirectory() as root:
            movie = Path(root) / "movie.mp4"
            part = CountedArguments("ffmpeg", "-i", "front.mp4", "part.mp4")
            concat = CountedArguments("ffmpeg", "-f", "concat", str(movie))
            seen = []

            def note(kind):
                return lambda command: seen.append((kind, command, len(runner.commands), movie.exists()))

            runner = RunOutcomeTests.runner(on_concat=note("concat"), on_part=note("part"))()
            runner.run(part, cwd=Path(root))
            runner.run(concat)

            self.assertEqual((part.reads, concat.reads), (1, 1))
            self.assertEqual(runner.commands, [(list(part.values), Path(root)), (list(concat.values), None)])
            # The callback comes before the command is noted and before the movie is there.
            self.assertEqual(seen, [("part", list(part.values), 0, False), ("concat", list(concat.values), 1, False)])
            self.assertEqual(movie.read_bytes(), b"fake")
            self.assertEqual([path.name for path in Path(root).iterdir()], ["movie.mp4"])

    def test_a_failing_callback_stops_the_command(self):
        def boom(_command):
            raise RuntimeError("ffmpeg exploded")

        with TemporaryDirectory() as root:
            for kind, arguments in (("on_part", ("part.mp4",)), ("on_concat", ("-f", "concat", f"{root}/movie.mp4"))):
                with self.subTest(kind):
                    runner = RunOutcomeTests.runner(**{kind: boom})()
                    command = CountedArguments("ffmpeg", *arguments)
                    with self.assertRaisesRegex(RuntimeError, "ffmpeg exploded"):
                        runner.run(command)
                    self.assertEqual((command.reads, runner.commands), (1, []))
                    self.assertEqual(list(Path(root).iterdir()), [])


class RunOutcomeTests(unittest.TestCase):
    def setup_source(self, root: Path) -> Path:
        source = root / "clips"
        source.mkdir()
        for camera in ["front", "back", "left_repeater", "right_repeater"]:
            make_clip(source, "2026-01-01_00-00-00", camera)
        return source

    @staticmethod
    def runner(on_concat=None, on_part=None):
        class Runner(FakeRunner):
            def before_run(self, command, is_concat):
                callback = on_concat if is_concat else on_part
                if callback is not None:
                    callback(command)

        return lambda *a, **k: Runner()

    def leftovers(self, directory: Path):
        return sorted(p.name for p in directory.iterdir())

    def test_success_reports_published_path_and_removes_workdir(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            code, out, err = run_cli(
                [str(source), "-o", str(root / "out.mp4"), "--profile", "legacy4"],
                runner_factory=self.runner(),
            )
            self.assertEqual(code, 0, err)
            self.assertIn(f"Done: {root / 'out.mp4'}", out)
            self.assertNotIn("Note:", out)
            self.assertNotIn("Workdir kept", out)
            self.assertEqual(err, "")

    def test_late_collision_names_what_was_actually_published(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            planned = root / "out.mp4"

            def appears(_command):
                planned.write_bytes(b"someone else")

            code, out, err = run_cli(
                [str(source), "-o", str(planned), "--profile", "legacy4"],
                runner_factory=self.runner(on_concat=appears),
            )
            self.assertEqual(code, 0, err)
            self.assertIn(f"Done: {root / 'out-2.mp4'}", out)
            self.assertIn(f"Note: {planned} was planned but is taken", out)
            self.assertEqual(planned.read_bytes(), b"someone else")

    def test_a_name_that_becomes_free_is_not_called_taken(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            requested = root / "out.mp4"
            requested.write_bytes(b"moved away during the run")
            code, out, err = run_cli(
                [str(source), "-o", str(requested), "--profile", "legacy4"],
                runner_factory=self.runner(on_concat=lambda _command: requested.unlink()),
            )
            self.assertEqual(code, 0, err)
            self.assertIn(f"Done: {requested}\n", out)
            self.assertIn(f"Note: {root / 'out-2.mp4'} was planned, but {requested} had become free", out)
            self.assertNotIn("is taken", out)
            self.assertNotIn("replaced", out)

    def test_a_file_that_appears_during_an_overwrite_run_is_reported_as_replaced(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            final = root / "out.mp4"
            code, out, err = run_cli(
                [str(source), "-o", str(final), "--profile", "legacy4", "--output-conflict", "overwrite"],
                runner_factory=self.runner(on_concat=lambda _command: final.write_bytes(b"someone else")),
            )
            self.assertEqual(code, 0, err)
            self.assertIn(f"Note: replaced the file that was already at {final}.", out)

    def test_overwrite_success_says_it_replaced_the_existing_file(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            final = root / "out.mp4"
            final.write_bytes(b"old")
            code, out, err = run_cli(
                [str(source), "-o", str(final), "--profile", "legacy4", "--output-conflict", "overwrite"],
                runner_factory=self.runner(),
            )
            self.assertEqual(code, 0, err)
            self.assertIn(f"Done: {final}", out)
            self.assertIn(f"Note: replaced the file that was already at {final}.", out)
            self.assertEqual(final.read_bytes(), b"fake")

    def test_failed_run_leaves_existing_output_and_reports_it(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            final = root / "out.mp4"
            final.write_bytes(b"old")

            def boom(_command):
                raise RuntimeError("ffmpeg exploded")

            code, out, err = run_cli(
                [str(source), "-o", str(final), "--profile", "legacy4", "--output-conflict", "overwrite"],
                runner_factory=self.runner(on_concat=boom),
            )
            self.assertEqual(code, 1)
            self.assertIn("ERROR: ffmpeg exploded", err)
            self.assertIn("Status: failed; no output was published.", err)
            self.assertIn(f"Existing output left unchanged: {final}", err)
            self.assertIn("Work directory removed", err)
            self.assertNotIn("Done:", out)
            self.assertEqual(final.read_bytes(), b"old")
            self.assertEqual(self.leftovers(root), ["clips", "out.mp4"])

    def test_failed_run_with_nothing_there_says_nothing_was_written(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            final = root / "out.mp4"

            def boom(_command):
                raise RuntimeError("no space")

            code, _, err = run_cli(
                [str(source), "-o", str(final), "--profile", "legacy4"],
                runner_factory=self.runner(on_concat=boom),
            )
            self.assertEqual(code, 1)
            self.assertIn(f"Nothing was written to: {final}", err)
            self.assertFalse(final.exists())
            self.assertEqual(self.leftovers(root), ["clips"])

    def test_interrupted_run_is_distinct_and_keeps_exit_code_130(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            final = root / "out.mp4"
            final.write_bytes(b"old")

            def interrupt(_command):
                raise KeyboardInterrupt

            code, out, err = run_cli(
                [str(source), "-o", str(final), "--profile", "legacy4"],
                runner_factory=self.runner(on_part=interrupt),
            )
            self.assertEqual(code, 130)
            lines = err.splitlines()
            self.assertEqual(lines[0], "Interrupted.")
            self.assertIn("Status: interrupted; no output was published.", err)
            # The default conflict policy would have chosen out-2; out.mp4 is untouched.
            self.assertIn(f"Existing output left unchanged: {final}", err)
            self.assertNotIn("ERROR", err)
            self.assertEqual(final.read_bytes(), b"old")
            self.assertEqual(self.leftovers(root), ["clips", "out.mp4"])

    def test_explicit_workdir_is_kept_and_reported_after_failure(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            work = root / "work"

            def boom(_command):
                raise RuntimeError("bad concat")

            code, _, err = run_cli(
                [str(source), "-o", str(root / "out.mp4"), "--profile", "legacy4", "--workdir", str(work)],
                runner_factory=self.runner(on_concat=boom),
            )
            self.assertEqual(code, 1)
            self.assertIn(f"Work directory kept: {work}", err)
            self.assertTrue(work.exists())

    def test_plan_errors_before_rendering_add_no_status_block(self):
        with TemporaryDirectory() as root:
            root = Path(root)
            source = self.setup_source(root)
            code, _, err = run_cli([str(source), "--start", "2030-01-01 00:00:00", "--end", "2030-01-01 00:01:00"])
            self.assertEqual(code, 1)
            self.assertIn("ERROR:", err)
            self.assertNotIn("Status:", err)


class PlanReportUnitTests(unittest.TestCase):
    def test_clock_text(self):
        self.assertEqual(clock_text(0), "0:00.0")
        self.assertEqual(clock_text(125.26), "2:05.3")
        self.assertEqual(clock_text(3725), "1:02:05.0")

    def test_clock_gaps_ignores_rounding_and_overlap(self):
        from datetime import timedelta
        from tescam_cli.models import ClipSet, SelectedSet

        base = datetime(2026, 1, 1)

        def selected(offset, length):
            return SelectedSet(
                clip_set=ClipSet(timestamp="t", start_time=base + timedelta(seconds=offset), files={}),
                duration=length, trim_start=0.0, trim_end=length,
            )

        # Back to back with 0.4 s of rounding, then an overlap, then a real gap.
        sets = [selected(0, 60), selected(60.4, 60), selected(100, 60), selected(300, 60)]
        gaps = clock_gaps(sets)
        self.assertEqual(len(gaps), 1)
        self.assertEqual(gaps[0].start, base + timedelta(seconds=160))
        self.assertEqual(gaps[0].end, base + timedelta(seconds=300))


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
