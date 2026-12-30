from __future__ import annotations

import hashlib
import json
import math
import os
import shutil
import sys
import time
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime
from itertools import accumulate
from pathlib import Path
from tempfile import NamedTemporaryFile, gettempdir, mkdtemp
from typing import (
    Callable, Collection, Dict, Hashable, Iterable, List, Optional, Protocol, Sequence, Tuple, TypeVar, Union,
)

from .clip_clock import Stretch
from .concat_safety import ffconcat_path, validate_ffconcat_path
from .ffmpeg_tools import (
    CLIP_INPUT_ARGS,
    DEFAULT_DURATION_SECONDS,
    LONGEST_USUAL_PICTURE_SECONDS,
    MAX_CLIP_SECONDS,
    MAX_CLIP_SIDE_PIXELS,
    NORMAL_END_GRACE_SECONDS,
    DisplayRotation,
    FfmpegRunner,
    FfmpegRuntimeError,
    MediaProbe,
    PictureHole,
    render_log_args,
    with_graph_in_file,
)
from .frame_rate import ResolvedFrameRate, resolve_export_fps
from .models import Camera, ClipSet, ComposePlan, Dimensions, MIXED_CAMERA_ORDER, OutputConflictPolicy, SelectedSet
from .process_tools import ProcessGroup
from .safe_output import WORKDIR_PREFIX, atomic_output_target, check_destination


@dataclass(frozen=True)
class RenderStarted:
    ffmpeg: Path
    ffprobe: Path
    canvas_width: int
    canvas_height: int
    layout: str
    fps: float
    mode: str
    selected_count: int


@dataclass(frozen=True)
class RenderUnreadableClips:
    paths: List[Path]


@dataclass(frozen=True)
class RenderPartStarted:
    index: int
    total: int
    timestamp: str
    trim_start: float
    trim_end: float


@dataclass(frozen=True)
class RenderProgress:
    """How far the render is, over all parts. Comes about twice a second."""

    index: int
    total: int
    fraction: float
    speed: float  # seconds of the movie per second of rendering
    remaining_seconds: float


@dataclass(frozen=True)
class RenderProgressEnded:
    """No more ``RenderProgress`` for the current part. Comes only after at least one."""


@dataclass(frozen=True)
class RenderPartsReused:
    """The parts of an earlier run whose last step failed are used again."""

    folder: Path


@dataclass(frozen=True)
class RenderConcatStarted:
    """Every part is complete; joining and publishing them is left."""


@dataclass(frozen=True)
class CoverageGap:
    """A stretch of the output where one camera has no valid picture.

    ``start``/``end`` are seconds on the output movie's own clock.
    """

    camera: Camera
    clip_timestamp: str
    start: float
    end: float
    reason: str  # "absent", "unreadable", "late", "ended" or "hole"

    def describe(self) -> str:
        what = {
            "absent": "has no clip",
            "unreadable": "could not be read",
            "late": "started late",
            "ended": "ended early",
            "hole": "has no pictures for a while",
        }.get(self.reason, self.reason)
        return (
            f"{self.camera.value} camera {what} (clip {self.clip_timestamp}): "
            f"black from {_clock(self.start)} to {_clock(self.end)}."
        )


@dataclass(frozen=True)
class RenderCoverageGaps:
    gaps: List[CoverageGap]


RenderEvent = Union[
    RenderStarted, RenderUnreadableClips, RenderCoverageGaps, RenderPartStarted, RenderProgress,
    RenderProgressEnded, RenderPartsReused, RenderConcatStarted,
]


# Short-stream tail policy (#13). Every camera of a part is held to exactly the
# part's duration: while its clip has frames they are shown, and from the
# moment its grace ends (or when it never started) the cell is black. A camera
# that ends early must never freeze on its last frame, because xstack and
# overlay both repeat the last frame of a finished input by default. The black
# background below is a ``color`` source of the part duration; the clip is
# overlaid with ``eof_action=pass`` so nothing is repeated after EOF.

# A black stretch found in a clip is not reported again when one that is already
# known covers it and starts at most this many seconds later.
COVERAGE_TOLERANCE_SECONDS = 0.001

# A passage of a clip set that is not longer than this is left out of the selection.
SHORTEST_PASSAGE_SECONDS = 0.001


def _clock(seconds: float) -> str:
    tenths = int(math.floor(max(0.0, seconds) * 10 + 0.5))
    whole = tenths // 10
    return f"{whole // 60}:{whole % 60:02d}.{tenths % 10}"


def coverage_gaps(
    selected_sets: Iterable[SelectedSet],
    cameras: Sequence[Camera],
    clip_readability: Dict[Path, bool],
    clip_durations: Dict[Path, Optional[float]],
    tolerance: float = NORMAL_END_GRACE_SECONDS,
    first_pictures: Optional[Dict[Path, float]] = None,
) -> List[CoverageGap]:
    """Where each camera has no valid picture, on the output movie's clock.

    ``first_pictures`` gives the seconds from the start of a clip to its first picture.

    Parts are rendered back to back, so a part starts where the previous
    trimmed part ended. Genuine gaps between clip sets are not in the output.
    Adjacent gaps of one camera and reason are merged.
    """
    gaps: List[CoverageGap] = []
    latest: Dict[Tuple[Camera, str], int] = {}
    offset = 0.0
    late = {
        path: [PictureHole(-1.0, 0.0, start)]
        for path, start in (first_pictures or {}).items() if start > tolerance
    }
    for selected in selected_sets:
        part = selected.trim_end - selected.trim_start
        gaps.extend(hole_gaps(selected, cameras, late, offset))
        for camera in cameras:
            clip_path = selected.clip_set.files.get(camera)
            covered_until = 0.0
            if clip_path is None or not clip_path.exists():
                reason = "absent"
            elif not clip_readability.get(clip_path, True):
                reason = "unreadable"
            else:
                duration = clip_durations.get(clip_path)
                if duration is None or duration >= selected.duration - tolerance:
                    continue
                reason = "ended"
                covered_until = max(0.0, duration) + tolerance
            black_from = max(selected.trim_start, covered_until)
            if selected.trim_end - black_from <= 0.001:
                continue
            start = offset + (black_from - selected.trim_start)
            end = offset + part
            # Parts follow each other, so an earlier gap of this kind ends before the latest one.
            index = latest.get((camera, reason))
            if index is not None and start <= gaps[index].end + 0.001:
                known = gaps[index]
                gaps[index] = CoverageGap(camera, known.clip_timestamp, known.start, max(known.end, end), reason)
            else:
                latest[camera, reason] = len(gaps)
                gaps.append(CoverageGap(camera, selected.clip_set.timestamp, start, end, reason))
        offset += part
    return sorted(gaps, key=lambda gap: (gap.start, gap.camera.value))


def hole_intervals(selected: SelectedSet, holes: Iterable[PictureHole]) -> List[Tuple[float, float, str]]:
    """Where holes of a clip leave its cell black, in seconds from the part's start, and why."""
    intervals: List[Tuple[float, float, str]] = []
    for hole in holes:
        start = max(0.0, hole.black_from - selected.trim_start)
        end = min(hole.resumes, selected.trim_end) - selected.trim_start
        # A trim cannot turn the end of a known gap into an ordinary frame offset.
        if end - start > 0.000001:
            reason = "late" if hole.last_picture < 0.0 else "ended" if math.isinf(hole.resumes) else "hole"
            intervals.append((start, end, reason))
    return intervals


