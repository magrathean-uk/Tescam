"""ffprobe calls run side by side, and each answer stays with its clip.

Nothing here is timed. The jobs wait for each other: a round ends only when as
many calls as there are workers have begun, and then its last call answers
first. Work that runs one call at a time never fills a round and fails, and an
answer that is matched to a clip by the order of arrival goes to the wrong one.
"""
from __future__ import annotations

import os
import threading
import unittest
from datetime import datetime, timedelta
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from tescam_cli.composer import (
    _PROBE_MAX_WORKERS_DEFAULT,
    _concurrent_probe,
    _probe_max_workers,
    collect_clip_readability,
    probe_dimensions_for_selection,
    select_clip_sets,
)
from tescam_cli.models import Camera, ClipSet, Dimensions, SelectedSet


_STUB_FFPROBE = Path("/usr/bin/ffprobe")
_WORKERS = 4
_START = datetime(2026, 6, 1)
# Only a failing test waits this long.
_PATIENCE_SECONDS = 10


class _Rounds:
    """Lets ``count`` numbered calls answer in rounds of ``workers``, the last of a round first."""

    def __init__(self, count: int, workers: int) -> None:
        self.workers = workers
        self.begun = threading.Barrier(workers)
        self.answered = [threading.Event() for _ in range(count)]
        self.order: list[int] = []

    def wait(self, index: int) -> None:
        self.begun.wait(_PATIENCE_SECONDS)
        if (index + 1) % self.workers and not self.answered[index + 1].wait(_PATIENCE_SECONDS):
            raise AssertionError(f"call {index + 1} never answered")
        self.order.append(index)
        self.answered[index].set()


class _RoundsProbe:
    """Gives each clip the answer listed for it and notes which clips were asked for."""

    def __init__(self, answers: dict, workers: int) -> None:
        self.answers = answers
        self.numbers = {path: index for index, path in enumerate(answers)}
        self.rounds = _Rounds(len(answers), workers)
        self.asked: list[Path] = []
        self.threads: list[int] = []

    def _answer(self, _ffprobe, media_path):
        self.asked.append(media_path)
        self.threads.append(threading.get_ident())
        self.rounds.wait(self.numbers[media_path])
        return self.answers[media_path]

    duration = dimensions = has_video_stream = _answer


def _clip_set(root: Path, minute: int, cameras) -> ClipSet:
    start = _START + timedelta(minutes=minute)
    files = {camera: root / f"set{minute}-{camera.value}.mp4" for camera in cameras}
    for path in files.values():
        path.write_bytes(b"fixture")
    return ClipSet(timestamp=f"{start:%Y-%m-%d_%H-%M-%S}", start_time=start, files=files)


def _whole(clip_set: ClipSet) -> SelectedSet:
    return SelectedSet(clip_set=clip_set, duration=60.0, trim_start=0.0, trim_end=60.0)


class ConcurrentProbeHelperTests(unittest.TestCase):
    def test_default_is_four_workers(self):
        self.assertEqual(_PROBE_MAX_WORKERS_DEFAULT, 4)

    def run_jobs(self, workers: int):
        """Eight jobs; returns the results, the order of the answers and the threads used."""
        rounds, threads = _Rounds(8, workers), []

        def job(index):
            threads.append(threading.get_ident())
            rounds.wait(index)
            return f"answer {index}"

        jobs = [(f"job {index}", (lambda i=index: job(i))) for index in range(8)]
        return _concurrent_probe(jobs, max_workers=workers), rounds.order, threads

    def test_jobs_run_in_parallel_and_keep_their_own_results(self):
        results, order, threads = self.run_jobs(_WORKERS)
        self.assertEqual(list(results.items()), [(f"job {index}", f"answer {index}") for index in range(8)])
        self.assertEqual(order, [3, 2, 1, 0, 7, 6, 5, 4])
        self.assertEqual(len(threads), 8)
        self.assertEqual(len(set(threads)), _WORKERS)

    def test_max_workers_one_runs_serially(self):
        results, order, threads = self.run_jobs(1)
        self.assertEqual(list(results.items()), [(f"job {index}", f"answer {index}") for index in range(8)])
        self.assertEqual(order, list(range(8)))
        self.assertEqual(threads, [threading.get_ident()] * 8)

    def test_empty_jobs_returns_empty_dict(self):
        self.assertEqual(_concurrent_probe([]), {})


