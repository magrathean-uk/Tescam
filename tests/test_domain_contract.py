from contextlib import redirect_stderr
from io import StringIO
import json
import os
import shutil
import subprocess
import sys
from datetime import datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tescam_cli.cli import (
    apply_output_conflict_policy,
    dataset_range,
    default_output_filename,
    unique_output_path,
)
from tescam_cli.composer import (
    NORMAL_END_GRACE_SECONDS,
    CoverageGap,
    RenderConcatStarted,
    RenderCoverageGaps,
    compose,
    select_clip_sets,
)
from tescam_cli.domain_contract import (
    dry_run_manifest,
    manifest_json,
    scan_manifest,
    selected_sets_manifest,
)
from tescam_cli.ffmpeg_tools import MediaProbe, render_log_args, run_command
from tescam_cli.layouts import build_camera_layout_plan, build_layout, fill_missing_dimensions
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
from tescam_cli.scanner import scan_source

FIXTURE_DIR = Path(__file__).resolve().parent.parent / "fixtures" / "domain" / "cases"

# Stand-in ffprobe + duration that mirror ``script/regen_selection_fixtures.py``.
# Keep the two in lockstep; this parity test is the gate that catches drift.
_STUB_FFPROBE = Path("/usr/bin/ffprobe")
_STUB_DURATION_SECONDS = 60.0


class _StubMediaProbe:
    """Deterministic probe for fixture-driven selection tests.

    Same shape as ``script/regen_selection_fixtures.py``'s stub. Every clip is
    60 s, every clip has a video stream, dimensions/fps are unused for
    selection itself.
    """

    def duration(self, ffprobe, media_path):
        return _STUB_DURATION_SECONDS

    def has_video_stream(self, ffprobe, media_path):
        return True

    def dimensions(self, ffprobe, media_path):
        return None

    def fps(self, ffprobe, media_path):
        return 36.027

    def fps_metadata(self, ffprobe, media_path):
        return 36.027


