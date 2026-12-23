from __future__ import annotations

import json
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from tescam_cli.cli import EventWindow, resolve_event_window
from tescam_cli.events import scan_events
from tescam_cli.ffmpeg_tools import ToolResolutionError, choose_encoder


def _write_event(folder: Path, payload: dict) -> None:
    folder.mkdir(parents=True, exist_ok=True)
    (folder / "event.json").write_text(json.dumps(payload), encoding="utf-8")


class ScanEventsTests(unittest.TestCase):
    def test_scans_sentry_and_saved_sorted_by_time(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            _write_event(
                root / "SentryClips" / "2026-04-18_14-09-29",
                {
                    "timestamp": "2026-04-18T14:08:30",
                    "city": "Covent Garden",
                    "street": "Whitcomb Street",
                    "est_lat": "51.5101",
                    "est_lon": "-0.131181",
                    "reason": "sentry_aware_object_detection",
                    "camera": "0",
                },
            )
            _write_event(
                root / "SavedClips" / "2026-04-14_10-00-00",
                {"timestamp": "2026-04-14T10:00:05", "reason": "user_interaction_honk"},
            )
            # RecentClips has no event.json and must be ignored.
            (root / "RecentClips").mkdir()

            events = scan_events(root)
            self.assertEqual(len(events), 2)
            # Sorted by timestamp: the April 14 Saved event precedes April 18.
            self.assertEqual(events[0].category, "SavedClips")
            self.assertEqual(events[1].category, "SentryClips")
            sentry = events[1]
            self.assertEqual(sentry.timestamp, datetime(2026, 4, 18, 14, 8, 30))
            self.assertEqual(sentry.reason, "sentry_aware_object_detection")
            self.assertAlmostEqual(sentry.latitude, 51.5101)
            self.assertIn("Covent Garden", sentry.location)

    def test_ignores_missing_and_malformed_event_json(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            (root / "SentryClips" / "no_json").mkdir(parents=True)
            bad = root / "SentryClips" / "bad_json"
            bad.mkdir(parents=True)
            (bad / "event.json").write_text("{not valid", encoding="utf-8")
            self.assertEqual(scan_events(root), [])

    def test_finds_events_wherever_the_clip_scan_looks(self):
        with TemporaryDirectory() as temp_dir:
            drive = Path(temp_dir)
            event = drive / "TeslaCam" / "SentryClips" / "2026-04-18_14-09-29"
            _write_event(event, {"timestamp": "2026-04-18T14:08:30"})
            _write_event(drive / ".Trashes" / "SavedClips" / "e", {"timestamp": "2026-04-18T14:08:30"})
            for source in (drive, drive / "TeslaCam", event.parent, event):
                with self.subTest(source=source.name):
                    self.assertEqual([(e.folder, e.category) for e in scan_events(source)], [(event, "SentryClips")])

    def test_a_copied_event_folder_gets_its_kind_from_the_reason(self):
        with TemporaryDirectory() as temp_dir:
            _write_event(Path(temp_dir) / "a", {"timestamp": "2026-04-18T14:08:30", "reason": "sentry_aware_accel"})
            _write_event(Path(temp_dir) / "b", {"timestamp": "2026-04-18T15:08:30", "reason": "user_interaction_honk"})
            self.assertEqual([e.category for e in scan_events(Path(temp_dir))], ["SentryClips", "SavedClips"])

    def test_one_bad_event_file_is_reported_and_the_rest_is_listed(self):
        with TemporaryDirectory() as temp_dir:
            saved = Path(temp_dir) / "SavedClips"
            contents = {
                "damaged": b"{not valid",
                "list": b"[]",
                "nested": b"[" * 30_000,
                "not text": b"\xff\xfe\x00",
                "too large": b'{"reason": "' + b"x" * 70_000 + b'"}',
                "byte order mark": b'\xef\xbb\xbf{"timestamp": "2026-04-18T14:08:30"}',
                "huge number": b'{"timestamp": "2026-04-18T15:08:30", "est_lat": 1' + b"0" * 400 + b"}",
            }
            for name, content in contents.items():
                (saved / name).mkdir(parents=True)
                (saved / name / "event.json").write_bytes(content)
            unreadable = []
            events = scan_events(Path(temp_dir), on_unreadable=lambda path, reason: unreadable.append(path.parent.name))
        self.assertEqual([event.folder.name for event in events], ["byte order mark", "huge number"])
        self.assertIsNone(events[1].latitude)
        self.assertEqual(sorted(unreadable), ["damaged", "list", "nested", "not text", "too large"])

    def test_resolve_event_window_centres_on_trigger(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            _write_event(
                root / "SentryClips" / "2026-04-18_14-09-29",
                {"timestamp": "2026-04-18T14:08:30", "reason": "x"},
            )
            events = scan_events(root)
            self.assertEqual(
                resolve_event_window(events, 1, pre_seconds=30.0, post_seconds=20.0),
                EventWindow(datetime(2026, 4, 18, 14, 8, 30), timedelta(seconds=30), timedelta(seconds=20)),
            )

    def test_resolve_event_window_rejects_out_of_range(self):
        with TemporaryDirectory() as temp_dir:
            _write_event(
                Path(temp_dir) / "SentryClips" / "e",
                {"timestamp": "2026-04-18T14:08:30"},
            )
            events = scan_events(Path(temp_dir))
            with self.assertRaises(RuntimeError):
                resolve_event_window(events, 5, 30.0, 30.0)


class DeliveryPresetTests(unittest.TestCase):
    """``choose_encoder`` for the review/share delivery modes.

    Patches the encoders-text probe so the test never shells out to ffmpeg.
    """

    def _choose(self, mode: str, encoders_text: str, starts: bool = True, canvas=(2560, 1920)):
        with patch("tescam_cli.ffmpeg_tools._encoders_text", return_value=encoders_text), \
             patch("tescam_cli.ffmpeg_tools._encoder_starts", return_value=starts):
            return choose_encoder(Path("/usr/bin/ffmpeg"), mode, "medium", canvas=canvas)

    def test_review_prefers_videotoolbox_when_available(self):
        plan = self._choose("review", "hevc_videotoolbox\nlibx265\n")
        self.assertEqual(plan.label, "hevc_review")
        self.assertIn("hevc_videotoolbox", plan.args)
        self.assertNotIn("libx265", plan.args)

    def test_review_uses_videotoolbox_without_x265(self):
        plan = self._choose("review", "hevc_videotoolbox\n")
        self.assertEqual(plan.label, "hevc_review")
        self.assertIn("hevc_videotoolbox", plan.args)

    def test_hardware_encoder_that_cannot_do_the_movie_is_replaced_with_a_note(self):
        both = "hevc_videotoolbox\nlibx265\n"
        for text, options in (("8688x3752", {"canvas": (8688, 3752)}), ("does not start", {"starts": False})):
            with self.subTest(text):
                plan = self._choose("review", both, **options)
                self.assertEqual(plan.encoder_name, "libx265")
                self.assertIn(text, plan.note)
                with self.assertRaisesRegex(ToolResolutionError, text):
                    self._choose("review", "hevc_videotoolbox\n", **options)
        self.assertEqual(self._choose("review", both, canvas=(8192, 3752)).encoder_name, "hevc_videotoolbox")

    def test_evidence_hevc_matches_app_style_quality_mode(self):
        plan = self._choose("evidence-hevc", "libx265\n")
        self.assertEqual(plan.label, "hevc_evidence")
        self.assertIn("libx265", plan.args)
        self.assertIn("6", plan.args)

    def test_share_falls_back_to_x265_crf_without_videotoolbox(self):
        plan = self._choose("share", "libx265\n")
        self.assertEqual(plan.label, "hevc_share")
        self.assertIn("libx265", plan.args)
        self.assertIn("28", plan.args)  # CRF for share

    def test_delivery_mode_errors_without_any_hevc_encoder(self):
        with self.assertRaises(ToolResolutionError):
            self._choose("review", "libx264\nmjpeg\n")


if __name__ == "__main__":
    unittest.main()
