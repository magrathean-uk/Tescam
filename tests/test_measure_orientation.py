"""The export measurement must not report a path that did not run, or pass a wrong picture."""
from __future__ import annotations

import contextlib
import io
import subprocess
import sys
import unittest
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "script"))

import measure_orientation  # type: ignore[import-not-found]  # noqa: E402
import orientation_measure  # type: ignore[import-not-found]  # noqa: E402

PLAN = 'PLAN {"canvas":[480,270],"cells":{"front":[0,0,480,270]}}\n'


class MeasureOrientationTests(unittest.TestCase):
    def run_harness(self, composite: str, counts: str):
        done = subprocess.CompletedProcess([], 0, stdout=PLAN + counts)
        with mock.patch.object(measure_orientation.subprocess, "run", return_value=done), \
                contextlib.redirect_stdout(io.StringIO()):
            return measure_orientation.run_harness(
                Path("/harness/export_harness"), Path("/clips"), {"front": "marks-rot90"},
                Path("/out/movie.mp4"), composite, "maxQualityHEVC",
            )

    def test_the_path_that_was_asked_for_gives_its_cells(self):
        for composite, counts in (("metal", "metal_frames=30 cpu_frames=0"), ("cpu", "metal_frames=0 cpu_frames=30")):
            with self.subTest(composite=composite):
                self.assertEqual(self.run_harness(composite, counts), {"front": (0, 0, 480, 270)})

    def test_another_path_or_no_answer_stops_the_measurement(self):
        for composite, counts in (
            ("metal", "metal_frames=0 cpu_frames=30"),
            ("metal", "metal_frames=29 cpu_frames=1"),
            ("cpu", "metal_frames=30 cpu_frames=0"),
            ("metal", ""),
        ):
            with self.subTest(composite=composite, counts=counts), self.assertRaises(SystemExit):
                self.run_harness(composite, counts)

    def test_the_harness_deletes_nothing(self):
        source = (REPO_ROOT / "script" / "export_harness" / "main.swift").read_text(encoding="utf-8")
        for call in ("removeItem", "replaceItem", "trashItem", "unlink("):
            self.assertNotIn(call, source)
        # The name is checked before the first use of the exporter.
        self.assertLess(source.index("guard !isTaken(out)"), source.index("NativeExportController()"))

    def test_a_picture_without_its_marks_fails(self):
        grey = orientation_measure.Frame(480, 270, b"\x80" * (480 * 270 * 3))
        cells = {camera: (0, 0, 480, 270) for camera in measure_orientation.SIX}
        with mock.patch.object(measure_orientation.measure, "decode_frame", return_value=grey), \
                contextlib.redirect_stdout(io.StringIO()):
            self.assertFalse(measure_orientation.marks_report("grey", Path("/out/movie.mp4"), cells))


if __name__ == "__main__":
    unittest.main()
