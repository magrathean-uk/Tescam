from __future__ import annotations

import os
import re
from datetime import datetime, tzinfo
from pathlib import Path
from typing import Callable, Collection, Dict, Iterable, Iterator, List, Mapping, NamedTuple, Optional, Sequence, Set, Tuple

from .clip_clock import ClipClock
from .models import Camera, ClipSet, DuplicatePolicy, ScanResult

_TIMESTAMP_FORMAT = "%Y-%m-%d_%H-%M-%S"
_FILENAME_RE = re.compile(
    r"^(?P<timestamp>\d{4}-\d{2}-\d{2}_\d{2}-\d{2}-\d{2})-(?P<camera>[A-Za-z0-9_-]+)\.(mp4|mov)$",
    re.IGNORECASE,
)

# C0 and C1 control characters and the Unicode direction controls. A terminal
# acts on them instead of showing them.
_UNPRINTABLE_RE = re.compile("[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u202a-\u202e\u2066-\u2069]")


# Newer cars can encrypt recordings and write them to a folder of this name.
_ENCRYPTED_FOLDER = "encryptedclips"
_VIDEO_SUFFIXES = (".mp4", ".mov")

ENCRYPTED_WAYS_OUT = (
    "To see this footage, decrypt the clips at dashcam.tesla.com with a Tesla account that was linked to the car "
    "when it recorded them, then open the decrypted clips. You can also switch off Controls > Safety > "
    "Encrypt Dashcam Recordings in the car, which affects future recordings only."
)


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


# Copies of one clip whose lengths differ by no more than this count as equally long.
COPY_LENGTH_TOLERANCE_SECONDS = 0.25

# Gives the length of each clip in seconds, None for one that cannot be read.
CopyLengths = Callable[[Sequence[Path]], Mapping[Path, Optional[float]]]

# Picks from the given clips those that hold fewer pictures than they declare.
CopyLosses = Callable[[Sequence[Path]], Collection[Path]]


class _NamedClip(NamedTuple):
    path: Path
    timestamp: str
    wall: datetime
    camera: Camera


