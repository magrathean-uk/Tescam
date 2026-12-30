from __future__ import annotations

import argparse
import math
import os
import re
import shlex
import shutil
import sys
import time
from contextlib import nullcontext, redirect_stdout
from dataclasses import dataclass
from datetime import datetime, timedelta
from pathlib import Path
from typing import Dict, Optional, Sequence, Union

from . import __version__
from .clip_clock import Stretch
from .composer import (
    SHORTEST_PASSAGE_SECONDS,
    CoverageGap,
    RenderConcatStarted,
    RenderCoverageGaps,
    RenderEvent,
    RenderPartStarted,
    RenderPartsReused,
    RenderProgress,
    RenderProgressEnded,
    RenderReporter,
    RenderStarted,
    RenderUnreadableClips,
    _concurrent_probe,
    assumed_length_lines,
    clip_set_duration,
    collect_clip_durations,
    collect_clip_readability,
    collect_first_pictures,
    compose,
    coverage_gaps,
    has_finished_parts,
    prepare_workdir,
    probe_dimensions_for_selection,
    resolve_selection_fps,
    select_in_windows,
    sets_that_can_end_last,
    space_lines,
    unreadable_clips,
)
from .domain_contract import dry_run_manifest, path_for_manifest, write_manifest_json
from .events import CamEvent, scan_events
from .frame_rate import ResolvedFrameRate
from .ffmpeg_tools import FfmpegRunner, FfmpegRuntimeError, MediaProbe, ToolResolutionError, resolve_tools
from .layouts import PROFILE_LABELS, build_camera_layout_plan, fill_missing_dimensions
from .models import (
    Camera,
    ClipSet,
    ComposePlan,
    Dimensions,
    DuplicatePolicy,
    EncoderPlan,
    LayoutSpec,
    OutputConflictPolicy,
    ScanResult,
    SelectedSet,
)
from .plan_report import FileState, plan_lines, progress_text, reason_cell, scan_note_lines, unfinished_lines
from .probe_cache import RunProbeCache
from .process_tools import LimitedProcessTimeout, run_limited_process, termination_as_interrupt
from .scanner import (
    ENCRYPTED_WAYS_OUT,
    CopyLengths,
    CopyLosses,
    cameras_in_sets,
    count_encrypted_clips,
    format_clip_timestamp,
    printable,
    require_source_folder,
    scan_source,
)
from .safe_output import find_leftovers, protect_sources, refuse_to_replace_recording

UNREADABLE_FOLDERS_SHOWN = 10
# Seconds between two progress lines when the output is a file or a pipe.
PROGRESS_LINE_SECONDS = 30.0

# Footage on each side of the trigger moment with --event, and the most that can be asked for.
DEFAULT_EVENT_MARGIN_SECONDS = 30.0
MAX_EVENT_MARGIN_SECONDS = 86_400.0

# Endings of other movie formats, which .mp4 replaces. Any other ending is part of the name: "trip.v2".
OTHER_VIDEO_SUFFIXES = frozenset({".mov", ".m4v", ".mkv", ".avi", ".webm", ".mpg", ".mpeg"})


@dataclass(frozen=True)
class EventWindow:
    """The footage asked for around the trigger moment of an event."""

    trigger: datetime
    before: timedelta
    after: timedelta


@dataclass(frozen=True)
class RunOptions:
    source_dir: Path
    output_arg: Optional[str]
    start_arg: Union[str, datetime, None]  # text is parsed, a datetime is used as it is
    end_arg: Union[str, datetime, None]  # without a time, the first and the last recording count
    profile: str
    mode: str
    ffmpeg: Path
    ffprobe: Path
    workdir_arg: Optional[Path]
    keep_workdir: bool
    x265_preset: str
    loglevel: str
    duplicate_policy: DuplicatePolicy
    output_conflict: OutputConflictPolicy
    event: Optional[EventWindow] = None  # in place of a start and an end


@dataclass(frozen=True)
class RunPlan:
    source_dir: Path
    output_file: Path
    start_time: datetime
    end_time: datetime
    profile: str
    mode: str
    ffmpeg: Path
    ffprobe: Path
    workdir_arg: Optional[Path]
    keep_workdir: bool
    x265_preset: str
    loglevel: str
    duplicate_policy: DuplicatePolicy
    output_conflict: OutputConflictPolicy
    scan_result: ScanResult
    selected_sets: list[SelectedSet]
    layout: LayoutSpec
    dimensions: dict[Camera, Dimensions]
    fps: float
    encoder: EncoderPlan
    protected_sources: list[Path]
    output_base: Path
    windows: Sequence[Stretch]  # the range in real time
    frame_rate: Optional[ResolvedFrameRate] = None
    black_intervals: Sequence[CoverageGap] = ()
    unreadable_clips: Sequence[Path] = ()
    ffmpeg_version: Optional[str] = None

    def to_compose_plan(
        self,
        workdir: Path,
        media_probe: MediaProbe,
        ffmpeg_runner: Optional[FfmpegRunner] = None,
        render_reporter: Optional[RenderReporter] = None,
    ) -> ComposePlan:
        return ComposePlan(
            source_dir=self.source_dir,
            output_file=self.output_file,
            ffmpeg=self.ffmpeg,
            ffprobe=self.ffprobe,
            layout=self.layout,
            fps=self.fps,
            encoder=self.encoder,
            selected_sets=self.selected_sets,
            workdir=workdir,
            keep_workdir=self.keep_workdir,
            loglevel=self.loglevel,
            media_probe=media_probe,
            ffmpeg_runner=ffmpeg_runner,
            render_reporter=render_reporter,
        )

    def dry_run_manifest(self) -> dict:
        manifest = dry_run_manifest(
            source_dir=self.source_dir,
            output_file=self.output_file,
            start_time=self.start_time,
            end_time=self.end_time,
            profile=self.profile,
            mode=self.mode,
            duplicate_policy=self.duplicate_policy,
            output_conflict=self.output_conflict,
            scan_result=self.scan_result,
            selected_sets=self.selected_sets,
            layout=self.layout,
            dimensions=self.dimensions,
            fps=self.fps,
            encoder_label=self.encoder.label,
            frame_rate=self.frame_rate,
        )
        # Additive, like "frame_rate". Consumers of schema 1 may ignore both.
        manifest["tools"] = {"tescam_cli": __version__, "ffmpeg": self.ffmpeg_version}
        manifest["coverage"] = {
            "unreadable_clips": [path_for_manifest(path, self.source_dir) for path in self.unreadable_clips],
            "black_intervals": [
                {
                    "camera": gap.camera.value,
                    "clip": gap.clip_timestamp,
                    "reason": gap.reason,
                    "start": round(gap.start, 6),
                    "end": round(gap.end, 6),
                }
                for gap in self.black_intervals
            ],
        }
        return manifest


