"""Human-readable plan and run-outcome text for the CLI (#38).

Pure functions over data the planner already resolved, so they can be tested
without ffmpeg. Nothing here changes what is rendered or the JSON manifest.
"""
from __future__ import annotations

import os
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Collection, Iterable, List, Mapping, Optional, Sequence, Tuple

from .composer import CoverageGap
from .clip_clock import WALL_CLOCK, ClipClock, Stretch
from .frame_rate import DEFAULT_EXPORT_FPS, ResolvedFrameRate
from .layouts import MAX_CANVAS_SIDE
from .models import Camera, EncoderPlan, LayoutSpec, ScanResult, SelectedSet

# Clock distance between consecutive clip sets that counts as a gap. Clips are
# nominally a minute long and their container durations differ by fractions of
# a second, so anything shorter is rounding, not missing footage.
GAP_TOLERANCE_SECONDS = 1.0

# Searching this many paths costs less than hashing every clip of the selection.
FEW_UNREADABLE_CLIPS = 8

# What the CLI does not do. The native app burns telemetry overlays; the CLI
# never reads SEI telemetry.
OVERLAY_NOTE = "none. The speed, GPS and autopilot overlay is one of the native-app features."


def clock_text(seconds: float) -> str:
    """``m:ss.t`` (or ``h:mm:ss.t``) for a duration in seconds."""
    tenths = int(max(0.0, seconds) * 10 + 0.5)
    whole, tenth = divmod(tenths, 10)
    minutes, secs = divmod(whole, 60)
    hours, minutes = divmod(minutes, 60)
    if hours:
        return f"{hours}:{minutes:02d}:{secs:02d}.{tenth}"
    return f"{minutes}:{secs:02d}.{tenth}"


@dataclass(frozen=True)
class ClockGap:
    start: datetime
    end: datetime
    clock: ClipClock = WALL_CLOCK

    @property
    def seconds(self) -> float:
        return (self.clock.instant(self.end) - self.clock.instant(self.start)).total_seconds()


@dataclass(frozen=True)
class CameraCoverage:
    included: List[Tuple[Camera, int]]  # camera, number of selected sets with a clip that can be read
    missing: List[Camera]  # in the layout, but no selected set has a clip
    hidden: List[Camera]  # present in the sources, outside the layout profile
    set_count: int
    unreadable: List[Tuple[Camera, int]]  # camera, number of its clips that cannot be read


def recorded_seconds(selected_sets: Iterable[SelectedSet]) -> float:
    return sum(item.rendered_duration for item in selected_sets)


def _clock(selected_sets: Sequence[SelectedSet]) -> ClipClock:
    return selected_sets[0].clip_set.clock if selected_sets else WALL_CLOCK


def _spans(selected_sets: Iterable[SelectedSet]) -> List[Tuple[datetime, datetime]]:
    """The selected stretch of each clip set in real time, first to last."""
    spans = []
    for item in selected_sets:
        instant = item.clip_set.instant
        spans.append((instant + timedelta(seconds=item.trim_start), instant + timedelta(seconds=item.trim_end)))
    spans.sort()
    return spans


def clock_gaps(
    selected_sets: Iterable[SelectedSet],
    tolerance: float = GAP_TOLERANCE_SECONDS,
    windows: Optional[Sequence[Stretch]] = None,
) -> List[ClockGap]:
    """Stretches of real time inside the selection that no clip set covers.

    The movie plays parts back to back, so these stretches are absent from it.
    ``windows`` is the range that was asked for; time between two of them is no gap.
    """
    selected_sets = list(selected_sets)
    return _gaps_in_spans(_spans(selected_sets), _clock(selected_sets), windows, tolerance)


