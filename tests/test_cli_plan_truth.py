"""The plan, the prompts and the event list say what the footage holds."""
from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime, timedelta
import io
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory as _TemporaryDirectory
import unittest
from unittest.mock import patch

from tescam_cli.cli import CliPresenter, RunPlanBuilder, build_parser, dataset_range, main, prompt_run_options
from tescam_cli.composer import CoverageGap, RenderCoverageGaps
from tescam_cli.models import Camera, ClipSet, DuplicatePolicy, OutputConflictPolicy
from tescam_cli.scanner import printable
from tests.test_cli import FakeMediaProbe
from tests.test_cli_plan_output import make_clip, run_cli

DEFAULT_NAME = "tescam_evidence-hevc_2026-01-01_12-00-00_to_2026-01-01_12-01-00.mp4"


class TemporaryDirectory(_TemporaryDirectory):
    """Resolved path, so expectations match the paths the CLI reports."""

    def __enter__(self):
        return str(Path(super().__enter__()).resolve())


class FractionProbe(FakeMediaProbe):
    def duration(self, _ffprobe, _media_path):
        return 59.967


def write_event(folder: Path, **payload) -> None:
    folder.mkdir(parents=True)
    (folder / "event.json").write_text(json.dumps(payload), encoding="utf-8")


def deny_listing(*denied):
    """os.scandir that fails for the given folders, also when tests run as root."""
    real = os.scandir
    blocked = {str(path) for path in denied}

    def scandir(path="."):
        if str(path) in blocked:
            raise PermissionError(13, "Permission denied", str(path))
        return real(path)

    return patch("tescam_cli.scanner.os.scandir", scandir)


class DefaultEndTests(unittest.TestCase):
    def test_short_set_that_sorts_last_does_not_shorten_the_range(self):
        with TemporaryDirectory() as root:
            full, short = Path(root) / "full.mp4", Path(root) / "short.mp4"
            full.write_bytes(b"x")
            short.write_bytes(b"x")
            start = datetime(2026, 1, 1, 12)

            class Probe:
                def duration(self, _ffprobe, path):
                    return {full: 60.0, short: 10.0}[path]

            for offset in (0, 20):
                sets = [
                    ClipSet(timestamp="a", start_time=start, files={Camera.FRONT: full}),
                    ClipSet(timestamp="b", start_time=start + timedelta(seconds=offset), files={Camera.FRONT: short}),
                ]
                with self.subTest(offset=offset):
                    self.assertEqual(
                        dataset_range(sets, Path("ffprobe"), Probe()), (start, start + timedelta(seconds=60))
                    )


class UnreadableFolderTests(unittest.TestCase):
    def test_skipped_folder_is_named_and_json_stays_clean(self):
        with TemporaryDirectory() as root:
            source = Path(root)
            make_clip(source, "2026-01-01_12-00-00", "front")
            locked = source / "locked"
            locked.mkdir()
            with deny_listing(locked):
                code, _, err = run_cli([str(source), "--dry-run"])
                json_code, json_out, json_err = run_cli([str(source), "--dry-run-json"])
        self.assertEqual((code, json_code), (0, 0))
        for text in (err, json_err):
            self.assertEqual(text.count(str(locked)), 1)
            self.assertIn("Permission denied", text)
        self.assertEqual(json.loads(json_out)["schema_version"], 1)

    def test_folders_named_at_the_prompts_are_not_named_again(self):
        with TemporaryDirectory() as root:
            make_clip(Path(root), "2026-01-01_12-00-00", "front")
            (Path(root) / "locked").mkdir()
            answers = [root] + [""] * 8
            with deny_listing(Path(root) / "locked"), patch("builtins.input", side_effect=answers):
                code, _, err = run_cli(["--interactive", "--dry-run"])
        self.assertEqual(code, 0, err)
        self.assertEqual(err.count("could not be read"), 1, err)

    def test_long_list_is_capped_with_a_count(self):
        with TemporaryDirectory() as root:
            source = Path(root)
            make_clip(source, "2026-01-01_12-00-00", "front")
            locked = [source / f"locked{index:02d}" for index in range(12)]
            for folder in locked:
                folder.mkdir()
            with deny_listing(*locked):
                _, _, err = run_cli([str(source), "--dry-run"])
        self.assertEqual(err.count("its clips are left out"), 10)
        self.assertIn("2 more folder(s) could not be read (12 in total)", err)

    def test_no_clips_message_mentions_unread_folders(self):
        with TemporaryDirectory() as root:
            locked = Path(root) / "locked"
            locked.mkdir()
            with deny_listing(locked):
                code, _, err = run_cli([root])
        self.assertEqual(code, 1)
        self.assertIn("No Tescam clips found", err)
        self.assertIn("1 folder(s) could not be read", err)
        self.assertIn(str(locked), err)

    def test_unreadable_source_is_not_an_empty_one(self):
        with TemporaryDirectory() as root, deny_listing(root):
            for extra in ([], ["--list-events"]):
                with self.subTest(extra=extra):
                    code, out, err = run_cli([root, *extra])
                    self.assertEqual(code, 1)
                    self.assertIn("cannot be read", err)
                    self.assertIn("Permission denied", err)
                    self.assertNotIn("No ", out + err)


