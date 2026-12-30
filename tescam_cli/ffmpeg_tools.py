from __future__ import annotations

import json
import math
import os
import platform
import re
import statistics
import sys
from dataclasses import dataclass
from functools import lru_cache
from pathlib import Path
from tempfile import NamedTemporaryFile
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

from .concat_safety import ffconcat_path as ffconcat_path
from .frame_rate import MIN_EXPORT_FPS
from .models import Dimensions, EncoderPlan
from .probe_cache import RunProbeCache
from .process_tools import LimitedProcessTimeout, executable_regular_file, run_limited_process
from .scanner import printable

DEFAULT_DURATION_SECONDS = 60.0
DEFAULT_FFPROBE_TIMEOUT_SECONDS = 20.0
DEFAULT_TOOL_QUERY_TIMEOUT_SECONDS = 15.0
# Decoding a whole clip takes far longer than reading its header.
DEFAULT_DECODE_CHECK_TIMEOUT_SECONDS = 600.0

# The car starts a new clip about every minute. A clip that declares more than this
# is damaged or prepared, and its length would become the length of the movie.
MAX_CLIP_SECONDS = 600.0
# Longest side of a clip as shown. A declared pixel shape can stretch a small picture
# to a size that no encoder accepts.
MAX_CLIP_SIDE_PIXELS = 8192
# Longest side that the Mac hardware encoder accepts. The app has the same limit.
VIDEOTOOLBOX_MAX_SIDE_PIXELS = 8192

# Options in front of every clip that FFmpeg opens. Without them the content decides
# about the reader, and a text file under a clip name could list other files.
CLIP_INPUT_ARGS = ("-f", "mov", "-protocol_whitelist", "file")

# Normal end grace (#13, shared with the app's ``ExportSampleHold`` and
# fixtures/domain/end_grace.json): a camera whose stream ends early holds its
# last picture for this many seconds past its own end as an ordinary sample
# hold (clip sets routinely differ by tens of milliseconds per camera). Beyond
# it the cell is black and the interval is reported. Truncated streams follow
# the same rule from where decoding stopped, and so does a hole inside a clip.
NORMAL_END_GRACE_SECONDS = 0.25


class ToolResolutionError(RuntimeError):
    pass


# Number of trailing stderr lines preserved in the user-visible error summary.
# ffmpeg/ffprobe stderr is regularly hundreds of lines; only the tail is
# actionable on a real failure.
FFMPEG_ERROR_STDERR_TAIL_LINES = 40

# Longest filter graph that goes on the command line. Windows takes 32,767 characters
# for the whole line, the paths of the clips included.
MAX_INLINE_GRAPH_CHARACTERS = 20_000


class FfmpegRuntimeError(RuntimeError):
    """Raised when ffmpeg/ffprobe exits non-zero or times out.

    Carries the full structured failure payload as attributes so callers
    that want more than the human-readable summary (tests, log capture,
    future tooling) can inspect each piece. ``str(exc)`` returns the
    summary; the attributes carry the rest.

    Attributes
    ----------
    exit_code:
        Exit status returned by the failing process. ``None`` for
        timeouts / pre-launch errors where no exit code is available.
    command_args:
        The argv used to invoke the process.
    filter_graph:
        The value of the ``-filter_complex`` argument when present;
        ``None`` otherwise. Surfaced as its own labeled section in the
        summary so the failing graph is easy to spot.
    stderr_full:
        The full captured stderr string (already truncated by the
        process-tools byte limit; that's a separate concern from the
        line-tail truncation in the summary).
    stderr_tail:
        The trailing ``FFMPEG_ERROR_STDERR_TAIL_LINES`` lines of stderr
        included in the summary.
    """

    def __init__(
        self,
        message: str,
        *,
        exit_code: Optional[int] = None,
        command_args: Optional[Sequence[str]] = None,
        filter_graph: Optional[str] = None,
        stderr_full: Optional[str] = None,
        stderr_tail: Optional[str] = None,
    ) -> None:
        super().__init__(message)
        self.exit_code = exit_code
        self.command_args = tuple(command_args) if command_args is not None else None
        self.filter_graph = filter_graph
        self.stderr_full = stderr_full
        self.stderr_tail = stderr_tail


@dataclass(frozen=True)
class PictureHole:
    """A stretch inside a clip without pictures, in seconds from the clip's start."""

    last_picture: float  # when the last picture before the hole is shown; below 0 without one
    black_from: float  # that picture's own time plus the grace
    resumes: float  # the next picture; infinite when there is none


@dataclass(frozen=True)
class PictureTimes:
    """What a clip really holds, as opposed to what its index declares."""

    end: Optional[float]
    holes: Tuple[PictureHole, ...] = ()
    lost: bool = False  # fewer pictures than declared
    usual: float = 0.0  # usual interval for the last stored picture