def _gaps_in_spans(
    spans: Sequence[Stretch],
    clock: ClipClock,
    windows: Optional[Sequence[Stretch]],
    tolerance: float,
) -> List[ClockGap]:
    gaps: List[ClockGap] = []
    if not spans:
        return gaps
    first, last = spans[0][0], max(end for _, end in spans)
    for window_start, window_end in windows or [(first, last)]:
        covered_until, window_end = max(window_start, first), min(window_end, last)
        for start, end in [span for span in spans if span[0] < window_end] + [(window_end, window_end)]:
            if (start - covered_until).total_seconds() > tolerance:
                gaps.append(ClockGap(clock.wall(covered_until), clock.wall(start), clock))
            covered_until = max(covered_until, end)
    return gaps


def camera_coverage(
    selected_sets: Sequence[SelectedSet], layout: LayoutSpec, unreadable_clips: Collection[Path] = ()
) -> CameraCoverage:
    counts = {camera: 0 for camera in layout.cameras}
    unreadable = {camera: 0 for camera in layout.cameras}
    many = len(unreadable_clips) > FEW_UNREADABLE_CLIPS
    unreadable_paths = frozenset(unreadable_clips) if many else unreadable_clips
    for item in selected_sets:
        for camera, path in item.clip_set.files.items():
            if camera in counts and path.exists():
                (unreadable if path in unreadable_paths else counts)[camera] += 1
    included = [(camera, counts[camera]) for camera in layout.cameras if counts[camera] > 0]
    missing = [camera for camera in layout.cameras if counts[camera] == 0 and unreadable[camera] == 0]
    return CameraCoverage(
        included=included,
        missing=missing,
        hidden=list(layout.hidden_cameras or []),
        set_count=len(selected_sets),
        unreadable=[(camera, unreadable[camera]) for camera in layout.cameras if unreadable[camera] > 0],
    )


def scan_note_lines(scan_result: ScanResult, selected_sets: Sequence[SelectedSet]) -> List[str]:
    """What the scan left out, and which times of the selection are uncertain."""
    lines: List[str] = []
    if scan_result.damaged_copy_count:
        lines.append(
            f"  Copies: {scan_result.damaged_copy_count} damaged file(s) left out; "
            "another copy of the same clip can be read and is used"
        )
    if scan_result.rejected_name_count:
        lines.append(
            f"  Names:  {scan_result.rejected_name_count} dated video(s) left out: "
            "impossible date or unknown camera in the name"
        )
    if scan_result.encrypted_clip_count:
        lines.append(
            f"  Clips:  {scan_result.encrypted_clip_count} encrypted clip(s) left out; "
            "the car encrypted them, so they cannot be opened here"
        )
    repeated = sum(item.clip_set.clock.is_repeated(item.clip_set.start_time) for item in selected_sets)
    if repeated:
        lines.append(
            f"  Clock:  {repeated} clip set(s) are from an hour that came twice when the "
            "clocks went back; their order and their times can be an hour off"
        )
    if scan_result.skipped_time_count:
        lines.append(
            f"  Clock:  {scan_result.skipped_time_count} clip set(s) have a time that was skipped when the clocks "
            "changed here; all times are taken as the camera's own clock, without a change"
        )
    return lines


def frame_rate_text(fps: float, frame_rate: Optional[ResolvedFrameRate]) -> str:
    if frame_rate is None:
        return f"{fps:.3f}"
    if frame_rate.source == "default":
        reason = (
            f"{frame_rate.ignored_sources} source rate(s) unusable"
            if frame_rate.ignored_sources
            else "no source rate found"
        )
        return f"{fps:.3f} (fallback: {reason}, using the Tesla nominal {DEFAULT_EXPORT_FPS:.3f})"
    detail = "metadata"
    if frame_rate.mixed:
        rates = "/".join(f"{rate:g}" for rate in frame_rate.accepted_rates)
        detail += f", mixed source rates {rates}; slower sources repeat frames"
    if frame_rate.ignored_sources:
        detail += f", {frame_rate.ignored_sources} unusable source rate(s) ignored"
    return f"{fps:.3f} ({detail})"