def hole_gaps(
    selected: SelectedSet, cameras: Sequence[Camera], clip_holes: Dict[Path, Sequence[PictureHole]], offset: float
) -> List[CoverageGap]:
    """``hole_intervals`` of every camera on the movie's clock; the part starts at ``offset``."""
    gaps: List[CoverageGap] = []
    for camera in cameras:
        path = selected.clip_set.files.get(camera)
        for start, end, reason in hole_intervals(selected, clip_holes.get(path, ()) if path is not None else ()):
            gaps.append(CoverageGap(camera, selected.clip_set.timestamp, offset + start, offset + end, reason))
    return sorted(gaps, key=lambda gap: (gap.start, gap.camera.value))


def unreadable_clips(
    selected_sets: Iterable[SelectedSet], cameras: Collection[Camera], clip_readability: Dict[Path, bool]
) -> List[Path]:
    """The clips of the rendered cameras that cannot be read."""
    return sorted({
        path for selected in selected_sets for camera, path in selected.clip_set.files.items()
        if camera in cameras and not clip_readability.get(path, True)
    })


def _already_reported(gap: CoverageGap, reported: Iterable[CoverageGap]) -> bool:
    """True when ``reported`` covers ``gap``, apart from rounding at its start."""
    return any(
        known.camera == gap.camera
        and known.start <= gap.start + COVERAGE_TOLERANCE_SECONDS
        and known.start < gap.end
        and known.end >= gap.end - 0.001
        for known in reported
    )


class RenderReporter(Protocol):
    def handle_render_event(self, event: RenderEvent) -> None:
        ...


# ffprobe is I/O bound (process startup + JSON parse). 4 concurrent workers is
# the knee on a typical laptop without melting the kernel scheduler — the
# probe-cache already prevents re-probing duplicate paths within a run, so the
# workload is essentially "N unique files × ~50–200 ms each". Override via
# the ``TESCAM_PROBE_JOBS`` environment variable when measuring.
_PROBE_MAX_WORKERS_DEFAULT = 4


def _probe_max_workers() -> int:
    raw = os.environ.get("TESCAM_PROBE_JOBS")
    if raw is not None:
        try:
            value = int(raw)
        except ValueError:
            value = _PROBE_MAX_WORKERS_DEFAULT
        if value >= 1:
            return value
    return _PROBE_MAX_WORKERS_DEFAULT


_K = TypeVar("_K", bound=Hashable)
_V = TypeVar("_V")


def _concurrent_probe(
    jobs: Sequence[Tuple[_K, Callable[[], _V]]],
    *,
    max_workers: Optional[int] = None,
) -> Dict[_K, _V]:
    """Run probe callables concurrently; return ``{key: result}`` for each.

    ``jobs`` is a sequence of ``(key, fn)`` pairs. Each ``fn`` is invoked in a
    worker thread; results are gathered into a dict keyed by ``key``. Order is
    irrelevant — callers reduce results into their own collections.

    Sized for I/O-bound workloads (ffprobe subprocesses release the GIL during
    the system call). Falls back to a single-thread pool when only one job
    needs probing so the executor overhead does not dominate.
    """
    if not jobs:
        return {}
    workers = max_workers if max_workers is not None else _probe_max_workers()
    workers = max(1, min(workers, len(jobs)))
    if workers == 1:
        return {key: fn() for key, fn in jobs}
    results: Dict[_K, _V] = {}
    group = ProcessGroup()

    def run(fn: Callable[[], _V]) -> _V:
        with group.member():
            return fn()

    pool = ThreadPoolExecutor(max_workers=workers, thread_name_prefix="tescam-probe")
    try:
        futures = {pool.submit(run, fn): key for key, fn in jobs}
        for future in futures:
            key = futures[future]
            results[key] = future.result()
    except BaseException:
        # Ctrl-C or a failed probe: do not work through the queue first.
        pool.shutdown(wait=False, cancel_futures=True)
        group.cancel()
        raise
    pool.shutdown()
    return results


def clip_set_duration(
    clip_set: ClipSet,
    ffprobe: Path,
    duration_cache: Optional[Dict[Path, float]] = None,
    media_probe: Optional[MediaProbe] = None,
    unanswered: Optional[List[FfmpegRuntimeError]] = None,
) -> float:
    """Length of the longest camera whose length is known, else 60 s.

    ``unanswered`` collects the clips that ffprobe gave no answer for; without it
    the first one is raised.
    """
    return _known_set_duration(clip_set, ffprobe, duration_cache, media_probe, unanswered) or DEFAULT_DURATION_SECONDS


def _known_set_duration(
    clip_set: ClipSet,
    ffprobe: Path,
    duration_cache: Optional[Dict[Path, float]],
    media_probe: Optional[MediaProbe],
    unanswered: Optional[List[FfmpegRuntimeError]],
) -> float:
    """``clip_set_duration``, or 0 when no camera has a readable length."""
    probe = media_probe or MediaProbe()
    max_duration = 0.0
    for clip_path in clip_set.files.values():
        if not clip_path.exists():
            continue
        duration = duration_cache.get(clip_path) if duration_cache is not None else None
        if duration is None:
            try:
                duration = probe.duration(ffprobe, clip_path)
            except FfmpegRuntimeError as exc:
                if unanswered is None:
                    raise
                unanswered.append(exc)
                continue
            if duration is None:
                continue
            if duration_cache is not None:
                duration_cache[clip_path] = duration
        max_duration = max(max_duration, duration)
    return max_duration


def sets_that_can_end_last(clip_sets: Sequence[ClipSet]) -> List[ClipSet]:
    """The sets whose length matters for the end of the recordings."""
    last_start = max(clip_set.instant for clip_set in clip_sets)
    return [
        clip_set for clip_set in clip_sets
        if (last_start - clip_set.instant).total_seconds() < MAX_CLIP_SECONDS
    ]


def select_clip_sets(
    clip_sets: Iterable[ClipSet],
    start_time: datetime,
    end_time: datetime,
    ffprobe: Path,
    media_probe: Optional[MediaProbe] = None,
) -> List[SelectedSet]:
    """Select clip-sets recorded while the clock showed ``start_time`` to ``end_time``."""
    clip_sets = list(clip_sets)
    windows = clip_sets[0].clock.windows(start_time, end_time) if clip_sets else []
    return select_in_windows(clip_sets, windows, ffprobe, media_probe)


