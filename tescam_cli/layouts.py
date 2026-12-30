from __future__ import annotations

from typing import Dict, Iterable, List, Optional, Tuple

from .models import (
    Camera,
    CellSpec,
    Dimensions,
    HW3_CAMERA_ORDER,
    HW4_CAMERA_ORDER,
    LayoutKind,
    LayoutSpec,
    MIXED_CAMERA_ORDER,
)

PROFILE_LABELS = {
    "auto": "Auto-detect from clips",
    "legacy4": "Tesla legacy 4-camera layout",
    "sixcam": "Tesla 6-camera layout (side + pillar clips)",
}

# The cells are filled row by row with the cameras of the layout, in their order.
_LAYOUT_COLUMNS: Dict[LayoutKind, int] = {LayoutKind.FOUR_UP: 2, LayoutKind.SIX_UP: 3}

_SIDES = (
    (Camera.LEFT, Camera.LEFT_REPEATER),
    (Camera.RIGHT, Camera.RIGHT_REPEATER),
)

_DEFAULT_DIMENSIONS = Dimensions(width=1280, height=960)

# Hardware encoders refuse a picture that is wider or taller than this.
MAX_CANVAS_SIDE = 8192


def build_camera_layout_plan(
    profile: str,
    available_cameras: Iterable[Camera],
    probed_dimensions: Dict[Camera, Dimensions],
) -> LayoutSpec:
    available = set(available_cameras)
    layout_kind = detect_layout_kind(profile, available)
    dimensions = fill_missing_dimensions(layout_kind, probed_dimensions, available)
    layout = build_layout(layout_kind, dimensions)
    expected = expected_cameras(layout_kind, available)
    hidden = sorted(
        available.difference(expected),
        key=lambda item: _camera_sort_key(item),
    )
    return LayoutSpec(
        kind=layout.kind,
        cameras=layout.cameras,
        cell_by_camera=layout.cell_by_camera,
        canvas_width=layout.canvas_width,
        canvas_height=layout.canvas_height,
        profile=profile,
        expected_cameras=expected,
        hidden_cameras=hidden,
        full_canvas=layout.full_canvas,
    )



def detect_layout_kind(profile: str, available_cameras: Iterable[Camera]) -> LayoutKind:
    camera_set = set(available_cameras)
    if profile == "legacy4":
        return LayoutKind.FOUR_UP
    if profile == "sixcam":
        return LayoutKind.SIX_UP
    if Camera.LEFT_PILLAR in camera_set or Camera.RIGHT_PILLAR in camera_set:
        return LayoutKind.SIX_UP
    # Left and right without their repeater need the six-camera grid's side cells.
    for plain, repeater in _SIDES:
        if plain in camera_set and repeater not in camera_set:
            return LayoutKind.SIX_UP
    return LayoutKind.FOUR_UP


def expected_cameras(layout: LayoutKind, available_cameras: Iterable[Camera] = ()) -> List[Camera]:
    """The cameras of the layout in cell order.

    Six-camera cars write repeater files. ``left`` and ``right`` take the side
    cells only where the footage has them and not the repeater.
    """
    if layout == LayoutKind.FOUR_UP:
        return list(HW3_CAMERA_ORDER)
    present = set(available_cameras)
    without_repeaters = not any(repeater in present for _, repeater in _SIDES)
    has_plain = any(plain in present for plain, _ in _SIDES)
    cameras = list(HW4_CAMERA_ORDER)
    for plain, repeater in _SIDES:
        if repeater not in present and (plain in present or (has_plain and without_repeaters)):
            cameras[cameras.index(repeater)] = plain
    return cameras


def _camera_sort_key(camera: Camera) -> tuple[int, str]:
    order = {item: index for index, item in enumerate(MIXED_CAMERA_ORDER)}
    return (order.get(camera, 999), camera.value)



def fill_missing_dimensions(
    layout: LayoutKind,
    probed: Dict[Camera, Dimensions],
    available_cameras: Optional[Iterable[Camera]] = None,
) -> Dict[Camera, Dimensions]:
    """A size for every camera of the layout; ``available_cameras`` defaults to the probed ones."""
    cameras = expected_cameras(layout, probed if available_cameras is None else available_cameras)
    if probed:
        fallback = Dimensions(
            width=max(value.width for value in probed.values()),
            height=max(value.height for value in probed.values()),
        )
    else:
        fallback = _DEFAULT_DIMENSIONS
    complete: Dict[Camera, Dimensions] = {}
    for camera in cameras:
        complete[camera] = probed.get(camera, fallback)
    return complete



def _even(length: int) -> int:
    """The even size that holds ``length``: 4:2:0 video has one colour sample per two pixels."""
    return length + length % 2


def _fit_to_encoder(widths: List[int], heights: List[int]) -> Tuple[List[int], List[int]]:
    """Scales the columns and rows by one factor, to even sizes, when a side is too long."""
    longest = max(sum(widths), sum(heights))
    if longest <= MAX_CANVAS_SIDE:
        return widths, heights

    def scaled(length: int) -> int:
        return max(2, length * MAX_CANVAS_SIDE // longest // 2 * 2)

    return [scaled(width) for width in widths], [scaled(height) for height in heights]


def build_layout(layout: LayoutKind, dimensions_by_camera: Dict[Camera, Dimensions]) -> LayoutSpec:
    cameras = expected_cameras(layout, dimensions_by_camera)
    col_count = _LAYOUT_COLUMNS[layout]
    row_count = len(cameras) // col_count
    grid = {camera: divmod(index, col_count) for index, camera in enumerate(cameras)}

    if layout == LayoutKind.SIX_UP:
        col_widths = [max(dimensions_by_camera[camera].width for camera in cameras)] * col_count
        row_heights = [max(dimensions_by_camera[camera].height for camera in cameras)] * row_count
    else:
        row_heights = [0 for _ in range(row_count)]
        col_widths = [0 for _ in range(col_count)]
        for camera, (row, col) in grid.items():
            dims = dimensions_by_camera[camera]
            row_heights[row] = max(row_heights[row], dims.height)
            col_widths[col] = max(col_widths[col], dims.width)

    col_widths = [_even(width) for width in col_widths]
    row_heights = [_even(height) for height in row_heights]
    full_canvas = Dimensions(width=sum(col_widths), height=sum(row_heights))
    col_widths, row_heights = _fit_to_encoder(col_widths, row_heights)
    canvas = Dimensions(width=sum(col_widths), height=sum(row_heights))

    cell_by_camera: Dict[Camera, CellSpec] = {}
    for camera, (row, col) in grid.items():
        cell_by_camera[camera] = CellSpec(
            width=col_widths[col],
            height=row_heights[row],
            x=sum(col_widths[:col]),
            y=sum(row_heights[:row]),
        )

    return LayoutSpec(
        kind=layout,
        cameras=cameras,
        cell_by_camera=cell_by_camera,
        canvas_width=canvas.width,
        canvas_height=canvas.height,
        full_canvas=full_canvas if full_canvas != canvas else None,
    )
