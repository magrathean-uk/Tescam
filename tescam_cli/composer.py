from __future__ import annotations

import math
import os
import sys
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from tempfile import mkdtemp
from typing import Callable, Dict, Hashable, Iterable, List, Optional, Protocol, Sequence, Tuple, TypeVar, Union

from .concat_safety import ffconcat_path
from .ffmpeg_tools import DEFAULT_DURATION_SECONDS, FfmpegRunner, FfmpegRuntimeError, MediaProbe, render_log_args
from .frame_rate import MIN_EXPORT_FPS, ResolvedFrameRate, resolve_export_fps
from .models import Camera, ClipSet, ComposePlan, Dimensions, MIXED_CAMERA_ORDER, OutputConflictPolicy, SelectedSet
from .safe_output import atomic_output_target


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
class RenderConcatStarted:
    pass


@dataclass(frozen=True)
class CoverageGap:
    """A stretch of the output where one camera has no valid picture.

    ``start``/``end`` are seconds on the output movie's own clock.
    """

    camera: Camera
    clip_timestamp: str
    start: float
    end: float
    reason: str  # "absent", "unreadable" or "ended"

    def describe(self) -> str:
        what = {
            "absent": "has no clip",
            "unreadable": "could not be read",
            "ended": "ended early",
        }.get(self.reason, self.reason)
        return (
            f"{self.camera.value} camera {what} (clip {self.clip_timestamp}): "
            f"black from {_clock(self.start)} to {_clock(self.end)}."
        )


@dataclass(frozen=True)
class RenderCoverageGaps:
    gaps: List[CoverageGap]


RenderEvent = Union[
    RenderStarted, RenderUnreadableClips, RenderCoverageGaps, RenderPartStarted, RenderConcatStarted
]


# Short-stream tail policy (#13). Every camera of a part is held to exactly the
# part's duration: while its clip has frames they are shown, and from the
# moment the clip ends (or when it never started) the cell is black. A camera
# that ends early must never freeze on its last frame, because xstack and
# overlay both repeat the last frame of a finished input by default. The black
# background below is a ``color`` source of the part duration; the clip is
# overlaid with ``eof_action=pass`` so nothing is repeated after EOF.
SHORT_STREAM_TAIL_POLICY = "black-after-eof"

# Differences up to this many seconds between a camera and its clip set are
# container rounding, not an early end.
COVERAGE_TOLERANCE_SECONDS = 0.25

# Normal end grace (#13, shared with the app's ``ExportSampleHold`` and
# fixtures/domain/end_grace.json): a camera whose stream ends early holds its
# last picture for this many seconds past its own end as an ordinary sample
# hold (clip sets routinely differ by tens of milliseconds per camera). Beyond
# it the cell is black and the interval is reported. Truncated streams follow
# the same rule from where decoding stopped.
NORMAL_END_GRACE_SECONDS = 0.25

# A trim rarely starts exactly on a frame. The first frame after the trim start is
# shown from the start when it comes within one frame interval of the slowest
# accepted rate; otherwise the cell would flash black. A later first frame means a
# hole in the recording and stays at its own time.
TRIM_START_SNAP_SECONDS = 1.0 / MIN_EXPORT_FPS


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
) -> List[CoverageGap]:
    """Where each camera has no valid picture, on the output movie's clock.

    Parts are rendered back to back, so a part starts where the previous
    trimmed part ended. Genuine gaps between clip sets are not in the output.
    Adjacent gaps of one camera and reason are merged.
    """
    gaps: List[CoverageGap] = []
    offset = 0.0
    for selected in selected_sets:
        part = selected.trim_end - selected.trim_start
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
            merged = False
            for index in range(len(gaps) - 1, -1, -1):
                candidate = gaps[index]
                if candidate.camera == camera and candidate.reason == reason and start <= candidate.end + 0.001:
                    gaps[index] = CoverageGap(
                        camera, candidate.clip_timestamp, candidate.start, max(candidate.end, end), reason
                    )
                    merged = True
                    break
            if not merged:
                gaps.append(CoverageGap(camera, selected.clip_set.timestamp, start, end, reason))
        offset += part
    return sorted(gaps, key=lambda gap: (gap.start, gap.camera.value))