def select_in_windows(
    clip_sets: Sequence[ClipSet],
    windows: Sequence[Stretch],
    ffprobe: Path,
    media_probe: Optional[MediaProbe] = None,
) -> List[SelectedSet]:
    """Select clip-sets that overlap ``windows``, stretches of real time in order.

    Probes ``clip_set_duration`` concurrently across clip-sets — that's the
    pre-flight phase on every render. The shared ``duration_cache`` would
    otherwise serialize per-path probes; the cache is still populated as
    each ``clip_set_duration`` call resolves, so subsequent same-path lookups
    inside the per-set walk hit the cache.

    A clip that ffprobe gives no answer for stops the run only when its clip-set
    is part of the range. No clip is longer than ``MAX_CLIP_SECONDS``, so a set
    that starts that long before the range needs no probe.
    """
    if not windows:
        return []
    materialized = [
        clip_set for clip_set in clip_sets
        if clip_set.instant < windows[-1][1]
        and (windows[0][0] - clip_set.instant).total_seconds() < MAX_CLIP_SECONDS
    ]

    duration_cache: Dict[Path, float] = {}
    unanswered: List[List[FfmpegRuntimeError]] = [[] for _ in materialized]
    duration_jobs: List[Tuple[int, Callable[[], float]]] = [
        (
            index,
            (lambda cs=clip_set, i=index: _known_set_duration(cs, ffprobe, duration_cache, media_probe, unanswered[i])),
        )
        for index, clip_set in enumerate(materialized)
    ]
    durations = _concurrent_probe(duration_jobs)

    selected: List[SelectedSet] = []
    for window_start, window_end in windows:
        for index, clip_set in enumerate(materialized):
            duration = durations[index] or DEFAULT_DURATION_SECONDS
            trim_start = max(0.0, (window_start - clip_set.instant).total_seconds())
            trim_end = min(duration, (window_end - clip_set.instant).total_seconds())
            if trim_end - trim_start <= SHORTEST_PASSAGE_SECONDS:
                continue
            if unanswered[index]:
                raise unanswered[index][0]
            selected.append(
                SelectedSet(
                    clip_set=clip_set,
                    duration=duration,
                    trim_start=trim_start,
                    trim_end=trim_end,
                    duration_assumed=not durations[index],
                )
            )
    return selected


def assumed_length_lines(selected_sets: Iterable[SelectedSet]) -> List[str]:
    """Plan lines about clip sets whose length is a guess."""
    stamps = [item.clip_set.timestamp for item in selected_sets if item.duration_assumed]
    if not stamps:
        return []
    shown = ", ".join(stamps[:5]) + (f" and {len(stamps) - 5} more" if len(stamps) > 5 else "")
    return [
        f"  Assumed: the length of {len(stamps)} clip set(s) could not be read; "
        f"{DEFAULT_DURATION_SECONDS:g} s is assumed: {shown}"
    ]


# Rough size of the movie compared with the clips it is made of. Used only for a
# warning before the start; during the render the size of the finished parts counts.
_SIZE_FACTORS = {"lossless": 4.0, "review": 0.3, "share": 0.1}
_SIZE_FACTOR_DEFAULT = 1.0


@dataclass(frozen=True)
class DiskSpace:
    """Free bytes for the parts and for the movie, which can share one volume."""

    work_free: int
    output_free: int
    shared: bool

    def is_enough(self, parts: float, movie: float) -> bool:
        if self.shared:
            return parts + movie <= self.work_free
        return parts <= self.work_free and movie <= self.output_free


def disk_space(workdir: Path, output_folder: Path) -> Optional[DiskSpace]:
    try:
        work, output = _existing_folder(workdir), _existing_folder(output_folder)
        work_usage, output_usage = shutil.disk_usage(work), shutil.disk_usage(output)
        # Volumes of one APFS container have their own numbers but share the space.
        same = os.stat(work).st_dev == os.stat(output).st_dev or work_usage == output_usage
    except OSError:
        return None
    return DiskSpace(work_usage.free, output_usage.free, same)


def _existing_folder(folder: Path) -> Path:
    return next((item for item in (folder, *folder.parents) if item.is_dir()), folder)


def _size_text(size: float) -> str:
    return f"{size / 1e9:.1f} GB" if size >= 1e9 else f"{max(1.0, size / 1e6):.0f} MB"


def space_lines(
    workdir: Optional[Path], output_file: Path, selected_sets: Iterable[SelectedSet], cameras: Sequence[Camera], mode: str
) -> List[str]:
    """Plan lines about the work directory and the room that the export needs."""
    folder = workdir or Path(gettempdir())
    space = disk_space(folder, output_file.parent)
    if space is None:
        return [f"  Work:   parts go to {folder}"]
    where = "the same volume as the movie" if space.shared else f"{_size_text(space.output_free)} free for the movie"
    lines = [f"  Work:   parts go to {folder} ({_size_text(space.work_free)} free, {where})"]
    source = 0.0
    for selected in selected_sets:
        for camera in cameras:
            path = selected.clip_set.files.get(camera)
            try:
                size = path.stat().st_size if path is not None else 0
            except OSError:
                continue
            source += size * selected.rendered_duration / selected.duration
    expected = source * _SIZE_FACTORS.get(mode, _SIZE_FACTOR_DEFAULT)
    if not space.is_enough(expected, expected):
        lines.append(
            f"          Warning: the parts and the movie may need about {_size_text(expected)} each, more than is free. "
            "Use --workdir and -o to choose other places."
        )
    return lines


def _require_space(workdir: Path, output_folder: Path, rendered: int, done: float, left: float) -> None:
    """Stop when the parts so far show that the rest or the joined movie cannot fit."""
    problem = _lacks_space(workdir, output_folder, rendered, done, left)
    if problem is not None:
        raise RuntimeError(problem)


def _lacks_space(
    workdir: Path, output_folder: Path, rendered: int, done: float, left: float
) -> Optional[str]:
    """What to say when the rest or the joined movie cannot fit, else ``None``.

    ``done`` and ``left`` are seconds of the movie. The rest counts only four fifths
    of the average, because a later scene can be simpler.
    """
    space = disk_space(workdir, output_folder)
    if space is None or done <= 0:
        return None
    rest = 0.8 * rendered * left / done
    if space.is_enough(rest, rendered + rest):
        return None
    return (
        f"There is not enough free space to finish: the movie will take about {_size_text(rendered + rest)} and "
        f"needs that once more for its parts. {_size_text(space.work_free)} is free in {workdir} and "
        f"{_size_text(space.output_free)} in {output_folder}. Free some space, or choose other places with "
        "--workdir and -o."
    )



# Output colour policy: limited-range BT.709 SDR, labelled completely (matrix, primaries,
# transfer, range) so players do not guess. Every camera (and every black placeholder)
# is converted to it explicitly, before the tiles meet, from its own tags: BT.601 and
# full-range sources are converted, untagged ones are first labelled BT.709. Left to
# ffmpeg's link negotiation the matrix of the whole movie depended on which inputs
# happened to be real (measured: a missing camera turned the output into untagged
# BT.601 values). The labels go on the frames (setparams) because encoder options such
# as -color_trc are not written by every ffmpeg/encoder pair. Numbers:
# docs/architecture/orientation-colour-measurements.md.
OUTPUT_COLOUR_LABEL = "setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv"
CONVERT_TO_OUTPUT_COLOUR = "scale=out_color_matrix=bt709:out_range=tv," + OUTPUT_COLOUR_LABEL + ",format=yuv420p"

# Widen (or heighten) anamorphic pixels to square ones; a no-op for 1:1 or unset SAR.
# A shape that would stretch the picture beyond ``MAX_CLIP_SIDE_PIXELS`` is not applied.
SQUARE_PIXELS = (
    f"scale=w='if(gt(sar,1)*lte(iw*sar,{MAX_CLIP_SIDE_PIXELS}),round(iw*sar),iw)'"
    f":h='if(lt(sar,1)*lte(ih,{MAX_CLIP_SIDE_PIXELS}*sar),round(ih/sar),ih)',setsar=1,"
)