class RunPlanBuilder:
    def __init__(self, media_probe: Optional[MediaProbe] = None, folders_reported: bool = False) -> None:
        """``folders_reported``: the prompts already named the folders that cannot be read."""
        self.media_probe = media_probe or MediaProbe()
        self.folders_reported = folders_reported

    def build(self, options: RunOptions) -> RunPlan:
        scan = scan_source if self.folders_reported else scan_source_with_warnings
        scan_result = scan(
            options.source_dir,
            options.duplicate_policy,
            copy_lengths=probe_copy_lengths(options.ffprobe, self.media_probe),
            copy_losses=probe_copy_losses(options.ffprobe, self.media_probe),
        )
        all_clips = (scan_result if options.duplicate_policy == DuplicatePolicy.KEEP_ALL
                     else scan_source(options.source_dir, duplicate_policy=DuplicatePolicy.KEEP_ALL))
        protected_sources = [path for clip_set in all_clips.clip_sets for path in clip_set.files.values()]
        protected_sources.extend(all_clips.encrypted_files)
        start_time, end_time, windows = self._range(options, scan_result.clip_sets)

        output_base = resolve_output_path(
            options.source_dir,
            options.output_arg,
            options.mode,
            start_time,
            end_time,
            output_conflict=options.output_conflict,
            protected_sources=protected_sources,
            apply_policy=False,
        )
        output_file = apply_output_conflict_policy(output_base, options.output_conflict)
        selected_sets = select_in_windows(
            scan_result.clip_sets, windows, options.ffprobe, media_probe=self.media_probe
        )
        if not selected_sets:
            raise RuntimeError("No clips overlap the requested time range.")

        available_cameras = cameras_in_sets(selected_sets_to_clip_sets(selected_sets))
        probed_dimensions = probe_dimensions_for_selection(
            options.ffprobe,
            selected_sets,
            media_probe=self.media_probe,
        )
        layout = build_camera_layout_plan(options.profile, available_cameras, probed_dimensions)
        dimensions = fill_missing_dimensions(layout.kind, probed_dimensions, available_cameras)
        frame_rate = resolve_selection_fps(
            options.ffprobe, selected_sets, cameras=layout.cameras, media_probe=self.media_probe
        )
        fps = frame_rate.fps
        encoder = self.media_probe.choose_encoder(
            options.ffmpeg, options.mode, options.x265_preset, (layout.canvas_width, layout.canvas_height)
        )
        readability = collect_clip_readability(options.ffprobe, selected_sets, media_probe=self.media_probe)
        clip_durations = collect_clip_durations(
            options.ffprobe, selected_sets, readability, media_probe=self.media_probe
        )
        first_pictures = collect_first_pictures(
            options.ffprobe, selected_sets, readability, media_probe=self.media_probe
        )

        return RunPlan(
            source_dir=options.source_dir,
            output_file=output_file,
            start_time=start_time,
            end_time=end_time,
            profile=options.profile,
            mode=options.mode,
            ffmpeg=options.ffmpeg,
            ffprobe=options.ffprobe,
            workdir_arg=options.workdir_arg,
            keep_workdir=options.keep_workdir or options.workdir_arg is not None,
            x265_preset=options.x265_preset,
            loglevel=options.loglevel,
            duplicate_policy=options.duplicate_policy,
            output_conflict=options.output_conflict,
            scan_result=scan_result,
            selected_sets=selected_sets,
            layout=layout,
            dimensions=dimensions,
            fps=fps,
            encoder=encoder,
            protected_sources=protected_sources,
            output_base=output_base,
            windows=windows,
            frame_rate=frame_rate,
            black_intervals=coverage_gaps(
                selected_sets, layout.cameras, readability, clip_durations, first_pictures=first_pictures
            ),
            unreadable_clips=unreadable_clips(selected_sets, layout.cameras, readability),
            ffmpeg_version=ffmpeg_version(options.ffmpeg),
        )

    def _range(self, options: RunOptions, clip_sets: Sequence[ClipSet]) -> tuple[datetime, datetime, list[Stretch]]:
        """The requested range as the clock showed it and in real time."""
        clock = clip_sets[0].clock
        if options.event is not None:
            event = options.event
            windows = clock.windows_around(event.trigger, event.before, event.after)
            return clock.wall(windows[0][0]), clock.wall(windows[-1][1]), windows
        start = resolve_time_arg(options.start_arg) if options.start_arg else None
        end = resolve_time_arg(options.end_arg) if options.end_arg else None
        first = clip_sets[0].instant
        # The end of the recordings needs every clip's length, so ask only when no end was given.
        last = datetime.max if end else recorded_stretch(clip_sets, options.ffprobe, self.media_probe)[1]
        windows = clock.windows(start, end, first, last)
        if not windows:
            if start and end and end > start:
                raise RuntimeError("The clocks were put forward over this whole range, so no recording can have its times.")
            raise RuntimeError("End time must be after start time.")
        return start or clip_sets[0].start_time, end or clock.wall(last), windows


def ffmpeg_version(ffmpeg: Path) -> Optional[str]:
    """The version FFmpeg reports for itself, or ``None`` when it does not say."""
    try:
        result = run_limited_process([str(ffmpeg), "-version"], timeout_seconds=15.0, stdout_limit_bytes=16_384)
    except (OSError, LimitedProcessTimeout):
        return None
    match = re.match(r"ffmpeg version (\S+)", result.stdout)
    return match.group(1) if match else None