class OutsideRecordingsTests(unittest.TestCase):
    def plan(self, stamps, start, end):
        with TemporaryDirectory() as root:
            for stamp in stamps:
                make_clip(Path(root), stamp, "front")
            code, out, err = run_cli([root, "--dry-run", "--start", start, "--end", end])
        self.assertEqual(code, 0, err)
        return out

    def test_inner_gap_and_outside_time_are_both_reported(self):
        out = self.plan(
            ["2026-01-01_12-00-00", "2026-01-01_12-10-00"], "2026-01-01 11:00:00", "2026-01-01 13:00:00"
        )
        self.assertIn("1 gap(s), 9:00.0 of the clock range has no footage between clips", out)
        self.assertIn("Outside: 1:49:00.0 of the clock range lies outside the recordings", out)
        self.assertIn("1:00:00.0 before the first footage and 49:00.0 after the last", out)
        self.assertIn("footage runs from 2026-01-01 12:00:00 to 2026-01-01 12:11:00", out)

    def test_outside_time_without_inner_gap(self):
        out = self.plan(["2026-01-01_12-00-00"], "2026-01-01 12:00:00", "2026-01-01 12:05:00")
        self.assertIn("Outside: 4:00.0 of the clock range", out)
        self.assertNotIn("Gaps:", out)


class PromptTests(unittest.TestCase):
    def prompt(self, source, policy, probe=None):
        prompts = []
        answers = iter([str(source)] + [""] * 8)

        def answer(text=""):
            prompts.append(text)
            return next(answers)

        probe = probe or FakeMediaProbe()
        with patch("builtins.input", answer), redirect_stdout(io.StringIO()):
            options = prompt_run_options(
                Path("ffmpeg"), Path("ffprobe"), DuplicatePolicy.MERGE_BY_TIME, policy, probe
            )
        shown = next(text for text in prompts if text.startswith("Output MP4"))
        return shown, RunPlanBuilder(probe).build(options)

    def test_accepted_defaults_keep_the_exact_end(self):
        with TemporaryDirectory() as root:
            make_clip(Path(root), "2026-01-01_12-00-00", "front")
            _, plan = self.prompt(root, OutputConflictPolicy.UNIQUE, FractionProbe())
        self.assertEqual(plan.end_time, datetime(2026, 1, 1, 12, 0, 59, 967000))

    def test_accepted_output_is_the_one_shown(self):
        for policy in OutputConflictPolicy:
            with self.subTest(policy=policy), TemporaryDirectory() as root:
                make_clip(Path(root), "2026-01-01_12-00-00", "front")
                existing = Path(root) / "output" / DEFAULT_NAME
                existing.parent.mkdir()
                existing.write_bytes(b"first export")
                shown, plan = self.prompt(root, policy)
                self.assertIn(f"[{plan.output_file}]", shown)
                overwrite = policy == OutputConflictPolicy.OVERWRITE
                self.assertEqual(plan.output_file == existing, overwrite)
                self.assertEqual("will be replaced" in shown, overwrite)


