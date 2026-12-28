"""The plan's repeated lookups: camera coverage and file names in the manifest (#244)."""
from datetime import datetime, timedelta
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from tescam_cli.domain_contract import ManifestRoot, manifest_json, path_for_manifest, scan_manifest, selected_sets_manifest
from tescam_cli.layouts import build_camera_layout_plan
from tescam_cli.models import Camera, ClipSet, Dimensions, SelectedSet
from tescam_cli.plan_report import FEW_UNREADABLE_CLIPS, camera_coverage
from tescam_cli.scanner import scan_source
from tests.test_cli_plan_output import make_clip, run_cli
from tests.test_cli import FakeMediaProbe


def selected(files_by_minute):
    start = datetime(2026, 1, 1)
    sets = []
    for minute, files in enumerate(files_by_minute):
        when = start + timedelta(minutes=minute)
        sets.append(SelectedSet(ClipSet(when.strftime("%Y-%m-%d_%H-%M-%S"), when, files), 60.0, 0.0, 60.0))
    return sets


class ListedOnce(list):
    """A list that may be read through, but not searched for one clip after another."""

    def __contains__(self, _item):
        raise AssertionError("the unreadable clips were searched once per file")


class CameraCoverageTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        cameras = {Camera.FRONT, Camera.BACK, Camera.LEFT_REPEATER, Camera.LEFT}
        self.layout = build_camera_layout_plan("legacy4", cameras, {camera: Dimensions(1280, 960) for camera in cameras})
        self.sets = selected(
            {camera: self.clip(minute, camera) for camera in (Camera.LEFT, Camera.LEFT_REPEATER, Camera.BACK, Camera.FRONT)}
            for minute in range(3)
        )

    def clip(self, minute, camera):
        path = self.root / f"{minute}-{camera.value}.mp4"
        path.write_bytes(b"x")
        return path

    def coverage(self, unreadable=(), sets=None):
        result = camera_coverage(self.sets if sets is None else sets, self.layout, unreadable)
        return result.included, result.unreadable, result.missing, result.hidden, result.set_count

    def test_no_clip_is_unreadable(self):
        everything = [(Camera.FRONT, 3), (Camera.BACK, 3), (Camera.LEFT_REPEATER, 3)]
        for none in ((), [], set()):
            with self.subTest(type(none).__name__):
                self.assertEqual(self.coverage(none), (everything, [], [Camera.RIGHT_REPEATER], [Camera.LEFT], 3))
        self.assertEqual(self.coverage(sets=[]), ([], [], list(self.layout.cameras), [Camera.LEFT], 0))

    def test_unreadable_clips_count_once_and_keep_the_layout_order(self):
        # Listed back to front, one of them twice, with a hidden camera and a clip of no set.
        few = [
            self.sets[2].clip_set.files[Camera.LEFT_REPEATER],
            *(item.clip_set.files[Camera.BACK] for item in reversed(self.sets)),
            self.sets[0].clip_set.files[Camera.BACK],
            self.sets[0].clip_set.files[Camera.LEFT],
            self.root / "elsewhere.mp4",
        ]
        many = ListedOnce(few + [self.root / f"elsewhere-{index}.mp4" for index in range(FEW_UNREADABLE_CLIPS)])
        for name, unreadable in (("few", few), ("many", many)):
            with self.subTest(name):
                self.assertEqual(self.coverage(unreadable), (
                    [(Camera.FRONT, 3), (Camera.LEFT_REPEATER, 2)],
                    [(Camera.BACK, 3), (Camera.LEFT_REPEATER, 1)],
                    [Camera.RIGHT_REPEATER], [Camera.LEFT], 3,
                ))

    def test_a_clip_that_is_gone_counts_nowhere(self):
        gone = [item.clip_set.files[Camera.BACK] for item in self.sets]
        for path in gone:
            path.unlink()
        included, unreadable, missing, _, _ = self.coverage(gone)
        self.assertEqual(included, [(Camera.FRONT, 3), (Camera.LEFT_REPEATER, 3)])
        self.assertEqual(unreadable, [])
        self.assertEqual(missing, [Camera.BACK, Camera.RIGHT_REPEATER])

    def test_a_clip_used_by_two_sets_counts_in_both(self):
        shared = self.sets[0].clip_set.files
        included, unreadable, _, _, count = self.coverage([shared[Camera.BACK]], selected([shared, shared]))
        self.assertEqual(included, [(Camera.FRONT, 2), (Camera.LEFT_REPEATER, 2)])
        self.assertEqual((unreadable, count), ([(Camera.BACK, 2)], 2))