# FFmpeg releases differ in the matrix they take for a clip that names none.
UNTAGGED_IS_BT709 = "setparams=colorspace=bt709,"


def probe_dimensions_for_selection(
    ffprobe: Path,
    selected_sets: Iterable[SelectedSet],
    media_probe: Optional[MediaProbe] = None,
) -> Dict[Camera, Dimensions]:
    """The largest width and height of each camera over the selection, probed in parallel.

    A clip that gives no size does not count, and a small clip never decides the
    cell of a larger one.
    """
    probe = media_probe or MediaProbe()
    jobs: List[Tuple[Tuple[Camera, Path], Callable[[], Optional[Dimensions]]]] = []
    for selected in selected_sets:
        for camera, clip_path in selected.clip_set.files.items():
            if clip_path.exists():
                jobs.append(((camera, clip_path), (lambda p=clip_path: probe.dimensions(ffprobe, p))))
    dimensions: Dict[Camera, Dimensions] = {}
    for (camera, _), size in _concurrent_probe(jobs).items():
        if size is None:
            continue
        known = dimensions.get(camera, size)
        dimensions[camera] = Dimensions(max(known.width, size.width), max(known.height, size.height))
    return dimensions



def resolve_selection_fps(
    ffprobe: Path,
    selected_sets: Iterable[SelectedSet],
    cameras: Optional[Iterable[Camera]] = None,
    media_probe: Optional[MediaProbe] = None,
) -> ResolvedFrameRate:
    """Resolve the export rate with the shared rule in ``frame_rate``.

    Every readable clip of the rendered ``cameras`` (all cameras when ``None``)
    in the selected sets contributes its declared rate.
    """
    probe = media_probe or MediaProbe()
    wanted = set(cameras) if cameras is not None else None
    paths: List[Path] = []
    seen = set()
    for selected in selected_sets:
        for camera in MIXED_CAMERA_ORDER:
            clip_path = selected.clip_set.files.get(camera)
            if clip_path is None or clip_path in seen or (wanted is not None and camera not in wanted):
                continue
            seen.add(clip_path)
            if clip_path.exists():
                paths.append(clip_path)
    jobs = [(path, (lambda p=path: _declared_rate(probe, ffprobe, p))) for path in paths]
    rates = _concurrent_probe(jobs)
    return resolve_export_fps([rates[path] for path in paths])


def _declared_rate(probe: MediaProbe, ffprobe: Path, path: Path) -> Optional[float]:
    if not probe.has_video_stream(ffprobe, path):
        return None
    return probe.fps_metadata(ffprobe, path)


def prepare_workdir(workdir: Optional[Path]) -> tuple[Path, bool]:
    # The list of parts that FFmpeg joins cannot name such a path, so stop before the render.
    validate_ffconcat_path((workdir or Path(gettempdir())).resolve())
    if workdir is None:
        created = Path(mkdtemp(prefix=WORKDIR_PREFIX))
        return created, False
    workdir.mkdir(parents=True, exist_ok=True)
    return workdir.resolve(), True



def compose(
    plan: ComposePlan,
    output_conflict: OutputConflictPolicy = OutputConflictPolicy.OVERWRITE,
    protected_sources: Sequence[Path] = (),
    output_base: Optional[Path] = None,
    published: Optional[List[Path]] = None,
    occupied: Optional[List[Path]] = None,
) -> Path:
    """Render and publish. ``published`` (optional) receives the path actually
    published, so a caller interrupted right after publication can still say so.
    ``occupied`` (optional) receives the names that were taken at that moment."""
    media_probe = plan.media_probe or MediaProbe()
    reporter = plan.render_reporter
    target = output_base or plan.output_file
    suffix = plan.output_file.suffix or ".tmp"
    check_destination(target, output_conflict, suffix)
    plan.workdir.mkdir(parents=True, exist_ok=True)
    clip_readability = collect_clip_readability(plan.ffprobe, plan.selected_sets, media_probe=media_probe)
    unreadable_paths = unreadable_clips(plan.selected_sets, plan.layout.cameras, clip_readability)

    emit_render_event(
        reporter,
        RenderStarted(
            ffmpeg=plan.ffmpeg,
            ffprobe=plan.ffprobe,
            canvas_width=plan.layout.canvas_width,
            canvas_height=plan.layout.canvas_height,
            layout=plan.layout.kind.value,
            fps=plan.fps,
            mode=plan.encoder.label,
            selected_count=len(plan.selected_sets),
        ),
    )
    if unreadable_paths:
        emit_render_event(reporter, RenderUnreadableClips(paths=unreadable_paths))
    if not any(_clips_in_use(plan, selected, clip_readability) for selected in plan.selected_sets):
        raise RuntimeError("None of the selected clips can be read, so there is nothing to render.")
    clip_durations = collect_clip_durations(plan.ffprobe, plan.selected_sets, clip_readability, media_probe=media_probe)
    first_pictures = collect_first_pictures(
        plan.ffprobe, plan.selected_sets, clip_readability, media_probe=media_probe
    )
    gaps = coverage_gaps(
        plan.selected_sets, plan.layout.cameras, clip_readability, clip_durations, first_pictures=first_pictures
    )
    if gaps:
        emit_render_event(reporter, RenderCoverageGaps(gaps=gaps))

    untagged = {
        path for selected in plan.selected_sets for path in _clips_in_use(plan, selected, clip_readability)
        if not media_probe.has_colour_matrix(plan.ffprobe, path)
    }
    file_starts = {
        path: media_probe.file_start(plan.ffprobe, path)
        for selected in plan.selected_sets for path in _clips_in_use(plan, selected, clip_readability)
    }
    rotations = {
        path: turn for path in file_starts if (turn := media_probe.oblique_rotation(plan.ffprobe, path)) is not None
    }
    frame_counts = part_frame_counts([item.trim_end - item.trim_start for item in plan.selected_sets], plan.fps)
    meter = _ProgressMeter(reporter, frame_counts, plan.fps)
    runner = plan.ffmpeg_runner or FfmpegRunner(on_frame=meter.frames_written)
    key = _render_key(plan, clip_readability, untagged, file_starts, rotations, frame_counts)
    finished = _find_finished_parts(plan.workdir, key, frame_counts)
    if finished is not None:
        emit_render_event(reporter, RenderPartsReused(folder=finished.folder))
        if finished.unreadable:
            emit_render_event(reporter, RenderUnreadableClips(paths=finished.unreadable))
        if finished.gaps:
            emit_render_event(reporter, RenderCoverageGaps(gaps=finished.gaps))
    else:
        finished = _render_parts(
            plan, runner, media_probe, meter, frame_counts, untagged, file_starts, rotations, clip_readability,
            clip_durations, gaps, target.parent,
        )
        _record_finished_parts(finished, key)
    emit_render_event(reporter, RenderConcatStarted())
    part_sizes = [_size_of(path) for path in finished.paths]
    if not all(part_sizes):
        raise RuntimeError("A finished part is missing, empty or unreadable. Nothing was published.")
    _require_space(plan.workdir, target.parent, sum(part_sizes), done=1.0, left=0.0)

    # A saved run can be joined again. Give each attempt its own list.
    with NamedTemporaryFile(
        mode="w", encoding="utf-8", newline="\n", dir=finished.folder, prefix="concat_", suffix=".txt", delete=False,
    ) as handle:
        concat_file = Path(handle.name)
        for part_path in finished.paths:
            handle.write(f"file '{ffconcat_path(part_path)}'\n")

    if published is None:
        published = []
    with atomic_output_target(
        target, suffix=suffix, policy=output_conflict, protected_sources=protected_sources,
        published=published, occupied=occupied,
    ) as temp_output_file:
        concat_command = [
            str(plan.ffmpeg),
            "-y",
            "-hide_banner",
            *render_log_args(plan.loglevel),
            "-nostdin",
            "-f",
            "concat",
            "-safe",
            "0",
            "-i",
            str(concat_file),
            "-c",
            "copy",
            "-movflags",
            "+faststart",
            str(temp_output_file),
        ]
        logged_errors = runner.run(concat_command)
        if logged_errors:
            warn_logged_errors("joining the parts", logged_errors)
        # FFmpeg leaves out a part that it cannot read and still ends normally.
        joined = media_probe.frame_count(plan.ffprobe, temp_output_file)
        if _is_short(joined, sum(frame_counts)) and None in finished.frames:
            # The short part may be the one that could not be counted: a new run must not reuse it.
            (finished.folder / FINISHED_RECORD).unlink(missing_ok=True)
        _require_complete_join(joined, sum(frame_counts), bool(logged_errors))
    (finished.folder / FINISHED_RECORD).unlink(missing_ok=True)
    return published[0]