class EventListTests(unittest.TestCase):
    def test_missing_source_ends_like_a_normal_run(self):
        with TemporaryDirectory() as root:
            missing = str(Path(root) / "not-mounted")
            normal = run_cli([missing])
            for extra in (["--list-events"], ["--event", "1"]):
                self.assertEqual(run_cli([missing, *extra]), normal)
        self.assertEqual(normal[0], 1)
        self.assertIn("does not exist", normal[2])

    def test_sub_second_event_window_is_kept(self):
        with TemporaryDirectory() as root:
            make_clip(Path(root), "2026-01-01_12-00-00", "front")
            write_event(Path(root) / "SavedClips" / "e", timestamp="2026-01-01T12:00:30")
            code, out, err = run_cli([root, "--event", "1", "--pre", "0", "--post", "0.5", "--dry-run"])
        self.assertEqual(code, 0, err)
        self.assertIn("Length: 0:00.5", out)

    def test_sub_second_window_is_kept_in_the_manifest(self):
        with TemporaryDirectory() as root:
            make_clip(Path(root), "2026-01-01_12-00-00", "front")
            write_event(Path(root) / "SavedClips" / "e", timestamp="2026-01-01T12:00:30")
            _, out, _ = run_cli([root, "--event", "1", "--pre", "0", "--post", "0.5", "--dry-run-json", "-"])
        self.assertEqual(json.loads(out)["range"], {"start": "2026-01-01T12:00:30", "end": "2026-01-01T12:00:30.500"})

    def test_file_as_source_is_not_called_missing(self):
        with TemporaryDirectory() as root:
            clip = Path(root) / "archive.zip"
            clip.write_bytes(b"x")
            code, _, err = run_cli([str(clip), "--list-events"])
        self.assertEqual(code, 1)
        self.assertIn("is a file, not a folder", err)

    def test_control_characters_are_shown_not_sent(self):
        with TemporaryDirectory() as root:
            make_clip(Path(root), "2026-01-01_12-00-00", "front")
            write_event(
                Path(root) / "SentryClips" / "e",
                timestamp="2026-01-01T12:00:30",
                reason="horn\x1b[2J\nfake row",
                city="Town\u202e\x9b1m",
            )
            _, table, _ = run_cli([root, "--list-events"])
            _, chosen, _ = run_cli([root, "--event", "1", "--dry-run"])
        for text in (table, chosen):
            self.assertIn(r"horn\x1b[2J\x0afake row", text)
            self.assertIn(r"Town\u202e\x9b1m", text)
            for char in "\x1b\u202e\x9b":
                self.assertNotIn(char, text)

    @unittest.skipIf(os.name == "nt", "Windows file names cannot hold control characters")
    def test_folder_name_with_control_characters(self):
        with TemporaryDirectory() as root:
            source = Path(root) / "clips\x1b[2J\nDone: fake"
            source.mkdir()
            code, _, empty = run_cli([str(source)])
            make_clip(source, "2026-01-01_12-00-00", "front")
            _, plan, _ = run_cli([str(source), "--dry-run"])
        self.assertEqual(code, 1)
        for text in (empty, plan):
            self.assertIn(r"clips\x1b[2J\x0aDone: fake", text)
            self.assertNotIn("\x1b", text)

    def test_printable_keeps_ordinary_text(self):
        self.assertEqual(printable("Łódź, Straße 1"), "Łódź, Straße 1")

    def test_name_outside_the_output_encoding_does_not_stop_the_list(self):
        with TemporaryDirectory() as root:
            write_event(Path(root) / "SavedClips" / "e", timestamp="2026-01-01T12:00:30", city="Łódź")
            raw = io.BytesIO()
            out = io.TextIOWrapper(raw, encoding="cp1252", errors="strict")
            with patch("tescam_cli.cli.resolve_tools", return_value=(Path("ffmpeg"), Path("ffprobe"))), \
                 redirect_stdout(out), redirect_stderr(io.StringIO()):
                code = main([root, "--list-events"])
            out.flush()
        self.assertEqual(code, 0)
        self.assertIn("\\u0141ód\\u017a".encode("cp1252"), raw.getvalue())


class RenderWarningTests(unittest.TestCase):
    def test_every_black_interval_is_printed(self):
        gaps = [CoverageGap(Camera.BACK, f"clip-{index:02d}", index, index + 1, "absent") for index in range(20)]
        out = io.StringIO()
        with redirect_stdout(out):
            CliPresenter().handle_render_event(RenderCoverageGaps(gaps))
        for gap in gaps:
            self.assertIn(gap.describe(), out.getvalue())


class DefaultOutputLinkTests(unittest.TestCase):
    def test_linked_output_folder_needs_an_explicit_destination(self):
        with TemporaryDirectory() as root:
            source, elsewhere = Path(root) / "clips", Path(root) / "elsewhere"
            source.mkdir()
            elsewhere.mkdir()
            make_clip(source, "2026-01-01_12-00-00", "front")
            link = source / "output"
            try:
                link.symlink_to(elsewhere, target_is_directory=True)
            except (OSError, NotImplementedError):
                self.skipTest("symlinks unavailable")
            for policy in OutputConflictPolicy:
                with self.subTest(policy=policy):
                    code, _, err = run_cli([str(source), "--dry-run", "--output-conflict", policy.value])
                    self.assertEqual(code, 1)
                    self.assertIn("symbolic link", err)
                    self.assertIn("-o", err)
            code, out, err = run_cli([str(source), "--dry-run", "-o", str(link)])
            self.assertEqual(code, 0, err)
            self.assertIn(f"Output: {link / DEFAULT_NAME}", out)


class OriginalClipsTextTests(unittest.TestCase):
    def test_no_text_points_to_an_app_export_of_the_originals(self):
        with TemporaryDirectory() as root:
            make_clip(Path(root), "2026-01-01_12-00-00", "front")
            _, out, _ = run_cli([root, "--dry-run", "--mode", "lossless"])
        help_text = " ".join(build_parser().format_help().split())
        for text in (out, help_text):
            self.assertNotIn("Original export", text)
            self.assertIn("the original clips themselves are the unaltered copy", text)


if __name__ == "__main__":  # pragma: no cover
    unittest.main()
