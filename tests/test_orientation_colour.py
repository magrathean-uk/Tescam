"""Orientation, pixel aspect and colour of the CLI output (#36).

The synthetic clips come from ``script/make_orientation_samples.py``: every
``marks-*`` clip displays the same asymmetric corner-mark picture once its
rotation, mirror or pixel-aspect metadata is applied exactly once. The CLI is
measured on its own: nothing here says anything about the native export.
"""
from __future__ import annotations

import contextlib
import io
import shutil
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

REPO_ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(REPO_ROOT / "script"))

import make_orientation_samples as samples  # noqa: E402
import orientation_measure as measure  # noqa: E402
from tescam_cli.ffmpeg_tools import presentation_dimensions, probe_dimensions  # noqa: E402

HAVE_TOOLS = bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))


def _have_x265() -> bool:
    if not HAVE_TOOLS:
        return False
    out = subprocess.run(["ffmpeg", "-hide_banner", "-encoders"], capture_output=True, text=True).stdout
    return "libx265" in out


class PresentationDimensionsTests(unittest.TestCase):
    def test_shared_fixture(self):
        import json

        fixture = json.loads((REPO_ROOT / "fixtures" / "domain" / "presentation_size.json").read_text())
        self.assertGreaterEqual(len(fixture["cases"]), 8)
        for case in fixture["cases"]:
            dims = presentation_dimensions(case["stored"][0], case["stored"][1], case["rotation"], case["sar"])
            self.assertEqual([dims.width, dims.height], case["shown"], case["name"])

    def test_quarter_turns_swap_and_mirroring_does_not(self):
        for rotation in (90, -90, 270, -270):
            self.assertEqual(presentation_dimensions(480, 270, rotation).to_size(), "270x480", rotation)
        for rotation in (0, 180, -180, None):
            self.assertEqual(presentation_dimensions(480, 270, rotation).to_size(), "480x270", rotation)

    def test_only_an_angle_that_ffmpeg_takes_for_a_quarter_turn_swaps_the_sides(self):
        for rotation in (89.5, 90, 90.4, -89.5, -90, 269.6, 270, -270):
            self.assertEqual(presentation_dimensions(480, 270, rotation).to_size(), "270x480", rotation)
        for rotation in (45, 50, 80, 89.4, 90.6, -90.6, 130, -130, 225, 0.5, 179.5, float("nan"), float("inf")):
            self.assertEqual(presentation_dimensions(480, 270, rotation).to_size(), "480x270", rotation)

    @unittest.skipUnless(HAVE_TOOLS, "ffmpeg/ffprobe required")
    def test_the_probed_size_is_the_size_ffmpeg_decodes_at_any_angle(self):
        with TemporaryDirectory() as temp:
            plain = Path(temp) / "plain.mp4"
            subprocess.run(
                ["ffmpeg", "-hide_banner", "-loglevel", "error", "-f", "lavfi", "-i", "testsrc2=size=160x90:rate=10:duration=0.3",
                 "-c:v", "libx264", "-pix_fmt", "yuv420p", str(plain)], check=True,
            )
            for angle in (
                "0", "50", "89.2", "89.6", "89.9", "-89.9", "90", "90.4", "90.8", "135", "180.4", "269.8", "270", "270.1",
            ):
                with self.subTest(angle):
                    turned = Path(temp) / f"turned-{angle}.mp4"
                    subprocess.run(
                        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-display_rotation:v:0", angle, "-i", str(plain),
                         "-c", "copy", str(turned)], check=True,
                    )
                    picture = subprocess.run(
                        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(turned), "-frames:v", "1",
                         "-f", "image2pipe", "-c:v", "png", "pipe:1"], check=True, capture_output=True,
                    ).stdout
                    width, height = (int.from_bytes(picture[start:start + 4], "big") for start in (16, 20))
                    shown = probe_dimensions(Path(shutil.which("ffprobe")), turned)
                    self.assertEqual((shown.width, shown.height), (width, height))

    def test_sample_aspect_ratio_makes_pixels_square_before_rotation(self):
        self.assertEqual(presentation_dimensions(240, 270, None, "2:1").to_size(), "480x270")
        self.assertEqual(presentation_dimensions(480, 135, None, "1:2").to_size(), "480x270")
        self.assertEqual(presentation_dimensions(240, 270, 90, "2:1").to_size(), "270x480")

    def test_unusable_sample_aspect_ratios_change_nothing(self):
        for value in (None, "0:1", "1:1", "N/A", "", "x:y", "-1:2"):
            self.assertEqual(presentation_dimensions(480, 270, None, value).to_size(), "480x270", value)