class CliPresenter:
    def __init__(self) -> None:
        self._progress_width = 0  # of the unfinished progress line on a terminal
        self._progress_printed: Optional[float] = None
        self.parts_complete = False

    def print_plan(self, plan: RunPlan) -> None:
        print_summary(
            source_dir=plan.source_dir,
            output_file=plan.output_file,
            start_time=plan.start_time,
            end_time=plan.end_time,
            layout=plan.layout.kind.value,
            mode=plan.encoder.label,
            camera_dimensions=plan.dimensions,
            sets=len(plan.selected_sets),
            duplicate_policy=plan.duplicate_policy,
            duplicate_file_count=plan.scan_result.duplicate_file_count,
            duplicate_timestamp_count=plan.scan_result.duplicate_timestamp_count,
        )
        for line in plan_lines(
            windows=plan.windows,
            selected_sets=plan.selected_sets,
            layout=plan.layout,
            fps=plan.fps,
            frame_rate=plan.frame_rate,
            encoder=plan.encoder,
            black_intervals=plan.black_intervals,
            unreadable_clips=plan.unreadable_clips,
        ):
            print(line)
        for line in scan_note_lines(plan.scan_result, plan.selected_sets):
            print(line)
        print(f"  Tools:  tescam-cli {__version__}, FFmpeg {printable(plan.ffmpeg_version or 'version unknown')}")
        for line in assumed_length_lines(plan.selected_sets) + space_lines(
            plan.workdir_arg, plan.output_file, plan.selected_sets, plan.layout.cameras, plan.encoder.mode
        ):
            print(printable(line))

    def print_leftovers(self, paths: list[Path]) -> None:
        if not paths:
            return
        print(f"Left over from other runs ({len(paths)}). When no other run is active, these can be deleted:")
        for path in paths[:5]:
            print(f"  - {printable(path)}")
        if len(paths) > 5:
            print(f"  ... {len(paths) - 5} more")

    def print_progress(self, event: RenderProgress) -> None:
        text = progress_text(event.index, event.total, event.fraction, event.speed, event.remaining_seconds)
        now = time.monotonic()
        if sys.stdout.isatty():
            print("\r" + text.ljust(self._progress_width), end="", flush=True)
            self._progress_width = len(text)
        elif self._progress_printed is None:
            self._progress_printed = now  # a short render needs no line
        elif now - self._progress_printed >= PROGRESS_LINE_SECONDS:
            self._progress_printed = now
            print(text)

    def end_progress(self) -> None:
        if self._progress_width:
            print()
            self._progress_width = 0

    def print_done(
        self,
        output: Path,
        workdir: Path,
        keep_workdir: bool,
        planned_output: Optional[Path] = None,
        occupied: Sequence[Path] = (),
    ) -> None:
        """``keep_workdir`` means the work directory still exists after the run.

        ``occupied`` holds the names that were taken when the movie was published.
        """
        if planned_output is not None:
            # The folder of a published path has its links resolved.
            planned_output = planned_output.parent.resolve() / planned_output.name
        print(f"Done: {printable(output)}")
        if planned_output in occupied and output != planned_output:
            print(
                f"Note: {printable(planned_output)} was planned but is taken, so this run published {printable(output)}. "
                "The existing file was not changed."
            )
        elif planned_output is not None and output != planned_output:
            print(
                f"Note: {printable(planned_output)} was planned, but {printable(output)} had become free, "
                "so this run used that name."
            )
        elif output in occupied:
            print(f"Note: replaced the file that was already at {printable(output)}.")
        if keep_workdir:
            print(f"Workdir kept: {printable(workdir)}")

    def print_unfinished(self, lines: list[str]) -> None:
        for line in lines:
            print(printable(line), file=sys.stderr)

    def handle_render_event(self, event: RenderEvent) -> None:
        if isinstance(event, RenderStarted):
            print(f"Using ffmpeg: {printable(event.ffmpeg)}")
            print(f"Using ffprobe: {printable(event.ffprobe)}")
            print(
                f"Canvas: {event.canvas_width}x{event.canvas_height} | "
                f"Layout: {event.layout} | FPS: {event.fps:.3f} | Mode: {event.mode}"
            )
            print(f"Clip sets selected: {event.selected_count}")
        elif isinstance(event, RenderUnreadableClips):
            print(f"Warning: {len(event.paths)} unreadable or missing clip(s) will render as black placeholders.")
            for clip_path in event.paths[:5]:
                print(f"  - {printable(clip_path)}")
            if len(event.paths) > 5:
                print(f"  ... {len(event.paths) - 5} more")
        elif isinstance(event, RenderCoverageGaps):
            print(f"Warning: {len(event.gaps)} camera interval(s) have no video and will render black.")
            for gap in event.gaps:
                print(f"  - {gap.describe()}")
        elif isinstance(event, RenderPartStarted):
            print(
                f"[{event.index}/{event.total}] {event.timestamp} "
                f"trim {event.trim_start:.3f}s -> {event.trim_end:.3f}s"
            )
        elif isinstance(event, RenderProgress):
            self.print_progress(event)
        elif isinstance(event, RenderProgressEnded):
            self.end_progress()
        elif isinstance(event, RenderPartsReused):
            print(f"Using the finished parts of an earlier run: {printable(event.folder)}")
        elif isinstance(event, RenderConcatStarted):
            self.parts_complete = True
            print("Concatenating final MP4...")


