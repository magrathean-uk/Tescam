from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from tescam_cli.cli import (
    RunOptions,
    RunPlanBuilder,
    apply_output_conflict_policy,
    build_parser,
    main,
    resolve_output_path,
    unique_output_path,
)
from tescam_cli.domain_contract import write_manifest_json
from tescam_cli.composer import RenderConcatStarted, RenderPartStarted, RenderStarted, compose
from tescam_cli.models import (
    Camera,
    CellSpec,
    ClipSet,
    ComposePlan,
    Dimensions,
    DuplicatePolicy,
    EncoderPlan,
    LayoutKind,
    LayoutSpec,
    OutputConflictPolicy,
    SelectedSet,
)


class FakeMediaProbe:
    def duration(self, _ffprobe, _media_path):
        return 60.0

    def file_start(self, _ffprobe, _media_path):
        return 0.0

    def first_picture(self, _ffprobe, _media_path):
        return 0.0

    def dimensions(self, _ffprobe, _media_path):
        return Dimensions(width=160, height=90)

    def fps_metadata(self, _ffprobe, _media_path):
        return 25.0

    def has_video_stream(self, _ffprobe, _media_path):
        return True

    def has_colour_matrix(self, _ffprobe, _media_path):
        return True

    def picture_holes(self, _ffprobe, _media_path):
        return ()

    def decoded_holes(self, _ffprobe, _media_path):
        return ()

    def lost_pictures(self, _ffprobe, _media_path):
        return False

    def frame_count(self, _ffprobe, _media_path):
        return None

    def choose_encoder(self, _ffmpeg, mode, _x265_preset, _canvas=None):
        return EncoderPlan(mode=mode, args=["-c:v", "libx265"], output_extension="mp4", label=f"{mode}_fake")


class FakeRunner:
    def __init__(self):
        self.commands = []

    def run(self, args, cwd=None):
        command = list(args)
        is_concat = "-f" in command and "concat" in command
        self.before_run(command, is_concat)
        self.commands.append((command, cwd))
        if is_concat:
            Path(command[-1]).write_bytes(b"fake")

    def before_run(self, command, is_concat):
        """For subclasses. An exception from here leaves the command out of ``commands``."""


class FakeReporter:
    def __init__(self):
        self.events = []

    def handle_render_event(self, event):
        self.events.append(event)