class MediaProbe:
    """Answers about clips. ffprobe reads the metadata of an unchanged file once."""

    def __init__(
        self,
        probe_cache: Optional[RunProbeCache] = None,
        ffprobe_timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
    ) -> None:
        self.probe_cache = RunProbeCache() if probe_cache is None else probe_cache
        self.ffprobe_timeout_seconds = ffprobe_timeout_seconds

    def duration(self, ffprobe: Path, media_path: Path) -> Optional[float]:
        metadata = self._metadata(ffprobe, media_path)
        duration = _duration_of(metadata)
        # Sparse clips with reordered samples can report the decoding
        # duration even when a picture is presented later. ffprobe's pts_time
        # is presentation time with the edit list applied, so it needs no mapping.
        rate = _fps_of(metadata)
        if duration is not None and rate is not None and rate < MIN_EXPORT_FPS:
            times = self._stored(ffprobe, media_path)
            if times is not None and times.end is not None and times.end >= duration:
                return _end_with_late_picture(duration, times.end, times.usual)
        return duration

    def file_start(self, ffprobe: Path, media_path: Path) -> float:
        return _late_start_of(self._metadata(ffprobe, media_path))

    def first_picture(self, ffprobe: Path, media_path: Path) -> float:
        return _picture_start_of(self._metadata(ffprobe, media_path))

    def dimensions(self, ffprobe: Path, media_path: Path) -> Optional[Dimensions]:
        return _dimensions_of(self._metadata(ffprobe, media_path))

    def oblique_rotation(self, ffprobe: Path, media_path: Path) -> Optional[DisplayRotation]:
        metadata = self._metadata(ffprobe, media_path)
        m = _display_matrix(_video_stream(metadata))
        if (m.b == m.c == 0) or (m.a == m.d == 0):
            return None
        size = _dimensions_of(metadata)
        if size is None:
            return None
        return DisplayRotation(math.atan2(m.b, m.a), m.a * m.d < m.b * m.c, size)

    def fps_metadata(self, ffprobe: Path, media_path: Path) -> Optional[float]:
        return _fps_of(self._metadata(ffprobe, media_path))

    def has_video_stream(self, ffprobe: Path, media_path: Path) -> bool:
        return _has_video(self._metadata(ffprobe, media_path))

    def has_colour_matrix(self, ffprobe: Path, media_path: Path) -> bool:
        return _has_colour_matrix(self._metadata(ffprobe, media_path))

    def decoded_end(self, ffprobe: Path, media_path: Path) -> Optional[float]:
        times = self._decoded(ffprobe, media_path)
        return times.end if times is not None else None

    def decoded_holes(self, ffprobe: Path, media_path: Path) -> Sequence[PictureHole]:
        """Like ``picture_holes``, but counts only pictures that decode."""
        times = self._decoded(ffprobe, media_path)
        return times.holes if times is not None else ()

    def picture_holes(self, ffprobe: Path, media_path: Path) -> Sequence[PictureHole]:
        times = self._stored(ffprobe, media_path)
        return times.holes if times is not None else ()

    def lost_pictures(self, ffprobe: Path, media_path: Path) -> bool:
        times = self._stored(ffprobe, media_path)
        return times is not None and times.lost

    def frame_count(self, ffprobe: Path, media_path: Path) -> Optional[int]:
        return probe_frame_count(ffprobe, media_path, timeout_seconds=self.ffprobe_timeout_seconds)

    def choose_encoder(
        self, ffmpeg: Path, mode: str, x265_preset: str, canvas: Optional[Tuple[int, int]] = None
    ) -> EncoderPlan:
        return choose_encoder(ffmpeg, mode, x265_preset, canvas=canvas)

    def _metadata(self, ffprobe: Path, media_path: Path) -> Dict[str, Any]:
        return self.probe_cache.get_or_compute(
            ffprobe, media_path, "metadata",
            lambda: _clip_metadata(ffprobe, media_path, self.ffprobe_timeout_seconds),
        )

    def _stored(self, ffprobe: Path, media_path: Path) -> Optional[PictureTimes]:
        return self.probe_cache.get_or_compute(
            ffprobe, media_path, "stored pictures", lambda: probe_stored_pictures(ffprobe, media_path)
        )

    def _decoded(self, ffprobe: Path, media_path: Path) -> Optional[PictureTimes]:
        return self.probe_cache.get_or_compute(
            ffprobe, media_path, "decoded pictures", lambda: probe_decoded_pictures(ffprobe, media_path)
        )


class FfmpegRunner:
    def __init__(
        self, timeout_seconds: Optional[float] = None, on_frame: Optional[Callable[[int], None]] = None
    ) -> None:
        """``on_frame`` gets the number of frames written so far, about twice a second."""
        self.timeout_seconds = timeout_seconds
        self.on_frame = on_frame

    def run(self, args: Sequence[str], cwd: Optional[Path] = None) -> List[str]:
        """Run to completion; returns the error lines of a run that still exited with 0."""
        return run_command(args, cwd=cwd, timeout_seconds=self.timeout_seconds, on_frame=self.on_frame)


@lru_cache(maxsize=8)
def _encoders_text(ffmpeg_path: str, timeout_seconds: Optional[float]) -> str:
    try:
        result = run_limited_process(
            [ffmpeg_path, "-hide_banner", "-encoders"],
            timeout_seconds=timeout_seconds,
            stdout_limit_bytes=4 * 1024 * 1024,
            stderr_limit_bytes=128 * 1024,
        )
    except LimitedProcessTimeout as exc:
        raise FfmpegRuntimeError(str(exc)) from exc
    if result.returncode != 0:
        stderr = (result.stderr or "").strip()
        raise FfmpegRuntimeError(f"Failed to query ffmpeg encoders: {stderr}")
    return result.stdout


def _probe_args(ffprobe: Path, media_path: Path, entries: str) -> List[str]:
    return [
        str(ffprobe),
        "-v",
        "error",
        *CLIP_INPUT_ARGS,
        # A clip that another tool rewrote can hold sound or data in front of the video.
        "-select_streams",
        "v:0",
        "-of",
        "json",
        "-show_entries",
        entries,
        str(media_path),
    ]