class ManifestRootTests(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.base = Path(folder.name).resolve()
        self.source = self.base / "clips"
        (self.source / "SavedClips").mkdir(parents=True)

    def lookups_of(self, root, action):
        """Run ``action`` and return its result and how often ``root`` was resolved."""
        calls = []
        resolve = Path.resolve

        def counted(path, *args, **kwargs):
            calls.append(path)
            return resolve(path, *args, **kwargs)

        with patch.object(Path, "resolve", counted):
            result = action()
        return result, calls.count(root)

    def test_a_manifest_looks_its_folder_up_once(self):
        for minute in range(4):
            for camera in ("front", "back"):
                make_clip(self.source, f"2026-01-01_00-0{minute}-00", camera)
        scan = scan_source(self.source)
        sets = [SelectedSet(clip_set, 60.0, 0.0, 60.0) for clip_set in scan.clip_sets]
        for build in (lambda: scan_manifest(scan, self.source), lambda: selected_sets_manifest(sets, self.source)):
            manifest, lookups = self.lookups_of(self.source, build)
            self.assertEqual(lookups, 1)
            self.assertEqual(
                [item["files"]["back"] for item in manifest["clip_sets"]],
                [f"2026-01-01_00-0{minute}-00-back.mp4" for minute in range(4)],
            )

    def test_the_whole_command_line_manifest_shares_that_lookup(self):
        class NoBack(FakeMediaProbe):
            def has_video_stream(self, _ffprobe, path):
                return "back" not in path.name

        for minute in range(3):
            for camera in ("front", "back"):
                make_clip(self.source, f"2026-01-01_00-0{minute}-00", camera)
        made = []
        create = ManifestRoot.__init__

        def noted(root, path):
            made.append(path)
            create(root, path)

        with patch.object(ManifestRoot, "__init__", noted):
            code, out, err = run_cli([str(self.source), "--dry-run-json", "--profile", "legacy4"], probe=NoBack())
        self.assertEqual(code, 0, err)
        self.assertEqual(out.count("2026-01-01_00-02-00-back.mp4"), 3)  # scan, selection and unreadable clips
        self.assertEqual(made, [self.source])

    def test_names_do_not_change_when_the_root_is_shared(self):
        inside = self.source / "SavedClips" / "front.mp4"
        inside.write_bytes(b"x")
        outside = self.base / "outside.mp4"
        outside.write_bytes(b"x")
        paths = [
            (inside, "SavedClips/front.mp4"),
            (self.source / "SavedClips" / ".." / "SavedClips" / "front.mp4", "SavedClips/front.mp4"),
            (self.source / "gone.mp4", "gone.mp4"),
            (outside, outside.as_posix()),
            (self.base / "clips-2" / "front.mp4", (self.base / "clips-2" / "front.mp4").as_posix()),
            (inside, "SavedClips/front.mp4"),
        ]
        root = ManifestRoot(self.source)
        self.assertEqual([path_for_manifest(path, root) for path, _ in paths], [name for _, name in paths])
        self.assertEqual([path_for_manifest(path, self.source) for path, _ in paths], [name for _, name in paths])
        self.assertEqual(path_for_manifest(inside), inside.as_posix())

    @unittest.skipIf(os.name == "nt", "links need a privilege on Windows")
    def test_links_are_followed_for_the_folder_and_for_each_file(self):
        inside = self.source / "front.mp4"
        inside.write_bytes(b"x")
        outside = self.base / "outside.mp4"
        outside.write_bytes(b"x")
        (self.source / "back.mp4").symlink_to(outside)
        link = self.base / "link"
        link.symlink_to(self.source, target_is_directory=True)
        root = ManifestRoot(link)
        self.assertEqual(path_for_manifest(link / "front.mp4", root), "front.mp4")
        self.assertEqual(path_for_manifest(inside, root), "front.mp4")
        self.assertEqual(path_for_manifest(link / "back.mp4", root), outside.as_posix())

    def test_a_failed_lookup_falls_back_for_each_file_and_is_tried_again(self):
        root = ManifestRoot(self.source)
        resolve = Path.resolve

        def no_folder(path, *args, **kwargs):
            if path == self.source:
                raise FileNotFoundError(path)
            return resolve(path, *args, **kwargs)

        with patch.object(Path, "resolve", no_folder):
            self.assertEqual(path_for_manifest(self.source / "a.mp4", root), "a.mp4")
            self.assertEqual(path_for_manifest(self.source / "b.mp4", root), "b.mp4")
            other = self.base / "c.mp4"
            self.assertEqual(path_for_manifest(other, root), other.as_posix())
        self.assertEqual(path_for_manifest(self.source / "a.mp4", root), "a.mp4")
        self.assertEqual(root.resolved, self.source)

    def test_an_empty_manifest_does_not_look_the_folder_up(self):
        manifest, lookups = self.lookups_of(self.source, lambda: selected_sets_manifest([], self.source))
        self.assertEqual((lookups, manifest_json(manifest).count("clip_sets")), (0, 1))


if __name__ == "__main__":
    unittest.main()
