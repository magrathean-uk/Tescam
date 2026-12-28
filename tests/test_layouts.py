import unittest
import json
from itertools import permutations
from pathlib import Path
from tempfile import TemporaryDirectory

from tescam_cli.composer import probe_dimensions_for_selection
from tescam_cli.domain_contract import layout_manifest
from tescam_cli.layouts import MAX_CANVAS_SIDE, build_camera_layout_plan, build_layout, fill_missing_dimensions
from tescam_cli.models import Camera, ClipSet, Dimensions, LayoutKind, SelectedSet
from tests.test_cli_plan_output import make_clip, run_cli


FIXTURE_DIR = Path(__file__).resolve().parent.parent / "fixtures" / "domain" / "cases"


class LayoutTests(unittest.TestCase):
    def test_four_up_canvas_uses_per_column_and_row_max(self):
        layout = build_layout(
            LayoutKind.FOUR_UP,
            {
                Camera.FRONT: Dimensions(1920, 1080),
                Camera.BACK: Dimensions(1280, 720),
                Camera.LEFT_REPEATER: Dimensions(1280, 960),
                Camera.RIGHT_REPEATER: Dimensions(1280, 960),
            },
        )
        self.assertEqual(layout.canvas_width, 3200)
        self.assertEqual(layout.canvas_height, 2040)
        self.assertEqual(layout.cell_by_camera[Camera.FRONT].width, 1920)
        self.assertEqual(layout.cell_by_camera[Camera.BACK].width, 1280)
        self.assertEqual(layout.cell_by_camera[Camera.LEFT_REPEATER].y, 1080)

    def test_fill_missing_dimensions_uses_max_known(self):
        complete = fill_missing_dimensions(
            LayoutKind.SIX_UP,
            {
                Camera.FRONT: Dimensions(1920, 1080),
                Camera.BACK: Dimensions(1920, 1080),
            },
        )
        self.assertEqual(complete[Camera.LEFT_PILLAR].width, 1920)
        self.assertEqual(complete[Camera.RIGHT_REPEATER].height, 1080)

    def test_six_up_canvas_uses_two_by_three_grid(self):
        layout = build_layout(
            LayoutKind.SIX_UP,
            {
                Camera.FRONT: Dimensions(1920, 1080),
                Camera.BACK: Dimensions(1920, 1080),
                Camera.LEFT: Dimensions(1280, 960),
                Camera.RIGHT: Dimensions(1280, 960),
                Camera.LEFT_PILLAR: Dimensions(1280, 960),
                Camera.RIGHT_PILLAR: Dimensions(1280, 960),
            },
        )
        self.assertEqual(layout.canvas_width, 5760)
        self.assertEqual(layout.canvas_height, 2160)
        self.assertEqual(layout.cell_by_camera[Camera.FRONT].x, 0)
        self.assertEqual(layout.cell_by_camera[Camera.BACK].x, 1920)
        self.assertEqual(layout.cell_by_camera[Camera.LEFT].x, 3840)
        self.assertEqual(layout.cell_by_camera[Camera.RIGHT].y, 1080)
        self.assertEqual(layout.cell_by_camera[Camera.LEFT_PILLAR].y, 1080)

    def test_six_camera_car_shows_its_repeaters_and_pillars(self):
        cameras = [
            Camera.FRONT, Camera.BACK, Camera.LEFT_REPEATER, Camera.RIGHT_REPEATER,
            Camera.LEFT_PILLAR, Camera.RIGHT_PILLAR,
        ]
        layout = build_camera_layout_plan("auto", cameras, {})
        self.assertEqual(layout.cameras, cameras)
        self.assertEqual(layout.hidden_cameras, [])

    def test_side_cells_keep_the_camera_that_was_recorded(self):
        old = [Camera.FRONT, Camera.BACK, Camera.LEFT, Camera.RIGHT]
        layout = build_camera_layout_plan("auto", old, {})
        self.assertEqual(layout.cameras, old + [Camera.LEFT_PILLAR, Camera.RIGHT_PILLAR])
        one_each = [Camera.LEFT_REPEATER, Camera.RIGHT, Camera.LEFT_PILLAR]
        layout = build_camera_layout_plan("auto", one_each, {})
        self.assertEqual(layout.cameras[2:4], [Camera.LEFT_REPEATER, Camera.RIGHT])
        self.assertEqual(layout.hidden_cameras, [])

    def test_canvas_is_scaled_to_the_encoder_limit(self):
        fixture = json.loads((FIXTURE_DIR.parent / "canvas_limit.json").read_text(encoding="utf-8"))
        self.assertEqual(fixture["max_side"], MAX_CANVAS_SIDE)
        for case in fixture["cases"]:
            with self.subTest(case["name"]):
                sizes = {Camera(name): Dimensions(*size) for name, size in case["sizes"].items()}
                layout = build_camera_layout_plan("auto", sizes, sizes)
                self.assertEqual([layout.canvas_width, layout.canvas_height], case["canvas"])
                full = layout.full_canvas
                self.assertEqual([full.width, full.height] if full else None, case["full_canvas"])
                for cell in layout.cell_by_camera.values():
                    self.assertLessEqual(cell.x + cell.width, layout.canvas_width)
                    self.assertLessEqual(cell.y + cell.height, layout.canvas_height)

    def test_odd_displayed_sizes_get_even_cells_that_touch(self):
        sizes = {
            Camera.FRONT: Dimensions(85, 47),
            Camera.BACK: Dimensions(63, 45),
            Camera.LEFT_REPEATER: Dimensions(64, 49),
        }
        layout = build_camera_layout_plan("auto", sizes, sizes)
        cells = [(cell.x, cell.y, cell.width, cell.height) for cell in layout.cell_by_camera.values()]
        # Right Repeater has no size of its own and takes the largest known one, 85 x 49.
        self.assertEqual(cells, [(0, 0, 86, 48), (86, 0, 86, 48), (0, 48, 86, 50), (86, 48, 86, 50)])
        self.assertEqual((layout.canvas_width, layout.canvas_height), (172, 98))
        self.assertIsNone(layout.full_canvas)
        # The displayed sizes themselves stay as they were measured.
        self.assertEqual(sizes[Camera.FRONT], Dimensions(85, 47))

    def _largest_sizes(self, clip_sizes):
        """The sizes for one front clip per entry, in that order; None is a clip that gives no size."""
        class Probe:
            def dimensions(self, _ffprobe, path):
                return clip_sizes[int(path.stem)]

        with TemporaryDirectory() as root:
            selected = []
            for index in range(len(clip_sizes)):
                clip = Path(root) / f"{index}.mp4"
                clip.write_bytes(b"x")
                selected.append(SelectedSet(ClipSet(str(index), None, {Camera.FRONT: clip}), 60.0, 0.0, 60.0))
            return probe_dimensions_for_selection(Path("ffprobe"), selected, media_probe=Probe())

    def test_the_largest_clip_of_a_camera_sets_its_size(self):
        sizes = self._largest_sizes([Dimensions(1280, 960), Dimensions(2896, 1876)])
        self.assertEqual(sizes, {Camera.FRONT: Dimensions(2896, 1876)})

    def test_the_largest_width_and_height_of_a_camera_can_come_from_different_clips(self):
        wide, tall = Dimensions(1920, 1080), Dimensions(1280, 1440)
        for order in permutations([wide, tall, None]):
            with self.subTest(order=order):
                self.assertEqual(self._largest_sizes(order), {Camera.FRONT: Dimensions(1920, 1440)})

    def test_without_a_readable_clip_there_is_no_size(self):
        self.assertEqual(self._largest_sizes([]), {})
        self.assertEqual(self._largest_sizes([None, None]), {})

    def test_the_selected_clips_choose_the_grid_and_not_the_whole_folder(self):
        with TemporaryDirectory() as root:
            source = Path(root)
            for camera in ["front", "back", "left_repeater", "right_repeater"]:
                make_clip(source, "2026-01-01_00-00-00", camera)
            for camera in ["front", "back", "left", "right", "left_pillar", "right_pillar"]:
                make_clip(source, "2026-01-01_00-10-00", camera)
            manifests = []
            for start, end in [("00:00:00", "00:01:00"), ("00:10:00", "00:11:00")]:
                code, out, err = run_cli([
                    str(source), "--dry-run-json", "--start", f"2026-01-01 {start}", "--end", f"2026-01-01 {end}",
                ])
                self.assertEqual(code, 0, err)
                manifests.append(json.loads(out)["layout"])
        self.assertEqual([item["kind"] for item in manifests], ["4up", "6up"])
        self.assertEqual([item["hidden_cameras"] for item in manifests], [[], []])

    def test_shared_layout_fixtures_match_python_contract_plan(self):
        checked = 0
        for fixture_path in sorted(FIXTURE_DIR.glob("*.json")):
            case = json.loads(fixture_path.read_text(encoding="utf-8"))
            expected_layout = case.get("expected_layout")
            if expected_layout is None:
                continue
            checked += 1
            cameras = {
                Camera(entry)
                for policy in case["expected_scan"].values()
                for entry in policy["cameras"]
            }
            for profile, expected in expected_layout.items():
                with self.subTest(fixture=fixture_path.name, profile=profile):
                    layout = build_camera_layout_plan(
                        profile,
                        cameras,
                        {},
                    )
                    self.assertEqual(layout_manifest(layout), expected)
        self.assertGreaterEqual(checked, 1)


if __name__ == "__main__":
    unittest.main()
