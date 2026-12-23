"""Keeps a run that is meant to cover rendering from passing without its tools.

The rendering tests are skipped where FFmpeg is missing. ``TESCAM_REQUIRE_FFMPEG=1``
says that this run must include them.
"""
from __future__ import annotations

import os
import shutil
import subprocess
import unittest


class RequiredToolsTests(unittest.TestCase):
    @unittest.skipUnless(os.environ.get("TESCAM_REQUIRE_FFMPEG") == "1", "TESCAM_REQUIRE_FFMPEG=1 not set")
    def test_tools_of_the_rendering_tests_are_available(self):
        for tool in ("ffmpeg", "ffprobe"):
            self.assertIsNotNone(shutil.which(tool), f"{tool} is not on PATH, so the rendering tests are skipped")
        encoders = subprocess.run(
            ["ffmpeg", "-hide_banner", "-encoders"], check=True, capture_output=True, text=True,
        ).stdout
        for encoder in ("libx264", "libx265"):
            self.assertIn(encoder, encoders, f"ffmpeg has no {encoder}, so rendering tests are skipped or fail")


if __name__ == "__main__":
    unittest.main()
