"""Every picture at its own moment: clock changes, late starts, early ends and the copy that is used."""
from contextlib import contextmanager, redirect_stderr, redirect_stdout
from datetime import datetime, timedelta, timezone
from io import StringIO
import json
import os
from pathlib import Path
import shutil
import subprocess
import time
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from tests.test_cli import FakeMediaProbe
from tests.test_cli_plan_output import make_clip, run_cli
from tests.test_cli_plan_truth import write_event
from tests.test_cli_render_failures import PartRunner, TemporaryDirectory, run_main
from tests.test_domain_contract import _EventCollector, _front_and_back_plan
from tests.test_export_endpoints import tile_brightness
from tescam_cli.cli import main, probe_copy_lengths, probe_copy_losses
from tescam_cli.clip_clock import ClipClock
from tescam_cli.composer import RenderCoverageGaps, compose
from tescam_cli.ffmpeg_tools import MediaProbe
from tescam_cli.models import Camera, CellSpec, DuplicatePolicy
from tescam_cli.scanner import scan_source

FFMPEG = shutil.which("ffmpeg")
FFPROBE = shutil.which("ffprobe")


class PlanningProbe(MediaProbe):
    """Reads the clips, but asks for no encoder."""

    def choose_encoder(self, *args):
        return FakeMediaProbe().choose_encoder(*args)


def zone(name: str) -> ZoneInfo:
    try:
        return ZoneInfo(name)
    except ZoneInfoNotFoundError:
        raise unittest.SkipTest("no time zone data")


@contextmanager
def process_time_zone(name: str):
    """The process tells the time in ``name``. Afterwards it follows its own rules again."""
    if not hasattr(time, "tzset"):
        raise unittest.SkipTest("the time zone of the process cannot be set")
    try:
        with patch.dict(os.environ, {"TZ": name}):
            time.tzset()
            yield
    finally:
        # Only now is the environment as it was, and tzset reads the zone from it.
        time.tzset()