# Written into the folder of a run once all its parts are complete, and removed when
# the movie is published. So it marks parts that only have to be joined.
FINISHED_RECORD = "finished.json"
# A saved part can predate the rule that keeps the last frame of a gap black.
FINISHED_RECORD_VERSION = 5


@dataclass(frozen=True)
class _FinishedParts:
    folder: Path
    paths: List[Path]
    frames: List[Optional[int]]
    unreadable: List[Path]  # found while rendering
    gaps: List[CoverageGap]  # found while rendering


class _ProgressMeter:
    """Turns the frame numbers of one part into the progress of the whole render."""

    def __init__(self, reporter: Optional[RenderReporter], frame_counts: Sequence[int], fps: float) -> None:
        self._reporter = reporter
        self._boundaries = list(accumulate(frame_counts, initial=0))
        self._fps = fps
        self._started: Optional[float] = None
        self._index = 0  # no part is being rendered
        self._reported = False

    def start_part(self, index: int) -> None:
        if self._started is None:
            self._started = time.monotonic()
        self._index = index
        self._reported = False

    def end_part(self) -> None:
        self._index = 0
        if self._reported:
            emit_render_event(self._reporter, RenderProgressEnded())

    def frames_written(self, frames: int) -> None:
        if self._index == 0 or self._started is None or frames <= 0:
            return
        done = min(self._boundaries[self._index - 1] + frames, self._boundaries[self._index])
        total = self._boundaries[-1]
        rate = done / max(0.001, time.monotonic() - self._started)
        self._reported = True
        emit_render_event(
            self._reporter,
            RenderProgress(
                index=self._index,
                total=len(self._boundaries) - 1,
                fraction=done / total,
                speed=rate / self._fps,
                remaining_seconds=(total - done) / rate,
            ),
        )


class IncompletePartError(RuntimeError):
    """A part fell short of the plan. The others can still hold usable footage."""

    def __init__(self, message: str, *, has_earlier_parts: bool):
        super().__init__(message)
        self.has_earlier_parts = has_earlier_parts


def _render_parts(
    plan: ComposePlan,
    runner: FfmpegRunner,
    media_probe: MediaProbe,
    meter: _ProgressMeter,
    frame_counts: Sequence[int],
    untagged: Collection[Path],
    file_starts: Dict[Path, float],
    rotations: Dict[Path, DisplayRotation],
    clip_readability: Dict[Path, bool],
    clip_durations: Dict[Path, Optional[float]],
    reported_gaps: Sequence[CoverageGap],
    output_folder: Path,
) -> _FinishedParts:
    """Render every part. ``clip_readability`` is corrected where a clip turns out to be dead."""
    reporter = plan.render_reporter
    # A folder of its own per run: two runs may share one named work directory.
    run_dir = Path(mkdtemp(prefix="run_", dir=plan.workdir))
    parts_dir = run_dir / "parts"
    parts_dir.mkdir()
    finished = _FinishedParts(run_dir, [], [], [], [])
    seconds = [item.trim_end - item.trim_start for item in plan.selected_sets]
    decoded_ends: Dict[Path, float] = {}
    # Only failed size reads need another look. Recheck all parts before
    # refusing a render for lack of space and again before joining them.
    rendered = 0
    unmeasured: set[Path] = set()

    def report_gaps(gaps: List[CoverageGap]) -> None:
        if gaps:
            finished.gaps.extend(gaps)
            emit_render_event(reporter, RenderCoverageGaps(gaps=gaps))

    for index, selected in enumerate(plan.selected_sets, start=1):
        part_path = parts_dir / f"{index:06d}_{selected.clip_set.timestamp}.{plan.encoder.output_extension}"
        emit_render_event(
            reporter,
            RenderPartStarted(
                index=index,
                total=len(plan.selected_sets),
                timestamp=selected.clip_set.timestamp,
                trim_start=selected.trim_start,
                trim_end=selected.trim_end,
            ),
        )
        clips_in_use = _clips_in_use(plan, selected, clip_readability)
        _require_clips(clips_in_use)
        holes = _collect_holes(plan.ffprobe, clips_in_use, media_probe.picture_holes)
        offset = sum(seconds[: index - 1])
        known_holes = hole_gaps(selected, plan.layout.cameras, holes, offset)
        report_gaps([gap for gap in known_holes if not _already_reported(gap, reported_gaps)])

        ends_in_part = {p: decoded_ends.get(p, clip_durations.get(p)) for p in clips_in_use}

        def render() -> List[str]:
            command = build_part_command(
                plan, selected, part_path, clip_readability,
                frame_count=frame_counts[index - 1], untagged=untagged, file_starts=file_starts, clip_holes=holes,
                clip_durations=ends_in_part, rotations=rotations,
            )
            command = with_graph_in_file(command, parts_dir)
            meter.start_part(index)
            try:
                return runner.run(command)
            finally:
                meter.end_part()

        try:
            logged_errors = render()
        except FfmpegRuntimeError:
            _require_clips(clips_in_use)
            # One clip without a single picture that decodes stops FFmpeg, whatever
            # its index says. It is unreadable; the other cameras keep playing.
            ends = collect_decoded_ends(plan.ffprobe, clips_in_use, media_probe)
            dead = sorted(path for path, end in ends.items() if end <= 0.0)
            clip_readability.update({path: False for path in dead})
            if not dead or not any(_clips_in_use(plan, item, clip_readability) for item in plan.selected_sets):
                raise
            decoded_ends.update(ends)
            finished.unreadable.extend(dead)
            emit_render_event(reporter, RenderUnreadableClips(paths=dead))
            clips_in_use = _clips_in_use(plan, selected, clip_readability)
            logged_errors = render()
        # FFmpeg can end normally although an input went away while it was reading.
        _require_clips(clips_in_use)
        step = f"part {index}/{len(plan.selected_sets)} (clip {selected.clip_set.timestamp})"
        if logged_errors:
            warn_logged_errors(step, logged_errors)
            suspects = clips_in_use
        else:
            suspects = _clips_with_lost_pictures(plan.ffprobe, clips_in_use, clip_durations, media_probe)
        # Pictures that are stored but do not decode leave a hole as well. The part
        # shows a still picture there, so it is rendered again. Each attempt
        # can add gaps for a new camera only. This bounds the number of retries.
        examined: set[Path] = set()
        while unexamined := [path for path in suspects if path not in examined]:
            examined.update(unexamined)
            ends = collect_decoded_ends(plan.ffprobe, unexamined, media_probe)
            decoded_ends.update(ends)
            holes.update(_collect_holes(plan.ffprobe, ends, media_probe.decoded_holes))
            same = set(known_holes)  # nearly all of them, and there can be thousands
            new_holes = [
                gap for gap in hole_gaps(selected, plan.layout.cameras, holes, offset)
                if gap not in same and not _already_reported(gap, known_holes)
            ]
            earlier_end = any(
                end + NORMAL_END_GRACE_SECONDS < selected.trim_end
                and (ends_in_part.get(p) is None or end < ends_in_part[p] - 0.001)
                for p, end in ends.items()
            )
            if not new_holes and not earlier_end:
                break
            ends_in_part.update(ends)
            known_holes.extend(new_holes)
            report_gaps(new_holes)
            logged_errors = render()
            _require_clips(clips_in_use)
            if not logged_errors:
                break
            warn_logged_errors(f"{step}, rendered again without the lost pictures", logged_errors)
            suspects = clips_in_use
        frames = media_probe.frame_count(plan.ffprobe, part_path)
        if _is_short(frames, frame_counts[index - 1]):
            raise IncompletePartError(
                f"Part {index}/{len(plan.selected_sets)} (clip {selected.clip_set.timestamp}) is incomplete: "
                f"it has {frames} of {frame_counts[index - 1]} frames. Nothing was published.",
                has_earlier_parts=bool(finished.paths),
            )
        finished.frames.append(frames)
        finished.paths.append(part_path)
        size = _size_of(part_path)
        rendered += size
        if not size:
            unmeasured.add(part_path)
        if index < len(seconds):
            for path in unmeasured.copy():
                if size := _size_of(path):
                    rendered += size
                    unmeasured.remove(path)
            done, left = sum(seconds[:index]), sum(seconds[index:])
            if _lacks_space(plan.workdir, output_folder, rendered, done, left) is not None:
                sizes = {path: _size_of(path) for path in finished.paths}
                rendered = sum(sizes.values())
                unmeasured = {path for path, size in sizes.items() if not size}
                _require_space(plan.workdir, output_folder, rendered, done, left)

    if decoded_ends:
        # The first list of gaps trusted each clip's index. Report what changes with
        # the point where decoding really stopped.
        decoded_gaps = coverage_gaps(
            plan.selected_sets,
            plan.layout.cameras,
            {**clip_readability, **{path: end > 0.0 for path, end in decoded_ends.items()}},
            {**clip_durations, **decoded_ends},
        )
        known = [*reported_gaps, *finished.gaps]
        report_gaps([gap for gap in decoded_gaps if not _already_reported(gap, known)])
    return finished