def encoding_notes(encoder: EncoderPlan) -> List[str]:
    """What the chosen mode does and does not preserve."""
    if encoder.mode == "lossless":
        return [
            f"{encoder.label}: lossless HEVC of the composed grid. Every camera is first scaled, "
            "tiled and converted to 8-bit 4:2:0, so the movie is exact to that grid, not to the "
            "original streams.",
            "Original video tracks, audio and SEI telemetry are not preserved; "
            "the original clips themselves are the unaltered copy.",
        ]
    return [
        f"{encoder.label}: the cameras are scaled and tiled into one grid and re-encoded; "
        "original video tracks, audio and SEI telemetry are not preserved.",
    ]


BLACK_INTERVALS_SHOWN = 5


def coverage_lines(gaps: Sequence[CoverageGap]) -> List[str]:
    """The intervals in which a camera that has a clip shows black all the same."""
    shown = [gap for gap in gaps if gap.reason != "absent"]
    if not shown:
        return []
    lines = [f"  Black:  {len(shown)} interval(s) in which a clip cannot be read, starts late or ends early"]
    lines.extend(f"          - {gap.describe()}" for gap in shown[:BLACK_INTERVALS_SHOWN])
    if len(shown) > BLACK_INTERVALS_SHOWN:
        lines.append(f"          ... {len(shown) - BLACK_INTERVALS_SHOWN} more")
    return lines


def _camera_list(cameras: Iterable[Camera]) -> str:
    return ", ".join(camera.value for camera in cameras) or "none"


def plan_lines(
    *,
    windows: Sequence[Stretch],
    selected_sets: Sequence[SelectedSet],
    layout: LayoutSpec,
    fps: float,
    frame_rate: Optional[ResolvedFrameRate],
    encoder: EncoderPlan,
    black_intervals: Sequence[CoverageGap] = (),
    unreadable_clips: Collection[Path] = (),
) -> List[str]:
    """The detail lines added to the plan summary. ``windows`` is the requested range in real time."""
    recorded = recorded_seconds(selected_sets)
    clip_clock = _clock(selected_sets)
    clock = sum((end - start).total_seconds() for start, end in windows)
    spans = _spans(selected_sets)
    gaps = _gaps_in_spans(spans, clip_clock, windows, GAP_TOLERANCE_SECONDS)
    first, last = spans[0][0], max(end for _, end in spans)
    before = sum(max(0.0, (min(end, first) - start).total_seconds()) for start, end in windows)
    after = sum(max(0.0, (end - max(start, last)).total_seconds()) for start, end in windows)
    first, last = clip_clock.wall(first), clip_clock.wall(last)
    unexplained = clock - recorded - before - after
    lines = [f"  Length: {clock_text(recorded)} of footage will play (clock range {clock_text(clock)})"]
    if gaps:
        gap_total = sum(gap.seconds for gap in gaps)
        lines.append(
            f"  Gaps:   {len(gaps)} gap(s), {clock_text(gap_total)} of the clock range has no footage "
            "between clips and is skipped, not shown as black"
        )
        for gap in gaps[:5]:
            lines.append(f"          - {gap.start:%Y-%m-%d %H:%M:%S} -> {gap.end:%H:%M:%S} ({clock_text(gap.seconds)})")
        if len(gaps) > 5:
            lines.append(f"          ... {len(gaps) - 5} more")
    elif unexplained > GAP_TOLERANCE_SECONDS:
        lines.append(
            f"  Gaps:   none longer than {GAP_TOLERANCE_SECONDS:g} s between clips; "
            f"shorter ones add up to {clock_text(unexplained)}"
        )
    elif recorded - clock > GAP_TOLERANCE_SECONDS:
        lines.append(
            f"  Gaps:   none; {clock_text(recorded - clock)} more footage than clock time (clips overlap)"
        )
    if before > GAP_TOLERANCE_SECONDS or after > GAP_TOLERANCE_SECONDS:
        lines.append(
            f"  Outside: {clock_text(before + after)} of the clock range lies outside the recordings: "
            f"{clock_text(before)} before the first footage and {clock_text(after)} after the last"
        )
        lines.append(f"           footage runs from {first:%Y-%m-%d %H:%M:%S} to {last:%Y-%m-%d %H:%M:%S}")
    scaled = (
        f", scaled down from {layout.full_canvas.to_size()} to stay within the {MAX_CANVAS_SIDE} px encoder limit"
        if layout.full_canvas else ""
    )
    lines.append(f"  Canvas: {layout.canvas_width}x{layout.canvas_height} ({layout.kind.value}{scaled})")
    lines.append(f"  Rate:   {frame_rate_text(fps, frame_rate)}")
    coverage = camera_coverage(selected_sets, layout, unreadable_clips)
    included = ", ".join(
        camera.value + ("" if count == coverage.set_count else f" ({count} of {coverage.set_count} clips)")
        for camera, count in coverage.included
    ) or "none"
    lines.append(f"  Cameras: included {included}")
    if coverage.missing:
        lines.append(f"           missing {_camera_list(coverage.missing)} (their cells render black)")
    if coverage.unreadable:
        cameras = ", ".join(f"{camera.value} ({count} clip(s))" for camera, count in coverage.unreadable)
        lines.append(f"           unreadable {cameras} (their cells render black)")
    if coverage.hidden:
        lines.append(
            f"           hidden {_camera_list(coverage.hidden)} "
            f"(in the sources but outside the {layout.kind.value} layout, not exported)"
        )
    lines.extend(coverage_lines(black_intervals))
    notes = encoding_notes(encoder)
    lines.append(f"  Encode: {notes[0]}")
    lines.extend(f"          {note}" for note in notes[1:])
    lines.append(f"  Encoder: {encoder.encoder_name}" + (f" ({encoder.note})" if encoder.note else ""))
    lines.append(f"  Overlays: {OVERLAY_NOTE}")
    return lines


