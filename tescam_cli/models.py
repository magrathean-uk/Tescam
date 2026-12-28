from __future__ import annotations

from dataclasses import dataclass
from datetime import datetime
from enum import Enum
from pathlib import Path
from typing import Any, Dict, List, Optional, Set, Tuple

from .clip_clock import WALL_CLOCK, ClipClock


class Camera(str, Enum):
    FRONT = "front"
    BACK = "back"
    LEFT_REPEATER = "left_repeater"
    RIGHT_REPEATER = "right_repeater"
    LEFT = "left"
    RIGHT = "right"
    LEFT_PILLAR = "left_pillar"
    RIGHT_PILLAR = "right_pillar"

    @property
    def display_name(self) -> str:
        return {
            Camera.FRONT: "Front",
            Camera.BACK: "Back",
            Camera.LEFT_REPEATER: "Left repeater",
            Camera.RIGHT_REPEATER: "Right repeater",
            Camera.LEFT: "Left",
            Camera.RIGHT: "Right",
            Camera.LEFT_PILLAR: "Left pillar",
            Camera.RIGHT_PILLAR: "Right pillar",
        }[self]


HW3_CAMERA_ORDER = [
    Camera.FRONT,
    Camera.BACK,
    Camera.LEFT_REPEATER,
    Camera.RIGHT_REPEATER,
]

HW4_CAMERA_ORDER = [
    Camera.FRONT,
    Camera.BACK,
    Camera.LEFT_REPEATER,
    Camera.RIGHT_REPEATER,
    Camera.LEFT_PILLAR,
    Camera.RIGHT_PILLAR,
]

MIXED_CAMERA_ORDER = [
    *HW3_CAMERA_ORDER,
    Camera.LEFT,
    Camera.RIGHT,
    Camera.LEFT_PILLAR,
    Camera.RIGHT_PILLAR,
]


class LayoutKind(str, Enum):
    FOUR_UP = "4up"
    SIX_UP = "6up"


class DuplicatePolicy(str, Enum):
    MERGE_BY_TIME = "merge-by-time"
    KEEP_ALL = "keep-all"
    PREFER_NEWEST = "prefer-newest"

    @property
    def display_name(self) -> str:
        return {
            DuplicatePolicy.MERGE_BY_TIME: "Merge by time",
            DuplicatePolicy.KEEP_ALL: "Keep all",
            DuplicatePolicy.PREFER_NEWEST: "Prefer newest",
        }[self]


class OutputConflictPolicy(str, Enum):
    UNIQUE = "unique"
    OVERWRITE = "overwrite"
    ERROR = "error"

    @property
    def display_name(self) -> str:
        return {
            OutputConflictPolicy.UNIQUE: "Create a unique filename",
            OutputConflictPolicy.OVERWRITE: "Overwrite existing file",
            OutputConflictPolicy.ERROR: "Fail if the output exists",
        }[self]


@dataclass(frozen=True)
class ClipSet:
    timestamp: str
    start_time: datetime
    files: Dict[Camera, Path]
    clock: ClipClock = WALL_CLOCK

    @property
    def instant(self) -> datetime:
        """When the clip set starts, in UTC. Lengths and order use this, never ``start_time``."""
        return self.clock.instant(self.start_time)


@dataclass(frozen=True)
class Dimensions:
    width: int
    height: int

    def to_size(self) -> str:
        return f"{self.width}x{self.height}"


@dataclass(frozen=True)
class SelectedSet:
    clip_set: ClipSet
    duration: float
    trim_start: float
    trim_end: float
    duration_assumed: bool = False  # no camera of the set has a readable length

    @property
    def rendered_duration(self) -> float:
        return max(0.0, self.trim_end - self.trim_start)


@dataclass(frozen=True)
class CellSpec:
    width: int
    height: int
    x: int
    y: int


@dataclass(frozen=True)
class LayoutSpec:
    kind: LayoutKind
    cameras: List[Camera]
    cell_by_camera: Dict[Camera, CellSpec]
    canvas_width: int
    canvas_height: int
    profile: str = "auto"
    expected_cameras: Optional[List[Camera]] = None
    hidden_cameras: Optional[List[Camera]] = None
    # Canvas before it was scaled down to the encoder limit; None when it was not.
    full_canvas: Optional[Dimensions] = None


@dataclass(frozen=True)
class EncoderPlan:
    mode: str
    args: List[str]
    output_extension: str
    label: str
    note: str = ""  # why another encoder than the preferred one is used

    @property
    def encoder_name(self) -> str:
        return self.args[self.args.index("-c:v") + 1] if "-c:v" in self.args[:-1] else self.label


@dataclass(frozen=True)
class ComposePlan:
    source_dir: Path
    output_file: Path
    ffmpeg: Path
    ffprobe: Path
    layout: LayoutSpec
    fps: float
    encoder: EncoderPlan
    selected_sets: List[SelectedSet]
    workdir: Path
    keep_workdir: bool
    loglevel: str
    media_probe: Optional[Any] = None
    ffmpeg_runner: Optional[Any] = None
    render_reporter: Optional[Any] = None


@dataclass(frozen=True)
class ScanResult:
    clip_sets: List[ClipSet]
    cameras: Set[Camera]
    duplicate_file_count: int
    duplicate_timestamp_count: int
    damaged_copy_count: int = 0  # left out because another copy of the same clip can be read
    unreadable_item_count: int = 0  # folders and files that could not be read during the scan
    rejected_name_count: int = 0  # dated videos with an impossible date or an unknown camera
    repeated_time_count: int = 0  # clip sets from an hour that the clock showed twice
    skipped_time_count: int = 0  # clip sets named with a time that the clock skipped
    encrypted_files: Tuple[Path, ...] = ()  # left out because the car encrypted them
    clip_files: Tuple[Path, ...] = ()  # every clip found, also the copies that no clip set uses

    @property
    def encrypted_clip_count(self) -> int:
        return len(self.encrypted_files)

    @property
    def has_conflicts(self) -> bool:
        return self.duplicate_file_count > 0 or self.duplicate_timestamp_count > 0