def _collect_holes(
    ffprobe: Path, paths: Iterable[Path], find: Callable[[Path, Path], Sequence[PictureHole]]
) -> Dict[Path, Sequence[PictureHole]]:
    return dict(_concurrent_probe([(path, (lambda p=path: find(ffprobe, p))) for path in paths]))


def _size_of(path: Path) -> int:
    try:
        return path.stat().st_size
    except OSError:
        return 0


def _render_key(
    plan: ComposePlan,
    clip_readability: Dict[Path, bool],
    untagged: Collection[Path],
    file_starts: Dict[Path, float],
    rotations: Dict[Path, DisplayRotation],
    frame_counts: Sequence[int],
) -> str:
    """The same for two runs exactly when they render the same parts from the same files."""

    def signature(path: Path) -> List[object]:
        try:
            info = path.stat()
        except OSError:
            return [str(path)]
        return [str(path), info.st_size, info.st_mtime_ns]

    facts: List[object] = [FINISHED_RECORD_VERSION, signature(plan.ffmpeg)]
    for selected, count in zip(plan.selected_sets, frame_counts):
        facts.append(
            build_part_command(
                plan, selected, Path("part"), clip_readability,
                frame_count=count, untagged=untagged, file_starts=file_starts, rotations=rotations,
            )
        )
        facts.append([signature(path) for path in selected.clip_set.files.values()])
    return hashlib.sha256(json.dumps(facts).encode("ascii")).hexdigest()


def _record_finished_parts(finished: _FinishedParts, key: str) -> None:
    if not all(path.is_file() for path in finished.paths):
        return
    record = {
        "key": key,
        "parts": [
            {"name": path.name, "size": _size_of(path), "frames": frames}
            for path, frames in zip(finished.paths, finished.frames)
        ],
        "unreadable": [str(path) for path in finished.unreadable],
        "gaps": [[gap.camera.value, gap.clip_timestamp, gap.start, gap.end, gap.reason] for gap in finished.gaps],
    }
    (finished.folder / FINISHED_RECORD).write_text(json.dumps(record), encoding="ascii")


def _find_finished_parts(workdir: Path, key: str, frame_counts: Sequence[int]) -> Optional[_FinishedParts]:
    """The complete parts of an earlier run of exactly this render."""
    for path in sorted(workdir.glob(f"run_*/{FINISHED_RECORD}")):
        try:
            record = json.loads(path.read_text(encoding="ascii"))
            if record["key"] != key or len(record["parts"]) != len(frame_counts):
                continue
            parts = [path.parent / "parts" / Path(part["name"]).name for part in record["parts"]]
            if len(set(parts)) != len(parts) or not all(part.is_file() for part in parts):
                continue
            if [_size_of(part) for part in parts] != [part["size"] for part in record["parts"]]:
                continue
            # An earlier version did not compare a part with the plan.
            if any(_is_short(part["frames"], planned) for part, planned in zip(record["parts"], frame_counts)):
                continue
            return _FinishedParts(
                folder=path.parent,
                paths=parts,
                frames=[part["frames"] for part in record["parts"]],
                unreadable=[Path(item) for item in record["unreadable"]],
                gaps=[CoverageGap(Camera(camera), *rest) for camera, *rest in record["gaps"]],
            )
        except (OSError, ValueError, KeyError, TypeError):
            continue
    return None


def has_finished_parts(workdir: Path) -> bool:
    """Whether a run that did not publish its movie left complete parts here."""
    return any(workdir.glob(f"run_*/{FINISHED_RECORD}"))


def _clips_in_use(plan: ComposePlan, selected: SelectedSet, clip_readability: Dict[Path, bool]) -> List[Path]:
    """The clips of one part that are rendered as pictures, not as black."""
    paths = [selected.clip_set.files.get(camera) for camera in plan.layout.cameras]
    return [path for path in paths if path is not None and clip_readability.get(path, False)]


def _is_short(frames: Optional[int], planned: int) -> bool:
    """Whether a part lacks frames of the plan. Black cells are frames as well.

    A part whose frames cannot be counted passes here; the count of the joined movie
    still shows what it lacks.
    """
    return frames is not None and frames < planned