def event_margin(text: str) -> float:
    try:
        value = float(text)
    except ValueError:
        value = math.nan
    if not 0.0 <= value <= MAX_EVENT_MARGIN_SECONDS:
        raise argparse.ArgumentTypeError(
            f"{text!r} is not a number of seconds from 0 to {MAX_EVENT_MARGIN_SECONDS:.0f}"
        )
    return value


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="tescam-cli",
        description="Cross-platform Tescam CLI composer. Default output: Evidence HEVC MP4.",
        epilog=(
            "Every mode encodes one new MP4 of the composed camera grid: cameras are scaled, tiled and "
            "converted to 8-bit 4:2:0 first. 'lossless' is lossless for that grid, not a copy of the "
            "original streams. Original tracks, audio, SEI telemetry and telemetry overlays are not kept; "
            "the original clips themselves are the unaltered copy. "
            "Exit codes: 0 done, 1 error, 2 wrong options, 130 interrupted."
        ),
    )
    parser.add_argument("source", nargs="?", help="Tescam source folder")
    parser.add_argument("--version", action="version", version=f"tescam-cli {__version__}")
    parser.add_argument(
        "-o",
        "--output",
        help=(
            "Output MP4 path or output directory. A path that ends in a slash is a directory and is created "
            "when needed. Default: the folder 'output' inside the source."
        ),
    )
    parser.add_argument("--start", help="Start time. Accepts DD/MM/YYYY-HH:MM:SS, YYYY-MM-DD HH:MM:SS, YYYY-MM-DD_HH-MM-SS")
    parser.add_argument("--end", help="End time. Accepts DD/MM/YYYY-HH:MM:SS, YYYY-MM-DD HH:MM:SS, YYYY-MM-DD_HH-MM-SS")
    parser.add_argument(
        "--profile",
        choices=sorted(PROFILE_LABELS.keys()),
        default="auto",
        help="Car/layout profile. Auto uses clip detection. legacy4 forces 4-camera. sixcam forces 6-camera.",
    )
    parser.add_argument(
        "--mode",
        choices=["evidence-hevc", "lossless", "quality", "review", "share"],
        default="evidence-hevc",
        help=(
            "Every mode re-encodes the composed grid; none preserves the original tracks. "
            "evidence-hevc = app-style evidence export, x265 CRF 6. "
            "lossless = x265 lossless HEVC of the composed grid (archival, very large; "
            "exact to the grid, not to the source streams). "
            "quality = legacy alias for evidence-hevc. "
            "review = near-source quality at a fraction of the size "
            "(VideoToolbox or x265 CRF 23). "
            "share = small, messageable files (VideoToolbox or x265 CRF 28)."
        ),
    )
    parser.add_argument(
        "--duplicate-policy",
        choices=[policy.value for policy in DuplicatePolicy],
        default=DuplicatePolicy.MERGE_BY_TIME.value,
        help="How to handle duplicate clips that share the same timestamp and camera.",
    )
    parser.add_argument(
        "--output-conflict",
        choices=[policy.value for policy in OutputConflictPolicy],
        default=OutputConflictPolicy.UNIQUE.value,
        help="How to handle an output file that already exists.",
    )
    parser.add_argument("--x265-preset", default="medium", help="x265 preset for encode speed/compression ratio")
    parser.add_argument("--ffmpeg", help="Path to ffmpeg")
    parser.add_argument("--ffprobe", help="Path to ffprobe")
    parser.add_argument("--workdir", help="Working directory for intermediate parts")
    parser.add_argument("--keep-workdir", action="store_true", help="Keep intermediate files")
    parser.add_argument(
        "--loglevel",
        default="info",
        help="FFmpeg log level for the report of a failed step; a render that works shows no log (default: info)",
    )
    parser.add_argument("--interactive", action="store_true", help="Force prompt mode even when arguments are supplied")
    parser.add_argument(
        "--list-events",
        action="store_true",
        help="List Sentry/Saved events (from event.json) and exit, without rendering.",
    )
    parser.add_argument(
        "--full-reasons",
        action="store_true",
        help="Show event reasons in full with --list-events (the table shortens long ones).",
    )
    parser.add_argument(
        "--event",
        type=int,
        metavar="N",
        help="Export the Nth event from --list-events, as a window centred on its trigger moment.",
    )
    parser.add_argument(
        "--pre",
        type=event_margin,
        metavar="SECONDS",
        help="Seconds of footage before the trigger moment when using --event (default: 30, at most 86400).",
    )
    parser.add_argument(
        "--post",
        type=event_margin,
        metavar="SECONDS",
        help="Seconds of footage after the trigger moment when using --event (default: 30, at most 86400).",
    )
    parser.add_argument("--dry-run", action="store_true", help="Scan and print resolved plan without rendering")
    parser.add_argument(
        "--dry-run-json",
        nargs="?",
        const="-",
        metavar="PATH",
        help="Scan and emit the resolved dry-run manifest as JSON to stdout or PATH without rendering.",
    )
    return parser


def check_options(parser: argparse.ArgumentParser, args: argparse.Namespace) -> None:
    """Stop at options that contradict each other, and name those without an effect."""

    def refuse_with(option: str, others: dict[str, bool]) -> None:
        for other, given in others.items():
            if given:
                parser.error(f"{option} cannot be used together with {other}")

    has_range = {"--start": args.start is not None, "--end": args.end is not None}
    if args.list_events:
        refuse_with("--list-events", {
            "--event": args.event is not None,
            "--interactive": args.interactive,
            "--dry-run-json": args.dry_run_json is not None,
            **has_range,
        })
    if args.event is not None:
        refuse_with("--event", {"--interactive": args.interactive, **has_range})
    elif args.pre is not None or args.post is not None:
        print_note("--pre and --post have an effect only with --event.")
    if args.full_reasons and not args.list_events:
        print_note("--full-reasons has an effect only with --list-events.")

    if args.source is None:
        if args.dry_run_json not in (None, "-") and os.path.isdir(os.path.expanduser(args.dry_run_json)):
            parser.error(
                "--dry-run-json took the folder as the name of its own file. Name the source first: "
                "tescam-cli SOURCE --dry-run-json"
            )
        if args.list_events or args.event is not None:
            parser.error("--list-events and --event need a source folder")
        if not args.interactive and (sys.stdin is None or not sys.stdin.isatty()):
            parser.error("name the source folder: there is no terminal to ask for it")


def print_note(text: str) -> None:
    """Standard error, because standard output can hold the JSON manifest."""
    print(f"Note: {text}", file=sys.stderr)


@dataclass
class RunState:
    """What a render attempt had done when it stopped, for honest reporting."""

    workdir: Path
    before: dict[Path, FileState]
    published: list[Path]


