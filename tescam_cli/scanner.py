from __future__ import annotations

import os
import re
from datetime import datetime
from pathlib import Path
from typing import Callable, Dict, Iterable, Iterator, List, Optional, Set

from .models import Camera, ClipSet, DuplicatePolicy, ScanResult

_TIMESTAMP_FORMAT = "%Y-%m-%d_%H-%M-%S"
_FILENAME_RE = re.compile(
    r"^(?P<timestamp>\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2})-(?P<camera>[A-Za-z0-9_-]+)\.(mp4|mov)$",
    re.IGNORECASE,
)

# C0 and C1 control characters and the Unicode direction controls. A terminal
# acts on them instead of showing them.
_UNPRINTABLE_RE = re.compile("[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]")


def printable(value: object, keep_line_breaks: bool = False) -> str:
    """Text safe to print: control and direction characters become visible escapes."""

    def escape(match: "re.Match[str]") -> str:
        char = match.group()
        if keep_line_breaks and char in "\n\t":
            return char
        code = ord(char)
        return f"\\x{code:02x}" if code < 0x100 else f"\\u{code:04x}"

    return _UNPRINTABLE_RE.sub(escape, str(value))


def parse_clip_timestamp(value: str) -> datetime:
    parsed = datetime.strptime(value, _TIMESTAMP_FORMAT)
    # The end of a clip, and its time in another zone, must be a time as well.
    if not datetime(1, 1, 2) <= parsed < datetime(9999, 12, 31):
        raise ValueError(f"No clip can have been recorded at {value}")
    return parsed


def format_clip_timestamp(value: datetime) -> str:
    return value.strftime(_TIMESTAMP_FORMAT)


def normalize_camera(raw: str) -> Optional[Camera]:
    token = raw.lower().replace("-", "_")
    token = re.sub(r"_+", "_", token)
    token = re.sub(r"_?\d+$", "", token)

    if token in {"front", "fwd", "forward"}:
        return Camera.FRONT
    if token in {"back", "rear", "rear_camera"}:
        return Camera.BACK
    if "left" in token and "pillar" in token:
        return Camera.LEFT_PILLAR
    if "right" in token and "pillar" in token:
        return Camera.RIGHT_PILLAR
    if "left" in token and "repeat" in token:
        return Camera.LEFT_REPEATER
    if "right" in token and "repeat" in token:
        return Camera.RIGHT_REPEATER
    if token == "left_rear":
        return Camera.LEFT_REPEATER
    if token == "right_rear":
        return Camera.RIGHT_REPEATER
    if token == "left":
        return Camera.LEFT
    if token == "right":
        return Camera.RIGHT

    try:
        return Camera(token)
    except ValueError:
        return None


def require_source_folder(root: Path) -> None:
    """Stop with the real reason when the source is missing or cannot be listed."""
    if root.exists() and not root.is_dir():
        raise NotADirectoryError(f"Source is a file, not a folder: {_safe_path_for_error(root)}")
    if not root.exists():
        raise FileNotFoundError(f"Source directory does not exist: {_safe_path_for_error(root)}")
    try:
        with os.scandir(root):
            pass
    except OSError as exc:
        raise RuntimeError(
            f"Source directory cannot be read: {_safe_path_for_error(root)} ({exc.strerror or exc})"
        ) from exc