@unittest.skipUnless(HAVE_TOOLS, "ffmpeg/ffprobe required")
class OrientationColourCliTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls._temp = TemporaryDirectory()
        cls.root = Path(cls._temp.name)
        cls.clips = cls.root / "clips"
        with contextlib.redirect_stdout(io.StringIO()):
            assert samples.main(["make", str(cls.clips)]) == 0

    @classmethod
    def tearDownClass(cls):
        cls._temp.cleanup()

    def test_probe_reports_the_displayed_size(self):
        ffprobe = Path(shutil.which("ffprobe"))
        expected = {
            "upright": "480x270", "rot90": "480x270", "rot180": "480x270", "rot270": "480x270",
            "mirror": "480x270", "rot90-mirror": "480x270", "anamorphic": "480x270",
            "portrait-rot90": "270x480", "portrait-rot270": "270x480",
        }
        for name, size in expected.items():
            dims = probe_dimensions(ffprobe, self.clips / f"marks-{name}.mp4")
            self.assertIsNotNone(dims, name)
            self.assertEqual(dims.to_size(), size, name)

    def _render(self, source_files, profile, name):
        source = self.root / f"src-{name}"
        source.mkdir()
        for camera, clip in source_files.items():
            shutil.copy(self.clips / clip, source / f"2026-01-01_00-00-00-{camera}.mp4")
        output = self.root / f"{name}.mp4"
        subprocess.run(
            [sys.executable, str(REPO_ROOT / "tescam.py"), str(source), "--output", str(output),
             "--start", "2026-01-01 00:00:00", "--end", "2026-01-01 00:00:01", "--mode", "lossless",
             "--profile", profile, "--loglevel", "error"],
            stdout=subprocess.DEVNULL,
            check=True,
        )
        return output

    @unittest.skipUnless(_have_x265(), "libx265 required")
    def test_six_cameras_keep_marks_upright_in_cells_sized_for_the_displayed_picture(self):
        files = {
            "front": "marks-rot90.mp4", "back": "marks-rot180.mp4", "left": "marks-mirror.mp4",
            "right": "marks-rot90-mirror.mp4", "left_pillar": "marks-upright.mp4", "right_pillar": "marks-rot270.mp4",
        }
        output = self._render(files, "sixcam", "six")
        width, height = measure.probe_size(output)
        # Cells are the displayed 480x270, not the stored 270x480 of the rotated clips.
        self.assertEqual((width, height), (1440, 540))
        frame = measure.decode_frame(output, 0.3)
        for index, camera in enumerate(["front", "back", "left", "right", "left_pillar", "right_pillar"]):
            cell = ((index % 3) * 480, (index // 3) * 270, 480, 270)
            results = measure.measure_marks(frame, cell)
            self.assertTrue(all(r.ok(4) for r in results), f"{camera}\n{measure.report(results)}")

    @unittest.skipUnless(_have_x265(), "libx265 required")
    def test_anamorphic_clip_is_widened_not_squeezed(self):
        output = self._render({"front": "marks-anamorphic.mp4", "back": "marks-upright.mp4"}, "legacy4", "sar")
        frame = measure.decode_frame(output, 0.3)
        self.assertEqual((frame.width, frame.height), (960, 540))
        for cell in ((0, 0, 480, 270), (480, 0, 480, 270)):
            results = measure.measure_marks(frame, cell)
            self.assertTrue(all(r.ok(4) for r in results), measure.report(results))

    @unittest.skipUnless(_have_x265(), "libx265 required")
    def test_output_is_labelled_bt709_limited_and_values_follow_the_policy(self):
        files = {"front": "patch-709-tv.mp4", "back": "patch-601-tv.mp4", "left": "patch-709-pc.mp4", "right": "patch-untagged.mp4"}
        output = self._render(files, "sixcam", "patch")
        probe = subprocess.run(
            ["ffprobe", "-v", "error", "-select_streams", "v:0", "-show_entries",
             "stream=pix_fmt,color_space,color_range,color_transfer,color_primaries", "-of", "default=nw=1", str(output)],
            capture_output=True, text=True, check=True,
        ).stdout
        for line in ("pix_fmt=yuv420p", "color_space=bt709", "color_range=tv", "color_transfer=bt709", "color_primaries=bt709"):
            self.assertIn(line, probe)
        frame = measure.decode_frame(output, 0.3)
        # Each source, whatever its matrix or range, decodes to the same RGB it was made from.
        # Hosted FFmpeg 8.0.1 is off by 7 for BT.601 magenta, so saturated colours may
        # differ by 8 and greys by 6. A wrong matrix would be off by about 40.
        for index, name in enumerate(files):
            cell = ((index % 3) * 160, (index // 3) * 180, 160, 180)
            with self.subTest(clip=name):
                for colours, limit in ((False, 6), (True, 8)):
                    for expected, got in measure.patch_values(frame, cell, colours):
                        self.assertLessEqual(max(abs(a - b) for a, b in zip(expected, got)), limit, f"{name} {expected} -> {got}")


if __name__ == "__main__":
    unittest.main()
