from __future__ import annotations

import json
import os
import platform
import re
from functools import lru_cache
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence

from .concat_safety import ffconcat_path as _safe_ffconcat_path
from .models import Dimensions, EncoderPlan
from .probe_cache import RunProbeCache
from .process_tools import LimitedProcessTimeout, executable_regular_file, run_limited_process

DEFAULT_DURATION_SECONDS = 60.0
DEFAULT_FPS = 36.027
DEFAULT_FFPROBE_TIMEOUT_SECONDS = 20.0
DEFAULT_TOOL_QUERY_TIMEOUT_SECONDS = 15.0
# Decoding a whole clip takes far longer than reading its header.
DEFAULT_DECODE_CHECK_TIMEOUT_SECONDS = 600.0


class ToolResolutionError(RuntimeError):
    pass


# Number of trailing stderr lines preserved in the user-visible error summary.
# ffmpeg/ffprobe stderr is regularly hundreds of lines; only the tail is
# actionable on a real failure.
FFMPEG_ERROR_STDERR_TAIL_LINES = 40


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


class MediaProbe:
    def __init__(
        self,
        probe_cache: Optional[RunProbeCache] = None,
        ffprobe_timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
    ) -> None:
        self.probe_cache = probe_cache
        self.ffprobe_timeout_seconds = ffprobe_timeout_seconds

    def duration(self, ffprobe: Path, media_path: Path) -> Optional[float]:
        return self._with_cache(
            ffprobe,
            media_path,
            "duration",
            lambda: probe_duration(ffprobe, media_path, timeout_seconds=self.ffprobe_timeout_seconds),
        )

    def dimensions(self, ffprobe: Path, media_path: Path) -> Optional[Dimensions]:
        return self._with_cache(
            ffprobe,
            media_path,
            "dimensions",
            lambda: probe_dimensions(ffprobe, media_path, timeout_seconds=self.ffprobe_timeout_seconds),
        )

    def fps(self, ffprobe: Path, media_path: Path) -> float:
        return self._with_cache(
            ffprobe,
            media_path,
            "fps",
            lambda: probe_fps(ffprobe, media_path, timeout_seconds=self.ffprobe_timeout_seconds),
        )

    def fps_metadata(self, ffprobe: Path, media_path: Path) -> Optional[float]:
        return self._with_cache(
            ffprobe,
            media_path,
            "fps_metadata",
            lambda: probe_fps_metadata(ffprobe, media_path, timeout_seconds=self.ffprobe_timeout_seconds),
        )

    def has_video_stream(self, ffprobe: Path, media_path: Path) -> bool:
        return self._with_cache(
            ffprobe,
            media_path,
            "has_video_stream",
            lambda: probe_has_video_stream(ffprobe, media_path, timeout_seconds=self.ffprobe_timeout_seconds),
        )

    def decoded_end(self, ffprobe: Path, media_path: Path) -> Optional[float]:
        return probe_decoded_end(ffprobe, media_path)

    def lost_pictures(self, ffprobe: Path, media_path: Path) -> bool:
        return probe_lost_pictures(ffprobe, media_path)

    def frame_count(self, ffprobe: Path, media_path: Path) -> Optional[int]:
        return probe_frame_count(ffprobe, media_path, timeout_seconds=self.ffprobe_timeout_seconds)

    def choose_encoder(self, ffmpeg: Path, mode: str, x265_preset: str) -> EncoderPlan:
        return choose_encoder(ffmpeg, mode, x265_preset)

    def _with_cache(self, ffprobe: Path, media_path: Path, operation: str, compute):
        if self.probe_cache is None:
            return compute()
        return self.probe_cache.get_or_compute(ffprobe, media_path, operation, compute)


class FfmpegRunner:
    def __init__(self, timeout_seconds: Optional[float] = None) -> None:
        self.timeout_seconds = timeout_seconds

    def run(self, args: Sequence[str], cwd: Optional[Path] = None) -> List[str]:
        """Run to completion; returns the error lines of a run that still exited with 0."""
        return run_command(args, cwd=cwd, timeout_seconds=self.timeout_seconds)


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


@lru_cache(maxsize=256)
def _probe_json(
    ffprobe_path: str,
    media_path: str,
    entries: str,
    timeout_seconds: Optional[float],
) -> Dict[str, object]:
    """ffprobe's answer about one file; empty when ffprobe rejects the file.

    Raises ``FfmpegRuntimeError`` when ffprobe gave no answer (two timeouts, a
    crash, or it could not start properly). That says nothing about the file, so
    it must not count as "no video". Exceptions are not cached.
    """
    argv = [
        ffprobe_path,
        "-v",
        "error",
        "-of",
        "json",
        "-show_entries",
        entries,
        media_path,
    ]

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
        return json.loads(result.stdout or "{}")
    except json.JSONDecodeError:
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


