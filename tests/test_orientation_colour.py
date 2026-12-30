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
        for rotation in (0, 180, -180, None, float("inf"), float("nan")):
            self.assertEqual(presentation_dimensions(480, 270, rotation).to_size(), "480x270", rotation)

    def test_unusable_sample_aspect_ratios_change_nothing(self):
        for value in (None, "0:1", "1:1", "N/A", "", "x:y", "-1:2", "inf:1", "1:nan"):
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

        # ffprobe truncates the angle in the rotation field. Use real matrices.
        turned = self.clips / "angled.mp4"
        for angles, size in [
            ((45, 135), "530x530"), ((50,), "515x541"), ((89.2, 90.8), "277x484"),
            ((89.5, -89.5), "274x482"), ((89.6, 90.4), "273x482"),
            ((89.9, -89.9, 270.1), "271x480"), ((180.4,), "482x273"), ((269.8,), "272x481"),
        ]:
            for angle in angles:
                samples._run(["-display_rotation:v:0", str(angle), "-i", str(self.clips / "marks-upright.mp4"),
                              "-c", "copy", str(turned)])
                with self.subTest(angle=angle):
                    self.assertEqual(probe_dimensions(ffprobe, turned).to_size(), size)

    @unittest.skipUnless(_have_x265(), "libx265 required")
    def test_an_oblique_picture_keeps_all_four_marks_and_its_mirror(self):
        for name, flags in (("left", []), ("right", ["-display_hflip:v:0"])):
            samples._run(["-display_rotation:v:0", "45", *flags, "-i", str(self.clips / "marks-upright.mp4"),
                          "-c", "copy", str(self.clips / f"{name}.mp4")])
        output = self._render({"front": "left.mp4", "back": "right.mp4"}, "legacy4", "oblique")
        frame = measure.decode_frame(output, 0.3)
        self.assertEqual((frame.width, frame.height), (1060, 1060))
        centres = [(35, 332), (339, 14), (194, 513), (513, 202)]
        for (x, y), mark in zip(centres, samples.MARKS):
            for column in (x, frame.width - 1 - x):
                actual = frame.pixel(column, y)
                self.assertLess(max(abs(a - b) for a, b in zip(actual, mark[-1])), 40, (mark[0], column, y, actual))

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

    def _make_odd(self, name, source, stored, pixel_shape, turn="upright", matrix="bt709"):
        """A clip of ``source`` whose pixel shape makes its displayed width or height odd.

        ``stored`` is the size in the file, before the turn that the clip's metadata asks for.
        """
        turned, display_args = samples.ORIENTATIONS[turn]
        plain = self.clips / f"_{name}.mp4"
        width, height = stored
        samples._run([
            "-f", "lavfi", "-i", source,
            "-vf", f"{turned},format=rgb24,scale={width}:{height},setsar={pixel_shape},"
                   f"scale=out_color_matrix={matrix}:out_range=tv,format=yuv420p",
            "-pix_fmt", "yuv420p", *samples._encode_flags(matrix, False), str(plain),
        ])
        samples._run([*display_args, "-i", str(plain), "-c", "copy", str(self.clips / f"{name}.mp4")])
        plain.unlink()
        return f"{name}.mp4"

    def _assert_black(self, frame, cell):
        x, y, width, height = cell
        for column in (x + 2, x + width // 2, x + width - 3):
            for row in (y + 2, y + height // 2, y + height - 3):
                self.assertLessEqual(max(frame.pixel(column, row)), 4, (column, row))

    @unittest.skipUnless(_have_x265(), "libx265 required")
    def test_six_cameras_of_odd_displayed_sizes_render_in_even_cells(self):
        marks = samples.marks_source(2)
        clips = {  # camera: (stored size, pixel shape, turn, displayed size)
            "front": ((136, 322), "4/3", "rot90", (322, 181)),
            "back": ((242, 180), "4/3", "mirror", (323, 180)),
            "left": ((322, 136), "3/4", "rot180", (322, 181)),
            "right": ((136, 322), "4/3", "rot90-mirror", (322, 181)),
            "right_pillar": ((180, 242), "3/4", "rot270", (323, 180)),
        }
        files = {}
        for camera, (stored, shape, turn, shown) in clips.items():
            files[camera] = self._make_odd(f"odd-{turn}", marks, stored, shape, turn)
            size = probe_dimensions(Path(shutil.which("ffprobe")), self.clips / files[camera])
            self.assertEqual((size.width, size.height), shown, camera)
        output = self._render(files, "sixcam", "odd-six")
        # The largest displayed size is 323x181.
        self.assertEqual(measure.probe_size(output), (3 * 324, 2 * 182))
        frame = measure.decode_frame(output, 0.3)
        for index, camera in enumerate(["front", "back", "left", "right", "left_pillar", "right_pillar"]):
            cell = ((index % 3) * 324, (index // 3) * 182, 324, 182)
            with self.subTest(camera=camera):
                if camera == "left_pillar":
                    self._assert_black(frame, cell)
                    continue
                results = measure.measure_marks(frame, measure.fit_rect(cell, *clips[camera][3]))
                self.assertTrue(all(r.ok(4) for r in results), measure.report(results))

    @unittest.skipUnless(_have_x265(), "libx265 required")
    def test_four_cameras_of_odd_displayed_sizes_keep_order_shape_and_colour(self):
        marks = samples.marks_source(2)
        files = {
            "front": self._make_odd("odd-tall", marks, (322, 136), "3/4"),  # shown as 322x181
            "back": self._make_odd("odd-patch", samples.patch_source(2), (122, 180), "4/3", matrix="smpte170m"),  # 163x180
            "left_repeater": self._make_odd("odd-wide", marks, (202, 114), "4/3"),  # 269x114
        }
        output = self._render(files, "legacy4", "odd-four")
        # The missing Right Repeater takes the largest known size, 322x181.
        self.assertEqual(measure.probe_size(output), (322 + 322, 182 + 182))
        frame = measure.decode_frame(output, 0.3)
        for cell, shown in (((0, 0, 322, 182), (322, 181)), ((0, 182, 322, 182), (269, 114))):
            results = measure.measure_marks(frame, measure.fit_rect(cell, *shown))
            self.assertTrue(all(r.ok(4) for r in results), measure.report(results))
        patch = measure.fit_rect((322, 0, 322, 182), 163, 180)
        for colours, limit in ((False, 6), (True, 8)):
            for expected, got in measure.patch_values(frame, patch, colours):
                self.assertLessEqual(max(abs(a - b) for a, b in zip(expected, got)), limit, f"{expected} -> {got}")
        self._assert_black(frame, (322, 182, 322, 182))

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