def scan_source(
    root: Path,
    duplicate_policy: DuplicatePolicy = DuplicatePolicy.MERGE_BY_TIME,
    on_unreadable_folder: Optional[Callable[[Path, OSError], None]] = None,
    on_unreadable_file: Optional[Callable[[Path, OSError], None]] = None,
    copy_lengths: Optional[CopyLengths] = None,
    copy_losses: Optional[CopyLosses] = None,
    zone: Optional[tzinfo] = None,
) -> ScanResult:
    """Scan ``root`` for clips.

    ``on_unreadable_folder`` gets every folder left out because it could not be
    listed, ``on_unreadable_file`` every item whose kind could not be read.
    ``copy_lengths`` is asked only about clips that exist more than once; without
    it a damaged copy cannot be told from a good one. ``copy_losses`` reads whole
    files, so it is asked only about copies that differ in size. ``zone`` is the time zone of
    the names, by default the one of this computer.
    """
    require_source_folder(root)
    unreadable_folders = 0
    unreadable_files = 0

    def report_folder(folder: Path, error: OSError) -> None:
        nonlocal unreadable_folders
        unreadable_folders += 1
        if on_unreadable_folder is not None:
            on_unreadable_folder(folder, error)

    def report_file(path: Path, error: OSError) -> None:
        nonlocal unreadable_files
        unreadable_files += 1
        if on_unreadable_file is not None:
            on_unreadable_file(path, error)

    clips: List[_NamedClip] = []
    rejected_name_count = 0
    encrypted: List[Path] = []
    for path in _candidate_clip_paths(root, report_folder, report_file, encrypted.append):
        match = _FILENAME_RE.match(path.name)
        if not match:
            continue
        camera = normalize_camera(match.group("camera"))
        try:
            wall = parse_clip_timestamp(match.group("timestamp"))
        except ValueError:
            wall = None
        if camera is None or wall is None:
            rejected_name_count += 1
            continue
        clips.append(_NamedClip(path, match.group("timestamp"), wall, camera))

    zone_clock = ClipClock(zone=zone)
    clock = _clock_of_names(clips, zone_clock)
    groups: Dict[Tuple[str, int], List[_NamedClip]] = {}
    for clip, second_pass in zip(clips, _second_passes(clips, clock)):
        groups.setdefault((clip.timestamp, second_pass), []).append(clip)

    copies: Dict[Tuple[str, int], Dict[Camera, List[Path]]] = {}
    for key, members in groups.items():
        by_camera = copies.setdefault(key, {})
        for clip in members:
            by_camera.setdefault(clip.camera, []).append(clip.path)
    duplicated = [paths for by_camera in copies.values() for paths in by_camera.values() if len(paths) > 1]
    keep_all = duplicate_policy == DuplicatePolicy.KEEP_ALL
    lengths: Mapping[Path, Optional[float]] = {}
    if copy_lengths is not None and duplicated and not keep_all:
        lengths = dict(copy_lengths([path for paths in duplicated for path in paths]))
        if copy_losses is not None:
            _drop_incomplete_copies(duplicated, lengths, copy_losses)

    clip_sets: List[ClipSet] = []
    damaged_copy_count = 0
    for (timestamp, second_pass), members in groups.items():
        start_time = members[0].wall.replace(fold=second_pass)
        by_camera = copies[(timestamp, second_pass)]
        file_choices: List[Dict[Camera, Path]] = []
        if keep_all:
            # The first copy of each camera makes the set, every other copy one of its own.
            file_choices.append({camera: paths[0] for camera, paths in by_camera.items()})
            file_choices.extend({clip.camera: clip.path} for clip in members if clip.path != by_camera[clip.camera][0])
        else:
            chosen: Dict[Camera, Path] = {}
            for camera, paths in by_camera.items():
                if len(paths) == 1:
                    chosen[camera] = paths[0]
                else:
                    damaged_copy_count += _damaged_copies(paths, lengths)
                    chosen[camera] = _preferred_copy(paths, duplicate_policy, lengths)
            file_choices.append(chosen)
        clip_sets.extend(
            ClipSet(timestamp=timestamp, start_time=start_time, files=files, clock=clock) for files in file_choices
        )

    clip_sets.sort(key=lambda item: (item.instant, item.timestamp, sorted(map(_path_key, item.files.values()))))
    if not clip_sets:
        message = f"No Tescam clips found under: {_safe_path_for_error(root)}"
        if encrypted:
            message = (
                f"The source holds {len(encrypted)} encrypted clip(s) and no other Tescam clips: "
                f"{_safe_path_for_error(root)}"
            )
        if unreadable_folders:
            message += f" ({unreadable_folders} folder(s) could not be read and may hold clips)"
        if encrypted:
            message += f". The car encrypted them, so they cannot be opened here. {ENCRYPTED_WAYS_OUT}"
        raise RuntimeError(message)
    return ScanResult(
        clip_sets=clip_sets,
        cameras={clip.camera for clip in clips},
        duplicate_file_count=sum(len(paths) - 1 for paths in duplicated),
        duplicate_timestamp_count=sum(
            any(len(paths) > 1 for paths in by_camera.values()) for by_camera in copies.values()
        ),
        damaged_copy_count=damaged_copy_count,
        unreadable_item_count=unreadable_folders + unreadable_files,
        rejected_name_count=rejected_name_count,
        repeated_time_count=sum(clock.is_repeated(item.start_time) for item in clip_sets),
        skipped_time_count=sum(zone_clock.is_skipped(item.start_time) for item in clip_sets),
        encrypted_files=tuple(encrypted),
        clip_files=tuple(clip.path for clip in clips),
    )


def _clock_of_names(clips: Sequence[_NamedClip], zone_clock: ClipClock) -> ClipClock:
    """The clock that named the clips.

    A name inside an hour that the zone skipped shows that the camera did not follow
    the zone. All names are then read with the offset in force before that change.
    """
    skipped = [clip.wall for clip in clips if zone_clock.is_skipped(clip.wall)]
    if not skipped:
        return zone_clock
    first = min(skipped)
    return ClipClock(fixed_offset=first - zone_clock.instant(first))


def _second_passes(clips: Sequence[_NamedClip], clock: ClipClock) -> List[int]:
    """For each clip, 1 when it belongs to the second pass through a repeated hour, else 0.

    A file last changed between the two instants its name can mean was written in the
    first pass, one changed within the same length of time after the second instant
    in the second. Copying a file can lose that date. Such a clip joins the pass that
    the other files of its timestamp prove, or else the second.
    """
    proofs: Dict[str, Set[int]] = {}
    own: List[Optional[int]] = []
    for clip in clips:
        before, after = clock.readings(clip.wall)
        if before == after:
            own.append(0)
            continue
        changed = _safe_mtime(clip.path)
        shift = (after - before).total_seconds()
        since_first = changed - (before - datetime(1970, 1, 1)).total_seconds()
        proof = 0 if 0 <= since_first < shift else 1 if shift <= since_first < 2 * shift else None
        own.append(proof)
        if proof is not None:
            proofs.setdefault(clip.timestamp, set()).add(proof)
    return [
        (0 if proofs.get(clip.timestamp) == {0} else 1) if proof is None else proof
        for clip, proof in zip(clips, own)
    ]


