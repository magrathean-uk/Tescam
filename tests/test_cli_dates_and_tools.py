"""Typed dates, the choice of the tools, and tools that fail, hang or are interrupted.

Small shell scripts stand in for FFmpeg and ffprobe, so real processes run without them.
"""
from __future__ import annotations

from contextlib import redirect_stderr, redirect_stdout
from datetime import datetime
from io import StringIO
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time
import unittest
from unittest.mock import patch

from tescam_cli.cli import main, parse_user_datetime
from tescam_cli.ffmpeg_tools import MediaProbe, ToolResolutionError, resolve_tools
from tests.test_cli_plan_output import TemporaryDirectory, make_clip, run_cli

REPO_ROOT = Path(__file__).resolve().parent.parent

ANSWER = json.dumps({
    "streams": [{
        "codec_type": "video", "width": 160, "height": 90, "avg_frame_rate": "25/1", "color_space": "bt709",
    }],
    "packets": [{"pts_time": "0.0"}],
    "format": {"duration": "2.0", "start_time": "0.0"},
})


def write_tool(path: Path, body: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
    path.chmod(0o755)
    return path


def write_ffprobe(path: Path, back: str = ":") -> Path:
    """Answers for every clip, after ``back`` has run for a clip of the back camera."""
    return write_tool(path, f"case \"$*\" in *-back.mp4) {back};; esac\necho '{ANSWER}'")


def write_ffmpeg(path: Path, render: str = "exit 1") -> Path:
    """Knows its version and encoders; ``render`` runs for everything else."""
    return write_tool(
        path,
        'case "$*" in\n'
        "  *-encoders*) echo ' V....D libx265'; exit 0;;\n"
        "  *-version*) echo 'ffmpeg version 8.0 of a stand-in'; exit 0;;\n"
        f"esac\n{render}",
    )


class TypedDateTests(unittest.TestCase):
    def test_every_accepted_form_is_read_day_first_or_year_first(self):
        for text, expected in {
            "03/04/2026-05:06:07": datetime(2026, 4, 3, 5, 6, 7),
            "2026-04-03 05:06:07": datetime(2026, 4, 3, 5, 6, 7),
            "2026-04-03_05-06-07": datetime(2026, 4, 3, 5, 6, 7),
            "2026-04-03T05:06:07": datetime(2026, 4, 3, 5, 6, 7),
            "2026-04-03T05:06": datetime(2026, 4, 3, 5, 6),
            "2026-04-03 05:06": datetime(2026, 4, 3, 5, 6),
            "03/04/2026-05:06": datetime(2026, 4, 3, 5, 6),
        }.items():
            with self.subTest(text):
                self.assertEqual(parse_user_datetime(text), expected)
        for text in ("04/13/2026-05:06:07", "2026-13-04 05:06:07", "03/04/2026", "yesterday"):
            with self.subTest(text), self.assertRaisesRegex(RuntimeError, "Could not parse datetime"):
                parse_user_datetime(text)

    def test_a_day_first_range_selects_that_day(self):
        with TemporaryDirectory() as source:
            for stamp in ("2026-03-04_12-00-00", "2026-04-03_12-00-00"):
                make_clip(Path(source), stamp, "front")
            code, out, err = run_cli([
                source, "--dry-run-json", "--start", "03/04/2026-12:00:00", "--end", "03/04/2026-12:00:30",
            ])
        self.assertEqual(code, 0, err)
        selected = json.loads(out)["selection"]["clip_sets"]
        self.assertEqual([item["timestamp"] for item in selected], ["2026-04-03_12-00-00"])

    def test_an_empty_time_is_refused_and_does_not_widen_the_range(self):
        start, end = "2026-01-01 12:00:10", "2026-01-01 12:00:40"
        for times in (
            ["--start", "", "--end", end],
            ["--start", start, "--end", ""],
            ["--start", " \t", "--end", end],
            ["--start", start, "--end", " \t"],
            ["--start", start, "--start", ""],  # the last one counts
            ["--end="],
        ):
            for extra in ([], ["--dry-run"], ["--dry-run-json"], ["--interactive"]):
                # A question, a render or a new folder would mean that the run went on.
                with self.subTest(times=times, extra=extra), TemporaryDirectory() as root, \
                     patch("builtins.input", side_effect=AssertionError("asked a question")), \
                     patch("tescam_cli.cli.compose", side_effect=AssertionError("rendered")):
                    source = Path(root) / "clips"
                    source.mkdir()
                    for stamp in ("2026-01-01_12-00-00", "2026-01-01_12-01-00"):
                        make_clip(source, stamp, "front")
                    code, out, err = run_cli([
                        str(source), "-o", f"{root}/export.mp4", "--workdir", f"{root}/work", *times, *extra,
                    ])
                    self.assertEqual((code, out), (1, ""))
                    self.assertIn("ERROR: Could not parse datetime", err)
                    self.assertEqual([path.name for path in Path(root).iterdir()], ["clips"])

    def test_times_left_out_and_empty_answers_take_the_whole_recording(self):
        for extra in ([], ["--interactive"]):
            with self.subTest(extra), TemporaryDirectory() as root, patch("builtins.input", side_effect=[""] * 9):
                source, manifest = Path(root) / "clips", Path(root) / "plan.json"
                source.mkdir()
                for stamp in ("2026-01-01_12-00-00", "2026-01-01_12-01-00"):
                    make_clip(source, stamp, "front")
                code, _, err = run_cli([str(source), "--dry-run-json", str(manifest), *extra])
                self.assertEqual(code, 0, err)
                planned = json.loads(manifest.read_text(encoding="utf-8"))["range"]
                self.assertEqual(planned, {"start": "2026-01-01T12:00:00", "end": "2026-01-01T12:02:00"})


@unittest.skipIf(os.name == "nt", "the stand-in tools are shell scripts")
class ToolTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.root = Path(temp.__enter__())
        self.addCleanup(temp.cleanup)
        self.source = self.root / "clips"
        self.source.mkdir()

    def test_the_option_comes_before_the_variable_and_the_variable_before_the_path(self):
        tools = {
            place: [write_tool(self.root / place / name, "exit 0") for name in ("ffmpeg", "ffprobe")]
            for place in ("option", "variable", "path")
        }
        option, variable, path = tools["option"], tools["variable"], tools["path"]
        with patch.dict(os.environ, {
            "PATH": str(self.root / "path"), "TESCAM_FFMPEG": str(variable[0]), "TESCAM_FFPROBE": str(variable[1]),
        }):
            self.assertEqual(resolve_tools(str(option[0]), str(option[1])), tuple(option))
            self.assertEqual(resolve_tools(str(option[0]), None), (option[0], variable[1]))
            self.assertEqual(resolve_tools(None, None), tuple(variable))
            del os.environ["TESCAM_FFMPEG"]
            self.assertEqual(resolve_tools(None, None), (path[0], variable[1]))
            del os.environ["TESCAM_FFPROBE"]
            self.assertEqual(resolve_tools(None, None), tuple(path))
            path[1].chmod(0o644)  # no longer a program
            with self.assertRaisesRegex(ToolResolutionError, "Could not resolve ffprobe"):
                resolve_tools(None, None)

    def dry_run(self, back: str, *options: str):
        """A plan of front and back at 00:00 and back alone at 00:01, with real processes."""
        for stamp, camera in (("00-00", "front"), ("00-00", "back"), ("01-00", "back")):
            make_clip(self.source, f"2026-01-01_00-{stamp}", camera)
        ffmpeg = write_ffmpeg(self.root / "tools" / "ffmpeg")
        ffprobe = write_ffprobe(self.root / "tools" / "ffprobe", back)
        out, err = StringIO(), StringIO()
        with patch("tescam_cli.cli.MediaProbe", lambda **given: MediaProbe(ffprobe_timeout_seconds=1.0, **given)), \
             redirect_stdout(out), redirect_stderr(err):
            code = main([
                str(self.source), "--dry-run-json", "--ffmpeg", str(ffmpeg), "--ffprobe", str(ffprobe), *options,
            ])
        return code, out.getvalue(), err.getvalue()

    def test_a_clip_that_ffprobe_cannot_read_is_black_and_counts_as_a_minute_when_alone(self):
        for name, back in {
            "refused": "echo 'moov atom not found' >&2; exit 1",
            "broken answer": "echo '{\"streams\": [{'; exit 0",
        }.items():
            with self.subTest(name):
                code, out, err = self.dry_run(back)
                self.assertEqual(code, 0, err)
                manifest = json.loads(out)
                self.assertEqual(
                    [(item["duration"], item.get("duration_assumed", False)) for item in manifest["selection"]["clip_sets"]],
                    [(2.0, False), (60.0, True)],
                )
                self.assertEqual(
                    manifest["coverage"]["unreadable_clips"],
                    ["2026-01-01_00-00-00-back.mp4", "2026-01-01_00-01-00-back.mp4"],
                )
                black = [
                    (item["start"], item["end"]) for item in manifest["coverage"]["black_intervals"]
                    if (item["camera"], item["reason"]) == ("back", "unreadable")
                ]
                self.assertEqual(black, [(0.0, 62.0)])

    def test_no_answer_from_ffprobe_stops_the_run_and_does_not_make_the_clip_black(self):
        for name, back, message in (
            ("hangs", "exec sleep 30", "gave no answer in two attempts"),
            ("crashes", "echo 'library missing' >&2; exit 127", "library missing"),
        ):
            with self.subTest(name):
                code, out, err = self.dry_run(back, "--start", "2026-01-01 00:00:00", "--end", "2026-01-01 00:00:02")
                self.assertEqual((code, out), (1, ""))
                self.assertIn(message, err)
                self.assertIn("2026-01-01_00-00-00-back.mp4", err)

    def test_an_interrupt_ends_ffmpeg_and_leaves_the_files_as_they_were(self):
        make_clip(self.source, "2026-01-01_00-00-00", "front")
        output, note = self.root / "out.mp4", self.root / "pid"
        output.write_bytes(b"the previous movie")
        temporary = self.root / "temporary"
        temporary.mkdir()
        # Begins the part, says who it is, and then takes far too long.
        ffmpeg = write_ffmpeg(
            self.root / "tools" / "ffmpeg",
            f"for part; do :; done\necho begun > \"$part\"\necho $$ > '{note}.new'\nmv '{note}.new' '{note}'\nexec sleep 60",
        )
        ffprobe = write_ffprobe(self.root / "tools" / "ffprobe")
        run = subprocess.Popen(
            [sys.executable, str(REPO_ROOT / "tescam.py"), str(self.source), "-o", str(output),
             "--output-conflict", "overwrite", "--ffmpeg", str(ffmpeg), "--ffprobe", str(ffprobe)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env={**os.environ, "TMPDIR": str(temporary)},
            # A shell starts background jobs with interrupts switched off.
            preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
        )
        try:
            deadline = time.monotonic() + 20
            while not note.exists() and run.poll() is None and time.monotonic() < deadline:
                time.sleep(0.02)
            self.assertTrue(note.exists(), "the render did not start")
            child = int(note.read_text())
            begun = [path.read_text() for path in temporary.rglob("*.mp4")]
            run.send_signal(signal.SIGINT)
            _, err = run.communicate(timeout=20)
        finally:
            run.kill()
            run.communicate()
        self.assertEqual(begun, ["begun\n"])
        self.assertEqual(run.returncode, 130, err)
        with self.assertRaises(ProcessLookupError):
            os.kill(child, 0)
        self.assertEqual(err.splitlines()[0], "Interrupted.")
        self.assertIn("Status: interrupted; no output was published.", err)
        self.assertEqual(list(temporary.iterdir()), [])
        self.assertEqual(output.read_bytes(), b"the previous movie")
        self.assertEqual(
            sorted(path.name for path in self.root.iterdir()), ["clips", "out.mp4", "pid", "temporary", "tools"]
        )
        self.assertEqual([path.read_bytes() for path in self.source.iterdir()], [b"x"])


if __name__ == "__main__":
    unittest.main()