def _require_complete_join(joined: Optional[int], planned: int, errors_logged: bool) -> None:
    """Stop before publication when the joined movie holds less than the plan."""
    if joined is None:
        if not errors_logged:
            return
        problem = "FFmpeg logged errors and the result could not be checked"
    else:
        if joined >= planned:
            return
        problem = f"it has {joined} of {planned} frames"
    raise RuntimeError(f"The parts could not be joined into a complete movie: {problem}. Nothing was published.")


def _require_clips(paths: Iterable[Path]) -> None:
    """Stop when a clip that was readable at the start of the run no longer is."""
    for path in paths:
        try:
            if not path.is_file():
                raise FileNotFoundError("the file is no longer there")
            with path.open("rb") as handle:
                handle.read(1)
        except OSError as exc:
            raise RuntimeError(
                f"A source clip can no longer be read: {path} ({exc.strerror or exc}). "
                "The render was stopped because its footage would be missing from the movie."
            ) from exc


def part_frame_counts(durations: Sequence[float], fps: float) -> List[int]:
    """Frames each part contributes so the movie follows the selected intervals.

    Parts are encoded one by one and joined. Rounding every part up to whole
    frames adds up to a frame per part, so a long export would drift later and
    later against the footage (about 0.5 s over twenty 2-second parts at
    36.027 fps). Each part instead gets the difference of the rounded
    cumulative frame positions: the join of N parts is within half a frame of
    the selected total unless a part is shorter than a frame. Round half up
    and give every part at least one frame. Ignore rounding noise at half a
    frame so a clip is never asked for a frame it does not have.
    """
    # Such a part can take a frame more than its share. Later parts give it back as
    # far as they are long enough; what is left makes the movie longer (part_frames.json).
    counts: List[int] = []
    cumulative = 0.0
    emitted = 0
    for duration in durations:
        cumulative += max(0.0, duration)
        target = int(cumulative * fps + 0.5 + 1e-6)
        count = max(1, target - emitted)
        counts.append(count)
        emitted += count
    return counts


def emit_render_event(reporter: Optional[RenderReporter], event: RenderEvent) -> None:
    if reporter is not None:
        reporter.handle_render_event(event)


# A damaged clip can log an error per frame; the first ones say where it began.
LOGGED_ERROR_LINES_SHOWN = 5


def warn_logged_errors(step: str, lines: Sequence[str]) -> None:
    """Say on stderr that FFmpeg finished ``step`` with exit code 0 but logged errors."""
    print(f"Warning: FFmpeg finished {step} but logged errors; picture may be missing or damaged:", file=sys.stderr)
    for line in lines[:LOGGED_ERROR_LINES_SHOWN]:
        print(f"  {line}", file=sys.stderr)
    if len(lines) > LOGGED_ERROR_LINES_SHOWN:
        print(f"  ... {len(lines) - LOGGED_ERROR_LINES_SHOWN} more", file=sys.stderr)



def _within_any(intervals: Sequence[Tuple[float, float]]) -> str:
    """FFmpeg expression: whether ``t`` lies in one of the intervals, which are in order.

    It halves the list at every step. FFmpeg refuses a plain sum of about a hundred terms.
    """
    if not intervals:
        return ""
    if len(intervals) == 1:
        return "gte(t,{})*lt(t,{})".format(*map(_fmt_float, intervals[0]))
    middle = len(intervals) // 2
    return "if(lt(t,{}),{},{})".format(
        _fmt_float(intervals[middle][0]), _within_any(intervals[:middle]), _within_any(intervals[middle:])
    )


def build_part_command(
    plan: ComposePlan,
    selected: SelectedSet,
    part_path: Path,
    clip_readability: Optional[Dict[Path, bool]] = None,
    frame_count: Optional[int] = None,
    untagged: Collection[Path] = (),
    file_starts: Optional[Dict[Path, float]] = None,
    clip_holes: Optional[Dict[Path, Sequence[PictureHole]]] = None,
    clip_durations: Optional[Dict[Path, Optional[float]]] = None,
    rotations: Optional[Dict[Path, DisplayRotation]] = None,
) -> List[str]:
    """FFmpeg command for one part.

    A camera is black only when it has no clip or ``clip_readability`` says that
    the clip was unreadable. A clip that disappeared later stays an input, so
    that its loss is an error and not a black cell. ``untagged`` names the clips
    without a colour matrix, ``file_starts`` the seconds before a clip's file holds
    anything, ``clip_holes`` the stretches without pictures, and ``clip_durations``
    the end of each camera on the original clock.
    """
    input_args: List[str] = []
    filter_parts: List[str] = []
    labels: List[str] = []
    fps_text = _fmt_float(plan.fps)
    trim_start = _fmt_float(selected.trim_start)
    # A part shorter than one frame shows the picture at its start.
    part_end = selected.trim_end - selected.trim_start
    length = max(part_end, 1.0 / plan.fps)
    is_short = length > part_end
    trim_end = _fmt_float(selected.trim_start + length)
    # Resample from before the cut so that the picture on screen at the cut
    # survives, even when it is the last one. Trim the extra whole output
    # frames after padding. No later picture moves relative to the cut.
    lead = min(selected.trim_start, LONGEST_USUAL_PICTURE_SECONDS + NORMAL_END_GRACE_SECONDS)
    lead_frames = math.ceil(lead * plan.fps)
    cut_from = _fmt_float(max(0.0, selected.trim_start - lead_frames / plan.fps))

    for input_index, camera in enumerate(plan.layout.cameras):
        clip_path = selected.clip_set.files.get(camera)
        cell = plan.layout.cell_by_camera[camera]
        clip_is_usable = bool(
            clip_path
            and (clip_readability.get(clip_path, True) if clip_readability is not None else True)
        )
        turn = (rotations or {}).get(clip_path) if clip_path is not None else None
        if clip_is_usable and clip_path is not None:
            if turn is not None:
                input_args.extend(["-display_rotation:v:0", "0"])
            file_start = (file_starts or {}).get(clip_path, 0.0)
            if file_start > 0.0:
                # FFmpeg moves the first thing in a file to the start; it belongs at its own time.
                input_args.extend(["-itsoffset", _fmt_float(file_start)])
            input_args.extend([*CLIP_INPUT_ARGS, "-i", str(clip_path)])
        else:
            input_args.extend(
                [
                    "-f",
                    "lavfi",
                    "-r",
                    fps_text,
                    "-i",
                    # ``-t`` would round to the nearest frame. The source itself makes every
                    # frame that begins before the end, like the one behind a real clip.
                    f"color=size={cell.width}x{cell.height}:rate={fps_text}:color=black"
                    f":duration={_fmt_float(length)}",
                ]
            )
        label = f"v{input_index}"
        labels.append(f"[{label}]")
        # Whole quarter turns use autorotation. At other angles, FFmpeg
        # would crop the corners. Turn the square pixels into the planned
        # rectangle once, reversing the vertical axis first for a reflection.
        rotate = ""
        if turn is not None:
            flip = "vflip," if turn.flip_y else ""
            rotate = f"{flip}rotate={turn.radians:.12f}:ow={turn.size.width}:oh={turn.size.height}:c=black,"
        fit = (
            SQUARE_PIXELS + rotate
            + "scale={}:{}:flags=lanczos:force_original_aspect_ratio=decrease,".format(cell.width, cell.height)
            + "pad={}:{}:(ow-iw)/2:(oh-ih)/2:black,setsar=1,".format(cell.width, cell.height)
            + CONVERT_TO_OUTPUT_COLOUR
        )
        if clip_is_usable and clip_path is not None:
            if clip_path in untagged:
                fit = UNTAGGED_IS_BT709 + fit
            # ``fps`` repeats the last picture until the next one comes. Where that is
            # a hole, the black source shows through up to the true start of the
            # next picture, even when the resampler rounds it back a frame.
            holes = _within_any([
                (start, end)
                for start, end, _ in hole_intervals(selected, (clip_holes or {}).get(clip_path, ()))
            ])
            # Cover a partial output frame as well. The overlay enforces
            # the exact exclusive end on the original clock.
            duration = (clip_durations or {}).get(clip_path)
            enabled = [f"1-({holes})"] if holes else []
            padding = NORMAL_END_GRACE_SECONDS
            if duration is not None:
                until = duration + NORMAL_END_GRACE_SECONDS - selected.trim_start
                if until < length:
                    enabled.append(f"lt(t,{_fmt_float(max(0, until))})")
                padding += 1.0 / plan.fps
            filter_parts.append(
                "color=c=black:s={w}x{h}:r={fps}:d={dur},format=yuv420p,{colour}[bg{i}];"
                "[{i}:v]trim=start={cut}:end={te},"
                "setpts=PTS-({ts}-{lead}/{fps})/TB,fps={fps}:start_time=0{round},"
                "tpad=stop_mode=clone:stop_duration={grace},trim=start_frame={lead},setpts=PTS-STARTPTS,{fit}[raw{i}];"
                "[bg{i}][raw{i}]overlay=eof_action=pass:repeatlast=0{shown},setsar=1[{label}]".format(
                    w=cell.width,
                    h=cell.height,
                    fps=fps_text,
                    dur=_fmt_float(length),
                    i=input_index,
                    ts=trim_start,
                    te=trim_end,
                    cut=cut_from,
                    lead=lead_frames,
                    round=":round=up" if is_short else "",
                    fit=fit,
                    colour=OUTPUT_COLOUR_LABEL,
                    grace=_fmt_float(padding),
                    shown=":enable='" + "*".join(f"({term})" for term in enabled) + "'" if enabled else "",
                    label=label,
                )
            )
        else:
            # As long as the part, counted from its start: cut out of the clip set's time,
            # it could lack a frame, which nothing makes up for when every cell is black.
            filter_parts.append("[{}:v]setpts=PTS-STARTPTS,{}[{}]".format(input_index, fit, label))

    layout_tokens = []
    for camera in plan.layout.cameras:
        cell = plan.layout.cell_by_camera[camera]
        layout_tokens.append(f"{cell.x}_{cell.y}")
    filter_parts.append(
        "{}xstack=inputs={}:layout={}:fill=black,format=yuv420p,{}[vout]".format(
            "".join(labels),
            len(labels),
            "|".join(layout_tokens),
            OUTPUT_COLOUR_LABEL,
        )
    )

    return [
        str(plan.ffmpeg),
        "-y",
        "-hide_banner",
        *render_log_args(plan.loglevel),
        "-nostdin",
        *input_args,
        "-filter_complex",
        ";".join(filter_parts),
        "-map",
        "[vout]",
        "-an",
        "-r",
        fps_text,
        *(["-frames:v", str(frame_count)] if frame_count is not None else []),
        *plan.encoder.args,
        str(part_path),
    ]