class ClockChangeRangeTests(unittest.TestCase):
    def test_a_range_covers_exactly_what_the_clock_showed(self):
        for name, days in {
            "Europe/London": ((3, 29), (10, 25)),
            "America/New_York": ((3, 8), (11, 1)),
            "Australia/Lord_Howe": ((4, 5), (10, 4)),
        }.items():
            clock = ClipClock(zone=zone(name))
            for month, day in days:
                midnight = datetime(2026, month, day)
                times = [midnight + timedelta(minutes=minutes) for minutes in range(0, 240, 20)]
                moments = [clock.instant(midnight) + timedelta(minutes=5 * step, seconds=1) for step in range(72)]
                for start in times:
                    for end in times:
                        windows = clock.windows(start, end)
                        wrong = [
                            moment for moment in moments
                            if (start <= clock.wall(moment).replace(fold=0) < end)
                            != any(first <= moment < last for first, last in windows)
                        ]
                        self.assertEqual(wrong, [], (name, start, end, windows))

    def test_the_zone_of_the_computer_reads_like_a_named_one(self):
        london = ClipClock(zone=zone("Europe/London"))
        times = [datetime(2026, month, day, hour, 30) for month, day in ((3, 29), (10, 25)) for hour in range(4)]
        with process_time_zone("Europe/London"):
            local = [ClipClock().readings(wall) for wall in times]
        self.assertEqual(local, [london.readings(wall) for wall in times])

    def plan(self, first, minutes, *options, trigger=None):
        """The plan for a clip per minute from the instant ``first``, recorded in London."""
        london = zone("Europe/London")
        with process_time_zone("Europe/London"), TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for minute in range(minutes):
                start = first.replace(tzinfo=timezone.utc) + timedelta(minutes=minute)
                folder = root / f"{start:%H}"
                folder.mkdir(exist_ok=True)
                stamp = f"{start.astimezone(london):%Y-%m-%d_%H-%M-%S}"
                make_clip(folder, stamp, "front")
                written = start.timestamp() + 60
                os.utime(folder / f"{stamp}-front.mp4", (written, written))
            if trigger is not None:
                write_event(root / "SentryClips" / "e", timestamp=trigger)
                options = ("--event", "1", *options)
            code, out, err = run_cli([temp_dir, "--dry-run", *options])
        return code, out, err

    def selection_of_shared_case(self, name, event):
        """What --event takes from a shared case on a computer in London."""
        zone("Europe/London")
        path = Path(__file__).resolve().parent.parent / "fixtures" / "domain" / "cases" / f"{name}.json"
        case = json.loads(path.read_text(encoding="utf-8"))
        with process_time_zone("Europe/London"), TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for entry in case["files"]:
                clip = root / entry["path"]
                clip.parent.mkdir(parents=True, exist_ok=True)
                clip.write_bytes(b"x" * entry.get("size", 1))
                os.utime(clip, (entry["mtime"], entry["mtime"]))
            for entry in case["event_files"]:
                target = root / entry["path"]
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(json.dumps(entry["content"]), encoding="utf-8")
            code, out, err = run_cli([temp_dir, "--event", str(event), "--dry-run-json"])
        self.assertEqual(code, 0, err)
        return json.loads(out)["selection"]["clip_sets"]

    def test_an_event_in_a_repeated_hour_opens_the_footage_that_was_recorded(self):
        """The shared case on which the app chooses the first of the two instants."""
        selected = self.selection_of_shared_case("event_repeated_hour", 1)
        self.assertEqual([item["files"]["front"] for item in selected], ["SentryClips/a/2026-10-25_01-30-00-front.mp4"])

        # With footage in both passes the event window covers both, whichever copy wins.
        for name, used in (("smaller", "RecentClips"), ("larger", "SentryClips/b")):
            for event in (1, 2):
                with self.subTest(name, event=event):
                    selected = self.selection_of_shared_case(f"event_both_passes_{name}_copy", event)
                    self.assertEqual(
                        [(item["files"]["front"], item["trim_start"], item["trim_end"]) for item in selected],
                        [(f"{folder}/2026-10-25_01-30-00-front.mp4", 0.0, 40.0) for folder in ("SavedClips/a", used)],
                    )

    def test_an_event_beside_a_clock_change_keeps_its_window(self):
        cases = {
            # Trigger: (first recorded instant, range shown, footage, clip sets)
            "2026-03-29T02:00:10": (
                datetime(2026, 3, 29, 0, 50), "2026-03-29 00:59:40 -> 2026-03-29 02:00:40", "1:00.0", 2),
            "2026-10-25T01:00:10": (
                datetime(2026, 10, 24, 23, 50), "2026-10-25 00:59:40 -> 2026-10-25 01:00:40", "2:00.0", 4),
            "2026-10-25T01:59:50": (
                datetime(2026, 10, 24, 23, 50), "2026-10-25 01:59:20 -> 2026-10-25 02:00:20", "2:00.0", 4),
        }
        for trigger, (first, shown, length, sets) in cases.items():
            with self.subTest(trigger):
                code, out, err = self.plan(first, 140, trigger=trigger)
                self.assertEqual(code, 0, err)
                self.assertIn(f"Range:  {shown}", out)
                self.assertIn(f"Sets: {sets}\n", out)
                self.assertIn(f"Length: {length} of footage will play (clock range {length})", out)
                self.assertNotIn("Gaps:", out)

    def test_an_event_window_that_is_too_short_is_refused(self):
        with TemporaryDirectory() as root:
            make_clip(Path(root), "2026-01-01_12-00-00", "front")
            write_event(Path(root) / "SavedClips" / "e", timestamp="2026-01-01T12:00:30")
            before = sorted(Path(root).rglob("*"))
            for pre, post in (
                ("0", "0"),
                ("0.0000001", "0"),  # rounds to no time at all
                ("0.0000004", "0.0000004"),
                ("0.0005", "0.0005"),  # the selection leaves out a passage of 0.001 s
            ):
                with self.subTest(pre=pre, post=post):
                    code, out, err = run_cli([root, "--event", "1", "--pre", pre, "--post", post])
                    self.assertEqual((code, out), (1, ""))
                    for constraint in ("--pre", "--post", "0.001"):
                        self.assertIn(constraint, err)
            self.assertEqual(sorted(Path(root).rglob("*")), before)
            for pre, post, length in (("0.0011", "0", 0.0011), ("0.25", "0.5", 0.75)):
                with self.subTest(pre=pre, post=post):
                    code, out, err = run_cli([root, "--event", "1", "--pre", pre, "--post", post, "--dry-run-json"])
                    self.assertEqual(code, 0, err)
                    self.assertAlmostEqual(json.loads(out)["selection"]["rendered_duration"], length, places=6)

    def test_a_short_event_window_in_a_repeated_hour(self):
        first = datetime(2026, 10, 24, 23, 50)
        for pre, code in (("0.0000001", 1), ("0.5", 0)):
            with self.subTest(pre):
                result, out, err = self.plan(
                    first, 140, "--pre", pre, "--post", "0", "--dry-run-json", trigger="2026-10-25T01:30:30"
                )
                self.assertEqual(result, code, err)
                if not code:
                    selection = json.loads(out)["selection"]
                    self.assertEqual(len(selection["clip_sets"]), 2)
                    self.assertEqual(selection["rendered_duration"], 1.0)

    def test_a_range_without_limits_ends_with_the_recordings(self):
        _, out, _ = self.plan(datetime(2026, 10, 24, 23, 50), 20)
        self.assertIn("Range:  2026-10-25 00:50:00 -> 2026-10-25 01:10:00", out)
        self.assertIn("Length: 20:00.0 of footage will play (clock range 20:00.0)", out)
        self.assertNotIn("Outside:", out)

    def test_missing_time_of_both_passes_is_named(self):
        # The first pass has 01:05 to 01:10 of the range, the second nothing.
        _, out, _ = self.plan(
            datetime(2026, 10, 25, 0, 5), 5, "--start", "2026-10-25 01:00:00", "--end", "2026-10-25 01:20:00"
        )
        self.assertIn("Length: 5:00.0 of footage will play (clock range 40:00.0)", out)
        self.assertIn("5:00.0 before the first footage and 30:00.0 after the last", out)
        self.assertNotIn("Gaps:", out)

    def test_a_range_that_the_clock_skipped_is_explained(self):
        code, _, err = self.plan(
            datetime(2026, 3, 29, 0, 50), 20, "--start", "2026-03-29 01:10:00", "--end", "2026-03-29 01:20:00"
        )
        self.assertEqual(code, 1)
        self.assertIn("The clocks were put forward over this whole range", err)