class DomainFixtureParityTests(unittest.TestCase):
    def test_shared_scan_fixtures_match_python_manifest_for_all_duplicate_policies(self):
        cases = sorted(FIXTURE_DIR.glob("*.json"))
        self.assertGreaterEqual(len(cases), 4)
        for fixture_path in cases:
            with self.subTest(fixture=fixture_path.name):
                case = json.loads(fixture_path.read_text(encoding="utf-8"))
                with TemporaryDirectory() as temp_dir:
                    source = Path(temp_dir)
                    _materialize_case(case, source)
                    for policy in DuplicatePolicy:
                        with self.subTest(policy=policy.value):
                            result = scan_source(source, duplicate_policy=policy)
                            manifest = scan_manifest(result, source)
                            manifest.pop("schema_version")
                            manifest.pop("type")
                            self.assertEqual(manifest, case["expected_scan"][policy.value])

    def test_shared_layout_fixtures_round_trip_through_scan_then_layout_for_all_profiles(self):
        from tescam_cli.domain_contract import layout_manifest
        cases = sorted(FIXTURE_DIR.glob("*.json"))
        self.assertGreaterEqual(len(cases), 4)
        for fixture_path in cases:
            with self.subTest(fixture=fixture_path.name):
                case = json.loads(fixture_path.read_text(encoding="utf-8"))
                self.assertIn("expected_layout", case, f"{fixture_path.name} missing expected_layout")
                self.assertEqual(set(case["expected_layout"]), {"auto", "legacy4", "sixcam"})
                with TemporaryDirectory() as temp_dir:
                    source = Path(temp_dir)
                    _materialize_case(case, source)
                    scan = scan_source(source, duplicate_policy=DuplicatePolicy.MERGE_BY_TIME)
                    for profile in ("auto", "legacy4", "sixcam"):
                        with self.subTest(profile=profile):
                            layout = build_camera_layout_plan(
                                profile=profile,
                                available_cameras=scan.cameras,
                                probed_dimensions={},
                            )
                            self.assertEqual(layout_manifest(layout), case["expected_layout"][profile])

    def test_shared_selection_fixtures_round_trip_through_select_clip_sets_for_all_duplicate_policies(self):
        cases = sorted(FIXTURE_DIR.glob("*.json"))
        self.assertGreaterEqual(len(cases), 4)
        for fixture_path in cases:
            with self.subTest(fixture=fixture_path.name):
                case = json.loads(fixture_path.read_text(encoding="utf-8"))
                self.assertIn(
                    "expected_selection",
                    case,
                    f"{fixture_path.name} missing expected_selection — run script/regen_fixtures.py",
                )
                self.assertEqual(
                    set(case["expected_selection"]),
                    {policy.value for policy in DuplicatePolicy},
                    f"{fixture_path.name} expected_selection must cover every duplicate policy",
                )
                with TemporaryDirectory() as temp_dir:
                    source = Path(temp_dir)
                    _materialize_case(case, source)
                    for policy in DuplicatePolicy:
                        with self.subTest(policy=policy.value):
                            try:
                                scan = scan_source(source, duplicate_policy=policy)
                            except RuntimeError:
                                self.assertEqual(
                                    case["expected_selection"][policy.value],
                                    {"clip_set_count": 0, "rendered_duration": 0.0, "clip_sets": []},
                                )
                                continue
                            if not scan.clip_sets:
                                self.assertEqual(
                                    case["expected_selection"][policy.value],
                                    {"clip_set_count": 0, "rendered_duration": 0.0, "clip_sets": []},
                                )
                                continue
                            first = scan.clip_sets[0].start_time
                            last = scan.clip_sets[-1].start_time + timedelta(seconds=_STUB_DURATION_SECONDS)
                            selected = select_clip_sets(
                                scan.clip_sets,
                                first,
                                last,
                                _STUB_FFPROBE,
                                media_probe=_StubMediaProbe(),
                            )
                            self.assertEqual(
                                selected_sets_manifest(selected, source),
                                case["expected_selection"][policy.value],
                            )

    def test_shared_output_fixtures_match_apply_output_conflict_policy_for_all_policies(self):
        cases = sorted(FIXTURE_DIR.glob("*.json"))
        self.assertGreaterEqual(len(cases), 4)
        for fixture_path in cases:
            with self.subTest(fixture=fixture_path.name):
                case = json.loads(fixture_path.read_text(encoding="utf-8"))
                self.assertIn(
                    "expected_output",
                    case,
                    f"{fixture_path.name} missing expected_output — run script/regen_fixtures.py",
                )
                expected = case["expected_output"]
                with TemporaryDirectory() as temp_dir:
                    source = Path(temp_dir)
                    _materialize_case(case, source)
                    try:
                        scan = scan_source(source, duplicate_policy=DuplicatePolicy.MERGE_BY_TIME)
                        clip_sets = scan.clip_sets
                    except RuntimeError:
                        clip_sets = []

                if not clip_sets:
                    self.assertTrue(
                        expected.get("empty_dataset"),
                        f"{fixture_path.name} produced no clips but expected_output is non-empty",
                    )
                    continue

                self.assertNotIn(
                    "empty_dataset",
                    expected,
                    f"{fixture_path.name} expected_output.empty_dataset must not be set when clips exist",
                )
                start, end = dataset_range(clip_sets, _STUB_FFPROBE, media_probe=_StubMediaProbe())
                actual_defaults = {
                    mode: default_output_filename(mode, start, end)
                    for mode in ("lossless", "quality")
                }
                self.assertEqual(actual_defaults, expected["default_filename_by_mode"])

                target_name = actual_defaults["lossless"]

                # `unique` cascade: three calls in a fresh tempdir.
                with TemporaryDirectory() as out_dir:
                    target = Path(out_dir) / target_name
                    actual_unique = []
                    for _ in range(3):
                        picked = apply_output_conflict_policy(target, OutputConflictPolicy.UNIQUE)
                        actual_unique.append(picked.name)
                        picked.touch()
                self.assertEqual(actual_unique, expected["unique_resolution"])

                # `overwrite` policy returns the same path even if a file exists.
                with TemporaryDirectory() as out_dir:
                    target = Path(out_dir) / target_name
                    target.touch()
                    picked = apply_output_conflict_policy(target, OutputConflictPolicy.OVERWRITE)
                self.assertEqual(picked.name, expected["overwrite_with_conflict"])

                # `error` policy raises with a stable message fragment.
                expected_error = expected["error_with_conflict"]
                with TemporaryDirectory() as out_dir:
                    target = Path(out_dir) / target_name
                    target.touch()
                    if expected_error.get("raises"):
                        with self.assertRaises(RuntimeError) as ctx:
                            apply_output_conflict_policy(target, OutputConflictPolicy.ERROR)
                        self.assertEqual(type(ctx.exception).__name__, expected_error["exception_type"])
                        self.assertIn(expected_error["message_contains"], str(ctx.exception))
                    else:
                        # Currently no fixture exercises the no-raise branch
                        # (existence + ERROR policy always raises). Keep the
                        # assertion present so future fixtures stay honest.
                        picked = apply_output_conflict_policy(target, OutputConflictPolicy.ERROR)
                        self.assertEqual(picked.name, target_name)

    def test_default_output_filename_matches_contract_format(self):
        from datetime import datetime
        start = datetime(2026, 1, 1, 0, 0, 0)
        end = datetime(2026, 1, 1, 0, 5, 30)
        self.assertEqual(
            default_output_filename("lossless", start, end),
            "tescam_lossless_2026-01-01_00-00-00_to_2026-01-01_00-05-30.mp4",
        )
        self.assertEqual(
            default_output_filename("fast", start, end),
            "tescam_fast_2026-01-01_00-00-00_to_2026-01-01_00-05-30.mp4",
        )

    def test_unique_output_path_appends_dash_counter(self):
        with TemporaryDirectory() as temp_dir:
            base = Path(temp_dir) / "tescam_lossless_a_to_b.mp4"
            base.write_bytes(b"")
            self.assertEqual(unique_output_path(base).name, "tescam_lossless_a_to_b-2.mp4")
            (base.parent / "tescam_lossless_a_to_b-2.mp4").write_bytes(b"")
            self.assertEqual(unique_output_path(base).name, "tescam_lossless_a_to_b-3.mp4")

    def test_dry_run_manifest_is_machine_readable_and_contains_export_contract(self):
        with TemporaryDirectory() as temp_dir:
            source = Path(temp_dir)
            front = source / "2026-01-01_00-00-00-front.mp4"
            back = source / "2026-01-01_00-00-00-rear.mp4"
            front.write_bytes(b"front")
            back.write_bytes(b"back")

            result = scan_source(source)
            selected = [
                SelectedSet(
                    clip_set=result.clip_sets[0],
                    duration=60.0,
                    trim_start=5.0,
                    trim_end=30.0,
                )
            ]
            dimensions = fill_missing_dimensions(
                LayoutKind.FOUR_UP,
                {
                    Camera.FRONT: Dimensions(width=1280, height=960),
                    Camera.BACK: Dimensions(width=1280, height=960),
                },
            )
            layout = build_layout(LayoutKind.FOUR_UP, dimensions)
            manifest = dry_run_manifest(
                source_dir=source,
                output_file=source / "output.mp4",
                start_time=result.clip_sets[0].start_time,
                end_time=result.clip_sets[0].start_time,
                profile="legacy4",
                mode="lossless",
                duplicate_policy=DuplicatePolicy.MERGE_BY_TIME,
                output_conflict=OutputConflictPolicy.UNIQUE,
                scan_result=result,
                selected_sets=selected,
                layout=layout,
                dimensions=dimensions,
                fps=30.0,
                encoder_label="x265 lossless HEVC",
            )

        payload = json.loads(manifest_json(manifest))
        self.assertEqual(payload["schema_version"], 1)
        self.assertEqual(payload["type"], "tescam.dry-run")
        self.assertEqual(payload["duplicate_policy"], "merge-by-time")
        self.assertEqual(payload["output_conflict"], "unique")
        self.assertEqual(payload["telemetry"]["sei_inspection"], "not_performed")
        self.assertFalse(payload["telemetry"]["cli_render_overlay"])
        self.assertTrue(payload["telemetry"]["native_export_overlay"])
        self.assertEqual(payload["telemetry"]["speed_units"], ["km/h", "mph"])
        self.assertEqual(payload["scan"]["clip_set_count"], 1)
        self.assertEqual(payload["selection"]["rendered_duration"], 25.0)
        self.assertEqual(payload["layout"]["kind"], "4up")