def collect_clip_readability(
    ffprobe: Path,
    selected_sets: Iterable[SelectedSet],
    media_probe: Optional[MediaProbe] = None,
) -> Dict[Path, bool]:
    """Return ``{path: True/False}`` for every unique clip path in the selection.

    Existence and ``has_video_stream`` checks for each unique path run
    concurrently. ``False`` is recorded for missing files without invoking
    ffprobe (matches the sequential semantics).
    """
    probe = media_probe or MediaProbe()
    unique_paths: Dict[Path, bool] = {}
    order: List[Path] = []
    for selected in selected_sets:
        for clip_path in selected.clip_set.files.values():
            if clip_path in unique_paths:
                continue
            order.append(clip_path)
            unique_paths[clip_path] = False  # placeholder; resolved below

    if not order:
        return {}

    jobs: List[Tuple[Path, Callable[[], bool]]] = []
    for clip_path in order:
        if not clip_path.exists():
            unique_paths[clip_path] = False
            continue
        jobs.append((clip_path, (lambda p=clip_path: probe.has_video_stream(ffprobe, p))))

    if jobs:
        probed = _concurrent_probe(jobs)
        for clip_path, value in probed.items():
            unique_paths[clip_path] = bool(value)

    return unique_paths



def collect_clip_durations(
    ffprobe: Path,
    selected_sets: Iterable[SelectedSet],
    clip_readability: Dict[Path, bool],
    media_probe: Optional[MediaProbe] = None,
) -> Dict[Path, Optional[float]]:
    """Container duration of every readable clip in the selection; ``None`` when unknown."""
    probe = media_probe or MediaProbe()
    paths: List[Path] = []
    seen = set()
    for selected in selected_sets:
        for clip_path in selected.clip_set.files.values():
            if clip_path in seen or not clip_readability.get(clip_path, False):
                continue
            seen.add(clip_path)
            paths.append(clip_path)
    jobs = [(path, (lambda p=path: probe.duration(ffprobe, p))) for path in paths]
    return _concurrent_probe(jobs)


def collect_first_pictures(
    ffprobe: Path,
    selected_sets: Iterable[SelectedSet],
    clip_readability: Dict[Path, bool],
    media_probe: Optional[MediaProbe] = None,
) -> Dict[Path, float]:
    """Seconds from the start of every readable clip to its first picture."""
    probe = media_probe or MediaProbe()
    paths = {
        path for selected in selected_sets for path in selected.clip_set.files.values()
        if clip_readability.get(path, False)
    }
    return _concurrent_probe([(path, (lambda p=path: probe.first_picture(ffprobe, p))) for path in sorted(paths)])


def _clips_with_lost_pictures(
    ffprobe: Path, paths: Iterable[Path], clip_durations: Dict[Path, Optional[float]], media_probe: MediaProbe
) -> List[Path]:
    """Clips that may end before their index says, although FFmpeg logged nothing."""
    lost = _concurrent_probe([(path, (lambda p=path: media_probe.lost_pictures(ffprobe, p))) for path in paths])
    return [path for path, value in lost.items() if value or clip_durations.get(path) is None]


def collect_decoded_ends(ffprobe: Path, paths: Iterable[Path], media_probe: MediaProbe) -> Dict[Path, float]:
    """Where decoding really ends in each clip.

    Clips whose check failed are left out: their end stays unknown.
    """
    jobs = [(path, (lambda p=path: media_probe.decoded_end(ffprobe, p))) for path in paths]
    return {path: end for path, end in _concurrent_probe(jobs).items() if end is not None}


def _fmt_float(value: float) -> str:
    text = f"{value:.6f}"
    text = text.rstrip("0").rstrip(".")
    return text or "0"