@unittest.skipUnless(FFMPEG and FFPROBE, "ffmpeg/ffprobe required")
class PictureMomentTests(unittest.TestCase):
    CELLS = {Camera.FRONT: CellSpec(64, 48, 0, 0), Camera.BACK: CellSpec(64, 48, 64, 0)}
    NAME = "2026-01-01_12-00-00-{}.mp4"

    def setUp(self):
        temp = TemporaryDirectory()
        self.root = Path(temp.__enter__())
        self.addCleanup(temp.cleanup)
        self.source = self.root / "clips"
        self.source.mkdir()
        self.front = self.source / self.NAME.format("front")
        self.back = self.source / self.NAME.format("back")
        # Grey for three seconds, then white.
        self.ffmpeg(
            "-f", "lavfi", "-i", "color=gray:size=64x48:rate=25:duration=4", "-vf",
            "drawbox=color=white:t=fill:enable='gte(t,3)'", *self.H264, "-movflags", "+faststart", self.front,
        )

    H264 = ("-c:v", "libx264", "-g", "25", "-bf", "0", "-pix_fmt", "yuv420p")

    def ffmpeg(self, *args):
        subprocess.run([FFMPEG, "-loglevel", "error", "-y", *map(str, args)], check=True)

    def late_back(self, start: float):
        """The back clip has the pictures from ``start`` on, and its file begins there."""
        cut = self.root / "cut.mp4"
        self.ffmpeg("-ss", start, "-i", self.front, *self.H264, cut)
        self.ffmpeg("-itsoffset", start, "-i", cut, "-c", "copy", self.back)

    def render(self, seconds: float = 4.0, clips=None):
        """Renders both clips, or a part for each pair; returns the intervals reported for the back camera."""
        collector = _EventCollector()
        plan = _front_and_back_plan(
            self.root, clips or [(self.front, self.back)], seconds, ffmpeg=Path(FFMPEG), ffprobe=Path(FFPROBE),
            media_probe=MediaProbe(), render_reporter=collector,
        )
        with redirect_stderr(StringIO()):
            compose(plan)
        return [
            (gap.camera, gap.reason, round(gap.start, 1), round(gap.end, 1))
            for event in collector.events if isinstance(event, RenderCoverageGaps) for gap in event.gaps
        ]

    def planned(self):
        """Seconds of the movie and the intervals that the plan announces."""
        out = StringIO()
        with patch("tescam_cli.cli.MediaProbe", return_value=PlanningProbe()), redirect_stdout(out):
            self.assertEqual(main([str(self.source), "--dry-run-json"]), 0)
        manifest = json.loads(out.getvalue())
        return manifest["selection"]["rendered_duration"], [
            (item["camera"], item["reason"], round(item["start"], 1), round(item["end"], 1))
            for item in manifest["coverage"]["black_intervals"] if item["reason"] != "absent"
        ]

    def back_at(self, second: float) -> float:
        return tile_brightness(self.root / "out.mp4", second, self.CELLS[Camera.BACK])

    def test_a_late_start_is_black_and_the_pictures_keep_their_time(self):
        self.late_back(2.0)
        self.assertEqual(self.render(), [(Camera.BACK, "late", 0.0, 2.0)])
        for second, low, high in ((0.1, 0, 40), (1.8, 0, 40), (2.2, 90, 160), (2.8, 90, 160), (3.2, 200, 256)):
            self.assertTrue(low <= self.back_at(second) < high, second)
        self.assertEqual(self.planned(), (4.0, [("back", "late", 0.0, 2.0)]))

    def test_a_hole_just_before_a_late_start_is_reported_as_well(self):
        self.late_back(2.0)
        holed = self.root / "holed.mp4"
        self.ffmpeg("-i", self.front, "-vf", "select='lt(t,3.5)+gte(t,3.9)'", "-fps_mode", "vfr", *self.H264, holed)
        self.assertEqual(
            self.render(clips=[(self.front, holed), (self.front, self.back)]),
            [(Camera.BACK, "late", 4.0, 6.0), (Camera.BACK, "hole", 3.8, 3.9)],
        )

    def test_a_slightly_late_start_is_no_black_flash(self):
        self.late_back(0.2)
        self.assertEqual(self.render(), [])
        self.assertGreater(self.back_at(0.02), 90)
        self.assertLess(self.back_at(2.9), 160)
        self.assertGreater(self.back_at(3.1), 200)
        self.assertEqual(self.planned(), (4.0, []))

    def test_a_long_last_picture_is_not_held_beyond_the_grace(self):
        self.ffmpeg(
            "-t", 1, "-i", self.front, *self.H264, "-bsf:v", "setts=duration='if(eq(N,24),3/TB,DURATION)'", self.back
        )
        self.assertEqual(self.render(), [(Camera.BACK, "ended", 1.2, 4.0)])
        for second, shown in ((1.1, True), (1.4, False), (3.95, False)):
            self.assertEqual(self.back_at(second) > 40, shown, second)
        # Also in the last frame of a part that ends between two frames.
        (self.root / "out.mp4").unlink()
        self.render(3.98)
        self.assertLess(self.back_at(3.95), 40)

    def test_sound_does_not_lengthen_a_camera(self):
        self.ffmpeg(
            "-t", 1, "-i", self.front, "-f", "lavfi", "-t", 4, "-i", "anullsrc=r=8000:cl=mono",
            *self.H264, "-c:a", "aac", self.back,
        )
        self.assertEqual(self.render(), [(Camera.BACK, "ended", 1.2, 4.0)])
        self.assertEqual(self.planned(), (4.0, [("back", "ended", 1.2, 4.0)]))
        self.front.unlink()
        self.assertEqual(self.planned(), (1.0, []))

    def test_a_copy_that_was_cut_off_gives_way_to_a_complete_one(self):
        (self.source / "b").mkdir()
        complete = self.source / "b" / self.front.name
        shutil.copy2(self.front, complete)
        data = self.front.read_bytes()
        self.front.write_bytes(data[: data.index(b"mdat") + 200])
        os.utime(self.front, (complete.stat().st_mtime + 60,) * 2)
        probe, ffprobe = MediaProbe(), Path(FFPROBE)
        self.assertAlmostEqual(probe.duration(ffprobe, self.front), 4.0, delta=0.1)  # as its index says

        def used(policy):
            result = scan_source(
                self.source, policy, copy_lengths=probe_copy_lengths(ffprobe, probe),
                copy_losses=probe_copy_losses(ffprobe, probe),
            )
            return result.clip_sets[0].files[Camera.FRONT], result.damaged_copy_count

        for policy in (DuplicatePolicy.MERGE_BY_TIME, DuplicatePolicy.PREFER_NEWEST):
            self.assertEqual(used(policy), (complete, 1))
        # Without a complete copy the choice stays with length and path.
        complete.write_bytes(data[: data.index(b"mdat") + 100])
        self.assertEqual(used(DuplicatePolicy.MERGE_BY_TIME), (self.front, 0))