class CliPathTests(unittest.TestCase):
    def test_unique_output_path_adds_incrementing_suffix(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            original = root / "out.mp4"
            second = root / "out-2.mp4"
            original.write_bytes(b"x")
            second.write_bytes(b"x")

            resolved = unique_output_path(original)

        self.assertEqual(resolved.name, "out-3.mp4")

    def test_apply_output_conflict_policy_errors_when_requested(self):
        with TemporaryDirectory() as temp_dir:
            path = Path(temp_dir) / "existing.mp4"
            path.write_bytes(b"x")

            with self.assertRaises(RuntimeError):
                apply_output_conflict_policy(path, OutputConflictPolicy.ERROR)

    def test_apply_output_conflict_policy_overwrite_keeps_existing_path(self):
        with TemporaryDirectory() as temp_dir:
            path = Path(temp_dir) / "existing.mp4"
            path.write_bytes(b"x")

            resolved = apply_output_conflict_policy(path, OutputConflictPolicy.OVERWRITE)

        self.assertEqual(resolved, path)

    def test_resolve_output_path_uses_directory_argument_as_output_folder(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "source"
            destination = root / "exports"
            source.mkdir()
            destination.mkdir()
            start = datetime(2026, 1, 1, 0, 0, 0)
            end = datetime(2026, 1, 1, 0, 1, 0)

            resolved = resolve_output_path(
                source,
                str(destination),
                mode="lossless",
                start_time=start,
                end_time=end,
                output_conflict=OutputConflictPolicy.UNIQUE,
            )

        self.assertEqual(resolved.parent, destination.resolve())
        self.assertTrue(resolved.name.startswith("tescam_lossless_"))
        self.assertEqual(resolved.suffix, ".mp4")

    def test_output_name_keeps_everything_that_is_not_a_movie_ending(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir).resolve()
            start = datetime(2026, 1, 1, 0, 0, 0)
            end = datetime(2026, 1, 1, 0, 1, 0)
            default_name = "tescam_share_2026-01-01_00-00-00_to_2026-01-01_00-01-00.mp4"
            for name, expected in {
                "trip": "trip.mp4",
                "trip.v2": "trip.v2.mp4",
                "2026.12.22_front": "2026.12.22_front.mp4",
                "trip.MP4": "trip.MP4",
                "trip.mov": "trip.mp4",
                "exports/": f"exports/{default_name}",
            }.items():
                with self.subTest(name=name):
                    resolved = resolve_output_path(root, f"{root}/{name}", "share", start, end)
                    self.assertEqual(resolved, root / expected)
            self.assertEqual(list(root.iterdir()), [])
            (root / "taken").write_bytes(b"x")
            with self.assertRaisesRegex(RuntimeError, "is a file"):
                resolve_output_path(root, f"{root}/taken/", "share", start, end)

    def test_default_output_path_does_not_create_output_directory(self):
        with TemporaryDirectory() as temp_dir:
            source = Path(temp_dir)
            start = datetime(2026, 1, 1, 0, 0, 0)
            end = datetime(2026, 1, 1, 0, 1, 0)

            resolved = resolve_output_path(
                source,
                None,
                mode="lossless",
                start_time=start,
                end_time=end,
                output_conflict=OutputConflictPolicy.UNIQUE,
            )

            self.assertEqual(resolved.parent, (source / "output").resolve())
            self.assertFalse((source / "output").exists())

    def test_dry_run_json_defaults_to_stdout_and_implies_no_render_contract(self):
        args = build_parser().parse_args(["/tmp/source", "--dry-run-json"])

        self.assertEqual(args.dry_run_json, "-")

    def test_parser_defaults_to_app_style_evidence_hevc(self):
        args = build_parser().parse_args(["/tmp/source"])

        self.assertEqual(args.mode, "evidence-hevc")

    def test_parser_accepts_legacy_quality_mode(self):
        args = build_parser().parse_args(["/tmp/source", "--mode", "quality"])

        self.assertEqual(args.mode, "quality")

    def test_dry_run_json_accepts_output_path(self):
        args = build_parser().parse_args(["/tmp/source", "--dry-run-json", "/tmp/manifest.json"])

        self.assertEqual(args.dry_run_json, "/tmp/manifest.json")

    def test_run_plan_builder_resolves_plan_with_fake_probe(self):
        with TemporaryDirectory() as temp_dir:
            source = Path(temp_dir)
            for camera in ["front", "rear", "left_repeater", "right_repeater"]:
                (source / f"2026-01-01_00-00-00-{camera}.mp4").write_bytes(b"x")

            plan = RunPlanBuilder(media_probe=FakeMediaProbe()).build(
                RunOptions(
                    source_dir=source,
                    output_arg=None,
                    start_arg=None,
                    end_arg=None,
                    profile="legacy4",
                    mode="lossless",
                    ffmpeg=Path("/fake/ffmpeg"),
                    ffprobe=Path("/fake/ffprobe"),
                    workdir_arg=None,
                    keep_workdir=False,
                    x265_preset="medium",
                    loglevel="info",
                    duplicate_policy=DuplicatePolicy.MERGE_BY_TIME,
                    output_conflict=OutputConflictPolicy.UNIQUE,
                )
            )

        self.assertEqual(len(plan.selected_sets), 1)
        self.assertEqual(plan.layout.kind.value, "4up")
        self.assertEqual(plan.fps, 25.0)
        self.assertEqual(plan.frame_rate.source, "metadata")
        manifest = plan.dry_run_manifest()
        self.assertEqual(manifest["fps"], 25.0)
        self.assertEqual(manifest["frame_rate"]["fps"], 25.0)
        self.assertEqual(manifest["frame_rate"]["source"], "metadata")
        self.assertEqual(manifest["schema_version"], 1)
        self.assertEqual(plan.encoder.label, "lossless_fake")

    def test_dry_run_does_not_create_workdir(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            for camera in ["front", "rear", "left_repeater", "right_repeater"]:
                (source / f"2026-01-01_00-00-00-{camera}.mp4").write_bytes(b"x")
            clips = sorted(source.iterdir())
            workdir = root / "work"

            for option in ("--dry-run", "--dry-run-json"):
                with self.subTest(option=option):
                    with patch("tescam_cli.cli.resolve_tools", return_value=(Path("/fake/ffmpeg"), Path("/fake/ffprobe"))):
                        with patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()):
                            with redirect_stdout(StringIO()):
                                result = main([str(source), option, "--workdir", str(workdir), "--profile", "legacy4"])

                    self.assertEqual(result, 0)
                    # Checked before the temporary folder is removed with everything in it.
                    self.assertFalse(workdir.exists())
                    self.assertEqual(list(root.iterdir()), [source])
                    self.assertEqual(sorted(source.iterdir()), clips)

    def test_manifest_refuses_existing_files_and_preserves_bytes(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            clip = source / "2026-01-01_00-00-00-front.mp4"
            clip.write_bytes(b"original clip bytes")
            existing = root / "existing.json"
            existing.write_bytes(b"existing unrelated bytes")
            targets = [clip, existing]
            alias = root / "clip-alias.json"
            try:
                alias.symlink_to(clip)
            except (OSError, NotImplementedError):
                pass
            else:
                targets.append(alias)
                dangling = root / "dangling.json"
                dangling.symlink_to(root / "missing.json")
                targets.append(dangling)

            with patch("tescam_cli.cli.resolve_tools", return_value=(Path("/fake/ffmpeg"), Path("/fake/ffprobe"))):
                with patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()):
                    for target in targets:
                        with self.subTest(target=target):
                            before = set(target.parent.iterdir())
                            stdout, stderr = StringIO(), StringIO()
                            with redirect_stdout(stdout), redirect_stderr(stderr):
                                result = main([str(source), "--dry-run-json", str(target)])
                            self.assertEqual(result, 1)
                            self.assertEqual(stdout.getvalue(), "")
                            self.assertIn("already exists", stderr.getvalue())
                            self.assertEqual(clip.read_bytes(), b"original clip bytes")
                            self.assertEqual(existing.read_bytes(), b"existing unrelated bytes")
                            self.assertFalse((root / "missing.json").exists())
                            self.assertEqual(set(target.parent.iterdir()), before)
                            if target in (alias, root / "dangling.json"):
                                self.assertTrue(target.is_symlink())

    def test_manifest_write_and_flush_failures_leave_no_partial_file(self):
        from tempfile import NamedTemporaryFile

        class FailingOutput:
            def __init__(self, output, failure):
                self.output = output
                self.name = output.name
                self.failure = failure

            def __enter__(self):
                return self

            def write(self, payload):
                self.output.write(payload[:5])
                if self.failure == "write":
                    raise OSError("synthetic write failure")

            def __exit__(self, exc_type, exc, traceback):
                self.output.close()
                if self.failure == "flush" and exc is None:
                    raise OSError("synthetic flush failure")

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            existing = root / "existing"
            existing.write_bytes(b"preserve")
            target = root / "manifest.json"
            for failure in ("write", "flush"):
                with self.subTest(failure=failure):
                    def failing_file(**kwargs):
                        return FailingOutput(NamedTemporaryFile(**kwargs), failure)

                    with patch("tescam_cli.domain_contract.tempfile.NamedTemporaryFile", side_effect=failing_file):
                        with self.assertRaisesRegex(RuntimeError, "Cannot write manifest"):
                            write_manifest_json({"schema_version": 1}, str(target))
                    self.assertEqual(set(root.iterdir()), {existing})
                    self.assertEqual(existing.read_bytes(), b"preserve")
                    write_manifest_json({"schema_version": 1}, str(target))
                    self.assertEqual(json.loads(target.read_text()), {"schema_version": 1})
                    target.unlink()

    def test_manifest_fresh_file_and_stdout_are_schema_v1_json(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            source = root / "clips"
            source.mkdir()
            (source / "2026-01-01_00-00-00-front.mp4").write_bytes(b"clip")
            target = root / "new" / "manifest.json"
            with patch("tescam_cli.cli.resolve_tools", return_value=(Path("/fake/ffmpeg"), Path("/fake/ffprobe"))):
                with patch("tescam_cli.cli.MediaProbe", return_value=FakeMediaProbe()):
                    stdout, stderr = StringIO(), StringIO()
                    with redirect_stdout(stdout), redirect_stderr(stderr):
                        result = main([str(source), "--dry-run-json", str(target)])
                    self.assertEqual(result, 0)
                    self.assertEqual(stdout.getvalue(), "")
                    self.assertEqual(stderr.getvalue(), "")
                    file_manifest = json.loads(target.read_text(encoding="utf-8"))
                    stdout, stderr = StringIO(), StringIO()
                    with redirect_stdout(stdout), redirect_stderr(stderr):
                        result = main([str(source), "--dry-run-json"])
                    self.assertEqual(result, 0)
                    self.assertEqual(stderr.getvalue(), "")
                    self.assertEqual(json.loads(stdout.getvalue()), file_manifest)
                    self.assertEqual(file_manifest["schema_version"], 1)

    def test_compose_emits_render_events_without_printing(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            clip = root / "2026-01-01_00-00-00-front.mp4"
            clip.write_bytes(b"x")
            selected = SelectedSet(
                clip_set=ClipSet(
                    timestamp="2026-01-01_00-00-00",
                    start_time=datetime(2026, 1, 1, 0, 0, 0),
                    files={Camera.FRONT: clip},
                ),
                duration=1.0,
                trim_start=0.0,
                trim_end=1.0,
            )
            layout = LayoutSpec(
                kind=LayoutKind.FOUR_UP,
                cameras=[Camera.FRONT],
                cell_by_camera={Camera.FRONT: CellSpec(width=160, height=90, x=0, y=0)},
                canvas_width=160,
                canvas_height=90,
            )
            runner = FakeRunner()
            reporter = FakeReporter()
            plan = ComposePlan(
                source_dir=root,
                output_file=root / "out.mp4",
                ffmpeg=Path("/fake/ffmpeg"),
                ffprobe=Path("/fake/ffprobe"),
                layout=layout,
                fps=10.0,
                encoder=EncoderPlan(
                    mode="lossless",
                    args=["-c:v", "libx265"],
                    output_extension="mp4",
                    label="lossless_fake",
                ),
                selected_sets=[selected],
                workdir=root / "work",
                keep_workdir=False,
                loglevel="info",
                media_probe=FakeMediaProbe(),
                ffmpeg_runner=runner,
                render_reporter=reporter,
            )
            output = StringIO()

            with redirect_stdout(output):
                compose(plan)

        self.assertEqual(output.getvalue(), "")
        self.assertEqual(len(runner.commands), 2)
        self.assertIsInstance(reporter.events[0], RenderStarted)
        self.assertIsInstance(reporter.events[1], RenderPartStarted)
        self.assertIsInstance(reporter.events[2], RenderConcatStarted)


if __name__ == "__main__":
    unittest.main()