def _probe_json(ffprobe: Path, media_path: Path, timeout_seconds: Optional[float]) -> Dict[str, Any]:
    """ffprobe's answer about one file; empty when ffprobe rejects the file.

    Raises ``FfmpegRuntimeError`` when ffprobe gave no answer (two timeouts, a
    crash, or it could not start properly). That says nothing about the file, so
    it must not count as "no video".
    """
    argv = _probe_args(
        ffprobe,
        media_path,
        "format=start_time,duration"
        ":stream=start_time,duration,codec_type,width,height,sample_aspect_ratio,avg_frame_rate,r_frame_rate,color_space"
        ":stream_side_data=rotation,displaymatrix",
    )

    def query():
        return run_limited_process(
            argv,
            timeout_seconds=timeout_seconds,
            stdout_limit_bytes=1_048_576,
            stderr_limit_bytes=65_536,
        )

    try:
        try:
            result = query()
        except LimitedProcessTimeout:
            result = query()  # a sleeping disk or a slow share often answers the second time
    except LimitedProcessTimeout as exc:
        raise FfmpegRuntimeError(
            f"ffprobe gave no answer in two attempts for {media_path}: {exc}", command_args=argv
        ) from exc
    # ffprobe itself exits with 0 or 1, and 1 means that it could not read the file.
    if result.returncode not in (0, 1):
        stderr_tail = _tail_lines(result.stderr, FFMPEG_ERROR_STDERR_TAIL_LINES)[0]
        raise FfmpegRuntimeError(
            f"ffprobe failed with code {result.returncode} for {media_path}: {stderr_tail or 'no message'}",
            exit_code=result.returncode,
            command_args=argv,
            stderr_full=result.stderr,
            stderr_tail=stderr_tail,
        )
    if result.returncode != 0 or result.stdout_truncated:
        return {}
    try:
        payload = json.loads(result.stdout or "{}")
    except json.JSONDecodeError:
        return {}
    return payload if isinstance(payload, dict) else {}


def _clip_metadata(ffprobe: Path, media_path: Path, timeout_seconds: Optional[float]) -> Dict[str, Any]:
    """``_probe_json`` without a length or size that no dashcam clip has."""
    payload = _probe_json(ffprobe, media_path, timeout_seconds)
    duration = _duration_of(payload)
    if duration is not None and duration > MAX_CLIP_SECONDS:
        for part in (payload.get("format"), _video_stream(payload)):
            if isinstance(part, dict):
                part.pop("duration", None)
        _warn_implausible(media_path, f"a length of {duration:.0f} s", "its length")
    size = _dimensions_of(payload)
    if size is not None and max(size.width, size.height) > MAX_CLIP_SIDE_PIXELS:
        stream = _video_stream(payload)
        del stream["width"], stream["height"]
        _warn_implausible(media_path, f"a picture of {size.width}x{size.height}", "its size")
    return payload


def _warn_implausible(media_path: Path, declared: str, ignored: str) -> None:
    print(f"Warning: {printable(media_path)} declares {declared}; {ignored} is ignored.", file=sys.stderr)


def _video_stream(payload: Dict[str, Any]) -> Dict[str, Any]:
    """The first video stream, empty when there is none."""
    streams = payload.get("streams")
    for stream in streams if isinstance(streams, list) else ():
        if isinstance(stream, dict) and stream.get("codec_type") == "video":
            return stream
    return {}


def _find_on_path(name: str) -> Optional[Path]:
    """Find a program in the absolute ``PATH`` entries.

    ``shutil.which`` looks in the current folder first on Windows, so a program
    that lies next to the footage would be run. There the current folder is left
    out even when ``PATH`` names it.
    """
    names = [name]
    windows = platform.system() == "Windows"
    if windows:
        extensions = [ext for ext in os.environ.get("PATHEXT", ".COM;.EXE;.BAT;.CMD").split(";") if ext]
        if not any(name.lower().endswith(ext.lower()) for ext in extensions):
            names = [name + ext for ext in extensions]
    for entry in os.environ.get("PATH", os.defpath).split(os.pathsep):
        folder = Path(entry)
        if not folder.is_absolute():
            continue
        try:
            if windows and os.path.samefile(folder, os.curdir):
                continue
        except OSError:
            pass  # one of the two does not exist
        for candidate in (folder / item for item in names):
            if executable_regular_file(candidate):
                return candidate
    return None


def _candidate_tools(explicit: Optional[str], env_var: str, default_name: str) -> Sequence[Path]:
    candidates = []
    if explicit:
        candidates.append(Path(explicit).expanduser())
    env_value = os.environ.get(env_var)
    if env_value:
        candidates.append(Path(env_value).expanduser())

    found = _find_on_path(default_name)
    if found:
        candidates.append(found)

    if platform.system() == "Windows":
        exe_name = f"{default_name}.exe"
        found_exe = _find_on_path(exe_name)
        if found_exe:
            candidates.append(found_exe)

    unique: list[Path] = []
    seen = set()
    for candidate in candidates:
        key = str(candidate.resolve()) if candidate.exists() else str(candidate)
        if key in seen:
            continue
        seen.add(key)
        unique.append(candidate)
    return unique