@termination_as_interrupt()
def main(argv: Optional[list[str]] = None) -> int:
    for stream in (sys.stdout, sys.stderr):
        # A name that the output encoding lacks must not stop the run, and a log
        # file or a pipe gets every line at once.
        reconfigure = getattr(stream, "reconfigure", None)
        if reconfigure is not None:
            reconfigure(errors="backslashreplace", line_buffering=True)
    parser = build_parser()
    args = parser.parse_args(argv)
    check_options(parser, args)
    run_state: Optional[RunState] = None
    presenter = CliPresenter()

    try:
        interactive = args.interactive or args.source is None
        selected_event: Optional[tuple[int, CamEvent]] = None
        event_window: Optional[EventWindow] = None
        if args.list_events or args.event is not None:
            source_dir = Path(args.source).expanduser().resolve()
            require_source_folder(source_dir)
            events = scan_events_with_warnings(source_dir, name_folders=args.list_events)
            # Without an event no clip scan follows that would mention encrypted clips.
            encrypted = 0 if events else count_encrypted_clips(source_dir)
            if args.list_events:
                print_events_table(events, full_reasons=args.full_reasons, encrypted_clip_count=encrypted)
                return 0
            event_window = resolve_event_window(
                events,
                args.event,
                DEFAULT_EVENT_MARGIN_SECONDS if args.pre is None else args.pre,
                DEFAULT_EVENT_MARGIN_SECONDS if args.post is None else args.post,
                encrypted_clip_count=encrypted,
            )
            selected_event = (args.event, events[args.event - 1])

        # Listing events reads small text files only, so the tools are not needed before this point.
        media_probe = MediaProbe(probe_cache=RunProbeCache())
        ffmpeg, ffprobe = resolve_tools(args.ffmpeg, args.ffprobe)
        duplicate_policy = DuplicatePolicy(args.duplicate_policy)
        output_conflict = OutputConflictPolicy(args.output_conflict)

        if interactive:
            # Standard output holds the manifest alone, so the questions go to standard error.
            with redirect_stdout(sys.stderr) if args.dry_run_json == "-" else nullcontext():
                options = prompt_run_options(
                    ffmpeg=ffmpeg,
                    ffprobe=ffprobe,
                    duplicate_policy=duplicate_policy,
                    output_conflict=output_conflict,
                    media_probe=media_probe,
                    given=args,
                )
        else:
            options = RunOptions(
                source_dir=Path(args.source).expanduser().resolve(),
                output_arg=args.output,
                start_arg=args.start,
                end_arg=args.end,
                profile=args.profile,
                mode=args.mode,
                ffmpeg=ffmpeg,
                ffprobe=ffprobe,
                workdir_arg=Path(args.workdir).expanduser().resolve() if args.workdir else None,
                keep_workdir=args.keep_workdir,
                x265_preset=args.x265_preset,
                loglevel=args.loglevel,
                duplicate_policy=duplicate_policy,
                output_conflict=output_conflict,
                event=event_window,
            )

        plan = RunPlanBuilder(media_probe=media_probe, folders_reported=interactive).build(options)

        if args.dry_run_json is None:
            if selected_event is not None:
                print(describe_event(*selected_event))
            presenter.print_plan(plan)
        if plan.x265_preset != parser.get_default("x265_preset") and "libx265" not in plan.encoder.args:
            print_note(f"the x265 preset has no effect: {plan.encoder.label} does not use x265 on this computer.")

        if args.dry_run or args.dry_run_json is not None:
            if args.dry_run_json is not None:
                manifest = plan.dry_run_manifest()
                write_manifest_json(manifest, args.dry_run_json)
            else:
                print("Dry run: nothing was rendered or written.")
            return 0

        presenter.print_leftovers(
            [path for path in find_leftovers(plan.output_base) if path.resolve() != plan.workdir_arg]
        )
        workdir, _workdir_was_explicit = prepare_workdir(plan.workdir_arg)
        # Paths the run may publish: the planned name and the name the conflict
        # policy starts from. Their state before the run is the baseline for
        # reporting what an unfinished run left behind.
        watched = list(dict.fromkeys([plan.output_file, plan.output_base]))
        run_state = RunState(
            workdir=workdir,
            before={path: FileState.of(path) for path in watched},
            published=[],
        )
        occupied: list[Path] = []
        compose_plan = plan.to_compose_plan(workdir, media_probe, render_reporter=presenter)
        try:
            output = compose(
                compose_plan, plan.output_conflict, plan.protected_sources, plan.output_base,
                published=run_state.published, occupied=occupied,
            )
        finally:
            # Complete parts took the whole encoding time and need only the last step.
            if not plan.keep_workdir and workdir.exists() and not has_finished_parts(workdir):
                shutil.rmtree(workdir, ignore_errors=True)
        presenter.print_done(
            output, workdir, workdir.exists(), planned_output=plan.output_file, occupied=occupied
        )
        run_state = None
        return 0
    except KeyboardInterrupt:
        print("Interrupted.", file=sys.stderr)
        report_unfinished("interrupted", run_state, presenter)
        return 130
    except EOFError:
        # Only the prompts read standard input: Ctrl-D, or fewer answers than questions.
        print("\nCancelled: the input ended before every question was answered.", file=sys.stderr)
        return 130
    except (RuntimeError, OSError, ToolResolutionError, OverflowError) as exc:
        if isinstance(exc, OverflowError):
            exc = RuntimeError(f"A time lies outside the years 1 to 9999 ({exc}).")
        # An ffmpeg failure is a report of several lines; every other message is one.
        text = printable(exc, keep_line_breaks=isinstance(exc, FfmpegRuntimeError))
        print(f"ERROR: {text}", file=sys.stderr)
        report_unfinished("failed", run_state, presenter)
        return 1


def report_unfinished(kind: str, state: Optional[RunState], presenter: CliPresenter) -> None:
    """After an interrupted or failed render: what was and was not left behind."""
    if state is None:
        return
    presenter.print_unfinished(
        unfinished_lines(kind=kind, before=state.before, published=state.published, workdir=state.workdir)
    )
    if presenter.parts_complete and not state.published and has_finished_parts(state.workdir):
        presenter.print_unfinished([
            "  All parts in it are complete. Run the same command again with --workdir and this folder "
            "to repeat only the last step."
        ])


def describe_event(number: int, event: CamEvent) -> str:
    when = event.timestamp.strftime("%Y-%m-%d %H:%M:%S") if event.timestamp else "(no timestamp)"
    kind = "sentry" if event.category == "SentryClips" else "saved"
    return f"Event {number}: {when} {kind} | {printable(event.reason or '-')} | {printable(event.location)}"


def selected_sets_to_clip_sets(selected_sets):
    for selected in selected_sets:
        yield selected.clip_set


def encrypted_events_note(count: int) -> str:
    return (
        f"The source holds {count} encrypted clip(s). The car encrypted them, so they cannot be opened here. "
        f"{ENCRYPTED_WAYS_OUT}"
    )


def print_events_table(events: list[CamEvent], full_reasons: bool = False, encrypted_clip_count: int = 0) -> None:
    if not events:
        print("No Sentry/Saved events found (no readable event.json in this folder or below it).")
        if encrypted_clip_count:
            print(encrypted_events_note(encrypted_clip_count))
        return
    print(f"{len(events)} event(s):")
    print(f"  {'#':>3}  {'When':19}  {'Kind':6}  {'Reason':32}  Location")
    shortened = False
    for index, event in enumerate(events, start=1):
        when = event.timestamp.strftime("%Y-%m-%d %H:%M:%S") if event.timestamp else "(no timestamp)"
        kind = "sentry" if event.category == "SentryClips" else "saved"
        reason = printable(event.reason or "-")
        cell = reason_cell(reason, full=False)
        print(f"  {index:>3}  {when:19}  {kind:6}  {cell:32}  {printable(event.location)}")
        if cell != reason:
            if full_reasons:
                print(f"       Reason: {reason}")
            else:
                shortened = True
    if shortened:
        print("\nSome reasons are shortened (marked …). Add --full-reasons to see them in full.")
    print("\nExport one with: tescam-cli <source> --event N -o <out.mp4>")