class CallersProbeInParallelTests(unittest.TestCase):
    """The callers take the number of workers from the environment, so each run sets it."""

    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def check(self, answers, call, expected):
        """``call`` asks once for every clip and gives ``expected``, in parallel as in series."""
        for workers in (1, _WORKERS):
            with self.subTest(workers=workers), patch.dict(os.environ, {"TESCAM_PROBE_JOBS": str(workers)}):
                probe = _RoundsProbe(answers, workers)
                self.assertEqual(call(probe), expected)
                self.assertCountEqual(probe.asked, answers)
                if workers == 1:
                    self.assertEqual(set(probe.threads), {threading.get_ident()})
                else:
                    self.assertEqual(len(set(probe.threads)), workers)

    def test_readability_of_each_clip(self):
        sets = [_clip_set(self.root, minute, (Camera.FRONT, Camera.BACK)) for minute in range(4)]
        paths = [path for clip_set in sets for path in clip_set.files.values()]
        answers = {path: index not in (0, 5, 6) for index, path in enumerate(paths)}
        self.check(
            answers,
            lambda probe: list(collect_clip_readability(_STUB_FFPROBE, map(_whole, sets), media_probe=probe).items()),
            list(answers.items()),
        )

    def test_dimensions_of_each_camera(self):
        cameras = (Camera.FRONT, Camera.BACK, Camera.LEFT_REPEATER, Camera.RIGHT_REPEATER)
        clip_set = _clip_set(self.root, 0, cameras)
        sizes = {camera: Dimensions(1280 + 16 * index, 960 + 8 * index) for index, camera in enumerate(cameras)}
        self.check(
            {clip_set.files[camera]: size for camera, size in sizes.items()},
            lambda probe: list(
                probe_dimensions_for_selection(_STUB_FFPROBE, [_whole(clip_set)], media_probe=probe).items()
            ),
            list(sizes.items()),
        )

    def test_duration_of_each_clip_set(self):
        sets = [_clip_set(self.root, minute, (Camera.FRONT,)) for minute in range(8)]
        answers = {clip_set.files[Camera.FRONT]: 50.0 + index for index, clip_set in enumerate(sets)}
        self.check(
            answers,
            lambda probe: [
                (item.clip_set, item.duration, item.trim_start, item.trim_end, item.duration_assumed)
                for item in select_clip_sets(
                    sets, _START, _START + timedelta(hours=1), _STUB_FFPROBE, media_probe=probe
                )
            ],
            [(clip_set, length, 0.0, length, False) for clip_set, length in zip(sets, answers.values())],
        )


class EnvOverrideTests(unittest.TestCase):
    def test_env_var_caps_worker_count(self):
        with patch.dict(os.environ):
            os.environ.pop("TESCAM_PROBE_JOBS", None)
            self.assertEqual(_probe_max_workers(), _PROBE_MAX_WORKERS_DEFAULT)
            os.environ["TESCAM_PROBE_JOBS"] = "1"
            self.assertEqual(_probe_max_workers(), 1)
            os.environ["TESCAM_PROBE_JOBS"] = "16"
            self.assertEqual(_probe_max_workers(), 16)
            os.environ["TESCAM_PROBE_JOBS"] = "garbage"
            self.assertEqual(_probe_max_workers(), _PROBE_MAX_WORKERS_DEFAULT)
            os.environ["TESCAM_PROBE_JOBS"] = "0"
            self.assertEqual(_probe_max_workers(), _PROBE_MAX_WORKERS_DEFAULT)


if __name__ == "__main__":
    unittest.main()