def _resolve_one_tool(explicit: Optional[str], env_var: str, default_name: str) -> Path:
    """Resolve a tool from the explicit flag, then the environment variable, then PATH."""
    candidates = _candidate_tools(explicit, env_var, default_name)
    for candidate in candidates:
        if executable_regular_file(candidate):
            return candidate.resolve()
    searched = ", ".join(str(item) for item in candidates) or "none (not on PATH)"
    if platform.system() == "Windows":
        searched += "; the current folder is never searched"
    raise ToolResolutionError(
        f"Could not resolve {default_name}. Searched: {searched}. "
        f"Install ffmpeg and ffprobe (for example `brew install ffmpeg` on macOS, "
        f"`sudo apt install ffmpeg` on Debian or Ubuntu, `winget install ffmpeg` on Windows) "
        f"so that {default_name} is on PATH, or pass --{default_name} /path/to/{default_name}, "
        f"or set {env_var}."
    )


def resolve_tools(ffmpeg_arg: Optional[str], ffprobe_arg: Optional[str]) -> tuple[Path, Path]:
    ffmpeg = _resolve_one_tool(ffmpeg_arg, "TESCAM_FFMPEG", "ffmpeg")
    ffprobe = _resolve_one_tool(ffprobe_arg, "TESCAM_FFPROBE", "ffprobe")
    return ffmpeg, ffprobe


@dataclass(frozen=True)
class DisplayRotation:
    """An oblique rotation that needs more room than FFmpeg autorotation gives it."""

    radians: float
    flip_y: bool
    size: Dimensions


@dataclass(frozen=True)
class _Matrix:
    a: float
    b: float
    c: float
    d: float

    @classmethod
    def from_angle(cls, rotation: Optional[float]) -> _Matrix:
        degrees = rotation if rotation is not None and math.isfinite(rotation) else 0.0
        angle = -math.radians(degrees % 360)
        x, y = math.cos(angle), math.sin(angle)
        if degrees % 90 == 0:
            x, y = round(x), round(y)
        return cls(x, y, -y, x)

    def bounds(self, width: int, height: int, sar: Optional[str]) -> Dimensions:
        ratio = _parse_ratio(sar) or 1.0
        w = width * ratio if ratio > 1 else width
        h = height / ratio if ratio < 1 else height
        # Keep fractional pixel sizes through the rotation. The absolute
        # projections of both sides give the bounds of all four corners.
        def side(length: float) -> int:
            return max(1, round(length)) if math.isfinite(length) else MAX_CLIP_SIDE_PIXELS + 1

        return Dimensions(side(abs(self.a) * w + abs(self.c) * h), side(abs(self.b) * w + abs(self.d) * h))


def presentation_dimensions(
    width: int,
    height: int,
    rotation: Optional[float] = None,
    sample_aspect_ratio: Optional[str] = None,
) -> Dimensions:
    """The whole upright rectangle, in square pixels, just as in PreviewOrientation."""
    return _Matrix.from_angle(rotation).bounds(width, height, sample_aspect_ratio)


def _parse_ratio(value: Optional[str]) -> Optional[float]:
    if not isinstance(value, str) or ":" not in value:
        return None
    left, _, right = value.partition(":")
    try:
        numerator, denominator = float(left), float(right)
    except ValueError:
        return None
    if numerator <= 0 or denominator <= 0:
        return None
    ratio = numerator / denominator
    return ratio if math.isfinite(ratio) and ratio > 0 else None


