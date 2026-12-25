"""Clips that the car encrypted are left out, counted and explained."""
from __future__ import annotations

import json
import os
import unittest
from pathlib import Path
from unittest.mock import patch

from tescam_cli.domain_contract import scan_manifest
from tescam_cli.events import scan_events
from tescam_cli.scanner import ENCRYPTED_WAYS_OUT, scan_source
from tests.test_cli_plan_output import TemporaryDirectory, run_cli

# The first bytes of an ordinary MP4, and bytes that are not.
MP4 = b"\x00\x00\x00\x18ftypmp42"
LOCKED = b"generated, not an MP4"
STAMP = "2026-06-01_12-00-00"
NAME = f"{STAMP}-front.mp4"


def write(path: Path, content: bytes = LOCKED) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(content)
    return path


class SourceTestCase(unittest.TestCase):
    def setUp(self) -> None:
        folder = TemporaryDirectory()
        self.root = Path(folder.__enter__())
        self.addCleanup(folder.__exit__, None, None, None)
        self.locked = self.root / "TeslaCam" / "EncryptedClips"

    def encrypted_only(self) -> None:
        write(self.locked / NAME)
        write(self.locked / "other name.MOV")

    def mixed(self) -> None:
        write(self.root / "TeslaCam" / "RecentClips" / NAME)
        self.encrypted_only()

    def error(self, source: Path) -> str:
        with self.assertRaises(RuntimeError) as caught:
            scan_source(source)
        return str(caught.exception)


class ScanTests(SourceTestCase):
    def test_a_drive_with_only_encrypted_clips_says_so_and_names_both_ways_out(self):
        self.encrypted_only()
        message = self.error(self.root)
        self.assertIn("2 encrypted clip(s)", message)
        self.assertIn("The car encrypted them, so they cannot be opened here.", message)
        self.assertIn(ENCRYPTED_WAYS_OUT, message)
        self.assertNotIn("No Tescam clips found", message)
        self.assertNotIn("could not be read", message)

    def test_the_message_keeps_the_remark_about_unreadable_folders(self):
        self.encrypted_only()
        closed = self.root / "closed"
        closed.mkdir()
        real = os.scandir

        def scandir(path):
            if Path(path) == closed:
                raise PermissionError(13, "Permission denied", str(path))
            return real(path)

        with patch("tescam_cli.scanner.os.scandir", scandir):
            message = self.error(self.root)
        self.assertIn("1 folder(s) could not be read and may hold clips", message)
        self.assertIn(ENCRYPTED_WAYS_OUT, message)

    def test_a_mixed_drive_leaves_them_out_of_everything_but_their_count(self):
        self.mixed()
        write(self.locked / f"{STAMP}-nowhere.mp4")  # an unknown camera, were it judged
        result = scan_source(self.root)
        self.assertEqual(result.encrypted_clip_count, 3)
        self.assertEqual(len(result.clip_sets), 1)
        self.assertEqual(result.duplicate_file_count, 0)
        self.assertEqual(result.rejected_name_count, 0)
        self.assertEqual(scan_manifest(result, self.root)["encrypted_clip_count"], 3)

    def test_the_source_can_be_the_folder_or_lie_inside_it(self):
        write(self.locked / NAME)
        write(self.locked / "event" / NAME)
        for source, count in ((self.locked, 2), (self.locked / "event", 1)):
            with self.subTest(source=source.name):
                self.assertIn(f"{count} encrypted clip(s)", self.error(source))

    def test_an_ordinary_mp4_in_the_folder_is_used(self):
        write(self.locked / NAME, MP4)
        result = scan_source(self.locked)
        self.assertEqual(result.encrypted_clip_count, 0)
        self.assertEqual(len(result.clip_sets), 1)

    def test_the_folder_name_counts_in_any_case(self):
        write(self.root / "ENCRYPTEDclips" / NAME)
        self.assertIn("1 encrypted clip(s)", self.error(self.root))

    def test_a_file_name_or_a_longer_folder_name_does_not_count(self):
        write(self.root / "EncryptedClips old" / NAME)
        self.assertEqual(scan_source(self.root).encrypted_clip_count, 0)

    def test_short_and_empty_files_are_encrypted(self):
        write(self.locked / NAME, b"")
        write(self.locked / "short.mp4", b"\x00\x00\x00\x18fty")
        self.assertIn("2 encrypted clip(s)", self.error(self.root))

    def test_hidden_files_links_and_other_endings_are_not_counted(self):
        write(self.locked / NAME)
        write(self.locked / f"._{NAME}")
        write(self.locked / "notes.txt")
        if hasattr(os, "symlink"):
            os.symlink(self.locked / NAME, self.locked / "link.mp4")
        self.assertIn("1 encrypted clip(s)", self.error(self.root))

    def test_a_file_that_cannot_be_opened_follows_the_normal_rules(self):
        write(self.locked / NAME)
        with patch.object(Path, "open", side_effect=PermissionError(13, "Permission denied")):
            result = scan_source(self.root)
        self.assertEqual(result.encrypted_clip_count, 0)
        self.assertEqual(len(result.clip_sets), 1)

    def test_an_ordinary_drive_opens_no_file(self):
        write(self.root / "TeslaCam" / "RecentClips" / NAME)
        with patch.object(Path, "open", side_effect=AssertionError("a file was opened")), \
                patch("builtins.open", side_effect=AssertionError("a file was opened")):
            result = scan_source(self.root)
        self.assertEqual(result.encrypted_clip_count, 0)