def presentation_dimensions(
    width: int,
    height: int,
    rotation: Optional[float] = None,
    sample_aspect_ratio: Optional[str] = None,
) -> Dimensions:
    """Size of the picture as it is shown: square pixels, rotation applied once.

    ``rotation`` is the display-matrix angle ffprobe reports (degrees; only whole
    quarter turns matter, mirroring never changes the size). A sample aspect ratio
    wider than 1:1 widens the picture, a narrower one makes it taller, so the
    result is never smaller than the stored size. This is the size ffmpeg's own
    autorotate and the fit filter in ``composer`` produce, so layout planning and
    rendering agree.
    """
    shown_w, shown_h = width, height
    ratio = _parse_ratio(sample_aspect_ratio)
    if ratio is not None and ratio != 1.0:
        if ratio > 1.0:
            shown_w = max(1, int(round(width * ratio)))
        else:
            shown_h = max(1, int(round(height / ratio)))
    if rotation is not None and rotation == rotation and int(round(rotation / 90.0)) % 2 != 0:
        shown_w, shown_h = shown_h, shown_w
    return Dimensions(width=shown_w, height=shown_h)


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
    return numerator / denominator


def probe_dimensions(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> Optional[Dimensions]:
    """Displayed size of the first video stream (see ``presentation_dimensions``)."""
    payload = _probe_json(
        str(ffprobe),
        str(media_path),
        "stream=width,height,sample_aspect_ratio:stream_side_data=rotation",
        timeout_seconds,
    )
    streams = payload.get("streams") if isinstance(payload, dict) else None
    if not isinstance(streams, list) or not streams:
        return None
    stream = streams[0]
    if not isinstance(stream, dict):
        return None
    width = stream.get("width")
    height = stream.get("height")
    if not isinstance(width, int) or not isinstance(height, int):
        return None
    if width <= 0 or height <= 0:
        return None
    rotation: Optional[float] = None
    side_data = stream.get("side_data_list")
    if isinstance(side_data, list):
        for entry in side_data:
            value = entry.get("rotation") if isinstance(entry, dict) else None
            if isinstance(value, (int, float)) and not isinstance(value, bool):
                rotation = float(value)
                break
    return presentation_dimensions(width, height, rotation, stream.get("sample_aspect_ratio"))


def probe_has_video_stream(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> bool:
    payload = _probe_json(str(ffprobe), str(media_path), "stream=codec_type,width,height", timeout_seconds)
    streams = payload.get("streams") if isinstance(payload, dict) else None
    if not isinstance(streams, list):
        return False
    for stream in streams:
        if not isinstance(stream, dict):
            continue
        codec_type = stream.get("codec_type")
        width = stream.get("width")
        height = stream.get("height")
        if codec_type == "video":
            if isinstance(width, int) and isinstance(height, int):
                return width > 0 and height > 0
            return True
    return False


def probe_duration(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> Optional[float]:
    """Length the clip's index declares; ``None`` when it does not say."""
    payload = _probe_json(str(ffprobe), str(media_path), "format=duration", timeout_seconds)
    fmt = payload.get("format") if isinstance(payload, dict) else None
    duration = _parse_seconds(fmt.get("duration")) if isinstance(fmt, dict) else None
    return duration if duration is not None and 0.0 < duration < float("inf") else None


def _count_pictures(
    ffprobe: Path, media_path: Path, options: Sequence[str], timeout_seconds: Optional[float]
) -> tuple[Optional[int], Optional[int]]:
    """Pictures the index of a file declares, and packets read with ``-count_packets``."""
    try:
        result = run_limited_process(
            [str(ffprobe), "-v", "error", "-select_streams", "v:0", *options,
             "-show_entries", "stream=nb_frames,nb_read_packets", "-of", "json", str(media_path)],
            timeout_seconds=timeout_seconds,
        )
        streams = json.loads(result.stdout).get("streams")
    except (LimitedProcessTimeout, OSError, ValueError, AttributeError):
        return None, None
    stream = streams[0] if isinstance(streams, list) and streams else {}
    declared, read = (_parse_seconds(stream.get(key)) for key in ("nb_frames", "nb_read_packets"))
    return (int(declared) if declared else None), (int(read) if read is not None else None)


def probe_frame_count(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> Optional[int]:
    """Pictures the index of a movie declares; ``None`` when it cannot be told. Not cached."""
    return _count_pictures(ffprobe, media_path, (), timeout_seconds)[0]


def probe_lost_pictures(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_DECODE_CHECK_TIMEOUT_SECONDS,
) -> bool:
    """True when the file holds fewer pictures than its index declares.

    A clip that is cut off exactly between two pictures ends without an error in
    FFmpeg's log. This reads the file but decodes nothing.
    """
    declared, read = _count_pictures(ffprobe, media_path, ("-count_packets",), timeout_seconds)
    return declared is not None and read is not None and read < declared


def probe_decoded_end(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_DECODE_CHECK_TIMEOUT_SECONDS,
) -> Optional[float]:
    """Seconds from the clip's start to the end of its last picture that decodes.

    ``probe_duration`` reports what the index declares, which stays the full
    length when the picture data is cut off or damaged. This decodes the whole
    clip instead, so it is only worth running on a clip under suspicion.
    ``0.0`` means that no picture decodes, ``None`` that the check itself failed.
    """
    try:
        result = run_limited_process(
            [
                str(ffprobe),
                "-v",
                "error",
                "-select_streams",
                "v:0",
                "-of",
                "json",
                "-show_entries",
                # The frame duration was called pkt_duration_time in older builds.
                "frame=best_effort_timestamp_time,duration_time,pkt_duration_time:format=start_time",
                str(media_path),
            ],
            timeout_seconds=timeout_seconds,
            stdout_limit_bytes=64 * 1024 * 1024,
        )
    except LimitedProcessTimeout:
        return None
    try:
        payload = json.loads(result.stdout)
    except json.JSONDecodeError:
        return None
    frames = payload.get("frames") if isinstance(payload, dict) else None
    if not isinstance(frames, list):
        return None
    if not frames:
        return 0.0 if result.returncode == 0 else None
    fmt = payload.get("format")
    clip_start = (_parse_seconds(fmt.get("start_time")) if isinstance(fmt, dict) else None) or 0.0
    ends: List[float] = []
    for frame in frames:
        shown_at = _parse_seconds(frame.get("best_effort_timestamp_time"))
        if shown_at is None:
            continue
        length = _parse_seconds(frame.get("duration_time")) or _parse_seconds(frame.get("pkt_duration_time")) or 0.0
        ends.append(shown_at - clip_start + length)
    return max(ends) if ends else None


def _parse_seconds(value: object) -> Optional[float]:
    try:
        return float(value)  # type: ignore[arg-type]
    except (TypeError, ValueError):
        return None


def probe_fps_metadata(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> Optional[float]:
    """The first video stream's declared rate, or ``None`` when it has none."""
    payload = _probe_json(str(ffprobe), str(media_path), "stream=avg_frame_rate,r_frame_rate", timeout_seconds)
    streams = payload.get("streams") if isinstance(payload, dict) else None
    if not isinstance(streams, list) or not streams:
        return None
    stream = streams[0] if isinstance(streams[0], dict) else {}
    for key in ("avg_frame_rate", "r_frame_rate"):
        value = stream.get(key)
        fps = _parse_rate(value)
        if fps is not None and fps > 0:
            return fps
    return None


def probe_fps(
    ffprobe: Path,
    media_path: Path,
    timeout_seconds: Optional[float] = DEFAULT_FFPROBE_TIMEOUT_SECONDS,
) -> float:
    fps = probe_fps_metadata(ffprobe, media_path, timeout_seconds=timeout_seconds)
    return fps if fps is not None else DEFAULT_FPS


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
) -> EncoderPlan:
    encoders = _encoders_text(str(ffmpeg), timeout_seconds)
    have_x265 = "libx265" in encoders
    if mode in _DELIVERY_MODES:
        return _delivery_encoder(mode, x265_preset, encoders)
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


def _delivery_encoder(mode: str, x265_preset: str, encoders: str) -> EncoderPlan:
    crf, vt_quality = _DELIVERY_MODES[mode]
    have_videotoolbox = "hevc_videotoolbox" in encoders
    have_x265 = "libx265" in encoders
    label = f"hevc_{mode}"
    if have_videotoolbox:
        return EncoderPlan(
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
        )
    raise ToolResolutionError(
        f"The '{mode}' mode needs an HEVC encoder. This ffmpeg build has neither "
        "hevc_videotoolbox nor libx265."
    )


def extract_filter_complex(args: Sequence[str]) -> Optional[str]:
    """Return the value of the first ``-filter_complex`` argument, if any.

    ffmpeg accepts both ``-filter_complex GRAPH`` and the long form
    ``-filter_complex_script PATH``; only the inline form is extracted
    here because that's what the CLI emits.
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
    ``-nostats`` keeps the progress lines, which are never shown, from filling
    the captured log.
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
    args: Sequence[str], cwd: Optional[Path] = None, timeout_seconds: Optional[float] = None
) -> List[str]:
    """Run ffmpeg; raise when it fails, else return the error lines it logged."""
    try:
        result = run_limited_process(
            list(args),
            cwd=cwd,
            timeout_seconds=timeout_seconds,
            stdout_limit_bytes=65_536,
            stderr_limit_bytes=262_144,
            stderr_pattern=_LOGGED_ERROR,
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


def ffconcat_path(path: Path) -> str:
    return _safe_ffconcat_path(path)
