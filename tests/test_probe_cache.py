from contextlib import redirect_stderr
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import os
import unittest
from unittest.mock import patch

from tescam_cli.ffmpeg_tools import MediaProbe
from tescam_cli.models import Dimensions
from tescam_cli.probe_cache import RunProbeCache
from tescam_cli.process_tools import LimitedProcessResult


class ProbeCacheTests(unittest.TestCase):
    def test_reuses_value_for_unchanged_file_and_operation(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            media = root / "clip.mp4"
            ffprobe = root / "ffprobe"
            media.write_bytes(b"a")
            ffprobe.write_bytes(b"x")
            calls = 0
            cache = RunProbeCache()

            def compute():
                nonlocal calls
                calls += 1
                return 12.5

            self.assertEqual(cache.get_or_compute(ffprobe, media, "duration", compute), 12.5)
            self.assertEqual(cache.get_or_compute(ffprobe, media, "duration", compute), 12.5)
            self.assertEqual(calls, 1)
            self.assertEqual(cache.size, 1)

    def test_invalidates_when_media_file_changes(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            media = root / "clip.mp4"
            ffprobe = root / "ffprobe"
            media.write_bytes(b"a")
            ffprobe.write_bytes(b"x")
            calls = 0
            cache = RunProbeCache()

            def compute():
                nonlocal calls
                calls += 1
                return calls

            self.assertEqual(cache.get_or_compute(ffprobe, media, "duration", compute), 1)
            media.write_bytes(b"changed")
            os.utime(media, None)
            self.assertEqual(cache.get_or_compute(ffprobe, media, "duration", compute), 2)
            self.assertEqual(calls, 2)

    def test_keeps_operations_separate(self):
        with TemporaryDirectory() as temp_dir:
            root = Path(temp_dir)
            media = root / "clip.mp4"
            ffprobe = root / "ffprobe"
            media.write_bytes(b"a")
            ffprobe.write_bytes(b"x")
            calls = 0
            cache = RunProbeCache()

            def compute():
                nonlocal calls
                calls += 1
                return calls

            self.assertEqual(cache.get_or_compute(ffprobe, media, "duration", compute), 1)
            self.assertEqual(cache.get_or_compute(ffprobe, media, "dimensions", compute), 2)
            self.assertEqual(calls, 2)


class ClipMetadataTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.clip = Path(temp.name) / "clip.mp4"
        self.clip.write_bytes(b"a")
        self.ffprobe = Path(temp.name) / "ffprobe"
        self.answer = {}
        self.exit_code = 0
        self.calls = 0
        patcher = patch("tescam_cli.ffmpeg_tools.run_limited_process", side_effect=self.run_ffprobe)
        patcher.start()
        self.addCleanup(patcher.stop)

    def run_ffprobe(self, args, **_options):
        self.calls += 1
        return LimitedProcessResult(tuple(args), self.exit_code, json.dumps(self.answer), "", False, False)

    @staticmethod
    def video(duration="60.0", **stream):
        values = {"codec_type": "video", "width": 1280, "height": 960, "avg_frame_rate": "36/1"}
        return {"format": {"duration": duration}, "streams": [{**values, **stream}]}

    def ask(self, probe):
        return (
            probe.duration(self.ffprobe, self.clip), probe.dimensions(self.ffprobe, self.clip),
            probe.fps_metadata(self.ffprobe, self.clip), probe.has_video_stream(self.ffprobe, self.clip),
        )

    def test_one_question_per_clip_until_the_clip_changes(self):
        self.answer = self.video()
        probe = MediaProbe()
        self.assertEqual(self.ask(probe), (60.0, Dimensions(1280, 960), 36.0, True))
        self.assertEqual(self.calls, 1)
        self.answer = self.video(duration="20.0")
        self.clip.write_bytes(b"longer")
        self.assertEqual(self.ask(probe)[0], 20.0)
        self.assertEqual(self.calls, 2)

    def test_a_refused_clip_is_asked_again(self):
        self.exit_code = 1
        probe = MediaProbe()
        self.assertEqual(self.ask(probe), (None, None, None, False))
        self.exit_code, self.answer = 0, self.video()
        self.assertEqual(self.ask(probe), (60.0, Dimensions(1280, 960), 36.0, True))

    def test_the_length_of_the_file_counts_only_with_a_video(self):
        sound_only = {"format": {"duration": "4.0"}, "streams": []}
        longer_sound = self.video(duration="4.0")
        longer_sound["streams"][0]["duration"] = "1.0"
        for name, answer, expected in (
            ("sound only", sound_only, (None, False)),
            ("a video without a length of its own", self.video(duration="4.0"), (4.0, True)),
            ("sound longer than the video", longer_sound, (1.0, True)),
            ("a video without a picture size", self.video(width=0, height=0), (None, False)),
        ):
            with self.subTest(name):
                self.answer = answer
                duration, _size, _rate, readable = self.ask(MediaProbe())
                self.assertEqual((duration, readable), expected)

    def test_a_length_or_shape_that_no_clip_has_is_left_out_with_a_warning(self):
        cases = {
            "a length of 8000000 s": (self.video(duration="8000000"), (None, Dimensions(1280, 960))),
            "a picture of 128000x960": (self.video(sample_aspect_ratio="100:1"), (60.0, None)),
        }
        for text, (answer, expected) in cases.items():
            with self.subTest(text):
                self.answer = answer
                stderr = StringIO()
                with redirect_stderr(stderr):
                    duration, size, rate, readable = self.ask(MediaProbe())
                self.assertEqual((duration, size), expected)
                self.assertEqual((rate, readable), (36.0, True))
                self.assertEqual(stderr.getvalue().count(text), 1)
                self.assertIn(str(self.clip), stderr.getvalue())


if __name__ == "__main__":
    unittest.main()