def resolve_event_window(
    events: list[CamEvent],
    index: int,
    pre_seconds: float,
    post_seconds: float,
    encrypted_clip_count: int = 0,
) -> EventWindow:
    """Resolve a 1-based --event index to the window around its trigger."""
    if not events:
        message = "No Sentry/Saved events found to export."
        if encrypted_clip_count:
            message += f" {encrypted_events_note(encrypted_clip_count)}"
        raise RuntimeError(message)
    if index < 1 or index > len(events):
        raise RuntimeError(f"--event {index} is out of range (1..{len(events)}). Use --list-events to see them.")
    event = events[index - 1]
    if event.timestamp is None:
        raise RuntimeError(
            f"Event {index} ({event.folder.name}) has no parseable trigger timestamp; cannot centre a window on it."
        )
    # Checked after the rounding to whole microseconds, which can leave nothing of a tiny margin.
    before = timedelta(seconds=max(0.0, pre_seconds))
    after = timedelta(seconds=max(0.0, post_seconds))
    if (before + after).total_seconds() <= SHORTEST_PASSAGE_SECONDS:
        raise RuntimeError(
            f"--pre and --post must add up to more than {SHORTEST_PASSAGE_SECONDS} seconds: "
            "a shorter passage is never exported."
        )
    return EventWindow(event.timestamp, before, after)



def probe_copy_lengths(ffprobe: Path, media_probe: MediaProbe) -> CopyLengths:
    """Tells the scan how long each copy of a clip is, and which copy cannot be read."""

    def length(path: Path) -> Optional[float]:
        try:
            return media_probe.duration(ffprobe, path) if media_probe.has_video_stream(ffprobe, path) else None
        except (FfmpegRuntimeError, OSError):
            return None

    def lengths(paths: Sequence[Path]) -> Dict[Path, Optional[float]]:
        return _concurrent_probe([(path, lambda path=path: length(path)) for path in paths])

    return lengths


def probe_copy_losses(ffprobe: Path, media_probe: MediaProbe) -> CopyLosses:
    """Tells the scan which copies of a clip hold fewer pictures than they declare."""

    def losses(paths: Sequence[Path]) -> list[Path]:
        lost = _concurrent_probe([(path, lambda path=path: media_probe.lost_pictures(ffprobe, path)) for path in paths])
        return [path for path in paths if lost[path]]

    return losses


def scan_source_with_warnings(
    source_dir: Path,
    duplicate_policy: DuplicatePolicy,
    copy_lengths: Optional[CopyLengths] = None,
    copy_losses: Optional[CopyLosses] = None,
) -> ScanResult:
    """Scan, and name on standard error what had to be left out."""
    skipped: list[tuple[Path, OSError]] = []
    skipped_files: list[tuple[Path, OSError]] = []
    encrypted = 0
    try:
        result = scan_source(
            source_dir,
            duplicate_policy=duplicate_policy,
            on_unreadable_folder=lambda folder, error: skipped.append((folder, error)),
            on_unreadable_file=lambda path, error: skipped_files.append((path, error)),
            copy_lengths=copy_lengths,
            copy_losses=copy_losses,
        )
        encrypted = result.encrypted_clip_count
        return result
    finally:
        for folder, error in skipped[:UNREADABLE_FOLDERS_SHOWN]:
            print(
                f"Warning: folder could not be read, its clips are left out: {printable(folder)} "
                f"({error.strerror or error})",
                file=sys.stderr,
            )
        if len(skipped) > UNREADABLE_FOLDERS_SHOWN:
            print(
                f"Warning: {len(skipped) - UNREADABLE_FOLDERS_SHOWN} more folder(s) could not be read "
                f"({len(skipped)} in total).",
                file=sys.stderr,
            )
        for path, error in skipped_files[:UNREADABLE_FOLDERS_SHOWN]:
            print(
                f"Warning: item could not be read and is left out: {printable(path)} ({error.strerror or error})",
                file=sys.stderr,
            )
        if len(skipped_files) > UNREADABLE_FOLDERS_SHOWN:
            print(
                f"Warning: {len(skipped_files) - UNREADABLE_FOLDERS_SHOWN} more item(s) could not be read "
                f"({len(skipped_files)} in total).",
                file=sys.stderr,
            )
        # A scan that found nothing else raises an error that says all of this.
        if encrypted:
            print(
                f"Warning: {encrypted} encrypted clip(s) are left out: the car encrypted them, so they cannot be "
                f"opened here. {ENCRYPTED_WAYS_OUT}",
                file=sys.stderr,
            )
        if skipped or skipped_files or encrypted:
            print("Warning: time shown as having no footage may be recorded there.", file=sys.stderr)


def scan_events_with_warnings(source_dir: Path, name_folders: bool) -> list[CamEvent]:
    """Find the events, and name on standard error what could not be read.

    ``name_folders`` is off when a clip scan follows, which names the same folders.
    """
    skipped: list[tuple[Path, str]] = []

    def skip(path: Path, reason: str) -> None:
        if name_folders or path.name == "event.json":
            skipped.append((path, reason))

    events = scan_events(source_dir, on_unreadable=skip)
    for path, reason in skipped[:UNREADABLE_FOLDERS_SHOWN]:
        print(f"Warning: could not be read for events: {printable(path)} ({printable(reason)})", file=sys.stderr)
    if len(skipped) > UNREADABLE_FOLDERS_SHOWN:
        print(
            f"Warning: {len(skipped) - UNREADABLE_FOLDERS_SHOWN} more event file(s) or folder(s) could not be read "
            f"({len(skipped)} in total).",
            file=sys.stderr,
        )
    return events


def resolve_time_arg(value: Union[str, datetime]) -> datetime:
    return value if isinstance(value, datetime) else parse_user_datetime(value)


def parse_user_datetime(value: str) -> datetime:
    candidates = [
        "%d/%m/%Y-%H:%M:%S",
        "%Y-%m-%d %H:%M:%S",
        "%Y-%m-%d_%H-%M-%S",
        "%Y-%m-%dT%H:%M:%S",
        "%Y-%m-%dT%H:%M",
        "%Y-%m-%d %H:%M",
        "%d/%m/%Y-%H:%M",
    ]
    last_error = None
    for fmt in candidates:
        try:
            return datetime.strptime(value.strip(), fmt)
        except ValueError as exc:
            last_error = exc
    raise RuntimeError(
        "Could not parse datetime. Use DD/MM/YYYY-HH:MM:SS, YYYY-MM-DD HH:MM:SS, or YYYY-MM-DD_HH-MM-SS."
    ) from last_error