def cameras_in_sets(clip_sets: Iterable[ClipSet]) -> Set[Camera]:
    cameras: Set[Camera] = set()
    for clip_set in clip_sets:
        cameras.update(clip_set.files.keys())
    return cameras


def _candidate_clip_paths(
    root: Path,
    on_unreadable: Callable[[Path, OSError], None],
    on_unreadable_file: Callable[[Path, OSError], None],
    on_encrypted: Callable[[Path], None],
) -> Iterator[Path]:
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
        may_be_encrypted = in_encrypted_folder(Path(directory))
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
            except OSError as exc:
                on_unreadable_file(Path(entry.path), exc)
                continue

            # Before the name is judged: an encrypted clip is no clip set, duplicate or rejected name.
            if may_be_encrypted and name.lower().endswith(_VIDEO_SUFFIXES) and _is_encrypted(Path(entry.path)):
                on_encrypted(Path(entry.path))
                continue
            if _FILENAME_RE.match(name) is None:
                continue
            candidates.append(entry.path)

        stack.extend(sorted(child_dirs, reverse=True))

    for path in sorted(map(Path, candidates), key=_path_key):
        if _is_hidden_path(path, root):
            continue
        yield path


def in_encrypted_folder(folder: Path) -> bool:
    """Whether ``folder``, an absolute path, is or lies inside an EncryptedClips folder."""
    return any(part.casefold() == _ENCRYPTED_FOLDER for part in folder.parts)


def _is_encrypted(path: Path) -> bool:
    """Whether a video lacks the mark of an ordinary MP4, which decrypted clips have again.

    A file that cannot be opened is not called encrypted, because nothing is known about it.
    """
    try:
        with path.open("rb") as handle:
            return handle.read(8)[4:] != b"ftyp"
    except OSError:
        return False


def count_encrypted_clips(root: Path) -> int:
    """For a run that has no use for the clips themselves: nothing is grouped or probed."""
    found: List[Path] = []
    for _ in _candidate_clip_paths(root, lambda *_: None, lambda *_: None, found.append):
        pass
    return len(found)


def _path_key(path: Path) -> bytes:
    """Paths are compared with ``/`` between the parts, byte by byte in UTF-8, on every platform."""
    return path.as_posix().encode("utf-8", "surrogatepass")


def _drop_incomplete_copies(
    duplicated: Iterable[Sequence[Path]], lengths: Dict[Path, Optional[float]], copy_losses: CopyLosses
) -> None:
    """Take the length from copies that lost pictures where another copy is complete.

    A copy that was cut off can still declare its full length.
    """
    groups = []
    for paths in duplicated:
        readable = [path for path in paths if lengths.get(path) is not None]
        if len({_safe_size(path) for path in readable}) > 1:
            groups.append(readable)
    if not groups:
        return
    incomplete = set(copy_losses([path for paths in groups for path in paths]))
    for paths in groups:
        if not incomplete.issuperset(paths):
            lengths.update({path: None for path in incomplete.intersection(paths)})


def _damaged_copies(paths: Sequence[Path], lengths: Mapping[Path, Optional[float]]) -> int:
    """How many copies cannot be read although another one can."""
    unreadable = sum(lengths.get(path) is None for path in paths)
    return unreadable if unreadable < len(paths) else 0


def _preferred_copy(
    paths: Sequence[Path], duplicate_policy: DuplicatePolicy, lengths: Mapping[Path, Optional[float]]
) -> Path:
    """The copy to use of ``paths``, which are in path order."""
    readable = {path: length for path, length in ((path, lengths.get(path)) for path in paths) if length is not None}
    candidates = [path for path in paths if path in readable] or list(paths)
    if duplicate_policy == DuplicatePolicy.PREFER_NEWEST:
        return max(candidates, key=_safe_mtime)  # the first of equals
    if readable:
        longest = max(readable.values())
        candidates = [path for path in candidates if readable[path] >= longest - COPY_LENGTH_TOLERANCE_SECONDS]
    # A copy that was cut off can still declare the full length, but it is smaller.
    return max(candidates, key=_safe_size)  # the first of equals


def _safe_mtime(path: Path) -> float:
    try:
        return path.stat().st_mtime
    except OSError:
        return 0.0


def _safe_size(path: Path) -> int:
    try:
        return path.stat().st_size
    except OSError:
        return 0


def named_like_a_recording(path: Path) -> bool:
    """Whether a name is that of a clip, also of one that the scan leaves out.

    Any video in an EncryptedClips folder counts, because the scan knows those by
    their place and not by their name.
    """
    if path.name.lower().endswith(_VIDEO_SUFFIXES) and in_encrypted_folder(path.absolute().parent):
        return True
    return _FILENAME_RE.match(path.name.lstrip(".")) is not None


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
