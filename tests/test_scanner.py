from datetime import datetime, timedelta, timezone
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from zoneinfo import ZoneInfo, ZoneInfoNotFoundError

from tescam_cli.clip_clock import ClipClock
from tescam_cli.models import Camera, DuplicatePolicy, SelectedSet
from tescam_cli.plan_report import clock_gaps
from tescam_cli.scanner import normalize_camera, scan_source


class ScannerTests(unittest.TestCase):
    def test_normalize_camera_variants(self):
        self.assertEqual(normalize_camera("front"), Camera.FRONT)
        self.assertEqual(normalize_camera("rear"), Camera.BACK)
        self.assertEqual(normalize_camera("left-repeater"), Camera.LEFT_REPEATER)
        self.assertEqual(normalize_camera("left_rear"), Camera.LEFT_REPEATER)
        self.assertEqual(normalize_camera("left"), Camera.LEFT)
        self.assertEqual(normalize_camera("right_repeater"), Camera.RIGHT_REPEATER)
        self.assertEqual(normalize_camera("right_rear"), Camera.RIGHT_REPEATER)
        self.assertEqual(normalize_camera("right"), Camera.RIGHT)
        self.assertEqual(normalize_camera("left-pillar"), Camera.LEFT_PILLAR)
        self.assertEqual(normalize_camera("right_pillar"), Camera.RIGHT_PILLAR)
        self.assertIsNone(normalize_camera("unknown_camera"))

    def test_scan_groups_by_timestamp(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for name in [
                "2026-01-01_00-00-00-front.mp4",
                "2026-01-01_00-00-00-rear.mp4",
                "2026-01-01_00-00-00-left_repeater.mov",
                "2026-01-01_00-00-00-right_repeater.mp4",
                "2026-01-01_00-01-00-front.mp4",
            ]:
                (root / name).write_bytes(b"x")
            sets = scan_source(root).clip_sets
            self.assertEqual(len(sets), 2)
            self.assertIn(Camera.FRONT, sets[0].files)
            self.assertIn(Camera.BACK, sets[0].files)
            self.assertIn(Camera.LEFT_REPEATER, sets[0].files)
            self.assertIn(Camera.RIGHT_REPEATER, sets[0].files)

    def test_scan_groups_hw4_names(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for name in [
                "2026-01-01_00-00-00-front.mp4",
                "2026-01-01_00-00-00-rear.mp4",
                "2026-01-01_00-00-00-left.mp4",
                "2026-01-01_00-00-00-right.mp4",
                "2026-01-01_00-00-00-left_pillar.mp4",
                "2026-01-01_00-00-00-right_pillar.mp4",
            ]:
                (root / name).write_bytes(b"x")
            sets = scan_source(root).clip_sets
            self.assertEqual(len(sets), 1)
            self.assertIn(Camera.LEFT, sets[0].files)
            self.assertIn(Camera.RIGHT, sets[0].files)
            self.assertIn(Camera.LEFT_PILLAR, sets[0].files)
            self.assertIn(Camera.RIGHT_PILLAR, sets[0].files)

    def test_duplicate_policy_prefer_newest_uses_latest_file(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            older_dir = root / "older"
            newer_dir = root / "newer"
            older_dir.mkdir()
            newer_dir.mkdir()
            older = older_dir / "2026-01-01_00-00-00-front.mp4"
            newer = newer_dir / "2026-01-01_00-00-00-front.mp4"
            (root / "2026-01-01_00-00-00-rear.mp4").write_bytes(b"rear")
            older.write_bytes(b"older")
            newer.write_bytes(b"newer")
            older_mtime = 1_700_000_000
            newer_mtime = 1_700_000_100
            os.utime(older, (older_mtime, older_mtime))
            os.utime(newer, (newer_mtime, newer_mtime))

            result = scan_source(root, duplicate_policy=DuplicatePolicy.PREFER_NEWEST)

        self.assertEqual(result.duplicate_file_count, 1)
        self.assertEqual(result.duplicate_timestamp_count, 1)
        self.assertEqual(len(result.clip_sets), 1)
        self.assertEqual(result.clip_sets[0].files[Camera.FRONT].resolve(), newer.resolve())

    def test_duplicate_policy_keep_all_preserves_duplicate_entries(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            folder_a = root / "folder_a"
            folder_b = root / "folder_b"
            folder_a.mkdir()
            folder_b.mkdir()
            front_a = folder_a / "2026-01-01_00-00-00-front.mp4"
            front_b = folder_b / "2026-01-01_00-00-00-front.mp4"
            rear = root / "2026-01-01_00-00-00-rear.mp4"
            front_a.write_bytes(b"a")
            front_b.write_bytes(b"b")
            rear.write_bytes(b"rear")

            result = scan_source(root, duplicate_policy=DuplicatePolicy.KEEP_ALL)

        self.assertEqual(result.duplicate_file_count, 1)
        self.assertEqual(result.duplicate_timestamp_count, 1)
        self.assertEqual(len(result.clip_sets), 2)
        self.assertEqual(result.clip_sets[0].files[Camera.BACK].resolve(), rear.resolve())
        self.assertTrue(
            any(
                clip_set.files.get(Camera.FRONT) is not None
                and clip_set.files[Camera.FRONT].resolve() == front_a.resolve()
                for clip_set in result.clip_sets
            )
        )
        self.assertTrue(
            any(
                clip_set.files.get(Camera.FRONT) is not None
                and clip_set.files[Camera.FRONT].resolve() == front_b.resolve()
                for clip_set in result.clip_sets
            )
        )

    def test_impossible_calendar_date_does_not_hide_valid_clips(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for name in (
                "2026-01-01_00-00-00-front.mp4",
                "2026-01-01_00-00-00-rear.mp4",
                "2026-02-30_00-00-00-left.mp4",
            ):
                (root / name).write_bytes(b"synthetic")
            for policy in DuplicatePolicy:
                with self.subTest(policy=policy):
                    result = scan_source(root, duplicate_policy=policy)
                    self.assertEqual(result.cameras, {Camera.FRONT, Camera.BACK})
                    self.assertEqual(len(result.clip_sets), 1)
                    self.assertEqual(set(result.clip_sets[0].files), {Camera.FRONT, Camera.BACK})

    def test_only_impossible_calendar_dates_report_no_clips(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            (root / "2026-02-30_00-00-00-front.mp4").write_bytes(b"synthetic")
            for policy in DuplicatePolicy:
                with self.subTest(policy=policy):
                    with self.assertRaisesRegex(RuntimeError, "No Tescam clips found"):
                        scan_source(root, duplicate_policy=policy)

    def test_scan_ignores_hidden_path_components(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            hidden = root / ".hidden"
            hidden.mkdir()
            (hidden / "2026-01-01_00-00-00-front.mp4").write_bytes(b"hidden")
            (root / "2026-01-01_00-00-00-rear.mp4").write_bytes(b"visible")

            result = scan_source(root)

        self.assertEqual(len(result.clip_sets), 1)
        self.assertNotIn(Camera.FRONT, result.clip_sets[0].files)
        self.assertIn(Camera.BACK, result.clip_sets[0].files)

    def test_a_file_whose_kind_cannot_be_read_is_reported(self):
        class Entry:
            def __init__(self, entry):
                self.name, self.path = entry.name, entry.path

            def is_symlink(self):
                raise OSError(5, "Input/output error")

        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            (root / "2026-01-01_00-00-00-front.mp4").write_bytes(b"x")
            (root / "2026-01-01_00-01-00-front.mp4").write_bytes(b"x")
            real = os.scandir

            def scandir(path="."):
                return [Entry(entry) if "00-01-00" in entry.name else entry for entry in real(path)]

            reported = []
            with patch("tescam_cli.scanner.require_source_folder"), patch("tescam_cli.scanner.os.scandir", scandir):
                result = scan_source(root, on_unreadable_file=lambda path, error: reported.append(path.name))
        self.assertEqual(reported, ["2026-01-01_00-01-00-front.mp4"])
        self.assertEqual((len(result.clip_sets), result.unreadable_item_count), (1, 1))


class CopyChoiceTests(unittest.TestCase):
    NAME = "2026-01-01_00-00-00-front.mp4"

    def choose(self, copies, policy=DuplicatePolicy.MERGE_BY_TIME, sizes=None):
        """``copies``: folder to (length or None, modification time). Gives the folder that is used."""
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir).resolve()
            lengths = {}
            for folder, (length, changed) in copies.items():
                path = root / folder / self.NAME
                path.parent.mkdir(parents=True)
                path.write_bytes(b"x" * (sizes or {}).get(folder, 1))
                os.utime(path, (changed, changed))
                lengths[path] = length
            result = scan_source(
                root, duplicate_policy=policy, copy_lengths=lambda paths: {path: lengths[path] for path in paths}
            )
            chosen = result.clip_sets[0].files[Camera.FRONT].parent.relative_to(root).as_posix()
        return chosen, result.damaged_copy_count

    def test_single_camera_files_need_no_size_or_date_to_choose_a_copy(self):
        with TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            front = root / self.NAME
            front.write_bytes(b"front")
            back = root / self.NAME.replace("front", "back")
            back.write_bytes(b"back")
            for policy in DuplicatePolicy:
                with self.subTest(policy=policy), patch("tescam_cli.scanner._safe_size") as size, patch(
                    "tescam_cli.scanner._safe_mtime"
                ) as changed:
                    result = scan_source(root, policy, zone=timezone.utc)
                    self.assertEqual(result.clip_sets[0].files, {Camera.FRONT: front, Camera.BACK: back})
                    self.assertEqual(result.damaged_copy_count, 0)
                    size.assert_not_called()
                    changed.assert_not_called()

    def test_merge_by_time_keeps_the_first_path_of_equal_copies(self):
        self.assertEqual(self.choose({"b": (60.0, 1), "a": (60.0, 1), "c": (60.0, 9)}), ("a", 0))
        self.assertEqual(self.choose({"Cam2": (60.0, 1), "Cam": (60.0, 1)}), ("Cam", 0))

    def test_a_readable_copy_wins_then_a_longer_one(self):
        self.assertEqual(self.choose({"a": (None, 9), "b": (60.0, 1)}), ("b", 1))
        self.assertEqual(self.choose({"a": (20.0, 9), "b": (60.0, 1)}), ("b", 0))
        self.assertEqual(self.choose({"a": (59.98, 1), "b": (60.03, 1)}), ("a", 0))
        self.assertEqual(self.choose({"a": (None, 1), "b": (None, 9)}), ("a", 0))

    def test_merge_by_time_takes_the_larger_of_equally_long_copies(self):
        def choose(lengths, sizes, **options):
            copies = {folder: (length, 1) for folder, length in lengths.items()}
            return self.choose(copies, sizes=sizes, **options)[0]

        self.assertEqual(choose({"a": 60.0, "b": 59.98}, {"a": 100, "b": 200}), "b")
        self.assertEqual(choose({"a": None, "b": None}, {"a": 100, "b": 200}), "b")
        # Readability and length come first.
        self.assertEqual(choose({"a": None, "b": 60.0}, {"a": 200, "b": 100}), "b")
        self.assertEqual(choose({"a": 20.0, "b": 60.0}, {"a": 200, "b": 100}), "b")
        # The other policies do not look at the size.
        newest = DuplicatePolicy.PREFER_NEWEST
        self.assertEqual(choose({"a": 60.0, "b": 60.0}, {"a": 100, "b": 200}, policy=newest), "a")

    def test_prefer_newest_takes_the_newest_readable_copy(self):
        newest = DuplicatePolicy.PREFER_NEWEST
        self.assertEqual(self.choose({"a": (60.0, 1), "b": (60.0, 5), "c": (None, 9)}, newest), ("b", 1))
        self.assertEqual(self.choose({"b": (60.0, 5), "a": (60.0, 5)}, newest), ("a", 0))


class ClockChangeTests(unittest.TestCase):
    def setUp(self):
        try:
            self.london = ZoneInfo("Europe/London")
        except ZoneInfoNotFoundError:
            self.skipTest("no time zone data")

    def scan(self, names):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            for name, written in names.items():
                (root / name).write_bytes(b"x")
                if written is not None:
                    os.utime(root / name, (written.timestamp(), written.timestamp()))
            return scan_source(root, zone=self.london)

    def test_spring_change_is_not_a_gap(self):
        result = self.scan({"2026-03-29_00-59-00-front.mp4": None, "2026-03-29_02-00-00-front.mp4": None})
        self.assertEqual(clock_gaps([SelectedSet(item, 60.0, 0.0, 60.0) for item in result.clip_sets]), [])

    def test_repeated_hour_is_played_pass_by_pass(self):
        def written(hour, minute):
            return datetime(2026, 10, 25, hour, minute, tzinfo=timezone.utc)

        result = self.scan({
            "2026-10-25_01-10-00-front.mp4": written(0, 11),
            "2026-10-25_01-10-30-front.mp4": written(1, 12),
            "2026-10-25_01-20-00-front.mp4": written(0, 21),
        })
        self.assertEqual(
            [item.timestamp[-8:] for item in result.clip_sets], ["01-10-00", "01-20-00", "01-10-30"]
        )
        self.assertEqual(result.repeated_time_count, 3)

    def test_a_range_in_the_repeated_hour_covers_both_passes(self):
        clock = ClipClock(zone=self.london)
        start, end = datetime(2026, 10, 25, 1, 10), datetime(2026, 10, 25, 1, 20)
        self.assertEqual(clock.windows(start, end), [
            (datetime(2026, 10, 25, 0, 10), datetime(2026, 10, 25, 0, 20)),
            (datetime(2026, 10, 25, 1, 10), datetime(2026, 10, 25, 1, 20)),
        ])
        self.assertEqual(clock.windows(end, start), [])

    def test_times_survive_the_way_through_real_time(self):
        clock = ClipClock(zone=self.london)
        for wall in (datetime(2026, 7, 1, 12), datetime(2026, 10, 25, 1, 30), datetime(2026, 10, 25, 1, 30, fold=1)):
            back = clock.wall(clock.instant(wall))
            self.assertEqual((back, back.fold), (wall, wall.fold))
        self.assertEqual(ClipClock(fixed_offset=timedelta(hours=2)).instant(datetime(2026, 1, 1)), datetime(2025, 12, 31, 22))


if __name__ == "__main__":
    unittest.main()
