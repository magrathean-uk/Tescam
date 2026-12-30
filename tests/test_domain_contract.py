from contextlib import redirect_stderr
import importlib.util
from io import StringIO
import json
import shutil
import subprocess
import sys
from datetime import datetime
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from tescam_cli.composer import (
    NORMAL_END_GRACE_SECONDS,
    CoverageGap,
    RenderConcatStarted,
    RenderCoverageGaps,
    compose,
    part_frame_counts,
    select_clip_sets,
)
from tescam_cli.domain_contract import (
    dry_run_manifest,
    manifest_json,
)
from tescam_cli.ffmpeg_tools import MediaProbe, render_log_args, run_command
from tescam_cli.layouts import build_camera_layout_plan, fill_missing_dimensions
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
from tescam_cli.scanner import parse_clip_timestamp, scan_source
from tests.test_cli import FakeMediaProbe
from tests.test_cli_plan_output import run_cli

REPO_ROOT = Path(__file__).resolve().parent.parent
FIXTURE_DIR = REPO_ROOT / "fixtures" / "domain" / "cases"


def _load_regen_module():
    """``script/`` is not a package, so the generator is loaded by path."""
    spec = importlib.util.spec_from_file_location("tescam_regen_fixtures", REPO_ROOT / "script" / "regen_fixtures.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class _StubMediaProbe:
    """Every clip lasts 60 s and has pictures."""

    def duration(self, ffprobe, media_path):
        return 60.0

    def has_video_stream(self, ffprobe, media_path):
        return True

    def oblique_rotation(self, ffprobe, media_path):
        return None

    def file_start(self, ffprobe, media_path):
        return 0.0

    def first_picture(self, ffprobe, media_path):
        return 0.0

    def dimensions(self, ffprobe, media_path):
        return None

    def fps_metadata(self, ffprobe, media_path):
        return 36.027


class DomainFixtureParityTests(unittest.TestCase):
    def test_shared_cases_hold_for_the_command_line(self):
        regen = _load_regen_module()
        cases = sorted(FIXTURE_DIR.glob("*.json"))
        self.assertGreaterEqual(len(cases), 23)
        for fixture_path in cases:
            committed = json.loads(fixture_path.read_text(encoding="utf-8"))
            actual = regen.regenerate({key: value for key, value in committed.items() if not key.startswith("expected_")})
            # Removing both optional blocks once must give the same result as a clean regeneration.
            if fixture_path.stem == "sound_without_video":
                edited = {**committed, "expected_events": [], "expected_time": {}}
                self.assertEqual(regen.regenerate(edited), actual)
                self.assertEqual(regen.regenerate({**edited, "event_files": []}), {**actual, "event_files": [], "expected_events": []})
            self.assertEqual(set(actual), set(committed), fixture_path.name)
            for block in (key for key in committed if key.startswith("expected_")):
                with self.subTest(fixture=fixture_path.name, block=block):
                    self.assertEqual(
                        actual[block],
                        committed[block],
                        "The command line no longer does what this case says. Check the rule in "
                        "docs/architecture/domain-contract.md first; script/regen_fixtures.py shows the difference.",
                    )

    def test_shared_ranges_select_the_same_stretches(self):
        fixture = json.loads((FIXTURE_DIR.parent / "selection.json").read_text(encoding="utf-8"))
        for case in fixture["cases"]:
            with self.subTest(case["name"]), TemporaryDirectory() as temp_dir:
                root = Path(temp_dir)
                lengths = {root / f"{item['timestamp']}-front.mp4": item["duration"] for item in case["sets"]}
                for path in lengths:
                    path.write_bytes(b"x")
                probe = _StubMediaProbe()
                probe.duration = lambda _ffprobe, path: lengths[path]
                scan = scan_source(root.resolve())
                lengths.update({path.resolve(): length for path, length in list(lengths.items())})
                start, end = (parse_clip_timestamp(value) for value in case["clock_range"])
                selected = select_clip_sets(scan.clip_sets, start, end, Path("ffprobe"), media_probe=probe)
                self.assertEqual(
                    [[item.clip_set.timestamp, item.trim_start, item.trim_end] for item in selected],
                    case["cli_selected"],
                )
                frames = part_frame_counts([item.rendered_duration for item in selected], fixture["fps"])
                self.assertEqual(sum(frames), case["cli_frames"])

    def test_the_grid_follows_the_selected_clip_sets(self):
        fixture = json.loads((FIXTURE_DIR.parent / "selected_grid.json").read_text(encoding="utf-8"))
        for case in fixture["cases"]:
            with self.subTest(case["name"]), TemporaryDirectory() as temp_dir:
                sizes = {
                    f"{item['timestamp']}-{camera}.mp4": Dimensions(*size)
                    for item in case["sets"] for camera, size in item["sizes"].items()
                }
                for name in sizes:
                    (Path(temp_dir) / name).write_bytes(b"x")
                probe = FakeMediaProbe()
                probe.dimensions = lambda _ffprobe, path: sizes[path.name]
                start, end = case["clock_range"]
                code, out, err = run_cli([temp_dir, "--dry-run-json", "--start", start, "--end", end], probe=probe)
                self.assertEqual(code, 0, err)
                layout = json.loads(out)["layout"]
                self.assertEqual(layout["kind"], case["kind"])
                self.assertEqual([layout["canvas"]["width"], layout["canvas"]["height"]], case["canvas"])
                cells = {
                    camera: [cell["x"], cell["y"], cell["width"], cell["height"]]
                    for camera, cell in layout["cells"].items()
                }
                self.assertEqual(cells, case["cells"])
                self.assertEqual(layout["hidden_cameras"], [])

    def test_auto_profile_chooses_the_layout_by_the_cameras(self):
        classic = {Camera.FRONT, Camera.BACK, Camera.LEFT_REPEATER, Camera.RIGHT_REPEATER}
        pillars = {Camera.LEFT_PILLAR, Camera.RIGHT_PILLAR}
        for cameras, expected in (
            (classic, LayoutKind.FOUR_UP),
            ({Camera.FRONT}, LayoutKind.FOUR_UP),
            (classic | pillars, LayoutKind.SIX_UP),
            (classic | {Camera.RIGHT_PILLAR}, LayoutKind.SIX_UP),
        ):
            with self.subTest(cameras=sorted(camera.value for camera in cameras)):
                self.assertEqual(build_camera_layout_plan("auto", cameras, {}).kind, expected)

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
            probed = {
                Camera.FRONT: Dimensions(width=1280, height=960),
                Camera.BACK: Dimensions(width=1280, height=960),
            }
            dimensions = fill_missing_dimensions(LayoutKind.FOUR_UP, probed)
            layout = build_camera_layout_plan("legacy4", result.cameras, probed)
            manifest = dry_run_manifest(
                source_dir=source,
                output_file=source / "output.mp4",
                start_time=datetime(2026, 1, 1, 0, 0, 5),
                end_time=datetime(2026, 1, 1, 0, 0, 30),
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
        self.assertEqual(payload["range"], {"start": "2026-01-01T00:00:05", "end": "2026-01-01T00:00:30"})
        self.assertEqual(payload["profile"], "legacy4")
        self.assertEqual(payload["mode"], "lossless")
        self.assertEqual(payload["duplicate_policy"], "merge-by-time")
        self.assertEqual(payload["output_conflict"], "unique")
        self.assertEqual(payload["telemetry"]["sei_inspection"], "not_performed")
        self.assertFalse(payload["telemetry"]["cli_render_overlay"])
        self.assertTrue(payload["telemetry"]["native_export_overlay"])
        self.assertEqual(payload["telemetry"]["speed_units"], ["km/h", "mph"])
        self.assertEqual(payload["scan"]["clip_set_count"], 1)
        self.assertEqual(payload["selection"]["rendered_duration"], 25.0)
        [clip_set] = payload["selection"]["clip_sets"]
        self.assertEqual(
            {key: clip_set[key] for key in ("start_time", "duration", "trim_start", "trim_end", "rendered_duration")},
            {
                "start_time": "2026-01-01T00:00:00", "duration": 60.0,
                "trim_start": 5.0, "trim_end": 30.0, "rendered_duration": 25.0,
            },
        )
        self.assertEqual(payload["layout"]["profile"], "legacy4")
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
        return 1500 if media_path.parent.name == "parts" else 3000  # 60 s and twice 60 s at 25 fps


class _LoggingRunner:
    """Succeeds at every step and hands back the error lines scripted for it."""

    def __init__(self, logged):
        self.logged = list(logged)

    def run(self, args, cwd=None):
        command = list(args)
        Path(command[-1]).write_bytes(b"movie" if "concat" in command else b"part")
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
            runner = _LoggingRunner(logged)
            with redirect_stderr(stderr):
                compose(_front_and_back_plan(
                    root, clips, 60.0,
                    media_probe=_DecodeCheckProbe({clips[1][0]: 60.0, clips[1][1]: back_end}),
                    ffmpeg_runner=runner,
                    render_reporter=collector,
                ))
        self.assertFalse(runner.logged)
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
                # Only a newly discovered loss calls for a second render.
                retry = [[]] if expected else []
                events, stderr = self.render(back_end, [[], [self.PARTIAL_FILE], *retry, []])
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
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            front, back = root / "front.mp4", root / "back.mp4"
            for path in (front, back):
                path.write_bytes(b"clip")
            # A whole missing picture moves the warning. Rounding to a millisecond does not.
            for end, starts in ((29.9996, [30.25]), (29.96, [30.25, 30.21])):
                probe = _DecodeCheckProbe({back: end, front: 60.0})
                probe.duration = lambda _ffprobe, path: 30.0 if path == back else 60.0
                collector = _EventCollector()
                runner = _LoggingRunner([[self.PARTIAL_FILE]] + [[] for _ in starts])
                with redirect_stderr(StringIO()):
                    compose(_front_and_back_plan(
                        root, [(front, back)], 60.0, media_probe=probe,
                        ffmpeg_runner=runner, render_reporter=collector,
                    ))
                self.assertFalse(runner.logged)
                reported = [gap for event in collector.events if isinstance(event, RenderCoverageGaps) for gap in event.gaps]
                self.assertEqual(reported, [
                    CoverageGap(Camera.BACK, "2026-01-01_00-00-00", start, 60.0, "ended") for start in starts
                ])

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
            from tests.test_export_endpoints import frame_brightness
            values = frame_brightness(root / "out.mp4", CellSpec(64, 48, 64, 0))
            self.assertEqual([v > 25 for v in values], [n / 25 < stopped + 0.25 - 1e-6 for n in range(100)])
            # The movie is published at its full length and nothing is left beside it.
            self.assertAlmostEqual(MediaProbe().duration(ffprobe, root / "out.mp4"), 4.0, delta=0.05)
            self.assertEqual(MediaProbe().dimensions(ffprobe, root / "out.mp4"), Dimensions(128, 48))
            self.assertEqual([path.name for path in root.glob(".*")], [])

        reported = [gap for event in collector.events if isinstance(event, RenderCoverageGaps) for gap in event.gaps]
        self.assertEqual([(gap.camera, gap.reason) for gap in reported], [(Camera.BACK, "ended")])
        self.assertAlmostEqual(reported[0].start, stopped + NORMAL_END_GRACE_SECONDS, places=3)
        self.assertAlmostEqual(reported[0].end, 4.0, places=3)
        self.assertIn("part 1/1", stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