class _DecodeCheckProbe(_StubMediaProbe):
    """Every index says 60 s; ``decoded_ends`` says where decoding really stops."""

    def __init__(self, decoded_ends):
        self.decoded_ends = decoded_ends

    def decoded_end(self, ffprobe, media_path):
        return self.decoded_ends[media_path]

    def decoded_holes(self, ffprobe, media_path):
        return ()

    def picture_holes(self, ffprobe, media_path):
        return ()

    def has_colour_matrix(self, ffprobe, media_path):
        return True

    def lost_pictures(self, ffprobe, media_path):
        return False

    def frame_count(self, ffprobe, media_path):
        return 100 if media_path.parent.name == "parts" else 200


class _LoggingRunner:
    """Succeeds at every step and hands back the error lines scripted for it."""

    def __init__(self, logged):
        self.logged = list(logged)

    def run(self, args, cwd=None):
        command = list(args)
        if "concat" in command:
            Path(command[-1]).write_bytes(b"movie")
        return self.logged.pop(0)


class _EventCollector:
    def __init__(self):
        self.events = []

    def handle_render_event(self, event):
        self.events.append(event)


def _front_and_back_plan(root: Path, clips, seconds: float, **overrides) -> ComposePlan:
    """One part per ``(front, back)`` pair, rendered side by side."""
    selected = [
        SelectedSet(
            ClipSet(f"2026-01-01_00-0{minute}-00", datetime(2026, 1, 1, 0, minute), {Camera.FRONT: front, Camera.BACK: back}),
            seconds, 0.0, seconds,
        )
        for minute, (front, back) in enumerate(clips)
    ]
    values = dict(
        source_dir=root, output_file=root / "out.mp4", ffmpeg=Path("/fake/ffmpeg"), ffprobe=Path("/fake/ffprobe"),
        layout=LayoutSpec(
            kind=LayoutKind.FOUR_UP,
            cameras=[Camera.FRONT, Camera.BACK],
            cell_by_camera={Camera.FRONT: CellSpec(64, 48, 0, 0), Camera.BACK: CellSpec(64, 48, 64, 0)},
            canvas_width=128,
            canvas_height=48,
        ),
        fps=25.0,
        encoder=EncoderPlan(
            mode="test", args=["-c:v", "libx264", "-pix_fmt", "yuv420p"], output_extension="mp4", label="x264 test",
        ),
        selected_sets=selected,
        dimensions_by_camera={Camera.FRONT: Dimensions(64, 48), Camera.BACK: Dimensions(64, 48)},
        workdir=root / "work", keep_workdir=False, loglevel="error",
    )
    values.update(overrides)
    return ComposePlan(**values)