def probe_dimensions(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> Optional[Dimensions]:
    """Displayed size of the first video stream (see ``presentation_dimensions``)."""
    return _dimensions_of(_clip_metadata(ffprobe, media_path, timeout_seconds))


def _display_matrix(stream: Dict[str, Any]) -> _Matrix:
    """Use the fixed-point matrix. ffprobe truncates its rotation field to whole degrees."""
    rotation = None
    for entry in _entries(stream, "side_data_list"):
        text = entry.get("displaymatrix")
        if isinstance(text, str) and len(text) < 512:
            rows = [line.partition(":")[2].split() for line in text.splitlines() if ":" in line]
            if [len(row) for row in rows] == [3, 3, 3] and all(len(v) <= 11 for row in rows for v in row):
                try:
                    a, b, c, d = (int(value) / 65536 for row in rows[:2] for value in row[:2])
                except ValueError:
                    pass
                else:
                    if a * d != b * c:
                        return _Matrix(a, b, c, d)
        value = entry.get("rotation")
        if isinstance(value, (int, float)) and not isinstance(value, bool):
            rotation = float(value % 360) if isinstance(value, int) else value
    return _Matrix.from_angle(rotation)


def _dimensions_of(payload: Dict[str, Any]) -> Optional[Dimensions]:
    stream = _video_stream(payload)
    width = stream.get("width")
    height = stream.get("height")
    if not isinstance(width, int) or not isinstance(height, int) or width <= 0 or height <= 0:
        return None
    return _display_matrix(stream).bounds(width, height, stream.get("sample_aspect_ratio"))


def probe_has_video_stream(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> bool:
    return _has_video(_clip_metadata(ffprobe, media_path, timeout_seconds))


def _has_video(payload: Dict[str, Any]) -> bool:
    stream = _video_stream(payload)
    width = stream.get("width")
    height = stream.get("height")
    if isinstance(width, int) and isinstance(height, int):
        return width > 0 and height > 0
    return bool(stream)


def _has_colour_matrix(payload: Dict[str, Any]) -> bool:
    return _video_stream(payload).get("color_space") not in {None, "unknown", "unspecified", "reserved"}


def _duration_of(payload: Dict[str, Any]) -> Optional[float]:
    """The end of the pictures; ``None`` for a file without any.

    Sound can last longer; it counts only when the video names no length.
    """
    if not _has_video(payload):
        return None
    for part, start in (
        (_video_stream(payload), _picture_start_of(payload)), (payload.get("format"), _late_start_of(payload))
    ):
        duration = _parse_seconds(part.get("duration")) if isinstance(part, dict) else None
        if duration is not None and 0.0 < duration < float("inf"):
            return start + duration
    return None


def _file_start_of(payload: Dict[str, Any]) -> float:
    fmt = payload.get("format")
    start = _parse_seconds(fmt.get("start_time")) if isinstance(fmt, dict) else None
    return start if start is not None and math.isfinite(start) else 0.0


def _late_start_of(payload: Dict[str, Any]) -> float:
    """Seconds without anything at the beginning of the file. FFmpeg leaves them out unless told otherwise."""
    return max(0.0, _file_start_of(payload))


def _clip_zero_of(payload: Dict[str, Any]) -> float:
    """The time in the file at which the clip starts. Below 0 when something, often sound, comes before it."""
    return min(0.0, _file_start_of(payload))


def _picture_start_of(payload: Dict[str, Any]) -> float:
    """Seconds from the clip's start to the first picture its index declares."""
    start = _parse_seconds(_video_stream(payload).get("start_time"))
    if start is None or not math.isfinite(start):
        return _late_start_of(payload)
    return max(0.0, start - _clip_zero_of(payload))


def _read_file(
    ffprobe: Path, media_path: Path, entries: str, timeout_seconds: Optional[float]
) -> Tuple[Dict[str, Any], bool]:
    """ffprobe's list of packets or frames, and whether it read to the end without a failure."""
    try:
        result = run_limited_process(
            _probe_args(ffprobe, media_path, entries),
            timeout_seconds=timeout_seconds,
            stdout_limit_bytes=64 * 1024 * 1024,
        )
        payload = json.loads(result.stdout)
    except (LimitedProcessTimeout, OSError, ValueError):
        return {}, False
    return (payload if isinstance(payload, dict) else {}), result.returncode == 0


def _entries(payload: Dict[str, Any], name: str) -> List[Dict[str, Any]]:
    items = payload.get(name)
    return [item for item in items if isinstance(item, dict)] if isinstance(items, list) else []


def _declared_pictures(payload: Dict[str, Any]) -> Optional[int]:
    streams = _entries(payload, "streams")
    declared = _parse_seconds(streams[0].get("nb_frames")) if streams else None
    return int(declared) if declared else None


def probe_frame_count(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> Optional[int]:
    """Pictures the index of a movie declares; ``None`` when it cannot be told. Not cached."""
    return _declared_pictures(_read_file(ffprobe, media_path, "stream=nb_frames", timeout_seconds)[0])


# How long a picture lasts when nothing shows it: the slowest accepted export rate,
# as ``ExportSampleHold.fallbackInterval`` in the app.
FALLBACK_PICTURE_SECONDS = 1.0 / 12.0
# A longer time between two pictures is never the usual one, however often it comes.
# Up to the same second, the time between two clips is no gap either.
LONGEST_USUAL_PICTURE_SECONDS = 1.0


def _usual_picture_length(steps: Sequence[float]) -> float:
    """How long a picture of a clip normally lasts, from the times between its pictures.

    Holes are among ``steps`` and can be most of them when a clip holds few pictures.
    """
    usual = [
        min(step, LONGEST_USUAL_PICTURE_SECONDS)
        for step in steps if 0 < step <= LONGEST_USUAL_PICTURE_SECONDS + 0.001
    ]
    # The lower middle one: the mean of a normal step and a hole is neither.
    return statistics.median_low(usual) if usual else FALLBACK_PICTURE_SECONDS


def _end_with_late_picture(declared: float, last: float, usual: float) -> float:
    end = last + usual
    return end if declared <= last and end <= MAX_CLIP_SECONDS else declared


def find_holes(shown: Sequence[float], end: float = 0.0) -> Tuple[PictureHole, ...]:
    """Where a clip has no picture for longer than the grace.

    Every hole is kept by itself: the pictures between two holes belong in the movie.

    ``shown`` holds the time of every picture and ``end`` when the last one ends as
    the file says, both in seconds from the clip's start. The last picture can claim
    any length, and FFmpeg would show it that long.
    """
    times = sorted(shown)
    if not times:
        return ()
    steps = [later - earlier for earlier, later in zip(times, times[1:])]
    # The declared length of the picture in front of a hole often covers the hole.
    held = _usual_picture_length(steps) + NORMAL_END_GRACE_SECONDS
    holes: List[PictureHole] = []
    if times[0] > NORMAL_END_GRACE_SECONDS:
        holes.append(PictureHole(-1.0, 0.0, times[0]))
    for earlier, later in zip(times, times[1:]):
        if later - earlier > held + 0.001:
            holes.append(PictureHole(earlier, earlier + held, later))
    if end - times[-1] > min(held, LONGEST_USUAL_PICTURE_SECONDS) + 0.001:
        holes.append(PictureHole(times[-1], times[-1] + held, math.inf))
    return tuple(holes)


def probe_stored_pictures(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_DECODE_CHECK_TIMEOUT_SECONDS,
) -> Optional[PictureTimes]:
    """The pictures stored in a clip; ``None`` when the check failed.

    A clip that is cut off exactly between two pictures ends without an error in
    FFmpeg's log, and one with a hole logs nothing either. This reads the file but
    decodes nothing.
    """
    payload, _complete = _read_file(
        ffprobe,
        media_path,
        "packet=pts_time,duration_time:stream=codec_type,nb_frames,start_time,duration:format=start_time",
        timeout_seconds,
    )
    if "packets" not in payload:
        return None
    packets = _entries(payload, "packets")
    declared = _declared_pictures(payload)
    lost = declared is not None and len(packets) < declared
    clip_zero = _clip_zero_of(payload)
    shown: List[float] = []
    ends: List[float] = []
    for packet in packets:
        shown_at = _parse_seconds(packet.get("pts_time"))
        if shown_at is not None:
            shown.append(shown_at - clip_zero)
            ends.append(shown[-1] + (_parse_seconds(packet.get("duration_time")) or 0.0))
    if ends and not lost:
        # After a loss only decoding tells where the pictures stop.
        ends.append(_picture_start_of(payload) + (_parse_seconds(_video_stream(payload).get("duration")) or 0.0))
    last = max(shown) if shown else None
    declared = _duration_of(payload)
    usual = 0.0
    if last is not None and declared is not None and last >= declared:
        ordered = sorted(shown)
        usual = _usual_picture_length([b - a for a, b in zip(ordered, ordered[1:])])
    return PictureTimes(
        end=last, holes=find_holes(shown, max(ends)) if ends else (), lost=lost, usual=usual,
    )


def probe_decoded_pictures(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_DECODE_CHECK_TIMEOUT_SECONDS,
) -> Optional[PictureTimes]:
    """The pictures of a clip that decode; ``end`` is the end of the last one.

    ``_duration_of`` reports what the index declares, which stays the full
    length when the picture data is cut off or damaged. This decodes the whole
    clip instead, so it is only worth running on a clip under suspicion.
    An ``end`` of ``0.0`` means that no picture decodes, ``None`` as the result
    that the check itself failed.
    """
    payload, complete = _read_file(
        ffprobe,
        media_path,
        # The frame duration was called pkt_duration_time in older builds.
        "frame=best_effort_timestamp_time,duration_time,pkt_duration_time:format=start_time",
        timeout_seconds,
    )
    if "frames" not in payload:
        return None
    frames = _entries(payload, "frames")
    if not frames:
        return PictureTimes(end=0.0) if complete else None
    clip_zero = _clip_zero_of(payload)
    shown: List[float] = []
    ends: List[float] = []
    for frame in frames:
        shown_at = _parse_seconds(frame.get("best_effort_timestamp_time"))
        if shown_at is None:
            continue
        length = _parse_seconds(frame.get("duration_time")) or _parse_seconds(frame.get("pkt_duration_time")) or 0.0
        shown.append(shown_at - clip_zero)
        ends.append(shown_at - clip_zero + length)
    return PictureTimes(end=max(ends), holes=find_holes(shown, max(ends))) if ends else None


def _parse_seconds(value: object) -> Optional[float]:
    try:
        return float(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return None


def _fps_of(payload: Dict[str, Any]) -> Optional[float]:
    stream = _video_stream(payload)
    for key in ("avg_frame_rate", "r_frame_rate"):
        value = stream.get(key)
        fps = _parse_rate(value)
        if fps is not None and fps > 0:
            return fps
    return None


def _parse_rate(value: object) -> Optional[float]:
    if not isinstance(value, str) or not value:
        return None
    if "/" in value:
        left, right = value.split("/", 1)
        try:
            numerator = float(left)
            denominator = float(right)
        except ValueError:
            return None
        if denominator == 0:
            return None
        return numerator / denominator
    try:
        return float(value)
    except ValueError:
        return None


def choose_encoder(
    ffmpeg: Path,
    mode: str,
    x265_preset: str,
    timeout_seconds: Optional[float] = DEFAULT_TOOL_QUERY_TIMEOUT_SECONDS,
    canvas: Optional[Tuple[int, int]] = None,
) -> EncoderPlan:
    """``canvas`` is the size of the movie, which the hardware encoder may refuse."""
    encoders = _encoders_text(str(ffmpeg), timeout_seconds)
    have_x265 = "libx265" in encoders
    if mode in _DELIVERY_MODES:
        return _delivery_encoder(ffmpeg, mode, x265_preset, encoders, canvas or (1280, 960))
    if not have_x265:
        raise ToolResolutionError(
            "This ffmpeg build does not include libx265. Lossless/near-lossless HEVC requires libx265."
        )

    if mode == "lossless":
        return EncoderPlan(
            mode="lossless",
            label="hevc_lossless",
            output_extension="mp4",
            args=[
                "-c:v",
                "libx265",
                "-preset",
                x265_preset,
                "-x265-params",
                "lossless=1:repeat-headers=1:log-level=error",
                "-tag:v",
                "hvc1",
                "-pix_fmt",
                "yuv420p",
                "-threads",
                "0",
            ],
        )
    if mode in {"quality", "evidence-hevc"}:
        return EncoderPlan(
            mode=mode,
            label="hevc_evidence" if mode == "evidence-hevc" else "hevc_quality",
            output_extension="mp4",
            args=[
                "-c:v",
                "libx265",
                "-preset",
                x265_preset,
                "-crf",
                "6",
                "-x265-params",
                "log-level=error",
                "-tag:v",
                "hvc1",
                "-pix_fmt",
                "yuv420p",
                "-threads",
                "0",
            ],
        )
    raise ValueError(f"Unsupported encoder mode: {mode}")


# Practical delivery presets sized for review/sharing rather than archival.
# ``review`` keeps near-source fidelity at a fraction of lossless size;
# ``share`` trades a little more quality for small, messageable files.
# Each maps to a hardware (VideoToolbox) quality target when available and a
# libx265 CRF fallback otherwise — so these modes do NOT hard-require libx265.
_DELIVERY_MODES = {
    # mode -> (libx265 CRF, VideoToolbox -q:v target)
    "review": (23, 60),
    "share": (28, 45),
}


def _encoder_starts(ffmpeg: Path, encoder_args: Sequence[str], canvas: Tuple[int, int]) -> bool:
    """Whether the encoder accepts one black picture of the movie's size."""
    try:
        result = run_limited_process(
            [str(ffmpeg), "-hide_banner", "-loglevel", "error", "-nostdin", "-f", "lavfi",
             "-i", f"color=size={canvas[0]}x{canvas[1]}:rate=25:color=black", "-frames:v", "1",
             *encoder_args, "-f", "null", "-"],
            timeout_seconds=DEFAULT_FFPROBE_TIMEOUT_SECONDS,
        )
    except (LimitedProcessTimeout, OSError):
        return False
    return result.returncode == 0


def _delivery_encoder(
    ffmpeg: Path, mode: str, x265_preset: str, encoders: str, canvas: Tuple[int, int]
) -> EncoderPlan:
    crf, vt_quality = _DELIVERY_MODES[mode]
    have_videotoolbox = "hevc_videotoolbox" in encoders
    have_x265 = "libx265" in encoders
    label = f"hevc_{mode}"
    refused = ""
    if have_videotoolbox:
        plan = EncoderPlan(
            mode=mode,
            label=label,
            output_extension="mp4",
            args=[
                "-c:v",
                "hevc_videotoolbox",
                "-q:v",
                str(vt_quality),
                "-tag:v",
                "hvc1",
                "-pix_fmt",
                "yuv420p",
            ],
        )
        if max(canvas) > VIDEOTOOLBOX_MAX_SIDE_PIXELS:
            refused = (
                f"the Mac hardware encoder takes at most {VIDEOTOOLBOX_MAX_SIDE_PIXELS} pixels per side "
                f"and this movie is {canvas[0]}x{canvas[1]}"
            )
        elif _encoder_starts(ffmpeg, plan.args, canvas):
            return plan
        else:
            # Intel Macs refuse the constant quality that these modes use.
            refused = "the Mac hardware encoder does not start on this computer"
    if have_x265:
        return EncoderPlan(
            mode=mode,
            label=label,
            output_extension="mp4",
            args=[
                "-c:v",
                "libx265",
                "-preset",
                x265_preset,
                "-crf",
                str(crf),
                "-x265-params",
                "log-level=error",
                "-tag:v",
                "hvc1",
                "-pix_fmt",
                "yuv420p",
                "-threads",
                "0",
            ],
            note=refused,
        )
    if refused:
        raise ToolResolutionError(
            f"The '{mode}' mode needs another HEVC encoder: {refused}, and this ffmpeg build does not include libx265."
        )
    raise ToolResolutionError(
        f"The '{mode}' mode needs an HEVC encoder. This ffmpeg build has neither "
        "hevc_videotoolbox nor libx265."
    )


def ffmpeg_version(ffmpeg: Path) -> Optional[str]:
    """The version FFmpeg reports for itself, or ``None`` when it does not say."""
    try:
        result = run_limited_process([str(ffmpeg), "-version"], timeout_seconds=15.0, stdout_limit_bytes=16_384)
    except (OSError, LimitedProcessTimeout):
        return None
    match = re.match(r"ffmpeg version (\S+)", result.stdout)
    return match.group(1) if match else None


def graph_file_option(version: Optional[str]) -> str:
    """The option that reads a filter graph from a file.

    FFmpeg 7.0 brought ``-/option file`` and deprecated the older name. A development
    build has no release number; it counts as new.
    """
    match = re.match(r"n?(\d+)\.", version or "")
    return "-filter_complex_script" if match and int(match.group(1)) < 7 else "-/filter_complex"


def with_graph_in_file(command: Sequence[str], folder: Path) -> List[str]:
    """Put a long graph in a fresh file in the private parts folder, including on a retry."""
    graph = extract_filter_complex(command)
    if graph is None or len(graph) <= MAX_INLINE_GRAPH_CHARACTERS:
        return list(command)
    with NamedTemporaryFile(mode="w", encoding="utf-8", dir=folder, suffix=".filter", delete=False) as file:
        file.write(graph)
    at = list(command).index("-filter_complex")
    ffmpeg = Path(command[0])
    # A busy computer often answers the second time, and the wrong option ends the render.
    option = graph_file_option(ffmpeg_version(ffmpeg) or ffmpeg_version(ffmpeg))
    return [*command[:at], option, file.name, *command[at + 2:]]


def extract_filter_complex(args: Sequence[str]) -> Optional[str]:
    """Return the value of the first ``-filter_complex`` argument, if any.

    ffmpeg accepts both ``-filter_complex GRAPH`` and the long form
    ``-filter_complex_script PATH``; only the inline form is extracted
    here before a long graph is moved into a file.
    """
    items = list(args)
    for index, token in enumerate(items[:-1]):
        if str(token) == "-filter_complex":
            return str(items[index + 1])
    return None


def _strip_filter_complex(args: Sequence[str]) -> List[str]:
    """Return ``args`` with ``-filter_complex GRAPH`` collapsed to a placeholder.

    Keeps the surrounding arguments visible in the failure summary
    without dragging the (very long) graph into the args line — the
    graph is shown separately in its own labeled section.
    """
    items = list(args)
    out: List[str] = []
    skip_next = False
    for index, token in enumerate(items):
        if skip_next:
            skip_next = False
            continue
        if str(token) == "-filter_complex":
            out.append("-filter_complex")
            out.append("<see filter graph below>")
            skip_next = True
            continue
        out.append(str(token))
    return out


def _tail_lines(text: str, max_lines: int) -> tuple[str, int, int]:
    """Return ``(tail_text, kept_lines, total_lines)`` for the last ``max_lines`` of ``text``."""
    if not text:
        return "", 0, 0
    # Preserve trailing-newline semantics; ffmpeg stderr is line-based.
    lines = text.splitlines()
    total = len(lines)
    if total <= max_lines:
        return text.rstrip("\n"), total, total
    tail = lines[-max_lines:]
    return "\n".join(tail), max_lines, total


def format_ffmpeg_failure(
    returncode: int,
    args: Sequence[str],
    stderr: str,
    stderr_truncated_by_byte_limit: bool,
    *,
    stderr_tail_lines: int = FFMPEG_ERROR_STDERR_TAIL_LINES,
) -> Dict[str, Any]:
    """Build the structured payload for a failed ffmpeg/ffprobe invocation.

    Pure function so callers can unit-test the formatting independently
    of subprocess.

    Returns a dict with keys::

        message: str          # human-readable summary
        filter_graph: str|None
        stderr_tail: str
        stderr_full: str
        kept_lines: int
        total_lines: int
    """
    base_args = _strip_filter_complex(args)
    joined_args = " ".join(base_args)
    filter_graph = extract_filter_complex(args)
    tail_text, kept_lines, total_lines = _tail_lines(stderr or "", stderr_tail_lines)
    truncated_by_lines = total_lines > kept_lines

    parts: List[str] = [f"ffmpeg/ffprobe exited with code {returncode}: {joined_args}"]
    if filter_graph is not None:
        parts.append("Filter graph:")
        parts.append(f"  {filter_graph}")

    if total_lines == 0 and stderr_truncated_by_byte_limit:
        parts.append("stderr: <captured but exceeded byte limit; nothing decoded>")
    elif total_lines == 0:
        parts.append("stderr: <empty>")
    else:
        if truncated_by_lines and stderr_truncated_by_byte_limit:
            parts.append(
                f"stderr (last {kept_lines} of {total_lines} lines; output also exceeded byte limit):"
            )
        elif truncated_by_lines:
            parts.append(f"stderr (last {kept_lines} of {total_lines} lines):")
        elif stderr_truncated_by_byte_limit:
            parts.append("stderr (output exceeded byte limit; line-tail unaffected):")
        else:
            parts.append("stderr:")
        for line in tail_text.split("\n"):
            parts.append(f"  {line}")

    return {
        "message": "\n".join(parts),
        "filter_graph": filter_graph,
        "stderr_tail": tail_text,
        "stderr_full": stderr or "",
        "kept_lines": kept_lines,
        "total_lines": total_lines,
    }


def render_log_args(loglevel: str) -> List[str]:
    """Log options of a render step, in the form ``run_command`` looks for errors in.

    FFmpeg can lose an input part-way, log an error and still exit with 0, so
    the error lines must be there whatever level was asked for: quieter levels
    are raised to ``error``, and ``+level`` tags each line with its severity.
    ``-nostats`` keeps the progress lines from filling the captured log; they
    are read from ``-progress`` instead.
    """
    flags, plus, level = loglevel.rpartition("+")
    try:
        hides_errors = int(level) < 16  # AV_LOG_ERROR
    except ValueError:
        hides_errors = level in {"quiet", "panic", "fatal"}
    if hides_errors:
        loglevel = f"{flags}{plus}error"
    return ["-loglevel", loglevel, "-loglevel", "+level", "-nostats"]


# "[mov,mp4 @ 0x55d0] [error] stream 0, offset 0x30: partial file"
_LOGGED_ERROR = re.compile(r"(?:\[[^\]@]*@[^\]]*\] )*\[(?:error|fatal|panic)\] ")


def run_command(
    args: Sequence[str],
    cwd: Optional[Path] = None,
    timeout_seconds: Optional[float] = None,
    on_frame: Optional[Callable[[int], None]] = None,
) -> List[str]:
    """Run ffmpeg; raise when it fails, else return the error lines it logged.

    ``on_frame`` gets the number of frames written so far while it runs.
    """
    argv = list(args)
    pass_line: Optional[Callable[[str], None]] = None
    if on_frame is not None:
        report = on_frame
        argv[1:1] = ["-progress", "pipe:1"]

        def pass_line(line: str) -> None:
            key, _, value = line.partition("=")
            if key == "frame" and value.strip().isdigit():
                report(int(value))

    try:
        result = run_limited_process(
            argv,
            cwd=cwd,
            timeout_seconds=timeout_seconds,
            stdout_limit_bytes=65_536,
            stderr_limit_bytes=262_144,
            stderr_pattern=_LOGGED_ERROR,
            on_stdout_line=pass_line,
        )
    except LimitedProcessTimeout as exc:
        raise FfmpegRuntimeError(str(exc), command_args=tuple(str(item) for item in args)) from exc
    if result.returncode != 0:
        argv = tuple(str(item) for item in args)
        payload = format_ffmpeg_failure(
            returncode=result.returncode,
            args=argv,
            stderr=result.stderr or "",
            stderr_truncated_by_byte_limit=result.stderr_truncated,
        )
        raise FfmpegRuntimeError(
            payload["message"],
            exit_code=result.returncode,
            command_args=argv,
            filter_graph=payload["filter_graph"],
            stderr_full=payload["stderr_full"],
            stderr_tail=payload["stderr_tail"],
        )
    return list(result.stderr_matches)