class CopyReadingTests(unittest.TestCase):
    def test_only_copies_that_differ_in_size_are_read(self):
        with TemporaryDirectory() as temp_dir:
            root, asked = Path(temp_dir), []
            for folder, minute, size in (("a", 0, 1), ("b", 0, 1), ("a", 1, 1), ("b", 1, 2), ("a", 2, 1)):
                (root / folder).mkdir(exist_ok=True)
                (root / folder / f"2026-01-01_00-0{minute}-00-front.mp4").write_bytes(b"x" * size)

            def losses(paths):
                asked.extend(path.relative_to(root).as_posix() for path in paths)
                return paths[:1]

            result = scan_source(root, copy_lengths=lambda paths: {path: 60.0 for path in paths}, copy_losses=losses)
        name = "2026-01-01_00-01-00-front.mp4"
        self.assertEqual(asked, [f"a/{name}", f"b/{name}"])
        self.assertEqual([item.files[Camera.FRONT].parent.name for item in result.clip_sets], ["a", "b", "a"])


class SafeDestinationTests(unittest.TestCase):
    def test_overwrite_never_replaces_a_file_named_like_a_recording(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            make_clip(root, "2026-01-01_00-00-00", "front")
            other = root / "other.mp4"
            other.write_bytes(b"unrelated")
            names = ["2026-01-01_00-00-00-cabin.mp4", "2026-02-30_00-00-00-front.mp4", ".2026-01-01_00-00-00-back.mp4"]
            for name in names:
                (root / name).write_bytes(b"recording")
            linked = root / "2026-01-01_00-00-00-left_pillar.mp4"
            linked.symlink_to(other)
            alias = root / "movie.mp4"
            alias.symlink_to(root / names[0])
            for target in [*(root / name for name in names), linked, linked.with_suffix(""), alias]:
                with self.subTest(target.name):
                    code, _, err = run_cli([temp_dir, "--dry-run", "-o", str(target), "--output-conflict", "overwrite"])
                    self.assertEqual(code, 1)
                    self.assertIn("has the name of a recording", err)
            # Made while the lengths are read, so the scan has not seen it. Its place says what it is.
            locked = root / "EncryptedClips" / "odd name.mp4"

            class SlowProbe(FakeMediaProbe):
                def duration(self, *args):
                    locked.parent.mkdir(exist_ok=True)
                    locked.write_bytes(b"encrypted")
                    return super().duration(*args)

            code, _, err = run_cli(
                [temp_dir, "-o", str(locked), "--output-conflict", "overwrite"], probe=SlowProbe(),
                runner_factory=lambda on_frame: PartRunner(),
            )
            self.assertEqual((code, locked.read_bytes()), (1, b"encrypted"), err)
            # A free name of that form and an unrelated file stay possible.
            for target in (root / "2026-01-01_00-00-00-new.mp4", other):
                self.assertEqual(
                    run_cli([temp_dir, "--dry-run", "-o", str(target), "--output-conflict", "overwrite"])[0], 0
                )

    @unittest.skipIf(os.name == "nt", "Windows file names cannot hold line breaks")
    def test_a_work_directory_that_cannot_be_joined_stops_the_run_before_the_first_part(self):
        with TemporaryDirectory() as temp_dir:
            root, runner = Path(temp_dir), PartRunner()
            make_clip(root, "2026-01-01_00-00-00", "front")
            code, _, err = run_main([temp_dir, "-o", str(root / "out.mp4"), "--workdir", str(root / "a\nb")], runner)
            self.assertEqual((code, runner.parts, (root / "a\nb").exists()), (1, 0, False))
        self.assertIn("newlines are not supported", err)


class HiddenCameraTests(unittest.TestCase):
    def test_an_unreadable_clip_of_a_hidden_camera_is_not_announced_as_black(self):
        class Probe(FakeMediaProbe):
            def has_video_stream(self, _ffprobe, media_path):
                return "pillar" not in media_path.name

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for camera in ("front", "left_pillar"):
                make_clip(root, "2026-01-01_00-00-00", camera)
            for profile, expected in (("legacy4", []), ("sixcam", ["2026-01-01_00-00-00-left_pillar.mp4"])):
                argv = [temp_dir, "--profile", profile]
                _, out, _ = run_cli([*argv, "--dry-run-json"], probe=Probe())
                self.assertEqual(json.loads(out)["coverage"]["unreadable_clips"], expected)
                _, out, _ = run_main([*argv, "-o", str(root / f"{profile}.mp4")], PartRunner(), Probe())
                self.assertEqual("will render as black placeholders" in out, bool(expected))


if __name__ == "__main__":
    unittest.main()