class DecodingStoppedEarlyTests(unittest.TestCase):
    """Camera endpoints: a clip that stops decoding is reported even when FFmpeg exits with 0."""

    PARTIAL_FILE = "[mov,mp4 @ 0x1] [error] stream 0, offset 0x30: partial file"

    def render(self, back_end, logged):
        """Two 60 s parts; ``back_end`` is where the second back clip stops decoding."""
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            clips = [(root / f"front{part}.mp4", root / f"back{part}.mp4") for part in (1, 2)]
            for pair in clips:
                for path in pair:
                    path.write_bytes(b"clip")
            collector = _EventCollector()
            stderr = StringIO()
            with redirect_stderr(stderr):
                compose(_front_and_back_plan(
                    root, clips, 60.0,
                    media_probe=_DecodeCheckProbe({clips[1][0]: 60.0, clips[1][1]: back_end}),
                    ffmpeg_runner=_LoggingRunner(logged),
                    render_reporter=collector,
                ))
        return collector.events, stderr.getvalue()

    def test_logged_errors_name_the_part_and_report_where_decoding_stopped(self):
        stamp = "2026-01-01_00-01-00"
        cases = {
            "stops after 20 s": (20.0, [CoverageGap(Camera.BACK, stamp, 80.25, 120.0, "ended")]),
            "nothing decodes": (0.0, [CoverageGap(Camera.BACK, stamp, 60.0, 120.0, "unreadable")]),
            "recovers before the end": (60.0, []),
            "check failed": (None, []),
        }
        for name, (back_end, expected) in cases.items():
            with self.subTest(name):
                events, stderr = self.render(back_end, [[], [self.PARTIAL_FILE], []])
                reported = [gap for event in events if isinstance(event, RenderCoverageGaps) for gap in event.gaps]
                self.assertEqual(reported, expected)
                self.assertIsInstance(events[-1], RenderConcatStarted)
                self.assertIn(f"part 2/2 (clip {stamp})", stderr)
                self.assertIn(self.PARTIAL_FILE, stderr)
                self.assertNotIn("part 1/2", stderr)

    def test_errors_while_joining_are_shown(self):
        line = "[concat @ 0x1] [error] Impossible to open 'part.mp4'"
        _, stderr = self.render(60.0, [[], [], [line]])
        self.assertIn("joining the parts", stderr)
        self.assertIn(line, stderr)

    def test_clean_run_reports_nothing(self):
        events, stderr = self.render(20.0, [[], [], []])
        self.assertFalse([event for event in events if isinstance(event, RenderCoverageGaps)])
        self.assertEqual(stderr, "")

    def test_successful_command_returns_only_its_error_lines(self):
        decoder_error = "[vist#0:0/h264 @ 0x2] [dec:h264 @ 0x3] [error] Error submitting packet to decoder"
        log = "\n".join([
            "[info] Input #0, mov, from '[error] name.mp4':",
            self.PARTIAL_FILE,
            "[mov,mp4 @ 0x1] [warning] corrupt input packet",
            decoder_error,
        ])
        script = "import sys; sys.stderr.write(sys.argv[1])"
        self.assertEqual(run_command([sys.executable, "-c", script, log]), [self.PARTIAL_FILE, decoder_error])
        self.assertEqual(run_command([sys.executable, "-c", script, "[info] all good"]), [])

    def test_errors_are_found_in_the_part_of_a_long_log_that_is_not_kept(self):
        script = "import sys; sys.stderr.write('[debug] x\\n' * 60000 + sys.argv[1] + '[debug] x\\n' * 60000)"
        self.assertEqual(run_command([sys.executable, "-c", script, self.PARTIAL_FILE + "\n"]), [self.PARTIAL_FILE])
        self.assertEqual(run_command([sys.executable, "-c", script, ""]), [])

    def test_gap_that_only_moves_by_rounding_is_reported_once(self):
        # The index says the clip ends at 30 s, its last picture ends at 29.96 s.
        probe = _DecodeCheckProbe({})
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            front, back = root / "front.mp4", root / "back.mp4"
            for path in (front, back):
                path.write_bytes(b"clip")
            probe.duration = lambda _ffprobe, path: 30.0 if path == back else 60.0
            probe.decoded_end = lambda _ffprobe, path: 29.96 if path == back else 60.0
            collector = _EventCollector()
            with redirect_stderr(StringIO()):
                compose(_front_and_back_plan(
                    root, [(front, back)], 60.0, media_probe=probe,
                    ffmpeg_runner=_LoggingRunner([[self.PARTIAL_FILE], []]), render_reporter=collector,
                ))
        reported = [gap for event in collector.events if isinstance(event, RenderCoverageGaps) for gap in event.gaps]
        self.assertEqual(reported, [CoverageGap(Camera.BACK, "2026-01-01_00-00-00", 30.25, 60.0, "ended")])

    def test_quiet_log_levels_still_let_errors_through(self):
        expected = {
            "quiet": "error", "repeat+fatal": "repeat+error", "8": "error",
            "error": "error", "info": "info", "repeat+info": "repeat+info", "32": "32",
        }
        for requested, used in expected.items():
            with self.subTest(requested):
                self.assertEqual(render_log_args(requested), ["-loglevel", used, "-loglevel", "+level", "-nostats"])

    @unittest.skipUnless(shutil.which("ffmpeg") and shutil.which("ffprobe"), "ffmpeg/ffprobe required")
    def test_truncated_clip_with_its_index_at_the_front_is_reported(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            front, back = root / "front.mp4", root / "back.mp4"
            subprocess.run(
                [
                    "ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                    "-i", "testsrc2=size=64x48:rate=25:duration=4",
                    "-c:v", "libx264", "-g", "25", "-pix_fmt", "yuv420p", "-movflags", "+faststart", str(front),
                ],
                check=True,
            )
            data = front.read_bytes()
            picture_data = data.index(b"mdat")
            self.assertLess(data.index(b"moov"), picture_data)
            back.write_bytes(data[: picture_data + (len(data) - picture_data) // 2])

            probe = MediaProbe()
            ffprobe = Path(shutil.which("ffprobe"))
            self.assertAlmostEqual(probe.duration(ffprobe, back), 4.0, delta=0.1)  # the index still says 4 s
            self.assertAlmostEqual(probe.decoded_end(ffprobe, front), 4.0, delta=0.05)
            stopped = probe.decoded_end(ffprobe, back)
            self.assertGreater(stopped, 0.0)
            self.assertLess(stopped, 3.5)

            collector = _EventCollector()
            stderr = StringIO()
            with redirect_stderr(stderr):
                compose(_front_and_back_plan(
                    root, [(front, back)], 4.0, ffmpeg=Path(shutil.which("ffmpeg")), ffprobe=ffprobe,
                    media_probe=probe, render_reporter=collector,
                ))
            # The movie is published at its full length and nothing is left beside it.
            self.assertAlmostEqual(MediaProbe().duration(ffprobe, root / "out.mp4"), 4.0, delta=0.05)
            self.assertEqual(MediaProbe().dimensions(ffprobe, root / "out.mp4"), Dimensions(128, 48))
            self.assertEqual([path.name for path in root.glob(".*")], [])

        reported = [gap for event in collector.events if isinstance(event, RenderCoverageGaps) for gap in event.gaps]
        self.assertEqual([(gap.camera, gap.reason) for gap in reported], [(Camera.BACK, "ended")])
        self.assertAlmostEqual(reported[0].start, stopped + NORMAL_END_GRACE_SECONDS, places=3)
        self.assertAlmostEqual(reported[0].end, 4.0, places=3)
        self.assertIn("part 1/1", stderr.getvalue())


def _materialize_case(case: dict, source: Path) -> None:
    for entry in case["files"]:
        path = source / entry["path"]
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"fixture")
        if "mtime" in entry:
            os.utime(path, (entry["mtime"], entry["mtime"]))




if __name__ == "__main__":
    unittest.main()