class EventTests(SourceTestCase):
    def test_an_unparsable_event_file_in_the_folder_gets_no_warning(self):
        write(self.locked / "SentryClips" / "a" / "event.json", b"\xff\x00 locked")
        write(self.locked / "SavedClips" / "b" / "event.json", b"[]")
        write(self.locked / "SavedClips" / "c" / "event.json", b'{"timestamp": "2026-06-01T12:00:00"}')
        write(self.root / "SavedClips" / "d" / "event.json", b"{damaged")
        reported = []
        events = scan_events(self.root, on_unreadable=lambda path, reason: reported.append(path.parent.name))
        self.assertEqual([event.folder.name for event in events], ["c"])
        self.assertEqual(reported, ["d"])


class CommandTests(SourceTestCase):
    def test_an_encrypted_only_drive_fails_with_the_explanation(self):
        self.encrypted_only()
        code, out, err = run_cli([str(self.root), "--dry-run"])
        self.assertEqual((code, out), (1, ""))
        self.assertIn("2 encrypted clip(s)", err)
        self.assertEqual(err.count(ENCRYPTED_WAYS_OUT), 1)

    def test_a_mixed_drive_names_the_count_in_the_plan_and_warns_once(self):
        self.mixed()
        code, out, err = run_cli([str(self.root), "--dry-run"])
        self.assertEqual(code, 0, err)
        self.assertIn("2 encrypted clip(s) left out", out)
        self.assertEqual(err.count("2 encrypted clip(s) are left out"), 1)
        self.assertEqual(err.count(ENCRYPTED_WAYS_OUT), 1)
        self.assertIn("time shown as having no footage may be recorded there", err)

    def test_the_json_manifest_on_standard_output_stays_valid(self):
        self.mixed()
        code, out, err = run_cli([str(self.root), "--dry-run-json"])
        self.assertEqual(code, 0, err)
        self.assertEqual(json.loads(out)["scan"]["encrypted_clip_count"], 2)
        self.assertIn(ENCRYPTED_WAYS_OUT, err)

    def test_listing_events_of_an_encrypted_only_drive_mentions_the_clips(self):
        self.encrypted_only()
        write(self.locked / "SentryClips" / "a" / "event.json", b"locked")
        code, out, err = run_cli([str(self.root), "--list-events"])
        self.assertEqual((code, err), (0, ""))
        self.assertIn("No Sentry/Saved events found", out)
        self.assertIn("2 encrypted clip(s)", out)
        self.assertIn(ENCRYPTED_WAYS_OUT, out)

    def test_asking_for_an_event_of_an_encrypted_only_drive_mentions_the_clips(self):
        self.encrypted_only()
        code, _, err = run_cli([str(self.root), "--event", "1"])
        self.assertEqual(code, 1)
        self.assertIn("No Sentry/Saved events found to export.", err)
        self.assertIn("2 encrypted clip(s)", err)
        self.assertIn(ENCRYPTED_WAYS_OUT, err)

    def test_a_listed_event_needs_no_second_walk(self):
        self.mixed()
        write(self.root / "SavedClips" / "e" / "event.json", b'{"timestamp": "2026-06-01T12:00:00"}')
        with patch("tescam_cli.cli.count_encrypted_clips", side_effect=AssertionError("walked again")):
            code, _, err = run_cli([str(self.root), "--list-events"])
        self.assertEqual(code, 0, err)

    def test_an_encrypted_original_is_never_replaced_by_a_movie(self):
        self.mixed()
        original = self.locked / "other name.mp4"
        write(original)
        code, _, err = run_cli([str(self.root), "--dry-run", "--output-conflict", "overwrite", "-o", str(original)])
        self.assertEqual(code, 1)
        self.assertIn("Output aliases a source recording", err)
        self.assertEqual(original.read_bytes(), LOCKED)

    def test_an_ordinary_drive_does_not_mention_encryption(self):
        write(self.root / "RecentClips" / NAME)
        for argv in (["--dry-run"], ["--list-events"]):
            with self.subTest(argv=argv):
                code, out, err = run_cli([str(self.root), *argv])
                self.assertEqual(code, 0, err)
                self.assertNotIn("encrypt", (out + err).lower())


if __name__ == "__main__":
    unittest.main()