def _already_reported(gap: CoverageGap, reported: Iterable[CoverageGap]) -> bool:
    """True when ``reported`` covers ``gap``, apart from rounding at its start."""
    return any(
        known.camera == gap.camera
        and known.start <= gap.start + COVERAGE_TOLERANCE_SECONDS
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
    pool = ThreadPoolExecutor(max_workers=workers, thread_name_prefix="tescam-probe")
    try:
        futures = {pool.submit(fn): key for key, fn in jobs}
        for future in futures:
            key = futures[future]
            results[key] = future.result()
    except BaseException:
        # Ctrl-C or a failed probe: do not work through the queue first.
        pool.shutdown(wait=False, cancel_futures=True)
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
    return max_duration or DEFAULT_DURATION_SECONDS


def select_clip_sets(
    clip_sets: Iterable[ClipSet],
    start_time: datetime,
    end_time: datetime,
    ffprobe: Path,
    media_probe: Optional[MediaProbe] = None,
) -> List[SelectedSet]:
    """Select clip-sets overlapping the requested range.

    Probes ``clip_set_duration`` concurrently across clip-sets — that's the
    pre-flight phase on every render. The shared ``duration_cache`` would
    otherwise serialize per-path probes; the cache is still populated as
    each ``clip_set_duration`` call resolves, so subsequent same-path lookups
    inside the per-set walk hit the cache.

    A clip that ffprobe gives no answer for stops the run only when its clip-set
    is part of the range.
    """
    materialized = [clip_set for clip_set in clip_sets if clip_set.start_time < end_time]
    if not materialized:
        return []

    duration_cache: Dict[Path, float] = {}
    unanswered: List[List[FfmpegRuntimeError]] = [[] for _ in materialized]
    duration_jobs: List[Tuple[int, Callable[[], float]]] = [
        (
            index,
            (lambda cs=clip_set, i=index: clip_set_duration(cs, ffprobe, duration_cache, media_probe, unanswered[i])),
        )
        for index, clip_set in enumerate(materialized)
    ]
    durations = _concurrent_probe(duration_jobs)

    selected: List[SelectedSet] = []
    for index, clip_set in enumerate(materialized):
        duration = durations[index]
        clip_end = clip_set.start_time + timedelta(seconds=duration)
        if clip_end <= start_time:
            continue
        trim_start = max(0.0, (start_time - clip_set.start_time).total_seconds())
        trim_end = min(duration, (end_time - clip_set.start_time).total_seconds())
        if trim_end - trim_start <= 0.001:
            continue
        if unanswered[index]:
            raise unanswered[index][0]
        selected.append(
            SelectedSet(
                clip_set=clip_set,
                duration=duration,
                trim_start=trim_start,
                trim_end=trim_end,
            )
        )
    return selected



def first_existing_clip(
    clip_set: ClipSet,
    ffprobe: Optional[Path] = None,
    media_probe: Optional[MediaProbe] = None,
) -> Optional[Path]:
    probe = media_probe or MediaProbe()
    for camera in MIXED_CAMERA_ORDER:
        candidate = clip_set.files.get(camera)
        if not candidate or not candidate.exists():
            continue
        if ffprobe is not None and not probe.has_video_stream(ffprobe, candidate):
            continue
        return candidate
    return None



# Output colour policy: limited-range BT.709 SDR, labelled completely (matrix, primaries,
# transfer, range) so players do not guess. Every camera (and every black placeholder)
# is converted to it explicitly, before the tiles meet, from its own tags: BT.601 and
# full-range sources are converted, untagged ones are taken as already BT.709. Left to
# ffmpeg's link negotiation the matrix of the whole movie depended on which inputs
# happened to be real (measured: a missing camera turned the output into untagged
# BT.601 values). The labels go on the frames (setparams) because encoder options such
# as -color_trc are not written by every ffmpeg/encoder pair. Numbers:
# docs/architecture/orientation-colour-measurements.md.
OUTPUT_COLOUR_LABEL = "setparams=colorspace=bt709:color_primaries=bt709:color_trc=bt709:range=tv"
CONVERT_TO_OUTPUT_COLOUR = "scale=out_color_matrix=bt709:out_range=tv," + OUTPUT_COLOUR_LABEL + ",format=yuv420p"

# Widen (or heighten) anamorphic pixels to square ones; a no-op for 1:1 or unset SAR.
SQUARE_PIXELS = "scale=w='if(gt(sar,1),round(iw*sar),iw)':h='if(lt(sar,1),round(ih/sar),ih)',setsar=1,"


def probe_dimensions_for_selection(
    ffprobe: Path,
    selected_sets: Iterable[SelectedSet],
    media_probe: Optional[MediaProbe] = None,
) -> Dict[Camera, Dimensions]:
    """Probe per-camera dimensions across the selection in parallel.

    The first clip that gives a size wins per camera. The cameras are probed
    concurrently, one clip each; a camera whose clip gives no size goes on to
    its next clip.
    """
    probe = media_probe or MediaProbe()
    pending: Dict[Camera, List[Path]] = {}
    for selected in selected_sets:
        for camera, clip_path in selected.clip_set.files.items():
            pending.setdefault(camera, []).append(clip_path)
    dimensions: Dict[Camera, Dimensions] = {}
    while pending:
        jobs: List[Tuple[Camera, Callable[[], Optional[Dimensions]]]] = []
        for camera in list(pending):
            path = next((item for item in pending[camera] if item.exists()), None)
            if path is None:
                del pending[camera]
                continue
            pending[camera] = pending[camera][pending[camera].index(path) + 1:]
            jobs.append((camera, (lambda p=path: probe.dimensions(ffprobe, p))))
        for camera, result in _concurrent_probe(jobs).items():
            if result is not None:
                dimensions[camera] = result
                del pending[camera]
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


def probe_selection_fps(
    ffprobe: Path,
    selected_sets: Iterable[SelectedSet],
    media_probe: Optional[MediaProbe] = None,
    cameras: Optional[Iterable[Camera]] = None,
) -> float:
    return resolve_selection_fps(ffprobe, selected_sets, cameras=cameras, media_probe=media_probe).fps



def prepare_workdir(workdir: Optional[Path]) -> tuple[Path, bool]:
    if workdir is None:
        created = Path(mkdtemp(prefix="tescam_cli_"))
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
    runner = plan.ffmpeg_runner or FfmpegRunner()
    reporter = plan.render_reporter
    # A folder of its own per run: two runs may share one named work directory.
    plan.workdir.mkdir(parents=True, exist_ok=True)
    run_dir = Path(mkdtemp(prefix="run_", dir=plan.workdir))
    parts_dir = run_dir / "parts"
    parts_dir.mkdir()
    concat_file = run_dir / "concat.txt"
    part_paths: List[Path] = []
    clip_readability = collect_clip_readability(plan.ffprobe, plan.selected_sets, media_probe=media_probe)
    unreadable_paths = sorted(path for path, readable in clip_readability.items() if not readable)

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
    gaps = coverage_gaps(plan.selected_sets, plan.layout.cameras, clip_readability, clip_durations)
    if gaps:
        emit_render_event(reporter, RenderCoverageGaps(gaps=gaps))

    frame_counts = part_frame_counts([item.trim_end - item.trim_start for item in plan.selected_sets], plan.fps)
    rendered_frames: List[Optional[int]] = []
    decoded_ends: Dict[Path, float] = {}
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
        command = build_part_command(plan, selected, part_path, clip_readability, frame_count=frame_counts[index - 1])
        clips_in_use = _clips_in_use(plan, selected, clip_readability)
        _require_clips(clips_in_use)
        try:
            logged_errors = runner.run(command)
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
            emit_render_event(reporter, RenderUnreadableClips(paths=dead))
            clips_in_use = _clips_in_use(plan, selected, clip_readability)
            logged_errors = runner.run(
                build_part_command(plan, selected, part_path, clip_readability, frame_count=frame_counts[index - 1])
            )
        # FFmpeg can end normally although an input went away while it was reading.
        _require_clips(clips_in_use)
        if logged_errors:
            warn_logged_errors(
                f"part {index}/{len(plan.selected_sets)} (clip {selected.clip_set.timestamp})", logged_errors
            )
            suspects = clips_in_use
        else:
            suspects = _clips_with_lost_pictures(plan.ffprobe, clips_in_use, clip_durations, media_probe)
        decoded_ends.update(collect_decoded_ends(plan.ffprobe, suspects, media_probe))
        rendered_frames.append(media_probe.frame_count(plan.ffprobe, part_path))
        part_paths.append(part_path)

    if decoded_ends:
        # The gaps above trusted each clip's index. Report what changes with the
        # point where decoding really stopped.
        decoded_gaps = coverage_gaps(
            plan.selected_sets,
            plan.layout.cameras,
            {**clip_readability, **{path: end > 0.0 for path, end in decoded_ends.items()}},
            {**clip_durations, **decoded_ends},
        )
        new_gaps = [gap for gap in decoded_gaps if not _already_reported(gap, gaps)]
        if new_gaps:
            emit_render_event(reporter, RenderCoverageGaps(gaps=new_gaps))

    with concat_file.open("w", encoding="utf-8", newline="\n") as handle:
        for part_path in part_paths:
            handle.write(f"file '{ffconcat_path(part_path)}'\n")

    plan.output_file.parent.mkdir(parents=True, exist_ok=True)
    if published is None:
        published = []
    with atomic_output_target(
        output_base or plan.output_file, suffix=plan.output_file.suffix or ".tmp",
        policy=output_conflict, protected_sources=protected_sources, published=published, occupied=occupied,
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
        emit_render_event(reporter, RenderConcatStarted())
        logged_errors = runner.run(concat_command)
        if logged_errors:
            warn_logged_errors("joining the parts", logged_errors)
        # FFmpeg leaves out a part that it cannot read and still ends normally.
        _require_complete_join(
            media_probe.frame_count(plan.ffprobe, temp_output_file), rendered_frames, bool(logged_errors)
        )
    return published[0]


def _clips_in_use(plan: ComposePlan, selected: SelectedSet, clip_readability: Dict[Path, bool]) -> List[Path]:
    """The clips of one part that are rendered as pictures, not as black."""
    paths = [selected.clip_set.files.get(camera) for camera in plan.layout.cameras]
    return [path for path in paths if path is not None and clip_readability.get(path, False)]


def _require_complete_join(joined: Optional[int], parts: Sequence[Optional[int]], errors_logged: bool) -> None:
    """Stop before publication when the joined movie holds less than its parts."""
    if joined is None or None in parts:
        if not errors_logged:
            return
        problem = "FFmpeg logged errors and the result could not be checked"
    else:
        expected = sum(count or 0 for count in parts)
        if joined >= expected:
            return
        problem = f"it has {joined} of {expected} frames"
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
    the selected total, and no part is longer than its own duration plus one
    frame. Rule: round half up, every part at least one frame.
    """
    counts: List[int] = []
    cumulative = 0.0
    emitted = 0
    for duration in durations:
        cumulative += max(0.0, duration)
        target = int(cumulative * fps + 0.5)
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



def build_part_command(
    plan: ComposePlan,
    selected: SelectedSet,
    part_path: Path,
    clip_readability: Optional[Dict[Path, bool]] = None,
    frame_count: Optional[int] = None,
) -> List[str]:
    """FFmpeg command for one part.

    A camera is black only when it has no clip or ``clip_readability`` says that
    the clip was unreadable. A clip that disappeared later stays an input, so
    that its loss is an error and not a black cell.
    """
    input_args: List[str] = []
    filter_parts: List[str] = []
    labels: List[str] = []
    fps_text = _fmt_float(plan.fps)
    trim_start = _fmt_float(selected.trim_start)
    trim_end = _fmt_float(selected.trim_end)

    for input_index, camera in enumerate(plan.layout.cameras):
        clip_path = selected.clip_set.files.get(camera)
        cell = plan.layout.cell_by_camera[camera]
        clip_is_usable = bool(
            clip_path
            and (clip_readability.get(clip_path, True) if clip_readability is not None else True)
        )
        if clip_is_usable and clip_path is not None:
            input_args.extend(["-i", str(clip_path)])
        else:
            input_args.extend(
                [
                    "-f",
                    "lavfi",
                    "-t",
                    _fmt_float(selected.duration),
                    "-r",
                    fps_text,
                    "-i",
                    f"color=size={cell.width}x{cell.height}:rate={fps_text}:color=black",
                ]
            )
        label = f"v{input_index}"
        labels.append(f"[{label}]")
        # Orientation is applied once, by ffmpeg's autorotate on the input (rotation
        # and mirroring of the display matrix). Pixels are then made square, so the
        # fit below works on the picture as shown (``presentation_dimensions``).
        fit = (
            SQUARE_PIXELS
            + "scale={}:{}:flags=lanczos:force_original_aspect_ratio=decrease,".format(cell.width, cell.height)
            + "pad={}:{}:(ow-iw)/2:(oh-ih)/2:black,setsar=1,".format(cell.width, cell.height)
            + CONVERT_TO_OUTPUT_COLOUR
        )
        if clip_is_usable:
            # Short-stream tail policy: see SHORT_STREAM_TAIL_POLICY. The clip is
            # laid over a black source of exactly the part duration and is
            # dropped (not repeated) when it ends. ``fps`` first, so every
            # camera runs at the part rate whatever its own rate. Times count from
            # the trim start, not from the first frame found, so a camera with a
            # hole there stays in step (see TRIM_START_SNAP_SECONDS).
            filter_parts.append(
                "color=c=black:s={w}x{h}:r={fps}:d={dur},format=yuv420p,{colour}[bg{i}];"
                "[{i}:v]trim=start={ts}:end={te},"
                "setpts='if(eq(N,0)*lt(T-{ts},{snap}),0,PTS-{ts}/TB)',fps={fps},"
                "tpad=stop_mode=clone:stop_duration={grace},{fit}[raw{i}];"
                "[bg{i}][raw{i}]overlay=eof_action=pass:repeatlast=0,setsar=1[{label}]".format(
                    w=cell.width,
                    h=cell.height,
                    fps=fps_text,
                    dur=_fmt_float(selected.trim_end - selected.trim_start),
                    i=input_index,
                    ts=trim_start,
                    te=trim_end,
                    snap=_fmt_float(TRIM_START_SNAP_SECONDS),
                    fit=fit,
                    colour=OUTPUT_COLOUR_LABEL,
                    grace=_fmt_float(NORMAL_END_GRACE_SECONDS),
                    label=label,
                )
            )
        else:
            filter_parts.append(
                "[{}:v]trim=start={}:end={},setpts=PTS-STARTPTS,{}[{}]".format(
                    input_index, trim_start, trim_end, fit, label
                )
            )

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
