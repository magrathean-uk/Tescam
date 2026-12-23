"""Which camera, moment and picture the finished movie of the command line holds.

Every camera has a colour of its own and every frame a brightness of its own, so a
frame of the movie says where it came from. The command runs as a user starts it,
with the encoder it chooses itself.
"""
from __future__ import annotations

import contextlib
import io
import json
import shutil
import subprocess
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from tescam_cli.cli import main
from tescam_cli.ffmpeg_tools import _encoders_text, choose_encoder

HAVE_FFMPEG = bool(shutil.which("ffmpeg") and shutil.which("ffprobe"))

WIDTH, HEIGHT, FPS = 160, 120, 12
SET_SECONDS = 2
# Two clip sets that follow each other.
SETS = ("2026-01-01_00-00-00", "2026-01-01_00-00-02")
# U and V of each camera's picture.
COLOURS = {
    "front": (90, 90), "back": (90, 166), "left_repeater": (166, 90),
    "right_repeater": (166, 166), "left_pillar": (60, 128), "right_pillar": (196, 128),
}
# Column and row of each camera, from docs/architecture/domain-contract.md.
FOUR = {"front": (0, 0), "back": (1, 0), "left_repeater": (0, 1), "right_repeater": (1, 1)}
SIX = {
    "front": (0, 0), "back": (1, 0), "left_repeater": (2, 0),
    "right_repeater": (0, 1), "left_pillar": (1, 1), "right_pillar": (2, 1),
}


def brightness(frame: int) -> int:
    """``frame`` counts from the start of the first clip set."""
    return 40 + 4 * frame


def write_clip(path: Path, first_frame: int, colour) -> None:
    u, v = colour
    chroma = bytes([u]) * (WIDTH * HEIGHT // 4) + bytes([v]) * (WIDTH * HEIGHT // 4)
    pictures = b"".join(
        bytes([brightness(first_frame + index)]) * (WIDTH * HEIGHT) + chroma for index in range(FPS * SET_SECONDS)
    )
    subprocess.run(
        ["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "rawvideo", "-pix_fmt", "yuv420p",
         "-s", f"{WIDTH}x{HEIGHT}", "-r", str(FPS), "-i", "pipe:0",
         "-c:v", "libx264", "-preset", "ultrafast", "-qp", "0", str(path)],
        input=pictures, check=True,
    )


@unittest.skipUnless(HAVE_FFMPEG, "ffmpeg/ffprobe required")
class RenderedMovieTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        temp = TemporaryDirectory()
        cls.addClassCleanup(temp.cleanup)
        cls.root = Path(temp.name).resolve()
        cls.sources = {}
        for name, grid in (("four", FOUR), ("six", SIX)):
            cls.sources[name] = cls.root / name
            cls.sources[name].mkdir()
        for index, stamp in enumerate(SETS):
            for camera, colour in COLOURS.items():
                clip = cls.sources["six"] / f"{stamp}-{camera}.mp4"
                write_clip(clip, index * FPS * SET_SECONDS, colour)
                if camera in FOUR:
                    shutil.copy(clip, cls.sources["four"] / clip.name)

    def render(self, source: str, name: str, *options: str) -> Path:
        """One second on each side of the join: the range starts inside the first clip set."""
        output = self.root / f"{name}.mp4"
        log = io.StringIO()
        with contextlib.redirect_stdout(log), contextlib.redirect_stderr(log):
            code = main([
                str(self.sources[source]), "-o", str(output),
                "--start", "2026-01-01 00:00:01", "--end", "2026-01-01 00:00:03", *options,
            ])
        self.assertEqual(code, 0, log.getvalue())
        self.assertNotIn("Warning", log.getvalue())
        return output

    def assert_pictures(self, movie: Path, grid, tolerance: int) -> None:
        """Every cell of every frame shows its camera at its moment."""
        columns, rows = (max(place[axis] for place in grid.values()) + 1 for axis in (0, 1))
        width, height = columns * WIDTH, rows * HEIGHT
        pixels = subprocess.run(
            ["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(movie),
             "-f", "rawvideo", "-pix_fmt", "yuv420p", "pipe:1"],
            check=True, capture_output=True,
        ).stdout
        size = width * height * 3 // 2
        self.assertEqual(len(pixels), 2 * FPS * size, "two seconds of frames")
        for index in range(2 * FPS):
            picture = pixels[index * size: (index + 1) * size]
            for camera, (column, row) in grid.items():
                x, y = column * WIDTH + WIDTH // 2, row * HEIGHT + HEIGHT // 2
                chroma = width * height + (y // 2) * (width // 2) + x // 2
                shown = (picture[y * width + x], picture[chroma], picture[chroma + width * height // 4])
                expected = (brightness(FPS + index), *COLOURS[camera])
                for value, wanted in zip(shown, expected):
                    self.assertAlmostEqual(
                        value, wanted, delta=tolerance, msg=f"{camera} in frame {index}: {shown}, not {expected}"
                    )

    def assert_stream(self, movie: Path, size) -> None:
        probed = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries",
             "stream=codec_name,codec_tag_string,pix_fmt,width,height:format=duration", "-of", "json", str(movie)],
            check=True, capture_output=True, text=True,
        )
        payload = json.loads(probed.stdout)
        self.assertEqual(payload["streams"], [{
            "codec_name": "hevc", "codec_tag_string": "hvc1", "pix_fmt": "yuv420p", "width": size[0], "height": size[1],
        }])
        self.assertAlmostEqual(float(payload["format"]["duration"]), 2.0, delta=0.05)

    def test_each_cell_shows_its_own_camera_at_the_right_moment(self):
        for name, grid in (("four", FOUR), ("six", SIX)):
            with self.subTest(name):
                movie = self.render(name, f"grid-{name}", "--mode", "lossless", "--x265-preset", "ultrafast")
                self.assert_pictures(movie, grid, tolerance=1)

    def test_every_mode_makes_a_joined_movie_with_the_right_pictures(self):
        size = (2 * WIDTH, 2 * HEIGHT)
        # Without --mode and --x265-preset: the export that most people start.
        movie = self.render("four", "default")
        self.assert_stream(movie, size)
        self.assert_pictures(movie, FOUR, tolerance=2)
        ffmpeg = Path(shutil.which("ffmpeg"))
        software_only = "\n".join(
            line for line in _encoders_text(str(ffmpeg), None).splitlines() if "videotoolbox" not in line
        )
        for mode, tolerance in (("lossless", 1), ("quality", 2), ("review", 8), ("share", 8)):
            options = ("--mode", mode, "--x265-preset", "ultrafast")
            with self.subTest(mode):
                movie = self.render("four", mode, *options)
                self.assert_stream(movie, size)
                self.assert_pictures(movie, FOUR, tolerance)
            if choose_encoder(ffmpeg, mode, "ultrafast", canvas=size).encoder_name == "libx265":
                continue
            with self.subTest(mode, encoder="libx265"), \
                 patch("tescam_cli.ffmpeg_tools._encoders_text", return_value=software_only):
                movie = self.render("four", f"{mode}-software", *options)
                self.assert_stream(movie, size)
                self.assert_pictures(movie, FOUR, tolerance)


if __name__ == "__main__":
    unittest.main()
