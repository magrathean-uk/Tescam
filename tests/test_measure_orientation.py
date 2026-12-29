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

import make_orientation_samples as samples  # type: ignore[import-not-found]  # noqa: E402
import measure_orientation  # type: ignore[import-not-found]  # noqa: E402
import orientation_measure  # type: ignore[import-not-found]  # noqa: E402

PLAN = 'PLAN {"canvas":[480,270],"cells":{"front":[0,0,480,270]}}\n'


def grid(width: int, height: int, marked: bool = True) -> orientation_measure.Frame:
    """A grey picture with the marks of six 480x270 cells from its upper left corner."""
    pixels = bytearray(b"\x80" * (width * height * 3))
    for cell in range(6 if marked else 0):
        for _, x, y, w, h, rgb in samples.MARKS:
            left = (cell % 3) * 480 + x
            for row in range((cell // 3) * 270 + y, (cell // 3) * 270 + y + h):
                start = (row * width + left) * 3
                pixels[start:start + w * 3] = bytes(rgb) * w
    return orientation_measure.Frame(width, height, bytes(pixels))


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
                self.assertEqual(self.run_harness(composite, counts), ((480, 270), {"front": (0, 0, 480, 270)}))

    def test_another_path_or_no_answer_stops_the_measurement(self):
        for composite, counts in (
            ("metal", "metal_frames=0 cpu_frames=30"),
            ("metal", "metal_frames=29 cpu_frames=1"),
            ("cpu", "metal_frames=30 cpu_frames=0"),
            ("metal", ""),
        ):
            with self.subTest(composite=composite, counts=counts), self.assertRaises(SystemExit):
                self.run_harness(composite, counts)

    def test_a_picture_without_its_marks_fails(self):
        passed, text = self.marks(grid(1440, 540, marked=False))
        self.assertFalse(passed)
        self.assertNotIn("canvas", text)

    def marks(self, frame, canvas=measure_orientation.CLI_SIX_CANVAS):
        cells = {camera: ((i % 3) * 480, (i // 3) * 270, 480, 270) for i, camera in enumerate(measure_orientation.SIX)}
        output = io.StringIO()
        with mock.patch.object(measure_orientation.measure, "decode_frame", return_value=frame), \
                contextlib.redirect_stdout(output):
            return measure_orientation.marks_report("test", Path("/out/movie.mp4"), canvas, cells), output.getvalue()

    def test_a_picture_with_every_mark_passes_only_at_the_size_of_the_grid(self):
        passed, text = self.marks(grid(1440, 540))
        self.assertTrue(passed, text)
        self.assertNotIn("BAD", text)
        for width, height in ((1456, 540), (1440, 556)):   # 16 grey columns or rows beside the marks
            with self.subTest(width=width, height=height):
                passed, text = self.marks(grid(width, height))
                self.assertFalse(passed)
                self.assertIn(f"BAD canvas {width}x{height}, expected 1440x540", text)
                self.assertEqual(text.count("BAD"), 1, "the marks themselves are right")

    def test_a_picture_smaller_than_the_grid_fails_without_stopping_the_run(self):
        passed, text = self.marks(grid(1440, 500))
        self.assertFalse(passed)
        self.assertIn("not measured", text)
        cells = {c: ((i % 3) * 160, (i // 3) * 180, 160, 180) for i, c in enumerate(measure_orientation.PATCH)}
        small = orientation_measure.Frame(480, 344, b"\x80" * (480 * 344 * 3))
        output = io.StringIO()
        with mock.patch.object(measure_orientation.measure, "decode_frame", return_value=small), \
                mock.patch.object(measure_orientation.measure, "decode_yuv_planes",
                                  return_value=(480, 344, b"\x80" * (480 * 344 * 3 // 2))), \
                contextlib.redirect_stdout(output):
            self.assertFalse(measure_orientation.patch_report(
                "test", Path("/out/movie.mp4"), measure_orientation.CLI_PATCH_CANVAS, cells))
        self.assertIn("BAD canvas 480x344, expected 480x360", output.getvalue())

    def test_the_canvas_of_a_native_plan_counts(self):
        self.assertTrue(self.marks(grid(1440, 540), (1440.0, 540.0))[0])
        self.assertIn("expected 1920x540", self.marks(grid(1440, 540), (1920.0, 540.0))[1])

    def test_a_padded_patch_picture_fails(self):
        cells = {c: ((i % 3) * 160, (i // 3) * 180, 160, 180) for i, c in enumerate(measure_orientation.PATCH)}
        right = [((0, 0, 0), (0, 0, 0))]
        luma = [(level, y) for level, y in enumerate(measure_orientation.POLICY_Y)]
        for width, expected in ((480, True), (496, False)):
            frame = orientation_measure.Frame(width, 360, b"")
            with self.subTest(width=width), \
                    mock.patch.object(measure_orientation.measure, "decode_frame", return_value=frame), \
                    mock.patch.object(measure_orientation.measure, "decode_yuv_planes", return_value=(width, 360, b"")), \
                    mock.patch.object(measure_orientation.measure, "patch_values", return_value=right), \
                    mock.patch.object(measure_orientation.measure, "yuv_patch_values", return_value=luma), \
                    contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(measure_orientation.patch_report(
                    "test", Path("/out/movie.mp4"), measure_orientation.CLI_PATCH_CANVAS, cells), expected)


if __name__ == "__main__":
    unittest.main()