def dataset_range(
    clip_sets,
    ffprobe: Path,
    media_probe: Optional[MediaProbe] = None,
) -> tuple[datetime, datetime]:
    """``recorded_stretch`` as the clock showed it."""
    last = recorded_stretch(clip_sets, ffprobe, media_probe)[1]
    return clip_sets[0].start_time, clip_sets[0].clock.wall(last)


def recorded_stretch(
    clip_sets: Sequence[ClipSet],
    ffprobe: Path,
    media_probe: Optional[MediaProbe] = None,
) -> Stretch:
    """The instants at which the first recording starts and the last one ends."""
    # Sets can overlap, so the last one to start is not always the last to end.
    # The run cache keeps the durations for the selection, which also stops the run
    # when a clip in the range got no answer from ffprobe.
    first_start = clip_sets[0].instant
    clip_sets = sets_that_can_end_last(clip_sets)
    durations = _concurrent_probe([
        (index, lambda cs=clip_set: clip_set_duration(cs, ffprobe, media_probe=media_probe, unanswered=[]))
        for index, clip_set in enumerate(clip_sets)
    ])
    end = max(clip_set.instant + timedelta(seconds=durations[index]) for index, clip_set in enumerate(clip_sets))
    return first_start, end



def default_output_filename(mode: str, start_time: datetime, end_time: datetime) -> str:
    start_label = format_clip_timestamp(start_time)
    end_label = format_clip_timestamp(end_time)
    return f"tescam_{mode}_{start_label}_to_{end_label}.mp4"



def resolve_output_path(
    source_dir: Path,
    output_arg: Optional[str],
    mode: str,
    start_time: datetime,
    end_time: datetime,
    output_conflict: OutputConflictPolicy = OutputConflictPolicy.UNIQUE,
    protected_sources: Optional[list[Path]] = None,
    apply_policy: bool = True,
) -> Path:
    sources = protected_sources or ()
    if output_arg:
        raw_path = Path(output_arg).expanduser()
        raw_path = raw_path.parent.resolve() / raw_path.name
        if raw_path.is_dir() or output_arg.endswith(("/", os.sep)):
            if raw_path.exists() and not raw_path.is_dir():
                raise RuntimeError(f"The output folder is a file: {raw_path}. Choose a new output path.")
            path = raw_path / default_output_filename(mode, start_time, end_time)
        else:
            protect_sources(raw_path, sources)
            if output_conflict == OutputConflictPolicy.OVERWRITE:
                refuse_to_replace_recording(raw_path)
            path = raw_path
    else:
        output_dir = source_dir / "output"
        resolved_dir = output_dir.resolve()
        if output_dir.is_symlink() or resolved_dir.parent != source_dir.resolve():
            raise RuntimeError(
                f"The default output folder is a symbolic link: {output_dir}. "
                "Give the source folder on the command line and name the destination with -o."
            )
        path = resolved_dir / default_output_filename(mode, start_time, end_time)
        if output_conflict == OutputConflictPolicy.OVERWRITE and path.is_symlink():
            raise RuntimeError(
                f"The default output file is a symbolic link: {path}. "
                "It is replaced only when you name the destination with -o."
            )

    if output_conflict == OutputConflictPolicy.OVERWRITE and path.is_symlink():
        protect_sources(path, sources)
        path = path.resolve()
    if path.suffix.lower() != ".mp4":
        other_format = path.suffix.lower() in OTHER_VIDEO_SUFFIXES
        path = path.with_suffix(".mp4") if other_format else path.with_name(f"{path.name}.mp4")
    protect_sources(path, sources)
    if output_conflict == OutputConflictPolicy.OVERWRITE:
        refuse_to_replace_recording(path)
    if output_conflict == OutputConflictPolicy.OVERWRITE and path.is_symlink():
        # Normalising a name can reveal another alias. Keep an MP4 alias
        # intact and avoid replacing either a link or a non-MP4 referent.
        target = path.resolve()
        if target.suffix.lower() != ".mp4":
            raise RuntimeError(f"Output alias does not point to an MP4: {path}. Choose a new output path.")
        path = target
        refuse_to_replace_recording(path)
    return apply_output_conflict_policy(path, output_conflict) if apply_policy else path



def apply_output_conflict_policy(path: Path, policy: OutputConflictPolicy) -> Path:
    if not (path.exists() or path.is_symlink()) or policy == OutputConflictPolicy.OVERWRITE:
        return path
    if policy == OutputConflictPolicy.ERROR:
        raise RuntimeError(f"Output file already exists: {path}")
    return unique_output_path(path)



def unique_output_path(path: Path) -> Path:
    if not (path.exists() or path.is_symlink()):
        return path
    parent = path.parent
    stem = path.stem
    suffix = path.suffix
    for counter in range(2, 10_000):
        candidate = parent / f"{stem}-{counter}{suffix}"
        if not (candidate.exists() or candidate.is_symlink()):
            return candidate
    raise RuntimeError(f"Could not find an available output filename next to: {path}")



def typed_path(text: str) -> str:
    """A path from a prompt. Terminals insert a dragged file with quotation marks or escapes."""
    text = text.strip()
    if not text or Path(text).expanduser().exists():
        return text
    if os.name == "nt":
        return text[1:-1] if len(text) > 2 and text[0] == text[-1] and text[0] in "\"'" else text
    try:
        words = shlex.split(text)
    except ValueError:  # an apostrophe in an ordinary name
        return text
    return words[0] if len(words) == 1 and words[0] else text