# MARK: Events


REASON_COLUMN_WIDTH = 32


def reason_cell(reason: str, full: bool) -> str:
    """The Reason column text. Truncation is marked so it cannot pass as complete."""
    if full or len(reason) <= REASON_COLUMN_WIDTH:
        return reason
    return reason[: REASON_COLUMN_WIDTH - 1] + "…"


# MARK: Run outcome


def progress_text(index: int, total: int, fraction: float, speed: float, remaining_seconds: float) -> str:
    left = clock_text(remaining_seconds).rpartition(".")[0]
    return f"[{index}/{total}] {int(fraction * 100)}% done, {speed:.{1 if speed >= 1 else 2}f}x speed, about {left} left"


@dataclass(frozen=True)
class FileState:
    exists: bool
    signature: Optional[Tuple[int, int, int]] = None

    @staticmethod
    def of(path: Path) -> "FileState":
        try:
            info = os.lstat(path)
        except FileNotFoundError:
            return FileState(False)
        except OSError:
            return FileState(False)
        return FileState(True, (info.st_ino, info.st_size, info.st_mtime_ns))


def destination_lines(before: Mapping[Path, FileState], published: Sequence[Path]) -> List[str]:
    """What a run that did not finish left at its destination paths."""
    lines: List[str] = []
    for path in published:
        lines.append(f"Output was already published: {path}")
    for path, state in before.items():
        if path in published:
            continue
        now = FileState.of(path)
        if state.exists and now == state:
            lines.append(f"Existing output left unchanged: {path}")
        elif state.exists and not now.exists:
            lines.append(f"Existing output is gone: {path}")
        elif state.exists:
            lines.append(f"Existing output was modified: {path}")
        elif now.exists:
            lines.append(f"A file appeared at the destination: {path}")
        else:
            lines.append(f"Nothing was written to: {path}")
    return lines


def unfinished_lines(
    *,
    kind: str,
    before: Mapping[Path, FileState],
    published: Sequence[Path],
    workdir: Path,
) -> List[str]:
    """Status block for an interrupted or failed run: ``kind`` is that word."""
    published_note = "an output was already published" if published else "no output was published"
    lines = [f"Status: {kind}; {published_note}."]
    lines.extend(f"  {line}" for line in destination_lines(before, published))
    if workdir.exists():
        lines.append(f"  Work directory kept: {workdir}")
    else:
        lines.append("  Work directory removed; nothing is kept from this run.")
    return lines