def scan_source(
    root: Path,
    duplicate_policy: DuplicatePolicy = DuplicatePolicy.MERGE_BY_TIME,
    on_unreadable_folder: Optional[Callable[[Path, OSError], None]] = None,
) -> ScanResult:
    """Scan ``root`` for clips. ``on_unreadable_folder`` gets every folder left out because it could not be listed."""
    require_source_folder(root)
    unreadable_count = 0

    def report_unreadable(folder: Path, error: OSError) -> None:
        nonlocal unreadable_count
        unreadable_count += 1
        if on_unreadable_folder is not None:
            on_unreadable_folder(folder, error)

    grouped: Dict[str, Dict[Camera, Path]] = {}
    dates: Dict[str, datetime] = {}
    keep_all_sets: List[ClipSet] = []
    keep_all_primary_index_by_timestamp: Dict[str, int] = {}
    cameras_found: Set[Camera] = set()
    duplicate_file_count = 0
    duplicate_timestamp_count = 0
    seen_duplicate_timestamps: Set[str] = set()

    for path in _candidate_clip_paths(root, report_unreadable):
        match = _FILENAME_RE.match(path.name)
        if not match:
            continue
        timestamp = match.group("timestamp")
        camera = normalize_camera(match.group("camera"))
        if camera is None:
            continue

        if timestamp not in dates:
            try:
                dates[timestamp] = parse_clip_timestamp(timestamp)
            except ValueError:
                continue

        start_time = dates[timestamp]

        if duplicate_policy == DuplicatePolicy.KEEP_ALL:
            primary_index = keep_all_primary_index_by_timestamp.get(timestamp)
            if primary_index is None:
                keep_all_primary_index_by_timestamp[timestamp] = len(keep_all_sets)
                keep_all_sets.append(ClipSet(timestamp=timestamp, start_time=start_time, files={camera: path}))
            else:
                primary = keep_all_sets[primary_index]
                if camera not in primary.files:
                    files = dict(primary.files)
                    files[camera] = path
                    keep_all_sets[primary_index] = ClipSet(
                        timestamp=primary.timestamp,
                        start_time=primary.start_time,
                        files=files,
                    )
                else:
                    duplicate_file_count += 1
                    if timestamp not in seen_duplicate_timestamps:
                        seen_duplicate_timestamps.add(timestamp)
                        duplicate_timestamp_count += 1
                    keep_all_sets.append(ClipSet(timestamp=timestamp, start_time=start_time, files={camera: path}))
            cameras_found.add(camera)
            continue

        if timestamp not in grouped:
            grouped[timestamp] = {}

        existing = grouped[timestamp].get(camera)
        if existing is None:
            grouped[timestamp][camera] = path
        else:
            duplicate_file_count += 1
            if timestamp not in seen_duplicate_timestamps:
                seen_duplicate_timestamps.add(timestamp)
                duplicate_timestamp_count += 1
            grouped[timestamp][camera] = _resolve_duplicate_path(existing, path, duplicate_policy)
        cameras_found.add(camera)

    if duplicate_policy == DuplicatePolicy.KEEP_ALL:
        clip_sets = keep_all_sets
    else:
        clip_sets = [
            ClipSet(timestamp=timestamp, start_time=dates[timestamp], files=grouped[timestamp])
            for timestamp in grouped
        ]
    clip_sets.sort(key=lambda item: (item.start_time, item.timestamp, tuple(sorted(str(path) for path in item.files.values()))))
    if not clip_sets:
        message = f"No Tescam clips found under: {_safe_path_for_error(root)}"
        if unreadable_count:
            message += f" ({unreadable_count} folder(s) could not be read and may hold clips)"
        raise RuntimeError(message)
    return ScanResult(
        clip_sets=clip_sets,
        cameras=cameras_found,
        duplicate_file_count=duplicate_file_count,
        duplicate_timestamp_count=duplicate_timestamp_count,
    )


def scan_clips(root: Path) -> List[ClipSet]:
    return scan_source(root).clip_sets


def cameras_in_sets(clip_sets: Iterable[ClipSet]) -> Set[Camera]:
    cameras: Set[Camera] = set()
    for clip_set in clip_sets:
        cameras.update(clip_set.files.keys())
    return cameras


def _candidate_clip_paths(root: Path, on_unreadable: Callable[[Path, OSError], None]) -> Iterator[Path]:
    root = root.resolve()
    candidates: List[str] = []
    stack: List[str] = [str(root)]

    while stack:
        directory = stack.pop()
        try:
            entries = list(os.scandir(directory))
        except OSError as exc:
            on_unreadable(Path(directory), exc)
            continue

        child_dirs: List[str] = []
        for entry in entries:
            name = entry.name
            if not name or name.startswith("."):
                continue

            try:
                if entry.is_symlink():
                    continue
                if entry.is_dir(follow_symlinks=False):
                    child_dirs.append(entry.path)
                    continue
                if not entry.is_file(follow_symlinks=False):
                    continue
            except OSError:
                continue

            if _FILENAME_RE.match(name) is None:
                continue
            candidates.append(entry.path)

        stack.extend(sorted(child_dirs, reverse=True))

    for path_text in sorted(candidates):
        path = Path(path_text)
        if _is_hidden_path(path, root):
            continue
        yield path


def _resolve_duplicate_path(existing: Path, candidate: Path, duplicate_policy: DuplicatePolicy) -> Path:
    if duplicate_policy == DuplicatePolicy.PREFER_NEWEST:
        existing_mtime = _safe_mtime(existing)
        candidate_mtime = _safe_mtime(candidate)
        if candidate_mtime > existing_mtime:
            return candidate
        if candidate_mtime == existing_mtime and str(candidate) < str(existing):
            return candidate
        return existing

    if str(candidate) < str(existing):
        return candidate
    return existing


def _safe_mtime(path: Path) -> float:
    try:
        return path.stat().st_mtime
    except OSError:
        return 0.0


def _is_hidden_path(path: Path, root: Path) -> bool:
    try:
        relative = path.relative_to(root)
    except ValueError:
        relative = path
    return any(part.startswith(".") for part in relative.parts)


def _safe_path_for_error(path: Path, max_chars: int = 240) -> str:
    text = printable(path)
    if len(text) > max_chars:
        return "..." + text[-max_chars:]
    return text
