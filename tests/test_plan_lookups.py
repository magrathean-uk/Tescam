"""Large plans keep the order and names of the original clips."""
from datetime import datetime
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from tescam_cli.domain_contract import selected_sets_manifest
from tescam_cli.layouts import build_camera_layout_plan
from tescam_cli.models import Camera, ClipSet, SelectedSet
from tescam_cli.plan_report import camera_coverage


class LargePlanTests(unittest.TestCase):
    def test_unreadable_clips_count_once_per_set_in_layout_order(self):
        class Many(list):
            def __contains__(self, path):
                raise AssertionError("the unreadable list was searched once per clip")

        with TemporaryDirectory() as folder:
            files = {camera: Path(folder) / camera.value for camera in
                     (Camera.LEFT, Camera.LEFT_REPEATER, Camera.BACK, Camera.FRONT)}
            for path in files.values():
                path.touch()
            layout = build_camera_layout_plan("legacy4", set(files), {})
            clip = ClipSet("t", datetime(2026, 1, 1), files)
            selections = [SelectedSet(clip, 60, start, start + 10) for start in (0, 30)]
            unreadable = [files[Camera.BACK], files[Camera.LEFT], files[Camera.FRONT]]
            for paths in (unreadable, Many(unreadable * 100)):
                result = camera_coverage(selections, layout, paths)
                self.assertEqual(result.included, [(Camera.LEFT_REPEATER, 2)])
                self.assertEqual(result.unreadable, [(Camera.FRONT, 2), (Camera.BACK, 2)])
                self.assertEqual(result.missing, [Camera.RIGHT_REPEATER])
                self.assertEqual(result.hidden, [Camera.LEFT])

    def test_a_manifest_resolves_the_folder_once_but_each_clip_separately(self):
        with TemporaryDirectory() as folder:
            root = Path(folder).resolve() / "clips"
            root.mkdir()
            outside = root.parent / "outside.mp4"
            files = {Camera.FRONT: root / "sub" / ".." / "a.mp4", Camera.BACK: outside}
            clip = ClipSet("t", datetime(2026, 1, 1), files)
            selections = [SelectedSet(clip, 60, start, start + 10) for start in (0, 30)]
            resolve, calls = Path.resolve, []

            def counted(path, *args, **kwargs):
                calls.append(path)
                return resolve(path, *args, **kwargs)

            with patch.object(Path, "resolve", counted):
                result = selected_sets_manifest(selections, root)
            self.assertEqual(calls.count(root), 1)
            self.assertEqual([item["files"] for item in result["clip_sets"]],
                             [{"front": "a.mp4", "back": outside.as_posix()}] * 2)