def prompt_run_options(
    ffmpeg: Path,
    ffprobe: Path,
    duplicate_policy: DuplicatePolicy,
    output_conflict: OutputConflictPolicy,
    media_probe: MediaProbe,
    given: Optional[argparse.Namespace] = None,
) -> RunOptions:
    """Ask for the run options. Those ``given`` on the command line are the defaults."""
    if given is None:
        given = build_parser().parse_args([])
    given_start = resolve_time_arg(given.start) if given.start else None
    given_end = resolve_time_arg(given.end) if given.end else None

    source_hint = f" [{printable(given.source)}]" if given.source else ""
    while True:
        raw_source = typed_path(input(f"Tescam source folder{source_hint}: ")) or given.source
        if not raw_source:
            print("Enter a folder.")
            continue
        source_dir = Path(raw_source).expanduser().resolve()
        if source_dir.is_dir():
            break
        print(f"Not a folder: {printable(source_dir)}")

    scan_result = scan_source_with_warnings(
        source_dir,
        duplicate_policy,
        copy_lengths=probe_copy_lengths(ffprobe, media_probe),
        copy_losses=probe_copy_losses(ffprobe, media_probe),
    )
    clip_sets = scan_result.clip_sets
    first_start, last_end = dataset_range(clip_sets, ffprobe, media_probe)
    cameras = cameras_in_sets(clip_sets)
    print(
        f"Found {len(clip_sets)} clip sets | "
        f"Range: {first_start} -> {last_end} | "
        f"Cameras: {', '.join(camera.display_name for camera in sorted(cameras, key=lambda item: item.value))}"
    )
    if scan_result.has_conflicts:
        print(
            "Duplicates: "
            f"{scan_result.duplicate_file_count} file(s), "
            f"{scan_result.duplicate_timestamp_count} timestamp collision(s) | "
            f"Policy: {duplicate_policy.display_name}"
        )

    print("Car/layout profile:")
    print("  1) auto    - Auto-detect from clips")
    print("  2) legacy4 - Tesla legacy 4-camera layout")
    print("  3) sixcam  - Tesla 6-camera layout")
    profile = prompt_choice(
        f"Profile [{given.profile}]: ", default=given.profile, allowed={"auto", "legacy4", "sixcam", "1", "2", "3"}
    )
    profile = {"1": "auto", "2": "legacy4", "3": "sixcam"}.get(profile, profile)

    start_default, end_default = given_start or first_start, given_end or last_end
    start_time = prompt_datetime(
        prompt=f"Start [{start_default.strftime('%d/%m/%Y-%H:%M:%S')}]: ",
        default=start_default,
    )
    end_time = prompt_datetime(
        prompt=f"End   [{end_default.strftime('%d/%m/%Y-%H:%M:%S')}]: ",
        default=end_default,
    )

    print("Output mode (every mode encodes the composed camera grid into a new MP4;")
    print("none preserves the original tracks, audio or SEI telemetry):")
    print("  1) evidence-hevc - App-style Evidence HEVC, x265 CRF 6")
    print("  2) lossless      - x265 lossless HEVC of the composed grid (not the source streams), very large files")
    print("  3) review        - near-source quality, much smaller (VideoToolbox/x265 CRF 23)")
    print("  4) share         - small, messageable files (VideoToolbox/x265 CRF 28)")
    mode = prompt_choice(
        f"Mode [{given.mode}]: ",
        default=given.mode,
        allowed={"evidence-hevc", "lossless", "quality", "review", "share", "1", "2", "3", "4"},
    )
    mode = {"1": "evidence-hevc", "2": "lossless", "3": "review", "4": "share"}.get(mode, mode)

    default_output: Optional[Path] = None
    try:
        default_output = resolve_output_path(
            source_dir,
            given.output,
            mode,
            start_time,
            end_time,
            output_conflict=(
                OutputConflictPolicy.OVERWRITE
                if output_conflict == OutputConflictPolicy.OVERWRITE
                else OutputConflictPolicy.UNIQUE
            ),
        )
    except RuntimeError as exc:
        print(printable(exc))  # there is no safe default, so a destination has to be named
    if default_output is None:
        raw_output = ""
        while not raw_output:
            raw_output = typed_path(input("Output MP4: "))
    else:
        replaces = output_conflict == OutputConflictPolicy.OVERWRITE and default_output.exists()
        replace_note = " (exists and will be replaced)" if replaces else ""
        raw_output = typed_path(input(f"Output MP4 [{printable(default_output)}]{replace_note}: "))
    if not raw_output and output_conflict == OutputConflictPolicy.ERROR:
        # The plan would go back to the taken name and stop; use the free one shown.
        raw_output = str(default_output)

    raw_workdir = typed_path(input(f"Workdir [{printable(given.workdir or 'temporary')}]: ")) or given.workdir
    workdir_arg = Path(raw_workdir).expanduser().resolve() if raw_workdir else None

    keep_workdir = workdir_arg is not None  # a named work directory is always kept
    if not keep_workdir:
        raw_keep = input(f"Keep intermediate files? [{'Y' if given.keep_workdir else 'N'}]: ").strip().lower()
        keep_workdir = raw_keep in {"y", "yes"} if raw_keep else given.keep_workdir

    raw_preset = input(f"x265 preset [{given.x265_preset}]: ").strip() or given.x265_preset

    return RunOptions(
        source_dir=source_dir,
        output_arg=raw_output or given.output,
        # The plan takes the limits of the recordings itself, to the instant.
        start_arg=None if start_time is first_start else start_time,
        end_arg=None if end_time is last_end else end_time,
        profile=profile,
        mode=mode,
        ffmpeg=ffmpeg,
        ffprobe=ffprobe,
        workdir_arg=workdir_arg,
        keep_workdir=keep_workdir,
        x265_preset=raw_preset,
        loglevel=given.loglevel,
        duplicate_policy=duplicate_policy,
        output_conflict=output_conflict,
    )



def prompt_datetime(prompt: str, default: datetime) -> datetime:
    while True:
        value = input(prompt).strip()
        if not value:
            return default
        try:
            return parse_user_datetime(value)
        except RuntimeError as exc:
            print(exc)



def prompt_choice(prompt: str, default: str, allowed: set[str]) -> str:
    while True:
        value = input(prompt).strip().lower()
        if not value:
            return default
        if value in allowed:
            return value
        print(f"Allowed: {', '.join(sorted(allowed))}")



def print_summary(
    source_dir: Path,
    output_file: Path,
    start_time: datetime,
    end_time: datetime,
    layout: str,
    mode: str,
    camera_dimensions: dict[Camera, object],
    sets: int,
    duplicate_policy: DuplicatePolicy,
    duplicate_file_count: int,
    duplicate_timestamp_count: int,
) -> None:
    dimension_text = ", ".join(
        f"{camera.value}={dims.width}x{dims.height}"
        for camera, dims in sorted(camera_dimensions.items(), key=lambda item: item[0].value)
    )
    print("Plan:")
    print(f"  Source: {printable(source_dir)}")
    print(f"  Output: {printable(output_file)}")
    print(f"  Range:  {start_time} -> {end_time}")
    print(f"  Layout: {layout} | Sets: {sets}")
    print(f"  Mode:   {mode}")
    print(f"  Cells:  {dimension_text}")
    print(f"  Dups:   {duplicate_policy.display_name} | Files: {duplicate_file_count} | Timestamps: {duplicate_timestamp_count}")


if __name__ == "__main__":  # pragma: no cover
    raise SystemExit(main())
